import AppKit
import ROGACPIBridgeKit
import UniformTypeIdentifiers

/// Hardware access and confirmation are injected by the main window. Opening
/// this editor performs no I/O; every write requires an explicit action and
/// confirmation.
@MainActor
struct FanCurveDraftEditorContext {
    var canSubmitDrafts: ([ROGFanChannel: ROGFanCurveDraft]) -> Bool = { _ in false }
    var canSubmitCPUDraft: ([ROGFanChannel: ROGFanCurveDraft]) -> Bool = { _ in false }
    var canSubmitGPUDraft: ([ROGFanChannel: ROGFanCurveDraft]) -> Bool = { _ in false }
    var submissionState: (ROGFanChannel) -> ROGFanSubmissionState? = { _ in nil }
    var currentMessage: () -> String? = { nil }
    var submitDrafts: (([ROGFanChannel: ROGFanCurveDraft]) async -> Void)?
    var submitCPUDraft: (([ROGFanChannel: ROGFanCurveDraft]) async -> Void)?
    var submitGPUDraft: (([ROGFanChannel: ROGFanCurveDraft]) async -> Void)?
    var confirm: (_ title: String, _ message: String) -> Bool = { _, _ in false }
}

/// Custom fan curve editor. The chart is the only editing surface, as in
/// G-Helper; percentages are validated through the same path as file imports.
@MainActor
final class FanCurveDraftEditorController: NSWindowController {
    let channelControl = NSSegmentedControl(labels: ["CPU", "GPU"], trackingMode: .selectOne,
                                            target: nil, action: nil)
    let resetButton = NSButton(title: "重置", target: nil, action: nil)
    let saveDraftButton = NSButton(title: "存储…", target: nil, action: nil)
    let importDraftButton = NSButton(title: "导入…", target: nil, action: nil)
    let chartView = FanCurveChartView(frame: .zero)
    let fileMessageLabel = UI.label("")
    let applyButton = NSButton(title: "应用两路…", target: nil, action: nil)
    let applyCPUButton = NSButton(title: "仅 CPU…", target: nil, action: nil)
    let applyGPUButton = NSButton(title: "仅 GPU…", target: nil, action: nil)
    let cpuSubmissionLabel = UI.label("")
    let gpuSubmissionLabel = UI.label("")
    let messageLabel = UI.label("")
    private let identityLabel = UI.label("")
    private let changesLabel = UI.label("")
    let reviewLabel = UI.label("")
    private var changesRow = NSView()
    private var reviewRow = NSView()
    private var submissionRow = NSView()
    private var curveGroup = FormGroupView()
    private var applyGroup = FormGroupView()
    /// Backing values for the chart, one per point. They are not shown: the
    /// chart edits them and `validateInputs()` accepts or rejects the set.
    private(set) var percentageFields: [NSTextField] = []
    private(set) var drafts: [ROGFanChannel: ROGFanCurveDraft] = [:]
    private var failures: [ROGFanChannel: String] = [:]
    private var invalidInputs: Set<ROGFanChannel> = []
    private var inputs: [ROGFanChannel: [String]] = [:]
    private(set) var selectedChannel: ROGFanChannel = .cpu
    private(set) var isSubmitting = false
    private let context: FanCurveDraftEditorContext

    init(factoryCurves: [ROGFanChannel: ROGFactoryFanCurve],
         context: FanCurveDraftEditorContext = FanCurveDraftEditorContext()) {
        self.context = context
        for channel in ROGFanChannel.allCases {
            guard let factory = factoryCurves[channel], factory.channel == channel else {
                failures[channel] = "缺少本路厂家预设"
                continue
            }
            do { drafts[channel] = try ROGFanCurveDraft(factory: factory) }
            catch { failures[channel] = error.localizedDescription }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 720),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "自定义风扇曲线"
        window.contentMinSize = NSSize(width: 620, height: 520)
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildContent()
        renderChannel()
        refreshFromModel()
    }

    required init?(coder: NSCoder) { nil }

