import AppKit

/// Offscreen `cacheDisplay` captures cannot see hosted SwiftUI, so visual-QA
/// snapshot runs render charts into images instead.
@MainActor
enum SnapshotRendering {
    static var isActive = ProcessInfo.processInfo.environment["ROG_UI_SNAPSHOT_DIR"] != nil
}

/// Small label helpers shared by the windows.
@MainActor
enum UI {
    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                      secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = secondary ? .secondaryLabelColor : .labelColor
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    /// Right-hand value text in a form row, like System Settings' info rows.
    static func value(_ text: String = "—") -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.textColor = .secondaryLabelColor
        field.alignment = .right
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    static func vertical(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    static func horizontal(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        return stack
    }

    /// White SF Symbol on a colored rounded square, as in the System Settings sidebar.
    static func settingsIcon(_ symbol: String, color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                .applying(.init(paletteColors: [.white]))
            if let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) {
                let size = glyph.size
                glyph.draw(in: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                      width: size.width, height: size.height))
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// System Settings–style grouped form: a bold section title above a rounded
/// inset group, with hairline separators between rows. The window keeps the
/// plain system background; only the toolbar and sidebar use system glass.
@MainActor
enum SettingsForm {
    static let rowInsets = NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12)

    /// A labelled row. `detail` is a live secondary line that hides when empty.
    static func row(_ title: String, detail: NSTextField? = nil, control: NSView? = nil) -> NSView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        return row(titleView: titleLabel, detail: detail, control: control)
    }

    static func row(titleView: NSView, detail: NSTextField? = nil, control: NSView? = nil) -> NSView {
        var texts: [NSView] = [titleView]
        if let detail {
            detail.font = .systemFont(ofSize: 11)
            if detail.textColor == nil || detail.textColor == .labelColor { detail.textColor = .secondaryLabelColor }
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            texts.append(detail)
        }
        let text = NSStackView(views: texts)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.detachesHiddenViews = true
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView()
        stack.setViews([text], in: .leading)
        if let control {
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            control.setContentHuggingPriority(.required, for: .horizontal)
            // Stack views have no intrinsic width; keep button groups tight.
            let tight = control.widthAnchor.constraint(equalToConstant: 0)
            tight.priority = .init(260)
            tight.isActive = true
            // Trailing gravity keeps controls right-aligned like System Settings.
            stack.setViews([control], in: .trailing)
        }
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 16
        stack.distribution = .gravityAreas
        stack.edgeInsets = rowInsets
        stack.detachesHiddenViews = true
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        return stack
    }

    /// Full-width content inside a group (charts, monospaced details).
    static func content(_ view: NSView, insets: NSEdgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.right),
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insets.bottom)
        ])
        return container
    }

    /// A titled group. Hidden rows drop out together with their separator.
    static func section(_ title: String? = nil, rows: [NSView]) -> NSView {
        let group = FormGroupView()
        group.rows = rows
        guard let title else { return group }
        return titled(title, group)
    }

    /// Section header above an existing group; the header hides with the group.
    static func titled(_ title: String, _ group: FormGroupView) -> NSView {
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let header = content(heading, insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2))
        let stack = UI.vertical([header, group], spacing: 8)
        // Hide the whole titled block so the page keeps even spacing.
        group.header = stack
        group.updateSeparators()
        return stack
    }

    /// Vertical page of sections inside a scroll view with a flipped document.
    static func page(_ sections: [NSView], accessibilityLabel: String) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.setAccessibilityLabel(accessibilityLabel)
        let document = FlippedContentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        // Short pages fill the visible area and stay top-aligned; tall pages scroll.
        document.heightAnchor.constraint(greaterThanOrEqualTo: scroll.contentView.heightAnchor).isActive = true
        let stack = UI.vertical(sections, spacing: 22)
        document.addSubview(stack)
        // Shrink the document to max(visible area, content); sections keep their natural height.
        let shrink = document.heightAnchor.constraint(equalToConstant: 0)
        shrink.priority = .defaultLow
        stack.setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: document.bottomAnchor, constant: -24),
            shrink
        ])
        return scroll
    }
}

final class FlippedContentView: NSView {
    override var isFlipped: Bool { true }
}

/// Rounded inset group drawn with system colors; separators follow row visibility.
final class FormGroupView: NSView {
    override var isFlipped: Bool { true }
    private let stack = NSStackView()
    private var separators: [NSView] = []
    /// Section title set by `SettingsForm.titled`; hides together with the group.
    weak var header: NSView?

    var rows: [NSView] = [] {
        didSet { rebuild() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func rebuild() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        separators = []
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = HairlineView()
                separators.append(line)
                stack.addArrangedSubview(line)
                line.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 12).isActive = true
                line.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -12).isActive = true
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        updateSeparators()
    }

    /// A separator shows only between two visible rows.
    func updateSeparators() {
        var seenVisible = false
        for (index, row) in rows.enumerated() {
            if index > 0 { separators[index - 1].isHidden = !(seenVisible && !row.isHidden) }
            if !row.isHidden { seenVisible = true }
        }
        isHidden = !seenVisible
        header?.isHidden = !seenVisible
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        (dark ? NSColor.white.withAlphaComponent(0.05) : NSColor.black.withAlphaComponent(0.03)).setFill()
        path.fill()
        (dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.07)).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class HairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        let scale = window?.backingScaleFactor ?? 2
        NSRect(x: 0, y: bounds.midY - 0.5 / scale, width: bounds.width, height: 1 / scale).fill()
    }
}
