import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse
#if os(iOS)
import UIKit
#endif

/// 系统把 App 直接在后台启动时不会来「进了后台」的通知。整库任务的门、停在半路的遍历、镜像刷新都只认
/// `AppBackgroundState` 这一份,它知道了大家就都知道;在那之后才建出来的也一样。
@MainActor
final class AppBackgroundStateTests: XCTestCase {
    private func eventually(_ condition: () async -> Bool, _ message: String, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    /// 12-23 被系统结束的那一次:遍历在启动第一秒就开始了,App 是直接在后台启动的。
    func testAWalkStartedBeforeTheLaunchCheckStopsAndNewOnesWait() async throws {
        let background = AppBackgroundState()
        let gate = LibraryPassGate()
        LibraryPasses.follow(background, with: gate)
        let running = try XCTUnwrap(gate.beginIfFree(as: "walk"))
        XCTAssertTrue(running.mayContinue)

        background.set(true) // 启动后主线程第一轮查到的,没有任何通知
        XCTAssertFalse(running.mayContinue, "stops at its next batch")
        running.finish()
        XCTAssertNil(gate.beginIfFree(as: "walk"))

        let admissions = OSAllocatedUnfairLock(initialState: 0)
        let waiting = Task {
            guard let ticket = await gate.admit(.passive, as: "walk") else { return }
            admissions.withLock { $0 += 1 }
            XCTAssertTrue(ticket.mayContinue)
            ticket.finish()
        }
        try await eventually({ gate.load.waiting == 1 }, "the walk queues instead of running")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(admissions.withLock { $0 }, 0)

        background.set(false)
        await waiting.value
        background.set(false) // `willEnterForeground` 之后还有 `didBecomeActive`
        XCTAssertEqual(admissions.withLock { $0 }, 1, "admitted once")
        XCTAssertEqual(gate.load.running, 0)
        XCTAssertEqual(gate.load.waiting, 0)
    }

    /// 首页各块等「第一次打开」时换了一份曲库:旧的那次等待作废,不替它算。
    func testAWaitThatWasCancelledDoesNotCount() async {
        let launch = AppBackgroundState(isSet: true)
        let waiting = Task { await launch.waitUntilCleared() }
        waiting.cancel()
        let cancelled = await waiting.value
        XCTAssertFalse(cancelled)
        let opened = Task { await launch.waitUntilCleared() }
        launch.set(false)
        let cleared = await opened.value
        XCTAssertTrue(cleared)
    }

    /// 「隔一会儿再看」的那种等待在后台不再一遍遍醒:等到回前台那一下才算数,途中被取消的不算。
    func testWaitingAfterADelayHoldsUntilTheReturnAndEndsWhenCancelled() async throws {
        let background = AppBackgroundState(isSet: true)
        let dropped = Task { await background.waitUntilCleared(after: .milliseconds(10)) }
        let returned = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task {
            let cleared = await background.waitUntilCleared(after: .milliseconds(10))
            returned.withLock { $0 = true }
            return cleared
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned.withLock { $0 })
        dropped.cancel()
        let wasDropped = await dropped.value
        XCTAssertFalse(wasDropped)
        background.set(false)
        let cleared = await waiting.value
        XCTAssertTrue(cleared)
        let inFront = await background.waitUntilCleared(after: .zero)
        XCTAssertTrue(inFront)
    }

    /// 「至多再等这么久」:在前台不等;在后台等到回来、到点,或者自己被取消。
    func testABoundedWaitEndsAtTheReturnOrAtItsLimit() async throws {
        let background = AppBackgroundState(), startedAt = ContinuousClock.now
        await background.waitWhileSet(atMost: .seconds(60))
        background.set(true)
        await background.waitWhileSet(atMost: .milliseconds(20))
        XCTAssertTrue(background.isSet, "the limit ended it")
        let dropped = Task { await background.waitWhileSet(atMost: .seconds(60)) }
        dropped.cancel()
        await dropped.value

        let returned = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task {
            await background.waitWhileSet(atMost: .seconds(60))
            returned.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(returned.withLock { $0 })
        background.set(false)
        await waiting.value
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(30))
    }

    /// 页面里隔一会儿看一眼的重复:锁了屏就停着,回来接着;说不用再看了、被取消了就结束。
    func testARepeatedLookRestsBehindALockedScreen() async throws {
        let background = AppBackgroundState()
        var looks = 0
        let repeating = background.repeatInFront(every: .milliseconds(10)) {
            looks += 1
            return true
        }
        try await eventually({ looks >= 3 }, "it keeps looking in front")
        background.set(true)
        let before = looks
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(looks, before)
        background.set(false)
        try await eventually({ looks > before }, "it goes on after the return")
        repeating.cancel()
        await repeating.value
        let ended = looks
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(looks, ended)

        var left = 3
        await background.repeatInFront(every: .milliseconds(1)) {
            left -= 1
            return left > 0
        }.value
        XCTAssertEqual(left, 0)
    }

    func testAGateBuiltAfterTheLaunchCheckStartsInTheBackground() {
        let background = AppBackgroundState(isSet: true)
        let gate = LibraryPassGate()
        LibraryPasses.follow(background, with: gate)
        let early = gate.beginIfFree()
        XCTAssertNil(early)
        early?.finish()
        background.set(false)
        let later = gate.beginIfFree()
        XCTAssertNotNil(later)
        later?.finish()
    }

    /// 真正用着的那道门接的就是 `AppBackgroundFlag.state`。
    func testTheSharedGateFollowsTheSharedState() {
        let ticket = LibraryPasses.gate.begin(as: "background-state-test")
        defer { ticket.finish() }
        let before = AppBackgroundFlag.state.isSet
        defer { AppBackgroundFlag.state.set(before) }
        AppBackgroundFlag.state.set(true)
        XCTAssertFalse(ticket.mayContinue)
        #if os(iOS)
        XCTAssertTrue(AppBackgroundFlag.flag.isSet)
        #endif
        AppBackgroundFlag.state.set(false)
        XCTAssertTrue(ticket.mayContinue)
    }

    #if os(iOS)
    /// 前台启动途中是 `.inactive`:不能当成后台,否则首页、歌单要多等。
    func testOnlyARealBackgroundLaunchCounts() {
        XCTAssertTrue(AppBackgroundFlag.isBackgroundLaunch(.background))
        XCTAssertFalse(AppBackgroundFlag.isBackgroundLaunch(.inactive))
        XCTAssertFalse(AppBackgroundFlag.isBackgroundLaunch(.active))
    }

    func testTheSystemNotificationsReachTheSharedState() {
        AppBackgroundFlag.startObserving()
        let before = AppBackgroundFlag.state.isSet
        defer { AppBackgroundFlag.state.set(before) }
        AppBackgroundFlag.state.set(true)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(AppBackgroundFlag.state.isSet)
    }
    #endif

    func testObserversHearEveryChangeInOrderAndOnlyChanges() {
        let background = AppBackgroundState()
        let heard = OSAllocatedUnfairLock(initialState: [Bool]())
        background.observe { value in heard.withLock { $0.append(value) } }
        XCTAssertEqual(heard.withLock { $0 }, [])
        for value in [false, true, true, false, false, true] { background.set(value) }
        XCTAssertEqual(heard.withLock { $0 }, [true, false, true])
        background.observe { value in heard.withLock { $0.append(value) } }
        XCTAssertEqual(heard.withLock { $0 }, [true, false, true, true], "a late one hears that the app is in the background")
    }

    func testWaitingForTheForegroundReturnsAtOnceWhenAlreadyThereAndWakesEveryWaiter() async throws {
        let background = AppBackgroundState()
        await background.waitWhileSet()
        background.set(true)
        let back = OSAllocatedUnfairLock(initialState: 0)
        let waiters = (0..<4).map { _ in
            Task {
                await background.waitWhileSet()
                back.withLock { $0 += 1 }
            }
        }
        let cancelled = Task { await background.waitWhileSet() }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(back.withLock { $0 }, 0)
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(back.withLock { $0 }, 0)
        background.set(false)
        for waiter in waiters { await waiter.value }
        XCTAssertEqual(back.withLock { $0 }, 4)
    }

    // MARK: 两页之间歇着

    private final class PageProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func pageSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PageProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// 哪一种服务器的连接器都从同一个入口发请求:整份读取时每一页之前问一次要不要歇,其余请求不问。
    func testEveryPageOfAWholeReadAsksForARestAndOtherRequestsDoNot() async throws {
        let session = pageSession()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://fixture.invalid/page")))
        _ = try await TrustedHTTPTransport.data(for: request, session: session)
        XCTAssertEqual(asked.withLock { $0 }, 0)
        try await LibraryPasses.readingServerPages(rest: { asked.withLock { $0 += 1 } }) {
            for _ in 0..<3 { _ = try await TrustedHTTPTransport.data(for: request, session: session) }
            // 连接器里拆出去并行读的也算。
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<2 { group.addTask { _ = try await TrustedHTTPTransport.data(for: request, session: session) } }
                try await group.waitForAll()
            }
        }
        XCTAssertEqual(asked.withLock { $0 }, 5)
        _ = try await TrustedHTTPTransport.data(for: request, session: session)
        XCTAssertEqual(asked.withLock { $0 }, 5)
    }

    /// 用户在前台点的刷新和扫描不会变慢:歇不歇只看在不在后台。
    func testNothingRestsInTheForeground() async throws {
        let before = AppBackgroundFlag.state.isSet
        AppBackgroundFlag.state.set(false)
        defer { AppBackgroundFlag.state.set(before) }
        let startedAt = ContinuousClock.now
        await LibraryPasses.readingServerPages {
            for _ in 0..<200 { await LibraryPasses.pageRest?() }
        }
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
    }
}
