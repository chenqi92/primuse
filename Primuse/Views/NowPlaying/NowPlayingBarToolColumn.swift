import PrimuseKit
import SwiftUI

// iPhone Duo 这类有系统竖栏的设备上,播放页排进竖栏那一列的按钮(`NowPlayingView.barToolColumn`)与它的开关。
// 判定在 Kit 的 `NowPlayingBarToolColumnPolicy`,这里只把它换成 SwiftUI 的边,并放那一列用到的几个小类型。

/// 播放页这副构图上竖栏那一列怎么摆(`NowPlayingBarToolColumnPolicy.Placement` 换成 SwiftUI 的边)。
struct NowPlayingBarToolColumnLayout: Equatable {
    /// 那一列排在哪一侧;nil 是不排,按钮在播放页本体里。
    var column: HorizontalEdge?
    /// 播放器本体让开哪一侧的竖栏;nil 是整屏居中、只让开遮挡区。
    var keepsClearOf: HorizontalEdge?

    static let unplaced = NowPlayingBarToolColumnLayout(column: nil, keepsClearOf: nil)

    init(column: HorizontalEdge?, keepsClearOf: HorizontalEdge?) {
        self.column = column
        self.keepsClearOf = keepsClearOf
    }

    init(_ placement: NowPlayingBarToolColumnPolicy.Placement) {
        self.init(column: placement.column?.horizontalEdge, keepsClearOf: placement.keepsClearOf?.horizontalEdge)
    }
}

extension NowPlayingBarToolColumnPolicy.Side {
    init(_ edge: HorizontalEdge) {
        self = edge == .leading ? .leading : .trailing
    }

    var horizontalEdge: HorizontalEdge {
        self == .leading ? .leading : .trailing
    }
}

extension NowPlayingArrangement {
    /// 交给 `NowPlayingBarToolColumnPolicy` 的那一种排法。
    var barToolColumnArrangement: NowPlayingBarToolColumnPolicy.Arrangement {
        switch self {
        case .split: .split
        case .tabletop: .tabletop
        }
    }
}

/// 「更多」菜单里那个快捷开关(和「播放页样式与按钮」里那一项同一个键,`NowPlayingBarToolColumnPolicy`)。
/// 只在这副构图本来能排那一列时出现;拨了直接生效,那一列收起或排回竖栏。
struct NowPlayingBarToolColumnMenuToggle: View {
    @Binding var isOn: Bool
    /// 竖栏在哪一侧,图标跟着它。
    let side: HorizontalEdge

    var body: some View {
        Toggle(isOn: $isOn) {
            Label(String(localized: "player_bar_tool_column"), systemImage: side == .leading ? "sidebar.leading" : "sidebar.trailing")
        }
        .accessibilityIdentifier("nowPlaying.more.barToolColumn")
    }
}

#if os(iOS)
struct NowPlayingBarNavigation: View {
    let appearance: NowPlayingAppearance
    let itemSize: CGFloat
    let onMinimize: (() -> Void)?
    @Environment(\.playerNavigationAction) private var openAppPage
    let minimal: Bool
    let sidePaneVisible: Bool
    let offersPaneToggle: Bool
    let toggleSidePane: () -> Void

