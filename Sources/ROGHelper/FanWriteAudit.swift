import Foundation
import ROGACPIBridgeKit

enum ROGFanWriteAuditError: LocalizedError {
    case persistence(String)

    var errorDescription: String? {
        switch self {
        case let .persistence(detail):
            return "无法持久化风扇写入状态：\(detail)。为避免重启后丢失风险记录，本次请求未发送"
        }
    }
}

struct ROGFanWriteAuditEntry: Codable, Equatable {
    enum State: String, Codable {
        case dispatched
        case submitted
        case uncertain
    }

    let channel: UInt32
    let sourceMode: UInt32
    let factoryRequestID: UInt64
    var requestID: UInt64?
    var state: State
    var updatedAt: Date
    var detail: String?

    var fanChannel: ROGFanChannel? { ROGFanChannel(rawValue: channel) }
}

struct ROGFanRestoreAuditEntry: Codable, Equatable {
    enum State: String, Codable {
        case dispatched
        case submitted
        case uncertain
    }

    let mode: Int
    var state: State
    let updatedAt: Date
    let detail: String?
}

/// Writes an unresolved-intent record before hardware dispatch. A crash or
/// force quit can therefore never make a curve submission look like it never
/// happened. The file is deliberately small and fail-closed.
@MainActor
final class ROGFanWriteAuditStore {
    private struct Envelope: Codable {
        var version = 1
        var outstanding: [ROGFanWriteAuditEntry] = []
        var lastRestore: ROGFanRestoreAuditEntry?
    }

