import Testing
@testable import PrimuseKit

@Suite("播放页样式预览的画布与构图")
struct NowPlayingPreviewCanvasPolicyTests {
    private typealias Policy = NowPlayingPreviewCanvasPolicy

    @Test func invalidWindowCannotPoisonPreviewOrSimulatedFoldable() {
        var window = Self.outerLandscape
        let simulated = Policy.canvas(for: window, posture: .innerPortrait)
        window.width = .infinity
        window.height = .nan
        window.safeArea = .init(top: -1, leading: .infinity, bottom: .nan, trailing: 84)
        let result = Policy.canvas(for: window)
        #expect(result.width == 1 && result.height == 1)
        #expect(result.safeArea == .zero)
        #expect(Policy.canvas(for: window, posture: .innerPortrait) == simulated)
    }

    @Test func narrowWindowsKeepSafeSpaceAndScaleOpposingInsets() {
        var pad = Self.pad(landscape: true)
        pad.width = 81
        pad.height = 41
        pad.safeArea = .init(top: .nan, leading: .greatestFiniteMagnitude,
                             bottom: 999, trailing: .greatestFiniteMagnitude)
        let result = Policy.canvas(for: pad)
        #expect(result.safeArea == .init(top: 20, leading: 40, bottom: 20, trailing: 40))
        pad.height = 8
        #expect(Policy.canvas(for: pad).safeArea == .init(top: 7, leading: 40, bottom: 0, trailing: 40))
    }

    @Test func landscapeNotchStillUsesTheValidSideWhenTheOtherIsMissing() {
        var phone = Self.phone(landscape: true)
        phone.safeArea = .init(top: .nan, leading: 55, bottom: 21, trailing: .infinity)
        #expect(Policy.canvas(for: phone).safeArea == .init(top: 55, bottom: 34))
    }

    // MARK: 几种窗口

    /// 普通 iPhone(393 × 852,灵动岛)。
    private static func phone(landscape: Bool = false, regularWidth: Bool = false) -> Policy.Window {
        landscape
            ? .init(width: 852, height: 393, safeArea: .init(top: 0, leading: 59, bottom: 21, trailing: 59),
                    isPhone: true, isRegularWidth: regularWidth, isCompactHeight: true)
            : .init(width: 393, height: 852, safeArea: .init(top: 59, bottom: 34),
                    isPhone: true, isRegularWidth: false, isCompactHeight: false)
    }

    /// iPhone Duo 外屏竖握:系统竖栏在尾侧(84),顶上不再有状态栏。
    private static let outerPortrait = Policy.Window(
        width: 466, height: 678, safeArea: .init(top: 0, leading: 0, bottom: 20, trailing: 84),
        isPhone: true, isRegularWidth: false, isCompactHeight: false, verticalBar: .trailing,
        arrangementAvailable: true
    )

    /// iPhone Duo 外屏横握:竖栏在前沿。
    private static let outerLandscape = Policy.Window(
        width: 678, height: 466, safeArea: .init(top: 0, leading: 84, bottom: 20, trailing: 0),
        isPhone: true, isRegularWidth: false, isCompactHeight: true, verticalBar: .leading,
        arrangementAvailable: true
    )

    /// iPhone Duo 内屏横握:常规宽高,竖栏在尾侧。
    private static func inner(
        landscape: Bool = true,
        arrangement: Bool = true,
        verticalBar: NowPlayingBarToolColumnPolicy.Side? = .trailing,
        fold: Bool = false
    ) -> Policy.Window {
        .init(
            width: landscape ? 890 : 626,
            height: landscape ? 626 : 890,
            safeArea: landscape ? .init(top: 0, leading: 0, bottom: 20, trailing: 84) : .init(top: 0, bottom: 20, trailing: 84),
            isPhone: true, isRegularWidth: true, isCompactHeight: false,
            verticalBar: verticalBar, arrangementAvailable: arrangement, hasHorizontalFold: fold
        )
    }

    private static func pad(landscape: Bool, regularWidth: Bool = true) -> Policy.Window {
        .init(
            width: landscape ? 1180 : 820,
            height: landscape ? 820 : 1180,
            safeArea: .init(top: 24, bottom: 20),
            isPhone: false, isRegularWidth: regularWidth, isCompactHeight: false
        )
    }

