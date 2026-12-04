import Foundation

import ROGACPIBridgeKit
import ROGBridgeProtocol

enum AppFeature {
    case brightness, rgb, performance, fan, touchpad, shortcuts
}

enum DeviceControlVerificationError: LocalizedError, Equatable {
    case screenOverdrive(expected: Bool, actual: Bool)

    var errorDescription: String? {
        switch self {
        case let .screenOverdrive(expected, actual):
            return "Overdrive \(expected ? "开启" : "关闭")请求返回成功，但固件回读为\(actual ? "开启" : "关闭")；界面已保留实际状态。"
        }
    }
}

/// UI availability combines device capability with the controls implemented
/// by this app. A profile marked verified cannot enable an absent handler.
enum AppFeatureAvailability: Equatable {
    case available
    case unavailable(String)

    var isAvailable: Bool { self == .available }

    var reason: String? {
        if case let .unavailable(reason) = self { return reason }
        return nil
    }

    static func pending(_ state: SupportState) -> Self {
        switch state {
        case .unsupported: return .unavailable("设备不支持")
        case .experimental: return .unavailable("待验证，暂不可用")
        case .planned, .verified: return .unavailable("功能待接入")
        }
    }
}

/// Owns the synchronous HID service so UI reads and writes are serialized
/// away from the main actor.
protocol AppHardwareSession: Actor {
    func keyboardState() throws -> KeyboardState
    func setBrightness(level: Int) throws
    func setEffect(_ effect: AuraEffect, speed: Int) throws
    func cpuTelemetry() throws -> CPUTelemetrySnapshot
    func performanceStatus() async throws -> PerformanceChannelStatus
    func requestThermalMode(_ mode: UInt32) async throws -> ROGACPIModeRequest
    func fanSpeed(_ channel: ROGFanChannel) async throws -> ROGFanSpeedReading
    func factoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) async throws -> ROGFactoryFanCurve
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) async throws -> ROGFanCurveSubmission
    func performShortcutAction(_ action: ShortcutAction) throws
    func deviceControlStatus() async throws -> ROGDeviceControlStatus
    func setBatteryLimit(_ limit: UInt32) async throws
    func setScreenOverdrive(_ enabled: Bool) async throws
    func setACPIKeyboardBrightness(_ level: UInt32) async throws
    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws
    /// Drops any cached helper connection, e.g. before the helper is replaced.
    func resetPerformanceConnection() async
}

extension AppHardwareSession {
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) async throws -> ROGFanCurveSubmission {
        throw ROGACPIBridgeError.fanCurveWriteUnavailable
    }

    func resetPerformanceConnection() async {}

    func deviceControlStatus() async throws -> ROGDeviceControlStatus {
        .init()
    }

    func setBatteryLimit(_ limit: UInt32) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func setScreenOverdrive(_ enabled: Bool) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func setACPIKeyboardBrightness(_ level: UInt32) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }
}

/// One capability probe plus the writability the channel reported for this
/// process. Writability is never supplied by the UI or a stored constant.
struct PerformanceChannelStatus: Sendable, Equatable {
    let capability: ROGACPIBridgeCapability
    let canWrite: Bool
    var canWriteFanCurves: Bool = false
    var controls: ROGDeviceControlStatus = .init()
}

enum ROGDeviceControlProbePolicy {
    /// Optional display reads may degrade independently, but an uncertain XPC
    /// reply must still reach the app's session-stop latch.
    static func optional<T>(_ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch let error as ROGACPIBridgeError where error.requiresACPISessionStop {
            throw error
        } catch {
            return nil
        }
    }
}

/// Performance work uses a separate actor because the ACPI bridge may block
/// while firmware evaluates WMNB. HID and CPU calls should remain schedulable
/// while that call is in flight.
protocol PerformanceControlSession: Actor {
    func performanceStatus() async throws -> PerformanceChannelStatus
    func requestThermalMode(_ mode: UInt32) async throws -> ROGACPIModeRequest
    func fanSpeed(_ channel: ROGFanChannel) async throws -> ROGFanSpeedReading
    func factoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) async throws -> ROGFactoryFanCurve
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) async throws -> ROGFanCurveSubmission
    func deviceControlStatus() async throws -> ROGDeviceControlStatus
    func setBatteryLimit(_ limit: UInt32) async throws
    func setScreenOverdrive(_ enabled: Bool) async throws
    func setACPIKeyboardBrightness(_ level: UInt32) async throws
    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws
    func resetConnection()
}

extension PerformanceControlSession {
    func requestFanCurve(_ request: ROGFanCurveWriteRequest) async throws -> ROGFanCurveSubmission {
        throw ROGACPIBridgeError.fanCurveWriteUnavailable
    }

    func resetConnection() {}

    func deviceControlStatus() async throws -> ROGDeviceControlStatus { .init() }

    func setBatteryLimit(_ limit: UInt32) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func setScreenOverdrive(_ enabled: Bool) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func setACPIKeyboardBrightness(_ level: UInt32) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws {
        throw ROGACPIBridgeError.controlUnavailable
    }
}

actor ROGPerformanceSession: PerformanceControlSession {
    private var client: ROGACPIBridgeClient?

    func resetConnection() { client = nil }

    func factoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) throws -> ROGFactoryFanCurve {
        do { return try current().queryFactoryFanCurve(channel, mode: mode) }
        catch { client = nil; throw error }
    }

    func fanSpeed(_ channel: ROGFanChannel) throws -> ROGFanSpeedReading {
        do { return try current().queryFanSpeed(channel) }
        catch { client = nil; throw error }
    }

    func performanceStatus() throws -> PerformanceChannelStatus {
        do {
            let active = try current()
            let capability = try active.queryPerformanceCapability()
            let controls = try Self.probeDeviceControls(active)
            return PerformanceChannelStatus(capability: capability,
                                            canWrite: active.canRequestThermalMode,
                                            canWriteFanCurves: active.canRequestFanCurve,
                                            controls: controls)
        } catch {
            // Re-discover the channel after a daemon restart, a helper upgrade,
            // or a bridge load/unload.
            client = nil
            throw error
        }
    }

    private static func probeDeviceControls(_ client: ROGACPIBridgeClient) throws -> ROGDeviceControlStatus {
        let metadata = client.metadata
        var overdriveSupported = false
        var overdriveEnabled = false
        if metadata.supportsOverdriveSupport {
            overdriveSupported = (try ROGDeviceControlProbePolicy.optional {
                try client.queryOverdriveSupport()
            }) ?? false
        }
        if metadata.supportsScreenOverdrive {
            overdriveEnabled = (try ROGDeviceControlProbePolicy.optional {
                try client.queryScreenOverdrive()
            }) ?? false
        }
        // Battery DSTS exposes EC status only. Its result is deliberately not
        // interpreted as a configured charge limit or shown as a current value.
        return ROGDeviceControlStatus(
            supportsBatteryLimit: metadata.supportsBatteryLimit,
            supportsScreenOverdrive: metadata.supportsScreenOverdrive,
            supportsOverdriveSupport: metadata.supportsOverdriveSupport,
            supportsKeyboardBrightnessWrite: metadata.supportsKeyboardBrightnessWrite,
            supportsATKEvents: metadata.supportsATKEvents,
            supportsATKEventPolling: metadata.supportsATKEventPolling,
            supportsATKEventInitialization: metadata.supportsATKEventInitialization,
            overdriveSupported: overdriveSupported,
            overdriveEnabled: overdriveEnabled)
    }

    func deviceControlStatus() throws -> ROGDeviceControlStatus {
        do { return try Self.probeDeviceControls(current()) }
        catch { client = nil; throw error }
    }

    func setBatteryLimit(_ limit: UInt32) async throws {
        do { try current().requestBatteryLimit(limit) }
        catch { client = nil; throw error }
    }

    func setScreenOverdrive(_ enabled: Bool) async throws {
        do { try current().requestScreenOverdrive(enabled) }
        catch { client = nil; throw error }
    }

    func setACPIKeyboardBrightness(_ level: UInt32) async throws {
        do { try current().requestKeyboardBrightness(level) }
        catch { client = nil; throw error }
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws {
        do { try current().subscribeATKEvents(handler) }
        catch { client = nil; throw error }
    }

    func requestThermalMode(_ mode: UInt32) async throws -> ROGACPIModeRequest {
        do {
            return try current().requestThermalMode(mode)
        } catch {
            client = nil
            throw error
        }
    }

    func requestFanCurve(_ request: ROGFanCurveWriteRequest) throws -> ROGFanCurveSubmission {
        do { return try current().requestFanCurve(request) }
        catch { client = nil; throw error }
    }

    private func current() throws -> ROGACPIBridgeClient {
        if let client { return client }
        let created = try ROGACPIBridgeClient()
        client = created
        return created
    }
}

