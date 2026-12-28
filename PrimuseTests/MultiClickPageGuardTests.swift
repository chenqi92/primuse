import PrimuseKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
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

/// iPhone、iPad 上点开一页之后,同一个位置紧跟着的那一下不交给新页(`FollowUpTapGuard`)。
final class FollowUpTapGuardTests: XCTestCase {
    private final class Page {}

    private let home = Page()
    private let playlist = Page()
    private let card = CGPoint(x: 120, y: 400)
    private var homeStack: [ObjectIdentifier] { [ObjectIdentifier(home)] }
    private var playlistStack: [ObjectIdentifier] { [ObjectIdentifier(home), ObjectIdentifier(playlist)] }

    /// 0 秒在首页的卡片上点了一下,松手时进了歌单。
    private func guardAfterOpeningPlaylist() -> FollowUpTapGuard {
        var tapGuard = FollowUpTapGuard()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0, pages: homeStack, isOpening: false))
        return tapGuard
    }

    func testRepeatedTapsOnTheCardThatOpenedAPageAreSwallowed() throws {
        var tapGuard = guardAfterOpeningPlaylist()
        for time in [0.3, 0.8] {
            let point = CGPoint(x: card.x + 6, y: card.y - 9)
            XCTAssertTrue(tapGuard.touchDown(at: point, time: time, pages: playlistStack, isOpening: false))
            XCTAssertTrue(tapGuard.isHolding)
            XCTAssertEqual(try XCTUnwrap(tapGuard.touchUp(at: point, time: time + 0.06)), time, accuracy: 0.001)
            XCTAssertFalse(tapGuard.isHolding)
        }
        // 看清了歌单再点同一个位置上的歌:照常开播。
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 1.5, pages: playlistStack, isOpening: false))
        XCTAssertNil(tapGuard.touchUp(at: card, time: 1.56))
    }

    func testTimeLimitAndRadiusAreExclusive() {
        let limit = FollowUpTapGuard.timeLimit
        var tapGuard = guardAfterOpeningPlaylist()
        XCTAssertTrue(tapGuard.touchDown(at: card, time: limit - 0.01, pages: playlistStack, isOpening: false))
        tapGuard = guardAfterOpeningPlaylist()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: limit, pages: playlistStack, isOpening: false))

        let near = CGPoint(x: card.x, y: card.y + FollowUpTapGuard.radius - 1)
        let nextRow = CGPoint(x: card.x, y: card.y + FollowUpTapGuard.radius)
        tapGuard = guardAfterOpeningPlaylist()
        XCTAssertTrue(tapGuard.touchDown(at: near, time: 0.4, pages: playlistStack, isOpening: false))
        tapGuard = guardAfterOpeningPlaylist()
        XCTAssertFalse(tapGuard.touchDown(at: nextRow, time: 0.4, pages: playlistStack, isOpening: false))
        // 点过新页别的地方以后,那里再点一下是新页自己的连点。
        XCTAssertFalse(tapGuard.touchDown(at: nextRow, time: 0.7, pages: playlistStack, isOpening: false))
    }

    func testAPageStillSlidingInExtendsTheLimitButNotForever() {
        var tapGuard = guardAfterOpeningPlaylist()
        XCTAssertTrue(tapGuard.touchDown(at: card, time: 1.6, pages: playlistStack, isOpening: true))
        tapGuard = guardAfterOpeningPlaylist()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 1.6, pages: playlistStack, isOpening: false))
        tapGuard = guardAfterOpeningPlaylist()
        XCTAssertFalse(tapGuard.touchDown(
            at: card, time: FollowUpTapGuard.openingTimeLimit, pages: playlistStack, isOpening: true
        ))
    }

    func testOnlyADeeperPageOfTheSameStackCounts() {
        // 同一页上连点两下。
        var tapGuard = guardAfterOpeningPlaylist()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.2, pages: homeStack, isOpening: false))
        // 在歌单里按了一下后回到首页,首页同一个位置的卡片点得开;再点一下落进新页才拦。
        tapGuard = FollowUpTapGuard()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0, pages: playlistStack, isOpening: false))
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.4, pages: homeStack, isOpening: true))
        XCTAssertTrue(tapGuard.touchDown(at: card, time: 0.8, pages: playlistStack, isOpening: true))
        // 原地换掉的页、另一个栈、不在导航栈里的地方(标签栏、迷你条)。
        let other = Page()
        for pages in [[ObjectIdentifier(other)], [ObjectIdentifier(other), ObjectIdentifier(playlist)], []] {
            tapGuard = guardAfterOpeningPlaylist()
            XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.3, pages: pages, isOpening: false))
        }
        tapGuard = FollowUpTapGuard()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0, pages: [], isOpening: false))
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.3, pages: playlistStack, isOpening: false))
    }

    func testExitingPageTapIsSwallowedWithoutBlockingNextHomeTap() throws {
        var tapGuard = FollowUpTapGuard()
        tapGuard.holdExitingPageTap(at: card, time: 1.0)
        XCTAssertTrue(tapGuard.isHolding)
        XCTAssertEqual(try XCTUnwrap(tapGuard.touchUp(at: card, time: 1.05)), 0, accuracy: 0.001)
        XCTAssertFalse(tapGuard.isHolding)
        // 退场残影的那一下不记成首页的点击,紧接着在首页同位置点开歌单不被当成连点误拦。
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 1.2, pages: homeStack, isOpening: false))
    }

    func testMovingOrHoldingLetsGoForGood() {
        let moved = CGPoint(x: card.x, y: card.y - FollowUpTapGuard.movementTolerance - 1)
        let releases: [(CGPoint, TimeInterval)] = [(moved, 0.45), (card, 0.41 + FollowUpTapGuard.longestTap)]
        for (point, time) in releases {
            var tapGuard = guardAfterOpeningPlaylist()
            XCTAssertTrue(tapGuard.touchDown(at: card, time: 0.4, pages: playlistStack, isOpening: false))
            XCTAssertTrue(tapGuard.isStillTap(at: CGPoint(x: card.x + 4, y: card.y), time: 0.5))
            XCTAssertFalse(tapGuard.isStillTap(at: point, time: time))
            XCTAssertNil(tapGuard.touchUp(at: point, time: time))
            // 已经在新页上滑动、长按过了,同一个位置接着点是有意的。
            XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.9, pages: playlistStack, isOpening: false))
        }
    }

    // MARK: - 原地换掉、盖上来的内容(搜索结果、队列、目录)

    /// 0 秒点了一下历史词或队列键,`replacedAt` 秒时原处换成了一点就播的行。没换过传 nil。
    private func guardAfterTap(replacedAt: TimeInterval?) -> FollowUpTapGuard {
        var tapGuard = FollowUpTapGuard()
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0, pages: homeStack, isOpening: false))
        if let replacedAt { tapGuard.noteReplacement(at: replacedAt) }
        return tapGuard
    }

    func testSecondTapOnContentThatReplacedTheTappedOneIsSwallowed() throws {
        // 换在同一页里,或者换成不在导航栈里的弹出页,都一样。
        for pages in [homeStack, []] {
            var tapGuard = guardAfterTap(replacedAt: 0.2)
            for time in [0.35, 0.8] {
                XCTAssertTrue(tapGuard.touchDown(at: card, time: time, pages: pages, isOpening: false))
                XCTAssertEqual(try XCTUnwrap(tapGuard.touchUp(at: card, time: time + 0.06)), time, accuracy: 0.001)
            }
            // 结果 0.2 秒就出来了,过一秒再点是看清以后点的。
            XCTAssertFalse(tapGuard.touchDown(at: card, time: 1.01, pages: pages, isOpening: false))
            // 这一下点在新内容上,之后是它自己的连点。
            XCTAssertNil(tapGuard.replacedAt)
            XCTAssertFalse(tapGuard.touchDown(at: card, time: 1.2, pages: pages, isOpening: false))

            // 没说过换了内容的弹出页、警告、菜单照常。
            tapGuard = guardAfterTap(replacedAt: nil)
            XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.35, pages: pages, isOpening: false))
        }
    }

    func testResultsThatLandLateAreStillProtectedForAMoment() {
        for (landing, tap, isSwallowed) in [(1.3, 1.4, true), (1.3, 1.78, true), (1.3, 1.82, false), (2.3, 2.45, true), (2.3, 2.55, false)] {
            var tapGuard = guardAfterTap(replacedAt: landing)
            XCTAssertEqual(
                tapGuard.touchDown(at: card, time: tap, pages: homeStack, isOpening: false), isSwallowed,
                "landed at \(landing), tapped at \(tap)"
            )
        }
    }

    func testTapsOnThePlaceholderAndElsewhere() {
        // 等结果时又点了一下(点在转圈上),结果随后落地:第三下还是冲着旧内容去的。
        var tapGuard = guardAfterTap(replacedAt: nil)
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.3, pages: homeStack, isOpening: false))
        tapGuard.noteReplacement(at: 0.5)
        XCTAssertTrue(tapGuard.touchDown(at: card, time: 0.7, pages: homeStack, isOpening: false))

        // 点别的一行照常;点过以后,那里和原处都是有意点的。
        tapGuard = guardAfterTap(replacedAt: 0.2)
        let nextRow = CGPoint(x: card.x, y: card.y + FollowUpTapGuard.radius)
        XCTAssertFalse(tapGuard.touchDown(at: nextRow, time: 0.5, pages: homeStack, isOpening: false))
        XCTAssertFalse(tapGuard.touchDown(at: nextRow, time: 0.7, pages: homeStack, isOpening: false))
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.9, pages: homeStack, isOpening: false))

        // 没有点过,内容自己换的(别处开播、同步)不算。
        tapGuard = FollowUpTapGuard()
        tapGuard.noteReplacement(at: 0)
        XCTAssertNil(tapGuard.replacedAt)
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.1, pages: homeStack, isOpening: false))
    }

    func testAButtonThatStaysInPlaceCanBeTappedAgain() {
        var tapGuard = guardAfterTap(replacedAt: 0.1)
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.3, pages: homeStack, isOpening: false, onSameView: true))
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.6, pages: homeStack, isOpening: false, onSameView: true))
        // 隔久了再点同一颗按钮,上一回换内容的事已经过去。
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 3, pages: homeStack, isOpening: false, onSameView: true))
        XCTAssertNil(tapGuard.replacedAt)
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 3.4, pages: homeStack, isOpening: false))
        // 推入的新页不看这个。
        tapGuard = guardAfterOpeningPlaylist()
        XCTAssertTrue(tapGuard.touchDown(at: card, time: 0.3, pages: playlistStack, isOpening: false, onSameView: true))
    }

    func testThirdTapIsSwallowedWhenTheSecondStillHitTheOldButton() {
        // 弹出页已经说要盖上来,第二下按下时还没盖到,点的仍是原来的按钮;第三下落在盖上来的队列上。
        var tapGuard = guardAfterTap(replacedAt: 0.05)
        XCTAssertFalse(tapGuard.touchDown(at: card, time: 0.15, pages: homeStack, isOpening: false, onSameView: true))
        XCTAssertTrue(tapGuard.touchDown(at: card, time: 0.4, pages: [], isOpening: false))
    }

    func testASheetStillSlidingUpExtendsTheLimitButNotForever() {
        for (time, isOpening, isSwallowed) in [(1.6, true, true), (1.6, false, false), (FollowUpTapGuard.openingTimeLimit, true, false)] {
            var tapGuard = guardAfterTap(replacedAt: 0.2)
            XCTAssertEqual(tapGuard.touchDown(at: card, time: time, pages: [], isOpening: isOpening), isSwallowed, "\(time)")
        }
    }
}

