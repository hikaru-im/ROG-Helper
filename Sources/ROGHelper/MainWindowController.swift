import AppKit
import ROGBridgeProtocol
import ROGACPIBridgeKit

/// Sidebar sections of the main window.
enum MainSection: Int, CaseIterable {
    case overview, fans, monitor, input, system

    var title: String {
        switch self {
        case .overview: "概览"
        case .fans: "风扇"
        case .monitor: "CPU 监控"
        case .input: "键盘与触控板"
        case .system: "系统"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .fans: "fan.fill"
        case .monitor: "waveform.path.ecg"
        case .input: "keyboard.fill"
        case .system: "gearshape.fill"
        }
    }

    var color: NSColor {
        switch self {
        case .overview: .systemRed
        case .fans: .systemTeal
        case .monitor: .systemGreen
        case .input: .systemOrange
        case .system: .systemGray
        }
    }
}

private extension NSToolbarItem.Identifier {
    static let rogRefresh = NSToolbarItem.Identifier("ROGHelper.refresh")
}

/// System Settings–style main window. Everything that can be read without
/// side effects (RPM, factory presets, installation state) is read
/// automatically while the window is open; only changes need a click.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private let model: ROGAppModel
    private let levels: [Int]
    private let effectOptions: [AuraEffect]
    private let effectSpeeds = [1, 2, 3]
    /// Segment order of performanceControl: 静音 → 均衡 → 增强.
    private let performanceModes: [PerformanceMode]
    private let factoryCurveModes: [PerformanceMode] = [.silent, .balanced, .turbo]

    // Controls
    let brightnessControl: NSSegmentedControl
    let performanceControl: NSSegmentedControl
    let batteryLimitControl = NSSegmentedControl(labels: ["60%", "80%", "100%"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    let overdriveControl = NSSwitch()
    let rgbControl = NSPopUpButton(frame: .zero, pullsDown: false)
    let effectSpeedControl = NSPopUpButton(frame: .zero, pullsDown: false)
    let touchpadControl = NSSegmentedControl(labels: ["关闭", "开启"], trackingMode: .selectOne, target: nil, action: nil)
    let shortcutStatusLabel = UI.value("检查中…")
    let factoryCurveModeControl = NSSegmentedControl(labels: ["静音", "均衡", "增强"],
                                                     trackingMode: .selectOne, target: nil, action: nil)
    let factoryCurveReadButton = NSButton(title: "重试", target: nil, action: nil)
    let fanDraftButton = NSButton(title: "编辑…", target: nil, action: nil)
    let fanCalibrationButton = NSButton(title: "校准", target: nil, action: nil)
    /// Manual RPM read; RPM is polled automatically, so this is not in the layout.
    let fanReadButton = NSButton(title: "读取转速", target: nil, action: nil)
    /// Kept for callers that open the curve editor; same button as `fanDraftButton`.
    var fanButton: NSButton { fanDraftButton }
    let installationCheckButton = NSButton(title: "重新检查", target: nil, action: nil)
    let installationReportButton = NSButton(title: "报告…", target: nil, action: nil)
    let installationSummaryLabel = UI.label("尚未检查")
    let installationOSCheckLabel = UI.value("require-os-check：未检查")
    let helperInstallButton = NSButton(title: "安装", target: nil, action: nil)
    /// Same action as `helperInstallButton`, shown on the overview page.
    let attentionInstallButton = NSButton(title: "安装", target: nil, action: nil)
    let helperInstallDetail = UI.label("")
    private let attentionTitle = NSTextField(labelWithString: "安装与授权需要处理")
    private lazy var attentionViewButton = navigationButton("查看", to: .system)

    // Live text
    private let performanceDetail = UI.label("")
    private let brightnessDetail = UI.label("")
    private let rgbDetail = UI.label("")
    private let touchpadDetail = UI.label("")
    private let factoryCurveDetail = UI.label("")
    private let fanCalibrationDetail = UI.label("")
    private let cpuTemperatureLabel = UI.value()
    private let cpuFanLabel = UI.value()
    private let gpuFanLabel = UI.value()
    private let cpuLoadLabel = UI.value()
    private let connectionLabel = UI.value()
    private let detailsLabel = UI.label("")
    private let feedbackLabel = UI.label("")
    private let cpuTemperatureChart = CPUChartView(metric: .temperature)
    private let cpuPowerChart = CPUChartView(metric: .power)
    private let cpuFrequencyChart = CPUChartView(metric: .frequency)

    // Rows and groups whose visibility follows the model
    private let attentionGroup = FormGroupView()
    private let fanStatusGroup = FormGroupView()
    private let installationGroup = FormGroupView()
    private let deviceControlGroup = FormGroupView()
    private var cpuFanRow = NSView()
    private var gpuFanRow = NSView()
    private var installationOSCheckRow = NSView()
    private var batteryLimitRow = NSView()
    private var overdriveRow = NSView()
    private var feedbackBar = NSView()
    private var feedbackPageBottom: NSLayoutConstraint?

    private(set) var installationReportWindow: InstallationHealthWindowController?
    private(set) var fanDraftEditor: FanCurveDraftEditorController?
    private let sidebar = MainSidebarViewController()
    private var pages: [MainSection: NSScrollView] = [:]
    private var refreshToolbarItem: NSToolbarItem?
    private(set) var selectedSection: MainSection = .overview
    /// Scroll view of the page that is currently visible.
    var currentPageScrollView: NSScrollView? { pages[selectedSection] }
    private var telemetryTask: Task<Void, Never>?
    private var fanPollTask: Task<Void, Never>?
    private var didCheckInstallation = false
    var isMonitoringCPU: Bool { telemetryTask != nil }

    init(model: ROGAppModel) {
        self.model = model
        levels = Array(model.profile.capabilities.keyboard.brightnessLevels)
        let preferredEffects: [AuraEffect] = [.singleStatic, .singleBreathing,
                                               .singleColorcycle, .rainbow]
        effectOptions = preferredEffects.filter(model.profile.capabilities.keyboard.effects.contains)
        brightnessControl = NSSegmentedControl(
            labels: levels.map(ROGAppModel.brightnessTitle), trackingMode: .selectOne,
            target: nil, action: nil
        )
        let preferredModeOrder: [PerformanceMode] = [.silent, .balanced, .turbo]
        let supportedModes = model.profile.capabilities.performance.modes
        performanceModes = supportedModes.isEmpty
            ? preferredModeOrder
            : preferredModeOrder.filter(supportedModes.contains)
        performanceControl = NSSegmentedControl(
            labels: performanceModes.map(\.displayName),
            trackingMode: .selectOne, target: nil, action: nil
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = MainSection.overview.title
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent()
        model.observe { [weak self] in self?.render() }
        render()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        telemetryTask?.cancel()
        fanPollTask?.cancel()
    }

    func windowWillClose(_ notification: Notification) {
        telemetryTask?.cancel()
        telemetryTask = nil
        fanPollTask?.cancel()
        fanPollTask = nil
    }

    func present(refresh: Bool = true) {
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if telemetryTask == nil {
            telemetryTask = Task { [weak model] in
                while !Task.isCancelled {
                    await model?.refreshCPUTelemetry()
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { break }
                }
            }
        }
        if fanPollTask == nil {
            // Connect first, then read presets once, then keep RPM current.
            fanPollTask = Task { [weak self] in
                if refresh { await self?.refreshAll() }
                await self?.autoReadFactoryCurves()
                while !Task.isCancelled {
                    await self?.pollFansIfIdle()
                    do { try await Task.sleep(for: .seconds(2)) }
                    catch { break }
                }
            }
        } else if refresh {
            Task { await refreshAll() }
        }
    }

    /// Shows `section` and keeps the sidebar selection in sync.
    func select(_ section: MainSection) {
        sidebar.select(section)
        showPage(section)
    }

    // MARK: - Automatic reads

    private func refreshAll() async {
        await model.refresh()
        await model.startACPIEventMonitoring()
        if !didCheckInstallation, model.installationHealthReport == nil, model.installationHealthError == nil,
           !model.isCheckingInstallationHealth {
            didCheckInstallation = true
            await model.refreshInstallationHealth()
        }
    }

    private func pollFansIfIdle() async {
        guard window?.isVisible == true, window?.isMiniaturized == false,
              !model.isReadingFans, model.canReadFanSpeeds else { return }
        await model.pollFanSpeeds()
    }

    /// Presets are static per mode: read once, again only after a mode change
    /// or an explicit retry. Never polled.
    private func autoReadFactoryCurves(retryErrors: Bool = false) async {
        guard model.factoryFanCurves.isEmpty || retryErrors && !model.factoryFanCurveErrors.isEmpty,
              retryErrors || model.factoryFanCurveErrors.isEmpty,
              !model.isReadingFactoryCurves,
              model.canReadFactoryFanCurves || model.isPollingFans else { return }
        await model.refreshFactoryFanCurves()
    }

    // MARK: - Layout

    private func buildContent() {
        guard let window else { return }
        configureControls()

        let pageHost = NSView()
        pageHost.translatesAutoresizingMaskIntoConstraints = false
        for section in MainSection.allCases {
            let page = SettingsForm.page(sections(for: section), accessibilityLabel: section.title)
            pageHost.addSubview(page)
            NSLayoutConstraint.activate([
                page.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
                page.topAnchor.constraint(equalTo: pageHost.topAnchor),
                page.bottomAnchor.constraint(equalTo: pageHost.bottomAnchor)
            ])
            page.isHidden = section != selectedSection
            pages[section] = page
        }

        feedbackLabel.font = .systemFont(ofSize: 12)
        feedbackLabel.setAccessibilityLabel("操作结果")
        let bar = UI.vertical([HairlineView(), SettingsForm.content(
            feedbackLabel, insets: NSEdgeInsets(top: 8, left: 20, bottom: 10, right: 20))], spacing: 0)
        bar.setContentHuggingPriority(.required, for: .vertical)
        bar.setContentCompressionResistancePriority(.required, for: .vertical)
        feedbackBar = bar
        let detailView = NSView()
        detailView.addSubview(pageHost)
        detailView.addSubview(bar)
        // The bar sits under the page; when hidden, the page reaches the bottom.
        let pageToBottom = pageHost.bottomAnchor.constraint(equalTo: detailView.bottomAnchor)
        pageToBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            pageHost.leadingAnchor.constraint(equalTo: detailView.leadingAnchor),
            pageHost.trailingAnchor.constraint(equalTo: detailView.trailingAnchor),
            pageHost.topAnchor.constraint(equalTo: detailView.topAnchor),
            pageToBottom,
            bar.leadingAnchor.constraint(equalTo: detailView.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: detailView.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: detailView.bottomAnchor)
        ])
        feedbackPageBottom = pageHost.bottomAnchor.constraint(equalTo: bar.topAnchor)
        let detail = NSViewController()
        detail.view = detailView

        sidebar.onSelect = { [weak self] section in self?.showPage(section) }
        let split = NSSplitViewController()
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 260
        sidebarItem.canCollapse = true
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 420
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(detailItem)
        window.contentViewController = split

        let toolbar = NSToolbar(identifier: "ROGHelperMainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar

        window.setContentSize(NSSize(width: 860, height: 640))
        window.contentMinSize = NSSize(width: 620, height: 480)
        window.center()
        window.setFrameAutosaveName("ROGHelperMainWindowSettings")
        sidebar.select(selectedSection)
    }

    private func configureControls() {
        brightnessControl.selectedSegment = -1
        brightnessControl.target = self
        brightnessControl.action = #selector(changeBrightness(_:))
        brightnessControl.setAccessibilityLabel("键盘灯亮度")
        brightnessControl.toolTip = model.availability(of: .brightness).reason

        performanceControl.selectedSegment = -1
        performanceControl.setAccessibilityLabel("性能模式")
        performanceControl.target = self
        performanceControl.action = #selector(setPerformanceMode(_:))
        performanceControl.isEnabled = false
        performanceDetail.setAccessibilityLabel("性能模式状态")

        batteryLimitControl.target = self
        batteryLimitControl.action = #selector(changeBatteryLimit(_:))
        batteryLimitControl.setAccessibilityLabel("电池充电上限")
        overdriveControl.target = self
        overdriveControl.action = #selector(changeOverdrive(_:))
        overdriveControl.setAccessibilityLabel("屏幕 Overdrive")

        rgbControl.removeAllItems()
        for effect in effectOptions { rgbControl.addItem(withTitle: effect.displayName) }
        rgbControl.selectItem(at: -1)
        rgbControl.target = self
        rgbControl.action = #selector(changeEffect(_:))
        rgbControl.setAccessibilityLabel("键盘灯效")
        rgbControl.controlSize = .small
        rgbControl.isEnabled = model.availability(of: .rgb).isAvailable
        rgbControl.toolTip = model.availability(of: .rgb).reason
        effectSpeedControl.removeAllItems()
        for speed in effectSpeeds {
            effectSpeedControl.addItem(withTitle: ROGAppModel.effectSpeedTitle(speed))
            effectSpeedControl.lastItem?.tag = speed
        }
        effectSpeedControl.selectItem(at: effectSpeeds.firstIndex(of: 2) ?? 1)
        effectSpeedControl.target = self
        effectSpeedControl.action = #selector(changeEffectSpeed(_:))
        effectSpeedControl.setAccessibilityLabel("键盘灯效速度")
        effectSpeedControl.controlSize = .small
        effectSpeedControl.isEnabled = false
        touchpadControl.selectedSegment = -1
        touchpadControl.setAccessibilityLabel("触控板开关")
        touchpadControl.isEnabled = model.availability(of: .touchpad).isAvailable
        touchpadControl.toolTip = model.availability(of: .touchpad).reason
        rgbDetail.stringValue = model.availability(of: .rgb).reason ?? ""
        touchpadDetail.stringValue = model.availability(of: .touchpad).reason ?? ""

        factoryCurveModeControl.target = self
        factoryCurveModeControl.action = #selector(selectFactoryCurveMode(_:))
        factoryCurveModeControl.setAccessibilityLabel("自定义曲线的基准厂家预设，不切换性能模式")
        factoryCurveReadButton.target = self
        factoryCurveReadButton.action = #selector(readFactoryCurves(_:))
        factoryCurveReadButton.controlSize = .small
        fanReadButton.target = self
        fanReadButton.action = #selector(readFanSpeeds(_:))
        fanDraftButton.target = self
        fanDraftButton.action = #selector(editFanDrafts(_:))
        fanDraftButton.setAccessibilityLabel("编辑 CPU 和 GPU 自定义风扇曲线")
        fanDraftButton.isEnabled = false
        fanCalibrationButton.target = self
        fanCalibrationButton.action = #selector(calibrateFans(_:))
        fanCalibrationButton.setAccessibilityLabel("两路风扇满速运行，测量最高转速")
        fanCalibrationDetail.setAccessibilityLabel("风扇最高转速")
        cpuFanLabel.setAccessibilityLabel("CPU 风扇转速")
        gpuFanLabel.setAccessibilityLabel("GPU 风扇转速")
        cpuTemperatureLabel.setAccessibilityLabel("CPU 温度")

        installationCheckButton.target = self
        installationCheckButton.action = #selector(checkInstallation(_:))
        installationCheckButton.setAccessibilityLabel("重新检查安装与授权")
        for button in [helperInstallButton, attentionInstallButton] {
            button.target = self
            button.action = #selector(installHelper(_:))
            button.setAccessibilityLabel("安装或更新性能 helper，需要管理员密码")
        }
        helperInstallDetail.setAccessibilityLabel("性能 helper 状态")
        installationReportButton.target = self
        installationReportButton.action = #selector(showInstallationReport(_:))
        installationSummaryLabel.setAccessibilityLabel("安装检查摘要")
        installationOSCheckLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        installationOSCheckLabel.setAccessibilityLabel("OS 逐消息复检配置")
        detailsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detailsLabel.textColor = .secondaryLabelColor
        detailsLabel.isSelectable = true
        detailsLabel.setAccessibilityLabel("设备详情")
    }

    private func sections(for section: MainSection) -> [NSView] {
        switch section {
        case .overview: overviewSections()
        case .fans: fanSections()
        case .monitor: monitorSections()
        case .input: inputSections()
        case .system: systemSections()
        }
    }

    private func overviewSections() -> [NSView] {
        attentionTitle.textColor = .systemRed
        attentionGroup.rows = [SettingsForm.row(
            titleView: attentionTitle,
            control: UI.horizontal([attentionInstallButton, attentionViewButton]))]
        cpuFanRow = SettingsForm.row("CPU 风扇", control: cpuFanLabel)
        gpuFanRow = SettingsForm.row("GPU 风扇", control: gpuFanLabel)
        fanStatusGroup.rows = [SettingsForm.row("CPU 温度", control: cpuTemperatureLabel), cpuFanRow, gpuFanRow]
        batteryLimitRow = SettingsForm.row("充电上限", control: batteryLimitControl)
        overdriveRow = SettingsForm.row("屏幕 Overdrive", control: overdriveControl)
        deviceControlGroup.rows = [batteryLimitRow, overdriveRow]
        return [
            attentionGroup,
            SettingsForm.section(rows: [
                SettingsForm.row("性能模式", detail: performanceDetail, control: performanceControl)
            ]),
            SettingsForm.titled("电源与显示", deviceControlGroup),
            SettingsForm.titled("状态", fanStatusGroup)
        ]
    }

    private func fanSections() -> [NSView] {
        return [
            SettingsForm.section("风扇曲线", rows: [
                SettingsForm.row("基准预设", detail: factoryCurveDetail,
                                 control: UI.horizontal([factoryCurveReadButton, factoryCurveModeControl])),
                SettingsForm.row("自定义曲线", control: fanDraftButton)
            ]),
            SettingsForm.section(rows: [
                SettingsForm.row("满速校准", detail: fanCalibrationDetail, control: fanCalibrationButton)
            ])
        ]
    }

    private func monitorSections() -> [NSView] {
        [SettingsForm.section(rows: [
            SettingsForm.row("CPU 负载", control: cpuLoadLabel),
            SettingsForm.content(cpuTemperatureChart),
            SettingsForm.content(cpuPowerChart),
            SettingsForm.content(cpuFrequencyChart)
        ])]
    }

    private func inputSections() -> [NSView] {
        [
            SettingsForm.section("键盘", rows: [
                SettingsForm.row("背光亮度", detail: brightnessDetail, control: brightnessControl),
                SettingsForm.row("灯效", detail: rgbDetail,
                                 control: UI.horizontal([rgbControl, effectSpeedControl])),
                SettingsForm.row("Fn 快捷键", control: shortcutStatusLabel)
            ]),
            SettingsForm.section("触控板", rows: [
                SettingsForm.row("触控板", detail: touchpadDetail, control: touchpadControl)
            ])
        ]
    }

    private func systemSections() -> [NSView] {
        installationOSCheckRow = SettingsForm.row("逐消息复检", control: installationOSCheckLabel)
        installationGroup.rows = [
            SettingsForm.row("性能 helper", detail: helperInstallDetail, control: helperInstallButton),
            SettingsForm.row("安装检查", detail: installationSummaryLabel,
                             control: UI.horizontal([installationCheckButton, installationReportButton])),
            installationOSCheckRow
        ]
        let info = Bundle.main.infoDictionary
        let version = [info?["CFBundleShortVersionString"] as? String,
                       (info?["CFBundleVersion"] as? String).map { "(\($0))" }]
            .compactMap { $0 }.joined(separator: " ")
        return [
            SettingsForm.titled("安装与授权", installationGroup),
            SettingsForm.section("设备", rows: [
                SettingsForm.row("型号", control: UI.value(model.profile.displayName)),
                SettingsForm.row("连接", control: connectionLabel),
                SettingsForm.row("版本", control: UI.value(version.isEmpty ? "—" : version)),
                SettingsForm.content(detailsLabel)
            ])
        ]
    }

    private func navigationButton(_ title: String, to section: MainSection) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(navigate(_:)))
        button.tag = section.rawValue
        return button
    }

    private func showPage(_ section: MainSection) {
        selectedSection = section
        for (key, page) in pages { page.isHidden = key != section }
        window?.title = section.title
        if section == .fans, window?.isVisible == true {
            Task { await autoReadFactoryCurves() }
        }
    }

    // MARK: - Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, .rogRefresh]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard itemIdentifier == .rogRefresh else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = "重新连接"
        item.toolTip = "重新连接设备"
        item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "重新连接")
        item.target = self
        item.action = #selector(refreshStatus(_:))
        item.autovalidates = false
        item.isEnabled = !model.isBusy
        item.isBordered = true
        refreshToolbarItem = item
        return item
    }

    // MARK: - Rendering

    private func setDetail(_ label: NSTextField, _ text: String?, color: NSColor = .secondaryLabelColor) {
        label.stringValue = text ?? ""
        label.textColor = color
        label.isHidden = label.stringValue.isEmpty
    }

    private func fanValue(_ channel: ROGFanChannel) -> (String, String?) {
        if let error = model.fanErrors[channel] { return ("不可用", error) }
        if let reading = model.fanReadings[channel] {
            return ("\(reading.rpm) RPM · \(model.fanMax.percent(reading))%", nil)
        }
        return ("—", nil)
    }

    private func render() {
        // Background RPM polls briefly hold the ACPI gate; keep gated controls
        // steady during a poll instead of flickering every two seconds.
        let settled = !model.isPollingFans
        let report = model.installationHealthReport
        let notice = model.acpiSafetyNotice

        // Overview
        let installAction = model.helperInstallAction
        let installTitle = model.isInstallingHelper ? "安装中…" : installAction == .install ? "安装" : "更新"
        attentionGroup.isHidden = !((report?.failureCount ?? 0) > 0 || model.installationHealthError != nil
            || installAction != nil || model.isInstallingHelper)
        attentionTitle.stringValue = installAction == .install ? "性能 helper 未安装"
            : installAction == .update ? "性能 helper 需要更新" : "安装与授权需要处理"
        let offersInstall = installAction != nil || model.isInstallingHelper
        for button in [helperInstallButton, attentionInstallButton] {
            button.title = installTitle
            button.isHidden = !offersInstall
            button.isEnabled = model.canInstallHelper
        }
        attentionViewButton.isHidden = offersInstall
        helperInstallDetail.stringValue = model.helperInstallSummary
        helperInstallDetail.textColor = model.helperInstallError != nil ? .systemRed
            : installAction != nil ? .systemOrange : .secondaryLabelColor
        if settled {
            performanceControl.isEnabled = model.canSubmitPerformanceMode
        }
        performanceControl.selectedSegment = model.profile.capabilities.performance.modes.isEmpty
            ? -1 : performanceModes.firstIndex(of: model.targetPerformanceMode) ?? -1
        performanceControl.toolTip = model.canSubmitPerformanceMode
            ? "保存的档位会在启动和系统唤醒后自动恢复。"
            : model.performanceCapabilitySummary
        // Explain only why the control is unavailable, and only once known.
        if settled {
            let unavailable = model.hasRefreshed && !model.isRefreshingPerformanceCapability
                && !model.canSubmitPerformanceMode
            setDetail(performanceDetail, unavailable ? model.performanceCapabilitySummary : nil,
                      color: notice != nil ? .systemRed : .secondaryLabelColor)
        }
        let canApplyControls = model.deviceControls.supportsBatteryLimit
            || model.deviceControls.overdriveSupported
        let controlsEnabled = settled && !model.isApplyingDeviceControl && model.canStartACPIRequestForUI
        batteryLimitRow.isHidden = !model.deviceControls.supportsBatteryLimit
        batteryLimitControl.isEnabled = controlsEnabled
        let limits = DeviceControlStore.batteryLimits
        batteryLimitControl.selectedSegment = model.batteryChargeLimit
            .flatMap { limits.firstIndex(of: $0) } ?? -1
        overdriveRow.isHidden = !(model.deviceControls.supportsScreenOverdrive
            && model.deviceControls.supportsOverdriveSupport
            && model.deviceControls.overdriveSupported)
        overdriveControl.isEnabled = controlsEnabled
        overdriveControl.state = model.deviceControls.overdriveEnabled ? .on : .off
        deviceControlGroup.isHidden = !canApplyControls
        deviceControlGroup.updateSeparators()
        cpuTemperatureLabel.stringValue = model.cpuTelemetry
            .map { String(format: "%.0f °C", $0.temperatureCelsius) } ?? "—"
        let hasFans = model.profile.capabilities.fan.channels.values.contains { $0 != .unsupported }
        cpuFanRow.isHidden = !hasFans
        gpuFanRow.isHidden = !hasFans
        for (label, channel) in [(cpuFanLabel, ROGFanChannel.cpu), (gpuFanLabel, .gpu)] {
            let (text, error) = fanValue(channel)
            label.stringValue = text
            label.toolTip = error
        }
        fanStatusGroup.updateSeparators()

        // Fans
        factoryCurveModeControl.selectedSegment = factoryCurveModes.firstIndex(of: model.selectedFactoryCurveMode) ?? -1
        factoryCurveModeControl.isEnabled = !model.isReadingFactoryCurves
        let curveError = ROGFanChannel.allCases.compactMap { model.factoryFanCurveErrors[$0] }.first
        if model.isReadingFactoryCurves {
            setDetail(factoryCurveDetail, "正在读取…")
        } else if let curveError {
            setDetail(factoryCurveDetail, curveError, color: .systemRed)
        } else {
            setDetail(factoryCurveDetail, nil)
        }
        factoryCurveReadButton.isHidden = curveError == nil || model.isReadingFactoryCurves
        if settled {
            factoryCurveReadButton.isEnabled = model.canReadFactoryFanCurves
            fanReadButton.isEnabled = model.canReadFanSpeeds
        }
        factoryCurveReadButton.toolTip = notice ?? "重新读取两路厂家预设"
        fanReadButton.toolTip = notice ?? "读取两路风扇转速"
        let curveModeMatchesTarget = model.selectedFactoryCurveMode == model.targetPerformanceMode
        fanDraftButton.isEnabled = curveModeMatchesTarget && !model.isReadingFactoryCurves
            && model.factoryFanCurves[.cpu] != nil && model.factoryFanCurves[.gpu] != nil
        fanDraftButton.toolTip = fanDraftButton.isEnabled ? nil
            : curveModeMatchesTarget ? "需先读取两路厂家预设" : "请先切换到保存的目标性能档位"
        if settled || model.isCalibratingFans {
            fanCalibrationButton.isEnabled = model.canCalibrateFans
        }
        fanCalibrationButton.title = model.isCalibratingFans ? "校准中…" : "校准"
        fanCalibrationButton.toolTip = notice ?? "增强模式下两路风扇 100% 运行，测得最高转速后恢复原性能模式"
        let calibrationFailed = model.fanCalibrationStatus?.hasPrefix("校准失败") == true
        setDetail(fanCalibrationDetail, model.fanCalibrationStatus ?? model.fanMaxSummary,
                  color: calibrationFailed ? .systemRed : .secondaryLabelColor)

        // CPU
        cpuLoadLabel.stringValue = model.cpuTelemetry?.loadPercent.map { String(format: "%.0f%%", $0) } ?? "—"
        for chart in [cpuTemperatureChart, cpuPowerChart, cpuFrequencyChart] {
            chart.update(history: model.cpuHistory, error: model.cpuTelemetryError)
        }

        // Keyboard
        brightnessControl.isEnabled = model.canSetBrightness
        brightnessControl.selectedSegment = model.lastWrittenBrightness.flatMap { levels.firstIndex(of: $0) } ?? -1
        setDetail(brightnessDetail, model.availability(of: .brightness).reason)
        let effectAvailability = model.availability(of: .rgb)
        rgbControl.isEnabled = effectAvailability.isAvailable && !model.isBusy
        rgbControl.toolTip = effectAvailability.reason
        if let current = model.currentEffect, let index = effectOptions.firstIndex(of: current) {
            rgbControl.selectItem(at: index)
        } else {
            rgbControl.selectItem(at: -1)
        }
        let selectedIndex = rgbControl.indexOfSelectedItem
        let selectedEffect = model.currentEffect
            ?? (effectOptions.indices.contains(selectedIndex) ? effectOptions[selectedIndex] : nil)
        let effectHasSpeed = selectedEffect?.usesSpeed == true
        effectSpeedControl.isHidden = !effectHasSpeed
        effectSpeedControl.isEnabled = effectHasSpeed && model.canSetEffect
        let speed = model.currentEffectSpeed ?? 2
        effectSpeedControl.selectItem(at: effectSpeeds.firstIndex(of: speed) ?? 1)
        shortcutStatusLabel.stringValue = model.shortcutMonitorSummary
        shortcutStatusLabel.textColor = model.isShortcutMonitoring
            ? .secondaryLabelColor : .systemOrange
        setDetail(rgbDetail, effectAvailability.reason)
        setDetail(touchpadDetail, touchpadDetail.stringValue)

        // System
        let failed = notice != nil || model.installationHealthError != nil || (report?.failureCount ?? 0) > 0
        installationSummaryLabel.stringValue = model.installationHealthSummary
        installationSummaryLabel.textColor = failed ? .systemRed
            : (report?.warningCount ?? 0) > 0 ? .systemOrange : .secondaryLabelColor
        let osCheck = report?.checks.first(where: { $0.detail.hasPrefix("require-os-check") })?.detail
        installationOSCheckLabel.stringValue = osCheck ?? "require-os-check：未检查"
        installationOSCheckRow.isHidden = osCheck == nil
        installationGroup.updateSeparators()
        if settled { installationCheckButton.isEnabled = model.canCheckInstallationHealth }
        installationCheckButton.title = model.isCheckingInstallationHealth ? "检查中…" : "重新检查"
        installationCheckButton.toolTip = notice
        installationReportButton.isEnabled = report != nil || model.installationHealthError != nil
        installationReportWindow?.update(summary: model.installationHealthSummary, report: report)
        connectionLabel.stringValue = model.connectionTitle
        connectionLabel.textColor = model.keyboardState != nil ? .systemGreen : .secondaryLabelColor
        detailsLabel.stringValue = model.diagnosticSummary

        // Window chrome
        window?.subtitle = model.connectionTitle
        refreshToolbarItem?.isEnabled = !model.isBusy
        let message = notice ?? model.errorMessage ?? model.actionMessage ?? ""
        feedbackLabel.stringValue = message
        feedbackLabel.textColor = notice == nil && model.errorMessage == nil ? .secondaryLabelColor : .systemRed
        feedbackBar.isHidden = message.isEmpty
        feedbackPageBottom?.isActive = !message.isEmpty

        if settled {
            fanDraftEditor?.refreshFromModel()
        }
    }

    // MARK: - Actions

    @objc private func navigate(_ sender: NSButton) {
        guard let section = MainSection(rawValue: sender.tag) else { return }
        select(section)
    }

    @objc private func setPerformanceMode(_ sender: NSSegmentedControl) {
        guard performanceModes.indices.contains(sender.selectedSegment) else { return }
        let mode = performanceModes[sender.selectedSegment]
        Task { await model.submitPerformanceMode(mode) }
    }

    @objc private func changeBrightness(_ sender: NSSegmentedControl) {
        guard levels.indices.contains(sender.selectedSegment) else { return }
        let level = levels[sender.selectedSegment]
        Task { await model.setBrightness(level) }
    }

    @objc private func changeEffect(_ sender: NSPopUpButton) {
        guard effectOptions.indices.contains(sender.indexOfSelectedItem) else { return }
        let effect = effectOptions[sender.indexOfSelectedItem]
        Task { await model.setEffect(effect, speed: selectedEffectSpeed) }
    }

    @objc private func changeEffectSpeed(_ sender: NSPopUpButton) {
        let index = rgbControl.indexOfSelectedItem
        guard effectOptions.indices.contains(index), effectOptions[index].usesSpeed else { return }
        Task { await model.setEffect(effectOptions[index], speed: selectedEffectSpeed) }
    }

    private var selectedEffectSpeed: Int {
        effectSpeedControl.selectedItem?.tag ?? 2
    }

    @objc private func changeBatteryLimit(_ sender: NSSegmentedControl) {
        let limits = DeviceControlStore.batteryLimits
        guard limits.indices.contains(sender.selectedSegment) else { return }
        Task { await model.setBatteryChargeLimit(limits[sender.selectedSegment]) }
    }

    @objc private func changeOverdrive(_ sender: NSSwitch) {
        Task { await model.setScreenOverdrive(sender.state == .on) }
    }

    @objc private func readFanSpeeds(_ sender: Any?) {
        Task { await model.refreshFanSpeeds() }
    }

    @objc private func selectFactoryCurveMode(_ sender: NSSegmentedControl) {
        guard factoryCurveModes.indices.contains(sender.selectedSegment) else { return }
        model.selectFactoryCurveMode(factoryCurveModes[sender.selectedSegment])
        Task { await autoReadFactoryCurves() }
    }

    @objc private func readFactoryCurves(_ sender: Any?) {
        Task { await model.refreshFactoryFanCurves() }
    }

    @objc private func editFanDrafts(_ sender: Any?) {
        guard fanDraftButton.isEnabled else { return }
        // Reuse the open editor so another click cannot discard unsaved input.
        if let editor = fanDraftEditor, editor.window?.isVisible == true {
            editor.showWindow(nil)
            editor.window?.makeKeyAndOrderFront(nil)
            return
        }
        let context = FanCurveDraftEditorContext(
            canSubmitDrafts: { [weak model] drafts in
                model?.canSubmitFanCurveDrafts(drafts) ?? false
            },
            canSubmitCPUDraft: { [weak model] drafts in
                model?.canSubmitCPUFanCurveDraft(drafts) ?? false
            },
            canSubmitGPUDraft: { [weak model] drafts in
                model?.canSubmitGPUFanCurveDraft(drafts) ?? false
            },
            submissionState: { [weak model] channel in
                model?.fanSubmissionStates[channel]
            },
            currentMessage: { [weak model] in
                guard let model else { return nil }
                return model.acpiSafetyNotice ?? model.errorMessage ?? model.actionMessage
            },
            submitDrafts: { [weak model] drafts in
                await model?.submitFanCurveDrafts(drafts)
            },
            submitCPUDraft: { [weak model] drafts in
                await model?.submitCPUFanCurveDraft(drafts)
            },
            submitGPUDraft: { [weak model] drafts in
                await model?.submitGPUFanCurveDraft(drafts)
            },
            confirm: FanCurveDraftEditorController.confirmation
        )
        let editor = FanCurveDraftEditorController(factoryCurves: model.factoryFanCurves, context: context)
        fanDraftEditor = editor
        editor.showWindow(nil)
        editor.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func calibrateFans(_ sender: Any?) {
        Task { await model.calibrateFans() }
    }

    @objc private func installHelper(_ sender: Any?) {
        Task { await model.installHelper() }
    }

    @objc private func refreshStatus(_ sender: Any?) {
        Task {
            await model.refresh()
            await autoReadFactoryCurves(retryErrors: true)
        }
    }

    @objc private func checkInstallation(_ sender: Any?) {
        Task { await model.refreshInstallationHealth() }
    }

    @objc private func showInstallationReport(_ sender: Any?) {
        guard installationReportButton.isEnabled else { return }
        let controller = installationReportWindow ?? InstallationHealthWindowController()
        installationReportWindow = controller
        controller.update(summary: model.installationHealthSummary, report: model.installationHealthReport)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }
}

