import Foundation
import os
import ROGACPIBridgeKit
import ROGBridgeProtocol
import ROGXPCProtocol

let rogBridgeLog = Logger(subsystem: "com.hikaru.rog-helper.bridge", category: "daemon")

/// Maps a channel failure onto the stable codes the client understands.
func rogBridgeFailure(for error: Error) -> ROGBridgeXPCFailure {
    if error is ROGFanCurveDraftError { return .invalidFanCurve }
    guard let error = error as? ROGACPIBridgeError else { return .daemonInternalError }
    switch error {
    // A non-root daemon, or a bridge that vanished, both mean "no channel".
    case .bridgeUnavailable, .openFailed, .permissionDenied: return .bridgeUnavailable
    case .incompatibleBridge: return .incompatibleBridge
    case .malformedResponse: return .malformedResponse
    case .busy: return .daemonBusy
    case .invalidMode: return .invalidMode
    case .evaluationFailed: return .evaluationFailed
    case .unexpectedObject: return .unexpectedObject
    case .unknownCapability: return .unknownCapability
    case .fanReadUnavailable: return .fanReadUnavailable
    case .invalidFanReading: return .invalidFanReading
    case .fanCurveReadUnavailable: return .fanCurveReadUnavailable
    case .invalidFanCurve: return .invalidFanCurve
    case .fanCurveWriteUnavailable: return .fanCurveWriteUnavailable
    case .staleFanCurveBaseline: return .staleFanCurveBaseline
    case .fanCurveWriteRejected: return .fanCurveWriteRejected
    case .controlUnavailable: return .controlUnavailable
    case .invalidControlValue: return .invalidControlValue
    default: return .daemonInternalError
    }
}

/// Injection seam for offline executor tests; production uses the fixed kernel
/// channel. There is no generic selector or EC method on this interface.
protocol ROGBridgeKernelAccess: AnyObject {
    func metadata() throws -> ROGACPIBridgeMetadata
    func queryCapability() throws -> (reply: ROGACPIReply, byteCount: Int)
    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws -> (reply: ROGACPIFanCurveReply, byteCount: Int)
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int)
    func queryControl(_ control: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int)
    func setControl(_ control: UInt32, value: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int)
    func drainATKEvents() throws -> [UInt32]
    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws
}

extension ROGACPIKernelChannel: ROGBridgeKernelAccess {}