    var body: some View {
        Button { onMinimize?() } label: {
            NowPlayingBarColumnIcon(symbol: "chevron.down", appearance: appearance, size: itemSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("mini_player"))

        if offersPaneToggle {
            PlayerPaneToggle(isShowing: sidePaneVisible, appearance: appearance, size: itemSize, inToolColumn: true,
                             action: toggleSidePane)
        }
        if !minimal, let openAppPage {
            Button { openAppPage(.search) } label: {
                NowPlayingBarColumnIcon(symbol: "magnifyingglass", appearance: appearance, size: itemSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("search_title"))
            .accessibilityIdentifier("player.sidebar.search")

            Button { openAppPage(.settings) } label: {
                NowPlayingBarColumnIcon(symbol: "gearshape", appearance: appearance, size: itemSize)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("settings_title"))
            .accessibilityIdentifier("player.sidebar.settings")
        }
    }
}
#endif

/// Duo 侧边竖栏的分组玻璃底，预览里的点按交给编辑器。
struct NowPlayingToolCapsule: ViewModifier {
    let appearance: NowPlayingAppearance
    var isInteractive = true

    func body(content: Content) -> some View {
        let group = content
            .padding(CGFloat(NowPlayingBarToolColumnPolicy.capsulePadding))
            .if(isInteractive) { $0.modifier(NowPlayingControlDragCancellation()) }
        if #available(iOS 26.0, macOS 26.0, *) {
            group.glassEffect(.regular.interactive(isInteractive), in: Capsule())
        } else {
            group.nowPlayingAdaptiveGlass(Capsule(), appearance: appearance, tint: appearance.primary, isInteractive: false)
        }
    }
}

/// 歌名旁的 MV 开关在自选按钮前面；只有 MV 时也要保留这一组。
struct NowPlayingTitleToolGroup<Item: Identifiable, Label: View>: View {
    @Environment(AudioPlayerService.self) private var player
    let items: [Item]
    let appearance: NowPlayingAppearance
    var isInteractive = true
    @ViewBuilder let label: (Item, CGFloat) -> Label

    var body: some View {
        let video = NowPlayingVideoToggle(player: player)
        if video != nil || !items.isEmpty {
            let size: CGFloat = 44
            HStack(spacing: 0) {
                if let video {
                    let icon = NowPlayingBarColumnIcon(
                        symbol: video.symbol, appearance: appearance, size: size, isSelected: video.isEnabled
                    )
                    if isInteractive {
                        video.button { icon }
                    } else {
                        icon.accessibilityHidden(true)
                    }
                }
                ForEach(items) { item in label(item, size) }
            }
            .if(isInteractive) { $0.modifier(NowPlayingControlDragCancellation()) }
        }
    }
}

struct NowPlayingHeaderActionIcon: View {
    let symbol: String
    let style: NowPlayingHeaderButtonStyle
    let appearance: NowPlayingAppearance
    let tint: Color
    var isSelected = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: style == .plain ? 18 : 15, weight: .semibold))
            .foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
            .modifier(NowPlayingHeaderButtonChrome(
                style: style, appearance: appearance, tint: tint, isSelected: isSelected,
                hitWidth: style == .plain ? 38 : 40, hitHeight: style == .plain ? 38 : 44
            ))
    }
}

/// 独立 MV 和视频播客有各自的视频控件，不显示歌曲的 MV 模式开关。
@MainActor
struct NowPlayingVideoToggle {
    private let player: AudioPlayerService

    init?(player: AudioPlayerService) {
        guard player.canPlayMusicVideo, player.currentSong?.isStandaloneMusicVideo != true,
              !PodcastPlaybackSong.isVideoEpisode(player.currentSong) else { return nil }
        self.player = player
    }

    var isEnabled: Bool { player.isMusicVideoModeEnabled }
    var symbol: String { isEnabled ? "play.rectangle.fill" : "play.rectangle" }

    func headerIcon(appearance: NowPlayingAppearance, style: NowPlayingHeaderButtonStyle) -> some View {
        NowPlayingHeaderActionIcon(
            symbol: symbol, style: style, appearance: appearance,
            tint: isEnabled ? appearance.primary : appearance.secondary, isSelected: isEnabled
        )
    }

    func button<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Button { player.toggleMusicVideoMode() } label: { label() }
            .buttonStyle(.plain)
            .disabled(player.currentSong == nil || player.isLoading)
            .accessibilityLabel(Text(isEnabled ? "a11y_disable_music_video" : "a11y_enable_music_video"))
    }
}

/// iPhone Duo 竖栏和标题行的图标，选中时换成强调色，下面垫一个淡淡的圆。
struct NowPlayingBarColumnIcon: View {
    var symbol: String
    var appearance: NowPlayingAppearance
    var size: CGFloat
    var tint: Color? = nil
    var isSelected = false

