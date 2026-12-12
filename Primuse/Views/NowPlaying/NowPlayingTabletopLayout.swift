import PrimuseKit
import SwiftUI

/// 内屏的折叠姿态（由系统报的折痕看出来）：摊平、书本半折（竖折痕）、桌面半折（横折痕）。
/// 键怎么开合副栏要看它：书本半折沿折痕强制分栏，右栏不能收；桌面半折的副栏在下半屏右边。
enum NowPlayingFoldPosture: Equatable {
    case flat
    case book
    case tabletop

    init(arrangement: NowPlayingArrangement?, hasVerticalFold: Bool) {
        switch arrangement {
        case .tabletop?: self = .tabletop
        case .split(let canSplit)? where canSplit && hasVerticalFold: self = .book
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

/// 下半屏控件那一栏两侧留多少：副栏在时收一档，一行键和手机竖屏一样宽；歌名那一行右边另外让出开合键的位置。
struct NowPlayingTabletopControlsInsets {
    var horizontal: CGFloat
    var headerTrailing: CGFloat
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
    let accent: Color
    let motion: NowPlayingFoldMotion
    let onTogglePane: () -> Void
    /// 开合键在不在交给播放页（队列键、评论键据此开合副栏还是弹面板）。
    let onPaneOfferChange: (Bool) -> Void
    @ViewBuilder let near: () -> Near
    @ViewBuilder let textColumn: () -> TextColumn
    /// 参数是控件那一栏两侧的留白：副栏收着时歌名那一行右端让出开合键的位置。
    @ViewBuilder let controls: (NowPlayingTabletopControlsInsets) -> Controls
    @ViewBuilder let pane: () -> Pane

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 开合键离下半屏右上角多远、多大。
    static var toggleSide: CGFloat { 44 }
    static var toggleInset: CGFloat { 12 }
    static var toggleTop: CGFloat { 8 }

    var body: some View {
        let standing = TabletopColumnsPolicy.standingInset(
            contentHeight: Double(geometry.topContentHeight), side: Double(nearSize.height)
        ).map { CGFloat($0) }
        VStack(spacing: 0) {
            topHalf(standing: standing)
                .frame(height: max(0, geometry.foldMinY))
            Color.clear
                .frame(height: max(0, geometry.foldMaxY - geometry.foldMinY))
            bottomHalf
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
        let horizontal: CGFloat = bottom.showsPane ? 24 : 36
        let clearance = bottom.showsToggle && !bottom.showsPane
            ? max(0, Self.toggleSide + Self.toggleInset - horizontal)
            : 0
        return HStack(spacing: 0) {
            controls(NowPlayingTabletopControlsInsets(horizontal: horizontal, headerTrailing: horizontal + clearance))
                .frame(width: bottom.showsPane ? CGFloat(bottom.controlsWidth) : nil)
                .frame(maxHeight: .infinity)
            if let paneWidth = bottom.paneWidth {
                pane()
                    .frame(width: CGFloat(paneWidth))
                    .frame(maxHeight: .infinity)
                    .padding(.bottom, geometry.bottomSafeArea)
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
        .frame(maxHeight: .infinity)
        .background(alignment: .topLeading) { foldShadow }
        .overlay(alignment: .topTrailing) {
            if bottom.showsToggle { paneToggle }
        }
        .padding(.leading, geometry.leading)
        .padding(.trailing, geometry.trailing)
    }

    /// 副栏的开合键：固定在下半屏右上角，不属于副栏，收起以后原位还在。副栏开着时正好落在它那一排页签右端让出的位置上。
    private var paneToggle: some View {
        Button(action: onTogglePane) {
            Image(systemName: "sidebar.trailing")
                .font(.body.weight(.semibold))
                .foregroundStyle(bottom.showsPane ? accent : appearance.secondary)
                .frame(width: Self.toggleSide, height: Self.toggleSide)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("sidebar_toggle"))
        .accessibilityAddTraits(bottom.showsPane ? .isSelected : [])
        .padding(.top, Self.toggleTop)
        .padding(.trailing, Self.toggleInset)
        .pmLayoutSwitchFade()
    }

    /// 折下去、展开途中封面投在下半屏顶端的影子，横在上半屏那一块正下方；停稳后看不见。
    @ViewBuilder
    private var foldShadow: some View {
        if !showsFullText, nearSize.width > 0 {
            let width = nearSize.width * CGFloat(TabletopFoldMotionPolicy.shadowWidthFraction)
            let centerX = textColumnWidth == nil
                ? geometry.contentWidth / 2
                : CGFloat(TabletopColumnsPolicy.outerPadding) + nearSize.width / 2
            NowPlayingFoldShadow(motion: motion, width: width)
                .offset(x: centerX - width / 2, y: CGFloat(TabletopFoldMotionPolicy.shadowGap))
        }
    }
}
