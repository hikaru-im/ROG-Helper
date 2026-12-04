import Foundation

enum PerformanceMode: Int, CaseIterable, Hashable {
    case balanced = 0
    case turbo = 1
    case silent = 2

    var name: String {
        switch self {
        case .balanced: return "Balanced"
        case .turbo: return "Turbo"
        case .silent: return "Silent"
        }
    }

    var displayName: String {
        switch self {
        case .balanced: return "均衡"
        case .turbo: return "增强"
        case .silent: return "静音"
        }
    }
}

enum FanChannel: UInt32, CaseIterable, Hashable {
    case cpu = 0x00110024
    case gpu = 0x00110025
}

struct DeviceMatch {
    let vendorID: Int
    let productID: Int
    let productName: String?
}

enum BackendDescriptor {
    case hidFeature(reportID: UInt8)
    case hidInput(eventCode: UInt32)
    case hidInputReports(usagePage: Int, usage: Int, reportID: UInt8)
    case acpi(method: UInt32)
    case unavailable
}

struct BackendMap {
    let keyboardBacklight: BackendDescriptor
    let performance: BackendDescriptor
    let fan: [FanChannel: BackendDescriptor]
    let touchpad: BackendDescriptor
    let shortcuts: BackendDescriptor
}

struct ROGDeviceProfile {
    let id: String
    let displayName: String
    let match: DeviceMatch
    let capabilities: DeviceCapabilities
    let backends: BackendMap
}

/// Hardware map extracted from the GA503QR DSDT and kept separate from HID code.
/// The actual ACPI transport is intentionally not enabled until return values are
/// validated on Tahoe; this prevents accidental writes into the existing GATR5 path.
struct GA503QRProfile {
    static let vendorID = 0x0b05
    static let keyboardProductID = 0x19b6
    // ASUS lists GA503QR as "Backlit Chiclet Keyboard Single Light". The
    // 0x5d Aura transport exposes white static and breathing modes.
    static let keyboardBacklightKind = KeyboardBacklightKind.singleWhite
    static let performanceMethod: UInt32 = 0x00120075
    static let touchpadEvent: UInt32 = 0x6b
    static let fanReadMethods: [FanChannel: UInt32] = [
        .cpu: 0x00110013,
        .gpu: 0x00110014
    ]

    static let profile = ROGDeviceProfile(
        id: "ga503qr",
        displayName: "ASUS ROG Zephyrus G15 GA503QR",
        match: DeviceMatch(vendorID: vendorID, productID: keyboardProductID, productName: "N-KEY Device"),
        capabilities: DeviceCapabilities(
            keyboard: KeyboardCapabilities(
                backlight: keyboardBacklightKind,
                brightnessLevels: 0...3,
                canReadBrightness: true,
                canWriteBrightness: true,
                effects: [.singleStatic, .singleBreathing]
            ),
            performance: PerformanceCapabilities(modes: PerformanceMode.allCases, state: .experimental),
            fan: FanCapabilities(channels: [
                .cpu: .experimental,
                .gpu: .experimental
            ]),
            touchpad: TouchpadCapabilities(toggle: .experimental),
            shortcuts: ShortcutCapabilities(
                state: .verified,
                eventNames: [
                    56: "ROG 键",
                    16: "Fn + F7 / 屏幕亮度降低",
                    32: "Fn + F8 / 屏幕亮度增加",
                    108: "Fn + F11 / 休眠",
                    107: "Fn + F10 / 触控板",
                    174: "Fn + F5 / 性能模式",
                    179: "Fn + F4",
                    124: "关闭麦克风按键",
                    136: "Fn + F12 / 飞行模式",
                    196: "Fn + F3 / 键盘灯增加",
                    197: "Fn + F2 / 键盘灯降低"
                ],
                actions: [
                    56: .customRog,
                    16: .adjustDisplayBrightness(delta: -1),
                    32: .adjustDisplayBrightness(delta: 1),
                    108: .sleep,
                    107: .toggleTouchpad,
                    174: .cyclePerformanceMode,
                    179: .customFnF4,
                    124: .toggleMicrophoneMute,
                    136: .toggleAirplane,
                    196: .adjustBrightness(delta: 1),
                    197: .adjustBrightness(delta: -1)
                ]
            )
        ),
        backends: BackendMap(
            keyboardBacklight: .hidFeature(reportID: AuraProtocol.brightnessReportID),
            performance: .acpi(method: performanceMethod),
            fan: fanReadMethods.mapValues { .acpi(method: $0) },
            touchpad: .hidInput(eventCode: touchpadEvent),
            shortcuts: .hidInputReports(usagePage: 0xff31, usage: 0x76,
                                        reportID: ROGShortcutEventDecoder.inputReportID)
        )
    )
}
