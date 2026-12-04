import Foundation
import Darwin

/// Monotonic elapsed seconds INCLUDING sleep. Wall time can jump, and ordinary
/// mach_absolute_time/systemUptime can pause during sleep on macOS.
public enum ROGFanControlClock {
    public static func now() -> TimeInterval {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom != 0 else { return .nan }
        return Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }
}

/// Validated local intent, not a statement about current firmware ownership.
public struct ROGFanCurveWriteRequest: Sendable, Equatable {
    public let channel: ROGFanChannel
    public let sourceMode: ROGFanCurveMode
    public let factoryRequestID: UInt64
    public let bytes: [UInt8]

    public init(draft: ROGFanCurveDraft) throws {
        guard draft.factory.requestID != 0 else { throw ROGACPIBridgeError.staleFanCurveBaseline }
        var checked = try ROGFanCurveDraft(factory: draft.factory)
        try checked.updatePercentages(draft.percentages.map(Int.init))
        guard checked.bytes == draft.bytes else { throw ROGACPIBridgeError.malformedResponse }
        channel = draft.factory.channel
        sourceMode = draft.factory.mode
        factoryRequestID = draft.factory.requestID
        bytes = checked.bytes
    }
}

/// A firmware return of 1 confirms a submission only, not slot selection,
/// applied policy, live curve readback, RPM or thermal safety.
public struct ROGFanCurveSubmission: Sendable, Equatable {
    public let request: ROGFanCurveWriteRequest
    public let requestID: UInt64
    public let submittedAt: Date

    public init(request: ROGFanCurveWriteRequest, requestID: UInt64, submittedAt: Date) {
        self.request = request
        self.requestID = requestID
        self.submittedAt = submittedAt
    }
}

/// Daemon-owned reference cache, accessed only by its serialized executor.
    /// Caller-supplied raw factory bytes are never used as the write floor.
public struct ROGFanCurveBaselineCache: Sendable {
    private var entries: [ROGFanChannel: (factory: ROGFactoryFanCurve, timestamp: TimeInterval)] = [:]
    public static let maximumAge: TimeInterval = 120

    public init() {}

    public mutating func store(_ factory: ROGFactoryFanCurve, at timestamp: TimeInterval) {
        entries[factory.channel] = (factory, timestamp)
    }

    public mutating func invalidate(_ channel: ROGFanChannel) { entries.removeValue(forKey: channel) }
    public mutating func invalidateAll() { entries.removeAll() }

    /// A valid request consumes its baseline BEFORE dispatch, irrespective of
    /// subsequent success/failure. Invalid local input never reaches the kernel.
    public mutating func consume(channel: ROGFanChannel, mode: ROGFanCurveMode,
                                 requestID: UInt64, percentages: [UInt8],
                                 at timestamp: TimeInterval) throws -> ROGFanCurveWriteRequest {
        guard let entry = entries[channel], requestID != 0,
              entry.factory.requestID == requestID, entry.factory.mode == mode,
              timestamp.isFinite, entry.timestamp.isFinite,
              timestamp >= entry.timestamp, timestamp - entry.timestamp < Self.maximumAge else {
            throw ROGACPIBridgeError.staleFanCurveBaseline
        }
        var draft = try ROGFanCurveDraft(factory: entry.factory)
        try draft.updatePercentages(percentages.map(Int.init))
        let request = try ROGFanCurveWriteRequest(draft: draft)
        entries.removeValue(forKey: channel)
        return request
    }
}