actor ROGHardwareSession: AppHardwareSession {
    private let profile: ROGDeviceProfile
    private lazy var service: any ROGService = HIDController(profile: profile)
    private let systemControl: any SystemControlBackend
    private var telemetry: AMDProcessorTelemetry?
    private let performanceSession: any PerformanceControlSession

    init(
        profile: ROGDeviceProfile,
        systemControl: any SystemControlBackend = MacOSSystemControl(),
        performanceSession: any PerformanceControlSession = ROGPerformanceSession()
    ) {
        self.profile = profile
        self.systemControl = systemControl
        self.performanceSession = performanceSession
    }

    func keyboardState() throws -> KeyboardState {
        try service.keyboardState()
    }

    func setBrightness(level: Int) throws {
        try service.setKeyboardBacklight(level: level, write: true)
    }

    func setEffect(_ effect: AuraEffect, speed: Int) throws {
        _ = try service.setKeyboardEffect(effect, colors: [], speed: speed, write: true)
    }

    func cpuTelemetry() throws -> CPUTelemetrySnapshot {
        if telemetry == nil { telemetry = try AMDProcessorTelemetry() }
        do {
            return try telemetry!.snapshot()
        } catch {
            // A driver can be unloaded/reloaded while the app is running. Drop
            // the connection so the next sample can recover cleanly.
            telemetry = nil
            throw error
        }
    }

    func performanceStatus() async throws -> PerformanceChannelStatus {
        try await performanceSession.performanceStatus()
    }

    func requestThermalMode(_ mode: UInt32) async throws -> ROGACPIModeRequest {
        try await performanceSession.requestThermalMode(mode)
    }

    func fanSpeed(_ channel: ROGFanChannel) async throws -> ROGFanSpeedReading {
        try await performanceSession.fanSpeed(channel)
    }

    func requestFanCurve(_ request: ROGFanCurveWriteRequest) async throws -> ROGFanCurveSubmission {
        try await performanceSession.requestFanCurve(request)
    }

    func factoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) async throws -> ROGFactoryFanCurve {
        try await performanceSession.factoryFanCurve(channel, mode: mode)
    }

    func deviceControlStatus() async throws -> ROGDeviceControlStatus {
        try await performanceSession.deviceControlStatus()
    }

    func setBatteryLimit(_ limit: UInt32) async throws {
        try await performanceSession.setBatteryLimit(limit)
    }

    func setScreenOverdrive(_ enabled: Bool) async throws {
        try await performanceSession.setScreenOverdrive(enabled)
    }

    func setACPIKeyboardBrightness(_ level: UInt32) async throws {
        try await performanceSession.setACPIKeyboardBrightness(level)
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws {
        try await performanceSession.subscribeATKEvents(handler)
    }

    func resetPerformanceConnection() async {
        await performanceSession.resetConnection()
    }

    func performShortcutAction(_ action: ShortcutAction) throws {
        switch action {
        case let .adjustDisplayBrightness(delta):
            _ = try systemControl.adjustDisplayBrightness(delta: Double(delta) * 0.1)
        case .sleep:
            try systemControl.requestSleep()
        case .toggleMicrophoneMute:
            _ = try systemControl.toggleMicrophoneMute()
        default:
            throw SystemControlError.operationFailed("快捷键动作", -1)
        }
    }
}

/// Records only this session's submissions, never live policy or ownership.
enum ROGFanSubmissionState: Equatable {
    case notAttempted
    case submitting
    case submitted(ROGFanCurveSubmission)
    case uncertain(String)
    case invalidated(String)
}

enum ThermalProfileRestoreState: Equatable {
    case idle
    case restoringMode
    case restoringCurves
    case complete
    case blocked(String)
}

private enum SavedFanCurveApplyResult {
    case notConfigured
    case applied
    case failed
}

@MainActor
final class ROGAppModel {
    let profile: ROGDeviceProfile
    let session: any AppHardwareSession
    private let installationHealthChecker: any InstallationHealthChecking
    private let helperInstaller: any HelperInstalling
    private let deviceControlStore: DeviceControlStore
    private let thermalPreferenceStore: ThermalPreferenceStore
    private let automaticThermalRestoreEnabled: Bool
    private let eventSubscriptionGate: any ACPIEventSubscriptionGating
    private(set) var isInstallingHelper = false
    private(set) var helperInstallError: String?
    private(set) var installationHealthReport: InstallationHealthReport?
    private(set) var installationHealthError: String?
    private var installationHealthNotice: String?
    private(set) var isCheckingInstallationHealth = false
    private var observers: [UUID: @MainActor () -> Void] = [:]
    private(set) var keyboardState: KeyboardState?
    private(set) var lastWrittenBrightness: Int?
    private(set) var brightnessIsFirmwareReported = false
    private(set) var currentEffect: AuraEffect?
    private(set) var currentEffectSpeed: Int?
    private(set) var currentEffectIsFirmwareReported = false
    private(set) var auraCapability: AuraCapability?
    private(set) var isBusy = false
    private(set) var hasRefreshed = false
    private(set) var errorMessage: String?
    private(set) var actionMessage: String?
    private(set) var cpuTelemetry: CPUTelemetrySnapshot?
    private(set) var cpuHistory = CPUTelemetryHistory()
    private(set) var cpuTelemetryError: String?
    private(set) var performanceCapability: ROGACPIBridgeCapability?
    private(set) var performanceWriteAuthorized = false
    private(set) var fanCurveWriteAuthorized = false
    private(set) var isSubmittingFanCurves = false
    private(set) var fanSubmissionStates: [ROGFanChannel: ROGFanSubmissionState] = [:]
    private(set) var performanceCapabilityError: String?
    private(set) var isRefreshingPerformanceCapability = false
    private(set) var isSubmittingPerformanceMode = false
    /// User-selected restore target. It remains stable across sleep and launch.
    private(set) var targetPerformanceMode: PerformanceMode
    private(set) var lastSubmittedMode: PerformanceMode?
    private(set) var lastSubmittedModeAt: Date?
    private(set) var thermalProfileRestoreState: ThermalProfileRestoreState = .idle
    private var restoredThermalSessionGeneration: UInt64?
    private(set) var isShortcutMonitoring = false
    private(set) var shortcutEvents: [ROGShortcutEvent] = []
    private(set) var shortcutFeedback: ShortcutFeedback?
    private var isRefreshingCPU = false
    private(set) var performanceCapabilityFailure: ROGACPIBridgeError?
    private(set) var deviceControls = ROGDeviceControlStatus()
    private(set) var batteryChargeLimit: UInt32?
    private(set) var isApplyingDeviceControl = false
    private(set) var isATKEventMonitoring = false
    private(set) var hasObservedATKEvent = false
    private var lastShortcutCode: UInt8?
    private var lastShortcutSource: ROGShortcutEvent.Source?
    private var lastShortcutReceivedAt: Date?
    private(set) var fanReadings: [ROGFanChannel: ROGFanSpeedReading] = [:]
    private(set) var fanErrors: [ROGFanChannel: String] = [:]
    private(set) var isReadingFans = false
    /// True while a background RPM sample owns the single-request gate.
    private(set) var isPollingFans = false
    private var fanPollWaiters: [CheckedContinuation<Void, Never>] = []
    /// Timeout or loss of an in-flight XPC reply never proves AML has stopped.
    /// All ACPI entry points stay closed for the remainder of this App session.
    private(set) var acpiSessionStopReason: ROGACPIBridgeError?
    var acpiRequestTimedOut: Bool { acpiSessionStopReason == .timedOut }
    private var acpiSessionGeneration: UInt64 = 0
    /// The audit store is opened before any work. A corrupt file remains closed
    /// until an explicit, persisted factory-control restore is accepted.
    private let fanWriteAudit: ROGFanWriteAuditStore
    /// Per-fan maximum RPM, as G-Helper's `fan_max_*` settings.
    let fanMax: FanMaxStore
    private(set) var isCalibratingFans = false
    /// Progress or result of the last full-speed calibration in this session.
    private(set) var fanCalibrationStatus: String?
    /// Interval between calibration samples; G-Helper uses one second.
    var fanCalibrationSampleInterval: Duration = .milliseconds(1050)
    private(set) var selectedFactoryCurveMode: PerformanceMode = .balanced
    private(set) var factoryFanCurves: [ROGFanChannel: ROGFactoryFanCurve] = [:]
    private(set) var factoryFanCurveErrors: [ROGFanChannel: String] = [:]
    private(set) var isReadingFactoryCurves = false
    private var factoryCurveGeneration: UInt64 = 0
    private let now: () -> Date

    init(profile: ROGDeviceProfile, session: any AppHardwareSession,
         fanWriteAudit: ROGFanWriteAuditStore = .disabled,
         fanMax: FanMaxStore = FanMaxStore(defaults: nil),
         installationHealthChecker: any InstallationHealthChecking = UnavailableInstallationHealthChecker(),
         helperInstaller: any HelperInstalling = UnavailableHelperInstaller(),
         deviceControlStore: DeviceControlStore = .shared,
         thermalPreferenceStore: ThermalPreferenceStore = ThermalPreferenceStore(defaults: nil),
         automaticThermalRestoreEnabled: Bool = false,
         eventSubscriptionGate: any ACPIEventSubscriptionGating = DisabledACPIEventSubscriptionGate(),
         now: @escaping () -> Date = Date.init) {
        self.profile = profile
        self.session = session
        self.installationHealthChecker = installationHealthChecker
        self.helperInstaller = helperInstaller
        self.deviceControlStore = deviceControlStore
        self.thermalPreferenceStore = thermalPreferenceStore
        self.automaticThermalRestoreEnabled = automaticThermalRestoreEnabled
        self.eventSubscriptionGate = eventSubscriptionGate
        self.fanWriteAudit = fanWriteAudit
        self.fanMax = fanMax
        self.now = now
        self.batteryChargeLimit = deviceControlStore.batteryLimit
        let savedMode = thermalPreferenceStore.targetMode
        targetPerformanceMode = profile.capabilities.performance.modes.contains(savedMode)
            ? savedMode : .balanced
        selectedFactoryCurveMode = targetPerformanceMode
    }