    private static func layout(
        _ window: Policy.Window,
        _ surface: Policy.Surface = .cover,
        toolColumn: Bool = true
    ) -> Policy.Layout {
        Policy.layout(for: Policy.canvas(for: window), surface: surface, toolColumnEnabled: toolColumn)
    }

    // MARK: 普通 iPhone:和原来一样

    @Test("普通 iPhone 竖屏:窗口原样、圆角 48,一整幅不让位")
    func phonePortrait() {
        let canvas = Policy.canvas(for: Self.phone())
        #expect(canvas.shape == .phonePortrait)
        #expect(canvas.width == 393 && canvas.height == 852)
        #expect(canvas.safeArea == .init(top: 59, bottom: 34))
        #expect(canvas.cornerRadius == 48)
        for surface in [Policy.Surface.cover, .lyrics, .immersiveLyrics, .effect, .spokenWord, .radio] {
            #expect(Self.layout(Self.phone(), surface) == .init(composition: .single, playerMinX: 0, playerWidth: 393))
        }
        #expect(Policy.barRowWidth(for: canvas) == 393)
    }

    @Test("普通 iPhone 横着拿(含 Pro Max 的常规宽度):照旧转成竖屏画,灵动岛那一侧当顶,底部按 Home 指示条")
    func phoneLandscapeStaysPortrait() {
        for regular in [false, true] {
            let canvas = Policy.canvas(for: Self.phone(landscape: true, regularWidth: regular))
            #expect(canvas.shape == .phonePortrait)
            #expect(canvas.width == 393 && canvas.height == 852)
            #expect(canvas.safeArea == .init(top: 59, bottom: 34))
            #expect(Policy.layout(for: canvas, surface: .cover, toolColumnEnabled: true).composition == .single)
        }
    }

    @Test("没有刘海的 iPhone 顶上至少留 20")
    func phoneMinimumTop() {
        let window = Policy.Window(width: 375, height: 667, safeArea: .zero, isPhone: true,
                                   isRegularWidth: false, isCompactHeight: false)
        #expect(Policy.canvas(for: window).safeArea == .init(top: 20))
    }

    // MARK: iPhone Duo 外屏

    @Test("外屏竖握:按窗口画,圆角比直板略小;播放器让开竖栏,按钮排进竖栏那一列")
    func outerPortrait() {
        let canvas = Policy.canvas(for: Self.outerPortrait)
        #expect(canvas.shape == .foldable)
        #expect(canvas.width == 466 && canvas.height == 678)
        #expect(canvas.cornerRadius == Policy.foldableOuterCornerRadius)
        let cover = Self.layout(Self.outerPortrait)
        #expect(cover.composition == .single)
        #expect(cover.contentLeading == 0 && cover.contentTrailing == 84)
        #expect(cover.toolColumn == .trailing)
        // 那一列关掉:按钮回到播放器里,播放器照旧让开竖栏。
        let off = Self.layout(Self.outerPortrait, toolColumn: false)
        #expect(off.toolColumn == nil)
        #expect(off.contentTrailing == 84)
        #expect(Self.layout(Self.outerPortrait, .lyrics).toolColumn == .trailing)
        #expect(Self.layout(Self.outerPortrait, .spokenWord).toolColumn == .trailing)
        #expect(Policy.barRowWidth(for: canvas) == 382)
    }

    @Test("外屏竖握的电台与全屏歌词整屏居中、不排那一列;全屏效果只把竖栏那一侧交给控件")
    func outerPortraitOwnControls() {
        for surface in [Policy.Surface.radio, .immersiveLyrics] {
            let layout = Self.layout(Self.outerPortrait, surface)
            #expect(layout.composition == .single)
            #expect(layout.toolColumn == nil)
            #expect(layout.contentLeading == 0 && layout.contentTrailing == 0)
        }
        let effect = Self.layout(Self.outerPortrait, .effect)
        #expect(effect.toolColumn == nil)
        #expect(effect.contentTrailing == 84 && effect.contentLeading == 0)
    }