extension ROGBridgeKernelAccess {
    func queryControl(_ control: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func setControl(_ control: UInt32, value: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func drainATKEvents() throws -> [UInt32] { [] }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        throw ROGACPIBridgeError.controlUnavailable
    }
}

/// Owns the single kernel channel for the whole daemon. The kext already refuses
/// concurrent requests; serializing here keeps replies deterministic and
/// rate-limits a runaway client instead of letting it hammer the firmware.
actor ROGBridgeExecutor {
    private var channel: (any ROGBridgeKernelAccess)?
    private let makeChannel: @Sendable () throws -> any ROGBridgeKernelAccess
    private let clock: @Sendable () -> TimeInterval
    private var baselines = ROGFanCurveBaselineCache()
    private var lastFanWriteAt: [ROGFanChannel: TimeInterval] = [:]
    private var lastWriteAt: TimeInterval?
    private var lastFanReadAt: [ROGFanChannel: TimeInterval] = [:]
    private var lastCurveReadAt: [ROGFanChannel: TimeInterval] = [:]
    private let minimumWriteInterval: TimeInterval
    /// Sleep/wake bumps this; factory baselines read before it are discarded.
    nonisolated let powerLifecycle: ROGPowerLifecycle
    private var observedLifecycleRevision: UInt64

    init(minimumWriteInterval: TimeInterval = 0.3,
         makeChannel: @escaping @Sendable () throws -> any ROGBridgeKernelAccess = { try ROGACPIKernelChannel() },
         clock: @escaping @Sendable () -> TimeInterval = { ROGFanControlClock.now() },
         powerLifecycle: ROGPowerLifecycle = .init()) {
        self.minimumWriteInterval = minimumWriteInterval
        self.makeChannel = makeChannel
        self.clock = clock
        self.powerLifecycle = powerLifecycle
        self.observedLifecycleRevision = powerLifecycle.revision
    }

    func status() throws -> ROGACPIBridgeMetadata { try current().metadata() }

    func queryCapability(receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCResult {
        _ = try dispatchTime(receivedAt: receivedAt)
        let raw = try current().queryCapability()
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            _ = try ROGACPIBridgeClient.decodeCapability(raw.reply, byteCount: raw.byteCount)
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        return Self.result(raw.reply, mode: nil, failure: failure, detail: detail)
    }

    func queryFanSpeed(_ channel: ROGFanChannel, receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCResult {
        let readTime = try dispatchTime(receivedAt: receivedAt)
        if let last = lastFanReadAt[channel], readTime - last < 1 {
            return ROGBridgeXPCResult(failure: .daemonBusy, detail: "同一路风扇读取间隔不足 1 秒，本次未提交")
        }
        lastFanReadAt[channel] = readTime
        let raw = try current().queryFanSpeed(channel)
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            _ = try ROGACPIBridgeClient.decodeFanSpeed(raw.reply, byteCount: raw.byteCount,
                                                       channel: channel, at: Date())
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        return Self.result(raw.reply, mode: nil, failure: failure, detail: detail)
    }

    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode,
                             receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCCurveResult {
        let readTime = try dispatchTime(receivedAt: receivedAt)
        if let last = lastCurveReadAt[channel], readTime - last < 1 {
            return ROGBridgeXPCCurveResult(evaluation: ROGBridgeXPCResult(
                failure: .daemonBusy, detail: "同一路厂家曲线读取间隔不足 1 秒，本次未提交"))
        }
        lastCurveReadAt[channel] = readTime
        baselines.invalidate(channel)
        let raw = try current().queryFactoryFanCurve(channel, mode: mode)
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            let factory = try ROGACPIBridgeClient.decodeFactoryFanCurve(raw.reply, byteCount: raw.byteCount,
                                                                       channel: channel, mode: mode, at: Date())
            baselines.store(factory, at: clock())
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        return ROGBridgeXPCCurveResult(
            evaluation: Self.result(raw.reply.evaluation, mode: mode.rawValue, failure: failure, detail: detail),
            magic: raw.reply.evaluation.magic, abi: raw.reply.evaluation.abi, channel: channel.rawValue,
            curveLength: raw.reply.curveLength, reserved: raw.reply.reserved,
            bytes: withUnsafeBytes(of: raw.reply.curve) { Array($0) })
    }

    func requestThermalMode(_ mode: UInt32, receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCResult {
        let writeTime = try dispatchTime(receivedAt: receivedAt)
        // The bridge re-checks this as well; refusing here keeps a bad scalar
        // away from the firmware path entirely.
        guard ROGThermalModeLimits.range.contains(mode) else {
            return ROGBridgeXPCResult(failure: .invalidMode,
                                      detail: "模式 \(mode) 超出 0…\(ROGThermalModeLimits.maximum)")
        }
        if let lastWriteAt, writeTime - lastWriteAt < minimumWriteInterval {
            return ROGBridgeXPCResult(failure: .daemonBusy,
                                      detail: "距上次写入不足 \(minimumWriteInterval) 秒，本次未提交")
        }
        // A thermal request may partially reset fan state even if it fails.
        baselines.invalidateAll()
        lastWriteAt = writeTime
        let raw = try current().requestThermalMode(mode)
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            _ = try ROGACPIBridgeClient.decodeModeRequest(raw.reply, byteCount: raw.byteCount,
                                                          mode: mode, at: Date())
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        return Self.result(raw.reply, mode: mode, failure: failure, detail: detail)
    }

    func requestFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode,
                         factoryRequestID: UInt64, percentages: [UInt8],
                         receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCCurveResult {
        let now = try dispatchTime(receivedAt: receivedAt)
        let kernel = try current()
        let metadata = try kernel.metadata()
        guard metadata.abi == ROG_ACPI_BRIDGE_ABI,
              metadata.firmwareProfile == rogReviewedFirmwareProfile else { throw ROGACPIBridgeError.incompatibleBridge }
        guard metadata.supportsFanCurveWrite && metadata.supportsThermalModeWrite else {
            throw ROGACPIBridgeError.fanCurveWriteUnavailable
        }
        if let last = lastFanWriteAt[channel], now - last < 1 {
            throw ROGACPIBridgeError.busy
        }
        let request = try baselines.consume(channel: channel, mode: mode, requestID: factoryRequestID,
                                             percentages: percentages, at: now)
        lastFanWriteAt[channel] = now
        let raw = try kernel.requestFanCurve(request)
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            _ = try ROGACPIBridgeClient.decodeFanCurveSubmission(raw.reply, byteCount: raw.byteCount,
                                                                 request: request, at: Date())
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        // Bytes below echo the accepted request, NOT live firmware readback.
        return ROGBridgeXPCCurveResult(
            evaluation: Self.result(raw.reply, mode: mode.rawValue, failure: failure, detail: detail),
            magic: raw.reply.magic, abi: raw.reply.abi, channel: channel.rawValue,
            curveLength: 16, bytes: request.bytes, factoryRequestID: request.factoryRequestID)
    }

    func queryControl(_ control: UInt32, receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCResult {
        _ = try dispatchTime(receivedAt: receivedAt)
        let raw = try current().queryControl(control)
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            try Self.validateControlReply(raw.reply, byteCount: raw.byteCount, control: control)
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        return Self.result(raw.reply, mode: nil, failure: failure, detail: detail)
    }

    func setControl(_ control: UInt32, value: UInt32, receivedAt: TimeInterval? = nil) throws -> ROGBridgeXPCResult {
        _ = try dispatchTime(receivedAt: receivedAt)
        let raw = try current().setControl(control, value: value)
        _ = value
        let expected: UInt64 = 1
        var failure: ROGBridgeXPCFailure?
        var detail: String?
        do {
            try Self.validateWriteEnvelope(raw.reply, byteCount: raw.byteCount, expected: expected)
        } catch {
            failure = rogBridgeFailure(for: error)
            detail = error.localizedDescription
        }
        return Self.result(raw.reply, mode: nil, failure: failure, detail: detail)
    }

    func drainATKEvents(receivedAt: TimeInterval? = nil) throws -> [UInt32] {
        _ = try dispatchTime(receivedAt: receivedAt)
        return try current().drainATKEvents()
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        try current().subscribeATKEvents(handler)
    }

    /// A client timeout cannot cancel queued work. Apply the same continuous
    /// clock deadline to ALL firmware operations, including mailbox reads,
    /// before opening a channel, consuming a throttle or changing baselines.
    /// Metadata-only status does not execute AML and is excluded.
    private func dispatchTime(receivedAt: TimeInterval?) throws -> TimeInterval {
        let now = clock()
        guard now.isFinite else { throw ROGACPIBridgeError.busy }
        if let receivedAt {
            let age = now - receivedAt
            guard receivedAt.isFinite, age.isFinite, age >= 0, age <= 5 else {
                throw ROGACPIBridgeError.busy
            }
        }
        let revision = powerLifecycle.revision
        if revision != observedLifecycleRevision {
            baselines.invalidateAll()
            observedLifecycleRevision = revision
        }
        return now
    }

    private func current() throws -> any ROGBridgeKernelAccess {
        if let channel { return channel }
        let created = try makeChannel()
        channel = created
        return created
    }

    private static func result(_ reply: ROGACPIReply, mode: UInt32?,
                               failure: ROGBridgeXPCFailure?, detail: String?) -> ROGBridgeXPCResult {
        ROGBridgeXPCResult(requestID: reply.requestID, evaluationStatus: reply.evaluationStatus,
                           objectType: reply.objectType, rawValue: reply.rawValue,
                           mode: mode, failure: failure, detail: detail)
    }

    private static func validateControlReply(_ reply: ROGACPIReply, byteCount: Int,
                                             control: UInt32) throws {
        try ROGACPIBridgeClient.validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0,
              reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.invalidControlValue(reply.rawValue, requestID: reply.requestID)
        }
        let valid: Bool
        switch control {
        case UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT),
             UInt32(ROG_ACPI_CONTROL_READ_BATTERY_STATUS):
            valid = ROGDecodeBatteryLimitStatus(reply.rawValue) == 1
        case UInt32(ROG_ACPI_CONTROL_READ_OVERDRIVE),
             UInt32(ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT),
             UInt32(ROG_ACPI_CONTROL_READ_OVERDRIVE_SUPPORT):
            valid = ROGDecodeScreenOverdrive(reply.rawValue) >= 0
        default:
            valid = ROGDecodeControlStatus(reply.rawValue) >= 0
        }
        guard valid else {
            throw ROGACPIBridgeError.invalidControlValue(reply.rawValue, requestID: reply.requestID)
        }
    }

    private static func validateWriteEnvelope(_ reply: ROGACPIReply, byteCount: Int,
                                              expected: UInt64) throws {
        try ROGACPIBridgeClient.validateEnvelope(reply, byteCount: byteCount)
        guard reply.evaluationStatus == 0,
              reply.objectType == ROG_ACPI_OBJECT_INTEGER.rawValue else {
            throw ROGACPIBridgeError.invalidControlValue(reply.rawValue, requestID: reply.requestID)
        }
        guard reply.rawValue == expected else {
            throw ROGACPIBridgeError.invalidControlValue(reply.rawValue, requestID: reply.requestID)
        }
    }
}

/// Wraps a one-shot XPC reply block so an async task can answer it.
private final class XPCReplyChannel: @unchecked Sendable {
    private let reply: ([String: Any]) -> Void

    init(_ reply: @escaping ([String: Any]) -> Void) { self.reply = reply }

    func send(_ payload: [String: Any]) { reply(payload) }
}

/// One reverse XPC connection per daemon-side subscription. The endpoint is
/// supplied by the client and its connection is invalidated when it closes.
private final class ATKEventSink: NSObject, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var proxy: ROGATKEventSinkProtocol?

    init(_ endpoint: NSXPCListenerEndpoint) {
        connection = NSXPCConnection(listenerEndpoint: endpoint)
        super.init()
        connection.remoteObjectInterface = NSXPCInterface(with: ROGATKEventSinkProtocol.self)
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.proxy = nil
            self.lock.unlock()
        }
        connection.resume()
    }

    deinit { connection.invalidate() }

    func send(_ codes: [UInt32]) {
        lock.lock()
        let active = proxy ?? connection.remoteObjectProxy as? ROGATKEventSinkProtocol
        proxy = active
        lock.unlock()
        active?.receiveATKEvents(codes.map { NSNumber(value: $0) })
    }
}

/// One XPC connection. A refused peer still gets a connection object so it
/// receives an explicit reason instead of a bare connection error; no request
/// from a refused peer is ever forwarded to the firmware.
final class ROGBridgeConnection: NSObject, ROGBridgeXPCService {
    let identifier: UUID
    private let decision: ROGBridgeTrustDecision
    private let executor: ROGBridgeExecutor
    private let stateLock = NSLock()
    private var atkEventSinks: [ATKEventSink] = []

