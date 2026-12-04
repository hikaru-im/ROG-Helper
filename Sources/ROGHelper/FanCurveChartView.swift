import AppKit
import Charts
import ROGACPIBridgeKit
import SwiftUI

/// Editing rules shared by dragging and the keyboard. Every result stays
/// monotonic, at or above the matching factory point, and within 0…100.
enum FanCurveEditRule {
    /// Moves one point and pushes neighbours, like G-Helper: points to the
    /// right are raised to the new value, points to the left are lowered to it.
    static func move(_ base: [Int], floor: [Int], index: Int, to target: Int) -> [Int] {
        guard base.indices.contains(index), base.count == floor.count else { return base }
        let value = min(100, max(floor[index], target))
        var result = base
        result[index] = value
        for later in result.indices where later > index { result[later] = max(result[later], value) }
        for earlier in result.indices where earlier < index { result[earlier] = min(result[earlier], value) }
        return clamp(result, floor: floor)
    }

    /// Shifts the whole curve; each point is clamped to its factory floor and 100.
    static func shift(_ base: [Int], floor: [Int], by delta: Int) -> [Int] {
        guard base.count == floor.count else { return base }
        return clamp(base.map { $0 + delta }, floor: floor)
    }

    private static func clamp(_ values: [Int], floor: [Int]) -> [Int] {
        var result = zip(values, floor).map { min(100, max($1, $0)) }
        for index in result.indices.dropFirst() { result[index] = max(result[index], result[index - 1]) }
        return result
    }
}

struct FanCurveChartPoint: Identifiable, Equatable {
    let index: Int
    let temperature: Int
    let percentage: Int
    var id: Int { index }
}

@MainActor
@Observable
final class FanCurveChartState {
    var factory: [FanCurveChartPoint] = []
    var draft: [FanCurveChartPoint] = []
    var inputIsValid = true
    var isEditable = true
    var hoveredIndex: Int?
    var selectedIndex: Int?
    var draggedIndex: Int?
    var dragStart: [Int]?
    var shiftsWholeCurve = false
    var floor: [Int] { factory.map(\.percentage) }
    var percentages: [Int] { draft.map(\.percentage) }
    /// G-Helper shows 20…100 °C; widen only if a point falls below that.
    var temperatureDomain: ClosedRange<Int> {
        let lowest = (factory + draft).map(\.temperature).min() ?? 20
        return min(20, lowest / 10 * 10)...100
    }
}

