import Foundation
import ROGBridgeProtocol
import ROGXPCProtocol

/// Client side of the privileged daemon channel. Calls are synchronous for the
/// caller because the firmware path is serialized anyway, but every wait is
/// bounded: a wedged daemon must not hang the UI, and a timeout is never
/// reported as success.
final class ROGXPCTransport: ROGACPITransport {
    private let connection: NSXPCConnection
    private let firmwareReplyTimeout: TimeInterval
    private var status: ROGBridgeXPCStatus?
    private var terminalFailure: ROGACPIBridgeError?
    private var eventListener: NSXPCListener?
    private var eventSink: ROGATKEventSink?

    init(connection: NSXPCConnection = NSXPCConnection(machServiceName: rogBridgeXPCServiceName, options: []),
         firmwareReplyTimeout: TimeInterval = 20) {
        self.connection = connection
        self.firmwareReplyTimeout = firmwareReplyTimeout
        connection.remoteObjectInterface = NSXPCInterface(with: ROGBridgeXPCService.self)
        connection.resume()
    }

    deinit {
        eventListener?.invalidate()
        connection.invalidate()
    }

    func invalidate() {
        eventListener?.invalidate()
        connection.invalidate()
    }

    /// One round trip that also reports whether this caller may write at all.
    func handshake(timeout: TimeInterval = 5) throws -> ROGBridgeXPCStatus {
        let payload = try send(timeout: timeout) { $0.bridgeStatus(withReply: $1) }
        guard let status = ROGBridgeXPCStatus(dictionary: payload) else {
            throw ROGACPIBridgeError.malformedResponse
        }
        self.status = status
        return status
    }

    func metadata() throws -> ROGACPIBridgeMetadata {
        if let terminalFailure { throw terminalFailure }
        guard let status, status.failure == nil else { throw ROGACPIBridgeError.daemonUnavailable }
        return ROGACPIBridgeMetadata(abi: status.abi,
                                     supportsThermalModeWrite: status.supportsThermalModeWrite,
                                     firmwareProfile: status.firmwareProfile,
                                     supportsFanSpeedRead: status.supportsFanSpeedRead,
                                     supportsFactoryFanCurveRead: status.supportsFactoryFanCurveRead,
                                     supportsFanCurveWrite: status.supportsFanCurveWrite,
                                     supportsBatteryLimit: status.supportsBatteryLimit,
                                     supportsScreenOverdrive: status.supportsScreenOverdrive,
                                     supportsOverdriveSupport: status.supportsOverdriveSupport,
                                     supportsKeyboardBrightnessWrite: status.supportsKeyboardBrightnessWrite,
                                     supportsATKEvents: status.supportsATKEvents,
                                     supportsATKEventPolling: status.supportsATKEventPolling,
                                     supportsATKEventInitialization: status.supportsATKEventInitialization)
    }

