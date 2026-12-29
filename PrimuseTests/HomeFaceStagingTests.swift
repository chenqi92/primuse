import CoreGraphics
import Observation
import os
import PrimuseKit
import XCTest
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import Primuse

/// 首页换面时的首屏、占位、滚动恢复与视图复用。
@MainActor
final class HomeFaceStagingTests: XCTestCase {
    private let order: [HomeSectionKind] = [.continueSpaces, .startListening, .albumPick, .quickAccess, .forYou, .folders]

    private func context(
        face: String = "music", offset: CGFloat = 0, viewport: CGFloat = 800, width: CGFloat = 393, enabled: Bool = true
    ) -> HomeFaceStaging.Context {
        HomeFaceStaging.Context(face: face, scrollOffset: offset, viewportHeight: viewport, canvasWidth: width, isEnabled: enabled)
    }

    private func memory(width: CGFloat = 393) -> HomeFaceStagingMemory {
        let memory = HomeFaceStagingMemory()
        let frames: [(HomeSectionKind, CGFloat, CGFloat)] = [
            (.continueSpaces, 480, 0), (.startListening, 480, 250), (.albumPick, 754, 300),
            (.quickAccess, 1078, 400), (.forYou, 1502, 320), (.folders, 1846, 500),
        ]
        for (section, top, height) in frames {
            memory.record(face: "music", canvasWidth: width, section: section,
                          frame: CGRect(x: 0, y: top, width: width, height: height))
        }
        return memory
    }

    func testHomeOnlyObservesTransportCommandsDuringPendingStartup() throws {
        let suite = "HomeStartup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = AudioPlayerService(playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                        activateAudioSession: { _ in XCTFail("Unexpected audio session") })
        let startup = LibraryStartupPlaybackCoordinator()
        startup.setContext(isVisible: true, isActive: true)
        func observe() -> OSAllocatedUnfairLock<Bool> {
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                XCTAssertNil(startup.supersededRequestID(by: player))
            } onChange: {
                changed.withLock { $0 = true }
            }
            return changed
        }

