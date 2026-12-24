import PrimuseKit
import SwiftUI

/// 收起手势与翻页、切歌同时收到拖动。只在起手时读一次页面状态；封面横滑途中即使折返带出纵向位移也不下拉。
@MainActor
final class NowPlayingMinimizeDragActivity {
    typealias Policy = NowPlayingDismissGesturePolicy
    var startLocation: CGPoint?
    var axis: Policy.Axis?
    #if os(iOS)
    /// 嵌在播放页里的唱片架(`NowPlayingRecordRackRegion`):在那儿往下拉是翻到下一首,不带着整页收起。
    let recordRacks = NSHashTable<UIView>.weakObjects()
    #endif
    private(set) var maximumStartY = Policy.topStartMaximumY
    private var leadingDistance = 0.0
    private var startsOnRecordRack = false
    private var ignoresDrag = false

    func update(
        start: CGPoint, translation: CGSize, width: CGFloat, height: CGFloat, isRTL: Bool,
        isAwayFromPlayer: @autoclosure () -> Bool, showsLyrics: @autoclosure () -> Bool
    ) -> Policy.Axis? {
        if startLocation != start {
            startLocation = start
            axis = nil
            let onPanel = isAwayFromPlayer()
            maximumStartY = onPanel || showsLyrics() ? Policy.topStartMaximumY : max(Policy.topStartMaximumY, height * 0.62)
            // 在转轮侧页从边缘横滑要回到播放器。
            leadingDistance = onPanel ? .infinity : Policy.distanceFromLeadingEdge(
                startX: start.x, containerWidth: width, layoutIsRightToLeft: isRTL
            )
            startsOnRecordRack = isOnRecordRack(start)
            ignoresDrag = false
        }
        if ignoresDrag || axis != nil { return axis }
        if leadingDistance > Policy.leadingEdgeMaximumX,
           NowPlayingCarouselPolicy.recognizedAxis(translationX: translation.width, translationY: translation.height) == .horizontal {
            ignoresDrag = true
            return nil
        }
        axis = Policy.recognizedAxis(
            startY: start.y, startDistanceFromLeadingEdge: leadingDistance,
            translationTowardCenter: Policy.translationTowardCenter(translationX: translation.width, layoutIsRightToLeft: isRTL),
            translationY: translation.height, verticalStartMaximumY: maximumStartY,
            startsOnRecordRack: startsOnRecordRack
        )
        return axis
    }

    /// 起手时才量。整页展开、拉下来又弹回都是直接挪图层,SwiftUI 报过的屏幕位置可能停在半路上。
    private func isOnRecordRack(_ point: CGPoint) -> Bool {
        #if os(iOS)
        recordRacks.allObjects.contains { $0.window != nil && $0.convert($0.bounds, to: nil).contains(point) }
        #else
        false
        #endif
    }
}

extension NowPlayingMinimizeDragActivity: Equatable {
    nonisolated static func == (lhs: NowPlayingMinimizeDragActivity, rhs: NowPlayingMinimizeDragActivity) -> Bool {
        lhs === rhs
    }
}

#if os(iOS)
/// 垫在唱片架底下的空视图,只用来让收起手势认出唱片架占着哪块地方。
struct NowPlayingRecordRackRegion: UIViewRepresentable {
    let minimizeDrag: NowPlayingMinimizeDragActivity

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        minimizeDrag.recordRacks.add(view)
    }
}
#endif

/// 控件跟着整页移动，松手仍可能落在原按钮里。拖动先取消子控件的点击，
/// 外层的 simultaneousGesture 继续收起页面；不延迟下一次独立点按。
/// 播放页里能点的一块（按钮行、歌名、评分、有声书的书名与章节那一行）都套它：上下滑着收起页面、
/// 或者只是滑一下时，起手落在按钮上也不会按下去。
struct NowPlayingControlDragCancellation: ViewModifier {
    static let minimumDistance: CGFloat = 12

    func body(content: Content) -> some View {
        content.highPriorityGesture(
            DragGesture(minimumDistance: Self.minimumDistance, coordinateSpace: .global)
        )
    }
}

/// 播放页的左边沿（侧滑收起从这里起手）。进度条拿它认出「从左边往右一划、手指擦过进度条」的那一下，
/// 不拖进度（`NowPlayingInteractionPolicy.startsAtLeadingEdge`）。只有能侧滑收起的播放页给这个值。
struct NowPlayingEdgeSwipeZone: Equatable {
    /// 整个播放页的宽度，和侧滑收起手势用的是同一个（`.global` 坐标）。
    var containerWidth: CGFloat
    var isRightToLeft: Bool
    /// 收起手势本身。唱片架在它那里登记(`recordRacks`)。
    let minimizeDrag: NowPlayingMinimizeDragActivity

    func contains(globalX x: CGFloat) -> Bool {
        NowPlayingInteractionPolicy.startsAtLeadingEdge(
            startX: Double(x), containerWidth: Double(containerWidth), layoutIsRightToLeft: isRightToLeft
        )
    }
}

extension EnvironmentValues {
    @Entry var nowPlayingEdgeSwipeZone: NowPlayingEdgeSwipeZone? = nil
}

extension ProgressScrubSession {
    /// 进度条起手。按在播放头上就从播放头按位移推，不跳到手指底下，左边沿那一条里也照样能拖
    /// (歌刚开始时播放头就在那里)；别处起手照旧落到手指那里，从左边沿起手的一划整下不拖进度。
    static func starting(
        interactionID: String?, edgeSwipeZone: NowPlayingEdgeSwipeZone?, startGlobalX: CGFloat,
        trackFrame: CGRect, value: TimeInterval, duration: TimeInterval
    ) -> ProgressScrubSession {
        let onPlayhead = NowPlayingInteractionPolicy.startsOnPlayhead(
            touchX: Double(startGlobalX - trackFrame.minX), trackWidth: Double(trackFrame.width),
            value: value, duration: duration
        )
        return ProgressScrubSession(
            interactionID: interactionID,
            startsAtLeadingEdge: edgeSwipeZone?.contains(globalX: startGlobalX) == true,
            playheadAnchor: onPlayhead ? value : nil
        )
    }
}