    private func buildContent() {
        guard let window else { return }
        channelControl.target = self
        channelControl.action = #selector(changeChannel(_:))
        channelControl.setAccessibilityLabel("风扇通道")
        resetButton.target = self
        resetButton.action = #selector(resetDraft(_:))
        resetButton.bezelStyle = .rounded
        resetButton.toolTip = "恢复为厂家预设"
        saveDraftButton.target = self
        saveDraftButton.action = #selector(saveDraftFile(_:))
        saveDraftButton.bezelStyle = .rounded
        importDraftButton.target = self
        importDraftButton.action = #selector(importDraftFile(_:))
        importDraftButton.bezelStyle = .rounded
        fileMessageLabel.setAccessibilityLabel("草稿文件操作结果")
        fileMessageLabel.isHidden = true
        chartView.heightAnchor.constraint(equalToConstant: 280).isActive = true
        chartView.setAccessibilityHelp("拖动圆点调整百分比，按住 Shift 拖动整条曲线；方向键微调选中点。")
        chartView.onEdit = { [weak self] values in self?.applyChartEdit(values) }
        applyButton.target = self
        applyButton.action = #selector(applyDrafts(_:))
        applyButton.bezelStyle = .rounded
        applyButton.keyEquivalent = "\r"
        applyButton.setAccessibilityLabel("应用两路自定义风扇曲线")
        applyCPUButton.target = self
        applyCPUButton.action = #selector(applyCPUDraft(_:))
        applyCPUButton.bezelStyle = .rounded
        applyCPUButton.setAccessibilityLabel("仅应用 CPU 自定义风扇曲线")
        applyGPUButton.target = self
        applyGPUButton.action = #selector(applyGPUDraft(_:))
        applyGPUButton.bezelStyle = .rounded
        applyGPUButton.setAccessibilityLabel("仅应用 GPU 自定义风扇曲线")
        cpuSubmissionLabel.setAccessibilityLabel("CPU 曲线提交状态")
        gpuSubmissionLabel.setAccessibilityLabel("GPU 曲线提交状态")
        reviewLabel.textColor = .systemRed
        reviewLabel.setAccessibilityLabel("曲线检查结果")
        for label in [identityLabel, changesLabel, reviewLabel, cpuSubmissionLabel, gpuSubmissionLabel,
                      fileMessageLabel, messageLabel] {
            label.font = .systemFont(ofSize: 11)
        }
        changesLabel.textColor = .secondaryLabelColor
        messageLabel.setAccessibilityLabel("操作结果")

        changesRow = SettingsForm.content(changesLabel, insets: NSEdgeInsets(top: 0, left: 12, bottom: 10, right: 12))
        reviewRow = SettingsForm.content(reviewLabel, insets: NSEdgeInsets(top: 0, left: 12, bottom: 10, right: 12))
        curveGroup.rows = [
            SettingsForm.row("风扇", detail: identityLabel, control: UI.horizontal([resetButton, channelControl])),
            SettingsForm.content(chartView),
            changesRow,
            reviewRow
        ]
        let submissions = UI.vertical([cpuSubmissionLabel, gpuSubmissionLabel], spacing: 2)
        submissionRow = SettingsForm.content(submissions, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
        applyGroup.rows = [
            SettingsForm.row("写入固件", control: UI.horizontal([applyCPUButton, applyGPUButton, applyButton])),
            submissionRow
        ]
        let page = SettingsForm.page([
            curveGroup,
            applyGroup,
            SettingsForm.section("草稿文件", rows: [
                SettingsForm.row("本地 JSON", detail: fileMessageLabel,
                                 control: UI.horizontal([importDraftButton, saveDraftButton]))
            ]),
            SettingsForm.content(messageLabel, insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        ], accessibilityLabel: "自定义风扇曲线")
        let content = NSView()
        content.addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            page.topAnchor.constraint(equalTo: content.topAnchor),
            page.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        window.contentView = content
    }

    private static func modeName(_ mode: ROGFanCurveMode) -> String {
        switch mode {
        case .silent: "静音"
        case .balanced: "均衡"
        case .turbo: "增强"
        }
    }

    private func show(_ label: NSTextField, _ text: String?) {
        label.stringValue = text ?? ""
        label.isHidden = label.stringValue.isEmpty
    }

    /// Chart edits arrive as a full 8-point set and go through validation.
    private func applyChartEdit(_ values: [Int]) {
        guard !isSubmitting, values.count == percentageFields.count else { return }
        for (field, value) in zip(percentageFields, values) { field.stringValue = String(value) }
        validateInputs()
        refreshFromModel()
    }

    private func renderChannel() {
        channelControl.selectedSegment = selectedChannel == .cpu ? 0 : 1
        percentageFields.removeAll()
        guard let draft = drafts[selectedChannel] else {
            chartView.update(draft: nil, inputIsValid: false)
            identityLabel.stringValue = failures[selectedChannel] ?? "缺少本路厂家预设"
            show(changesLabel, nil)
            show(reviewLabel, nil)
            layoutRows()
            refreshFromModel()
            return
        }
        identityLabel.stringValue = "\(Self.modeName(draft.factory.mode))预设 · 请求 #\(draft.factory.requestID)"
        show(changesLabel, draft.temperatureChanges.isEmpty
             ? nil : "温度点调整：" + draft.temperatureChanges.joined(separator: "；"))
        let values = inputs[selectedChannel] ?? draft.percentages.map(String.init)
        percentageFields = values.map { NSTextField(string: $0) }
        validateInputs()
        refreshFromModel()
    }

    private func layoutRows() {
        changesRow.isHidden = changesLabel.isHidden
        reviewRow.isHidden = reviewLabel.isHidden
        curveGroup.updateSeparators()
    }

    /// Revalidates the whole channel; invalid input never overwrites the last
    /// accepted draft. Raw values are kept per channel across switches.
    func validateInputs() {
        guard !isSubmitting else { return }
        guard var draft = drafts[selectedChannel], percentageFields.count == 8 else { return }
        let strings = percentageFields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        inputs[selectedChannel] = strings
        let values = strings.compactMap { value -> Int? in
            guard !value.isEmpty, value.count <= 3,
                  value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(value)
        }
        do {
            try draft.updatePercentages(values)
            drafts[selectedChannel] = draft
            invalidInputs.remove(selectedChannel)
            show(reviewLabel, nil)
        } catch {
            invalidInputs.insert(selectedChannel)
            show(reviewLabel, error.localizedDescription + "，未接受")
        }
        layoutRows()
        chartView.update(draft: drafts[selectedChannel], inputIsValid: !invalidInputs.contains(selectedChannel))
    }

    @objc private func changeChannel(_ sender: NSSegmentedControl) {
        guard !isSubmitting, (0...1).contains(sender.selectedSegment) else { return }
        validateInputs()
        selectedChannel = sender.selectedSegment == 0 ? .cpu : .gpu
        renderChannel()
    }

    @objc private func resetDraft(_ sender: Any?) {
        guard !isSubmitting, let factory = drafts[selectedChannel]?.factory,
              let reset = try? ROGFanCurveDraft(factory: factory) else { return }
        drafts[selectedChannel] = reset
        inputs.removeValue(forKey: selectedChannel)
        invalidInputs.remove(selectedChannel)
        renderChannel()
    }

    // MARK: - Files

    func exportDraftData() throws -> Data {
        validateInputs()
        guard !isSubmitting, invalidInputs.isEmpty else {
            throw ROGFanCurveDraftDocumentError.invalid("请先修正两路输入，并等待提交结束")
        }
        return try ROGFanCurveDraftDocument(drafts: drafts).encoded()
    }

    /// All-or-nothing local replacement. A malformed second channel must never
    /// partially overwrite the first or change model/audit/submission state.
    func importDraftData(_ data: Data) throws {
        guard !isSubmitting else {
            throw ROGFanCurveDraftDocumentError.invalid("提交期间不可替换草稿")
        }
        let document = try ROGFanCurveDraftDocument(data: data)
        let baselines = drafts.mapValues(\.factory)
        let replacement = try document.rebasedDrafts(factoryCurves: baselines)
        drafts = replacement
        inputs.removeAll()
        invalidInputs.removeAll()
        renderChannel()
        setFileMessage("已导入两路草稿，未写入硬件")
    }

    private func setFileMessage(_ message: String, isFailure: Bool = false) {
        fileMessageLabel.stringValue = message
        fileMessageLabel.textColor = isFailure ? .systemRed : .secondaryLabelColor
        fileMessageLabel.isHidden = message.isEmpty
    }

    @objc private func saveDraftFile(_ sender: Any?) {
        do {
            let data = try exportDraftData()
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "GA503QR-fan-draft.json"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try FanCurveDraftFile.write(data, to: url)
            setFileMessage("已存储：\(url.lastPathComponent)")
        } catch {
            setFileMessage("存储失败：\(error.localizedDescription)", isFailure: true)
        }
    }

    @objc private func importDraftFile(_ sender: Any?) {
        guard !isSubmitting else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导入"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try importDraftData(FanCurveDraftFile.read(from: url)) }
        catch {
            setFileMessage("导入失败，草稿未改变：\(error.localizedDescription)", isFailure: true)
        }
    }

    // MARK: - Model state

    /// Called by the main window whenever the model changes. The editor keeps
    /// its drafts, but actions stop as soon as the underlying snapshots expire.
    func refreshFromModel() {
        let completeDrafts = drafts.count == ROGFanChannel.allCases.count && invalidInputs.isEmpty
        let blocked = context.currentMessage()
        saveDraftButton.isEnabled = completeDrafts && !isSubmitting
        importDraftButton.isEnabled = drafts.count == 2 && !isSubmitting
        channelControl.isEnabled = !isSubmitting
        resetButton.isEnabled = drafts[selectedChannel] != nil && !isSubmitting
        for field in percentageFields { field.isEnabled = !isSubmitting }
        chartView.isEditable = !isSubmitting && drafts[selectedChannel] != nil
        applyButton.isEnabled = completeDrafts && !isSubmitting && context.submitDrafts != nil
            && context.canSubmitDrafts(drafts)
        applyButton.toolTip = applyButton.isEnabled ? "依次提交 CPU、GPU" : (blocked ?? "需要两路有效曲线和最新厂家预设")
        applyCPUButton.isEnabled = drafts[.cpu] != nil && invalidInputs.isEmpty && !isSubmitting
            && context.submitCPUDraft != nil && context.canSubmitCPUDraft(drafts)
        applyCPUButton.toolTip = applyCPUButton.isEnabled ? "只提交 CPU 曲线" : (blocked ?? "需要有效 CPU 曲线和最新厂家预设")
        applyGPUButton.isEnabled = drafts[.gpu] != nil && invalidInputs.isEmpty && !isSubmitting
            && context.submitGPUDraft != nil && context.canSubmitGPUDraft(drafts)
        applyGPUButton.toolTip = applyGPUButton.isEnabled ? "只提交 GPU 曲线" : (blocked ?? "需要有效 GPU 曲线和最新厂家预设")
        show(cpuSubmissionLabel, submissionSummary(.cpu).map { "CPU：" + $0 })
        show(gpuSubmissionLabel, submissionSummary(.gpu).map { "GPU：" + $0 })
        submissionRow.isHidden = cpuSubmissionLabel.isHidden && gpuSubmissionLabel.isHidden
        applyGroup.updateSeparators()
        show(messageLabel, blocked)
        messageLabel.textColor = currentMessageIsFailure ? .systemRed : .secondaryLabelColor
    }

    private func submissionSummary(_ channel: ROGFanChannel) -> String? {
        switch context.submissionState(channel) {
        case nil: nil
        case .notAttempted: "未派发"
        case .submitting: "正在提交…"
        case let .submitted(submission): "请求 #\(submission.requestID) 已发送，固件不回报是否生效"
        case let .uncertain(reason): "结果不确定：\(reason)"
        case let .invalidated(reason): "记录已失效：\(reason)"
        }
    }

    private var currentMessageIsFailure: Bool {
        guard let message = context.currentMessage() else { return false }
        return message.contains("失败") || message.contains("未提交") || message.contains("停止")
            || message.contains("超时") || message.contains("不确定")
    }

    // MARK: - Writes

    @objc private func applyDrafts(_ sender: Any?) {
        Task { await submitCurrentDrafts() }
    }

    @objc private func applyCPUDraft(_ sender: Any?) {
        Task { await submitCurrentCPUDraft() }
    }

    @objc private func applyGPUDraft(_ sender: Any?) {
        Task { await submitCurrentGPUDraft() }
    }

    func submitCurrentDrafts() async {
        validateInputs()
        guard !isSubmitting, invalidInputs.isEmpty,
              drafts.count == ROGFanChannel.allCases.count,
              let submitDrafts = context.submitDrafts, context.canSubmitDrafts(drafts) else {
            refreshFromModel()
            return
        }
        guard context.confirm("确认应用两路风扇曲线？", confirmationMessage()) else { return }
        await submitting { await submitDrafts(drafts) }
    }

    func submitCurrentCPUDraft() async {
        validateInputs()
        guard !isSubmitting, invalidInputs.isEmpty, drafts[.cpu] != nil,
              let submitCPU = context.submitCPUDraft,
              context.canSubmitCPUDraft(drafts) else {
            refreshFromModel()
            return
        }
        guard context.confirm("确认仅应用 CPU 风扇曲线？", singleConfirmationMessage(.cpu)) else { return }
        await submitting { await submitCPU(drafts) }
    }

    func submitCurrentGPUDraft() async {
        validateInputs()
        guard !isSubmitting, invalidInputs.isEmpty, drafts[.gpu] != nil,
              let submitGPU = context.submitGPUDraft,
              context.canSubmitGPUDraft(drafts) else {
            refreshFromModel()
            return
        }
        guard context.confirm("确认仅应用 GPU 风扇曲线？", singleConfirmationMessage(.gpu)) else { return }
        await submitting { await submitGPU(drafts) }
    }

    private func submitting(_ work: () async -> Void) async {
        isSubmitting = true
        refreshFromModel()
        defer {
            isSubmitting = false
            refreshFromModel()
        }
        await work()
    }

    private func pointList(_ draft: ROGFanCurveDraft) -> String {
        (0..<8).map { "\(draft.temperatures[$0])°C/\(draft.percentages[$0])%" }.joined(separator: "  ")
    }

    private func confirmationMessage() -> String {
        let modeName = drafts[.cpu].map { Self.modeName($0.factory.mode) } ?? "未知"
        let curveLines = ROGFanChannel.allCases.compactMap { channel -> String? in
            guard let draft = drafts[channel] else { return nil }
            return "\(channel == .cpu ? "CPU" : "GPU")（厂家请求 #\(draft.factory.requestID)）\n\(pointList(draft))"
        }.joined(separator: "\n\n")
        return """
        厂家来源：\(modeName)

        \(curveLines)

        将按 CPU → GPU 顺序提交，第一路失败会立即停止。提交后当前厂家预设失效，需重新读取后才能再次提交。

        可能只改变一路，且不会自动重试或回滚。固件没有提供实时曲线/PWM读回；返回 1 不代表曲线已生效、mailbox 槽位正确或散热安全。
        """
    }

    private func singleConfirmationMessage(_ channel: ROGFanChannel) -> String {
        guard let draft = drafts[channel] else { return "" }
        let name = channel == .cpu ? "CPU" : "GPU"
        let other = channel == .cpu ? "GPU" : "CPU"
        return """
        厂家来源：\(Self.modeName(draft.factory.mode))
        \(name)（厂家请求 #\(draft.factory.requestID)）
        \(pointList(draft))

        只提交 \(name)，\(other) 不会派发。提交后两路厂家预设都会失效，需重新读取后才能再次提交。

        固件没有提供实时曲线/PWM读回；返回 1 不代表曲线已生效、mailbox 槽位正确或散热安全。不会自动重试或回滚。
        """
    }

    static func confirmation(title: String, message: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "继续提交")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
