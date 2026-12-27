import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 播放页封面模式里跟着播放走的那一行歌词: 手机横屏普通模式右栏的「当前歌词行」;
/// 竖屏进度条上面那一行(设置里打开;默认只放一行,设置里可以放几行)。
///
/// 放什么由 `NowPlayingLyricPreviewPolicy` 按播放时间定: 第一句开唱前不提前露出它,
/// 前奏够长时轮换几句提示; 唱的时候只有当前这一句; 间奏里是间奏标签; 下一句开唱前
/// 换成跳两下的三个点。几种状态占同一个定高的格子, 换来换去下面的进度条不挪。
/// 多行时正在唱的那句(或这几种提示)停在固定一格, 上下是唱过的和接下来的, 换句时整列上移。
///
/// 打开 `highlightsWords`(封面下的歌词)时, 正在唱的那句带可用的逐字时间就按字内进度逐渐扫亮、
/// 还没唱到的暗(`NowPlayingLyricPreviewWordTiming`); 没有可用的逐字时间、唱过的和接下来的
/// 几句、前奏提示与间奏都和原来一样。
///
/// 当前行得跟着播放位置走, 但 `NowPlayingView.body` 是七千行规模的大 body,
/// 不能让它跟着时间每几百毫秒重算一遍。所以照 `LyricsScrollView` 的办法把
/// 时间读取整个关在这棵小子树里: 外面只传进不随播放进度变化的入参, 显示状态
/// 是本 view 自己的 `@State`。逐帧变化的只有正在唱的那一句的高亮层。
struct NowPlayingLyricPreview: View {
    let lyrics: [LyricLine]
    let player: AudioPlayerService
    let songID: String?
    let lyricsRevision: UInt
    let isSceneActive: Bool
    /// 播放页跟手下移、正在收起时扫光停在原处(见 `NowPlayingLyricPreviewFill`)。
    var surfaceMotion: NowPlayingSurfaceMotion?
    /// 歌词的颜色;正在唱的那一句按「当前歌词颜色」的设置换。
    let tint: Color
    /// 前奏提示、间奏标签与心跳点的颜色。
    let statusTint: Color
    /// 没给时是 `.callout` 那么大、设置里选的歌词字体(横屏那一行)。
    var font: Font?
    /// 正在唱的那句用的字体(竖屏加粗);没给时和 `font` 一样。
    var emphasizedFont: Font?
    var lyricFontSize: CGFloat?
    let lineHeight: CGFloat
    /// 几行;大于 1 时唱过的、接下来的几句按这两个浓淡调淡(和歌词页一样)。
    var rowCount = 1
    var pastOpacity = 0.32
    var upcomingOpacity = 0.46
    /// 正在唱的那句带逐字时间时按字内进度扫亮;关着时整句亮。
    var highlightsWords = false
    /// 逐字亮时还没唱到的字的浓淡,和歌词页逐字歌词里还没唱到的字一样。
    var unsungOpacity = 0.42
    let onTap: () -> Void

