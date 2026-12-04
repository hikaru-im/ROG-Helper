import Foundation
import ROGBridgeProtocol

/// Raw values match thermal modes; only the C encoder swaps factory selectors.
public enum ROGFanCurveMode: UInt32, CaseIterable, Sendable {
    case balanced = 0
    case turbo = 1
    case silent = 2
}

/// The factory preset for an explicitly selected mode, never live curve readback.
public struct ROGFactoryFanCurve: Sendable, Equatable {
    public let channel: ROGFanChannel
    public let mode: ROGFanCurveMode
    public let bytes: [UInt8]
    public let requestID: UInt64
    public let sampledAt: Date

    public init(channel: ROGFanChannel, mode: ROGFanCurveMode, bytes: [UInt8],
                requestID: UInt64, sampledAt: Date) throws {
        guard bytes.count == Int(ROG_ACPI_FAN_CURVE_SIZE), !bytes.allSatisfy({ $0 == 0 }),
              bytes.suffix(8).allSatisfy({ $0 <= 100 }) else {
            throw ROGACPIBridgeError.invalidFanCurve("长度、全零内容或百分比字段无效", requestID: requestID)
        }
        self.channel = channel
        self.mode = mode
        self.bytes = bytes
        self.requestID = requestID
        self.sampledAt = sampledAt
    }

    public var temperatures: [UInt8] { Array(bytes.prefix(8)) }
    public var percentages: [UInt8] { Array(bytes.suffix(8)) }

    /// Preserve questionable firmware data for inspection; never auto-fix it.
    public var reviewWarnings: [String] {
        var warnings: [String] = []
        if !zip(temperatures, temperatures.dropFirst()).allSatisfy({ $0 < $1 }) {
            warnings.append("厂家温度点未严格递增，原值保留；编辑前需显式转换为离线草稿")
        }
        if !zip(percentages, percentages.dropFirst()).allSatisfy({ $0 <= $1 }) {
            warnings.append("厂家百分比并非单调递增，不可作为写入基线")
        }
        if percentages.allSatisfy({ $0 == 0 }) {
            warnings.append("厂家百分比全为零，不能据此认定停转策略安全")
        }
        return warnings
    }
}

/// Offline checks only. Passing these checks never authorizes a firmware write.
/// Keep the factory temperature grid and do not reduce any factory duty point;
/// arbitrary grids/interpolation and device-specific thermal limits are pending.
public struct ROGFanCurveDraftReview: Sendable, Equatable {
    public let issues: [String]
    public var passesOfflineChecks: Bool { issues.isEmpty }
    public var writeEnabled: Bool { false }

    public init(candidate: [UInt8], factory: ROGFactoryFanCurve) {
        var issues = factory.reviewWarnings
        guard candidate.count == 16 else {
            self.issues = issues + ["草稿必须恰好为 8 个温度点和 8 个百分比"]
            return
        }
        if Array(candidate.prefix(8)) != factory.temperatures {
            issues.append("第一版草稿不得改变厂家温度点")
        }
        let duties = Array(candidate.suffix(8))
        if duties.contains(where: { $0 > 100 }) { issues.append("百分比必须在 0…100 内") }
        if !zip(duties, duties.dropFirst()).allSatisfy({ $0 <= $1 }) {
            issues.append("百分比必须单调不降")
        }
        if !zip(duties, factory.percentages).allSatisfy({ $0 >= $1 }) {
            issues.append("草稿不得低于相同温度点的厂家百分比")
        }
        self.issues = issues
    }
}
