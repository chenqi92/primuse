import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 沉浸式详情页头部要消费的安全区尺寸。
///
/// 横屏时左右安全区不一定相等（刘海机横放、折叠屏外屏都可能只有一侧被切），
/// 所以两侧分开给值，头部按侧各自消费，不要拿其中一个当两边用。
/// macOS 侧只会拿到全零。
struct ImmersiveLibraryDetailInsets: Equatable {
    var top: CGFloat = 0
    var leading: CGFloat = 0
    var trailing: CGFloat = 0
}

#if os(iOS)
/// 详情页那层随封面变化的整页底色。
///
/// 封面主色不能直接铺满一页：饱和度高的封面会刺眼，亮封面上白字会糊。怎么压深由
/// `LibraryDetailTintPolicy` 定(规则在 PrimuseKit 里，有测试)，这里绘制经典渐变或
/// 封面调色板组成的 Mesh。头图、列表、页尾共用一层背景，页面才是一整块，而不是彩色头顶
/// 着一块灰底。
struct LibraryDetailTintStyle: Equatable {
    var top: Color
    var bottom: Color
    var meshColors: [Color] = []

    @ViewBuilder
    var background: some View {
        if meshColors.count == 9 {
            MeshGradient(
                width: 3,
                height: 3,
                points: MeshBackdropPalettePolicy.points(phase: 0, amplitude: 0),
                colors: meshColors,
                smoothsColors: false
            )
        } else {
            gradient
        }
    }

    /// 上半屏保持头图收尾的那个颜色, 过了头图才慢慢变深 —— 否则头图末端与页面底色
    /// 在接缝处差着一截, 反而多出一条边。
    var gradient: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: top, location: 0),
                .init(color: top, location: 0.42),
                .init(color: bottom, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// 取不到封面色时的中性底。取色是异步的，颜色到位之前也先用它。
    static func neutral(colorScheme: ColorScheme) -> LibraryDetailTintStyle {
        style(LibraryDetailTintPolicy.neutralTint(appearance: appearance(for: colorScheme)))
    }

    /// - Parameter artworkColor: `CoverTintProvider` 取到的封面主色。
    static func artwork(_ artworkColor: Color?, colorScheme: ColorScheme) -> LibraryDetailTintStyle {
        guard let artworkColor, let components = artworkColor.hsbComponents else {
            return neutral(colorScheme: colorScheme)
        }
        return style(LibraryDetailTintPolicy.tint(
            hue: components.hue,
            saturation: components.saturation,
            brightness: components.brightness,
            appearance: appearance(for: colorScheme)
        ))
    }

    static func artworkBackground(
        _ artworkColor: Color?,
        palette: [LiquidBackdropColor] = [],
        ambientStyle: PlayerAmbientStyle = .classic,
        colorScheme: ColorScheme
    ) -> LibraryDetailTintStyle {
        guard let components = artworkColor?.hsbComponents else { return neutral(colorScheme: colorScheme) }
        var result = style(LibraryDetailTintPolicy.backgroundTint(
            hue: components.hue, saturation: components.saturation, brightness: components.brightness
        ))
        if ambientStyle == .mesh, !palette.isEmpty {
            result.meshColors = MeshBackdropPalettePolicy.colors(for: palette).enumerated().map { index, color in
                let source = Color(.sRGB, red: color.red, green: color.green, blue: color.blue)
                guard let hsb = source.hsbComponents else { return result.top }
                let tint = LibraryDetailTintPolicy.backgroundTint(
                    hue: hsb.hue, saturation: hsb.saturation, brightness: hsb.brightness
                )
                // 与经典背景一样保留底部压暗；每个顶点都先满足白字对比度。
                return Self.color(index >= 6 ? tint.bottom : tint.top)
            }
        }
        return result
    }

    private static func appearance(
        for colorScheme: ColorScheme
    ) -> LibraryDetailTintPolicy.Appearance {
        colorScheme == .dark ? .dark : .light
    }

    private static func style(_ tint: LibraryDetailTint) -> LibraryDetailTintStyle {
        LibraryDetailTintStyle(top: color(tint.top), bottom: color(tint.bottom))
    }

    private static func color(_ stop: LibraryDetailTintStop) -> Color {
        Color(hue: stop.hue, saturation: stop.saturation, brightness: stop.brightness)
    }
}

extension Color {
    /// 取色服务给出的是 `Color`，而压深规则要的是 HSB 三个分量。
    fileprivate var hsbComponents: (hue: Double, saturation: Double, brightness: Double)? {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard UIColor(self).getHue(
            &hue,
            saturation: &saturation,
            brightness: &brightness,
            alpha: &alpha
        ) else { return nil }
        return (Double(hue), Double(saturation), Double(brightness))
    }
}

private struct LibraryDetailTintEnvironmentKey: EnvironmentKey {
    static let defaultValue: LibraryDetailTintStyle? = nil
}

extension EnvironmentValues {
    /// 当前详情页的底色。头图、内容块、行分隔线都按它决定自己画多透。
    var libraryDetailTint: LibraryDetailTintStyle? {
        get { self[LibraryDetailTintEnvironmentKey.self] }
        set { self[LibraryDetailTintEnvironmentKey.self] = newValue }
    }
}

/// 把某首歌的封面主色接成整页底色。
///
/// 代表封面这首歌由页面自己挑(专辑用专辑封面那首、风格用第一首
/// 代表曲)。取色是后台异步做的，所以先给中性底，色到了再淡入 —— 页面结构不跳动。
private struct LibraryDetailTintModifier: ViewModifier {
    let song: Song?

    @Environment(CoverTintProvider.self) private var coverTints
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppThemePreferences.detailTintSourceKey)
    private var tintSourceRawValue = BackdropColorSource.defaultValue.rawValue
    @AppStorage(AppThemePreferences.detailCustomColorHexKey)
    private var customColorHex = AppThemePreferences.defaultCustomBackdropHex

    /// 设置里选了自定义颜色时用它,压深、对比度保护照取封面色的规则。
    private var customColor: Color? {
        AppThemePreferences.detailCustomColor(source: tintSourceRawValue, hex: customColorHex)
    }

    private var style: LibraryDetailTintStyle {
        .artwork(customColor ?? song.flatMap { coverTints.tint(forSongID: $0.id) }, colorScheme: colorScheme)
    }

    func body(content: Content) -> some View {
        let resolved = style
        content
            .environment(\.libraryDetailTint, resolved)
            .pmAnimation(.ambient, value: resolved)
            .task(id: customColor == nil ? song?.id : nil) {
                guard customColor == nil, let song else { return }
                coverTints.prepare([song])
            }
            // 这两页都能就地换封面，换完要立刻改底色，不能等下次进页面。
            .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
                coverTints.invalidateArtwork(from: note)
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
                coverTints.invalidateArtwork(from: note)
            }
    }
}

extension View {
    /// 详情页整页底色，取自这首歌的封面；设置里选了自定义颜色时用那个颜色。
    func libraryDetailTint(from song: Song?) -> some View {
        modifier(LibraryDetailTintModifier(song: song))
    }

