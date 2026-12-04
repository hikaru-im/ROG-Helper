import Foundation
import ROGBridgeProtocol

/// Mach service name registered by the privileged ROG performance daemon.
public let rogBridgeXPCServiceName = "com.hikaru.rog-helper.bridge"

/// The only client identity the daemon serves. The daemon derives it from the
/// accepted connection's audit token (or, in the deployed 0.2.3 helper, its
/// peer PID), never from a message field.
public let rogBridgeXPCClientIdentifier = "com.hikaru.rog-helper"

/// Stable, machine-readable refusal codes. Keeping them as strings means the
/// client can map failures without linking against daemon internals.
public enum ROGBridgeXPCFailure: String, Sendable, CaseIterable {
    case daemonUnavailable
    case daemonNotAuthorized
    case daemonNotConfigured
    case daemonBusy
    case bridgeUnavailable
    case incompatibleBridge
    case invalidMode
    case evaluationFailed
    case unexpectedObject
    case unknownCapability
    case malformedResponse
    case daemonInternalError
    case fanReadUnavailable
    case invalidFanReading
    case fanCurveReadUnavailable
    case invalidFanCurve
    case fanCurveWriteUnavailable
    case staleFanCurveBaseline
    case fanCurveWriteRejected
    case controlUnavailable
    case invalidControlValue
}

public enum ROGBridgeXPCKey {
    public static let abi = "abi"
    public static let firmwareProfile = "firmwareProfile"
    public static let supportsThermalModeWrite = "supportsThermalModeWrite"
    public static let supportsFanSpeedRead = "supportsFanSpeedRead"
    public static let supportsFactoryFanCurveRead = "supportsFactoryFanCurveRead"
    public static let supportsFanCurveWrite = "supportsFanCurveWrite"
    public static let supportsBatteryLimit = "supportsBatteryLimit"
    public static let supportsScreenOverdrive = "supportsScreenOverdrive"
    public static let supportsOverdriveSupport = "supportsOverdriveSupport"
    public static let supportsKeyboardBrightnessWrite = "supportsKeyboardBrightnessWrite"
    public static let supportsATKEvents = "supportsATKEvents"
    public static let supportsATKEventPolling = "supportsATKEventPolling"
    public static let supportsATKEventInitialization = "supportsATKEventInitialization"
    public static let control = "control"
    public static let value = "value"
    public static let eventCode = "eventCode"
    public static let eventCodes = "eventCodes"
    public static let factoryRequestID = "factoryRequestID"
    public static let magic = "magic"
    public static let channel = "channel"
    public static let curveLength = "curveLength"
    public static let curveBytes = "curveBytes"
    public static let reserved = "reserved"
    public static let requestID = "requestID"
    public static let evaluationStatus = "evaluationStatus"
    public static let objectType = "objectType"
    public static let rawValue = "rawValue"
    public static let mode = "mode"
    public static let failure = "failure"
    public static let detail = "detail"
}

/// Numeric fields require exact integer NSNumbers, never booleans or floats.
public func rogXPCUnsigned(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
        return nil
    }
    switch String(cString: number.objCType) {
    case "c", "s", "i", "l", "q":
        let signed = number.int64Value
        return signed >= 0 ? UInt64(signed) : nil
    case "C", "S", "I", "L", "Q":
        return number.uint64Value
    default:
        return nil
    }
}

public func rogXPCFanPercentages(_ values: [NSNumber]) -> [UInt8]? {
    guard values.count == 8 else { return nil }
    let result = values.compactMap { value -> UInt8? in
        guard let integer = rogXPCUnsigned(value), integer <= 100 else { return nil }
        return UInt8(integer)
    }
    return result.count == 8 ? result : nil
}

/// Strictly typed event-code arrays; every entry must be an exact UInt32 integer.
public func rogXPCEventCodes(_ values: [NSNumber]) -> [UInt32]? {
    guard values.count <= Int(ROG_ACPI_ATK_EVENT_QUEUE_DEPTH) else { return nil }
    let result = values.compactMap { value -> UInt32? in
        guard let integer = rogXPCUnsigned(value), integer <= UInt32.max else { return nil }
        return UInt32(integer)
    }
    return result.count == values.count ? result : nil
}

