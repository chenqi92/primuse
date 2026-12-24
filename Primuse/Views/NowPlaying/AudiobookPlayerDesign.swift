import SwiftUI
import PrimuseKit

// MARK: - Style

/// 有声书竖版播放页的两套设计,跟着明暗外观走:
/// 深色是「墨黑」,章号一栏在封面左侧、书名压在最上面;
/// 浅色是「暖白」,像书刊的版式,封面在左、章号在右、书名排在封面下方。
/// 两套都是纯色底,不随封面取色。播客单集不用这套。
struct AudiobookPlayerStyle: Equatable {
    enum Variant: Equatable {
        case nocturne
        case paper
    }

    let variant: Variant
    let usesIncreasedContrast: Bool

    init(colorScheme: ColorScheme, contrast: ColorSchemeContrast) {
        variant = colorScheme == .dark ? .nocturne : .paper
        usesIncreasedContrast = contrast == .increased
    }

    var isNocturne: Bool { variant == .nocturne }

    var background: Color {
        isNocturne
            ? Color(red: 0.071, green: 0.071, blue: 0.075)
            : Color(red: 0.969, green: 0.953, blue: 0.925)
    }

    var primary: Color {
        isNocturne
            ? .white.opacity(usesIncreasedContrast ? 1 : 0.94)
            : ink.opacity(usesIncreasedContrast ? 1 : 0.94)
    }

    var secondary: Color {
        foreground.opacity(usesIncreasedContrast ? 0.80 : (isNocturne ? 0.62 : 0.66))
    }

    var tertiary: Color {
        foreground.opacity(usesIncreasedContrast ? 0.68 : (isNocturne ? 0.46 : 0.50))
    }

    var faint: Color {
        foreground.opacity(usesIncreasedContrast ? 0.56 : (isNocturne ? 0.32 : 0.38))
    }

    var hairline: Color {
        foreground.opacity(usesIncreasedContrast ? 0.26 : (isNocturne ? 0.14 : 0.13))
    }

    /// 进度条未播的那一段。
    var track: Color {
        foreground.opacity(usesIncreasedContrast ? 0.32 : (isNocturne ? 0.18 : 0.14))
    }

    /// 进度条已播的一段、拖动点与播放键的底色:墨黑是白(#283,像 Apple Books 深色那样只有黑白),
    /// 暖白是近黑。
    var accent: Color {
        isNocturne ? primary : Color(red: 0.11, green: 0.13, blue: 0.13)
    }

    /// 播放键里的三角,取底色,像在实心圆上挖出来的。
    var onAccent: Color { background }

    /// 传输键以外的按钮(收起、喜欢、更多、上一章 / 下一章、两侧的键、语速定时那一排)
    /// 和进度条。墨黑里统一压到和系统投放键一样暗,书名、章节名、播放键与快退快进是亮白(#320、#329);
    /// 暖白照设计稿,用 `paper`——那一处原来的颜色。
    func control(paper: Color) -> Color {
        isNocturne ? .white.opacity(usesIncreasedContrast ? 0.72 : 0.52) : paper
    }

    /// 章号下那条竖线上的全书进度点。暖白里用深红,不跟近黑的进度条抢。
    var bookMarker: Color {
        isNocturne ? accent : Color(red: 0.62, green: 0.17, blue: 0.14)
    }

    /// 给通用有声零件(语速、定时、书签、目录那一排)用的配色。
    var palette: SpokenWordPlayerPalette {
        SpokenWordPlayerPalette(
            primary: control(paper: primary),
            secondary: control(paper: secondary),
            tertiary: tertiary,
            accent: accent,
            tileFill: foreground.opacity(isNocturne ? 0.10 : 0.06)
        )
    }

    private var ink: Color { Color(red: 0.11, green: 0.106, blue: 0.10) }
    private var foreground: Color { isNocturne ? .white : ink }
}

// MARK: - Vertical rhythm

/// 竖版上下几段空白怎么分(#367):屏幕高出来的那一截先给进度条与传输键、传输键与下面那一排,
/// 让控件之间松开;书名离顶上、封面离章节那一行只长到 `framingLimit`。这几段都长满了还有多的
/// (iPad 竖屏、大窗口),才照旧平分到书名上面和封面下面(#329)。播放页和设置里的预览共用。
enum AudiobookPortraitRhythm {
    /// 书名离顶上(暖白是「正在收听」那一行)、封面(暖白是书名)离章节那一行,最多长到这么高。
    static let framingLimit: CGFloat = 44
    /// 进度条到传输键、传输键到下面那一排,最多长到这么高。
    static let controlLimit: CGFloat = 72

