#if os(iOS)
import SwiftUI

struct MusicLaunchView: View {
    /// Normalized progress. The reduced-motion path uses the final composition.
    let progress: Double
    let dark: Bool

    private var t: Double { min(1, max(0, progress)) }

    var body: some View {
        GeometryReader { proxy in
            let side = min(560, proxy.size.width, proxy.size.height * 0.94)
            let title = phase(0.73, 0.93)
            ZStack {
                color(dark ? 0x100C16 : 0xFFF9FA)
                RadialGradient(colors: [color(dark ? 0x441534 : 0xFFDFEA), .clear],
                               center: .center, startRadius: 0, endRadius: side * 0.74)
                Canvas { context, size in
                    context.scaleBy(x: size.width / 400, y: size.height / 400)
                    draw(in: &context)
                }
                .frame(width: side, height: side)
                Text(verbatim: "Primuse")
                    .font(.system(size: side * 0.083, weight: .semibold, design: .rounded))
                    .tracking(-side * 0.002)
                    .foregroundStyle(color(dark ? 0xFFF9F5 : 0x431432))
                    .offset(y: side * (0.20 + (1 - title) * 0.017))
                    .opacity(title)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func phase(_ a: Double, _ b: Double) -> Double {
        let u = min(1, max(0, (t - a) / (b - a)))
        return u * u * (3 - 2 * u)
    }

    private func color(_ rgb: Int) -> Color {
        Color(red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    private func point(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: x, y: y)
    }

    private func mix(_ a: Double, _ b: Double, _ u: Double) -> Double {
        a + (b - a) * u
    }

    /// Both sides of each stroke use the same cubic knots. Each harmonic can
    /// therefore bend continuously into a different line inside the note.
    private struct Edge {
        let x: Double
        let y: Double
        let otherX: Double
        let otherY: Double

        init(_ x: Double, _ y: Double, _ otherX: Double, _ otherY: Double) {
            self.x = x
            self.y = y
            self.otherX = otherX
            self.otherY = otherY
        }
    }

    private static let stem = [
        Edge(45, 166, 45, 166),
        Edge(46, 157, 43, 181), Edge(62, 150, 69, 181), Edge(72, 149, 82, 166),
        Edge(85, 148, 93, 154), Edge(84, 121, 91, 118), Edge(87, 90, 93, 90),
        Edge(88, 73, 94, 73), Edge(92, 61, 100, 58), Edge(104, 55, 104, 55)
    ]
    private static let bowl = [
        Edge(80, 65, 80, 65),
        Edge(85, 43, 88, 45), Edge(119, 28, 114, 37), Edge(145, 35, 137, 42),
        Edge(184, 42, 165, 48), Edge(185, 80, 161, 75), Edge(153, 97, 146, 89),
        Edge(130, 109, 135, 100), Edge(104, 111, 117, 106), Edge(96, 118, 106, 109),
        Edge(96, 118, 102, 110), Edge(96, 118, 99, 113), Edge(96, 118, 96, 118)
    ]

    private func line(_ edge: [Edge], offset: Int, strand: Double, fold: Double) -> Path {
        let spread = strand - 0.5
        let swell = sin(t * 13.2) * 0.14 + 0.86
        func amplitude(_ u: Double) -> Double {
            let theta = u * 12.2 - t * 10.8 + spread * 1.85
            let envelope = sin(u * .pi)
            let tone = sin(theta) * 47 + cos(theta * 1.68 + spread * 3) * 19
            return (tone * swell + spread * 39) * envelope
        }
        func knot(_ i: Int) -> CGPoint {
            let e = edge[i]
            let u = Double(i + offset) / 21
            // Use the same tangent on both sides of each wave crest.
            let handle = [0.0, 1, -1][i % 3] / 21
            let anchor = u - handle
            let wave = amplitude(anchor) + (amplitude(anchor + 0.01) - amplitude(anchor - 0.01)) * handle / 0.02
            let x = mix(e.x, e.otherX, strand) - 110
            let y = mix(e.y, e.otherY, strand) - 105
            let arc = sin(.pi * fold) * spread
            return point(mix(10 + u * 380, 200 + x, fold) + arc * y * 0.58,
                         mix(200 + wave, 176 + y, fold) - arc * x * 0.6)
        }
        var path = Path()
        path.move(to: knot(0))
        for i in stride(from: 1, to: edge.count, by: 3) {
            path.addCurve(to: knot(i + 2), control1: knot(i), control2: knot(i + 1))
        }
        return path
    }

    private func draw(in context: inout GraphicsContext) {
        let ink = Gradient(colors: [color(dark ? 0xFFB998 : 0xFB6549), color(0xF43380), color(dark ? 0xEF49B9 : 0xBA137B)])
        let finish = GraphicsContext.Shading.linearGradient(ink, startPoint: point(238, 101), endPoint: point(161, 247))
        let spectrum = Gradient(colors: [.clear, color(0x9458E6), color(0xF13692), color(0xFF8752), .clear])
        let light = GraphicsContext.Shading.linearGradient(spectrum, startPoint: point(9, 200), endPoint: point(391, 200))
        let solid = phase(0.63, 0.83)
        for (edge, offset) in [(Self.stem, 0), (Self.bowl, 9)] {
            if solid > 0 {
                var mark = line(edge, offset: offset, strand: 0, fold: 1)
                func inner(_ i: Int) -> CGPoint {
                    point(90 + edge[i].otherX, 71 + edge[i].otherY)
                }
                for i in stride(from: edge.count - 1, through: 3, by: -3) {
                    mark.addCurve(to: inner(i - 3), control1: inner(i - 1), control2: inner(i - 2))
                }
                mark.closeSubpath()
                var inkLayer = context
                inkLayer.opacity = solid
                inkLayer.fill(mark, with: finish, style: FillStyle(eoFill: true))
            }
            guard solid < 1 else { continue }
            for i in 0...20 {
                let k = Double(i) / 20
                let fold = phase(0.19 + k * 0.12, 0.68 + k * 0.105)
                let path = line(edge, offset: offset, strand: k, fold: fold)
                var strings = context
                strings.opacity = (1 - solid) * (i.isMultiple(of: 5) ? 0.97 : 0.54)
                let width = i == 10 ? 2.4 : 1.02
                strings.stroke(path, with: light, lineWidth: width)
                if fold > 0 {
                    strings.opacity *= fold
                    strings.stroke(path, with: finish, lineWidth: width)
                }
            }
        }
    }
}
#endif