    @AppStorage(PlayerAppearancePreferences.showsLyricsInterludeKey)
    private var showsLyricsInterlude = PlayerAppearancePreferences.showsLyricsInterludeByDefault
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lyricsTypeface) private var lyricsTypeface
    @ScaledMetric(relativeTo: .callout) private var calloutSize: CGFloat = 16
    @State private var display: NowPlayingLyricPreviewPolicy.Display = .empty
    @State private var nextChange: TimeInterval?
    /// 多行时每一格放什么;一行时不用。
    @State private var rows: [NowPlayingLyricPreviewPolicy.Row] = []

    /// 最长隔这么久看一次播放位置(拖动进度条、倍速之后靠它跟上)。离下一个变化点
    /// 更近时睡到那一刻, 换行、出现心跳点都准时。
    private static let maximumPollInterval: TimeInterval = 0.25
    private static let lookahead: TimeInterval = 0.25

    private struct FollowIdentity: Hashable {
        let songID: String?
        let lyricsRevision: UInt
        let isPlaying: Bool
        let isSceneActive: Bool
        let showsLyricsInterlude: Bool
        let rowCount: Int
    }

    private var hasSynchronizedLyrics: Bool {
        lyrics.contains { $0.isSynchronized }
    }

    /// 系统字体时照旧是 `.callout`(跟着系统字体大小),选了别的字体时按同样大小换上它。
    private var resolvedFont: Font {
        if let font { return font }
        return lyricsTypeface.drawsSystemFont
            ? .callout.weight(lyricsTypeface.weightSelection.resolve(.regular))
            : lyricsTypeface.font(size: calloutSize)
    }

    /// `cjkLanguage` 只在逐字切开的片段上给: 按整句判断中日韩字体, 片段单独看时不会换成另一种字体。
    private func lyricText(_ text: String, cjkLanguage: LyricsFontLanguage? = nil) -> Text {
        guard !lyricsTypeface.languageFonts.isEmpty else {
            return Text(verbatim: text).font(emphasizedFont ?? resolvedFont)
        }
        return lyricsTypeface.text(text, size: lyricFontSize ?? calloutSize,
                                   weight: emphasizedFont == nil ? .regular : .semibold,
                                   cjkLanguage: cjkLanguage)
    }

    /// 一句歌词的字。`timing` 为 nil 时就是整句 `lyricText`, 和原来一样。
    private func lineText(_ line: LyricLine, timing: NowPlayingLyricPreviewWordTiming?) -> some View {
        NowPlayingLyricPreviewLine(
            text: line.text,
            timing: timing,
            player: player,
            isSceneActive: isSceneActive,
            surfaceMotion: surfaceMotion,
            unsungColor: tint.opacity(unsungOpacity),
            makeText: { text, cjkLanguage in lyricText(text, cjkLanguage: cjkLanguage) }
        )
    }

    private var followIdentity: FollowIdentity {
        FollowIdentity(
            songID: songID,
            lyricsRevision: lyricsRevision,
            isPlaying: player.isPlaying,
            isSceneActive: isSceneActive,
            showsLyricsInterlude: showsLyricsInterlude,
            rowCount: rowCount
        )
    }

    private var activityPolicy: NowPlayingVisualActivityPolicy {
        NowPlayingVisualActivityPolicy(
            isSceneActive: isSceneActive,
            isPlaying: player.isPlaying,
            usesRealtimeSpectrum: false,
            reduceMotion: reduceMotion
        )
    }

    /// 换状态时整格淡入淡出;同一状态里内容变了(换了一句、换了一条提示)也算换。
    private var displayIdentity: String {
        switch display {
        case .empty: "empty"
        case .line(let index): "line-\(lyrics.indices.contains(index) ? lyrics[index].id : "\(index)")"
        case .intro(let message): "intro-\(message)"
        case .instrumental: "instrumental"
        case .anticipation(let window): "anticipation-\(window.nextLineStart)"
        }
    }

    private func snapImmediate() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            update(animated: false)
        }
    }

    var body: some View {
        Group {
            if rowCount > 1 {
                multiRowContent
            } else {
                ZStack(alignment: .leading) {
                    content
                        .id(displayIdentity)
                        .transition(.opacity)
                }
            }
        }
        // 没有歌词时也占同样高度, 布局不会在有无歌词、几种状态之间上下跳。
        .frame(height: lineHeight * CGFloat(max(1, rowCount)), alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task(id: followIdentity) {
            if activityPolicy.shouldPollLyrics {
                snapImmediate()
                guard hasSynchronizedLyrics else { return }
                while !Task.isCancelled {
                    let now = player.interpolatedTime()
                    let untilChange = nextChange.map { $0 - now } ?? Self.maximumPollInterval
                    let wait = min(max(untilChange, 0.02), Self.maximumPollInterval)
                    do {
                        try await Task.sleep(for: .seconds(wait))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    update(animated: true)
                }
            } else {
                snapImmediate()
                guard NowPlayingLyricsBackgroundSyncPolicy.shouldTrackLinesInBackground(
                    isLyricsSceneActive: isSceneActive,
                    isFollowingPlayback: true,
                    isPlaying: player.isPlaying,
                    hasSynchronizedLyrics: hasSynchronizedLyrics
                ) else { return }
                while !Task.isCancelled {
                    let now = player.interpolatedTime()
                    guard let targetChange = nextChange, targetChange.isFinite else { return }
                    let wait = max(0.25, targetChange - now + 0.02)
                    do {
                        try await Task.sleep(for: .seconds(wait))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, player.isPlaying else { return }
                    snapImmediate()
                }
            }
        }
        .onChange(of: isSceneActive) { wasActive, active in
            if active, !wasActive { snapImmediate() }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            snapImmediate()
        }
        #endif
        .background {
            // 暂停时没有轮询, 拖动进度条后的新位置靠这个零尺寸观察者补上。
            LyricsPausedTimeObserver(
                player: player,
                isEnabled: hasSynchronizedLyrics && isSceneActive
            ) {
                snapImmediate()
            }
        }
        .onChange(of: songID) { _, _ in
            apply(.init(display: .empty, nextChange: nil), nextRows: [], animated: false)
        }
    }

    private struct RowItem: Identifiable {
        let id: String
        let row: NowPlayingLyricPreviewPolicy.Row
    }

    /// 句子按下标认, 换句时同一句从下一格挪到这一格; 提示那一格只有一个; 空格按位置认。
    private var rowItems: [RowItem] {
        rows.enumerated().map { position, row in
            switch row {
            case .line(let index, _): RowItem(id: "line-\(index)", row: row)
            case .status: RowItem(id: "status", row: row)
            case .blank: RowItem(id: "blank-\(position)", row: row)
            }
        }
    }

    /// 多行: 正在唱的满色, 唱过的、接下来的调淡, 字重都一样(换句时只变浓淡, 字不跳);
    /// 提示那一格照一行时的写法。
    private var multiRowContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rowItems) { item in
                Group {
                    switch item.row {
                    case .line(let index, let role):
                        if lyrics.indices.contains(index) {
                            lineText(lyrics[index], timing: NowPlayingLyricPreviewWordTiming.forRow(
                                item.row,
                                in: lyrics,
                                isEnabled: highlightsWords
                            ))
                            .currentLyricColor(tint, isActive: role == .current)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .opacity(opacity(for: role))
                        }
                    case .status:
                        ZStack(alignment: .leading) {
                            content
                                .id(displayIdentity)
                                .transition(.opacity)
                        }
                    case .blank:
                        Color.clear
                    }
                }
                .frame(height: lineHeight, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func opacity(for role: NowPlayingLyricPreviewPolicy.LineRole) -> Double {
        switch role {
        case .past: pastOpacity
        case .current: 1
        case .upcoming: upcomingOpacity
        }
    }

    @ViewBuilder
    private var content: some View {
        switch display {
        case .empty:
            Color.clear
        case .line(let index):
            if lyrics.indices.contains(index) {
                lineText(lyrics[index], timing: NowPlayingLyricPreviewWordTiming.forDisplay(
                    display,
                    in: lyrics,
                    isEnabled: highlightsWords
                ))
                .currentLyricColor(tint)
                .lineLimit(1)
                .truncationMode(.tail)
            }
        case .intro(let message):
            Text(Self.introMessageKey(message))
                .font(resolvedFont)
                .foregroundStyle(statusTint)
                .lineLimit(1)
                .truncationMode(.tail)
        case .instrumental:
            NowPlayingInstrumentalLabel(
                font: resolvedFont,
                tint: statusTint,
                isAnimating: player.isPlaying && isSceneActive && !reduceMotion
            )
        case .anticipation(let window):
            LyricInterludeDots(
                isActive: true,
                isPlaying: player.isPlaying && isSceneActive,
                phase: {
                    LyricPlaybackPositionPolicy.phase(
                        of: window,
                        at: player.interpolatedTime(),
                        lookahead: Self.lookahead
                    )
                },
                tint: statusTint,
                restingOpacity: 0.5,
                dotSize: 6,
                spacing: 5
            )
            .padding(.leading, 2)
        }
    }

    private static func introMessageKey(_ message: NowPlayingLyricPreviewPolicy.IntroMessage) -> LocalizedStringKey {
        switch message {
        case .starting: "lyrics_preview_intro_starting"
        case .settingTheMood: "lyrics_preview_intro_mood"
        case .musicTakesOver: "lyrics_preview_intro_take_over"
        case .almostThere: "lyrics_preview_intro_almost"
        case .vocalsIncoming: "lyrics_preview_intro_vocals"
        }
    }

    private func update(animated: Bool = false) {
        guard hasSynchronizedLyrics else {
            apply(.init(display: .empty, nextChange: nil), nextRows: [], animated: false)
            return
        }
        let now = player.interpolatedTime()
        let resolution = NowPlayingLyricPreviewPolicy.resolve(
            in: lyrics,
            at: now,
            lookahead: Self.lookahead,
            showsInterludes: showsLyricsInterlude
        )
        // 一行时不排格子;多行时每次都按同一刻重排(几十句的筛选,一秒最多四次)。
        let nextRows = rowCount > 1
            ? NowPlayingLyricPreviewPolicy.rows(
                for: resolution.display,
                in: lyrics,
                at: now,
                lookahead: Self.lookahead,
                rowCount: rowCount
            )
            : []
        apply(resolution, nextRows: nextRows, animated: animated && isSceneActive)
    }

    private func apply(
        _ resolution: NowPlayingLyricPreviewPolicy.Resolution,
        nextRows: [NowPlayingLyricPreviewPolicy.Row],
        animated: Bool
    ) {
        if nextChange != resolution.nextChange { nextChange = resolution.nextChange }
        guard display != resolution.display || rows != nextRows else { return }
        let mutate = {
            if display != resolution.display { display = resolution.display }
            if rows != nextRows { rows = nextRows }
        }
        if animated {
            withAnimation(reduceMotion ? .smooth(duration: 0.35, extraBounce: 0) : .smooth(duration: 0.4, extraBounce: 0), mutate)
        } else {
            mutate()
        }
    }
}

// MARK: - 逐字

private struct NowPlayingLyricPreviewLine: View {
    let text: String
    let timing: NowPlayingLyricPreviewWordTiming?
    let player: AudioPlayerService
    let isSceneActive: Bool
    let surfaceMotion: NowPlayingSurfaceMotion?
    let unsungColor: Color
    let makeText: (String, LyricsFontLanguage?) -> Text

    var body: some View {
        if let timing {
            // 两层共用同一份带时间标记的排版，扫光时不切字符串，也不改变截断位置。
            let marked = LyricPreviewWord.markedText(for: timing, makeText: makeText)
            marked.foregroundStyle(unsungColor)
                .overlay(alignment: .leading) {
                    NowPlayingLyricPreviewFill(
                        text: marked, timing: timing, player: player, isSceneActive: isSceneActive,
                        surfaceMotion: surfaceMotion
                    )
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                }
        } else {
            makeText(text, nil)
        }
    }
}

/// 字与字之间停掉绘制时钟，只在需要切换时钟或跟随拖动时更新静态画面。
/// 播放页跟手下移、正在收起时也停：逐帧重画一整句带遮罩的字，会和整页的位移抢同一帧。
/// 大封面和背景在这段时间同样停着。拖回去以后接着当前位置扫。
private struct NowPlayingLyricPreviewFill: View {
    let text: Text
    let timing: NowPlayingLyricPreviewWordTiming
    let player: AudioPlayerService
    let isSceneActive: Bool
    let surfaceMotion: NowPlayingSurfaceMotion?

    #if DEBUG
    @Environment(\.lyricRowBuildProbe) private var buildProbe
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var snapshot: TimeInterval?

    private struct FollowIdentity: Equatable {
        let timing: NowPlayingLyricPreviewWordTiming
        let playing: Bool
        let isSceneActive: Bool
    }

    var body: some View {
        let playing = isSceneActive && player.isPlaying && !player.isLoading && surfaceMotion?.isHeld != true
        let plan = KaraokeTimelineUpdatePolicy.plan(
            isLineActive: true, isPlaybackActive: playing,
            hasFixedPlaybackTime: snapshot != nil, reduceMotion: reduceMotion
        )
        Group {
            if plan.runsTimeline {
                TimelineView(.animation(minimumInterval: plan.minimumInterval ?? 1.0 / 60)) { context in
                    #if DEBUG
                    let _ = { buildProbe?.sweptFrames += 1 }()
                    #endif
                    text.textRenderer(LyricPreviewSweepRenderer(timing: timing, time: player.interpolatedTime(at: context.date)))
                }
            } else {
                text.textRenderer(LyricPreviewSweepRenderer(timing: timing, time: snapshot ?? player.interpolatedTime()))
            }
        }
        .task(id: FollowIdentity(timing: timing, playing: playing, isSceneActive: isSceneActive)) {
            guard playing else {
                snapshot = player.interpolatedTime()
                return
            }
            var lastIdleCount: Int?
            while !Task.isCancelled {
                let now = player.interpolatedTime()
                if timing.isSweeping(at: now) {
                    if snapshot != nil { snapshot = nil }
                    lastIdleCount = nil
                } else {
                    let count = timing.startedCount(at: now)
                    if count != lastIdleCount { snapshot = now }
                    lastIdleCount = count
                }
                do {
                    try await Task.sleep(for: .seconds(timing.wait(at: now, maximum: 0.25)))
                } catch {
                    return
                }
            }
        }
        .background {
            if isSceneActive && !player.isPlaying {
                LyricsPausedTimeObserver(player: player, isEnabled: true) {
                    snapshot = player.interpolatedTime()
                }
            }
        }
    }
}

struct LyricPreviewWord: TextAttribute {
    let index: Int

    static func markedText(
        for timing: NowPlayingLyricPreviewWordTiming,
        makeText: (String, LyricsFontLanguage?) -> Text
    ) -> Text {
        timing.words.indices.reduce(Text(verbatim: "")) { line, index in
            let part = makeText(timing.words[index].text, timing.cjkLanguage)
                .customAttribute(Self(index: index))
            return Text("\(line)\(part)")
        }
    }
}

struct LyricPreviewSweepRenderer: TextRenderer {
    let timing: NowPlayingLyricPreviewWordTiming
    let time: TimeInterval

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                guard let index = run[LyricPreviewWord.self]?.index,
                      timing.words.indices.contains(index) else { continue }
                let progress = timing.words[index].progress(at: time)
                guard progress > 0 else { continue }
                guard progress < 1 else {
                    context.draw(run)
                    continue
                }
                let bounds = run.typographicBounds.rect
                let feather = min(bounds.height * 0.25, max(bounds.width * 0.5, 1))
                let edge = CGFloat(progress) * (bounds.width + feather)
                let rtl = run.layoutDirection == .rightToLeft
                let clear = rtl ? bounds.maxX - edge : bounds.minX + edge
                let opaque = rtl ? clear + feather : clear - feather
                var lit = context
                lit.clipToLayer { mask in
                    mask.fill(
                        Path(bounds.insetBy(dx: -feather, dy: -bounds.height)),
                        with: .linearGradient(
                            Gradient(colors: [.white, .clear]),
                            startPoint: CGPoint(x: opaque, y: bounds.midY),
                            endPoint: CGPoint(x: clear, y: bounds.midY)
                        )
                    )
                }
                lit.draw(run)
            }
        }
    }
}