    /// 一段能伸缩的空白。比书名上面、封面下面那两段不封顶的空白先分到高度,
    /// 封面那一行(`layoutPriority(2)`)又比它们更先,屏幕矮时让的仍只是封面。
    static func gap(minimum: CGFloat, limit: CGFloat) -> some View {
        Spacer(minLength: minimum)
            .frame(maxHeight: max(minimum, limit))
            .layoutPriority(1)
    }

    /// 传输键排在进度条下面那行时间与下面那一排之间看着居中:两段空白一样高,差的是两头的字和图标
    /// 不在各自那块的边上。时间那行的中线在进度条那一块底边上面约 8;墨黑下面那一排图标的中线在那一排
    /// 顶边下面 16(图标下有说明)或 27(只有图标);暖白下面是一道细线,就在边上。
    /// 正数加在传输键上面,负数(暖白)加在传输键下面。
    static func transportCentering(
        style: AudiobookPlayerStyle,
        belowIsActionRow: Bool,
        showsCaptions: Bool
    ) -> CGFloat {
        let timesCenter: CGFloat = 8
        guard style.isNocturne else { return -timesCenter }
        guard belowIsActionRow else { return 0 }
        return (showsCaptions ? 16 : 27) - timesCenter
    }
}

// MARK: - Chrome

/// 字距放开的小标签:「CHAPTER」、暖白章号栏的「当前章节」、「正在收听」。
struct AudiobookPlayerEyebrow: View {
    let key: LocalizedStringKey
    let style: AudiobookPlayerStyle

    var body: some View {
        Text(key)
            .font(.system(size: 10, weight: .medium))
            .tracking(style.isNocturne ? 2 : 1.2)
            .textCase(style.isNocturne ? Text.Case.uppercase : nil)
            .foregroundStyle(style.tertiary)
            .lineLimit(1)
    }
}

// MARK: - Hero row

/// 封面与章号并排的那一行。章号一栏定宽,封面是正方形,边长取「余下的宽」与「这一行分到的高」
/// 里小的那个 —— 竖向排布里只有它会让,屏幕矮时封面变小,文字与控件不被挤掉。
/// 子视图按「章号栏、封面」的顺序给。
struct AudiobookHeroRowLayout: Layout {
    var columnLeading: Bool
    var columnWidth: CGFloat
    var spacing: CGFloat
    var maxSide: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? (columnWidth + spacing + maxSide)
        let columnHeight = subviews.first?.sizeThatFits(
            ProposedViewSize(width: columnWidth, height: nil)
        ).height ?? 0
        return CGSize(
            width: width,
            height: max(columnHeight, coverSide(width: width, height: proposal.height))
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let side = coverSide(width: bounds.width, height: bounds.height)
        let columnX = columnLeading ? bounds.minX : bounds.minX + side + spacing
        let coverX = columnLeading ? bounds.maxX - side : bounds.minX
        subviews[0].place(
            at: CGPoint(x: columnX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: columnWidth, height: bounds.height)
        )
        subviews[1].place(
            at: CGPoint(x: coverX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: side, height: side)
        )
    }

    private func coverSide(width: CGFloat, height: CGFloat?) -> CGFloat {
        let byWidth = width - columnWidth - spacing
        let side = min(maxSide, byWidth, height ?? .infinity)
        guard side.isFinite else { return 0 }
        return max(0, side.rounded(.down))
    }
}

// MARK: - Chapter column

/// 章号那一栏:「CHAPTER / 35 / ⁄ 1023」,下面一条短竖线上的点是全书听到哪儿,再下面「全书 3%」。
/// 一个文件又没有章节标记的书没有章号,大数字换成全书百分比。只是看的,目录在章节那一行上点开。
/// 自己一个视图,读的是存下的位置而不是播放头(同 `SpokenWordPartPositionButton`),几秒才重画一次。
struct AudiobookChapterColumn: View {
    let style: AudiobookPlayerStyle
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let store = SpokenWordStore.shared
        // Registers the column with the store, so the stored positions it
        // reads redraw it when they change.
        let _ = store.positions.count
        let _ = store.finishedAt.count
        let summary = player.spokenWordNowPlayingSummary(live: false) ?? SpokenWordNowPlayingSummary()
        let fraction = min(1, max(0, summary.bookFraction))
        let percent = Int((fraction * 100).rounded(.down))
        let hasParts = summary.partIndex != nil && summary.partCount != nil

