import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

/// 首页点选换面的「同向横推」与底部标签换页的「淡出淡入」：换之前截下旧页盖住正确的那一块，横滑、搜索标签不盖。
@MainActor
final class PageSwitchTransitionTests: XCTestCase {
    private var window: UIWindow?
    private weak var previousKeyWindow: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        previousKeyWindow?.makeKey()
    }

    func testTappedHomeFaceSwitchCoversTheFaceBelowTheFilterBarAndNudgesTheNewFaceIn() async throws {
        let motion = HomeFaceSwitchMotion()
        let window = try await host(ScrollView {
            VStack(spacing: 0) {
                Color.red.frame(height: 60)
                Color.blue.frame(height: 1_200).modifier(HomeFaceSwitchEntry(motion: motion, face: "music"))
            }
        })
        let before = window.subviews.count
        motion.begin(from: .music, to: .radio, spaces: [.music, .radio], swipeDirection: nil,
                     isRightToLeft: false, reduceMotion: false)
        XCTAssertTrue(motion.isCovering)
        XCTAssertEqual(window.subviews.count, before + 1)
        let cover = try XCTUnwrap(window.subviews.last)
        XCTAssertGreaterThanOrEqual(cover.frame.minY, 60, "the filter bar above the face is not covered")
        XCTAssertLessThanOrEqual(cover.frame.maxY, window.bounds.maxY)
        XCTAssertEqual(motion.takeEntry(for: "radio"), 30, "a later face enters from the trailing side")
        XCTAssertNil(motion.takeEntry(for: "radio"), "the entry is handed out once")
    }

    func testSwipesKeepTheirOwnSlideAndReducedMotionOnlyFades() async throws {
        let motion = HomeFaceSwitchMotion()
        let window = try await host(ScrollView {
            Color.blue.frame(height: 1_200).modifier(HomeFaceSwitchEntry(motion: motion, face: "radio"))
        })
        let before = window.subviews.count
        motion.begin(from: .radio, to: .music, spaces: [.music, .radio], swipeDirection: 1,
                     isRightToLeft: false, reduceMotion: false)
        XCTAssertFalse(motion.isCovering)
        XCTAssertEqual(window.subviews.count, before)
        motion.begin(from: .radio, to: .music, spaces: [.music, .radio], swipeDirection: nil,
                     isRightToLeft: false, reduceMotion: true)
        XCTAssertTrue(motion.isCovering, "reduced motion still cross-fades")
        XCTAssertNil(motion.takeEntry(for: "music"), "but the new face does not move")
    }

    func testTabSwitchCoversThePageAboveTheTabBarButNotForSearch() async throws {
        let window = try await host(TabView(selection: .constant(0)) {
            Tab("A", systemImage: "house", value: 0) { Color.red }
            Tab("B", systemImage: "books.vertical", value: 1) { Color.blue }
            Tab("S", systemImage: "magnifyingglass", value: 2) { Color.green }
        }
        .tabSwitchFadeThroughAnchor())
        let before = window.subviews.count
        TabSwitchFadeThrough.begin(from: 0, to: 2)
        XCTAssertEqual(window.subviews.count, before, "the search tab has its own system animation")
        TabSwitchFadeThrough.begin(from: 0, to: 1)
        XCTAssertEqual(window.subviews.count, before + 1)
        let cover = try XCTUnwrap(window.subviews.last)
        XCTAssertLessThan(cover.frame.maxY, window.bounds.maxY - 40, "the tab bar is not part of the cover")
    }

    private func host(_ view: some View) async throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: view)
        // 标签换页从各窗口里挑当前的那个(key window)；测试宿主自己的窗口里也有一个锚点。
        previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        window.makeKeyAndVisible()
        self.window = window
        window.rootViewController?.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        return window
    }
}
