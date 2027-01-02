#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

private final class StubPresentedViewController: UIViewController {
    var stubPresented: UIViewController?

    override var presentedViewController: UIViewController? {
        stubPresented
    }
}

@MainActor
final class IOSKeyboardCommandTests: XCTestCase {
    func testFocusedSceneActionsRouteOnlyToFocusedWindow() {
        var window1Pops = 0
        var window2Pops = 0
        var window1Queues = 0
        var window2Queues = 0
        var window1Likes = 0
        var window2Likes = 0

        let window1 = UIWindow(frame: .zero)
        let window2 = UIWindow(frame: .zero)

        let scene1 = IOSKeyboardSceneActions(
            windowProvider: { window1 },
            focusSearch: {},
            openSettings: {},
            selectTab: { _ in },
            toggleNowPlaying: {},
            toggleQueue: { window1Queues += 1 },
            toggleLike: { window1Likes += 1 },
            navigateBack: { window1Pops += 1 }
        )
        let scene2 = IOSKeyboardSceneActions(
            windowProvider: { window2 },
            focusSearch: {},
            openSettings: {},
            selectTab: { _ in },
            toggleNowPlaying: {},
            toggleQueue: { window2Queues += 1 },
            toggleLike: { window2Likes += 1 },
            navigateBack: { window2Pops += 1 }
        )

        var activeScene: IOSKeyboardSceneActions? = scene1
        XCTAssertTrue(activeScene?.window === window1)
        IOSKeyboardCommandDispatcher.performSceneAction(.navigateBack) {
            activeScene?.navigateBack()
        }
        IOSKeyboardCommandDispatcher.performSceneAction(.toggleQueue) {
            activeScene?.toggleQueue()
        }
        IOSKeyboardCommandDispatcher.performSceneAction(.toggleLike) {
            activeScene?.toggleLike()
        }

        XCTAssertEqual(window1Pops, 1)
        XCTAssertEqual(window2Pops, 0)
        XCTAssertEqual(window1Queues, 1)
        XCTAssertEqual(window2Queues, 0)
        XCTAssertEqual(window1Likes, 1)
        XCTAssertEqual(window2Likes, 0)

        activeScene = scene2
        XCTAssertTrue(activeScene?.window === window2)
        IOSKeyboardCommandDispatcher.performSceneAction(.navigateBack) {
            activeScene?.navigateBack()
        }
        IOSKeyboardCommandDispatcher.performSceneAction(.toggleQueue) {
            activeScene?.toggleQueue()
        }

        XCTAssertEqual(window1Pops, 1)
        XCTAssertEqual(window2Pops, 1)
        XCTAssertEqual(window1Queues, 1)
        XCTAssertEqual(window2Queues, 1)
    }

    func testNavigationHierarchyRespectsSelectedTab() {
        let homeNav = UINavigationController(rootViewController: UIViewController())
        let libraryNav = UINavigationController(rootViewController: UIViewController())
        libraryNav.pushViewController(UIViewController(), animated: false)

        let tabBar = UITabBarController()
        tabBar.viewControllers = [homeNav, libraryNav]
        tabBar.selectedIndex = 0

        XCTAssertNil(IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: tabBar))

