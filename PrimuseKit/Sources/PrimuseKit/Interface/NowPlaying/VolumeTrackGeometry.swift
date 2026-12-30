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
            self.resting = resting.isFinite ? max(0, resting) : 0
            self.active = active.isFinite ? max(0, active) : 0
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
        self.start = CGPoint(x: start.x.isFinite ? start.x : 0, y: start.y.isFinite ? start.y : 0)
        direction = isMirrored ? -1 : 1
        progress = expansion.isFinite ? min(1, max(0, expansion)) : 0
        self.scale = scale.isFinite ? max(1, scale) : 1
    }

    /// 没有对齐像素的大小，波浪拿它当线宽。
    public func size(_ extent: Extent) -> CGFloat {
        let value = between(extent.resting, extent.active)
        return value.isFinite ? value : 0
    }

    /// 轨道上从 `lower` 到 `upper` 的一截。
    public func bar(from lower: CGFloat, to upper: CGFloat, height: Extent) -> CGRect {
        let width = upper - lower
        // 音量降到零时填充宽度为零，仍要跟随轨道一起收细。
        guard width.isFinite, width >= 0 else { return .zero }
        func span(_ height: CGFloat) -> CGRect {
            aligned(CGRect(x: lower, y: -height / 2, width: width, height: height))
        }
        return between(span(height.resting), span(height.active))
    }

    /// 圆心在 `x` 的圆钮。
    public func knob(at x: CGFloat, diameter: Extent) -> CGRect {
        guard x.isFinite else { return .zero }
        func circle(_ diameter: CGFloat) -> CGRect {
            aligned(CGRect(x: x - diameter / 2, y: -diameter / 2, width: diameter, height: diameter))
        }
        return between(circle(diameter.resting), circle(diameter.active))
    }

    private func between(_ resting: CGFloat, _ active: CGFloat) -> CGFloat {
        resting * (1 - progress) + active * progress
    }

    private func between(_ resting: CGRect, _ active: CGRect) -> CGRect {
        let result = CGRect(
            x: between(resting.origin.x, active.origin.x), y: between(resting.origin.y, active.origin.y),
            width: between(resting.size.width, active.size.width), height: between(resting.size.height, active.size.height)
        )
        guard result.origin.x.isFinite, result.origin.y.isFinite, result.maxX.isFinite, result.maxY.isFinite,
              result.size.width >= 0, result.size.height >= 0 else { return .zero }
        return result
    }

    /// 半像素一律向较大的屏幕坐标取整，两边跨过零点时也遵循同一个方向。
    private func aligned(_ rect: CGRect) -> CGRect {
        func axis(_ start: CGFloat, length: CGFloat, origin: CGFloat, direction: CGFloat) -> (position: CGFloat, size: CGFloat) {
            func snapped(_ value: CGFloat) -> CGFloat {
                let pixels = (origin + direction * value) * scale
                let quantized = (pixels * 1_024 + 0.5).rounded(.down) / 1_024
                return (quantized + 0.5).rounded(.down)
            }

            let first = snapped(start)
            let pixels = length * scale
            // 整像素长度只对齐一条边，避免两端在量化边界受到不同的浮点误差。
            let span = abs(pixels - pixels.rounded()) < 1e-9
                ? pixels.rounded()
                : (snapped(start + length) - first) * direction
            return ((first / scale - origin) * direction, span / scale)
        }

        let x = axis(rect.origin.x, length: rect.size.width, origin: start.x, direction: direction)
        let y = axis(rect.origin.y, length: rect.size.height, origin: start.y, direction: 1)
        return CGRect(x: x.position, y: y.position, width: x.size, height: y.size)
    }
}