    func queryThermalCapability() throws -> (reply: ROGACPIReply, byteCount: Int) {
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) { $0.queryCapability(withReply: $1) }
        return try Self.decode(payload)
    }

    func requestThermalMode(_ mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) { $0.requestThermalMode(mode, withReply: $1) }
        return try Self.decodeThermalWrite(payload, mode: mode)
    }

    static func decodeThermalWrite(_ payload: [String: Any], mode: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        let raw = try decode(payload)
        guard rogXPCUnsigned(payload[ROGBridgeXPCKey.mode]) == UInt64(mode) else {
            throw ROGACPIBridgeError.malformedResponse
        }
        return raw
    }

    func queryFanSpeed(_ channel: ROGFanChannel) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard status?.supportsFanSpeedRead == true else { throw ROGACPIBridgeError.fanReadUnavailable }
        return try Self.decode(send(timeout: firmwareReplyTimeout, firmwareRequest: true) { $0.queryFanSpeed(channel.rawValue, withReply: $1) })
    }

    func queryFactoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        guard status?.supportsFactoryFanCurveRead == true else { throw ROGACPIBridgeError.fanCurveReadUnavailable }
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) { $0.queryFactoryFanCurve(channel.rawValue, mode: mode.rawValue, withReply: $1) }
        return try Self.decodeFactoryCurve(payload, channel: channel, mode: mode)
    }

    static func decodeFactoryCurve(_ payload: [String: Any], channel: ROGFanChannel, mode: ROGFanCurveMode) throws
        -> (reply: ROGACPIFanCurveReply, byteCount: Int) {
        guard let result = ROGBridgeXPCResult(dictionary: payload) else { throw ROGACPIBridgeError.malformedResponse }
        if let failure = result.failure { throw map(failure, detail: result.detail) }
        guard let magic = rogXPCUnsigned(payload[ROGBridgeXPCKey.magic]), magic == ROG_ACPI_BRIDGE_MAGIC,
              let abi = rogXPCUnsigned(payload[ROGBridgeXPCKey.abi]), abi == ROG_ACPI_BRIDGE_ABI,
              rogXPCUnsigned(payload[ROGBridgeXPCKey.channel]) == UInt64(channel.rawValue),
              rogXPCUnsigned(payload[ROGBridgeXPCKey.mode]) == UInt64(mode.rawValue),
              rogXPCUnsigned(payload[ROGBridgeXPCKey.reserved]) == 0,
              rogXPCUnsigned(payload[ROGBridgeXPCKey.curveLength]) == UInt64(ROG_ACPI_FAN_CURVE_SIZE),
              let values = payload[ROGBridgeXPCKey.curveBytes] as? [Any], values.count == 16 else {
            throw ROGACPIBridgeError.malformedResponse
        }
        let bytes = values.compactMap { value -> UInt8? in
            guard let number = rogXPCUnsigned(value), number <= UInt8.max else { return nil }
            return UInt8(number)
        }
        guard bytes.count == 16 else { throw ROGACPIBridgeError.malformedResponse }
        var reply = ROGACPIFanCurveReply()
        reply.evaluation.magic = UInt32(magic)
        reply.evaluation.abi = UInt32(abi)
        reply.evaluation.requestID = result.requestID
        reply.evaluation.evaluationStatus = result.evaluationStatus
        reply.evaluation.objectType = result.objectType
        reply.evaluation.rawValue = result.rawValue
        reply.curveLength = ROG_ACPI_FAN_CURVE_SIZE
        withUnsafeMutableBytes(of: &reply.curve) { $0.copyBytes(from: bytes) }
        return (reply, MemoryLayout<ROGACPIFanCurveReply>.size)
    }

    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard status?.supportsFanCurveWrite == true else { throw ROGACPIBridgeError.fanCurveWriteUnavailable }
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) {
            $0.requestFanCurve(request.channel.rawValue, mode: request.sourceMode.rawValue,
                              factoryRequestID: request.factoryRequestID,
                              percentages: request.bytes.suffix(8).map { NSNumber(value: $0) }, withReply: $1)
        }
        return try Self.decodeFanCurveWrite(payload, request: request)
    }

    func queryBatteryLimit() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try queryControl(ROG_ACPI_CONTROL_BATTERY_LIMIT)
    }

    func requestBatteryLimit(_ limit: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try setControl(ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE, value: limit)
    }

    func queryScreenOverdrive() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try queryControl(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE)
    }

    func requestScreenOverdrive(_ enabled: Bool) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try setControl(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE, value: enabled ? 1 : 0)
    }

    func queryOverdriveSupport() throws -> (reply: ROGACPIReply, byteCount: Int) {
        try queryControl(ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT)
    }

    func requestKeyboardBrightness(_ level: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        try setControl(ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS, value: level)
    }

    func drainATKEvents() throws -> [UInt32] {
        guard status?.supportsATKEventPolling == true else { throw ROGACPIBridgeError.controlUnavailable }
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) {
            $0.drainATKEvents(withReply: $1)
        }
        guard let values = payload[ROGBridgeXPCKey.eventCodes] as? [NSNumber],
              let codes = rogXPCEventCodes(values) else {
            throw ROGACPIBridgeError.malformedResponse
        }
        return codes
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) throws {
        guard status?.supportsATKEventPolling == true else { throw ROGACPIBridgeError.controlUnavailable }
        guard status?.supportsATKEventInitialization == true else {
            throw ROGACPIBridgeError.controlUnavailable
        }
        if let terminalFailure { throw terminalFailure }
        let sink = ROGATKEventSink(handler: handler)
        let listener = NSXPCListener.anonymous()
        listener.delegate = sink
        listener.resume()
        do {
            let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) {
                $0.subscribeATKEvents(endpoint: listener.endpoint, withReply: $1)
            }
            _ = try Self.decode(payload)
        } catch {
            listener.invalidate()
            throw error
        }
        eventListener?.invalidate()
        eventListener = listener
        eventSink = sink
    }

    private func queryControl(_ control: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try requiredControlSupport(control) else { throw ROGACPIBridgeError.controlUnavailable }
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) {
            $0.queryControl(control, withReply: $1)
        }
        return try Self.decodeControl(payload, control: control)
    }

    private func setControl(_ control: UInt32, value: UInt32) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard try requiredControlSupport(control) else { throw ROGACPIBridgeError.controlUnavailable }
        let payload = try send(timeout: firmwareReplyTimeout, firmwareRequest: true) {
            $0.setControl(control, value: value, withReply: $1)
        }
        return try Self.decodeControl(payload, control: control)
    }

    private func requiredControlSupport(_ control: UInt32) throws -> Bool {
        guard let status else { throw ROGACPIBridgeError.daemonUnavailable }
        switch control {
        case UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT),
             UInt32(ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE),
             UInt32(ROG_ACPI_CONTROL_READ_BATTERY_STATUS):
            return status.supportsBatteryLimit
        case UInt32(ROG_ACPI_CONTROL_SCREEN_OVERDRIVE),
             UInt32(ROG_ACPI_CONTROL_READ_OVERDRIVE):
            return status.supportsScreenOverdrive
        case UInt32(ROG_ACPI_CONTROL_READ_OVERDRIVE_SUPPORT),
             UInt32(ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT):
            return status.supportsOverdriveSupport
        case UInt32(ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS):
            return status.supportsKeyboardBrightnessWrite
        default: return false
        }
    }

    static func decodeControl(_ payload: [String: Any], control: UInt32) throws
        -> (reply: ROGACPIReply, byteCount: Int) {
        guard rogXPCUnsigned(payload[ROGBridgeXPCKey.control]) == UInt64(control) else {
            throw ROGACPIBridgeError.malformedResponse
        }
        return try decode(payload)
    }

    static func decodeFanCurveWrite(_ payload: [String: Any], request: ROGFanCurveWriteRequest) throws
        -> (reply: ROGACPIReply, byteCount: Int) {
        let raw = try decodeFactoryCurve(payload, channel: request.channel, mode: request.sourceMode)
        guard rogXPCUnsigned(payload[ROGBridgeXPCKey.factoryRequestID]) == request.factoryRequestID,
              withUnsafeBytes(of: raw.reply.curve, { Array($0) }) == request.bytes else {
            throw ROGACPIBridgeError.malformedResponse
        }
        return (raw.reply.evaluation, MemoryLayout<ROGACPIReply>.size)
    }

    /// The daemon sends the raw firmware reply fields. Rebuilding the ABI envelope
    /// here keeps one decode path for both channels.
    static func decode(_ payload: [String: Any]) throws -> (reply: ROGACPIReply, byteCount: Int) {
        guard let result = ROGBridgeXPCResult(dictionary: payload) else {
            throw ROGACPIBridgeError.malformedResponse
        }
        if let failure = result.failure { throw map(failure, detail: result.detail) }
        var reply = ROGACPIReply()
        reply.magic = ROG_ACPI_BRIDGE_MAGIC
        reply.abi = ROG_ACPI_BRIDGE_ABI
        reply.requestID = result.requestID
        reply.evaluationStatus = result.evaluationStatus
        reply.objectType = result.objectType
        reply.rawValue = result.rawValue
        return (reply, MemoryLayout<ROGACPIReply>.size)
    }

    static func map(_ failure: ROGBridgeXPCFailure, detail: String?) -> ROGACPIBridgeError {
        let reason = detail ?? failure.rawValue
        switch failure {
        case .daemonUnavailable: return .daemonUnavailable
        case .daemonBusy: return .busy
        case .bridgeUnavailable: return .bridgeUnavailable
        case .incompatibleBridge: return .incompatibleBridge
        case .malformedResponse: return .malformedResponse
        case .fanReadUnavailable: return .fanReadUnavailable
        case .fanCurveReadUnavailable: return .fanCurveReadUnavailable
        case .fanCurveWriteUnavailable: return .fanCurveWriteUnavailable
        case .staleFanCurveBaseline: return .staleFanCurveBaseline
        // Everything else is a policy refusal we can only relay verbatim.
        case .daemonNotAuthorized, .daemonNotConfigured, .invalidMode, .evaluationFailed,
             .unexpectedObject, .unknownCapability, .daemonInternalError, .invalidFanReading, .invalidFanCurve,
             .fanCurveWriteRejected, .invalidControlValue:
            return .daemonRejected(reason)
        case .controlUnavailable: return .controlUnavailable
        }
    }

    private func send(timeout: TimeInterval, firmwareRequest: Bool = false,
                      _ body: @escaping (ROGBridgeXPCService, @escaping ([String: Any]) -> Void) -> Void) throws -> [String: Any] {
        if let terminalFailure { throw terminalFailure }
        let sink = XPCReplySink()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in sink.fail() })
                as? ROGBridgeXPCService else {
            throw ROGACPIBridgeError.daemonUnavailable
        }
        body(proxy) { sink.deliver($0) }
        switch sink.wait(timeout) {
        case .reply(let payload): return payload
        case .failed:
            // After local dispatch, an XPC error cannot prove whether the
            // daemon accepted/executed the request. A typed busy/refusal reply
            // above is different and does not take this terminal path.
            guard firmwareRequest else { throw ROGACPIBridgeError.daemonUnavailable }
            terminalFailure = .connectionInterrupted
            connection.invalidate()
            throw ROGACPIBridgeError.connectionInterrupted
        case .timedOut:
            terminalFailure = .timedOut
            connection.invalidate()
            throw ROGACPIBridgeError.timedOut
        }
    }
}