    init(decision: ROGBridgeTrustDecision, executor: ROGBridgeExecutor, identifier: UUID = UUID()) {
        self.identifier = identifier
        self.decision = decision
        self.executor = executor
        super.init()
    }

    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCStatus(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let allowsWrite = decision.allowsWrite
        Task {
            do {
                let metadata = try await executor.status()
                sink.send(ROGBridgeXPCStatus(
                    abi: metadata.abi,
                    firmwareProfile: metadata.firmwareProfile,
                    supportsThermalModeWrite: metadata.supportsThermalModeWrite && allowsWrite,
                    supportsFanSpeedRead: metadata.supportsFanSpeedRead,
                    supportsFactoryFanCurveRead: metadata.supportsFactoryFanCurveRead,
                    supportsFanCurveWrite: metadata.supportsFanCurveWrite && metadata.supportsThermalModeWrite && allowsWrite,
                    supportsBatteryLimit: metadata.supportsBatteryLimit,
                    supportsScreenOverdrive: metadata.supportsScreenOverdrive,
                    supportsOverdriveSupport: metadata.supportsOverdriveSupport,
                    supportsKeyboardBrightnessWrite: metadata.supportsKeyboardBrightnessWrite,
                    supportsATKEvents: metadata.supportsATKEvents,
                    supportsATKEventPolling: metadata.supportsATKEventPolling,
                    supportsATKEventInitialization: metadata.supportsATKEventInitialization
                ).dictionary)
            } catch {
                sink.send(ROGBridgeXPCStatus(failure: rogBridgeFailure(for: error),
                                             detail: error.localizedDescription).dictionary)
            }
        }
    }

    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do { sink.send(try await executor.queryCapability(receivedAt: receivedAt).dictionary) }
            catch { sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                                 detail: error.localizedDescription).dictionary) }
        }
    }

    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        guard let fan = ROGFanChannel(rawValue: channel) else {
            reply(ROGBridgeXPCResult(failure: .malformedResponse, detail: "仅支持 CPU/GPU 两路风扇").dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do { sink.send(try await executor.queryFanSpeed(fan, receivedAt: receivedAt).dictionary) }
            catch { sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                                 detail: error.localizedDescription).dictionary) }
        }
    }

    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        guard let fan = ROGFanChannel(rawValue: channel), let mode = ROGFanCurveMode(rawValue: mode) else {
            reply(ROGBridgeXPCResult(failure: .malformedResponse, detail: "仅允许 CPU/GPU 与三档厂家曲线").dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do { sink.send(try await executor.queryFactoryFanCurve(fan, mode: mode, receivedAt: receivedAt).dictionary) }
            catch { sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                                 detail: error.localizedDescription).dictionary) }
        }
    }

    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        guard decision.allowsWrite else {
            reply(ROGBridgeXPCResult(failure: .daemonNotConfigured, detail: decision.reason).dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do { sink.send(try await executor.requestThermalMode(mode, receivedAt: receivedAt).dictionary) }
            catch { sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                                 detail: error.localizedDescription).dictionary) }
        }
    }

    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        guard decision.allowsWrite else {
            reply(ROGBridgeXPCResult(failure: .daemonNotConfigured, detail: decision.reason).dictionary)
            return
        }
        guard let fan = ROGFanChannel(rawValue: channel), let mode = ROGFanCurveMode(rawValue: mode),
              factoryRequestID != 0, let duties = rogXPCFanPercentages(percentages) else {
            reply(ROGBridgeXPCResult(failure: .invalidFanCurve, detail: "仅允许 CPU/GPU、三档快照与 8 个整数百分比").dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do {
                sink.send(try await executor.requestFanCurve(fan, mode: mode,
                    factoryRequestID: factoryRequestID, percentages: duties, receivedAt: receivedAt).dictionary)
            } catch {
                sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error), detail: error.localizedDescription).dictionary)
            }
        }
    }

    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        guard Self.isKnownReadControl(control) else {
            reply(ROGBridgeXPCResult(failure: .controlUnavailable, detail: "不支持的设备控制").dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do {
                var payload = try await executor.queryControl(control, receivedAt: receivedAt).dictionary
                payload[ROGBridgeXPCKey.control] = NSNumber(value: control)
                sink.send(payload)
            } catch {
                sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                             detail: error.localizedDescription).dictionary)
            }
        }
    }

    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        guard decision.allowsWrite else {
            reply(ROGBridgeXPCResult(failure: .daemonNotConfigured, detail: decision.reason).dictionary)
            return
        }
        guard Self.isKnownWriteControl(control) && Self.validValue(value, for: control) else {
            reply(ROGBridgeXPCResult(failure: .invalidControlValue, detail: "设备控制参数超出已审阅范围").dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do {
                var payload = try await executor.setControl(control, value: value,
                                                            receivedAt: receivedAt).dictionary
                payload[ROGBridgeXPCKey.control] = NSNumber(value: control)
                sink.send(payload)
            } catch {
                sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                             detail: error.localizedDescription).dictionary)
            }
        }
    }

    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        let sink = XPCReplyChannel(reply)
        let executor = self.executor
        let receivedAt = ROGFanControlClock.now()
        Task {
            do {
                let codes = try await executor.drainATKEvents(receivedAt: receivedAt)
                var payload = ROGBridgeXPCResult(requestID: 0, evaluationStatus: 0,
                                                 objectType: ROG_ACPI_OBJECT_NONE.rawValue,
                                                 rawValue: 0).dictionary
                payload[ROGBridgeXPCKey.eventCodes] = codes.map { NSNumber(value: $0) }
                sink.send(payload)
            } catch {
                sink.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                             detail: error.localizedDescription).dictionary)
            }
        }
    }

    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void) {
        guard !decision.isDenied else {
            reply(ROGBridgeXPCResult(failure: .daemonNotAuthorized, detail: decision.reason).dictionary)
            return
        }
        let sink = ATKEventSink(endpoint)
        let executor = self.executor
        let channel = XPCReplyChannel(reply)
        Task {
            do {
                try await executor.subscribeATKEvents { sink.send($0) }
                channel.send(ROGBridgeXPCResult(requestID: 0, evaluationStatus: 0,
                                                objectType: ROG_ACPI_OBJECT_NONE.rawValue,
                                                rawValue: 1).dictionary)
            } catch {
                channel.send(ROGBridgeXPCResult(failure: rogBridgeFailure(for: error),
                                                detail: error.localizedDescription).dictionary)
            }
        }
        // Retain the reverse connection for the lifetime of this subscription.
        stateLock.lock()
        atkEventSinks = [sink]
        stateLock.unlock()
    }

    private static func isKnownReadControl(_ control: UInt32) -> Bool {
        control == ROG_ACPI_CONTROL_BATTERY_LIMIT ||
        control == ROG_ACPI_CONTROL_READ_BATTERY_STATUS ||
        control == ROG_ACPI_CONTROL_READ_OVERDRIVE ||
        control == ROG_ACPI_CONTROL_READ_OVERDRIVE_SUPPORT ||
        control == ROG_ACPI_CONTROL_SCREEN_OVERDRIVE ||
        control == ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT
    }

    private static func isKnownWriteControl(_ control: UInt32) -> Bool {
        control == ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE ||
        control == ROG_ACPI_CONTROL_SCREEN_OVERDRIVE ||
        control == ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS
    }

    private static func validValue(_ value: UInt32, for control: UInt32) -> Bool {
        switch control {
        case UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE):
            return value >= ROG_ACPI_BATTERY_LIMIT_MIN && value <= ROG_ACPI_BATTERY_LIMIT_MAX
        case UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE): return value <= 1
        case UInt32(ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS):
            return value <= ROG_ACPI_KEYBOARD_BRIGHTNESS_MAX
        default: return false
        }
    }
}