        tabBar.selectedIndex = 1
        XCTAssertTrue(
            IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: tabBar) === libraryNav
        )
    }

    func testNavigationHierarchyNeverPopsBehindPresentedSheetWithoutNavigation() {
        let root = StubPresentedViewController()
        let libraryNav = UINavigationController(rootViewController: UIViewController())
        libraryNav.pushViewController(UIViewController(), animated: false)
        root.addChild(libraryNav)
        libraryNav.didMove(toParent: root)

        let plainSheet = UIViewController()
        root.stubPresented = plainSheet

        XCTAssertTrue(IOSKeyboardNavigationHierarchy.hasActiveModalPresentation(from: root))
        XCTAssertFalse(IOSKeyboardNavigationHierarchy.hasNestedModalPresentation(from: root))
        XCTAssertNil(IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: root))

        let sheetNav = UINavigationController(rootViewController: UIViewController())
        sheetNav.pushViewController(UIViewController(), animated: false)
        root.stubPresented = sheetNav

        XCTAssertTrue(
            IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: root) === sheetNav
        )

        let nestedParent = StubPresentedViewController()
        nestedParent.stubPresented = UIViewController()
        root.stubPresented = nestedParent
        XCTAssertTrue(IOSKeyboardNavigationHierarchy.hasNestedModalPresentation(from: root))
        XCTAssertNil(IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: root))
    }

    func testNavigationHierarchyPrefersVisibleSplitSecondaryColumn() {
        let split = UISplitViewController(style: .doubleColumn)
        let primaryNav = UINavigationController(rootViewController: UIViewController())
        primaryNav.pushViewController(UIViewController(), animated: false)
        let secondaryNav = UINavigationController(rootViewController: UIViewController())
        secondaryNav.pushViewController(UIViewController(), animated: false)

        split.setViewController(primaryNav, for: .primary)
        split.setViewController(secondaryNav, for: .secondary)

        XCTAssertTrue(
            IOSKeyboardNavigationHierarchy.deepestPoppableNavigationController(from: split) === secondaryNav
        )
    }

    func testSelectedTabStackFollowsTheTabOnScreen() {
        let homeNav = UINavigationController(rootViewController: UIViewController())
        let libraryPage = UIViewController()
        let libraryNav = UINavigationController(rootViewController: UIViewController())
        libraryPage.addChild(libraryNav)
        libraryNav.didMove(toParent: libraryPage)
        let tabBar = UITabBarController()
        tabBar.viewControllers = [homeNav, libraryPage]
        let root = UIViewController()
        root.addChild(tabBar)
        tabBar.didMove(toParent: root)

        XCTAssertTrue(IOSKeyboardNavigationHierarchy.selectedTabStack(from: root) === homeNav)
        tabBar.selectedIndex = 1
        XCTAssertTrue(IOSKeyboardNavigationHierarchy.selectedTabStack(from: root) === libraryNav)
        XCTAssertNil(IOSKeyboardNavigationHierarchy.selectedTabStack(from: homeNav), "no tab bar: the sidebar layout")
    }

    func testKeyboardPolicyGuardsSeekVolumeQueueSearchAndRepeats() {
        XCTAssertEqual(
            IOSKeyboardCommandPolicy.seekDispatch(
                direction: .forward,
                hasCurrentSong: true,
                isLiveRadio: false,
                isSpokenWord: true,
                currentTime: 12,
                duration: 100
            ),
            .skipSpokenWordForward
        )
        XCTAssertEqual(
            IOSKeyboardCommandPolicy.seekDispatch(
                direction: .backward,
                hasCurrentSong: true,
                isLiveRadio: false,
                isSpokenWord: false,
                currentTime: 12,
                duration: 100
            ),
            .seekMusic(2)
        )
        XCTAssertFalse(IOSKeyboardCommandPolicy.showsVolumeCommands(applicationVolumeEnabled: false))
        XCTAssertTrue(IOSKeyboardCommandPolicy.showsVolumeCommands(applicationVolumeEnabled: true))
        XCTAssertFalse(IOSKeyboardCommandPolicy.shouldActivateSearchField(searchTabHostsSearchField: true))
        XCTAssertFalse(IOSKeyboardCommandPolicy.nextKeyboardQueuePresentation(
            isCurrentlyPresented: false,
            hasQueueContent: true,
            hasOtherPresentedModal: true
        ))
        XCTAssertEqual(
            IOSKeyboardCommandPolicy.adjustedVolume(
                current: 0.5,
                delta: 0.05,
                applicationVolumeEnabled: true
            ) ?? -1,
            0.55,
            accuracy: 0.001
        )
    }
}

/// 换页之前退掉盖在上面的页（`NavigationStackPages`），用真的 `UINavigationController` 走一遍。
@MainActor
final class NavigationStackPagesTests: XCTestCase {
    /// 一条导航栈和它的探针。
    @MainActor
    private final class Stage {
        /// 探针挂在哪：并进详情栏的页面挂在自己的根页上，自己一条栈时挨着整条栈，详情栏自己的垫在分栏外面。
        enum Place { case root, besideStack, besideSplit }

