import SwiftUI

/// 界面编辑里每个区块外面那圈编辑框左右各缩进多少(`HomeView.editorBlockFrame`)。
enum HomeEditorBlockMetrics {
    static let horizontalInset: CGFloat = 12

    /// 编辑框里面还剩多宽:顶部封面墙在编辑页里按这个宽度排。
    static func contentWidth(canvasWidth: CGFloat, editorMode: Bool) -> CGFloat {
        editorMode ? canvasWidth - 2 * horizontalInset : canvasWidth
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