    var canSetBrightness: Bool {
        keyboardState != nil && !isBusy && availability(of: .brightness).isAvailable
    }

    var canSetEffect: Bool {
        keyboardState != nil && !isBusy && availability(of: .rgb).isAvailable
    }

    func availability(of feature: AppFeature) -> AppFeatureAvailability {
        let capabilities = profile.capabilities
        switch feature {
        case .brightness:
            guard capabilities.keyboard.canWriteBrightness else { return .unavailable("设备不支持亮度调节") }
            if case .hidFeature(AuraProtocol.brightnessReportID) = profile.backends.keyboardBacklight {
                return .available
            }
            return .unavailable("功能待接入")
        case .rgb:
            guard !capabilities.keyboard.effects.isEmpty else {
                return .unavailable("设备不支持灯效")
            }
            guard keyboardState != nil else {
                return .unavailable("连接设备后可调节灯效")
            }
            return .available
        case .performance:
            guard !capabilities.performance.modes.isEmpty else { return .pending(.unsupported) }
            // Writable only when the channel said so for this process: an
            // installed helper, a matching bridge, and an authorized caller.
            if performanceWriteAuthorized && performanceCapability != nil { return .available }
            return .pending(capabilities.performance.state)
        case .fan:
            let states = capabilities.fan.channels.values
            if states.allSatisfy({ $0 == .unsupported }) { return .pending(.unsupported) }
            return .pending(states.contains(.experimental) ? .experimental : .planned)
        case .touchpad:
            return .pending(capabilities.touchpad.toggle)
        case .shortcuts:
            return .pending(capabilities.shortcuts.state)
        }
    }

    var connectionTitle: String {
        if isBusy { return keyboardState == nil ? "正在连接…" : "正在处理…" }
        if keyboardState != nil { return "设备已连接" }
        return hasRefreshed ? "设备未连接" : "等待连接"
    }

    var brightnessSummary: String {
        if let level = lastWrittenBrightness {
        let prefix = brightnessIsFirmwareReported ? "当前亮度" : "上次固件确认"
            return "\(prefix)：\(Self.brightnessTitle(level))"
        }
        return "当前亮度：未返回"
    }

    var effectSummary: String {
        guard let effect = currentEffect else { return "当前灯效：未返回" }
        let prefix = currentEffectIsFirmwareReported ? "当前灯效" : "上次固件确认"
        if effect.usesSpeed, let speed = currentEffectSpeed {
            return "\(prefix)：\(effect.displayName) · \(Self.effectSpeedTitle(speed))"
        }
        return "\(prefix)：\(effect.displayName)"
    }

    var shortcutMonitorSummary: String {
        if isATKEventMonitoring {
            return hasObservedATKEvent ? "ACPI 事件" : "ACPI 监听（HID 兜底）"
        }
        if isShortcutMonitoring { return "HID 回退" }
        return "监听不可用"
    }

    var performanceCapabilitySummary: String {
        guard !profile.capabilities.performance.modes.isEmpty else { return "设备不支持" }
        if acpiRequestTimedOut { return "ACPI 请求超时；本次会话已停用性能与风扇请求" }
        if acpiSessionStopReason == .connectionInterrupted { return "ACPI 连接中断、请求结果未知；本次会话已停用性能与风扇请求" }
        if isRefreshingPerformanceCapability { return "正在查询 ACPI bridge…" }
        if performanceCapability != nil {
            if isSubmittingPerformanceMode { return "正在提交性能模式…" }
            if let mode = lastSubmittedMode { return "当前会话已恢复：\(mode.displayName)" }
            if performanceWriteAuthorized {
                return "目标档位：\(targetPerformanceMode.displayName)"
            }
            return "已确认三档能力；只读（写入未授权）"
        }
        if let error = performanceCapabilityFailure {
            switch error {
            case .bridgeUnavailable:
                return "ACPI bridge 未加载"
            case .incompatibleBridge:
                return "ACPI bridge 不匹配"
            case .daemonUnavailable:
                return "性能 helper 未安装或未启动"
            case .daemonRejected(let reason):
                return "helper 拒绝：\(reason)"
            case .permissionDenied, .openFailed:
                return "需要授权：普通用户无法打开 ACPI bridge"
            default:
                return "固件能力返回异常"
            }
        }
        if performanceCapabilityError != nil { return "固件能力返回异常" }
        return "尚未查询"
    }

    var latestShortcutSummary: String {
        guard let event = shortcutEvents.last else { return "最近事件：暂无" }
        let mapping = profile.capabilities.shortcuts.eventNames[event.code]
            .map { " · 参考映射：\($0)" } ?? ""
        return "最近事件：\(event.summary)\(mapping)"
    }

    func setShortcutMonitoring(_ active: Bool) {
        isShortcutMonitoring = active
        notify()
    }

    func setATKEventMonitoring(_ active: Bool) {
        isATKEventMonitoring = active
        if !active { hasObservedATKEvent = false }
        if active { isShortcutMonitoring = true }
        notify()
    }

    func recordShortcutEvent(_ event: ROGShortcutEvent) {
        isShortcutMonitoring = true
        shortcutEvents.append(event)
        if shortcutEvents.count > 20 { shortcutEvents.removeFirst(shortcutEvents.count - 20) }
        notify()
    }

    func handleShortcutEvent(_ event: ROGShortcutEvent) async {
        if event.source == .acpi && !hasObservedATKEvent {
            hasObservedATKEvent = true
            notify()
        }
        let receivedAt = event.receivedAt
        let interval = receivedAt.timeIntervalSince(lastShortcutReceivedAt ?? .distantPast)
        // HID is immediate while ACPI is polled every 250 ms. A duplicate can
        // therefore arrive across sources later than two events from one source.
        let dedupeWindow = lastShortcutSource != nil && lastShortcutSource != event.source ? 0.4 : 0.25
        if let lastShortcutCode, lastShortcutCode == event.code,
           interval >= 0, interval < dedupeWindow {
            return
        }
        lastShortcutCode = event.code
        lastShortcutSource = event.source
        lastShortcutReceivedAt = receivedAt
        recordShortcutEvent(event)
        guard let action = profile.capabilities.shortcuts.actions[event.code] else { return }
        let eventName = profile.capabilities.shortcuts.eventNames[event.code]
        switch action {
        case .monitorOnly:
            showFeedback(
                title: eventName ?? "已识别快捷键",
                detail: "当前仅监听输入事件",
                symbolName: "keyboard.fill",
                tone: .info
            )
        case .cyclePerformanceMode:
            // Fn+F5 drives the reviewed thermal setter. The feedback never claims
            // the mode is active, because the firmware cannot report it.
            await cyclePerformanceMode()
        case .toggleTouchpad, .toggleAirplane,
             .customFnF4, .customRog, .customM3:
            showFeedback(
                title: eventName ?? "快捷键已识别",
                detail: "功能尚未接入",
                symbolName: symbolName(for: action),
                tone: .info
            )
        case .adjustDisplayBrightness, .sleep, .toggleMicrophoneMute:
            if case .sleep = action {
                showFeedback(title: "正在进入睡眠", detail: eventName,
                             symbolName: "moon.zzz.fill", tone: .info)
            }
            do {
                try await session.performShortcutAction(action)
                switch action {
                case .adjustDisplayBrightness:
                    actionMessage = "已调节屏幕亮度。"
                    showFeedback(
                        title: displayBrightnessTitle(for: action), detail: eventName,
                        symbolName: "sun.max.fill"
                    )
                case .sleep:
                    actionMessage = "已请求系统休眠。"
                    showFeedback(title: "已请求系统休眠", detail: eventName,
                                 symbolName: "moon.zzz.fill", tone: .success)
                case .toggleMicrophoneMute:
                    actionMessage = "已切换默认麦克风静音。"
                    showFeedback(title: "麦克风静音已切换", detail: eventName,
                                 symbolName: "mic.slash.fill")
                default:
                    break
                }
                notify()
            } catch {
                actionMessage = "快捷键动作失败：\(error.localizedDescription)"
                showFeedback(title: "快捷键动作失败", detail: error.localizedDescription,
                             symbolName: "exclamationmark.triangle.fill", tone: .failure)
                notify()
            }
        case let .adjustBrightness(delta):
            await adjustBrightness(delta: delta)
        }
    }

