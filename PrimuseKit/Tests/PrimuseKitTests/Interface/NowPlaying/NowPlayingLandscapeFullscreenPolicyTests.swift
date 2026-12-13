import Foundation
import Testing
@testable import PrimuseKit

@Suite("Now Playing landscape fullscreen foreground restore policy")
struct NowPlayingLandscapeFullscreenPolicyTests {
    @Test("前台竖屏旋转到手机横屏进入全屏，转回竖屏退出自动进入的全屏")
    func activePhysicalRotationEntersAndExitsFullscreen() {
        var tracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .portrait)

        let enter = tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 10.0
        )
        #expect(enter == .enterFullscreen)

        let exit = tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: true,
            now: 15.0
        )
        #expect(exit == .exitLandscapeFullscreen)
    }

    @Test("横屏非沉浸态最小化时系统后台竖横屏快照跳变不会触发全屏")
    func backgroundSnapshotBounceInStandardLandscapeDoesNotEnterFullscreen() {
        var tracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .compactLandscape)

        // 用户上滑最小化：场景进入非活跃态（可能同一帧或随后伴随竖屏快照尺寸）。
        #expect(tracker.update(
            isSceneActive: false,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 20.0
        ) == .none)

        // 系统在后台继续截取横屏与竖屏多任务快照。
        #expect(tracker.update(
            isSceneActive: false,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 20.1
        ) == .none)
        #expect(tracker.update(
            isSceneActive: false,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 20.2
        ) == .none)

        // 重新打开 App，直接以横屏回到前台：保持最小化前的普通横屏状态。
        #expect(tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 35.0
        ) == .none)
    }

    @Test("横屏非沉浸态最小化后重新打开，从主屏幕竖屏尺寸过渡回横屏时不自动进沉浸")
    func springBoardPortraitToLandscapeRestoreOnForegroundDoesNotEnterFullscreen() {
        var tracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .compactLandscape)

        // 切后台前处于横屏非沉浸模式。
        #expect(tracker.update(
            isSceneActive: false,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 100.0
        ) == .none)

        // 从固定竖屏的 iPhone 主屏幕点开 App：先在前台收到短暂竖屏尺寸，随后恢复到横屏。
        #expect(tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 112.0
        ) == .none)
        #expect(tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 112.25
        ) == .none)

        // 即使恢复期间再有一次短暂抖动，窗口期内也不会误进全屏。
        #expect(tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 112.4
        ) == .none)
        #expect(tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 112.6
        ) == .none)
    }

    @Test("横屏最小化后若在外部切回竖屏并稳定停留，之后再次物理转横屏仍正常进全屏")
    func genuineRotationAfterSettlingInPortraitStillEntersFullscreen() {
        var tracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .compactLandscape)

        _ = tracker.update(
            isSceneActive: false,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 50.0
        )
        // 用户把手机竖过来再打开 App，停留在竖屏。
        #expect(tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 60.0
        ) == .none)
        #expect(tracker.settleIfNeeded(
            currentMode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 60.0 + NowPlayingLandscapeFullscreenTracker.foregroundRestoreWindow + 0.05
        ) == .none)

        // 稳定竖屏后再次把手机横过来：照常自动进全屏。
        let action = tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 63.0
        )
        #expect(action == .enterFullscreen)
    }

    @Test("横屏自动全屏态最小化再回横屏不闪退全屏；若竖着回前台并停稳则退出自动全屏")
    func preservesLandscapeFullscreenAcrossMinimizeAndExitsWhenSettledInPortrait() throws {
        var tracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .compactLandscape)

        // 后台竖屏快照不会把已经在沉浸模式里的用户踢出去。
        #expect(tracker.update(
            isSceneActive: false,
            mode: .portrait,
            enteredFullscreenForLandscape: true,
            now: 10.0
        ) == .none)

        // 回前台先经过 150ms 竖屏再恢复横屏：不踢出沉浸模式。
        #expect(tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: true,
            now: 20.0
        ) == .none)
        #expect(tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: true,
            now: 20.15
        ) == .none)
        #expect(tracker.settleIfNeeded(
            currentMode: .compactLandscape,
            enteredFullscreenForLandscape: true,
            now: 21.5
        ) == .none)

        // 再次最小化，这次用户把手机竖过来回到前台并保持竖屏：停稳后自动退出横屏全屏。
        _ = tracker.update(
            isSceneActive: false,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: true,
            now: 30.0
        )
        #expect(tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: true,
            now: 40.0
        ) == .none)
        let delay = try #require(tracker.nextSettleDelay(now: 40.0))
        #expect(abs(delay - NowPlayingLandscapeFullscreenTracker.portraitExitSettleDelay) < 1e-9)
        #expect(tracker.settleIfNeeded(
            currentMode: .portrait,
            enteredFullscreenForLandscape: true,
            now: 40.0 + NowPlayingLandscapeFullscreenTracker.portraitExitSettleDelay
        ) == .exitLandscapeFullscreen)
    }

    @Test("竖屏最小化后回前台紧接着转横屏照常进全屏，iPad 宽横屏不触发手机横屏全屏")
    func portraitMinimizeAndWideLandscapeBehavior() {
        var tracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .portrait)
        _ = tracker.update(
            isSceneActive: false,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 5.0
        )
        #expect(tracker.update(
            isSceneActive: true,
            mode: .portrait,
            enteredFullscreenForLandscape: false,
            now: 8.0
        ) == .none)
        #expect(tracker.update(
            isSceneActive: true,
            mode: .compactLandscape,
            enteredFullscreenForLandscape: false,
            now: 8.3
        ) == .enterFullscreen)

        var padTracker = NowPlayingLandscapeFullscreenTracker(isSceneActive: true, initialMode: .portrait)
        #expect(padTracker.update(
            isSceneActive: true,
            mode: .wideLandscape,
            enteredFullscreenForLandscape: false,
            now: 1.0
        ) == .none)
    }
}
