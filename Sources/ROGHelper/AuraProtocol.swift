import Foundation

struct RGBColor: Equatable, CustomStringConvertible {
    let red: UInt8
    let green: UInt8
    let blue: UInt8

    init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init(hex: String) throws {
        let value = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard value.count == 6, let number = UInt32(value, radix: 16) else {
            throw AuraProtocolError.invalidColor(hex)
        }
        self.init(red: UInt8((number >> 16) & 0xff), green: UInt8((number >> 8) & 0xff), blue: UInt8(number & 0xff))
    }

    init(value: String) throws {
        switch value.lowercased() {
        case "red": self = .red
        case "green": self = .green
        case "blue": self = .blue
        case "yellow": self = .yellow
        case "gold": self = .gold
        case "cyan": self = .cyan
        case "magenta": self = .magenta
        case "white": self = .white
        case "black": self = .black
        default: try self.init(hex: value)
        }
    }

    static let red = RGBColor(red: 0xff, green: 0x00, blue: 0x00)
    static let green = RGBColor(red: 0x00, green: 0xff, blue: 0x00)
    static let blue = RGBColor(red: 0x00, green: 0x00, blue: 0xff)
    static let yellow = RGBColor(red: 0xff, green: 0xff, blue: 0x00)
    static let gold = RGBColor(red: 0xff, green: 0x8c, blue: 0x00)
    static let cyan = RGBColor(red: 0x00, green: 0xff, blue: 0xff)
    static let magenta = RGBColor(red: 0xff, green: 0x00, blue: 0xff)
    static let white = RGBColor(red: 0xff, green: 0xff, blue: 0xff)
    static let black = RGBColor(red: 0x00, green: 0x00, blue: 0x00)

    var description: String { String(format: "#%02x%02x%02x", red, green, blue) }
}

enum AuraEffect: String, CaseIterable, Hashable, Sendable {
    case singleStatic = "single_static"
    case singleBreathing = "single_breathing"
    case singleColorcycle = "single_colorcycle"
    case multiStatic = "multi_static"
    case multiBreathing = "multi_breathing"
    case rainbow

    var displayName: String {
        switch self {
        case .singleStatic, .multiStatic: return "常亮"
        case .singleBreathing, .multiBreathing: return "呼吸"
        case .singleColorcycle: return "颜色循环"
        case .rainbow: return "彩虹"
        }
    }

    var isSingleZone: Bool {
        switch self {
        case .singleStatic, .singleBreathing, .singleColorcycle:
            return true
        case .multiStatic, .multiBreathing, .rainbow:
            return false
        }
    }

    var usesSpeed: Bool {
        self != .singleStatic && self != .multiStatic
    }

    fileprivate var protocolMode: UInt8? {
        switch self {
        case .singleStatic: return 0
        case .singleBreathing: return 1
        case .singleColorcycle: return 2
        case .multiStatic, .multiBreathing, .rainbow: return nil
        }
    }
}

enum AuraProtocolError: LocalizedError, Equatable {
    case invalidColor(String)
    case invalidSpeed
    case invalidColorCount(effect: AuraEffect, expected: Int)
    case reportExceedsDeviceCapacity(report: Int, capacity: Int)

    var errorDescription: String? {
        switch self {
        case .invalidColor(let value): return "无效颜色 \(value)，请使用 RRGGBB 或 #RRGGBB。"
        case .invalidSpeed: return "灯效速度必须是 1、2 或 3。"
        case .invalidColorCount(let effect, let expected): return "\(effect.rawValue) 需要 \(expected) 个颜色。"
        case let .reportExceedsDeviceCapacity(report, capacity):
            return "HID 报告需要 \(report) 字节，但设备最大仅支持 \(capacity) 字节。"
        }
    }
}

struct AuraProtocol {
    static let reportLength = 17
    static let setReportID: UInt8 = 0x5d
    static let brightnessReportID: UInt8 = 0x5a
    static let probeRequest: [UInt8] = [setReportID, 0x05, 0x20, 0x31, 0x00, 0x20]
    static let probePrimers: [[UInt8]] = [
        [setReportID, 0xb9],
        [setReportID] + Array("ASUS Tech.Inc.".utf8)
    ]

    static func brightness(level: Int) -> [UInt8] {
        var report = blank(id: brightnessReportID)
        report[1] = 0xba
        report[2] = 0xc5
        report[3] = 0xc4
        report[4] = UInt8(level)
        return report
    }

    static func initializeKeyboard() -> [UInt8] {
        [brightnessReportID] + Array("ASUS Tech.Inc.".utf8)
    }

    static func paddedFeatureReport(_ report: [UInt8], deviceCapacity: Int) throws -> [UInt8] {
        guard deviceCapacity >= report.count else {
            throw AuraProtocolError.reportExceedsDeviceCapacity(
                report: report.count, capacity: deviceCapacity)
        }
        return report + [UInt8](repeating: 0, count: deviceCapacity - report.count)
    }

