import AppKit

@MainActor
final class ShortcutFeedbackWindowController {
    private let panel: NSPanel
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let progressIndicator = NSProgressIndicator()
    private var hideTask: Task<Void, Never>?
    private var lastPresentedID: UUID?
    private var presentationGeneration = 0

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 92),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        configurePanel()
        buildContent()
    }

    deinit {
        hideTask?.cancel()
    }

    func present(_ feedback: ShortcutFeedback) {
        guard lastPresentedID != feedback.id else { return }
        lastPresentedID = feedback.id
        presentationGeneration &+= 1
        hideTask?.cancel()

        let symbol = NSImage(systemSymbolName: feedback.symbolName, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        iconView.image = symbol
        iconView.contentTintColor = tint(for: feedback.tone)
        titleLabel.stringValue = feedback.title
        detailLabel.stringValue = feedback.detail ?? ""
        detailLabel.isHidden = feedback.detail == nil || feedback.detail?.isEmpty == true
        if let progress = feedback.progress {
            progressIndicator.isHidden = false
            progressIndicator.doubleValue = progress
        } else {
            progressIndicator.isHidden = true
        }

        panel.setContentSize(NSSize(width: 360, height: feedback.progress == nil ? 84 : 98))
        positionOnActiveScreen()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }

        hideTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(1.25)) }
            catch { return }
            self?.dismiss()
        }
    }

    private func configurePanel() {
        panel.identifier = NSUserInterfaceItemIdentifier("ROGHelperShortcutFeedback")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .utilityWindow
    }

    private func buildContent() {
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 18
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 1
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        effect.translatesAutoresizingMaskIntoConstraints = false

        guard let content = panel.contentView else { return }
        content.wantsLayer = true
        content.addSubview(effect)
        NSLayoutConstraint.activate([
            effect.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            effect.topAnchor.constraint(equalTo: content.topAnchor),
            effect.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageAlignment = .alignCenter
        iconView.widthAnchor.constraint(equalToConstant: 28).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 28).isActive = true

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 2
        detailLabel.lineBreakMode = .byTruncatingTail

        progressIndicator.style = .bar
        progressIndicator.controlSize = .small
        progressIndicator.isIndeterminate = false
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 1
        progressIndicator.isHidden = true

        let labels = NSStackView(views: [titleLabel, detailLabel, progressIndicator])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        labels.setCustomSpacing(5, after: detailLabel)
        labels.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [iconView, labels])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 18),
            row.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -18),
            row.topAnchor.constraint(equalTo: effect.topAnchor, constant: 14),
            row.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -14),
            labels.trailingAnchor.constraint(equalTo: row.trailingAnchor)
        ])
    }

    private func positionOnActiveScreen() {
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let frame = panel.frame
        let x = visible.midX - frame.width / 2
        let y = visible.minY + max(80, visible.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func tint(for tone: ShortcutFeedbackTone) -> NSColor {
        switch tone {
        case .success: return .systemGreen
        case .info: return .systemBlue
        case .failure: return .systemRed
        }
    }

    private func dismiss() {
        guard panel.isVisible else { return }
        let generation = presentationGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.presentationGeneration == generation else { return }
                self.panel.orderOut(nil)
            }
        })
    }
}