    @Test("外屏横握:手机横屏骨架,竖栏在前沿就让开前沿;底排宽度和竖握时一样")
    func outerLandscape() {
        let canvas = Policy.canvas(for: Self.outerLandscape)
        #expect(canvas.width == 678 && canvas.height == 466)
        for surface in [Policy.Surface.cover, .lyrics, .spokenWord] {
            let layout = Self.layout(Self.outerLandscape, surface)
            #expect(layout.composition == .landscapeSkeleton)
            #expect(layout.contentLeading == 84 && layout.contentTrailing == 0)
            #expect(layout.toolColumn == .leading)
            #expect(!layout.isExpandedCanvas)
        }
        let radio = Self.layout(Self.outerLandscape, .radio)
        #expect(radio.composition == .landscapeSkeleton)
        #expect(radio.toolColumn == nil)
        // 全屏歌词横过来照竖版那页铺满,两侧让开安全区。
        let immersive = Self.layout(Self.outerLandscape, .immersiveLyrics)
        #expect(immersive.composition == .single)
        #expect(immersive.contentLeading == 84)
        #expect(Policy.barRowWidth(for: canvas) == 382)
    }

    // MARK: iPhone Duo 内屏

    @Test("内屏横握分栏:左半边播放器、右半边接下来播放 / 歌词 / 目录,竖栏那一列照排")
    func innerSplit() {
        let canvas = Policy.canvas(for: Self.inner())
        #expect(canvas.cornerRadius == Policy.foldableInnerCornerRadius)
        let cover = Self.layout(Self.inner())
        #expect(cover.composition == .split)
        #expect(cover.playerMinX == 0 && cover.playerWidth == 445)
        #expect(cover.sidePane == .queue)
        #expect(cover.sidePaneTrailing == 84)
        #expect(cover.toolColumn == .trailing)
        #expect(Self.layout(Self.inner(), .lyrics).sidePane == .lyrics)
        #expect(Self.layout(Self.inner(), .spokenWord).sidePane == .contents)
        #expect(Policy.barRowWidth(for: canvas) == 445)
    }

    @Test("内屏横握:全屏歌词铺满整幅,电台走放大的横屏骨架,都不排那一列")
    func innerLandscapeOwnLayouts() {
        let immersive = Self.layout(Self.inner(), .immersiveLyrics)
        #expect(immersive.composition == .single)
        #expect(immersive.toolColumn == nil)
        let radio = Self.layout(Self.inner(), .radio)
        #expect(radio.composition == .landscapeSkeleton)
        #expect(radio.isExpandedCanvas)
        #expect(radio.toolColumn == nil)
    }

    @Test("没有分栏的构建(Xcode 27.0)里内屏横握是放大的横屏骨架")
    func innerWithoutArrangement() {
        let layout = Self.layout(Self.inner(arrangement: false, verticalBar: nil))
        #expect(layout.composition == .landscapeSkeleton)
        #expect(layout.isExpandedCanvas)
        #expect(layout.toolColumn == nil)
        #expect(layout.contentTrailing == 84)
        // 有竖栏、能排那一列时两侧都让出竖栏那么宽,整屏居中。
        let centered = Self.layout(Self.inner(arrangement: false))
        #expect(centered.contentLeading == 84 && centered.contentTrailing == 84)
        #expect(centered.toolColumn == .trailing)
    }

    @Test("内屏竖握摊平:只有播放器一栏,两侧让开安全区,铺满封面伸到屏幕边")
    func innerPortrait() {
        let layout = Self.layout(Self.inner(landscape: false))
        #expect(layout.composition == .single)
        #expect(layout.playerMinX == 0 && layout.playerWidth == 542)
        #expect(layout.artworkOuterTrailing == 84)
        #expect(layout.sidePane == nil)
        #expect(layout.toolColumn == .trailing)
    }

    @Test("桌面半折(折痕横着、竖握):上下两半的版式,不排那一列;横握时折痕不算半折")
    func tabletop() {
        let layout = Self.layout(Self.inner(landscape: false, fold: true))
        #expect(layout.composition == .tabletop)
        #expect(layout.toolColumn == nil)
        #expect(Self.layout(Self.inner(landscape: true, fold: true)).composition == .split)
        #expect(Self.layout(Self.inner(landscape: false, fold: true), .radio).composition == .single)
    }