    /// A successful subscription only proves that INIT and the bridge accepted
    /// the request. HID remains a passive fallback even after ACPI starts
    /// delivering, so a later queue failure or wake transition cannot remove
    /// the only working shortcut path.
    func startACPIEventMonitoring(forceRestart: Bool = false) async {
        guard deviceControls.supportsATKEventPolling,
              deviceControls.supportsATKEventInitialization,
              forceRestart || !isATKEventMonitoring,
              await eventSubscriptionGate.shouldAttempt(),
              canStartACPIRequest else { return }
        if forceRestart {
            isATKEventMonitoring = false
            hasObservedATKEvent = false
            notify()
        }
        do {
            try await session.subscribeATKEvents { [weak self] codes in
                Task { @MainActor in
                    guard let self else { return }
                    for rawCode in codes {
                        guard let event = ROGShortcutEventDecoder.decodeATKCode(rawCode, at: self.now()) else { continue }
                        await self.handleShortcutEvent(event)
                    }
                }
            }
            setATKEventMonitoring(true)
        } catch {
            noteACPIRequestFailure(error)
        }
    }

    private func applyDeviceControl(_ operation: @escaping () async throws -> Void,
                                    success: @MainActor @escaping () -> Void) async {
        await waitForFanPoll()
        guard canStartACPIRequest, !isApplyingDeviceControl else { return }
        isApplyingDeviceControl = true
        notify()
        defer { isApplyingDeviceControl = false; notify() }
        do {
            try await operation()
            success()
            actionMessage = nil
            errorMessage = nil
        } catch {
            noteACPIRequestFailure(error)
            errorMessage = error.localizedDescription
        }
    }

    func setBatteryChargeLimit(_ limit: UInt32) async {
        guard deviceControls.supportsBatteryLimit,
              DeviceControlStore.batteryLimits.contains(limit) else { return }
        await applyDeviceControl {
            try await self.session.setBatteryLimit(limit)
        } success: { [weak self] in
            guard let self else { return }
            self.deviceControlStore.setBatteryLimit(limit)
            self.batteryChargeLimit = limit
        }
    }

    func setScreenOverdrive(_ enabled: Bool) async {
        guard deviceControls.supportsScreenOverdrive,
              deviceControls.supportsOverdriveSupport,
              deviceControls.overdriveSupported else { return }
        await applyDeviceControl {
            try await self.session.setScreenOverdrive(enabled)
            let observed = try await self.session.deviceControlStatus()
            guard observed.overdriveEnabled == enabled else {
                throw DeviceControlVerificationError.screenOverdrive(
                    expected: enabled, actual: observed.overdriveEnabled)
            }
        } success: { [weak self] in
            guard let self else { return }
            self.deviceControls = ROGDeviceControlStatus(
                supportsBatteryLimit: self.deviceControls.supportsBatteryLimit,
                supportsScreenOverdrive: self.deviceControls.supportsScreenOverdrive,
                supportsOverdriveSupport: self.deviceControls.supportsOverdriveSupport,
                supportsKeyboardBrightnessWrite: self.deviceControls.supportsKeyboardBrightnessWrite,
                supportsATKEvents: self.deviceControls.supportsATKEvents,
                supportsATKEventPolling: self.deviceControls.supportsATKEventPolling,
                supportsATKEventInitialization: self.deviceControls.supportsATKEventInitialization,
                overdriveSupported: self.deviceControls.overdriveSupported,
                overdriveEnabled: enabled)
        }
    }

    /// Explicit ACPI backlight path for future Fn event integration. The UI's
    /// normal brightness control remains the hardware-verified HID/Aura path.
    func setACPIKeyboardBrightness(_ level: UInt32) async {
        guard deviceControls.supportsKeyboardBrightnessWrite,
              level <= ROG_ACPI_KEYBOARD_BRIGHTNESS_MAX else { return }
        await applyDeviceControl {
            try await self.session.setACPIKeyboardBrightness(level)
        } success: { [weak self] in
            guard let self else { return }
            self.lastWrittenBrightness = Int(level)
        }
    }

    private func adjustBrightness(delta: Int) async {
        guard let current = lastWrittenBrightness else {
            actionMessage = "已识别键盘灯快捷键；请先在 App 中设置一次亮度。"
            showFeedback(title: "键盘灯快捷键已识别",
                         detail: "请先在 App 中设置一次亮度",
                         symbolName: "lightbulb.fill", tone: .info)
            notify()
            return
        }
        let levels = profile.capabilities.keyboard.brightnessLevels
        let next = min(max(current + delta, levels.lowerBound), levels.upperBound)
        guard next != current else { return }
        await setBrightness(next)
    }

    // MARK: - 风扇读数

    /// One explicit sample of each fan; clears the previous values first.
    func refreshFanSpeeds() async {
        await waitForFanPoll()
        await readFanSpeeds(background: false)
    }

    /// Background sample while the main window is visible, like G-Helper's
    /// RPM readout. RTAH only selects an EC bank; no policy or curve changes.
    /// Previous values stay on screen until each channel answers.
    func pollFanSpeeds() async {
        await readFanSpeeds(background: true)
    }

    /// User actions call this first so a background RPM sample never makes
    /// them fail the single-request gate.
    func waitForFanPoll() async {
        guard isPollingFans else { return }
        await withCheckedContinuation { fanPollWaiters.append($0) }
    }

    private func readFanSpeeds(background: Bool) async {
        guard canReadFanSpeeds else { return }
        isReadingFans = true
        isPollingFans = background
        let generation = acpiSessionGeneration
        if !background {
            fanReadings.removeAll()
            fanErrors.removeAll()
            notify()
        }
        defer {
            isReadingFans = false
            isPollingFans = false
            let waiters = fanPollWaiters
            fanPollWaiters.removeAll()
            notify()
            for waiter in waiters { waiter.resume() }
        }
        for channel in ROGFanChannel.allCases {
            guard generation == acpiSessionGeneration else { return }
            do {
                let reading = try await session.fanSpeed(channel)
                guard generation == acpiSessionGeneration else { return }
                fanReadings[channel] = reading
                fanMax.raiseIfNeeded(reading)
                fanErrors[channel] = nil
            } catch {
                noteACPIRequestFailure(error)
                guard generation == acpiSessionGeneration else { return }
                fanReadings[channel] = nil
                fanErrors[channel] = error.localizedDescription
                // An AML with a lost/timed-out reply may still be running:
                // do not enqueue GPU after an uncertain CPU result.
                if acpiSessionStopReason != nil {
                    // A background round still shows older samples; later
                    // channels were not dispatched this round, so drop them.
                    for pending in ROGFanChannel.allCases where pending.rawValue > channel.rawValue
                        || (pending != channel && fanReadings[pending] == nil) {
                        fanReadings[pending] = nil
                        fanErrors[pending] = "未派发：前一路 ACPI 请求未取得确定回复，本次会话已停用。"
                    }
                    return
                }
            }
        }
    }

    private var hasACPIWorkInFlight: Bool {
        isReadingFans || isReadingFactoryCurves || isSubmittingPerformanceMode || isSubmittingFanCurves
            || isRefreshingPerformanceCapability || isCheckingInstallationHealth || isCalibratingFans
            || isInstallingHelper || isApplyingDeviceControl
    }

    var canStartACPIRequestForUI: Bool { canStartACPIRequest }

    private var canStartACPIRequest: Bool {
        !hasACPIWorkInFlight && acpiSessionStopReason == nil
    }

    // MARK: - Helper installation

    enum HelperInstallAction: Equatable { case install, update }

    /// Derived from the automatic installation check and capability handshake;
    /// nil when the installed helper already matches this App.
    var helperInstallAction: HelperInstallAction? {
        guard !profile.capabilities.performance.modes.isEmpty else { return nil }
        if let report = installationHealthReport {
            let failures = report.checks.filter { $0.status == .failure }.map(\.detail)
            if failures.contains(where: { $0.hasPrefix("已安装 helper 缺失") || $0.hasPrefix("launchd plist 缺失") }) {
                return .install
            }
            if !failures.isEmpty || !performanceWriteAuthorized { return .update }
            return nil
        }
        switch performanceCapabilityFailure {
        case .daemonUnavailable?: return .install
        case .daemonRejected?: return .update
        default: return nil
        }
    }

    var canInstallHelper: Bool { !hasACPIWorkInFlight && helperInstallAction != nil }

    var helperInstallSummary: String {
        if isInstallingHelper { return "正在安装…" }
        if let helperInstallError { return "安装失败：\(helperInstallError)" }
        switch helperInstallAction {
        case .install?: return "未安装"
        case .update?: return "与当前 App 不匹配，需要更新"
        case nil:
            if performanceWriteAuthorized { return "已安装" }
            return isCheckingInstallationHealth ? "正在检查…" : "尚未检查"
        }
    }

    func installHelper() async {
        await waitForFanPoll()
        guard canInstallHelper else { return }
        isInstallingHelper = true
        helperInstallError = nil
        notify()
        // The installer restarts the daemon. Drop the cached connection first so
        // the restart is not mistaken for an interrupted firmware request.
        await session.resetPerformanceConnection()
        var installed = false
        var cancelled = false
        do {
            try await helperInstaller.install()
            installed = true
        } catch HelperInstallError.cancelled {
            cancelled = true
        } catch {
            helperInstallError = error.localizedDescription
        }
        isInstallingHelper = false
        guard !cancelled else { notify(); return }
        // Success or a rolled-back attempt both restart the daemon.
        notePerformanceSessionBreak(installed ? "helper 已更新" : "helper 安装未完成")
        if installed {
            showFeedback(title: "性能 helper 已安装", symbolName: "checkmark.circle.fill")
        }
        await refreshInstallationHealth()
        await restorePersistedThermalProfileIfNeeded()
    }

