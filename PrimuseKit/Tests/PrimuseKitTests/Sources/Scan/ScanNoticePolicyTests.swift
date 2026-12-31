import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scan stop notices")
struct ScanNoticePolicyTests {
    @Test func manualInterventionSurvivesRelaunchUntilRepaired() throws {
        var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil, directories: ["/"], mode: .automatic
        ).recordingAutomaticResumeFailure()
        checkpoint.requiresUserAction = true
        let data = try JSONEncoder().encode(checkpoint)
        let restored = try JSONDecoder().decode(ScanCheckpoint.self, from: data)
        #expect(!restored.canAutomaticallyResume(at: .distantFuture))
        #expect(ScanCheckpoint.earliestAutomaticResumeDate(in: [restored]) == nil)
        #expect(restored.clearingAutomaticResumeFailure().canAutomaticallyResume())
        var paused = restored
        paused.isPausedByUser = true
        #expect(!paused.clearingAutomaticResumeFailure().canAutomaticallyResume(at: .distantFuture))
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "requiresUserAction")
        let old = try JSONDecoder().decode(ScanCheckpoint.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(!old.canAutomaticallyResume())
        #expect(old.canAutomaticallyResume(at: .distantFuture))
    }

    private func kind(signIn: Bool = false, missing: Bool = false, transient: Bool = false) -> ScanStopKind {
        ScanNoticePolicy.kind(of: .init(requiresSignIn: signIn, isMissingFolder: missing, isTransient: transient))
    }

    @Test("Sign-in comes first, then a missing folder, then interruptions")
    func kinds() {
        #expect(kind(signIn: true, missing: true, transient: true) == .signInRequired)
        #expect(kind(missing: true, transient: true) == .folderMissing)
        #expect(kind(transient: true) == .interrupted)
        #expect(kind() == .failed)
    }

    @Test("Interruptions are logged, never notified")
    func categories() {
        #expect(ScanNoticePolicy.noticeCategory(for: .signInRequired) == .scanNeedsSignIn)
        #expect(ScanNoticePolicy.noticeCategory(for: .folderMissing) == .scanFolderMissing)
        #expect(ScanNoticePolicy.noticeCategory(for: .failed) == .scanFailed)
        #expect(ScanNoticePolicy.noticeCategory(for: .interrupted) == nil)
    }

    @Test("Interruptions while away, or just after coming back, end as interruptions")
    func interruptionWhileAway() {
        #expect(ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: false, secondsSinceReturningToForeground: nil))
        #expect(ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: 4))
        #expect(ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: 0))
    }

    @Test("An interruption long after coming back is an ordinary failure")
    func interruptionInFront() {
        #expect(!ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: nil))
        #expect(!ScanNoticePolicy.treatsAsInterruption(
            kind: .interrupted, isApplicationActive: true,
            secondsSinceReturningToForeground: ScanNoticePolicy.resumeSettleWindow
        ))
        #expect(!ScanNoticePolicy.treatsAsInterruption(kind: .interrupted, isApplicationActive: true, secondsSinceReturningToForeground: -1))
    }

    @Test("Problems the listener has to fix are never treated as interruptions")
    func otherKinds() {
        for stop in [ScanStopKind.signInRequired, .folderMissing, .failed] {
            #expect(!ScanNoticePolicy.treatsAsInterruption(kind: stop, isApplicationActive: false, secondsSinceReturningToForeground: nil))
            #expect(!ScanNoticePolicy.treatsAsInterruption(kind: stop, isApplicationActive: true, secondsSinceReturningToForeground: 1))
        }
    }

    @Test("An app left open looks at an unfinished scan again without leaving the foreground")
    func foregroundRevisit() {
        let now = Date(timeIntervalSince1970: 100_000)
        func delay(_ ready: Bool, _ backoff: TimeInterval?) -> TimeInterval? {
            ScanNoticePolicy.foregroundRevisitDelay(
                hasReadyScan: ready, nextBackoffDate: backoff.map { now.addingTimeInterval($0) }, now: now
            )
        }
        #expect(delay(false, nil) == nil)
        #expect(delay(false, 300) == 301)
        #expect(delay(false, -5) == 1)
        #expect(delay(true, nil) == ScanNoticePolicy.foregroundRevisitInterval)
        #expect(delay(true, 300) == ScanNoticePolicy.foregroundRevisitInterval)
        #expect(delay(true, 10) == 11)
    }

    // MARK: Going on by itself

    @Test("An unfinished scan goes on by itself after longer and longer pauses, then waits for the person")
    func continuationPauses() {
        let policy = ScanContinuationPolicy.standard
        #expect((0...8).map { policy.pause(afterStops: $0, startsOver: false) } == [nil, 60, 120, 300, 600, 1_200, 2_400, nil, nil])
        #expect((1...7).map { policy.pause(afterStops: $0, startsOver: true) } == [300, 600, 1_200, 2_400, 4_800, 9_600, nil])
        #expect(policy.stopsBeforeGivingUp == 6)
        #expect(policy.keepsTrying(afterStops: 6))
        #expect(!policy.keepsTrying(afterStops: 7))
    }

    @Test("A library that is slow to read at the start rests ten times as long")
    func continuationRestsAfterASlowStart() {
        let policy = ScanContinuationPolicy.standard
        #expect(policy.pause(afterStops: 1, startsOver: false, preparation: 2) == 60)
        #expect(policy.pause(afterStops: 1, startsOver: false, preparation: 15) == 150)
        #expect(policy.pause(afterStops: 1, startsOver: false, preparation: 5_000) == 2_400)
        #expect(policy.pause(afterStops: 1, startsOver: false, preparation: .infinity) == 60)
        #expect(policy.pause(afterStops: 7, startsOver: false, preparation: 15) == nil)
    }

    @Test("A new network brings the next try forward, a flapping one does not hammer the source")
    func networkChange() {
        let policy = ScanContinuationPolicy.standard
        #expect(policy.delayAfterNetworkChange(sinceStop: 600) == ScanContinuationPolicy.resumeAfterNetworkChange)
        #expect(policy.delayAfterNetworkChange(sinceStop: 10) == 50)
        #expect(policy.delayAfterNetworkChange(sinceStop: 100, preparation: 15) == 50)
        #expect(policy.delayAfterNetworkChange(sinceStop: -30) == 60)
    }

    @Test("Each stop is counted in the checkpoint and holds the next try back")
    func recordsInterruptions() {
        let now = Date(timeIntervalSince1970: 100_000)
        let checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(existing: nil, directories: ["/"], mode: .automatic)
        let first = checkpoint.recordingInterruption(pause: 60, at: now)
        #expect(first.automaticResumeFailureCount == 1)
        #expect(!first.canAutomaticallyResume(at: now.addingTimeInterval(59)))
        #expect(first.canAutomaticallyResume(at: now.addingTimeInterval(60)))
        let many = (0..<20).reduce(first) { stopped, _ in stopped.recordingInterruption(pause: 60, at: now) }
        #expect(many.automaticResumeFailureCount == 8)
        #expect(many.directoryState?.pendingDirectories == ["/"], "progress is kept")
        #expect(many.clearingAutomaticResumeFailure().automaticResumeFailureCount == 0)
    }

    @Test("The words on the card name the reason and exist")
    func pausedTexts() {
        for key in ["scan.paused.format", "scan.stopped.format", "scan.stopped.nothingRead.format"] {
            let text = PMString(key, "TIMEOUT")
            #expect(text.contains("TIMEOUT") && text != key)
        }
        for key in ["scan.reason.libraryBusy", "scan.waiting.lowData", "scan.waiting.thermal"] {
            #expect(PMString(key) != key)
        }
    }

    // MARK: Whether a run got any further

    private func entry(_ path: String, isDirectory: Bool = true) -> SourceSyncIndexedItem {
        SourceSyncIndexedItem(
            stableKey: "path:\(path)", path: path, parentPath: "/Music", isDirectory: isDirectory, size: 0, modifiedDate: nil, revision: nil
        )
    }

    @Test("Listing a folder that was listed before is not progress; a new entry or a finished folder is")
    func walkProgress() {
        var log = SourceScanWalkLog()
        log.updateValue(entry("/Music/Scans"), forKey: "path:/Music/Scans")
        let stopped = SourceScanResumeState(pendingDirectories: ["/Music", "/Music/Live"], walkLog: log)
        let mark = ScanWalkMark(resuming: stopped, roots: 1)
        #expect(!mark.isPassed(by: stopped))

        // 断在 CUE 上的文件夹重新列了一遍，下面走过的子文件夹又排进队列：条目没多，待列的也没少。
        log.updateValue(entry("/Music/Scans"), forKey: "path:/Music/Scans")
        #expect(!mark.isPassed(by: SourceScanResumeState(pendingDirectories: ["/Music", "/Music/Live", "/Music/Scans"], walkLog: log)))
        #expect(!mark.isPassed(by: SourceScanResumeState(pendingDirectories: ["/Music", "/Music/Live"], walkLog: log)))

        #expect(mark.isPassed(by: SourceScanResumeState(pendingDirectories: ["/Music"], walkLog: log)))
        log.updateValue(entry("/Music/new.flac", isDirectory: false), forKey: "path:/Music/new.flac")
        #expect(mark.isPassed(by: SourceScanResumeState(pendingDirectories: ["/Music", "/Music/Live"], walkLog: log)))
    }

    @Test("A walk that starts at the selected folders has got nowhere until one of them is listed")
    func walkProgressFromTheStart() {
        let mark = ScanWalkMark(resuming: nil, roots: 2)
        #expect(!mark.isPassed(by: SourceScanResumeState(pendingDirectories: ["/Music", "/Books"])))
        #expect(mark.isPassed(by: SourceScanResumeState(pendingDirectories: ["/Books"])), "an empty folder counts too")
        #expect(mark.isPassed(by: SourceScanResumeState(
            pendingDirectories: ["/Music", "/Books", "/Music/Live"], index: ["path:/Music/Live": entry("/Music/Live")]
        )))
    }

    @Test("A checkpoint in the scanning phase has not read anything by itself")
    func readSomething() {
        var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(existing: nil, directories: ["/Music"], mode: .automatic)
        #expect(!checkpoint.hasReadSomething)
        checkpoint.phase = .scanning
        #expect(!checkpoint.hasReadSomething, "the phase changes before the first folder is listed")
        checkpoint.directoryState = SourceScanResumeState(
            pendingDirectories: ["/Music"], index: ["path:/Music/Live": entry("/Music/Live")]
        )
        #expect(checkpoint.hasReadSomething)
        checkpoint.directoryState = SourceScanResumeState(pendingDirectories: ["/Music"])
        for pages in [0, 1] {
            checkpoint.subsonicCatalogState = SubsonicCatalogResumeState(
                catalogRevision: nil, nextOffset: nil, completedPageCount: pages, stagedSongCount: 0, firstPageItemIDs: []
            )
            #expect(checkpoint.hasReadSomething == (pages > 0))
        }
    }
}
