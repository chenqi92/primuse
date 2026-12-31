import Foundation

public enum ProgressScrubGestureIntent: Equatable, Sendable {
    case undecided
    case horizontal
    case vertical
}

/// Volume changes are relative to touch-down, and only start after horizontal intent is clear.
public struct VolumeScrubSession: Equatable, Sendable {
    public let initialValue: Double
    public let trackWidth: Double
    public private(set) var intent: ProgressScrubGestureIntent = .undecided

    public init(initialValue: Double, trackWidth: Double) {
        self.initialValue = initialValue
        self.trackWidth = trackWidth
    }

    public mutating func update(horizontalTranslation: Double, verticalTranslation: Double) -> Double? {
        intent = NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: intent, horizontalTranslation: horizontalTranslation,
            verticalTranslation: verticalTranslation
        )
        guard intent == .horizontal, initialValue.isFinite,
              horizontalTranslation.isFinite, trackWidth.isFinite, abs(trackWidth) > 0 else { return nil }
        return min(max(initialValue + horizontalTranslation / trackWidth, 0), 1)
    }
}

/// Persistent state for one progress-bar drag. Unlike `GestureState`, this
/// value remains available to the gesture's end callback, so the track that
/// began the interaction can be verified before committing a seek.
public struct ProgressScrubSession: Equatable, Sendable {
    public let interactionID: String?
    public private(set) var intent: ProgressScrubGestureIntent = .undecided
    public private(set) var preview: TimeInterval?
    private var touchDownLocation: Double?
    /// 按在播放头上起手时播放头的时间:拖动按位移从这里推,不跳到手指底下。
    private let playheadAnchor: TimeInterval?
    /// 没拖开、原地松手也跳过去:Mac 上用鼠标点进度条。手机上手指容易碰到,点一下不跳。
    private let seeksOnClick: Bool

    /// `startsAtLeadingEdge`:起手点落在播放页左边沿那一条里(`NowPlayingInteractionPolicy.startsAtLeadingEdge`)。
    /// 那一下是侧滑收起、手指刚好擦过进度条,整下都不预览、不跳(当成「不是横着拖」)。
    /// `playheadAnchor`:起手按在播放头上(`NowPlayingInteractionPolicy.startsOnPlayhead`)时它的时间。
    /// 歌刚开始时播放头就在左边沿那一条里,按着它拖是有意拖进度,不再拦下。
    public init(
        interactionID: String?, startsAtLeadingEdge: Bool = false, playheadAnchor: TimeInterval? = nil,
        seeksOnClick: Bool = false
    ) {
        self.interactionID = interactionID
        self.seeksOnClick = seeksOnClick
        self.playheadAnchor = playheadAnchor?.isFinite == true ? playheadAnchor : nil
        if startsAtLeadingEdge, self.playheadAnchor == nil { intent = .vertical }
    }

    public mutating func update(
        horizontalTranslation: Double,
        verticalTranslation: Double,
        location: Double,
        trackWidth: Double,
        duration: TimeInterval
    ) {
        if touchDownLocation == nil, location.isFinite, horizontalTranslation.isFinite {
            touchDownLocation = location - horizontalTranslation
        }
        intent = resolvedIntent(
            horizontalTranslation: horizontalTranslation,
            verticalTranslation: verticalTranslation
        )
        guard intent == .horizontal else {
            preview = nil
            return
        }
        preview = scrubbedValue(
            horizontalTranslation: horizontalTranslation, location: location,
            trackWidth: trackWidth, duration: duration
        )
    }

    public func committedValue(
        currentInteractionID: String?,
        horizontalTranslation: Double,
        verticalTranslation: Double,
        location: Double,
        trackWidth: Double,
        duration: TimeInterval
    ) -> TimeInterval? {
        let finalIntent = resolvedIntent(
            horizontalTranslation: horizontalTranslation,
            verticalTranslation: verticalTranslation
        )
        if seeksOnClick, finalIntent == .undecided, interactionID == currentInteractionID {
            return NowPlayingInteractionPolicy.scrubValue(location: location, trackWidth: trackWidth, duration: duration)
        }
        guard NowPlayingInteractionPolicy.shouldCommitScrub(
            intent: finalIntent,
            startedInteractionID: interactionID,
            currentInteractionID: currentInteractionID
        ) else { return nil }
        return scrubbedValue(
            horizontalTranslation: horizontalTranslation, location: location,
            trackWidth: trackWidth, duration: duration
        )
    }

