import Foundation

enum KeyboardBacklightKind: String {
    case singleWhite
    case rgb

    var supportsRGB: Bool {
        self == .rgb
    }

    var displayName: String {
        switch self {
        case .singleWhite: return "单色白光"
        case .rgb: return "RGB"
        }
    }
}

enum SupportState: String {
    case unsupported
    case planned
    case experimental
    case verified

    var allowsWrite: Bool {
        self == .verified
    }

    var displayName: String {
        switch self {
        case .unsupported: return "不支持"
        case .planned: return "计划中"
        case .experimental: return "待验证"
        case .verified: return "已验证"
        }
    }
}

struct KeyboardCapabilities {
    let backlight: KeyboardBacklightKind
    let brightnessLevels: ClosedRange<Int>
    let canReadBrightness: Bool
    let canWriteBrightness: Bool
    let effects: Set<AuraEffect>

    var supportsRGB: Bool {
        backlight.supportsRGB && !effects.isEmpty
    }
}

struct PerformanceCapabilities {
    let modes: [PerformanceMode]
    let state: SupportState
}

struct FanCapabilities {
    let channels: [FanChannel: SupportState]
}

struct TouchpadCapabilities {
    let toggle: SupportState
}

/// A decoded Fn event can be observed before its hardware action is trusted.
/// Keep the action in the device profile so protocol-specific event numbers do
/// not leak into the app model. Actions that are not implemented by the
/// current macOS backend remain inert in ROGAppModel.
enum ShortcutAction: Hashable, Sendable {
    case monitorOnly
    case adjustBrightness(delta: Int)
    case adjustDisplayBrightness(delta: Int)
    case cyclePerformanceMode
    case toggleTouchpad
    case sleep
    case toggleAirplane
    case toggleMicrophoneMute
    case customFnF4
    case customRog
    case customM3
}

struct ShortcutCapabilities {
    let state: SupportState
    let eventNames: [UInt8: String]
    let actions: [UInt8: ShortcutAction]

    init(state: SupportState, eventNames: [UInt8: String] = [:], actions: [UInt8: ShortcutAction] = [:]) {
        self.state = state
        self.eventNames = eventNames
        self.actions = actions
    }
}

struct DeviceCapabilities {
    let keyboard: KeyboardCapabilities
    let performance: PerformanceCapabilities
    let fan: FanCapabilities
    let touchpad: TouchpadCapabilities
    let shortcuts: ShortcutCapabilities
}
