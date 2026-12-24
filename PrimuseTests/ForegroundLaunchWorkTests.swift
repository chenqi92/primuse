import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 打开 App 时顺手做的事,在系统把 App 直接在后台启动时留到第一次打开,各做一次;平常的启动当场就做。
@MainActor
final class ForegroundLaunchWorkTests: XCTestCase {
    @MainActor private struct Launch {
        let recorder = BackgroundDrainRecorder()
        let unopened: AppBackgroundState
        let work: ForegroundLaunchWork

        init(inBackground: Bool = true) {
            unopened = AppBackgroundState(isSet: inBackground)
            work = ForegroundLaunchWork(unopenedLaunch: unopened)
        }
    }

    private static let launchJobs = ["server refreshes", "playlist links", "cloud account migration"]

    private func eventually(_ condition: () -> Bool, _ message: String, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    func testALaunchInTheBackgroundKeepsEveryJobForTheFirstOpening() async throws {
        let launch = Launch()
        let recorder = launch.recorder
        for name in Self.launchJobs { await launch.work.run(name) { recorder.record(name) } }
        launch.unopened.set(true) // 又被唤醒一次,还是没有人打开过
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.events, [])

        launch.unopened.set(false) // `willEnterForeground`
        launch.unopened.set(false) // `didBecomeActive`
        try await eventually({ recorder.events.count == 3 }, "opening the app starts them")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.events, Self.launchJobs, "in the order they came, once each")
    }

    func testAnOrdinaryLaunchDoesEachJobOnTheSpot() async {
        let launch = Launch(inBackground: false)
        for name in Self.launchJobs {
            await launch.work.run(name) { launch.recorder.record(name) }
            XCTAssertEqual(launch.recorder.events.last, name)
        }
        XCTAssertEqual(launch.recorder.events, Self.launchJobs)
    }

    /// 打开之后前一件还没做完时又来一件:排在后面,不插队也不丢。
    func testAJobThatArrivesWhileTheWaitingOnesRunKeepsItsPlace() async throws {
        let launch = Launch()
        let recorder = launch.recorder
        let work = launch.work
        await work.run("first") {
            recorder.record("first")
            await work.run("late") { recorder.record("late") }
        }
        await work.run("second") { recorder.record("second") }
        launch.unopened.set(false)
        try await eventually({ recorder.events.count == 3 }, "all three run")
        XCTAssertEqual(recorder.events, ["first", "second", "late"])
        await work.run("after") { recorder.record("after") }
        try await eventually({ recorder.events.last == "after" }, "nothing is left waiting")
    }

    /// 没有人在用的时候不去探 19 个音乐源连不连得上,更不每隔一阵再探一次;有人用了才探。
    func testSourcesAreNotProbedUntilSomebodyUsesTheApp() async throws {
        try await eventually({ NetworkMonitor.shared.hasDeterminedPath }, "the network path is known")
        try XCTSkipUnless(NetworkMonitor.shared.isReachable, "needs a network path; the address is this device itself")
        AppBackgroundFlag.unattendedLaunch.set(true)
        addTeardownBlock { AppBackgroundFlag.unattendedLaunch.set(false) }
        let source = MusicSource(id: UUID().uuidString, name: "纸鸢电台", type: .navidrome, host: "127.0.0.1", port: 9, useSsl: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Probing-\(UUID())")
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in LocalFileSource(sourceID: source.id, basePath: root) })
        manager.startMonitoringPlaybackSourceAvailability()
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(manager.playbackSourceStanding(source.id), .unknown, "平常一秒后就问过了")

        AppBackgroundFlag.unattendedLaunch.set(false)
        // 通不通由这台机器说了算,问过之后都会留下结论。
        for _ in 0..<600 where manager.playbackSourceStanding(source.id) == .unknown { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotEqual(manager.playbackSourceStanding(source.id), .unknown)
    }
}