    /// 详情页里内容块的衬底。染了色的页面上用半透明白，让底色透上来；这样列表看着
    /// 是浮在页面上的一层，而不是另一块拼上去的白卡片。
    @ViewBuilder
    func libraryDetailSection(
        tint: LibraryDetailTintStyle?,
        cornerRadius: CGFloat = 16
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if tint == nil {
            background(Color(uiColor: .secondarySystemBackground), in: shape)
                .overlay { shape.stroke(.primary.opacity(0.06), lineWidth: 0.5) }
        } else {
            background(.white.opacity(0.09), in: shape)
                .overlay { shape.stroke(.white.opacity(0.12), lineWidth: 0.5) }
        }
    }
}

struct ImmersiveLibraryDetailScrollView<Header: View, Content: View>: View {
    private let header: (ImmersiveLibraryDetailInsets) -> Header
    private let content: Content

    @Environment(\.libraryDetailTint) private var tint
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.libraryDetailUnderlyingColorScheme) private var outerUnderlyingColorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.pmIsPhoneIdiom) private var isPhoneIdiomEnvironment
    /// iPhone Duo 竖栏在尾侧时：正文尾侧的那一段换成安全区留白垫回来。曲目行、按钮照样停在竖栏左侧，
    /// 横滑的一排（更多来自、相似艺人）像在普通页面上一样顺着滚动方向伸进竖栏、在屏幕边上露出下一张。
    /// 竖栏在前沿（外屏横握）时和没有竖栏一样直接垫回来。
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    /// 单栏 ⇄ 两栏时头图(封面、标题、操作行)从旧位置滑到新位置。
    @Namespace private var layoutNamespace
    @State private var headerSwitch = LibraryDetailHeaderSwitch()

    init(
        @ViewBuilder header: @escaping (ImmersiveLibraryDetailInsets) -> Header,
        @ViewBuilder content: () -> Content
    ) {
        self.header = header
        self.content = content()
    }

    var body: some View {
        GeometryReader { geometry in
            let safeArea = geometry.safeAreaInsets
            let insets = ImmersiveLibraryDetailInsets(
                top: safeArea.top,
                leading: safeArea.leading,
                trailing: safeArea.trailing
            )
            // 头图要铺满整幅屏幕, 正文不能钻到灵动岛和圆角下面。所以整页在这里
            // 连左右安全区一起出血, 正文再把左右安全区按侧加回来 —— 头部自己
            // 拿 insets 消费, 底图就是唯一铺到边的那一层。
            let pageWidth = geometry.size.width + safeArea.leading + safeArea.trailing
            let usesTwoColumns = LibraryDetailWideCanvas.usesTwoColumns(
                isPhoneIdiom: isPhoneIdiomEnvironment,
                horizontalSizeClass: horizontalSizeClass,
                heightClass: heightClass,
                size: CGSize(width: pageWidth, height: geometry.size.height + safeArea.top + safeArea.bottom)
            )
            Group {
            if usesTwoColumns {
                twoColumnPage(safeArea: safeArea, pageWidth: pageWidth)
            } else {
            ScrollView {
                VStack(spacing: 0) {
                    header(insets)
                        .libraryDetailMatchedHeader()
                        .libraryDetailSingleHeaderSwitch(headerSwitch)
                    content
                        .padding(.leading, safeArea.leading)
                        .padding(.trailing, verticalBarEdge == .trailing ? 0 : safeArea.trailing)
                        .safeAreaPadding(.trailing, verticalBarEdge == .trailing ? safeArea.trailing : 0)
                        .pmLayoutSwitchFade()
                }
                // Horizontal artwork shelves must not determine the page width.
                .frame(width: pageWidth)
                // 底色是深的, 页面里的语义色(主/次文字、分隔线、行高亮)就得按深色外观
                // 取值 —— 否则浅色模式下会是黑字压在深底上。
                .environment(\.colorScheme, tint == nil ? colorScheme : .dark)
                // 正文里弹出的页面要换回 App 本来的外观,见 `libraryDetailPresentationReset()`。
                .environment(\.libraryDetailUnderlyingColorScheme, underlyingColorScheme)
                // 链接和图标按钮改用白色: 主题色来自正在播放的那首歌, 跟本页底色撞色
                // 的概率不低。
                .tint(tint == nil ? nil : Color.white)
            }
            .ignoresSafeArea(.container, edges: [.top, .horizontal])
            .pmVerticalBarScrollEdge()
            .transition(PMLayoutSwitchTransition())
            }
            }
            // 头图挂到同一个命名空间上(只在 iPhone 上：外屏展开到内屏时单栏的头图也要滑过去)。
            // iPad 为 nil，头图原样不动。
            .environment(
                \.libraryDetailLayoutNamespace,
                LibraryDetailWideCanvas.isPhoneCanvas(isPhoneIdiomEnvironment) ? layoutNamespace : nil
            )
            // iPhone Duo 开合时单栏 ⇄ 两栏换构图：头图滑到新位置，曲目等其余内容淡入。
            .pmLayoutSwitchAnimation(usesTwoColumns)
            .libraryDetailTracksHeaderSwitch(usesTwoColumns, state: $headerSwitch)
        }
        .background {
            if let tint {
                tint.background.ignoresSafeArea()
            } else {
                Color(.systemGroupedBackground).ignoresSafeArea()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    /// iPhone 上常规宽度的横屏画布（iPhone Duo 内屏横握）：头图（封面、标题、操作行）在左栏，
    /// 曲目与其余内容在右栏，两栏各自滚动。头图按左栏那么宽排，和外屏上看到的是同一副；
    /// 列表不再横跨整块内屏、跨过中间的折痕。
    private func twoColumnPage(safeArea: EdgeInsets, pageWidth: CGFloat) -> some View {
        let leadingWidth = LibraryDetailWideCanvas.leadingColumnWidth(pageWidth: pageWidth, safeArea: safeArea)
        let trailingWidth = max(0, pageWidth - leadingWidth)
        return HStack(alignment: .top, spacing: 0) {
            ScrollView {
                header(ImmersiveLibraryDetailInsets(
                    top: safeArea.top,
                    leading: safeArea.leading,
                    trailing: 0
                ))
                .libraryDetailMatchedHeader()
                .frame(width: leadingWidth)
                .environment(\.libraryDetailActionsAdapt, true)
            }
            .scrollIndicators(.hidden)
            .frame(width: leadingWidth)

            ScrollView {
                content
                    .padding(.top, safeArea.top + 16)
                    .padding(.trailing, verticalBarEdge == .trailing ? 0 : safeArea.trailing)
                    .safeAreaPadding(.trailing, verticalBarEdge == .trailing ? safeArea.trailing : 0)
                    .frame(width: trailingWidth)
            }
            .frame(width: trailingWidth)
            .pmVerticalBarScrollEdge()
            .pmLayoutSwitchFade()
        }
        .environment(\.colorScheme, tint == nil ? colorScheme : .dark)
        .environment(\.libraryDetailUnderlyingColorScheme, underlyingColorScheme)
        .tint(tint == nil ? nil : Color.white)
        .ignoresSafeArea(.container, edges: [.top, .horizontal])
        .transition(PMLayoutSwitchTransition())
    }

    /// 正文被强制成深色时 App 本来的外观;没染色时正文不改外观,沿用外层记下的值。
    private var underlyingColorScheme: ColorScheme? {
        tint == nil ? outerUnderlyingColorScheme : (outerUnderlyingColorScheme ?? colorScheme)
    }
}
#endif

#if os(iOS)
/// 详情页什么时候排成两栏：iPhone（含 iPhone Duo）上常规宽度、非紧凑高度、横向且足够宽的画布，
/// 也就是 Duo 内屏横握。iPad 有自己的侧边栏版式，普通 iPhone 横竖屏都是紧凑的一边，都不走这里。
enum LibraryDetailWideCanvas {
    @MainActor
    static func usesTwoColumns(
        isPhoneIdiom: Bool,
        horizontalSizeClass: UserInterfaceSizeClass?,
        heightClass: PMHeightClass,
        size: CGSize
    ) -> Bool {
        WideCanvasColumnsPolicy.usesTwoColumns(
            isPhone: isPhoneCanvas(isPhoneIdiom),
            isRegularWidth: horizontalSizeClass == .regular,
            isCompactHeight: heightClass.isCompact,
            width: Double(size.width),
            height: Double(size.height)
        )
    }

    /// 这块画布有没有可能分两栏：没有可能时调用方连尺寸都不必量，普通 iPhone 的视图树原样不动。
    @MainActor
    static func mayUseTwoColumns(
        isPhoneIdiom: Bool,
        horizontalSizeClass: UserInterfaceSizeClass?,
        heightClass: PMHeightClass
    ) -> Bool {
        isPhoneCanvas(isPhoneIdiom)
            && horizontalSizeClass == .regular
            && !heightClass.isCompact
    }

    /// 左栏（头图）的宽度：按扣掉两侧安全区之后的可用宽度取，再加上左侧安全区 ——
    /// 系统竖栏落在左侧时，头图的封面与操作行照样有那么宽，不被竖栏吃掉一截。
    static func leadingColumnWidth(pageWidth: CGFloat, safeArea: EdgeInsets) -> CGFloat {
        let contentWidth = max(0, pageWidth - safeArea.leading - safeArea.trailing)
        return CGFloat(WideCanvasColumnsPolicy.detailLeadingColumnWidth(pageWidth: Double(contentWidth)))
            + safeArea.leading
    }

    @MainActor
    static func isPhoneCanvas(_ isPhoneIdiom: Bool) -> Bool {
        isPhoneIdiom || UIDevice.current.userInterfaceIdiom == .phone
    }
}
#endif

extension EnvironmentValues {
    /// 详情页单栏与两栏（iPhone Duo 内屏）的头部共用的命名空间。只在 iPhone 上有，iPad 与 Mac 为 nil。
    var libraryDetailLayoutNamespace: Namespace.ID? {
        get { self[LibraryDetailLayoutNamespaceKey.self] }
        set { self[LibraryDetailLayoutNamespaceKey.self] = newValue }
    }
}

private struct LibraryDetailLayoutNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

private enum LibraryDetailLayoutElement: Hashable {
    case header
    /// 刚从两栏换回单栏时单栏头部用的身份：不和正在退场的左栏头部配对，直接出现在自己的位置。
    case headerInPlace
}

private struct LibraryDetailHeaderJoinsMatchKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// 头部这一次要不要和另一种排法的头部配对滑动。两栏切回单栏时为假（见 `LibraryDetailHeaderSwitch`）。
    fileprivate var libraryDetailHeaderJoinsMatch: Bool {
        get { self[LibraryDetailHeaderJoinsMatchKey.self] }
        set { self[LibraryDetailHeaderJoinsMatchKey.self] = newValue }
    }
}

extension View {
    /// 把详情页头部挂到两栏容器的命名空间上：单栏换成两栏时头部滑到左栏；两栏换回单栏时旧头部在原处淡出、
    /// 新头部直接出现在自己的位置。没有命名空间（不是 iPhone）时原样返回。
    func libraryDetailMatchedHeader() -> some View {
        modifier(LibraryDetailMatchedHeader())
    }
}

private struct LibraryDetailMatchedHeader: ViewModifier {
    @Environment(\.libraryDetailLayoutNamespace) private var namespace
    @Environment(\.libraryDetailHeaderJoinsMatch) private var joinsMatch

    func body(content: Content) -> some View {
        if let namespace {
            // 只对齐位置、不插值尺寸：单栏与左栏宽度差得多，插值宽度会让标题与按钮一路折行。
            // 换排法时新旧两份头部同时在场：新的保持不透明，旧的很快淡出，不会叠成两份实心的。
            content
                .matchedGeometryEffect(
                    id: joinsMatch ? LibraryDetailLayoutElement.header : .headerInPlace,
                    in: namespace,
                    properties: .position,
                    anchor: .top
                )
                .pmLayoutSwitchQuickFadeOut()
        } else {
            content
        }
    }
}

/// 详情页头部在单栏与两栏之间换排法的方向。
///
/// 单栏换成两栏时，窄的左栏头部从单栏头部的中点滑过去，全程在屏幕里。反过来两栏换回单栏时，整幅宽的新头部
/// 要是从窄左栏的中点起步，左半截会越过屏幕左缘被裁掉 —— 所以这一次单栏头部不配对，旧头部在原处很快淡出、
/// 新头部直接出现在自己的位置。换完、旧头部退场之后单栏头部再回到配对里，下一次换成两栏时照样滑。
struct LibraryDetailHeaderSwitch: Equatable {
    struct Pending: Equatable {
        var twoColumns: Bool
        var generation: Int
    }

    /// 页面最后停稳在哪种排法。还没排过时为 nil。
    private(set) var settledTwoColumns: Bool?
    /// 正在换过去、过渡还没走完的排法。
    private(set) var pending: Pending?
    private var generation = 0

    /// 单栏头部此刻要不要参与配对：页面停在两栏、正要换回单栏时不配对。
    var singleHeaderJoinsMatch: Bool {
        settledTwoColumns != true
    }

    mutating func change(to twoColumns: Bool) {
        guard let settled = settledTwoColumns else {
            settledTwoColumns = twoColumns
            return
        }
        guard settled != twoColumns else {
            pending = nil
            return
        }
        generation += 1
        pending = Pending(twoColumns: twoColumns, generation: generation)
    }

    mutating func settle(_ done: Pending) {
        guard pending == done else { return }
        settledTwoColumns = done.twoColumns
        pending = nil
    }
}

extension View {
    /// 单栏那一份头部所在的子树：两栏刚换回单栏时头部不配对，直接出现在自己的位置。
    func libraryDetailSingleHeaderSwitch(_ state: LibraryDetailHeaderSwitch) -> some View {
        environment(\.libraryDetailHeaderJoinsMatch, state.singleHeaderJoinsMatch)
    }

    /// 跟着排法记下换排法的方向；等这一次换构图的过渡走完（旧头部退场）才记成停稳。
    func libraryDetailTracksHeaderSwitch(_ twoColumns: Bool, state: Binding<LibraryDetailHeaderSwitch>) -> some View {
        modifier(LibraryDetailHeaderSwitchTracker(twoColumns: twoColumns, state: state))
    }
}

private struct LibraryDetailHeaderSwitchTracker: ViewModifier {
    let twoColumns: Bool
    @Binding var state: LibraryDetailHeaderSwitch

    func body(content: Content) -> some View {
        content
            .onChange(of: twoColumns, initial: true) { _, newValue in
                state.change(to: newValue)
            }
            .task(id: state.pending) {
                guard let pending = state.pending else { return }
                try? await Task.sleep(for: PMLayoutSwitchTiming.settleDelay)
                guard !Task.isCancelled else { return }
                state.settle(pending)
            }
    }
}

/// 歌单、智能歌单单栏整页的滚动区：头部顶到屏幕上沿，导航栏不铺底，返回键和工具栏按钮浮在头部上
/// （和专辑、艺人页一样）。`content` 拿到状态栏加导航栏那一截的高度，由头部自己垫开。
/// 找歌时头部让开，滚动区照常从导航栏（和钉在下面的输入框）下面开始，导航栏恢复铺底。
struct LibraryDetailTopBleedScroll<Content: View>: View {
    let bleedsUnderTopBar: Bool
    @ViewBuilder let content: (_ topInset: CGFloat) -> Content

    var body: some View {
        #if os(iOS)
        GeometryReader { geometry in
            let topInset = bleedsUnderTopBar ? geometry.safeAreaInsets.top : 0
            ScrollView {
                content(topInset)
            }
            .ignoresSafeArea(.container, edges: bleedsUnderTopBar ? .top : [])
            .pmExtendsUnderVerticalBar()
        }
        .toolbarBackground(bleedsUnderTopBar ? .hidden : .automatic, for: .navigationBar)
        #else
        ScrollView {
            content(0)
        }
        #endif
    }
}

/// 歌单、智能歌单这类自己排整页的详情页用的两栏容器：够宽时头部与列表左右分栏、各自滚动，
/// 否则原样交回单栏的整页（调用方自己的 ScrollView）。只在可能分栏的画布上才量尺寸，
/// 普通 iPhone 与 iPad 上直接返回单栏，视图树不变。
struct LibraryDetailWideColumns<Single: View, Header: View, Content: View>: View {
    @ViewBuilder let single: () -> Single
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.pmIsPhoneIdiom) private var isPhoneIdiomEnvironment
    /// iPhone Duo 竖栏：右栏尾侧的那一段换成安全区留白垫回来，曲目停在竖栏左侧，横滑的一排伸进竖栏。
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    /// 单栏 ⇄ 两栏时头部从旧位置滑到新位置(页面在头部上挂 `libraryDetailMatchedHeader()`)。
    @Namespace private var layoutNamespace
    @State private var headerSwitch = LibraryDetailHeaderSwitch()
    #endif

    var body: some View {
        #if os(iOS)
        let mayUseTwoColumns = LibraryDetailWideCanvas.mayUseTwoColumns(
            isPhoneIdiom: isPhoneIdiomEnvironment,
            horizontalSizeClass: horizontalSizeClass,
            heightClass: heightClass
        )
        Group {
        if mayUseTwoColumns {
            GeometryReader { geometry in
                let safeArea = geometry.safeAreaInsets
                let pageWidth = geometry.size.width + safeArea.leading + safeArea.trailing
                let usesTwoColumns = LibraryDetailWideCanvas.usesTwoColumns(
                    isPhoneIdiom: isPhoneIdiomEnvironment,
                    horizontalSizeClass: horizontalSizeClass,
                    heightClass: heightClass,
                    size: CGSize(width: pageWidth, height: geometry.size.height + safeArea.top + safeArea.bottom)
                )
                Group {
                if usesTwoColumns {
                    let leadingWidth = LibraryDetailWideCanvas.leadingColumnWidth(pageWidth: pageWidth, safeArea: safeArea)
                    HStack(alignment: .top, spacing: 0) {
                        ScrollView {
                            header()
                                .padding(.leading, safeArea.leading)
                                .padding(.top, 16)
                                .frame(width: leadingWidth)
                                .environment(\.libraryDetailActionsAdapt, true)
                        }
                        .scrollIndicators(.hidden)
                        .frame(width: leadingWidth)

                        ScrollView {
                            content()
                                .padding(.top, 16)
                                .padding(.trailing, verticalBarEdge == .trailing ? 0 : safeArea.trailing)
                                .safeAreaPadding(.trailing, verticalBarEdge == .trailing ? safeArea.trailing : 0)
                                .frame(width: max(0, pageWidth - leadingWidth))
                        }
                        .pmVerticalBarScrollEdge()
                        .pmLayoutSwitchFade()
                    }
                    .ignoresSafeArea(.container, edges: .horizontal)
                    .transition(PMLayoutSwitchTransition())
                } else {
                    single()
                        .libraryDetailSingleHeaderSwitch(headerSwitch)
                        .transition(PMLayoutSwitchTransition())
                }
                }
                // iPhone Duo 内屏转屏时单栏 ⇄ 两栏换构图：头部滑到新位置，曲目等其余内容淡入。
                .pmLayoutSwitchAnimation(usesTwoColumns)
                .libraryDetailTracksHeaderSwitch(usesTwoColumns, state: $headerSwitch)
            }
        } else {
            single()
                .libraryDetailSingleHeaderSwitch(headerSwitch)
                .transition(PMLayoutSwitchTransition())
                .libraryDetailTracksHeaderSwitch(false, state: $headerSwitch)
        }
        }
        // 头部挂到同一个命名空间上：外屏(紧凑宽度)展开到内屏时，单栏的头部也滑到两栏的左栏。
        // 不是 iPhone 时为 nil，头部原样不动。
        .environment(
            \.libraryDetailLayoutNamespace,
            LibraryDetailWideCanvas.isPhoneCanvas(isPhoneIdiomEnvironment) ? layoutNamespace : nil
        )
        // iPhone Duo 开合(紧凑 ⇄ 常规宽度)时同理。
        .pmLayoutSwitchAnimation(mayUseTwoColumns)
        #else
        single()
        #endif
    }
}


