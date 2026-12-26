#if os(tvOS) || os(iOS)
import SwiftUI
import PrimuseKit

extension TVSoundProfile {
    mutating func setAdaptiveSibilance(_ active: Bool) {
        adaptiveSibilance = active
        if active && self[.sibilance] == 0 { self[.sibilance] = 2 }
    }
}

/// Both screens plot the same biquads as the renderer. The 0 dB line is relative to preamp.
struct TVTuningCurve: View {
    let profile: TVSoundProfile
    let rate: Double
    let bass: Bool
    let accent: Color
    var selection: Int?
    var onDrag: ((Int, Double, Double) -> Void)?
    @State private var dragging: Int?
    #if os(tvOS)
    private let fontSize: CGFloat = 22
    #else
    private let fontSize: CGFloat = 11
    #endif

    private var upper: Double { min(bass ? 250 : 20_000, rate * 0.49) }
    private var ticks: [Double] {
        (bass ? [20, 40, 60, 80, 100, 120, 180, 250] : [20, 50, 100, 250, 500, 1_000, 2_000, 5_000, 10_000, 20_000])
            .filter { $0 <= upper }
    }

    var body: some View {
        if let filters = profile.coefficients(sampleRate: rate) {
            let values = (0...320).map { i in
                let hz = 20 * pow(upper / 20, Double(i) / 320)
                return filters.reduce(0.0) { $0 + $1.gainDB(frequency: hz, sampleRate: rate) }
            }
            let limit = max(12, ceil((values.map(abs).max() ?? 0) / 6) * 6)
            GeometryReader { geo in
                let plot = CGRect(x: fontSize * 2.55, y: fontSize, width: max(1, geo.size.width - 4 * fontSize),
                                  height: max(1, geo.size.height - 3.3 * fontSize))
                let canvas = Canvas { context, _ in
                    render(&context, plot: plot, values: values, limit: limit)
                }
                #if os(iOS)
                if let onDrag {
                    canvas.contentShape(Rectangle()).gesture(drag(plot: plot, limit: limit, update: onDrag))
                } else { canvas }
                #else
                canvas
                #endif
            }
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(PMString("ext.tv.tune.response")))
            .accessibilityValue(Text(verbatim: ticks.map { hz in
                let db = filters.reduce(0.0) { $0 + $1.gainDB(frequency: hz, sampleRate: rate) }
                return String(format: "%.0f Hz %+.1f dB", hz, db)
            }.joined(separator: ", ")))
        } else {
            Text(PMString("ext.tv.tune.unsupported"))
        }
    }

    private func x(_ hz: Double, _ plot: CGRect) -> CGFloat {
        plot.minX + log(hz / 20) / log(upper / 20) * plot.width
    }

    private func render(_ context: inout GraphicsContext, plot: CGRect, values: [Double], limit: Double) {
        func y(_ db: Double) -> CGFloat { plot.midY - plot.height * db / (2 * limit) }
        func line(_ a: CGPoint, _ b: CGPoint, color: Color, dash: [CGFloat] = []) {
            var path = Path()
            path.move(to: a)
            path.addLine(to: b)
            context.stroke(path, with: .color(color), style: .init(lineWidth: 1, dash: dash))
        }
        func label(_ string: String, _ position: CGPoint, color: Color, anchor: UnitPoint = .center) {
            let text = Text(verbatim: string).font(.system(size: fontSize, weight: .medium).monospacedDigit()).foregroundColor(color)
            context.draw(text, at: position, anchor: anchor)
        }
        for value in [-limit, -limit / 2, 0, limit / 2, limit] {
            line(.init(x: plot.minX, y: y(value)), .init(x: plot.maxX, y: y(value)),
                 color: .primary.opacity(value == 0 ? 0.45 : 0.12))
            label(value == 0 ? "0" : String(format: "%+.0f", value), .init(x: plot.minX - 6, y: y(value)),
                  color: .secondary, anchor: .trailing)
        }
        for hz in ticks {
            let marker = bass && [60, 80, 100, 120].contains(hz)
            let axis = x(hz, plot)
            line(.init(x: axis, y: plot.minY), .init(x: axis, y: plot.maxY),
                 color: marker ? accent.opacity(0.55) : .primary.opacity(0.1), dash: marker ? [4, 4] : [])
            let labelText = hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
            label(labelText, .init(x: axis, y: plot.maxY + 1.25 * fontSize), color: marker ? accent : .secondary)
        }
        var curve = Path()
        for (i, db) in values.enumerated() {
            let point = CGPoint(x: plot.minX + plot.width * CGFloat(i) / CGFloat(values.count - 1), y: y(db))
            if i == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
        }
        var fill = curve
        fill.addLine(to: .init(x: plot.maxX, y: plot.midY))
        fill.addLine(to: .init(x: plot.minX, y: plot.midY))
        fill.closeSubpath()
        context.fill(fill, with: .color(accent.opacity(0.15)))
        context.stroke(curve, with: .color(accent), style: .init(lineWidth: fontSize * 0.19, lineJoin: .round))
        if profile.usesPEQ, selection != nil {
            for (i, filter) in profile.filters.enumerated() where (20...upper).contains(filter.frequency) {
                let axis = x(filter.frequency, plot)
                let selected = i == selection
                let index = Int(((axis - plot.minX) / plot.width * CGFloat(values.count - 1)).rounded())
                let center = y(values[min(max(index, 0), values.count - 1)])
                let radius = fontSize * (selected ? 0.52 : 0.32)
                let dot = Path(ellipseIn: CGRect(x: axis - radius, y: center - radius, width: 2 * radius, height: 2 * radius))
                context.fill(dot, with: .color(filter.enabled ? accent : .secondary))
                context.stroke(dot, with: .color(.primary.opacity(selected ? 1 : 0.45)), lineWidth: selected ? 2.5 : 1)
            }
        }
    }

    #if os(iOS)
    @State private var initialGain = 0.0
    @State private var initialLimit = 12.0
    private func drag(plot: CGRect, limit: Double, update: @escaping (Int, Double, Double) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 3).onChanged { event in
            if dragging == nil {
                initialLimit = limit
                if profile.usesPEQ {
                    let x0 = event.startLocation.x
                    let nearest = profile.filters.indices.filter { (20...upper).contains(profile.filters[$0].frequency) }.min {
                        abs(x(profile.filters[$0].frequency, plot) - x0) < abs(x(profile.filters[$1].frequency, plot) - x0)
                    }
                    if let nearest, abs(x(profile.filters[nearest].frequency, plot) - x0) < 22 {
                        dragging = nearest
                    } else { dragging = selection }
                    if let i = dragging, profile.filters.indices.contains(i) { initialGain = profile.filters[i].gain }
                } else {
                    dragging = 0
                    initialGain = 0
                }
            }
            guard let i = dragging, profile.filters.indices.contains(i) else { return }
            let position = min(1, max(0, (event.location.x - plot.minX) / plot.width))
            let gain = initialGain - event.translation.height * initialLimit * 2 / plot.height
            let hz = min(upper, (20 * pow(upper / 20, position)).rounded())
            update(i, hz, min(12, max(-12, (gain * 10).rounded() / 10)))
        }.onEnded { _ in dragging = nil }
    }
    #endif
}
#endif