    static let standard: ROGFanWriteAuditStore = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return ROGFanWriteAuditStore(fileURL: base
            .appendingPathComponent("ROG-Helper", isDirectory: true)
            .appendingPathComponent("fan-write-audit.json"))
    }()

    /// Explicitly disabled for focused unit tests and diagnostics that never
    /// dispatch a fan write.
    static var disabled: ROGFanWriteAuditStore { ROGFanWriteAuditStore(fileURL: nil) }

    private let fileURL: URL?
    private var envelope: Envelope
    private(set) var loadError: String?

    init(fileURL: URL?) {
        self.fileURL = fileURL
        envelope = Envelope()
        guard let fileURL else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(Envelope.self, from: data)
            guard decoded.version == 1 else {
                throw ROGFanWriteAuditError.persistence("不支持的状态文件版本 \(decoded.version)")
            }
            let known = Set(ROGFanChannel.allCases.map(\.rawValue))
            let uniqueChannels = Set(decoded.outstanding.map(\.channel))
            guard decoded.outstanding.count <= 2,
                  uniqueChannels.count == decoded.outstanding.count,
                  decoded.outstanding.allSatisfy({ known.contains($0.channel) }),
                  decoded.lastRestore.map({ PerformanceMode(rawValue: $0.mode) != nil }) ?? true else {
                throw ROGFanWriteAuditError.persistence("状态文件内容不合法")
            }
            envelope = decoded
        } catch {
            loadError = error.localizedDescription
        }
    }

    var outstanding: [ROGFanWriteAuditEntry] { envelope.outstanding }
    var lastRestore: ROGFanRestoreAuditEntry? { envelope.lastRestore }

    /// A corrupt/unreadable file remains a hazard rather than silently opening
    /// the write gate.
    var hasUnresolvedWrite: Bool {
        loadError != nil
            || !envelope.outstanding.isEmpty
            || envelope.lastRestore?.state != .submitted && envelope.lastRestore != nil
    }

    /// Automatic startup/wake restore is fail-closed for an unreadable journal,
    /// an uncertain previous write, or an unfinished mode restore. An ordinary
    /// submitted custom curve is a saved policy and may be replayed.
    var blocksAutomaticRestore: Bool {
        loadError != nil
            || envelope.outstanding.contains { $0.state != .submitted }
            || (envelope.lastRestore != nil && envelope.lastRestore?.state != .submitted)
    }

    var unresolvedSummary: String? {
        if let loadError {
            return "上次风扇写入状态无法读取（\(loadError)）；为避免错误地重新开放写入，需先执行显式厂家恢复"
        }
        if !envelope.outstanding.isEmpty {
            let channels = envelope.outstanding.compactMap(\.fanChannel)
                .map { $0 == .cpu ? "CPU" : "GPU" }
                .joined(separator: "、")
            return "上次运行有\(channels)自定义曲线写入记录；切换性能模式即回到厂家曲线"
        }
        switch envelope.lastRestore?.state {
        case .dispatched:
            return "上次厂家控制恢复请求已派发但结果未知；须重新显式选择档位"
        case .uncertain:
            return "上次厂家控制恢复结果不确定；须重新显式选择档位"
        case .submitted, .none:
            return nil
        }
    }

    func beginWrite(_ request: ROGFanCurveWriteRequest, at date: Date) throws {
        try beginWrites([request], at: date)
    }

    /// A CPU/GPU batch is recorded in one file replacement before either
    /// request is dispatched.
    func beginWrites(_ requests: [ROGFanCurveWriteRequest], at date: Date) throws {
        guard loadError == nil else {
            throw ROGFanWriteAuditError.persistence(loadError ?? "状态不可读取")
        }
        guard !requests.isEmpty else {
            throw ROGFanWriteAuditError.persistence("没有可记录的写入意图")
        }
        let channels = requests.map(\.channel.rawValue)
        guard Set(channels).count == channels.count else {
            throw ROGFanWriteAuditError.persistence("写入意图包含重复风扇通道")
        }
        var next = envelope
        for request in requests {
            next.outstanding.removeAll { $0.channel == request.channel.rawValue }
            next.outstanding.append(ROGFanWriteAuditEntry(
                channel: request.channel.rawValue,
                sourceMode: request.sourceMode.rawValue,
                factoryRequestID: request.factoryRequestID,
                requestID: nil,
                state: .dispatched,
                updatedAt: date,
                detail: nil
            ))
        }
        try persist(next)
    }

    func recordSubmission(_ submission: ROGFanCurveSubmission) throws {
        // The unresolved record is already on disk. A later metadata write can
        // fail without reopening the gate, but it must remain truthful.
        var next = envelope
        guard let index = next.outstanding.firstIndex(where: {
            $0.channel == submission.request.channel.rawValue
                && $0.factoryRequestID == submission.request.factoryRequestID
        }) else { return }
        next.outstanding[index].state = .submitted
        next.outstanding[index].requestID = submission.requestID
        next.outstanding[index].updatedAt = submission.submittedAt
        try persist(next)
    }

    func recordUncertain(_ request: ROGFanCurveWriteRequest, detail: String,
                         at date: Date) throws {
        guard !detail.isEmpty else {
            throw ROGFanWriteAuditError.persistence("失败原因不能为空")
        }
        var next = envelope
        guard let index = next.outstanding.firstIndex(where: {
            $0.channel == request.channel.rawValue
                && $0.factoryRequestID == request.factoryRequestID
        }) else { return }
        next.outstanding[index].state = .uncertain
        next.outstanding[index].updatedAt = date
        next.outstanding[index] = ROGFanWriteAuditEntry(
            channel: next.outstanding[index].channel,
            sourceMode: next.outstanding[index].sourceMode,
            factoryRequestID: next.outstanding[index].factoryRequestID,
            requestID: next.outstanding[index].requestID,
            state: .uncertain,
            updatedAt: date,
            detail: detail
        )
        try persist(next)
    }

    func beginRestore(mode: PerformanceMode, at date: Date) throws {
        var next: Envelope
        if loadError != nil {
            let backupURL = try preserveUnreadableState(at: date)
            next = Envelope()
            next.lastRestore = ROGFanRestoreAuditEntry(
                mode: mode.rawValue,
                state: .dispatched,
                updatedAt: date,
                detail: "原状态文件无法读取；已保留诊断备份 \(backupURL.lastPathComponent)"
            )
        } else {
            next = envelope
            next.lastRestore = ROGFanRestoreAuditEntry(
                mode: mode.rawValue, state: .dispatched, updatedAt: date, detail: nil)
        }
        try persist(next)
    }

    func recordRestoreSubmission(mode: PerformanceMode, at date: Date) throws {
        guard envelope.lastRestore?.mode == mode.rawValue,
              envelope.lastRestore?.state == .dispatched else { return }
        var next = envelope
        next.outstanding.removeAll()
        next.lastRestore = ROGFanRestoreAuditEntry(mode: mode.rawValue, state: .submitted,
                                                   updatedAt: date,
                                                   detail: "性能模式已提交")
        try persist(next)
    }

    func recordRestoreUncertain(mode: PerformanceMode, detail: String, at date: Date) throws {
        guard envelope.lastRestore?.mode == mode.rawValue,
              envelope.lastRestore?.state == .dispatched else { return }
        var next = envelope
        next.lastRestore = ROGFanRestoreAuditEntry(mode: mode.rawValue, state: .uncertain,
                                                   updatedAt: date, detail: detail)
        try persist(next)
    }

    private func persist(_ next: Envelope) throws {
        guard let fileURL else {
            envelope = next
            loadError = nil
            return
        }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(next)
            try data.write(to: fileURL, options: .atomic)
            envelope = next
            loadError = nil
        } catch {
            throw ROGFanWriteAuditError.persistence(error.localizedDescription)
        }
    }

    /// Preserve unreadable evidence before replacing the journal with a new
    /// restore intent. If copying fails, no new journal or firmware request may
    /// proceed.
    private func preserveUnreadableState(at date: Date) throws -> URL {
        guard let fileURL, loadError != nil else {
            throw ROGFanWriteAuditError.persistence("没有可归档的损坏状态文件")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let directory = fileURL.deletingLastPathComponent()
        let stamp = formatter.string(from: date)
        var attempt = 0
        while true {
            let suffix = attempt == 0 ? "" : "-\(attempt)"
            let candidate = directory.appendingPathComponent(
                "\(stem).unreadable-\(stamp)\(suffix).json")
            guard !FileManager.default.fileExists(atPath: candidate.path) else {
                attempt += 1
                continue
            }
            do {
                try FileManager.default.copyItem(at: fileURL, to: candidate)
                return candidate
            } catch {
                throw ROGFanWriteAuditError.persistence(
                    "无法保留损坏状态文件备份：\(error.localizedDescription)")
            }
        }
    }
}