/// Exported once per subscription. The daemon keeps a reverse NSXPC connection
/// to this anonymous listener and can deliver any number of event batches.
private final class ROGATKEventSink: NSObject, NSXPCListenerDelegate,
                                     ROGATKEventSinkProtocol, @unchecked Sendable {
    private let handler: @Sendable ([UInt32]) -> Void
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []

    init(handler: @escaping @Sendable ([UInt32]) -> Void) {
        self.handler = handler
        super.init()
    }

    func listener(_ listener: NSXPCListener,
                  shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ROGATKEventSinkProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.lock.lock()
            self.connections.removeAll { $0 === connection }
            self.lock.unlock()
        }
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.resume()
        return true
    }

    func receiveATKEvents(_ values: [NSNumber]) {
        guard let codes = rogXPCEventCodes(values) else { return }
        handler(codes)
    }
}

/// A reply block that may fire once from an XPC queue, or never if the daemon
/// dies. The caller must be able to give up without freeing anything in use.
private final class XPCReplySink: @unchecked Sendable {
    enum Outcome {
        case reply([String: Any])
        case failed
        case timedOut
    }

    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var payload: [String: Any]?
    private var finished = false

    func deliver(_ dictionary: [String: Any]) { complete(with: dictionary) }
    func fail() { complete(with: nil) }

    func wait(_ timeout: TimeInterval) -> Outcome {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return .timedOut }
        lock.lock()
        let value = payload
        lock.unlock()
        return value.map(Outcome.reply) ?? .failed
    }

    private func complete(with dictionary: [String: Any]?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        payload = dictionary
        lock.unlock()
        semaphore.signal()
    }
}