/// Swift Charts editor for one channel. Dragging changes only percentages:
/// temperature points stay fixed until the helper accepts temperature writes.
/// Segments are a visual aid, not firmware interpolation or measured RPM.
@MainActor
final class FanCurveChartView: NSView {
    private(set) var draft: ROGFanCurveDraft?
    private(set) var inputIsValid = true
    /// Receives the full set of 8 edited percentages.
    var onEdit: (([Int]) -> Void)?
    var isEditable: Bool {
        get { state.isEditable }
        set { state.isEditable = newValue }
    }
    let state = FanCurveChartState()
    private var hostingView: NSHostingView<FanCurveChart>?
    private let snapshotImageView = NSImageView()
    private var snapshotWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("厂家与草稿的温度与风扇百分比对比图；可拖动草稿点调整百分比，连线仅为示意，不是实时曲线或 RPM")
        let chart = FanCurveChart(state: state) { [weak self] values in self?.onEdit?(values) }
        if SnapshotRendering.isActive {
            snapshotImageView.imageScaling = .scaleNone
            embed(snapshotImageView)
        } else {
            let host = NSHostingView(rootView: chart)
            hostingView = host
            embed(host)
        }
    }

    required init?(coder: NSCoder) { nil }

    private func embed(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func update(draft: ROGFanCurveDraft?, inputIsValid: Bool) {
        self.draft = draft
        self.inputIsValid = inputIsValid
        state.inputIsValid = inputIsValid
        if let draft {
            state.factory = (0..<8).map {
                FanCurveChartPoint(index: $0, temperature: Int(draft.factory.temperatures[$0]),
                                   percentage: Int(draft.factory.percentages[$0]))
            }
            state.draft = (0..<8).map {
                FanCurveChartPoint(index: $0, temperature: Int(draft.temperatures[$0]),
                                   percentage: Int(draft.percentages[$0]))
            }
        } else {
            state.factory = []
            state.draft = []
            state.selectedIndex = nil
        }
        let summary = draft.map { draft in
            (inputIsValid ? "已接受草稿" : "输入无效；显示上次已接受草稿") + "。" + (0..<8).map {
                "点 \($0 + 1)：厂家 \(draft.factory.temperatures[$0])°C/\(draft.factory.percentages[$0])%，草稿 \(draft.temperatures[$0])°C/\(draft.percentages[$0])%"
            }.joined(separator: "；")
        } ?? "没有可显示的厂家快照"
        setAccessibilityValue(summary)
        renderSnapshotIfNeeded(force: true)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 280) }

    override func layout() {
        super.layout()
        renderSnapshotIfNeeded(force: false)
    }

    /// Offscreen captures cannot see hosted SwiftUI, so snapshot runs draw the
    /// same chart into an image.
    private func renderSnapshotIfNeeded(force: Bool) {
        guard SnapshotRendering.isActive, bounds.width > 1, force || bounds.width != snapshotWidth else { return }
        snapshotWidth = bounds.width
        let renderer = ImageRenderer(content: FanCurveChart(state: state, onEdit: { _ in })
            .frame(width: bounds.width, height: bounds.height)
            .environment(\.colorScheme, effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light))
        renderer.scale = window?.backingScaleFactor ?? 2
        snapshotImageView.image = renderer.nsImage
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderSnapshotIfNeeded(force: true)
    }
}

struct FanCurveChart: View {
    @Bindable var state: FanCurveChartState
    var onEdit: ([Int]) -> Void
    @FocusState private var focused: Bool

    private var draftColor: Color { state.inputIsValid ? .accentColor : .red }
    private var highlightedIndex: Int? { state.draggedIndex ?? state.hoveredIndex ?? state.selectedIndex }

    var body: some View {
        Group {
            if state.draft.isEmpty {
                ContentUnavailableView("暂无厂家预设", systemImage: "chart.xyaxis.line")
            } else {
                chart
            }
        }
        .padding(.vertical, 4)
    }