/// 同一件事接到真的窗口和导航栈上(`FollowUpTapRecognizer`)。触摸是假的,页面和手势识别器是真的。
@MainActor
final class FollowUpTapRecognizerTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        FollowUpTapRecognizer.resetSharedTouchStateForTesting()
        NavigationTransitionPlaybackGate.resetForTesting()
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    func testEveryWindowGetsOneRecognizerWhenItIsShown() async throws {
        let window = try show(UIViewController())
        try await waitUntil { Self.recognizers(in: window).count == 1 }
        window.isHidden = true
        window.isHidden = false
        FollowUpTapRecognizer.attach(to: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(Self.recognizers(in: window).count, 1)
    }

    func testSecondTapOnThePushedPageIsSwallowed() throws {
        let scene = try navigationWindow()
        let start = ProcessInfo.processInfo.systemUptime
        let first = ProbeTouch(on: scene.root.view, at: scene.card, time: start)
        XCTAssertFalse(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: first))
        XCTAssertFalse(FollowUpTapRecognizer.isHoldingTap(in: window))

        scene.navigation.pushViewController(scene.detail, animated: false)
        let second = ProbeTouch(on: scene.detail.view, at: scene.card, time: start + 0.4)
        XCTAssertTrue(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: second))
        XCTAssertTrue(FollowUpTapRecognizer.isHoldingTap(in: window), "the song row must not show a press for this tap")
        scene.recognizer.touchesBegan([second], with: UIEvent())
        XCTAssertEqual(scene.recognizer.state, .possible)
        second.time = start + 0.46
        scene.recognizer.touchesEnded([second], with: UIEvent())
        XCTAssertEqual(scene.recognizer.state, .recognized)
        XCTAssertFalse(FollowUpTapRecognizer.isHoldingTap(in: window))
    }

    func testScrollLongPressAndSecondFingerLetGo() async throws {
        for release in ["moved", "held", "second finger"] {
            let scene = try navigationWindow()
            let start = ProcessInfo.processInfo.systemUptime
            let first = ProbeTouch(on: scene.root.view, at: scene.card, time: start - 0.4)
            XCTAssertFalse(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: first))
            scene.navigation.pushViewController(scene.detail, animated: false)
            let second = ProbeTouch(on: scene.detail.view, at: scene.card, time: start)
            XCTAssertTrue(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: second))
            scene.recognizer.touchesBegan([second], with: UIEvent())
            XCTAssertTrue(FollowUpTapRecognizer.isHoldingTap(in: window), release)
            switch release {
            case "moved":
                second.point.y -= 14
                scene.recognizer.touchesMoved([second], with: UIEvent())
            case "held":
                try await waitUntil { !FollowUpTapRecognizer.isHoldingTap(in: self.window) }
            default:
                let finger = ProbeTouch(on: scene.detail.view, at: CGPoint(x: 300, y: 600), time: start + 0.05)
                XCTAssertTrue(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: finger))
                scene.recognizer.touchesBegan([finger], with: UIEvent())
            }
            XCTAssertFalse(FollowUpTapRecognizer.isHoldingTap(in: window), release)
            XCTAssertNotEqual(scene.recognizer.state, .recognized, release)
        }
    }

    /// 新页面排版把主线程卡住,比按住的时限还久:手指早就抬起来了,只是松手排在到点的定时器后面才送到,照样吞掉。
    func testAReleaseDeliveredAfterTheMainThreadStalledIsStillSwallowed() throws {
        let scene = try navigationWindow()
        let start = ProcessInfo.processInfo.systemUptime
        let first = ProbeTouch(on: scene.root.view, at: scene.card, time: start - 0.4)
        XCTAssertFalse(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: first))
        scene.navigation.pushViewController(scene.detail, animated: false)
        let second = ProbeTouch(on: scene.detail.view, at: scene.card, time: start)
        XCTAssertTrue(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: second))
        scene.recognizer.touchesBegan([second], with: UIEvent())

        // 卡完以后到点的定时器在同一轮里一起触发;这一个触发了,放手的那个就也轮过了。
        let overdue = Timer(timeInterval: FollowUpTapGuard.longestTap + 0.05, repeats: false) { _ in }
        RunLoop.main.add(overdue, forMode: .common)
        Thread.sleep(forTimeInterval: FollowUpTapGuard.longestTap + 0.2)
        while overdue.isValid { _ = RunLoop.main.run(mode: .default, before: Date()) }

        XCTAssertTrue(FollowUpTapRecognizer.isHoldingTap(in: window))
        second.time = start + 0.06
        scene.recognizer.touchesEnded([second], with: UIEvent())
        XCTAssertEqual(scene.recognizer.state, .recognized)
    }

    func testDraggingNeverWaitsForTheGuard() {
        let recognizer = FollowUpTapRecognizer()
        for drag in [UIPanGestureRecognizer(), UIScreenEdgePanGestureRecognizer()] {
            XCTAssertFalse(recognizer.gestureRecognizer(recognizer, shouldBeRequiredToFailBy: drag))
            XCTAssertTrue(recognizer.canBePrevented(by: drag))
        }
        for press in [UITapGestureRecognizer(), UILongPressGestureRecognizer()] {
            XCTAssertTrue(recognizer.gestureRecognizer(recognizer, shouldBeRequiredToFailBy: press))
            XCTAssertFalse(recognizer.canBePrevented(by: press))
        }
    }

    func testPagesFollowTheStackAndStopAtAPresentedPage() throws {
        let scene = try navigationWindow()
        let root = ObjectIdentifier(scene.root), detail = ObjectIdentifier(scene.detail)
        XCTAssertEqual(FollowUpTapRecognizer.navigationPages(under: scene.root.view).pages, [root])
        scene.navigation.pushViewController(scene.detail, animated: false)
        XCTAssertEqual(FollowUpTapRecognizer.navigationPages(under: scene.detail.view).pages, [root, detail])
        XCTAssertEqual(FollowUpTapRecognizer.navigationPages(under: scene.navigation.navigationBar).pages, [])

        window?.layoutIfNeeded()
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .overCurrentContext
        scene.detail.definesPresentationContext = true
        scene.detail.present(sheet, animated: false)
        XCTAssertIdentical(sheet.presentingViewController, scene.detail)
        XCTAssertEqual(FollowUpTapRecognizer.navigationPages(under: sheet.view).pages, [])
    }

    /// App 里的页面都是 SwiftUI `NavigationStack` 推出来的:新页底下要认得出旧页。
    func testSwiftUINavigationStackPushIsADeeperPage() async throws {
        let model = StackProbeModel()
        let window = try show(UIHostingController(rootView: StackProbe(model: model)))
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        func pages() -> [ObjectIdentifier] {
            FollowUpTapRecognizer.navigationPages(under: window.hitTest(center, with: nil)).pages
        }
        try await waitUntil { pages().count == 1 }
        let home = try XCTUnwrap(pages().last)
        model.path = [1]
        try await waitUntil { pages().count == 2 }
        XCTAssertEqual(pages().first, home)
        model.path = []
        try await waitUntil { pages() == [home] }
    }

    /// 搜索页的样子:点一条历史,滚动区原地换成结果列表。手指底下的视图换了,第二下扣住;
    /// 上面一直在的按钮还是原来那个视图,连点照常。没说换了内容的(对照组)第二下照旧落到结果上。
    func testListSwappedInPlaceSwallowsTheSecondTapButAStayingButtonDoesNot() async throws {
        for notes in [true, false] {
            for tapsStayingButton in [false, true] {
                let model = SwapProbeModel()
                let window = try show(UIHostingController(rootView: SwapProbe(model: model, notes: notes)))
                FollowUpTapRecognizer.attach(to: window)
                let recognizer = try XCTUnwrap(Self.recognizers(in: window).first)
                let history = CGPoint(x: window.bounds.midX, y: window.bounds.height * 0.6)
                let button = CGPoint(x: window.bounds.midX, y: window.safeAreaInsets.top + SwapProbe.buttonHeight / 2)
                try await waitUntil {
                    let list = window.hitTest(history, with: nil)
                    return list != nil && list !== window.hitTest(button, with: nil)
                }
                let point = tapsStayingButton ? button : history
                let oldList = try XCTUnwrap(window.hitTest(history, with: nil))
                let start = ProcessInfo.processInfo.systemUptime
                let first = ProbeTouch(on: try XCTUnwrap(window.hitTest(point, with: nil)), at: point, time: start)
                XCTAssertFalse(recognizer.gestureRecognizer(recognizer, shouldReceive: first))

                model.showsResults = true
                try await waitUntil {
                    let list = window.hitTest(history, with: nil)
                    return model.resultsAppeared && list != nil && list !== oldList && list !== window.hitTest(button, with: nil)
                }
                XCTAssertEqual(recognizer.tapGuard.replacedAt != nil, notes)
                let second = ProbeTouch(on: try XCTUnwrap(window.hitTest(point, with: nil)), at: point, time: start + 0.4)
                XCTAssertEqual(
                    recognizer.gestureRecognizer(recognizer, shouldReceive: second), notes && !tapsStayingButton,
                    "notes \(notes), staying button \(tapsStayingButton)"
                )
            }
        }
    }

    /// 点的那一行自己换成了搜到的歌,列表重用了同一个视图:照样扣住。只说换了内容的,同一个视图照常。
    /// 队列的样式键跟着整页重建,视图换了,它还在原处:接着点照常。
    func testReusedRowIsSwallowedAndARebuiltControlIsNot() throws {
        for (tappedThing, landsOnSameView, isSwallowed) in [
            ("reused row", true, true), ("button", true, false), ("rebuilt control", false, false), ("covered button", false, true),
        ] {
            let scene = try navigationWindow()
            let start = ProcessInfo.processInfo.systemUptime
            let tapped = UIView(), rebuilt = UIView()
            scene.root.view.addSubview(tapped)
            scene.root.view.addSubview(rebuilt)
            let first = ProbeTouch(on: tapped, at: scene.card, time: start)
            XCTAssertFalse(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: first))
            switch tappedThing {
            case "reused row": TapTargetReplacement.note(reusesTappedView: true)
            case "rebuilt control": FollowUpTapRecognizer.tappedControlStays()
            default: break
            }
            TapTargetReplacement.note()
            let second = ProbeTouch(on: landsOnSameView ? tapped : rebuilt, at: scene.card, time: start + 0.4)
            XCTAssertEqual(
                scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: second), isSwallowed, tappedThing
            )
        }
    }

    /// 弹出页盖住点开它的按钮:说过换了内容的(队列、目录)第二下扣住,平常的弹出页照旧一点就动。
    func testSheetSwallowsTheSecondTapOnlyWhenItReportsTheReplacement() async throws {
        let plain = try await swallowsSecondTap(onceCoveredBy: Color.green.onTapGesture {}, presented: true)
        XCTAssertFalse(plain)
        let reporting = try await swallowsSecondTap(
            onceCoveredBy: Color.green.onTapGesture {}.onAppear { TapTargetReplacement.note() }, presented: true
        )
        XCTAssertTrue(reporting)
    }

    /// 真的队列页(列表和唱片架)与有声书目录:弹出来、嵌进右栏都扣住第二下;停在翻不到的那一面时不扣。
    func testTheRealQueueAndContentsCoverTheButtonThatOpenedThem() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QueueTap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let suite = "QueueTap-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(
            playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let songs = (1...12).map {
            Song(id: "q-\($0)", title: "Track \($0)", artistName: "Artist", duration: 180, fileFormat: .flac, filePath: "", sourceID: "s")
        }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        player.currentSong = songs[0]
        let sources = SourceManager(sourcesProvider: { [] })
        func queue(isEmbedded: Bool, parks: Bool = false) -> some View {
            QueueView(player: player, isEmbedded: isEmbedded)
                .environment(\.queueParksAtCurrent, parks)
                .environment(library)
                .environment(sources)
        }

        let rackWasOn = UserDefaults.standard.object(forKey: QueueView.recordRackKey)
        defer { UserDefaults.standard.set(rackWasOn, forKey: QueueView.recordRackKey) }
        for rack in [false, true] {
            UserDefaults.standard.set(rack, forKey: QueueView.recordRackKey)
            let inSheet = try await swallowsSecondTap(onceCoveredBy: queue(isEmbedded: false), presented: true)
            XCTAssertTrue(inSheet, "queue sheet, rack \(rack)")
            let inPane = try await swallowsSecondTap(onceCoveredBy: queue(isEmbedded: true), presented: false)
            XCTAssertTrue(inPane, "queue pane, rack \(rack)")
            let parked = try await swallowsSecondTap(onceCoveredBy: queue(isEmbedded: true, parks: true), presented: false)
            XCTAssertFalse(parked, "parked queue, rack \(rack)")
        }
        let contents = try await swallowsSecondTap(
            onceCoveredBy: SpokenWordContentsView().environment(player), presented: true
        )
        XCTAssertTrue(contents, "contents sheet")
    }

    func testExitingBranchViewsDisablesOnlyFromBranchAndRestoresAppropriately() {
        let container = UIView()
        let toWrapper = UIView()
        let toView = UIView()
        let fromOuterWrapper = UIView()
        let fromInnerWrapper = UIView()
        let fromView = UIView()
        let preDisabled = UIView()
        preDisabled.isUserInteractionEnabled = false

        container.addSubview(toWrapper)
        toWrapper.addSubview(toView)
        container.addSubview(fromOuterWrapper)
        fromOuterWrapper.addSubview(fromInnerWrapper)
        fromInnerWrapper.addSubview(fromView)
        fromView.addSubview(preDisabled)

        let branch = MediaZoomPopHitTestShield.exitingBranchViews(
            fromView: fromView,
            toView: toView,
            in: container
        )
        XCTAssertEqual(branch.count, 3)
        XCTAssertTrue(branch.contains(where: { $0 === fromView }))
        XCTAssertTrue(branch.contains(where: { $0 === fromInnerWrapper }))
        XCTAssertTrue(branch.contains(where: { $0 === fromOuterWrapper }))
        XCTAssertFalse(branch.contains(where: { $0 === container }))
        XCTAssertFalse(branch.contains(where: { $0 === toWrapper }))

        let shield = MediaZoomPopHitTestShield.ShieldViewController()
        shield.disableHitTesting(fromView: fromView, toView: toView, containerView: container)
        XCTAssertFalse(fromView.isUserInteractionEnabled)
        XCTAssertFalse(fromInnerWrapper.isUserInteractionEnabled)
        XCTAssertFalse(fromOuterWrapper.isUserInteractionEnabled)
        XCTAssertTrue(container.isUserInteractionEnabled)
        XCTAssertTrue(toWrapper.isUserInteractionEnabled)

        // 交互式返回中途取消:退场页自身与包装层全部恢复可点。
        shield.restoreDisabledViews(includingPageView: true)
        XCTAssertTrue(fromView.isUserInteractionEnabled)
        XCTAssertTrue(fromInnerWrapper.isUserInteractionEnabled)
        XCTAssertTrue(fromOuterWrapper.isUserInteractionEnabled)
        XCTAssertFalse(preDisabled.isUserInteractionEnabled)

        // 返回完成:外层包装恢复干净,退场页自身保持禁点防止拆树前一拍漏点。
        shield.disableHitTesting(fromView: fromView, toView: toView, containerView: container)
        shield.restoreDisabledViews(includingPageView: false)
        XCTAssertFalse(fromView.isUserInteractionEnabled)
        XCTAssertTrue(fromInnerWrapper.isUserInteractionEnabled)
        XCTAssertTrue(fromOuterWrapper.isUserInteractionEnabled)
    }

    func testAnimatedPopMarksExitingDetailPageAndSwallowsGhostTapWithoutBlockingRoot() throws {
        let scene = try navigationWindow()
        scene.navigation.pushViewController(scene.detail, animated: false)
        window?.layoutIfNeeded()
        XCTAssertFalse(FollowUpTapRecognizer.navigationPages(under: scene.detail.view).isExiting)

        _ = scene.navigation.popViewController(animated: true)
        XCTAssertNotNil(scene.navigation.transitionCoordinator)
        XCTAssertTrue(FollowUpTapRecognizer.navigationPages(under: scene.detail.view).isExiting)

        let start = ProcessInfo.processInfo.systemUptime
        let ghostTap = ProbeTouch(on: scene.detail.view, at: scene.card, time: start)
        XCTAssertTrue(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: ghostTap))
        scene.recognizer.touchesBegan([ghostTap], with: UIEvent())
        XCTAssertTrue(FollowUpTapRecognizer.isHoldingTap(in: window))
        ghostTap.time = start + 0.05
        scene.recognizer.touchesEnded([ghostTap], with: UIEvent())
        XCTAssertEqual(scene.recognizer.state, .recognized)

        // 紧接着落在已露出的根页同一坐标上的点击必须直接放行,不能被当成连点吞掉。
        scene.recognizer.reset()
        scene.recognizer.state = .possible
        let homeTap = ProbeTouch(on: scene.root.view, at: scene.card, time: start + 0.25)
        XCTAssertFalse(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: homeTap))
    }

    /// 回归缩放返回弹簧收尾期误播:从 `.mediaZoomDestination` 歌单详情页返回首页期间,
    /// 旧详情页根分支立即退出 `hitTest`,屏幕下方坐标直接命中底层首页而非旧详情页里的歌曲行。
    func testZoomPopDisablesExitingDetailHitTestingDuringSpringTail() async throws {
        let model = ZoomPopProbeModel()
        let window = try show(UIHostingController(rootView: ZoomPopProbe(model: model)))
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.layoutIfNeeded()

        func findNavigation(_ controller: UIViewController) -> UINavigationController? {
            if let nav = controller as? UINavigationController { return nav }
            return controller.children.lazy.compactMap(findNavigation).first
        }

        try await waitUntil { findNavigation(window.rootViewController!)?.viewControllers.count == 1 }
        let navigation = try XCTUnwrap(findNavigation(try XCTUnwrap(window.rootViewController)))
        let homeController = try XCTUnwrap(navigation.topViewController)
        let lowerPlaylistPoint = CGPoint(x: 180, y: 620)

        model.path = ["001"]
        try await waitUntil {
            navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil
        }
        window.layoutIfNeeded()
        let detailController = try XCTUnwrap(navigation.topViewController)
        XCTAssertFalse(detailController === homeController)
        let hitWhileInDetail = try XCTUnwrap(window.hitTest(lowerPlaylistPoint, with: nil))
        XCTAssertTrue(hitWhileInDetail.isDescendant(of: detailController.view))

        _ = navigation.popViewController(animated: true)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertNotNil(navigation.transitionCoordinator, "expected animated zoom pop transition still in spring tail at 120ms")
        XCTAssertFalse(
            detailController.view.isUserInteractionEnabled,
            "popped zoom detail view must disable hit-testing during zoom pop spring tail"
        )
        if let hitDuringSpringTail = window.hitTest(lowerPlaylistPoint, with: nil) {
            var chain: [String] = []
            var cursor: UIView? = hitDuringSpringTail
            while let v = cursor {
                chain.append("\(type(of: v))(uie=\(v.isUserInteractionEnabled))")
                cursor = v.superview
            }
            XCTAssertFalse(
                hitDuringSpringTail.isDescendant(of: detailController.view),
                "touches during zoom pop spring tail must never hit popped detail view; chain=\(chain.joined(separator: " -> "))"
            )
            XCTAssertTrue(
                hitDuringSpringTail.isDescendant(of: homeController.view),
                "touches during zoom pop spring tail should pass through to underlying home page; chain=\(chain.joined(separator: " -> "))"
            )
        } else {
            XCTFail("expected hitTest during zoom pop spring tail to reach underlying home view")
        }
    }

    /// 退场残影页上的触摸即使带 28pt 横向左滑或按住超过 0.45s，也绝不能 letGo 放给旧页的「播放全部」按钮，并应立即禁点旧页。
    func testExitingPageSwallowsHorizontalLeftFlickOverButtonAndDisablesView() throws {
        let scene = try navigationWindow()
        scene.navigation.pushViewController(scene.detail, animated: false)
        window?.layoutIfNeeded()

        _ = scene.navigation.popViewController(animated: true)
        let start = ProcessInfo.processInfo.systemUptime
        let flickPoint = CGPoint(x: 130, y: 340)
        let ghostFlick = ProbeTouch(on: scene.detail.view, at: flickPoint, time: start)
        XCTAssertTrue(scene.recognizer.gestureRecognizer(scene.recognizer, shouldReceive: ghostFlick))
        XCTAssertFalse(scene.detail.view.isUserInteractionEnabled)
        scene.recognizer.touchesBegan([ghostFlick], with: UIEvent())

        ghostFlick.point = CGPoint(x: flickPoint.x - 28, y: flickPoint.y)
        ghostFlick.time = start + 0.12
        scene.recognizer.touchesMoved([ghostFlick], with: UIEvent())
        XCTAssertEqual(scene.recognizer.state, .possible)
        XCTAssertTrue(FollowUpTapRecognizer.isHoldingTap(in: window))

        ghostFlick.time = start + 0.55
        scene.recognizer.touchesEnded([ghostFlick], with: UIEvent())
        XCTAssertEqual(scene.recognizer.state, .recognized)
    }

    /// 模拟缩放手势接管后旧详情页已出栈但仍滞留于转场容器，且 dismantle 已触发：旧页保持禁点、hitTest 穿透至首页，无 coordinator 时也识别为退场。
    func testGestureHandoffCancelledFirstCoordinatorStillLocksDetachedZoomPage() throws {
        let scene = try navigationWindow()
        window?.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window?.layoutIfNeeded()
        scene.navigation.pushViewController(scene.detail, animated: false)
        let shield = MediaZoomPopHitTestShield.ShieldViewController(
            transitionID: MediaZoomTransitionID(kind: .playlist, id: "p2", scope: "home.playlists")
        )
        scene.detail.addChild(shield)
        scene.detail.view.addSubview(shield.view)
        shield.didMove(toParent: scene.detail)
        window?.layoutIfNeeded()

        // 模拟手势接管：详情页从导航栈弹出但视图残影仍覆盖在 navigation.view 顶层，且无活跃 transitionCoordinator。
        scene.navigation.setViewControllers([scene.root], animated: false)
        window?.layoutIfNeeded()
        scene.detail.view.frame = scene.navigation.view.bounds
        scene.detail.view.isUserInteractionEnabled = true
        scene.navigation.view.addSubview(scene.detail.view)
        XCTAssertTrue(FollowUpTapRecognizer.navigationPages(under: scene.detail.view).isExiting)

        shield.handleDismantle()
        XCTAssertFalse(scene.detail.view.isUserInteractionEnabled)
        let hit = try XCTUnwrap(window?.hitTest(CGPoint(x: 110, y: 340), with: nil))
        XCTAssertTrue(hit.isDescendant(of: scene.root.view))
        XCTAssertFalse(hit.isDescendant(of: scene.detail.view))
    }

    /// 业务播放门禁：详情页落稳栈顶时放行，一旦开始退场或不在栈顶立即拒播，回到栈顶落稳后恢复放行。
    func testNavigationTransitionPlaybackGateBlocksExitingOrDetachedPageAndAllowsSettledTop() async throws {
        let scene = try navigationWindow()
        let id = "playlist-gate-2"
        scene.navigation.pushViewController(scene.detail, animated: false)
        let shield = MediaZoomPopHitTestShield.ShieldViewController(
            transitionID: MediaZoomTransitionID(kind: .playlist, id: id, scope: "home.playlists")
        )
        scene.detail.addChild(shield)
        scene.detail.view.addSubview(shield.view)
        shield.didMove(toParent: scene.detail)
        window?.layoutIfNeeded()
        shield.viewDidAppear(false)

        XCTAssertTrue(NavigationTransitionPlaybackGate.allowsPlayback(for: .playlist, id: id))

        _ = scene.navigation.popViewController(animated: true)
        scene.detail.view.isUserInteractionEnabled = true
        XCTAssertFalse(NavigationTransitionPlaybackGate.allowsPlayback(for: .playlist, id: id))

        try await waitUntil { scene.navigation.transitionCoordinator == nil }
        XCTAssertFalse(NavigationTransitionPlaybackGate.allowsPlayback(for: .playlist, id: id))

        scene.navigation.setViewControllers([scene.root, scene.detail], animated: false)
        window?.layoutIfNeeded()
        scene.detail.view.isUserInteractionEnabled = true
        shield.viewDidAppear(false)
        XCTAssertTrue(NavigationTransitionPlaybackGate.allowsPlayback(for: .playlist, id: id))
    }

    /// 首页多区块同 ID 歌单拥有独立 scope，缩放锚点与作用域路由互不冲突。
    func testScopedMediaZoomTransitionIDsIsolateDuplicateHomePlaylists() {
        let ids: Set<MediaZoomTransitionID> = [
            MediaZoomTransitionID(kind: .playlist, id: "p2"),
            MediaZoomTransitionID(kind: .playlist, id: "p2", scope: "home.playlists"),
            MediaZoomTransitionID(kind: .playlist, id: "p2", scope: "home.quickAccess"),
            MediaZoomTransitionID(kind: .playlist, id: "p2", scope: "home.recent"),
            MediaZoomTransitionID(kind: .playlist, id: "p2", scope: "home.freeform.b1.i2"),
        ]
        XCTAssertEqual(ids.count, 5)
        let routeA = MediaZoomScopedRoute(item: "p2", scope: "home.playlists")
        let routeB = MediaZoomScopedRoute(item: "p2", scope: "home.quickAccess")
        XCTAssertNotEqual(routeA, routeB)
        let playlist = Playlist(id: "p2", name: "Second")
        XCTAssertNotEqual(
            MediaZoomScopedDestination.playlist(playlist, scope: "home.playlists"),
            MediaZoomScopedDestination.playlist(playlist, scope: "home.quickAccess")
        )
    }

    // MARK: - Helpers

    /// 第一下点在空页上,接着 `content` 盖上来,0.4 秒时同一个位置再点一下:这第二下扣没扣住。
    private func swallowsSecondTap<Content: View>(onceCoveredBy content: Content, presented: Bool) async throws -> Bool {
        let root = UIViewController()
        let window = try show(root)
        FollowUpTapRecognizer.attach(to: window)
        let recognizer = try XCTUnwrap(Self.recognizers(in: window).first)
        let point = CGPoint(x: window.bounds.midX, y: window.bounds.height * 0.6)
        let start = ProcessInfo.processInfo.systemUptime
        let first = ProbeTouch(on: root.view, at: point, time: start)
        XCTAssertFalse(recognizer.gestureRecognizer(recognizer, shouldReceive: first))

        let appearance = SwapProbeModel()
        let host = UIHostingController(rootView: content.onAppear { appearance.resultsAppeared = true })
        if presented {
            root.present(host, animated: false)
        } else {
            root.addChild(host)
            host.view.frame = root.view.bounds
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
        }
        try await waitUntil {
            guard appearance.resultsAppeared, let hit = window.hitTest(point, with: nil) else { return false }
            return hit.isDescendant(of: host.view)
        }
        // 嵌套的子视图晚一轮才露面的也等到。
        try await Task.sleep(for: .milliseconds(100))
        let second = ProbeTouch(on: try XCTUnwrap(window.hitTest(point, with: nil)), at: point, time: start + 0.4)
        let swallowed = recognizer.gestureRecognizer(recognizer, shouldReceive: second)
        // 收场时不留着页面:曲库随后就要关上。
        window.isHidden = true
        window.rootViewController = nil
        self.window = nil
        return swallowed
    }

    private struct NavigationScene {
        let navigation: UINavigationController
        let root: UIViewController
        let detail: UIViewController
        let recognizer: FollowUpTapRecognizer
        let card = CGPoint(x: 120, y: 400)
    }

    private func navigationWindow() throws -> NavigationScene {
        let root = UIViewController(), detail = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let window = try show(navigation)
        FollowUpTapRecognizer.attach(to: window)
        return NavigationScene(
            navigation: navigation, root: root, detail: detail,
            recognizer: try XCTUnwrap(Self.recognizers(in: window).first)
        )
    }

    private func show(_ controller: UIViewController) throws -> UIWindow {
        window?.isHidden = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
        return window
    }

    private static func recognizers(in window: UIWindow) -> [FollowUpTapRecognizer] {
        (window.gestureRecognizers ?? []).compactMap { $0 as? FollowUpTapRecognizer }
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("condition not met in time", file: file, line: line)
    }
}

