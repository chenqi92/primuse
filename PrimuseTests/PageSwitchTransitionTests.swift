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

    func testLeavingDuringFoldDropsPendingRootAnimationAndNextFoldSettlesOnce() async throws {
        let window = try await host(Color.clear)
        let tracker = PMScreenChangeTracker()
        tracker.window = window
        var refreshes = 0
        tracker.setRefresh { refreshes += 1 }
        func resize(_ width: CGFloat) {
            window.bounds.size.width = width
            tracker.observe(isRegularWidth: width > 600, isRegularHeight: true, revision: 0)
        }
        resize(390)
        tracker.hingeChanged(.init(status: .closed, degrees: 0))
        tracker.hingeChanged(.init(status: .fullyOpen, degrees: 180))
        resize(710)
        resize(735)
        tracker.cancelPendingSettle()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(tracker.generation, 0)
        XCTAssertEqual(refreshes, 0)

        resize(735)
        tracker.hingeChanged(.init(status: .closed, degrees: 0))
        resize(428)
        resize(390)
        for _ in 0..<100 where refreshes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(tracker.generation, 1)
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

    func testSwitchesCoalesceAndExternalSelectionWinsDuringTransition() async throws {
        let selection = AppTabSelection()
        let state = TabStorageHarness()
        let stored = Binding(get: { state.tab }, set: { state.tab = $0 })
        selection.select(0, stored: stored, afterTransition: true)
        selection.select(1, stored: stored, afterTransition: true)
        XCTAssertEqual(selection.value(stored: state.tab), 1)
        XCTAssertEqual(state.writes, [])
        selection.flush(to: stored)
        XCTAssertEqual(state.writes, [1])
        XCTAssertEqual(selection.value(stored: 3), 1, "a retained callback must not jump back to the launch tab")

        selection.select(3, stored: .constant(3), afterTransition: true)
        XCTAssertEqual(selection.pending?.source, 1)
        selection.select(0, stored: stored, afterTransition: true)
        state.tab = 3
        selection.flush(to: stored)
        XCTAssertEqual(selection.value(stored: state.tab), 3)
        XCTAssertEqual(state.writes, [1, 3])
        selection.select(2, stored: stored)
        XCTAssertEqual(state.writes, [1, 3, 2])
    }

    private final class TabStorageHarness {
        var tab = 3 { didSet { writes.append(tab) } }
        var writes: [Int] = []
    }

    func testRapidTabReturnsCancelOnlyReappearingThumbnailsAndBoundRetention() {
        let queue = TabThumbnailRelease()
        let owners = (0..<49).map { _ in NSObject() }
        let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 36, height: 36)).image { _ in }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 900), format: format).image { _ in }
        var released: Set<Int> = []
        XCTAssertFalse(queue.postpone(owners[0], image: thumbnail) { XCTFail("ordinary scrolling") })
        queue.begin()
        XCTAssertFalse(queue.postpone(owners[0], image: cover) { XCTFail("full-size cover") })
        for index in 0..<48 {
            XCTAssertTrue(queue.postpone(owners[index], image: thumbnail) { released.insert(index) })
        }
        XCTAssertFalse(queue.postpone(owners[48], image: thumbnail) { XCTFail("over capacity") })
        queue.cancel(owners[7])
        queue.begin()
        XCTAssertTrue(queue.postpone(owners[48], image: thumbnail) { released.insert(48) })
        XCTAssertTrue(released.isEmpty)
        queue.flush()
        XCTAssertEqual(released, Set(0..<49).subtracting([7]))
        XCTAssertFalse(queue.postpone(owners[7], image: thumbnail) { XCTFail("transition ended") })
    }

    func testReturningToHeroReclaimsItsBitmapBudgetWithoutReleasingTheVisibleCard() throws {
        let queue = TabThumbnailRelease()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let card = UIGraphicsImageRenderer(size: CGSize(width: 768, height: 768), format: format).image { _ in }
        let bitmap = try XCTUnwrap(card.cgImage)
        let capacity = 12 * 1024 * 1024 / (bitmap.bytesPerRow * bitmap.height)
        let owners = (0...capacity).map { _ in NSObject() }
        queue.begin()
        var released: [Int] = []
        for i in owners.indices {
            XCTAssertEqual(queue.postpone(owners[i], image: card) { released.append(i) }, i < capacity)
        }
        queue.cancel(owners[0])
        queue.begin()
        XCTAssertTrue(queue.postpone(owners[capacity], image: card) { released.append(capacity) })
        queue.flush()
        XCTAssertEqual(released.sorted(), Array(1...capacity))
        queue.begin()
        XCTAssertTrue(queue.postpone(owners[0], image: card) {})
        queue.flush()
    }

    func testThumbnailReturningDuringFlushCancelsItsPendingRelease() {
        let queue = TabThumbnailRelease()
        let owners = [NSObject(), NSObject()]
        let image = UIGraphicsImageRenderer(size: CGSize(width: 36, height: 36)).image { _ in }
        var released: [Int] = []
        queue.begin()
        for i in owners.indices {
            XCTAssertTrue(queue.postpone(owners[i], image: image) {
                released.append(i)
                queue.cancel(owners[1 - i])
            })
        }
        queue.flush()
        queue.flush()
        XCTAssertEqual(released.count, 1)
    }

    func testThumbnailFlushDefersReplacementsAndNewOwnersUntilNextBatch() {
        let queue = TabThumbnailRelease()
        let owners = (0..<4).map { _ in NSObject() }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 36, height: 36)).image { _ in }
        var original: [Int] = []
        var next: [Int] = []
        queue.begin()
        for i in 0..<2 {
            XCTAssertTrue(queue.postpone(owners[i], image: image) {
                original.append(i)
                guard original.count == 1 else { return }
                queue.begin()
                // 不依赖字典顺序：替换尚未执行的项、重新登记当前项、再加入新封面。
                for j in [1 - i, i, 2] {
                    XCTAssertTrue(queue.postpone(owners[j], image: image) { next.append(j) })
                }
                queue.flush()
            })
        }
        queue.flush()
        XCTAssertEqual(original.count, 1)
        XCTAssertTrue(next.isEmpty)
        XCTAssertTrue(queue.postpone(owners[3], image: image) { next.append(3) })
        queue.flush()
        queue.flush()
        XCTAssertEqual(original.count, 1)
        XCTAssertEqual(next.sorted(), [0, 1, 2, 3])
    }

    func testThumbnailFlushSharesCountAndByteLimitsWithNextBatch() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        for side: CGFloat in [36, 768] {
            let queue = TabThumbnailRelease()
            let size = CGSize(width: side, height: side)
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in }
            let bitmap = try XCTUnwrap(image.cgImage)
            let limit = min(48, 12 * 1024 * 1024 / (bitmap.bytesPerRow * bitmap.height))
            let owners = (0..<(limit + 2)).map { _ in NSObject() }
            var released = 0
            var next = 0
            queue.begin()
            for i in 0..<limit {
                XCTAssertTrue(queue.postpone(owners[i], image: image) {
                    released += 1
                    guard released == 1 else { return }
                    queue.begin()
                    XCTAssertTrue(queue.postpone(owners[limit], image: image) { next += 1 })
                    XCTAssertFalse(queue.postpone(owners[limit + 1], image: image) { XCTFail("over capacity") })
                    queue.cancel(owners[(i + 1) % limit])
                    XCTAssertTrue(queue.postpone(owners[limit + 1], image: image) { next += 1 })
                })
            }
            queue.flush()
            XCTAssertEqual(released, limit - 1)
            XCTAssertEqual(next, 0)
            queue.flush()
            XCTAssertEqual(next, 2)
        }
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
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(cover.superview, "a rejected selection must not leave a snapshot in the window")
    }

    func testTabEntryWaitsForSelectionAndReleasesInterruptedCover() async throws {
        let window = try await host(Color.clear)
        let tabs = UITabBarController()
        let first = UIViewController(), second = UIViewController()
        first.view.backgroundColor = .red
        second.view.backgroundColor = .blue
        tabs.viewControllers = [first, second]
        window.rootViewController = tabs
        tabs.view.layoutIfNeeded()
        TabSwitchFadeThrough.attach(tabs.view)
        try await Task.sleep(for: .milliseconds(100))

        TabSwitchFadeThrough.begin(from: 0, to: 1)
        let cancelled = try XCTUnwrap(window.subviews.last)
        TabSwitchFadeThrough.begin(from: 1, to: 2)
        XCTAssertNil(cancelled.superview)

        TabSwitchFadeThrough.begin(from: 0, to: 1)
        let cover = try XCTUnwrap(window.subviews.last)
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(cover.alpha, 1, "the old page stays covered until the controller has switched")
        UIView.performWithoutAnimation { tabs.selectedIndex = 1 }
        try await Task.sleep(for: .milliseconds(55))
        XCTAssertEqual(cover.alpha, 0)
        XCTAssertTrue(second.view.layer.animationKeys()?.contains("opacity") == true)
        try await Task.sleep(for: .milliseconds(470))
        XCTAssertNil(cover.superview)
        XCTAssertEqual(second.view.alpha, 1)
        XCTAssertEqual(second.view.transform, .identity)
    }

    func testDuoLibraryKeepsSectionsInVerticalRailAndFallsBackToTitleMenuWhenTight() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.contains("Duo") == true
                || (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.bounds.width == 466),
            "Requires the iPhone Duo vertical bar simulator"
        )
        let harness = DuoRailHarnessModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = scene.screen.bounds
        previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        window.rootViewController = UIHostingController(rootView: DuoRailHarnessView(model: harness))
        window.makeKeyAndVisible()
        self.window = window
        defer {
            InterfaceOrientationLock.debugRequest(named: "portrait")
            AccessibilityTreeForTests.tearDown(window)
        }

        // 1. Hub in outer portrait (466×678): vertical rail span measured, no title menu on Hub.
        try await Task.sleep(for: .milliseconds(700))
        window.layoutIfNeeded()
        let hubSpan = try XCTUnwrap(LibrarySectionRailState.shared.span(for: nil), "Hub vertical rail span must be measured")
        XCTAssertGreaterThan(hubSpan.height, 150)

        // 2. Push Playlists section (< + ⋯ in vertical bar): vertical rail fits, title dropdown stays nil.
        harness.path = [.playlists]
        for _ in 0..<25 where LibrarySectionRailState.shared.span(for: .playlists) == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        window.layoutIfNeeded()
        let playlistsSpan = try XCTUnwrap(
            LibrarySectionRailState.shared.span(for: .playlists),
            "Pushed section page must measure vertical rail span"
        )
        XCTAssertFalse(LibrarySectionRailState.shared.doesNotFit(.playlists, itemCount: harness.sections.count))
        let nav = try XCTUnwrap(topNavigationController(in: window.rootViewController))
        XCTAssertNil(nav.topViewController?.navigationItem.titleMenuProvider,
                     "Title dropdown must stay off while vertical rail fits")

        // 3. Full-screen SwiftUI overlay above TabView (like NowPlaying / PlayerTouchShield) must be classified
        //    as covered and never overwrite the committed span with .unavailable.
        harness.showsFullScreenOverlay = true
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertEqual(LibrarySectionRailState.shared.span(for: .playlists), playlistsSpan,
                       "Same-window full-screen overlay must not poison the vertical rail span")
        harness.showsFullScreenOverlay = false
        try await Task.sleep(for: .milliseconds(400))

        // 4. Outer landscape (678×466): vertical bar (< + ⋯ + TabBar + Search) leaves <62pt, so vertical rail hides
        //    cleanly and the top-left inline title installs the native pull-down section menu (zero top bar).
        InterfaceOrientationLock.debugRequest(named: "landscape")
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        for _ in 0..<25 where !LibrarySectionRailState.shared.doesNotFit(.playlists, itemCount: harness.sections.count) {
            try await Task.sleep(for: .milliseconds(100))
        }
        window.layoutIfNeeded()
        XCTAssertTrue(LibrarySectionRailState.shared.doesNotFit(.playlists, itemCount: harness.sections.count),
                      "466pt outer landscape with < and ⋯ should exceed vertical rail capacity")
        let topPage = try XCTUnwrap(nav.topViewController)
        let provider = try XCTUnwrap(topPage.navigationItem.titleMenuProvider,
                                     "Top-left title must offer a pull-down section menu when vertical rail cannot fit")
        let menu = try XCTUnwrap(provider([]))
        let actions = menu.children.compactMap { $0 as? UIAction }
        XCTAssertEqual(actions.count, harness.sections.count)
        XCTAssertEqual(actions.first { $0.state == .on }?.accessibilityIdentifier, "library.titleSectionMenu.playlists")

        let landscapeShot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        })
        landscapeShot.name = "Duo outer landscape title menu"
        landscapeShot.lifetime = .keepAlways
        add(landscapeShot)

        // Selecting another section from the title menu switches in-place and updates the active checkmark.
        let artistsAction = try XCTUnwrap(actions.first { $0.accessibilityIdentifier == "library.titleSectionMenu.artists" })
        artistsAction.performWithSender(nil, target: nil)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(harness.path, [.artists])
        let switchedMenu = try XCTUnwrap(topPage.navigationItem.titleMenuProvider?([]))
        let switchedActions = switchedMenu.children.compactMap { $0 as? UIAction }
        XCTAssertEqual(switchedActions.first { $0.state == .on }?.accessibilityIdentifier, "library.titleSectionMenu.artists")

        // 5. Rotate back to portrait: vertical rail fits again and title dropdown detaches without rebuilding page.
        InterfaceOrientationLock.debugRequest(named: "portrait")
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
        for _ in 0..<25 where LibrarySectionRailState.shared.doesNotFit(.artists, itemCount: harness.sections.count) {
            try await Task.sleep(for: .milliseconds(100))
        }
        window.layoutIfNeeded()
        XCTAssertFalse(LibrarySectionRailState.shared.doesNotFit(.artists, itemCount: harness.sections.count))
        XCTAssertNil(nav.topViewController?.navigationItem.titleMenuProvider)
    }

    private func topNavigationController(in controller: UIViewController?) -> UINavigationController? {
        guard let controller else { return nil }
        if let tab = controller as? UITabBarController {
            return topNavigationController(in: tab.selectedViewController)
        }
        if let nav = controller as? UINavigationController { return nav }
        for child in controller.children {
            if let nav = topNavigationController(in: child) { return nav }
        }
        return nil
    }

    private func findElement(in root: NSObject, identifier: String) -> NSObject? {
        allAccessibilityObjects(in: root).first {
            $0.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                && ($0.value(forKey: "accessibilityIdentifier") as? String) == identifier
        }
    }

    private func findIdentifiers(in root: NSObject, prefix: String) -> [String] {
        allAccessibilityObjects(in: root).compactMap { object -> String? in
            guard object.responds(to: NSSelectorFromString("accessibilityIdentifier")),
                  let id = object.value(forKey: "accessibilityIdentifier") as? String,
                  id.hasPrefix(prefix) else { return nil }
            return id
        }
    }

    private func allAccessibilityObjects(in root: NSObject) -> [NSObject] {
        var result: [NSObject] = []
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: NSObject) {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return }
            result.append(object)
            let count = object.accessibilityElementCount()
            if count > 0, count < 500 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject { visit(child) }
                }
            }
            if let view = object as? UIView {
                for subview in view.subviews { visit(subview) }
            }
        }
        visit(root)
        return result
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

