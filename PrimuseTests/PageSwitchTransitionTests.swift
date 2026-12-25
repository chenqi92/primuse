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

    func testGlassMiniPlayerLeavesAccessibilityTreeWhileCoveredAndReturnsInPlace() async throws {
        guard #available(iOS 26.1, *) else { throw XCTSkip("Requires a system bottom accessory") }
        try await checkMiniPlayerCoverage(legacy: false)
    }

    func testLegacyMiniPlayerLeavesAccessibilityTreeWhileCoveredAndReturnsInPlace() async throws {
        try await checkMiniPlayerCoverage(legacy: true)
    }

    func testMiniPlayerLookupRequiresTheSongButtonInAnExplicitAccessibilityList() {
        final class HostedButtons: UIView {
            override func accessibilityElementCount() -> Int { 6 }
            override func accessibilityElement(at index: Int) -> Any? {
                guard (0..<accessibilityElementCount()).contains(index) else { return nil }
                let button = UIAccessibilityElement(accessibilityContainer: self)
                button.accessibilityLabel = index == 5 ? "正在播放: Paper Lantern: Fixture" : "播放"
                button.accessibilityTraits = .button
                return button
            }
        }
        let container = UIView()
        let title = "Paper Lantern"
        let text = UIAccessibilityElement(accessibilityContainer: container)
        text.accessibilityLabel = title
        container.accessibilityElements = [text, HostedButtons()]
        XCTAssertEqual(miniPlayerProbe(in: container, title: title).button?.accessibilityLabel, "正在播放: Paper Lantern: Fixture")
        XCTAssertNil(miniPlayerProbe(in: container, title: "Other Song").button)
        container.accessibilityElements = [text]
        XCTAssertNil(miniPlayerProbe(in: container, title: title).button)
    }

    private func miniPlayerProbe(in root: NSObject, title: String, includeAutomation: Bool = false)
        -> (button: NSObject?, details: String) {
        // 按索引临时生成的元素可能复用前一项的地址。只在本次遍历期间保留对象，下一帧重新取树。
        var seen = [ObjectIdentifier: NSObject]()
        var samples = [String]()
        func visit(_ node: NSObject) -> NSObject? {
            guard seen.updateValue(node, forKey: ObjectIdentifier(node)) == nil else { return nil }
            let button = node.accessibilityTraits.contains(.button)
            let label = node.accessibilityLabel ?? ""
            if includeAutomation, samples.count < 12, samples.count < 4 || button || !label.isEmpty || !(node is UIView) {
                let kind = String(describing: type(of: node)).prefix(48)
                samples.append("\(kind) button=\(button) label=\(label.prefix(80)) value=\((node.accessibilityValue ?? "").prefix(48))")
            }
            if button && label.contains(title) { return node }
            let count = node.accessibilityElementCount()
            if (1..<2_000).contains(count) {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject, let hit = visit(child) { return hit }
                }
            }
            for case let child as NSObject in node.accessibilityElements ?? [] {
                if let hit = visit(child) { return hit }
            }
            for case let child as NSObject in includeAutomation ? (node.automationElements ?? []) : [] {
                if let hit = visit(child) { return hit }
            }
            for child in (node as? UIView)?.subviews ?? [] where !child.isHidden {
                if let hit = visit(child) { return hit }
            }
            return nil
        }
        let match = visit(root)
        return (match, "nodes=\(seen.count) \(samples)")
    }

    private func checkMiniPlayerCoverage(legacy: Bool) async throws {
        struct Cover: View {
            @Binding var interactive: Bool
            let motion: PlayerOverlayMotion

            var body: some View {
                GeometryReader { geometry in
                    PlayerRenderHost(content: Color.indigo, motion: motion, capsule: motion.capsule,
                                     containerSize: geometry.size, isShowing: interactive, isInteractive: interactive,
                                     coversUnderlyingContent: interactive)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
                .ignoresSafeArea()
                .background { PlayerTouchShield(isBlocking: interactive).ignoresSafeArea() }
            }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let library = makePlaylistFixtureLibrary(at: folder, searchIndexDefaults: defaults)
        let player = AudioPlayerService(library: library, playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                        playbackSessionStore: PlaybackSessionStore(url: folder.appendingPathComponent("session.json")),
                                        activateAudioSession: { _ in XCTFail("Unexpected playback") })
        let song = Song(id: suite, title: "Paper Lantern", artistName: "Fixture",
                        duration: 180, fileFormat: .flac, filePath: "", sourceID: "fixture")
        player.currentSong = song
        @Bindable var state = MiniPlayerCoverageState()
        let covered = $state.covered
        let motion = PlayerOverlayMotion()
        let tabs = TabView {
            Tab("Home", systemImage: "house") { Color.white }
            Tab("Library", systemImage: "music.note.list") { Color.white }
        }
        let root = ZStack(alignment: .bottom) {
            if #available(iOS 26.1, *), !legacy {
                tabs.tabViewBottomAccessory(isEnabled: true) {
                    NowPlayingAccessory(onTap: {}, isPlayerCovering: covered)
                }
            } else {
                tabs
                ZStack(alignment: .bottom) {
                    LegacyNowPlayingAccessory(onTap: {}, forcesLegacyStrip: true, isPlayerCovering: covered)
                        .padding(.bottom, 49)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .zIndex(1)
            }
            Cover(interactive: $state.interactive, motion: motion).zIndex(2)
        }
        .environment(player).environment(library).environment(AppServices.shared.sourceManager)
        .environment(\.accessibilityEnabled, true)
        .defaultAppStorage(defaults)
        previousKeyWindow = scene.keyWindow
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        let host = UIHostingController(rootView: root)
        self.window = window
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            motion.stop()
            AccessibilityTreeForTests.tearDown(window)
            player.currentSong = nil
        }
        func mini() -> NSObject? { miniPlayerProbe(in: window, title: song.title).button }
        func stageView() -> PlayerOverlayMorphStageView? {
            host.children.compactMap { $0.viewIfLoaded as? PlayerOverlayMorphStageView }.first
        }
        func status(_ phase: String) -> String {
            let bar = NowPlayingCapsuleGeometry.shared.placement(in: window)?.bar
            let strip = bar.flatMap { LegacyStripSurface.resting(in: window, at: $0) }
            let probe = miniPlayerProbe(in: strip?.foreground ?? window, title: song.title, includeAutomation: true)
            let layer = stageView().map { "modal=\($0.accessibilityViewIsModal) interactive=\($0.isUserInteractionEnabled)" }
            let content = strip.map {
                "bounds=\($0.content.bounds) hidden=\($0.foreground.isHidden) axHidden=\($0.content.accessibilityElementsHidden)"
                    + " elements=\($0.content.accessibilityElements?.count ?? 0) automation=\($0.content.automationElements?.count ?? 0)"
            }
            return "\(legacy ? "legacy" : "glass") \(phase) song=\(player.currentSong?.id == suite)"
                + " title=\(player.currentSong?.title ?? "nil") locale=\(Locale.current.identifier) prefix=\(String(localized: "now_playing"))"
                + " covered=\(state.covered) interactive=\(state.interactive) stage=[\(layer ?? "missing")]"
                + " bar=\(String(describing: bar)) strip=[\(content ?? "none")] \(probe.details)"
                + " buttonFrame=\(String(describing: mini()?.accessibilityFrame)) automationMatch=\(probe.button != nil)"
        }
        func waitUntil(_ phase: String, line: UInt = #line, _ ready: () -> Bool) async throws -> Bool {
            for _ in 0..<100 {
                window.layoutIfNeeded()
                if ready() { return true }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail(status(phase), line: line)
            return false
        }
        guard try await waitUntil("initial", {
            mini()?.accessibilityFrame.isEmpty == false && NowPlayingCapsuleGeometry.shared.placement(in: window) != nil
        }) else { return }
        let stage = try XCTUnwrap(stageView(), status("initial"))
        let frame = try XCTUnwrap(mini()?.accessibilityFrame, status("initial"))
        XCTAssertFalse(frame.isEmpty)
        let point = window.convert(CGPoint(x: frame.midX, y: frame.midY), from: window.screen.coordinateSpace)
        let originalHit = try XCTUnwrap(window.hitTest(point, with: nil), status("initial hit"))
        let placement = try XCTUnwrap(NowPlayingCapsuleGeometry.shared.placement(in: window), status("initial placement"))
        if legacy {
            let strip = try XCTUnwrap(LegacyStripSurface.resting(in: window, at: placement.bar), status("initial strip"))
            XCTAssertTrue(originalHit === strip || originalHit.isDescendant(of: strip), status("initial hit"))
        }
        motion.capsule = placement.bar
        for cycle in 1...2 {
            state.interactive = true
            state.covered = true
            motion.setProgress(1)
            guard try await waitUntil("open \(cycle)", { stage.accessibilityViewIsModal && mini() == nil }) else { return }
            XCTAssertTrue(stage.accessibilityViewIsModal)
            XCTAssertEqual(player.currentSong?.title, song.title, status("covered song \(cycle)"))
            XCTAssertNil(mini())
            let target = try XCTUnwrap(window.hitTest(point, with: nil), status("open hit \(cycle)"))
            XCTAssertTrue(target === stage || target.isDescendant(of: stage), status("open hit \(cycle)"))
            XCTAssertNotNil(NowPlayingCapsuleGeometry.shared.placement(in: window))
            // 收起时舞台先放行触摸，落定才解除下层覆盖。排除仅靠舞台的模态标记隐藏按钮。
            state.interactive = false
            motion.setProgress(0)
            guard try await waitUntil("dismiss \(cycle)", {
                !stage.accessibilityViewIsModal && !stage.isUserInteractionEnabled
            }) else { return }
            XCTAssertFalse(stage.accessibilityViewIsModal)
            XCTAssertTrue(window.hitTest(point, with: nil) === originalHit, status("dismiss hit \(cycle)"))
            XCTAssertNil(mini(), status("before landing \(cycle)"))
            state.covered = false
            guard try await waitUntil("land \(cycle)", { mini()?.accessibilityFrame.isEmpty == false }) else { return }
            let restored = try XCTUnwrap(mini()?.accessibilityFrame, status("land \(cycle)"))
            XCTAssertEqual(restored.midY, frame.midY, accuracy: 1)
            XCTAssertEqual(restored.midX, frame.midX, accuracy: 1)
        }
    }

    func testTabSwitchWithoutSnapshotStillReservesTheAnimationWindow() {
        let monitor = UserScrollActivityMonitor.shared
        let start = Date()
        TabSwitchFadeThrough.begin(from: 0, to: 2)
        let activity = monitor.activity()
        XCTAssertFalse(LibraryPublishTimingPolicy.isSettled(activity, now: start))
        XCTAssertGreaterThanOrEqual(activity.lastActivityAt ?? .distantPast,
                                    start.addingTimeInterval(TabSwitchTransitionPolicy.fadeInDuration))
    }

    func testFirstDepartureCancelsOnlyTheVisibleHomeScanBeforeTheNextPageAppears() {
        let first = HomeRefreshCoordinator()
        let other = HomeRefreshCoordinator()
        let scan = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        first.libraryHighlightsTask = scan
        let otherScan = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        other.libraryHighlightsTask = otherScan
        defer { other.cancelAll() }
        TabSwitchFadeThrough.begin(from: 0, to: 0, home: first)
        XCTAssertFalse(scan.isCancelled)
        TabSwitchFadeThrough.begin(from: 0, to: 3, home: first)
        XCTAssertTrue(scan.isCancelled)
        XCTAssertFalse(otherScan.isCancelled)
    }

    func testTabSwitchCoversThePageAboveTheTabBarButNotForSearch() async throws {
        let window = try await host(TabView(selection: .constant(0)) {
            Tab("A", systemImage: "house", value: 0) { Color.red }
            Tab("B", systemImage: "books.vertical", value: 1) { Color.blue }
            Tab("S", systemImage: "magnifyingglass", value: 2) { Color.green }
        }
        .tabSwitchFadeThroughAnchor())
        let bar = try XCTUnwrap(allAccessibilityObjects(in: window).compactMap { $0 as? UITabBar }.first)
        let barFrame = bar.convert(bar.bounds, to: window)
        XCTAssertFalse(barFrame.isEmpty)
        let before = window.subviews.count
        TabSwitchFadeThrough.begin(from: 0, to: 2)
        XCTAssertEqual(window.subviews.count, before, "the search tab has its own system animation")
        TabSwitchFadeThrough.begin(from: 0, to: 1)
        XCTAssertEqual(window.subviews.count, before + 1)
        let cover = try XCTUnwrap(window.subviews.last)
        XCTAssertTrue(cover.frame.intersection(barFrame).isEmpty, "the cover must leave the bottom or side bar visible")
        XCTAssertTrue(cover.frame.contains(CGPoint(x: window.bounds.midX, y: window.bounds.midY)))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(cover.superview, "a rejected selection must not leave a snapshot in the window")
    }

    func testTabEntryLeavesPageGeometryAloneWhenReducedMotionInterruptsIt() async throws {
        let window = try await host(Color.clear)
        let page = UIView(frame: window.bounds)
        window.addSubview(page)
        page.transform = CGAffineTransform(translationX: 4, y: 2)
        let original = page.transform
        TabSwitchFadeThrough.animateEntry(page, reduceMotion: false)
        XCTAssertEqual(page.transform, original)
        func hasScale() -> Bool {
            (page.layer.animationKeys() ?? []).contains {
                (page.layer.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath == "transform.scale"
            }
        }
        XCTAssertTrue(hasScale())
        TabSwitchFadeThrough.animateEntry(page, reduceMotion: true)
        XCTAssertFalse(hasScale())
        XCTAssertEqual(page.transform, original)
        XCTAssertEqual(page.alpha, 1)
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
        XCTAssertTrue(second.view.layer.animationKeys()?.contains {
            (second.view.layer.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath == "opacity"
        } == true)
        try await Task.sleep(for: .milliseconds(470))
        XCTAssertNil(cover.superview)
        XCTAssertEqual(second.view.alpha, 1)
        XCTAssertEqual(second.view.transform, .identity)
    }

    func testSettingsRootKeepsCatalogOrderAndFiltersBeforeCreatingRows() {
        for showsIntelligence in [true, false] {
            let groups = SettingsView.RootSection.visible(showsIntelligence: showsIntelligence)
            let pages = groups.flatMap(\.pages)
            XCTAssertEqual(groups.map(\.id), SettingsCategory.allCases.filter { $0 != .about })
            XCTAssertEqual(pages.filter { $0.category == .library }, [.sources, .scraping, .artists, .duplicates, .deleted, .storage])
            XCTAssertEqual(pages.contains(.intelligence), showsIntelligence)
            XCTAssertTrue(pages.contains(.domains))
            XCTAssertFalse(pages.contains(.appleTV))
            XCTAssertEqual(pages.count, Set(pages).count)
        }
    }

    func testPrewarmedSettingsRowsRemainThePrefixOfBothLiveMenus() {
        let warm = SettingsView.RootSection.firstScreen
        XCTAssertEqual(warm.map(\.id), [.library, .playback])
        XCTAssertFalse(warm.flatMap(\.pages).isEmpty)
        for intelligence in [true, false] {
            let live = SettingsView.RootSection.visible(showsIntelligence: intelligence)
            XCTAssertEqual(warm.map(\.id), live.prefix(warm.count).map(\.id))
            XCTAssertEqual(warm.map(\.pages), live.prefix(warm.count).map(\.pages))
            XCTAssertTrue(live.dropFirst(warm.count).contains { $0.pages.contains(.domains) })
            XCTAssertLessThan(warm.flatMap(\.pages).count, live.flatMap(\.pages).count)
        }
    }

    func testSettingsPrewarmRequiresFreshIdleTimeAfterLongFramesAndSwipes() async {
        var idle = SettingsTabIdleWindow()
        for elapsed in [225, 404, 792] {
            for _ in 0..<4 { XCTAssertFalse(idle.record(elapsed: .milliseconds(64), settled: true)) }
            XCTAssertFalse(idle.record(elapsed: .milliseconds(elapsed), settled: true))
        }
        for _ in 0..<4 { XCTAssertFalse(idle.record(elapsed: .milliseconds(60), settled: true)) }
        XCTAssertFalse(idle.record(elapsed: .milliseconds(60), settled: false))
        for _ in 0..<4 { XCTAssertFalse(idle.record(elapsed: .milliseconds(61), settled: true)) }
        XCTAssertTrue(idle.record(elapsed: .milliseconds(63), settled: true))
        let expired = await SettingsTabIdleWindow.wait(until: .now)
        XCTAssertFalse(expired)
    }

    func testLeavingHomeWhileWaitingForIdleDiscardsOnlyTheOldVisit() async throws {
        let home = HomeRefreshCoordinator()
        let monitor = UserScrollActivityMonitor.shared
        monitor.recordInteraction()
        var refreshed: [String] = []
        let previous = Task { @MainActor in
            if await home.waitForRefresh(after: .zero) { refreshed.append("old") }
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(refreshed.isEmpty)
        TabSwitchFadeThrough.begin(from: 0, to: 3, home: home)
        let current = Task { @MainActor in
            if await home.waitForRefresh(after: .zero) { refreshed.append("current") }
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(refreshed.isEmpty)
        await previous.value
        await current.value
        XCTAssertEqual(refreshed, ["current"])
    }

    func testSelectionDuringSettingsPrewarmKeepsTheUsersPageAttached() async throws {
        let selection = AppTabSelection()
        let probe = SettingsLayoutProbe()
        let window = try await host(TabSelectionHost {
            TabView(selection: Binding(get: { selection.value(stored: 0) },
                                       set: { selection.select($0, stored: .constant(0), afterTransition: true) })) {
                Tab("Home", systemImage: "house", value: 0) { Text("Home") }
                Tab(String(localized: "settings_title"), systemImage: "gearshape", value: 3) {
                    SettingsListHarness(probe: probe)
                        .modifier(SettingsTabActivation(selection: selection, stored: 0))
                }
            }
        })
        var waits = 0
        let before = window.subviews
        let prepared = await TabSwitchFadeThrough.prepareSettings(in: window) {
            waits += 1
            if waits == 2 {
                XCTAssertEqual(window.subviews, before)
                XCTAssertEqual(probe.actions, 0)
                selection.select(3, stored: .constant(0), afterTransition: true)
                for _ in 0..<50 where probe.actions == 0 || probe.list?.window !== window { try? await Task.sleep(for: .milliseconds(20)) }
            }
            return true
        }
        XCTAssertEqual(waits, 2)
        XCTAssertFalse(prepared)
        XCTAssertEqual(probe.actions, 1)
        XCTAssertTrue(probe.list?.window === window)
        XCTAssertEqual(selection.value(stored: 0), 3)
    }

    func testSettingsLayoutReusesTheRealListAndDefersActionsUntilSelected() async throws {
        let model = TabStorageHarness()
        model.tab = 0
        let stored = Binding(get: { model.tab }, set: { model.tab = $0 })
        let selection = AppTabSelection()
        let probe = SettingsLayoutProbe()
        let window = try await host(TabSelectionHost {
            TabView(selection: Binding(get: { selection.value(stored: model.tab) },
                                       set: { selection.select($0, stored: stored, afterTransition: true) })) {
                Tab("Home", systemImage: "house", value: 0) { Text("Home") }
                Tab(String(localized: "settings_title"), systemImage: "gearshape", value: 3) {
                    SettingsListHarness(probe: probe)
                        .modifier(SettingsTabActivation(selection: selection, stored: model.tab))
                }
            }
        })
        let before = window.subviews
        let prepared = await TabSwitchFadeThrough.prepareSettings(in: window) { true }
        XCTAssertTrue(prepared)
        let view = try XCTUnwrap(probe.list)
        XCTAssertNil(view.window)
        XCTAssertEqual(window.subviews, before)
        XCTAssertEqual(probe.actions, 0)
        XCTAssertEqual(selection.value(stored: model.tab), 0)
        selection.select(3, stored: stored, afterTransition: true)
        for _ in 0..<50 where probe.actions == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(probe.actions, 1)
        XCTAssertTrue(view.window === window)
        let alreadySelected = await TabSwitchFadeThrough.prepareSettings(in: window) { true }
        XCTAssertFalse(alreadySelected)
        TabSwitchFadeThrough.attach(view)
        let selected = window.subviews
        TabSwitchFadeThrough.begin(from: 0, to: 3)
        XCTAssertEqual(window.subviews, selected, "A completed native swipe must not snapshot the destination")
    }

    private final class SettingsLayoutProbe {
        weak var list: UIView?
        var actions = 0
    }

    private struct SettingsListHarness: View {
        let probe: SettingsLayoutProbe
        @Environment(\.isSettingsPrewarm) private var preparing

        var body: some View {
            NavigationStack {
                List(0..<20) { Text("Row \($0)") }
                    .background { PageSwitchAnchor { probe.list = $0 } }
                    .searchable(text: .constant(""), placement: .navigationBarDrawer(displayMode: .always))
                    .onChange(of: preparing, initial: true) { _, idle in
                        if !idle { probe.actions += 1 }
                    }
            }
        }
    }

    func testContinuousTabSwitchesResumeRecommendationsOnlyAfterTheLastInteraction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: ListeningIntentService.aiCurationKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = makePlaylistFixtureLibrary(at: root)
        await library.whenReady()
        library.addSongs((0..<8).map { index in
            Song(id: "track-\(index)", title: "Forest \(index)", albumTitle: "Morning Walk",
                 artistName: "Pines", fileFormat: .flac, filePath: "/tracks/\(index).flac", sourceID: "local")
        })
        await library.waitForPendingIndex()
        let intents = ListeningIntentService(defaults: defaults)
        let albums = AlbumRecommendationService(defaults: defaults)
        let pause = TabRecommendationPause(intents: intents, albums: albums)
        defer {
            intents.setRefreshSuspended(true, for: .applicationBackground)
            albums.setRefreshSuspended(true, for: .applicationBackground)
        }
        intents.refresh(library: library)
        albums.refresh(library: library)
        for source in [0, 3, 0] {
            TabSwitchFadeThrough.begin(from: source, to: 3 - source, recommendations: pause)
            intents.refresh(library: library)
            albums.refresh(library: library)
            try await Task.sleep(for: .milliseconds(550))
            XCTAssertNil(intents.availability)
            XCTAssertNil(albums.recommendations)
        }
        for _ in 0..<400 where intents.availability == nil || albums.recommendations == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(intents.availability?.libraryGeneration, library.musicSongsRevision)
        XCTAssertNotNil(albums.recommendations)
    }

    func testRepeatedReversalsCancelJustTheTabAnimationsUntilTheLastSwitchSettles() async throws {
        let window = try await host(Color.clear)
        let tabs = UITabBarController()
        let first = UIViewController(), second = UIViewController()
        tabs.viewControllers = [first, second]
        window.rootViewController = tabs
        tabs.view.layoutIfNeeded()
        TabSwitchFadeThrough.attach(tabs.view)
        try await Task.sleep(for: .milliseconds(100))
        let before = window.subviews.count
        let start = ContinuousClock.now
        TabSwitchFadeThrough.begin(from: 0, to: 1, now: start)
        let cover = try XCTUnwrap(window.subviews.last)
        XCTAssertEqual(window.subviews.count, before + 1)
        UIView.performWithoutAnimation { tabs.selectedIndex = 1 }
        // 第二页画出第一帧以后系统才截得出它(最后那次换页要用),机器忙的时候得多等几帧。
        for _ in 0..<200 where cover.alpha != 0 || second.view.snapshotView(afterScreenUpdates: false) == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(cover.alpha, 0)
        let unrelated = CABasicAnimation(keyPath: "cornerRadius")
        unrelated.duration = 3
        second.view.layer.add(unrelated, forKey: "other")
        for step in 1...4 {
            let from = tabs.selectedIndex
            TabSwitchFadeThrough.begin(from: from, to: 1 - from, now: start + .milliseconds(700 * step))
            UIView.performWithoutAnimation { tabs.selectedIndex = 1 - from }
            XCTAssertEqual(window.subviews.count, before)
            XCTAssertNil(cover.superview)
            XCTAssertEqual(second.view.alpha, 1)
            XCTAssertNotNil(second.view.layer.animation(forKey: "other"))
            XCTAssertFalse(second.view.layer.animationKeys()?.contains {
                guard let property = second.view.layer.animation(forKey: $0) as? CAPropertyAnimation else { return false }
                return property.keyPath == "opacity" || property.keyPath == "transform.scale"
            } == true)
        }
        TabSwitchFadeThrough.begin(from: 1, to: 0, now: start + .seconds(5))
        XCTAssertEqual(window.subviews.count, before + 1)
        TabSwitchFadeThrough.begin(from: 0, to: 2)
        XCTAssertEqual(window.subviews.count, before)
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
        window.layoutIfNeeded()
        for _ in 0..<25 where LibrarySectionRailState.shared.span(for: nil) == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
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

@MainActor @Observable
private final class MiniPlayerCoverageState {
    var covered = false
    var interactive = false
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
