#if os(iOS)
import SwiftUI

/// 浮动预览的形状:宽高比、圆角、没调过时多宽、最宽多宽。播放页按真机竖屏比例,CarPlay 按车机横屏 16:9。
struct FloatingPreviewShape {
    /// 宽 ÷ 高。
    let aspect: CGFloat
    /// 预览这么宽时圆角多大。
    let cornerRadius: (CGFloat) -> CGFloat
    /// 没调过大小时多宽(按可用区域算)。
    let defaultWidth: (CGSize) -> CGFloat
    let maximumWidth: CGFloat

    static func player(_ canvas: NowPlayingPreviewCanvas) -> FloatingPreviewShape {
        FloatingPreviewShape(
            aspect: canvas.aspect,
            cornerRadius: { canvas.cornerRadius * $0 / max(canvas.size.width, 1) },
            defaultWidth: { min($0.width * 0.32, 150) },
            maximumWidth: 420
        )
    }
}
#endif
