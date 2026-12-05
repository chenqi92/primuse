import SwiftUI

/// 界面编辑里每个区块外面那圈编辑框左右各缩进多少(`HomeView.editorBlockFrame`)。
enum HomeEditorBlockMetrics {
    static let horizontalInset: CGFloat = 12

    /// 编辑框里面还剩多宽:顶部封面墙在编辑页里按这个宽度排。
    static func contentWidth(canvasWidth: CGFloat, editorMode: Bool) -> CGFloat {
        editorMode ? canvasWidth - 2 * horizontalInset : canvasWidth
    }
}

extension View {
    /// 首页滚动区里整页内容的外框:宽度就是给它的宽度,里面哪块比它宽也不往外报。
    ///
    /// 首页画布量的是滚动区的宽度,滚动区的宽度又跟着内容报上来的宽度走;没有下限的
    /// `frame(maxWidth: .infinity)` 会把子视图的宽度原样往上报。哪块内容的宽度是按画布算的,
    /// 它一比给它的地方宽,量到的画布就跟着变宽,内容再按更宽的画布排,一圈圈撑到上限:
    /// 每撑一圈整页重排一遍,页面卡住,撑完以后各区块被挤到屏幕外面。下限给 0,这一圈就断在这里。
    func homeCanvasContentFrame() -> some View {
        frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

#if os(iOS)
extension View {
    /// 封面墙卡片(和它的占位)的外框:最宽 `cardWidth`、高度固定;给它的地方更窄时跟着变窄,
    /// 不按自己的宽度去撑外面。
    ///
    /// 尺寸按首页画布的宽度算,卡片要是写死这个宽度,放进比画布窄的地方(界面编辑里外面多一圈编辑框)
    /// 就比给它的地方宽,把整页撑宽;量到的画布跟着变宽,卡片再按更宽的画布算,一路撑到宽度上限,
    /// 别的区块的标题和内容都被挤到屏幕外面,只剩一条条空白。
    func homeHeroCoverWallCardFrame(_ metrics: HomeHeroCoverWallMetrics) -> some View {
        frame(minWidth: 0, maxWidth: metrics.cardWidth, minHeight: metrics.cardHeight, maxHeight: metrics.cardHeight)
    }
}
#endif
