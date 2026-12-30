#if os(macOS)
import SwiftUI

struct MacSourceWaterfallLayout: Layout {
    let minimumColumnWidth: CGFloat
    let spacing: CGFloat

    /// 上一次按哪个宽度排的。一次布局里外面的栈会按同一宽度问好几次尺寸、再摆一次,
    /// 每次都把每张卡量一遍的话,进音乐源页那一帧光量卡片就要几十毫秒。卡片内容一变
    /// (扫描进度、开关)SwiftUI 会先调 `updateCache`,这里随之清空重排。
    struct Cache {
        private static let dimensionLimit: CGFloat = 1_000_000
        var size: CGSize = .zero
        var minimum: CGFloat = 0
        var gap: CGFloat = 0
        var frames: [CGRect] = []

        mutating func measure(width proposal: CGFloat?, minimum: CGFloat, gap: CGFloat, count: Int,
                              height: (Int, CGFloat) -> CGFloat) {
            let minimum = Self.dimension(minimum, fallback: 440)
            let gap = gap.isFinite ? min(max(gap, 0), Self.dimensionLimit) : 0
            let width = Self.dimension(proposal ?? minimum, fallback: minimum)
            guard size.width != width || self.minimum != minimum || self.gap != gap || frames.count != count else { return }
            self.minimum = minimum
            self.gap = gap
            size = CGSize(width: width, height: 0)
            frames.removeAll(keepingCapacity: true)
            frames.reserveCapacity(count)
            let columns = max(1, Int((width + gap) / (minimum + gap)))
            let columnWidth = max(1, (width - CGFloat(columns - 1) * gap) / CGFloat(columns))
            var nextY = [CGFloat](repeating: 0, count: min(columns, count))
            for index in 0..<count {
                // 扫描进度改变卡片高度时，只推动同列下方的卡片。
                let column = index % columns
                let measured = height(index, columnWidth)
                let frame = CGRect(x: CGFloat(column) * (columnWidth + gap), y: nextY[column],
                                   width: columnWidth, height: measured.isFinite ? min(max(measured, 0), Self.dimensionLimit) : 0)
                nextY[column] = frame.maxY + gap
                frames.append(frame)
                size.height = max(size.height, frame.maxY)
            }
        }

        private static func dimension(_ value: CGFloat, fallback: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, 1), Self.dimensionLimit) : fallback
        }
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        measure(width: proposal.width, subviews: subviews, cache: &cache)
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        measure(width: bounds.width, subviews: subviews, cache: &cache)
        for (index, subview) in subviews.enumerated() {
            let frame = cache.frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    private func measure(width: CGFloat?, subviews: Subviews, cache: inout Cache) {
        cache.measure(width: width, minimum: minimumColumnWidth, gap: spacing, count: subviews.count) { index, width in
            subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }
    }
}
#endif
