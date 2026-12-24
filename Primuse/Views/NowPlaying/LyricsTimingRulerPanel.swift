#if os(iOS)
import SwiftUI
import PrimuseKit

/// 播放页的「歌词时间」:一把 0.1 秒一格的刻度尺,拖着走歌词就跟着挪,每过一格轻轻一震;两头的键
/// 一次挪一格。刻度尺下面两样帮着对:「跟拍校准」唱到摆出来的那一句时按一下,「自动对齐」拿本机
/// 已有的这首歌的人声来算。按这一首记住(`SpokenWordTranscriptOffsetStore` 的音乐那一层),以后再放
/// 这首、锁屏和桌面歌词也都按挪过的走。
///
/// 存着的那个偏移是唯一的准数:读数和刻度尺都从它画出来,刻度尺自己不记停在哪儿。早先刻度尺是一个
/// 横向滚动视图、另记一份滚动位置,滚动位置没落到位时读数写着 0、刻度却停在最左头,还会把存着的
/// 偏移改回 0。现在只有用户动手(拖、按)才写;排版、出现、消失都不写。
struct LyricsTimingRulerPanel: View {
    let itemKey: String
    let song: Song
    /// 这一首没按偏移挪过的歌词(原文档)。跟拍校准、自动对齐拿它和播放时间、歌声比。
    let rawLines: [LyricLine]
    let appearance: NowPlayingAppearance
    let onClose: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pmHeightClass) private var heightClass

    /// 手指正拖着刻度尺时带到了哪儿;不拖时是 nil,刻度尺就画在存着的那一格上。
    @State private var drag: RulerDrag?
    /// `rawLines` 换到这一段自己的时间轴之后(CUE 分轨、串烧里的一段),和播放时间同一个起点。
    @State private var timeline: [LyricLine]
    @State private var hasTimedLines: Bool
    /// 跟拍校准等着用户按的那一句。
    @State private var tapTarget: LyricsTapSyncPolicy.Target?
    @State private var tapCount = 0
    @State private var autoAlign = LyricsTimingAutoAlignState.idle
    @State private var autoAlignTask: Task<Void, Never>?

    /// 一格(0.1 秒)多宽。原先 9 点,手指稍一动就过好几格;加宽之后拖一格要实实在在挪一段。
    static let tickSpacing: CGFloat = 12
    private static let rulerHeight: CGFloat = 54

    private struct RulerDrag: Equatable {
        /// 这一次拖动的起点:用来认出「上一次被系统接走、没等到结束回调」之后新的一次。
        var origin: CGPoint
        var startTick: Int
        /// 正对中线的是第几格,带小数。
        var position: Double
    }

    init(
        itemKey: String,
        song: Song,
        rawLines: [LyricLine],
        appearance: NowPlayingAppearance,
        onClose: @escaping () -> Void
    ) {
        self.itemKey = itemKey
        self.song = song
        self.rawLines = rawLines
        self.appearance = appearance
        self.onClose = onClose
        // 第一帧就知道下面那两行在不在:面板滑上来的途中不再长高一截。播放时间不在这里读
        // (这里读的会算进播放页自己的依赖),跟拍等的那一句等面板出现之后再选。
        let resolved = SpokenWordTranscriptOffsetStore.shared.unshiftedTimeline(rawLines, for: song)
        _timeline = State(initialValue: resolved)
        _hasTimedLines = State(initialValue: resolved.contains(where: LyricsTapSyncPolicy.isUsable))
    }

    private var store: SpokenWordTranscriptOffsetStore { .shared }

    private var storedDelay: TimeInterval {
        store.itemDelay(forKey: itemKey) ?? 0
    }

    private var storedTick: Int {
        LyricsTimingPolicy.tickIndex(for: storedDelay)
    }

    var body: some View {
        let tick = storedTick
        VStack(spacing: heightClass.value(12, compact: 8)) {
            header
            ruler(tick: tick)
            footer
            if hasTimedLines {
                assists
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .modifier(NowPlayingFloatingPanelChrome(appearance: appearance))
        .sensoryFeedback(.selection, trigger: tick)
        .sensoryFeedback(.impact, trigger: tapCount)
        .onChange(of: tick) { _, newTick in
            dropOutdatedAutoAlignResult(at: newTick)
        }
        .onChange(of: rawLines, initial: true) { _, lines in
            reloadTimeline(lines)
        }
        .task { await watchTapTarget() }
        .onDisappear { autoAlignTask?.cancel() }
    }

    // MARK: - 标题与读数

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("lyrics_timing_title")
                    .font(.headline)
                    .foregroundStyle(appearance.primary)
                // 手机横屏纵向只剩三百多点,省掉这两行说明。
                if !heightClass.isCompact {
                    Text("lyrics_timing_hint")
                        .font(.caption)
                        .foregroundStyle(appearance.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text(verbatim: SpokenWordTranscriptOffsetRow.valueText(storedDelay))
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(storedDelay == 0 ? appearance.secondary : appearance.primary)
                .contentTransition(.numericText(value: storedDelay))
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: storedDelay)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(appearance.primary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(appearance.primary.opacity(0.12)))
                    .contentShape(Circle().inset(by: -6))
            }
            .buttonStyle(.pmPressable)
            .accessibilityLabel(Text("close"))
        }
    }

    // MARK: - 刻度尺

    /// 刻度在中线下面走,中线不动;两边淡出。
    private func ruler(tick: Int) -> some View {
        LyricsTimingRulerStrip(
            position: drag?.position ?? Double(tick),
            appearance: appearance,
            isRightToLeft: layoutDirection == .rightToLeft
        )
        // 存着的偏移从别处变了(或者改它的那一下没带上动画)时,刻度尺也是滑过去而不是跳过去;
        // 手指拖着的时候不加,刻度贴着手走。
        .transaction(value: tick) { transaction in
            if transaction.animation == nil, drag == nil, !reduceMotion {
                transaction.animation = .snappy(duration: 0.3)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.rulerHeight)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.18),
                    .init(color: .black, location: 0.82),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .overlay(alignment: .top) {
            Capsule()
                .fill(appearance.primary)
                .frame(width: 3, height: 30)
                .shadow(color: .black.opacity(0.25), radius: 2)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .pmGesture(rulerDrag, onCancel: cancelRulerDrag)
        .accessibilityElement()
        .accessibilityLabel(Text("lyrics_timing_title"))
        .accessibilityValue(Text(verbatim: SpokenWordTranscriptOffsetRow.valueText(storedDelay)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(by: 1)
            case .decrement: step(by: -1)
            @unknown default: break
            }
        }
    }

    /// 起手时记下停在哪一格,之后「起手那一格 − 手指挪了几格」就是正对中线的位置;每过一格存一次,
    /// 上面的歌词跟着挪。松手时慢慢拖的就停在手下那一格,甩出去的按系统估的落点多走一段。
    private var rulerDrag: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                let startTick = originTick(of: value)
                let position = rulerPosition(from: startTick, translation: value.translation.width)
                drag = RulerDrag(origin: value.startLocation, startTick: startTick, position: position)
                // 过了一格才存:手指每动一下都存的话,同一格里白白通知一遍歌词重排。
                let tick = Int(position.rounded())
                if tick != storedTick { commit(tick: tick) }
            }
            .onEnded { value in
                let thrown = value.predictedEndTranslation.width - value.translation.width
                // 松手那一下手指难免带一点速度:估的落点离手下不到两格时不算甩,停在手下。
                let translation = abs(thrown) < Self.tickSpacing * 2
                    ? value.translation.width
                    : value.predictedEndTranslation.width
                let landing = rulerPosition(from: originTick(of: value), translation: translation)
                let target = Int(landing.rounded())
                let travel = Double(target) - (drag?.position ?? Double(storedTick))
                // 甩得远就多给一点时间,看得清停在哪儿。
                let duration = min(0.7, 0.25 + 0.012 * abs(travel))
                withAnimation(reduceMotion ? nil : .snappy(duration: duration)) {
                    drag = nil
                    commit(tick: target)
                }
            }
    }

    /// 这一次拖动起手时停在哪一格。
    private func originTick(of value: DragGesture.Value) -> Int {
        if let drag, drag.origin == value.startLocation { return drag.startTick }
        return storedTick
    }

    private func rulerPosition(from startTick: Int, translation: CGFloat) -> Double {
        // 刻度往右是推后;从右往左排的语言整把尺子镜像,和下面「提前 / 推后」两头的键一致。
        let direction: Double = layoutDirection == .rightToLeft ? -1 : 1
        let position = Double(startTick) - direction * Double(translation / Self.tickSpacing)
        let range = LyricsTimingPolicy.tickRange
        return min(max(position, Double(range.lowerBound)), Double(range.upperBound))
    }

    /// 拖到一半被系统接走(拉下通知中心、来电):没有结束回调,刻度尺回到存着的那一格。
    private func cancelRulerDrag() {
        guard drag != nil else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { drag = nil }
    }

    // MARK: - 提前 / 推后

    private var footer: some View {
        HStack(spacing: 10) {
            stepButton(-1, symbol: "minus", label: "lyrics_timing_earlier_step")
            Text("lyrics_timing_earlier")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(appearance.secondary)
            Spacer(minLength: 8)
            if storedDelay != 0 {
                Button {
                    move(to: 0)
                } label: {
                    Text("lyrics_timing_reset")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(appearance.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(appearance.primary.opacity(0.12)))
                }
                .buttonStyle(.pmPressable)
                .transition(.opacity)
            }
            Spacer(minLength: 8)
            Text("lyrics_timing_later")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(appearance.secondary)
            stepButton(1, symbol: "plus", label: "lyrics_timing_later_step")
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: storedDelay != 0)
    }

    private func stepButton(_ amount: Int, symbol: String, label: LocalizedStringKey) -> some View {
        Button {
            step(by: amount)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(appearance.primary)
                .frame(width: 38, height: 38)
                .background(Circle().fill(appearance.primary.opacity(0.12)))
                .contentShape(Circle())
        }
        .buttonStyle(.pmPressable)
        .accessibilityLabel(Text(label))
        .buttonRepeatBehavior(.enabled)
    }

    private func step(by amount: Int) {
        move(to: storedTick + amount, duration: 0.2)
    }

    /// 用户动了手:把偏移改到这一格,刻度尺滑过去。
    private func move(to tick: Int, duration: Double = 0.3) {
        withAnimation(reduceMotion ? nil : .snappy(duration: duration)) {
            commit(tick: tick)
        }
    }

    /// 存下新的偏移(超出刻度尺的夹在两头)。播放页的歌词马上跟着挪。
    private func commit(tick: Int) {
        store.setItemDelay(LyricsTimingPolicy.delay(forTick: tick), forKey: itemKey)
    }

    // MARK: - 跟拍校准与自动对齐

    private var assists: some View {
        VStack(spacing: heightClass.value(10, compact: 8)) {
            Divider()
                .overlay(appearance.primary.opacity(0.10))
            LyricsTimingTapSyncRow(
                target: tapTarget,
                isPlaying: player.isPlaying,
                appearance: appearance,
                onTap: tapSync,
                onSkip: skipTapTarget
            )
            // Apple Music 和流媒体拿不到声音文件,不给这一项。
            if !player.isAppleMusicMode, !song.isStreamDescriptor {
                LyricsTimingAutoAlignRow(
                    state: autoAlign,
                    appearance: appearance,
                    onRun: runAutoAlign,
                    onUndo: undoAutoAlign
                )
            }
        }
    }

    private func reloadTimeline(_ lines: [LyricLine]) {
        let resolved = store.unshiftedTimeline(lines, for: song)
        timeline = resolved
        hasTimedLines = resolved.contains(where: LyricsTapSyncPolicy.isUsable)
        refreshTapTarget()
    }

    /// 面板开着的时候隔一会儿看一眼:摆着的那一句过期了、进度拖走了就换一句。
    private func watchTapTarget() async {
        while await AppBackgroundFlag.flag.waitUntilCleared() {
            refreshTapTarget()
            try? await Task.sleep(for: .milliseconds(400))
        }
    }

    private func refreshTapTarget() {
        let next = LyricsTapSyncPolicy.target(
            keeping: tapTarget,
            in: timeline,
            playbackTime: player.interpolatedTime()
        )
        if next != tapTarget { tapTarget = next }
    }

    /// 唱到摆着的那一句的那一下按下来:这一刻的播放时间减去这一句写的时间,就是该挪的。
    private func tapSync() {
        guard player.isPlaying, let target = tapTarget else { return }
        let now = player.interpolatedTime()
        guard let delay = LyricsTapSyncPolicy.delay(tappedAt: now, target: target) else { return }
        tapCount &+= 1
        move(to: LyricsTimingPolicy.tickIndex(for: delay))
        tapTarget = LyricsTapSyncPolicy.nextTarget(in: timeline, playbackTime: now)
    }

    private func skipTapTarget() {
        guard let current = tapTarget,
              let next = LyricsTapSyncPolicy.target(
                  after: current,
                  in: timeline,
                  playbackTime: player.interpolatedTime()
              ) else { return }
        tapTarget = next
    }

    private func runAutoAlign() {
        guard autoAlign != .running else { return }
        autoAlign = .running
        let lines = timeline
        let playing = song
        let manager = sourceManager
        autoAlignTask = Task {
            let outcome = await LyricsOffsetAutoAligner.align(song: playing, lines: lines, sourceManager: manager)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .estimate(let delay, _):
                let tick = LyricsTimingPolicy.tickIndex(for: delay)
                let previous = storedDelay
                if tick == storedTick {
                    autoAlign = .unchanged
                } else {
                    autoAlign = .aligned(delay: LyricsTimingPolicy.delay(forTick: tick), previous: previous)
                    move(to: tick, duration: 0.45)
                }
            case .notCached:
                autoAlign = .notCached
            case .inconclusive:
                autoAlign = .inconclusive
            }
        }
    }

    private func undoAutoAlign() {
        guard case .aligned(_, let previous) = autoAlign else { return }
        autoAlign = .idle
        move(to: LyricsTimingPolicy.tickIndex(for: previous), duration: 0.45)
    }

    /// 自动对齐之后又动过手,「已对齐到…」「撤销」就不作数了。
    private func dropOutdatedAutoAlignResult(at tick: Int) {
        guard case .aligned(let delay, _) = autoAlign,
              LyricsTimingPolicy.tickIndex(for: delay) != tick else { return }
        autoAlign = .idle
    }
}