    private var chart: some View {
        Chart {
            ForEach(state.factory) { point in
                AreaMark(x: .value("温度", point.temperature), y: .value("厂家下限", point.percentage),
                         series: .value("系列", "下限"))
                    .foregroundStyle(Color.secondary.opacity(0.12))
            }
            ForEach(state.factory) { point in
                LineMark(x: .value("温度", point.temperature), y: .value("百分比", point.percentage),
                         series: .value("系列", "厂家"))
                    .foregroundStyle(Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1.3, dash: [4, 3]))
                PointMark(x: .value("温度", point.temperature), y: .value("百分比", point.percentage))
                    .symbol(.circle)
                    .symbolSize(22)
                    .foregroundStyle(Color.secondary)
            }
            ForEach(state.draft) { point in
                LineMark(x: .value("温度", point.temperature), y: .value("百分比", point.percentage),
                         series: .value("系列", "草稿"))
                    .foregroundStyle(draftColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                PointMark(x: .value("温度", point.temperature), y: .value("百分比", point.percentage))
                    .symbol(.circle)
                    .symbolSize(point.index == highlightedIndex ? 150 : 64)
                    .foregroundStyle(draftColor)
            }
            if let index = highlightedIndex, state.draft.indices.contains(index) {
                let point = state.draft[index]
                RuleMark(x: .value("温度", point.temperature))
                    .foregroundStyle(Color.secondary.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .annotation(position: .top, spacing: 4,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        tooltip(for: point)
                    }
            }
        }
        .chartXScale(domain: state.temperatureDomain)
        .chartYScale(domain: 0...105)
        .chartXAxis {
            AxisMarks(values: Array(stride(from: state.temperatureDomain.lowerBound, through: 100, by: 10))) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel()
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { _ in
                AxisGridLine()
                AxisValueLabel()
            }
        }
        .chartXAxisLabel("温度 °C", alignment: .trailing)
        .chartYAxisLabel("风扇 %", position: .leading)
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            state.hoveredIndex = nearestIndex(to: location, proxy: proxy, geometry: geometry)
                        case .ended:
                            state.hoveredIndex = nil
                        }
                    }
                    .gesture(dragGesture(proxy: proxy, geometry: geometry))
            }
        }
        .focusable(state.isEditable)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            handleKey(press)
        }
        .opacity(state.isEditable ? 1 : 0.7)
    }

    private func tooltip(for point: FanCurveChartPoint) -> some View {
        let floor = state.factory.indices.contains(point.index) ? state.factory[point.index].percentage : 0
        return VStack(alignment: .leading, spacing: 2) {
            Text("点 \(point.index + 1) · \(point.temperature) °C").font(.caption.weight(.semibold))
            Text("草稿 \(point.percentage)% · 厂家 \(floor)%").font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func plotOrigin(_ proxy: ChartProxy, _ geometry: GeometryProxy) -> CGPoint {
        guard let anchor = proxy.plotFrame else { return .zero }
        return geometry[anchor].origin
    }

    private func nearestIndex(to location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy,
                              radius: CGFloat = 26) -> Int? {
        let origin = plotOrigin(proxy, geometry)
        var best: (index: Int, distance: CGFloat)?
        for point in state.draft {
            guard let x = proxy.position(forX: point.temperature),
                  let y = proxy.position(forY: point.percentage) else { continue }
            let distance = hypot(origin.x + x - location.x, origin.y + y - location.y)
            if distance <= radius, distance < (best?.distance ?? .infinity) { best = (point.index, distance) }
        }
        return best?.index
    }

    private func dragGesture(proxy: ChartProxy, geometry: GeometryProxy) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard state.isEditable else { return }
                if state.draggedIndex == nil {
                    guard let index = nearestIndex(to: value.startLocation, proxy: proxy, geometry: geometry) else {
                        return
                    }
                    state.draggedIndex = index
                    state.selectedIndex = index
                    state.dragStart = state.percentages
                    state.shiftsWholeCurve = NSEvent.modifierFlags.contains(.shift)
                    focused = true
                }
                guard let index = state.draggedIndex, let base = state.dragStart else { return }
                let origin = plotOrigin(proxy, geometry)
                guard let raw = proxy.value(atY: value.location.y - origin.y, as: Double.self) else { return }
                let target = Int(raw.rounded())
                let edited = state.shiftsWholeCurve
                    ? FanCurveEditRule.shift(base, floor: state.floor, by: target - base[index])
                    : FanCurveEditRule.move(base, floor: state.floor, index: index, to: target)
                if edited != state.percentages { onEdit(edited) }
            }
            .onEnded { _ in
                state.draggedIndex = nil
                state.dragStart = nil
                state.shiftsWholeCurve = false
            }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        guard state.isEditable, !state.draft.isEmpty else { return .ignored }
        let index = state.selectedIndex ?? 0
        switch press.key {
        case .leftArrow:
            state.selectedIndex = max(0, index - 1)
        case .rightArrow:
            state.selectedIndex = min(state.draft.count - 1, index + 1)
        default:
            state.selectedIndex = index
            let step = press.modifiers.contains(.shift) ? 5 : 1
            let delta = press.key == .upArrow ? step : -step
            let base = state.percentages
            let edited = press.modifiers.contains(.option)
                ? FanCurveEditRule.shift(base, floor: state.floor, by: delta)
                : FanCurveEditRule.move(base, floor: state.floor, index: index, to: base[index] + delta)
            if edited != base { onEdit(edited) }
        }
        return .handled
    }
}
