import Foundation
import Observation
import os
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class TrackSwitchAndTabStartupTests: XCTestCase {
    func testBackdropOnlyInvalidatesWhenRotationAdvances() {
        let resolver = PlayerBackdropResolver()
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = resolver.rotationStep
        } onChange: {
            changed.withLock { $0 = true }
        }
        resolver.observeSong("one", rotation: .fixed)
        resolver.observeSong("two", rotation: .fixed)
        resolver.observeSong("two", rotation: .perSong)
        resolver.advanceTimer(rotation: .perSong)
        XCTAssertFalse(changed.withLock { $0 })
        resolver.observeSong("three", rotation: .perSong)
        XCTAssertTrue(changed.withLock { $0 })
        resolver.observeSong("three", rotation: .perSong)
        resolver.observeSong("four", rotation: .timed)
        XCTAssertEqual(resolver.rotationStep, 1)
        resolver.advanceTimer(rotation: .timed)
        XCTAssertEqual(resolver.rotationStep, 2)
    }

    func testCarouselReleaseReversalAndJumpKeepTheOutgoingPageInPlace() {
        let state = NowPlayingCarouselState()
        defer { state.reset() }
        state.pagesDidChange([.panel(.explore), .player, .panel(.upNext), .panel(.stage)])
        state.beginDrag()
        state.drag(translation: -200, pageWidth: 400)
        XCTAssertEqual(state.offset, 0.5, accuracy: 0.001)
        state.endDrag(translation: -200, predictedEndTranslation: -320, velocity: -200, pageWidth: 400)
        XCTAssertEqual(state.settledPage, .panel(.upNext))
        XCTAssertEqual(state.offset, -0.5, accuracy: 0.001)
        state.beginDrag()
        state.drag(translation: 80, pageWidth: 400)
        state.endDrag(translation: 80, predictedEndTranslation: 180, velocity: 250, pageWidth: 400)
        XCTAssertEqual(state.settledPage, .player)
        XCTAssertEqual(state.offset, 0.3, accuracy: 0.001)
        state.settle(on: .panel(.stage))
        XCTAssertEqual(state.offset, -0.7, accuracy: 0.001)
        state.beginDrag()
        XCTAssertEqual(state.offset, 0)
    }

    func testRapidArtworkChangesOnlyLookUpNeighboursOfLastSong() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let suite = "ArtworkSwap.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = AudioPlayerService(playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                        activateAudioSession: { _ in XCTFail("Artwork must not start playback") })
        let songs = (0..<5).map {
            Song(id: "card-\($0)", title: "City Lights \($0)", duration: 180, fileFormat: .aac,
                 filePath: "\($0)", sourceID: AppleMusicLibraryService.systemSourceID)
        }
        player.queueEntries = songs.map { QueueEntry(song: $0) }
        var checked = [String]()
        player.appleMusicPlaybackRestrictionProvider = { checked.append($0.id); return nil }
        func root(_ index: Int) -> some View {
            player.currentIndex = index
            player.currentSong = songs[index]
            return NowPlayingArtworkSwapHost(
                subject: .init(song: songs[index], coverRevision: 1), allowsDirectionalSwap: true,
                artworkRect: CGRect(x: 0, y: 0, width: 200, height: 200), containerSize: window.bounds.size
            ) { subject in
                Text(verbatim: subject.song?.title ?? "")
            }.environment(player)
        }
        let host = UIHostingController(rootView: root(1))
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }
        host.view.layoutIfNeeded()
        for index in [2, 3] {
            try await Task.sleep(for: .milliseconds(40))
            ManualTrackTraversal.note(.forward)
            host.rootView = root(index)
            host.view.layoutIfNeeded()
        }
        XCTAssertTrue(checked.isEmpty)
        for _ in 0..<50 where checked.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(checked.sorted(), ["card-2", "card-4"])
    }

    func testHorizontalSwipeCannotTurnIntoPullToDismiss() {
        let drag = NowPlayingMinimizeDragActivity()
        var checks = 0
        func isOnPanel() -> Bool { checks += 1; return false }
        func update(x: CGFloat, y: CGFloat) -> NowPlayingDismissGesturePolicy.Axis? {
            drag.update(start: CGPoint(x: 190, y: 240), translation: CGSize(width: x, height: y),
                        width: 390, height: 780, isRTL: false, isAwayFromPlayer: isOnPanel(), showsLyrics: false)
        }
        XCTAssertNil(update(x: -23, y: 1))
        XCTAssertNil(update(x: -144, y: 12))
        XCTAssertNil(update(x: 2, y: 33))
        XCTAssertEqual(checks, 1)
        drag.startLocation = nil
        XCTAssertEqual(update(x: 1, y: 20), .vertical)
        XCTAssertEqual(checks, 2)
        func edge(onPanel: Bool, rtl: Bool) -> NowPlayingDismissGesturePolicy.Axis? {
            let start = CGPoint(x: rtl ? 380 : 10, y: 90)
            return NowPlayingMinimizeDragActivity().update(
                start: start, translation: CGSize(width: rtl ? -42 : 42, height: 1),
                width: 390, height: 780, isRTL: rtl, isAwayFromPlayer: onPanel, showsLyrics: false
            )
        }
        for rtl in [false, true] {
            XCTAssertEqual(edge(onPanel: false, rtl: rtl), .horizontal)
            XCTAssertNil(edge(onPanel: true, rtl: rtl))
        }
    }

    func testColdSwipeLoadsOnlyTheRevealedPanelAndRetainsItOnReversal() {
        let state = NowPlayingCarouselState()
        defer { state.reset() }
        state.pagesDidChange([.panel(.explore), .player, .panel(.lyrics)])
        state.beginDrag()
        state.drag(translation: 62, pageWidth: 390)
        XCTAssertEqual(state.warmPanels, [.explore])
        state.drag(translation: -104, pageWidth: 390)
        XCTAssertEqual(state.warmPanels, [.lyrics, .explore])
        state.endDrag(translation: -150, predictedEndTranslation: -200, velocity: -600, pageWidth: 390)
        XCTAssertEqual(state.settledPage, .panel(.lyrics))
        XCTAssertEqual(state.restingPage, .player)
        state.settle(on: .panel(.lyrics), animated: false)
        state.beginDrag()
        state.drag(translation: 120, pageWidth: 390)
        state.endDrag(translation: 120, predictedEndTranslation: 200, velocity: 600, pageWidth: 390)
        let offset = state.offset
        state.beginDrag()
        XCTAssertTrue(state.warmPanels.contains(.lyrics))
        XCTAssertEqual(state.offset, offset)
    }

    func testCarouselKeepsOppositePreviewUntilIdleAndDoesNotWarmAnUnvisitedSide() {
        let state = NowPlayingCarouselState()
        defer { state.reset() }
        state.pagesDidChange([.panel(.sound), .panel(.explore), .player, .panel(.upNext), .panel(.stage)])
        func swipe(_ translation: Double) {
            state.beginDrag()
            state.drag(translation: translation, pageWidth: 390)
            state.endDrag(translation: translation, predictedEndTranslation: translation, velocity: 0, pageWidth: 390)
            XCTAssertFalse(state.isSettling)
        }
        swipe(390)
        XCTAssertTrue(state.warmPanels.isEmpty)
        swipe(-390)
        XCTAssertEqual(state.warmPanels, [.explore])
        swipe(-390)
        XCTAssertEqual(state.restingPage, .panel(.upNext))
        XCTAssertEqual(state.warmPanels, [.explore])
        swipe(390)
        XCTAssertEqual(state.warmPanels, [.explore, .upNext])
        swipe(390)
        XCTAssertEqual(state.warmPanels, [.upNext])
        state.trimWarmPanels()
        XCTAssertTrue(state.warmPanels.isEmpty)
        state.warm(.sound)
        state.pagesDidChange([.panel(.explore), .player])
        XCTAssertTrue(state.warmPanels.isEmpty)
    }

    func testCarouselDragKeepsMountedContentStable() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let size = CGSize(width: 390, height: 760)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let state = NowPlayingCarouselState()
        let layout = NowPlayingCarouselConfiguration(leading: [.explore], trailing: [.lyrics])
        let appearance = NowPlayingAppearance(colorScheme: .dark, contrast: .standard)
        var builds = 0
        let root = NowPlayingCarouselContainer(
            isActive: true, configuration: layout, cardSettings: .init(), cardContext: .init(),
            state: state, size: size, safeInsets: .init(), appearance: appearance,
            isSurfaceExposed: false, isKaraokeCoverPresented: false, playerSwipeRegion: { _ in true },
            panel: { panel, _ in
                builds += 1
                return AnyView(NowPlayingCarouselPanelPage(
                    panel: panel, side: layout.side(of: panel)!, safeInsets: .init(), appearance: appearance,
                    showsNowPlayingStrip: false, onExpand: {}, onReturnToPlayer: {}
                ) { Text(panel.rawValue) }.nowPlayingCarouselHorizontalRegion())
            }
        ) {
            Color.black.overlay(alignment: .top) { PlayerSheetGrabber(color: .gray) }
        }
        let host = UIHostingController(rootView: root.environment(AppServices.shared.playerService))
        window.rootViewController = host
        window.isHidden = false
        defer {
            state.reset()
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(200))
        for _ in 0..<50 where state.pages != layout.pages {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(state.pages, layout.pages)
        state.warm(.explore)
        state.warm(.lyrics)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        state.beginDrag()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(state.gestureRegions.contains(center))
        let initial = builds
        XCTAssertGreaterThanOrEqual(initial, 2)
        let path = (0..<120).map { sin(Double($0) * .pi / 30) * 360 }
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for translation in path {
            state.drag(translation: translation, pageWidth: size.width)
            try await Task.sleep(for: .milliseconds(16))
        }
        let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start) / 1_000_000
        print("Carousel drag: \(path.count) samples, \(cpu) ms main thread, \(builds - initial) panel rebuilds")
        XCTAssertEqual(builds, initial)
        XCTAssertEqual(state.restingPage, .player)
        state.settle(on: .panel(.explore), animated: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(state.gestureRegions.contains(center))
        state.returnToPlayer(animated: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(state.gestureRegions.contains(center))
    }

    func testCompactTabBarHoldsAccessorySlotUntilPlaybackSessionRestores() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tab-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sessionURL = directory.appendingPathComponent("playback-session.json")
        let cache = LaunchPersistedSessionCache()

        // No saved session -> stays hidden so < 4 tabs keep compact layout with no jump.
        XCTAssertFalse(cache.hasPersistedSession(at: sessionURL))
        let noSessionState = TabBarStartupPolicy.systemBottomAccessoryState(
            hasLivePlayback: false,
            restorePhase: .pending,
            hasPersistedSession: cache.hasPersistedSession(at: sessionURL),
            isSafeModeActive: false,
            isSuppressedByOverlay: false
        )
        XCTAssertEqual(noSessionState, .hidden)

        // With fewer than 4 tabs and a persisted session, frame 1 holds the slot.
        let compactTabs = AppTabConfiguration(hiddenMask: (1 << AppNavigationTab.settings.rawValue))
        XCTAssertTrue(TabBarStartupPolicy.isCompactTabLayout(visibleTabCount: compactTabs.visibleTabs.count))

        let persistedURL = directory.appendingPathComponent("saved-session.json")
        try Data("{}".utf8).write(to: persistedURL)
        XCTAssertTrue(cache.hasPersistedSession(at: persistedURL))

        let pendingState = TabBarStartupPolicy.systemBottomAccessoryState(
            hasLivePlayback: false,
            restorePhase: .pending,
            hasPersistedSession: true,
            isSafeModeActive: false,
            isSuppressedByOverlay: false
        )
        XCTAssertEqual(pendingState, .restoringPlaceholder)
        XCTAssertTrue(pendingState.isEnabled)
        XCTAssertFalse(pendingState.isInteractive)
        XCTAssertTrue(TabBarStartupPolicy.minimizesTabBarOnScroll(
            accessoryState: pendingState,
            pinsMiniPlayer: false,
            carPlayEditorActive: false
        ))

        // After restoration succeeds, accessory transitions to live without changing enabled/minimize flags.
        let restoredState = TabBarStartupPolicy.systemBottomAccessoryState(
            hasLivePlayback: true,
            restorePhase: .completed,
            hasPersistedSession: true,
            isSafeModeActive: false,
            isSuppressedByOverlay: false
        )
        XCTAssertEqual(restoredState, .live)
        XCTAssertEqual(restoredState.isEnabled, pendingState.isEnabled)
    }

    func testCarouselTopBarHideRulesAndManualTrackTraversalFallback() {
        #if os(iOS)
        let state = NowPlayingCarouselState()
        state.pagesDidChange([.panel(.sound), .player, .panel(.upNext), .panel(.lyrics)])
        XCTAssertEqual(NowPlayingCarouselTopBarPolicy.hiddenPresentation(for: state.settledPage), .fadedOnPlayer)

        state.settle(on: .panel(.lyrics), animated: false)
        XCTAssertEqual(
            NowPlayingCarouselTopBarPolicy.hiddenPresentation(for: state.settledPage),
            .tuckedToEdge(edge: .leading)
        )
        #endif

        // Non-directional jump falls back to smooth crossfade.
        let fallbackMode = TrackSwitchTransitionPolicy.artworkTransition(
            outgoingSongID: "song-a",
            incomingSongID: "song-z",
            allowsDirectionalSwap: true,
            allowsCrossfadeSwap: true,
            reduceMotion: false,
            directionalStyle: ArtworkSwapPolicy.style(
                newSongID: "song-z",
                predictedNextID: "song-b",
                predictedPreviousID: "song-y",
                manualIntent: nil,
                intentAge: nil
            )
        )
        XCTAssertEqual(fallbackMode, .crossfade)
    }

    func testMarqueeTextClipsOverflowAndBorrowedCopyToItsSlot() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 160)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let longTitle = "Delicia Tchu Tcha Tcha (Remix)"
        let longSubtitle = "Mr. Melo/Mike Moonnight/DM´BOYS/Dj Pedrito · Delicia Tchu Tcha Tcha"
        let lyricsArtist = "Mr. Melo/Mike Moonnight/DM´BOYS/Dj Pedrito"

        let coverAndLyricsHeaders = VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    MarqueeText(text: longTitle, font: .title3.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(1)
                    Color.clear
                        .frame(width: 84, height: 36)
                        .fixedSize()
                }
                MarqueeText(text: longSubtitle, font: .body)
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 20)
            .frame(width: 390, height: 80, alignment: .top)

            HStack(spacing: 10) {
                Button {} label: {
                    HStack(spacing: 10) {
                        Color.clear.frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            MarqueeText(text: longTitle, font: .subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            MarqueeText(text: lyricsArtist, font: .caption)
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.plain)

                Color.clear
                    .frame(width: 116, height: 44)
                    .fixedSize()
            }
            .padding(.horizontal, 20)
            .frame(width: 390, height: 60, alignment: .top)
        }
        .frame(width: 390, height: 160, alignment: .top)
        .background(Color.black)

        let host = UIHostingController(rootView: coverAndLyricsHeaders)
        host.safeAreaRegions = []
        host.view.frame = window.bounds
        host.view.backgroundColor = .black
        window.rootViewController = host
        try await Task.sleep(for: .milliseconds(120))

        let settled = try renderRedChannel(of: host.view)
        // Cover header title slot renders text, trailing button slot and right margin stay untouched.
        XCTAssertGreaterThan(settled.maxRed(x: 20..<260, y: 0..<36), 180)
        XCTAssertEqual(settled.maxRed(x: 280..<390, y: 0..<36), 0)
        // Cover header subtitle renders text, right 20pt margin stays untouched.
        XCTAssertGreaterThan(settled.maxRed(x: 20..<350, y: 36..<80), 180)
        XCTAssertEqual(settled.maxRed(x: 372..<390, y: 36..<80), 0)
        // Compact lyrics header renders title + artist, trailing controls (mic / like / more) stay untouched.
        XCTAssertGreaterThan(settled.maxRed(x: 74..<230, y: 80..<140), 180)
        XCTAssertEqual(settled.maxRed(x: 246..<390, y: 80..<140), 0)

        // First-frame borrowed copy (context-menu lift before containerWidth is measured) renders and stays clipped.
        let borrowedFont: Font = .subheadline.weight(.semibold)
        let beatKey = MarqueeClock.Key(text: longTitle, font: borrowedFont)
        _ = MarqueeClock.join(beatKey, distance: 290)
        defer { MarqueeClock.leave(beatKey) }

        let previewHost = UIHostingController(
            rootView: HStack(spacing: 10) {
                MarqueeText(text: longTitle, font: borrowedFont)
                    .foregroundStyle(.white)
                Color.clear
                    .frame(width: 120, height: 32)
                    .fixedSize()
            }
            .padding(.horizontal, 20)
            .frame(width: 390, height: 48, alignment: .leading)
            .background(Color.black)
        )
        previewHost.safeAreaRegions = []
        previewHost.view.frame = CGRect(x: 0, y: 0, width: 390, height: 48)
        previewHost.view.backgroundColor = .black
        window.frame = previewHost.view.frame
        window.rootViewController = previewHost

        let firstFrame = try renderRedChannel(of: previewHost.view)
        XCTAssertGreaterThan(firstFrame.maxRed(x: 20..<220, y: 0..<48), 180)
        XCTAssertEqual(firstFrame.maxRed(x: 242..<390, y: 0..<48), 0)
    }

    func testMarqueeTextDoesNotBorrowDuplicateCopyWhenMeasuredContainerFits() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 48)
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let fittingTitle = "Short Remix"
        let sharedFont: Font = .subheadline.weight(.semibold)
        let beatKey = MarqueeClock.Key(text: fittingTitle, font: sharedFont)
        _ = MarqueeClock.join(beatKey, distance: 150)
        defer { MarqueeClock.leave(beatKey) }

        let host = UIHostingController(
            rootView: MarqueeText(text: fittingTitle, font: sharedFont)
                .foregroundStyle(.white)
                .frame(width: 360, height: 36, alignment: .leading)
                .background(Color.black)
        )
        host.safeAreaRegions = []
        host.view.frame = CGRect(x: 0, y: 0, width: 360, height: 36)
        host.view.backgroundColor = .black
        window.rootViewController = host
        try await Task.sleep(for: .milliseconds(100))

        let bitmap = try renderRedChannel(of: host.view)
        XCTAssertGreaterThan(bitmap.maxRed(x: 0..<130, y: 0..<36), 180)
        XCTAssertEqual(bitmap.maxRed(x: 140..<360, y: 0..<36), 0)
    }

    private struct RedChannelBitmap {
        let width: Int
        let height: Int
        let pixels: [UInt8]

        func maxRed(x xRange: Range<Int>, y yRange: Range<Int>) -> UInt8 {
            let clampedX = max(0, xRange.lowerBound)..<min(width, xRange.upperBound)
            let clampedY = max(0, yRange.lowerBound)..<min(height, yRange.upperBound)
            var peak: UInt8 = 0
            for y in clampedY {
                let rowBase = y * width * 4
                for x in clampedX {
                    let red = pixels[rowBase + x * 4]
                    if red > peak { peak = red }
                }
            }
            return peak
        }
    }

    private func renderRedChannel(of view: UIView) throws -> RedChannelBitmap {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RedChannelBitmap(width: width, height: height, pixels: pixels)
    }
}