/// 刻度尺本身:只按「正对中线的是第几格」画,自己不记位置。位置带小数,拖动和滑过去的动画途中
/// 一帧帧插值;只画看得见的那几十格。
private struct LyricsTimingRulerStrip: View, Animatable {
    var position: Double
    let appearance: NowPlayingAppearance
    let isRightToLeft: Bool

    nonisolated var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    var body: some View {
        let centred = position
        let spacing = LyricsTimingRulerPanel.tickSpacing
        let direction: CGFloat = isRightToLeft ? -1 : 1
        let majorInk = appearance.primary.opacity(0.62)
        let minorInk = appearance.primary.opacity(0.32)
        let labelInk = appearance.secondary
        Canvas { context, size in
            let centre = size.width / 2
            let reach = Int((centre / spacing).rounded(.up)) + 1
            let middle = Int(centred.rounded())
            let range = LyricsTimingPolicy.tickRange
            let first = max(range.lowerBound, middle - reach)
            let last = min(range.upperBound, middle + reach)
            guard first <= last else { return }
            for index in first...last {
                let x = centre + direction * CGFloat(Double(index) - centred) * spacing
                let weight = LyricsTimingPolicy.weight(ofTick: index)
                let height: CGFloat = switch weight {
                case .major: 22
                case .medium: 15
                case .minor: 9
                }
                let width: CGFloat = weight == .major ? 2 : 1.5
                context.fill(
                    Path(
                        roundedRect: CGRect(x: x - width / 2, y: 4, width: width, height: height),
                        cornerRadius: width / 2
                    ),
                    with: .color(weight == .minor ? minorInk : majorInk)
                )
                if weight == .major {
                    context.draw(
                        Text(verbatim: LyricsTimingRulerStrip.secondsLabel(index))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(labelInk),
                        at: CGPoint(x: x, y: 32),
                        anchor: .top
                    )
                }
            }
        }
    }

