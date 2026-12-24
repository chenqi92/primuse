import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 扫描停下时归到哪一类(要重新登录、文件夹没了、会自己续上的中断、别的失败),日志里中断写什么原因,
/// 以及通知设置搜得到、跟着设置备份走。
@MainActor
final class ScanFailureNoticeTests: XCTestCase {
    func testSignInFailuresNeedTheListener() {
        XCTAssertEqual(ScanService.scanStopKind(of: SourceError.authenticationFailed), .signInRequired)
        XCTAssertEqual(ScanService.scanStopKind(of: AudiobookshelfServiceError.authenticationFailed), .signInRequired)
        XCTAssertEqual(ScanService.scanStopKind(of: CloudDriveError.tokenExpired), .signInRequired)
    }

    func testAKeychainThatIsNotReadableYetIsAnInterruptionNotASignInProblem() {
        XCTAssertEqual(
            ScanService.scanStopKind(of: CloudDriveError.credentialTemporarilyUnavailable(-25308)),
            .interrupted
        )
    }

    func testAMissingFolderAsksToChooseFoldersAgain() {
        XCTAssertEqual(ScanService.scanStopKind(of: SourceError.pathNotFound("/Music")), .folderMissing)
    }

    func testNetworkTimeoutsRateLimitsAndUnfinishedCommitsAreInterruptions() {
        XCTAssertEqual(ScanService.scanStopKind(of: URLError(.notConnectedToInternet)), .interrupted)
        XCTAssertEqual(ScanService.scanStopKind(of: URLError(.timedOut)), .interrupted)
        XCTAssertEqual(ScanService.scanStopKind(of: SourceError.timeout), .interrupted)
        XCTAssertEqual(ScanService.scanStopKind(of: HTTPResponseFailure(statusCode: 429)), .interrupted)
        XCTAssertEqual(ScanService.scanStopKind(of: PagedBatchedCommitFailure.stalled), .interrupted)
        XCTAssertEqual(
            ScanService.scanStopKind(of: SourceError.connectionFailed("Unable to persist the music library")),
            .interrupted
        )
    }

    func testOtherErrorsAreFailures() {
        XCTAssertEqual(ScanService.scanStopKind(of: SourceError.connectionFailed("HTTP 500")), .failed)
        XCTAssertEqual(ScanService.scanStopKind(of: AudiobookshelfServiceError.badServerResponse(500)), .failed)
        XCTAssertEqual(ScanService.scanStopKind(of: NSError(domain: "ScanFailureNoticeTests", code: 1)), .failed)
    }

    func testInterruptionReasonsWrittenToTheLog() {
        XCTAssertTrue(ScanService.isResumableCommitFailure(PagedBatchedCommitFailure.cannotApply))
        XCTAssertFalse(ScanService.isResumableCommitFailure(SourceError.connectionFailed("HTTP 500")))
        XCTAssertEqual(ScanService.interruptionReason(of: PagedBatchedCommitFailure.catalogFailed), "commit")
        XCTAssertEqual(ScanService.interruptionReason(of: HTTPResponseFailure(statusCode: 503, retryAfter: 30)), "rateLimited")
        XCTAssertEqual(ScanService.interruptionReason(of: SourceError.timeout), "timeout")
        XCTAssertEqual(ScanService.interruptionReason(of: URLError(.timedOut)), "timeout")
        XCTAssertEqual(ScanService.interruptionReason(of: URLError(.networkConnectionLost)), "network")
        XCTAssertEqual(ScanService.interruptionReason(of: SourceError.connectionFailed("HTTP 500")), "other")
    }

    #if os(iOS)
    /// 扫描途中进程被系统收走:重新打开后续扫的还是用户点的那一次,照样能申请后台时间;自动扫描和用户自己停掉的不算。
    func testAnUnfinishedScanTheUserStartedIsStillTheirsAfterARelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanIntent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let first = ScanService(fileManager: ScanStateRootFileManager(root: root))
        for id in ["mine", "automatic"] {
            first.checkpoints[id] = ScanCheckpointPreparationPolicy.preparingCheckpoint(
                existing: nil, directories: ["/Music"], mode: .automatic
            )
        }
        first.userInitiatedScanIntents = ["mine"]
        let firstSave = await first.persistCheckpoints(force: true)?.value
        XCTAssertEqual(firstSave, true)

        let relaunched = ScanService(fileManager: ScanStateRootFileManager(root: root))
        XCTAssertEqual(relaunched.userInitiatedScanIntents, ["mine"])
        XCTAssertEqual(relaunched.userInitiatedScanSourceIDs, ["mine"], "流量、低电量下照样续扫,扫完照样通知")
        relaunched.cancelScan(for: "mine", automaticallyResumes: false)
        let secondSave = await relaunched.persistCheckpoints(force: true)?.value
        XCTAssertEqual(secondSave, true)

        let again = ScanService(fileManager: ScanStateRootFileManager(root: root))
        XCTAssertEqual(Set(again.checkpoints.keys), ["mine", "automatic"], "两份进度都留着")
        XCTAssertTrue(again.userInitiatedScanIntents.isEmpty, "用户自己停掉的不再申请")
    }
    #endif

    func testNotificationSettingsAreSearchableAndTravelWithSettings() {
        for id in ["notifications.history", "notifications.sound", "notifications.inApp", "storage.notifyBackfill"] {
            XCTAssertEqual(SettingsCatalog.byID[id]?.page, .notifications, id)
        }
        XCTAssertTrue(SettingsCatalog.search("提示音").contains { $0.id == "notifications.sound" })
        XCTAssertTrue(SettingsCatalog.search("通知记录").contains { $0.id == "notifications.history" })
        for key in [NoticeSoundChoice.storageKey, NoticeInAppSetting.storageKey, UserNotificationService.notifyLongTasksKey] {
            XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key), key)
        }
    }

    func testNoticeCardsExposeDirectActionsAndConciseBody() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let pausedDraft = NoticeDrafts.scanPaused(sourceID: "nav", sourceName: "Navidrome", scannedCount: 169_000)
        let pausedRecord = NoticeRecord(draft: pausedDraft, delivery: .inAppBanner, at: now)
        XCTAssertEqual(pausedRecord.actions, [.resumeScan(sourceID: "nav")])
        XCTAssertTrue(pausedRecord.whatHappened.isEmpty)
        XCTAssertTrue(pausedRecord.cardBody.contains("169"))
        XCTAssertTrue(pausedRecord.emphasizesPrimaryAction)

        let legacyDraft = NoticeDraft(
            category: .scanPaused, sourceID: "nav",
            title: "扫描已暂停", subtitle: "Navidrome",
            body: "旧版长说明", whatHappened: "扫描「Navidrome」停在第 1200 首",
            actions: [.resumeScan(sourceID: "nav")], isUserInitiated: false
        )
        let legacyRecord = NoticeRecord(draft: legacyDraft, delivery: .recordOnly, at: now)
        XCTAssertEqual(legacyRecord.cardBody, "扫描「Navidrome」停在第 1200 首")
    }
}
