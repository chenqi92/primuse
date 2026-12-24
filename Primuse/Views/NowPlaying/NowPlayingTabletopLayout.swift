import PrimuseKit
import SwiftUI

/// 播放页按尺寸选的构图:竖版 / 手机横屏骨架 / iPad 双栏,以及 Duo 内屏的分栏与桌面半折。
/// 歌词、MV 这些由用户切换的模式不在里面 —— 它们有自己的过渡。
struct NowPlayingCanvasKey: Equatable {
    var layoutMode: NowPlayingPlayerLayoutMode
    /// 排法的种类,不带折痕坐标:折痕随角度微调时不算换构图。
    var arrangement: NowPlayingArrangement.Kind?

    init(layoutMode: NowPlayingPlayerLayoutMode, arrangement: NowPlayingArrangement?) {
        self.layoutMode = layoutMode
        self.arrangement = arrangement?.kind
    }

    /// 手机竖屏 ⇄ 横屏骨架：只有转屏会这样换。这一次一下子换好，系统转的是一整页（`pmLayoutSwitchAnimation`）。
    static func isRotation(_ old: Self, _ new: Self) -> Bool {
        (old.layoutMode == .portrait && new.layoutMode == .compactLandscape)
            || (old.layoutMode == .compactLandscape && new.layoutMode == .portrait)
    }

    /// 同一块屏上摊平(一栏竖版)⇄ 桌面半折:用跟手的弹簧;减弱动态效果时只是很短的缓动(`TabletopFoldMotionPolicy`)。
    static func foldAnimation(_ old: Self, _ new: Self, reduceMotion: Bool) -> Animation? {
        func isColumnOrTabletop(_ key: Self) -> Bool {
            key.arrangement == .tabletop || (key.layoutMode == .portrait && key.arrangement != .split(canSplit: true))
        }
        guard isColumnOrTabletop(old), isColumnOrTabletop(new),
              (old.arrangement == .tabletop) != (new.arrangement == .tabletop) else { return nil }
        return reduceMotion
            ? .easeInOut(duration: TabletopFoldMotionPolicy.reducedMotionSwitchDuration)
            : .spring(response: TabletopFoldMotionPolicy.switchResponse, dampingFraction: TabletopFoldMotionPolicy.switchDamping)
    }
}

/// 播放页几副构图里共有的主元素。换构图时同一个元素从旧位置滑到新位置。
enum NowPlayingLayoutElement: Hashable {
    /// 歌名那一块(歌名、艺人)。只对齐左上角,不插值尺寸 —— 两边字号不同,插值宽度会让字一路折行。
    case songHeading
    case progress
    case transport
}

extension View {
    func matchedLayoutElement(_ element: NowPlayingLayoutElement, in namespace: Namespace.ID) -> some View {
        modifier(NowPlayingMatchedLayoutElement(element: element, namespace: namespace))
    }
}

private struct NowPlayingMatchedLayoutElement: ViewModifier {
    let element: NowPlayingLayoutElement
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if element == .songHeading {
            content.matchedGeometryEffect(id: element, in: namespace, properties: .position, anchor: .topLeading)
        } else {
            content.matchedGeometryEffect(id: element, in: namespace)
        }
    }
}

/// 常规宽度 iPhone 画布(Duo 内屏)上播放页的两种排法,见 `NowPlayingView.playerArrangement`。
enum NowPlayingArrangement: Equatable {
    /// 摊平:`canSplit` 为真(横握)时左右分栏,否则只有播放器一栏。
    case split(canSplit: Bool)
    /// 桌面半折:折痕的上下沿(播放页自己的坐标)。
    case tabletop(foldMinY: CGFloat, foldMaxY: CGFloat)
}

/// 内屏的折叠姿态（由系统报的折痕看出来）：摊平、书本半折（竖折痕）、桌面半折（横折痕）。
/// 键怎么开合副栏要看它：书本半折沿折痕强制分栏，右栏不能收；桌面半折的副栏在下半屏右边。
enum NowPlayingFoldPosture: Equatable {
    case flat
    case book
    case tabletop