public struct ROGBridgeXPCStatus: Equatable, Sendable {
    public let abi: UInt64
    public let firmwareProfile: String
    /// True only when the bridge supports writing *and* this caller is
    /// authorized for it. The caller cannot infer this on its own.
    public let supportsThermalModeWrite: Bool
    public let supportsFanSpeedRead: Bool
    public let supportsFactoryFanCurveRead: Bool
    public let supportsFanCurveWrite: Bool
    public let supportsBatteryLimit: Bool
    public let supportsScreenOverdrive: Bool
    public let supportsOverdriveSupport: Bool
    public let supportsKeyboardBrightnessWrite: Bool
    public let supportsATKEvents: Bool
    public let supportsATKEventPolling: Bool
    public let supportsATKEventInitialization: Bool
    public let failure: ROGBridgeXPCFailure?
    public let detail: String?

    public init(abi: UInt64, firmwareProfile: String, supportsThermalModeWrite: Bool,
                supportsFanSpeedRead: Bool = false,
                supportsFactoryFanCurveRead: Bool = false,
                supportsFanCurveWrite: Bool = false,
                supportsBatteryLimit: Bool = false,
                supportsScreenOverdrive: Bool = false,
                supportsOverdriveSupport: Bool = false,
                supportsKeyboardBrightnessWrite: Bool = false,
                supportsATKEvents: Bool = false,
                supportsATKEventPolling: Bool = false,
                supportsATKEventInitialization: Bool = false,
                failure: ROGBridgeXPCFailure? = nil, detail: String? = nil) {
        self.abi = abi
        self.firmwareProfile = firmwareProfile
        self.supportsThermalModeWrite = supportsThermalModeWrite
        self.supportsFanSpeedRead = supportsFanSpeedRead
        self.supportsFactoryFanCurveRead = supportsFactoryFanCurveRead
        self.supportsFanCurveWrite = supportsFanCurveWrite
        self.supportsBatteryLimit = supportsBatteryLimit
        self.supportsScreenOverdrive = supportsScreenOverdrive
        self.supportsOverdriveSupport = supportsOverdriveSupport
        self.supportsKeyboardBrightnessWrite = supportsKeyboardBrightnessWrite
        self.supportsATKEvents = supportsATKEvents
        self.supportsATKEventPolling = supportsATKEventPolling
        self.supportsATKEventInitialization = supportsATKEventInitialization
        self.failure = failure
        self.detail = detail
    }

    public init(failure: ROGBridgeXPCFailure, detail: String?) {
        self.init(abi: 0, firmwareProfile: "", supportsThermalModeWrite: false,
                  failure: failure, detail: detail)
    }

    public init?(dictionary: [String: Any]) {
        if let raw = dictionary[ROGBridgeXPCKey.failure] as? String {
            guard let failure = ROGBridgeXPCFailure(rawValue: raw) else { return nil }
            self.init(abi: 0, firmwareProfile: "", supportsThermalModeWrite: false,
                      failure: failure, detail: dictionary[ROGBridgeXPCKey.detail] as? String)
            return
        }
        guard let abi = rogXPCUnsigned(dictionary[ROGBridgeXPCKey.abi]),
              let profile = dictionary[ROGBridgeXPCKey.firmwareProfile] as? String,
              let write = dictionary[ROGBridgeXPCKey.supportsThermalModeWrite] as? Bool else { return nil }
        var curveWrite = false
        if let flag = dictionary[ROGBridgeXPCKey.supportsFanCurveWrite] {
            guard let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            curveWrite = number.boolValue
        }
        var eventPolling = false
        if let flag = dictionary[ROGBridgeXPCKey.supportsATKEventPolling] {
            guard let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            eventPolling = number.boolValue
        }
        var eventInitialization = false
        if let flag = dictionary[ROGBridgeXPCKey.supportsATKEventInitialization] {
            guard let number = flag as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            eventInitialization = number.boolValue
        }
        self.init(abi: abi, firmwareProfile: profile, supportsThermalModeWrite: write,
                  supportsFanSpeedRead: dictionary[ROGBridgeXPCKey.supportsFanSpeedRead] as? Bool ?? false,
                  supportsFactoryFanCurveRead: dictionary[ROGBridgeXPCKey.supportsFactoryFanCurveRead] as? Bool ?? false,
                  supportsFanCurveWrite: curveWrite,
                  supportsBatteryLimit: dictionary[ROGBridgeXPCKey.supportsBatteryLimit] as? Bool ?? false,
                  supportsScreenOverdrive: dictionary[ROGBridgeXPCKey.supportsScreenOverdrive] as? Bool ?? false,
                  supportsOverdriveSupport: dictionary[ROGBridgeXPCKey.supportsOverdriveSupport] as? Bool ?? false,
                  supportsKeyboardBrightnessWrite: dictionary[ROGBridgeXPCKey.supportsKeyboardBrightnessWrite] as? Bool ?? false,
                  supportsATKEvents: dictionary[ROGBridgeXPCKey.supportsATKEvents] as? Bool ?? false,
                  supportsATKEventPolling: eventPolling,
                  supportsATKEventInitialization: eventInitialization)
    }