    var canCheckInstallationHealth: Bool { canStartACPIRequest }

    var installationHealthSummary: String {
        if isCheckingInstallationHealth { return "正在检查安装与授权…" }
        if let acpiSafetyNotice {
            return installationHealthNotice.map { "\($0)；\(acpiSafetyNotice)" } ?? acpiSafetyNotice
        }
        if let installationHealthError { return installationHealthError }
        if let installationHealthNotice { return installationHealthNotice }
        return installationHealthReport.map { "最近检查：" + $0.summary } ?? "尚未检查"
    }

    func refreshInstallationHealth() async {
        await waitForFanPoll()
        guard canCheckInstallationHealth else { return }
        isCheckingInstallationHealth = true
        let generation = acpiSessionGeneration
        installationHealthReport = nil
        installationHealthError = nil
        installationHealthNotice = nil
        notify()
        defer { isCheckingInstallationHealth = false; notify() }
        do {
            let local = try await installationHealthChecker.localReport()
            guard generation == acpiSessionGeneration else { return }
            // The subprocess never queries ACPI. Only this existing session can
            // perform the probe, under the same exclusion and timeout latch.
            performanceCapability = nil
            performanceWriteAuthorized = false
            fanCurveWriteAuthorized = false
            deviceControls = .init()
            performanceCapabilityError = nil
            performanceCapabilityFailure = nil
            notify()
            if let check = await probePerformanceCapability(generation: generation) {
                installationHealthReport = local.completing(with: check, at: now())
            }
        } catch {
            guard generation == acpiSessionGeneration else { return }
            installationHealthError = error.localizedDescription
        }
    }

    /// Retained as a timeout-specific diagnostic for existing callers/tests.
    var acpiTimeoutNotice: String? { acpiRequestTimedOut ? acpiSafetyNotice : nil }

    var acpiSafetyNotice: String? {
        switch acpiSessionStopReason {
        case .timedOut:
            return "ACPI 请求已超时；本次 App 会话已停用性能与风扇请求。超时不代表固件调用已取消，关闭再打开 App 也不能证明固件已恢复。"
        case .connectionInterrupted:
            return "ACPI 连接已中断、请求结果未知；本次 App 会话已停用性能与风扇请求。断线不代表固件调用已取消，关闭再打开 App 也不能证明固件已恢复。"
        default: return nil
        }
    }

    private func noteACPIRequestFailure(_ error: Error) {
        guard let failure = error as? ROGACPIBridgeError, failure.requiresACPISessionStop else { return }
        // Latch before generation guards: a late error after sleep is still
        // evidence of an uncertain operation. Keep the first stop reason.
        if acpiSessionStopReason == nil {
            acpiSessionStopReason = failure
        }
    }

    var canReadFanSpeeds: Bool {
        canStartACPIRequest
            && profile.capabilities.fan.channels.values.contains { $0 != .unsupported }
    }

    func fanSpeedSummary(_ channel: ROGFanChannel) -> String {
        if let error = fanErrors[channel] { return "不可用：\(error)" }
        if let reading = fanReadings[channel] { return "\(reading.rpm) RPM（最近采样）" }
        return isReadingFans ? "正在读取…" : "尚未读取"
    }

    // MARK: - 厂家曲线（不切换性能模式，不写入自定义曲线）

    var canReadFactoryFanCurves: Bool { canReadFanSpeeds }

    func selectFactoryCurveMode(_ mode: PerformanceMode) {
        guard selectedFactoryCurveMode != mode else { return }
        selectedFactoryCurveMode = mode
        factoryCurveGeneration &+= 1
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        notify()
    }

    func refreshFactoryFanCurves() async {
        await waitForFanPoll()
        guard canReadFactoryFanCurves else { return }
        let mode: ROGFanCurveMode
        switch selectedFactoryCurveMode {
        case .balanced: mode = .balanced
        case .silent: mode = .silent
        case .turbo: mode = .turbo
        }
        let generation = factoryCurveGeneration
        isReadingFactoryCurves = true
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        notify()
        defer { isReadingFactoryCurves = false; notify() }
        for channel in ROGFanChannel.allCases {
            guard generation == factoryCurveGeneration else { return }
            do {
                let curve = try await session.factoryFanCurve(channel, mode: mode)
                guard generation == factoryCurveGeneration else { return }
                guard curve.channel == channel, curve.mode == mode else { throw ROGACPIBridgeError.malformedResponse }
                factoryFanCurves[channel] = curve
            } catch {
                noteACPIRequestFailure(error)
                guard generation == factoryCurveGeneration else { return }
                factoryFanCurveErrors[channel] = error.localizedDescription
                if acpiSessionStopReason != nil {
                    for pending in ROGFanChannel.allCases where pending != channel && factoryFanCurves[pending] == nil {
                        factoryFanCurveErrors[pending] = "未派发：前一路 ACPI 请求未取得确定回复，本次会话已停用。"
                    }
                    return
                }
            }
        }
    }

    func factoryFanCurveSummary(_ channel: ROGFanChannel) -> String {
        if let error = factoryFanCurveErrors[channel] { return "不可用：\(error)" }
        guard let curve = factoryFanCurves[channel] else {
            return isReadingFactoryCurves ? "正在读取…" : "尚未读取厂家预设"
        }
        let temperatures = curve.temperatures.map { String(format: "%3d", Int($0)) }.joined(separator: " ")
        let duties = curve.percentages.map { String(format: "%3d", Int($0)) }.joined(separator: " ")
        return (["温度 °C  \(temperatures)", "风扇 %   \(duties)"] + curve.reviewWarnings).joined(separator: "\n")
    }

    // MARK: - Explicit fan submissions

    var canSubmitFanCurveDrafts: Bool {
        fanCurveWriteAuthorized && performanceWriteAuthorized && performanceCapability != nil
            && canStartACPIRequest && !isBusy
    }

    /// The main window uses this before showing confirmation. The submission
    /// method repeats the check immediately before dispatch so a snapshot change
    /// between UI rendering and confirmation cannot authorize an old draft.
    func canSubmitFanCurveDrafts(_ drafts: [ROGFanChannel: ROGFanCurveDraft]) -> Bool {
        guard canSubmitFanCurveDrafts,
              drafts.count == 2, let cpu = drafts[.cpu], let gpu = drafts[.gpu],
              cpu.factory.channel == .cpu, gpu.factory.channel == .gpu,
              cpu.factory.mode == gpu.factory.mode,
              cpu.factory.mode == fanCurveMode(for: targetPerformanceMode),
              factoryFanCurves[.cpu] == cpu.factory,
              factoryFanCurves[.gpu] == gpu.factory else { return false }
        return true
    }

    func canSubmitCPUFanCurveDraft(_ drafts: [ROGFanChannel: ROGFanCurveDraft]) -> Bool {
        guard canSubmitFanCurveDrafts,
              let cpu = drafts[.cpu], cpu.factory.channel == .cpu,
              cpu.factory.mode == fanCurveMode(for: targetPerformanceMode),
              factoryFanCurves[.cpu] == cpu.factory else { return false }
        return true
    }

    func canSubmitGPUFanCurveDraft(_ drafts: [ROGFanChannel: ROGFanCurveDraft]) -> Bool {
        guard canSubmitFanCurveDrafts,
              let gpu = drafts[.gpu], gpu.factory.channel == .gpu,
              gpu.factory.mode == fanCurveMode(for: targetPerformanceMode),
              factoryFanCurves[.gpu] == gpu.factory else { return false }
        return true
    }