    // 读取折痕会让布局依赖窗口坐标，播放页缩放时每帧都会失效。只有能分栏时才需要读。
    init(arrangement: NowPlayingArrangement?, hasVerticalFold: @autoclosure () -> Bool) {
        switch arrangement {
        case .tabletop?: self = .tabletop
        case .split(let canSplit)? where canSplit && hasVerticalFold(): self = .book
        default: self = .flat
        }
    }
}

extension NowPlayingArrangement {
    /// 用的是哪一种排法，不带折痕坐标：折痕的位置随角度微调时不算换构图。
    enum Kind: Equatable {
        case split(canSplit: Bool)
        case tabletop
    }

    var kind: Kind {
        switch self {
        case .split(let canSplit): .split(canSplit: canSplit)
        case .tabletop: .tabletop
        }
    }
}

/// 桌面半折版面的几何：画布、折痕上下沿与四周安全区。
struct NowPlayingTabletopGeometry {
    var size: CGSize
    var foldMinY: CGFloat
    var foldMaxY: CGFloat
    var topSafeArea: CGFloat
    var bottomSafeArea: CGFloat
    var leading: CGFloat
    var trailing: CGFloat

    /// 去掉两侧安全区以后的宽度。
    var contentWidth: CGFloat { max(0, size.width - leading - trailing) }
    /// 上半屏把手那一行（上安全区 + 6 + 5 + 10）以下到折痕的高度。
    var topContentHeight: CGFloat { max(0, foldMinY - topSafeArea - 21) }
    /// 交给 `TabletopColumnsPolicy.topHalf` 的高度：再扣下沿留白与一点余量，同原来的取法。
    var topHalfHeight: Double { Double(foldMinY - topSafeArea - 44) }
    /// 下半屏的高度。
    var bottomHeight: CGFloat { max(0, size.height - foldMaxY) }
}

extension TabletopPanePolicy.BottomHalf {
    func needsOpenButton(spoken: SpokenWordResolvedControls?, music: NowPlayingControlLayout) -> Bool {
        let hasShortcut = if let spoken {
            spoken.tiles.contains(.contents) || spoken.placedActions.contains(.contents)
        } else {
            music.placedActions.contains(.queue)
        }
        return TabletopPanePolicy.needsOpenButton(self, hasShortcut: hasShortcut)
    }
}

/// 竖栏与副栏页签共用的开合键。读屏除了名称还要能分辨当前是否已展开。
struct PlayerPaneToggle: View {
    let isShowing: Bool
    let appearance: NowPlayingAppearance
    var size: CGFloat = 44
    /// 排在竖栏那一列里：和上下几颗半粗的图标(`NowPlayingBarColumnIcon`)一样大、一样粗、一样深。
    var inToolColumn = false
    let action: () -> Void

    static func glyph(
        isShowing: Bool, appearance: NowPlayingAppearance, size: CGFloat = 44, inToolColumn: Bool = false
    ) -> some View {
        let width = inToolColumn ? size * 0.47 : min(19, size * 0.46)
        let stroke = width * (inToolColumn ? 0.115 : 0.075)
        // 边框、竖线和箭头先拼成一整个形状再上色：颜色是半透明的，一笔一笔叠着画，交界处会深一块。
        return Rectangle()
            .fill(inToolColumn ? NowPlayingBarColumnIcon.ink(appearance) : appearance.secondary)
            .frame(width: size, height: size)
            .mask {
                RoundedRectangle(cornerRadius: width * 0.16, style: .continuous)
                    .strokeBorder(lineWidth: stroke)
                    .frame(width: width, height: width * (inToolColumn ? 0.8 : 0.76))
                    .overlay(alignment: .trailing) {
                        Rectangle().frame(width: stroke).padding(.trailing, width * 0.29)
                    }
                    .overlay {
                        Image(systemName: isShowing ? "chevron.forward" : "chevron.backward")
                            .font(.system(size: width * 0.44, weight: inToolColumn ? .bold : .medium))
                            .padding(.trailing, width * 0.29)
                    }
            }
            .contentShape(Rectangle())
            .accessibilityHidden(true)
    }

