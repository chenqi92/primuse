import PrimuseKit
import SwiftUI

/// 单行文字:放得下时照常显示;放不下时停一会儿再慢慢往左滚,首尾接上循环
/// (Apple Music 播放页的歌名、艺人那样)。开着「减弱动态效果」时不滚,只在末尾截断。
/// 读屏读完整的文字。滚动只在这一行自己的视图里发生,不让外层重画。
struct MarqueeText: View {
    let text: String
    /// nil 时沿用外面设好的字体(电视上由 `tvFont` 按系统文字大小缩放)。
    var font: Font? = .body
    /// 每秒滚多少点。
    var speed: CGFloat = 30
    /// 每轮开始前停多久。
    var pause: Duration = .seconds(2.5)
    /// 首尾之间空多宽。
    var gap: CGFloat = 40
    /// 调用方要它先别滚(所在的画面不在前台、被遮住):与开着「减弱动态效果」一样只在末尾截断。
    var isPaused = false
    /// 放得下时居中;放不下要滚动(或截断)时照旧从头排。
    var isCentered = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isRenderingSceneActive) private var isRenderingSceneActive
    @State private var isRenderingVisible = true
    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var isScrolling = false
    /// 这一份已经接上节拍在滚（`scrollLoop` 开始后）。
    @State private var joined = false

    private var effectivePaused: Bool { isPaused || !isRenderingSceneActive || !isRenderingVisible }
    private var scrolls: Bool { !reduceMotion && !effectivePaused && textWidth > containerWidth + 1 && containerWidth > 0 }
    private var fitsMeasuredWidth: Bool { containerWidth > 0 && textWidth > 0 && textWidth <= containerWidth + 1 }

    private var clockKey: MarqueeClock.Key { MarqueeClock.Key(text: text, font: font) }

    /// 长按菜单托起预览时系统会把这一行另建一份，刚建出来还没量到宽度。同一行字正有一份在滚，
    /// 就先照它此刻的位置画，免得先闪一下省略号、再从开头起滚；已经量出放得下就不跟着滚。
    private var borrowed: (offset: CGFloat, isScrolling: Bool)? {
        guard !joined, !fitsMeasuredWidth, !reduceMotion, !effectivePaused, let beat = MarqueeClock.activeBeat(clockKey) else {
            return nil
        }
        let phase = MarqueePhase.at(elapsed: MarqueeClock.seconds(since: beat.epoch), pause: MarqueeClock.seconds(pause),
                                    duration: Double(beat.distance / max(speed, 1)))
        return (Self.scrollOffset(distance: beat.distance, progress: phase.progress), phase.isScrolling)
    }

    /// SwiftUI 的 `offset(x:)` 本身遵循当前 `layoutDirection`（逻辑前进方向），LTR 与 RTL 下均为负值前移。
    static func scrollOffset(distance: CGFloat, progress: Double) -> CGFloat {
        -distance * CGFloat(progress)
    }

    private struct ScrollKey: Equatable {
        var text: String
        var distance: CGFloat
        var enabled: Bool
    }

    var body: some View {
        // 占位的这一行定高度与可用宽度,真正画出来的在上面一层。
        Text(verbatim: text)
            .marqueeFont(font)
            .lineLimit(1)
            .hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
            .background(alignment: .leading) {
                // 量这一行不换行、不截断时有多宽。
                Text(verbatim: text)
                    .marqueeFont(font)
                    .lineLimit(1)
                    .fixedSize()
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            }
            .overlay(alignment: .leading) {
                let shared = borrowed
                if scrolls || shared != nil {
                    // `Color.clear` 吃进占位行的实际宽高（刚建出来 `containerWidth` 还是 0 时也一样），
                    // 避免 `.fixedSize()` 的双份文字把外框与渐隐遮罩撑出容器。
                    Color.clear
                        .overlay(alignment: .leading) {
                            HStack(spacing: gap) {
                                Text(verbatim: text)
                                Text(verbatim: text)
                            }
                            .marqueeFont(font)
                            .lineLimit(1)
                            .fixedSize()
                            .offset(x: shared?.offset ?? offset)
                        }
                        .clipped()
                        .mask(edgeFade(isScrolling: shared?.isScrolling ?? isScrolling))
                } else {
                    Text(verbatim: text)
                        .marqueeFont(font)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: isCentered ? .center : .leading)
                }
            }
            .onRenderingVisibilityChange { isRenderingVisible = $0 }
            .task(id: ScrollKey(text: text, distance: textWidth + gap, enabled: scrolls)) {
                await scrollLoop()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: text))
    }

    /// 末尾一直淡出;开始滚了开头也淡出,停着时第一个字不被压淡。
    private func edgeFade(isScrolling: Bool) -> some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(isScrolling ? 0 : 1), .black], startPoint: .leading, endPoint: .trailing)
                .frame(maxWidth: 12)
            Color.black
            LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .leading, endPoint: .trailing)
                .frame(maxWidth: 16)
        }
    }

    /// 同一行字的几份（长按菜单的预览）共用一个起点：每一轮都按起点算这时该在哪儿，接着滚，不各滚各的。
    private func scrollLoop() async {
        var reset = Transaction()
        reset.disablesAnimations = true
        guard scrolls else {
            withTransaction(reset) {
                offset = 0
                isScrolling = false
                joined = false
            }
            return
        }
        let distance = textWidth + gap
        let duration = Double(distance / max(speed, 1))
        let pauseSeconds = MarqueeClock.seconds(pause)
        let targetOffset = Self.scrollOffset(distance: distance, progress: 1)
        let key = clockKey
        let epoch = MarqueeClock.join(key, distance: distance)
        defer { MarqueeClock.leave(key) }
        var first = true
        while !Task.isCancelled {
            let phase = MarqueePhase.at(elapsed: MarqueeClock.seconds(since: epoch), pause: pauseSeconds, duration: duration)
            if phase.isScrolling {
                withTransaction(reset) {
                    offset = Self.scrollOffset(distance: distance, progress: phase.progress)
                    isScrolling = true
                    joined = true
                }
                withAnimation(.linear(duration: phase.remaining)) { offset = targetOffset }
                try? await Task.sleep(for: .seconds(phase.remaining))
                guard !Task.isCancelled else { return }
                // 滚完一整段时第二份正好停在开头,无动画地放回去看不出接缝。
                withTransaction(reset) { offset = 0 }
                withAnimation(.easeOut(duration: 0.25)) { isScrolling = false }
            } else {
                if first {
                    withTransaction(reset) {
                        offset = 0
                        isScrolling = false
                        joined = true
                    }
                }
                try? await Task.sleep(for: .seconds(phase.remaining))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) { isScrolling = true }
            }
            first = false
        }
    }
}