    @discardableResult
    func submitFanCurveDrafts(_ drafts: [ROGFanChannel: ROGFanCurveDraft]) async -> Bool {
        await waitForFanPoll()
        guard canSubmitFanCurveDrafts(drafts) else {
            actionMessage = "风扇曲线未提交：\(acpiSafetyNotice ?? "写入未授权或另一条 ACPI 请求尚未结束。")"
            notify()
            return false
        }
        let requests: [ROGFanCurveWriteRequest]
        do {
            guard drafts.count == 2, let cpu = drafts[.cpu], let gpu = drafts[.gpu],
                  cpu.factory.channel == .cpu, gpu.factory.channel == .gpu,
                  cpu.factory.mode == gpu.factory.mode,
                  factoryFanCurves[.cpu] == cpu.factory, factoryFanCurves[.gpu] == gpu.factory else {
                throw ROGACPIBridgeError.staleFanCurveBaseline
            }
            requests = try [ROGFanCurveWriteRequest(draft: cpu), ROGFanCurveWriteRequest(draft: gpu)]
        } catch {
            errorMessage = "风扇草稿未提交：\(error.localizedDescription)"
            notify()
            return false
        }
        isSubmittingFanCurves = true
        let generation = acpiSessionGeneration
        do { try fanWriteAudit.beginWrites(requests, at: now()) }
        catch {
            isSubmittingFanCurves = false
            errorMessage = "风扇草稿未发送：\(error.localizedDescription)"
            notify()
            return false
        }
        // These snapshots cannot be reused after an attempted write; a new
        // manual read is required even if only the first channel is dispatched.
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        fanSubmissionStates = [.cpu: .notAttempted, .gpu: .notAttempted]
        errorMessage = nil
        actionMessage = nil
        notify()
        defer { isSubmittingFanCurves = false; notify() }
        for request in requests {
            guard generation == acpiSessionGeneration else { return false }
            fanSubmissionStates[request.channel] = .submitting
            notify()
            do {
                let submitted = try await session.requestFanCurve(request)
                guard generation == acpiSessionGeneration else { return false }
                guard submitted.request == request, submitted.requestID != 0 else {
                    throw ROGACPIBridgeError.malformedResponse
                }
                fanSubmissionStates[request.channel] = .submitted(submitted)
                do { try fanWriteAudit.recordSubmission(submitted) }
                catch {
                    errorMessage = "风扇曲线已发送，但写入状态更新失败：\(error.localizedDescription)"
                }
            } catch {
                noteACPIRequestFailure(error)
                guard generation == acpiSessionGeneration else { return false }
                fanSubmissionStates[request.channel] = .uncertain(error.localizedDescription)
                do {
                    try fanWriteAudit.recordUncertain(request, detail: error.localizedDescription, at: now())
                } catch {
                    errorMessage = "风扇曲线结果不确定，且状态更新失败：\(error.localizedDescription)"
                }
                errorMessage = "风扇曲线请求停止：\(error.localizedDescription)；可能部分改变，不重试、不自动回滚。"
                return false
            }
        }
        do {
            let document = try ROGFanCurveDraftDocument(drafts: drafts)
            guard let mode = PerformanceMode(rawValue: Int(document.curveMode.rawValue)) else {
                throw ROGFanCurveDraftDocumentError.invalid("无法识别风扇曲线的性能模式")
            }
            try thermalPreferenceStore.setFanCurveData(document.encoded(), for: mode)
        } catch {
            errorMessage = "风扇曲线已提交，但无法保存供启动恢复：\(error.localizedDescription)"
        }
        actionMessage = "CPU/GPU 自定义曲线已提交。"
        notify()
        return true
    }

    /// CPU-only validation path. It deliberately never constructs or dispatches
    /// a GPU request, even when a matching GPU draft is also on screen.
    func submitCPUFanCurveDraft(_ drafts: [ROGFanChannel: ROGFanCurveDraft]) async {
        await waitForFanPoll()
        guard canSubmitCPUFanCurveDraft(drafts) else {
            actionMessage = "CPU 风扇曲线未提交：\(acpiSafetyNotice ?? "写入未授权或另一条 ACPI 请求尚未结束。")"
            notify()
            return
        }
        let request: ROGFanCurveWriteRequest
        do {
            guard let cpu = drafts[.cpu], cpu.factory.channel == .cpu,
                  factoryFanCurves[.cpu] == cpu.factory else {
                throw ROGACPIBridgeError.staleFanCurveBaseline
            }
            request = try ROGFanCurveWriteRequest(draft: cpu)
        } catch {
            errorMessage = "CPU 风扇草稿未提交：\(error.localizedDescription)"
            notify()
            return
        }
        isSubmittingFanCurves = true
        let generation = acpiSessionGeneration
        do { try fanWriteAudit.beginWrite(request, at: now()) }
        catch {
            isSubmittingFanCurves = false
            errorMessage = "CPU 风扇草稿未发送：\(error.localizedDescription)"
            notify()
            return
        }
        // All baseline copies become unusable at dispatch: an unreadable
        // firmware state means the GPU snapshot cannot be assumed unchanged.
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        fanSubmissionStates = [.cpu: .notAttempted, .gpu: .notAttempted]
        errorMessage = nil
        actionMessage = nil
        notify()
        defer { isSubmittingFanCurves = false; notify() }
        fanSubmissionStates[.cpu] = .submitting
        notify()
        do {
            let submitted = try await session.requestFanCurve(request)
            guard generation == acpiSessionGeneration else { return }
            guard submitted.request == request, submitted.requestID != 0 else {
                throw ROGACPIBridgeError.malformedResponse
            }
            fanSubmissionStates[.cpu] = .submitted(submitted)
            do { try fanWriteAudit.recordSubmission(submitted) }
            catch {
                errorMessage = "CPU 风扇曲线已发送，但写入状态更新失败：\(error.localizedDescription)"
            }
            actionMessage = "CPU 风扇曲线请求已返回 1；GPU 未派发。仅记录已发送，不代表曲线已生效或散热安全。"
        } catch {
            noteACPIRequestFailure(error)
            guard generation == acpiSessionGeneration else { return }
            fanSubmissionStates[.cpu] = .uncertain(error.localizedDescription)
            do {
                try fanWriteAudit.recordUncertain(request, detail: error.localizedDescription, at: now())
            } catch {
                errorMessage = "CPU 风扇曲线结果不确定，且状态更新失败：\(error.localizedDescription)"
            }
            errorMessage = "CPU 风扇曲线请求停止：\(error.localizedDescription)；可能已改变，不重试、不自动回滚。"
        }
    }

    /// GPU-only validation path after CPU has been exercised independently.
    /// It deliberately never constructs or dispatches a CPU request.
    func submitGPUFanCurveDraft(_ drafts: [ROGFanChannel: ROGFanCurveDraft]) async {
        await waitForFanPoll()
        guard canSubmitGPUFanCurveDraft(drafts) else {
            actionMessage = "GPU 风扇曲线未提交：\(acpiSafetyNotice ?? "写入未授权或另一条 ACPI 请求尚未结束。")"
            notify()
            return
        }
        let request: ROGFanCurveWriteRequest
        do {
            guard let gpu = drafts[.gpu], gpu.factory.channel == .gpu,
                  factoryFanCurves[.gpu] == gpu.factory else {
                throw ROGACPIBridgeError.staleFanCurveBaseline
            }
            request = try ROGFanCurveWriteRequest(draft: gpu)
        } catch {
            errorMessage = "GPU 风扇草稿未提交：\(error.localizedDescription)"
            notify()
            return
        }
        isSubmittingFanCurves = true
        let generation = acpiSessionGeneration
        do { try fanWriteAudit.beginWrite(request, at: now()) }
        catch {
            isSubmittingFanCurves = false
            errorMessage = "GPU 风扇草稿未发送：\(error.localizedDescription)"
            notify()
            return
        }
        // All baseline copies become unusable at dispatch: an unreadable
        // firmware state means the CPU snapshot cannot be assumed unchanged.
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        fanSubmissionStates = [.cpu: .notAttempted, .gpu: .notAttempted]
        errorMessage = nil
        actionMessage = nil
        notify()
        defer { isSubmittingFanCurves = false; notify() }
        fanSubmissionStates[.gpu] = .submitting
        notify()
        do {
            let submitted = try await session.requestFanCurve(request)
            guard generation == acpiSessionGeneration else { return }
            guard submitted.request == request, submitted.requestID != 0 else {
                throw ROGACPIBridgeError.malformedResponse
            }
            fanSubmissionStates[.gpu] = .submitted(submitted)
            do { try fanWriteAudit.recordSubmission(submitted) }
            catch {
                errorMessage = "GPU 风扇曲线已发送，但写入状态更新失败：\(error.localizedDescription)"
            }
            actionMessage = "GPU 风扇曲线请求已返回 1；CPU 未派发。仅记录已发送，不代表曲线已生效或散热安全。"
        } catch {
            noteACPIRequestFailure(error)
            guard generation == acpiSessionGeneration else { return }
            fanSubmissionStates[.gpu] = .uncertain(error.localizedDescription)
            do {
                try fanWriteAudit.recordUncertain(request, detail: error.localizedDescription, at: now())
            } catch {
                errorMessage = "GPU 风扇曲线结果不确定，且状态更新失败：\(error.localizedDescription)"
            }
            errorMessage = "GPU 风扇曲线请求停止：\(error.localizedDescription)；可能已改变，不重试、不自动回滚。"
        }
    }

    // MARK: - 性能模式

    /// The reviewed UI order. It is spelled out instead of derived from the raw
    /// firmware values so a future mode list cannot silently reorder the key.
    static let performanceModeCycle: [PerformanceMode] = [.silent, .balanced, .turbo]

    var canSubmitPerformanceMode: Bool {
        performanceWriteAuthorized && performanceCapability != nil
            && canStartACPIRequest && !isBusy
    }

    /// Fn+F5 cycles from the saved restore target. A fresh profile starts at
    /// balanced and is written automatically on launch.
    func cyclePerformanceMode() async {
        let order = Self.performanceModeCycle
        guard let index = order.firstIndex(of: targetPerformanceMode) else { return }
        await submitPerformanceMode(order[(index + 1) % order.count])
    }