    /// 整秒刻度下面写的数:0、+1、−1。
    nonisolated private static func secondsLabel(_ index: Int) -> String {
        let seconds = index / 10
        return seconds == 0 ? "0" : seconds > 0 ? "+\(seconds)" : "\u{2212}\(-seconds)"
    }
}

/// 「跟拍校准」那一行:左边是等着唱到的那一句,右边一个大键,唱到的那一下按下去。
/// 手指一落下就算数(不等抬起):抬手要再晚一百来毫秒,而偏移细到 0.1 秒。
private struct LyricsTimingTapSyncRow: View {
    let target: LyricsTapSyncPolicy.Target?
    let isPlaying: Bool
    let appearance: NowPlayingAppearance
    let onTap: () -> Void
    let onSkip: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPressed = false

    private var isReady: Bool { isPlaying && target != nil }

    private var captionKey: LocalizedStringKey {
        if target == nil { return "lyrics_timing_tap_sync_no_line" }
        return isPlaying ? "lyrics_timing_tap_sync_hint" : "lyrics_timing_tap_sync_paused"
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(captionKey)
                    .font(.caption)
                    .foregroundStyle(appearance.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let target {
                    Text(verbatim: target.text)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isReady ? appearance.primary : appearance.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: target?.lineID)
            if isReady {
                skipButton
            }
            tapPad
        }
    }