    public var dictionary: [String: Any] {
        if let failure {
            var payload: [String: Any] = [ROGBridgeXPCKey.failure: failure.rawValue]
            if let detail { payload[ROGBridgeXPCKey.detail] = detail }
            return payload
        }
        return [
            ROGBridgeXPCKey.abi: NSNumber(value: abi),
            ROGBridgeXPCKey.firmwareProfile: firmwareProfile,
            ROGBridgeXPCKey.supportsThermalModeWrite: supportsThermalModeWrite,
            ROGBridgeXPCKey.supportsFanSpeedRead: supportsFanSpeedRead,
            ROGBridgeXPCKey.supportsFactoryFanCurveRead: supportsFactoryFanCurveRead,
            ROGBridgeXPCKey.supportsFanCurveWrite: supportsFanCurveWrite,
            ROGBridgeXPCKey.supportsBatteryLimit: supportsBatteryLimit,
            ROGBridgeXPCKey.supportsScreenOverdrive: supportsScreenOverdrive,
            ROGBridgeXPCKey.supportsOverdriveSupport: supportsOverdriveSupport,
            ROGBridgeXPCKey.supportsKeyboardBrightnessWrite: supportsKeyboardBrightnessWrite,
            ROGBridgeXPCKey.supportsATKEvents: supportsATKEvents,
            ROGBridgeXPCKey.supportsATKEventPolling: supportsATKEventPolling,
            ROGBridgeXPCKey.supportsATKEventInitialization: supportsATKEventInitialization
        ]
    }
}

/// The raw reply fields of one firmware evaluation, plus an optional refusal.
public struct ROGBridgeXPCResult: Equatable, Sendable {
    public let requestID: UInt64
    public let evaluationStatus: UInt32
    public let objectType: UInt32
    public let rawValue: UInt64
    public let mode: UInt32?
    public let failure: ROGBridgeXPCFailure?
    public let detail: String?

    public init(requestID: UInt64, evaluationStatus: UInt32, objectType: UInt32, rawValue: UInt64,
                mode: UInt32? = nil, failure: ROGBridgeXPCFailure? = nil, detail: String? = nil) {
        self.requestID = requestID
        self.evaluationStatus = evaluationStatus
        self.objectType = objectType
        self.rawValue = rawValue
        self.mode = mode
        self.failure = failure
        self.detail = detail
    }

    public init(failure: ROGBridgeXPCFailure, detail: String?) {
        self.init(requestID: 0, evaluationStatus: 0, objectType: 0, rawValue: 0,
                  failure: failure, detail: detail)
    }

    /// A refusal may still carry the raw reply fields, so a rejected evaluation
    /// stays diagnosable (request ID, status, object type, raw value).
    public init?(dictionary: [String: Any]) {
        let failure: ROGBridgeXPCFailure?
        if let raw = dictionary[ROGBridgeXPCKey.failure] as? String {
            guard let parsed = ROGBridgeXPCFailure(rawValue: raw) else { return nil }
            failure = parsed
        } else {
            failure = nil
        }
        if failure == nil {
            guard rogXPCUnsigned(dictionary[ROGBridgeXPCKey.rawValue]) != nil,
                  rogXPCUnsigned(dictionary[ROGBridgeXPCKey.requestID]) != nil,
                  let status = rogXPCUnsigned(dictionary[ROGBridgeXPCKey.evaluationStatus]), status <= UInt32.max,
                  let type = rogXPCUnsigned(dictionary[ROGBridgeXPCKey.objectType]), type <= UInt32.max else { return nil }
            if dictionary[ROGBridgeXPCKey.mode] != nil {
                guard let mode = rogXPCUnsigned(dictionary[ROGBridgeXPCKey.mode]), mode <= UInt32.max else { return nil }
            }
        }
        self.init(requestID: rogXPCUnsigned(dictionary[ROGBridgeXPCKey.requestID]) ?? 0,
                  evaluationStatus: UInt32(truncatingIfNeeded: rogXPCUnsigned(dictionary[ROGBridgeXPCKey.evaluationStatus]) ?? 0),
                  objectType: UInt32(truncatingIfNeeded: rogXPCUnsigned(dictionary[ROGBridgeXPCKey.objectType]) ?? 0),
                  rawValue: rogXPCUnsigned(dictionary[ROGBridgeXPCKey.rawValue]) ?? 0,
                  mode: rogXPCUnsigned(dictionary[ROGBridgeXPCKey.mode]).map { UInt32(truncatingIfNeeded: $0) },
                  failure: failure,
                  detail: dictionary[ROGBridgeXPCKey.detail] as? String)
    }

