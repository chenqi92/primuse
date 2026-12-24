#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

// MARK: - 画布

/// 预览按哪块屏幕排:此刻打开播放页时它铺开的尺寸与安全区(判定见 Kit `NowPlayingPreviewCanvasPolicy`)。
/// 普通 iPhone 一律按竖屏排;iPhone Duo 与 iPad 按窗口此刻的形状排。
///
/// 分栏、竖栏这几副构图里,播放器那一块会另取一块画布(`column(_:in:)`):宽是那一栏,两侧让位、铺满封面与背景
/// 伸出去多少都记在这里,各页预览照这几个数排。普通 iPhone 上这几个数都是 0。
struct NowPlayingPreviewCanvas: Equatable {
    var size: CGSize
    var topSafeArea: CGFloat
    var bottomSafeArea: CGFloat
    /// iPhone(含 iPhone Duo):竖版播放页能把封面铺满(iPad 竖屏太宽,照旧是卡片)。
    var isPhone: Bool
    /// 屏幕四角的圆角(按真机尺寸)。
    var cornerRadius: CGFloat
    /// 交给 Kit 挑构图的那块画布。
    var policy: NowPlayingPreviewCanvasPolicy.Canvas
    /// 正在生效的遮挡区(竖排的状态栏、前置摄像头),画布坐标;没有时为空。
    var occlusions: [OcclusionAvoidancePolicy.Region] = []

    /// 播放器内容两侧让的(竖栏那一侧的安全区)。
    var contentLeading: CGFloat = 0
    var contentTrailing: CGFloat = 0
    /// 铺满的封面伸出这一块(连同两侧让位)之外多少:分栏时左栏外面那条竖栏。
    var artworkOuterLeading: CGFloat = 0
    var artworkOuterTrailing: CGFloat = 0
    /// 背景伸出这一块多少:分栏时左栏的背景铺满整屏,右栏压在它上面。
    var backdropOuterLeading: CGFloat = 0
    var backdropOuterTrailing: CGFloat = 0
    /// 竖栏里排着那一列按钮:底排、歌名旁那一格与「更多」都在那一列里,播放页本体不再重复。
    var usesToolColumn = false
    /// 歌词跟播放器在同一栏里切换;分栏时歌词在右栏,这一栏一直是封面那一面。
    var lyricsInline = true

    var aspect: CGFloat { size.width / max(size.height, 1) }

    /// 铺满的封面两侧各伸出这一块的内容区多少(同 `NowPlayingView.portraitCoverMiddleContent` 的 bleed)。
    var artworkBleedLeading: CGFloat { contentLeading + artworkOuterLeading }
    var artworkBleedTrailing: CGFloat { contentTrailing + artworkOuterTrailing }

    /// 竖版用「封面吃掉剩余高度」的排法(同 `NowPlayingView.portraitArtworkFillsTallCanvas`):iPad 与 Duo 内屏
    /// 这类不是窄手机的画布,并且高到控件间距已拉满。普通 iPhone 竖屏(含 Pro Max)不走这条。
    var fillsTallCanvas: Bool {
        (policy.isRegularWidth || !isPhone) && size.height >= 950
    }

    /// 底排一排放得下几颗(「播放页按钮」里最多几颗也按它算)。普通 iPhone 就是屏宽那一排,和原来一样。
    var barCapacity: Int {
        NowPlayingBarMetrics.capacity(forWidth: NowPlayingPreviewCanvasPolicy.barRowWidth(for: policy))
    }

    /// 传输键一行的大小(同 `NowPlayingView.transportSizes`)。
    var transportSizes: NowPlayingTransportRowPolicy.Sizes {
        NowPlayingTransportRowPolicy.sizes(isFoldable: policy.shape == .foldable, height: policy.height)
    }

    /// 贴着屏幕上沿那一排圆钮(全屏歌词顶上那排)两侧要让开遮挡区多少(同 `NowPlayingView.portraitInsets`
    /// 的 immersiveTopRow)。没有遮挡区时都是 0。
    var topRowClearance: (leading: CGFloat, trailing: CGFloat) {
        guard !occlusions.isEmpty else { return (0, 0) }
        let clearance = OcclusionAvoidancePolicy.sideClearance(
            regions: occlusions,
            bandMinY: 0,
            bandMaxY: Double(max(topSafeArea, 10) + 8 + 44),
            width: Double(policy.width)
        )
        return (CGFloat(clearance.leading), CGFloat(clearance.trailing))
    }

    /// 这一副构图里播放器那一块的画布:宽是那一栏,背景伸到整屏两侧。
    func column(_ layout: NowPlayingPreviewCanvasPolicy.Layout, lyricsInline: Bool = true) -> NowPlayingPreviewCanvas {
        var canvas = self
        let minX = CGFloat(layout.playerMinX)
        let width = CGFloat(layout.playerWidth)
        canvas.size = CGSize(width: width, height: size.height)
        canvas.contentLeading = CGFloat(layout.contentLeading)
        canvas.contentTrailing = CGFloat(layout.contentTrailing)
        canvas.artworkOuterLeading = CGFloat(layout.artworkOuterLeading)
        canvas.artworkOuterTrailing = CGFloat(layout.artworkOuterTrailing)
        canvas.backdropOuterLeading = minX
        canvas.backdropOuterTrailing = max(0, size.width - minX - width)
        canvas.usesToolColumn = layout.toolColumn != nil
        canvas.lyricsInline = lyricsInline
        return canvas
    }

