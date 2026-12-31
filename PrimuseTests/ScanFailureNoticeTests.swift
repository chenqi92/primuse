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
        // 云盘接口临时出错、请求太多这一次没排上:过一会儿再问多半就好,不算失败。
        XCTAssertEqual(ScanService.scanStopKind(of: HTTPResponseFailure(statusCode: 502, isRetryable: true)), .interrupted)
        XCTAssertEqual(ScanService.scanStopKind(of: RequestExecutor.AdmissionError.queueFull), .interrupted)
        // 反向代理等不到服务器时代答的,和超时、断线是一回事。
        for error in [HTTPResponseFailure(statusCode: 504) as any Error, HTTPResponseFailure(statusCode: 408),
                      AudiobookshelfServiceError.badServerResponse(502), SongloftServiceError.badServerResponse(504)] {
            XCTAssertEqual(ScanService.scanStopKind(of: error), .interrupted, "\(error)")
        }
    }

    func testOtherErrorsAreFailures() {
        XCTAssertEqual(ScanService.scanStopKind(of: HTTPResponseFailure(statusCode: 500)), .failed)
        XCTAssertEqual(ScanService.scanStopKind(of: SourceError.connectionFailed("HTTP 500")), .failed)
        XCTAssertEqual(ScanService.scanStopKind(of: AudiobookshelfServiceError.badServerResponse(500)), .failed)
        XCTAssertEqual(ScanService.scanStopKind(of: AudiobookshelfNoBookReadableError(reason: "network -1001")), .failed)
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
        XCTAssertEqual(ScanService.interruptionReason(of: CloudDriveError.rateLimited), "rateLimited")
        XCTAssertEqual(ScanService.interruptionReason(of: HTTPResponseFailure(statusCode: 502, isRetryable: true)), "server")
        XCTAssertEqual(ScanService.interruptionReason(of: RequestExecutor.AdmissionError.queueFull), "queue")
        XCTAssertEqual(ScanService.interruptionReason(of: HTTPResponseFailure(statusCode: 504)), "timeout")
        XCTAssertEqual(ScanService.interruptionReason(of: SongloftServiceError.badServerResponse(502)), "server")
        XCTAssertEqual(
            ScanService.interruptionReason(of: AudiobookshelfNoBookReadableError(reason: "http 504")), "noBookReadable(http 504)"
        )
        for reason in [ScanPauseReason.rateLimited, .timeout, .network, .server, .queue, .other] {
            XCTAssertFalse(reason.text.hasPrefix("source_diag"), reason.rawValue)
        }
    }

    #if os(iOS)
    /// 扫描途中进程被系统收走:重新打开后续扫的还是用户点的那一次,照样能申请后台时间;自动扫描和用户自己停掉的不算。
    func testAnUnfinishedScanTheUserStartedIsStillTheirsAfterARelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanIntent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        func openScanService() -> ScanService {
            finishingAtTeardown(ScanService(
                fileManager: ScanStateRootFileManager(root: root),
                reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
            ))
        }
        let first = openScanService()
        for id in ["mine", "automatic"] {
            first.checkpoints[id] = ScanCheckpointPreparationPolicy.preparingCheckpoint(
                existing: nil, directories: ["/Music"], mode: .automatic
            )
        }
        first.userInitiatedScanIntents = ["mine"]
        let firstSave = await first.persistCheckpoints(force: true)?.value
        XCTAssertEqual(firstSave, true)

        let relaunched = openScanService()
        XCTAssertEqual(relaunched.userInitiatedScanIntents, ["mine"])
        XCTAssertEqual(relaunched.userInitiatedScanSourceIDs, ["mine"], "流量、低电量下照样续扫,扫完照样通知")
        relaunched.cancelScan(for: "mine", automaticallyResumes: false)
        let secondSave = await relaunched.persistCheckpoints(force: true)?.value
        XCTAssertEqual(secondSave, true)

        let again = openScanService()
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

/// 扫描停在网络上之后自己接着扫(REQ-500):一次请求超时隔一会儿再发;还是不行才停下来等,一次比一次等得久,不止接一次,也有个头。
/// 用户自己点的扫描写明「停一下、过会儿接着扫」,自动开始的不吭声,到了要人来点的时候才说。
@MainActor
final class ScanContinuationTests: XCTestCase {
    private let timeoutReason = String(localized: "source_diag_advice_timeout_title")
    private var paused: String { PMString("scan.paused.format", timeoutReason) }
    private var stopped: String { PMString("scan.stopped.format", timeoutReason) }
    /// 超时了该查什么。
    private let timeoutAdvice = String(localized: "source_diag_advice_timeout_suggestion")

    private struct Fixture {
        let source: MusicSource
        let scan: ScanService
        let library: MusicLibrary
        let store: SourcesStore
        let manager: SourceManager

        @MainActor func start(byPerson: Bool = true) -> Bool {
            scan.scanSource(
                source, snapshotExecutionContext: byPerson ? .userInitiatedForeground : .foregroundResume,
                sourceManager: manager, library: library, sourceStore: store, requestsContinuedProcessing: false
            )
        }
        @MainActor var state: ScanService.ScanState? { scan.scanStates[source.id] }
        /// 连着停下了几次。
        @MainActor var stops: Int { scan.checkpoints[source.id]?.automaticResumeFailureCount ?? 0 }
        @MainActor var hasFinished: Bool {
            (store.source(id: source.id)?.lastScannedAt?.timeIntervalSince1970 ?? 0) > 1_000 && !scan.hasActiveScans
        }
        @MainActor func songCount() async -> Int {
            await library.waitForPendingIndex()
            return library.songCountsBySourceID()[source.id] ?? 0
        }
        /// 定时再看的那一趟,不等那么久。
        @MainActor func lookAgain() {
            scan.resumePendingScans(sourceManager: manager, library: library, sourceStore: store, scraperService: nil)
        }
        /// 停下扫描,也把试够次数时记下的通知收走。
        @MainActor func tearDown() {
            scan.cancelAllActiveScans()
            for record in NoticeRecordStore.shared.records where record.sourceID == source.id {
                NoticeRecordStore.shared.remove(record.id)
            }
        }
    }