/// 位置、时间、底下的视图由用例给的触摸。
private final class ProbeTouch: UITouch {
    private let target: UIView
    var point: CGPoint
    var time: TimeInterval

    init(on target: UIView, at point: CGPoint, time: TimeInterval) {
        self.target = target
        self.point = point
        self.time = time
        super.init()
    }

    override var view: UIView? { target }
    override var timestamp: TimeInterval { time }
    override func location(in view: UIView?) -> CGPoint { point }
}

@MainActor @Observable
private final class SwapProbeModel {
    var showsResults = false
    @ObservationIgnored var resultsAppeared = false
}

/// 上面一颗一直在的按钮,下面的滚动区原地换成结果列表。
private struct SwapProbe: View {
    static let buttonHeight: CGFloat = 80
    let model: SwapProbeModel
    let notes: Bool

    var body: some View {
        VStack(spacing: 0) {
            Button {} label: { Color.blue.frame(height: Self.buttonHeight).contentShape(Rectangle()) }
                .buttonStyle(.plain)
            if model.showsResults {
                List(0..<30, id: \.self) { row in
                    Button("result \(row)") {}
                }
                .onAppear {
                    if notes { TapTargetReplacement.note() }
                    model.resultsAppeared = true
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<30, id: \.self) { row in
                            Button("history \(row)") {}.frame(maxWidth: .infinity, minHeight: 44)
                        }
                    }
                }
            }
        }
    }
}

