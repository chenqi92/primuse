import Foundation

/// 打开播放队列时停到正在播放(`QueueHistoryLayout.revealsCurrentOnAppear`)之后,还要等它停稳。
///
/// 只在出现时定一次位不够:弹出页先按别的高度排一遍再落到半屏、导航栏让出的边距后到、惰性列表把没建的行
/// 从估计的高度换成量出来的,列表的几何每变一次,定好的位置就跟着偏。iOS 18 上从播放页打开队列,停在
/// 正在播放下面六七首,往下偏了将近一屏(留言 #37 / REQ-238)。
///
/// 所以打开后的一小段时间(`window`)里、用户自己动列表之前,列表的几何(可视高度、内容高度、顶上让出的边距、
/// 滚动位置)每变一次就再定一次;定位本来就在那儿时什么也不会动。用户一拖,或者过了这一小段,就不再管:
/// 开着时切歌不去抢正在看的位置。iPhone / iPad 的队列(半屏弹出页和播放页「接下来」那一面)、Mac 的队列面板
/// 和迷你播放器的队列共用。
public struct QueueRevealSettling: Equatable, Sendable {
    /// 打开后跟着几何再定位的最长时间。弹出页的出场动画约 0.5 秒,排版和惰性列表的估计在这之内落定。
    public static let window: Duration = .milliseconds(1_200)
    /// 小于这个差(点)的变化当作没变:浮点抖动不算一次变化。
    public static let tolerance: Double = 0.5
    /// 同一轮打开最多重定位的次数上限:惰性列表若在两个估计高度之间来回抖动,同步回调里 `Task.sleep` 还没机会醒来,
    /// 到上限或回到见过的几何就立刻停手,绝不在单次排版周期里死循环。
    public static let maximumCorrections = 8

    /// 列表此刻的几何。高度、边距、位置都按点。
    public struct Geometry: Equatable, Sendable {
        public var containerHeight: Double
        public var contentHeight: Double
        public var topInset: Double
        public var offset: Double

        public init(containerHeight: Double, contentHeight: Double, topInset: Double, offset: Double) {
            self.containerHeight = containerHeight
            self.contentHeight = contentHeight
            self.topInset = topInset
            self.offset = offset
        }

        func differs(from other: Geometry) -> Bool {
            abs(containerHeight - other.containerHeight) >= QueueRevealSettling.tolerance
                || abs(contentHeight - other.contentHeight) >= QueueRevealSettling.tolerance
                || abs(topInset - other.topInset) >= QueueRevealSettling.tolerance
                || abs(offset - other.offset) >= QueueRevealSettling.tolerance
        }
    }

    /// 还在停稳的这一段里:几何一变就再定一次。
    public private(set) var isSettling: Bool
    private var lastGeometry: Geometry?
    private var recentGeometries: [Geometry] = []
    private var corrections = 0

    /// - Parameter revealsOnAppear: 打开时要不要定位到正在播放;不定位(上面没有已播放)时也就不用停稳。
    public init(revealsOnAppear: Bool) {
        isSettling = revealsOnAppear
    }

    /// 列表的几何变了。返回 true 表示要再定一次位。
    /// 停稳以后不再记几何,滚动时每一帧都会来问,这里不改任何状态。
    public mutating func geometryChanged(to geometry: Geometry) -> Bool {
        guard isSettling else { return false }
        // 还没排出来(高度为 0)时定了也是白定,等排出来那一下。
        guard geometry.containerHeight > 0 else { return false }
        if let previous = lastGeometry, !geometry.differs(from: previous) {
            return false
        }
        if corrections >= Self.maximumCorrections
            || recentGeometries.dropLast().contains(where: { !geometry.differs(from: $0) }) {
            isSettling = false
            return false
        }
        lastGeometry = geometry
        corrections += 1
        recentGeometries.append(geometry)
        if recentGeometries.count > 4 {
            recentGeometries.removeFirst(recentGeometries.count - 4)
        }
        return true
    }

    /// 用户开始拖列表了:从这一刻起列表归用户。
    public mutating func userBeganScrolling() {
        isSettling = false
    }

    /// 打开后的这一小段过去了。
    public mutating func windowElapsed() {
        isSettling = false
    }
}
