import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.graphics
import IOKit.pwr_mgt

struct MicrophoneMuteState: Equatable, Sendable {
    let deviceID: UInt32
    let muted: Bool
    let isSettable: Bool
}

struct DisplayBrightnessState: Equatable, Sendable {
    let value: Double
}

enum SystemControlError: LocalizedError {
    case sleepUnavailable
    case powerManagementUnavailable
    case audioInputUnavailable
    case audioPropertyUnavailable(String, OSStatus)
    case audioPropertyNotSettable
    case displayUnavailable
    case operationFailed(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .sleepUnavailable:
            return "系统当前不允许进入睡眠。"
        case .powerManagementUnavailable:
            return "无法连接 macOS 电源管理服务。"
        case .audioInputUnavailable:
            return "没有可用的默认输入设备。"
        case let .audioPropertyUnavailable(property, status):
            return String(format: "访问音频属性 %@ 失败（OSStatus %d）。", property, status)
        case .audioPropertyNotSettable:
            return "默认输入设备的麦克风静音属性不可写。"
        case .displayUnavailable:
            return "没有可用的内置显示器亮度接口。"
        case let .operationFailed(operation, status):
            return String(format: "执行 %@ 失败（状态码 %d）。", operation, status)
        }
    }
}

protocol SystemControlBackend: Sendable {
    func microphoneMuteState() throws -> MicrophoneMuteState
    func setMicrophoneMuted(_ muted: Bool) throws
    func toggleMicrophoneMute() throws -> MicrophoneMuteState
    func displayBrightnessState() throws -> DisplayBrightnessState
    func adjustDisplayBrightness(delta: Double) throws -> DisplayBrightnessState
    func requestSleep() throws
}

/// Public macOS controls used by Fn actions. Device-specific ACPI actions stay
/// outside this backend until a native macOS transport is verified.
struct MacOSSystemControl: SystemControlBackend {
    func microphoneMuteState() throws -> MicrophoneMuteState {
        let device = try defaultInputDevice()
        var address = muteAddress(scope: kAudioObjectPropertyScopeInput)
        var muted = UInt32(0)
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(device), &address, 0, nil, &byteCount, &muted
        )
        guard status == noErr else {
            throw SystemControlError.audioPropertyUnavailable("mute", status)
        }

        var settable = DarwinBoolean(false)
        let settableStatus = AudioObjectIsPropertySettable(
            AudioObjectID(device), &address, &settable
        )
        guard settableStatus == noErr else {
            throw SystemControlError.audioPropertyUnavailable("mute writable", settableStatus)
        }
        return MicrophoneMuteState(deviceID: device, muted: muted != 0, isSettable: settable.boolValue)
    }

    func setMicrophoneMuted(_ muted: Bool) throws {
        let state = try microphoneMuteState()
        guard state.isSettable else { throw SystemControlError.audioPropertyNotSettable }
        var value = UInt32(muted ? 1 : 0)
        var address = muteAddress(scope: kAudioObjectPropertyScopeInput)
        let byteCount = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(state.deviceID), &address, 0, nil, byteCount, &value
        )
        guard status == noErr else {
            throw SystemControlError.operationFailed("麦克风静音写入", status)
        }
    }

    func toggleMicrophoneMute() throws -> MicrophoneMuteState {
        let state = try microphoneMuteState()
        try setMicrophoneMuted(!state.muted)
        return try microphoneMuteState()
    }

    func displayBrightnessState() throws -> DisplayBrightnessState {
        try withBuiltInDisplay { display in
            var value: Float = 0
            let status = IODisplayGetFloatParameter(
                display, 0, kIODisplayBrightnessKey as CFString, &value
            )
            guard status == kIOReturnSuccess, value.isFinite, (0...1).contains(value) else {
                throw SystemControlError.operationFailed("读取屏幕亮度", OSStatus(status))
            }
            return DisplayBrightnessState(value: Double(value))
        }
    }

    func adjustDisplayBrightness(delta: Double) throws -> DisplayBrightnessState {
        let current = try displayBrightnessState()
        let next = min(max(current.value + delta, 0), 1)
        guard abs(next - current.value) > .ulpOfOne else { return current }
        try withBuiltInDisplay { display in
            let status = IODisplaySetFloatParameter(
                display, 0, kIODisplayBrightnessKey as CFString, Float(next)
            )
            guard status == kIOReturnSuccess else {
                throw SystemControlError.operationFailed("设置屏幕亮度", OSStatus(status))
            }
        }
        return try displayBrightnessState()
    }

    func requestSleep() throws {
        guard IOPMSleepEnabled() != 0 else { throw SystemControlError.sleepUnavailable }
        let connection = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard connection != 0 else { throw SystemControlError.powerManagementUnavailable }
        defer { IOServiceClose(connection) }
        let status = IOPMSleepSystem(connection)
        guard status == kIOReturnSuccess else {
            throw SystemControlError.operationFailed("系统休眠", OSStatus(status))
        }
    }

    private func defaultInputDevice() throws -> AudioDeviceID {
        var device = AudioDeviceID(0)
        var byteCount = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &byteCount, &device
        )
        guard status == noErr, device != 0 else { throw SystemControlError.audioInputUnavailable }
        return device
    }

    private func withBuiltInDisplay<T>(_ body: (io_service_t) throws -> T) throws -> T {
        var iterator: io_iterator_t = 0
        let matching = IOServiceMatching("IOFramebuffer")
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == KERN_SUCCESS else { throw SystemControlError.displayUnavailable }
        defer { IOObjectRelease(iterator) }

        let mainUnit = Int(CGDisplayUnitNumber(CGMainDisplayID()))
        while true {
            let framebuffer = IOIteratorNext(iterator)
            guard framebuffer != 0 else { break }
            defer { IOObjectRelease(framebuffer) }

            var properties: Unmanaged<CFMutableDictionary>?
            let propertyStatus = IORegistryEntryCreateCFProperties(
                framebuffer, &properties, kCFAllocatorDefault, 0
            )
            guard propertyStatus == KERN_SUCCESS,
                  let dictionary = properties?.takeRetainedValue() as NSDictionary?,
                  dictionary["built-in"] != nil,
                  (dictionary["IOFBDependentIndex"] as? NSNumber)?.intValue == mainUnit else {
                continue
            }
            let display = IODisplayForFramebuffer(framebuffer, 0)
            guard display != 0 else { continue }
            defer { IOObjectRelease(display) }
            return try body(display)
        }
        throw SystemControlError.displayUnavailable
    }

    private func muteAddress(scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
