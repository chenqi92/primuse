#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

struct IslandControlButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        IslandControlLabel(configuration: configuration, prominent: prominent)
    }
}

private struct IslandControlLabel: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var pointerOffset = CGSize.zero

    var body: some View {
        ZStack {
            RadialGradient(
                colors: [.white.opacity(prominent ? 0.1 : 0.14), .clear],
                center: .center,
                startRadius: 0,
                endRadius: side * 0.8
            )
            .frame(width: side * 1.6, height: side * 1.6)
            .scaleEffect(reduceMotion ? 1 : (isHighlighted ? 1 : 0.7))
            .opacity(isHighlighted ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            configuration.label
                .opacity(isEnabled ? (prominent || hovering ? 1 : 0.88) : 0.45)
                .scaleEffect(controlScale)
                .offset(controlOffset)
                .shadow(color: .white.opacity(isHighlighted ? 0.16 : 0), radius: prominent ? 8 : 4)
        }
        .frame(width: side, height: side)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                guard isEnabled else { return }
                hovering = true
                guard !reduceMotion else { return }
                let travel: CGFloat = prominent ? 1.5 : 2
                pointerOffset = CGSize(
                    width: max(-1, min(1, (location.x - side / 2) / (side / 2))) * travel,
                    height: max(-1, min(1, (location.y - side / 2) / (side / 2))) * travel
                )
            case .ended:
                hovering = false
                pointerOffset = .zero
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                hovering = false
                pointerOffset = .zero
            }
        }
        .animation(hoverAnimation, value: hovering)
        .animation(hoverAnimation, value: pointerOffset)
        .animation(pressAnimation, value: configuration.isPressed)
    }

    private var isHighlighted: Bool { isEnabled && (hovering || configuration.isPressed) }
    private var side: CGFloat { prominent ? 32 : 28 }

    private var controlScale: CGFloat {
        guard isEnabled, !reduceMotion else { return 1 }
        if configuration.isPressed { return prominent ? 0.94 : 0.9 }
        return hovering ? (prominent ? 1.035 : 1.1) : 1
    }

    private var controlOffset: CGSize {
        guard isEnabled, hovering, !reduceMotion, !configuration.isPressed else { return .zero }
        return CGSize(width: pointerOffset.width, height: pointerOffset.height - 0.7)
    }

    private var hoverAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.3, dampingFraction: 0.72)
    }

    private var pressAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.24, dampingFraction: 0.68)
    }
}

