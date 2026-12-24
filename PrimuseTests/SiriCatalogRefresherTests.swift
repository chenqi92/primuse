import XCTest
@testable import Primuse

/// 交给 Siri 的名单什么时候重挑(`SiriCatalogRefresher`)。
@MainActor
final class SiriCatalogRefresherTests: XCTestCase {
    private func eventually(_ message: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(message, line: line)
    }

    /// 锁着屏每换一首都要求重挑:一遍也不挑,回到前台挑一次。
    func testSongChangesBehindALockedScreenSelectOnceAfterTheReturn() async throws {
        let background = AppBackgroundState(isSet: true)
        var runs: [Bool] = []
        let refresher = SiriCatalogRefresher(background: background) { force in
            runs.append(force)
            return true
        }
        for _ in 0..<18 {
            refresher.request()
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(runs, [])

        background.set(false)
        try await eventually("selected after the return") { !runs.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(runs, [false])
    }

    /// 有人正等着的(刚授权 Siri)当场登记,不等回到前台。
    func testARefreshSomebodyJustAskedForRunsAtOnce() async throws {
        let background = AppBackgroundState(isSet: true)
        var runs: [Bool] = []
        let refresher = SiriCatalogRefresher(background: background) { force in
            runs.append(force)
            return true
        }
        refresher.request(force: true)
        try await eventually("registered") { runs == [true] }
        XCTAssertTrue(background.isSet)
    }

    /// 在前台照旧;内存不够时停下的,下一次要求再挑。
    func testInFrontItRunsAndAStoppedOneRunsAtTheNextRequest() async throws {
        var runs: [Bool] = []
        let refresher = SiriCatalogRefresher(background: AppBackgroundState()) { force in
            runs.append(force)
            return true
        }
        refresher.request()
        refresher.cancel()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(runs, [])
        refresher.request()
        try await eventually("selected") { runs == [false] }
    }
}