    /// 那一列里的图标都用这一个字号和粗细；投放键换成设备图标时也是。
    static func glyphFont(size: CGFloat) -> Font {
        .system(size: size * CGFloat(NowPlayingBarToolColumnPolicy.glyphScale), weight: .semibold)
    }

    /// 没选中时的深浅。
    static func ink(_ appearance: NowPlayingAppearance) -> Color {
        appearance.primary.opacity(0.86)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(Self.glyphFont(size: size))
            .foregroundStyle(isSelected ? (tint ?? appearance.primary) : Self.ink(appearance))
            .frame(width: size, height: size)
            .background {
                if isSelected {
                    Circle().fill(appearance.primary.opacity(appearance.isLight ? 0.1 : 0.16))
                }
            }
            .contentShape(Circle())
    }
}

/// 竖栏那一列的播放 / 暂停键画成什么样：和旁边的图标一样高、一样粗，靠实心的形状和全亮的颜色认出来；加载时换成
/// 差不多大的转圈，这一格不变大。不跟「播放键样式」走：那几种是给传输键那一排的大键设计的，整圆、整块会撑满这一格，
/// 把整个胶囊也撑宽。
struct NowPlayingBarColumnPlayIcon: View {
    let action: PlaybackGlyph.Action
    let isLoading: Bool
    let appearance: NowPlayingAppearance
    let size: CGFloat

    var body: some View {
        ZStack {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(appearance.primary)
                    .scaleEffect(size / 44)
                    .pmFadeTransition(motion: .control)
            } else {
                Image(systemName: action.symbol)
                    .font(.system(size: size * CGFloat(NowPlayingBarToolColumnPolicy.playGlyphScale), weight: .semibold))
                    .foregroundStyle(appearance.primary)
                    .contentTransition(.symbolEffect(.replace))
                    // symbolEffect 管不到换成转圈这一跳，用透明度接上。
                    .pmFadeTransition(motion: .control)
            }
        }
        .frame(width: size, height: size)
    }
}

/// 竖栏那一列里的播放 / 暂停键；那一列收起来时，同一组工具横着排在播放页里也用它。
/// 只有它自己读播放状态：播放、暂停、开始加载都不重画整列。
struct NowPlayingBarColumnPlayButton: View {
    let appearance: NowPlayingAppearance
    let size: CGFloat
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        let glyph = PlaybackGlyph.Action(isPlaying: player.isPlaying || player.isLoading)
        // 图标小了，能点的地方不跟着小。
        let overhang = size * CGFloat(NowPlayingBarToolColumnPolicy.playTouchOverhang)
        Button {
            guard !player.isLoading else { return }
            PMHaptics.transportTapped()
            player.togglePlayPause()
        } label: {
            NowPlayingBarColumnPlayIcon(
                action: glyph, isLoading: player.showsLoadingIndicator, appearance: appearance, size: size
            )
            .padding(overhang)
            .contentShape(Rectangle())
            .padding(-overhang)
        }
        .buttonStyle(.plain)
        .disabled(player.showsLoadingIndicator)
        .accessibilityLabel(Text(glyph == .pause ? "a11y_pause" : "a11y_play"))
    }
}

/// iPhone Duo 竖栏那一列按钮放不下时收进「更多」的几颗(按收走的先后:锁、全屏效果、喜欢)。
struct NowPlayingBarColumnOverflow: Equatable {
    var lock = false
    var effect = false
    var like = false

    var isEmpty: Bool { !lock && !effect && !like }
}

