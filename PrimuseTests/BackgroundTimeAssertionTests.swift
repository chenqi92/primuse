import XCTest
@testable import Primuse

/// 到期回调返回之前就得交还,不然系统直接结束进程。
@MainActor
final class BackgroundTimeAssertionTests: XCTestCase {
    /// 替系统记账:要过几段、交还了哪几段、到期回调留着由用例来叫。
    @MainActor
    private final class Ledger {
        var ended: [Int] = []
        var expire: [@MainActor @Sendable () -> Void] = []
        var expiresAtOnce = false
        var refuses = false

        var system: BackgroundTimeAssertion.System {
            BackgroundTimeAssertion.System { [self] _, expired in
                expire.append(expired)
                if expiresAtOnce { expired() }
                return refuses ? nil : expire.count
            } end: { [self] in
                ended.append($0)
            }
        }
    }

    func testExpirationEndsTheAssertionBeforeItReturns() {
        let ledger = Ledger()
        var stopped = 0
        let assertion = BackgroundTimeAssertion("sample", system: ledger.system) { stopped += 1 }
        XCTAssertEqual(ledger.ended, [])
        ledger.expire[0]()
        XCTAssertEqual(ledger.ended, [1], "no later turn of the main actor is needed")
        XCTAssertEqual(stopped, 1)
        XCTAssertTrue(assertion.isExpired)
        assertion.end()
        ledger.expire[0]()
        XCTAssertEqual(ledger.ended, [1], "handed back once")
        XCTAssertEqual(stopped, 1)
    }

    func testExpirationThatComesBeforeTheIdentifierStillEndsIt() {
        let ledger = Ledger()
        ledger.expiresAtOnce = true
        let assertion = BackgroundTimeAssertion("sample", system: ledger.system)
        XCTAssertTrue(assertion.isExpired)
        XCTAssertEqual(ledger.ended, [1])
    }

    func testAnAssertionNobodyKeepsIsStillEndedWhenItExpires() {
        let ledger = Ledger()
        _ = BackgroundTimeAssertion("sample", system: ledger.system)
        ledger.expire[0]()
        XCTAssertEqual(ledger.ended, [1])
    }

    /// 到期时要做的收尾自己就会交还(停下手上的活时顺手放掉),不重复交。
    func testWorkThatEndsTheAssertionItselfDoesNotEndItTwice() {
        let ledger = Ledger()
        var assertion: BackgroundTimeAssertion?
        assertion = BackgroundTimeAssertion("sample", system: ledger.system) { assertion?.end() }
        ledger.expire[0]()
        XCTAssertEqual(ledger.ended, [1])
        XCTAssertEqual(assertion?.isExpired, true)
    }

    func testFinishedOrRefusedAssertionsDoNothingWhenTheyExpire() {
        let ledger = Ledger()
        var stopped = 0
        let finished = BackgroundTimeAssertion("sample", system: ledger.system) { stopped += 1 }
        finished.end()
        ledger.expire[0]()
        XCTAssertEqual(ledger.ended, [1])
        XCTAssertFalse(finished.isExpired)
        ledger.refuses = true
        let refused = BackgroundTimeAssertion("sample", system: ledger.system) { stopped += 1 }
        refused.end()
        XCTAssertEqual(ledger.ended, [1], "nothing was granted, nothing to hand back")
        XCTAssertEqual(stopped, 0)
    }
}
