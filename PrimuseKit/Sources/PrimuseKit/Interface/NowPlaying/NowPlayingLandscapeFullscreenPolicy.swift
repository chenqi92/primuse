import Foundation

public enum NowPlayingLandscapeFullscreenAction: Equatable, Sendable {
    case none
    case enterFullscreen
    case exitLandscapeFullscreen
}

/// 跟踪播放页横竖屏与场景前后台切换，区分「前台真实的物理转屏」与「切后台快照/回前台恢复横屏时的瞬时尺寸跳变」。
///
/// iPhone 主屏幕固定竖屏，且系统切后台截多方向快照或从主屏幕恢复横屏应用时，窗口尺寸可能短暂经过 `.portrait` 再回到
/// `.compactLandscape`。若切后台前已处于横屏（例如用户手动退出了全屏效果回到横屏标准播放页），回到前台恢复同一横屏方向时
/// 必须维持最小化前的状态，不得再次自动拉进全屏；而前台稳定竖屏后再物理旋转到横屏，照常自动进入全屏。
public struct NowPlayingLandscapeFullscreenTracker: Equatable, Sendable {
    /// 从非活跃态回到前台后，把 `portrait -> compactLandscape` 视为恢复切后台前横屏方向的最大时间窗（秒）。
    public static let foregroundRestoreWindow: TimeInterval = 1.2
    /// 切后台前是由横屏自动进的全屏、回前台时窗口报竖屏：等这一小段确认不是主屏幕切回横屏的瞬时尺寸，再退出全屏。
    public static let portraitExitSettleDelay: TimeInterval = 0.45

    public private(set) var isSceneActive: Bool
    public private(set) var lastActiveMode: NowPlayingPlayerLayoutMode?
    public private(set) var modeBeforeDeactivation: NowPlayingPlayerLayoutMode?
    public private(set) var foregroundRestoreDeadline: TimeInterval?
    public private(set) var portraitExitSettleDeadline: TimeInterval?

    public init(
        isSceneActive: Bool = true,
        initialMode: NowPlayingPlayerLayoutMode? = nil
    ) {
        self.isSceneActive = isSceneActive
        if isSceneActive {
            self.lastActiveMode = initialMode
        } else {
            self.modeBeforeDeactivation = initialMode
        }
    }

    public mutating func observeInitial(
        isSceneActive: Bool,
        mode: NowPlayingPlayerLayoutMode
    ) {
        self.isSceneActive = isSceneActive
        if isSceneActive {
            if lastActiveMode == nil {
                lastActiveMode = mode
            }
        } else if modeBeforeDeactivation == nil {
            modeBeforeDeactivation = lastActiveMode ?? mode
        }
    }

    public mutating func reset() {
        lastActiveMode = nil
        modeBeforeDeactivation = nil
        foregroundRestoreDeadline = nil
        portraitExitSettleDeadline = nil
    }

    /// 统一处理同一帧或分帧到达的前后台状态与版式尺寸变化，避免同一渲染事务内两个 `onChange` 顺序不确定。
    public mutating func update(
        isSceneActive active: Bool,
        mode: NowPlayingPlayerLayoutMode,
        enteredFullscreenForLandscape: Bool,
        now: TimeInterval
    ) -> NowPlayingLandscapeFullscreenAction {
        let wasActive = isSceneActive
        if wasActive != active {
            if !active {
                // 刚离开前台：锁住离开前最后一次稳定前台版式，忽略同一帧及后续后台快照引起的尺寸变化。
                modeBeforeDeactivation = lastActiveMode ?? mode
                foregroundRestoreDeadline = nil
                portraitExitSettleDeadline = nil
                isSceneActive = false
                return .none
            }
            isSceneActive = true
            let priorMode = modeBeforeDeactivation
            if priorMode == .compactLandscape {
                foregroundRestoreDeadline = now + Self.foregroundRestoreWindow
                lastActiveMode = mode
                if mode == .portrait, enteredFullscreenForLandscape {
                    portraitExitSettleDeadline = now + Self.portraitExitSettleDelay
                } else {
                    portraitExitSettleDeadline = nil
                }
                return .none
            }
            modeBeforeDeactivation = nil
            foregroundRestoreDeadline = nil
            portraitExitSettleDeadline = nil
            lastActiveMode = mode
            if mode == .portrait, enteredFullscreenForLandscape {
                return .exitLandscapeFullscreen
            }
            return .none
        }

        guard isSceneActive else { return .none }

        if let deadline = foregroundRestoreDeadline, now > deadline {
            foregroundRestoreDeadline = nil
            modeBeforeDeactivation = nil
        }

        let previousActiveMode = lastActiveMode
        guard previousActiveMode != mode else { return .none }
        lastActiveMode = mode

        if mode != .portrait {
            portraitExitSettleDeadline = nil
        }

        if previousActiveMode == .portrait, mode == .compactLandscape {
            if modeBeforeDeactivation == .compactLandscape,
               let deadline = foregroundRestoreDeadline,
               now <= deadline {
                return .none
            }
            modeBeforeDeactivation = nil
            foregroundRestoreDeadline = nil
            return .enterFullscreen
        }

        if mode == .portrait, enteredFullscreenForLandscape {
            if modeBeforeDeactivation == .compactLandscape,
               let deadline = foregroundRestoreDeadline,
               now <= deadline {
                portraitExitSettleDeadline = now + Self.portraitExitSettleDelay
                return .none
            }
            modeBeforeDeactivation = nil
            foregroundRestoreDeadline = nil
            return .exitLandscapeFullscreen
        }

        return .none
    }

    /// 前台恢复窗口或竖屏退出确认到期后调用，清理过期恢复标记并在确认停在竖屏时收起横屏自动全屏。
    public mutating func settleIfNeeded(
        currentMode: NowPlayingPlayerLayoutMode,
        enteredFullscreenForLandscape: Bool,
        now: TimeInterval
    ) -> NowPlayingLandscapeFullscreenAction {
        guard isSceneActive else { return .none }
        if let deadline = foregroundRestoreDeadline, now >= deadline {
            foregroundRestoreDeadline = nil
            modeBeforeDeactivation = nil
        }
        if let exitDeadline = portraitExitSettleDeadline, now >= exitDeadline {
            portraitExitSettleDeadline = nil
            if currentMode == .portrait, enteredFullscreenForLandscape {
                foregroundRestoreDeadline = nil
                modeBeforeDeactivation = nil
                return .exitLandscapeFullscreen
            }
        }
        return .none
    }

    /// 下一次需要唤醒 `settleIfNeeded` 的剩余秒数；无需等待时为 `nil`。
    public func nextSettleDelay(now: TimeInterval) -> TimeInterval? {
        guard isSceneActive else { return nil }
        let candidates = [foregroundRestoreDeadline, portraitExitSettleDeadline].compactMap { $0 }
        guard let earliest = candidates.min() else { return nil }
        return max(0.01, earliest - now)
    }
}