        let pages: NavigationStackPages
        let root = UIViewController()
        let navigation: UINavigationController
        let host = UIViewController()
        let probe: NavigationStackPagesProbe.ProbeView

        init(probe place: Place = .root) {
            pages = NavigationStackPages()
            navigation = UINavigationController(rootViewController: root)
            probe = NavigationStackPagesProbe.ProbeView(pages: pages)
            (place == .root ? root : host).view.addSubview(probe)
            var content: UIViewController = navigation
            if place == .besideSplit {
                let split = UISplitViewController(style: .doubleColumn)
                split.setViewController(UINavigationController(rootViewController: UIViewController()), for: .primary)
                split.setViewController(navigation, for: .secondary)
                content = split
            }
            host.addChild(content)
            content.view.frame = host.view.bounds
            host.view.addSubview(content.view)
            content.didMove(toParent: host)
        }

        /// 栈里根页以上有几页。
        var depth: Int { navigation.viewControllers.count - 1 }

        @discardableResult
        func open(_ count: Int) -> [UIViewController] {
            let opened = (0..<count).map { _ in UIViewController() }
            navigation.setViewControllers(navigation.viewControllers + opened, animated: false)
            navigation.view.layoutIfNeeded()
            return opened
        }
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        clearWindow()
        try await super.tearDown()
    }

