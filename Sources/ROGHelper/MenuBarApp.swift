import AppKit
import ROGACPIBridgeKit

@MainActor
final class MenuBarApp: NSObject, NSApplicationDelegate {
    let model: ROGAppModel
    let windowController: MainWindowController
    private let feedbackWindowController: ShortcutFeedbackWindowController
    private var statusItem: NSStatusItem?
    private var brightnessItems: [NSMenuItem] = []
    private var effectItems: [NSMenuItem] = []
    private var performanceItems: [NSMenuItem] = []
    private var isPerformanceMenuInstalled = false
    private var shortcutMonitor: ROGShortcutMonitor?

    init(model: ROGAppModel) {
        self.model = model
        windowController = MainWindowController(model: model)
        feedbackWindowController = ShortcutFeedbackWindowController()
        super.init()
        model.observe { [weak self] in
            self?.updateShortcuts()
            if let feedback = self?.model.shortcutFeedback {
                self?.feedbackWindowController.present(feedback)
            }
        }
    }

    static func run(profile: ROGDeviceProfile) {
        let app = NSApplication.shared
        let model = ROGAppModel(profile: profile, session: ROGHardwareSession(profile: profile),
                                fanWriteAudit: .standard,
                                fanMax: .standard,
                                installationHealthChecker: BundledInstallationHealthChecker(
                                    appBundle: Bundle.main.bundleURL),
                                helperInstaller: BundledHelperInstaller(appBundle: Bundle.main.bundleURL),
                                thermalPreferenceStore: .standard,
                                automaticThermalRestoreEnabled: true,
                                eventSubscriptionGate: ReadyACPIEventSubscriptionGate())
        let delegate = MenuBarApp(model: model)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        // NSApplication.delegate is weak; retain the UI owner until exit.
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installApplicationMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "ROG"
        item.button?.toolTip = "ROG-Helper"
        item.menu = buildQuickMenu()
        statusItem = item
        shortcutMonitor = ROGShortcutMonitor(profile: model.profile) { [weak model] event in
            Task { @MainActor in await model?.handleShortcutEvent(event) }
        }
        let hidActive = shortcutMonitor?.start() == true
        model.setShortcutMonitoring(hidActive)
        windowController.present()
        Task { [weak self] in
            await self?.model.startACPIEventMonitoring()
        }
        // Sleep ends this session's receipts; wake restores the saved target.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(self, selector: #selector(systemWillSleep(_:)),
                                    name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.addObserver(self, selector: #selector(systemDidWake(_:)),
                                    name: NSWorkspace.didWakeNotification, object: nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        shortcutMonitor?.stop()
        shortcutMonitor = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        windowController.present()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func buildQuickMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item("打开主窗口", action: #selector(openMainWindow(_:))))
        menu.addItem(.separator())
        brightnessItems.removeAll()
        if model.availability(of: .brightness).isAvailable {
            let brightness = NSMenuItem(title: "键盘灯亮度", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for level in model.profile.capabilities.keyboard.brightnessLevels {
                let shortcut = item(ROGAppModel.brightnessTitle(level), action: #selector(setBrightness(_:)))
                shortcut.tag = level
                shortcut.toolTip = "勾选表示最近设置的等级，并非实时亮度。"
                brightnessItems.append(shortcut)
                submenu.addItem(shortcut)
            }
            brightness.submenu = submenu
            menu.addItem(brightness)
            menu.addItem(.separator())
        }
        effectItems.removeAll()
        if !model.profile.capabilities.keyboard.effects.isEmpty {
            let effects = NSMenuItem(title: "键盘灯效", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let ordered: [AuraEffect] = [.singleStatic, .singleBreathing,
                                         .singleColorcycle, .rainbow]
            for effect in ordered where model.profile.capabilities.keyboard.effects.contains(effect) {
                let effectItem = item(effect.displayName, action: #selector(setEffect(_:)))
                effectItem.tag = ordered.firstIndex(of: effect) ?? 0
                effectItem.representedObject = effect.rawValue
                effectItem.toolTip = "勾选表示当前或最近一次由固件确认的灯效。"
                effectItems.append(effectItem)
                submenu.addItem(effectItem)
            }
            effects.submenu = submenu
            menu.addItem(effects)
            menu.addItem(.separator())
        }
        performanceItems.removeAll()
        if model.availability(of: .performance).isAvailable {
            let performance = NSMenuItem(title: "性能模式", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for mode in ROGAppModel.performanceModeCycle {
                let modeItem = item(mode.displayName, action: #selector(setPerformanceMode(_:)))
                modeItem.tag = mode.rawValue
                modeItem.toolTip = "启动和唤醒时自动恢复保存的档位。"
                performanceItems.append(modeItem)
                submenu.addItem(modeItem)
            }
            performance.submenu = submenu
            menu.addItem(performance)
            menu.addItem(.separator())
        }
        menu.addItem(item("退出 ROG-Helper", action: #selector(quit(_:)), key: "q"))
        updateShortcuts()
        return menu
    }

    private func installApplicationMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "关于 ROG-Helper", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "隐藏 ROG-Helper", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(.separator())
        appMenu.addItem(item("退出 ROG-Helper", action: #selector(quit(_:)), key: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(item("打开主窗口", action: #selector(openMainWindow(_:)), key: "0"))
        windowMenu.addItem(NSMenuItem(title: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func updateShortcuts() {
        // Performance availability depends on the runtime channel, so the menu
        // is rebuilt when it flips instead of being fixed at launch.
        let performanceAvailable = model.availability(of: .performance).isAvailable
        if performanceAvailable != isPerformanceMenuInstalled {
            isPerformanceMenuInstalled = performanceAvailable
            statusItem?.menu = buildQuickMenu()
        }
        for item in brightnessItems {
            item.isEnabled = model.canSetBrightness
            item.state = item.tag == model.lastWrittenBrightness ? .on : .off
        }
        for item in effectItems {
            item.isEnabled = model.canSetEffect
            item.state = item.representedObject as? String == model.currentEffect?.rawValue ? .on : .off
        }
        for item in performanceItems {
            item.isEnabled = model.canSubmitPerformanceMode
            item.state = item.tag == model.targetPerformanceMode.rawValue ? .on : .off
        }
        statusItem?.button?.toolTip = model.errorMessage
            ?? "ROG-Helper · \(model.brightnessSummary) · \(model.effectSummary)"
    }

    @objc private func openMainWindow(_ sender: Any?) {
        windowController.present()
    }

    @objc private func setBrightness(_ sender: NSMenuItem) {
        let level = sender.tag
        Task {
            await model.setBrightness(level)
            if model.errorMessage != nil { windowController.present(refresh: false) }
        }
    }

    @objc private func setPerformanceMode(_ sender: NSMenuItem) {
        guard let mode = PerformanceMode(rawValue: sender.tag) else { return }
        Task {
            await model.submitPerformanceMode(mode)
            if model.errorMessage != nil { windowController.present(refresh: false) }
        }
    }

    @objc private func setEffect(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let effect = AuraEffect(rawValue: raw) else { return }
        Task {
            await model.setEffect(effect, speed: 2)
            if model.errorMessage != nil { windowController.present(refresh: false) }
        }
    }

    @objc private func systemWillSleep(_ notification: Notification) {
        model.notePerformanceSessionBreak("系统休眠")
    }

    @objc private func systemDidWake(_ notification: Notification) {
        model.notePerformanceSessionBreak("系统唤醒")
        Task {
            await model.refreshPerformanceCapability()
            await model.restorePersistedThermalProfileIfNeeded()
            // HID never stopped, so a failed or delayed INIT on wake leaves the
            // passive fallback active while ACPI is reinitialized.
            await model.startACPIEventMonitoring(forceRestart: true)
        }
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(nil)
    }
}