struct LibraryDetailActionButton: View {
    /// 按钮的样子。窄栏里整行文字放不下时，操作行会退到后两种（见 `LibraryDetailAdaptiveActionRow`）。
    enum Form {
        /// 图标 + 文字的胶囊（原来的样子）。
        case capsule
        /// 只有图标的胶囊，文字留给旁白。
        case iconCapsule
        /// 只有图标的圆形。
        case circle
    }

    let title: LocalizedStringKey
    let systemImage: String
    var emphasized = false
    var onArtwork = true
    var fillsWidth = false
    var form: Form = .capsule
    let disabled: Bool
    let action: () -> Void

    #if os(iOS)
    @Environment(\.libraryDetailTint) private var tint
    #endif
    @Environment(\.libraryDetailActionMeasuring) private var measuring
    @Environment(\.libraryDetailActionCompact) private var compact

    /// 胶囊两侧的内边距。整行放不下时先收窄这一圈，文字照样一行（见 `LibraryDetailAdaptiveActionRow`）。
    private var horizontalPadding: CGFloat { compact ? 12 : 20 }

    /// 量折行时不撑高度（圆钮也只留宽度）：两行字也塞得进 48 点，同一行里只要有一颗撑着，
    /// 整行就一样高，量不出折没折行。
    private var minimumHeight: CGFloat? { measuring ? nil : 48 }

