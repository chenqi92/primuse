import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 一次后台启动从头到尾:只做唤醒它的那件事,做完就结束;没有活儿就撤掉下一次请求,白醒过的越排越远。
@MainActor
final class BackgroundWakeLedgerTests: XCTestCase {
    private static let launchJobs = ["server refreshes", "playlist links", "cloud account migration"]
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// 一次假的后台启动:冷启动时的那几件事、后台处理任务的一整轮,和下一次请求排在什么时候。
    @MainActor private final class Launch {
        let recorder = BackgroundDrainRecorder()
        let completion = TestBackgroundTaskCompletion()
        let unopened: AppBackgroundState
        let work: ForegroundLaunchWork
        var nextRequest: Date?

        init() {
            unopened = AppBackgroundState(isSet: true)
            work = ForegroundLaunchWork(unopenedLaunch: unopened)
        }
    }

    private func makeLedger(_ defaults: UserDefaults? = nil, inBackground: Bool = true,
                            remaining: @escaping BackgroundWakeLedger.Remaining = { _ in nil }) throws -> BackgroundWakeLedger {
        BackgroundWakeLedger(defaults: try defaults ?? makeDefaults(), background: AppBackgroundState(isSet: inBackground), remaining: remaining)
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "BackgroundWakeLedgerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return defaults
    }

