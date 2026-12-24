import PrimuseKit
import SwiftUI
import XCTest
@testable import Primuse

@Observable
@MainActor
private final class RenderHostTestDriver {
    var step = 1
    var isShowing = true
    var prefersLight = false
    var isInteractive = true
    var coversUnderlying = false
    var capsule = CGRect(x: 16, y: 740, width: 360, height: 56)
    var scheme: ColorScheme = .light
    var phase: ScenePhase = .active
}

@Observable
@MainActor
private final class CoveredScopeTestDriver {
    var isCovered = false
}

@Observable
@MainActor
private final class PlayerMountDriver {
    var presented = false
    var covering = false
    var request = UUID()
}

@MainActor
final class TransitionFrameRateFixTests: XCTestCase {
    func testMiniArtworkFollowsOnlyAdjacentQueueSlotsAndRejectsStaleShuffleState() {
        let songs = (0..<5).map {
            Song(id: "card-\($0)", title: "City Lights \($0)", fileFormat: .aac,
                 filePath: "\($0)", sourceID: $0 == 4 ? AppleMusicLibraryService.systemSourceID : "local")
        }
        let entries = [0, 1, 2, 1, 3, 4, 2].map { QueueEntry(song: songs[$0]) }
        func targets(_ index: Int, order: [Int]? = nil, at position: Int = 0, wraps: Bool = false) -> [String] {
            MiniPlayerArtworkPrewarm.neighbours(
                entries: entries, current: index, songID: entries[index].song.id,
                order: order, position: position, wraps: wraps
            ).map(\.id)
        }
        XCTAssertEqual(targets(1), ["card-2", "card-0"])
        XCTAssertEqual(targets(2), ["card-1"])
        XCTAssertEqual(targets(6), [])
        XCTAssertEqual(targets(6, wraps: true), ["card-0"])
        let shuffled = [2, 1, 4, 0, 3, 5, 6]
        XCTAssertEqual(targets(1, order: shuffled, at: 1), ["card-3", "card-2"])
        XCTAssertEqual(targets(1, order: shuffled, at: 2), [])
        XCTAssertEqual(targets(6, order: shuffled, at: 6, wraps: true), [])
        XCTAssertEqual(targets(1, order: [-1, 1, 999], at: 1), [])
    }

    func testWidgetCoverReusesEncodedBytesAcrossSkipsAndSeparatesStylesAndReplacements() throws {
        let cache = WidgetPlaybackCoverCache()
        var renders = 0
        func cover(_ content: UInt8, _ pixels: Int = 300, whole: Bool = false) throws -> Data {
            try XCTUnwrap(cache.jpeg(from: Data([content]), pixelSize: pixels, keepsWholeCover: whole) { _, _, _ in
                renders += 1
                return Data([UInt8(renders)])
            })
        }
        let first = try cover(1)
        XCTAssertNotEqual(try cover(2), first)
        XCTAssertEqual(try cover(1), first)
        XCTAssertEqual(renders, 2)
        XCTAssertNotEqual(try cover(1, 600), first)
        XCTAssertNotEqual(try cover(1, whole: true), first)
        XCTAssertEqual(try cover(1), first)
        for content in UInt8(3)...5 { _ = try cover(content) }
        XCTAssertNotEqual(try cover(1), first)
        XCTAssertNil(cache.jpeg(from: Data([6]), pixelSize: 300, keepsWholeCover: false) { _, _, _ in nil })
        XCTAssertNotNil(try cover(6))
    }

