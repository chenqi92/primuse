import PrimuseKit
import SwiftUI

struct DeveloperTipBadgeMedallion: View {
    let badge: DeveloperTipBadge
    let isUnlocked: Bool
    var size: CGFloat = 58

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            SupporterMedalCanvas(tier: isUnlocked ? badge : nil)
                .frame(width: size, height: size)

            if isUnlocked {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: max(13, size * 0.27), weight: .semibold))
                    .foregroundStyle(.white, Color.accentColor)
                    .offset(x: 2, y: 2)
            }
        }
        .accessibilityHidden(true)
    }
}

struct DeveloperTipBadgeShowcase: View {
    let ledger: DeveloperTipBadgeLedger
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previewBadge: DeveloperTipBadge?
    @State private var flipped = false
    @State private var light: CGFloat = 0

    private var heroSize: CGFloat {
        #if os(tvOS)
        196
        #else
        156
        #endif
    }

    private var miniSize: CGFloat {
        #if os(tvOS)
        60
        #else
        44
        #endif
    }

    private var displayedTier: DeveloperTipBadge? {
        previewBadge ?? ledger.highestUnlockedBadge
    }

    private var dial: SupporterMedalDial {
        SupporterMedalDial(ledger: ledger)
    }

    var body: some View {
        VStack(spacing: 18) {
            heroButton
            tierSelectorRow
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    private var heroButton: some View {
        let medal = TurningSupporterMedal(
            tier: displayedTier,
            current: ledger.highestUnlockedBadge,
            dial: dial,
            angle: flipped ? 180 : 0,
            light: light,
            interactive: true
        )
        .frame(width: heroSize, height: heroSize)

        return Button {
            if reduceMotion {
                flipped.toggle()
            } else {
                withAnimation(.spring(duration: 0.62, bounce: 0.16)) {
                    flipped.toggle()
                }
            }
        } label: {
            #if !os(tvOS)
            medal
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        let normalized = (point.x / heroSize) * 2 - 1
                        light = max(-1, min(1, normalized))
                    case .ended:
                        withAnimation(.easeOut(duration: 0.35)) { light = 0 }
                    }
                }
            #else
            medal
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("developerTip.badge.hero")
    }

    private var tierSelectorRow: some View {
        HStack(spacing: 10) {
            ForEach(DeveloperTipBadge.allCases) { badge in
                let unlocked = ledger.isUnlocked(badge)
                let selected = displayedTier == badge
                Button {
                    let next = previewBadge == badge ? nil : badge
                    if reduceMotion {
                        previewBadge = next
                        if flipped { flipped = false }
                    } else {
                        withAnimation(.spring(duration: 0.42, bounce: 0.14)) {
                            previewBadge = next
                            if flipped { flipped = false }
                        }
                    }
                } label: {
                    VStack(spacing: 7) {
                        ZStack(alignment: .bottomTrailing) {
                            SupporterMedalCanvas(tier: badge)
                                .frame(width: miniSize, height: miniSize)
                                .opacity(unlocked || previewBadge == badge ? 1 : 0.48)
                                .padding(3)
                                .background {
                                    if selected {
                                        Circle()
                                            .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 2)
                                    }
                                }

                            if unlocked {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: max(12, miniSize * 0.28), weight: .semibold))
                                    .foregroundStyle(.white, Color.accentColor)
                                    .offset(x: 1, y: 1)
                            }
                        }

                        Text(LocalizedStringKey(badge.localizationKey))
                            #if os(tvOS)
                            .font(.caption.weight(selected || unlocked ? .semibold : .regular))
                            #else
                            .font(.caption2.weight(selected || unlocked ? .semibold : .regular))
                            #endif
                            .foregroundStyle(selected || unlocked ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("developerTip.badge.\(badge.rawValue)")
            }
        }
    }
}

private struct SupporterMedalDial: Equatable {
    let units: Int
    let targetUnits: Int
    let nextBadge: DeveloperTipBadge?

    init(ledger: DeveloperTipBadgeLedger) {
        units = ledger.totalUnits
        nextBadge = ledger.nextTargetBadge
        targetUnits = nextBadge?.requiredUnits ?? DeveloperTipBadge.masterStudio.requiredUnits
    }

    var fraction: Double {
        guard targetUnits > 0 else { return 1 }
        return min(1, Double(units) / Double(targetUnits))
    }

