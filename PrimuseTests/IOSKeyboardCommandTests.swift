#if os(iOS)
import PrimuseKit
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
#endif
