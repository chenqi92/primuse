import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scene transition scan quiescence")
struct SceneTransitionScanQuiescePolicyTests {
    private func disposition(
        _ phase: ScenePhaseKind,
        playing: Bool = false,
        remaining: TimeInterval = 30
    ) -> SceneTransitionScanQuiescePolicy.CancelDisposition {
        SceneTransitionScanQuiescePolicy.disposition(
            for: phase, isBackgroundPlaybackActive: playing, backgroundSecondsRemaining: remaining
        )
    }

    @Test("Control Center, banners and the app switcher never cancel the scan")
    func inactiveAndActiveKeepTheScan() {
        #expect(disposition(.inactive) == .skip)
        #expect(disposition(.inactive, playing: true) == .skip)
        #expect(disposition(.active) == .skip)
    }

    @Test("Leaving the foreground while music plays keeps the scan running")
    func backgroundPlaybackKeepsTheScan() {
        #expect(disposition(.background, playing: true) == .keepRunningForPlayback)
        #expect(disposition(.background, playing: true, remaining: 2) == .keepRunningForPlayback)
    }

    @Test("Without playback a short trip away does not interrupt the scan")
    func backgroundWithoutPlaybackWaitsOutAGrace() {
        // 30 秒的后台窗口: 跑 20 秒, 留 10 秒落检查点。
        #expect(disposition(.background, remaining: 30) == .cancelAfterGrace(20))
        #expect(disposition(.background, remaining: 25) == .cancelAfterGrace(15))
        // 读不出有限的剩余时间时按最长宽限, 断言到期回调兜底。
        #expect(disposition(.background, remaining: .greatestFiniteMagnitude) == .cancelAfterGrace(20))
    }

    @Test("A window too short for the reserve cancels at once")
    func narrowBackgroundWindowCancelsNow() {
        #expect(disposition(.background, remaining: 10) == .cancelNow)
        #expect(disposition(.background, remaining: 4) == .cancelNow)
        #expect(SceneTransitionScanQuiescePolicy.backgroundGrace(secondsRemaining: 0) == 0)
    }

    @Test("Background audio makes the window unbounded")
    func backgroundPlaybackAlwaysResumes() {
        #expect(SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: 5,
            isBackgroundPlaybackActive: true,
            hasScheduledProcessingWake: true
        ))
        // `UIApplication.backgroundTimeRemaining` 在有后台音频时给的就是这个值。
        #expect(SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: .greatestFiniteMagnitude,
            isBackgroundPlaybackActive: false,
            hasScheduledProcessingWake: true
        ))
        #expect(SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: .infinity,
            isBackgroundPlaybackActive: false,
            hasScheduledProcessingWake: true
        ))
    }

    @Test("A window too small for the preflight defers to the scheduled wake")
    func narrowWindowWithScheduledWakeDefers() {
        #expect(!SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: 8,
            isBackgroundPlaybackActive: false,
            hasScheduledProcessingWake: true
        ))
        // 窗口装得下预检就照常续扫。
        #expect(SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: 25,
            isBackgroundPlaybackActive: false,
            hasScheduledProcessingWake: true
        ))
    }

    @Test("Without a scheduled wake the work is never stranded")
    func narrowWindowWithoutScheduledWakeStillResumes() {
        #expect(SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: 8,
            isBackgroundPlaybackActive: false,
            hasScheduledProcessingWake: false
        ))
        #expect(SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: 0,
            isBackgroundPlaybackActive: false,
            hasScheduledProcessingWake: false
        ))
    }
}

@Suite("Scan continued processing")
struct ScanContinuedProcessingPolicyTests {
    private func disposition(
        context: BaiduSnapshotExecutionContext = .userInitiatedForeground,
        isForegroundOnlySource: Bool = false,
        isApplicationActive: Bool = true,
        hasUserInitiatedIntent: Bool = false,
        hasExistingSession: Bool = false
    ) -> ScanContinuedProcessingPolicy.Disposition {
        ScanContinuedProcessingPolicy.requestDisposition(
            context: context,
            isForegroundOnlySource: isForegroundOnlySource,
            isApplicationActive: isApplicationActive,
            hasUserInitiatedIntent: hasUserInitiatedIntent,
            hasExistingSession: hasExistingSession
        )
    }

