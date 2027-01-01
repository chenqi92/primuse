import CoreGraphics
import Foundation
import Metal
import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse
#if os(iOS)
import UIKit
#endif

@MainActor
final class SharedImmersiveNowPlayingRegressionTests: XCTestCase {
    #if os(iOS)
    func testImmersiveDiscDragLeavesTheMovingNeedleToTheArm() {
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        let layout = ImmersiveDiscLayout(
            content: CGRect(x: 24, y: 84, width: 345, height: 648),
            portrait: true, hasTonearm: true, spacing: 24
        )
        let home = CGPoint(x: 0.5, y: 0.5)
        let moved = layout.translated(home, by: CGSize(width: 0, height: 42))
        for (position, offset) in [(home, CGFloat.zero), (moved, 42)] {
            let deck = layout.frame(at: position)
            for playing in [false, true] {
                let surface = ImmersiveSurfaceHitShape(deck: deck, isPlaying: playing).path(in: bounds)
                let head = CGPoint(x: playing ? 245 : 295, y: (playing ? 304 : 327) + offset)
                XCTAssertFalse(surface.contains(head))
                XCTAssertFalse(surface.contains(CGPoint(x: 315, y: 180 + offset)))
                XCTAssertTrue(surface.contains(CGPoint(x: 182, y: 261 + offset)))
                XCTAssertTrue(surface.contains(CGPoint(x: 172, y: 550)))
                XCTAssertTrue(ImmersiveSurfaceHitShape(deck: nil, isPlaying: playing).path(in: bounds).contains(head))
            }
        }
    }

    func testPausedDeckReturnsNeedleToRestAfterShortDragWithoutDisplayTicks() throws {
        let view = ProMotionTonearmUIView(frame: CGRect(x: 0, y: 0, width: 342, height: 300))
        func show(_ angle: Double?) {
            view.apply(
                stageSize: view.bounds.size, isPlaying: false, isSurfaceAwake: false,
                isLiftedForSwitch: false, isLight: false, reduceMotion: false,
                dragAngleDegrees: angle, parallaxOffset: .zero, pivotNormalized: CGPoint(x: 0.895, y: 0.185),
                framesPerSecond: 60, progressProvider: { 0.5 }
            )
        }
        show(nil)
        let arm = try XCTUnwrap(view.subviews.compactMap { $0 as? UIImageView }.last)
        let parked = arm.transform
        show(8)
        XCTAssertNotEqual(arm.transform, parked)
        show(nil)
        XCTAssertEqual(arm.transform, parked)
    }
    #endif

    // MARK: - SU-03: FrameRateGlassProbe / FrameRateMonitor

    #if os(iOS)
    func testFrameRateMonitorSuspendsAndResumesDisplaySamplingCleanly() async throws {
        let monitor = FrameRateMonitor()
        monitor.setRunning(true)
        defer { monitor.setRunning(false) }

        monitor.suspendForInactiveScene()
        XCTAssertTrue(monitor.isSamplingPausedForTesting)

        // Probe pause acts as a synchronous barrier and pauses its dedicated CADisplayLink.
        if let probe = monitor.probe {
            XCTAssertTrue(probe.isDisplayLinkPausedForTesting)
        }

        monitor.resumeForActiveScene()
        // Wait briefly for the probe runloop wakeup to apply unpause if Metal is present.
        try await Task.sleep(for: .milliseconds(20))
        if let probe = monitor.probe {
            XCTAssertFalse(probe.isDisplayLinkPausedForTesting)
        }
    }

    func testFrameRateMonitorActiveSceneFiltersToApplicationRole() {
        if let scene = FrameRateMonitor.activeScene {
            XCTAssertEqual(scene.session.role, .windowApplication)
        }
    }