    private func clearWindow() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    private func show(_ stage: Stage) throws {
        clearWindow()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 834, height: 1194)
        window.traitOverrides.horizontalSizeClass = .regular
        window.rootViewController = stage.host
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
    }

    private func waitUntil(
        _ step: String, timeout: Duration = .seconds(5), file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "\(step): timed out", file: file, line: line)
    }

    func testPagesLeftByThePreviousEntryGoAndLaterOnesStay() async throws {
        let stage = Stage()
        try show(stage)
        stage.open(3)
        var finishedAt: Int?
        stage.pages.rootDidChange(to: "libraryAlbums") { finishedAt = stage.depth }
        try await waitUntil("the leftovers go") { finishedAt != nil }
        XCTAssertEqual(finishedAt, 0)
        XCTAssertTrue(stage.navigation.topViewController === stage.root)

        try await Task.sleep(for: .milliseconds(400))
        stage.open(1)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(stage.depth, 1, "a page the listener opened afterwards is not a leftover")
    }

    func testAPageStillBeingPushedGoesOnceThePushIsOver() async throws {
        let stage = Stage()
        try show(stage)
        stage.navigation.pushViewController(UIViewController(), animated: true)
        for _ in 0..<40 where stage.navigation.transitionCoordinator == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(stage.depth, 1)
        stage.pages.rootDidChange(to: "libraryAlbums")
        try await waitUntil("back at the root") { stage.depth == 0 && stage.navigation.transitionCoordinator == nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stage.depth, 0)
        XCTAssertNotNil(stage.root.viewIfLoaded?.window, "the root is on screen")
    }

    func testChangingThePathRunsAtOnceUnlessPagesOutsideItAreInTheWay() async throws {
        let stage = Stage()
        try show(stage)
        let section = try XCTUnwrap(stage.open(1).first)
        var changes: [Int] = []
        stage.pages.changePath(from: { 1 }) { changes.append(stage.depth) }
        XCTAssertEqual(changes, [1], "nothing in the way: no delay")

        stage.open(2)
        stage.pages.changePath(from: { 1 }) { changes.append(-1) }
        stage.pages.changePath(from: { 1 }) { changes.append(stage.depth) }
        XCTAssertEqual(changes, [1], "two folders are still on top")
        try await waitUntil("the path changes") { changes.count == 2 }
        XCTAssertEqual(changes, [1, 1], "only the latest request runs, with the folders gone")
        XCTAssertTrue(stage.navigation.topViewController === section, "the page in the path stays")
    }

    /// 文件夹里点开的专辑又在路径里：退掉它以后路径短了，底下的文件夹也要接着退。
    func testFoldersBeneathAPageInThePathGoToo() async throws {
        let stage = Stage()
        try show(stage)
        let section = stage.open(1)
        stage.open(2)
        let path = section + stage.open(1)
        var changedAt: Int?
        stage.pages.changePath(from: { path.filter(stage.navigation.viewControllers.contains).count }) { changedAt = stage.depth }
        try await waitUntil("the path changes") { changedAt != nil }
        XCTAssertEqual(changedAt, 1)
        XCTAssertTrue(stage.navigation.topViewController === section.first)
    }

    /// 换进来的资料库自己打开了「歌曲」，「歌曲」又接着推了文件夹：两页都是它的，谁先谁后都不退。
    func testPagesOpenedByTheNewEntryAreNotTakenForLeftovers() async throws {
        for opensFirst in [true, false] {
            for leftovers in [0, 2] {
                let detail = Stage()
                try show(detail)
                detail.open(leftovers)
                let library = NavigationStackPages(item: "library")
                var openedAt: Int?
                if !opensFirst { detail.pages.rootDidChange(to: "library") }
                library.changePath(from: { 0 }, in: detail.pages) { openedAt = detail.depth; detail.open(1) }
                if opensFirst { detail.pages.rootDidChange(to: "library") }
                try await waitUntil("the library opens its page") { openedAt != nil }
                XCTAssertEqual(openedAt, 0, "the leftovers went first")
                detail.open(1)
                try await Task.sleep(for: .milliseconds(400))
                XCTAssertEqual(detail.depth, 2, "opens first: \(opensFirst), leftovers: \(leftovers)")
                withExtendedLifetime(library) {}
            }
        }
    }

    /// 窄窗口里在搜索结果里点进去的页，拖宽以后还是搜索自己的：换成搜索时留着它，只退它上面多出来的。
    func testPagesTheNewEntryAlreadyHadOpenStay() async throws {
        let stage = Stage()
        try show(stage)
        XCTAssertFalse(stage.pages.coversRoot)
        let album = try XCTUnwrap(stage.open(1).first)
        XCTAssertTrue(stage.pages.coversRoot)
        for leftovers in [0, 2] {
            stage.open(leftovers)
            var finishedAt: Int?
            stage.pages.rootDidChange(to: "search", keeping: 1) { finishedAt = stage.depth }
            try await waitUntil("only its own page is left") { finishedAt != nil }
            XCTAssertEqual(finishedAt, 1, "leftovers: \(leftovers)")
            XCTAssertTrue(stage.navigation.topViewController === album, "leftovers: \(leftovers)")
        }
        stage.pages.rootDidChange(to: "libraryAlbums")
        try await waitUntil("another entry keeps none of them") { !stage.pages.coversRoot }
    }

    /// 点进去的文件夹还抓着原来的资料库页不放：换到「专辑」以后，资料库自己那一页也不留。
    func testAPageThatWasLeftNoLongerDecidesWhatStays() async throws {
        let detail = Stage()
        try show(detail)
        let library = NavigationStackPages(item: "library")
        library.changePath(from: { 0 }, in: detail.pages) { detail.open(1) }
        detail.open(2)
        XCTAssertEqual(detail.depth, 3)
        detail.pages.rootDidChange(to: "libraryAlbums")
        try await waitUntil("Albums shows its own page") { detail.depth == 0 }

        // 还没轮到的跳转跟着那一页一起作废。
        let page = try XCTUnwrap(detail.open(1).first)
        page.present(UIViewController(), animated: false)
        try await waitUntil("the editor is up") { detail.pages.isUnderPresentation }
        var jumped = false
        library.changePath(from: { 0 }, in: detail.pages) { jumped = true }
        detail.pages.rootDidChange(to: "libraryArtists")
        try await Task.sleep(for: .milliseconds(100))
        page.dismiss(animated: false)
        try await waitUntil("Artists shows its own page") { detail.depth == 0 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(jumped)
        withExtendedLifetime(library) {}
    }

    func testAnOpenSheetKeepsThePageUnderItUntilItIsClosed() async throws {
        let stage = Stage()
        try show(stage)
        let page = try XCTUnwrap(stage.open(1).first)
        XCTAssertFalse(stage.pages.isUnderPresentation)
        page.present(UIViewController(), animated: false)
        try await waitUntil("the editor is up") { stage.pages.isUnderPresentation }
        stage.pages.rootDidChange(to: "libraryAlbums")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(stage.depth, 1, "what is being edited stays")
        XCTAssertNotNil(page.presentedViewController)

        page.dismiss(animated: false)
        try await waitUntil("the page goes after the editor") { stage.depth == 0 }
    }

    /// 点进去的页上正写着东西：从外面跳过来也等它关掉，不管那一页在不在路径里。只停在第一页时，推进来的碍不着它，当场就换。
    func testChangingThePathWaitsForAnEditorOnAnOpenedPage() async throws {
        let stage = Stage()
        try show(stage)
        for (opened, style) in [(1, UIModalPresentationStyle.pageSheet), (1, .fullScreen), (0, .pageSheet)] {
            stage.navigation.popToRootViewController(animated: false)
            stage.open(opened)
            let page = try XCTUnwrap(stage.navigation.topViewController)
            let editor = UIViewController()
            editor.modalPresentationStyle = style
            page.present(editor, animated: false)
            try await waitUntil("the editor is up") { stage.pages.isUnderPresentation }
            var changed = false
            stage.pages.changePath(from: { opened }) { changed = true }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(changed, opened == 0, "opened: \(opened)")
            XCTAssertNotNil(page.presentedViewController)
            page.dismiss(animated: false)
            try await waitUntil("changed once the editor is closed") { changed }
        }
    }

    /// 侧栏换了一项，上面还弹着编辑页：详情栏先留着原来那一项，关掉以后才是新的那一项。
    func testTheShownEntryStaysWhileAnEditorIsOpen() async throws {
        let stage = Stage()
        try show(stage)
        XCTAssertEqual(stage.pages.itemToShow(for: "libraryFolders"), "libraryFolders")
        XCTAssertEqual(stage.pages.itemToShow(for: "librarySongs"), "librarySongs")
        XCTAssertFalse(stage.pages.holdsShownItem)

        stage.root.present(UIViewController(), animated: false)
        try await waitUntil("the editor is up") { stage.pages.isUnderPresentation }
        XCTAssertEqual(stage.pages.itemToShow(for: "librarySongs"), "librarySongs")
        XCTAssertFalse(stage.pages.holdsShownItem, "nothing else was chosen")
        XCTAssertEqual(stage.pages.itemToShow(for: "libraryAlbums"), "librarySongs")
        XCTAssertTrue(stage.pages.holdsShownItem)

        stage.root.dismiss(animated: false)
        try await waitUntil("the editor is closed") { !stage.pages.isUnderPresentation }
        XCTAssertEqual(stage.pages.itemToShow(for: "libraryAlbums"), "libraryAlbums")
        XCTAssertFalse(stage.pages.holdsShownItem)
    }

    /// 上一项点进去的页正带着动画退回去：等它走完再换路径。退到一半推进来的那一页是空白的。
    func testChangingThePathWaitsUntilThePreviousPagesHaveSlidAway() async throws {
        let stage = Stage()
        try show(stage)
        stage.open(2)
        stage.navigation.popToRootViewController(animated: true)
        XCTAssertEqual(stage.depth, 0)
        XCTAssertNotNil(stage.navigation.transitionCoordinator)
        var stillMoving: Bool?
        stage.pages.changePath(from: { 0 }) { stillMoving = stage.navigation.transitionCoordinator != nil }
        XCTAssertNil(stillMoving)
        try await waitUntil("the path changes") { stillMoving != nil }
        XCTAssertEqual(stillMoving, false)
    }

    /// 资料库一打开就停在上次那一类，第一页从没露过面：探针挨着整条栈，照样找得到它，点进去的文件夹退得掉。
    func testAStackWhoseFirstPageNeverShowedIsStillFound() async throws {
        let stage = Stage(probe: .besideStack)
        let section = try XCTUnwrap(stage.open(1).first)
        try show(stage)
        XCTAssertNil(stage.root.viewIfLoaded?.window)
        XCTAssertTrue(stage.pages.coversRoot)
        stage.open(2)
        var changedAt: Int?
        stage.pages.changePath(from: { 1 }) { changedAt = stage.depth }
        try await waitUntil("the path changes") { changedAt != nil }
        XCTAssertEqual(changedAt, 1)
        XCTAssertTrue(stage.navigation.topViewController === section)
    }

    /// 窗口拖宽、一上来就停在点进去的那一页：详情栏的根页也没露过面。探针垫在分栏外面，退的是详情栏，不是侧栏自己那一条。
    func testTheDetailColumnIsFoundFromOutsideTheSplitView() async throws {
        let stage = Stage(probe: .besideSplit)
        stage.open(2)
        try show(stage)
        XCTAssertNil(stage.root.viewIfLoaded?.window)
        XCTAssertTrue(stage.pages.coversRoot)
        var finishedAt: Int?
        stage.pages.returnToRoot(animated: false) { finishedAt = stage.depth }
        try await waitUntil("back at the first page") { finishedAt != nil }
        XCTAssertEqual(finishedAt, 0)
        XCTAssertNotNil(stage.root.viewIfLoaded?.window, "the root is on screen")
    }

    func testChoosingTheCurrentEntryReturnsToTheRootThenFinishes() async throws {
        let stage = Stage()
        try show(stage)
        stage.open(3)
        var finishedAt: Int?
        stage.pages.returnToRoot { finishedAt = stage.depth }
        try await waitUntil("finished") { finishedAt != nil }
        XCTAssertEqual(finishedAt, 0)
        XCTAssertNil(stage.navigation.transitionCoordinator)

        finishedAt = nil
        stage.pages.returnToRoot { finishedAt = stage.depth }
        try await waitUntil("already at the root") { finishedAt == 0 }
    }

    func testAPageThatIsGoneNoLongerTouchesTheStack() async throws {
        let stage = Stage()
        try show(stage)
        stage.open(2)
        var changed = false
        stage.pages.changePath(from: { 0 }) { changed = true }
        stage.probe.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(changed)
        XCTAssertEqual(stage.depth, 2, "the stack belongs to another page now")
    }

    /// 侧栏那一行的旁听：找到自己所在的单元格挂上去，换了格子跟着换，只有当前那一行会报。
    func testReselectListenerSitsOnItsCellAndReportsOnlyTheCurrentRow() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
        window.isHidden = false
        self.window = window
        let cells = [UICollectionViewListCell(), UICollectionViewListCell()]
        cells.forEach { window.addSubview($0) }
        let before = cells.map { $0.gestureRecognizers?.count ?? 0 }
        var reports = 0
        let host = UIHostingController(rootView: SidebarReselectProbe(isCurrent: false) { reports += 1 })
        cells[0].contentView.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 200, height: 44)
        window.layoutIfNeeded()
        func listeners(in view: UIView) -> [SidebarReselectProbe.ProbeView] {
            ((view as? SidebarReselectProbe.ProbeView).map { [$0] } ?? []) + view.subviews.flatMap { listeners(in: $0) }
        }
        let listener = try XCTUnwrap(listeners(in: host.view).first)
        XCTAssertTrue(listener.row === cells[0])
        XCTAssertEqual(cells[0].gestureRecognizers?.count ?? 0, before[0] + 1)
        listener.rowTapped()
        XCTAssertEqual(reports, 0, "tapping another row is choosing it, the list handles that")

        cells[1].contentView.addSubview(host.view)
        host.rootView = SidebarReselectProbe(isCurrent: true) { reports += 1 }
        host.view.setNeedsLayout()
        window.layoutIfNeeded()
        XCTAssertTrue(listener.isCurrent)
        XCTAssertTrue(listener.row === cells[1], "cells are reused for other rows")
        XCTAssertEqual(cells[0].gestureRecognizers?.count ?? 0, before[0])
        listener.rowTapped()
        XCTAssertEqual(reports, 1)

        host.view.removeFromSuperview()
        XCTAssertEqual(cells[1].gestureRecognizers?.count ?? 0, before[1])
    }
}