    @Test("A user-started foreground scan asks the system for background time")
    func userInitiatedForegroundSubmits() {
        #expect(disposition() == .submit)
        #expect(disposition(hasExistingSession: true) == .keepExisting)
    }

    @Test("Only a foreground user action may ask")
    func backgroundAndInactiveNeverSubmit() {
        #expect(disposition(isApplicationActive: false) == .skip)
        #expect(disposition(context: .background, hasUserInitiatedIntent: true) == .skip)
    }

    @Test("A foreground resume renews the session only for the user's own intent")
    func foregroundResumeNeedsTheIntent() {
        // 自动扫描停下后的续扫: 没有这份意图, 不该弹出系统任务卡片。
        #expect(disposition(context: .foregroundResume) == .skip)
        #expect(
            disposition(context: .foregroundResume, hasUserInitiatedIntent: true) == .submit
        )
        #expect(
            disposition(
                context: .foregroundResume,
                hasUserInitiatedIntent: true,
                hasExistingSession: true
            ) == .keepExisting
        )
    }

    @Test("A scan the user started stays theirs after the process is gone")
    func userInitiatedCheckpointSurvivesRelaunch() throws {
        var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil, directories: ["/Music"], mode: .automatic
        )
        #expect(!checkpoint.isUserInitiated)
        checkpoint.isUserInitiated = true
        let data = try JSONEncoder().encode(checkpoint)
        let restored = try JSONDecoder().decode(ScanCheckpoint.self, from: data)
        #expect(restored.isUserInitiated)
        // 旧版写的检查点没有这一项: 当作自动扫描。
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "isUserInitiated")
        let legacy = try JSONDecoder().decode(ScanCheckpoint.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(!legacy.isUserInitiated)
        #expect(legacy.directories == ["/Music"])
    }

    @Test("A foreground-only source is never pushed into the background")
    func foregroundOnlySourceSkips() {
        #expect(disposition(isForegroundOnlySource: true) == .skip)
        #expect(
            disposition(
                context: .foregroundResume,
                isForegroundOnlySource: true,
                hasUserInitiatedIntent: true
            ) == .skip
        )
    }

    @Test("System UI cancellation stops the scan in both foreground and background")
    func expirationAlwaysPauses() {
        #expect(ScanContinuedProcessingPolicy.Interruption.systemExpiration.pausesScan(isApplicationActive: false))
        #expect(ScanContinuedProcessingPolicy.Interruption.systemExpiration.pausesScan(isApplicationActive: true))
        #expect(ScanContinuedProcessingPolicy.Interruption.stalled.pausesScan(isApplicationActive: false))
        #expect(!ScanContinuedProcessingPolicy.Interruption.stalled.pausesScan(isApplicationActive: true))
    }

    @Test("Slow server requests keep running under background audio but system cancellation still wins")
    func backgroundPlaybackSurvivesProgressWatchdog() {
        #expect(!ScanContinuedProcessingPolicy.Interruption.stalled.pausesScan(
            isApplicationActive: false, isBackgroundPlaybackActive: true
        ))
        #expect(ScanContinuedProcessingPolicy.Interruption.systemExpiration.pausesScan(
            isApplicationActive: false, isBackgroundPlaybackActive: true
        ))
    }

    @Test("A request still in flight keeps reporting for a bounded time")
    func inFlightHeartbeatIsBounded() {
        #expect(ScanContinuedProcessingPolicy.inFlightHeartbeatInterval < 20)
        #expect(ScanContinuedProcessingPolicy.continuesInFlightHeartbeat(elapsed: 0))
        #expect(ScanContinuedProcessingPolicy.continuesInFlightHeartbeat(elapsed: 100))
        #expect(!ScanContinuedProcessingPolicy.continuesInFlightHeartbeat(
            elapsed: ScanContinuedProcessingPolicy.maximumInFlightHeartbeat
        ))
        #expect(!ScanContinuedProcessingPolicy.continuesInFlightHeartbeat(elapsed: .infinity))
    }

    @Test("Liveness ticks move a known total but leave an unknown one indeterminate")
    func reportedUnitsAddTicksOnlyToKnownTotals() {
        let known = ScanContinuedProcessingPolicy.reportedUnits(
            scannedCount: 30, totalCount: 40, auxiliaryCount: 2, livenessTicks: 3
        )
        #expect(known.completed == 35)
        #expect(known.total == 45)
        let unknown = ScanContinuedProcessingPolicy.reportedUnits(
            scannedCount: 30, totalCount: 0, auxiliaryCount: 0, livenessTicks: 3
        )
        #expect(unknown.completed == 0)
        #expect(unknown.total == 0)
        let auxiliaryOnly = ScanContinuedProcessingPolicy.reportedUnits(
            scannedCount: 30, totalCount: 0, auxiliaryCount: 2, livenessTicks: 3
        )
        #expect(auxiliaryOnly.completed == 2)
        #expect(auxiliaryOnly.total == 2)
    }

    @Test("An unknown total reports indeterminate progress")
    func unknownTotalStaysIndeterminate() {
        let units = ScanContinuedProcessingPolicy.progressUnits(scannedCount: 1234, totalCount: 0)
        #expect(units.completed == 0)
        #expect(units.total == 0)
        #expect(
            ScanContinuedProcessingPolicy.progressSubtitle(
                sourceName: "WebDAV", scannedCount: 1234, totalCount: 0
            ) == "WebDAV · 1234"
        )
    }

    @Test("A full song count still leaves room for verified batches and the final commit")
    func pagedComparisonProgress() {
        let total = 466_695
        let progress = [0, 2_000, 4_000, total].map { compared in
            ScanContinuedProcessingPolicy.reportedUnits(
                scannedCount: total, totalCount: total, auxiliaryCount: 100_000,
                livenessTicks: 1, pagedComparisonCount: compared
            )
        }
        for (before, after) in zip(progress, progress.dropFirst()) {
            #expect(before.completed < after.completed)
            #expect(before.total == after.total)
            #expect(after.completed < after.total)
        }
        let unknown = ScanContinuedProcessingPolicy.reportedUnits(
            scannedCount: 500, totalCount: 0, auxiliaryCount: 12, livenessTicks: 1, pagedComparisonCount: 0
        )
        #expect(unknown.total == 0 && unknown.completed == 0)
    }

    @Test("A known total is clamped and reported as a fraction")
    func knownTotalIsClamped() {
        let units = ScanContinuedProcessingPolicy.progressUnits(scannedCount: 30, totalCount: 40)
        #expect(units.completed == 30)
        #expect(units.total == 40)
        // 目录还没走完时计数可以短暂超过已知总数。
        let clamped = ScanContinuedProcessingPolicy.progressUnits(
            scannedCount: 90, totalCount: 40
        )
        #expect(clamped.completed == 40)
        let negative = ScanContinuedProcessingPolicy.progressUnits(
            scannedCount: -5, totalCount: 40
        )
        #expect(negative.completed == 0)
        #expect(
            ScanContinuedProcessingPolicy.progressSubtitle(
                sourceName: "WebDAV", scannedCount: 30, totalCount: 40
            ) == "WebDAV · 30 / 40"
        )
        #expect(
            ScanContinuedProcessingPolicy.progressSubtitle(
                sourceName: "", scannedCount: 30, totalCount: 40
            ) == "30 / 40"
        )
    }
}
