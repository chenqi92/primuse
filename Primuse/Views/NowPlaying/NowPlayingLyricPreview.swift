import SwiftUI
import PrimuseKit

/// 播放页封面模式里跟着播放走的那一行歌词: 手机横屏普通模式右栏的「当前歌词行」;
/// 竖屏进度条上面那一行(设置里打开;默认只放一行,设置里可以放几行)。
///
/// 放什么由 `NowPlayingLyricPreviewPolicy` 按播放时间定: 第一句开唱前不提前露出它,
/// 前奏够长时轮换几句提示; 唱的时候只有当前这一句; 间奏里是间奏标签; 下一句开唱前
/// 换成跳两下的三个点。几种状态占同一个定高的格子, 换来换去下面的进度条不挪。
/// 多行时正在唱的那句(或这几种提示)停在固定一格, 上下是唱过的和接下来的, 换句时整列上移。
///
/// 打开 `highlightsWords`(封面下的歌词)时, 正在唱的那句带可用的逐字时间就唱到的字亮、
/// 还没唱到的暗(`NowPlayingLyricPreviewWordTiming`); 没有可用的逐字时间、唱过的和接下来的
/// 几句、前奏提示与间奏都和原来一样。
///
/// 当前行得跟着播放位置走, 但 `NowPlayingView.body` 是七千行规模的大 body,
/// 不能让它跟着时间每几百毫秒重算一遍。所以照 `LyricsScrollView` 的办法把
/// 时间读取整个关在这棵小子树里: 外面只传进不随播放进度变化的入参, 显示状态
/// 是本 view 自己的 `@State`。亮到第几个字又单独关在那一句自己的子视图里, 换字时只重画那一句。
struct NowPlayingLyricPreview: View {
    let lyrics: [LyricLine]
    let player: AudioPlayerService
    let songID: String?
    let lyricsRevision: UInt
    let isSceneActive: Bool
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
    /// 正在唱的那句带逐字时间时一个字一个字地亮;关着时整句亮。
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
                .animation(.smooth(duration: 0.35, extraBounce: 0), value: displayIdentity)
            }
        }
        // 没有歌词时也占同样高度, 布局不会在有无歌词、几种状态之间上下跳。
        .frame(height: lineHeight * CGFloat(max(1, rowCount)), alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .task(id: followIdentity) {
            update()
            guard hasSynchronizedLyrics, activityPolicy.shouldPollLyrics else { return }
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
                update()
            }
        }
        .background {
            // 暂停时没有轮询, 拖动进度条后的新位置靠这个零尺寸观察者补上。
            LyricsPausedTimeObserver(
                player: player,
                isEnabled: hasSynchronizedLyrics && isSceneActive
            ) {
                update()
            }
        }
        .onChange(of: songID) { _, _ in
            apply(.init(display: .empty, nextChange: nil))
            if !rows.isEmpty { rows = [] }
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
        .animation(reduceMotion ? nil : .smooth(duration: 0.45, extraBounce: 0), value: rows)
        .animation(.smooth(duration: 0.35, extraBounce: 0), value: displayIdentity)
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

    private func update() {
        guard hasSynchronizedLyrics else {
            apply(.init(display: .empty, nextChange: nil))
            if !rows.isEmpty { rows = [] }
            return
        }
        let now = player.interpolatedTime()
        let resolution = NowPlayingLyricPreviewPolicy.resolve(
            in: lyrics,
            at: now,
            lookahead: Self.lookahead,
            showsInterludes: showsLyricsInterlude
        )
        apply(resolution)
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
        if rows != nextRows { rows = nextRows }
    }

    private func apply(_ resolution: NowPlayingLyricPreviewPolicy.Resolution) {
        if display != resolution.display { display = resolution.display }
        if nextChange != resolution.nextChange { nextChange = resolution.nextChange }
    }
}

// MARK: - 逐字

/// 预览里一句歌词的字。带 `timing` 时(正在唱、有可用逐字时间的那句)唱到的字用外面给的
/// 当前歌词颜色, 还没唱到的用 `unsungColor`; 整句唱完, 以及不带 `timing` 时, 整句一个颜色,
/// 和原来一模一样。
///
/// 亮到第几个字是这一层自己的 `@State`: 只在下一个字开唱那一刻醒来换一次, 最长隔
/// `maximumPollInterval` 看一眼播放位置(拖动进度条后跟得上), 每次只在这一句的字里二分查找,
/// 不扫整份歌词。暂停、播放页不在前台时不轮询; 暂停时拖动进度条靠 `LyricsPausedTimeObserver` 补上。
private struct NowPlayingLyricPreviewLine: View {
    let text: String
    let timing: NowPlayingLyricPreviewWordTiming?
    let player: AudioPlayerService
    let isSceneActive: Bool
    let unsungColor: Color
    let makeText: (String, LyricsFontLanguage?) -> Text

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sungCount = 0

    private static let maximumPollInterval: TimeInterval = 0.25

    private struct FollowIdentity: Equatable {
        let timing: NowPlayingLyricPreviewWordTiming?
        let isPlaying: Bool
        let isSceneActive: Bool
    }

