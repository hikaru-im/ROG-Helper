import Foundation
import ROGBridgeProtocol

/// The firmware profile string the bridge publishes. The bridge refuses to
/// start on any other DSDT, so this is a version guard, not a security check.
public let rogReviewedFirmwareProfile = ROG_ACPI_FIRMWARE_PROFILE

public enum ROGFanChannel: UInt32, CaseIterable, Sendable {
    case cpu = 0
    case gpu = 1
}

/// DSTS reports hundreds of RPM, so readings have 100 RPM resolution.
/// Zero is a valid reading, not evidence that a GPU is powered off.
public struct ROGFanSpeedReading: Sendable, Equatable {
    public let channel: ROGFanChannel
    public let rpm: UInt32
    public let rawValue: UInt64
    public let requestID: UInt64
    public let sampledAt: Date

    public init(channel: ROGFanChannel, rpm: UInt32, rawValue: UInt64,
                requestID: UInt64, sampledAt: Date) {
        self.channel = channel
        self.rpm = rpm
        self.rawValue = rawValue
        self.requestID = requestID
        self.sampledAt = sampledAt
    }
}

/// Reviewed GA503QR thermal policies. The firmware rejects anything else, and
/// these bounds are re-checked on the kernel side.
public enum ROGThermalModeLimits {
    public static let minimum: UInt32 = UInt32(ROG_ACPI_THERMAL_MODE_MIN)
    public static let maximum: UInt32 = UInt32(ROG_ACPI_THERMAL_MODE_MAX)
    public static let range = minimum...maximum
}

public struct ROGACPIBridgeCapability: Sendable, Equatable {
    public let rawValue: UInt32
    public let requestID: UInt64

    public init(rawValue: UInt32, requestID: UInt64) {
        self.rawValue = rawValue
        self.requestID = requestID
    }

    // These modes are known from the reviewed GA503QR setter, not from bit counting.
    public var modeCount: Int? { rawValue == ROG_ACPI_EXPECTED_CAPABILITY ? 3 : nil }
}

/// One accepted DEVS submission. `firmwareValue` is the raw integer the AML
/// method returned; it is not proof that the policy took effect.
public struct ROGACPIModeRequest: Sendable, Equatable {
    public let requestID: UInt64
    public let mode: UInt32
    public let firmwareValue: UInt64
    public let submittedAt: Date

    public init(requestID: UInt64, mode: UInt32, firmwareValue: UInt64, submittedAt: Date) {
        self.requestID = requestID
        self.mode = mode
        self.firmwareValue = firmwareValue
        self.submittedAt = submittedAt
    }
}

public struct ROGACPIBridgeMetadata: Sendable, Equatable {
    public let abi: UInt64
    public let supportsThermalModeWrite: Bool
    public let firmwareProfile: String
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

    public init(abi: UInt64, supportsThermalModeWrite: Bool, firmwareProfile: String,
                supportsFanSpeedRead: Bool = false, supportsFactoryFanCurveRead: Bool = false,
                supportsFanCurveWrite: Bool = false,
                supportsBatteryLimit: Bool = false,
                supportsScreenOverdrive: Bool = false,
                supportsOverdriveSupport: Bool = false,
                supportsKeyboardBrightnessWrite: Bool = false,
                supportsATKEvents: Bool = false,
                supportsATKEventPolling: Bool = false,
                supportsATKEventInitialization: Bool = false) {
        self.abi = abi
        self.supportsThermalModeWrite = supportsThermalModeWrite
        self.firmwareProfile = firmwareProfile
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
    }
}

/// Capability flags and firmware state that can be read without a write.
/// `batteryLimit` is a locally stored preference: DSTS 0x00120057 returns EC
/// status bits and G-Helper also keeps its `charge_limit` in app config.
public struct ROGDeviceControlStatus: Sendable, Equatable {
    public let supportsBatteryLimit: Bool
    public let supportsScreenOverdrive: Bool
    public let supportsOverdriveSupport: Bool
    public let supportsKeyboardBrightnessWrite: Bool
    public let supportsATKEvents: Bool
    public let supportsATKEventPolling: Bool
    public let supportsATKEventInitialization: Bool
    public let overdriveSupported: Bool
    public let overdriveEnabled: Bool

    public init(supportsBatteryLimit: Bool = false,
                supportsScreenOverdrive: Bool = false,
                supportsOverdriveSupport: Bool = false,
                supportsKeyboardBrightnessWrite: Bool = false,
                supportsATKEvents: Bool = false,
                supportsATKEventPolling: Bool = false,
                supportsATKEventInitialization: Bool = false,
                overdriveSupported: Bool = false,
                overdriveEnabled: Bool = false) {
        self.supportsBatteryLimit = supportsBatteryLimit
        self.supportsScreenOverdrive = supportsScreenOverdrive
        self.supportsOverdriveSupport = supportsOverdriveSupport
        self.supportsKeyboardBrightnessWrite = supportsKeyboardBrightnessWrite
        self.supportsATKEvents = supportsATKEvents
        self.supportsATKEventPolling = supportsATKEventPolling
        self.supportsATKEventInitialization = supportsATKEventInitialization
        self.overdriveSupported = overdriveSupported
        self.overdriveEnabled = overdriveEnabled
    }
}