    @discardableResult
    func submitPerformanceMode(_ mode: PerformanceMode,
                               applySavedCurves: Bool = true) async -> Bool {
        await waitForFanPoll()
        guard profile.capabilities.performance.modes.contains(mode) else {
            errorMessage = "设备不支持该性能模式。"
            notify()
            return false
        }
        guard canSubmitPerformanceMode else {
            let reason = acpiSafetyNotice ?? (performanceWriteAuthorized
                ? "上一条性能请求尚未结束。"
                : (performanceCapabilityError ?? "性能写入未授权。"))
            actionMessage = "性能模式未提交：\(reason)"
            showFeedback(title: "性能模式未提交", detail: reason,
                         symbolName: "gauge.with.dots.needle.67percent", tone: .failure)
            notify()
            return false
        }
        // Writing a thermal mode makes the firmware reload that mode's factory
        // fan curves (as G-Helper relies on), so every mode selection is also
        // the factory restore and clears earlier curve records.
        do { try fanWriteAudit.beginRestore(mode: mode, at: now()) }
        catch {
            errorMessage = "性能模式未发送：\(error.localizedDescription)"
            notify()
            return false
        }
        isSubmittingPerformanceMode = true
        invalidateFanSubmissionRecords("已发起全局性能模式请求，先前曲线记录失效")
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        lastSubmittedMode = nil
        lastSubmittedModeAt = nil
        let generation = acpiSessionGeneration
        errorMessage = nil
        actionMessage = nil
        notify()
        var succeeded = false
        do {
            let request = try await session.requestThermalMode(UInt32(mode.rawValue))
            guard generation == acpiSessionGeneration else {
                isSubmittingPerformanceMode = false
                notify()
                return false
            }
            guard request.requestID != 0, request.mode == UInt32(mode.rawValue),
                  request.firmwareValue == 1 else {
                throw ROGACPIBridgeError.malformedResponse
            }
            targetPerformanceMode = mode
            selectedFactoryCurveMode = mode
            thermalPreferenceStore.setTargetMode(mode)
            lastSubmittedMode = mode
            lastSubmittedModeAt = request.submittedAt
            fanSubmissionStates = [:]
            do { try fanWriteAudit.recordRestoreSubmission(mode: mode, at: request.submittedAt) }
            catch { errorMessage = "性能模式已发送，但写入记录更新失败：\(error.localizedDescription)" }
            actionMessage = "性能模式已恢复：\(mode.displayName)"
            showFeedback(title: "性能模式：\(mode.displayName)",
                         symbolName: "gauge.with.dots.needle.67percent")
            succeeded = true
        } catch {
            noteACPIRequestFailure(error)
            guard generation == acpiSessionGeneration else {
                isSubmittingPerformanceMode = false
                notify()
                return false
            }
            try? fanWriteAudit.recordRestoreUncertain(mode: mode, detail: error.localizedDescription, at: now())
            errorMessage = "性能模式提交失败：\(error.localizedDescription)"
            showFeedback(title: "性能模式提交失败", detail: error.localizedDescription,
                         symbolName: "exclamationmark.triangle.fill", tone: .failure)
        }
        isSubmittingPerformanceMode = false
        notify()
        if succeeded, applySavedCurves {
            _ = await applySavedFanCurveProfile(for: mode)
        }
        return succeeded
    }

    /// Restores the persisted target once after capability authorization. The
    /// order is mode first, then saved CPU/GPU curves, because a mode write
    /// reloads the factory fan curves used as the curve-write baseline.
    func restorePersistedThermalProfileIfNeeded() async {
        guard automaticThermalRestoreEnabled else { return }
        let generation = acpiSessionGeneration
        guard restoredThermalSessionGeneration != generation else { return }
        if thermalProfileRestoreState == .restoringMode
            || thermalProfileRestoreState == .restoringCurves { return }
        guard performanceWriteAuthorized, performanceCapability != nil,
              acpiSessionStopReason == nil else { return }
        guard !fanWriteAudit.blocksAutomaticRestore else {
            let reason = fanWriteAudit.unresolvedSummary
                ?? "上次风扇写入结果尚未确认；自动恢复已停止，请手动选择性能模式。"
            thermalProfileRestoreState = .blocked(reason)
            errorMessage = "自动恢复未执行：\(reason)"
            notify()
            return
        }

        thermalProfileRestoreState = .restoringMode
        notify()
        let mode = targetPerformanceMode
        guard await submitPerformanceMode(mode, applySavedCurves: false) else {
            thermalProfileRestoreState = .blocked(
                errorMessage ?? "保存的性能档位未能写入。")
            notify()
            return
        }

        guard thermalPreferenceStore.hasFanCurveData(for: mode) else {
            thermalProfileRestoreState = .complete
            restoredThermalSessionGeneration = generation
            notify()
            return
        }

        thermalProfileRestoreState = .restoringCurves
        notify()
        switch await applySavedFanCurveProfile(for: mode) {
        case .applied:
            thermalProfileRestoreState = .complete
            restoredThermalSessionGeneration = generation
        case .notConfigured:
            thermalProfileRestoreState = .complete
            restoredThermalSessionGeneration = generation
        case .failed:
            thermalProfileRestoreState = .blocked(
                errorMessage ?? "保存的风扇曲线未能恢复。")
        }
        notify()
    }

    private func applySavedFanCurveProfile(for mode: PerformanceMode) async
        -> SavedFanCurveApplyResult {
        guard let data = thermalPreferenceStore.fanCurveData(for: mode) else {
            return thermalPreferenceStore.hasFanCurveData(for: mode) ? .failed : .notConfigured
        }
        do {
            let document = try ROGFanCurveDraftDocument(data: data)
            guard document.curveMode == fanCurveMode(for: mode) else {
                throw ROGFanCurveDraftDocumentError.invalid("保存的风扇曲线与目标档位不一致")
            }
            selectedFactoryCurveMode = mode
            factoryCurveGeneration &+= 1
            factoryFanCurves.removeAll()
            factoryFanCurveErrors.removeAll()
            await refreshFactoryFanCurves()
            guard factoryFanCurveErrors.isEmpty,
                  factoryFanCurves[.cpu] != nil,
                  factoryFanCurves[.gpu] != nil else {
                throw ROGACPIBridgeError.staleFanCurveBaseline
            }
            let drafts = try document.rebasedDrafts(factoryCurves: factoryFanCurves)
            guard await submitFanCurveDrafts(drafts) else { return .failed }
            actionMessage = "已恢复 \(mode.displayName)自定义风扇曲线。"
            notify()
            return .applied
        } catch {
            errorMessage = "保存的风扇曲线未能恢复：\(error.localizedDescription)"
            notify()
            return .failed
        }
    }

    private func fanCurveMode(for mode: PerformanceMode) -> ROGFanCurveMode {
        switch mode {
        case .balanced: .balanced
        case .silent: .silent
        case .turbo: .turbo
        }
    }

    /// Sleep, wake and helper reconnects invalidate session receipts while the
    /// saved target remains available for the next restore.
    func notePerformanceSessionBreak(_ reason: String) {
        acpiSessionGeneration &+= 1
        factoryCurveGeneration &+= 1
        thermalProfileRestoreState = .idle
        restoredThermalSessionGeneration = nil
        if installationHealthReport != nil || isCheckingInstallationHealth {
            installationHealthReport = nil
            installationHealthError = nil
            installationHealthNotice = "安装检查记录已失效（\(reason)）"
        }
        fanCurveWriteAuthorized = false
        deviceControls = .init()
        invalidateFanSubmissionRecords(reason)
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        fanReadings.removeAll()
        fanErrors.removeAll()
        notify()
        guard lastSubmittedMode != nil || lastSubmittedModeAt != nil else { return }
        lastSubmittedMode = nil
        lastSubmittedModeAt = nil
        notify()
    }

    private func invalidateFanSubmissionRecords(_ reason: String) {
        for channel in ROGFanChannel.allCases { fanSubmissionStates[channel] = .invalidated(reason) }
    }

    // MARK: - Fan calibration state (the flow is in FanCalibration.swift)

    func beginFanCalibration() {
        isCalibratingFans = true
        fanCalibrationStatus = "正在切换到增强模式…"
        invalidateFanSubmissionRecords("风扇校准已开始，先前曲线记录失效")
        factoryFanCurves.removeAll()
        factoryFanCurveErrors.removeAll()
        errorMessage = nil
        actionMessage = nil
        notify()
    }

    func endFanCalibration() {
        isCalibratingFans = false
        notify()
    }

    func setFanCalibrationStatus(_ text: String) {
        fanCalibrationStatus = text
        notify()
    }

    func reportFanCalibration(status: String?, error: String? = nil, action: String? = nil) {
        fanCalibrationStatus = status
        if let error { errorMessage = error }
        if let action { actionMessage = action }
        notify()
    }

    func noteFanCalibrationFailure(_ error: Error) { noteACPIRequestFailure(error) }

    /// Sleep, wake, helper reconnects and uncertain replies stop the run.
    func checkCalibrationSession(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == acpiSessionGeneration, acpiSessionStopReason == nil else {
            throw FanCalibrationError.interrupted
        }
    }

    var currentACPISessionGeneration: UInt64 { acpiSessionGeneration }

    func noteCalibrationModeSubmitted(_ mode: PerformanceMode, at date: Date) {
        lastSubmittedMode = mode
        lastSubmittedModeAt = date
        notify()
    }