@MainActor
@Observable
private final class DuoRailHarnessModel {
    var path: [LibrarySection] = []
    var showsFullScreenOverlay = false
    let sections: [LibrarySection] = [.songs, .albums, .artists, .genres, .releaseDate, .playlists]
}

private struct DuoRailHarnessView: View {
    @Bindable var model: DuoRailHarnessModel
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge

    var body: some View {
        ZStack {
            TabView(selection: .constant(1)) {
                Tab("Home", systemImage: "house", value: 0) { Color.clear }
                Tab("Library", systemImage: "books.vertical", value: 1) { libraryStack }
                Tab("Settings", systemImage: "gearshape", value: 2) { Color.clear }
                Tab("Search", systemImage: "magnifyingglass", value: 3, role: .search) { Color.clear }
            }
            if model.showsFullScreenOverlay {
                Color.black.ignoresSafeArea().contentShape(Rectangle())
            }
        }
    }

    private var libraryStack: some View {
        NavigationStack(path: $model.path) {
            List(model.sections) { section in Text(section.localizedTitle) }
                .overlay {
                    if let edge = verticalBarEdge {
                        LibrarySectionRail(sections: model.sections, selection: nil, edge: edge) { next in
                            model.path = [next]
                        }
                    }
                }
                .navigationTitle("library_title")
                .toolbarTitleDisplayMode(.inlineLarge)
                .navigationDestination(for: LibrarySection.self) { section in
                    List(0..<12, id: \.self) { row in Text("\(section.localizedTitle) \(row)") }
                        .overlay {
                            if let edge = verticalBarEdge {
                                LibrarySectionRail(sections: model.sections, selection: section, edge: edge) { next in
                                    var tx = Transaction(animation: nil)
                                    tx.disablesAnimations = true
                                    withTransaction(tx) { model.path = [next] }
                                }
                            }
                        }
                        .navigationTitle(section.title)
                        .toolbarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button {} label: { Image(systemName: "ellipsis") }
                            }
                        }
                }
        }
    }
}
