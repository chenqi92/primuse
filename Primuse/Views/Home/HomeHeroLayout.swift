#if os(iOS)
import SwiftUI
import PrimuseKit

/// 轮播、歌名、两个按钮怎么摆。竖屏从上到下;紧凑高度时歌名和按钮是左边一栏,
/// 在轮播旁边竖向居中。转屏只换摆法、不换视图:封面上挂着长按菜单,菜单关闭途中
/// 换掉承载它的视图会闪退。子视图依次是轮播、歌名、按钮(没有按钮也行)。
struct HomeHeroLayout: Layout {
    let metrics: HomeHeroCarouselMetrics

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? metrics.layoutWidth
        return CGSize(width: width, height: arrangement(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrangement(width: bounds.width, subviews: subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrangement(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], height: CGFloat) {
        func height(_ index: Int, width: CGFloat) -> CGFloat {
            guard subviews.indices.contains(index) else { return 0 }
            return subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
        let carouselHeight = metrics.carouselHeight
        let hasButtons = subviews.count > 2
        if metrics.isCompactHeight {
            let infoX = HomeHeroCarouselMetrics.compactInfoLeading
            let infoWidth = min(metrics.infoWidth, max(0, width - infoX))
            let carouselX = infoX + infoWidth + HomeHeroCarouselMetrics.compactGap
            let captionHeight = height(1, width: infoWidth)
            let buttonsHeight = height(2, width: infoWidth)
            let gap = hasButtons ? HomeHeroCarouselMetrics.compactButtonsTopSpacing : 0
            let infoHeight = captionHeight + gap + buttonsHeight
            let total = max(carouselHeight, infoHeight)
            let infoTop = ((total - infoHeight) / 2).rounded()
            return ([
                CGRect(
                    x: carouselX,
                    y: ((total - carouselHeight) / 2).rounded(),
                    width: max(0, width - carouselX),
                    height: carouselHeight
                ),
                CGRect(x: infoX, y: infoTop, width: infoWidth, height: captionHeight),
                CGRect(x: infoX, y: infoTop + captionHeight + gap, width: infoWidth, height: buttonsHeight),
            ], total)
        }
        let captionTop = carouselHeight + HomeHeroCarouselMetrics.captionTopSpacing
        let captionHeight = height(1, width: width)
        let buttonsTop = captionTop + captionHeight + HomeHeroCarouselMetrics.buttonsTopSpacing
        let buttonsHeight = height(2, width: width)
        return ([
            CGRect(x: 0, y: 0, width: width, height: carouselHeight),
            CGRect(x: 0, y: captionTop, width: width, height: captionHeight),
            CGRect(x: 0, y: buttonsTop, width: width, height: buttonsHeight),
        ], hasButtons ? buttonsTop + buttonsHeight : captionTop + captionHeight)
    }
}

/// 轮播的尺寸。首页加载占位也按它画,换成真内容时高度不跳。
struct HomeHeroCarouselMetrics {
    static let cornerRadius: CGFloat = 18
    /// 还没量到宽度的第一帧按常见手机宽度排。
    static let fallbackWidth: CGFloat = 393

    /// 整块的宽度。
    let layoutWidth: CGFloat
    /// 轮播那一块的宽度:竖屏就是整块,紧凑高度时是左边一栏以外的部分。
    let viewportWidth: CGFloat
    let cardSide: CGFloat
    /// 紧凑高度(手机横屏、Duo 外屏横握):歌名和按钮在左边一栏。
    let isCompactHeight: Bool
    /// 左边一栏的宽度,竖屏时为 0。
    let infoWidth: CGFloat

    /// - Parameter compactCanvasHeight: 紧凑高度时首页画布的高度;nil 是竖屏、iPad。
    init(viewportWidth: CGFloat, compactCanvasHeight: CGFloat? = nil) {
        let width = viewportWidth > 0 ? viewportWidth : Self.fallbackWidth
        layoutWidth = width
        guard let compactCanvasHeight else {
            self.viewportWidth = width
            let proposed = (width * 0.5).rounded()
            cardSide = min(max(proposed, 160), 300)
            isCompactHeight = false
            infoWidth = 0
            return
        }
        isCompactHeight = true
        // 封面加上下留给阴影的地方压在画布高度的四成以内;轮播那块宽到放得下两边各几张,
        // 剩下的给左边一栏(太宽时按钮会拉得很长,封顶 360,多出来的还给轮播)。
        let height = compactCanvasHeight > 0 ? compactCanvasHeight : Self.fallbackWidth
        let available = max(0, width - Self.compactInfoLeading - Self.compactGap)
        var side = min(max((height * 0.4 - 2 * Self.verticalBleed).rounded(), 96), 150)
        var carousel = min((side * 2.6).rounded(), max(0, available - Self.compactMinimumInfoWidth))
        let info = min(available - carousel, Self.compactMaximumInfoWidth)
        carousel = available - info
        side = min(side, (carousel / 2.5).rounded(.down))
        self.viewportWidth = carousel
        cardSide = max(side, 0)
        infoWidth = info
    }

    /// 相邻两张在滚动方向上相隔的距离:手指挪多远,邻居就差不多挪到正中,不像隔着齿轮。
    /// 至少一点:紧凑高度、画布又极窄时封面会算成零,拿零去除滚动位置得到的不是数,换成第几张时闪退。
    var step: CGFloat { max(1, (cardSide * 0.56).rounded()) }
    var spacing: CGFloat { step - cardSide }
    /// 第一张、最后一张也能停在正中。
    var sideMargin: CGFloat { max(0, (viewportWidth - cardSide) / 2) }
    /// 给阴影和转开后变高的近边留的上下空间。
    var verticalBleed: CGFloat { Self.verticalBleed }
    private static let verticalBleed: CGFloat = 16
    /// 封面与下面歌名之间的距离。
    static let captionTopSpacing: CGFloat = 4
    /// 歌名与下面两个按钮之间的距离。
    static let buttonsTopSpacing: CGFloat = 16
    var carouselHeight: CGFloat { cardSide + verticalBleed * 2 }

    /// 紧凑高度时左边一栏离边缘多远(和下面各区块的标题对齐)、和轮播隔多远、歌名与按钮隔多远。
    static let compactInfoLeading: CGFloat = 20
    static let compactGap: CGFloat = 8
    static let compactButtonsTopSpacing: CGFloat = 14
    private static let compactMinimumInfoWidth: CGFloat = 200
    private static let compactMaximumInfoWidth: CGFloat = 360
    /// 左边一栏窄于这个宽度时两个按钮上下叠。
    private static let sideBySideButtonsMinimumWidth: CGFloat = 320

    var stacksButtons: Bool {
        isCompactHeight && infoWidth < Self.sideBySideButtonsMinimumWidth
    }
}
#endif