    var isComplete: Bool { nextBadge == nil }
    var percent: Int { min(100, targetUnits > 0 ? (units * 100 / targetUnits) : 100) }
}

private struct TurningSupporterMedal: View, Animatable {
    let tier: DeveloperTipBadge?
    let current: DeveloperTipBadge?
    let dial: SupporterMedalDial
    var angle: Double
    var light: CGFloat
    var interactive = false

    nonisolated var animatableData: AnimatablePair<Double, CGFloat> {
        get { AnimatablePair(angle, light) }
        set { angle = newValue.first; light = newValue.second }
    }

    var body: some View {
        let showingBack = angle >= 90
        let yaw = showingBack ? angle - 180 : angle
        let glint = light + CGFloat(sin(yaw * .pi / 180)) * 1.8
        SupporterMedalCanvas(
            tier: showingBack ? current : tier,
            dial: showingBack ? dial : nil,
            light: glint,
            interactive: interactive
        )
        .rotation3DEffect(
            .degrees(yaw + Double(light) * 6),
            axis: (x: 0, y: 1, z: 0),
            perspective: 0.54
        )
    }
}

private struct SupporterMedalCanvas: View {
    let tier: DeveloperTipBadge?
    var dial: SupporterMedalDial?
    var light: CGFloat = 0
    var interactive = false
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            context.translateBy(x: (size.width - side) / 2, y: (size.height - side) / 2)
            context.scaleBy(x: side / 200, y: side / 200)
            SupporterMedalGlass(tier: tier, dial: dial, light: light, opaque: opaque)
                .draw(in: &context)
        }
        .aspectRatio(1, contentMode: .fit)
        .background {
            if interactive, !opaque {
                let shape = SupporterMedalContour()
                if #available(iOS 26, macOS 26, tvOS 26, *) {
                    Color.clear.glassEffect(.regular.interactive(), in: shape)
                } else {
                    shape.fill(.thinMaterial)
                }
            }
        }
        .overlay {
            if let dial {
                SupporterMedalInscription(dial: dial)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct SupporterMedalContour: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 200
        return SupporterMedalGeometry.frame.applying(
            CGAffineTransform(
                a: scale, b: 0, c: 0, d: scale,
                tx: rect.midX - 100 * scale,
                ty: rect.midY - 100 * scale
            )
        )
    }
}

private struct SupporterMedalInscription: View {
    let dial: SupporterMedalDial

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            VStack(spacing: side * 0.022) {
                if let next = dial.nextBadge {
                    Text(LocalizedStringKey(next.localizationKey))
                } else {
                    Image(systemName: "checkmark.circle.fill")
                }

                Text(verbatim: dial.isComplete ? "\(dial.percent)%" : "\(dial.units) / \(dial.targetUnits)")
                    .font(.system(size: side * 0.125, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)

                if !dial.isComplete {
                    Text(verbatim: "\(dial.percent)%")
                        .monospacedDigit()
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .font(.system(size: side * 0.064, weight: .semibold))
            .foregroundStyle(.white.opacity(0.88))
            .frame(width: side * 0.48)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }
}

private enum SupporterMedalGeometry {
    static let frame: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 100, y: 5))
        p.addQuadCurve(to: CGPoint(x: 143, y: 26), control: CGPoint(x: 128, y: 5))
        p.addQuadCurve(to: CGPoint(x: 174, y: 57), control: CGPoint(x: 174, y: 24))
        p.addQuadCurve(to: CGPoint(x: 195, y: 100), control: CGPoint(x: 195, y: 72))
        p.addQuadCurve(to: CGPoint(x: 174, y: 143), control: CGPoint(x: 195, y: 128))
        p.addQuadCurve(to: CGPoint(x: 143, y: 174), control: CGPoint(x: 174, y: 174))
        p.addQuadCurve(to: CGPoint(x: 100, y: 195), control: CGPoint(x: 128, y: 195))
        p.addQuadCurve(to: CGPoint(x: 57, y: 174), control: CGPoint(x: 72, y: 195))
        p.addQuadCurve(to: CGPoint(x: 26, y: 143), control: CGPoint(x: 26, y: 174))
        p.addQuadCurve(to: CGPoint(x: 5, y: 100), control: CGPoint(x: 5, y: 128))
        p.addQuadCurve(to: CGPoint(x: 26, y: 57), control: CGPoint(x: 5, y: 72))
        p.addQuadCurve(to: CGPoint(x: 57, y: 26), control: CGPoint(x: 26, y: 24))
        p.addQuadCurve(to: CGPoint(x: 100, y: 5), control: CGPoint(x: 72, y: 5))
        p.closeSubpath()
        return p
    }()

    static let metals: [[String]] = [
        ["#354152", "#95A2B0", "#637489", "#3A4759", "#8594A6", "#3E4959", "#182637"],
        ["#843923", "#FFDC99", "#CE7540", "#8B422B", "#FFC88C", "#E9985E", "#733323"],
        ["#405476", "#FFFFFF", "#B2CBE5", "#627EA1", "#F5FFFF", "#C5D9F1", "#566583"],
        ["#965022", "#FFF6B1", "#FBC04D", "#AB5B1B", "#FFF294", "#F5AD38", "#864117"],
        ["#5175ED", "#74F3ED", "#E7FCFF", "#D89BF9", "#FF947F", "#FFE989", "#4DE8CA", "#8DA5FF", "#754DCC"],
    ]

    static func rank(for tier: DeveloperTipBadge?) -> Int {
        switch tier {
        case nil: 0
        case .firstNote: 1
        case .resonance: 2
        case .goldenVinyl: 3
        case .masterStudio: 4
        }
    }
}