/// 迷你条横滑切歌时每一帧的工作量(REQ-247)。在测试宿主里挂一条真的迷你条(极简停靠条的那一种:封面、滚动标题、
/// 副标题、进度线),按拖动的节奏逐帧喂位移,数迷你条本身的 body 求值次数、量主线程 CPU。
/// `MiniPlayerSwipeProbe.readsFeedbackInContentBody` 打开时还原反馈放在迷你条自己状态里的做法(每帧整条重算),
/// 同一个构建里对照。模拟器上的毫秒数只能横向比,真实帧率要在真机上看。
@MainActor
final class MiniPlayerSwipeFrameCostTests: XCTestCase {
    private struct Pass {
        var bodies = 0
        var menuBodies = 0
        var cpuMilliseconds = 0.0
        var frames = 0
        var perFrameMicroseconds: Double { frames == 0 ? 0 : cpuMilliseconds * 1_000 / Double(frames) }
    }

    func testDragFramesMoveTheStripWithoutRebuildingItsContent() async throws {
        let suite = "MiniPlayerSwipeFrameCostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = makePlaylistFixtureLibrary(at: directory, startsPreparing: true, searchIndexDefaults: defaults)
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let songs = (0..<2).map { index in
            Song(id: "\(suite)-\(index)", title: "A title long enough to scroll across the strip \(index)",
                 artistName: "Night Window Orchestra \(index)", duration: 200, fileFormat: .flac,
                 filePath: "", sourceID: "mini-swipe-frame-fixture")
        }
        player.currentSong = songs[0]
        player.currentTime = 30
        let feedback = MiniPlayerSwipeFeedback()

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 120)
        let host = UIHostingController(rootView: AnyView(
            HStack(spacing: 4) {
                MiniPlayerSwipeContent(
                    onTap: {}, artworkSize: 48, artworkCornerRadius: 10, artworkTrailingSpacing: 12,
                    titleFont: .callout, showsSubtitle: true, contentHeight: 50, showsProgress: true,
                    swipeFeedback: feedback
                )
                MiniPlayerTransportControls(showsNextButton: true)
            }
            .padding(.horizontal, 16)
            .frame(width: 390, height: 120)
            .environment(player)
            .environment(library)
            .environment(AppServices.shared.sourceManager)
            .defaultAppStorage(defaults)
        ))
        window.rootViewController = host
        window.isHidden = false
        defer {
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = false
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(600))