    /// 染了色的详情页上主按钮是白底、字用本页底色；次按钮是一层半透明白。
    /// 主题色在这里不能用 —— 它跟着正在播放的歌走，跟本页底色撞色的概率不低。
    private var labelColor: AnyShapeStyle {
        #if os(iOS)
        if let tint { return AnyShapeStyle(emphasized ? tint.bottom : .white) }
        #endif
        #if os(macOS)
        // Mac 上 `Color.accentColor` 是系统强调色(多半是蓝色), 不跟应用的主色走;
        // 和 Mac 页头里的「播放」一样用品牌色实底、白字。
        if emphasized { return AnyShapeStyle(Color.white) }
        return AnyShapeStyle(onArtwork ? Color.white : PMColor.brand)
        #else
        // 主按钮压在主题色实底上，主题色太浅（「白色」主题在深色外观下）时字换成黑色。
        if emphasized { return AnyShapeStyle(.textOnAccent) }
        return AnyShapeStyle(onArtwork ? Color.white : Color.accentColor)
        #endif
    }

    private var fillColor: Color {
        #if os(iOS)
        if tint != nil { return emphasized ? .white : .white.opacity(0.16) }
        #endif
        #if os(macOS)
        return emphasized ? PMColor.brand : (onArtwork ? .white.opacity(0.18) : PMColor.brand.opacity(0.12))
        #else
        return emphasized ? .accentColor : (onArtwork ? .white.opacity(0.18) : .accentColor.opacity(0.12))
        #endif
    }

