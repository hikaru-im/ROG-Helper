import AppKit

@MainActor
final class InstallationHealthWindowController: NSWindowController {
    let reportView = NSTextView()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 520),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "安装与授权检查报告"
        window.contentMinSize = NSSize(width: 520, height: 300)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = reportView
        reportView.isEditable = false
        reportView.isSelectable = true
        reportView.isRichText = false
        reportView.isAutomaticLinkDetectionEnabled = false
        reportView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        reportView.textContainerInset = NSSize(width: 16, height: 16)
        reportView.isHorizontallyResizable = false
        reportView.isVerticallyResizable = true
        reportView.autoresizingMask = [.width]
        reportView.textContainer?.widthTracksTextView = true
        reportView.textContainer?.containerSize = NSSize(width: 668, height: CGFloat.greatestFiniteMagnitude)
        reportView.setAccessibilityLabel("只读安装检查完整报告")
        window.contentView = scroll
    }

    required init?(coder: NSCoder) { nil }

    func update(summary: String, report: InstallationHealthReport?) {
        let date = report.map { DateFormatter.localizedString(from: $0.capturedAt, dateStyle: .medium, timeStyle: .medium) }
        reportView.string = summary + (date.map { "\n检查时间：\($0)" } ?? "")
            + "\n\n" + (report?.output ?? "尚无可用报告。")
            + "\n本报告仅检查安装与授权，不证明散热安全。\n"
    }
}