    func recordCalibrationCurveIntent(_ requests: [ROGFanCurveWriteRequest]) throws {
        try fanWriteAudit.beginWrites(requests, at: now())
    }

    func recordCalibrationCurveSubmission(_ submission: ROGFanCurveSubmission) {
        fanSubmissionStates[submission.request.channel] = .submitted(submission)
        try? fanWriteAudit.recordSubmission(submission)
    }

    func recordCalibrationCurveUncertain(_ request: ROGFanCurveWriteRequest, _ error: Error) {
        fanSubmissionStates[request.channel] = .uncertain(error.localizedDescription)
        try? fanWriteAudit.recordUncertain(request, detail: error.localizedDescription, at: now())
    }

    func noteCalibrationReading(_ reading: ROGFanSpeedReading) {
        fanReadings[reading.channel] = reading
        fanErrors[reading.channel] = nil
        notify()
    }

    var diagnosticSummary: String {
        guard let state = keyboardState else { return "连接设备后可查看详细信息。" }
        return state.device.description
    }

    static func brightnessTitle(_ level: Int) -> String {
        switch level {
        case 0: return "关闭"
        case 1: return "低"
        case 2: return "中"
        case 3: return "高"
        default: return "等级 \(level)"
        }
    }

    @discardableResult
    func observe(_ observer: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        observers[id] = observer
        observer()
        return id
    }

    private func notify() {
        for observer in observers.values { observer() }
    }

    func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        actionMessage = nil
        notify()
        do {
            let result = try await session.keyboardState()
            keyboardState = result
            lastWrittenBrightness = result.reportedBrightness ?? result.lastWrittenBrightness
            brightnessIsFirmwareReported = result.reportedBrightness != nil
            currentEffect = result.reportedEffect ?? result.lastConfirmedEffect
            currentEffectSpeed = result.reportedEffectSpeed ?? result.lastConfirmedEffectSpeed
            currentEffectIsFirmwareReported = result.reportedEffect != nil
            auraCapability = result.auraCapability
            errorMessage = nil
        } catch {
            keyboardState = nil
            currentEffect = nil
            currentEffectSpeed = nil
            currentEffectIsFirmwareReported = false
            brightnessIsFirmwareReported = false
            auraCapability = nil
            errorMessage = error.localizedDescription
        }
        // The keyboard connection has completed. Release the shared busy flag
        // before probing ACPI so brightness remains responsive if firmware
        // evaluation is slow or unavailable.
        isBusy = false
        hasRefreshed = true
        notify()
        // Performance capability discovery has its own state and error channel;
        // a missing bridge must never hide a successful keyboard refresh.
        await refreshPerformanceCapability()
        await restorePersistedThermalProfileIfNeeded()
    }

    func refreshPerformanceCapability() async {
        await waitForFanPoll()
        guard !profile.capabilities.performance.modes.isEmpty else {
            performanceCapability = nil
            performanceCapabilityError = nil
            performanceCapabilityFailure = nil
            performanceWriteAuthorized = false
            fanCurveWriteAuthorized = false
            deviceControls = .init()
            isRefreshingPerformanceCapability = false
            notify()
            return
        }
        guard canStartACPIRequest else { return }
        let generation = acpiSessionGeneration
        isRefreshingPerformanceCapability = true
        performanceCapability = nil
        performanceCapabilityError = nil
        performanceCapabilityFailure = nil
        performanceWriteAuthorized = false
        fanCurveWriteAuthorized = false
        deviceControls = .init()
        notify()
        defer {
            isRefreshingPerformanceCapability = false
            notify()
        }
        _ = await probePerformanceCapability(generation: generation)
    }

    private func probePerformanceCapability(generation: UInt64) async -> InstallationCheck? {
        do {
            let status = try await session.performanceStatus()
            guard generation == acpiSessionGeneration else { return nil }
            performanceCapability = status.capability
            performanceWriteAuthorized = status.canWrite
            fanCurveWriteAuthorized = status.canWriteFanCurves
            deviceControls = status.controls
            performanceCapabilityError = nil
            return InstallationCheck(status: status.canWrite ? .pass : .warning,
                detail: "当前 App 能力握手成功；\(status.canWrite ? "写入已授权" : "只读，写入未授权")")
        } catch {
            noteACPIRequestFailure(error)
            guard generation == acpiSessionGeneration else { return nil }
            performanceCapability = nil
            performanceWriteAuthorized = false
            fanCurveWriteAuthorized = false
            deviceControls = .init()
            performanceCapabilityError = error.localizedDescription
            performanceCapabilityFailure = error as? ROGACPIBridgeError
            return InstallationCheck(status: .failure, detail: "当前 App 能力握手失败：\(error.localizedDescription)")
        }
    }

    func refreshCPUTelemetry() async {
        guard !isRefreshingCPU else { return }
        isRefreshingCPU = true
        defer { isRefreshingCPU = false }
        do {
            let snapshot = try await session.cpuTelemetry()
            cpuTelemetry = snapshot
            cpuTelemetryError = nil
        } catch {
            cpuTelemetry = nil
            cpuTelemetryError = error.localizedDescription
        }
        cpuHistory.append(cpuTelemetry, at: now())
        notify()
    }

    func setBrightness(_ level: Int) async {
        guard canSetBrightness else { return }
        guard profile.capabilities.keyboard.brightnessLevels.contains(level) else {
            errorMessage = "亮度等级超出设备支持范围。"
            notify()
            return
        }
        isBusy = true
        actionMessage = nil
        errorMessage = nil
        notify()
        defer {
            isBusy = false
            notify()
        }
        do {
            try await session.setBrightness(level: level)
            let state = try? await session.keyboardState()
            lastWrittenBrightness = state?.reportedBrightness ?? level
            brightnessIsFirmwareReported = state?.reportedBrightness != nil
            actionMessage = "已发送亮度设置：\(Self.brightnessTitle(level))"
            let upperBound = Double(profile.capabilities.keyboard.brightnessLevels.upperBound)
            let progress = upperBound > 0 ? Double(level) / upperBound : nil
            showFeedback(title: "键盘灯：\(Self.brightnessTitle(level))",
                         detail: "已发送亮度设置",
                         symbolName: "lightbulb.fill", progress: progress)
        } catch {
            errorMessage = "设置失败：\(error.localizedDescription)"
            showFeedback(title: "键盘灯设置失败", detail: error.localizedDescription,
                         symbolName: "exclamationmark.triangle.fill", tone: .failure)
        }
    }

    func setEffect(_ effect: AuraEffect, speed: Int) async {
        guard canSetEffect else { return }
        guard profile.capabilities.keyboard.effects.contains(effect) else {
            errorMessage = "设备不支持\(effect.displayName)灯效。"
            notify()
            return
        }
        isBusy = true
        actionMessage = nil
        errorMessage = nil
        notify()
        defer {
            isBusy = false
            notify()
        }
        do {
            try await session.setEffect(effect, speed: speed)
            let state = try? await session.keyboardState()
            currentEffect = state?.reportedEffect ?? effect
            currentEffectSpeed = state?.reportedEffectSpeed ?? speed
            currentEffectIsFirmwareReported = state?.reportedEffect != nil
            actionMessage = "已设置灯效：\(effect.displayName)"
            showFeedback(title: "键盘灯效：\(effect.displayName)",
                         detail: "已由固件回读",
                         symbolName: effect == .singleBreathing ? "waveform.path" : "lightbulb.fill")
        } catch {
            errorMessage = "设置灯效失败：\(error.localizedDescription)"
            showFeedback(title: "键盘灯效设置失败", detail: error.localizedDescription,
                         symbolName: "exclamationmark.triangle.fill", tone: .failure)
        }
    }

    static func effectSpeedTitle(_ speed: Int) -> String {
        switch speed {
        case 1: return "慢"
        case 2: return "标准"
        case 3: return "快"
        default: return "\(speed)"
        }
    }

    private func showFeedback(
        title: String,
        detail: String? = nil,
        symbolName: String,
        tone: ShortcutFeedbackTone = .success,
        progress: Double? = nil
    ) {
        shortcutFeedback = ShortcutFeedback(
            title: title, detail: detail, symbolName: symbolName,
            tone: tone, progress: progress
        )
        notify()
    }

    private func symbolName(for action: ShortcutAction) -> String {
        switch action {
        case .cyclePerformanceMode: return "gauge.with.dots.needle.67percent"
        case .toggleTouchpad: return "rectangle.and.hand.point.up.left.fill"
        case .toggleAirplane: return "airplane"
        case .customFnF4: return "keyboard.fill"
        case .customRog: return "r.square.fill"
        case .customM3: return "m.square.fill"
        case .monitorOnly: return "keyboard.fill"
        case .adjustBrightness: return "lightbulb.fill"
        case .adjustDisplayBrightness: return "sun.max.fill"
        case .sleep: return "moon.zzz.fill"
        case .toggleMicrophoneMute: return "mic.slash.fill"
        }
    }

    private func displayBrightnessTitle(for action: ShortcutAction) -> String {
        guard case let .adjustDisplayBrightness(delta) = action else { return "屏幕亮度已调节" }
        return delta < 0 ? "屏幕亮度降低" : "屏幕亮度增加"
    }
}