    /// 此刻的画布。`verticalBar` 从环境 `\.pmVerticalBarEdge` 读,`probe` 是 `nowPlayingPreviewWindowProbe` 量到的
    /// 遮挡区与折痕;两样都不给时(普通 iPhone、iPad 上)结果一样。
    @MainActor
    static func current(
        verticalBar: HorizontalEdge? = nil,
        layoutDirection: LayoutDirection = .leftToRight,
        probe: NowPlayingPreviewWindowProbe = NowPlayingPreviewWindowProbe(),
        posture: NowPlayingPreviewCanvasPolicy.DuoPosture = .automatic
    ) -> NowPlayingPreviewCanvas {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        let screen = scene?.screen.bounds.size ?? CGSize(width: 393, height: 852)
        let bounds = window?.bounds.size ?? screen
        let insets = window?.safeAreaInsets ?? .zero
        let traits = window?.traitCollection ?? scene?.traitCollection
        let isRightToLeft = layoutDirection == .rightToLeft
        let fillsScreen = abs(min(bounds.width, bounds.height) - min(screen.width, screen.height)) < 1
            && abs(max(bounds.width, bounds.height) - max(screen.width, screen.height)) < 1
        let policy = NowPlayingPreviewCanvasPolicy.canvas(for: .init(
            width: Double(bounds.width),
            height: Double(bounds.height),
            safeArea: .init(
                top: Double(insets.top),
                leading: Double(isRightToLeft ? insets.right : insets.left),
                bottom: Double(insets.bottom),
                trailing: Double(isRightToLeft ? insets.left : insets.right)
            ),
            isPhone: UIDevice.current.userInterfaceIdiom == .phone,
            isRegularWidth: traits?.horizontalSizeClass == .regular,
            isCompactHeight: traits?.verticalSizeClass == .compact,
            verticalBar: verticalBar.map(NowPlayingBarToolColumnPolicy.Side.init),
            arrangementAvailable: PMArrangement.isAvailable,
            hasHorizontalFold: probe.hasHorizontalFold,
            hasVerticalFold: probe.hasVerticalFold,
            fillsScreen: fillsScreen
        ), posture: posture)
        return NowPlayingPreviewCanvas(
            size: CGSize(width: policy.width, height: policy.height),
            topSafeArea: CGFloat(policy.safeArea.top),
            bottomSafeArea: CGFloat(policy.safeArea.bottom),
            isPhone: policy.isPhone,
            cornerRadius: CGFloat(policy.cornerRadius),
            policy: policy,
            occlusions: policy.shape == .foldable && policy.matchesLiveWindow ? probe.occlusions : []
        )
    }
}

extension NowPlayingPreviewCanvasPolicy.DuoPosture {
    var titleKey: LocalizedStringKey {
        switch self {
        case .automatic: "duo_posture_automatic"
        case .outerPortrait: "duo_posture_outer_portrait"
        case .outerLandscape: "duo_posture_outer_landscape"
        case .innerLandscape: "duo_posture_inner_landscape"
        case .innerPortrait: "duo_posture_inner_portrait"
        case .tabletop: "duo_posture_tabletop"
        }
    }

    var symbol: String {
        switch self {
        case .automatic: "rectangle.on.rectangle.angled"
        case .outerPortrait: "iphone"
        case .outerLandscape: "iphone.landscape"
        case .innerLandscape: "rectangle.split.2x1"
        case .innerPortrait: "rectangle.portrait"
        case .tabletop: "rectangle.split.1x2"
        }
    }
}

extension NowPlayingPreviewSurface {
    /// 交给 Kit 挑构图的那一种。
    var policySurface: NowPlayingPreviewCanvasPolicy.Surface {
        switch self {
        case .cover: .cover
        case .lyrics: .lyrics
        case .immersiveLyrics: .immersiveLyrics
        case .effect: .effect
        case .audiobook, .podcast: .spokenWord
        case .radio: .radio
        }
    }
}

// MARK: - 量窗口

/// 预览所在窗口里量到的:遮挡区(窗口坐标)与有没有横着的折痕(桌面半折)。iPhone Duo 以外、
/// Xcode 27.0 构建里都是空的。`size` 只用来在开合、转屏、分屏改尺寸时让预览重新取一次画布。
struct NowPlayingPreviewWindowProbe: Equatable {
    var size: CGSize = .zero
    var occlusions: [OcclusionAvoidancePolicy.Region] = []
    var hasHorizontalFold = false
    var hasVerticalFold = false
}

extension View {
    /// 在背后铺一块忽略安全区的量尺,窗口变了(开合、转屏、分屏、半折)就把新的量值写回 `probe`。
    func nowPlayingPreviewWindowProbe(_ probe: Binding<NowPlayingPreviewWindowProbe>) -> some View {
        background {
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                let divisions = PMReservedRegions.activeDivisions(in: proxy)
                let value = NowPlayingPreviewWindowProbe(
                    size: proxy.size,
                    occlusions: PMReservedRegions.activeOcclusions(in: proxy).map {
                        OcclusionAvoidancePolicy.Region(
                            x: $0.minX + Double(origin.x),
                            y: $0.minY + Double(origin.y),
                            width: $0.width,
                            height: $0.height
                        )
                    },
                    hasHorizontalFold: divisions.contains { $0.width > $0.height },
                    hasVerticalFold: divisions.contains { $0.height > $0.width }
                )
                Color.clear
                    .onChange(of: value, initial: true) { _, newValue in
                        probe.wrappedValue = newValue
                    }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
#endif