        // 只是看的:点它不再打开目录,目录在下面章节那一行和传输键上(#283)。
        VStack(alignment: .leading, spacing: 0) {
            AudiobookPlayerEyebrow(key: eyebrowKey(hasParts: hasParts), style: style)

            Text(verbatim: hasParts ? "\(summary.partIndex ?? 0)" : "\(percent)")
                .font(numberFont)
                .foregroundStyle(style.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .padding(.top, style.isNocturne ? 4 : 2)
                .contentTransition(.numericText())

            Text(verbatim: hasParts ? "/ \(summary.partCount ?? 0)" : "%")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(style.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            AudiobookBookProgressLine(
                fraction: fraction,
                track: style.hairline,
                marker: style.bookMarker
            )
            .frame(width: 5, height: 40)
            .padding(.top, style.isNocturne ? 26 : 20)

            VStack(alignment: .leading, spacing: 4) {
                if hasParts {
                    Text(verbatim: SpokenWordPlayerText.bookFraction(fraction))
                }
                if let remaining = SpokenWordPlayerText.bookRemaining(summary, rate: player.currentSpokenWordRate) {
                    Text(verbatim: remaining)
                }
            }
            .font(.caption2)
            .foregroundStyle(style.tertiary)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 墨黑的「CHAPTER」和封面顶边对齐(#320),往下让出的那一截在播放页里加在这一行上面。
        .padding(.top, style.isNocturne ? 0 : 20)
        .pmAnimation(.control, value: summary.partIndex)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(eyebrowKey(hasParts: hasParts)))
        .accessibilityValue(Text(verbatim: accessibilityValue(summary)))
    }

    /// 墨黑写「CHAPTER」,暖白写「当前章节」;没有章号的书两套都写「全书进度」。
    private func eyebrowKey(hasParts: Bool) -> LocalizedStringKey {
        guard hasParts else { return "spoken_word_player_progress_eyebrow" }
        return style.isNocturne ? "spoken_word_player_chapter_eyebrow" : "spoken_word_player_current_part"
    }

    private var numberFont: Font {
        style.isNocturne
            ? Font.system(size: 64, weight: .thin)
            : Font.system(size: 64, weight: .regular, design: .serif)
    }

    private func accessibilityValue(_ summary: SpokenWordNowPlayingSummary) -> String {
        if let position = SpokenWordPlayerText.partPosition(summary) {
            return SpokenWordPlayerText.partPositionWithBook(position, summary: summary, rate: player.currentSpokenWordRate)
        }
        return [
            SpokenWordPlayerText.bookFraction(summary.bookFraction),
            SpokenWordPlayerText.bookRemaining(summary, rate: player.currentSpokenWordRate),
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }
}

/// 一条短竖线,点从上往下走到全书听到的位置,走过的一段淡淡地染上点的颜色。
struct AudiobookBookProgressLine: View {
    let fraction: Double
    let track: Color
    let marker: Color

    var body: some View {
        GeometryReader { proxy in
            let clamped = CGFloat(min(1, max(0, fraction)))
            let dot: CGFloat = 5
            let travel = max(0, proxy.size.height - dot)
            ZStack(alignment: .top) {
                Rectangle()
                    .fill(track)
                    .frame(width: 1)
                Rectangle()
                    .fill(marker.opacity(0.5))
                    .frame(width: 1, height: travel * clamped + dot / 2)
                Circle()
                    .fill(marker)
                    .frame(width: dot, height: dot)
                    .offset(y: travel * clamped)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Title

/// 书名、作者、演播。点开是这本书。墨黑用粗黑体;暖白用细的衬线体、字距放开。
struct AudiobookTitleBlock: View {
    let style: AudiobookPlayerStyle
    let onOpenBook: () -> Void
    @Environment(AudioPlayerService.self) private var player
    @ScaledMetric(relativeTo: .title) private var titleSize: CGFloat = 30

    var body: some View {
        let title = SpokenWordPlayerText.bookTitle(player)
        let author = SpokenWordPlayerText.author(player)
        let narrator = SpokenWordPlayerText.narrator(player)
        Button(action: onOpenBook) {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: title)
                    // 墨黑的书名用中粗:粗体在大字号下压过封面和章号栏(#313)。
                    .font(style.isNocturne
                        ? Font.system(size: titleSize, weight: .semibold)
                        : Font.system(size: titleSize, weight: .light, design: .serif))
                    .tracking(titleTracking(for: title))
                    .foregroundStyle(style.primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)

                if let author {
                    Text(verbatim: author)
                        .font(.subheadline)
                        .foregroundStyle(style.secondary)
                        .lineLimit(1)
                        .padding(.top, style.isNocturne ? 10 : 12)
                }
                if let narrator {
                    Text(verbatim: narrator)
                        .font(.footnote)
                        .foregroundStyle(style.tertiary)
                        .lineLimit(1)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 下拉收起常从书名这里起手:拖起来就不算点书名。
        .modifier(NowPlayingControlDragCancellation())
        .contentTransition(.opacity)
        .pmAnimation(.trackChange, value: player.currentSong?.id)
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("spoken_word_go_to_book"))
    }

    /// 暖白的书名字距放开,中日韩文字放得多一些,西文只放一点,免得像拆开的单词。
    private func titleTracking(for title: String) -> CGFloat {
        guard !style.isNocturne else { return 0 }
        let isHan = title.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value)
                || (0x3400...0x9FFF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
        return isHan ? titleSize * 0.12 : titleSize * 0.02
    }
}

// MARK: - Current part

/// 正在听的这一章:「36 | 【神作｜宿环】」,文件名开头的集数单独排出来;右边默认是上一章 / 下一章,
/// 「播放页按钮」里可以换成别的一颗(`accessory`,如「更多」)或空着,标题占满整行。点标题打开目录。
struct AudiobookCurrentPartRow<Accessory: View>: View {
    let style: AudiobookPlayerStyle
    var showsPartButtons = true
    /// 右边换成了别的一颗键(`accessory`)。
    var showsAccessory = false
    /// 页面上没有另摆「单章循环」按钮时，开启单章循环后在这里放一颗轻状态键，一眼看得出且一键取消。
    var showsActiveRepeatIndicator = true
    let onOpenContents: () -> Void
    @ViewBuilder var accessory: () -> Accessory
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let label = SpokenWordPartTitleLabel(
            SpokenWordPlayerText.partTitle(player) ?? SpokenWordPlayerText.bookTitle(player)
        )
        let showsRepeatBadge = showsActiveRepeatIndicator && player.isRepeatingCurrentSpokenWordChapter
        // 墨黑上面原来还有一行「当前章节」,和章号栏的「CHAPTER」重复,去掉了(#367)。
        HStack(spacing: 0) {
            Button(action: onOpenContents) {
                HStack(spacing: 10) {
                    if let number = label.number {
                        Text(verbatim: number)
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .fixedSize()
                        Rectangle()
                            .fill(style.tertiary)
                            .frame(width: 1, height: 14)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: label.title)
                        .font(.title3.weight(style.isNocturne ? .semibold : .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(style.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(Text("spoken_word_contents_title"))

            if showsRepeatBadge || showsPartButtons || showsAccessory {
                HStack(spacing: 0) {
                    if showsRepeatBadge {
                        Button {
                            #if os(iOS)
                            PMHaptics.playbackModeToggled()
                            #endif
                            player.setSpokenWordChapterRepeat(false)
                        } label: {
                            Image(systemName: "repeat.1")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(style.accent)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("spoken_word_repeat_chapter_stop"))
                        .accessibilityAddTraits(.isSelected)
                        .pmFadeTransition(motion: .control)
                    }
                    if showsPartButtons {
                        SpokenWordPartButton(forward: false, color: style.control(paper: style.primary), font: .callout)
                        SpokenWordPartButton(forward: true, color: style.control(paper: style.primary), font: .callout)
                    }
                    if showsAccessory {
                        accessory()
                    }
                }
                // 图标贴着右边距,点按范围仍是整块 44pt。
                .padding(.trailing, -13)
            }
        }
        // 章节名和上一章 / 下一章:上下滑着经过这一行时不按下去。
        .modifier(NowPlayingControlDragCancellation())
        .contentTransition(.opacity)
        .pmAnimation(.trackChange, value: label)
        .pmAnimation(.control, value: showsRepeatBadge)
    }
}

// MARK: - Progress

/// 本章的细进度条与时间。和播放页其它地方一样单独成一个视图,播放时钟只让这一块重画。
struct AudiobookProgressBar: View {
    let style: AudiobookPlayerStyle
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @State private var previewTime: TimeInterval?
    /// 收进休眠时不读播放时钟(#322),见 `PlayerClockSnapshot`。
    @State private var clock = PlayerClockSnapshot()
    @AppStorage(PlayerAppearancePreferences.progressStyleKey)
    private var progressStyleRawValue = NowPlayingProgressStyle.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.progressGlowKey)
    private var progressGlows = PlayerAppearancePreferences.progressGlowByDefault
    @AppStorage(PlayerAppearancePreferences.progressStyleAppliesToAudiobooksKey)
    private var followsProgressStyle = PlayerAppearancePreferences.progressStyleAppliesToAudiobooksByDefault
    /// 动效和发光一样照设置走;颜色保留这套版式自己的,不跟封面取色。
    @AppStorage(PlayerAppearancePreferences.progressMotionKey)
    private var progressMotionRawValue = NowPlayingProgressMotion.none.rawValue

    /// 设置 › 播放器 › 进度条选了「波浪」时这里也画波浪(#313);「标准」「圆点」都留这套版式
    /// 自己的细线加圆点——默认就是「标准」,照搬胶囊条会把所有人的书刊版式换掉。
    /// 那里打开了「有声书」时三种都照音乐播放页画,底色仍用这套版式的(#320)。
    /// 「进度条发光」默认关,打开了这里也跟着亮(#319)。
    private var trackStyle: ProgressSlider.TrackStyle {
        var track = Self.trackStyle(
            selected: PlayerAppearancePreferences.progressStyle(rawValue: progressStyleRawValue),
            glows: progressGlows,
            followsProgressStyle: followsProgressStyle,
            trackColor: style.track
        )
        track.motion = PlayerAppearancePreferences.progressMotion(rawValue: progressMotionRawValue)
        return track
    }

    /// 这套版式的进度条画法;设置里的预览、「跟进度条一致」的音量条也照它画。
    static func trackStyle(
        selected: NowPlayingProgressStyle,
        glows: Bool,
        followsProgressStyle: Bool,
        trackColor: Color
    ) -> ProgressSlider.TrackStyle {
        if followsProgressStyle {
            var track = ProgressSlider.TrackStyle.forProgressStyle(selected, glows: glows)
            track.trackColor = trackColor
            track.verticalOffset = -6
            return track
        }
        // 按住时和音乐页一样明显加粗、圆点放大(PRIM-45)。
        if selected == .wave {
            return ProgressSlider.TrackStyle(
                restingHeight: 3,
                draggingHeight: 6,
                trackColor: trackColor,
                isWave: true,
                glows: glows,
                verticalOffset: -6
            )
        }
        return ProgressSlider.TrackStyle(
            restingHeight: 2,
            draggingHeight: 5,
            trackColor: trackColor,
            knobDiameter: 9,
            knobGrowth: 5,
            glows: glows,
            verticalOffset: -6
        )
    }

    var body: some View {
        let clockTime = clock.time(of: player, isAwake: surfaceIsAwake)
        let displayedTime = previewTime ?? clockTime
        VStack(spacing: 0) {
            ProgressSlider(
                value: clockTime,
                total: player.duration,
                interactionID: player.currentSong?.id,
                fillTint: style.control(paper: style.accent),
                trackStyle: trackStyle,
                isPlaying: player.isPlaying,
                onPreview: { previewTime = $0 },
                onSeek: { player.seek(to: $0) }
            )
            .overlay {
                SpokenWordBookmarkTicks(color: style.primary.opacity(0.7))
            }

            HStack {
                Text(verbatim: displayedTime.formattedDuration)
                    .contentTransition(.numericText())
                Spacer(minLength: 8)
                Text(verbatim: "-\(max(0, player.duration - displayedTime).formattedDuration)")
                    .contentTransition(.numericText())
            }
            .overlay {
                // 按这本书的语速折算,不是内容时长。拖动时让位给跟手的时间。
                if previewTime == nil, let remaining = clock.partRemaining(of: player, isAwake: surfaceIsAwake) {
                    Text(verbatim: remaining)
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 64)
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(style.tertiary)
            .padding(.top, -14)
        }
    }
}