/// 岛的外形：底边两角圆，顶边两肩向外翻出去贴住屏幕上沿 —— 和刘海本身的
/// 收边方式一样，看上去是刘海长大了，而不是一块贴在屏幕顶上的卡片。
/// 刘海屏收起态歌词宽于顶部两翼时切出阶梯 T 形轮廓，让顶部两翼外的系统菜单栏完整露出。
struct IslandSilhouette: Shape {
    var bottomRadius: CGFloat
    var shoulder: CGFloat
    var topWidth: CGFloat = 0
    var stepHeight: CGFloat = 0

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, CGFloat> {
        get { AnimatablePair(AnimatablePair(bottomRadius, shoulder), topWidth) }
        set {
            bottomRadius = newValue.first.first
            shoulder = newValue.first.second
            topWidth = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let s = max(0, min(shoulder, rect.width / 4, rect.height))
        let bodyWidth = rect.width - s * 2
        guard bodyWidth > 0, rect.height > 0 else { return Path() }

        let bodyLeft = rect.minX + s
        let bodyRight = rect.maxX - s

        let overhang = (stepHeight > 0 && topWidth > 0 && topWidth < bodyWidth - 0.5)
            ? (bodyWidth - topWidth) / 2
            : 0
        guard overhang > 0, stepHeight < rect.height - 2 else {
            return uniformPath(in: rect, s: s, left: bodyLeft, right: bodyRight, bodyWidth: bodyWidth)
        }

        let stepY = rect.minY + min(max(stepHeight, s), rect.height - 2)
        let stripHeight = max(0, rect.maxY - stepY)
        let capHalf = topWidth / 2
        let capLeft = rect.midX - capHalf
        let capRight = rect.midX + capHalf
        let capShoulder = max(0, min(s, capLeft - rect.minX, stepY - rect.minY))
        let innerR = max(0, min(8, overhang * 0.5, stepY - rect.minY - capShoulder))
        let stripTopR = max(0, min(10, overhang * 0.5, stripHeight * 0.45))
        let r = max(0, min(bottomRadius, bodyWidth / 2, max(0, stripHeight - stripTopR)))

        var path = Path()
        path.move(to: CGPoint(x: capLeft - capShoulder, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: capLeft, y: rect.minY + capShoulder),
            control: CGPoint(x: capLeft, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: capLeft, y: stepY - innerR))
        path.addQuadCurve(
            to: CGPoint(x: capLeft - innerR, y: stepY),
            control: CGPoint(x: capLeft, y: stepY)
        )
        path.addLine(to: CGPoint(x: bodyLeft + stripTopR, y: stepY))
        path.addQuadCurve(
            to: CGPoint(x: bodyLeft, y: stepY + stripTopR),
            control: CGPoint(x: bodyLeft, y: stepY)
        )
        path.addLine(to: CGPoint(x: bodyLeft, y: rect.maxY - r))
        path.addArc(
            tangent1End: CGPoint(x: bodyLeft, y: rect.maxY),
            tangent2End: CGPoint(x: bodyLeft + r, y: rect.maxY),
            radius: r
        )
        path.addLine(to: CGPoint(x: bodyRight - r, y: rect.maxY))
        path.addArc(
            tangent1End: CGPoint(x: bodyRight, y: rect.maxY),
            tangent2End: CGPoint(x: bodyRight, y: rect.maxY - r),
            radius: r
        )
        path.addLine(to: CGPoint(x: bodyRight, y: stepY + stripTopR))
        path.addQuadCurve(
            to: CGPoint(x: bodyRight - stripTopR, y: stepY),
            control: CGPoint(x: bodyRight, y: stepY)
        )
        path.addLine(to: CGPoint(x: capRight + innerR, y: stepY))
        path.addQuadCurve(
            to: CGPoint(x: capRight, y: stepY - innerR),
            control: CGPoint(x: capRight, y: stepY)
        )
        path.addLine(to: CGPoint(x: capRight, y: rect.minY + capShoulder))
        path.addQuadCurve(
            to: CGPoint(x: capRight + capShoulder, y: rect.minY),
            control: CGPoint(x: capRight, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }

    private func uniformPath(
        in rect: CGRect,
        s: CGFloat,
        left: CGFloat,
        right: CGFloat,
        bodyWidth: CGFloat
    ) -> Path {
        let r = max(0, min(bottomRadius, bodyWidth / 2, rect.height - s))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: left, y: rect.minY + s),
            control: CGPoint(x: left, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: left, y: rect.maxY - r))
        path.addArc(
            tangent1End: CGPoint(x: left, y: rect.maxY),
            tangent2End: CGPoint(x: left + r, y: rect.maxY),
            radius: r
        )
        path.addLine(to: CGPoint(x: right - r, y: rect.maxY))
        path.addArc(
            tangent1End: CGPoint(x: right, y: rect.maxY),
            tangent2End: CGPoint(x: right, y: rect.maxY - r),
            radius: r
        )
        path.addLine(to: CGPoint(x: right, y: rect.minY + s))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: right, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

/// 右翼那道「声线」：播放时几条正弦叠出一段起伏，暂停时拉成一条直线。
/// 不是频谱 —— 那要在音频输出上常驻一个 tap，岛是常驻的，不值得。
struct IslandVoiceLine: View {
    let isPlaying: Bool
    let colors: [Color]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 每秒 60 帧: 24 帧时起伏是一格一格挪的,120Hz 的屏上尤其看得出。
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isPlaying || reduceMotion)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
            Canvas { canvas, size in
                canvas.stroke(
                    Self.wave(in: size, phase: phase, amplitude: isPlaying ? 1 : 0),
                    with: .linearGradient(
                        Gradient(colors: colors),
                        startPoint: .zero,
                        endPoint: CGPoint(x: size.width, y: 0)
                    ),
                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .opacity(isPlaying ? 1 : 0.5)
        .accessibilityHidden(true)
    }

    private static func wave(in size: CGSize, phase: Double, amplitude: Double) -> Path {
        var path = Path()
        let steps = 28
        let midY = Double(size.height) / 2
        let height = Double(size.height) * 0.42 * amplitude
        for step in 0...steps {
            let x = Double(step) / Double(steps)
            // 两端收成零，看上去是一段从中间鼓起来的声线，而不是被裁断的波形。
            let envelope = sin(Double.pi * x)
            let primary = sin(x * 5.4 * Double.pi + phase * 5.2) * 0.62
            let secondary = sin(x * 9.8 * Double.pi - phase * 3.3) * 0.38
            let y = midY + (primary + secondary) * height * envelope
            let point = CGPoint(x: CGFloat(x) * size.width, y: CGFloat(y))
            if step == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        return path
    }
}

/// 底边的光缝：一条暗轨，亮的那段是已播放的部分，头上带一颗晕开的光点。
/// 自己读播放时间，时间每跳一次只重画这一小块。
struct IslandProgressSeam: View {
    @Environment(AudioPlayerService.self) private var player
    let colors: [Color]
    var thickness: CGFloat = 2
    /// 拖动中由外面给出的位置；nil 时跟播放时间走。
    var overrideFraction: Double? = nil

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let head = width * CGFloat(fraction)
            let glow = thickness * 3.2
            // 亮段和光点都挂在暗轨的 overlay 上：它们不参与尺寸计算，光点再大也
            // 撑不高这条缝。
            Capsule()
                .fill(Color.white.opacity(0.12))
                .frame(width: width, height: thickness)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(thickness, head), height: thickness)
                }
                .overlay(alignment: .leading) {
                    Circle()
                        .fill(colors.last ?? .white)
                        .frame(width: glow, height: glow)
                        .blur(radius: thickness * 0.9)
                        .offset(x: head - glow / 2)
                }
                .frame(maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }

    private var fraction: Double {
        if let overrideFraction { return min(max(overrideFraction, 0), 1) }
        guard player.duration.isFinite, player.duration > 0 else { return 0 }
        return min(max(player.currentTime / player.duration, 0), 1)
    }
}

/// 展开后的进度：两端时间 + 可以按住拖动的光缝。拖动只在松手时 seek 一次。
struct IslandScrubber: View {
    @Environment(AudioPlayerService.self) private var player
    let colors: [Color]
    @State private var dragFraction: Double?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Text(Self.format(displayedTime))
                .frame(minWidth: 32, alignment: .trailing)
            GeometryReader { proxy in
                IslandProgressSeam(
                    colors: colors,
                    thickness: hovering || dragFraction != nil ? 4 : 2.5,
                    overrideFraction: dragFraction
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard proxy.size.width > 0 else { return }
                            dragFraction = min(max(Double(value.location.x / proxy.size.width), 0), 1)
                        }
                        .onEnded { _ in
                            if let dragFraction, player.duration > 0 {
                                player.seek(to: dragFraction * player.duration)
                            }
                            dragFraction = nil
                        }
                )
            }
            .frame(height: 14)
            .onHover { hovering = $0 }
            .pmAnimation(.hover, value: hovering)
            Text(Self.format(player.duration))
                .frame(minWidth: 32, alignment: .leading)
        }
        .font(.system(size: 10, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(0.45))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("desktop_lyrics_island_progress"))
        .accessibilityValue(Text(verbatim: "\(Self.format(player.currentTime)) / \(Self.format(player.duration))"))
        .accessibilityAdjustableAction { direction in
            guard let target = Self.adjustedSeekTime(
                current: displayedTime,
                duration: player.duration,
                isIncrement: direction == .increment
            ) else { return }
            player.seek(to: target)
        }
    }

    static func adjustedSeekTime(
        current: TimeInterval,
        duration: TimeInterval,
        isIncrement: Bool,
        step: TimeInterval = 10
    ) -> TimeInterval? {
        guard duration.isFinite, duration > 0 else { return nil }
        let safeCurrent = current.isFinite ? current : 0
        let delta = isIncrement ? step : -step
        return min(duration, max(0, safeCurrent + delta))
    }

    private var displayedTime: TimeInterval {
        if let dragFraction, player.duration > 0 { return dragFraction * player.duration }
        return player.currentTime
    }

    private static func format(_ time: TimeInterval) -> String {
        guard time.isFinite, time >= 0 else { return "0:00" }
        let total = time.finiteInt()
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// 音量电平：暗轨上一段白光，读数变化时顺滑地伸缩。
struct IslandLevelMeter: View {
    let level: Double
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.16))
                Capsule()
                    .fill(tint)
                    .frame(width: max(proxy.size.height, proxy.size.width * CGFloat(min(max(level, 0), 1))))
                    .opacity(level <= 0.001 ? 0 : 1)
            }
        }
        .animation(.easeOut(duration: 0.12), value: level)
    }
}
#endif