    /// 歌词比歌声晚得多的时候,摆出来的那一句其实已经唱过去了:换后面的一句。
    private var skipButton: some View {
        Button(action: onSkip) {
            Image(systemName: "forward.end.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(appearance.primary)
                .frame(width: 34, height: 34)
                .background(Circle().fill(appearance.primary.opacity(0.12)))
                .contentShape(Circle().inset(by: -5))
        }
        .buttonStyle(.pmPressable)
        .accessibilityLabel(Text("lyrics_timing_tap_sync_skip"))
    }

    private var tapPad: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.tap.fill")
            Text("lyrics_timing_tap_sync_action")
        }
        .font(.subheadline.weight(.bold))
        .foregroundStyle(isReady ? (appearance.isLight ? Color.white : Color.black) : appearance.secondary)
        .padding(.horizontal, 16)
        .frame(minWidth: 96, minHeight: 52)
        .background(Capsule().fill(appearance.primary.opacity(isReady ? 1 : 0.12)))
        .scaleEffect(isPressed && !reduceMotion ? 0.95 : 1)
        .opacity(isPressed ? 0.82 : 1)
        .animation(.snappy(duration: 0.12), value: isPressed)
        .contentShape(Capsule())
        // 按住多久都不触发「长按」那一下,只用它知道手指什么时候落下、什么时候离开。
        .onLongPressGesture(minimumDuration: 60, maximumDistance: 60) {
        } onPressingChanged: { pressing in
            if pressing, isReady {
                isPressed = true
                onTap()
            } else {
                isPressed = false
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("lyrics_timing_tap_sync"))
        .accessibilityHint(Text(captionKey))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if isReady { onTap() }
        }
    }
}