/// 搜索和设置：点名要去的时候看到的总是它自己的第一页；只是拖动窗口、在标签之间换来换去，点进去的页都还开着。
@MainActor
final class SearchAndSettingsEntryTests: SidebarChoiceTestCase {
    /// 窄窗口里从搜索结果点开一张专辑，拖宽成侧栏布局、再拖窄：一直停在这张专辑上，不当成上一项留下来的退掉。
    func testAPageOpenedFromSearchStaysWhenTheWindowIsResized() async throws {
        // 上次在宽窗口里停在「艺术家」，后来在窄窗口里换到了搜索。
        try showContent(item: .libraryArtists, tab: AppNavigationTab.search.rawValue, size: Self.narrow, width: .compact)
        try await waitUntil("Search is on screen") { self.rests(at: 0) }
        try await openAlbumFromResults()
        let title = shownTitle

        hosted.resize(to: Self.wide, width: .regular)
        try await waitUntil("the sidebar follows to Search") {
            self.hosted.hasSidebar && self.rests(at: 1)
                && self.defaults.string(forKey: Self.sidebarKey) == SidebarItem.search.rawValue
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(depth, 1)
        XCTAssertEqual(shownTitle, title)

        hosted.resize(to: Self.narrow, width: .compact)
        try await waitUntil("the album is still open") { !self.hosted.hasSidebar && self.rests(at: 1) }
        XCTAssertEqual(shownTitle, title)
    }

    /// 已经在搜索里、或者从别的标签过来，点名要去搜索（主屏幕快捷菜单、⌘F、播放页上的键）都看到它的第一页。
    /// 只是换到首页再换回来，点开的歌单、文件夹还开着：它们是直接的链接，不在搜索的路径里。
    func testAskingForSearchShowsItsFirstPageWhileComingBackKeepsTheOpenedPage() async throws {
        let mixtape = "Attic Mixtape"
        try showContent(item: .search, size: Self.narrow, width: .compact)
        try await waitUntil("Search is on screen") { self.rests(at: 0) }
        try await openAlbumFromResults()
        EntryDebugCommand.goToSearch.post()
        try await waitUntil("asked for again: its first page") { self.rests(at: 0) }

        try await waitUntil("its search field is open") { self.searchFieldIsOpen }
        NavigationStackDebugPage.open(mixtape, in: "search")
        try await waitUntil("the playlist opens") { self.rests(at: 1) && self.shownTitle == mixtape }
        showTab(.home)
        try await waitUntil("Home is on screen") { self.showsHome }
        showTab(.search)
        try await waitUntil("the playlist is still open") { self.rests(at: 1) && self.shownTitle == mixtape }

        showTab(.home)
        try await waitUntil("Home is on screen again") { self.showsHome }
        EntryDebugCommand.goToSearch.post()
        try await waitUntil("asked for from Home: its first page") {
            self.defaults.integer(forKey: AppTabSelection.key) == AppNavigationTab.search.rawValue && self.rests(at: 0)
        }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(depth, 0)
        XCTAssertNotEqual(shownTitle, mixtape)
        try await waitUntil("its search field is open again") { self.searchFieldIsOpen }

        // 侧栏布局里也一样。
        try await openAlbumFromResults()
        hosted.resize(to: Self.wide, width: .regular)
        try await waitUntil("the album in the sidebar layout") { self.hosted.hasSidebar && self.rests(at: 1) }
        EntryDebugCommand.goToSearch.post()
        try await waitUntil("asked for in the sidebar layout") { self.rests(at: 0) }
    }

    /// 停在设置里点进去的一页，再点名要去设置（⌘,、播放页上的键）：回到设置的第一页。
    func testAskingForSettingsReturnsToItsFirstPage() async throws {
        for (size, width) in [(Self.narrow, UIUserInterfaceSizeClass.compact), (Self.wide, .regular)] {
            try showContent(item: .settings, size: size, width: width)
            try await waitUntil("Settings is on screen") { self.rests(at: 0) }
            NavigationStackDebugPage.open("Attic Shelf", in: "settings")
            try await waitUntil("a page of it opens") { self.rests(at: 1) }
            EntryDebugCommand.goToSettings.post()
            try await waitUntil("back at its first page") { self.rests(at: 0) }
        }
    }

    private func openAlbumFromResults() async throws {
        let album = try XCTUnwrap(library.catalogAlbums().first { $0.title == "Low Tide" })
        EntryDebugCommand.openSearchResult(album).post()
        try await waitUntil("the album opens") { self.rests(at: 1) }
    }

    /// 搜索框弹好了。正弹着的那小半秒里点开的页系统不理会，人没有这么快。iOS 26 的标签栏里由系统来弹，这里不等。
    private var searchFieldIsOpen: Bool {
        let field = hosted.stack?.topViewController?.navigationItem.searchController
        if let field, field.isActive { return !field.isBeingPresented }
        if #available(iOS 27.0, *) { return false }
        if #available(iOS 26.0, *) { return true }
        return false
    }

    private var showsHome: Bool { rests(at: 0) && shownTitle == String(localized: "home_title") }

    /// 只是换到另一个标签，没有谁点名要去搜索。
    private func showTab(_ tab: AppNavigationTab) {
        defaults.set(tab.rawValue, forKey: AppTabSelection.key)
    }
}

/// 「仅一个选项时隐藏底栏」：默认不收；收起以后，设置没有摆在底栏里也还进得去。
@MainActor
final class SingleTabBarTests: XCTestCase {
    private func hides(_ tabs: AppTabConfiguration, isEnabled: Bool = true, in layout: AppNavigationRootLayout = .standardTabs) -> Bool {
        AppNavigationChromePolicy.hidesSingleTabBar(isEnabled: isEnabled, layout: layout, tabs: tabs)
    }