    func testFrameRateHUDTracksProgressAboveTransportAndRestoresOnDismissal() throws {
        let scene = try XCTUnwrap(FrameRateHUDWindow.activeScene)
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var enabled = arguments
        enabled[FrameRateMonitor.enabledKey] = true
        defaults.setVolatileDomain(enabled, forName: UserDefaults.argumentDomain)
        defer {
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            FrameRateHUDWindow.refresh()
        }
        FrameRateHUDWindow.refresh()
        let hud = try XCTUnwrap(scene.windows.first {
            $0.windowLevel == .alert - 1 && $0.frame.size == FrameRateHUDWindow.size
        })
        let preferred = hud.frame
        let player = UIWindow(windowScene: scene)
        player.rootViewController = UIViewController()
        player.isHidden = false
        defer { player.isHidden = true }
        let controls = UIView(frame: CGRect(x: 0, y: preferred.midY, width: player.bounds.width, height: 140))
        player.addSubview(controls)
        let transport = FrameRateHUDClearance.Marker(frame: controls.bounds.offsetBy(dx: 0, dy: 75))
        transport.edge = .bottom
        controls.addSubview(transport)
        XCTAssertEqual(hud.frame.size, FrameRateHUDWindow.compactSize)
        XCTAssertFalse(hud.isUserInteractionEnabled)
        let progress = FrameRateHUDClearance.Marker(frame: CGRect(x: 20, y: 0, width: controls.bounds.width - 40, height: 54))
        progress.edge = .bottom
        controls.addSubview(progress)
        XCTAssertFalse(hud.isHidden)
        XCTAssertLessThanOrEqual(hud.frame.maxY, progress.visibleRect(in: scene).minY - 8)
        let duringHandoff = hud.frame
        let lyrics = FrameRateHUDClearance.Marker(frame: CGRect(
            x: 0, y: 126, width: player.bounds.width, height: controls.frame.minY - 126
        ))
        lyrics.edge = .lyrics
        player.addSubview(lyrics)
        XCTAssertEqual(hud.frame, duringHandoff)
        XCTAssertFalse(hud.isHidden)
        XCTAssertFalse(hud.isUserInteractionEnabled)
        XCTAssertEqual(hud.frame.size, FrameRateHUDWindow.compactSize)
        XCTAssertFalse(hud.frame.intersects(lyrics.visibleRect(in: scene)))
        XCTAssertFalse(hud.frame.intersects(progress.visibleRect(in: scene)))
        XCTAssertGreaterThanOrEqual(hud.frame.minY, player.safeAreaInsets.top)
        controls.isHidden = true
        FrameRateHUDWindow.clampIntoScene()
        XCTAssertEqual(hud.frame, duringHandoff)
        lyrics.frame = player.bounds
        FrameRateHUDWindow.clampIntoScene()
        XCTAssertTrue(hud.isHidden)
        controls.isHidden = false
        lyrics.removeFromSuperview()
        XCTAssertFalse(hud.isHidden)
        XCTAssertEqual(hud.frame, duringHandoff)
        transport.removeFromSuperview()
        FrameRateHUDWindow.clampIntoScene()
        XCTAssertEqual(hud.frame, duringHandoff)
        XCTAssertLessThanOrEqual(hud.frame.maxY, progress.visibleRect(in: scene).minY - 8)

        controls.isHidden = true
        FrameRateHUDWindow.clampIntoScene()
        XCTAssertEqual(hud.frame, preferred)
        XCTAssertTrue(hud.isUserInteractionEnabled)
        controls.removeFromSuperview()
    }

