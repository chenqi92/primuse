import Foundation

/// 播放页系统音量条在按住变粗、松手收回的某一刻，轨道、填充段和圆钮各画多大、画在哪。
///
/// 平时和按住两种大小各自对齐到像素，停下来时边缘是实的；两头之间按比例过渡，不逐帧取整，和 SwiftUI 排的
/// 进度条一样。逐帧取整时，弹簧收过头不到十分之一点就会跨过取整的界线、少画一个像素，收尾再跳回来，
/// 看着是缩小以后最后又放大一下。
///
/// 坐标沿着条走：x 从起点量起、朝填充方向增大，y 以条的中线为 0。
public struct VolumeTrackGeometry: Equatable, Sendable {
    /// 同一样东西平时和按住时的大小（点）。
    public struct Extent: Equatable, Sendable {
        public let resting: CGFloat
        public let active: CGFloat

        public init(resting: CGFloat, active: CGFloat) {
            self.resting = resting
            self.active = active
        }
    }

    /// 按到什么程度：0 是平时，1 是按住。
    public let progress: CGFloat
    private let start: CGPoint
    private let direction: CGFloat
    private let scale: CGFloat

    /// - Parameters:
    ///   - start: 起点在视图里的位置，像素按视图坐标对齐。
    ///   - isMirrored: 从右往左填充。
    ///   - expansion: 弹簧这一刻的值。收过头、弹过头的部分不画：松手只会一路变小，停在平时的大小；
    ///     按住只会一路变大，停在按住的大小。
    ///   - scale: 每点几个像素。
    public init(start: CGPoint, isMirrored: Bool, expansion: CGFloat, scale: CGFloat) {
        self.start = start
        direction = isMirrored ? -1 : 1
        progress = min(1, max(0, expansion))
        self.scale = max(1, scale)
    }

    /// 没有对齐像素的大小，波浪拿它当线宽。
    public func size(_ extent: Extent) -> CGFloat {
        between(extent.resting, extent.active)
    }

    /// 轨道上从 `lower` 到 `upper` 的一截。
    public func bar(from lower: CGFloat, to upper: CGFloat, height: Extent) -> CGRect {
        func span(_ height: CGFloat) -> CGRect {
            aligned(CGRect(x: lower, y: -height / 2, width: upper - lower, height: height))
        }
        return between(span(height.resting), span(height.active))
    }

    /// 圆心在 `x` 的圆钮。
    public func knob(at x: CGFloat, diameter: Extent) -> CGRect {
        func circle(_ diameter: CGFloat) -> CGRect {
            aligned(CGRect(x: x - diameter / 2, y: -diameter / 2, width: diameter, height: diameter))
        }
        return between(circle(diameter.resting), circle(diameter.active))
    }

    private func between(_ resting: CGFloat, _ active: CGFloat) -> CGFloat {
        resting * (1 - progress) + active * progress
    }

    private func between(_ resting: CGRect, _ active: CGRect) -> CGRect {
        CGRect(x: between(resting.minX, active.minX), y: between(resting.minY, active.minY),
               width: between(resting.width, active.width), height: between(resting.height, active.height))
    }

    /// 四条边各自挪到最近的像素上，SwiftUI 排 Shape 也是这样。
    private func aligned(_ rect: CGRect) -> CGRect {
        func snapped(_ value: CGFloat, from origin: CGFloat, direction: CGFloat) -> CGFloat {
            // 居中排出来的边常常正好落在半个像素上，先去掉换算误差再取整，音量停在哪圆钮都一样大。
            let pixels = ((origin + direction * value) * scale * 1_024).rounded() / 1_024
            return (pixels.rounded() / scale - origin) * direction
        }
        let minX = snapped(rect.minX, from: start.x, direction: direction)
        let maxX = snapped(rect.maxX, from: start.x, direction: direction)
        let minY = snapped(rect.minY, from: start.y, direction: 1)
        let maxY = snapped(rect.maxY, from: start.y, direction: 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