    private func eventually(_ condition: () -> Bool, _ message: String, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    /// 冷启动的那几件事,加上后台处理任务:欠着扫描时 `scannedRows` 是续到第几首了。返回下一次请求的时刻(nil:撤掉请求)。
    private func run(_ launch: Launch, ledger: BackgroundWakeLedger, owedScanEndsAt scannedRows: Int?, now: Date) async -> Date? {
        let recorder = launch.recorder
        for name in Self.launchJobs { await launch.work.run(name) { recorder.record(name) } }
        ledger.wakeBegan(now: now)
        recorder.hasScanWork = scannedRows != nil
        var dependencies = BackgroundProcessingDrain.Dependencies()
        dependencies.holdLibraryIfThereIsWork = {
            guard recorder.hasScanWork else { return nil }
            return {}
        }
        dependencies.hasResumableScanWork = { recorder.hasScanWork }
        dependencies.resumeScans = { recorder.record("scan") }
        dependencies.resumeScrape = { recorder.record("scrape") }
        dependencies.startBackfill = { recorder.record("tags") }
        dependencies.scheduleNextRequest = {
            recorder.record("next request")
            launch.nextRequest = ledger.earliestResume(
                scannedRows: scannedRows, tagReading: false, scraping: false, localImport: false, dates: [], now: now
            )
        }
        await BackgroundProcessingDrain(completion: launch.completion, dependencies: dependencies).run()
        return launch.nextRequest
    }

    // MARK: 后台启动只做该做的

    func testABackgroundLaunchWithNothingOwedDoesNothingAndAsksForNoWake() async throws {
        let launch = Launch()
        let next = await run(launch, ledger: try makeLedger(), owedScanEndsAt: nil, now: start)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(launch.recorder.events, ["next request"], "none of the launch jobs ran")
        XCTAssertNil(next, "the request is withdrawn")
        XCTAssertEqual(launch.completion.completionResults, [true])
    }

    func testABackgroundLaunchWithAnOwedScanOnlyScansThenOpeningTheAppDoesEachJobOnce() async throws {
        let launch = Launch()
        let next = await run(launch, ledger: try makeLedger(), owedScanEndsAt: 300, now: start)
        XCTAssertEqual(launch.recorder.events, ["scan", "next request"])
        XCTAssertEqual(next, start.addingTimeInterval(60))
        XCTAssertEqual(launch.completion.completionResults, [true])

        launch.unopened.set(false)
        try await eventually({ launch.recorder.events.count == 5 }, "opening the app starts them")
        for inBackground in [true, false, false] {
            launch.unopened.set(inBackground)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(Array(launch.recorder.events.dropFirst(2)), Self.launchJobs, "in the order they came, once each")
    }

    // MARK: 下一次什么时候再来

    /// 12-23 那台手机:每次都是读到一半被系统结束,连「排下一次」都轮不到,由下一次启动去排。
    func testAWakeKilledHalfwayEveryTimeIsAskedForLessAndLessOften() throws {
        let defaults = try makeDefaults()
        var now = start
        var pauses: [TimeInterval] = []
        for _ in 0..<5 {
            let process = try makeLedger(defaults, remaining: { _ in 2_048 }) // 新的进程,从盘上读回来
            let next = try XCTUnwrap(process.earliestResume(
                scannedRows: nil, tagReading: true, scraping: false, localImport: false, dates: [], now: now
            ))
            pauses.append(next.timeIntervalSince(now))
            now = next
            try makeLedger(defaults).wakeBegan(now: now) // 醒来就记上,之后被系统结束
        }
        XCTAssertEqual(pauses, [60, 3_600, 10_800, 43_200, 43_200])
    }

    func testOpeningTheAppBringsTheNextWakeBackToAMinute() throws {
        let defaults = try makeDefaults()
        for _ in 0..<4 {
            let process = try makeLedger(defaults)
            _ = process.earliestResume(scannedRows: nil, tagReading: false, scraping: true, localImport: false, dates: [], now: start)
            process.wakeBegan(now: start)
        }
        let later = start.addingTimeInterval(100)
        let next = try makeLedger(defaults, inBackground: false)
            .earliestResume(scannedRows: nil, tagReading: false, scraping: true, localImport: false, dates: [], now: later)
        XCTAssertEqual(next, later.addingTimeInterval(60))
    }

    func testAScanThatMovesOnIsResumedAfterAMinuteEachTime() async throws {
        let ledger = try makeLedger()
        for (wake, rows) in [500, 1_100, 1_900].enumerated() {
            let now = start.addingTimeInterval(Double(wake) * 1_800)
            let next = await run(Launch(), ledger: ledger, owedScanEndsAt: rows, now: now)
            XCTAssertEqual(next, now.addingTimeInterval(60))
        }
    }

    func testARefreshThatIsNotDueYetIsAskedForAtItsTime() throws {
        let ledger = try makeLedger()
        let due = start.addingTimeInterval(5 * 3_600)
        XCTAssertEqual(ledger.earliestResume(scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [due], now: start), due)
        let soon = start.addingTimeInterval(5)
        XCTAssertEqual(ledger.earliestResume(scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [due, soon], now: start),
                       start.addingTimeInterval(60))
    }

    /// 到期的定时刷新每次都连不上服务器:到期的时刻一直停在原处。成功一次之后它往后走,就按新的时刻排。
    func testARefreshThatFailsEveryTimeBacksOffAndSuccessStartsOver() throws {
        let ledger = try makeLedger()
        let due = start.addingTimeInterval(-10)
        var now = start
        var pauses: [TimeInterval] = []
        for _ in 0..<4 {
            let next = try XCTUnwrap(ledger.earliestResume(
                scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [due], now: now
            ))
            pauses.append(next.timeIntervalSince(now))
            now = next
            ledger.wakeBegan(now: now)
        }
        XCTAssertEqual(pauses, [60, 3_600, 10_800, 43_200])
        let nextDue = now.addingTimeInterval(6 * 3_600)
        XCTAssertEqual(ledger.earliestResume(scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [nextDue], now: now), nextDue)
        let overdue = nextDue.addingTimeInterval(1)
        XCTAssertEqual(ledger.earliestResume(scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [nextDue], now: overdue),
                       overdue.addingTimeInterval(60))
    }

    func testAnUploadKeepsItsOwnAccount() throws {
        let ledger = try makeLedger()
        XCTAssertEqual(ledger.earliestUpload(isOwed: true, now: start), start.addingTimeInterval(60))
        ledger.wakeBegan(now: start)
        XCTAssertNil(ledger.earliestResume(scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [], now: start))
        XCTAssertEqual(ledger.earliestUpload(isOwed: true, now: start), start.addingTimeInterval(3_600))
        XCTAssertNil(ledger.earliestUpload(isOwed: false, now: start))
        XCTAssertEqual(ledger.earliestUpload(isOwed: true, now: start), start.addingTimeInterval(60))
    }

    func testTheAccountIsWrittenOnlyWhenItChanged() throws {
        let defaults = try makeDefaults()
        let ledger = try makeLedger(defaults, remaining: { _ in 12 })
        let key = "primuse.backgroundWakes.v1"
        XCTAssertNil(ledger.earliestResume(scannedRows: nil, tagReading: false, scraping: false, localImport: false, dates: [], now: start))
        XCTAssertNil(defaults.data(forKey: key))
        _ = ledger.earliestResume(scannedRows: nil, tagReading: true, scraping: false, localImport: false, dates: [], now: start)
        XCTAssertNotNil(defaults.data(forKey: key))
        defaults.removeObject(forKey: key)
        _ = ledger.earliestResume(scannedRows: nil, tagReading: true, scraping: false, localImport: false, dates: [], now: start)
        XCTAssertNil(defaults.data(forKey: key))
    }
}