    func testChangingSongsUpdatesLyricsWithoutWritingColorToTheRootEnvironment() async throws {
        struct Probe: View {
            @PlayerLyricsTint private var color
            @Environment(\.playerLyricsArtworkTint) private var explicitTint
            let update: (PlayerLyricsArtworkTint?, PlayerLyricsArtworkTint?) -> Void

            var body: some View {
                Color.clear.onChange(of: color, initial: true) { _, tint in update(tint, explicitTint) }
            }
        }
        let theme = ThemeService()
        let first = PlayerLyricsArtworkTint(red: 0.9, green: 0.1, blue: 0.1)
        let second = PlayerLyricsArtworkTint(red: 0.1, green: 0.2, blue: 0.8)
        theme.debugSetLyricsArtworkTint(first)
        var seen: [PlayerLyricsArtworkTint?] = []
        let root = Probe { color, explicit in
            XCTAssertNil(explicit)
            seen.append(color)
        }.modifier(PlayerLyricsArtworkTintProvider(theme: theme))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: root)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<40 where seen.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        theme.debugSetLyricsArtworkTint(second)
        for _ in 0..<40 where seen.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        theme.debugSetLyricsArtworkTint(nil)
        for _ in 0..<40 where seen.count < 3 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(seen, [first, second, nil])
    }

    func testLeavingExploreDuringCarouselMovementCancelsSupplementaryLookup() async throws {
        UserScrollActivityMonitor.shared.recordInteraction(lasting: 0.3)
        let lookup = Task { await NowPlayingCarouselExploreFace.canStartLookup() }
        try await Task.sleep(for: .milliseconds(50))
        lookup.cancel()
        let started = await lookup.value
        XCTAssertFalse(started)
        let settled = await NowPlayingCarouselExploreFace.canStartLookup()
        XCTAssertTrue(settled)
    }

    func testOpeningDuringPreparationDoesNotWaitForAnIdleScrollWindow() async {
        let preparation = PlayerOverlayPreparation()
        UserScrollActivityMonitor.shared.recordInteraction()
        let pending = Task { await preparation.prepareWhileIdle() }
        await Task.yield()
        XCTAssertFalse(preparation.hasLayout)
        XCTAssertFalse(preparation.hasControls)
        preparation.finish()
        XCTAssertTrue(preparation.hasLayout)
        XCTAssertTrue(preparation.hasControls)
        pending.cancel()
        await pending.value
        XCTAssertTrue(preparation.hasControls)
    }

    func testOnlyQuickReopensGetExtraTimeBeforeDormancy() {
        func delay(_ time: Duration?, canReuse: Bool = true) -> Duration {
            PlayerCoveredSettlePolicy.dormancyDelay(sinceEntrance: time, canReuse: canReuse)
        }
        let ordinary = delay(.seconds(15))
        XCTAssertLessThan(ordinary, .milliseconds(500))
        XCTAssertEqual(delay(nil), ordinary)
        XCTAssertEqual(delay(.seconds(1), canReuse: false), ordinary)
        XCTAssertGreaterThan(delay(.seconds(1)), .seconds(1))
        XCTAssertLessThan(delay(.seconds(1)), .milliseconds(1_500))
    }

    func testReopenWinsWhenTheOldSpringLandsBeforeTheNextViewUpdate() {
        let activity = PlayerOverlayActivity()
        let first = UUID()
        let second = UUID()
        var state = PlayerOverlayDismissalState()
        activity.willPresent(first)
        activity.didSettle()
        let old = state.begin()
        activity.willDismiss()

        XCTAssertFalse(activity.finishDismissal(&state, generation: old, latestRequest: second))
        XCTAssertTrue(state.isDismissing)
        activity.willPresent(second)
        state.cancelForSystemInterruption()
        let fresh = state.begin()
        activity.willDismiss()
        XCTAssertEqual(activity.visibleDuration, .zero)
        XCTAssertFalse(activity.finishDismissal(&state, generation: old, latestRequest: second))
        XCTAssertTrue(activity.finishDismissal(&state, generation: fresh, latestRequest: second))
        XCTAssertFalse(activity.finishDismissal(&state, generation: fresh, latestRequest: second))
    }

    func testPlayerReuseWindowExcludesTheClosingSpringAndResetsOnReopen() {
        let activity = PlayerOverlayActivity()
        let start = ContinuousClock.now
        activity.willDismiss(at: start)
        XCTAssertNil(activity.visibleDuration)

        activity.didSettle(at: start)
        activity.willDismiss(at: start + .milliseconds(1_950))
        let quick = PlayerCoveredSettlePolicy.dormancyDelay(sinceEntrance: activity.visibleDuration, canReuse: true)
        XCTAssertGreaterThan(quick, .seconds(1))
        activity.didSettle(at: start + .seconds(3))
        XCTAssertNil(activity.visibleDuration)
        activity.willDismiss(at: start + .seconds(8))
        XCTAssertLessThan(PlayerCoveredSettlePolicy.dormancyDelay(
            sinceEntrance: activity.visibleDuration, canReuse: true
        ), .milliseconds(500))
    }

    func testIdlePlayerStaysInertUntilFirstTapAndReleasesOnEmptyQueue() async throws {
        try await checkIdlePlayer(isPlaying: true)
    }

    func testRestoredPausedPlayerPreparesWithoutStartingAudioAndReusesTheSameStage() async throws {
        try await checkIdlePlayer(isPlaying: false)
    }

    func testHiddenLyricsWaitForThePullButOpeningThemDoesNotWaitForIdle() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let motion = NowPlayingSurfaceMotion()
        let presentation = NowPlayingLyricsPresentation()
        motion.isDragging = true
        var appearances = 0
        var disappearances = 0
        let root = Color.clear.modifier(PlayerLyricsViewportOverlay(
            isActive: true, presentation: presentation, prewarmMotion: motion, prewarmsLyrics: true
        ) { _ in
            Color.clear.onAppear { appearances += 1 }.onDisappear { disappearances += 1 }
        })
        let host = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(appearances, 0)
        UserScrollActivityMonitor.shared.recordInteraction()
        motion.isDragging = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(appearances, 0)
        presentation.isVisible = true
        for _ in 0..<10 where appearances == 0 { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(appearances, 1)
        presentation.isVisible = false
        motion.isDismissing = true
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(appearances, 1)
        XCTAssertEqual(disappearances, 0)
    }

    func testShowingLyricsBypassesAnInterruptedHiddenLayoutAndRestoresAllLines() async {
        let presentation = NowPlayingLyricsPresentation()
        presentation.hiddenRowLimit = 9
        XCTAssertEqual(presentation.rowCount(for: 24), 9)
        XCTAssertEqual(presentation.rowCount(for: 5), 5)
        UserScrollActivityMonitor.shared.recordInteraction()
        let preparing = Task { await presentation.prepareHiddenRows(count: 24) }
        await Task.yield()
        preparing.cancel()
        await preparing.value
        presentation.isVisible = true
        XCTAssertEqual(presentation.rowCount(for: 24), 24)
        await presentation.prepareHiddenRows(count: 24)
        presentation.isVisible = false
        XCTAssertEqual(presentation.rowCount(for: 24), 24)
    }

    func testLazyLyricsStayEmptyDuringSwipesAndOpeningBypassesTheWait() async throws {
        let presentation = NowPlayingLyricsPresentation()
        presentation.hiddenRowLimit = 0
        UserScrollActivityMonitor.shared.recordInteraction(lasting: 0.3)
        let preparing = Task { await presentation.prepareHiddenRows(count: 300, usesLazyRows: true) }
        defer { preparing.cancel() }
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(presentation.rowCount(for: 300), 0)
        preparing.cancel()
        await preparing.value
        XCTAssertEqual(presentation.rowCount(for: 300), 0)
        presentation.isVisible = true
        XCTAssertEqual(presentation.rowCount(for: 300), 300)
        await presentation.prepareHiddenRows(count: 300, usesLazyRows: true)
        presentation.isVisible = false
        XCTAssertEqual(presentation.rowCount(for: 300), 300)
    }

    func testHiddenLyricsWaitForCoolingAndCancelWithoutPublishingRows() async throws {
        var checks = 0
        var resumed = false
        let waiting = Task { @MainActor in
            await PlayerCoveredSettlePolicy.waitForHiddenLyrics {
                checks += 1
                return .serious
            }
            if !Task.isCancelled { resumed = true }
        }
        defer { waiting.cancel() }
        for _ in 0..<100 where checks == 0 { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertGreaterThan(checks, 0)
        XCTAssertFalse(resumed)
        waiting.cancel()
        await waiting.value
        XCTAssertFalse(resumed)

        var attempts = 0
        await PlayerCoveredSettlePolicy.waitForHiddenLyrics {
            attempts += 1
            return attempts == 1 ? .critical : .fair
        }
        XCTAssertEqual(attempts, 2)
    }

    #if DEBUG
    func testInterruptingFirstExpansionKeepsThePausedStageForTheNextTap() async throws {
        try await checkIdlePlayer(isPlaying: false, interruptFirstExpansion: true)
    }
    #endif

    private func checkIdlePlayer(isPlaying: Bool, interruptFirstExpansion: Bool = false) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let services = AppServices.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = makePlaylistFixtureLibrary(at: directory)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = PlaybackSettingsStore(defaults: defaults)
        let player = AudioPlayerService(library: library, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in XCTFail("Preparing a player must not start audio") })
        player.currentSong = Song(id: "lantern", title: "Lantern", duration: 180, fileFormat: .flac,
            filePath: directory.appendingPathComponent("lantern.flac").path, sourceID: "fixture")
        player.duration = 180
        player.isLoading = !interruptFirstExpansion
        player.isPlaying = isPlaying
        @Bindable var driver = PlayerMountDriver()
        driver.presented = interruptFirstExpansion
        let root = PlayerOverlayMount(isPresented: $driver.presented, isCoveringContent: $driver.covering,
                                      presentationID: $driver.request, onOpenAlbum: { _ in }, onOpenArtist: { _ in })
            .environment(player).environment(library).environment(settings)
            .environment(services.sourceManager).environment(services.sourcesStore)
            .environment(services.scraperService).environment(services.scraperSettingsStore)
            .environment(services.themeService).environment(services.coverTintProvider)
            .environment(services.musicIntelligence).environment(services.batchRemoval)
            .environment(services.appleMusic).environment(services.dlnaRenderer)
            .environment(player.audioEngine).environment(player.equalizerService).environment(player.audioEffectsService)
            .environment(services.visualizer).environment(services.audioCacheSync).environment(services.radioStationsStore)
            .defaultAppStorage(defaults)
        let previous = scene.keyWindow
        let host = UIHostingController(rootView: root.environment(\.scenePhase, .active))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
            player.isPlaying = false
            player.currentSong = nil
            defaults.removePersistentDomain(forName: suite)
        }
        func stage() -> PlayerOverlayMorphStageView? {
            host.children.compactMap { $0.viewIfLoaded as? PlayerOverlayMorphStageView }.first
        }
        host.view.layoutIfNeeded()
        if interruptFirstExpansion {
            #if DEBUG
            for _ in 0..<120 where stage()?.isUserInteractionEnabled != true {
                try await Task.sleep(for: .milliseconds(15))
            }
            let initial = try XCTUnwrap(stage())
            XCTAssertFalse(driver.covering)
            NotificationCenter.default.post(name: .primuseDebugMinimizeNowPlaying, object: nil)
            for _ in 0..<60 where driver.presented { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(driver.presented)
            XCTAssertTrue(stage() === initial)
            #endif
        } else {
            try await Task.sleep(for: .milliseconds(1_350))
            XCTAssertNil(stage(), "Do not compete with an in-flight playback load")
            player.isLoading = false
        }
        for _ in 0..<100 where stage() == nil { try await Task.sleep(for: .milliseconds(50)) }
        let prepared = try XCTUnwrap(stage())
        XCTAssertEqual(player.isPlaying, isPlaying)
        XCTAssertFalse(driver.covering)
        XCTAssertFalse(prepared.isUserInteractionEnabled)
        XCTAssertTrue(prepared.accessibilityElementsHidden)
        XCTAssertFalse(prepared.accessibilityViewIsModal)
        driver.request = UUID()
        driver.presented = true
        for _ in 0..<80 where !driver.covering { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(driver.covering)
        XCTAssertTrue(stage() === prepared)
        XCTAssertTrue(prepared.isUserInteractionEnabled)
        XCTAssertFalse(prepared.accessibilityElementsHidden)
        if !interruptFirstExpansion {
            let start = ContinuousClock.now
            for phase in [ScenePhase.inactive, .background] {
                host.rootView = root.environment(\.scenePhase, phase)
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            let elapsed = start.duration(to: .now)
            print("Player scene transition playing=\(isPlaying) elapsed=\(elapsed)")
            XCTAssertLessThan(elapsed, .seconds(5))
            for phase in [ScenePhase.inactive, .active] {
                host.rootView = root.environment(\.scenePhase, phase)
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
            XCTAssertEqual(player.isPlaying, isPlaying)
            XCTAssertTrue(driver.presented && driver.covering)
            XCTAssertTrue(stage() === prepared)
            XCTAssertTrue(prepared.isUserInteractionEnabled)
        }
        driver.presented = false
        for _ in 0..<30 where driver.covering { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(driver.covering)
        XCTAssertTrue(stage() === prepared)
        if !isPlaying && !interruptFirstExpansion {
            NotificationCenter.default.post(name: MiniPlayerView.willTraverse, object: player)
            player.currentSong = Song(id: "harbor", title: "Harbor", fileFormat: .flac, filePath: "", sourceID: "fixture")
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(stage() === prepared, "Opening right after one skip must not rebuild the page")
            for _ in 0..<2 { NotificationCenter.default.post(name: MiniPlayerView.willTraverse, object: player) }
            for _ in 0..<40 where stage() != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(stage(), "A hidden stage must stop receiving intermediate songs")
            player.currentSong = Song(id: "spring", title: "Spring", fileFormat: .flac, filePath: "", sourceID: "fixture")
            driver.request = UUID()
            driver.presented = true
            for _ in 0..<80 where !driver.covering { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertTrue(driver.covering && stage()?.isUserInteractionEnabled == true)
            XCTAssertFalse(player.isPlaying)
            driver.presented = false
            for _ in 0..<40 where driver.covering { try await Task.sleep(for: .milliseconds(25)) }
        }
        player.currentSong = nil
        for _ in 0..<30 where stage() != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(stage())
    }

    func testOnlyBackToBackSkipsYieldTheHiddenPlayer() {
        let traversal = PlayerTraversalResidency()
        let start = ContinuousClock.now
        let bursts = [0, 3_000, 3_600, 4_200, 8_000].map { traversal.isBurst(at: start.advanced(by: .milliseconds($0))) }
        XCTAssertEqual(bursts, [false, false, true, true, false])
        traversal.didRemovePage()
        XCTAssertTrue(traversal.owesPage)
        traversal.didPresentPage()
        XCTAssertFalse(traversal.owesPage)
    }

    func testDismissalDefersLibraryPublishingBeforeThePlayerIsHidden() {
        let motion = PlayerOverlayMotion()
        motion.containerSize = CGSize(width: 393, height: 852)
        motion.capsule = CGRect(x: 16, y: 748, width: 361, height: 56)
        motion.setProgress(1)
        defer { motion.stop() }
        let start = Date()
        motion.animateDownwardDismissal(spring: Spring(duration: 0.42, bounce: 0))
        let during = start.addingTimeInterval(0.4)
        let activity = UserScrollActivityMonitor.shared.activity(now: during)
        XCTAssertGreaterThanOrEqual(activity.lastActivityAt ?? .distantPast, during)
        XCTAssertFalse(LibraryPublishTimingPolicy.isSettled(activity, now: during))
    }

    func testReversingAnActiveExpansionDefersBackgroundWorkPastTheOriginalWindow() async throws {
        let motion = PlayerOverlayMotion()
        motion.containerSize = CGSize(width: 393, height: 852)
        motion.capsule = CGRect(x: 0, y: 748, width: 393, height: 56)
        defer { motion.stop() }
        let monitor = UserScrollActivityMonitor.shared
        motion.animateExpansion(spring: Spring(duration: 0.42, bounce: 0)) {}
        let opening = monitor.activity()
        let originalDelivery = try XCTUnwrap(opening.lastActivityAt)
            .addingTimeInterval(LibraryPublishTimingPolicy.scrollSettleDelay + 0.01)
        try await Task.sleep(for: .milliseconds(60))
        motion.setOffset(CGSize(width: 0, height: 100))
        motion.animateOffset(to: .zero, spring: Spring(duration: 0.42, bounce: 0.12))
        let returning = monitor.activity()
        XCTAssertTrue(LibraryPublishTimingPolicy.isSettled(opening, now: originalDelivery))
        XCTAssertFalse(LibraryPublishTimingPolicy.isSettled(returning, now: originalDelivery))
        let nextDelivery = try XCTUnwrap(returning.lastActivityAt)
            .addingTimeInterval(LibraryPublishTimingPolicy.scrollSettleDelay + 0.01)
        XCTAssertTrue(LibraryPublishTimingPolicy.isSettled(returning, now: nextDelivery))
    }

    func testMovingPlayerDoesNotChangeOtherViewsAnimationSettings() {
        let size = CGSize(width: 393, height: 852)
        let stage = PlayerOverlayMorphStageView(frame: CGRect(origin: .zero, size: size))
        let hosted = UIView()
        stage.installHostedView(hosted)
        stage.layoutIfNeeded()
        let bar = CGRect(x: 16, y: 740, width: 361, height: 56)
        for disabled in [false, true] {
            CATransaction.begin()
            defer { CATransaction.commit() }
            CATransaction.setDisableActions(disabled)
            stage.apply(progress: 0.65, offset: .zero, capsule: bar, container: size, isIdle: false)
            XCTAssertEqual(CATransaction.disableActions(), disabled)
            XCTAssertEqual(hosted.bounds.size, size)
            stage.apply(progress: 1, offset: .zero, capsule: bar, container: size)
            XCTAssertEqual(CATransaction.disableActions(), disabled)
            XCTAssertEqual(hosted.transform, .identity)
        }
    }

    func testPlayerRenderHostSkipsRootReassignmentWhenEquatableContentAndEnvironmentMatch() async throws {
        final class Probe {
            var bodyEvaluations = 0
            var observedSchemes: [ColorScheme] = []
            var observedStates: [Int] = []
            var observedPhases: [ScenePhase] = []
            var animationChanges: [Bool] = []
            var retries = 0
        }

        struct SceneConsumer: View {
            let probe: Probe
            @Environment(\.scenePhase) private var phase

            var body: some View {
                Color.clear
                    .onChange(of: phase, initial: true) { _, value in probe.observedPhases.append(value) }
                    .modifier(ArtworkSceneObserver(onActivity: { probe.animationChanges.append($0) },
                                                   onReactivate: { probe.retries += 1 }))
            }
        }

        struct EquatableSurface: View, @MainActor Equatable {
            let step: Int
            let probe: Probe
            let instance = UUID()

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.step == rhs.step
            }

            @Environment(\.colorScheme) private var colorScheme

            var body: some View {
                let _ = { probe.bodyEvaluations += 1 }()
                SceneConsumer(probe: probe)
                    .onChange(of: colorScheme, initial: true) { _, scheme in
                        probe.observedSchemes.append(scheme)
                    }
                    .onChange(of: step, initial: true) { _, value in
                        probe.observedStates.append(value)
                    }
            }
        }

        struct Harness: View {
            let driver: RenderHostTestDriver
            let probe: Probe
            @State private var motion = PlayerOverlayMotion()

            var body: some View {
                PlayerRenderHost(
                    content: EquatableSurface(step: driver.step, probe: probe),
                    motion: motion,
                    capsule: driver.capsule,
                    containerSize: CGSize(width: 393, height: 852),
                    isShowing: driver.isShowing,
                    prefersLightStatusBar: driver.prefersLight,
                    isInteractive: driver.isInteractive,
                    coversUnderlyingContent: driver.coversUnderlying
                )
                .environment(\.colorScheme, driver.scheme)
                .environment(\.scenePhase, driver.phase)
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let driver = RenderHostTestDriver()
        let probe = Probe()
        let host = UIHostingController(rootView: Harness(driver: driver, probe: probe))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKeyAndVisible()
        }

        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let initialEvaluations = probe.bodyEvaluations
        XCTAssertGreaterThanOrEqual(initialEvaluations, 1)
        typealias Controller = PlayerRenderHostController<PlayerRenderHost<EquatableSurface>.Root>
        let controller = try XCTUnwrap(host.children.compactMap { $0 as? Controller }.first)
        let initialInstance = controller.rootView.content.instance

        // Phase / capsule / status-bar flips with identical Equatable content and environment must not re-dirty rootView.
        driver.capsule.origin.y = 736
        driver.prefersLight = true
        driver.coversUnderlying = true
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(controller.view.accessibilityViewIsModal)
        XCTAssertEqual(controller.rootView.content.instance, initialInstance)
        driver.isInteractive = false
        driver.isShowing = false
        driver.coversUnderlying = false
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(probe.bodyEvaluations, initialEvaluations)
        XCTAssertEqual(controller.rootView.content.instance, initialInstance)
        XCTAssertFalse(controller.view.isUserInteractionEnabled)
        XCTAssertTrue(controller.view.accessibilityElementsHidden)
        XCTAssertFalse(controller.view.accessibilityViewIsModal)

        // 从后台回来也会经过 inactive。麦克风要收到 background，动效只停一次、重试一次。
        for next in [ScenePhase.inactive, .background, .inactive, .active] {
            driver.phase = next
            for _ in 0..<40 where probe.observedPhases.last != next {
                host.view.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(probe.observedPhases.last, next)
            XCTAssertEqual(controller.rootView.content.instance, initialInstance)
        }
        XCTAssertEqual(probe.observedPhases, [.active, .inactive, .background, .inactive, .active])
        XCTAssertEqual(probe.animationChanges, [true, false, true])
        XCTAssertEqual(probe.retries, 1)
        XCTAssertEqual(probe.bodyEvaluations, initialEvaluations)

        // Changing a relevant environment value or Equatable content must still propagate immediately.
        driver.scheme = .dark
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(probe.observedSchemes.last, .dark)
        XCTAssertNotEqual(controller.rootView.content.instance, initialInstance)

        driver.step = 2
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(probe.observedStates.last, 2)
    }

    func testPlayerCoveredHomeScopeCoversImmediatelyAndDelaysUncoverUntilSettle() async throws {
        final class CoverProbe {
            var latest = false
        }

        struct Child: View {
            let probe: CoverProbe
            @Environment(\.playerCoversContent) private var covered

            var body: some View {
                Color.clear
                    .onChange(of: covered, initial: true) { _, value in
                        probe.latest = value
                    }
            }
        }

        struct Harness: View {
            @Bindable var driver: CoveredScopeTestDriver
            let probe: CoverProbe

            var body: some View {
                PlayerCoveredHomeScope(isCovered: $driver.isCovered) {
                    Child(probe: probe)
                }
            }
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let previousKey = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let driver = CoveredScopeTestDriver()
        let probe = CoverProbe()
        let host = UIHostingController(rootView: Harness(driver: driver, probe: probe))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKeyAndVisible()
        }

        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(probe.latest)

        driver.isCovered = true
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(probe.latest)

        driver.isCovered = false
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(probe.latest, "Uncover release stays held during dismissal spring settle")

        try await Task.sleep(for: .milliseconds(340))
        XCTAssertFalse(probe.latest, "Uncover release completes after settle window")
    }

    func testRetainedWordLyricsIgnoreInactiveRowTicksAndCatchUpAfterSleep() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let previous = scene.keyWindow
        let suite = "RetainedWordLyrics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = AudioPlayerService(playbackSettings: PlaybackSettingsStore(defaults: defaults),
                                       activateAudioSession: { _ in XCTFail("No audio should start") })
        let lines = (0..<80).map { index in
            let start = Double(index * 6)
            return LyricLine(id: "boat-\(index)", timestamp: start, text: "Silver paper boats \(index)",
                             isSynchronized: true, syllables: [
                                .init(text: "Silver ", start: start, end: start + 3),
                                .init(text: "paper boats \(index)", start: start + 3, end: start + 6)
                             ], manualTranslation: .init(text: "银色纸船 \(index)", source: .embeddedField))
        }
        let presentation = NowPlayingLyricsPresentation()
        presentation.isVisible = true
        player.currentTime = 151
        let lyrics = LyricsScrollView(
            document: PlayerLyricsDocument(lines), lyricsWritingDirection: .leftToRight, lyricsRevision: 0,
            isResolvingLyrics: false, player: player, songID: "boats", isSceneActive: true,
            presentation: presentation, preparesHiddenPosition: true, isScrapingCurrentSong: false,
            canTranscribeAudio: false, isScrapeActionUnavailable: true, onAutomaticScrape: {},
            onTranscribeAudio: {}, onBackgroundTap: {}, onShareLyricLine: { _ in },
            translatedTextByLineID: [:], translationActivity: .idle
        )
        #if DEBUG
        let probe = LyricRowBuildProbe()
        #endif
        let surface = PlayerLyricsViewportSlot()
            .modifier(PlayerLyricsViewportOverlay(isActive: true, presentation: presentation) { _ in
                lyrics.equatable()
            })
            #if DEBUG
            .environment(\.lyricRowBuildProbe, probe)
            #endif
            .defaultAppStorage(defaults)
        let host = PlayerRenderHostController(rootView: surface)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKeyAndVisible()
            defaults.removePersistentDomain(forName: suite)
        }
        func scrollView(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView($0) }.first
        }
        host.view.layoutIfNeeded()
        let container = host.stageView.bounds.size
        let bar = CGRect(x: 16, y: container.height - 110, width: container.width - 32, height: 56)
        func applyCard(_ progress: CGFloat) {
            host.stageView.apply(progress: progress, offset: .zero, capsule: bar, container: container,
                                 isIdle: progress == 1)
        }
        applyCard(1)
        for _ in 0..<40 where (scrollView(host.view)?.contentOffset.y ?? 0) < 500 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let scroll = try XCTUnwrap(scrollView(host.view))
        // 惰性列表定位时先用占位高度，等实际行高和滚动位置都稳定再开始测缩放。
        var stableSamples = 0
        var previousSize = scroll.contentSize
        var previousOffset = scroll.contentOffset
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(50))
            if scroll.contentSize == previousSize && scroll.contentOffset == previousOffset {
                stableSamples += 1
                if stableSamples == 4 { break }
            } else {
                stableSamples = 0
                previousSize = scroll.contentSize
                previousOffset = scroll.contentOffset
            }
        }
        XCTAssertEqual(stableSamples, 4)
        let firstOffset = scroll.contentOffset.y
        XCTAssertGreaterThan(firstOffset, 500)
        #if DEBUG
        let before = probe.count
        let totalBefore = DebugLyricRowBuildCounter.count
        var byPass: [ObjectIdentifier: [Int]] = [:]
        var sampleCounts = [Int]()
        probe.onBuild = { index, pass in byPass[pass, default: []].append(index) }
        XCTAssertGreaterThan(before, 0)
        #endif
        let localSize = scroll.bounds.size
        let fullWidth = scroll.convert(scroll.bounds, to: window).width
        var narrowest = fullWidth
        for progress: CGFloat in [0.84, 0.65, 0.42, 0.56, 0.89, 1] {
            applyCard(progress)
            try await Task.sleep(for: .milliseconds(32))
            XCTAssertEqual(scroll.bounds.size, localSize)
            #if DEBUG
            sampleCounts.append(probe.count - before)
            #endif
            narrowest = min(narrowest, scroll.convert(scroll.bounds, to: window).width)
        }
        XCTAssertLessThan(narrowest, fullWidth - 1)
        XCTAssertTrue(scrollView(host.view) === scroll)
        XCTAssertEqual(scroll.contentOffset.y, firstOffset, accuracy: 2)
        #if DEBUG
        let afterTransform = probe.count
        probe.onBuild = nil
        print("Lyric rows rebuilt during six card transforms: \(afterTransform - before), process total: \(DebugLyricRowBuildCounter.count - totalBefore)")
        XCTAssertLessThanOrEqual(afterTransform - before, 6, "Cumulative counts \(sampleCounts), row indices per render \(Array(byPass.values))")
        #endif
        // Paused scrubbing changes the highlight within one line without rebuilding its neighbors.
        for time in [152.0, 153.5, 154.0] {
            player.currentTime = time
            try await Task.sleep(for: .milliseconds(80))
        }
        #if DEBUG
        XCTAssertLessThanOrEqual(probe.count - afterTransform, 6)
        #endif
        presentation.isSurfaceAwake = false
        try await Task.sleep(for: .milliseconds(120))
        player.currentTime = 280
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scroll.contentOffset.y, firstOffset, accuracy: 2)
        presentation.isSurfaceAwake = true
        for _ in 0..<40 where scroll.contentOffset.y < firstOffset + 300 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(scrollView(host.view) === scroll)
        XCTAssertGreaterThan(scroll.contentOffset.y, firstOffset + 300)
        player.currentTime = 151
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(scroll.contentOffset.y, firstOffset, accuracy: 2)
        // 同一行、同一窗口宽度下，修改字号仍需重新排版。
        let previousHeight = scroll.contentSize.height
        defaults.set(1.6, forKey: "lyricsFontScale")
        for _ in 0..<40 where scroll.contentSize.height <= previousHeight + 100 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(scrollView(host.view) === scroll)
        XCTAssertGreaterThan(scroll.contentSize.height, previousHeight + 100)
    }

    func testSourcesStoreCachesDerivedCollectionsAndInvalidatesOnMutations() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourcesStoreDerivedCache.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = SourcesStore(storageDirectoryURL: root, publishesKeychainOptOuts: false)
        var s1 = MusicSource(id: "s1", name: "Alpha", type: .navidrome, isEnabled: true)
        let s2 = MusicSource(id: "s2", name: "Beta", type: .webdav, isEnabled: false)
        store.add(s1)
        store.add(s2)

        XCTAssertEqual(store.sources.map(\.id), ["s1", "s2"])
        XCTAssertEqual(store.enabledSourceIDs, ["s1"])

        store.setEnabledOnThisDevice("s2", true)
        XCTAssertEqual(store.enabledSourceIDs, ["s1", "s2"])

        store.remove(id: "s1")
        XCTAssertEqual(store.sources.map(\.id), ["s2"])
        XCTAssertEqual(store.enabledSourceIDs, ["s2"])

        store.restore(id: "s1")
        XCTAssertEqual(Set(store.sources.map(\.id)), ["s1", "s2"])
        XCTAssertEqual(store.enabledSourceIDs, ["s1", "s2"])

        s1.isEnabled = false
        store.upsert(s1)
        XCTAssertEqual(store.enabledSourceIDs, ["s2"])
    }

    func testProgressivePlaylistDeliveryDefersCachedTracksAndHonorsNewerWritesDuringPlayerMotion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = makePlaylistFixtureLibrary(at: root)
        let source = MusicSource(id: UUID().uuidString, name: "Sync", type: .fnMusic)
        let songs = ["one", "two"].map { key in
            Song(id: "local-\(key)", title: key, fileFormat: .flac,
                 filePath: "/fnmusic/tracks/\(key).flac", sourceID: source.id)
        }
        library.addSongs(songs, affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        let applier = ServerPlaylistMirror.ProgressiveApplier(source: source, library: library)
        defer { applier.finish() }
        await applier.prepareIndex()
        func id(_ key: String) -> String {
            ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: key)
        }
        func waitForPlaylist(_ key: String) async throws {
            for _ in 0..<100 where library.playlist(id: id(key)) == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNotNil(library.playlist(id: id(key)))
        }
        let pending = PlaylistPendingEntry.idPrefix + id("missing")
        applier.enqueue(ServerPlaylist(id: "first", name: "First",
            trackIDs: ["two", "missing", "one", "two", "missing"],
            tracks: [.init(title: "Later", artists: [], externalID: "missing")]))
        try await waitForPlaylist("first")
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id("first")), ["local-two", pending, "local-one"])
        XCTAssertEqual(library.pendingEntry(id: pending)?.title, "Later")

        UserScrollActivityMonitor.shared.recordInteraction()
        applier.enqueue(ServerPlaylist(id: "first", name: "Older", trackIDs: ["one"]))
        applier.enqueue(ServerPlaylist(id: "second", name: "Second", trackIDs: ["one", "two"]))
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(library.playlist(id: id("second")))
        ServerPlaylistMirror.applyRename(localID: id("first"), name: "Edited", library: library)
        try await waitForPlaylist("second")
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id("second")), ["local-one", "local-two"])
        XCTAssertEqual(library.playlist(id: id("first"))?.name, "Edited")
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id("first")), ["local-two", pending, "local-one"])

        UserScrollActivityMonitor.shared.recordInteraction()
        applier.enqueue(ServerPlaylist(id: "cancelled", name: "Cancelled", trackIDs: ["two"]))
        try await Task.sleep(for: .milliseconds(80))
        applier.finish()
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertNil(library.playlist(id: id("cancelled")))
    }

    func testApplyMirrorPlaylistBatchShortCircuitsUnchangedPlaylistsIncludingPendingEntries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MirrorBatchShortCircuit.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let library = makePlaylistFixtureLibrary(at: root)
        for _ in 0..<40 where !library.isReady {
            try await Task.sleep(for: .milliseconds(25))
        }

        let song = Song(id: "matched-song-1", title: "Matched", duration: 180, fileFormat: .mp3, filePath: "/1.mp3", sourceID: "src-1")
        library.addSongs([song])

        let localID = ServerPlaylistIdentity.playlistID(sourceID: "src-1", serverPlaylistID: "pl-1")
        let pendingID = PlaylistPendingEntry.idPrefix + ServerPlaylistIdentity.playlistID(sourceID: "src-1", serverPlaylistID: "missing-track")
        let makeItem: (String) -> MusicLibrary.MirrorPlaylistBatchItem = { title in
            let pending = PlaylistPendingEntry(
                id: pendingID,
                title: "Missing Song",
                artists: ["Artist"],
                album: "Album",
                duration: 200,
                origin: "fnMusic",
                externalID: "missing-track",
                serverSourceID: "src-1"
            )
            return MusicLibrary.MirrorPlaylistBatchItem(
                localID: localID,
                name: title,
                description: "Daily Mix",
                coverArtPath: "cover-1",
                memberIDs: [song.id, pendingID],
                pendingEntries: [pending],
                metadataOnlyRetainingMembers: false,
                preservingExistingSongs: false
            )
        }

        let prefix = ServerPlaylistIdentity.playlistIDPrefix(sourceID: "src-1")
        let firstMutated = library.applyMirrorPlaylistBatch(
            [makeItem("Favorites")],
            pruneWithPrefix: prefix,
            keepingIDs: [localID]
        )
        XCTAssertTrue(firstMutated)

        let collectionRevAfterFirst = library.playlistCollectionRevision
        let savedPending = library.pendingEntry(id: pendingID)
        XCTAssertNotNil(savedPending)

        // Re-applying identical mirror state (even with a freshly timestamped PlaylistPendingEntry) must short-circuit.
        try await Task.sleep(for: .milliseconds(15))
        let secondMutated = library.applyMirrorPlaylistBatch(
            [makeItem("Favorites")],
            pruneWithPrefix: prefix,
            keepingIDs: [localID]
        )
        XCTAssertFalse(secondMutated)
        XCTAssertEqual(library.playlistCollectionRevision, collectionRevAfterFirst)
        XCTAssertEqual(library.pendingEntry(id: pendingID), savedPending)

        // Actual title change must still apply and increment playlistCollectionRevision.
        let thirdMutated = library.applyMirrorPlaylistBatch(
            [makeItem("Favorites Renamed")],
            pruneWithPrefix: prefix,
            keepingIDs: [localID]
        )
        XCTAssertTrue(thirdMutated)
        XCTAssertGreaterThan(library.playlistCollectionRevision, collectionRevAfterFirst)
    }
}