    var body: some View {
        Button(action: action) {
            switch form {
            case .capsule:
                Label(title, systemImage: systemImage)
                    .font(.headline)
                    .foregroundStyle(labelColor)
                    .padding(.horizontal, horizontalPadding)
                    .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: minimumHeight)
                    .background(fillColor, in: Capsule())
            case .iconCapsule:
                Label(title, systemImage: systemImage)
                    .labelStyle(.iconOnly)
                    .font(.headline)
                    .foregroundStyle(labelColor)
                    .padding(.horizontal, horizontalPadding)
                    .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: minimumHeight)
                    .background(fillColor, in: Capsule())
            case .circle:
                // 圆要把图标整个圈住：大字号下图标比 48 还大，四周再留一圈。
                Label(title, systemImage: systemImage)
                    .labelStyle(.iconOnly)
                    .font(.headline)
                    .foregroundStyle(labelColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, measuring ? 0 : 12)
                    .frame(minWidth: 48, minHeight: minimumHeight)
                    .background(fillColor, in: Circle())
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
    }
}

/// 详情页头部的「喜欢」：专辑、艺人可以单独喜欢，和里面歌曲的喜欢互不影响。
struct LibraryDetailFavoriteToggle {
    let isLiked: Bool
    let toggle: () -> Void
}

/// 专辑、艺术家、流派详情页头部的「播放 / 随机播放」一行。
///
/// 放得下时就是原来那两颗胶囊（`stacksAtLargeType` 时大字号下上下叠）。整行文字放不下时（窄栏、
/// iPhone 13 mini 这类 375 点宽的手机、长文案的语言）先收窄胶囊两侧的内边距，再依次退成
/// 「播放通栏 + 圆形随机」「只剩图标」，按钮文字不折成两行。
struct LibraryDetailPlayShuffleRow: View {
    /// 专辑、艺术家的两颗胶囊平分整行；流派的按文字宽。
    var fillsWidth = true
    /// 大字号（xxLarge 起）时两颗上下叠。
    var stacksAtLargeType = true
    let playDisabled: Bool
    let shuffleDisabled: Bool
    let play: () -> Void
    let shuffle: () -> Void
    /// 有值时行尾多一颗心（专辑、艺人页）。
    var favorite: LibraryDetailFavoriteToggle? = nil

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // 多了一颗心之后, 13 mini、SE 这类窄屏和长文案的语言里三颗平分整行放不下「随机播放」;
        // 流派页两颗按文字宽的胶囊在长文案的语言里也会挤。放不下时按宽度退让(先收窄内边距,
        // 再把随机收成圆钮),放得下的屏幕与原来一致。
        LibraryDetailAdaptiveActionRow(adaptsAtAnyWidth: true) {
            let stacked = stacksAtLargeType && dynamicTypeSize >= .xxLarge
            let layout = stacked
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                playButton(.capsule, fills: fillsWidth)
                shuffleButton(.capsule, fills: fillsWidth)
                if let favorite {
                    favoriteButton(favorite, form: stacked ? .capsule : .circle, fills: stacked)
                }
            }
        } reduced: {
            HStack(spacing: 10) {
                playButton(.capsule, fills: true)
                shuffleButton(.circle, fills: false)
                if let favorite { favoriteButton(favorite, form: .circle, fills: false) }
            }
        } minimal: {
            HStack(spacing: 10) {
                playButton(.iconCapsule, fills: true)
                shuffleButton(.circle, fills: false)
                if let favorite { favoriteButton(favorite, form: .circle, fills: false) }
            }
        }
    }

    private func favoriteButton(
        _ favorite: LibraryDetailFavoriteToggle,
        form: LibraryDetailActionButton.Form,
        fills: Bool
    ) -> some View {
        LibraryDetailActionButton(
            title: favorite.isLiked ? "library_favorite_unlike" : "library_favorite_like",
            systemImage: favorite.isLiked ? "heart.fill" : "heart",
            fillsWidth: fills,
            form: form,
            disabled: false,
            action: {
                PMHaptics.likeToggled(isLiked: !favorite.isLiked)
                favorite.toggle()
            }
        )
        // 收藏专辑、艺人、歌单时和播放页的红心同一种回应。
        .pmLikeBurst(isLiked: favorite.isLiked, tint: .red)
        .accessibilityAddTraits(favorite.isLiked ? .isSelected : [])
        .accessibilityIdentifier("libraryDetail.favorite")
    }

    private func playButton(_ form: LibraryDetailActionButton.Form, fills: Bool) -> some View {
        LibraryDetailActionButton(
            title: "play",
            systemImage: "play.fill",
            emphasized: true,
            fillsWidth: fills,
            form: form,
            disabled: playDisabled,
            action: play
        )
    }

    private func shuffleButton(_ form: LibraryDetailActionButton.Form, fills: Bool) -> some View {
        LibraryDetailActionButton(
            title: "shuffle",
            systemImage: "shuffle",
            fillsWidth: fills,
            form: form,
            disabled: shuffleDisabled,
            action: shuffle
        )
    }
}

/// 详情页操作行在窄栏里的退让。整行放得下就是 `full`（原来的排法）；iPhone Duo 两栏的左栏、
/// 系统竖栏这类新画布上放不下时依次换成「收窄内边距的 `full`」、`reduced`、`minimal`，按钮文字永不折行。
/// 普通 iPhone 与 iPad 只走 `full`，和原来逐像素一致；`adaptsAtAnyWidth` 的行（整行文字在普通 iPhone
/// 上本来就放不下的）不论画布都按宽度退让。收窄内边距只对 `LibraryDetailActionButton` 起作用，
/// 别的按钮量出来和 `full` 一样宽，这一档自然跳过。
///
/// 不用 `ViewThatFits`：它按理想宽度摆选中的那一种，撑满整行的按钮会缩成按文字宽。这里先在一层
/// 不显示的背景里量出各排法不折行时要多宽，再按这一行实际有多宽挑一种正常摆。
struct LibraryDetailAdaptiveActionRow<Full: View, Reduced: View, Minimal: View>: View {
    /// 不论在什么画布上都按这一行的实际宽度退让。
    var adaptsAtAnyWidth = false
    @ViewBuilder let full: () -> Full
    @ViewBuilder let reduced: () -> Reduced
    @ViewBuilder let minimal: () -> Minimal

    @Environment(\.libraryDetailActionsAdapt) private var adaptsInColumn
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @State private var widths = LibraryDetailActionRowWidths()

