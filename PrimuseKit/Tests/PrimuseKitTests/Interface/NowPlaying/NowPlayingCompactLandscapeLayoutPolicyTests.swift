import Foundation
import Testing
@testable import PrimuseKit

@Suite("Now Playing compact landscape layout policy")
struct NowPlayingCompactLandscapeLayoutPolicyTests {
    private typealias Policy = NowPlayingCompactLandscapeLayoutPolicy
    private typealias Metrics = NowPlayingCompactLandscapeLayoutPolicy.Metrics

    @Test func resizingTheCardMakesRoomForControlsInLandscape() {
        func metrics(_ scale: Double) -> Metrics {
            Policy.metrics(viewportWidth: 852, viewportHeight: 393, safeAreaTop: 0, safeAreaBottom: 21,
                           safeAreaLeading: 59, safeAreaTrailing: 59, prefersVolumeBar: true, artworkCardScale: scale)
        }
        let small = metrics(0.6)
        let large = metrics(1.1)
        #expect(metrics(1) == iPhone15)
        #expect(abs(small.artworkSize - iPhone15.artworkSize * 0.6) < 0.001)
        #expect(large.artworkSize > iPhone15.artworkSize)
        #expect(large.artworkSize <= large.availableContentHeight)
        #expect(large.detailColumnWidth >= Policy.minimumTransportWidth(includesEdgeToggles: true))
        #expect(abs(horizontalTotal(small) - 852) < 0.001)
        #expect(abs(horizontalTotal(large) - 852) < 0.001)
    }

    @Test("歌词在右侧时只避让右侧顶部遮挡，RTL 对称处理")
    func lyricsAvoidOcclusionsOnTheirOwnSide() {
        let metrics = Policy.metrics(
            viewportWidth: 852, viewportHeight: 393,
            safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        let lyrics = Policy.lyricsMetrics(
            viewportWidth: 852, viewportHeight: 393,
            safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        func insets(_ occlusions: [OcclusionAvoidancePolicy.Region], rtl: Bool) -> Policy.LyricsPaneInsets {
            Policy.lyricsPaneInsets(metrics: metrics, lyricsMetrics: lyrics, occlusions: occlusions, isRightToLeft: rtl)
        }
        let leading = OcclusionAvoidancePolicy.Region(x: 0, y: 0, width: 84, height: 150)
        let trailing = OcclusionAvoidancePolicy.Region(x: 768, y: 0, width: 84, height: 150)
        let bottom = OcclusionAvoidancePolicy.Region(x: 768, y: 311, width: 84, height: 82)
        #expect(insets([leading, bottom], rtl: false) == .zero)
        #expect(insets([trailing], rtl: true) == .zero)
        // 84 宽的竖栏伸进歌词栏外侧 64：栏在那一侧收进 64 + 8，不再整栏往下推 98。
        #expect(insets([trailing], rtl: false) == Policy.LyricsPaneInsets(top: 0, leading: 0, trailing: 72))
        #expect(insets([leading], rtl: true) == Policy.LyricsPaneInsets(top: 0, leading: 0, trailing: 72))
    }

    @Test("宽的遮挡区仍把歌词栏推到它下面，窄的只在那一侧收窄，RTL 对称")
    func wideOcclusionsStillPushTheLyricsPaneDown() {
        let metrics = Policy.metrics(
            viewportWidth: 852, viewportHeight: 393,
            safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        let lyrics = Policy.lyricsMetrics(
            viewportWidth: 852, viewportHeight: 393,
            safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        let wideTrailing = OcclusionAvoidancePolicy.Region(x: 552, y: 0, width: 300, height: 150)
        let wideLeading = OcclusionAvoidancePolicy.Region(x: 0, y: 0, width: 300, height: 150)
        #expect(Policy.lyricsPaneInsets(metrics: metrics, lyricsMetrics: lyrics,
            occlusions: [wideTrailing], isRightToLeft: false) == Policy.LyricsPaneInsets(top: 98, leading: 0, trailing: 0))
        #expect(Policy.lyricsPaneInsets(metrics: metrics, lyricsMetrics: lyrics,
            occlusions: [wideLeading], isRightToLeft: true) == Policy.LyricsPaneInsets(top: 98, leading: 0, trailing: 0))
        // 要收的宽度刚好在上限以内：仍按收窄处理。
        let side = lyrics.lyricsPaneWidth * Policy.lyricsPaneSideInsetMaximumFraction - 1
        let paneMaxX = 852.0 - 20
        let nearLimit = OcclusionAvoidancePolicy.Region(x: paneMaxX - side + 8, y: 0, width: side, height: 150)
        let resolved = Policy.lyricsPaneInsets(metrics: metrics, lyricsMetrics: lyrics,
            occlusions: [nearLimit], isRightToLeft: false)
        #expect(resolved.top == 0)
        #expect(abs(resolved.trailing - side) < 0.001)
    }