    private func makeFixture(
        _ connector: any MusicSourceConnector, type: MusicSourceType = .webdav, pauses: [TimeInterval] = [0.1, 0.1, 0.1],
        hasScannedBefore: Bool = false, checks: [SourceDiagnosticCheck] = []
    ) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanContinuation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var source = MusicSource(id: connector.sourceID, name: "Drive", type: type, host: "drive.invalid")
        if !type.isServerLibrary {
            source.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: type)
        }
        if hasScannedBefore { source.lastScannedAt = Date(timeIntervalSince1970: 1_000) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("sources"))
        store.add(source)
        let scan = finishingAtTeardown(ScanService(
            fileManager: ScanStateRootFileManager(root: root), connectorProvider: { _ in connector },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: checks) },
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        ))
        scan.sceneHistory.continuation = ScanContinuationPolicy(
            pauses: pauses, restartPauses: pauses, requestPauses: [0.01, 0.02, 0.03]
        )
        scan.sceneHistory.appKeepsRunning = { true }
        scan.sceneHistory.networkMayWork = { true }
        scan.sceneHistory.snapshotConditions = { SnapshotScanConditions() }
        return Fixture(
            source: source, scan: scan, library: library, store: store, manager: SourceManager(sourcesProvider: { [] })
        )
    }

    private func waitUntil(
        _ expectation: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("never: \(expectation)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: 文件夹走查

    func testAFolderThatTimesOutAFewTimesDoesNotStopTheScan() async throws {
        for timeouts in [1, 3] {
            let drive = UnsteadyDriveConnector(folders: 5, timeouts: ["/Music/2": timeouts])
            let fixture = try makeFixture(drive)
            defer { fixture.scan.cancelAllActiveScans() }
            XCTAssertTrue(fixture.start())
            await fixture.scan.waitForActiveScansToComplete()
            XCTAssertTrue(fixture.hasFinished, "\(timeouts) timeout(s)")
            XCTAssertNil(fixture.state?.pauseMessage)
            XCTAssertNil(fixture.state?.failureMessage)
            let songs = await fixture.songCount()
            XCTAssertEqual(songs, 5)
            let asked = await drive.listed.filter { $0 == "/Music/2" }.count
            XCTAssertEqual(asked, timeouts + 1)
            let limits = await drive.answerLimits
            XCTAssertEqual(limits, [CloudDriveHelper.scanAnswerLimit], "a listing that keeps arriving may take minutes")
        }
    }

    /// 停下来的扫描自己接着扫,接了一次又停下也还会再接;已经列过的不重来。
    func testAScanThatStopsGoesOnByItselfMoreThanOnce() async throws {
        // 每一轮问四次,前两轮都没等到,第三轮第一次就答了。
        let drive = UnsteadyDriveConnector(folders: 3, timeouts: ["/Music/1": 8])
        let fixture = try makeFixture(drive)
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        try await waitUntil("the first stop") { fixture.stops == 1 }
        XCTAssertEqual(fixture.state?.pauseMessage, paused, "the person who started it is told it goes on by itself")
        XCTAssertNil(fixture.state?.failureMessage, "nothing failed for good")
        XCTAssertNil(fixture.state?.pauseAdvice, "nothing to look into while it goes on by itself")
        XCTAssertEqual(fixture.state?.canResume, true, "\"Resume Scan\" can be tapped meanwhile")

        try await waitUntil("the second stop") { fixture.stops == 2 }
        try await waitUntil("the scan finished by itself") { fixture.hasFinished }
        XCTAssertNil(fixture.state?.pauseMessage)
        let songs = await fixture.songCount()
        XCTAssertEqual(songs, 3)
        let listed = await drive.listed
        XCTAssertEqual(listed.filter { $0 == "/Music/1" }.count, 9)
        for folder in ["/Music", "/Music/0", "/Music/2"] {
            XCTAssertEqual(listed.filter { $0 == folder }.count, 1, "\(folder) was already done")
        }
    }

    /// 一直不通:试够次数就不再定时去试,写明白,留着「继续扫描」。换了网络多给一次;人自己点的从头算。
    func testAScanThatNeverGetsThroughStopsTryingAndSaysSo() async throws {
        let drive = UnsteadyDriveConnector(folders: 2, timeouts: ["/Music/1": .max])
        let fixture = try makeFixture(drive, pauses: [0.1, 0.1])
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        try await waitUntil("it goes on twice, then gives up") { fixture.stops == 3 && !fixture.scan.hasActiveScans }
        XCTAssertEqual(fixture.state?.pauseMessage, stopped)
        XCTAssertEqual(fixture.state?.pauseAdvice, timeoutAdvice, "now someone has to look, so it says where")
        XCTAssertNil(fixture.state?.failureMessage)
        XCTAssertEqual(fixture.state?.canResume, true)
        let notice = try XCTUnwrap(NoticeRecordStore.shared.records.first { $0.sourceID == fixture.source.id })
        XCTAssertEqual(notice.cardBody, stopped)
        XCTAssertEqual(notice.actions, [.resumeScan(sourceID: fixture.source.id)])
        NoticeRecordStore.shared.remove(notice.id)

        let asked = await drive.listed.count
        try await Task.sleep(for: .seconds(1.5))
        let later = await drive.listed.count
        XCTAssertEqual(later, asked, "nothing keeps trying behind the scenes")
        XCTAssertNil(fixture.scan.deferredForegroundResumeTask)

        let now = Date().addingTimeInterval(120)
        let anotherNetwork = NetworkMonitor.shared.pathGeneration &+ 1
        XCTAssertTrue(fixture.scan.bringInterruptedScansForward(at: now, networkPath: anotherNetwork))
        XCTAssertEqual(fixture.stops, 2, "one more try")
        let checkpoint = try XCTUnwrap(fixture.scan.checkpoints[fixture.source.id])
        XCTAssertFalse(checkpoint.canAutomaticallyResume(at: now))
        XCTAssertTrue(checkpoint.canAutomaticallyResume(at: now.addingTimeInterval(6)))
        XCTAssertFalse(fixture.scan.bringInterruptedScansForward(at: now, networkPath: anotherNetwork), "one network counts once")

        XCTAssertTrue(fixture.start())
        XCTAssertEqual(fixture.stops, 0, "a scan the person starts begins a new count")
        try await waitUntil("it stopped again") { fixture.stops == 1 }
        XCTAssertEqual(fixture.state?.pauseMessage, paused)
    }

    func testAnAutomaticScanKeepsQuietUntilSomeoneHasToLook() async throws {
        let drive = UnsteadyDriveConnector(folders: 2, timeouts: ["/Music/1": .max])
        let fixture = try makeFixture(drive, pauses: [0.1])
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start(byPerson: false))
        try await waitUntil("the first stop") { fixture.stops == 1 }
        XCTAssertNil(fixture.state?.pauseMessage, "it goes on by itself, nobody has to know")
        XCTAssertNil(fixture.state?.failureMessage)
        try await waitUntil("it gave up") { fixture.stops == 2 }
        XCTAssertEqual(fixture.state?.pauseMessage, stopped)
    }

    /// 整个源不应答:不把剩下的文件夹一个个撞一遍,没列的都在断点里;日志写得出断在哪一步、扫到哪儿、什么网络、几个一起。
    func testASourceThatGoesSilentIsNotAskedForEveryFolder() async throws {
        let folders = (0..<40).map { "/Music/\($0)" }
        let drive = UnsteadyDriveConnector(folders: 40, timeouts: Dictionary(uniqueKeysWithValues: folders.map { ($0, Int.max) }))
        let fixture = try makeFixture(drive, pauses: [600])
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        let asked = await drive.listed.count
        XCTAssertEqual(asked, 1 + 2 + 3, "the root, two folders, then one in each of three more rounds")
        XCTAssertEqual(fixture.stops, 1)
        XCTAssertNotNil(fixture.scan.deferredForegroundResumeTask, "it will go on by itself")
        let pending = fixture.scan.checkpoints[fixture.source.id]?.directoryState?.pendingDirectories ?? []
        XCTAssertEqual(Set(pending), Set(folders))
        let details = fixture.scan.stopDetails(of: fixture.source.id)
        for part in ["request=folderListing", "atOnce=1", "foldersLeft=40", "readAnything=true", "network="] {
            XCTAssertTrue(details.contains(part), "\(part) is missing in: \(details)")
        }
    }

    /// 每接一次都往前走一点:连着停下的次数从头算,一直接到扫完。
    func testEveryRunThatGetsFurtherStartsTheCountAgain() async throws {
        // 答两次、接着五次都超时,反复如此:一轮正好把五次用完就停下。
        let drive = UnsteadyDriveConnector(folders: 5, rhythm: (answers: 2, timeouts: 5))
        let fixture = try makeFixture(drive, pauses: [0.1])
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        try await waitUntil("three runs finish the scan") { fixture.hasFinished }
        let songs = await fixture.songCount()
        XCTAssertEqual(songs, 5)
        let asked = await drive.listed.count
        XCTAssertEqual(asked, 7 + 7 + 2)
    }

    /// 有一张 CUE 总也读不到、旁边还有别的文件夹:重新列出那个文件夹不算往前走,试够次数照样停下来写明白,
    /// 走过的子文件夹不跟着一遍遍重列;日志写得出是断在读文件上。
    func testACueSheetThatNeverArrivesDoesNotKeepTheScanGoing() async throws {
        let drive = UnsteadyDriveConnector(folders: 2, albums: ["/Music"], readTimeouts: .max)
        let fixture = try makeFixture(drive, pauses: [0.1, 0.1])
        defer { fixture.tearDown() }
        XCTAssertTrue(fixture.start())
        try await waitUntil("it goes on twice, then gives up") { fixture.stops == 3 && !fixture.scan.hasActiveScans }
        XCTAssertEqual(fixture.state?.pauseMessage, stopped)
        XCTAssertEqual(fixture.state?.pauseAdvice, timeoutAdvice)
        let details = fixture.scan.stopDetails(of: fixture.source.id)
        XCTAssertTrue(details.contains("request=fileRead"), details)
        let listed = await drive.listed
        XCTAssertEqual(listed, ["/Music", "/Music/0", "/Music/1", "/Music", "/Music"])
        let reads = await drive.reads
        XCTAssertEqual(reads, 3 * 4, "four tries in each of three runs")
        let songsSoFar = await fixture.songCount()
        XCTAssertEqual(songsSoFar, 2)

        await drive.recover()
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertTrue(fixture.hasFinished)
        let relisted = await drive.listed.count
        XCTAssertEqual(relisted, listed.count + 1)
        let songs = await fixture.songCount()
        XCTAssertEqual(songs, 2 + 2, "both tracks of the sheet; the folders beside it are still there")
    }

    /// 存文件的那台一直不通时,不为每张 CUE 各等上几遍:文件夹照样都列一遍,没读到的留给下一轮。
    func testUnreadableCueSheetsDoNotHoldUpTheRestOfTheWalk() async throws {
        let folders = (0..<8).map { "/Music/\($0)" }
        let drive = UnsteadyDriveConnector(folders: 8, albums: Set(folders), readTimeouts: .max)
        let fixture = try makeFixture(drive, pauses: [600])
        defer { fixture.tearDown() }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        let listed = await drive.listed
        XCTAssertEqual(listed, ["/Music"] + folders)
        let reads = await drive.reads
        XCTAssertEqual(reads, 4 + 1 + 1, "the first sheet is asked for four times, two more once each, then no more")
        let pending = fixture.scan.checkpoints[fixture.source.id]?.directoryState?.pendingDirectories ?? []
        XCTAssertEqual(Set(pending), Set(folders))
    }

    /// 几个一起列时有一个没等到:等在路上的都回来了再一个个列。几个大文件夹挤在一条慢线路上,哪一个都收不完。
    func testOneTimeoutMakesTheWalkListOneFolderAtATime() async throws {
        let drive = CrowdedDriveConnector(folders: 8)
        let fixture = try makeFixture(drive)
        defer { fixture.tearDown() }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertTrue(fixture.hasFinished)
        let company = await drive.company
        XCTAssertEqual(company["/Music/4"], 1, "the next folder waits until those on their way are back")
        let songs = await fixture.songCount()
        XCTAssertEqual(songs, 8)
    }

    /// 根本没列出来过东西:不说「停在这里、进度已保存」,停着的时候就写明该查什么;从来没扫过的照旧按失败写。
    func testAScanThatNeverReadAnythingDoesNotClaimProgress() async throws {
        for hasScannedBefore in [true, false] {
            let drive = UnsteadyDriveConnector(folders: 1, timeouts: ["/Music": .max])
            let fixture = try makeFixture(drive, pauses: [0.1], hasScannedBefore: hasScannedBefore)
            defer { fixture.tearDown() }
            let nothingRead = PMString("scan.stopped.nothingRead.format", timeoutReason)
            XCTAssertTrue(fixture.start())
            try await waitUntil("the first stop") { fixture.stops == 1 }
            XCTAssertEqual(fixture.state?.pauseMessage, hasScannedBefore ? paused : nil)
            XCTAssertEqual(fixture.state?.pauseAdvice, hasScannedBefore ? timeoutAdvice : nil)
            XCTAssertEqual(fixture.state?.failureMessage?.contains(timeoutAdvice) ?? false, !hasScannedBefore)
            try await waitUntil("it gave up") { fixture.stops == 2 && !fixture.scan.hasActiveScans }
            XCTAssertEqual(fixture.state?.pauseMessage, hasScannedBefore ? nothingRead : nil)
            XCTAssertEqual(fixture.state?.pauseAdvice, hasScannedBefore ? timeoutAdvice : nil)
            XCTAssertEqual(fixture.state?.failureMessage?.contains(timeoutAdvice) ?? false, !hasScannedBefore)
        }
    }

    /// 大文件夹在慢线路上要收好几分钟:扫描途中数据还在陆续到就接着收,只发一次;别的请求照旧到时限就停。
    func testAListingThatKeepsArrivingIsReceivedPastTheUsualLimit() async throws {
        // 一个字节一个字节地给,一共至少 1.6 秒。钟走得快四十倍:平常的一分钟是 1.5 秒,扫描的五分钟是 7.5 秒。
        let body = Data(#"{"result":0,"metadata":{"contents":[]}}"#.utf8) + Data(" ".utf8)
        XCTAssertEqual(body.count, 40)
        let speed = 40.0
        let timing = RequestExecutor.Timing(
            now: { ProcessInfo.processInfo.systemUptime * speed },
            sleep: { try await Task.sleep(for: .seconds($0 / speed)) }
        )
        let server = try LocalCloudServer(response: .init(status: 200, body: body), bodyChunkDelay: 0.04)
        let url = try await server.start()
        defer { server.stop() }
        let helper = CloudDriveHelper(sourceID: UUID().uuidString, requests: CloudRequestScheduler(timing: timing))
        do {
            _ = try await helper.dataRequest(url: url, replay: .idempotent, request: { _ in URLRequest(url: url) })
            XCTFail("outside a scan the usual limit still holds")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        let before = server.requestCount
        let (data, _) = try await CloudDriveHelper.receivingLongAnswers {
            try await helper.dataRequest(url: url, replay: .idempotent, request: { _ in URLRequest(url: url) })
        }
        XCTAssertEqual(data, body)
        XCTAssertEqual(server.requestCount, before + 1)
    }

    // MARK: 百度网盘

    /// 扫完第一遍的百度网盘:之后点刷新走的是从断点接着列、一次有份量的那条路。
    private func makeSnapshotFixture(_ drive: UnsteadySnapshotConnector) async throws -> Fixture {
        let fixture = try makeFixture(drive, type: .baiduPan)
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertTrue(fixture.hasFinished)
        return fixture
    }

    /// 自动续扫一次只走这么多个文件夹。
    private let snapshotSlice = BaiduSnapshotExecutionPolicy.refreshBudget(for: .foregroundResume).maximumDirectories

    /// 用户自己点的刷新停过一次之后,接着扫的那一轮照他点的来:不是走一小段又悄悄停下,流量、低电量下也接着。
    func testABaiduRefreshThePersonStartedGoesOnToTheEnd() async throws {
        let folders = snapshotSlice * 3
        let drive = UnsteadySnapshotConnector(folders: folders, timeouts: [5: 4])
        let fixture = try await makeSnapshotFixture(drive)
        defer { fixture.tearDown() }
        fixture.scan.sceneHistory.snapshotConditions = { SnapshotScanConditions(isExpensive: true, isLowPower: true) }
        XCTAssertTrue(fixture.start())
        try await waitUntil("the first stop") { fixture.stops == 1 }
        XCTAssertEqual(fixture.state?.pauseMessage, paused, "on cellular it says it goes on by itself")
        try await waitUntil("and so it does, to the end") {
            fixture.scan.checkpoints[fixture.source.id] == nil && !fixture.scan.hasActiveScans
        }
        XCTAssertNil(fixture.state?.pauseMessage)
        XCTAssertNil(fixture.state?.failureMessage)
        let walked = await drive.walked
        XCTAssertEqual(walked, Array(0..<folders), "every folder once, none of them again")
        let budgets = await drive.budgets
        XCTAssertTrue(budgets.allSatisfy { $0 == BaiduSnapshotRefreshBudget() }, "\(budgets)")
    }

    /// 自动开始的照旧:流量下先不走,走的时候一次一小段,卡片上什么都不说。
    func testAnAutomaticBaiduRefreshKeepsToSmallSlices() async throws {
        let drive = UnsteadySnapshotConnector(folders: snapshotSlice * 2)
        let fixture = try await makeSnapshotFixture(drive)
        defer { fixture.tearDown() }
        fixture.scan.sceneHistory.snapshotConditions = { SnapshotScanConditions(isExpensive: true) }
        XCTAssertTrue(fixture.start(byPerson: false))
        await fixture.scan.waitForActiveScansToComplete()
        let onCellular = await drive.budgets.count
        XCTAssertEqual(onCellular, 0)
        XCTAssertNil(fixture.state?.pauseMessage)

        fixture.scan.sceneHistory.snapshotConditions = { SnapshotScanConditions() }
        XCTAssertTrue(fixture.start(byPerson: false))
        await fixture.scan.waitForActiveScansToComplete()
        let walked = await drive.walked.count
        XCTAssertEqual(walked, snapshotSlice)
        XCTAssertNil(fixture.state?.pauseMessage)
        XCTAssertEqual(fixture.state?.canResume, true)
    }

    /// 低数据模式、设备过热时百度网盘先不扫:用户自己点的写明在等什么,不去问网盘,条件好了自己接着扫。
    func testABaiduScanThatHasToWaitSaysWhatItWaitsFor() async throws {
        let drive = UnsteadySnapshotConnector(folders: 3)
        let fixture = try await makeSnapshotFixture(drive)
        defer { fixture.tearDown() }
        let lowData = PMString("scan.waiting.lowData")
        fixture.scan.sceneHistory.snapshotConditions = { SnapshotScanConditions(isConstrained: true) }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertEqual(fixture.state?.pauseMessage, lowData)
        XCTAssertNil(fixture.state?.pauseAdvice)
        XCTAssertNil(fixture.state?.failureMessage)
        XCTAssertEqual(fixture.state?.canResume, true)
        XCTAssertNotNil(fixture.scan.deferredForegroundResumeTask, "it keeps an eye on it")

        fixture.scan.sceneHistory.snapshotConditions = { SnapshotScanConditions(isHot: true) }
        fixture.lookAgain()
        XCTAssertEqual(fixture.state?.pauseMessage, PMString("scan.waiting.thermal"))
        XCTAssertFalse(fixture.scan.hasActiveScans)
        let asked = await drive.budgets.count
        XCTAssertEqual(asked, 0)

        fixture.scan.sceneHistory.snapshotConditions = { SnapshotScanConditions() }
        fixture.lookAgain()
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertNil(fixture.scan.checkpoints[fixture.source.id])
        XCTAssertNil(fixture.state?.pauseMessage)
        let walked = await drive.walked
        XCTAssertEqual(walked, [0, 1, 2])
    }

    // MARK: 网络、前后台、扫描前那一步

    func testWithoutANetworkNoTryIsSpent() async throws {
        let drive = UnsteadyDriveConnector(folders: 1, timeouts: ["/Music/0": .max])
        let fixture = try makeFixture(drive)
        defer { fixture.scan.cancelAllActiveScans() }
        fixture.scan.sceneHistory.networkMayWork = { false }
        XCTAssertTrue(fixture.start())
        try await waitUntil("the first stop") { fixture.stops == 1 && !fixture.scan.hasActiveScans }
        let asked = await drive.listed.count
        try await Task.sleep(for: .seconds(2))
        let later = await drive.listed.count
        XCTAssertEqual(later, asked)
        XCTAssertEqual(fixture.stops, 1)
        XCTAssertNotNil(fixture.scan.deferredForegroundResumeTask, "it looks again a little later")
    }

    func testAStopWhileAwayWaitsForTheAppToComeBack() async throws {
        let drive = UnsteadyDriveConnector(folders: 1, timeouts: ["/Music/0": .max])
        let fixture = try makeFixture(drive)
        defer { fixture.scan.cancelAllActiveScans() }
        fixture.scan.sceneHistory.appKeepsRunning = { false }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertEqual(fixture.stops, 0, "a suspended app is not the source's fault")
        XCTAssertNil(fixture.state?.pauseMessage)
        XCTAssertNil(fixture.state?.failureMessage)
        XCTAssertEqual(fixture.state?.canResume, true)
        XCTAssertNil(fixture.scan.deferredForegroundResumeTask)
    }

    /// 扫描前试列一次文件夹,只等二十秒:没等到不算扫描失败,列文件夹交给扫描自己。
    func testATrialListingThatTimesOutIsLeftToTheScan() async throws {
        let check = SourceDiagnosticCheck(
            status: .failed, title: "Folders", message: "No answer", error: URLError(.timedOut), isFolderListing: true
        )
        let fixture = try makeFixture(UnsteadyDriveConnector(folders: 2), checks: [check])
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        await fixture.scan.waitForActiveScansToComplete()
        XCTAssertTrue(fixture.hasFinished)
        for error in [URLError(.notConnectedToInternet) as any Error, SourceError.authenticationFailed] {
            let other = SourceDiagnosticCheck(status: .failed, title: "", message: "", error: error, isFolderListing: true)
            XCTAssertFalse(other.leavesListingToTheScan)
        }
    }

    /// 还没开始扫就连不上:以前连上过的源过一会儿自己再试;从来没连上过的多半是地址填得不对,照旧写明怎么查。
    func testAConnectionThatTimesOutBeforeTheScanIsTriedAgain() async throws {
        let check = SourceDiagnosticCheck(
            status: .failed, title: "Connection", message: "No answer", suggestion: "Check the address", error: URLError(.timedOut)
        )
        for hasScannedBefore in [true, false] {
            let fixture = try makeFixture(
                UnsteadyDriveConnector(folders: 1), pauses: [600], hasScannedBefore: hasScannedBefore, checks: [check]
            )
            defer { fixture.scan.cancelAllActiveScans() }
            XCTAssertTrue(fixture.start())
            await fixture.scan.waitForActiveScansToComplete()
            XCTAssertEqual(fixture.stops, 1)
            XCTAssertEqual(fixture.state?.pauseMessage, hasScannedBefore ? paused : nil)
            XCTAssertEqual(fixture.state?.pauseAdvice, hasScannedBefore ? "Check the address" : nil)
            XCTAssertEqual(fixture.state?.failureMessage, hasScannedBefore ? nil : "Connection: No answer · Check the address")
            XCTAssertNotNil(fixture.scan.deferredForegroundResumeTask, "either way it tries again by itself")
        }
    }

    // MARK: 一页页给目录的服务器

    func testAPageThatTimesOutAFewTimesDoesNotStopTheScan() async throws {
        for timeouts in [1, 3] {
            let server = UnsteadyCatalogConnector(count: 17, timeouts: [10: timeouts])
            let fixture = try makeFixture(server, type: .navidrome)
            defer { fixture.scan.cancelAllActiveScans() }
            XCTAssertTrue(fixture.start())
            await fixture.scan.waitForActiveScansToComplete()
            XCTAssertTrue(fixture.hasFinished, "\(timeouts) timeout(s)")
            let songs = await fixture.songCount()
            XCTAssertEqual(songs, 17)
            let asked = await server.asked.filter { $0 == 10 }.count
            XCTAssertEqual(asked, timeouts + 1)
        }
    }

    /// 一页要得太久时反向代理代答 504,服务器自己一个字没答:隔一会儿再要这一页,不当成失败。
    func testAGatewayAnswerForOnePageDoesNotStopTheScan() async throws {
        let answers: [any Error] = [
            HTTPResponseFailure(statusCode: 504), AudiobookshelfServiceError.badServerResponse(504),
            SongloftServiceError.badServerResponse(502),
        ]
        for answer in answers {
            let server = UnsteadyCatalogConnector(count: 17, timeouts: [10: 1], failure: answer)
            let fixture = try makeFixture(server, type: .navidrome)
            defer { fixture.scan.cancelAllActiveScans() }
            XCTAssertTrue(fixture.start())
            await fixture.scan.waitForActiveScansToComplete()
            XCTAssertTrue(fixture.hasFinished, "\(answer)")
            let songs = await fixture.songCount()
            XCTAssertEqual(songs, 17)
            let asked = await server.asked.filter { $0 == 10 }.count
            XCTAssertEqual(asked, 2)
        }
    }

    func testAutomaticServerFailureHonorsRefreshIntervalEvenAcrossNetworkChange() async throws {
        for (type, interval, delay) in [(MusicSourceType.emby, SourceAutomaticRefreshInterval.onAppOpen, 900.0),
                                        (.audiobookshelf, .sixHours, 21_600.0)] {
            let check = SourceDiagnosticCheck(status: .failed, title: "Connection", message: "No answer",
                                              error: URLError(.timedOut))
            let fixture = try makeFixture(UnsteadyCatalogConnector(count: 17, timeouts: [:]), type: type, checks: [check])
            defer { fixture.tearDown() }
            fixture.scan.automaticRefreshIntervalHandler = { _ in interval }
            let now = Date()
            XCTAssertTrue(fixture.start(byPerson: false))
            await fixture.scan.waitForActiveScansToComplete()
            let id = fixture.source.id
            let retry = try XCTUnwrap(fixture.scan.checkpoints[id]?.automaticResumeAfter)
            XCTAssertGreaterThanOrEqual(retry.timeIntervalSince(now), delay)
            XCTAssertFalse(fixture.scan.bringInterruptedScansForward(
                at: now.addingTimeInterval(120), networkPath: NetworkMonitor.shared.pathGeneration &+ 1
            ))
            XCTAssertFalse(fixture.scan.mayResumeUnattended(id, at: retry.addingTimeInterval(-1)))
            XCTAssertTrue(fixture.scan.mayResumeUnattended(id, at: retry))
            XCTAssertTrue(fixture.start())
            await fixture.scan.waitForActiveScansToComplete()
            XCTAssertLessThan(try XCTUnwrap(fixture.scan.checkpoints[id]?.automaticResumeAfter), retry)
        }
    }

    func testAPagedScanGoesOnFromThePageItStoppedAt() async throws {
        let server = UnsteadyCatalogConnector(count: 17, timeouts: [10: .max])
        let fixture = try makeFixture(server, type: .navidrome)
        defer { fixture.scan.cancelAllActiveScans() }
        XCTAssertTrue(fixture.start())
        try await waitUntil("the first stop") { fixture.stops == 1 }
        XCTAssertEqual(fixture.state?.pauseMessage, paused)
        XCTAssertEqual(fixture.scan.checkpoints[fixture.source.id]?.subsonicCatalogState?.stagedSongCount, 10)
        XCTAssertTrue(fixture.scan.stopDetails(of: fixture.source.id).contains("request=catalogPage"))
        await server.recover()
        try await waitUntil("the scan finished by itself") { fixture.hasFinished }
        let songs = await fixture.songCount()
        XCTAssertEqual(songs, 17)
        let asked = await server.asked
        XCTAssertEqual(asked.filter { $0 == 5 }.count, 1, "the pages already read are not read again")
    }
}

/// 不太稳的网盘:`/Music` 下若干个文件夹,各放一首歌,列目录、读文件照吩咐超时。
private actor UnsteadyDriveConnector: MusicSourceConnector {
    let sourceID = "drive-\(UUID().uuidString)"
    nonisolated let directoryListingConcurrency = 1
    private let folders: Int
    /// 每个文件夹头几次列不出来。
    private var timeouts: [String: Int]
    /// 先答几次、再连着超时几次,反复如此。
    private let rhythm: (answers: Int, timeouts: Int)?
    /// 这些文件夹里多放一张整轨和它的 CUE(两首)。
    private let albums: Set<String>
    /// 读文件内容头几次没读到。
    private var readTimeouts: Int
    private(set) var listed: [String] = []
    private(set) var reads = 0
    /// 列文件夹时一个回答从排队到收完最多多久。
    private(set) var answerLimits: Set<TimeInterval?> = []

    init(
        folders: Int, timeouts: [String: Int] = [:], rhythm: (answers: Int, timeouts: Int)? = nil,
        albums: Set<String> = [], readTimeouts: Int = 0
    ) {
        self.folders = folders
        self.timeouts = timeouts
        self.rhythm = rhythm
        self.albums = albums
        self.readTimeouts = readTimeouts
    }

    func recover() {
        timeouts = [:]
        readTimeouts = 0
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        answerLimits.insert(CloudDriveHelper.answerLimit)
        defer { listed.append(path) }
        if let rhythm, listed.count % (rhythm.answers + rhythm.timeouts) >= rhythm.answers { throw URLError(.timedOut) }
        if let left = timeouts[path], left > 0 {
            timeouts[path] = left - 1
            throw URLError(.timedOut)
        }
        var names = albums.contains(path) ? ["Album.flac", "Album.cue"] : []
        if path != "/Music" { names.append("song.mp3") }
        let files = names.map {
            RemoteFileItem(name: $0, path: "\(path)/\($0)", isDirectory: false, size: 1_000, modifiedDate: nil)
        }
        guard path == "/Music" else { return files }
        return files + (0..<folders).map {
            RemoteFileItem(name: "\($0)", path: "/Music/\($0)", isDirectory: true, size: 0, modifiedDate: nil)
        }
    }
    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        reads += 1
        if readTimeouts > 0 {
            readTimeouts -= 1
            throw URLError(.timedOut)
        }
        return Data("""
        FILE "Album.flac" WAVE
          TRACK 01 AUDIO
            TITLE "One"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "Two"
            INDEX 01 03:00:00
        """.utf8)
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

/// 一次能列四个文件夹的网盘:头一个文件夹第一次马上超时,别的要等一会儿才答。
private actor CrowdedDriveConnector: MusicSourceConnector {
    let sourceID = "crowded-\(UUID().uuidString)"
    nonisolated let directoryListingConcurrency = 4
    private let folders: Int
    private var hasTimedOut = false
    private var active = 0
    /// 开始列这个文件夹时,连它一共有几个在列。
    private(set) var company: [String: Int] = [:]

    init(folders: Int) { self.folders = folders }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        guard path != "/Music" else {
            return (0..<folders).map {
                RemoteFileItem(name: "\($0)", path: "/Music/\($0)", isDirectory: true, size: 0, modifiedDate: nil)
            }
        }
        active += 1
        defer { active -= 1 }
        company[path] = active
        if path == "/Music/0", !hasTimedOut {
            hasTimedOut = true
            throw URLError(.timedOut)
        }
        try await Task.sleep(for: .milliseconds(100))
        return [RemoteFileItem(name: "song.mp3", path: "\(path)/song.mp3", isDirectory: false, size: 1_000, modifiedDate: nil)]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}

/// 像百度网盘那样没有改动清单的网盘:刷新要把文件夹走一遍,一次最多走给的份量,停在哪儿从哪儿接着,照吩咐超时。
private actor UnsteadySnapshotConnector: ResumableSnapshotMusicSourceConnector {
    let sourceID = "snapshot-\(UUID().uuidString)"
    private let folders: Int
    /// 走到第几个文件夹时,头几次没等到。
    private var timeouts: [Int: Int]
    private(set) var walked: [Int] = []
    private(set) var budgets: [BaiduSnapshotRefreshBudget] = []

    init(folders: Int, timeouts: [Int: Int] = [:]) {
        self.folders = folders
        self.timeouts = timeouts
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] {
        guard path == "/Music" else { return [] }
        return [RemoteFileItem(name: "song.flac", path: "/Music/song.flac", isDirectory: false, size: 1_000,
                               modifiedDate: nil, revision: "r1", providerID: "baidu:1", parentPath: "/Music")]
    }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func initialSnapshotMarker(for roots: [String]) async throws -> [String: String] {
        [BaiduSnapshotIdentity.cursorKey: BaiduSnapshotIdentity.cursorVersion]
    }
    func snapshotChanges(
        from state: SourceSyncState, roots: [String], rootIdentities: [SourceSyncRootIdentity],
        resumeState: BaiduSnapshotResumeState?, budget: BaiduSnapshotRefreshBudget,
        progress: @escaping @Sendable (BaiduSnapshotResumeState, SourceSyncTelemetry) async -> Void
    ) async throws -> IncrementalSourceChanges {
        budgets.append(budget)
        var resume = resumeState ?? BaiduSnapshotResumeState(
            baselineScanEpoch: state.scanEpoch, roots: roots,
            pendingDirectories: (0..<folders).reversed().map { "/Music/\($0)" }
        )
        var count = 0
        while let folder = resume.pendingDirectories.last {
            let telemetry = SourceSyncTelemetry(requestCount: count, directoryCount: count, resumed: resumeState != nil)
            guard count < budget.maximumDirectories else {
                throw BaiduSnapshotExecutionError.budgetExhausted(.directories, telemetry)
            }
            let number = Int(folder.dropFirst("/Music/".count)) ?? -1
            if let left = timeouts[number], left > 0 {
                timeouts[number] = left - 1
                throw URLError(.timedOut)
            }
            walked.append(number)
            resume.pendingDirectories.removeLast()
            resume.visitedDirectories.insert(folder)
            count += 1
            await progress(resume, telemetry)
        }
        return IncrementalSourceChanges(cursors: [BaiduSnapshotIdentity.cursorKey: BaiduSnapshotIdentity.cursorVersion])
    }
}

/// 一页五首给目录的服务器,照吩咐在某个偏移上没要到(超时,或者别的错误)。
private actor UnsteadyCatalogConnector: ResumablePagedSongCatalogConnector {
    let sourceID = "server-\(UUID().uuidString)"
    private static let pageWidth = 5
    private let count: Int
    private var timeouts: [Int: Int]
    private let failure: any Error
    private(set) var asked: [Int] = []

    init(count: Int, timeouts: [Int: Int], failure: any Error = URLError(.timedOut)) {
        self.count = count
        self.timeouts = timeouts
        self.failure = failure
    }

    func recover() { timeouts = [:] }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }

    func stableSongCatalogRevision() async throws -> String? { "rev-1" }
    func preferredSongCatalogPageSize() async throws -> Int { Self.pageWidth }
    func expectedSongCatalogCount() async throws -> Int? { count }
    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset, pageSize: Self.pageWidth)
    }
    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        asked.append(offset)
        if let left = timeouts[offset], left > 0 {
            timeouts[offset] = left - 1
            throw failure
        }
        guard offset < count else { return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil) }
        let rows = Array(offset..<min(offset + Self.pageWidth, count))
        return PagedSongCatalogPage(
            songs: rows.map { row in
                let song = Song(id: "\(sourceID)-\(row)", title: "Track \(row)", fileFormat: .flac,
                                filePath: "/songs/\(row).flac", sourceID: sourceID)
                return ConnectorScannedSong(song: song, displayName: song.title, titleMetadataInspected: true)
            },
            itemIDs: rows.map(String.init),
            nextOffset: offset + rows.count < count ? offset + rows.count : nil
        )
    }
}