    private func scrubbedValue(
        horizontalTranslation: Double, location: Double, trackWidth: Double, duration: TimeInterval
    ) -> TimeInterval? {
        if let playheadAnchor {
            return NowPlayingInteractionPolicy.relativeScrubValue(
                from: playheadAnchor, horizontalTranslation: horizontalTranslation,
                trackWidth: trackWidth, duration: duration
            )
        }
        return NowPlayingInteractionPolicy.scrubValue(
            location: touchDownLocation.map { $0 + horizontalTranslation } ?? location,
            trackWidth: trackWidth,
            duration: duration
        )
    }

    private func resolvedIntent(
        horizontalTranslation: Double,
        verticalTranslation: Double
    ) -> ProgressScrubGestureIntent {
        guard horizontalTranslation.isFinite, verticalTranslation.isFinite else { return .vertical }
        let resolved = NowPlayingInteractionPolicy.scrubGestureIntent(
            currentIntent: intent, horizontalTranslation: horizontalTranslation,
            verticalTranslation: verticalTranslation
        )
        // A downward dismissal can start with a short sideways movement.
        if resolved == .horizontal,
           abs(verticalTranslation) >= NowPlayingInteractionPolicy.minimumScrubDistance,
           abs(verticalTranslation) > abs(horizontalTranslation) * 1.25 {
            return .vertical
        }
        return resolved
    }
}

/// Pure interaction rules shared by the Now Playing UI and its regressions.
public enum NowPlayingInteractionPolicy {
    public enum MiniPlayerExpansionAnchor: Sendable {
        case top
        case bottom
    }

    public static func miniPlayerExpansionAnchor(
        frame: CGRect,
        expandedHeight: CGFloat,
        visibleFrame: CGRect
    ) -> MiniPlayerExpansionAnchor {
        let additionalHeight = max(0, expandedHeight - frame.height)
        let spaceBelow = frame.minY - visibleFrame.minY
        let spaceAbove = visibleFrame.maxY - frame.maxY
        return spaceBelow >= additionalHeight || spaceBelow >= spaceAbove ? .top : .bottom
    }

    public static func miniPlayerFrame(
        currentFrame: CGRect,
        targetHeight: CGFloat,
        visibleFrame: CGRect,
        anchor: MiniPlayerExpansionAnchor
    ) -> CGRect {
        let height = min(targetHeight, visibleFrame.height)
        let width = min(currentFrame.width, visibleFrame.width)
        let proposedY = anchor == .top ? currentFrame.maxY - height : currentFrame.minY
        return CGRect(
            x: min(max(currentFrame.minX, visibleFrame.minX), visibleFrame.maxX - width),
            y: min(max(proposedY, visibleFrame.minY), visibleFrame.maxY - height),
            width: width,
            height: height
        )
    }

    /// A small movement threshold prevents a normal track tap from becoming a seek.
    public static let minimumScrubDistance: Double = 8
    /// 离播放页左边沿(从右往左排的语言是右边沿)这么近起手的拖动不拖进度。侧滑收起只认 24 点以内起手
    /// (`NowPlayingDismissGesturePolicy.leadingEdgeMaximumX`),进度条左端离边沿约 26 点:从左边往右一划,
    /// 起手稍微偏右就落在进度条上,松手跳到手指那里。多让出 20 点,盖住这一截空当和进度条最左端。
    public static let leadingEdgeScrubGuard: Double = 44

    public static func startsAtLeadingEdge(startX: Double, containerWidth: Double, layoutIsRightToLeft: Bool) -> Bool {
        guard startX.isFinite, containerWidth.isFinite, containerWidth > 0 else { return false }
        return NowPlayingDismissGesturePolicy.distanceFromLeadingEdge(
            startX: startX, containerWidth: containerWidth, layoutIsRightToLeft: layoutIsRightToLeft
        ) < leadingEdgeScrubGuard
    }
    public static let minimumScrubHitTargetSize: Double = 44

    /// 起手点离播放头不超过半个最小点按尺寸,算按在播放头上。`touchX` 是相对进度条起点(LTR 左端, RTL 右端)的位置。
    public static func startsOnPlayhead(
        touchX: Double, trackWidth: Double, value: TimeInterval, duration: TimeInterval
    ) -> Bool {
        guard touchX.isFinite, trackWidth.isFinite, trackWidth > 0,
              value.isFinite, duration.isFinite, duration > 0 else { return false }
        let playheadX = min(max(value / duration, 0), 1) * trackWidth
        return abs(touchX - playheadX) <= minimumScrubHitTargetSize / 2
    }

    /// 将屏幕全局横坐标换算成相对进度条起点(LTR 为左端, RTL 为右端)的逻辑位置。
    public static func localTrackPosition(
        globalX: Double, trackMinX: Double, trackMaxX: Double, isRightToLeft: Bool
    ) -> Double {
        isRightToLeft ? (trackMaxX - globalX) : (globalX - trackMinX)
    }