    @Test("分屏、台前调度那种小窗圆角小一些")
    func partialWindow() {
        var window = Self.outerPortrait
        window.fillsScreen = false
        #expect(Policy.canvas(for: window).cornerRadius == Policy.partialWindowCornerRadius)
    }

    // MARK: iPad

    @Test("iPad 竖屏和原来一样:窗口原样、圆角 20、一整幅")
    func padPortrait() {
        let canvas = Policy.canvas(for: Self.pad(landscape: false))
        #expect(canvas.shape == .tablet)
        #expect(canvas.width == 820 && canvas.height == 1180)
        #expect(canvas.safeArea.top == 24)
        #expect(canvas.cornerRadius == 20)
        #expect(Self.layout(Self.pad(landscape: false)).composition == .single)
    }

    @Test("iPad 横屏按横屏画:封面那一面是左右两栏(右栏歌词),看歌词、电台照一整幅")
    func padLandscape() {
        let canvas = Policy.canvas(for: Self.pad(landscape: true))
        #expect(canvas.width == 1180 && canvas.height == 820)
        let cover = Self.layout(Self.pad(landscape: true))
        #expect(cover.composition == .wideColumns)
        #expect(cover.playerWidth == 590)
        #expect(cover.sidePane == .lyrics)
        #expect(Self.layout(Self.pad(landscape: true), .spokenWord).sidePane == .contents)
        #expect(Self.layout(Self.pad(landscape: true), .lyrics).composition == .single)
        #expect(Self.layout(Self.pad(landscape: true), .radio).composition == .single)
        #expect(Policy.barRowWidth(for: canvas) == 590)
    }

    @Test("iPad 的窄横屏小窗(紧凑宽度)走手机横屏骨架")
    func padCompactLandscapeWindow() {
        let window = Policy.Window(width: 700, height: 500, safeArea: .init(top: 24, bottom: 20),
                                   isPhone: false, isRegularWidth: false, isCompactHeight: false)
        #expect(Self.layout(window).composition == .landscapeSkeleton)
        #expect(!Self.layout(window).isExpandedCanvas)
    }

    @Test("iPhone Duo 可在设置页切换预览外屏、内屏分栏、内屏竖握与桌面半折形态")
    func duoPostureSwitching() {
        let liveInner = Self.inner(landscape: true)
        #expect(Policy.canvas(for: liveInner, posture: .automatic).matchesLiveWindow)

        let outerP = Policy.canvas(for: liveInner, posture: .outerPortrait)
        #expect(outerP.shape == .foldable && !outerP.matchesLiveWindow)
        #expect(outerP.cornerRadius == Policy.foldableOuterCornerRadius)
        #expect(Policy.layout(for: outerP, surface: .cover, toolColumnEnabled: true).composition == .single)

        let outerL = Policy.canvas(for: liveInner, posture: .outerLandscape)
        #expect(outerL.isCompactHeight && outerL.verticalBar == .leading)
        #expect(Policy.layout(for: outerL, surface: .cover, toolColumnEnabled: true).composition == .landscapeSkeleton)

        let innerL = Policy.canvas(for: Self.outerPortrait, posture: .innerLandscape)
        #expect(innerL.cornerRadius == Policy.foldableInnerCornerRadius)
        #expect(Policy.layout(for: innerL, surface: .cover, toolColumnEnabled: true).composition == .split)

        let innerP = Policy.canvas(for: liveInner, posture: .innerPortrait)
        #expect(innerP.isRegularWidth && !innerP.isLandscape)
        #expect(Policy.layout(for: innerP, surface: .cover, toolColumnEnabled: true).composition == .single)

        let tabletop = Policy.canvas(for: liveInner, posture: .tabletop)
        #expect(tabletop.hasHorizontalFold)
        #expect(Policy.layout(for: tabletop, surface: .cover, toolColumnEnabled: true).composition == .tabletop)
    }
}
