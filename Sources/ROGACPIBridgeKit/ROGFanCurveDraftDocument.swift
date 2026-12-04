import Foundation
import CoreFoundation

public enum ROGFanCurveDraftDocumentError: LocalizedError {
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case let .invalid(reason): return "草稿文件未接受：\(reason)"
        }
    }
}

/// A portable local document, never a write request. No request IDs, timestamps,
/// authorization, submission state or calibration results cross this boundary.
public struct ROGFanCurveDraftDocument: Sendable, Equatable {
    public static let maximumBytes = 16_384
    private static let profile = "ga503qr"

    private struct Curve: Codable, Sendable, Equatable {
        let channel: UInt32
        let factoryBytes: [UInt8]
        let temperatures: [UInt8]
        let percentages: [UInt8]
    }

    private struct Envelope: Encodable {
        let format = "rog-helper-fan-draft"
        let version = 1
        let profile = ROGFanCurveDraftDocument.profile
        let mode: UInt32
        let curves: [Curve]
    }

    private let mode: ROGFanCurveMode
    private let curves: [Curve]

    public var curveMode: ROGFanCurveMode { mode }

    public init(drafts: [ROGFanChannel: ROGFanCurveDraft]) throws {
        guard drafts.count == 2, let mode = drafts[.cpu]?.factory.mode else {
            throw ROGFanCurveDraftDocumentError.invalid("需要 CPU/GPU 两路有效草稿")
        }
        self.mode = mode
        curves = try ROGFanChannel.allCases.map { channel in
            guard let draft = drafts[channel], draft.factory.channel == channel,
                  draft.factory.mode == mode else {
                throw ROGFanCurveDraftDocumentError.invalid("两路通道和厂家模式必须匹配")
            }
            var checked = try ROGFanCurveDraft(factory: draft.factory)
            try checked.updatePercentages(draft.percentages.map(Int.init))
            guard checked.bytes == draft.bytes else {
                throw ROGFanCurveDraftDocumentError.invalid("草稿温度网格不匹配")
            }
            return Curve(channel: channel.rawValue, factoryBytes: draft.factory.bytes,
                         temperatures: draft.temperatures, percentages: draft.percentages)
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Envelope(mode: mode.rawValue, curves: curves))
    }

    public init(data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes else {
            throw ROGFanCurveDraftDocumentError.invalid("文件为空或超过 16 KiB")
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(root.keys) == Set(["format", "version", "profile", "mode", "curves"]),
              root["format"] as? String == "rog-helper-fan-draft",
              Self.integer(root["version"], maximum: 1) == 1,
              root["profile"] as? String == Self.profile,
              let rawMode = Self.integer(root["mode"], maximum: 2),
              let mode = ROGFanCurveMode(rawValue: UInt32(rawMode)),
              let rows = root["curves"] as? [[String: Any]], rows.count == 2 else {
            throw ROGFanCurveDraftDocumentError.invalid("格式、版本、机型、模式或两路结构无效")
        }
        self.mode = mode
        curves = try rows.map { row in
            guard Set(row.keys) == Set(["channel", "factoryBytes", "temperatures", "percentages"]),
                  let channel = Self.integer(row["channel"], maximum: 1) else {
                throw ROGFanCurveDraftDocumentError.invalid("通道或字段无效；不接受授权、请求编号等额外字段")
            }
            return Curve(channel: UInt32(channel),
                         factoryBytes: try Self.bytes(row["factoryBytes"], count: 16),
                         temperatures: try Self.bytes(row["temperatures"], count: 8),
                         percentages: try Self.bytes(row["percentages"], count: 8))
        }
        guard Set(curves.map(\.channel)) == Set([UInt32(0), UInt32(1)]) else {
            throw ROGFanCurveDraftDocumentError.invalid("CPU/GPU 通道不能重复或缺失")
        }
        // Validate even an unopened file's offline constraints using synthetic
        // identity zero. Only rebasedDrafts can bind it to caller-owned snapshots.
        for curve in curves {
            _ = try Self.rebase(curve, onto: ROGFactoryFanCurve(
                channel: ROGFanChannel(rawValue: curve.channel)!, mode: mode,
                bytes: curve.factoryBytes, requestID: 0, sampledAt: .distantPast))
        }
    }

    /// Preserve current snapshot identity, never resurrect the file's old one.
    /// This does not assert snapshot freshness; App and helper gates still do so.
    public func rebasedDrafts(factoryCurves: [ROGFanChannel: ROGFactoryFanCurve]) throws
        -> [ROGFanChannel: ROGFanCurveDraft] {
        var result: [ROGFanChannel: ROGFanCurveDraft] = [:]
        for curve in curves {
            let channel = ROGFanChannel(rawValue: curve.channel)!
            guard let factory = factoryCurves[channel], factory.channel == channel,
                  factory.mode == mode else {
                throw ROGFanCurveDraftDocumentError.invalid("请读取相同模式的两路厂家曲线并重新打开编辑器")
            }
            result[channel] = try Self.rebase(curve, onto: factory)
        }
        return result
    }

    private static func rebase(_ curve: Curve, onto factory: ROGFactoryFanCurve) throws -> ROGFanCurveDraft {
        guard factory.bytes == curve.factoryBytes else {
            throw ROGFanCurveDraftDocumentError.invalid("文件与当前厂家数据不一致，不会自动迁移或降低厂家下限")
        }
        var draft = try ROGFanCurveDraft(factory: factory)
        guard draft.temperatures == curve.temperatures else {
            throw ROGFanCurveDraftDocumentError.invalid("文件温度网格与当前展开规则不一致")
        }
        try draft.updatePercentages(curve.percentages.map(Int.init))
        return draft
    }

    private static func integer(_ value: Any?, maximum: UInt64) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              ["c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"].contains(String(cString: number.objCType)),
              number.doubleValue >= 0, number.uint64Value <= maximum else { return nil }
        return number.uint64Value
    }

    private static func bytes(_ value: Any?, count: Int) throws -> [UInt8] {
        guard let values = value as? [Any], values.count == count else {
            throw ROGFanCurveDraftDocumentError.invalid("曲线数组长度无效")
        }
        return try values.map {
            guard let integer = integer($0, maximum: 255) else {
                throw ROGFanCurveDraftDocumentError.invalid("只接受 0…255 的整数，不接受布尔、负数或小数")
            }
            return UInt8(integer)
        }
    }
}