        let idle = observe()
        player.castingCommandGeneration &+= 1
        XCTAssertFalse(idle.withLock { $0 })
        let intent = LibraryStartupPlaybackCoordinator.intent(of: player)
        startup.request(shuffled: false, intent: intent, sourceIDs: [], prepare: { true },
                        currentIntent: { intent }, currentSourceIDs: { [] }) { _ in XCTFail("Unexpected playback") }
        defer { startup.cancel() }
        XCTAssertTrue(idle.withLock { $0 })
        let id = try XCTUnwrap(startup.pending?.id)
        let waiting = observe()
        player.castingCommandGeneration &+= 1
        XCTAssertTrue(waiting.withLock { $0 })
        XCTAssertEqual(startup.supersededRequestID(by: player), id)
    }

    func testFirstVisitBuildsEverything() {
        let session = HomeFaceStagingSession(context: context(), sections: order, memory: HomeFaceStagingMemory())
        XCTAssertTrue(session.deferredOrder.isEmpty)
        XCTAssertTrue(order.allSatisfy(session.isBuilt))
    }

    func testBelowTheFirstScreenWaitsWithTheSameHeight() {
        let session = HomeFaceStagingSession(context: context(), sections: order, memory: memory())
        XCTAssertEqual(session.deferredOrder, [.quickAccess, .forYou, .folders])
        XCTAssertTrue(session.isBuilt(.startListening))
        XCTAssertTrue(session.isBuilt(.albumPick))
        XCTAssertFalse(session.isBuilt(.forYou))
        XCTAssertEqual(session.placeholderHeight(.forYou), 320)
        session.release(.forYou)
        XCTAssertTrue(session.isBuilt(.forYou))
        XCTAssertFalse(session.isBuilt(.folders))
    }

    func testCoveredShelfStopsObservingUntilItIsShownAgain() {
        let session = HomeFaceStagingSession(context: context(), sections: order, memory: memory())
        let shelf = HomeShelfRows<Bool>()
        let changes = OSAllocatedUnfairLock(initialState: 0)
        func rows(covered: Bool) -> [Bool] {
            shelf.value(for: 1, covered: covered) { [session.isBuilt(.folders)] }
        }
        XCTAssertEqual(rows(covered: false), [false])
        withObservationTracking {
            XCTAssertEqual(rows(covered: true), [false])
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        session.release(.folders)
        XCTAssertTrue(session.isBuilt(.folders))
        XCTAssertEqual(changes.withLock { $0 }, 0)
        XCTAssertEqual(rows(covered: true), [false])
        XCTAssertEqual(rows(covered: false), [true])
        XCTAssertEqual(shelf.value(for: 2, covered: false) { [true, false] }, [true, false])
    }

    func testPadApproachOnlyInvalidatesTheSectionBeingBuilt() {
        var pad = context()
        pad.estimatedHeight = { _ in 280 }
        let session = HomeFaceStagingSession(context: pad, sections: order, memory: memory())
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            XCTAssertFalse(session.isBuilt(.folders))
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        session.approach(.forYou)
        XCTAssertTrue(session.isBuilt(.forYou))
        XCTAssertEqual(changes.withLock { $0 }, 0)
        session.approach(.folders)
        XCTAssertEqual(changes.withLock { $0 }, 1)
    }

    func testRestoredScrollPositionBuildsWhatIsAboveIt() {
        let session = HomeFaceStagingSession(context: context(offset: 900), sections: order, memory: memory())
        XCTAssertEqual(session.deferredOrder, [.folders])
    }

    func testEstimatedSectionsUseMeasuredHeightsAndSkipHiddenRowsAndEditing() {
        var pad = context()
        pad.estimatedHeight = { $0 == .forYou ? nil : 285 }
        let session = HomeFaceStagingSession(context: pad, sections: order, memory: memory())
        XCTAssertEqual(session.deferredOrder, [.quickAccess, .folders])
        XCTAssertEqual(session.placeholderHeight(.folders), 500)
        pad.canvasWidth = 980
        let first = HomeFaceStagingSession(context: pad, sections: order, memory: memory())
        XCTAssertEqual(first.deferredOrder, [.quickAccess, .folders])
        XCTAssertEqual(first.placeholderHeight(.folders), 285)
        pad.scrollOffset = 900
        XCTAssertTrue(HomeFaceStagingSession(context: pad, sections: order, memory: memory()).deferredOrder.isEmpty)
        pad.scrollOffset = 0
        pad.isEnabled = false
        XCTAssertTrue(HomeFaceStagingSession(context: pad, sections: order, memory: memory()).deferredOrder.isEmpty)
    }

    func testRetainedPageKeepsMountedSectionsAndUsesTheDestinationScrollPosition() {
        let memory = memory()
        for (section, frame) in memory.frames(face: "music", canvasWidth: 393) {
            memory.record(face: "overview", canvasWidth: 393, section: section, frame: frame)
        }
        let overview = HomeFaceStagingSession(context: context(face: "overview"), sections: order, memory: memory)
        overview.release(.folders)
        let music = HomeFaceStagingSession(
            context: context(offset: 400), sections: order, memory: memory, preserving: overview
        )
        XCTAssertTrue(music.isBuilt(.folders))
        XCTAssertTrue(music.isBuilt(.quickAccess))
        XCTAssertFalse(music.isBuilt(.forYou))
        XCTAssertEqual(music.placeholderHeight(.forYou), 320)
        let moved = CGRect(x: 0, y: 810, width: 393, height: 400)
        music.record(.quickAccess, frame: moved, memory: memory)
        XCTAssertEqual(memory.frames(face: "music", canvasWidth: 393)[.quickAccess], moved)
        XCTAssertEqual(memory.frames(face: "overview", canvasWidth: 393)[.quickAccess]?.minY, 1078)
        XCTAssertFalse(overview.isBuilt(.quickAccess))
    }

    #if os(iOS)
    func testQuickSidebarReturnKeepsTheRestoredTabWithoutIntermediateWrites() {
        let selection = AppTabSelection()
        let stored = Binding(get: { SidebarItem.home.rawValueTab }, set: { _ in
            XCTFail("An immediate round trip should not rewrite the saved tab")
        })
        for item in [SidebarItem.library, .libraryAlbums, .home] {
            selection.select(item.rawValueTab, stored: stored, afterTransition: true)
            XCTAssertEqual(selection.value(stored: stored.wrappedValue), item.rawValueTab)
        }
        XCTAssertNil(selection.pending)
        selection.flush(to: stored)
        XCTAssertEqual(selection.value(stored: stored.wrappedValue), SidebarItem.home.rawValueTab)
    }

    func testPadBuildsDistantSectionsOnlyWhenScrollingNearThem() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        var pad = context(face: "home.viewport.test", viewport: 400, width: 700)
        pad.estimatedHeight = { _ in 300 }
        var appeared = Set<HomeSectionKind>()
        let content = ScrollView {
            HomeStagedSections(layout: AnyLayout(HomeWideBandsLayout(spacing: 24)), sections: order,
                               staging: pad, wideSpan: { _ in true }) { section in
                Color.blue.frame(height: 300).onAppear { appeared.insert(section) }
            }
            .modifier(HomeScrollContentSpace(bottomPadding: 0))
        }
        .frame(width: 700, height: 400)
        let controller = UIHostingController(rootView: content)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(appeared.contains(.startListening))
        XCTAssertFalse(appeared.contains(.folders))
        func findScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.compactMap(findScroll).first
        }
        let scroll = try XCTUnwrap(findScroll(controller.view))
        let height = scroll.contentSize.height
        XCTAssertEqual(height, 6 * 300 + 5 * 24, accuracy: 1)
        scroll.setContentOffset(CGPoint(x: 0, y: height - scroll.bounds.height), animated: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(appeared.contains(.folders))
        XCTAssertEqual(scroll.contentSize.height, height, accuracy: 1)
    }

    /// 首页编辑页：操作条第一帧就全在，框里的内容先建看得见的两块，其余不用滑、一块接一块自己补完，每块只建一次。
    /// 以前十八块一次建全，切回默认首页那一下主线程停两三秒。
    func testTheEditorShowsEveryBarAtOnceAndFillsThePreviewsInTurn() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        var editor = context(face: "home.editor.test", viewport: 600, width: 390)
        editor.estimatedHeight = { _ in 400 }
        editor.stagesPreviews = true
        let sections: [HomeSectionKind] = [.startListening, .albumPick, .quickAccess, .forYou, .radio, .folders, .topArtists, .stats]
        var bars: [HomeSectionKind] = []
        var previews: [HomeSectionKind] = []
        let content = ScrollView {
            HomeStagedSections(layout: AnyLayout(HomeSingleColumnSectionsLayout(spacing: 12)), sections: sections,
                               staging: editor, stagedRow: { section, session in
                VStack(spacing: 10) {
                    Color.gray.frame(height: 40).onAppear { bars.append(section) }
                    HomeStagedSectionSlot(section: section, session: session, isPreview: true) {
                        Color.blue.frame(height: 300).onAppear { previews.append(section) }
                    }
                }
            })
            .modifier(HomeScrollContentSpace(bottomPadding: 0))
        }
        let controller = UIHostingController(rootView: content)
        controller.safeAreaRegions = []
        window.rootViewController = controller
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.isHidden = false
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(Set(bars), Set(sections))
        XCTAssertEqual(Set(previews), [.startListening, .albumPick])
        let deadline = ContinuousClock.now + .seconds(15)
        while previews.count < sections.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(previews.sorted { $0.rawValue < $1.rawValue }, sections.sorted { $0.rawValue < $1.rawValue })
        XCTAssertEqual(bars.count, sections.count)
    }

    func testOnlyCoveredPadTapsReuseTheMusicPage() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let motion = HomeFaceSwitchMotion()
        var appearances = 0
        func page(_ selection: ListeningSpace?) -> some View {
            Color.blue
                .onAppear { appearances += 1 }
                .modifier(HomeFaceSwitchEntry(motion: motion, face: selection?.rawValue ?? "overview"))
                .id(motion.pageID(for: selection, isPhone: false))
        }
        let controller = UIHostingController(rootView: page(nil))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(appearances, 1)
        let overview = motion.pageID(for: nil, isPhone: false)
        motion.begin(from: nil, to: .music, spaces: [.music, .radio], swipeDirection: nil,
                     isRightToLeft: false, reduceMotion: false)
        XCTAssertTrue(motion.isCovering)
        XCTAssertEqual(motion.pageID(for: .music, isPhone: false), overview)
        controller.rootView = page(.music)
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(appearances, 1)
        XCTAssertNil(motion.takeEntry(for: "music"))
        XCTAssertNotEqual(motion.pageID(for: .radio, isPhone: false), overview)
        XCTAssertNotEqual(motion.pageID(for: nil, isPhone: true), motion.pageID(for: .music, isPhone: true))
        motion.begin(from: .music, to: nil, spaces: [.music, .radio], swipeDirection: 1,
                     isRightToLeft: false, reduceMotion: false)
        let swiped = motion.pageID(for: nil, isPhone: false)
        XCTAssertNotEqual(swiped, overview)
        controller.rootView = page(nil)
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(appearances, 2)
        motion.attach(UIView())
        motion.begin(from: nil, to: .music, spaces: [.music, .radio], swipeDirection: nil,
                     isRightToLeft: false, reduceMotion: true)
        XCTAssertFalse(motion.isCovering)
        XCTAssertNotEqual(motion.pageID(for: .music, isPhone: false), swiped)
    }
    #endif

    func testOtherWidthOrStagingTurnedOffBuildsEverything() {
        XCTAssertTrue(HomeFaceStagingSession(context: context(width: 852), sections: order, memory: memory()).deferredOrder.isEmpty)
        XCTAssertTrue(HomeFaceStagingSession(context: context(enabled: false), sections: order, memory: memory()).deferredOrder.isEmpty)
        XCTAssertTrue(HomeFaceStagingSession(context: context(viewport: 0), sections: order, memory: memory()).deferredOrder.isEmpty)
        XCTAssertTrue(HomeFaceStagingSession(context: context(face: "overview"), sections: order, memory: memory()).deferredOrder.isEmpty)
    }

    func testContinueSpacesNeverWaits() {
        let memory = HomeFaceStagingMemory()
        memory.record(face: "music", canvasWidth: 393, section: .continueSpaces, frame: CGRect(x: 0, y: 2000, width: 393, height: 120))
        let session = HomeFaceStagingSession(context: context(), sections: [.continueSpaces], memory: memory)
        XCTAssertTrue(session.deferredOrder.isEmpty)
    }

    func testNewWidthDropsTheOldRecord() {
        let memory = memory()
        memory.record(face: "music", canvasWidth: 852, section: .forYou, frame: CGRect(x: 0, y: 900, width: 852, height: 300))
        XCTAssertEqual(memory.frames(face: "music", canvasWidth: 852).count, 1)
        XCTAssertTrue(memory.frames(face: "music", canvasWidth: 393).isEmpty)
    }

    func testDisabledSessionDoesNotRecord() {
        let memory = HomeFaceStagingMemory()
        let session = HomeFaceStagingSession(context: context(enabled: false), sections: order, memory: memory)
        session.record(.forYou, frame: CGRect(x: 0, y: 900, width: 393, height: 300), memory: memory)
        XCTAssertTrue(memory.frames(face: "music", canvasWidth: 393).isEmpty)
    }

    // MARK: 切走再回来

    func testAPageThatWentAwayAnimatesAgainWhenItComesBack() {
        var page = RenderingVisibility()
        XCTAssertFalse(page.isVisible)
        page.appear(sceneActive: true)
        XCTAssertTrue(page.isVisible)
        page.disappear()
        XCTAssertFalse(page.isVisible)

        // 页面还挂着但不在屏幕上:去后台再回来不能让它在看不见的地方播动画。
        page.sceneChanged(active: false)
        page.sceneChanged(active: true)
        XCTAssertFalse(page.isVisible, "a hidden tab does not animate because the app came back to the foreground")

        page.appear(sceneActive: true)
        XCTAssertTrue(page.isVisible, "coming back starts the placeholder again")
    }

    func testAVisiblePageStopsInTheBackgroundAndGoesOnAfterwards() {
        var page = RenderingVisibility()
        page.appear(sceneActive: false)
        XCTAssertFalse(page.isVisible)
        page.sceneChanged(active: true)
        XCTAssertTrue(page.isVisible)
        page.sceneChanged(active: false)
        XCTAssertFalse(page.isVisible)
        page.sceneChanged(active: true)
        XCTAssertTrue(page.isVisible)
    }
}