    @Test("全屏歌词的歌词栏从内容区上沿画起，让遮挡区时按这个栏顶算")
    func immersiveLyricsPaneSpansTheChromeRow() {
        func lyrics(spans: Bool) -> LyricsMetrics {
            Policy.lyricsMetrics(
                viewportWidth: 852, viewportHeight: 393,
                safeAreaTop: 0, safeAreaBottom: 21,
                safeAreaLeading: 59, safeAreaTrailing: 59,
                prefersVolumeBar: true,
                spansChromeRow: spans
            )
        }
        let normal = lyrics(spans: false)
        let immersive = lyrics(spans: true)
        let band = Policy.chromeButtonDiameter + Policy.chromeBottomSpacing
        #expect(normal.lyricsPaneTopOffset == band)
        #expect(normal.lyricsPaneHeight == 393 - 8 - 29 - band)
        #expect(immersive.lyricsPaneTopOffset == 0)
        #expect(immersive.lyricsPaneHeight == 393 - 8 - 29)
        // 控件栏仍排在圆钮排下面：两栏宽度、控件栏可用高度与让步结果都不变。
        #expect(immersive.availableContentHeight == normal.availableContentHeight)
        #expect(immersive.detailColumnWidth == normal.detailColumnWidth)
        #expect(immersive.lyricsPaneWidth == normal.lyricsPaneWidth)
        #expect(immersive.detailStackHeight == normal.detailStackHeight)

        let metrics = Policy.metrics(
            viewportWidth: 852, viewportHeight: 393,
            safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        let spanning = Policy.lyricsMetrics(
            viewportWidth: 852, viewportHeight: 393,
            safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true,
            spansChromeRow: true
        )
        let narrow = OcclusionAvoidancePolicy.Region(x: 768, y: 0, width: 84, height: 150)
        let wide = OcclusionAvoidancePolicy.Region(x: 552, y: 0, width: 300, height: 150)
        #expect(Policy.lyricsPaneInsets(metrics: metrics, lyricsMetrics: spanning,
            occlusions: [narrow], isRightToLeft: false) == Policy.LyricsPaneInsets(top: 0, leading: 0, trailing: 72))
        #expect(Policy.lyricsPaneInsets(metrics: metrics, lyricsMetrics: spanning,
            occlusions: [wide], isRightToLeft: false) == Policy.LyricsPaneInsets(top: 150, leading: 0, trailing: 0))
    }

    @Test("全屏歌词的渐隐：圆钮在时顶上躲开整排圆钮，藏起来后只留一小段，底下固定一段")
    func immersiveLyricsFadeFollowsTheChromeRow() {
        let band = Policy.chromeButtonDiameter + Policy.chromeBottomSpacing
        let visible = Policy.immersiveLyricsFade(chromeOverlap: band)
        #expect(visible.topClear > 0)
        #expect(visible.topClear < Policy.chromeButtonDiameter)
        #expect(visible.topClear + visible.top >= band)
        #expect(visible.accessoryTop >= band)
        #expect((28.0...32.0).contains(visible.bottom))

        let hidden = Policy.immersiveLyricsFade(chromeOverlap: 0)
        #expect(hidden.topClear == 0)
        #expect((20.0...24.0).contains(hidden.top))
        #expect(hidden.bottom == visible.bottom)
        #expect(hidden.accessoryTop == Policy.lyricsAccessoryTopPadding)

        // 栏被宽遮挡区推下去一截时，只躲还压在栏里的那一截圆钮排。
        let partial = Policy.immersiveLyricsFade(chromeOverlap: 10)
        #expect(partial.topClear == 0)
        #expect(partial.top >= 10)
        #expect(Policy.immersiveLyricsFade(chromeOverlap: .nan) == hidden)
        #expect(Policy.immersiveLyricsFade(chromeOverlap: -5) == hidden)
    }

    /// iPhone SE 3 横屏：Home 键机型，四边都没有安全区。
    private var iPhoneSE: Metrics {
        Policy.metrics(
            viewportWidth: 667,
            viewportHeight: 375,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            safeAreaLeading: 0,
            safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
    }

    /// iPhone 15 / 16 横屏：左右各 59 的传感器区，底部 21 的 Home 指示条。
    private var iPhone15: Metrics {
        Policy.metrics(
            viewportWidth: 852,
            viewportHeight: 393,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            safeAreaLeading: 59,
            safeAreaTrailing: 59,
            prefersVolumeBar: true
        )
    }

    /// iPhone 16 Pro Max 横屏。
    private var iPhone16ProMax: Metrics {
        Policy.metrics(
            viewportWidth: 956,
            viewportHeight: 440,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            safeAreaLeading: 62,
            safeAreaTrailing: 62,
            prefersVolumeBar: true
        )
    }

    /// iPhone Duo 外屏横握（Duo 模拟器实测）：系统竖栏在左，左右安全区**不对称**，左 84、右 0，底部 34。
    private var iPhoneDuoCover: Metrics {
        Policy.metrics(
            viewportWidth: 678,
            viewportHeight: 466,
            safeAreaTop: 0,
            safeAreaBottom: 34,
            safeAreaLeading: 84,
            safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
    }

    private func horizontalTotal(_ metrics: Metrics) -> Double {
        metrics.leadingInset
            + metrics.artworkColumnWidth
            + metrics.columnSpacing
            + metrics.detailColumnWidth
            + metrics.trailingInset
    }

    @Test("四个目标视口横向都不超出：两侧内边距 + 封面列 + 间距 + 右栏 ≤ 视口宽")
    func horizontalBudgetFitsEveryViewport() {
        let seTotal = horizontalTotal(iPhoneSE)
        let seLimit = 667.5
        #expect(seTotal <= seLimit)

        let phoneTotal = horizontalTotal(iPhone15)
        let phoneLimit = 852.5
        #expect(phoneTotal <= phoneLimit)

        let maxTotal = horizontalTotal(iPhone16ProMax)
        let maxLimit = 956.5
        #expect(maxTotal <= maxLimit)

        let duoTotal = horizontalTotal(iPhoneDuoCover)
        let duoLimit = 678.5
        #expect(duoTotal <= duoLimit)
    }

    @Test("左右安全区按侧消费，不假设两侧相等")
    func asymmetricSafeAreaIsConsumedPerSide() {
        let duo = iPhoneDuoCover
        #expect(duo.leadingInset == 104)
        #expect(duo.trailingInset == 20)
        // 左侧 84 的竖栏吃掉了宽度:封面从 0.38 的比例(210)让到 186,右栏正好放下两端的随机 / 循环。
        #expect(duo.artworkSize == 186)
        #expect(duo.detailColumnWidth == Policy.minimumTransportWidth(includesEdgeToggles: true))

        let phone = iPhone15
        #expect(phone.leadingInset == 79)
        #expect(phone.trailingInset == 79)
    }

    @Test("右栏宽度放得下判定为显示的那套传输键")
    func detailColumnFitsResolvedTransportRow() {
        for metrics in [iPhoneSE, iPhone15, iPhone16ProMax, iPhoneDuoCover] {
            let required = Policy.minimumTransportWidth(
                includesEdgeToggles: metrics.showsEdgeToggles
            )
            #expect(metrics.detailColumnWidth >= required)
        }
    }

    @Test("四个目标视口都放得下两端的随机 / 循环")
    func edgeTogglesFitOnEveryTargetViewport() {
        #expect(iPhoneSE.showsEdgeToggles)
        #expect(iPhone15.showsEdgeToggles)
        #expect(iPhone16ProMax.showsEdgeToggles)
        #expect(iPhoneDuoCover.showsEdgeToggles)
    }

    @Test("封面不超过可用高度，也不低于合理下限")
    func artworkStaysWithinHeightAndAboveFloor() {
        for metrics in [iPhoneSE, iPhone15, iPhone16ProMax, iPhoneDuoCover] {
            #expect(metrics.artworkSize <= metrics.availableContentHeight)
            #expect(metrics.artworkSize >= 180)
        }

        let se = iPhoneSE
        #expect(se.artworkSize > 238)
        #expect(se.artworkSize < 239)

        let proMax = iPhone16ProMax
        #expect(proMax.artworkSize > 300)
        #expect(proMax.artworkSize < 302)
    }

    @Test("可用高度很矮时封面由高度决定，不再吃满宽度")
    func artworkIsClampedByHeightOnShortViewports() {
        let shortViewport = Policy.metrics(
            viewportWidth: 900,
            viewportHeight: 220,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            safeAreaLeading: 0,
            safeAreaTrailing: 0,
            prefersVolumeBar: false
        )
        #expect(shortViewport.availableContentHeight == 152)
        #expect(shortViewport.artworkSize == 152)
    }

    @Test("纵向各块之和不超过可用高度")
    func verticalBudgetFitsEveryViewport() {
        for metrics in [iPhoneSE, iPhone15, iPhone16ProMax, iPhoneDuoCover] {
            #expect(metrics.detailStackHeight <= metrics.availableContentHeight)
        }
    }

    @Test("四个目标视口都留得下当前歌词行")
    func lyricLineFitsOnEveryTargetViewport() {
        #expect(iPhoneSE.showsLyricLine)
        #expect(iPhone15.showsLyricLine)
        #expect(iPhone16ProMax.showsLyricLine)
        #expect(iPhoneDuoCover.showsLyricLine)
        #expect(iPhoneSE.lyricLineHeight == 24)
    }

    @Test("默认字号下四个目标视口的歌名都还能占两行")
    func titleKeepsTwoLinesAtDefaultTextSize() {
        #expect(iPhoneSE.titleLineLimit == 2)
        #expect(iPhone15.titleLineLimit == 2)
        #expect(iPhone16ProMax.titleLineLimit == 2)
        #expect(iPhoneDuoCover.titleLineLimit == 2)
    }

    @Test("SE 的高度装不下音量条，Pro Max 与 Duo 外屏装得下")
    func volumeBarOnlyAppearsWhereHeightAllows() {
        #expect(!iPhoneSE.showsVolumeBar)
        #expect(!iPhone15.showsVolumeBar)
        #expect(iPhone16ProMax.showsVolumeBar)
        #expect(iPhoneDuoCover.showsVolumeBar)
    }

    @Test("设置里关掉音量条时，再高的视口也不显示")
    func volumeBarStaysHiddenWhenSettingIsOff() {
        let withoutSetting = Policy.metrics(
            viewportWidth: 956,
            viewportHeight: 440,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            safeAreaLeading: 62,
            safeAreaTrailing: 62,
            prefersVolumeBar: false
        )
        #expect(!withoutSetting.showsVolumeBar)
    }

    @Test("更窄更矮的视口先丢两端开关，再丢歌词行")
    func narrowViewportDropsEdgeTogglesAndLyricLine() {
        let narrow = Policy.metrics(
            viewportWidth: 568,
            viewportHeight: 320,
            safeAreaTop: 0,
            safeAreaBottom: 0,
            safeAreaLeading: 0,
            safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        #expect(!narrow.showsEdgeToggles)
        #expect(!narrow.showsLyricLine)
        #expect(!narrow.showsVolumeBar)
        #expect(narrow.detailColumnWidth >= 236)
    }

    private func iPhone15Metrics(textScale: Double) -> Metrics {
        Policy.metrics(
            viewportWidth: 852,
            viewportHeight: 393,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            safeAreaLeading: 59,
            safeAreaTrailing: 59,
            prefersVolumeBar: true,
            textScale: textScale
        )
    }

    @Test("动态字号等级折算：默认档是 1，辅助功能档夹在上限")
    func dynamicTypeScaleTable() {
        #expect(Policy.textScale(forDynamicTypeIndex: 3) == 1)
        #expect(Policy.textScale(forDynamicTypeIndex: 0) < 1)
        #expect(Policy.textScale(forDynamicTypeIndex: 4) > 1)
        #expect(Policy.textScale(forDynamicTypeIndex: 11) == 2)
        // 越界（读不出等级）按默认档处理，不能把布局算崩。
        #expect(Policy.textScale(forDynamicTypeIndex: -1) == 1)
        #expect(Policy.textScale(forDynamicTypeIndex: 99) == 1)
        #expect(Policy.dynamicTypeTextScales.count == 12)
    }

    @Test("让步顺序：先丢音量条，再把歌名收一行，最后才丢歌词行")
    func concessionLadderOrder() {
        // Pro Max 默认档三样都在。
        let base = iPhone16ProMax
        #expect(base.showsVolumeBar)
        #expect(base.titleLineLimit == 2)
        #expect(base.showsLyricLine)

        // 大一档：音量条先走，歌名与歌词行都留着。
        let oneStepUp = Policy.metrics(
            viewportWidth: 956,
            viewportHeight: 440,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            safeAreaLeading: 62,
            safeAreaTrailing: 62,
            prefersVolumeBar: true,
            textScale: 1.12
        )
        #expect(!oneStepUp.showsVolumeBar)
        #expect(oneStepUp.titleLineLimit == 2)
        #expect(oneStepUp.showsLyricLine)

        // 再大：歌名收成一行，歌词行还在。
        let squeezed = iPhone15Metrics(textScale: 1.12)
        #expect(!squeezed.showsVolumeBar)
        #expect(squeezed.titleLineLimit == 1)
        #expect(squeezed.showsLyricLine)
        #expect(squeezed.lyricLineHeight > 24)

        // 辅助功能档：歌词行才让出去。
        let accessibility = iPhone15Metrics(textScale: 1.65)
        #expect(accessibility.titleLineLimit == 1)
        #expect(!accessibility.showsLyricLine)
        #expect(!accessibility.showsVolumeBar)
    }

    @Test("最大字号下右栏仍然放得进可用高度")
    func largestTextScaleStillFits() {
        for scale in [1.0, 1.12, 1.35, 1.65, 2.0] {
            let metrics = iPhone15Metrics(textScale: scale)
            #expect(metrics.detailStackHeight <= metrics.availableContentHeight)
            let se = Policy.metrics(
                viewportWidth: 667,
                viewportHeight: 375,
                safeAreaTop: 0,
                safeAreaBottom: 0,
                safeAreaLeading: 0,
                safeAreaTrailing: 0,
                prefersVolumeBar: true,
                textScale: scale
            )
            #expect(se.detailStackHeight <= se.availableContentHeight)
        }
    }

    @Test("异常输入不会算出负数")
    func degenerateInputStaysNonNegative() {
        let degenerate = Policy.metrics(
            viewportWidth: 0,
            viewportHeight: 0,
            safeAreaTop: .nan,
            safeAreaBottom: -40,
            safeAreaLeading: .infinity,
            safeAreaTrailing: 0,
            prefersVolumeBar: true,
            textScale: .nan
        )
        #expect(degenerate.contentWidth == 0)
        #expect(degenerate.availableContentHeight == 0)
        #expect(degenerate.artworkSize == 0)
        #expect(degenerate.detailColumnWidth == 0)
        #expect(!degenerate.showsLyricLine)
        #expect(!degenerate.showsVolumeBar)
    }
    // MARK: - 歌词模式

    private typealias LyricsMetrics = NowPlayingCompactLandscapeLayoutPolicy.LyricsMetrics

    private struct Viewport {
        let name: String
        let width: Double
        let height: Double
        let bottom: Double
        let leading: Double
        let trailing: Double
    }

    /// 与上面四个封面模式的目标视口一一对应。
    private var lyricsViewports: [Viewport] {
        [
            Viewport(name: "SE", width: 667, height: 375, bottom: 0, leading: 0, trailing: 0),
            Viewport(name: "15", width: 852, height: 393, bottom: 21, leading: 59, trailing: 59),
            Viewport(name: "16 Pro Max", width: 956, height: 440, bottom: 21, leading: 62, trailing: 62),
            Viewport(name: "Duo cover", width: 678, height: 466, bottom: 34, leading: 84, trailing: 0),
        ]
    }

    private func lyricsMetrics(
        _ viewport: Viewport, prefersVolumeBar: Bool = true, textScale: Double = 1
    ) -> LyricsMetrics {
        Policy.lyricsMetrics(
            viewportWidth: viewport.width,
            viewportHeight: viewport.height,
            safeAreaTop: 0,
            safeAreaBottom: viewport.bottom,
            safeAreaLeading: viewport.leading,
            safeAreaTrailing: viewport.trailing,
            prefersVolumeBar: prefersVolumeBar,
            textScale: textScale
        )
    }

    private func coverMetrics(_ viewport: Viewport) -> Metrics {
        Policy.metrics(
            viewportWidth: viewport.width,
            viewportHeight: viewport.height,
            safeAreaTop: 0,
            safeAreaBottom: viewport.bottom,
            safeAreaLeading: viewport.leading,
            safeAreaTrailing: viewport.trailing,
            prefersVolumeBar: true
        )
    }

    @Test("歌词模式与封面模式共用同一块内容区，换模式时圆钮排和内边距不动")
    func lyricsModeSharesTheContentBoxWithCoverMode() {
        for viewport in lyricsViewports {
            let lyrics = lyricsMetrics(viewport)
            let cover = coverMetrics(viewport)
            #expect(lyrics.contentWidth == cover.contentWidth, "\(viewport.name)")
            #expect(lyrics.availableContentHeight == cover.availableContentHeight, "\(viewport.name)")
            #expect(lyrics.columnSpacing == cover.columnSpacing, "\(viewport.name)")
        }
    }

    @Test("歌词模式两栏加间距正好铺满内容宽度，歌词是大的那一半")
    func lyricsColumnsFillTheContentWidth() {
        for viewport in lyricsViewports {
            let metrics = lyricsMetrics(viewport)
            let total = metrics.lyricsPaneWidth + metrics.columnSpacing + metrics.detailColumnWidth
            #expect(abs(total - metrics.contentWidth) < 0.001, "\(viewport.name)")
            #expect(metrics.lyricsPaneWidth > metrics.detailColumnWidth, "\(viewport.name)")
            let floor = metrics.contentWidth * Policy.minimumLyricsPaneWidthFraction
            #expect(metrics.lyricsPaneWidth >= floor - 0.001, "\(viewport.name)")
        }
    }

    @Test("歌词模式右栏放得下判定为显示的那套传输键，且不超过宽度上限")
    func lyricsDetailColumnFitsResolvedTransportRow() {
        for viewport in lyricsViewports {
            let metrics = lyricsMetrics(viewport)
            let required = Policy.minimumTransportWidth(includesEdgeToggles: metrics.showsEdgeToggles)
            #expect(metrics.detailColumnWidth >= required, "\(viewport.name)")
            #expect(metrics.detailColumnWidth <= Policy.maximumLyricsDetailWidth, "\(viewport.name)")
        }
    }

    @Test("Pro Max 为随机 / 循环把右栏加宽，15 与 SE 让它们进更多菜单")
    func edgeTogglesOnlyWhereLyricsStayTheLargerHalf() {
        let viewports = lyricsViewports
        let se = lyricsMetrics(viewports[0])
        let fifteen = lyricsMetrics(viewports[1])
        let proMax = lyricsMetrics(viewports[2])
        #expect(!se.showsEdgeToggles)
        #expect(!fifteen.showsEdgeToggles)
        #expect(proMax.showsEdgeToggles)
        let toggleWidth = Policy.minimumTransportWidth(includesEdgeToggles: true)
        #expect(proMax.detailColumnWidth == toggleWidth)
    }

    @Test("歌词模式纵向各块之和不超过可用高度，默认字号下歌名都能占两行")
    func lyricsVerticalBudgetFitsEveryViewport() {
        for viewport in lyricsViewports {
            let metrics = lyricsMetrics(viewport)
            #expect(metrics.detailStackHeight <= metrics.availableContentHeight, "\(viewport.name)")
            #expect(metrics.titleLineLimit == 2, "\(viewport.name)")
            #expect(metrics.headerHeight >= metrics.thumbnailSize, "\(viewport.name)")
        }
    }

    @Test("歌词模式右栏比封面模式矮，四个目标视口都放得下音量条；设置关掉就不显示")
    func lyricsVolumeBarFollowsHeightAndSetting() {
        for viewport in lyricsViewports {
            #expect(lyricsMetrics(viewport).showsVolumeBar, "\(viewport.name)")
            #expect(!lyricsMetrics(viewport, prefersVolumeBar: false).showsVolumeBar, "\(viewport.name)")
        }
    }

    @Test("字号放大时歌词模式先丢音量条、再把歌名收成一行，始终不超高")
    func lyricsLadderConcedesUnderLargeText() {
        let se = lyricsViewports[0]
        var previousHeight = 0.0
        for scale in [1.0, 1.35, 1.65, 2.0] {
            let metrics = lyricsMetrics(se, textScale: scale)
            let fits = metrics.detailStackHeight <= metrics.availableContentHeight
            #expect(fits, "scale \(scale)")
            #expect(metrics.headerHeight >= previousHeight || metrics.titleLineLimit == 1, "scale \(scale)")
            previousHeight = metrics.headerHeight
        }
        let short = Policy.lyricsMetrics(
            viewportWidth: 568, viewportHeight: 300,
            safeAreaTop: 0, safeAreaBottom: 0, safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true
        )
        #expect(!short.showsVolumeBar)
    }

    @Test("歌词模式异常输入不会算出负数")
    func lyricsDegenerateInputStaysNonNegative() {
        let degenerate = Policy.lyricsMetrics(
            viewportWidth: 0,
            viewportHeight: 0,
            safeAreaTop: .nan,
            safeAreaBottom: -40,
            safeAreaLeading: .infinity,
            safeAreaTrailing: 0,
            prefersVolumeBar: true,
            textScale: .nan
        )
        #expect(degenerate.contentWidth == 0)
        #expect(degenerate.lyricsPaneWidth == 0)
        #expect(degenerate.detailColumnWidth == 0)
        #expect(!degenerate.showsEdgeToggles)
        #expect(!degenerate.showsVolumeBar)
    }

    // MARK: - iPhone Duo 内屏横握

    /// Duo 内屏横握：系统竖栏在尾侧 84，底部 20。两种推算尺寸都要摆得开。
    private func duoInner(width: Double, height: Double) -> Metrics {
        Policy.metrics(
            viewportWidth: width,
            viewportHeight: height,
            safeAreaTop: 0,
            safeAreaBottom: 20,
            safeAreaLeading: 0,
            safeAreaTrailing: 84,
            prefersVolumeBar: true,
            isExpandedCanvas: true
        )
    }

    @Test("Duo 内屏横握时封面按内屏放大，右栏仍放得下随机 / 循环和音量条")
    func expandedCanvasScalesArtworkUp() {
        for (width, height) in [(951.0, 669.0), (890.0, 626.0)] {
            let inner = duoInner(width: width, height: height)
            let contentWidth = width - 20 - 104
            #expect(inner.contentWidth == contentWidth)
            #expect(inner.artworkSize == contentWidth * Policy.expandedArtworkWidthFraction)
            #expect(inner.artworkSize <= inner.availableContentHeight)
            #expect(inner.showsEdgeToggles)
            #expect(inner.showsVolumeBar)
            #expect(inner.showsLyricLine)
            #expect(inner.titleLineLimit == 2)
            #expect(inner.detailStackHeight <= inner.availableContentHeight)
        }
    }

    /// Duo 内屏横握的歌词模式。全屏歌词时圆钮排在骨架里、两侧整屏居中（安全区按 0 算）；
    /// 普通歌词时圆钮排进了竖栏那一列，两侧都让出竖栏那么宽。
    private func duoInnerLyrics(
        width: Double, height: Double, immersive: Bool, textScale: Double = 1
    ) -> LyricsMetrics {
        Policy.lyricsMetrics(
            viewportWidth: width,
            viewportHeight: height,
            safeAreaTop: 0,
            safeAreaBottom: 20,
            safeAreaLeading: immersive ? 0 : 84,
            safeAreaTrailing: immersive ? 0 : 84,
            prefersVolumeBar: true,
            textScale: textScale,
            isExpandedCanvas: true,
            reservesChromeRow: immersive,
            spansChromeRow: immersive
        )
    }

    @Test("Duo 精简歌词接替右边的播放区，封面不挪动，竖栏开启时让出整行高度")
    func collapsedLyricsReplaceTransportWithoutMovingArtwork() {
        for (width, height) in [(951.0, 669.0), (890.0, 626.0)] {
            for scale in [0.6, 1.0, 1.1] {
                let cover = Policy.metrics(
                    viewportWidth: width, viewportHeight: height, safeAreaTop: 0, safeAreaBottom: 34,
                    safeAreaLeading: 84, safeAreaTrailing: 84, prefersVolumeBar: true,
                    isExpandedCanvas: true, artworkCardScale: scale
                )
                for column in [false, true] {
                    let lyrics = Policy.lyricsMetrics(
                        viewportWidth: width, viewportHeight: height, safeAreaTop: 0, safeAreaBottom: 34,
                        safeAreaLeading: 84, safeAreaTrailing: 84, prefersVolumeBar: true,
                        isExpandedCanvas: true, reservesChromeRow: !column, retainedArtworkWidth: cover.artworkColumnWidth
                    )
                    #expect(lyrics.detailColumnWidth == cover.artworkColumnWidth)
                    #expect(abs(lyrics.lyricsPaneWidth - cover.detailColumnWidth) < 0.001)
                    #expect(lyrics.lyricsPaneTopOffset == (column ? 0 : cover.chromeRowHeight + cover.chromeBottomSpacing))
                    #expect(cover.topInset + lyrics.lyricsPaneTopOffset + lyrics.lyricsPaneHeight + cover.bottomInset == height)
                }
            }
        }
    }

    @Test("普通横屏和全屏歌词不沿用 Duo 封面宽度")
    func retainingArtworkDoesNotChangeCompactOrImmersiveLyrics() {
        for expanded in [false, true] {
            func layout(_ width: Double?) -> LyricsMetrics {
                Policy.lyricsMetrics(
                    viewportWidth: expanded ? 951 : 852, viewportHeight: expanded ? 669 : 393,
                    safeAreaTop: 0, safeAreaBottom: 21, safeAreaLeading: 0, safeAreaTrailing: 0,
                    prefersVolumeBar: false, isExpandedCanvas: expanded,
                    spansChromeRow: expanded, retainedArtworkWidth: width
                )
            }
            #expect(layout(190) == layout(nil))
        }
    }

    @Test("Duo 内屏横握的歌词模式换成大封面，控件栏照样放得下，歌词栏占满整栏高度")
    func expandedCanvasLyricsUseALargeCover() {
        for (width, height) in [(951.0, 669.0), (890.0, 626.0)] {
            for immersive in [true, false] {
                let lyrics = duoInnerLyrics(width: width, height: height, immersive: immersive)
                let label = "\(width)x\(height) immersive=\(immersive)"
                #expect(lyrics.usesLargeArtwork, "\(label)")
                #expect(lyrics.thumbnailSize >= Policy.lyricsLargeArtworkMinimumSize, "\(label)")
                #expect(lyrics.thumbnailSize <= lyrics.detailColumnWidth, "\(label)")
                #expect(lyrics.headerHeight >= lyrics.thumbnailSize, "\(label)")
                #expect(lyrics.detailStackHeight <= lyrics.availableContentHeight, "\(label)")
                #expect(lyrics.showsVolumeBar, "\(label)")
                #expect(lyrics.titleLineLimit == 2, "\(label)")
                #expect(lyrics.lyricsPaneTopOffset == 0, "\(label)")
                #expect(lyrics.lyricsPaneHeight == height - 8 - 28, "\(label)")
                // 圆钮排在骨架里时控件栏仍让出它；进了竖栏那一列时控件栏也从上沿排起。
                let band = immersive ? Policy.chromeButtonDiameter + Policy.chromeBottomSpacing : 0
                #expect(lyrics.availableContentHeight == height - 8 - 28 - band, "\(label)")
            }
        }
        #expect(duoInnerLyrics(width: 951, height: 669, immersive: true).thumbnailSize == 293)
        #expect(duoInnerLyrics(width: 890, height: 626, immersive: true).thumbnailSize == 250)
    }

    @Test("大封面放不下时退回小封面；手机横屏一律是小封面")
    func largeLyricsCoverIsOptInAndFallsBack() {
        for viewport in lyricsViewports {
            let metrics = lyricsMetrics(viewport)
            #expect(!metrics.usesLargeArtwork, "\(viewport.name)")
            #expect(metrics.thumbnailSize == Policy.lyricsThumbnailSize, "\(viewport.name)")
        }
        let cramped = Policy.lyricsMetrics(
            viewportWidth: 951, viewportHeight: 420,
            safeAreaTop: 0, safeAreaBottom: 20, safeAreaLeading: 0, safeAreaTrailing: 0,
            prefersVolumeBar: true,
            isExpandedCanvas: true
        )
        #expect(!cramped.usesLargeArtwork)
        #expect(cramped.thumbnailSize == Policy.lyricsThumbnailSize)
        // 最大字号下仍不超高。
        let largest = duoInnerLyrics(width: 890, height: 626, immersive: true, textScale: 2)
        #expect(largest.detailStackHeight <= largest.availableContentHeight)
    }

    @Test("歌词字号随内屏的栏高放大，最多 1.3 倍；手机横屏不变")
    func lyricsFontScalesWithTheExpandedPane() {
        #expect(Policy.lyricsCanvasFontScale(paneHeight: 633, isExpandedCanvas: true) == 1.3)
        #expect(Policy.lyricsCanvasFontScale(paneHeight: 352, isExpandedCanvas: true) == 1.1)
        #expect(Policy.lyricsCanvasFontScale(paneHeight: 280, isExpandedCanvas: true) == 1)
        #expect(Policy.lyricsCanvasFontScale(paneHeight: 633, isExpandedCanvas: false) == 1)
        #expect(Policy.lyricsCanvasFontScale(paneHeight: .nan, isExpandedCanvas: true) == 1)
        for (width, height) in [(951.0, 669.0), (890.0, 626.0)] {
            let lyrics = duoInnerLyrics(width: width, height: height, immersive: true)
            let scale = Policy.lyricsCanvasFontScale(paneHeight: lyrics.lyricsPaneHeight, isExpandedCanvas: true)
            #expect(scale > 1 && scale <= Policy.maximumLyricsCanvasFontScale)
        }
    }

    @Test("不是内屏时封面比例不变")
    func expandedCanvasIsOptIn() {
        let phone = Policy.metrics(
            viewportWidth: 852,
            viewportHeight: 393,
            safeAreaTop: 0,
            safeAreaBottom: 21,
            safeAreaLeading: 59,
            safeAreaTrailing: 59,
            prefersVolumeBar: true
        )
        #expect(phone == iPhone15)
        #expect(phone.artworkSize == min(phone.contentWidth * Policy.artworkWidthFraction, phone.availableContentHeight))
    }

    // MARK: - 铺满封面

    @Test("铺满封面画到右栏起点：右栏、尾侧内边距接上去正好是整屏宽")
    func fullBleedArtworkEndsWhereTheDetailColumnStarts() {
        for (metrics, viewportWidth) in [(iPhoneSE, 667.0), (iPhone15, 852.0), (iPhone16ProMax, 956.0)] {
            let width = Policy.fullBleedArtworkWidth(metrics: metrics)
            #expect(abs(width + metrics.detailColumnWidth + metrics.trailingInset - viewportWidth) < 0.001)
        }
    }

    @Test("铺满封面的宽度：SE 282、15/16 367、Pro Max 407（含首侧安全区）")
    func fullBleedArtworkWidthOnTargetPhones() {
        #expect(abs(Policy.fullBleedArtworkWidth(metrics: iPhoneSE) - 282.26) < 0.01)
        #expect(abs(Policy.fullBleedArtworkWidth(metrics: iPhone15) - 366.72) < 0.01)
        #expect(abs(Policy.fullBleedArtworkWidth(metrics: iPhone16ProMax) - 406.96) < 0.01)
    }

    @Test("铺满封面按长边铺满后两侧裁掉的不超过整张的四分之一，渐隐只占靠右栏那一小截")
    func fullBleedArtworkKeepsMostOfTheCover() {
        for (metrics, viewportHeight) in [(iPhoneSE, 375.0), (iPhone15, 393.0), (iPhone16ProMax, 440.0)] {
            let width = Policy.fullBleedArtworkWidth(metrics: metrics)
            // 比卡片封面宽,也没有宽过整屏高度太多(那样上下会被裁)。
            #expect(width > metrics.artworkSize)
            #expect(width / viewportHeight >= 0.75)
            #expect(width / viewportHeight <= 1.05)
        }
        #expect(Policy.fullBleedTrailingFadeFraction > 0)
        #expect(Policy.fullBleedTrailingFadeFraction < 0.5)
    }

}