    var body: some View {
        if adaptsAtAnyWidth || adaptsInColumn || verticalBarEdge != nil {
            chosenRow
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.available = $0 }
                .background {
                    ZStack {
                        full()
                            .fixedSize()
                            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                                widths.full = $0.width
                                widths.fullSingleLineHeight = $0.height
                            }
                        if let available = widths.available {
                            // 按这一行实际的宽度再排一次：等宽的几颗按钮是平分整行的，总宽放得下时
                            // 最长的那颗仍可能折行，比一比高度就知道。
                            full()
                                .frame(width: available)
                                .fixedSize(horizontal: false, vertical: true)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                    widths.fullHeightAtAvailable = $0
                                }
                        }
                        // 同一排收窄胶囊内边距之后：要多宽、按实际宽度排时折没折行。
                        full()
                            .environment(\.libraryDetailActionCompact, true)
                            .fixedSize()
                            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                                widths.compactFull = $0.width
                                widths.compactSingleLineHeight = $0.height
                            }
                        if let available = widths.available {
                            full()
                                .environment(\.libraryDetailActionCompact, true)
                                .frame(width: available)
                                .fixedSize(horizontal: false, vertical: true)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                    widths.compactHeightAtAvailable = $0
                                }
                        }
                        reduced()
                            .fixedSize(horizontal: true, vertical: false)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.reduced = $0 }
                    }
                    .environment(\.libraryDetailActionMeasuring, true)
                    .hidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            full()
        }
    }

    @ViewBuilder
    private var chosenRow: some View {
        let step = widths.step
        switch step {
        // 两档是同一排，只差内边距：放在一个分支里，换档时按钮原地变窄，不重建。
        case .full, .compactFull:
            full()
                .environment(\.libraryDetailActionCompact, step == .compactFull)
        case .reduced: reduced()
        case .minimal: minimal()
        }
    }
}

/// 操作行这一栏有多宽、各排法不折行时要多宽，按此挑排法。还没量出来时先用原来的排法。
struct LibraryDetailActionRowWidths: Equatable {
    enum Step {
        /// 原来的排法。
        case full
        /// 同一排，胶囊两侧的内边距收窄。
        case compactFull
        case reduced
        case minimal
    }

    var available: CGFloat?
    var full: CGFloat?
    var compactFull: CGFloat?
    var reduced: CGFloat?
    /// `full` 不折行时的高度，和按这一行实际宽度排出来的高度。后者更高就是有按钮的文字折行了。
    var fullSingleLineHeight: CGFloat?
    var fullHeightAtAvailable: CGFloat?
    /// 收窄内边距那一档的同样两个高度。
    var compactSingleLineHeight: CGFloat?
    var compactHeightAtAvailable: CGFloat?

    private var fullWrapsAtAvailable: Bool {
        Self.wraps(singleLine: fullSingleLineHeight, atAvailable: fullHeightAtAvailable)
    }

    private var compactWrapsAtAvailable: Bool {
        Self.wraps(singleLine: compactSingleLineHeight, atAvailable: compactHeightAtAvailable)
    }

    private static func wraps(singleLine: CGFloat?, atAvailable: CGFloat?) -> Bool {
        guard let singleLine, let atAvailable else { return false }
        return atAvailable > singleLine + 0.5
    }

    var step: Step {
        guard let available else { return .full }
        // 半个点的余量：量出来的理想宽度与实际摆放的宽度会差一点浮点零头。
        if let full, full <= available + 0.5, !fullWrapsAtAvailable { return .full }
        // 两个高度都量到了才敢用收窄这一档：还没量完时宁可先退到下一档，不让文字折行。
        if let compactFull, compactFull <= available + 0.5,
           compactSingleLineHeight != nil, compactHeightAtAvailable != nil,
           !compactWrapsAtAvailable {
            return .compactFull
        }
        if let reduced, reduced <= available + 0.5 { return .reduced }
        return full == nil || reduced == nil ? .full : .minimal
    }
}

private struct LibraryDetailActionsAdaptKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// 操作行在不显示的背景里量各排法要多宽、折没折行。
    @Entry var libraryDetailActionMeasuring = false

    /// 操作行整行放不下时先收窄胶囊两侧的内边距（`LibraryDetailActionRowWidths.Step.compactFull`）。
    @Entry var libraryDetailActionCompact = false

    /// 详情页头部排在窄栏里（iPhone Duo 两栏的左栏）：操作行放不下整行文字时换更省地方的排法。
    var libraryDetailActionsAdapt: Bool {
        get { self[LibraryDetailActionsAdaptKey.self] }
        set { self[LibraryDetailActionsAdaptKey.self] = newValue }
    }
}

struct LibraryReviewSection: View {
    @Environment(MusicLibrary.self) private var library
    @AppStorage(LibraryReviewPreferences.enabledKey) private var isEnabled = false

    let subject: LibraryReviewSubject
    var compact = false
    var onArtwork = false
    var foregroundColor: Color? = nil
    var topSpacing: CGFloat = 0

    @State private var showsCommentEditor = false

    private var usesCompactControls: Bool {
        #if os(iOS)
        compact
        #else
        false
        #endif
    }

    private var review: LibraryReview? {
        library.libraryReview(for: subject)
    }

    /// 评分是从服务器读回来的(不是在本机打的)时,那个音乐源的名字。
    private var ratingServerName: String? {
        guard let review, review.rating != nil, review.ratingFromServer == true,
              let sourceID = review.serverRatingTarget?.sourceID,
              let name = AppServices.shared.sourcesStore.source(id: sourceID)?.name,
              !name.isEmpty else { return nil }
        return name
    }

