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

public enum MiniPlayerSwipePolicy {
    public static let minimumGestureDistance = 12.0
    public static let distanceThreshold = 56.0
    public static let velocityThreshold = 650.0
    public static let minimumFlickDistance = 20.0
    public static let horizontalDominanceRatio = 1.25
    public static let leadingEdgeExclusion = 24.0
    public static let maximumFeedbackOffset = 18.0

    public static func action(for sample: MiniPlayerSwipeSample) -> MiniPlayerSwipeAction? {
        guard let hint = directionHint(for: sample) else { return nil }

        let horizontalDistance = abs(sample.translationX)
        let distanceQualified = horizontalDistance >= distanceThreshold
        let velocityQualified = horizontalDistance >= minimumFlickDistance
            && abs(sample.velocityX) >= velocityThreshold
            && abs(sample.velocityX) >= abs(sample.velocityY) * horizontalDominanceRatio
            && sample.translationX.sign == sample.velocityX.sign

        return distanceQualified || velocityQualified ? hint : nil
    }

    public static func directionHint(for sample: MiniPlayerSwipeSample) -> MiniPlayerSwipeAction? {
        guard !startsInSystemLeadingEdge(sample),
              abs(sample.translationX) >= minimumGestureDistance,
              abs(sample.translationX) >= abs(sample.translationY) * horizontalDominanceRatio else {
            return nil
        }
        return sample.translationX < 0 ? .next : .previous
    }

    public static func feedbackOffset(
        for sample: MiniPlayerSwipeSample,
        reduceMotion: Bool
    ) -> Double {
        guard !reduceMotion, directionHint(for: sample) != nil else { return 0 }
        return min(
            maximumFeedbackOffset,
            max(-maximumFeedbackOffset, sample.translationX * 0.22)
        )
    }

    private static func startsInSystemLeadingEdge(_ sample: MiniPlayerSwipeSample) -> Bool {
        guard sample.containerWidth > 0 else { return false }
        if sample.isRightToLeft {
            return sample.startX >= sample.containerWidth - leadingEdgeExclusion
        }
        return sample.startX <= leadingEdgeExclusion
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

    public init() {}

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
        let nextHint = MiniPlayerSwipePolicy.directionHint(for: sample)
        let nextOffset = MiniPlayerSwipePolicy.feedbackOffset(for: sample, reduceMotion: reduceMotion)
        guard nextHint != hint || nextOffset != offset else { return false }
        hint = nextHint
        offset = nextOffset
        return true
    }

    /// 松手:该切到哪一首(不切为 nil),反馈回到起始状态。不能滑的这一下松手也不切。
    public mutating func finish(_ sample: MiniPlayerSwipeSample, allowsSwipe: () -> Bool) -> MiniPlayerSwipeAction? {
        let allowed = self.allowsSwipe ?? allowsSwipe()
        self = MiniPlayerSwipeTracker()
        return allowed ? MiniPlayerSwipePolicy.action(for: sample) : nil
    }

    /// 被系统接走(贴着底边上滑回主屏)或松手后:回到起始状态。
    public mutating func reset() {
        self = MiniPlayerSwipeTracker()
    }
}