    func testTheBarHidesOnlyWhenTurnedOnAndOnlyForOneTab() {
        for mask in 0..<16 {
            for extra in [nil, LibrarySection.playlists] {
                for layout in [AppNavigationRootLayout.standardTabs, .standardSidebar, .minimal, .homeOnly] {
                    let tabs = layout.tabConfiguration(hiddenMask: mask, extraSection: extra)
                    let count = tabs.visibleTabs.count + (tabs.extraSection == nil ? 0 : 1)
                    XCTAssertFalse(hides(tabs, isEnabled: false, in: layout))
                    XCTAssertEqual(hides(tabs, in: layout), layout == .standardTabs && count == 1, "\(layout) \(mask)")
                }
            }
        }
    }

    func testTheBarComesBackWithASecondTab() {
        for remaining in AppNavigationTab.allCases {
            var tabs = AppTabConfiguration()
            for tab in AppNavigationTab.allCases where tab != remaining { tabs.setVisible(false, for: tab) }
            XCTAssertTrue(hides(tabs))
            XCTAssertFalse(hides(AppTabConfiguration(hiddenMask: tabs.hiddenMask, extraSection: .albums)))
            for added in AppNavigationTab.allCases where added != remaining {
                var restored = tabs
                restored.setVisible(true, for: added)
                XCTAssertFalse(hides(restored))
            }
        }
    }

    /// 顶部切换的「标题行」样式平时收起首页的导航栏，齿轮就在那条栏上。
    func testHomeKeepsTheNavigationBarThatHoldsTheSettingsButton() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let noop: @MainActor () -> Void = {}
        for hasSettingsTab in [true, false] {
            let openSettings: (@MainActor () -> Void)? = hasSettingsTab ? nil : noop
            let host = UIHostingController(rootView: NavigationStack {
                Color.clear
                    .homeNavigationTitle(titleInContent: true)
                    .minimalNavigationRoot(page: .home)
                    .homeNavigationBar(titleInContent: true)
            }.environment(\.hiddenTabSettingsAction, openSettings))
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(for: .milliseconds(500))
            let stack = try XCTUnwrap(IOSKeyboardNavigationHierarchy.firstNavigationController(in: host))
            XCTAssertEqual(stack.isNavigationBarHidden, hasSettingsTab)
        }
    }
}
#endif