    var body: some View {
        if isEnabled {
            VStack(alignment: .leading, spacing: compact ? 8 : 12) {
                if !compact {
                    Label("library_review_title", systemImage: "star.bubble")
                        .font(.headline)
                        .foregroundStyle(onArtwork ? Color.white : Color.primary)
                }

                HStack(spacing: compact ? 5 : 8) {
                    LibraryReviewRatingPicker(
                        rating: review?.rating,
                        foregroundStyle: foregroundColor ?? (onArtwork ? .white : .yellow),
                        buttonSize: usesCompactControls ? 36 : 30
                    ) { rating in
                        library.updateLibraryReview(
                            for: subject,
                            rating: rating == review?.rating ? nil : rating,
                            comment: review?.comment ?? ""
                        )
                    }

                    Spacer(minLength: 8)

                    #if os(macOS)
                    macCommentButton
                    #else
                    if usesCompactControls {
                        commentButton.buttonStyle(.plain)
                    } else {
                        commentButton.buttonStyle(.bordered)
                    }
                    #endif
                }

                if let serverName = ratingServerName {
                    // 别的客户端在服务器上打的分,扫描时读回来的。
                    Text(String(format: String(localized: "library_review_rating_from_server"), serverName))
                        .font(.caption2)
                        .foregroundStyle(foregroundColor?.opacity(0.6) ?? (onArtwork ? Color.white.opacity(0.6) : Color.secondary))
                        .lineLimit(1)
                        .padding(.top, compact ? -4 : -6)
                }

                if let comment = review?.comment, !comment.isEmpty {
                    Text(verbatim: comment)
                        .font(compact ? .caption : .subheadline)
                        .foregroundStyle(foregroundColor?.opacity(0.78) ?? (onArtwork ? Color.white.opacity(0.78) : Color.secondary))
                        .lineLimit(compact ? 2 : 4)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentShape(Rectangle())
                        .onTapGesture { showsCommentEditor = true }
                        .accessibilityAddTraits(.isButton)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, topSpacing)
            // 同简介卡片:编辑页挂在透明宿主上,在宿主外层换回 App 本来的外观。
            .background {
                Color.clear
                    .sheet(isPresented: $showsCommentEditor) {
                        LibraryReviewCommentEditor(subject: subject)
                            // 从播放页里的评分区打开时跟「播放页始终用深色」。
                            .playerPresentationColorScheme()
                    }
                    .libraryDetailPresentationReset()
            }
        }
    }

    /// 三元表达式直接写进 `Text`/`Label` 会被推断成 `String`、不走本地化，
    /// 所以按钮文案经这个显式类型的属性取。
    private var commentActionKey: LocalizedStringKey {
        review?.comment.isEmpty == false ? "library_review_edit_comment" : "library_review_add_comment"
    }

    private var commentButton: some View {
        Button {
            showsCommentEditor = true
        } label: {
            if compact {
                Image(systemName: review?.comment.isEmpty == false ? "text.bubble.fill" : "text.bubble")
                    .font(usesCompactControls ? .system(size: 17, weight: .medium) : nil)
                    .frame(width: usesCompactControls ? 36 : nil, height: usesCompactControls ? 36 : nil)
                    .contentShape(Rectangle())
            } else {
                Label(
                    commentActionKey,
                    systemImage: review?.comment.isEmpty == false ? "text.bubble.fill" : "text.bubble"
                )
            }
        }
        .foregroundStyle(foregroundColor ?? (onArtwork ? Color.white : Color.accentColor))
        .accessibilityLabel(Text(commentActionKey))
        .accessibilityHint(Text("library_review_comment_hint"))
    }

    #if os(macOS)
    /// 系统 `.bordered` 在 Mac 上是一块灰色凸起按钮，放在封面取色的头部或播放页上
    /// 很突兀；换成和其它 Mac 页面一致的半透明胶囊。
    private var macCommentButton: some View {
        let hasComment = review?.comment.isEmpty == false
        let tint = foregroundColor ?? (onArtwork ? Color.white : PMColor.text)
        return Button {
            showsCommentEditor = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: hasComment ? "text.bubble.fill" : "text.bubble")
                    .font(.system(size: 12, weight: .semibold))
                if !compact {
                    Text(commentActionKey)
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, compact ? 0 : 12)
            .frame(width: compact ? 30 : nil, height: 28)
            .background(
                onArtwork || foregroundColor != nil ? tint.opacity(0.16) : PMColor.glassBtn,
                in: .capsule
            )
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .pmHoverLift()
        .help(Text(commentActionKey))
        .accessibilityLabel(Text(commentActionKey))
        .accessibilityHint(Text("library_review_comment_hint"))
    }
    #endif
}

struct LibraryReviewRatingPicker: View {
    let rating: Int?
    let foregroundStyle: Color
    var symbolSize: CGFloat = 17
    var buttonSize: CGFloat = 30
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { value in
                Button {
                    onSelect(value)
                } label: {
                    Image(systemName: value <= (rating ?? 0) ? "star.fill" : "star")
                        .font(.system(size: symbolSize, weight: .semibold))
                        .foregroundStyle(
                            value <= (rating ?? 0)
                                ? foregroundStyle
                                : foregroundStyle.opacity(0.35)
                        )
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    Text(
                        String(
                            format: String(localized: "library_review_star_format"),
                            value
                        )
                    )
                )
                .accessibilityAddTraits(value == rating ? .isSelected : [])
            }
        }
        // 五颗星是一个很小的容器；没有事务驱动的话 contentTransition 不会生效。
        .pmAnimation(.control, value: rating)
        .contextMenu {
            if let rating {
                Button("library_review_clear_rating", systemImage: "star.slash") { onSelect(rating) }
            }
        }
        .accessibilityActions {
            if let rating {
                Button("library_review_clear_rating") { onSelect(rating) }
            }
        }
    }
}

private struct LibraryReviewCommentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library

    let subject: LibraryReviewSubject
    @State private var draft = ""

    private var currentReview: LibraryReview? {
        library.libraryReview(for: subject)
    }

    var body: some View {
        #if os(macOS)
        MacLibraryReviewCommentEditor(subject: subject)
        #else
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $draft)
                        .frame(minHeight: 150)
                        .onChange(of: draft) { _, value in
                            if value.count > LibraryReviewPreferences.maximumCommentLength {
                                draft = String(value.prefix(LibraryReviewPreferences.maximumCommentLength))
                            }
                        }
                } footer: {
                    Text(verbatim:
                        "\(draft.count)/\(LibraryReviewPreferences.maximumCommentLength)"
                    )
                    .monospacedDigit()
                }
            }
            .navigationTitle("library_review_comment_title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") {
                        library.updateLibraryReview(
                            for: subject,
                            rating: currentReview?.rating,
                            comment: draft
                        )
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear { draft = currentReview?.comment ?? "" }
        }
        #endif
    }
}

