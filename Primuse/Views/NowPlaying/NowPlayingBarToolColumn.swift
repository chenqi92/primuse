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