    var body: some View {
        Button(action: action) {
            Self.glyph(isShowing: isShowing, appearance: appearance, size: size, inToolColumn: inToolColumn)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("sidebar_toggle"))
        .accessibilityValue(Text(isShowing ? "a11y_value_on" : "a11y_value_off"))
        .accessibilityIdentifier("player.pane.toggle")
    }
}

/// iPhone Duo 桌面半折时的播放页版面（`NowPlayingView.playerArrangement` 的 `.tabletop`）：上半屏立着、离人远，
/// 放看的；下半屏平放、手够得着，放控件和可以收起的副栏（`TabletopPanePolicy`）。
///
/// 这里只管几块怎么摆、副栏怎么开合、折叠动效的影子与姿态；封面、歌词、控件、副栏里放什么由播放页交进来。
/// 音乐、播客的封面是槽位，由播放页的常驻封面层按锚点画（姿态也加在那一层）；MV 画面、书封、台标在这里画，
/// 姿态在这里加（`drawsNear`）。封面静止时「站在折痕上」（`TabletopColumnsPolicy.standingInset`）。
struct NowPlayingTabletopLayout<Near: View, TextColumn: View, Controls: View, Pane: View>: View {
    let geometry: NowPlayingTabletopGeometry
    /// 上半屏那一块（封面、MV 画面、台标）多大。
    let nearSize: CGSize
    /// 上半屏右边歌词（文字稿）那一栏多宽；nil 是封面居中、没有这一栏。
    let textColumnWidth: CGFloat?
    /// 上半屏整幅是歌词（文字稿），封面暂时不在。
    let showsFullText: Bool
    /// 上半屏那一块在这里画、姿态在这里加；音乐、播客封面是槽位，为假。
    let drawsNear: Bool
    let bottom: TabletopPanePolicy.BottomHalf
    let appearance: NowPlayingAppearance
    let motion: NowPlayingFoldMotion
    let onTogglePane: () -> Void
    /// 开合键在不在交给播放页（队列键、评论键据此开合副栏还是弹面板）。
    let onPaneOfferChange: (Bool) -> Void
    var style: DuoMusicStyle = .standard
    var dock: AnyView? = nil
    var gallery: AnyView? = nil
    @ViewBuilder let near: () -> Near
    @ViewBuilder let textColumn: () -> TextColumn
    @ViewBuilder let controls: (CGFloat) -> Controls
    @ViewBuilder let pane: () -> Pane

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let standing = TabletopColumnsPolicy.standingInset(
            contentHeight: Double(geometry.topContentHeight), side: Double(nearSize.height)
        ).map { CGFloat($0) }
        VStack(spacing: 0) {
            Group {
                if style == .cinema && !showsFullText {
                    DuoCinemaStage(height: geometry.foldMinY, top: geometry.topSafeArea, showsLyrics: textColumnWidth != nil,
                                   artwork: near, lyrics: textColumn)
                } else {
                    topHalf(standing: standing)
                }
            }
            .frame(height: max(0, geometry.foldMinY))
            Color.clear
                .frame(height: max(0, geometry.foldMaxY - geometry.foldMinY))
            bottomHalf
            if let dock {
                dock.padding(.leading, geometry.leading).padding(.trailing, geometry.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: bottom.showsToggle, initial: true) { _, offered in onPaneOfferChange(offered) }
        .onDisappear { onPaneOfferChange(false) }
    }

    // MARK: 上半屏（看的）

    private func topHalf(standing: CGFloat?) -> some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(appearance.tertiary)
                .frame(width: 48, height: 5)
                .playerGrabberVisibility()
                .padding(.top, geometry.topSafeArea + 6)
                .padding(.bottom, 10)
                .pmLayoutSwitchFade()
            ZStack {
                if showsFullText {
                    textColumn()
                        .padding(.horizontal, 24)
                        .padding(.bottom, 12)
                        .pmLayoutSwitchFade()
                        .transition(.opacity)
                } else {
                    // 封面始终是这一排的第一个，歌词那一栏进出时封面只是挪位置、改大小，不换视图。
                    // 站在折痕上时整排贴底，封面底边离折痕 `artworkStandGap`；放不下时居中。
                    HStack(alignment: standing == nil ? .center : .bottom, spacing: CGFloat(TabletopColumnsPolicy.columnGap)) {
                        nearBlock
                            .padding(.bottom, standing ?? 0)
                        if let textColumnWidth {
                            textColumn()
                                .frame(width: textColumnWidth)
                                .padding(.bottom, standing ?? 12)
                                .modifier(NowPlayingFoldPose(motion: motion, role: .lyrics))
                                .pmLayoutSwitchFade()
                                .transition(.opacity)
                        }
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: textColumnWidth != nil)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: standing == nil ? .center : .bottom)
        }
        .padding(.leading, geometry.leading)
        .padding(.trailing, geometry.trailing)
    }

