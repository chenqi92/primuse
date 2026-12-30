import Foundation

/// 「播放页样式与按钮」里那张实时预览按哪块画布、哪一副构图画:和此刻真打开播放页时看到的一致。
///
/// 普通 iPhone 一律按竖屏画(横着拿时也转成竖屏,这是这张预览原来的样子)。iPhone Duo 与 iPad 按窗口此刻的
/// 形状画:外屏竖握 / 横握、内屏分栏 / 竖握 / 桌面半折、分屏半幅、iPad 竖 / 横屏。构图的判定直接用播放页自己那几条
/// (`NowPlayingPlayerLayoutPolicy`、`NowPlayingLandscapePolicy`、`NowPlayingBarToolColumnPolicy`),
/// 这里只补上播放页里写在视图层的那两处:内屏什么时候分栏(`NowPlayingView.playerArrangement`)、各副构图的左右让位。
public enum NowPlayingPreviewCanvasPolicy {
    public struct Insets: Equatable, Sendable {
        public var top: Double
        public var leading: Double
        public var bottom: Double
        public var trailing: Double

        public init(top: Double = 0, leading: Double = 0, bottom: Double = 0, trailing: Double = 0) {
            self.top = top
            self.leading = leading
            self.bottom = bottom
            self.trailing = trailing
        }

        public static let zero = Insets()
    }

    /// 此刻这个窗口的样子。
    public struct Window: Equatable, Sendable {
        public var width: Double
        public var height: Double
        /// 窗口的安全区,前后沿已按书写方向换算。
        public var safeArea: Insets
        /// iPhone(含 iPhone Duo 的内外屏)。
        public var isPhone: Bool
        public var isRegularWidth: Bool
        public var isCompactHeight: Bool
        /// 系统竖栏在哪一侧(`toolbarVerticalEdge`);没有为 nil。
        public var verticalBar: NowPlayingBarToolColumnPolicy.Side?
        /// 这次构建与这台设备上有 `ArrangementView`(内屏分栏)。
        public var arrangementAvailable: Bool
        /// 内屏半折、折痕横在屏幕中间(桌面半折)。
        public var hasHorizontalFold: Bool
        /// 内屏半折、折痕竖在屏幕中间(书本半折)。
        public var hasVerticalFold: Bool
        /// 窗口铺满整块屏(不是分屏、台前调度的小窗)。
        public var fillsScreen: Bool

        public init(
            width: Double,
            height: Double,
            safeArea: Insets,
            isPhone: Bool,
            isRegularWidth: Bool,
            isCompactHeight: Bool,
            verticalBar: NowPlayingBarToolColumnPolicy.Side? = nil,
            arrangementAvailable: Bool = false,
            hasHorizontalFold: Bool = false,
            hasVerticalFold: Bool = false,
            fillsScreen: Bool = true
        ) {
            self.width = width
            self.height = height
            self.safeArea = safeArea
            self.isPhone = isPhone
            self.isRegularWidth = isRegularWidth
            self.isCompactHeight = isCompactHeight
            self.verticalBar = verticalBar
            self.arrangementAvailable = arrangementAvailable
            self.hasHorizontalFold = hasHorizontalFold
            self.hasVerticalFold = hasVerticalFold
            self.fillsScreen = fillsScreen
        }
    }

    /// 画布怎么取。
    public enum Shape: Equatable, Sendable {
        /// 普通 iPhone(以及 Xcode 27.0 构建里的 Duo 外屏):一律转成竖屏,左右不让。
        case phonePortrait
        /// iPhone Duo(有系统竖栏,或常规宽高的内屏):按窗口此刻的形状与安全区。
        case foldable
        /// iPad:按窗口此刻的形状与安全区。
        case tablet
    }

    /// iPhone Duo 预览形态切换：默认随真机当前窗口实时变化，也可不折合机身直接预览外屏、内屏分栏、内屏竖握与桌面半折。
    public enum DuoPosture: String, CaseIterable, Identifiable, Equatable, Sendable {
        case automatic
        case outerPortrait
        case outerLandscape
        case innerLandscape
        case innerPortrait
        case tabletop