/// 一页页往外交、停下就得从头来的服务器:走到一半网络断一下,隔一会儿再要那一页。
final class StreamedCatalogRetryTests: XCTestCase {
    private actor PageLog {
        private(set) var skips: [Int] = []
        /// 记下这一次,答这一页第几次被要。
        func ask(_ skip: Int) -> Int {
            skips.append(skip)
            return skips.filter { $0 == skip }.count
        }
    }

    func testDaoLiYuPageLostToATimeoutIsAskedForAgain() async throws {
        let log = PageLog()
        let transport = DaoLiYuRequestTransport(
            data: { request in
                let url = try XCTUnwrap(request.url)
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                var body: [String: Any] = ["token": "TOKEN"]
                if url.path != "/api/auth/login" {
                    let skip = Int(query.first { $0.name == "skip" }?.value ?? "") ?? 0
                    let take = Int(query.first { $0.name == "take" }?.value ?? "") ?? 0
                    // 只要一首的是连接时那次试探。
                    if take > 1 {
                        let times = await log.ask(skip)
                        if skip > 0, times == 1 { throw URLError(.timedOut) }
                    }
                    let rows: [[String: Any]] = (skip..<min(skip + take, 150)).map {
                        ["id": "trk_\($0)", "title": "Track \($0)", "fileFormat": "flac", "filePath": "/music/\($0).flac"]
                    }
                    body = ["total": 150, "skip": skip, "take": take, "items": rows]
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])
                return (try JSONSerialization.data(withJSONObject: body), try XCTUnwrap(response))
            },
            download: { _ in throw URLError(.unsupportedURL) }
        )
        let source = DaoLiYuSource(
            sourceID: "dly-\(UUID().uuidString)", host: "dly.invalid", port: 443, useSSL: true, basePath: nil,
            username: "reader", password: "secret", transport: transport
        )
        var titles: Set<String> = []
        for try await scanned in try await source.scanSongs(from: "/") { titles.insert(scanned.song.title) }
        XCTAssertEqual(titles.count, 150)
        let skips = await log.skips
        XCTAssertEqual(skips, [0, 100, 100])
        await source.disconnect()
    }
}