    func testFrameRateHUDWindowClampsOutOfDynamicIslandAndCornerSafeAreas() {
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        let portraitInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        let topRightOrigin = FrameRateHUDWindow.clampedOrigin(
            proposed: CGPoint(x: 390, y: 0),
            size: FrameRateHUDWindow.size,
            bounds: bounds,
            safeAreaInsets: portraitInsets
        )
        XCTAssertGreaterThanOrEqual(topRightOrigin.y, 63)
        XCTAssertLessThanOrEqual(topRightOrigin.x + FrameRateHUDWindow.size.width, bounds.maxX - 8)

        let bottomOrigin = FrameRateHUDWindow.clampedOrigin(
            proposed: CGPoint(x: -20, y: 850),
            size: FrameRateHUDWindow.size,
            bounds: bounds,
            safeAreaInsets: portraitInsets
        )
        XCTAssertGreaterThanOrEqual(bottomOrigin.x, 8)
        XCTAssertLessThanOrEqual(bottomOrigin.y + FrameRateHUDWindow.size.height, bounds.maxY - 42)

        let landscapeBounds = CGRect(x: 0, y: 0, width: 852, height: 393)
        let landscapeInsets = UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59)
        let landscapeOrigin = FrameRateHUDWindow.clampedOrigin(
            proposed: CGPoint(x: 840, y: 0),
            size: FrameRateHUDWindow.size,
            bounds: landscapeBounds,
            safeAreaInsets: landscapeInsets
        )
        XCTAssertLessThanOrEqual(landscapeOrigin.x + FrameRateHUDWindow.size.width, landscapeBounds.maxX - 67)
        XCTAssertGreaterThanOrEqual(landscapeOrigin.y, 12)
    }
    #endif

    // MARK: - SU-07: ImmersiveKineticShaderSource

    func testKineticShaderSourceHasNoReversedSmoothstepOrUnsafeDivisions() throws {
        let source = ImmersiveKineticShaderSource.source
        XCTAssertFalse(source.contains("smoothstep(0.25, 0.0"))
        XCTAssertFalse(source.contains("smoothstep(0.55, 0.0"))
        XCTAssertFalse(source.contains("smoothstep(zTail + 0.05, zTail - 0.1"))
        XCTAssertFalse(source.contains("smoothstep(cubeHalf, -cubeHalf"))
        XCTAssertTrue(source.contains("0.12 / max(ground, 0.004)"))
        XCTAssertTrue(source.contains("if (r > 1e-4)"))

        // Verify all numeric-literal smoothstep(a, b, x) calls satisfy a < b.
        let pattern = try NSRegularExpression(
            pattern: #"smoothstep\(\s*(-?[0-9]+(?:\.[0-9]+)?)\s*,\s*(-?[0-9]+(?:\.[0-9]+)?)\s*,"#
        )
        let nsSource = source as NSString
        let matches = pattern.matches(in: source, range: NSRange(location: 0, length: nsSource.length))
        for match in matches {
            let edge0 = Double(nsSource.substring(with: match.range(at: 1)))!
            let edge1 = Double(nsSource.substring(with: match.range(at: 2)))!
            XCTAssertLessThan(edge0, edge1, "Reversed smoothstep found: \(nsSource.substring(with: match.range))")
        }

        // Compile the MSL library when a Metal device is available.
        if let device = MTLCreateSystemDefaultDevice() {
            let library = try device.makeLibrary(source: source, options: nil)
            XCTAssertNotNil(library.makeFunction(name: ImmersiveKineticShaderSource.vertexFunction))
            for scene in ImmersiveKineticScene.allCases {
                XCTAssertNotNil(
                    library.makeFunction(name: ImmersiveKineticShaderSource.fragmentFunction(for: scene)),
                    "Missing fragment function for \(scene.rawValue)"
                )
            }
        }
    }

    // MARK: - SU-08: ImmersiveKineticMetalBackdrop pipeline waiter coordination

    func testKineticPipelineWaitersRetainPausedCallbackDuringPrewarmAndDeduplicate() {
        final class Token {}
        var waiters = ImmersiveKineticPipelineWaiters<ImmersiveKineticScene>()
        let rendererA = Token()
        let rendererB = Token()
        let idA = ObjectIdentifier(rendererA)
        let idB = ObjectIdentifier(rendererB)

        // Prewarm starts compiling a scene without a renderer callback.
        XCTAssertTrue(waiters.registerPipelineWaiter(for: .marbleDrop, requesterID: nil, ready: nil))

        // While compilation is still running, a paused renderer requests the same scene.
        var aCalls = 0
        var bCalls = 0
        XCTAssertFalse(waiters.registerPipelineWaiter(for: .marbleDrop, requesterID: idA) { aCalls += 1 })
        // Duplicate request from the same renderer overwrites instead of accumulating.
        XCTAssertFalse(waiters.registerPipelineWaiter(for: .marbleDrop, requesterID: idA) { aCalls += 1 })
        XCTAssertFalse(waiters.registerPipelineWaiter(for: .marbleDrop, requesterID: idB) { bCalls += 1 })

        let drained = waiters.drainPipelineWaiters(for: .marbleDrop)
        XCTAssertEqual(drained.count, 2)
        for callback in drained { callback() }
        XCTAssertEqual(aCalls, 1)
        XCTAssertEqual(bCalls, 1)

        // Library waiter deduplicates repeated frames and keeps the latest scene.
        var libCalls = 0
        waiters.registerLibraryWaiter(requesterID: idA, scene: .rainGlass) { libCalls += 1 }
        waiters.registerLibraryWaiter(requesterID: idA, scene: .neonDrive) { libCalls += 1 }
        let libraryPending = waiters.drainLibraryWaiters()
        XCTAssertEqual(libraryPending.count, 1)
        XCTAssertEqual(libraryPending.first?.scene, .neonDrive)
        libraryPending.first?.ready()
        XCTAssertEqual(libCalls, 1)
    }

    // MARK: - SU-11: ImmersiveWatercolorTheaterScene frame rate cap

    func testWatercolorTheaterCapsDisplayRateToSixtyHz() {
        let displayInterval = ImmersiveWatercolorTheaterScene<EmptyView>.resolvedFrameInterval(
            frameRate: .display,
            base: 1.0 / 30,
            isPlaying: true
        )
        XCTAssertEqual(displayInterval, 1.0 / 60, accuracy: 0.0001)

        let balancedInterval = ImmersiveWatercolorTheaterScene<EmptyView>.resolvedFrameInterval(
            frameRate: .balanced,
            base: 1.0 / 30,
            isPlaying: true
        )
        XCTAssertEqual(balancedInterval, 1.0 / 30, accuracy: 0.0001)

        let pausedInterval = ImmersiveWatercolorTheaterScene<EmptyView>.resolvedFrameInterval(
            frameRate: .display,
            base: 1.0 / 30,
            isPlaying: false
        )
        XCTAssertEqual(pausedInterval, 1.0 / 15, accuracy: 0.0001)
    }

    // MARK: - SU-13: KaraokeStageView activate -> deactivate -> activate on same song

    func testKaraokeStageSessionLifecycleRestartsFreshSessionForSameSong() throws {
        let player = AudioPlayerService(activateAudioSession: { _ in })
        let song = Song(
            id: "karaoke-restart-1", title: "Track", duration: 180,
            fileFormat: .mp3, filePath: "/k.mp3", sourceID: "src"
        )
        player.currentSong = song

        var session: KaraokeSession?
        KaraokeStageView.activateSession(&session, player: player)
        let first = try XCTUnwrap(session)
        XCTAssertTrue(first.isActive)
        XCTAssertEqual(first.songID, song.id)

        KaraokeStageView.deactivateSession(&session)
        XCTAssertFalse(first.isActive)
        XCTAssertNil(session)

        KaraokeStageView.activateSession(&session, player: player)
        let second = try XCTUnwrap(session)
        XCTAssertTrue(second !== first)
        XCTAssertTrue(second.isActive)
        XCTAssertEqual(second.songID, song.id)
        KaraokeStageView.deactivateSession(&session)
    }

    // MARK: - SU-15: AudioPlayerService.toggleDislike(for:) uses snapshotted song properties

    func testToggleDislikeUsesSnapshottedMusicSongWhenLivePlaybackMovedToRadio() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dislike-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let musicSong = Song(
            id: "music-snap-1", title: "Music", duration: 180,
            fileFormat: .flac, filePath: "/music.flac", sourceID: "src-local"
        )
        let radioSong = Song(
            id: RadioStation.playbackSongIDPrefix + "station-1", title: "Radio", duration: 0,
            fileFormat: .mp3, filePath: "https://example.com/live.mp3", sourceID: RadioStation.playbackSourceID
        )
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"), catalogMirroring: .automatic)
        library.addSongs([musicSong], affectedSourceIDs: ["src-local"])
        for _ in 0..<200 where library.song(id: musicSong.id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(library.song(id: musicSong.id))

        let player = AudioPlayerService(library: library, activateAudioSession: { _ in })
        player.currentSong = radioSong
        player.playbackKind = .liveRadio
        player.currentItemIsSpokenWord = true

        player.toggleDislike(for: musicSong)
        XCTAssertTrue(library.isDisliked(songID: musicSong.id))
        XCTAssertEqual(player.currentSong?.id, radioSong.id)

        // Radio song itself must not be disliked.
        player.toggleDislike(for: radioSong)
        XCTAssertFalse(library.isDisliked(songID: radioSong.id))
    }

    // MARK: - SU-16: ProgressScrubSession RTL playhead hit testing

    func testProgressScrubSessionStartingHitsPlayheadAtRightEdgeInRTL() {
        let frame = CGRect(x: 20, y: 500, width: 200, height: 44)
        // Touching near the right edge (maxX = 220) in RTL at 0:00 should anchor on playhead.
        var session = ProgressScrubSession.starting(
            interactionID: "track-1",
            edgeSwipeZone: nil,
            startGlobalX: 215,
            trackFrame: frame,
            value: 0,
            duration: 200,
            isRightToLeft: true
        )
        session.update(
            horizontalTranslation: NowPlayingInteractionPolicy.logicalHorizontalTranslation(-40, isRightToLeft: true),
            verticalTranslation: 0,
            location: NowPlayingInteractionPolicy.localTrackPosition(
                globalX: 175, trackMinX: 20, trackMaxX: 220, isRightToLeft: true
            ),
            trackWidth: 200,
            duration: 200
        )
        XCTAssertEqual(session.preview ?? -1, 40, accuracy: 0.01)
    }

    // MARK: - SU-17: MusicVideoOrientationController iPhone Plus / Pro Max landscape restore

    #if os(iOS)
    func testInlineMusicVideoFadesAndTappingRestartsTheFullInterval() throws {
        var control = InlineMusicVideoVisibility()
        let opening = try XCTUnwrap(control.countdown(pinned: false))
        control.expire(opening, pinned: false)
        XCTAssertFalse(control.isShown)
        XCTAssertNil(control.countdown(pinned: false))
        control.toggle()
        control.expire(opening, pinned: false)
        XCTAssertTrue(control.isShown)
        let second = try XCTUnwrap(control.countdown(pinned: false))
        control.toggle()
        XCTAssertFalse(control.isShown)
        control.toggle()
        control.expire(second, pinned: false)
        XCTAssertTrue(control.isShown)
        control.expire(try XCTUnwrap(control.countdown(pinned: false)), pinned: false)
        XCTAssertFalse(control.isShown)
    }

    func testInlineMusicVideoProtectsFocusAndNewTracksFromAnOldTimeout() throws {
        var control = InlineMusicVideoVisibility()
        let previous = try XCTUnwrap(control.countdown(pinned: false))
        XCTAssertNil(control.countdown(pinned: true))
        control.expire(previous, pinned: true)
        XCTAssertTrue(control.isShown)
        control.reveal()
        control.expire(previous, pinned: false)
        XCTAssertTrue(control.isShown)
        XCTAssertNotEqual(control.countdown(pinned: false), previous)
    }

    func testMusicVideoOrientationAllowsLandscapeIPhonePlusAndRejectsRegularCanvas() {
        XCTAssertTrue(MusicVideoOrientationController.canRequestPhoneOrientation(
            idiom: .phone, horizontal: .compact, vertical: .regular
        ))
        XCTAssertTrue(MusicVideoOrientationController.canRequestPhoneOrientation(
            idiom: .phone, horizontal: .compact, vertical: .compact
        ))
        // iPhone Plus / Pro Max in landscape has regular width and compact height.
        XCTAssertTrue(MusicVideoOrientationController.canRequestPhoneOrientation(
            idiom: .phone, horizontal: .regular, vertical: .compact
        ))
        // Unfolded foldable inner screen & iPad are regular × regular.
        XCTAssertFalse(MusicVideoOrientationController.canRequestPhoneOrientation(
            idiom: .phone, horizontal: .regular, vertical: .regular
        ))
        XCTAssertFalse(MusicVideoOrientationController.canRequestPhoneOrientation(
            idiom: .pad, horizontal: .regular, vertical: .regular
        ))
    }
    #endif

    // MARK: - SU-20 & SU-50: NowPlayingCarousel display link halt & bounded LRU similar cache

    #if os(iOS)
    func testCarouselSimilarCacheEnforcesLRULimitAndClears() {
        var cache = NowPlayingCarouselSimilarCache(limit: 3)
        let song = Song(
            id: "s1", title: "Track", duration: 180, fileFormat: .flac, filePath: "/a.flac", sourceID: "src"
        )
        cache.storeLastFmSongs([song], for: "a")
        cache.storeLastFmSongs([song], for: "b")
        cache.storeLastFmSongs([song], for: "c")
        // Touch "a" so "b" becomes least recently used.
        XCTAssertNotNil(cache.lastFmSongs(for: "a"))
        cache.storeLastFmSongs([song], for: "d")

        XCTAssertEqual(cache.lastFmCount, 3)
        XCTAssertNil(cache.lastFmSongs(for: "b"))
        XCTAssertNotNil(cache.lastFmSongs(for: "a"))
        XCTAssertNotNil(cache.lastFmSongs(for: "c"))
        XCTAssertNotNil(cache.lastFmSongs(for: "d"))

        cache.clear()
        XCTAssertEqual(cache.lastFmCount, 0)
        XCTAssertEqual(cache.localCount, 0)
    }

    func testCarouselHaltDisplayMotionStopsSettlingLinkAndResetClearsSimilarCache() {
        let state = NowPlayingCarouselState()
        state.pages = [.panel(.sound), .player, .panel(.explore)]
        let song = Song(
            id: "s1", title: "Track", duration: 180, fileFormat: .flac, filePath: "/a.flac", sourceID: "src"
        )
        state.similarCache.storeLastFmSongs([song], for: "seed")
        state.nudge(to: 0.25)
        XCTAssertTrue(state.isSettling || state.hasActiveDisplayLink)

        state.haltDisplayMotion()
        XCTAssertFalse(state.isDragging)
        XCTAssertFalse(state.isSettling)
        XCTAssertFalse(state.hasActiveDisplayLink)
        XCTAssertEqual(state.offset, 0, accuracy: 0.0001)

        state.reset()
        XCTAssertEqual(state.similarCache.lastFmCount, 0)
    }
    #endif

    // MARK: - SU-22: MarqueeText RTL logical offset renders seamless loop without blank gap

    func testMarqueeScrollOffsetPreservesVisibleContentAcrossRTLLoop() throws {
        XCTAssertEqual(MarqueeText.scrollOffset(distance: 140, progress: 0.5), -70)
        XCTAssertEqual(MarqueeText.scrollOffset(distance: 140, progress: 1.0), -140)

        let size = CGSize(width: 80, height: 24)
        func sample(offset: CGFloat) -> some View {
            Color.clear
                .frame(width: size.width, height: size.height)
                .overlay(alignment: .leading) {
                    HStack(spacing: 20) {
                        Rectangle().fill(Color.white).frame(width: 120, height: size.height)
                        Rectangle().fill(Color.white).frame(width: 120, height: size.height)
                    }
                    .fixedSize()
                    .offset(x: offset)
                }
                .clipped()
                .background(Color.black)
                .environment(\.layoutDirection, .rightToLeft)
        }

        let startCoverage = try Self.whitePixelCoverage(
            of: sample(offset: MarqueeText.scrollOffset(distance: 140, progress: 0)), size: size
        )
        let midCoverage = try Self.whitePixelCoverage(
            of: sample(offset: MarqueeText.scrollOffset(distance: 140, progress: 0.5)), size: size
        )
        let endCoverage = try Self.whitePixelCoverage(
            of: sample(offset: MarqueeText.scrollOffset(distance: 140, progress: 1)), size: size
        )
        let invertedBugCoverage = try Self.whitePixelCoverage(of: sample(offset: 140), size: size)

        XCTAssertGreaterThan(startCoverage, 0.9)
        XCTAssertGreaterThan(midCoverage, 0.55)
        XCTAssertLessThan(midCoverage, 0.85)
        XCTAssertGreaterThan(endCoverage, 0.9)
        XCTAssertLessThan(invertedBugCoverage, 0.01)
    }

    private static func whitePixelCoverage(of view: some View, size: CGSize) throws -> Double {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        let cgImage = try XCTUnwrap(renderer.cgImage)
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var bright = 0
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[pixel] > 200 && bytes[pixel + 1] > 200 && bytes[pixel + 2] > 200 {
                bright += 1
            }
        }
        return Double(bright) / Double(max(1, width * height))
    }

    // MARK: - SU-23: MotionCoverImportController generation token & bounded controllers

    func testMotionCoverImportControllerRejectsStaleGenerationProgressAndReleasesIdleEntries() async {
        let owner = MotionCoverOwner.song("test-motion-gen-\(UUID().uuidString)")
        let controller = MotionCoverImportController.shared(for: owner)
        let firstGeneration = controller.runForTesting { _ in
            try await Task.sleep(for: .seconds(5))
            return nil
        }
        let secondGeneration = controller.runForTesting { _ in
            try await Task.sleep(for: .milliseconds(80))
            return nil
        }

        // Late 95% progress from the superseded first generation must not poison the second import.
        controller.applyProgress(0.95, forGeneration: firstGeneration)
        XCTAssertEqual(controller.progress, 0, accuracy: 0.0001)

        controller.applyProgress(0.25, forGeneration: secondGeneration)
        XCTAssertEqual(controller.progress, 0.25, accuracy: 0.0001)

        controller.cancel()
        try? await Task.sleep(for: .milliseconds(30))
        MotionCoverImportController.releaseIfIdle(for: owner)

        // Multi-window retention: opening editor B must NOT evict editor A's observed idle controller while under cap.
        let ownerA = MotionCoverOwner.song("multi-win-a-\(UUID().uuidString)")
        let ownerB = MotionCoverOwner.song("multi-win-b-\(UUID().uuidString)")
        let controllerA = MotionCoverImportController.shared(for: ownerA)
        let controllerB = MotionCoverImportController.shared(for: ownerB)
        XCTAssertTrue(MotionCoverImportController.shared(for: ownerA) === controllerA)
        XCTAssertTrue(MotionCoverImportController.shared(for: ownerB) === controllerB)
        MotionCoverImportController.releaseIfIdle(for: ownerA)
        MotionCoverImportController.releaseIfIdle(for: ownerB)

        // Creating more than maxRetainedIdleControllers without release must still stay bounded via LRU eviction.
        let overflowOwners = (0..<45).map { MotionCoverOwner.song("idle-bound-\($0)-\(UUID().uuidString)") }
        for idleOwner in overflowOwners {
            _ = MotionCoverImportController.shared(for: idleOwner)
        }
        XCTAssertLessThanOrEqual(
            MotionCoverImportController.cachedControllerCountForTesting,
            MotionCoverImportController.maxRetainedIdleControllers
        )
        for idleOwner in overflowOwners {
            MotionCoverImportController.releaseIfIdle(for: idleOwner)
        }
    }

    // MARK: - SU-24: SongPlaybackRangeTrack non-zero playableBounds mapping

    func testSongPlaybackRangeTrackMapsPlayableBoundsWithNonZeroLowerBound() {
        let bounds = SongPlaybackRangeTrack.resolvedBounds(songDuration: 240, playableBounds: 30...180)
        XCTAssertEqual(bounds, 30...180)
        XCTAssertEqual(SongPlaybackRangeTrack.normalizedFraction(for: 30, in: bounds), 0, accuracy: 0.0001)
        XCTAssertEqual(SongPlaybackRangeTrack.normalizedFraction(for: 105, in: bounds), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SongPlaybackRangeTrack.normalizedFraction(for: 180, in: bounds), 1, accuracy: 0.0001)
        XCTAssertEqual(SongPlaybackRangeTrack.time(forFraction: 0, in: bounds), 30, accuracy: 0.0001)
        XCTAssertEqual(SongPlaybackRangeTrack.time(forFraction: 0.5, in: bounds), 105, accuracy: 0.0001)
    }

    // MARK: - SU-48: ReplayGainAnalysisPresentation stops polling on unavailable / background

    func testReplayGainPresentationStopsImmediatelyWhenUnsupportedUnavailableOrInactive() async {
        @MainActor final class Counter { var value = 0 }
        let song = Song(
            id: "rg-test", title: "Track", duration: 180, fileFormat: .mp3, filePath: "/rg.mp3", sourceID: "src"
        )
        let info = ReplayGainPlaybackInfo(enabled: true)
        let presentation = ReplayGainAnalysisPresentation()

        let statusCalls = Counter()
        let waitCalls = Counter()
        await presentation.observe(
            song: song,
            info: info,
            isSceneActive: true,
            statusProvider: { _ in
                await MainActor.run { statusCalls.value += 1 }
                return (.unavailable, 1)
            },
            waitForChange: { rev in
                await MainActor.run { waitCalls.value += 1 }
                return rev + 1
            },
            supportsAnalysis: { _ in false }
        )
        XCTAssertEqual(statusCalls.value, 1)
        XCTAssertEqual(waitCalls.value, 0)

        // Inactive scene does not query at all.
        let inactiveCalls = Counter()
        await presentation.observe(
            song: song,
            info: info,
            isSceneActive: false,
            statusProvider: { _ in
                await MainActor.run { inactiveCalls.value += 1 }
                return (.queued, 1)
            },
            waitForChange: { $0 },
            supportsAnalysis: { _ in true }
        )
        XCTAssertEqual(inactiveCalls.value, 0)
    }

    // MARK: - SU-52: wideLyricsInsets includes top/bottom safe area

    func testWideLyricsInsetsIncludesSafeAreasWhenExpanded() {
        let safe = EdgeInsets(top: 24, leading: 12, bottom: 34, trailing: 12)
        let insets = NowPlayingView.wideLyricsInsets(width: 1024, safeInsets: safe, topSafeArea: 24, expanded: true)
        XCTAssertEqual(insets.top, 80)
        XCTAssertEqual(insets.bottom, 122)
    }

    // MARK: - SU-62: TrackSpectrogramImageCache memoizes CGImage across selection taps

    func testTrackSpectrogramImageCacheBuildsOncePerInspection() throws {
        let analyzer = try TrackInspectionAnalyzer(sampleRate: 44_100, channels: 2)
        let pcm = (0..<8_192).map { index -> Float in
            sin(Float(index) * 2 * .pi * 440 / 44_100) * 0.5
        }
        try pcm.withUnsafeBufferPointer { buffer in
            try analyzer.append(left: buffer, right: buffer)
        }
        let inspection = try analyzer.finish()
        let cache = TrackSpectrogramImageCache()
        let first = cache.image(for: inspection, builder: TrackSpectrogram.makeImage(for:))
        let second = cache.image(for: inspection, builder: TrackSpectrogram.makeImage(for:))
        XCTAssertNotNil(first)
        XCTAssertTrue(first === second)
        XCTAssertEqual(cache.buildCount, 1)
    }

    // MARK: - SU-64: CoverFlowArtworkCache byte cost limit & memory pressure purge

    func testCoverFlowArtworkCacheHasCostLimitAndPurgesOnMemoryPressure() throws {
        let cache = CoverFlowArtworkCache()
        XCTAssertGreaterThan(cache.totalCostLimit, 0)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        cache.insert(image, source: image, forKey: "cover-key")
        XCTAssertNotNil(cache.image(forKey: "cover-key"))

        NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
        XCTAssertNil(cache.image(forKey: "cover-key"))
    }

    // MARK: - SU-65: MascotLaunchDisplay breaks retain cycle & stops on nil sequence

    #if os(iOS)
    func testMascotLaunchDisplayStopsWhenSequenceClearedAndDeallocates() {
        var seq: MascotLaunchSequence? = MascotLaunchSequence(style: .animated, startedAt: 0)
        var elapsed: TimeInterval = 0
        weak var weakDisplay: MascotLaunchDisplay?

        autoreleasepool {
            let display = MascotLaunchDisplay()
            weakDisplay = display
            display.start(
                sequence: Binding(get: { seq }, set: { seq = $0 }),
                elapsed: Binding(get: { elapsed }, set: { elapsed = $0 })
            )
            XCTAssertTrue(display.isRunningForTesting)

            seq = nil
            display.stepForTesting(at: 1.0)
            XCTAssertFalse(display.isRunningForTesting)
        }
        XCTAssertNil(weakDisplay)
    }
    #endif

    // MARK: - SU-67: PMSheetFittingState resets adjustment budget on height / dynamic type changes

    #if os(iOS)
    func testPMSheetFittingStateResetsBudgetOnWindowResizeAndDynamicTypeChange() {
        var state = PMSheetFittingState()
        // Exhaust all 4 adjustments under constant fullSheetHeight = 700.
        XCTAssertTrue(state.fit(requiredHeight: 420, visibleHeight: 350, bottomSafeArea: 34, fullSheetHeight: 700))
        XCTAssertTrue(state.fit(requiredHeight: 460, visibleHeight: 420, bottomSafeArea: 34, fullSheetHeight: 700))
        XCTAssertTrue(state.fit(requiredHeight: 500, visibleHeight: 460, bottomSafeArea: 34, fullSheetHeight: 700))
        XCTAssertTrue(state.fit(requiredHeight: 540, visibleHeight: 500, bottomSafeArea: 34, fullSheetHeight: 700))
        XCTAssertEqual(state.adjustments, PMSheetFittingState.maxAdjustments)
        // 5th adjustment at the same window height is blocked.
        XCTAssertFalse(state.fit(requiredHeight: 580, visibleHeight: 540, bottomSafeArea: 34, fullSheetHeight: 700))

        // Rotating or resizing iPad Split View changes fullSheetHeight -> resets budget and allows refitting.
        XCTAssertTrue(state.fit(requiredHeight: 580, visibleHeight: 400, bottomSafeArea: 20, fullSheetHeight: 520))
        XCTAssertEqual(state.adjustments, 1)
        XCTAssertTrue(state.fillsHeight)

        // Dynamic Type change explicitly resets budget.
        state.resetBudget()
        XCTAssertEqual(state.adjustments, 0)
    }
    #endif
}