        public var id: String { rawValue }
    }

    public struct Canvas: Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var safeArea: Insets
        public var cornerRadius: Double
        public var shape: Shape
        public var isRegularWidth: Bool
        public var isCompactHeight: Bool
        public var verticalBar: NowPlayingBarToolColumnPolicy.Side?
        public var arrangementAvailable: Bool
        public var hasHorizontalFold: Bool
        public var hasVerticalFold: Bool
        /// 预览是否对应此刻真实物理窗口（只有为 true 时才沿用实时读到的遮挡区矩形）。
        public var matchesLiveWindow: Bool

        public var isPhone: Bool { shape != .tablet }
        public var isLandscape: Bool { width > height }
    }

    /// 普通 iPhone 与 iPad 的屏幕圆角(预览原来的取值)。
    public static let phoneCornerRadius = 48.0
    public static let tabletCornerRadius = 20.0
    /// iPhone Duo 外屏(5.4",短边约 466)的圆角,和普通 iPhone 相近、略小一点。
    public static let foldableOuterCornerRadius = 44.0
    /// iPhone Duo 内屏(7.6",短边约 626)的圆角:屏更大、宽高比接近方形,圆角相对小,介于手机与 iPad 之间。
    public static let foldableInnerCornerRadius = 28.0
    /// 分屏、台前调度那种只占屏幕一部分的窗口。
    public static let partialWindowCornerRadius = 20.0
    /// 普通 iPhone 竖屏顶上至少留这么多(没有刘海的老机型状态栏 20)。
    public static let minimumPhoneTopInset = 20.0
    /// 普通 iPhone 竖屏底部 Home 指示条那一截。
    public static let phoneHomeIndicatorInset = 34.0

    public static func canvas(for window: Window, posture: DuoPosture = .automatic) -> Canvas {
        var window = window
        window.width = window.width.isFinite ? max(1, window.width) : 1
        window.height = window.height.isFinite ? max(1, window.height) : 1
        var result = resolvedCanvas(for: window, posture: posture)
        guard result.matchesLiveWindow else { return result }
        let safe = result.safeArea
        let (top, bottom) = fit(safe.top, safe.bottom, extent: result.height,
                                minimumStart: result.shape == .foldable ? 0 : minimumPhoneTopInset)
        let (leading, trailing) = fit(safe.leading, safe.trailing, extent: result.width)
        result.safeArea = Insets(top: top, leading: leading, bottom: bottom, trailing: trailing)
        return result
    }

    /// 两侧一起挤满窗口时，给内容留出一点空间，超出固定顶部留白的部分按原比例分。
    private static func fit(_ start: Double, _ end: Double, extent: Double, minimumStart: Double = 0) -> (Double, Double) {
        let limit = max(0, extent - 1)
        let fixed = min(limit, minimumStart)
        let extra = max(0, start - fixed)
        let available = limit - fixed
        guard extra > available - end else { return (fixed + extra, end) }
        let largest = max(extra, end)
        let ratio = (extra / largest) / (extra / largest + end / largest)
        let first = min(limit, fixed + available * ratio)
        return (first, limit - first)
    }

    private static func resolvedCanvas(for window: Window, posture: DuoPosture) -> Canvas {
        func valid(_ inset: Double) -> Double { inset.isFinite ? max(0, inset) : 0 }
        let raw = window.safeArea
        let safe = Insets(top: valid(raw.top), leading: valid(raw.leading),
                          bottom: valid(raw.bottom), trailing: valid(raw.trailing))
        let foldable = window.isPhone
            && (window.verticalBar != nil || (window.isRegularWidth && !window.isCompactHeight))
        guard foldable else {
            if window.isPhone {
                // 横着拿时刘海 / 灵动岛那一侧的安全区在左右,竖过来就是顶上那一截;Home 指示条竖屏时是 34。
                let isLandscape = window.width > window.height
                let top = isLandscape ? max(safe.top, safe.leading, safe.trailing) : safe.top
                let bottom = isLandscape && safe.bottom > 0 ? max(safe.bottom, phoneHomeIndicatorInset) : safe.bottom
                return Canvas(
                    width: min(window.width, window.height),
                    height: max(window.width, window.height),
                    safeArea: Insets(top: max(top, minimumPhoneTopInset), bottom: bottom),
                    cornerRadius: phoneCornerRadius,
                    shape: .phonePortrait,
                    isRegularWidth: false,
                    isCompactHeight: false,
                    verticalBar: nil,
                    arrangementAvailable: false,
                    hasHorizontalFold: false,
                    hasVerticalFold: false,
                    matchesLiveWindow: true
                )
            }
            return Canvas(
                width: window.width,
                height: window.height,
                safeArea: Insets(
                    top: max(safe.top, minimumPhoneTopInset),
                    leading: safe.leading,
                    bottom: safe.bottom,
                    trailing: safe.trailing
                ),
                cornerRadius: tabletCornerRadius,
                shape: .tablet,
                isRegularWidth: window.isRegularWidth,
                isCompactHeight: window.isCompactHeight,
                verticalBar: nil,
                arrangementAvailable: false,
                hasHorizontalFold: false,
                hasVerticalFold: false,
                matchesLiveWindow: true
            )
        }
        if posture != .automatic {
            return simulatedFoldableCanvas(for: posture, arrangementAvailable: window.arrangementAvailable)
        }
        let isInner = window.isRegularWidth && !window.isCompactHeight
        return Canvas(
            width: window.width,
            height: window.height,
            safeArea: safe,
            cornerRadius: !window.fillsScreen
                ? partialWindowCornerRadius
                : (isInner ? foldableInnerCornerRadius : foldableOuterCornerRadius),
            shape: .foldable,
            isRegularWidth: window.isRegularWidth,
            isCompactHeight: window.isCompactHeight,
            verticalBar: window.verticalBar,
            arrangementAvailable: window.arrangementAvailable,
            hasHorizontalFold: window.hasHorizontalFold,
            hasVerticalFold: window.hasVerticalFold,
            matchesLiveWindow: true
        )
    }

    private static func simulatedFoldableCanvas(
        for posture: DuoPosture,
        arrangementAvailable: Bool
    ) -> Canvas {
        switch posture {
        case .automatic, .outerPortrait:
            return Canvas(
                width: 466, height: 678,
                safeArea: Insets(top: 0, leading: 0, bottom: 20, trailing: 84),
                cornerRadius: foldableOuterCornerRadius,
                shape: .foldable,
                isRegularWidth: false, isCompactHeight: false,
                verticalBar: .trailing, arrangementAvailable: arrangementAvailable,
                hasHorizontalFold: false, hasVerticalFold: false, matchesLiveWindow: false
            )
        case .outerLandscape:
            return Canvas(
                width: 678, height: 466,
                safeArea: Insets(top: 0, leading: 84, bottom: 20, trailing: 0),
                cornerRadius: foldableOuterCornerRadius,
                shape: .foldable,
                isRegularWidth: false, isCompactHeight: true,
                verticalBar: .leading, arrangementAvailable: arrangementAvailable,
                hasHorizontalFold: false, hasVerticalFold: false, matchesLiveWindow: false
            )
        case .innerLandscape:
            return Canvas(
                width: 890, height: 626,
                safeArea: Insets(top: 0, leading: 0, bottom: 20, trailing: 84),
                cornerRadius: foldableInnerCornerRadius,
                shape: .foldable,
                isRegularWidth: true, isCompactHeight: false,
                verticalBar: .trailing, arrangementAvailable: arrangementAvailable,
                hasHorizontalFold: false, hasVerticalFold: false, matchesLiveWindow: false
            )
        case .innerPortrait:
            return Canvas(
                width: 626, height: 890,
                safeArea: Insets(top: 0, leading: 0, bottom: 20, trailing: 84),
                cornerRadius: foldableInnerCornerRadius,
                shape: .foldable,
                isRegularWidth: true, isCompactHeight: false,
                verticalBar: .trailing, arrangementAvailable: arrangementAvailable,
                hasHorizontalFold: false, hasVerticalFold: false, matchesLiveWindow: false
            )
        case .tabletop:
            return Canvas(
                width: 626, height: 890,
                safeArea: Insets(top: 0, leading: 0, bottom: 20, trailing: 0),
                cornerRadius: foldableInnerCornerRadius,
                shape: .foldable,
                isRegularWidth: true, isCompactHeight: false,
                verticalBar: nil, arrangementAvailable: arrangementAvailable,
                hasHorizontalFold: true, hasVerticalFold: false, matchesLiveWindow: false
            )
        }
    }

    // MARK: - 构图

    /// 预览画的是哪一种播放页。
    public enum Surface: Equatable, Sendable {
        case cover
        case lyrics
        case immersiveLyrics
        /// 全屏效果(另一页,画满整屏)。
        case effect
        /// 有声书、播客。
        case spokenWord
        case radio
    }

    public enum Composition: Equatable, Sendable {
        /// 一整幅:竖版播放页、全屏歌词、全屏效果、竖版电台。
        case single
        /// 内屏横握分栏:左边播放器(竖版那一副)、右边歌词 / 接下来播放 / 目录。
        case split
        /// 手机横屏骨架(左封面、右歌名与控件;歌词时左控件、右歌词)。
        case landscapeSkeleton
        /// iPad 横屏两栏:左边封面与控件、右边歌词 / 目录。
        case wideColumns
        /// 桌面半折:上半屏封面与歌词、下半屏控件与接下来播放。
        case tabletop
    }

    /// 右栏里放的。
    public enum SidePane: Equatable, Sendable {
        case lyrics
        case queue
        /// 有声内容的目录 / 书签 / 文字。
        case contents
    }

    public struct Layout: Equatable, Sendable {
        public var composition: Composition
        /// 播放器那一块在画布里从前沿量起的位置与宽度(一整幅、骨架时是整幅)。
        public var playerMinX: Double
        public var playerWidth: Double
        /// 播放器内容在那一块里两侧让的(竖栏那一侧的安全区)。
        public var contentLeading: Double
        public var contentTrailing: Double
        /// 铺满的封面在那一块(连同两侧让位)之外还要伸出去多少:分栏时左栏外面那条竖栏。
        public var artworkOuterLeading: Double
        public var artworkOuterTrailing: Double
        /// 右栏放什么;nil 没有右栏。
        public var sidePane: SidePane?
        /// 右栏尾侧让的安全区。
        public var sidePaneTrailing: Double
        /// 竖栏那一列排在哪一侧;nil 不排,按钮在播放页本体里。
        public var toolColumn: NowPlayingBarToolColumnPolicy.Side?
        /// 手机横屏骨架按内屏放大(`NowPlayingView.usesExpandedLandscapeCanvas`)。
        public var isExpandedCanvas: Bool

        public init(
            composition: Composition,
            playerMinX: Double,
            playerWidth: Double,
            contentLeading: Double = 0,
            contentTrailing: Double = 0,
            artworkOuterLeading: Double = 0,
            artworkOuterTrailing: Double = 0,
            sidePane: SidePane? = nil,
            sidePaneTrailing: Double = 0,
            toolColumn: NowPlayingBarToolColumnPolicy.Side? = nil,
            isExpandedCanvas: Bool = false
        ) {
            self.composition = composition
            self.playerMinX = playerMinX
            self.playerWidth = playerWidth
            self.contentLeading = contentLeading
            self.contentTrailing = contentTrailing
            self.artworkOuterLeading = artworkOuterLeading
            self.artworkOuterTrailing = artworkOuterTrailing
            self.sidePane = sidePane
            self.sidePaneTrailing = sidePaneTrailing
            self.toolColumn = toolColumn
            self.isExpandedCanvas = isExpandedCanvas
        }

        /// 播放器内容那一行有多宽(底排一排放得下几颗按这个算)。
        public var playerContentWidth: Double {
            max(0, playerWidth - contentLeading - contentTrailing)
        }
    }

    /// 内屏怎么排(同 `NowPlayingView.playerArrangement`)。右栏收没收起是播放页里临时的状态(每次打开都是开着的),
    /// 预览按开着画。
    static func innerArrangement(
        in canvas: Canvas,
        landscapeMode: NowPlayingLandscapeMode
    ) -> NowPlayingBarToolColumnPolicy.Arrangement? {
        guard canvas.arrangementAvailable,
              canvas.shape == .foldable,
              canvas.isRegularWidth,
              !canvas.isCompactHeight,
              landscapeMode == .none || landscapeMode == .standardLyrics
        else { return nil }
        if canvas.hasHorizontalFold, canvas.height > canvas.width { return .tabletop }
        return .split
    }

    /// 这一种播放页在这块画布上排成哪一副构图。`toolColumnEnabled` 是「按钮放在侧边竖栏」那个开关。
    public static func layout(
        for canvas: Canvas,
        surface: Surface,
        toolColumnEnabled: Bool,
        prefersCollapsedMinimalLyrics: Bool = false
    ) -> Layout {
        let width = canvas.width
        let height = canvas.height
        let safe = canvas.safeArea
        let whole = Layout(composition: .single, playerMinX: 0, playerWidth: width)
        // 普通 iPhone:竖屏那一副,左右不让(竖屏本来就没有左右安全区)。
        guard canvas.shape != .phonePortrait else { return whole }
        let isPhone = canvas.shape == .foldable
        let barLeading = canvas.verticalBar == .leading ? safe.leading : 0
        let barTrailing = canvas.verticalBar == .trailing ? safe.trailing : 0

        // 全屏效果是另一页、画满整屏,只把竖栏那一侧的安全区交给它的控件(`ImmersivePlayerView` 的 `verticalBarInsets`)。
        if surface == .effect {
            var layout = whole
            layout.contentLeading = barLeading
            layout.contentTrailing = barTrailing
            return layout
        }

        let layoutMode = NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: width,
            viewportHeight: height,
            prefersWideColumns: NowPlayingPlayerLayoutPolicy.prefersWideColumns(
                isRegularWidth: canvas.isRegularWidth,
                isCompactHeight: canvas.isCompactHeight,
                isPhone: isPhone
            )
        )
        let showsLyrics = surface == .lyrics || surface == .immersiveLyrics
        let landscapeMode = NowPlayingLandscapePolicy.mode(
            viewportWidth: width,
            viewportHeight: height,
            isMusicVideoActive: false,
            areLyricsVisible: canvas.isLandscape && showsLyrics,
            areLyricsImmersive: surface == .immersiveLyrics
        )
        let isRadio = surface == .radio
        let collapsesSplitForMinimalLyrics = prefersCollapsedMinimalLyrics && surface == .lyrics
            && canvas.isLandscape && !canvas.hasVerticalFold && !canvas.hasHorizontalFold
        let arrangement = isRadio || collapsesSplitForMinimalLyrics ? nil : innerArrangement(in: canvas, landscapeMode: landscapeMode)
        let usesSkeleton = NowPlayingPlayerLayoutPolicy.usesLandscapeSkeleton(
            layoutMode: layoutMode,
            landscapeMode: landscapeMode
        )
        let placement = NowPlayingBarToolColumnPolicy.placement(in: .init(
            verticalBar: canvas.verticalBar,
            isLiveRadio: isRadio,
            showsImmersiveLyrics: surface == .immersiveLyrics,
            arrangement: arrangement,
            usesLandscapeSkeleton: usesSkeleton,
            landscapeMode: landscapeMode,
            layoutMode: layoutMode
        ), isEnabled: toolColumnEnabled)
        let pane: SidePane = switch surface {
        case .lyrics: .lyrics
        case .spokenWord: .contents
        default: .queue
        }

        switch arrangement {
        case .tabletop?:
            return Layout(composition: .tabletop, playerMinX: 0, playerWidth: width)
        case .split?:
            if canvas.isLandscape {
                // 两栏各占一半,左栏只让开前沿的竖栏;铺满封面伸过那一条画到屏幕边。
                let half = width / 2
                return Layout(
                    composition: .split,
                    playerMinX: safe.leading,
                    playerWidth: max(0, half - safe.leading),
                    artworkOuterLeading: safe.leading,
                    sidePane: pane,
                    sidePaneTrailing: safe.trailing,
                    toolColumn: placement.column
                )
            }
            // 竖握摊平:只有播放器一栏,两侧让开安全区,铺满封面画到屏幕边。
            return Layout(
                composition: .single,
                playerMinX: safe.leading,
                playerWidth: max(0, width - safe.leading - safe.trailing),
                artworkOuterLeading: safe.leading,
                artworkOuterTrailing: safe.trailing,
                toolColumn: placement.column
            )
        case nil:
            break
        }

        // 全屏歌词横过来时预览照竖版那一页的样子铺满整幅,两侧让开安全区。
        if surface == .immersiveLyrics, canvas.isLandscape {
            var layout = whole
            layout.contentLeading = safe.leading
            layout.contentTrailing = safe.trailing
            return layout
        }

        let skeleton = isRadio ? isPhone && layoutMode == .compactLandscape : usesSkeleton
        if skeleton {
            let isExpanded = isPhone && canvas.isRegularWidth && !canvas.isCompactHeight
            let column = max(safe.leading, safe.trailing)
            // 内屏放大的骨架两侧都让出竖栏那么宽(整屏居中);其余按窗口安全区。
            let sides = placement.keepsClearOf != nil && isExpanded
                ? (column, column)
                : (safe.leading, safe.trailing)
            return Layout(
                composition: .landscapeSkeleton,
                playerMinX: 0,
                playerWidth: width,
                contentLeading: sides.0,
                contentTrailing: sides.1,
                toolColumn: placement.column,
                isExpandedCanvas: isExpanded
            )
        }

        if layoutMode == .wideLandscape, surface == .cover || surface == .spokenWord {
            // iPad 横屏:左半边封面与控件(栏里让开前沿安全区),右半边歌词 / 目录。
            let half = width / 2
            return Layout(
                composition: .wideColumns,
                playerMinX: safe.leading,
                playerWidth: max(0, half - safe.leading),
                sidePane: surface == .cover ? .lyrics : .contents,
                sidePaneTrailing: safe.trailing
            )
        }

        // 竖版一整幅。有系统竖栏、这一页能排那一列时播放器让开竖栏那一侧;电台、全屏歌词整屏居中;
        // 没有竖栏时按两侧安全区。
        var layout = whole
        layout.toolColumn = placement.column
        if canvas.verticalBar != nil, placement.keepsClearOf == nil {
            return layout
        }
        layout.contentLeading = safe.leading
        layout.contentTrailing = safe.trailing
        return layout
    }

    /// 竖版那一副底排一排有多宽(「播放页按钮」里底排最多几颗按它算)。手机横屏骨架没有那一排,按这台设备
    /// 竖着拿时算(扣掉竖栏),转屏前后一样;桌面半折按下半屏控件那一栏。普通 iPhone 就是屏宽。
    public static func barRowWidth(for canvas: Canvas) -> Double {
        let layout = layout(for: canvas, surface: .cover, toolColumnEnabled: false)
        switch layout.composition {
        case .single, .split, .wideColumns:
            return layout.playerContentWidth
        case .landscapeSkeleton:
            return max(0, min(canvas.width, canvas.height) - canvas.safeArea.leading - canvas.safeArea.trailing)
        case .tabletop:
            return TabletopColumnsPolicy.bottomHalf(width: canvas.width, wantsList: true).controlsWidth
        }
    }
}