/// Source-list sidebar with System Settings–style colored icons.
@MainActor
final class MainSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    let tableView = NSTableView()
    var onSelect: ((MainSection) -> Void)?
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("MainSidebarCell")

    override func loadView() {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = 30
        tableView.backgroundColor = .clear
        tableView.allowsEmptySelection = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel("功能分区")
        scroll.documentView = tableView
        view = scroll
    }

    func select(_ section: MainSection) {
        loadViewIfNeeded()
        guard tableView.selectedRow != section.rawValue else { return }
        tableView.selectRowIndexes(IndexSet(integer: section.rawValue), byExtendingSelection: false)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { MainSection.allCases.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let section = MainSection(rawValue: row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? NSTableCellView)
            ?? makeCell()
        cell.textField?.stringValue = section.title
        cell.imageView?.image = UI.settingsIcon(section.symbol, color: section.color)
        cell.setAccessibilityLabel(section.title)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let section = MainSection(rawValue: tableView.selectedRow) else { return }
        onSelect?(section)
    }

    private func makeCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.cellIdentifier
        let image = NSImageView()
        image.translatesAutoresizingMaskIntoConstraints = false
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = .byTruncatingTail
        text.font = .systemFont(ofSize: 13)
        cell.addSubview(image)
        cell.addSubview(text)
        cell.imageView = image
        cell.textField = text
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 22),
            image.heightAnchor.constraint(equalToConstant: 22),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 8),
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
}
