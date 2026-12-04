import Foundation

public enum ROGFanCurveDraftError: LocalizedError, Equatable {
    case invalidBaseline(String)
    case invalidPercentages(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidBaseline(detail): return "不能生成草稿：\(detail)"
        case let .invalidPercentages(detail): return "草稿检查未通过：\(detail)"
        }
    }
}

/// An explicitly generated, in-memory draft. This is NOT a write request or a
/// hardware safety assessment. In particular, firmware interpolation is unknown.
public struct ROGFanCurveDraft: Sendable, Equatable {
    /// Preserve the complete source identity and raw bytes, including duplicates.
    public let factory: ROGFactoryFanCurve
    public let temperatures: [UInt8]
    public private(set) var percentages: [UInt8]

    public init(factory: ROGFactoryFanCurve) throws {
        let raw = factory.temperatures.map(Int.init)
        guard raw.allSatisfy({ (0...100).contains($0) }),
              zip(raw, raw.dropFirst()).allSatisfy({ $0 <= $1 }) else {
            throw ROGFanCurveDraftError.invalidBaseline("厂家温度需在 0…100 °C 内且单调不降；不会自动修复倒序点")
        }
        let duties = factory.percentages
        guard duties.contains(where: { $0 > 0 }),
              zip(duties, duties.dropFirst()).allSatisfy({ $0 <= $1 }) else {
            throw ROGFanCurveDraftError.invalidBaseline("厂家百分比需单调不降且不能全为零")
        }

        // Keep the last point fixed. Unroll duplicates backwards, moving points
        // only to lower temperatures, never delaying a corresponding duty point.
        // Do not copy G-Helper's higher-temperature expansion or add a 0% point.
        var grid = raw
        for index in stride(from: 6, through: 0, by: -1) {
            grid[index] = min(grid[index], grid[index + 1] - 1)
        }
        guard grid.allSatisfy({ $0 >= 0 }) else {
            throw ROGFanCurveDraftError.invalidBaseline("低温端没有足够空间展开 8 个不同温度点")
        }
        self.factory = factory
        temperatures = grid.map(UInt8.init)
        percentages = duties
    }

    public var bytes: [UInt8] { temperatures + percentages }
    /// Never infer authorization from a successfully constructed draft.
    public var writeEnabled: Bool { false }

    /// The explicit point-by-point transformation, shown before any editing.
    public var temperatureChanges: [String] {
        (0..<8).compactMap { index in
            let original = factory.temperatures[index]
            let adjusted = temperatures[index]
            return original == adjusted ? nil : "点 \(index + 1)：\(original) → \(adjusted) °C"
        }
    }

    /// Atomic local update: reject invalid input without changing the last
    /// accepted draft. Temperature editing/lowering duties are not enabled yet.
    public mutating func updatePercentages(_ values: [Int]) throws {
        guard values.count == 8, values.allSatisfy({ (0...100).contains($0) }) else {
            throw ROGFanCurveDraftError.invalidPercentages("必须提供 8 个 0…100 的整数百分比")
        }
        guard zip(values, values.dropFirst()).allSatisfy({ $0 <= $1 }) else {
            throw ROGFanCurveDraftError.invalidPercentages("百分比必须单调不降")
        }
        guard zip(values, factory.percentages).allSatisfy({ $0 >= Int($1) }) else {
            throw ROGFanCurveDraftError.invalidPercentages("第一版不得低于各对应厂家点的百分比")
        }
        percentages = values.map(UInt8.init)
    }
}
