import Foundation
import ROGBridgeProtocol

/// The only operations a caller can reach. No selector, method ID, device ID or
/// generic ACPI buffer is accepted: targets and curve shape are fixed.
public protocol ROGACPITransport: AnyObject {
    func metadata() throws -> ROGACPIBridgeMetadata
    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int)
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int)
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryBatteryLimit() throws -> (reply: ROGACPIReply, byteCount: Int)
    func requestBatteryLimit(_ limit: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryScreenOverdrive() throws -> (reply: ROGACPIReply, byteCount: Int)
    func requestScreenOverdrive(_ enabled: Bool) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryOverdriveSupport() throws -> (reply: ROGACPIReply, byteCount: Int)
    func requestKeyboardBrightness(_ level: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int)
    func drainATKEvents() throws -> [UInt32]
    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws
}

public extension ROGACPITransport {
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.fanCurveWriteUnavailable
    }

    func queryBatteryLimit() throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func requestBatteryLimit(_ limit: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func queryScreenOverdrive() throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func requestScreenOverdrive(_ enabled: Bool) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func queryOverdriveSupport() throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func requestKeyboardBrightness(_ level: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func drainATKEvents() throws -> [UInt32] {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        throw ROGACPIBridgeError.controlUnavailable
    }
}

public protocol PerformanceCapabilityReading {
    func queryPerformanceCapability() throws -> ROGACPIBridgeCapability
}

public protocol ThermalModeRequesting {
    func requestThermalMode(_ mode: UInt32) throws -> ROGACPIModeRequest
}

/// Shared validation for both channels. Every reply is re-checked here, so the
/// daemon cannot hand the UI a shape the direct kernel path would have refused.
public final class ROGACPIBridgeClient: PerformanceCapabilityReading, ThermalModeRequesting {
    private let transport: any ROGACPITransport
    private let now: () -> Date
    public let metadata: ROGACPIBridgeMetadata

    public convenience init() throws {
        try self.init(transport: try ROGBridgeChannel.make())
    }

    public init(transport: any ROGACPITransport, now: @escaping () -> Date = Date.init) throws {
        self.transport = transport
        self.now = now
        let metadata = try transport.metadata()
        guard metadata.abi == ROG_ACPI_BRIDGE_ABI,
              metadata.firmwareProfile == rogReviewedFirmwareProfile else {
            throw ROGACPIBridgeError.incompatibleBridge
        }
        self.metadata = metadata
    }

    /// False when this caller only has the read path: no helper authorization,
    /// or a bridge build without the reviewed write selector.
    public var canRequestThermalMode: Bool { metadata.supportsThermalModeWrite }
    public var canRequestFanCurve: Bool { metadata.supportsFanCurveWrite && metadata.supportsThermalModeWrite }

    /// DSTS/DEVS controls are fixed targets. Capability flags are checked here
    /// as well as in the transports, so an older bridge never sees a selector
    /// it cannot understand.
    private func require(_ supported: Bool) throws {
        guard supported else { throw ROGACPIBridgeError.controlUnavailable }
    }

    public func queryBatteryLimitStatus() throws -> UInt64 {
        try require(metadata.supportsBatteryLimit)
        let result = try transport.queryBatteryLimit()
        try Self.validateEnvelope(result.reply, byteCount: result.byteCount)
        guard result.reply.evaluationStatus == 0,
              result.reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue,
              ROGDecodeBatteryLimitStatus(result.reply.rawValue) == 1 else {
            throw ROGACPIBridgeError.invalidControlValue(result.reply.rawValue,
                                                         requestID: result.reply.requestID)
        }
        return result.reply.rawValue
    }

    public func requestBatteryLimit(_ limit: UInt32) throws {
        try require(metadata.supportsBatteryLimit)
        guard limit >= ROG_ACPI_BATTERY_LIMIT_MIN && limit <= ROG_ACPI_BATTERY_LIMIT_MAX else {
            throw ROGACPIBridgeError.controlUnavailable
        }
        let result = try transport.requestBatteryLimit(limit)
        try Self.validateControlWrite(result.reply, byteCount: result.byteCount)
    }

    public func queryOverdriveSupport() throws -> Bool {
        try require(metadata.supportsOverdriveSupport)
        let result = try transport.queryOverdriveSupport()
        try Self.validateEnvelope(result.reply, byteCount: result.byteCount)
        guard result.reply.evaluationStatus == 0,
              result.reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.invalidControlValue(result.reply.rawValue,
                                                         requestID: result.reply.requestID)
        }
        return try Self.overdriveState(result.reply.rawValue, requestID: result.reply.requestID)
    }

    public func queryScreenOverdrive() throws -> Bool {
        try require(metadata.supportsScreenOverdrive)
        let result = try transport.queryScreenOverdrive()
        try Self.validateEnvelope(result.reply, byteCount: result.byteCount)
        guard result.reply.evaluationStatus == 0,
              result.reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.invalidControlValue(result.reply.rawValue,
                                                         requestID: result.reply.requestID)
        }
        return try Self.overdriveState(result.reply.rawValue, requestID: result.reply.requestID)
    }

    public func requestScreenOverdrive(_ enabled: Bool) throws {
        try require(metadata.supportsScreenOverdrive)
        let result = try transport.requestScreenOverdrive(enabled)
        try Self.validateControlWrite(result.reply, byteCount: result.byteCount)
    }

    /// G-Helper's keyboard hotkeys use HID/Aura on this model. This fixed ACPI
    /// write exists for Fn-event porting and is never used implicitly by the UI.
    public func requestKeyboardBrightness(_ level: UInt32) throws {
        try require(metadata.supportsKeyboardBrightnessWrite)
        guard level <= ROG_ACPI_KEYBOARD_BRIGHTNESS_MAX else {
            throw ROGACPIBridgeError.controlUnavailable
        }
        let result = try transport.requestKeyboardBrightness(level)
        try Self.validateControlWrite(result.reply, byteCount: result.byteCount)
    }

    public func drainATKEvents() throws -> [UInt32] {
        try require(metadata.supportsATKEventPolling)
        return try transport.drainATKEvents()
    }

    public func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        try require(metadata.supportsATKEventPolling)
        try require(metadata.supportsATKEventInitialization)
        try transport.subscribeATKEvents(handler)
    }

    private static func overdriveState(_ rawValue: UInt64, requestID: UInt64) throws -> Bool {
        let decoded = ROGDecodeScreenOverdrive(rawValue)
        guard decoded == 0 || decoded == 1 else {
            throw ROGACPIBridgeError.invalidControlValue(rawValue, requestID: requestID)
        }
        return decoded == 1
    }

    private static func validateControlWrite(_ reply: ROGACPIReply, byteCount: Int) throws {
        try validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0,
              reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue,
              reply.rawValue == 1 else {
            throw ROGACPIBridgeError.invalidControlValue(reply.rawValue, requestID: reply.requestID)
        }
    }

    public func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> ROGFanCurveSubmission {
        guard canRequestFanCurve else { throw ROGACPIBridgeError.fanCurveWriteUnavailable }
        let raw = try transport.requestFanCurve(request)
        return try Self.decodeFanCurveSubmission(raw.reply, byteCount: raw.byteCount, request: request, at: now())
    }

    public static func decodeFanCurveSubmission(_ reply: ROGACPIReply, byteCount: Int,
                                                request: ROGFanCurveWriteRequest, at date: Date) throws -> ROGFanCurveSubmission {
        try validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0 else {
            throw ROGACPIBridgeError.evaluationFailed(reply.evaluationStatus, requestID: reply.requestID)
        }
        guard reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.unexpectedObject(reply.objectType, requestID: reply.requestID)
        }
        guard reply.rawValue == 1 else {
            throw ROGACPIBridgeError.fanCurveWriteRejected(reply.rawValue, requestID: reply.requestID)
        }
        return ROGFanCurveSubmission(request: request, requestID: reply.requestID, submittedAt: date)
    }

    public func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws -> ROGFactoryFanCurve {
        guard metadata.supportsFactoryFanCurveRead else { throw ROGACPIBridgeError.fanCurveReadUnavailable }
        let result = try transport.queryFactoryFanCurve(channel, mode: mode)
        return try Self.decodeFactoryFanCurve(result.reply, byteCount: result.byteCount,
                                               channel: channel, mode: mode, at: now())
    }

    public static func decodeFactoryFanCurve(_ reply: ROGACPIFanCurveReply, byteCount: Int,
                                             channel: ROGFanChannel, mode: ROGFanCurveMode,
                                             at date: Date) throws -> ROGFactoryFanCurve {
        guard byteCount == MemoryLayout<ROGACPIFanCurveReply>.size, reply.reserved == 0 else {
            throw ROGACPIBridgeError.malformedResponse
        }
        try validateEnvelope(reply.evaluation, byteCount: MemoryLayout<ROGACPIReply>.size)
        guard reply.evaluation.evaluationStatus == 0 else {
            throw ROGACPIBridgeError.evaluationFailed(reply.evaluation.evaluationStatus,
                                                      requestID: reply.evaluation.requestID)
        }
        guard reply.evaluation.objectType == ROG_ACPI_OBJECT_BUFFER.rawValue,
              reply.curveLength == ROG_ACPI_FAN_CURVE_SIZE, reply.evaluation.rawValue == 0 else {
            throw ROGACPIBridgeError.invalidFanCurve("预期恰好 16 字节的 buffer，实际 type=\(reply.evaluation.objectType)、length=\(reply.curveLength)、raw=\(reply.evaluation.rawValue)；不能截断或补零",
                                                    requestID: reply.evaluation.requestID)
        }
        let bytes = withUnsafeBytes(of: reply.curve) { Array($0) }
        return try ROGFactoryFanCurve(channel: channel, mode: mode, bytes: bytes,
                                      requestID: reply.evaluation.requestID, sampledAt: date)
    }

    public func queryFanSpeed(_ channel: ROGFanChannel) throws -> ROGFanSpeedReading {
        guard metadata.supportsFanSpeedRead else { throw ROGACPIBridgeError.fanReadUnavailable }
        let result = try transport.queryFanSpeed(channel)
        return try Self.decodeFanSpeed(result.reply, byteCount: result.byteCount,
                                       channel: channel, at: now())
    }

    public static func decodeFanSpeed(_ reply: ROGACPIReply, byteCount: Int,
                                      channel: ROGFanChannel, at date: Date) throws -> ROGFanSpeedReading {
        try validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0 else {
            throw ROGACPIBridgeError.evaluationFailed(reply.evaluationStatus, requestID: reply.requestID)
        }
        guard reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.unexpectedObject(reply.objectType, requestID: reply.requestID)
        }
        // Pinned DSDT: 0x10000 + floor(RTAH(channel) / 100).
        // Match the saved G-Helper's conservative 120-unit ceiling, not a
        // claimed physical limit; reject EC 0xffff (655 units) and flag noise.
        let units = reply.rawValue & 0xffff
        guard reply.rawValue >> 16 == 1, units <= 120 else {
            throw ROGACPIBridgeError.invalidFanReading(reply.rawValue, requestID: reply.requestID)
        }
        return ROGFanSpeedReading(channel: channel, rpm: UInt32(units) * 100,
                                  rawValue: reply.rawValue, requestID: reply.requestID, sampledAt: date)
    }

    public func queryPerformanceCapability() throws -> ROGACPIBridgeCapability {
        let result = try transport.queryThermalCapability()
        return try Self.decodeCapability(result.reply, byteCount: result.byteCount)
    }

    public func requestThermalMode(_ mode: UInt32) throws -> ROGACPIModeRequest {
        guard ROGThermalModeLimits.range.contains(mode) else {
            throw ROGACPIBridgeError.invalidMode(mode)
        }
        guard metadata.supportsThermalModeWrite else { throw ROGACPIBridgeError.incompatibleBridge }
        let result = try transport.requestThermalMode(mode)
        return try Self.decodeModeRequest(result.reply, byteCount: result.byteCount,
                                         mode: mode, at: now())
    }

    public static func decodeCapability(_ reply: ROGACPIReply,
                                        byteCount: Int) throws -> ROGACPIBridgeCapability {
        try validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0 else {
            throw ROGACPIBridgeError.evaluationFailed(reply.evaluationStatus, requestID: reply.requestID)
        }
        guard reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.unexpectedObject(reply.objectType, requestID: reply.requestID)
        }
        guard reply.rawValue == ROG_ACPI_EXPECTED_CAPABILITY else {
            throw ROGACPIBridgeError.unknownCapability(reply.rawValue, requestID: reply.requestID)
        }
        return ROGACPIBridgeCapability(rawValue: UInt32(reply.rawValue), requestID: reply.requestID)
    }

    /// A success here means the firmware entry returned. It does not prove the
    /// policy took effect, and it is never reported as the current mode.
    public static func decodeModeRequest(_ reply: ROGACPIReply, byteCount: Int,
                                         mode: UInt32, at date: Date) throws -> ROGACPIModeRequest {
        try validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0 else {
            throw ROGACPIBridgeError.evaluationFailed(reply.evaluationStatus, requestID: reply.requestID)
        }
        guard reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.unexpectedObject(reply.objectType, requestID: reply.requestID)
        }
        return ROGACPIModeRequest(requestID: reply.requestID, mode: mode,
                                  firmwareValue: reply.rawValue, submittedAt: date)
    }

    public static func validateEnvelope(_ reply: ROGACPIReply, byteCount: Int) throws {
        guard byteCount == MemoryLayout<ROGACPIReply>.size,
              reply.magic == ROG_ACPI_BRIDGE_MAGIC, reply.abi == ROG_ACPI_BRIDGE_ABI,
              reply.requestID != 0, reply.objectType <= ROG_ACPI_OBJECT_OTHER.rawValue else {
            throw ROGACPIBridgeError.malformedResponse
        }
    }
}
