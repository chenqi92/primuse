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
    /// 最宽多宽(按可用区域算)。
    let maximumWidth: (CGSize) -> CGFloat

    /// 竖着的画布(普通 iPhone、Duo 外屏竖握、iPad 竖屏):没调过时占三成宽、最多 150,最宽 420。
    /// 横着的宽画布(Duo 内屏、外屏横握、iPad 横屏)照这样取会把设置项盖住大半:没调过时占可用宽的三成、最多 240,
    /// 最宽不超过可用区域一半宽、一半高。
    static func player(_ canvas: NowPlayingPreviewCanvas) -> FloatingPreviewShape {
        let isWide = canvas.aspect > 1
        return FloatingPreviewShape(
            aspect: canvas.aspect,
            cornerRadius: { canvas.cornerRadius * $0 / max(canvas.size.width, 1) },
            defaultWidth: { isWide ? min($0.width * 0.3, 240) : min($0.width * 0.32, 150) },
            maximumWidth: { isWide ? min(420, $0.width * 0.5, $0.height * 0.5 * canvas.aspect) : 420 }
        )
    }
}

/// 浮动预览的位置与大小。位置存的是可移动范围里的比例(0…1),换了大小、转了屏也落在同一个相对位置。
enum FloatingPreviewWindowMetrics {
    static let positionKey = "primuse.settings.playerStylePreviewPosition"
    static let widthKey = "primuse.settings.playerStylePreviewWidth"
    static let stripHeight: CGFloat = 36
    static let stripMinimumWidth: CGFloat = 156
    static let spacing: CGFloat = 6
    static let margin: CGFloat = 10
    static let minimumWidth: CGFloat = 96

    /// 预览本身的宽:没调过时按形状给的默认宽;双指缩放后记住,夹在放得下的范围里。
    static func width(stored: Double, shape: FloatingPreviewShape, in area: CGSize) -> CGFloat {
        let maximum = max(
            minimumWidth,
            min(area.width - margin * 2, (area.height - margin * 2 - stripHeight - spacing) * shape.aspect, shape.maximumWidth(area))
        )
        let base = stored > 0 ? CGFloat(stored) : shape.defaultWidth(area)
        return min(max(base, minimumWidth), maximum)
    }

    /// 连同下面那排切换键的整块大小。
    static func size(width: CGFloat, shape: FloatingPreviewShape) -> CGSize {
        CGSize(
            width: max(width, stripMinimumWidth),
            height: width / shape.aspect + spacing + stripHeight
        )
    }

    static func fraction(_ stored: String) -> CGPoint {
        let parts = stored.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return CGPoint(x: 1, y: 1) }
        return CGPoint(x: min(max(parts[0], 0), 1), y: min(max(parts[1], 0), 1))
    }

    static func center(fraction: CGPoint, size: CGSize, in area: CGSize) -> CGPoint {
        let rangeX = max(0, area.width - size.width - margin * 2)
        let rangeY = max(0, area.height - size.height - margin * 2)
        return CGPoint(
            x: margin + size.width / 2 + rangeX * fraction.x,
            y: margin + size.height / 2 + rangeY * fraction.y
        )
    }

    static func storedPosition(center: CGPoint, size: CGSize, in area: CGSize) -> String {
        let rangeX = max(0, area.width - size.width - margin * 2)
        let rangeY = max(0, area.height - size.height - margin * 2)
        let x = rangeX > 0 ? (center.x - margin - size.width / 2) / rangeX : 1
        let y = rangeY > 0 ? (center.y - margin - size.height / 2) / rangeY : 1
        return String(format: "%.4f,%.4f", Double(min(max(x, 0), 1)), Double(min(max(y, 0), 1)))
    }

    static func frame(
        position: String,
        storedWidth: Double,
        shape: FloatingPreviewShape,
        in area: CGSize
    ) -> CGRect {
        let size = size(width: width(stored: storedWidth, shape: shape, in: area), shape: shape)
        let center = center(fraction: fraction(position), size: size, in: area)
        return CGRect(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// 预览在下半屏时,列表底下多留出一截,最后几行能滚到它上面。
    static func bottomContentMargin(for window: CGRect, in area: CGSize) -> CGFloat {
        window.midY > area.height / 2 ? area.height - window.minY + 8 : 0
    }
}
#endif