/// 竖屏播放页的左右让位(见 `NowPlayingView.portraitInsets`)。普通设备只有两侧安全区,
/// 系统竖栏的设备(iPhone Duo)整屏居中,只让开遮挡区。
struct NowPlayingPortraitInsets: Equatable {
    /// 整列两侧。
    var containerLeading: CGFloat
    var containerTrailing: CGFloat
    /// 方形封面边长。
    var artworkSize: CGFloat
    /// MV 画面的宽度上限(整屏居中时不碰遮挡区)。
    var mediaWidthLimit: CGFloat
    /// 封面下面几行两边各多让的(灵动岛长到这段高度时)。
    var rows: CGFloat
    /// 歌词模式里歌词与顶栏在遮挡那一侧让的。
    var lyricsLeading: CGFloat
    var lyricsTrailing: CGFloat
    /// 沉浸歌词:歌词区从遮挡区下沿以下才开始(整屏居中,不为整条竖栏让位),顶上那排圆钮在遮挡那侧让开。
    var immersiveContentTop: CGFloat = 0
    var immersiveTopRowLeading: CGFloat = 0
    var immersiveTopRowTrailing: CGFloat = 0
    /// 铺满封面在这块画布两侧之外还要伸出去多宽:iPhone Duo 内屏分栏时左栏外面让出的那条竖栏,
    /// 封面要一直画到屏幕边。别处都是 0(这块画布本来就到屏幕边)。
    var artworkOuterLeading: CGFloat = 0
    var artworkOuterTrailing: CGFloat = 0

    func extendingArtwork(leading: CGFloat, trailing: CGFloat) -> NowPlayingPortraitInsets {
        var insets = self
        insets.artworkOuterLeading = leading
        insets.artworkOuterTrailing = trailing
        return insets
    }
}

// MARK: - 歌名那一块的可选样子

/// 音乐播放页歌名那一块怎么摆(#732)。
struct PlayerTitleAreaStyle {
    var isCentered = false
    var isEnlarged = false
    var showsYearAndGenre = false

    var horizontal: HorizontalAlignment { isCentered ? .center : .leading }
    var alignment: Alignment { isCentered ? .center : .leading }

    /// 大一号:沿用系统的字号档位,跟着「文字大小」一起变。
    func titleFont(_ base: Font) -> Font {
        guard isEnlarged else { return base }
        if base == .title3 { return .title2 }
        if base == .title2 { return .title }
        return base == .title ? .largeTitle : base
    }
}

/// 三项设置只在这里读,改了只重画歌名这一块,不牵动整个播放页。播放页和设置里的预览共用。
struct PlayerTitleArea<Content: View>: View {
    @AppStorage(PlayerTitleAreaPreferences.centersKey) private var centers = false
    @AppStorage(PlayerTitleAreaPreferences.enlargesKey) private var enlarges = false
    @AppStorage(PlayerTitleAreaPreferences.showsYearAndGenreKey) private var showsYearAndGenre = false
    @ViewBuilder let content: (PlayerTitleAreaStyle) -> Content

    var body: some View {
        content(PlayerTitleAreaStyle(isCentered: centers, isEnlarged: enlarges, showsYearAndGenre: showsYearAndGenre))
    }
}

/// 歌名旁边的按钮分几份:分级角标、歌名前面的、后面的,或全都排在后面。
enum PlayerTitleRowPart {
    case badge, leading, trailing, all

    var includesLeading: Bool { self == .leading || self == .all }
    var includesTrailing: Bool { self == .trailing || self == .all }
}

/// 歌名和它旁边的按钮。默认歌名靠前、按钮都在后面;居中时按钮分到两边,歌名对着整行居中。
struct PlayerTitleRow<Title: View, Controls: View>: View {
    let isCentered: Bool
    @ViewBuilder let title: Title
    @ViewBuilder let controls: (PlayerTitleRowPart) -> Controls

    var body: some View {
        if isCentered {
            PlayerCenteredTitleLayout {
                HStack(spacing: 4) { controls(.leading) }.fixedSize()
                title
                HStack(spacing: 4) {
                    controls(.badge)
                    controls(.trailing)
                }
                .fixedSize()
            }
        } else {
            HStack(spacing: 8) {
                title
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                controls(.badge)
                HStack(spacing: 4) { controls(.all) }.fixedSize()
            }
        }
    }
}

/// 前、中、后三块:中间那块对着整行居中,两边按宽的那一侧留一样的位置。
struct PlayerCenteredTitleLayout: Layout {
    var spacing: CGFloat = 8