public enum ROGACPIBridgeError: LocalizedError, Equatable {
    case bridgeUnavailable
    case permissionDenied
    case openFailed(Int32)
    /// No privileged daemon is installed or reachable, and this process is not root.
    case daemonUnavailable
    /// A firmware message was dispatched locally but its XPC reply was lost.
    /// This is not proof that the daemon/AML operation stopped or never ran.
    case connectionInterrupted
    /// The daemon answered but refused this caller. The string is its reason.
    case daemonRejected(String)
    case queryFailed(Int32)
    case incompatibleBridge
    case malformedResponse
    case evaluationFailed(UInt32, requestID: UInt64)
    case unexpectedObject(UInt32, requestID: UInt64)
    case unknownCapability(UInt64, requestID: UInt64)
    case invalidArguments
    case invalidMode(UInt32)
    case busy
    case timedOut
    case fanReadUnavailable
    case invalidFanReading(UInt64, requestID: UInt64)
    case fanCurveReadUnavailable
    case invalidFanCurve(String, requestID: UInt64)
    case fanCurveWriteUnavailable
    case staleFanCurveBaseline
    case fanCurveWriteRejected(UInt64, requestID: UInt64)
    case controlUnavailable
    case invalidControlValue(UInt64, requestID: UInt64)

    /// Neither event proves that an already dispatched AML call has stopped.
    public var requiresACPISessionStop: Bool {
        self == .timedOut || self == .connectionInterrupted
    }

    public var errorDescription: String? {
        switch self {
        case .bridgeUnavailable:
            return "未找到已匹配的 ROG ACPI bridge（可能未加载或固件不匹配）；性能模式仍不可用。"
        case .permissionDenied:
            return "打开 ROG ACPI bridge 被拒绝：能力查询需要 root 权限，普通管理员账号运行的 App 不会自动获得。"
        case .openFailed(let status):
            return String(format: "打开 ROG ACPI bridge 失败（0x%08x）：本机非 root 调用会被内核直接拒绝，此错误通常表示权限不足，而不是协议不支持；请用 sudo 运行，或安装 ROG 性能 helper。", status)
        case .daemonUnavailable:
            return "未安装或未启动 ROG 性能 helper（后台守护进程）；普通用户的性能模式写入需要它。"
        case .connectionInterrupted:
            return "等待 helper 回复时连接中断，无法确认请求是否已执行。连接中断不代表 AML 已取消；本次不会自动重试。"
        case .daemonRejected(let reason):
            return "ROG 性能 helper 拒绝了本次请求：\(reason)"
        case .queryFailed(let status):
            return String(format: "ACPI bridge 请求失败（0x%08x）", status)
        case .incompatibleBridge:
            return "ROG ACPI bridge 协议或固件 profile 不匹配，未提交请求。"
        case .malformedResponse:
            return "ACPI bridge 返回长度、协议标识或字段格式无效。"
        case .evaluationFailed(let status, let requestID):
            return String(format: "ACPI 查询 #%llu 执行失败（0x%08x）", requestID, status)
        case .unexpectedObject(let type, let requestID):
            return "ACPI 查询 #\(requestID) 返回对象类型 \(type)，预期为整数。"
        case .unknownCapability(let raw, let requestID):
            return String(format: "ACPI 查询 #%llu 返回未识别的能力值 0x%llx；不能据此启用性能控制。", requestID, raw)
        case .invalidArguments:
            return "用法：rog-helper performance-capability [--dry-run]；rog-helper performance <0-2> [--write]。"
        case .invalidMode(let mode):
            return "性能模式 \(mode) 超出已审阅范围（\(ROGThermalModeLimits.minimum)–\(ROGThermalModeLimits.maximum)），未提交。"
        case .busy:
            return "固件通道繁忙、排队过久或触发限频，本次未提交，不会自动重试。"
        case .timedOut:
            return "等待 helper 回复超时。超时不代表 AML 已取消，也不代表操作未发生；本次不会自动重试。"
        case .fanReadUnavailable:
            return "当前 helper 不支持读取风扇转速。"
        case .invalidFanReading(let raw, let requestID):
            return String(format: "风扇查询 #%llu 返回无效或超出保守显示范围的读数 0x%llx。", requestID, raw)
        case .fanCurveReadUnavailable:
            return "当前 helper 不支持读取厂家曲线。"
        case .invalidFanCurve(let reason, let requestID):
            return "厂家风扇曲线查询 #\(requestID) 无效：\(reason)"
        case .fanCurveWriteUnavailable:
            return "当前 bridge/helper 未授权自定义风扇曲线写入，本次未提交。"
        case .staleFanCurveBaseline:
            return "厂家预设已过期或已使用，请重新打开编辑器审查草稿；未提交。"
        case .fanCurveWriteRejected(let value, let requestID):
            return "风扇曲线请求 #\(requestID) 返回 \(value)，不是预期的 1；策略可能已部分改变，不能认定未发生。"
        case .controlUnavailable:
            return "当前 bridge/helper 不支持此设备控制。"
        case .invalidControlValue(let value, let requestID):
            return "设备控制请求 #\(requestID) 返回无法识别的值 0x\(String(value, radix: 16))。"
        }
    }
}