private struct SupporterMedalGlass {
    let tier: DeveloperTipBadge?
    let dial: SupporterMedalDial?
    let light: CGFloat
    let opaque: Bool

    private typealias Paint = GraphicsContext.Shading

    private func rim(_ s: CGFloat) -> Path {
        SupporterMedalGeometry.frame.applying(
            CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: 100 - 100 * s, ty: 100 - 100 * s)
        )
    }

    private func ink(_ hex: String) -> Color {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return Color(
            red: Double(value >> 16) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255
        )
    }

    private func pigment(_ hex: String) -> Color {
        if tier != nil { return ink(hex) }
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        let luma = Double((rgb >> 16) + 2 * ((rgb >> 8) & 255) + (rgb & 255)) / 1020
        let gray = 0.09 + luma * 0.66
        return Color(red: gray, green: gray + 0.055, blue: gray + 0.12)
    }

    private func linear(_ colors: [Color], from a: CGPoint, to b: CGPoint) -> Paint {
        .linearGradient(Gradient(colors: colors), startPoint: a, endPoint: b)
    }

    private func glow(_ color: Color, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) -> Paint {
        .radialGradient(
            Gradient(colors: [color, color.opacity(0)]),
            center: CGPoint(x: x, y: y),
            startRadius: 0,
            endRadius: radius
        )
    }

    private var sky: [String] {
        switch tier {
        case nil: ["#ACBED3", "#576B85", "#27364F", "#7590AD"]
        case .firstNote: ["#FFDCAB", "#BC734B", "#602F39", "#ED8E62"]
        case .resonance: ["#E0F9FF", "#81A7D4", "#304873", "#8ACFF0"]
        case .goldenVinyl: ["#FFF6AE", "#FBBF4D", "#8D461F", "#F6A33A"]
        case .masterStudio: ["#A2FFFA", "#645392", "#201D53", "#BE82FF"]
        }
    }

    func draw(in context: inout GraphicsContext) {
        let rank = SupporterMedalGeometry.rank(for: tier)
        let palette = SupporterMedalGeometry.metals[rank]
        let frame = SupporterMedalGeometry.frame
        let dx = light * 23
        let metal = linear(palette.map(ink), from: .init(x: 35 + dx, y: 13), to: .init(x: 165 + dx, y: 183))
        let white = Color.white
        let edge = ink("#172340")
        let edgeLight = linear(
            [white, white.opacity(0.1), white.opacity(0.74), edge.opacity(0.44),
             white.opacity(0.98), white.opacity(0.08), white],
            from: .init(x: 39 + dx, y: 12),
            to: .init(x: 166 + dx, y: 191)
        )

        let bevel = StrokeStyle(lineWidth: 9.6, lineJoin: .round)
        context.stroke(rim(0.942).offsetBy(dx: 0, dy: 3.2), with: .color(edge.opacity(0.58)), style: bevel)
        context.stroke(rim(0.942), with: metal, style: bevel)
        context.stroke(rim(0.944), with: edgeLight, style: StrokeStyle(lineWidth: 8, lineJoin: .round))
        context.stroke(frame, with: .color(edge.opacity(0.24)), lineWidth: 1.2)
        context.stroke(rim(0.988), with: edgeLight, lineWidth: 2)
        context.stroke(rim(0.938), with: .color(edge.opacity(0.24)), lineWidth: 1)
        context.stroke(rim(0.917), with: .color(white.opacity(0.88)), lineWidth: 1.5)

        var lens = context
        lens.clip(to: rim(0.912))
        let tones = sky.map(ink)
        lens.fill(
            frame,
            with: linear(
                tones.map { $0.opacity(opaque ? 1 : 0.84) },
                from: .init(x: 62 + dx, y: 15),
                to: .init(x: 130 + dx, y: 183)
            )
        )
        if tier == .masterStudio {
            lens.fill(frame, with: glow(ink("#28F1E5").opacity(0.86), 42 + dx, 132, 93))
            lens.fill(frame, with: glow(ink("#F560AB").opacity(0.85), 157 + dx, 118, 88))
        }
        lens.fill(frame, with: glow(white.opacity(0.46), 55 + dx, 41, 93))
        lens.fill(frame, with: glow(tones[0].opacity(0.86), 127 - dx, 186, 76))

        if let dial {
            lens.fill(frame, with: .color(ink("#041536").opacity(0.64)))
            drawDial(dial, in: &lens)
        } else {
            drawEmblem(in: &lens, metal: metal, rank: rank)
        }

        lens.stroke(rim(0.889), with: .color(edge.opacity(0.21)), lineWidth: 8)
        lens.stroke(rim(0.851), with: edgeLight, lineWidth: 1.7)
        lens.stroke(rim(0.887), with: metal, lineWidth: 2.5)
        if !opaque {
            drawReflections(in: &lens, shift: dx)
        }
    }

    private func drawEmblem(in context: inout GraphicsContext, metal: Paint, rank: Int) {
        var sym = context
        sym.translateBy(x: 5 + light * 1.8, y: 2)
        sym.scaleBy(x: 0.95, y: 0.95)

        let vinylRect = CGRect(x: 49, y: 44, width: 102, height: 102)
        let vinyl = Path(ellipseIn: vinylRect)
        let shadow = ink("#081330").opacity(0.24)
        sym.fill(vinyl.offsetBy(dx: 0, dy: 3.6), with: .color(shadow))
        sym.fill(vinyl, with: .color(pigment("#1A223A")))
        sym.stroke(vinyl, with: metal, lineWidth: 2.6)

        for radius in [43.0, 35.0, 27.0] {
            let groove = Path(ellipseIn: CGRect(x: 100 - radius, y: 95 - radius, width: radius * 2, height: radius * 2))
            sym.stroke(groove, with: .color(pigment("#7088B8").opacity(0.42)), lineWidth: 1.2)
        }

        let label = Path(ellipseIn: CGRect(x: 78, y: 73, width: 44, height: 44))
        sym.fill(label, with: .color(pigment("#F5648B")))
        sym.stroke(label, with: metal, lineWidth: 2)

        var note = Path()
        note.move(to: CGPoint(x: 96, y: 104))
        note.addLine(to: CGPoint(x: 96, y: 84))
        note.addLine(to: CGPoint(x: 109, y: 81))
        note.addLine(to: CGPoint(x: 109, y: 98))
        sym.stroke(note, with: .color(pigment("#FFF8F2")), style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
        sym.fill(Path(ellipseIn: CGRect(x: 89.5, y: 100, width: 8.5, height: 6.5)), with: .color(pigment("#FFF8F2")))
        sym.fill(Path(ellipseIn: CGRect(x: 102.5, y: 95, width: 8.5, height: 6.5)), with: .color(pigment("#FFF8F2")))

        var arm = Path()
        arm.move(to: CGPoint(x: 147, y: 54))
        arm.addLine(to: CGPoint(x: 140, y: 94))
        arm.addLine(to: CGPoint(x: 125, y: 112))
        sym.stroke(arm.offsetBy(dx: 0, dy: 3), with: .color(shadow), style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round))
        sym.stroke(arm, with: metal, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
        sym.fill(Path(ellipseIn: CGRect(x: 140, y: 47, width: 14, height: 14)), with: metal)
        sym.stroke(Path(ellipseIn: CGRect(x: 140, y: 47, width: 14, height: 14)), with: .color(pigment("#132037").opacity(0.45)), lineWidth: 1.5)

        for (cx, cy, r) in [(54.0, 52.0, 5.2), (149.0, 128.0, 4.2), (62.0, 134.0, 3.4)] {
            var star = Path()
            star.move(to: CGPoint(x: cx, y: cy - r))
            star.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + r * 0.22, y: cy - r * 0.22))
            star.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx + r * 0.22, y: cy + r * 0.22))
            star.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - r * 0.22, y: cy + r * 0.22))
            star.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx - r * 0.22, y: cy - r * 0.22))
            star.closeSubpath()
            sym.fill(star, with: .color(pigment("#FFF7C7").opacity(0.92)))
        }

        for i in 0..<rank {
            let x = CGFloat(100 + (2 * i - rank + 1) * 7)
            let y = 160 - abs(x - 100) * 0.29
            var diamond = Path()
            diamond.move(to: CGPoint(x: x, y: y - 5.2))
            diamond.addLine(to: CGPoint(x: x + 4.5, y: y))
            diamond.addLine(to: CGPoint(x: x, y: y + 5.2))
            diamond.addLine(to: CGPoint(x: x - 4.5, y: y))
            diamond.closeSubpath()
            context.stroke(diamond, with: .color(ink("#132037").opacity(0.65)), lineWidth: 2.7)
            context.fill(diamond, with: metal)
            context.stroke(diamond, with: .color(.white.opacity(0.9)), lineWidth: 1.1)
        }
    }

    private func drawReflections(in context: inout GraphicsContext, shift dx: CGFloat) {
        let white = Color.white
        let mask = rim(0.84)
        context.clip(to: mask)
        if dial != nil {
            context.clip(to: Path(ellipseIn: CGRect(x: 47, y: 47, width: 106, height: 106)), options: .inverse)
        }
        var glint = context
        glint.translateBy(x: dx, y: -dx * 0.3)
        glint.opacity = dial == nil ? 1 : 0.49

        var wave = Path()
        wave.move(to: .init(x: -30, y: 103))
        wave.addCurve(to: .init(x: 239, y: 31), control1: .init(x: 79, y: 117), control2: .init(x: 139, y: 34))
        wave.addLine(to: .init(x: 240, y: -16))
        wave.addLine(to: .init(x: -30, y: -16))
        wave.closeSubpath()
        glint.fill(
            wave,
            with: linear(
                [white.opacity(0.57), white.opacity(0.1), white.opacity(0.32)],
                from: .init(x: 78, y: 15),
                to: .init(x: 103, y: 98)
            )
        )
        glint.fill(wave, with: glow(white.opacity(0.47), 59, 40, 55))

        var highlight = Path()
        highlight.move(to: .init(x: 29, y: 87))
        highlight.addCurve(to: .init(x: 117, y: 31), control1: .init(x: 33, y: 40), control2: .init(x: 85, y: 19))
        highlight.addCurve(to: .init(x: 29, y: 87), control1: .init(x: 69, y: 29), control2: .init(x: 48, y: 50))
        glint.fill(highlight, with: .color(white.opacity(0.88)))
        let band = linear(
            [white.opacity(0.02), white.opacity(0.77), white.opacity(0)],
            from: .init(x: 20, y: 40),
            to: .init(x: 100, y: 35)
        )
        glint.fill(highlight.offsetBy(dx: 5, dy: 9), with: band)
        context.fill(mask, with: glow(white.opacity(0.77), 159 - dx, 160, 45))
        context.stroke(rim(0.805), with: glow(white.opacity(0.93), 137 - dx, 166, 65), lineWidth: 3.5)
    }

    private func drawDial(_ dial: SupporterMedalDial, in context: inout GraphicsContext) {
        let center = CGPoint(x: 100, y: 100)
        let ring = CGRect(x: 44, y: 44, width: 112, height: 112)
        context.fill(Path(ellipseIn: ring), with: .color(ink("#07152D").opacity(0.52)))
        context.stroke(Path(ellipseIn: ring), with: .color(.white.opacity(0.17)), lineWidth: 5)
        guard dial.units > 0 else { return }
        let end = Angle.degrees(dial.fraction * 360 - 90)
        var arc = Path()
        arc.addArc(center: center, radius: 56, startAngle: .degrees(-90), endAngle: end, clockwise: false)
        let fill = linear(
            [ink("#D3FFF4"), ink("#77F7F0"), ink("#ACA9FF")],
            from: .init(x: 100, y: 44),
            to: .init(x: 100, y: 156)
        )
        context.stroke(arc, with: fill, style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
        let point = CGPoint(x: 100 + cos(end.radians) * 56, y: 100 + sin(end.radians) * 56)
        context.fill(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)), with: .color(.white))
    }
}
