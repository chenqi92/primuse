public struct PlayerOverlayDismissalState: Equatable, Sendable {
    public private(set) var generation: UInt64
    public private(set) var isDismissing: Bool

    public init(generation: UInt64 = 0, isDismissing: Bool = false) {
        self.generation = generation
        self.isDismissing = isDismissing
    }

    @discardableResult
    public mutating func begin() -> UInt64 {
        generation &+= 1
        isDismissing = true
        return generation
    }

    public mutating func cancelForSystemInterruption() {
        guard isDismissing else { return }
        generation &+= 1
        isDismissing = false
    }

    @discardableResult
    public mutating func complete(generation candidate: UInt64) -> Bool {
        guard isDismissing, generation == candidate else { return false }
        isDismissing = false
        return true
    }
}

/// 播放页收起后还要不要留着休眠(#322)。没有在放的东西时没什么可展开的;放着 MV 时画面挂在
/// 视频图层上,收着也在渲染,不留。
public enum PlayerOverlayResidencyPolicy {
    public static func allowsResidency(hasCurrentItem: Bool, isMusicVideoActive: Bool) -> Bool {
        hasCurrentItem && !isMusicVideoActive
    }

    /// 收到内存警告或退到后台时,播放页和它的背景大图留不留。开着的留着,用户回来看到的还是那一页;
    /// 收着的整页放掉,连同备好的背景大图(实测收起后它们多占一百多 MB),回来第一次展开照
    /// 冷启动后的第一次那样重新搭,背景图由回到前台时的预备再备一张。
    public static func survivesMemoryRelief(isPresented: Bool) -> Bool {
        isPresented
    }
}

/// Expensive player content may begin only after the container has reached
/// its visible phase. Scene interruptions and an in-flight dismissal keep the
/// gate closed even if an older animation completion arrives afterward.
public enum PlayerOverlayDeferredContentPolicy {
    public static func allowsLoading(
        isPresented: Bool,
        isSceneActive: Bool,
        isVisible: Bool,
        isDismissing: Bool
    ) -> Bool {
        isPresented && isSceneActive && isVisible && !isDismissing
    }
}

/// Pure recognition rules for minimizing the regular Now Playing surface.
/// Keeping these rules independent from SwiftUI makes rotation irrelevant to
/// the decision and lets the presentation host unmount immediately afterward.
public enum NowPlayingDismissGesturePolicy {
    public enum Axis: Equatable, Sendable {
        case horizontal
        case vertical
    }

    public static let topStartMaximumY = 140.0
    public static let leadingEdgeMaximumX = 24.0
    /// 松手时预计还会往上走这么多点，就算手指在往回推（预计的落点按四分之一秒的速度折算，约合每秒 200 点）。
    public static let upwardReleaseProjection = 50.0

    public static func translationTowardCenter(
        translationX: Double,
        layoutIsRightToLeft: Bool
    ) -> Double {
        translationX * (layoutIsRightToLeft ? -1 : 1)
    }

    public static func distanceFromLeadingEdge(
        startX: Double,
        containerWidth: Double,
        layoutIsRightToLeft: Bool
    ) -> Double {
        layoutIsRightToLeft ? containerWidth - startX : startX
    }

    public static func topInteractiveTranslation(
        startY: Double,
        translationX: Double,
        translationY: Double,
        maximumStartY: Double = topStartMaximumY
    ) -> Double? {
        guard startY >= 0,
              startY <= max(0, maximumStartY),
              translationY > 0,
              abs(translationY) > abs(translationX) else { return nil }
        return translationY
    }

    public static func leadingInteractiveTranslation(
        startDistanceFromLeadingEdge: Double,
        translationTowardCenter: Double,
        translationY: Double
    ) -> Double? {
        guard startDistanceFromLeadingEdge >= 0,
              startDistanceFromLeadingEdge <= leadingEdgeMaximumX,
              translationTowardCenter > 0,
              abs(translationTowardCenter) > abs(translationY) else { return nil }
        return translationTowardCenter
    }

    /// Chooses one dismissal axis for the lifetime of a drag. The caller must
    /// retain the returned value until the gesture ends so a diagonal drag
    /// cannot alternate between two interactive offsets.
    ///
    /// `startsOnRecordRack`: the drag began on the queue's record rack, where
    /// pulling down is "next song". Such a drag never closes the player; the
    /// swipe from the leading edge still does.
    public static func recognizedAxis(
        startY: Double,
        startDistanceFromLeadingEdge: Double,
        translationTowardCenter: Double,
        translationY: Double,
        verticalStartMaximumY: Double = topStartMaximumY,
        startsOnRecordRack: Bool = false
    ) -> Axis? {
        if topInteractiveTranslation(
            startY: startY,
            translationX: translationTowardCenter,
            translationY: translationY,
            maximumStartY: verticalStartMaximumY
        ) != nil {
            return startsOnRecordRack ? nil : .vertical
        }
        if leadingInteractiveTranslation(
            startDistanceFromLeadingEdge: startDistanceFromLeadingEdge,
            translationTowardCenter: translationTowardCenter,
            translationY: translationY
        ) != nil {
            return .horizontal
        }
        return nil
    }

    public static func shouldDismissFromTop(
        startY: Double,
        translationX: Double,
        translationY: Double,
        predictedEndTranslationY: Double,
        maximumStartY: Double = topStartMaximumY
    ) -> Bool {
        guard topInteractiveTranslation(
            startY: startY,
            translationX: translationX,
            translationY: translationY,
            maximumStartY: maximumStartY
        ) != nil else { return false }
        // 拉下来又往回推着松手，是想留在播放页：往上的速度够明显就不收，不看已经拉了多远。
        guard predictedEndTranslationY > translationY - upwardReleaseProjection else { return false }
        return translationY >= 110 || predictedEndTranslationY >= 320
    }

    public static func shouldDismissFromLeadingEdge(
        startX: Double,
        translationX: Double,
        translationY: Double,
        predictedEndTranslationX: Double
    ) -> Bool {
        guard leadingInteractiveTranslation(
            startDistanceFromLeadingEdge: startX,
            translationTowardCenter: translationX,
            translationY: translationY
        ) != nil else { return false }
        return translationX >= 100 || predictedEndTranslationX >= 300
    }
}