    @ViewBuilder
    private var nearBlock: some View {
        if drawsNear {
            near().modifier(NowPlayingFoldPose(motion: motion))
        } else {
            near()
        }
    }

    // MARK: 下半屏（点的）

    private var bottomHalf: some View {
        let horizontal: CGFloat = bottom.showsPane && gallery == nil ? 24 : 36
        return VStack(spacing: 0) {
            if let gallery {
                controls(horizontal).fixedSize(horizontal: false, vertical: true)
                gallery
            } else {
                columns(horizontal)
            }
        }
        .frame(maxHeight: .infinity)
        .background(alignment: .topLeading) { foldShadow }
        .padding(.leading, geometry.leading)
        .padding(.trailing, geometry.trailing)
    }

    private func columns(_ horizontal: CGFloat) -> some View {
        HStack(spacing: 0) {
            controls(horizontal)
                .frame(width: bottom.showsPane ? CGFloat(bottom.controlsWidth) : nil)
                .frame(maxHeight: .infinity)
            if let paneWidth = bottom.paneWidth {
                pane()
                    .overlay(alignment: .topTrailing) {
                        if dock == nil {
                            PlayerPaneToggle(isShowing: true, appearance: appearance, action: onTogglePane)
                                .padding(.top, 8)
                                .padding(.trailing, 12)
                        }
                    }
                    .frame(width: CGFloat(paneWidth))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.bottom, dock == nil ? geometry.bottomSafeArea : 0)
                    .overlay(alignment: .leading) {
                        // 两栏之间一道很淡的分隔，和分栏的右栏一样。
                        Rectangle()
                            .fill(appearance.divider)
                            .frame(width: 1)
                            .padding(.vertical, 24)
                    }
                    .pmLayoutSwitchFade()
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    /// 折下去、展开途中封面投在下半屏顶端的影子，横在上半屏那一块正下方；停稳后看不见。
    @ViewBuilder
    private var foldShadow: some View {
        if style != .cinema, !showsFullText, nearSize.width > 0 {
            let width = nearSize.width * CGFloat(TabletopFoldMotionPolicy.shadowWidthFraction)
            let centerX = textColumnWidth == nil
                ? geometry.contentWidth / 2
                : CGFloat(TabletopColumnsPolicy.outerPadding) + nearSize.width / 2
            NowPlayingFoldShadow(motion: motion, width: width)
                .offset(x: centerX - width / 2, y: CGFloat(TabletopFoldMotionPolicy.shadowGap))
        }
    }
}

/// 横屏控件列与封面上下对齐。手机把余量留在歌名下，Duo 内屏把它分散在各组控件之间。
struct NowPlayingEdgeAlignedColumn: Layout {
    var minimumHeight: CGFloat
    var distributesSpace = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) }
        let natural = sizes.reduce(0) { $0 + $1.height }
        return CGSize(
            width: proposal.width ?? sizes.map(\.width).max() ?? 0,
            height: max(minimumHeight, natural)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = ProposedViewSize(width: bounds.width, height: nil)
        let heights = subviews.map { $0.sizeThatFits(width).height }
        let slack = max(0, bounds.height - heights.reduce(0, +))
        let gap = distributesSpace ? slack / CGFloat(max(1, heights.count - 1)) : 0
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let height = heights[index]
            subview.place(at: CGPoint(x: bounds.minX, y: y),
                          proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height + (index == 0 && !distributesSpace ? slack : gap)
        }
    }
}