#if os(macOS)
/// Mac 上的评分与评论面板。原先和 iOS 共用 `NavigationStack` + `Form`：在 Mac 的
/// 弹窗里标题不显示、输入框是一块没有边框的白底、按钮落在系统默认位置，和其它
/// Mac 弹窗（新建歌单、调整顺序）完全两个样子。这里按同一套面板画：标题栏、
/// 星级、带边框的输入区、底部操作行。星级和评论一起保存，取消则都不改。
private struct MacLibraryReviewCommentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicLibrary.self) private var library

    let subject: LibraryReviewSubject
    @State private var draft = ""
    @State private var draftRating: Int?
    @State private var initialComment = ""
    @State private var initialRating: Int?
    @State private var subjectTitle: String?
    @FocusState private var editorFocused: Bool

    private var limit: Int { LibraryReviewPreferences.maximumCommentLength }

    private var hasChanges: Bool {
        draft != initialComment || draftRating != initialRating
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            VStack(alignment: .leading, spacing: 18) {
                ratingRow
                commentField
            }
            .padding(20)
            .frame(maxHeight: .infinity, alignment: .top)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            footer
        }
        .frame(width: 480, height: 440)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(PMColor.bg.opacity(0.86))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        .onAppear {
            let review = library.libraryReview(for: subject)
            initialComment = review?.comment ?? ""
            initialRating = review?.rating
            draft = initialComment
            draftRating = initialRating
            subjectTitle = resolvedSubjectTitle()
            editorFocused = true
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PMColor.brand.opacity(0.16))
                .frame(width: 44, height: 44)
                .overlay {
                    Image(systemName: "star.bubble")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(PMColor.brand)
                }

            VStack(alignment: .leading, spacing: 3) {
                Text("library_review_title")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                if let subjectTitle, !subjectTitle.isEmpty {
                    Text(verbatim: subjectTitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(PMColor.textMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 8)

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 26, height: 26)
                    .background(PMColor.glassBtn, in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("cancel"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private var ratingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel("rating")
            HStack(spacing: 10) {
                LibraryReviewRatingPicker(
                    rating: draftRating,
                    foregroundStyle: PMColor.warn,
                    symbolSize: 18,
                    buttonSize: 30
                ) { value in
                    draftRating = value == draftRating ? nil : value
                }

                Spacer(minLength: 8)

                if draftRating != nil {
                    Button("library_review_clear_rating") { draftRating = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(PMColor.textMuted)
                        .pmFadeTransition()
                }
            }
            .pmAnimation(.control, value: draftRating != nil)
        }
    }

    private var commentField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                fieldLabel("library_review_comment_title")
                Spacer()
                Text(verbatim: "\(draft.count)/\(limit)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(draft.count >= limit ? PMColor.warn : PMColor.textFaint)
            }

            TextEditor(text: $draft)
                .font(.system(size: 13))
                .foregroundStyle(PMColor.text)
                .scrollContentBackground(.hidden)
                .focused($editorFocused)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .frame(maxHeight: .infinity)
                .background(PMColor.bgElev, in: .rect(cornerRadius: 8))
                .overlay(alignment: .topLeading) {
                    if draft.isEmpty {
                        // NSTextView 的行片段自带 5pt 内边距，占位文字跟着它对齐。
                        Text("library_review_add_comment")
                            .font(.system(size: 13))
                            .foregroundStyle(PMColor.textFaint)
                            .padding(.leading, 13)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            editorFocused ? PMColor.brand : PMColor.dividerStrong,
                            lineWidth: editorFocused ? 1.5 : 0.5
                        )
                }
                .pmAnimation(.hover, value: editorFocused)
                .accessibilityLabel(Text("library_review_comment_title"))
                .onChange(of: draft) { _, value in
                    if value.count > limit {
                        draft = String(value.prefix(limit))
                    }
                }
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            Button("cancel") { dismiss() }
                .buttonStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.text)
                .padding(.horizontal, 14)
                .frame(height: 30)
                .background(PMColor.glassBtn, in: .rect(cornerRadius: 7))
                .keyboardShortcut(.cancelAction)
            // 输入框占着回车，保存用 ⌘↩。
            Button("save") { save() }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(hasChanges ? PMColor.brand : PMColor.textFaint, in: .rect(cornerRadius: 7))
                .disabled(!hasChanges)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func fieldLabel(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(PMColor.textMuted)
    }

    private func save() {
        library.updateLibraryReview(for: subject, rating: draftRating, comment: draft)
        dismiss()
    }

    /// 标题栏副标题：评的是哪首歌 / 哪张专辑。只在打开时查一次，
    /// 不让面板跟着资料库的每次发布重算。
    private func resolvedSubjectTitle() -> String? {
        let id = subject.entityID
        switch subject.kind {
        case .song:
            return library.song(id: id)?.title
        case .album:
            return library.visibleAlbum(id: id)?.title
        case .playlist:
            return library.playlist(id: id)?.name
                ?? library.smartPlaylists.first(where: { $0.id == id })?.name
        case .genre:
            return library.catalogGenres().first(where: { $0.id == id })?.name
        }
    }
}
#endif

/// 资料库「专辑」「艺人」页的「只看喜欢的」开关。
struct LibraryLikedFilterButton: View {
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            #if os(macOS)
            // 高度跟所在那一行走(`MacControlTier`), 开着时是开关的淡品牌色底。
            HStack(spacing: 5) {
                Image(systemName: isOn ? "heart.fill" : "heart")
                    .imageScale(.small)
                Text("library_favorite_filter_short")
            }
            .macControlChrome(isOn ? .selected : .glass)
            #else
            Label("library_favorite_filter", systemImage: isOn ? "heart.fill" : "heart")
                .labelStyle(.iconOnly)
            #endif
        }
        #if os(macOS)
        .buttonStyle(.plain)
        .help(Text("library_favorite_filter"))
        #endif
        .accessibilityLabel(Text("library_favorite_filter"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("library.likedFilter")
    }
}

/// 资料库专辑 / 艺人卡片的长按菜单：喜欢、播放、随机播放、接下来播放、加入播放队列。
/// 歌在点下菜单项时才取，构造菜单本身不碰整库。
struct LibraryCollectionMenuItems: View {
    let isLiked: Bool
    let toggleLike: () -> Void
    let songs: () -> [Song]
    let player: AudioPlayerService
    /// 整张专辑或整个歌单时告诉 Siri 放的是什么; 艺人、目录没有对应的。
    var donation: SiriMediaDonationContainer? = nil
    var recentItem: RecentPlaybackItem? = nil

    var body: some View {
        Button {
            PMHaptics.likeToggled(isLiked: !isLiked)
            toggleLike()
        } label: {
            Label(
                isLiked ? "library_favorite_unlike" : "library_favorite_like",
                systemImage: isLiked ? "heart.slash" : "heart"
            )
        }
        Divider()
        Button {
            play(shuffled: false)
        } label: {
            Label("play", systemImage: "play.fill")
        }
        Button {
            play(shuffled: true)
        } label: {
            Label("shuffle", systemImage: "shuffle")
        }
        Button {
            _ = player.insertNextInQueue(songs().filteredPlayable())
        } label: {
            Label("up_next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            player.appendToQueue(songs().filteredPlayable())
        } label: {
            Label("add_to_queue", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
    }

    private func play(shuffled: Bool) {
        let playable = songs().filteredPlayable()
        guard !playable.isEmpty else { return }
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        if shuffled { player.shuffleEnabled = true }
        if let donation { SiriMediaInteractionDonor.donate(donation, shuffled: shuffled) }
        let item: RecentPlaybackItem?
        if let recentItem { item = recentItem }
        else {
            switch donation {
            case .album(let id): item = .init(kind: .album, entityID: id)
            case .playlist(let id): item = .init(kind: .playlist, entityID: id)
            case nil: item = nil
            }
        }
        Task { await player.play(queue: queue, startingAt: 0, recentItem: item) }
    }
}

// MARK: - 从染色详情页弹出的页面

extension EnvironmentValues {
    /// 专辑、艺人、风格详情页染了封面底色时,正文被强制成深色外观,这里记着 App 本来的外观。
    /// 正文里弹出的 sheet、全屏页和推进去的子页会继承那份深色外观,背景却按本来的外观画 ——
    /// 浅色模式下就成了白底白字;它们经 `libraryDetailPresentationReset()` 换回来。
    @Entry var libraryDetailUnderlyingColorScheme: ColorScheme? = nil
}

extension View {
    /// 包在弹出修饰器(`.sheet`、`.fullScreenCover`……)外层:弹出页的外观与主题色回到
    /// App 本来的样子,也不再带着详情页的底色。环境值只往里传,挂在 `.sheet` 里面的内容上
    /// 管不到弹出页本身的外观,所以要挂在透明宿主上、放在弹出修饰器之后。
    /// 不在染色详情页里时外观不变。
    func libraryDetailPresentationReset() -> some View {
        modifier(LibraryDetailPresentationReset())
    }
}

private struct LibraryDetailPresentationReset: ViewModifier {
    @Environment(\.libraryDetailUnderlyingColorScheme) private var underlyingColorScheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(ThemeService.self) private var theme: ThemeService?

    func body(content: Content) -> some View {
        content
            .environment(\.colorScheme, underlyingColorScheme ?? colorScheme)
            .environment(\.libraryDetailUnderlyingColorScheme, nil)
            #if os(iOS)
            .environment(\.libraryDetailTint, nil)
            #endif
            // 染色详情页把链接、按钮的主题色换成了白色,弹出页里要换回 App 的主题色。
            .tint(theme?.uiAccentColor)
    }
}