/// 同一行字（同样的文字、同样的字体）正在滚的节拍，几份共用一个起点。只放此刻有份在滚的那几行，
/// 没份在滚了就不再当真（下次从头停一会儿再滚），条目不随曲库变大。
@MainActor
enum MarqueeClock {
    struct Key: Hashable {
        var text: String
        var font: Font?
    }

    struct Beat {
        var epoch: ContinuousClock.Instant
        var distance: CGFloat
        var users: Int
    }

    private static var beats: [Key: Beat] = [:]

    /// 此刻有份在滚的那一拍；没有就是 nil。
    static func activeBeat(_ key: Key) -> Beat? {
        beats[key].flatMap { $0.users > 0 ? $0 : nil }
    }

    /// 这一份开始滚：同一行字已有份在滚、距离相同，就沿用它的起点；不然从现在起算。
    static func join(_ key: Key, distance: CGFloat) -> ContinuousClock.Instant {
        if var beat = beats[key], beat.users > 0, abs(beat.distance - distance) < 0.5 {
            beat.users += 1
            beats[key] = beat
            return beat.epoch
        }
        let now = ContinuousClock.now
        beats[key] = Beat(epoch: now, distance: distance, users: 1)
        if beats.count > 32 { beats = beats.filter { $0.value.users > 0 } }
        return now
    }

    static func leave(_ key: Key) {
        guard var beat = beats[key] else { return }
        beat.users = max(0, beat.users - 1)
        beats[key] = beat
    }

    static func seconds(since instant: ContinuousClock.Instant) -> Double {
        seconds(ContinuousClock.now - instant)
    }

    static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
    }
}

private extension View {
    @ViewBuilder
    func marqueeFont(_ font: Font?) -> some View {
        if let font { self.font(font) } else { self }
    }
}