    var body: some View {
        rendered
            // 减弱动态效果时字直接换亮度, 不渐变。
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: sungCount)
            .onAppear { refresh() }
            .onChange(of: timing) { _, _ in refresh() }
            .task(id: FollowIdentity(timing: timing, isPlaying: player.isPlaying, isSceneActive: isSceneActive)) {
                refresh()
                let activity = NowPlayingVisualActivityPolicy(
                    isSceneActive: isSceneActive,
                    isPlaying: player.isPlaying,
                    usesRealtimeSpectrum: false,
                    reduceMotion: reduceMotion
                )
                guard let timing, activity.shouldPollLyrics else { return }
                while !Task.isCancelled {
                    let wait = timing.wait(at: player.interpolatedTime(), maximum: Self.maximumPollInterval)
                    do {
                        try await Task.sleep(for: .seconds(wait))
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    refresh()
                }
            }
            .background {
                if timing != nil {
                    LyricsPausedTimeObserver(player: player, isEnabled: isSceneActive) {
                        refresh()
                    }
                }
            }
    }

    private var rendered: Text {
        guard let timing else { return makeText(text, nil) }
        let parts = timing.segments(sungCount: sungCount)
        // 整句唱完: 和不带逐字时间时一样整句亮。
        guard !parts.unsung.isEmpty else { return makeText(text, nil) }
        let unsung = makeText(parts.unsung, timing.cjkLanguage).foregroundStyle(unsungColor)
        guard !parts.sung.isEmpty else { return unsung }
        return Text("\(makeText(parts.sung, timing.cjkLanguage))\(unsung)")
    }

    private func refresh() {
        guard let timing else { return }
        let next = timing.sungCount(at: player.interpolatedTime())
        if next != sungCount { sungCount = next }
    }
}

/// 封面下那句歌词逐字亮要用的东西: 每个字从哪一刻起算唱到, 唱到第几个字时正文从哪儿切开。
/// 一句只建一次, 之后跟着播放位置只做二分查找。
///
/// 时间就是这一句自带的逐字时间(歌词文件里的, 或打开「模拟逐字歌词」时估出来的), 和歌词页
/// 是同一份; 字的开始时间提前 `lookahead` 算唱到, 和歌词页扫光提前的量一样。逐字时间的字
/// 和正文对不上(只差空白不算)、只盖住正文的一部分或时间不是有限值时建不出来, 照旧整句亮。
struct NowPlayingLyricPreviewWordTiming: Equatable {
    /// 和 `KaraokeLineView` 扫光提前进入的量一致: 字真正唱出来时已经亮了。
    static let lookahead: TimeInterval = 0.10
    /// 两次醒来至少隔这么久(和预览换句的轮询一样), 一串同时开唱的字不会让它空转。
    static let minimumWait: TimeInterval = 0.02

    let text: String
    /// 整句的中日韩字体判断, 切开的两段都按它画。
    let cjkLanguage: LyricsFontLanguage
    /// 第 i 个字从这一刻起算唱到: 开始时间减去提前量, 不早于前一个字(先后颠倒时跟着前一个字)。
    let litTimes: [TimeInterval]
    /// 前 i + 1 个字唱到时亮的那段在正文里结束的位置, 连同字后面的空白。
    let boundaries: [String.Index]

    init?(line: LyricLine) {
        guard let syllables = line.syllables, !syllables.isEmpty else { return nil }
        let text = line.text
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        var litTimes: [TimeInterval] = []
        var boundaries: [String.Index] = []
        litTimes.reserveCapacity(syllables.count)
        boundaries.reserveCapacity(syllables.count)
        var cursor = text.startIndex
        var latest = -TimeInterval.infinity
        for syllable in syllables {
            guard syllable.start.isFinite else { return nil }
            for character in syllable.text where !character.isWhitespace {
                while cursor < text.endIndex, text[cursor].isWhitespace {
                    cursor = text.index(after: cursor)
                }
                guard cursor < text.endIndex, text[cursor] == character else { return nil }
                cursor = text.index(after: cursor)
            }
            while cursor < text.endIndex, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            latest = max(latest, syllable.start - Self.lookahead)
            litTimes.append(latest)
            boundaries.append(cursor)
        }
        // 逐字时间只盖住了正文的一部分。
        guard cursor == text.endIndex else { return nil }
        self.text = text
        self.cjkLanguage = LyricsFontLanguage.cjkLanguage(in: text)
        self.litTimes = litTimes
        self.boundaries = boundaries
    }

    var wordCount: Int { litTimes.count }

    /// 到 `time` 为止唱到了几个字。只看时间, 往前、往后拖都直接得出。
    func sungCount(at time: TimeInterval) -> Int {
        guard !time.isNaN else { return 0 }
        var lower = 0
        var upper = litTimes.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if litTimes[middle] <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    /// 下一个字算唱到的时刻; 都唱到了是 nil。
    func nextChange(at time: TimeInterval) -> TimeInterval? {
        let count = sungCount(at: time)
        return count < litTimes.count ? litTimes[count] : nil
    }

    /// 从 `time` 起睡多久再看: 睡到下一个字算唱到那一刻, 最长 `maximum`(拖动、倍速之后靠它跟上)。
    func wait(at time: TimeInterval, maximum: TimeInterval) -> TimeInterval {
        guard time.isFinite, let next = nextChange(at: time) else { return maximum }
        return min(max(next - time, Self.minimumWait), maximum)
    }

    /// 唱到 `sungCount` 个字时亮的一段和暗的一段, 两段接起来就是整句正文。
    func segments(sungCount: Int) -> (sung: String, unsung: String) {
        let count = min(max(sungCount, 0), boundaries.count)
        guard count > 0 else { return ("", text) }
        let boundary = boundaries[count - 1]
        return (String(text[..<boundary]), String(text[boundary...]))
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