    /// 将屏幕横向拖动位移换算成沿播放方向的逻辑位移(RTL 向左为正)。
    public static func logicalHorizontalTranslation(_ rawTranslation: Double, isRightToLeft: Bool) -> Double {
        isRightToLeft ? -rawTranslation : rawTranslation
    }

    /// 音量百分比读屏文案的安全转换：非有限值按 0 处理，范围钳制到 0…100。
    public static func clampedVolumePercent(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int((min(max(value, 0), 1) * 100).rounded())
    }

    /// 按住播放头拖:从起手时的时间按位移推,夹在整首以内。
    public static func relativeScrubValue(
        from anchor: TimeInterval, horizontalTranslation: Double, trackWidth: Double, duration: TimeInterval
    ) -> TimeInterval? {
        guard anchor.isFinite, horizontalTranslation.isFinite, trackWidth.isFinite, trackWidth > 0,
              duration.isFinite, duration > 0 else { return nil }
        return min(max(anchor + horizontalTranslation / trackWidth * duration, 0), duration)
    }

    public static func shouldSeekFromLyricTap(
        settingEnabled: Bool,
        lineIsSynchronized: Bool
    ) -> Bool {
        settingEnabled && lineIsSynchronized
    }

    public static func scrubValue(
        location: Double,
        trackWidth: Double,
        duration: TimeInterval
    ) -> TimeInterval? {
        guard location.isFinite,
              trackWidth.isFinite,
              trackWidth > 0,
              duration.isFinite,
              duration > 0 else { return nil }
        return min(max(location / trackWidth, 0), 1) * duration
    }

    public static func scrubGestureIntent(
        currentIntent: ProgressScrubGestureIntent,
        horizontalTranslation: Double,
        verticalTranslation: Double
    ) -> ProgressScrubGestureIntent {
        guard currentIntent == .undecided else { return currentIntent }
        guard horizontalTranslation.isFinite,
              verticalTranslation.isFinite else { return .vertical }
        let horizontalDistance = abs(horizontalTranslation)
        let verticalDistance = abs(verticalTranslation)
        guard max(horizontalDistance, verticalDistance) >= minimumScrubDistance else {
            return .undecided
        }
        return horizontalDistance >= minimumScrubDistance
            && horizontalDistance >= verticalDistance * 1.25
            ? .horizontal
            : .vertical
    }

    public static func shouldCommitScrub(
        intent: ProgressScrubGestureIntent,
        startedInteractionID: String?,
        currentInteractionID: String?
    ) -> Bool {
        intent == .horizontal && startedInteractionID == currentInteractionID
    }

    public static func accessibilityStep(for duration: TimeInterval) -> TimeInterval {
        guard duration.isFinite, duration > 0 else { return 0 }
        return min(max(duration * 0.05, 5), 30)
    }

    public static func adjustedPlaybackTime(
        currentTime: TimeInterval,
        duration: TimeInterval,
        incrementing: Bool
    ) -> TimeInterval? {
        guard currentTime.isFinite,
              duration.isFinite,
              duration > 0 else { return nil }
        let delta = accessibilityStep(for: duration) * (incrementing ? 1 : -1)
        return min(max(currentTime + delta, 0), duration)
    }
}

/// 播放页进度条、音量条按住时的操作态与触感(看板 PRIM-45)。按住就加粗,松手、取消再慢慢收回;
/// 只在开始拖和拖到一头时各轻震一次,数值变着的时候不跟着连续震。
public enum SliderScrubFeedbackPolicy {
    /// 拖到了哪一头。
    public enum Edge: Equatable, Sendable {
        case none
        case lower
        case upper
    }

    /// 离两头多近(占整条的比例)算碰到。
    public static let edgeTolerance = 0.001
    /// 开了「减弱动态效果」时按住只加粗这么多点。
    public static let reducedMotionGrowth = 1.5

    public static func edge(fraction: Double) -> Edge {
        guard fraction.isFinite else { return .none }
        if fraction <= edgeTolerance { return .lower }
        if fraction >= 1 - edgeTolerance { return .upper }
        return .none
    }

    /// 碰到一头时震一次;停在那一头不再震,离开以后再碰到才再震,直接从一头拖到另一头也算一次。
    public static func playsEdgeFeedback(from previous: Edge, to current: Edge) -> Bool {
        current != .none && current != previous
    }

    /// 按住时轨道的粗细。减弱动态效果时只比平时粗一点。
    public static func activeHeight(resting: Double, active: Double, reduceMotion: Bool) -> Double {
        let target = max(resting, active)
        return reduceMotion ? min(target, resting + reducedMotionGrowth) : target
    }
}