        func sample(_ x: Double) -> MiniPlayerSwipeSample {
            MiniPlayerSwipeSample(translationX: x, translationY: 0, velocityX: 0, velocityY: 0,
                                  startX: 200, containerWidth: 300, isRightToLeft: false)
        }
        func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        /// 一次来回的拖动:每帧挪 1 点(慢拖,位移一直在变,不顶到上限),帧间让出 8 毫秒给 SwiftUI 刷新。
        func drag(moves: Bool) async throws -> Pass {
            let bodies = MiniPlayerSwipeProbe.contentBodyEvaluations
            let menuBodies = MiniPlayerSwipeProbe.menuBodyEvaluations
            let start = threadCPU()
            var pass = Pass()
            let path = Array(stride(from: -13.0, through: -70, by: -1)) + Array(stride(from: -70.0, through: -13, by: 1))
            for x in path {
                if moves { feedback.track(sample(x), reduceMotion: false, allowsSwipe: { true }) }
                try await Task.sleep(for: .milliseconds(8))
                pass.frames += 1
            }
            if moves { _ = feedback.finish(sample(-13), reduceMotion: true, allowsSwipe: { true }) }
            try await Task.sleep(for: .milliseconds(50))
            pass.cpuMilliseconds = Double(threadCPU() &- start) / 1_000_000
            pass.bodies = MiniPlayerSwipeProbe.contentBodyEvaluations - bodies
            pass.menuBodies = MiniPlayerSwipeProbe.menuBodyEvaluations - menuBodies
            return pass
        }

