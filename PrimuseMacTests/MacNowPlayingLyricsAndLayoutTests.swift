import CoreGraphics
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class MacNowPlayingLyricsAndLayoutTests: XCTestCase {
    // MARK: - NP-P1-2: Inactive lyrics blur, duet secondary voice & manual browsing

    func testInactiveLyricsBlurAppliesDuringVocalsAndPreservesDuetSecondaryVoice() {
        // 正常演唱（interludeActive == false）时，当前句清晰、非当前句应模糊（修复反转条件）
        let activeBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 2,
            currentIndex: 2,
            isActive: true,
            blursInactiveLyrics: true,
            reduceTransparency: false,
            isManuallyBrowsing: false,
            isSynchronized: true,
            interludeActive: false
        )
        XCTAssertEqual(activeBlur, 0)

        let inactiveUpcomingBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 3,
            currentIndex: 2,
            isActive: false,
            blursInactiveLyrics: true,
            reduceTransparency: false,
            isManuallyBrowsing: false,
            isSynchronized: true,
            interludeActive: false
        )
        XCTAssertGreaterThan(inactiveUpcomingBlur, 0)

        let inactivePassedBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 1,
            currentIndex: 2,
            isActive: false,
            blursInactiveLyrics: true,
            reduceTransparency: false,
            isManuallyBrowsing: false,
            isSynchronized: true,
            interludeActive: false
        )
        XCTAssertGreaterThan(inactivePassedBlur, inactiveUpcomingBlur)

        // 对唱同时演唱的副声部行（index != currentIndex 但 isActive == true）不得被误糊
        let concurrentDuetBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 3,
            currentIndex: 2,
            isActive: true,
            blursInactiveLyrics: true,
            reduceTransparency: false,
            isManuallyBrowsing: false,
            isSynchronized: true,
            interludeActive: false
        )
        XCTAssertEqual(concurrentDuetBlur, 0)

        // 手动滚动浏览期间（6s 宽限内）取消模糊，宽限结束后自动恢复
        let browsingBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 4,
            currentIndex: 2,
            isActive: false,
            blursInactiveLyrics: true,
            reduceTransparency: false,
            isManuallyBrowsing: true,
            isSynchronized: true,
            interludeActive: false
        )
        XCTAssertEqual(browsingBlur, 0)

        // 降低透明度开启时关闭模糊
        let reducedTransparencyBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 4,
            currentIndex: 2,
            isActive: false,
            blursInactiveLyrics: true,
            reduceTransparency: true,
            isManuallyBrowsing: false,
            isSynchronized: true,
            interludeActive: false
        )
        XCTAssertEqual(reducedTransparencyBlur, 0)

        // 间奏期保持正常环绕虚化
        let interludeBlur = MacNowPlayingLyricsBlurPolicy.blurRadius(
            forRow: 2,
            currentIndex: 2,
            isActive: false,
            blursInactiveLyrics: true,
            reduceTransparency: false,
            isManuallyBrowsing: false,
            isSynchronized: true,
            interludeActive: true
        )
        XCTAssertGreaterThan(interludeBlur, 0)
    }

    // MARK: - NP-P1-3: Backdrop mode & mesh/motion settings resolution

    func testBackdropSettingsStoreResolvesMeshAndMotionForMacNowPlayingModes() {
        let suiteName = "MacWave2Backdrop-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Expected isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlayerBackdropSettingsStore(defaults: defaults, registersWithCloud: false)
        store.update { settings in
            settings.source = .coverAmbient
            settings.ambientStyle = .mesh
            settings.motion = .flowingAndBass
            settings.vividMesh = true
        }

        let musicResolved = store.settings(for: .music)
        XCTAssertEqual(musicResolved.source, .coverAmbient)
        XCTAssertEqual(musicResolved.ambientStyle, .mesh)
        XCTAssertTrue(musicResolved.motion.flows)
        XCTAssertTrue(musicResolved.motion.pulses)
        XCTAssertEqual(musicResolved.vividMesh, true)

        XCTAssertEqual(PlayerBackdropSettingsStore.mode(for: nil, isLiveRadio: false), .music)
        XCTAssertEqual(PlayerBackdropSettingsStore.mode(for: nil, isLiveRadio: true), .radio)
    }

    // MARK: - NP-P1-4: Cheap O(1) immersive lyric observation identity

    func testImmersiveLyricObservationIdentityTracksRevisionAndEndpointsWithoutFullHash() {
        let linesV1 = [
            LyricLine(id: "l1", timestamp: 1, text: "First"),
            LyricLine(id: "l2", timestamp: 5, text: "Middle v1"),
            LyricLine(id: "l3", timestamp: 10, text: "Last")
        ]
        let linesV2SameEdges = [
            LyricLine(id: "l1", timestamp: 1, text: "First"),
            LyricLine(id: "l2", timestamp: 5, text: "Middle v2 updated"),
            LyricLine(id: "l3", timestamp: 10, text: "Last")
        ]

        let id1 = MacImmersiveLyricObservationIdentity(
            songID: "song-a",
            lyricsRevision: 1,
            lyrics: linesV1,
            isRenderingActive: true,
            isPlaying: true
        )
        let id1Copy = MacImmersiveLyricObservationIdentity(
            songID: "song-a",
            lyricsRevision: 1,
            lyrics: linesV1,
            isRenderingActive: true,
            isPlaying: true
        )
        XCTAssertEqual(id1, id1Copy)

        // 中间行变化时通过 revision 立即区分，不依赖 O(N) lyrics.hashValue
        let id2 = MacImmersiveLyricObservationIdentity(
            songID: "song-a",
            lyricsRevision: 2,
            lyrics: linesV2SameEdges,
            isRenderingActive: true,
            isPlaying: true
        )
        XCTAssertNotEqual(id1, id2)

        // 未传 revision 的外部调用方仍可通过首尾行与数量区分换词
        let shorter = MacImmersiveLyricObservationIdentity(
            songID: "song-a",
            lyricsRevision: 1,
            lyrics: Array(linesV1.prefix(2)),
            isRenderingActive: true,
            isPlaying: true
        )
        XCTAssertNotEqual(id1, shorter)

        let paused = MacImmersiveLyricObservationIdentity(
            songID: "song-a",
            lyricsRevision: 1,
            lyrics: linesV1,
            isRenderingActive: true,
            isPlaying: false
        )
        XCTAssertNotEqual(id1, paused)
    }

    // MARK: - NP-P1-6 & NP-P1-8: Visibility & paused seek gating policies

    func testKaraokeAndSpokenWordVisibilityPoliciesGateBackgroundWorkAndPausedSeeks() {
        // 播放 + 可见：运行时间线/轮询，不挂载暂停跳转观察器
        XCTAssertFalse(KaraokeStageVisibilityPolicy.isTimelinePaused(isPlaying: true, isRenderingVisible: true))
        XCTAssertFalse(KaraokeStageVisibilityPolicy.observesPausedSeek(isPlaying: true, isRenderingVisible: true))
        XCTAssertTrue(SpokenWordTranscriptObservationPolicy.shouldPoll(isPlaying: true, isRenderingVisible: true))
        XCTAssertFalse(SpokenWordTranscriptObservationPolicy.observesPausedSeek(isPlaying: true, isRenderingVisible: true))

        // 播放 + 不可见（隐藏/最小化/切桌面）：停止时间线与 100ms 轮询
        XCTAssertTrue(KaraokeStageVisibilityPolicy.isTimelinePaused(isPlaying: true, isRenderingVisible: false))
        XCTAssertFalse(KaraokeStageVisibilityPolicy.observesPausedSeek(isPlaying: true, isRenderingVisible: false))
        XCTAssertFalse(SpokenWordTranscriptObservationPolicy.shouldPoll(isPlaying: true, isRenderingVisible: false))
        XCTAssertFalse(SpokenWordTranscriptObservationPolicy.observesPausedSeek(isPlaying: true, isRenderingVisible: false))

        // 暂停 + 可见：停掉高频轮询，但开启暂停态 currentTime 观察器响应拖动/跳转
        XCTAssertTrue(KaraokeStageVisibilityPolicy.isTimelinePaused(isPlaying: false, isRenderingVisible: true))
        XCTAssertTrue(KaraokeStageVisibilityPolicy.observesPausedSeek(isPlaying: false, isRenderingVisible: true))
        XCTAssertFalse(SpokenWordTranscriptObservationPolicy.shouldPoll(isPlaying: false, isRenderingVisible: true))
        XCTAssertTrue(SpokenWordTranscriptObservationPolicy.observesPausedSeek(isPlaying: false, isRenderingVisible: true))

        // 暂停 + 不可见：全部关闭
        XCTAssertTrue(KaraokeStageVisibilityPolicy.isTimelinePaused(isPlaying: false, isRenderingVisible: false))
        XCTAssertFalse(KaraokeStageVisibilityPolicy.observesPausedSeek(isPlaying: false, isRenderingVisible: false))
        XCTAssertFalse(SpokenWordTranscriptObservationPolicy.shouldPoll(isPlaying: false, isRenderingVisible: false))
        XCTAssertFalse(SpokenWordTranscriptObservationPolicy.observesPausedSeek(isPlaying: false, isRenderingVisible: false))
    }

    // MARK: - NP-P1-9: External display background duet line activity set

    func testExternalDisplayActiveBackgroundLineIDsTracksTimeWindowsWithoutBodyCurrentTime() {
        let bg1 = LyricLine(id: "bg-1", timestamp: 12, text: "ooh", endTimestamp: 15, voice: .secondary, isBackingVocal: true)
        let bg2 = LyricLine(id: "bg-2", timestamp: 14, text: "yeah", endTimestamp: 18, voice: .secondary, isBackingVocal: true)
        let lines = [
            LyricLine(id: "main-1", timestamp: 10, text: "Main verse", endTimestamp: 19, background: [bg1, bg2]),
            LyricLine(id: "main-2", timestamp: 20, text: "Next verse")
        ]

        XCTAssertEqual(ExternalDisplayNowPlayingView.activeBackgroundLineIDs(in: [], at: 13), [])
        XCTAssertEqual(ExternalDisplayNowPlayingView.activeBackgroundLineIDs(in: lines, at: 11.5), [])
        XCTAssertEqual(ExternalDisplayNowPlayingView.activeBackgroundLineIDs(in: lines, at: 12.5), ["bg-1"])
        XCTAssertEqual(ExternalDisplayNowPlayingView.activeBackgroundLineIDs(in: lines, at: 14.5), ["bg-1", "bg-2"])
        XCTAssertEqual(ExternalDisplayNowPlayingView.activeBackgroundLineIDs(in: lines, at: 16.0), ["bg-2"])
        XCTAssertEqual(ExternalDisplayNowPlayingView.activeBackgroundLineIDs(in: lines, at: 18.5), [])
    }

    // MARK: - NP-P1-10: Fullscreen MV & immersive transition synchronization

    func testMusicVideoButtonFollowsHoverWithoutLosingKeyboardOrVoiceOverAccess() {
        let visible = MacVideoControlVisibility.isVisible
        XCTAssertFalse(visible(false, false, false))
        XCTAssertTrue(visible(true, false, false))
        XCTAssertTrue(visible(false, true, false))
        XCTAssertTrue(visible(false, false, true))
    }

    func testMusicVideoFullScreenEntryRoutesThroughHostAndExitAvoidsFlashAndSqueeze() {
        // 1. 窗口态点全屏 MV：走宿主 onEnterFullScreen?(nil)，收起效果面板且不绕过返回点记录
        var state = MacNowPlayingFullScreenStageState(
            isWindowFullScreen: false,
            showsImmersiveStage: false,
            showsMusicVideoStage: false,
            musicVideoStageReturnsToFullScreenLayout: false,
            showsNativeFullscreenEffectPicker: true
        )
        let windowedAction = state.requestMusicVideoFullScreen(hasHostFullScreenHandler: true)
        XCTAssertEqual(windowedAction, .routeToHostFullScreen)
        XCTAssertFalse(state.showsNativeFullscreenEffectPicker)
        XCTAssertFalse(state.showsMusicVideoStage)

        // 宿主进入全屏并预期放 MV -> 同步激活全屏 MV 舞台
        XCTAssertTrue(state.applyHostFullScreen(true, effect: .flowingLines, isMusicVideoExpected: true))
        XCTAssertTrue(state.isWindowFullScreen)
        XCTAssertTrue(state.showsMusicVideoStage)
        XCTAssertFalse(state.musicVideoStageReturnsToFullScreenLayout)

        // 2. 宿主开始退出全屏（hostIsFullScreen -> false）时，MV 舞台必须同步撤下，不再被挤压在恢复后的窗口壳层中
        XCTAssertTrue(state.applyHostFullScreen(false, effect: .flowingLines, isMusicVideoExpected: true))
        XCTAssertFalse(state.isWindowFullScreen)
        XCTAssertFalse(state.showsMusicVideoStage)
        XCTAssertFalse(state.showsImmersiveStage)

        // 3. 已在全屏双栏中点 MV 全屏：直接切到 MV 舞台并记下退出回到双栏
        var fsTwoColumn = MacNowPlayingFullScreenStageState(
            isWindowFullScreen: true,
            showsImmersiveStage: false,
            showsMusicVideoStage: false,
            musicVideoStageReturnsToFullScreenLayout: false,
            showsNativeFullscreenEffectPicker: true
        )
        let inFullScreenAction = fsTwoColumn.requestMusicVideoFullScreen(hasHostFullScreenHandler: true)
        XCTAssertEqual(inFullScreenAction, .showInCurrentFullScreen)
        XCTAssertTrue(fsTwoColumn.showsMusicVideoStage)
        XCTAssertTrue(fsTwoColumn.musicVideoStageReturnsToFullScreenLayout)

        // 4. 沉浸全屏通过绿灯/菜单退出：willExit 不提前清 showsImmersiveStage（避免闪回原生双栏），didExit 原子清理
        var immersiveState = MacNowPlayingFullScreenStageState(
            isWindowFullScreen: true,
            showsImmersiveStage: true,
            showsMusicVideoStage: false,
            musicVideoStageReturnsToFullScreenLayout: false,
            showsNativeFullscreenEffectPicker: true
        )
        immersiveState.applyWillExitFullScreen()
        XCTAssertFalse(immersiveState.showsNativeFullscreenEffectPicker)
        XCTAssertTrue(immersiveState.isWindowFullScreen)
        XCTAssertTrue(immersiveState.showsImmersiveStage)

        immersiveState.applyDidExitFullScreen()
        XCTAssertFalse(immersiveState.isWindowFullScreen)
        XCTAssertFalse(immersiveState.showsImmersiveStage)
        XCTAssertFalse(immersiveState.showsMusicVideoStage)
        XCTAssertFalse(immersiveState.musicVideoStageReturnsToFullScreenLayout)
    }

    // MARK: - NP-P1-14: Fullscreen cover side vertical reserve on 13"/14" MacBook

    func testFullScreenCoverSideReservesRealChromeHeightOnCompactMacBooks() {
        let air13 = MacNowPlayingControlsPolicy.coverSide(
            surfaceHeight: 860,
            isWindowFullScreen: true,
            showsCoverTransport: true
        )
        let pro14 = MacNowPlayingControlsPolicy.coverSide(
            surfaceHeight: 949,
            isWindowFullScreen: true,
            showsCoverTransport: true
        )
        let desktop = MacNowPlayingControlsPolicy.coverSide(
            surfaceHeight: 1080,
            isWindowFullScreen: true,
            showsCoverTransport: true
        )

        XCTAssertEqual(air13, 320)
        XCTAssertEqual(pro14, 409)
        XCTAssertEqual(desktop, 520)
        // 860pt 屏上 320pt 封面 + ~533pt 最坏情况下左栏开销 <= 860pt，不纵向裁切
        XCTAssertLessThanOrEqual(air13 + 533, 860)
        XCTAssertLessThanOrEqual(pro14 + 533, 949)
    }

    // MARK: - NP-P1-15: Escape deduplication & visibility power/drift scheduling

    func testImmersiveEscapeGateDeduplicatesSameKeypressAndAllowsFollowUp() {
        let gate = MacImmersiveEscapeGate(cooldown: 0.05)
        XCTAssertTrue(gate.claim(now: 100.00))
        XCTAssertFalse(gate.claim(now: 100.01))
        XCTAssertFalse(gate.claim(now: 100.049))
        XCTAssertTrue(gate.claim(now: 100.06))
    }

    func testImmersiveVisibilityPowerActionCancelsDriftWhenHiddenAndAvoidsDuplicateLowPower() {
        // 隐藏窗口时无论是否省电、是否就绪，均取消全部任务（含 restDriftTask）
        XCTAssertEqual(
            MacImmersiveVisibilityPowerAction.resolve(visible: false, isStageReady: true, isLowPower: true),
            .cancelAllTasks
        )
        XCTAssertEqual(
            MacImmersiveVisibilityPowerAction.resolve(visible: false, isStageReady: false, isLowPower: false),
            .cancelAllTasks
        )

        // 省电档切回可见时仅恢复防烧屏漂移，不再重复调度 scheduleLowPower
        XCTAssertEqual(
            MacImmersiveVisibilityPowerAction.resolve(visible: true, isStageReady: true, isLowPower: true),
            .restartRestDriftOnly
        )

        // 首次进入尚未 stageReady 时不提前调度，交给 stageReady 完成后的单一路径
        XCTAssertEqual(
            MacImmersiveVisibilityPowerAction.resolve(visible: true, isStageReady: false, isLowPower: false),
            .waitForStageReady
        )

        // 常规唤醒态切回可见时重新调度控件隐藏与省电计时
        XCTAssertEqual(
            MacImmersiveVisibilityPowerAction.resolve(visible: true, isStageReady: true, isLowPower: false),
            .scheduleChromeAndLowPower
        )
    }
}
