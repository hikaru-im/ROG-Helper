import Foundation
import Darwin
import IOKit.hid

struct HIDDeviceInfo: CustomStringConvertible, Sendable {
    let vendorID: Int
    let productID: Int
    let usagePage: Int
    let usage: Int
    let product: String

    var description: String {
        let name = product.isEmpty ? "(unknown)" : product
        return String(format: "%@ — VID:PID %04x:%04x usage %04x:%04x", name, vendorID, productID, usagePage, usage)
    }
}

enum HIDControllerError: LocalizedError {
    case deviceNotFound(String)
    case unsupportedReport
    case unsupportedLighting(String)
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .deviceNotFound(let device): return "未找到 \(device) 的键盘 HID。"
        case .unsupportedReport: return "设备未返回已知的键盘灯报告格式。"
        case .unsupportedLighting(let message): return message
        case .operationFailed(let message): return message
        }
    }
}

final class HIDController: ROGService {
    private let profile: ROGDeviceProfile
    private let locator: HIDDeviceLocator
    private let transport = HIDFeatureTransport()
    private let stateSuite = "com.hikaru.rog-helper.state"
    private var brightnessDevicesInitialized = false
    private var cachedAuraCapability: AuraCapability?
    private var auraEffectsInitialized = false

    init(profile: ROGDeviceProfile = GA503QRProfile.profile) {
        self.profile = profile
        locator = HIDDeviceLocator()
    }

    func devices() -> [HIDDeviceInfo] {
        locator.allDevices().map { locator.info(for: $0) }.sorted { $0.description < $1.description }
    }

    func keyboardState() throws -> KeyboardState {
        guard let device = targetDevice() else { throw HIDControllerError.deviceNotFound(profile.displayName) }
        // Status reads must not probe: AuraProbe replaces the feature-report
        // buffer with its capability response. Probe only on the first write.
        let brightnessReport = readAuraState(device: device)
        let effectReport = readAuraEffectState(device: device)
        let auraState = effectReport.flatMap(AuraProtocol.state(from:))
        return KeyboardState(
            device: locator.info(for: device),
            lastWrittenBrightness: lastWrittenBrightness,
            reportByteCount: brightnessReport?.count,
            hasAuraHeader: brightnessReport != nil || effectReport != nil,
            reportedBrightness: brightnessReport.flatMap(AuraProtocol.brightness(from:)),
            reportedEffect: auraState?.effect,
            reportedEffectSpeed: auraState?.speed,
            lastConfirmedEffect: lastConfirmedEffect,
            lastConfirmedEffectSpeed: lastConfirmedEffectSpeed,
            auraCapability: cachedAuraCapability
        )
    }

    func keyboardBacklightStatus() throws -> String {
        let capability = profile.capabilities.keyboard
        let range = "\(capability.brightnessLevels.lowerBound)-\(capability.brightnessLevels.upperBound)"
        let writeDescription = capability.canWriteBrightness ? "亮度可写" : "亮度不可写"
        let state = try keyboardState()
        let info = state.device
        let brightness = state.reportedBrightness.map { "当前亮度 level=\($0)（\(range)）" }
            ?? state.lastWrittenBrightness.map { "最近设置 level=\($0)（\(range)）" }
            ?? "当前亮度未返回"
        let effect = (state.reportedEffect ?? state.lastConfirmedEffect).map { effect in
            let prefix = state.reportedEffect == nil ? "上次固件确认灯效" : "当前灯效"
            let speed = state.reportedEffectSpeed ?? state.lastConfirmedEffectSpeed
            return "\(prefix) \(effect.displayName)" + (speed.map { "，速度 \($0)/3" } ?? "")
        } ?? "当前灯效模式未返回"
        let firmware = state.auraCapability.map { "；\($0.summary)" } ?? ""
        return "已连接 \(info.description)；键盘背光：\(capability.backlight.displayName)；\(brightness)；\(effect)；\(writeDescription)\(firmware)。"
    }

    func keyboardReportDump() throws -> String {
        guard !targetDevices().isEmpty else { throw HIDControllerError.deviceNotFound(profile.displayName) }
        let requests: [(id: CFIndex, length: Int)] = [
            (CFIndex(brightnessReportID), AuraProtocol.reportLength),
            (0, AuraProtocol.reportLength),
            (CFIndex(AuraProtocol.setReportID), AuraProtocol.reportLength),
            (CFIndex(brightnessReportID), 64),
            (0, 64),
            (CFIndex(AuraProtocol.setReportID), 64)
        ]
        return targetDevices().sorted { auraScore($0) < auraScore($1) }.map { device in
            let reports = requests.map { request in
                let result = transport.getFeatureReport(device: device, id: request.id, length: request.length)
                guard result.result == kIOReturnSuccess else {
                    return String(format: "id=0x%02lx length=%d -> IOReturn=0x%08x", request.id, request.length, result.result)
                }
                return String(format: "id=0x%02lx length=%d -> returned=%d: %@", request.id, request.length, result.actualLength, AuraProtocol.hex(result.report))
            }.joined(separator: "\n    ")
            return "\(locator.info(for: device).description)\n    \(reports)"
        }.joined(separator: "\n")
    }

