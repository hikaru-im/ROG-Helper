import AppKit
import XCTest
import ROGACPIBridgeKit
import ROGBridgeProtocol
@testable import ROGHelper

actor FakeHardwareSession: AppHardwareSession {
    private var level: Int?
    private var writes: [Int] = []
    private var effect: AuraEffect?
    private var effectSpeed: Int?
    private var reportLiveBrightness = true
    private var reportLiveEffect = true
    private var lastConfirmedEffect: AuraEffect?
    private var lastConfirmedEffectSpeed: Int?
    private var effectWrites: [(AuraEffect, Int)] = []
    private var connected = true
    private var failWrites = false
    private var performanceStatusResult: Result<PerformanceChannelStatus, Error> = .failure(ROGACPIBridgeError.bridgeUnavailable)
    private var performanceWriteResult: Result<ROGACPIModeRequest, Error>?
    private var submittedModes: [UInt32] = []
    private var performanceDelayNanoseconds: UInt64 = 0
    private var performanceProbeStarted = false
    private var performanceProbeCount = 0
    private var performanceWriteAttempts: [UInt32] = []
    private var performanceWriteDelay: UInt64 = 0
    private var cpu: CPUTelemetrySnapshot? = CPUTelemetrySnapshot(
        temperatureCelsius: 55, packagePowerWatts: 18, averageFrequencyGHz: 3.2,
        maximumFrequencyGHz: 4.1, loadPercent: 42, coreCount: 8)
    private var actions: [ShortcutAction] = []
    private var fanResults: [ROGFanChannel: Result<ROGFanSpeedReading, Error>] = [:]
    private var fanQueries: [ROGFanChannel] = []
    private var fanDelay: UInt64 = 0
    private var curveResults: [ROGFanChannel: Result<ROGFactoryFanCurve, Error>] = [:]
    private var curveQueries: [(ROGFanChannel, ROGFanCurveMode)] = []
    private var curveDelay: UInt64 = 0
    private var connectionResets = 0
    private var controlStatusResult: Result<ROGDeviceControlStatus, Error> = .success(.init())
    private var batteryLimits: [UInt32] = []
    private var overdriveStates: [Bool] = []
    private var mirrorsOverdriveWriteInStatus = true
    private var acpiBrightnessLevels: [UInt32] = []
    private var atkHandler: (@Sendable ([UInt32]) -> Void)?
    private var atkSubscriptionResult: Result<Void, Error> = .failure(ROGACPIBridgeError.controlUnavailable)
    private var atkSubscriptionAttempts = 0

    func resetPerformanceConnection() { connectionResets += 1 }
    func performanceConnectionResets() -> Int { connectionResets }

    func configureDeviceControls(_ result: Result<ROGDeviceControlStatus, Error>) {
        controlStatusResult = result
    }

    func configureOverdriveWriteReadback(mirrorsWrite: Bool) {
        mirrorsOverdriveWriteInStatus = mirrorsWrite
    }

    func configureATKSubscription(_ result: Result<Void, Error>) {
        atkSubscriptionResult = result
    }

    func attemptedATKSubscriptions() -> Int { atkSubscriptionAttempts }

    func emitATKEvents(_ codes: [UInt32]) { atkHandler?(codes) }

    func writtenBatteryLimits() -> [UInt32] { batteryLimits }
    func writtenOverdriveStates() -> [Bool] { overdriveStates }
    func writtenACPIBrightnessLevels() -> [UInt32] { acpiBrightnessLevels }

    func configureFactoryCurve(_ channel: ROGFanChannel, result: Result<ROGFactoryFanCurve, Error>, delay: UInt64 = 0) {
        curveResults[channel] = result
        curveDelay = delay
    }

    func queriedFactoryCurves() -> [(ROGFanChannel, ROGFanCurveMode)] { curveQueries }

    func factoryFanCurve(_ channel: ROGFanChannel, mode: ROGFanCurveMode) async throws -> ROGFactoryFanCurve {
        curveQueries.append((channel, mode))
        if curveDelay > 0 { try await Task.sleep(nanoseconds: curveDelay) }
        return try (curveResults[channel] ?? .failure(ROGACPIBridgeError.fanCurveReadUnavailable)).get()
    }

    func configureFan(_ channel: ROGFanChannel, result: Result<ROGFanSpeedReading, Error>, delay: UInt64 = 0) {
        fanResults[channel] = result
        fanDelay = delay
    }

    func queriedFans() -> [ROGFanChannel] { fanQueries }

    func fanSpeed(_ channel: ROGFanChannel) async throws -> ROGFanSpeedReading {
        fanQueries.append(channel)
        if fanDelay > 0 { try await Task.sleep(nanoseconds: fanDelay) }
        return try (fanResults[channel] ?? .failure(ROGACPIBridgeError.fanReadUnavailable)).get()
    }

    func configureCPU(_ snapshot: CPUTelemetrySnapshot?) { cpu = snapshot }

    func configure(connected: Bool = true, failWrites: Bool = false) {
        self.connected = connected
        self.failWrites = failWrites
    }

    func configureReadback(
        liveBrightness: Bool,
        liveEffect: Bool,
        lastConfirmedEffect: AuraEffect?,
        lastConfirmedEffectSpeed: Int?
    ) {
        reportLiveBrightness = liveBrightness
        reportLiveEffect = liveEffect
        self.lastConfirmedEffect = lastConfirmedEffect
        self.lastConfirmedEffectSpeed = lastConfirmedEffectSpeed
    }

    func configurePerformanceCapability(_ result: Result<ROGACPIBridgeCapability, Error>,
                                        canWrite: Bool = false, canWriteFanCurves: Bool = false,
                                        controls: ROGDeviceControlStatus = .init()) {
        performanceStatusResult = result.map {
            PerformanceChannelStatus(capability: $0, canWrite: canWrite,
                                     canWriteFanCurves: canWriteFanCurves, controls: controls)
        }
    }

    func deviceControlStatus() async throws -> ROGDeviceControlStatus {
        try controlStatusResult.get()
    }

    func setBatteryLimit(_ limit: UInt32) async throws {
        batteryLimits.append(limit)
    }

    func setScreenOverdrive(_ enabled: Bool) async throws {
        overdriveStates.append(enabled)
        guard mirrorsOverdriveWriteInStatus,
              case let .success(current) = controlStatusResult else { return }
        controlStatusResult = .success(ROGDeviceControlStatus(
            supportsBatteryLimit: current.supportsBatteryLimit,
            supportsScreenOverdrive: current.supportsScreenOverdrive,
            supportsOverdriveSupport: current.supportsOverdriveSupport,
            supportsKeyboardBrightnessWrite: current.supportsKeyboardBrightnessWrite,
            supportsATKEvents: current.supportsATKEvents,
            supportsATKEventPolling: current.supportsATKEventPolling,
            supportsATKEventInitialization: current.supportsATKEventInitialization,
            overdriveSupported: current.overdriveSupported,
            overdriveEnabled: enabled))
    }

    func setACPIKeyboardBrightness(_ level: UInt32) async throws {
        acpiBrightnessLevels.append(level)
    }

    func subscribeATKEvents(_ handler: @escaping @Sendable ([UInt32]) -> Void) async throws {
        atkSubscriptionAttempts += 1
        try atkSubscriptionResult.get()
        atkHandler = handler
    }

    private var fanCurveWriteAttempts: [ROGFanCurveWriteRequest] = []
    private var fanCurveWriteResults: [ROGFanChannel: Result<UInt64, Error>] = [:]
    private var fanCurveWriteDelay: UInt64 = 0

    func configureFanCurveWrite(_ channel: ROGFanChannel, result: Result<UInt64, Error>, delay: UInt64 = 0) {
        fanCurveWriteResults[channel] = result
        fanCurveWriteDelay = delay
    }

    func attemptedFanCurveWrites() -> [ROGFanCurveWriteRequest] { fanCurveWriteAttempts }

    func requestFanCurve(_ request: ROGFanCurveWriteRequest) async throws -> ROGFanCurveSubmission {
        fanCurveWriteAttempts.append(request)
        if fanCurveWriteDelay > 0 { try await Task.sleep(nanoseconds: fanCurveWriteDelay) }
        let id = try (fanCurveWriteResults[request.channel] ?? .success(UInt64(fanCurveWriteAttempts.count + 500))).get()
        return ROGFanCurveSubmission(request: request, requestID: id, submittedAt: Date())
    }

    func configurePerformanceWrite(_ result: Result<ROGACPIModeRequest, Error>, delay: UInt64 = 0) {
        performanceWriteResult = result
        performanceWriteDelay = delay
    }

    func submittedPerformanceModes() -> [UInt32] { submittedModes }

    func configurePerformanceProbe(delayNanoseconds: UInt64) {
        performanceDelayNanoseconds = delayNanoseconds
        performanceProbeStarted = false
    }

    func isPerformanceProbeStarted() -> Bool { performanceProbeStarted }
    func queriedPerformanceCapabilityCount() -> Int { performanceProbeCount }
    func attemptedPerformanceModes() -> [UInt32] { performanceWriteAttempts }

    func writtenLevels() -> [Int] { writes }
    func writtenEffects() -> [(AuraEffect, Int)] { effectWrites }

    func performedActions() -> [ShortcutAction] { actions }

    func keyboardState() throws -> KeyboardState {
        guard connected else { throw HIDControllerError.deviceNotFound("测试设备") }
        return KeyboardState(
            device: HIDDeviceInfo(vendorID: 0x0b05, productID: 0x19b6,
                                  usagePage: 0xff82, usage: 0xcf, product: "N-KEY Device"),
            lastWrittenBrightness: level, reportByteCount: 32, hasAuraHeader: true,
            reportedBrightness: reportLiveBrightness ? level : nil,
            reportedEffect: reportLiveEffect ? effect : nil,
            reportedEffectSpeed: reportLiveEffect ? effectSpeed : nil,
            lastConfirmedEffect: lastConfirmedEffect,
            lastConfirmedEffectSpeed: lastConfirmedEffectSpeed
        )
    }

    func setBrightness(level: Int) throws {
        if failWrites { throw HIDControllerError.operationFailed("测试写入失败") }
        writes.append(level)
        self.level = level
    }

    func setEffect(_ effect: AuraEffect, speed: Int) throws {
        if failWrites { throw HIDControllerError.operationFailed("测试写入失败") }
        effectWrites.append((effect, speed))
        self.effect = effect
        effectSpeed = speed
        lastConfirmedEffect = effect
        lastConfirmedEffectSpeed = speed
    }

    func cpuTelemetry() throws -> CPUTelemetrySnapshot {
        guard let cpu else { throw CPUTelemetryError.driverUnavailable }
        return cpu
    }

    func performanceStatus() async throws -> PerformanceChannelStatus {
        performanceProbeStarted = true
        performanceProbeCount += 1
        if performanceDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: performanceDelayNanoseconds)
        }
        return try performanceStatusResult.get()
    }

    func requestThermalMode(_ mode: UInt32) async throws -> ROGACPIModeRequest {
        performanceWriteAttempts.append(mode)
        if performanceWriteDelay > 0 { try await Task.sleep(nanoseconds: performanceWriteDelay) }
        if let performanceWriteResult { return try performanceWriteResult.get() }
        submittedModes.append(mode)
        return ROGACPIModeRequest(requestID: UInt64(submittedModes.count), mode: mode,
                                  firmwareValue: 1, submittedAt: Date())
    }

    func performShortcutAction(_ action: ShortcutAction) throws {
        actions.append(action)
    }
}