        var idle = [Pass](), current = [Pass](), legacy = [Pass]()
        for _ in 0..<3 {
            idle.append(try await drag(moves: false))
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = false
            try await Task.sleep(for: .milliseconds(50))
            current.append(try await drag(moves: true))
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = true
            // 打开开关后让 body 求值一次,登记上对反馈的依赖。同一首歌再赋一次值不会通知(值相等),
            // 换成另一首再换回来。
            player.currentSong = songs[1]
            try await Task.sleep(for: .milliseconds(100))
            player.currentSong = songs[0]
            try await Task.sleep(for: .milliseconds(100))
            legacy.append(try await drag(moves: true))
            MiniPlayerSwipeProbe.readsFeedbackInContentBody = false
            player.currentSong = songs[1]
            try await Task.sleep(for: .milliseconds(100))
            player.currentSong = songs[0]
            try await Task.sleep(for: .milliseconds(100))
        }

        // 换歌那一下迷你条自己的份:标题、封面、副标题换成另一首。
        let songBodies = MiniPlayerSwipeProbe.contentBodyEvaluations
        let songMenuBodies = MiniPlayerSwipeProbe.menuBodyEvaluations
        let songStart = threadCPU()
        for index in 0..<20 {
            player.currentSong = songs[(index + 1) % 2]
            try await Task.sleep(for: .milliseconds(60))
        }
        let songChange = Pass(
            bodies: MiniPlayerSwipeProbe.contentBodyEvaluations - songBodies,
            menuBodies: MiniPlayerSwipeProbe.menuBodyEvaluations - songMenuBodies,
            cpuMilliseconds: Double(threadCPU() &- songStart) / 1_000_000, frames: 20
        )