final class ROGBridgeDaemon: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let policy: ROGBridgeTrustPolicy
    private let executor: ROGBridgeExecutor

    init(policy: ROGBridgeTrustPolicy = .standard, executor: ROGBridgeExecutor) {
        self.policy = policy
        self.executor = executor
        super.init()
    }

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Identity is bound to this accepted connection's kernel audit token.
        // The public pid/euid are used only to cross-check the token.
        let pid = connection.processIdentifier
        let uid = connection.effectiveUserIdentifier
        let (token, tokenError) = ROGBridgePeerInspector.token(from: connection)
        let identity = ROGBridgePeerInspector.identity(pid: pid, uid: uid,
                                                       token: token, tokenError: tokenError,
                                                       policy: policy)
        let decision = policy.decision(for: identity)
        // Optional defence in depth: when enabled, the OS re-checks the signing
        // identifier on every message instead of only when the peer connects.
        // A malformed allowlist or token failure never enables it. The
        // audit-token/cdhash gate above is mandatory in every case.
        if !decision.isDenied, (try? policy.loadAllowList())?.requiresOSCodeCheck == true,
           let expression = policy.connectionRequirement(for: identity) {
            if let requirementError = ROGBridgePeerInspector.applyCodeSigningRequirement(
                expression, to: connection
            ) {
                rogBridgeLog.error(
                    "OS code-signing requirement failed: \(requirementError, privacy: .public)"
                )
                let failed = ROGBridgeTrustDecision.denied(
                    reason: "require-os-check 无法应用到当前连接；写入保持关闭"
                )
                connection.exportedInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
                connection.exportedObject = ROGBridgeConnection(decision: failed, executor: executor)
                connection.resume()
                return true
            }
        }
        rogBridgeLog.notice("peer \(identity.description, privacy: .public) decision \(String(describing: decision), privacy: .public)")
        connection.exportedInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        let exported = ROGBridgeConnection(decision: decision, executor: executor)
        connection.exportedObject = exported
        connection.resume()
        return true
    }
}
