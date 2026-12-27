import Foundation
import Testing
@testable import PrimuseKit

@Suite("DLNA 待机唤醒与重选渲染器起播策略")
struct RemoteRendererStandbyWakePolicyTests {
    @Test("首次投屏失败把播放态落成暂停后，再次点选渲染器仍会自动起播")
    func reselectingRendererAfterFailedStandbyCastStillAutoPlays() {
        #expect(RemoteRendererStandbyWakePolicy.shouldAutoPlayOnRendererSelection(
            wasPlaying: false,
            wasLoading: false,
            playbackIsIntended: false,
            wasAlreadyCasting: true,
            hasObservedRendererPlayback: false,
            isSameRenderer: true
        ))
        #expect(RemoteRendererStandbyWakePolicy.shouldAutoPlayOnRendererSelection(
            wasPlaying: false,
            wasLoading: false,
            playbackIsIntended: true,
            wasAlreadyCasting: true,
            hasObservedRendererPlayback: false,
            isSameRenderer: false
        ))
    }

    @Test("本机原本由用户主动暂停且首次切去新设备时保留暂停，重选当前已停设备则起播")
    func preservesIntentionalPauseOnFirstSwitchUnlessRetappingSameStoppedRenderer() {
        #expect(!RemoteRendererStandbyWakePolicy.shouldAutoPlayOnRendererSelection(
            wasPlaying: false,
            wasLoading: false,
            playbackIsIntended: false,
            wasAlreadyCasting: false,
            hasObservedRendererPlayback: false,
            isSameRenderer: false
        ))
        #expect(RemoteRendererStandbyWakePolicy.shouldAutoPlayOnRendererSelection(
            wasPlaying: false,
            wasLoading: false,
            playbackIsIntended: false,
            wasAlreadyCasting: true,
            hasObservedRendererPlayback: true,
            isSameRenderer: true
        ))
    }

    @Test("待机冷启动期间遇到 STOPPED 或无媒体时按退避间隔重推，进入 PLAYING 后结束唤醒")
    func standbyPollRetriesUntilRendererStartsPlaying() {
        let timing = RemoteRendererStandbyWakeTiming(
            pollInterval: .seconds(1),
            wakeWindowSeconds: 50,
            firstRetryDelaySeconds: 2,
            secondRetryDelaySeconds: 3,
            steadyRetryDelaySeconds: 4
        )
        let start: TimeInterval = 100
        let deadline: TimeInterval = 150

        #expect(RemoteRendererStandbyWakePolicy.pollDecision(
            state: .stopped,
            reportedCurrentTime: 0,
            nowUptime: 101,
            deadlineUptime: deadline,
            lastAttemptUptime: start,
            attemptCount: 1,
            retryInFlight: false,
            rendererHasPlayedInSession: false,
            hasObservedRendererPlayback: false,
            playbackIsIntended: true,
            timing: timing
        ) == .keepWaiting)

        #expect(RemoteRendererStandbyWakePolicy.pollDecision(
            state: .noMediaPresent,
            reportedCurrentTime: 0,
            nowUptime: 102.1,
            deadlineUptime: deadline,
            lastAttemptUptime: start,
            attemptCount: 1,
            retryInFlight: false,
            rendererHasPlayedInSession: false,
            hasObservedRendererPlayback: false,
            playbackIsIntended: true,
            timing: timing
        ) == .retryNow)

        #expect(RemoteRendererStandbyWakePolicy.pollDecision(
            state: .transitioning,
            reportedCurrentTime: 0,
            nowUptime: 106,
            deadlineUptime: deadline,
            lastAttemptUptime: 102.1,
            attemptCount: 2,
            retryInFlight: false,
            rendererHasPlayedInSession: false,
            hasObservedRendererPlayback: false,
            playbackIsIntended: true,
            timing: timing
        ) == .waitTransitioning)

        #expect(RemoteRendererStandbyWakePolicy.pollDecision(
            state: .playing,
            reportedCurrentTime: 0,
            nowUptime: 108,
            deadlineUptime: deadline,
            lastAttemptUptime: 102.1,
            attemptCount: 2,
            retryInFlight: false,
            rendererHasPlayedInSession: false,
            hasObservedRendererPlayback: false,
            playbackIsIntended: true,
            timing: timing
        ) == .markAwake)
    }

    @Test("渲染器已在会话中出过声后被面板手动停止，不再误当作待机唤醒重推")
    func doesNotFightPhysicalStopAfterRendererAlreadyPlayed() {
        #expect(RemoteRendererStandbyWakePolicy.pollDecision(
            state: .stopped,
            reportedCurrentTime: 12,
            nowUptime: 115,
            deadlineUptime: 150,
            lastAttemptUptime: 100,
            attemptCount: 1,
            retryInFlight: false,
            rendererHasPlayedInSession: true,
            hasObservedRendererPlayback: true,
            playbackIsIntended: true,
            timing: .production
        ) == .none)
    }

    @Test("超过唤醒窗口仍未就绪则结束重试")
    func expiresAfterWakeWindow() {
        #expect(RemoteRendererStandbyWakePolicy.pollDecision(
            state: .unknown,
            reportedCurrentTime: 0,
            nowUptime: 155.1,
            deadlineUptime: 155,
            lastAttemptUptime: 150,
            attemptCount: 8,
            retryInFlight: false,
            rendererHasPlayedInSession: false,
            hasObservedRendererPlayback: false,
            playbackIsIntended: true,
            timing: .production
        ) == .expireWindow)
    }

    @Test("格式不支持错误（704/714/716）立即终止，待机切换错误（701/705/超时）允许重试")
    func distinguishesPermanentFormatRejectionFromStandbyErrors() {
        #expect(RemoteRendererStandbyWakePolicy.isPermanentError(
            domain: "Primuse.DLNA",
            code: 500,
            description: "SOAP SetAVTransportURI → HTTP 500: <errorCode>714</errorCode><errorDescription>Illegal MIME-Type</errorDescription>"
        ))
        #expect(RemoteRendererStandbyWakePolicy.isPermanentError(
            domain: "Primuse.DLNA",
            code: 500,
            description: "SOAP Play → HTTP 500: <errorCode>704</errorCode>"
        ))
        #expect(!RemoteRendererStandbyWakePolicy.isPermanentError(
            domain: "Primuse.DLNA",
            code: 500,
            description: "SOAP Play → HTTP 500: <errorCode>701</errorCode><errorDescription>Transition not available</errorDescription>"
        ))
        #expect(!RemoteRendererStandbyWakePolicy.isPermanentError(
            domain: NSURLErrorDomain,
            code: NSURLErrorTimedOut,
            description: "The request timed out."
        ))
    }
}