        func describe(_ name: String, _ passes: [Pass]) -> String {
            let bodies = passes.map(\.bodies).map(String.init).joined(separator: "/")
            let menus = passes.map(\.menuBodies).map(String.init).joined(separator: "/")
            let cpu = passes.map { String(format: "%.1f", $0.perFrameMicroseconds) }.joined(separator: "/")
            return "\(name)[frames=\(passes.first?.frames ?? 0) bodies=\(bodies) menuBodies=\(menus) cpuPerFrameUs=\(cpu)]"
        }
        print("MINISWIPE-MEASURE " + [describe("idle", idle), describe("current", current), describe("legacy", legacy),
                                      describe("songChange", [songChange])].joined(separator: " "))

        for pass in current { XCTAssertEqual(pass.bodies, 0, "drag frames must not rebuild the mini player") }
        for pass in legacy { XCTAssertGreaterThan(pass.bodies, pass.frames / 2, "legacy emulation must rebuild each frame") }
        XCTAssertGreaterThan(songChange.bodies, 0)
    }

    func testMiniPlayerAccessibilityIncludesStatusWithoutSubtitleAndGatesSwipeActions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mini-a11y-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "mini.a11y.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: PlayerAppearancePreferences.miniPlayerLyricsKey)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let library = makePlaylistFixtureLibrary(at: dir, startsPreparing: true, searchIndexDefaults: defaults)
        let player = AudioPlayerService()
        let music = Song(
            id: "mini-a11y-music", title: "Harbor Echo", artistName: "Glass Trio",
            duration: 180, fileFormat: .flac, filePath: "/music/harbor.flac", sourceID: "src-1"
        )
        let audiobook = Song(
            id: "mini-a11y-book", title: "Chapter One", albumTitle: "Sea Stories", artistName: "Narrator",
            duration: 900, fileFormat: .m4a, filePath: "/books/sea.m4b", sourceID: "src-1", genre: "Audiobook"
        )
        player.currentSong = music

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 80)
        let host = UIHostingController(rootView: AnyView(
            MiniPlayerSwipeContent(
                onTap: {}, artworkSize: 40, artworkCornerRadius: 8,
                titleFont: .callout, showsSubtitle: false, contentHeight: 44
            )
            .environment(player)
            .environment(library)
            .environment(AppServices.shared.sourceManager)
            .defaultAppStorage(defaults)
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(300))
        let prevName = String(localized: "a11y_previous_track")
        let nextName = String(localized: "a11y_next_track")

        let musicElements = collectAccessibilityElements(from: window)
        let musicBar = try XCTUnwrap(musicElements.first { ($0.accessibilityLabel ?? "").contains("Harbor Echo") })
        XCTAssertTrue(
            (musicBar.accessibilityLabel ?? "").contains("Glass Trio"),
            "Compact mini player must still announce artist name, got: \(musicBar.accessibilityLabel ?? "nil")"
        )
        let musicActionNames = Set((musicBar.accessibilityCustomActions ?? []).map(\.name))
        XCTAssertTrue(musicActionNames.contains(prevName), "Music mini player must expose previous-track action")
        XCTAssertTrue(musicActionNames.contains(nextName), "Music mini player must expose next-track action")

        player.showPlaybackError("Network unreachable", automaticallyDismiss: false)
        try await Task.sleep(for: .milliseconds(200))
        let errorBar = try XCTUnwrap(
            collectAccessibilityElements(from: window).first { ($0.accessibilityLabel ?? "").contains("Harbor Echo") }
        )
        XCTAssertTrue(
            (errorBar.accessibilityLabel ?? "").contains("Network unreachable"),
            "Compact mini player must announce playback error, got: \(errorBar.accessibilityLabel ?? "nil")"
        )

        player.currentSong = audiobook
        try await Task.sleep(for: .milliseconds(200))
        let bookBar = try XCTUnwrap(
            collectAccessibilityElements(from: window).first {
                let label = $0.accessibilityLabel ?? ""
                return label.contains("Sea Stories") || label.contains("Chapter One")
            }
        )
        let bookActionNames = Set((bookBar.accessibilityCustomActions ?? []).map(\.name))
        XCTAssertFalse(bookActionNames.contains(prevName), "Audiobook mini player must hide previous-track action")
        XCTAssertFalse(bookActionNames.contains(nextName), "Audiobook mini player must hide next-track action")
    }

    func testSettingsInfoHeaderAndLabelExposeContextualAccessibilityLabel() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 240)
        let host = UIHostingController(rootView: AnyView(
            VStack(alignment: .leading, spacing: 12) {
                SettingsInfoHeader(verbatim: "Crossfade") { Text(verbatim: "Crossfade explanation") }
                SettingsInfoLabel(verbatim: "Audio Info") { Text(verbatim: "Audio info explanation") }
                SettingsInfoButton { Text(verbatim: "Standalone explanation") }
            }
            .padding()
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }
        try await Task.sleep(for: .milliseconds(300))

        let infoWord = String(localized: "settings_info_button")
        let labels = Set(collectAccessibilityElements(from: window).compactMap(\.accessibilityLabel))
        XCTAssertTrue(labels.contains("Crossfade, \(infoWord)"), "Header info button missing context title; labels=\(labels)")
        XCTAssertTrue(labels.contains("Audio Info, \(infoWord)"), "Label info button missing context title; labels=\(labels)")
        XCTAssertTrue(labels.contains(infoWord), "Standalone info button missing default label; labels=\(labels)")
    }

    func testVolumeSliderMeetsMinimum44PtHitTarget() {
        let host = UIHostingController(rootView: VolumeSlider(value: .constant(0.5)))
        let fitted = host.sizeThatFits(in: CGSize(width: 300, height: 200))
        XCTAssertGreaterThanOrEqual(
            fitted.height,
            CGFloat(NowPlayingInteractionPolicy.minimumScrubHitTargetSize),
            "VolumeSlider must provide at least a 44 pt vertical hit target"
        )
    }

    func collectAccessibilityElements(from root: Any) -> [NSObject] {
        var collected: [NSObject] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: Any) {
            guard let object = node as? NSObject else { return }
            let id = ObjectIdentifier(object)
            guard visited.insert(id).inserted else { return }
            collected.append(object)
            let count = object.accessibilityElementCount()
            if count > 0, count < 500 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) { walk(child) }
                }
            }
            if let children = object.accessibilityElements {
                for child in children { walk(child) }
            }
            if let view = object as? UIView {
                for subview in view.subviews where !subview.isHidden && subview.alpha > 0 { walk(subview) }
            }
        }
        walk(root)
        return collected
    }
}

