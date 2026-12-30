import Foundation

public enum MiniPlayerSwipeAction: Equatable, Sendable {
    case previous
    case next
}

public struct MiniPlayerSwipeSample: Equatable, Sendable {
    public let translationX: Double
    public let translationY: Double
    public let velocityX: Double
    public let velocityY: Double
    public let startX: Double
    public let containerWidth: Double
    public let isRightToLeft: Bool

    public init(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double,
        startX: Double,
        containerWidth: Double,
        isRightToLeft: Bool
    ) {
        self.translationX = translationX
        self.translationY = translationY
        self.velocityX = velocityX
        self.velocityY = velocityY
        self.startX = startX
        self.containerWidth = containerWidth
        self.isRightToLeft = isRightToLeft
    }
}

/// 横滑切歌的门槛与跟手位移。迷你条和播放页封面(转轮关着时)用同一套判定,只是数值不同。
public struct TrackSwipeMetrics: Equatable, Sendable {
    public let minimumGestureDistance: Double
    public let distanceThreshold: Double
    public let velocityThreshold: Double
    public let minimumFlickDistance: Double
    public let horizontalDominanceRatio: Double
    public let leadingEdgeExclusion: Double
    public let maximumFeedbackOffset: Double
    public let feedbackRatio: Double

    public static let miniPlayer = TrackSwipeMetrics(
        minimumGestureDistance: 12, distanceThreshold: 56, velocityThreshold: 650, minimumFlickDistance: 20,
        horizontalDominanceRatio: 1.25, leadingEdgeExclusion: 24, maximumFeedbackOffset: 18, feedbackRatio: 0.22
    )
    /// 播放页封面:手指在大封面上走得远,门槛和沉浸式播放页的横划切歌一样是 72 点;
    /// 跟手的是整面播放器,位移上限比迷你条大一些,仍远小于转轮翻一页,不会被当成转面。
    public static let playerArtwork = TrackSwipeMetrics(
        minimumGestureDistance: 12, distanceThreshold: 72, velocityThreshold: 650, minimumFlickDistance: 28,
        horizontalDominanceRatio: 1.25, leadingEdgeExclusion: 24, maximumFeedbackOffset: 28, feedbackRatio: 0.2
    )
}

public enum MiniPlayerSwipePolicy {
    public static let minimumGestureDistance = TrackSwipeMetrics.miniPlayer.minimumGestureDistance
    public static let distanceThreshold = TrackSwipeMetrics.miniPlayer.distanceThreshold
    public static let velocityThreshold = TrackSwipeMetrics.miniPlayer.velocityThreshold
    public static let minimumFlickDistance = TrackSwipeMetrics.miniPlayer.minimumFlickDistance
    public static let horizontalDominanceRatio = TrackSwipeMetrics.miniPlayer.horizontalDominanceRatio
    public static let leadingEdgeExclusion = TrackSwipeMetrics.miniPlayer.leadingEdgeExclusion
    public static let maximumFeedbackOffset = TrackSwipeMetrics.miniPlayer.maximumFeedbackOffset

    public static func action(
        for sample: MiniPlayerSwipeSample,
        metrics: TrackSwipeMetrics = .miniPlayer
    ) -> MiniPlayerSwipeAction? {
        guard sample.velocityX.isFinite, sample.velocityY.isFinite,
              let hint = directionHint(for: sample, metrics: metrics) else { return nil }
        let horizontalDistance = abs(sample.translationX)
        let isFlick = abs(sample.velocityX) >= metrics.velocityThreshold
            && abs(sample.velocityX) >= abs(sample.velocityY) * metrics.horizontalDominanceRatio
        // 松手前快速往回甩是撤回手势；普通的回弹和斜向松手仍按拖动距离判定。
        if isFlick, sample.translationX.sign != sample.velocityX.sign { return nil }
        let qualified = horizontalDistance >= metrics.distanceThreshold
            || (isFlick && horizontalDistance >= metrics.minimumFlickDistance)
        return qualified ? hint : nil
    }