/// 播放页最下面那一排:按 `NowPlayingBarMetrics` 把几颗键排开 —— 一颗在正中,两颗分在两头(或一中一右),
/// 三颗以上平均铺开,两头留白随颗数收窄。音乐底栏、iPad 横屏左栏底排与编辑页的预览共用,预览和真页面排得一样。
/// 各颗以自己的大小居中摆在算好的位置上,一排的高度取最高那颗(至少 `minimumHeight`)。
struct NowPlayingBarRowLayout: Layout {
    var preferredInset: CGFloat = CGFloat(NowPlayingBarMetrics.preferredInset)
    var pair: NowPlayingBarMetrics.PairArrangement = .ends
    var minimumHeight: CGFloat = 44

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let height = max(minimumHeight, sizes.map(\.height).max() ?? 0)
        if let width = proposal.width, width.isFinite {
            return CGSize(width: width, height: height)
        }
        let content = sizes.map(\.width).reduce(0, +)
            + CGFloat(max(0, sizes.count - 1)) * CGFloat(NowPlayingBarMetrics.minimumGap)
        return CGSize(width: content + preferredInset * 2, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let centers = NowPlayingBarMetrics.centers(
            count: subviews.count,
            width: Double(bounds.width),
            preferredInset: Double(preferredInset),
            pair: pair
        )
        for (subview, center) in zip(subviews, centers) {
            subview.place(
                at: CGPoint(x: bounds.minX + CGFloat(center), y: bounds.midY),
                anchor: .center,
                proposal: .unspecified
            )
        }
    }
}

extension EnvironmentValues {
    @Entry var duoMusicStyle: DuoMusicStyle = .standard
}

extension DuoMusicStyle {
    func scheme(_ original: ColorScheme) -> ColorScheme {
        self == .cinema || self == .gallery ? .dark : original
    }

    func artwork(_ original: String) -> String {
        switch self {
        case .standard: original
        case .vinyl, .gallery: NowPlayingArtworkStyle.card.rawValue
        case .cinema: NowPlayingArtworkStyle.fullBleed.rawValue
        }
    }

    var highlight: Color {
        switch self {
        case .gallery: Color(red: 0.68, green: 0.94, blue: 0.85)
        case .vinyl: Color(red: 0.78, green: 0.31, blue: 0.12)
        case .cinema: Color(red: 1, green: 0.77, blue: 0.80)
        case .standard: .primary
        }
    }
}

/// 保留播放页本来的取色和律动，只在默认色场上补一层色调。自选图片和可视化不叠色。
struct DuoMusicWash: View {
    let style: DuoMusicStyle
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if style != .standard && PlayerBackdropSettingsStore.shared.effectiveSource(for: .music) == .coverAmbient {
            let dark = scheme == .dark
            let colors: [Color] = switch style {
            case .gallery: [Color(red: 0.02, green: 0.29, blue: 0.34), Color(red: 0, green: 0.11, blue: 0.17)]
            case .cinema: [Color(red: 0.36, green: 0.18, blue: 0.38), Color(red: 0.16, green: 0.055, blue: 0.12)]
            case .vinyl: dark ? [.brown, Color(red: 0.12, green: 0.08, blue: 0.05)] : [.orange, Color(red: 1, green: 0.9, blue: 0.79)]
            case .standard: [.clear]
            }
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                .opacity(dark ? 0.53 : 0.22)
                .allowsHitTesting(false)
        }
    }
}

