import XCTest
@testable import Primuse

/// Mac 上连击的第一下就换了页时,后面几下不交给新的那一页(`MultiClickPageGuard`)。
final class MultiClickPageGuardTests: XCTestCase {
    private let window = 7

    func testDoubleClickThatOpensAPageDropsTheRestOfTheSequence() {
        var guardState = MultiClickPageGuard()
        // 第一下点在歌单卡片上,松开时进了歌单页。
        XCTAssertTrue(guardState.admits(.down, clickCount: 1, window: window, page: 0))
        XCTAssertTrue(guardState.admits(.up, clickCount: 1, window: window, page: 0))
        // 第二下落在新页的歌曲行上:按下、拖动、松开都不交出去,第三下也一样。
        XCTAssertFalse(guardState.admits(.down, clickCount: 2, window: window, page: 1))
        XCTAssertFalse(guardState.admits(.dragged, clickCount: 0, window: window, page: 1))
        XCTAssertFalse(guardState.admits(.up, clickCount: 2, window: window, page: 1))
        XCTAssertFalse(guardState.admits(.down, clickCount: 3, window: window, page: 1))
        XCTAssertFalse(guardState.admits(.up, clickCount: 3, window: window, page: 1))
        // 新的一下照常。
        XCTAssertTrue(guardState.admits(.down, clickCount: 1, window: window, page: 1))
        XCTAssertFalse(guardState.isSwallowing)
        XCTAssertTrue(guardState.admits(.up, clickCount: 1, window: window, page: 1))
    }

    func testDoubleClickOnTheSamePageStillPlays() {
        var guardState = MultiClickPageGuard()
        XCTAssertTrue(guardState.admits(.down, clickCount: 1, window: window, page: 4))
        XCTAssertTrue(guardState.admits(.up, clickCount: 1, window: window, page: 4))
        XCTAssertTrue(guardState.admits(.down, clickCount: 2, window: window, page: 4))
        XCTAssertTrue(guardState.admits(.dragged, clickCount: 0, window: window, page: 4))
        XCTAssertTrue(guardState.admits(.up, clickCount: 2, window: window, page: 4))
    }

    func testPageChangedBySecondClickKeepsThatClickWhole() {
        var guardState = MultiClickPageGuard()
        // 双击第二下按下时还在原页(比如双击进目录):这一下整个交出去,它换的页只拦第三下。
        XCTAssertTrue(guardState.admits(.down, clickCount: 1, window: window, page: 0))
        XCTAssertTrue(guardState.admits(.up, clickCount: 1, window: window, page: 0))
        XCTAssertTrue(guardState.admits(.down, clickCount: 2, window: window, page: 0))
        XCTAssertTrue(guardState.admits(.up, clickCount: 2, window: window, page: 1))
        XCTAssertFalse(guardState.admits(.down, clickCount: 3, window: window, page: 1))
    }

    func testClickInAnotherWindowStartsANewSequence() {
        var guardState = MultiClickPageGuard()
        XCTAssertTrue(guardState.admits(.down, clickCount: 1, window: window, page: 0))
        XCTAssertTrue(guardState.admits(.up, clickCount: 1, window: window, page: 0))
        XCTAssertTrue(guardState.admits(.down, clickCount: 2, window: window + 1, page: 1))
        XCTAssertTrue(guardState.admits(.up, clickCount: 2, window: window + 1, page: 1))
    }

    func testSequenceThatStartedBeforeTheGuardIsLeftAlone() {
        var guardState = MultiClickPageGuard()
        // 装上监听之前按下的第一下没见过:第二下照常交出去。
        XCTAssertTrue(guardState.admits(.down, clickCount: 2, window: window, page: 3))
        XCTAssertTrue(guardState.admits(.up, clickCount: 2, window: window, page: 3))
    }
}