    public static func directionHint(
        for sample: MiniPlayerSwipeSample,
        metrics: TrackSwipeMetrics = .miniPlayer
    ) -> MiniPlayerSwipeAction? {
        guard sample.translationX.isFinite, sample.translationY.isFinite, sample.startX.isFinite,
              sample.containerWidth.isFinite, sample.containerWidth > 0,
              !startsInSystemLeadingEdge(sample, metrics: metrics),
              abs(sample.translationX) >= metrics.minimumGestureDistance,
              abs(sample.translationX) >= abs(sample.translationY) * metrics.horizontalDominanceRatio else {
            return nil
        }
        return sample.translationX < 0 ? .next : .previous
    }

    public static func feedbackOffset(
        for sample: MiniPlayerSwipeSample,
        reduceMotion: Bool,
        metrics: TrackSwipeMetrics = .miniPlayer
    ) -> Double {
        guard !reduceMotion, directionHint(for: sample, metrics: metrics) != nil else { return 0 }
        return min(
            metrics.maximumFeedbackOffset,
            max(-metrics.maximumFeedbackOffset, sample.translationX * metrics.feedbackRatio)
        )
    }

    private static func startsInSystemLeadingEdge(_ sample: MiniPlayerSwipeSample, metrics: TrackSwipeMetrics) -> Bool {
        if sample.isRightToLeft {
            return sample.startX >= sample.containerWidth - metrics.leadingEdgeExclusion
        }
        return sample.startX <= metrics.leadingEdgeExclusion
    }
}

/// 一次横滑里迷你条要画的反馈(跟手位移与方向提示)。拖动时每一帧都会来,这里只做算术:
/// 能不能滑(正在播的是不是有声书,要读播放器与分类)只在这一下第一次移动时问一次,之后每帧不再问。
/// `track` 返回画面上要变的东西变没变,没变的帧调用方不必写进可观察的状态(位移顶到上限后就不再变)。
public struct MiniPlayerSwipeTracker: Equatable, Sendable {
    public private(set) var hint: MiniPlayerSwipeAction?
    public private(set) var offset: Double = 0
    /// 这一下能不能滑;nil = 还没问(手指还没动过)。
    public private(set) var allowsSwipe: Bool?
    public let metrics: TrackSwipeMetrics

    public init(metrics: TrackSwipeMetrics = .miniPlayer) {
        self.metrics = metrics
    }

    /// 拖动中的一帧。
    @discardableResult
    public mutating func track(
        _ sample: MiniPlayerSwipeSample,
        reduceMotion: Bool,
        allowsSwipe: () -> Bool
    ) -> Bool {
        let allowed = self.allowsSwipe ?? allowsSwipe()
        self.allowsSwipe = allowed
        guard allowed else { return false }
        let nextHint = MiniPlayerSwipePolicy.directionHint(for: sample, metrics: metrics)
        let nextOffset = MiniPlayerSwipePolicy.feedbackOffset(for: sample, reduceMotion: reduceMotion, metrics: metrics)
        guard nextHint != hint || nextOffset != offset else { return false }
        hint = nextHint
        offset = nextOffset
        return true
    }

    /// 松手:该切到哪一首(不切为 nil),反馈回到起始状态。不能滑的这一下松手也不切。
    public mutating func finish(_ sample: MiniPlayerSwipeSample, allowsSwipe: () -> Bool) -> MiniPlayerSwipeAction? {
        let allowed = self.allowsSwipe ?? allowsSwipe()
        self = MiniPlayerSwipeTracker(metrics: metrics)
        return allowed ? MiniPlayerSwipePolicy.action(for: sample, metrics: metrics) : nil
    }

    /// 被系统接走(贴着底边上滑回主屏)或松手后:回到起始状态。
    public mutating func reset() {
        self = MiniPlayerSwipeTracker(metrics: metrics)
    }
}