    /// 中间那块两侧各让出多少。
    static func inset(leading: CGFloat, trailing: CGFloat, spacing: CGFloat) -> CGFloat {
        let side = max(leading, trailing)
        return side > 0 ? side + spacing : 0
    }

    private func middleProposal(width: CGFloat?, subviews: Subviews) -> ProposedViewSize {
        let inset = Self.inset(leading: subviews[0].sizeThatFits(.unspecified).width,
                               trailing: subviews[2].sizeThatFits(.unspecified).width, spacing: spacing)
        return ProposedViewSize(width: width.map { max(0, $0 - inset * 2) }, height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let sides = [subviews[0], subviews[2]].map { $0.sizeThatFits(.unspecified) }
        let middle = subviews[1].sizeThatFits(middleProposal(width: proposal.width, subviews: subviews))
        let inset = Self.inset(leading: sides[0].width, trailing: sides[1].width, spacing: spacing)
        return CGSize(width: proposal.width ?? middle.width + inset * 2, height: max(middle.height, sides[0].height, sides[1].height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                          proposal: middleProposal(width: bounds.width, subviews: subviews))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

/// 艺人下面的「年份 · 流派」。点流派收起播放页、打开资料库里这个流派的页面;有几个流派时先让人选。
/// 打开这一项以后,没有这两样标签的歌也留着这一行的高度,切歌时封面不会忽大忽小。
///
/// 歌名居中时歌名旁的按钮排到这一行右边,字靠前(#732 的示意图):歌名和艺人才真正占满整行。
struct PlayerYearGenreRow<Controls: View>: View {
    let line: PlayerYearGenreLine?
    /// 预览里、不在资料库里的歌只写字,点不开。
    let opensGenre: Bool
    let appearance: NowPlayingAppearance
    let style: PlayerTitleAreaStyle
    /// 歌名旁的按钮这会儿排在这一行。
    let holdsControls: Bool
    @ViewBuilder let controls: Controls
    #if os(iOS)
    @Environment(\.playerNavigationAction) private var openAppPage
    #endif

    private var openGenre: ((LibraryGenre) -> Void)? {
        #if os(iOS)
        guard opensGenre, let openAppPage else { return nil }
        return { openAppPage(.genre($0)) }
        #else
        return nil
        #endif
    }

    var body: some View {
        if holdsControls {
            HStack(spacing: 8) {
                tags(alignment: .leading).layoutPriority(1)
                HStack(spacing: 4) { controls }.fixedSize()
            }
        } else {
            tags(alignment: style.alignment)
        }
    }

    private func tags(alignment: Alignment) -> some View {
        HStack(spacing: 5) {
            if let year = line?.year {
                Text(verbatim: year).fixedSize()
                if line?.genreText != nil { Text(verbatim: "·").accessibilityHidden(true) }
            }
            if let line, let text = line.genreText {
                genres(line.genres, text: text)
            }
        }
        .font(.subheadline)
        .foregroundStyle(appearance.tertiary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: alignment)
        .pmAnimation(.trackChange, value: line)
    }

    @ViewBuilder
    private func genres(_ genres: [LibraryGenre], text: String) -> some View {
        let label = Text(verbatim: text)
            .foregroundStyle(appearance.secondary)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        if let openGenre, genres.count == 1 {
            Button { openGenre(genres[0]) } label: { label }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.genre")
        } else if let openGenre {
            Menu {
                ForEach(genres) { genre in
                    Button { openGenre(genre) } label: { Label(genre.name, systemImage: "tag") }
                }
            } label: { label }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.genre")
        } else {
            label
        }
    }
}

#if os(iOS)
/// 从播放页去 App 里的哪一页。
enum PlayerNavigationDestination {
    case search, settings, genre(LibraryGenre)
}

private struct PlayerNavigationActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor (PlayerNavigationDestination) -> Void)? = nil
}

extension EnvironmentValues {
    var playerNavigationAction: (@MainActor (PlayerNavigationDestination) -> Void)? {
        get { self[PlayerNavigationActionKey.self] }
        set { self[PlayerNavigationActionKey.self] = newValue }
    }
}
#endif