@MainActor @Observable
private final class StackProbeModel {
    var path: [Int] = []
}

private struct StackProbe: View {
    @Bindable var model: StackProbeModel

    var body: some View {
        NavigationStack(path: $model.path) {
            page(.blue)
                .navigationDestination(for: Int.self) { _ in page(.green) }
        }
    }

    private func page(_ color: Color) -> some View {
        color.contentShape(Rectangle()).onTapGesture {}
    }
}

@MainActor @Observable
private final class ZoomPopProbeModel {
    var path: [String] = []
}

private struct ZoomPopProbe: View {
    @Bindable var model: ZoomPopProbeModel
    @Namespace private var zoomNamespace

    var body: some View {
        NavigationStack(path: $model.path) {
            VStack(spacing: 24) {
                Spacer()
                Text("Playlist 001")
                    .frame(width: 120, height: 120)
                    .background(Color.blue)
                    .mediaZoomSource(.playlist, id: "001", shape: .roundedRect(12))
                Text("Playlist 003")
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .background(Color.orange)
                    .mediaZoomSource(.playlist, id: "003", shape: .roundedRect(12))
            }
            .padding(20)
            .navigationDestination(for: String.self) { playlistID in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<20, id: \.self) { row in
                            Text("Song \(row)")
                                .frame(maxWidth: .infinity, minHeight: 56)
                                .contentShape(Rectangle())
                                .onTapGesture {}
                        }
                    }
                }
                .modifier(MediaZoomDestinationTransitionModifier(
                    transitionID: MediaZoomTransitionID(kind: .playlist, id: playlistID),
                    namespace: zoomNamespace
                ))
            }
        }
        .mediaZoomNamespace(zoomNamespace)
    }
}