extension NowPlayingLyricPreviewWordTiming {
    /// 一行预览里那句要不要逐字亮: 只有正在唱的那句; 前奏提示、间奏、心跳点和空着时没有句子。
    static func forDisplay(
        _ display: NowPlayingLyricPreviewPolicy.Display,
        in lyrics: [LyricLine],
        isEnabled: Bool
    ) -> Self? {
        guard isEnabled, case .line(let index) = display, lyrics.indices.contains(index) else { return nil }
        return Self(line: lyrics[index])
    }

    /// 多行预览里这一格要不要逐字亮: 只有正在唱的(同一时间戳的几行都算), 唱过的和接下来的照旧整句。
    static func forRow(
        _ row: NowPlayingLyricPreviewPolicy.Row,
        in lyrics: [LyricLine],
        isEnabled: Bool
    ) -> Self? {
        guard isEnabled, case .line(let index, .current) = row, lyrics.indices.contains(index) else { return nil }
        return Self(line: lyrics[index])
    }
}

/// 间奏里那一行的标签:两侧各一个音符,轻轻地明暗起伏;暂停、减弱动效时静止。
private struct NowPlayingInstrumentalLabel: View {
    let font: Font
    let tint: Color
    let isAnimating: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !isAnimating)) { context in
            let wave = isAnimating
                ? 0.5 + 0.5 * sin(context.date.timeIntervalSinceReferenceDate * 2 * .pi / 2.6)
                : 1
            HStack(spacing: 6) {
                Image(systemName: "music.note")
                    .imageScale(.small)
                Text("lyrics_preview_instrumental")
                Image(systemName: "music.note")
                    .imageScale(.small)
            }
            .font(font)
            .foregroundStyle(tint)
            .lineLimit(1)
            .opacity(0.62 + 0.38 * wave)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("lyrics_preview_instrumental"))
    }
}