    public var dictionary: [String: Any] {
        var payload: [String: Any] = [
            ROGBridgeXPCKey.requestID: NSNumber(value: requestID),
            ROGBridgeXPCKey.evaluationStatus: NSNumber(value: evaluationStatus),
            ROGBridgeXPCKey.objectType: NSNumber(value: objectType),
            ROGBridgeXPCKey.rawValue: NSNumber(value: rawValue)
        ]
        if let mode { payload[ROGBridgeXPCKey.mode] = NSNumber(value: mode) }
        if let failure {
            payload[ROGBridgeXPCKey.failure] = failure.rawValue
            if let detail { payload[ROGBridgeXPCKey.detail] = detail }
        }
        return payload
    }
}

/// Typed actor handoff; Foundation dictionaries are constructed only after
/// leaving the executor so non-Sendable values never cross actor boundaries.
public struct ROGBridgeXPCCurveResult: Sendable {
    public let evaluation: ROGBridgeXPCResult
    public let magic: UInt32
    public let abi: UInt32
    public let channel: UInt32
    public let curveLength: UInt32
    public let reserved: UInt32
    public let bytes: [UInt8]
    public let factoryRequestID: UInt64?

    public init(evaluation: ROGBridgeXPCResult, magic: UInt32 = 0, abi: UInt32 = 0,
                channel: UInt32 = 0, curveLength: UInt32 = 0, reserved: UInt32 = 0, bytes: [UInt8] = [],
                factoryRequestID: UInt64? = nil) {
        self.evaluation = evaluation
        self.magic = magic
        self.abi = abi
        self.channel = channel
        self.curveLength = curveLength
        self.reserved = reserved
        self.bytes = bytes
        self.factoryRequestID = factoryRequestID
    }

    public var dictionary: [String: Any] {
        var payload = evaluation.dictionary
        payload[ROGBridgeXPCKey.magic] = NSNumber(value: magic)
        payload[ROGBridgeXPCKey.abi] = NSNumber(value: abi)
        payload[ROGBridgeXPCKey.channel] = NSNumber(value: channel)
        payload[ROGBridgeXPCKey.curveLength] = NSNumber(value: curveLength)
        payload[ROGBridgeXPCKey.reserved] = NSNumber(value: reserved)
        payload[ROGBridgeXPCKey.curveBytes] = bytes.map { NSNumber(value: $0) }
        if let factoryRequestID { payload[ROGBridgeXPCKey.factoryRequestID] = NSNumber(value: factoryRequestID) }
        return payload
    }
}

/// The whole daemon surface. There is no selector, method ID, device ID or
/// generic buffer parameter: curve submissions carry only eight percentages and
/// a daemon-issued baseline identity, never caller-controlled temperature bytes.
@objc public protocol ROGBridgeXPCService {
    func bridgeStatus(withReply reply: @escaping ([String: Any]) -> Void)
    func queryCapability(withReply reply: @escaping ([String: Any]) -> Void)
    func requestThermalMode(_ mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void)
    func queryFanSpeed(_ channel: UInt32, withReply reply: @escaping ([String: Any]) -> Void)
    func queryFactoryFanCurve(_ channel: UInt32, mode: UInt32, withReply reply: @escaping ([String: Any]) -> Void)
    func requestFanCurve(_ channel: UInt32, mode: UInt32, factoryRequestID: UInt64,
                         percentages: [NSNumber], withReply reply: @escaping ([String: Any]) -> Void)
    func queryControl(_ control: UInt32, withReply reply: @escaping ([String: Any]) -> Void)
    func setControl(_ control: UInt32, value: UInt32, withReply reply: @escaping ([String: Any]) -> Void)
    func drainATKEvents(withReply reply: @escaping ([String: Any]) -> Void)
    func subscribeATKEvents(endpoint: NSXPCListenerEndpoint,
                            withReply reply: @escaping ([String: Any]) -> Void)
}

/// The daemon calls this exported client object for every ATK ACPI event.
/// A one-way NSXPC reply block can only be invoked once, so it is not a sink.
@objc public protocol ROGATKEventSinkProtocol {
    func receiveATKEvents(_ codes: [NSNumber])
}