@MainActor
extension TrackSwitchAndTabStartupTests {
    func testLaunchSentinelPreservesFractionalSecondsInSummaryAndDecodesLegacyISO8601() throws {
        let base = Date(timeIntervalSince1970: 1_797_530_100.125)
        let sentinel = LaunchDiagnostics.Sentinel(
            version: "1.15.2",
            build: "149",
            system: "iOS 27.3",
            device: "iPhone16,1",
            startedAt: base,
            lastSeenAt: base.addingTimeInterval(1.79),
            steps: [
                .init(stage: "begin", at: base),
                .init(stage: "homeFirstFrame", at: base.addingTimeInterval(0.34)),
                .init(stage: "deferredStartup", at: base.addingTimeInterval(1.28)),
                .init(stage: "playbackRestored", at: base.addingTimeInterval(1.79)),
            ],
            freeDiskBytes: 2_000_000_000,
            footprintBytes: 128 * 1_048_576,
            safeMode: false
        )

        let data = try XCTUnwrap(LaunchDiagnostics.encodeSentinel(sentinel))
        let decoded = try XCTUnwrap(LaunchDiagnostics.decodeSentinel(data))
        XCTAssertEqual(decoded.startedAt.timeIntervalSince1970, base.timeIntervalSince1970, accuracy: 0.005)
        XCTAssertEqual(decoded.steps.count, 4)
        XCTAssertEqual(decoded.steps[1].at.timeIntervalSince(decoded.startedAt), 0.34, accuracy: 0.005)

        let summary = LaunchDiagnostics.summary(for: decoded, consecutiveAborts: 1, relaunchedAt: base.addingTimeInterval(3), relaunchedBuild: "1.15.2 (152)")
        XCTAssertTrue(summary.contains("Next process: 1.15.2 (152) started 1.2s after the last heartbeat."), summary)
        XCTAssertTrue(summary.contains("+  0.34s  homeFirstFrame"), summary)
        XCTAssertTrue(summary.contains("+  1.28s  deferredStartup"), summary)
        XCTAssertTrue(summary.contains("+  1.79s  playbackRestored"), summary)

        // 旧版本不带毫秒的 .iso8601 哨兵文件仍可正常解码。
        let legacyJSON = """
        {"version":"1.15.2","build":"148","system":"iOS 27.0","device":"iPhone16,1","startedAt":"2026-12-18T01:05:27Z","lastSeenAt":"2026-12-18T01:05:29Z","steps":[{"stage":"begin","at":"2026-12-18T01:05:27Z"}],"freeDiskBytes":1024,"safeMode":false}
        """.data(using: .utf8)!
        let legacy = try XCTUnwrap(LaunchDiagnostics.decodeSentinel(legacyJSON))
        XCTAssertEqual(legacy.steps.first?.stage, "begin")
        XCTAssertEqual(legacy.lastSeenAt.timeIntervalSince(legacy.startedAt), 2.0, accuracy: 0.001)
    }