    static func effect(_ effect: AuraEffect, colors: [RGBColor] = [], speed: Int = 2) throws -> [[UInt8]] {
        guard (1...3).contains(speed) else { throw AuraProtocolError.invalidSpeed }
        switch effect {
        case .singleStatic, .singleBreathing, .singleColorcycle:
            var report = blank(id: setReportID)
            report[1] = 0xb3
            report[3] = effect.protocolMode!
            // GA503QR is a single-white backlight. G-Helper sends only the
            // red channel for this class and leaves green/blue at zero.
            report[4] = 0xff
            report[7] = speedByte(speed)
            if effect == .singleBreathing {
                report[9] = 1
                report[10] = 0xff
            }
            return [report]
        case .multiStatic, .multiBreathing:
            guard colors.count >= 4 else { throw AuraProtocolError.invalidColorCount(effect: effect, expected: 4) }
            return colors.prefix(4).enumerated().map { index, color in
                var report = blank(id: setReportID)
                report[1] = 0xb3
                report[2] = UInt8(index + 1)
                if effect == .multiBreathing { report[3] = 1 }
                put(color, into: &report, at: 4)
                report[7] = speedByte(speed)
                return report
            }
        case .rainbow:
            return try AuraProtocol.effect(.multiStatic, colors: [.red, .yellow, .cyan, .magenta], speed: 2)
        }
    }

    // G-Helper sends these short command reports for Aura mode changes.
    static let set: [UInt8] = [setReportID, 0xb5, 0x00, 0x00, 0x00]
    static let apply: [UInt8] = [setReportID, 0xb4]

    static func capability(from response: [UInt8]) -> AuraCapability? {
        guard response.count >= 18,
              Array(response.prefix(4)) == Array(probeRequest.prefix(4)) else {
            return nil
        }
        let rawType = response[9]
        let backlightType: AuraBacklightType
        switch rawType {
        case 0x00, 0x04: backlightType = .singleZone
        case 0x02: backlightType = .multiZone
        case 0x03: backlightType = .perKey
        default: backlightType = .unknown
        }
        return AuraCapability(
            backlightType: backlightType,
            rawBacklightType: rawType,
            year: response[10],
            layout: response[12],
            features1: response[13],
            features2: response[14],
            family: response.count > 17 ? response[17] : 0
        )
    }

    static func state(from response: [UInt8]) -> AuraState? {
        guard response.count >= 10, response[0] == setReportID,
              response[1] == 0xb3 || response[1] == 0xb4,
              response[9] == 0 || response[9] == 1 else {
            return nil
        }
        // The report carries breathing's deterministic random-color flag but
        // not a general firmware mode field. This readback is therefore
        // restricted to the two single-zone modes the app exposes.
        let effect: AuraEffect = response[9] == 1 ? .singleBreathing : .singleStatic
        return AuraState(effect: effect, speed: speed(from: response[7]))
    }

    static func brightness(from response: [UInt8]) -> Int? {
        guard response.count >= 5,
              response[0] == brightnessReportID,
              response[1] == 0xba,
              response[2] == 0xc5,
              response[3] == 0xc4 else {
            return nil
        }
        return Int(response[4])
    }

    static func hex(_ report: [UInt8]) -> String {
        report.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private static func blank(id: UInt8, command: UInt8? = nil) -> [UInt8] {
        var report = [UInt8](repeating: 0, count: reportLength)
        report[0] = id
        if let command { report[1] = command }
        return report
    }

    private static func put(_ color: RGBColor, into report: inout [UInt8], at offset: Int) {
        report[offset] = color.red
        report[offset + 1] = color.green
        report[offset + 2] = color.blue
    }

    private static func speedByte(_ speed: Int) -> UInt8 {
        [1: 0xe1, 2: 0xeb, 3: 0xf5][speed]!
    }

    private static func speed(from byte: UInt8) -> Int? {
        [0xe1: 1, 0xeb: 2, 0xf5: 3][byte]
    }

}

enum AuraBacklightType: String, Equatable, Sendable {
    case unknown
    case singleZone
    case multiZone
    case perKey
}

struct AuraCapability: Equatable, Sendable {
    let backlightType: AuraBacklightType
    let rawBacklightType: UInt8
    let year: UInt8
    let layout: UInt8
    let features1: UInt8
    let features2: UInt8
    let family: UInt8

    var hasOneZoneRedEffect: Bool { features2 & 0x10 != 0 }
    var hasRGBWheel: Bool { features2 & 0x08 != 0 }
    var supportsPerKeyMap: Bool { features2 & 0x40 != 0 }

    var supportedEffects: Set<AuraEffect> {
        switch backlightType {
        case .unknown:
            return []
        case .singleZone:
            return [.singleStatic, .singleBreathing]
        case .multiZone, .perKey:
            return [.singleStatic, .singleBreathing, .singleColorcycle,
                    .rainbow]
        }
    }

    var summary: String {
        let type: String
        switch backlightType {
        case .unknown: type = "未知"
        case .singleZone: type = "单区"
        case .multiZone: type = "多区"
        case .perKey: type = "逐键"
        }
        return "\(type)灯效，固件能力 0x\(String(format: "%02x", features2))"
    }
}

struct AuraState: Equatable, Sendable {
    let effect: AuraEffect
    let speed: Int?
}