final class AppInterfaceTests: XCTestCase {

    @MainActor
    func testPerformanceCapabilityRefreshIsIndependentAndReportsSuccess() async {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 11)
        ))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)

        await model.refresh()

        XCTAssertNotNil(model.keyboardState)
        XCTAssertEqual(model.performanceCapability?.requestID, 11)
        XCTAssertNil(model.performanceCapabilityError)
        XCTAssertEqual(model.performanceCapabilitySummary, "已确认三档能力；只读（写入未授权）")
    }

    @MainActor
    func testPerformanceCapabilitySurvivesKeyboardDisconnect() async {
        let session = FakeHardwareSession()
        await session.configure(connected: false)
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 13)
        ))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)

        await model.refresh()

        XCTAssertNil(model.keyboardState)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.performanceCapability?.requestID, 13)
        XCTAssertNil(model.performanceCapabilityError)
        XCTAssertEqual(model.performanceCapabilitySummary, "已确认三档能力；只读（写入未授权）")
    }

    @MainActor
    func testKeyboardWritesRemainAvailableWhilePerformanceProbeRuns() async {
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 14)
        ))
        await session.configurePerformanceProbe(delayNanoseconds: 300_000_000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let refreshTask = Task { await model.refresh() }

        while !(await session.isPerformanceProbeStarted()) {
            await Task.yield()
        }
        XCTAssertFalse(model.isBusy)

        await model.setBrightness(2)
        let writtenLevels = await session.writtenLevels()
        XCTAssertEqual(writtenLevels, [2])
        await refreshTask.value
    }

    @MainActor
    func testPerformanceCapabilityRefreshDistinguishesBridgeStates() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)

        await model.refreshPerformanceCapability()
        XCTAssertEqual(model.performanceCapabilitySummary, "ACPI bridge 未加载")

        await session.configurePerformanceCapability(.failure(ROGACPIBridgeError.incompatibleBridge))
        await model.refreshPerformanceCapability()
        XCTAssertEqual(model.performanceCapabilitySummary, "ACPI bridge 不匹配")

        await session.configurePerformanceCapability(.failure(ROGACPIBridgeError.malformedResponse))
        await model.refreshPerformanceCapability()
        XCTAssertEqual(model.performanceCapabilitySummary, "固件能力返回异常")

        // A non-root open is rejected before any query runs; the window must not
        // present that as a firmware or protocol problem.
        await session.configurePerformanceCapability(.failure(
            ROGACPIBridgeError.openFailed(Int32(bitPattern: 0xe00002c7))))
        await model.refreshPerformanceCapability()
        XCTAssertEqual(model.performanceCapabilitySummary, "需要授权：普通用户无法打开 ACPI bridge")
    }

    @MainActor
    func testUnsupportedPerformanceProfileSkipsBridgeQuery() async {
        let base = GA503QRProfile.profile
        let profile = ROGDeviceProfile(
            id: base.id, displayName: base.displayName, match: base.match,
            capabilities: DeviceCapabilities(
                keyboard: base.capabilities.keyboard,
                performance: PerformanceCapabilities(modes: [], state: .unsupported),
                fan: base.capabilities.fan, touchpad: base.capabilities.touchpad,
                shortcuts: base.capabilities.shortcuts),
            backends: base.backends)
        let session = FakeHardwareSession()
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 12)
        ))
        let model = ROGAppModel(profile: profile, session: session)

        await model.refreshPerformanceCapability()

        XCTAssertNil(model.performanceCapability)
        XCTAssertNil(model.performanceCapabilityError)
        XCTAssertEqual(model.performanceCapabilitySummary, "设备不支持")
    }

    @MainActor
    func testSharedSelectionAndFailedWriteRollback() async {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let app = MenuBarApp(model: model)
        let menu = app.buildQuickMenu()
        let shortcuts = menu.items.first { $0.title == "键盘灯亮度" }!.submenu!.items

        await model.refresh()
        XCTAssertNil(model.lastWrittenBrightness)
        XCTAssertEqual(app.windowController.brightnessControl.selectedSegment, -1)
        XCTAssertTrue(shortcuts.allSatisfy { $0.state == .off })
        let initialWrites = await session.writtenLevels()
        XCTAssertTrue(initialWrites.isEmpty, "Opening or refreshing UI must never set a default brightness")

        await model.setBrightness(2)
        XCTAssertEqual(app.windowController.brightnessControl.selectedSegment, 2)
        XCTAssertEqual(shortcuts.first { $0.state == .on }?.tag, 2)
        XCTAssertEqual(model.shortcutFeedback?.title, "键盘灯：中")
        XCTAssertEqual(model.shortcutFeedback?.tone, .success)
        XCTAssertEqual(model.shortcutFeedback?.progress, 2.0 / 3.0)
        await session.configure(failWrites: true)
        await model.setBrightness(3)
        XCTAssertEqual(app.windowController.brightnessControl.selectedSegment, 2)
        XCTAssertEqual(shortcuts.first { $0.state == .on }?.tag, 2)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.shortcutFeedback?.title, "键盘灯设置失败")
        XCTAssertEqual(model.shortcutFeedback?.tone, .failure)
        let finalWrites = await session.writtenLevels()
        XCTAssertEqual(finalWrites, [2])
    }

    @MainActor
    func testEffectSelectionUsesFirmwareReadback() async {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let app = MenuBarApp(model: model)
        await model.refresh()

        XCTAssertTrue(model.canSetEffect)
        await model.setEffect(.singleBreathing, speed: 2)

        let writes = await session.writtenEffects()
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.first?.0, .singleBreathing)
        XCTAssertEqual(writes.first?.1, 2)
        XCTAssertEqual(model.currentEffect, .singleBreathing)
        XCTAssertEqual(model.currentEffectSpeed, 2)
        XCTAssertEqual(app.windowController.rgbControl.selectedItem?.title, "呼吸")
        XCTAssertEqual(model.effectSummary, "当前灯效：呼吸 · 标准")
        XCTAssertEqual(model.actionMessage, "已设置灯效：呼吸")
    }

    @MainActor
    func testSharedAuraBufferUsesOnlyLastFirmwareConfirmedFallbackState() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        try? await session.setBrightness(level: 2)
        try? await session.setEffect(.singleBreathing, speed: 3)
        await session.configureReadback(
            liveBrightness: false,
            liveEffect: false,
            lastConfirmedEffect: .singleBreathing,
            lastConfirmedEffectSpeed: 3)

        await model.refresh()

        XCTAssertEqual(model.brightnessSummary, "上次固件确认：中")
        XCTAssertEqual(model.effectSummary, "上次固件确认：呼吸 · 快")
        XCTAssertFalse(model.brightnessIsFirmwareReported)
        XCTAssertFalse(model.currentEffectIsFirmwareReported)
        XCTAssertEqual(model.currentEffect, .singleBreathing)
        XCTAssertEqual(model.currentEffectSpeed, 3)
    }

    @MainActor
    func testUnavailableDeviceDisablesBothEntrypointsAndCanRecover() async {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        let app = MenuBarApp(model: model)
        let shortcuts = app.buildQuickMenu().items.first { $0.title == "键盘灯亮度" }!.submenu!.items
        await session.configure(connected: false)
        await model.refresh()
        XCTAssertFalse(app.windowController.brightnessControl.isEnabled)
        XCTAssertTrue(shortcuts.allSatisfy { !$0.isEnabled })
        await model.setBrightness(1)
        let writes = await session.writtenLevels()
        XCTAssertTrue(writes.isEmpty)
        await session.configure()
        await model.refresh()
        XCTAssertTrue(app.windowController.brightnessControl.isEnabled)
        XCTAssertTrue(shortcuts.allSatisfy(\.isEnabled))
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testWindowLifecycleAndQuickMenuScope() async throws {
        let application = NSApplication.shared
        let session = FakeHardwareSession()
        var date = Date(timeIntervalSince1970: 1000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session, now: { date })
        let app = MenuBarApp(model: model)
        XCTAssertEqual(app.buildQuickMenu().items.filter { !$0.isSeparatorItem }.map(\.title),
                       ["打开主窗口", "键盘灯亮度", "键盘灯效", "退出 ROG-Helper"])
        XCTAssertEqual((0..<app.windowController.performanceControl.segmentCount).map {
            app.windowController.performanceControl.label(forSegment: $0)
        }, ["静音", "均衡", "增强"])
        await model.refresh()
        let controller = app.windowController
        let window = try XCTUnwrap(controller.window)
        controller.present(refresh: false)
        XCTAssertTrue(window.isVisible)
        window.close()
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(controller.isMonitoringCPU)
        XCTAssertFalse(app.applicationShouldTerminateAfterLastWindowClosed(application))
        XCTAssertTrue(app.applicationShouldHandleReopen(application, hasVisibleWindows: false))
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(controller.window === window, "Reopen must reuse the same window")
        XCTAssertTrue(controller.isMonitoringCPU)
        window.close()
        XCTAssertFalse(controller.isMonitoringCPU)
        await Task.yield()

        for index in 0...60 {
            date = Date(timeIntervalSince1970: 1000 + Double(index))
            let wave = sin(Double(index) / 5)
            await session.configureCPU(CPUTelemetrySnapshot(
                temperatureCelsius: 63 + wave * 8, packagePowerWatts: 24 + wave * 12,
                averageFrequencyGHz: 3 + wave * 0.9, maximumFrequencyGHz: 4.2 + wave * 0.25,
                loadPercent: 36 + wave * 20, coreCount: 8))
            await model.refreshCPUTelemetry()
        }
        controller.present(refresh: false)

        // Optional snapshots render this app's own content view for visual QA.
        if let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            for (name, size, appearance) in [
                ("main-light", NSSize(width: 720, height: 740), NSAppearance.Name.aqua),
                ("main-dark", NSSize(width: 720, height: 740), NSAppearance.Name.darkAqua),
                ("main-tall", NSSize(width: 720, height: 1200), NSAppearance.Name.aqua),
                ("main-small", NSSize(width: 620, height: 540), NSAppearance.Name.aqua)
            ] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(size)
                let sections: [MainSection] = ["main-light", "main-small"].contains(name) ? MainSection.allCases : [.overview]
                for section in sections {
                    controller.select(section)
                    let view = try XCTUnwrap(window.contentView)
                    view.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let suffix = section == .overview ? "" : "-\(section)"
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name)\(suffix).png"))
                    let scroll = try XCTUnwrap(controller.currentPageScrollView)
                    let document = try XCTUnwrap(scroll.documentView)
                    document.layoutSubtreeIfNeeded()
                    let pageBitmap = try XCTUnwrap(document.bitmapImageRepForCachingDisplay(in: document.bounds))
                    document.cacheDisplay(in: document.bounds, to: pageBitmap)
                    try XCTUnwrap(pageBitmap.representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name)\(suffix)-page.png"))
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 1,
                                             "\(name) \(section) overflows horizontally")
                    XCTAssertGreaterThan(document.frame.height, 300, "\(name) \(section)")
                }
                controller.select(.overview)
            }
        }
        window.close()
    }

    @MainActor
    func testShortcutFeedbackOSDPresentation() throws {
        _ = NSApplication.shared
        let controller = ShortcutFeedbackWindowController()
        controller.present(ShortcutFeedback(
            title: "键盘灯：中", detail: "已发送亮度设置", symbolName: "lightbulb.fill",
            progress: 2.0 / 3.0
        ))
        let panel = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "ROGHelperShortcutFeedback"
        })
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(panel.level, .statusBar)

        if let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let view = try XCTUnwrap(panel.contentView)
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("shortcut-feedback.png"))
        }
        panel.orderOut(nil)
    }

    @MainActor
    func testUnsupportedCapabilitiesHiddenFromMenuButDisabledInWindow() async {
        _ = NSApplication.shared
        let base = GA503QRProfile.profile
        let noBrightness = ROGDeviceProfile(
            id: base.id, displayName: base.displayName, match: base.match,
            capabilities: DeviceCapabilities(
                keyboard: KeyboardCapabilities(backlight: .singleWhite, brightnessLevels: 0...3,
                                               canReadBrightness: false, canWriteBrightness: false, effects: []),
                performance: PerformanceCapabilities(modes: [], state: .unsupported),
                fan: FanCapabilities(channels: [:]),
                touchpad: TouchpadCapabilities(toggle: .unsupported),
                shortcuts: ShortcutCapabilities(state: .unsupported)),
            backends: base.backends)
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: noBrightness, session: session)
        let app = MenuBarApp(model: model)
        // Connection alone must not enable unsupported capabilities.
        await model.refresh()
        let visibleTitles = app.buildQuickMenu().items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(visibleTitles, ["打开主窗口", "退出 ROG-Helper"])
        let controller = app.windowController
        let controls: [NSControl] = [
            controller.brightnessControl, controller.rgbControl, controller.performanceControl,
            controller.fanButton, controller.touchpadControl
        ]
        for control in controls {
            XCTAssertNotNil(control.superview)
            // Controls live on sidebar pages; each must be visible on the page that owns it.
            XCTAssertTrue(MainSection.allCases.contains { section in
                controller.select(section)
                return !control.isHiddenOrHasHiddenAncestor
            }, "\(control) is not reachable on any page")
            XCTAssertFalse(control.isEnabled)
            if control === controller.fanButton {
                XCTAssertTrue(control.toolTip?.contains("读取两路厂家预设") == true)
            } else {
                XCTAssertTrue(control.toolTip?.contains("设备不支持") == true)
            }
        }
        XCTAssertEqual(controller.performanceControl.selectedSegment, -1)
        XCTAssertEqual(controller.touchpadControl.selectedSegment, -1)
        await model.setBrightness(2)
        let writes = await session.writtenLevels()
        XCTAssertTrue(writes.isEmpty)
    }

    @MainActor
    func testCPUTelemetryUpdatesGraphHistory() async {
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: FakeHardwareSession())
        await model.refreshCPUTelemetry()
        XCTAssertEqual(model.cpuTelemetry?.coreCount, 8)
        XCTAssertEqual(model.cpuTelemetry?.loadPercent, 42)
        let sample = model.cpuHistory.samples.first?.snapshot
        XCTAssertEqual(sample?.temperatureCelsius, 55)
        XCTAssertEqual(sample?.packagePowerWatts, 18)
        XCTAssertEqual(sample?.averageFrequencyGHz, 3.2)
        XCTAssertEqual(sample?.maximumFrequencyGHz, 4.1)
        XCTAssertEqual(sample?.loadPercent, 42)
        XCTAssertNil(model.cpuTelemetryError)
    }

    @MainActor
    func testCPUTelemetryHistoryIsBounded() async {
        var date = Date(timeIntervalSince1970: 1000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: FakeHardwareSession(), now: { date })
        for _ in 0..<65 {
            await model.refreshCPUTelemetry()
            date.addTimeInterval(1)
        }
        XCTAssertEqual(model.cpuHistory.samples.count, 61)
        XCTAssertEqual(model.cpuHistory.samples.first?.date.timeIntervalSince1970, 1004)
        date.addTimeInterval(120)
        await model.refreshCPUTelemetry()
        XCTAssertEqual(model.cpuHistory.samples.count, 1, "Resume must discard stale history")
    }

    @MainActor
    func testTelemetryFailureLeavesGapAndRecoversIndependentlyOfKeyboard() async {
        let session = FakeHardwareSession()
        var date = Date(timeIntervalSince1970: 1000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session, now: { date })
        await session.configure(connected: false)
        await model.refresh()
        await model.refreshCPUTelemetry()
        let valid = model.cpuTelemetry
        XCTAssertNotNil(valid)
        await session.configureCPU(nil)
        date.addTimeInterval(1)
        await model.refreshCPUTelemetry()
        XCTAssertNil(model.cpuTelemetry)
        XCTAssertNotNil(model.cpuTelemetryError)
        XCTAssertNil(model.cpuHistory.samples.last?.snapshot)
        await session.configureCPU(valid)
        date.addTimeInterval(1)
        await model.refreshCPUTelemetry()
        XCTAssertNotNil(model.cpuTelemetry)
        XCTAssertNil(model.cpuTelemetryError)
        XCTAssertEqual(model.cpuHistory.samples.count, 3)
        XCTAssertNil(model.cpuHistory.samples[1].snapshot)
        let writes = await session.writtenLevels()
        XCTAssertTrue(writes.isEmpty)
    }

    @MainActor
    func testPublicSystemShortcutActionsUseHardwareSessionExecutor() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.handleShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 16, report: [0x5a, 16], receivedAt: Date()))
        await model.handleShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 32, report: [0x5a, 32], receivedAt: Date()))
        await model.handleShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 124, report: [0x5a, 124], receivedAt: Date()))
        await model.handleShortcutEvent(ROGShortcutEvent(
            reportID: 0x5a, code: 108, report: [0x5a, 108], receivedAt: Date()))
        let actions = await session.performedActions()
        XCTAssertEqual(actions, [
            .adjustDisplayBrightness(delta: -1), .adjustDisplayBrightness(delta: 1),
            .toggleMicrophoneMute, .sleep
        ])
    }

    @MainActor
    func testDeviceControlsAutoReadWithoutStartupFirmwareWrites() async {
        let session = FakeHardwareSession()
        let controls = ROGDeviceControlStatus(supportsBatteryLimit: true,
                                              supportsScreenOverdrive: true,
                                              supportsOverdriveSupport: true,
                                              supportsATKEvents: true,
                                              overdriveSupported: true,
                                              overdriveEnabled: true)
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 3)
        ), controls: controls)
        let store = DeviceControlStore(defaults: UserDefaults(suiteName: "DeviceControlTests.\(UUID().uuidString)")!)
        store.setBatteryLimit(80)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                deviceControlStore: store)
        XCTAssertEqual(model.batteryChargeLimit, 80)
        await model.refresh()
        XCTAssertEqual(model.deviceControls, controls)
        let limits = await session.writtenBatteryLimits()
        let overdrive = await session.writtenOverdriveStates()
        let brightness = await session.writtenACPIBrightnessLevels()
        XCTAssertTrue(limits.isEmpty, "startup must not replay a charge-limit write")
        XCTAssertTrue(overdrive.isEmpty)
        XCTAssertTrue(brightness.isEmpty)
    }

    @MainActor
    func testPowerAndDisplayControlsRenderFromAutoReadState() async throws {
        _ = NSApplication.shared
        let session = FakeHardwareSession()
        let controls = ROGDeviceControlStatus(supportsBatteryLimit: true,
                                              supportsScreenOverdrive: true,
                                              supportsOverdriveSupport: true,
                                              overdriveSupported: true,
                                              overdriveEnabled: true)
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 5)
        ), controls: controls)
        let store = DeviceControlStore(defaults: UserDefaults(
            suiteName: "DeviceControlTests.\(UUID().uuidString)")!)
        store.setBatteryLimit(80)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                deviceControlStore: store)
        await model.refresh()

        let controller = MainWindowController(model: model)
        controller.present(refresh: false)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.select(.overview)

        XCTAssertEqual(controller.batteryLimitControl.selectedSegment, 1)
        XCTAssertEqual(controller.overdriveControl.state, .on)
        XCTAssertTrue(controller.batteryLimitControl.isEnabled)
        XCTAssertTrue(controller.overdriveControl.isEnabled)
        window.close()

        guard let directory = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        for (name, width, appearance) in [
            ("power-display-light", 720, NSAppearance.Name.aqua),
            ("power-display-narrow", 620, NSAppearance.Name.aqua)
        ] {
            let resolvedAppearance = try XCTUnwrap(NSAppearance(named: appearance))
            NSApp.appearance = resolvedAppearance
            let snapshotController = MainWindowController(model: model)
            snapshotController.present(refresh: false)
            let snapshotWindow = try XCTUnwrap(snapshotController.window)
            defer { snapshotWindow.close() }
            snapshotController.select(.overview)
            snapshotWindow.setContentSize(NSSize(width: width, height: 900))
            let snapshotView = try XCTUnwrap(snapshotWindow.contentView)
            snapshotView.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(snapshotController.currentPageScrollView)
            let document = try XCTUnwrap(scroll.documentView)
            document.layoutSubtreeIfNeeded()
            document.displayIfNeeded()
            var png: Data?
            resolvedAppearance.performAsCurrentDrawingAppearance {
                if let bitmap = document.bitmapImageRepForCachingDisplay(in: document.bounds) {
                    document.cacheDisplay(in: document.bounds, to: bitmap)
                    png = bitmap.representation(using: .png, properties: [:])
                }
            }
            try XCTUnwrap(png)
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        }
    }

    @MainActor
    func testDeviceControlWritesRejectUnsupportedAndInvalidValues() async {
        let session = FakeHardwareSession()
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.setBatteryChargeLimit(80)
        await model.setScreenOverdrive(true)
        await model.setACPIKeyboardBrightness(2)
        await model.setBatteryChargeLimit(39)
        await model.setBatteryChargeLimit(101)
        await model.setACPIKeyboardBrightness(4)
        let limits = await session.writtenBatteryLimits()
        let overdrive = await session.writtenOverdriveStates()
        let brightness = await session.writtenACPIBrightnessLevels()
        XCTAssertTrue(limits.isEmpty)
        XCTAssertTrue(overdrive.isEmpty)
        XCTAssertTrue(brightness.isEmpty)
    }

    @MainActor
    func testDeviceControlWritesAreExplicitAndUpdateLocalState() async {
        let session = FakeHardwareSession()
        let controls = ROGDeviceControlStatus(supportsBatteryLimit: true,
                                              supportsScreenOverdrive: true,
                                              supportsOverdriveSupport: true,
                                              supportsKeyboardBrightnessWrite: true,
                                              overdriveSupported: true)
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 4)
        ), controls: controls)
        let defaults = UserDefaults(suiteName: "DeviceControlTests.\(UUID().uuidString)")!
        let store = DeviceControlStore(defaults: defaults)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                deviceControlStore: store)
        await model.refresh()
        await model.setBatteryChargeLimit(60)
        await model.setScreenOverdrive(true)
        await model.setACPIKeyboardBrightness(3)
        let limits = await session.writtenBatteryLimits()
        let overdrive = await session.writtenOverdriveStates()
        let brightness = await session.writtenACPIBrightnessLevels()
        XCTAssertEqual(limits, [60])
        XCTAssertEqual(overdrive, [true])
        XCTAssertEqual(brightness, [3])
        XCTAssertEqual(model.batteryChargeLimit, 60)
        XCTAssertEqual(store.batteryLimit, 60)
        XCTAssertTrue(model.deviceControls.overdriveEnabled)
        XCTAssertEqual(model.lastWrittenBrightness, 3)
    }

    @MainActor
    func testScreenOverdriveMustMatchFirmwareReadbackBeforeUpdatingUI() async {
        let session = FakeHardwareSession()
        let controls = ROGDeviceControlStatus(supportsScreenOverdrive: true,
                                              supportsOverdriveSupport: true,
                                              overdriveSupported: true,
                                              overdriveEnabled: false)
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 5)
        ), controls: controls)
        await session.configureDeviceControls(.success(controls))
        await session.configureOverdriveWriteReadback(mirrorsWrite: false)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session)
        await model.refresh()

        await model.setScreenOverdrive(true)

        let writes = await session.writtenOverdriveStates()
        XCTAssertEqual(writes, [true])
        XCTAssertFalse(model.deviceControls.overdriveEnabled)
        XCTAssertTrue(model.errorMessage?.contains("固件回读为关闭") == true)
    }

    @MainActor
    func testACPIEventsReplaceDuplicateHIDEventsAndReachActions() async {
        let session = FakeHardwareSession()
        await session.configureATKSubscription(.success(()))
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 2)
        ), controls: ROGDeviceControlStatus(
            supportsATKEvents: true,
            supportsATKEventPolling: true,
            supportsATKEventInitialization: true))
        var date = Date(timeIntervalSince1970: 1000)
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                eventSubscriptionGate: ReadyACPIEventSubscriptionGate(),
                                now: { date })
        await model.refreshPerformanceCapability()
        model.setShortcutMonitoring(true)
        await model.startACPIEventMonitoring()
        XCTAssertTrue(model.isATKEventMonitoring)
        XCTAssertTrue(model.isShortcutMonitoring)
        XCTAssertFalse(model.hasObservedATKEvent)
        XCTAssertEqual(model.shortcutMonitorSummary, "ACPI 监听（HID 兜底）")
        await session.emitATKEvents([16, 16, 32, UInt32(UInt8.max) + 1, 0])
        for _ in 0..<20 {
            if await session.performedActions().count == 2 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.hasObservedATKEvent)
        XCTAssertEqual(model.shortcutMonitorSummary, "ACPI 事件")
        let actions = await session.performedActions()
        XCTAssertEqual(actions, [.adjustDisplayBrightness(delta: -1),
                                 .adjustDisplayBrightness(delta: 1)])
        XCTAssertEqual(model.shortcutEvents.map(\.source), [.acpi, .acpi])
        let hid = ROGShortcutEvent(reportID: 0x5a, code: 32,
                                   report: [0x5a, 16], receivedAt: date)
        await model.handleShortcutEvent(hid)
        let afterDuplicate = await session.performedActions()
        XCTAssertEqual(afterDuplicate.count, 2, "same HID code within the cross-source window is suppressed")
        date.addTimeInterval(0.3)
        await model.handleShortcutEvent(ROGShortcutEvent(reportID: 0x5a, code: 32,
                                                        report: [0x5a, 32], receivedAt: date))
        let stillDuplicated = await session.performedActions()
        XCTAssertEqual(stillDuplicated.count, 2,
                       "cross-source dedupe must cover the 250 ms ACPI poll and leeway")
        date.addTimeInterval(0.15)
        await model.handleShortcutEvent(ROGShortcutEvent(reportID: 0x5a, code: 32,
                                                        report: [0x5a, 32], receivedAt: date))
        let afterWindow = await session.performedActions()
        XCTAssertEqual(afterWindow.count, 3)
        XCTAssertTrue(model.isShortcutMonitoring)
        XCTAssertTrue(model.isATKEventMonitoring,
                      "HID remains passive and does not disable ACPI")
    }

    @MainActor
    func testLegacyATKEventsFlagKeepsHIDFallbackAndNeverStartsPolling() async {
        let session = FakeHardwareSession()
        await session.configureATKSubscription(.success(()))
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 2)
        ), controls: ROGDeviceControlStatus(
            supportsATKEvents: true,
            supportsATKEventPolling: false))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                eventSubscriptionGate: ReadyACPIEventSubscriptionGate())

        await model.refreshPerformanceCapability()
        model.setShortcutMonitoring(true)
        await model.startACPIEventMonitoring()

        XCTAssertFalse(model.isATKEventMonitoring)
        XCTAssertTrue(model.isShortcutMonitoring)
        XCTAssertEqual(model.shortcutMonitorSummary, "HID 回退")
        let attempts = await session.attemptedATKSubscriptions()
        XCTAssertEqual(attempts, 0)
    }

    @MainActor
    func testPollingWithoutInitializationKeepsHIDFallback() async {
        let session = FakeHardwareSession()
        await session.configureATKSubscription(.success(()))
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 2)
        ), controls: ROGDeviceControlStatus(
            supportsATKEvents: true,
            supportsATKEventPolling: true,
            supportsATKEventInitialization: false))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                eventSubscriptionGate: ReadyACPIEventSubscriptionGate())

        await model.refreshPerformanceCapability()
        model.setShortcutMonitoring(true)
        await model.startACPIEventMonitoring()

        XCTAssertFalse(model.isATKEventMonitoring)
        XCTAssertTrue(model.isShortcutMonitoring)
        XCTAssertEqual(model.shortcutMonitorSummary, "HID 回退")
        let attempts = await session.attemptedATKSubscriptions()
        XCTAssertEqual(attempts, 0)
    }

    @MainActor
    func testATKInitializationFailureKeepsHIDFallback() async {
        let session = FakeHardwareSession()
        await session.configureATKSubscription(.failure(ROGACPIBridgeError.controlUnavailable))
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 2)
        ), controls: ROGDeviceControlStatus(
            supportsATKEvents: true,
            supportsATKEventPolling: true,
            supportsATKEventInitialization: true))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                eventSubscriptionGate: ReadyACPIEventSubscriptionGate())

        await model.refreshPerformanceCapability()
        model.setShortcutMonitoring(true)
        await model.startACPIEventMonitoring()

        XCTAssertFalse(model.isATKEventMonitoring)
        XCTAssertFalse(model.hasObservedATKEvent)
        XCTAssertTrue(model.isShortcutMonitoring)
        XCTAssertEqual(model.shortcutMonitorSummary, "HID 回退")
        let attempts = await session.attemptedATKSubscriptions()
        XCTAssertEqual(attempts, 1)
    }

    @MainActor
    func testWakeRestartResubscribesACPIWhileHIDStaysActive() async {
        let session = FakeHardwareSession()
        await session.configureATKSubscription(.success(()))
        await session.configurePerformanceCapability(.success(
            ROGACPIBridgeCapability(rawValue: UInt32(ROG_ACPI_EXPECTED_CAPABILITY), requestID: 2)
        ), controls: ROGDeviceControlStatus(
            supportsATKEvents: true,
            supportsATKEventPolling: true,
            supportsATKEventInitialization: true))
        let model = ROGAppModel(profile: GA503QRProfile.profile, session: session,
                                eventSubscriptionGate: ReadyACPIEventSubscriptionGate())

        await model.refreshPerformanceCapability()
        model.setShortcutMonitoring(true)
        await model.startACPIEventMonitoring()
        await session.emitATKEvents([16])
        for _ in 0..<20 {
            if model.hasObservedATKEvent { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(model.hasObservedATKEvent)
        XCTAssertTrue(model.isShortcutMonitoring)

        await model.startACPIEventMonitoring(forceRestart: true)

        XCTAssertTrue(model.isATKEventMonitoring)
        XCTAssertFalse(model.hasObservedATKEvent)
        XCTAssertTrue(model.isShortcutMonitoring)
        XCTAssertEqual(model.shortcutMonitorSummary, "ACPI 监听（HID 兜底）")
        let attempts = await session.attemptedATKSubscriptions()
        XCTAssertEqual(attempts, 2)
    }
}
