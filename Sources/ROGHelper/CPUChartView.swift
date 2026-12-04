import AppKit

@MainActor
final class CPUChartView: NSView {
    enum Metric {
        case temperature, power, frequency

        var title: String {
            switch self {
            case .temperature: return "温度"
            case .power: return "封装功耗"
            case .frequency: return "频率"
            }
        }
        var unit: String {
            switch self {
            case .temperature: return "°C"
            case .power: return "W"
            case .frequency: return "GHz"
            }
        }
        var color: NSColor {
            switch self {
            case .temperature: return .systemOrange
            case .power: return .systemRed
            case .frequency: return .systemBlue
            }
        }
        var defaultCeiling: Double {
            switch self {
            case .temperature: return 100
            case .power: return 60
            case .frequency: return 5
            }
        }
        func value(_ snapshot: CPUTelemetrySnapshot) -> Double {
            switch self {
            case .temperature: return snapshot.temperatureCelsius
            case .power: return snapshot.packagePowerWatts
            case .frequency: return snapshot.averageFrequencyGHz
            }
        }
        func formatted(_ value: Double) -> String {
            String(format: self == .frequency ? "%.2f" : "%.1f", value)
        }
    }

    private let metric: Metric
    private var history = CPUTelemetryHistory()
    private var error: String?
    private var ceiling: Double

    init(metric: Metric) {
        self.metric = metric
        ceiling = metric.defaultCeiling
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("\(metric.title)，最近 60 秒趋势")
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 120) }

    func update(history: CPUTelemetryHistory, error: String?) {
        self.history = history
        self.error = error
        // Keep a zero baseline and stable scale. Expand only if data exceeds it.
        for sample in history.samples {
            guard let snapshot = sample.snapshot else { continue }
            let value = metric == .frequency ? snapshot.maximumFrequencyGHz : metric.value(snapshot)
            if value.isFinite, value > ceiling {
                ceiling = ceil(value / metric.defaultCeiling) * metric.defaultCeiling
            }
        }
        let current = history.samples.last?.snapshot
        let summary: String
        if let error { summary = error }
        else if let current {
            summary = "\(metric.formatted(metric.value(current))) \(metric.unit)"
                + (metric == .frequency ? "，最高 \(metric.formatted(current.maximumFrequencyGHz)) GHz" : "")
        } else { summary = "等待 CPU 数据" }
        setAccessibilityValue(summary)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let plot = NSRect(x: 34, y: 20, width: max(1, bounds.width - 44), height: max(1, bounds.height - 46))
        drawText("\(metric.title) · \(metric.unit)", at: NSPoint(x: 0, y: bounds.maxY - 16), size: 12, weight: .medium)

        if let error {
            drawCentered(error, in: plot)
            return
        }
        guard let current = history.samples.last?.snapshot, let end = history.samples.last?.date else {
            drawCentered("等待 CPU 数据", in: plot)
            return
        }

        let currentText = metric == .frequency
            ? "平均 \(metric.formatted(current.averageFrequencyGHz))  ·  最高 \(metric.formatted(current.maximumFrequencyGHz))"
            : metric.formatted(metric.value(current))
        drawText(currentText, at: NSPoint(x: bounds.maxX - 10, y: bounds.maxY - 16), size: 11, rightAligned: true)

        NSColor.separatorColor.setStroke()
        let grid = NSBezierPath()
        for fraction in [0.0, 0.5, 1.0] {
            let y = plot.minY + plot.height * fraction
            grid.move(to: NSPoint(x: plot.minX, y: y))
            grid.line(to: NSPoint(x: plot.maxX, y: y))
            drawText(String(format: "%g", ceiling * fraction), at: NSPoint(x: plot.minX - 8, y: y - 6),
                     size: 10, rightAligned: true, color: .secondaryLabelColor)
        }
        grid.lineWidth = 0.5
        grid.stroke()
        drawText("60 秒前", at: NSPoint(x: plot.minX, y: 1), size: 10, color: .secondaryLabelColor)
        drawText("现在", at: NSPoint(x: plot.maxX, y: 1), size: 10, rightAligned: true, color: .secondaryLabelColor)

        NSGraphicsContext.saveGraphicsState()
        plot.insetBy(dx: -3, dy: -3).clip()
        if metric == .frequency {
            drawLine(in: plot, endingAt: end, color: .systemPurple, dashed: true) { $0.maximumFrequencyGHz }
        }
        drawLine(in: plot, endingAt: end, color: metric.color, value: metric.value)
        NSGraphicsContext.restoreGraphicsState()
        if metric == .frequency {
            let x = plot.midX - 50
            drawLegend("平均", at: NSPoint(x: x, y: 6), color: metric.color, dashed: false)
            drawLegend("最高", at: NSPoint(x: x + 65, y: 6), color: .systemPurple, dashed: true)
        }
    }

    private func drawLine(in plot: NSRect, endingAt end: Date, color: NSColor, dashed: Bool = false,
                          value: (CPUTelemetrySnapshot) -> Double) {
        let path = NSBezierPath()
        var previousDate: Date?
        var lastPoint: NSPoint?
        for sample in history.samples {
            guard let snapshot = sample.snapshot else { previousDate = nil; continue }
            let number = value(snapshot)
            guard number.isFinite else { previousDate = nil; continue }
            let age = end.timeIntervalSince(sample.date)
            let point = NSPoint(x: plot.maxX - plot.width * age / CPUTelemetryHistory.duration,
                               y: plot.minY + plot.height * min(max(number / ceiling, 0), 1))
            if let previousDate, sample.date.timeIntervalSince(previousDate) <= 3 {
                path.line(to: point)
            } else {
                path.move(to: point)
            }
            previousDate = sample.date
            lastPoint = point
        }
        color.setStroke()
        color.setFill()
        path.lineWidth = 1.8
        path.lineJoinStyle = .round
        if dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
        path.stroke()
        if let point = lastPoint {
            NSBezierPath(ovalIn: NSRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)).fill()
        }
    }

    private func drawLegend(_ text: String, at point: NSPoint, color: NSColor, dashed: Bool) {
        let line = NSBezierPath()
        line.move(to: point)
        line.line(to: NSPoint(x: point.x + 18, y: point.y))
        line.lineWidth = 1.5
        if dashed { line.setLineDash([4, 3], count: 2, phase: 0) }
        color.setStroke()
        line.stroke()
        drawText(text, at: NSPoint(x: point.x + 23, y: point.y - 5), size: 10, color: .secondaryLabelColor)
    }

    private func drawCentered(_ text: String, in rect: NSRect) {
        let text = attributed(text, size: 12, weight: .regular, color: .secondaryLabelColor)
        text.draw(at: NSPoint(x: rect.midX - text.size().width / 2, y: rect.midY - text.size().height / 2))
    }

    private func drawText(_ text: String, at point: NSPoint, size: CGFloat, weight: NSFont.Weight = .regular,
                          rightAligned: Bool = false, color: NSColor = .labelColor) {
        let text = attributed(text, size: size, weight: weight, color: color)
        text.draw(at: NSPoint(x: point.x - (rightAligned ? text.size().width : 0), y: point.y))
    }

    private func attributed(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight), .foregroundColor: color
        ])
    }
}