/// 「自动对齐」走到哪一步了。
enum LyricsTimingAutoAlignState: Equatable {
    case idle
    case running
    /// 对齐到了 `delay`;`previous` 是对齐之前的偏移,「撤销」回到它。
    case aligned(delay: TimeInterval, previous: TimeInterval)
    /// 估出来的和现在存着的一样。
    case unchanged
    case notCached
    case inconclusive
}

/// 「自动对齐」那一行:一个键,旁边一句话说现在怎样;对齐了之后多一个「撤销」。
private struct LyricsTimingAutoAlignRow: View {
    let state: LyricsTimingAutoAlignState
    let appearance: NowPlayingAppearance
    let onRun: () -> Void
    let onUndo: () -> Void

    private var statusText: String {
        switch state {
        case .idle:
            String(localized: "lyrics_timing_auto_align_hint")
        case .running:
            String(localized: "lyrics_timing_auto_align_running")
        case .aligned(let delay, _):
            String(
                format: String(localized: "lyrics_timing_auto_align_done_format"),
                SpokenWordTranscriptOffsetRow.valueText(delay)
            )
        case .unchanged:
            String(localized: "lyrics_timing_auto_align_unchanged")
        case .notCached:
            String(localized: "lyrics_timing_auto_align_not_cached")
        case .inconclusive:
            String(localized: "lyrics_timing_auto_align_inconclusive")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onRun) {
                HStack(spacing: 6) {
                    if state == .running {
                        ProgressView()
                            .controlSize(.small)
                            .tint(appearance.primary)
                    } else {
                        Image(systemName: "wand.and.stars")
                    }
                    Text("lyrics_timing_auto_align")
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(appearance.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(Capsule().fill(appearance.primary.opacity(0.12)))
                .contentShape(Capsule())
            }
            .buttonStyle(.pmPressable)
            .disabled(state == .running)

            Text(verbatim: statusText)
                .font(.caption)
                .foregroundStyle(appearance.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if case .aligned = state {
                Button(action: onUndo) {
                    Text("undo")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(appearance.primary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(Capsule().fill(appearance.primary.opacity(0.12)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pmPressable)
            }
        }
    }
}
#endif