/// 封套沿用常驻封面层的锚点，黑胶单独旋转，封面上的轻点与滑动仍交给播放器。
struct DuoRecordSleeve: ViewModifier {
    let style: DuoMusicStyle
    let width: CGFloat
    var isPlaying = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.playerSurfaceIsAwake) private var awake

    func body(content: Content) -> some View {
        if style == .vinyl {
            let diameter = CGFloat(style.jacketSide(in: Double(width))) * 0.95
            content.frame(width: width, alignment: .leading)
                .background(alignment: .trailing) {
                    ImmersiveVinylRecord(
                        palette: .init(primary: .brown, secondary: .black),
                        isSpinning: isPlaying && awake && scenePhase == .active,
                        reduceMotion: reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled,
                        diameter: diameter, spinPeriod: 12, face: nil
                    ) { _ in style.highlight }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

struct DuoMusicArtwork: View {
    @Environment(AudioPlayerService.self) private var player
    let side: CGFloat
    var animated = false
    var corner: CGFloat = 0

    var body: some View {
        let song = player.currentSong
        CachedArtworkView(
            coverRef: song?.coverArtFileName, songID: song?.id,
            size: side, cornerRadius: corner, sourceID: song?.sourceID,
            filePath: song?.filePath, fileFormat: song?.fileFormat,
            presentationRole: animated ? .animatedHero : .staticFirstFrame,
            animationRequiresPlayback: true, isPlaying: player.isPlaying,
            isAnimationVisible: animated, loadsHighResolution: animated,
            fillsProposedSize: true, revisionToken: player.coverRevision
        )
        .artworkCrossfade()
        .accessibilityHidden(true)
    }
}

struct DuoCinemaStage<Artwork: View, Lyrics: View>: View {
    let height: CGFloat
    let top: CGFloat
    let showsLyrics: Bool
    @ViewBuilder let artwork: () -> Artwork
    @ViewBuilder let lyrics: () -> Lyrics
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack(alignment: .bottom) {
            artwork()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.66), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
            if showsLyrics {
                LinearGradient(colors: [.clear, .black.opacity(contrast == .increased ? 0.8 : 0.6), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: height * 0.7)
                    .allowsHitTesting(false)
                lyrics()
                    .frame(height: min(height * 0.48, max(0, height - top - 28)))
                    .padding(.horizontal, 26)
                    .padding(.bottom, 8)
                    .shadow(color: .black.opacity(0.4), radius: 5, y: 1)
            }
        }
        .frame(height: height)
        .overlay(alignment: .top) {
            Capsule().fill(.white.opacity(0.55)).frame(width: 48, height: 5)
                .playerGrabberVisibility().padding(.top, top + 6)
                .allowsHitTesting(false)
        }
        .clipped()
    }
}

#if os(iOS)
struct DuoMusicDock<Icon: View>: View {
    let actions: [NowPlayingControlAction]
    let active: NowPlayingSidePaneTab?
    let fallback: Bool
    let appearance: NowPlayingAppearance
    let toggle: () -> Void
    @ViewBuilder let icon: (Int, NowPlayingControlAction) -> Icon
    @Environment(\.duoMusicStyle) private var style
    @Environment(\.dynamicTypeSize) private var dynamicType

    private func title(_ action: NowPlayingControlAction) -> LocalizedStringKey {
        switch action {
        case .queue: "queue"
        case .comments: "comments_title"
        default: action.editorTitleKey
        }
    }

    private func selected(_ action: NowPlayingControlAction) -> Bool {
        (action == .queue && active == .queue) || (action == .comments && active == .comments)
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(actions.indices, id: \.self) { index in
                let action = actions[index]
                item(title(action), selected: selected(action)) { icon(index, action) }
            }
            if fallback {
                item("queue", selected: active != nil) {
                    Button(action: toggle) {
                        Image(systemName: "list.bullet").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("a11y_queue"))
                    .accessibilityValue(Text(active == nil ? "a11y_value_off" : "a11y_value_on"))
                    .accessibilityIdentifier("player.pane.toggle")
                }
            }
        }
        .font(.title3)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .overlay(alignment: .top) { Rectangle().fill(appearance.divider).frame(height: 0.5) }
    }

    private func item<Control: View>(_ title: LocalizedStringKey, selected: Bool,
                                     @ViewBuilder control: () -> Control) -> some View {
        VStack(spacing: -3) {
            control()
            if !dynamicType.isAccessibilitySize {
                Text(title).font(.caption.weight(selected ? .semibold : .regular))
                    .lineLimit(1).minimumScaleFactor(0.72)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .foregroundStyle(selected ? style.highlight : appearance.secondary)
        .frame(maxWidth: .infinity)
    }
}
#endif