    func setKeyboardBacklight(level: Int, write: Bool) throws {
        let capability = profile.capabilities.keyboard
        guard capability.brightnessLevels.contains(level) else {
            throw HIDControllerError.operationFailed("亮度范围为 \(capability.brightnessLevels.lowerBound)-\(capability.brightnessLevels.upperBound)。")
        }
        guard capability.canWriteBrightness || !write else {
            throw HIDControllerError.unsupportedLighting("本机键盘背光不支持写入。")
        }
        let report = AuraProtocol.brightness(level: level)
        guard write else { return }
        let devices = brightnessDevices()
        guard !devices.isEmpty else { throw HIDControllerError.deviceNotFound(profile.displayName) }

        if !brightnessDevicesInitialized {
            for device in devices {
                try writeFeatureReport(device: device, report: AuraProtocol.initializeKeyboard())
            }
            brightnessDevicesInitialized = true
        }

        var successfulWrites = 0
        var firstFailure: Error?
        var verificationDevice: IOHIDDevice?
        for device in devices {
            do {
                try writeFeatureReport(device: device, report: report)
                successfulWrites += 1
                if verificationDevice == nil { verificationDevice = device }
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        guard successfulWrites > 0, let verificationDevice else {
            throw firstFailure ?? HIDControllerError.operationFailed("键盘灯 HID 写入失败。")
        }
        usleep(20_000)
        guard let submitted = readAuraState(device: verificationDevice).flatMap(AuraProtocol.brightness(from:)) else {
            throw HIDControllerError.operationFailed("亮度已发送，但固件没有返回当前等级。")
        }
        guard submitted == level else {
            throw HIDControllerError.operationFailed(
                "亮度写入后固件回读为 \(submitted)，不是 \(level)。")
        }
        UserDefaults(suiteName: stateSuite)?.set(level, forKey: "lastKeyboardBrightness")
    }

    func setKeyboardEffect(_ effect: AuraEffect, colors: [RGBColor], speed: Int, write: Bool) throws -> [[UInt8]] {
        guard profile.capabilities.keyboard.effects.contains(effect) else {
            throw HIDControllerError.unsupportedLighting("本机 \(profile.displayName) 不支持\(effect.displayName)灯效。")
        }
        let reports = try AuraProtocol.effect(effect, colors: colors, speed: speed)
        let sequence = reports + [AuraProtocol.set, AuraProtocol.apply]
        guard write else { return sequence }
        guard let device = targetDevice() else { throw HIDControllerError.deviceNotFound(profile.displayName) }
        if !auraEffectsInitialized { _ = try auraCapability(device: device) }
        let devices = effectDevices()
        guard !devices.isEmpty else { throw HIDControllerError.deviceNotFound(profile.displayName) }
        for target in devices {
            for report in sequence { try writeOutputReport(device: target, report: report) }
        }
        usleep(20_000)
        guard let submitted = readAuraEffectState(device: device).flatMap(AuraProtocol.state(from:)) else {
            throw HIDControllerError.operationFailed("灯效已发送，但固件没有返回当前模式。")
        }
        let speedMatches = !effect.usesSpeed || submitted.speed == speed
        guard submitted.effect == effect, speedMatches else {
            let reportedSpeed = submitted.speed.map { "，速度 \($0)/3" } ?? "，速度未返回"
            throw HIDControllerError.operationFailed(
                "灯效写入后固件回读为\(submitted.effect.displayName)\(reportedSpeed)，不是\(effect.displayName) · \(speed)/3。")
        }
        UserDefaults(suiteName: stateSuite)?.set(effect.rawValue, forKey: "lastKeyboardEffect")
        UserDefaults(suiteName: stateSuite)?.set(speed, forKey: "lastKeyboardEffectSpeed")
        return sequence
    }

    private func targetDevice() -> IOHIDDevice? {
        targetDevices().sorted { auraScore($0) < auraScore($1) }.first
    }

    private func targetDevices() -> [IOHIDDevice] {
        locator.matching(profile)
    }

    private func auraScore(_ device: IOHIDDevice) -> Int {
        switch locator.usagePage(of: device) {
        case 0xff31 where locator.usage(of: device) == 0x0076: return 0
        case 0xff31: return 1
        case 0xff82: return 2
        default: return 2
        }
    }

    /// G-Helper writes `0x5a` feature reports to every ASUS interface whose
    /// descriptor exposes that report. On GA503QR that is the `ff31:0076`
    /// interface with a 64-byte feature report, not the unrelated `ff82`
    /// interface selected by the old implementation.
    private func brightnessDevices() -> [IOHIDDevice] {
        let candidates = targetDevices().filter {
            locator.featureReportLength(of: $0) >= AuraProtocol.reportLength
        }
        let auraInput = candidates.filter {
            locator.usagePage(of: $0) == 0xff31 &&
            locator.usage(of: $0) == 0x0076
        }
        return auraInput.isEmpty ? candidates.sorted { auraScore($0) < auraScore($1) } : auraInput
    }

    private func effectDevices() -> [IOHIDDevice] {
        let auraInput = targetDevices().filter {
            locator.usagePage(of: $0) == 0xff31 &&
            locator.usage(of: $0) == 0x0076
        }
        return auraInput.isEmpty ? brightnessDevices() : auraInput
    }

    private var brightnessReportID: UInt8 {
        if case let .hidFeature(reportID) = profile.backends.keyboardBacklight {
            return reportID
        }
        return AuraProtocol.brightnessReportID
    }

    private func writeFeatureReport(device: IOHIDDevice, report: [UInt8]) throws {
        let capacity = locator.featureReportLength(of: device)
        let payload = try AuraProtocol.paddedFeatureReport(report, deviceCapacity: capacity)
        let result = transport.setFeatureReport(device: device, report: payload)
        guard result == kIOReturnSuccess else {
            throw HIDControllerError.operationFailed(String(format: "HID Feature Report 写入失败 (0x%08x)。", result))
        }
    }

    private func writeOutputReport(device: IOHIDDevice, report: [UInt8]) throws {
        let result = transport.setOutputReport(device: device, report: report)
        guard result == kIOReturnSuccess else {
            throw HIDControllerError.operationFailed(String(format: "HID Output Report 写入失败 (0x%08x)。", result))
        }
    }

    private var lastWrittenBrightness: Int? {
        guard let value = UserDefaults(suiteName: stateSuite)?.object(forKey: "lastKeyboardBrightness") as? NSNumber else { return nil }
        let level = value.intValue
        return profile.capabilities.keyboard.brightnessLevels.contains(level) ? level : nil
    }

    private var lastConfirmedEffect: AuraEffect? {
        guard let raw = UserDefaults(suiteName: stateSuite)?.string(forKey: "lastKeyboardEffect"),
              let effect = AuraEffect(rawValue: raw),
              profile.capabilities.keyboard.effects.contains(effect) else {
            return nil
        }
        return effect
    }

    private var lastConfirmedEffectSpeed: Int? {
        guard let value = UserDefaults(suiteName: stateSuite)?.object(forKey: "lastKeyboardEffectSpeed") as? NSNumber else {
            return nil
        }
        let speed = value.intValue
        return (1...3).contains(speed) ? speed : nil
    }

    private func readAuraState(device: IOHIDDevice) -> [UInt8]? {
        // GA503 responds with a 32-byte 5a ba c5 c4 state report. The report is
        // returned only when a sufficiently large receive buffer is supplied.
        let candidates = [
            transport.getFeatureReport(device: device, id: CFIndex(brightnessReportID), length: 64),
            transport.getFeatureReport(device: device, id: 0, length: 64)
        ]
        for candidate in candidates where candidate.result == kIOReturnSuccess {
            guard candidate.report.count >= 2 else { continue }
            // Keep unknown successful responses visible to diagnostics. Firmware
            // revisions may use a different state header while retaining the
            // same transport.
            return candidate.report
        }
        return nil
    }

    private func readAuraEffectState(device: IOHIDDevice) -> [UInt8]? {
        let result = transport.getFeatureReport(
            device: device, id: CFIndex(AuraProtocol.setReportID), length: 64)
        guard result.result == kIOReturnSuccess, !result.report.isEmpty else { return nil }
        return result.report
    }

    private func auraCapability(device: IOHIDDevice) throws -> AuraCapability? {
        if let cachedAuraCapability { return cachedAuraCapability }
        for primer in AuraProtocol.probePrimers {
            try writeOutputReport(device: device, report: primer)
        }
        try writeOutputReport(device: device, report: AuraProtocol.probeRequest)
        usleep(20_000)
        let result = transport.getFeatureReport(
            device: device, id: CFIndex(AuraProtocol.setReportID), length: 64)
        guard result.result == kIOReturnSuccess,
              let capability = AuraProtocol.capability(from: result.report) else {
            return nil
        }
        cachedAuraCapability = capability
        auraEffectsInitialized = true
        return capability
    }

}