    func testExitSafeModeNotifiesObservationAndPlacesExitButtonInFirstScreen() async throws {
        LaunchDiagnostics.setSafeModeActiveForTesting(true)
        defer { LaunchDiagnostics.exitSafeMode() }

        let observedChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = LaunchDiagnostics.isSafeModeActive
        } onChange: {
            observedChange.withLock { $0 = true }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: LaunchSafeModeView().environment(\.locale, Locale(identifier: "zh-Hans")))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            AccessibilityTreeForTests.tearDown(window)
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(300))
        window.layoutIfNeeded()
        var nodes: [NSObject] = []
        var visited = Set<ObjectIdentifier>()
        func walk(_ node: Any) {
            guard let obj = node as? NSObject, visited.insert(ObjectIdentifier(obj)).inserted else { return }
            nodes.append(obj)
            let count = obj.accessibilityElementCount()
            if count > 0, count < 500 {
                for idx in 0..<count {
                    if let c = obj.accessibilityElement(at: idx) { walk(c) }
                }
            }
            if let children = obj.accessibilityElements {
                for c in children { walk(c) }
            }
            if let view = obj as? UIView {
                for sub in view.subviews where !sub.isHidden && sub.alpha > 0 { walk(sub) }
            }
        }
        walk(window)
        let exitButton = try XCTUnwrap(
            nodes.first {
                ($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier == "launch.safe_mode.exit"
                    || ($0 as? UIAccessibilityElement)?.accessibilityLabel == String(localized: "safe_mode_exit")
                    || $0.accessibilityLabel == String(localized: "safe_mode_exit")
            },
            "Safe mode screen must expose the exit CTA immediately without scrolling"
        )
        let frame = exitButton.accessibilityFrame
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertLessThan(frame.maxY, 480, "Exit CTA should sit on the first screen without scrolling: \(frame)")

        LaunchDiagnostics.exitSafeMode()
        XCTAssertTrue(observedChange.withLock { $0 }, "Exiting safe mode must invalidate @Observable root readers immediately")
        XCTAssertFalse(LaunchDiagnostics.isSafeModeActive)
    }

    func testHomeColdLaunchMiniPlayerRendersFullColorArtworkAfterRestoreTransition() async throws {
        LaunchDiagnostics.exitSafeMode()
        let songID = "home-cold-cover-\(UUID().uuidString)"
        let imageSize = CGSize(width: 64, height: 64)
        let blueData = UIGraphicsImageRenderer(size: imageSize).pngData { ctx in
            UIColor(red: 0.05, green: 0.55, blue: 0.98, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: imageSize))
        }
        _ = await MetadataAssetStore.shared.storeCover(blueData, for: songID)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("home-cover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let library = makePlaylistFixtureLibrary(at: dir)
        await library.whenReady()
        let coverSong = Song(
            id: songID, title: "A Bar Song (Tipsy)", albumTitle: "Where I've Been",
            artistName: "Shaboozey", duration: 171, fileFormat: .flac,
            filePath: "/Music/tipsy.flac", sourceID: "home-cover-src"
        )
        library.addSongs([coverSong])
        let player = AudioPlayerService()

        let model = HomeAccessoryTestState()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(
            rootView: HomeAccessoryTestHost(model: model)
                .environment(player)
                .environment(library)
                .environment(AppServices.shared.sourceManager)
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }

        try await Task.sleep(for: .milliseconds(300))
        player.currentSong = coverSong
        model.state = .live
        try await Task.sleep(for: .milliseconds(800))

        window.layoutIfNeeded()
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let snapshot = UIGraphicsImageRenderer(size: window.bounds.size, format: fmt).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cg = try XCTUnwrap(snapshot.cgImage)
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixels, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        var blueCount = 0
        for y in 660..<min(820, cg.height) {
            for x in 16..<min(140, cg.width) {
                let off = (y * cg.width + x) * 4
                let r = Int(pixels[off]), b = Int(pixels[off + 2])
                if b > r + 40 && b > 140 { blueCount += 1 }
            }
        }
        XCTAssertGreaterThan(blueCount, 400, "Home cold launch mini player cover must render original colors instead of blank/tinted brown")
    }
}

@MainActor @Observable
private final class HomeAccessoryTestState {
    var tab = 0
    var state: TabBarStartupPolicy.SystemBottomAccessoryState = .restoringPlaceholder
    init() {}
}

private struct HomeAccessoryTestHost: View {
    @Bindable var model: HomeAccessoryTestState
    var body: some View {
        if #available(iOS 26.1, *) {
            TabView(selection: $model.tab) {
                Tab("首页", systemImage: "house", value: 0) {
                    Color.white.ignoresSafeArea()
                }
                Tab("资料库", systemImage: "music.note.list", value: 1) {
                    Color.white.ignoresSafeArea()
                }
            }
            .tint(Color(red: 80.0 / 255.0, green: 34.0 / 255.0, blue: 28.0 / 255.0))
            .tabViewBottomAccessory(isEnabled: model.state.isEnabled) {
                NowPlayingAccessory(onTap: {}, accessoryState: model.state)
            }
        }
    }
}
