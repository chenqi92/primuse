#if os(tvOS)
import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

@MainActor
final class TVPlayerPresentationCenterTests: XCTestCase {
    func testFreshPresentationStartsANewSessionAndRefocusKeepsIt() {
        let center = TVPlayerPresentationCenter()
        let root = UUID()
        center.pushHost(root)
        let initialSession = center.sessionID
        center.present()
        XCTAssertTrue(center.isPresented)
        XCTAssertEqual(center.presenterID, root)
        XCTAssertTrue(center.shouldPresent(hostID: root))
        XCTAssertNotEqual(center.sessionID, initialSession)
        XCTAssertEqual(center.focusRequest, TVPlayerFocusRequest(serial: 1, focus: .primary))

        let session = center.sessionID
        center.present(focus: .scrubber)
        XCTAssertEqual(center.sessionID, session, "Long-pressing inside the player must not rebuild it")
        XCTAssertEqual(center.focusRequest, TVPlayerFocusRequest(serial: 2, focus: .scrubber))
    }

    func testPlayerStaysWithItsPresenterAndResetsWhenThatLayerGoesAway() {
        let center = TVPlayerPresentationCenter()
        let root = UUID()
        let album = UUID()
        let options = UUID()
        center.pushHost(root)
        center.pushHost(album)
        center.present()
        XCTAssertEqual(center.presenterID, album)
        center.pushHost(options)
        XCTAssertTrue(center.shouldPresent(hostID: album))
        XCTAssertFalse(center.shouldPresent(hostID: options))
        center.popHost(options)
        XCTAssertTrue(center.isPresented)
        center.popHost(album)
        XCTAssertFalse(center.isPresented)
        XCTAssertNil(center.presenterID)
        XCTAssertFalse(center.shouldPresent(hostID: root))
    }

    func testNothingPresentsBeforeAnyLayerAppears() {
        let center = TVPlayerPresentationCenter()
        center.present()
        XCTAssertFalse(center.isPresented)
        center.dismiss()
        XCTAssertFalse(center.isPresented)
    }

    func testClassicTopBarNeverSwallowsTheMenuButton() {
        let controller = TVSidebarExitController()
        XCTAssertFalse(controller.shouldConsumeWindowMenuPress(in: nil))
        // 侧栏外壳不在用(经典顶栏):焦点更新不算数,返回键一律放行。
        controller.updateFocus(inSidebar: true)
        XCTAssertFalse(controller.interceptsExit)
        XCTAssertFalse(controller.shouldConsumeWindowMenuPress(in: nil))
    }
}

@MainActor @Observable
private final class SongRowMenuDriver {
    var songID: String
    /// 这一行自己重画了几次。
    @ObservationIgnored var redraws = 0

    init(songID: String) { self.songID = songID }
}

/// 和 `TVSongRow` 一样按 id 读着曲库:曲库每变一次整行重画,给菜单一份新的 `TVSong` 和新的绑定。
private struct SongRowMenuHarness: View {
    let store: TVStore
    let driver: SongRowMenuDriver
    let serverPlaylistID: String?
    @State private var pendingPlaylistAdd: TVAddToPlaylistRequest?
    @State private var pendingRemoval: TVLibraryRemovalRequest?

    var body: some View {
        let _ = driver.redraws += 1
        VStack {
            if let song = store.song(driver.songID) {
                TVSongRowMenu(store: store, song: song, serverPlaylistID: serverPlaylistID,
                              pendingPlaylistAdd: $pendingPlaylistAdd, pendingRemoval: $pendingRemoval)
            }
        }
    }
}

/// 播放页封面和歌曲行的长按菜单:开着时后台写回歌、改源的歌曲数都不重建,菜单上显示的真变了才换。
@MainActor
final class TVSongMenuTests: XCTestCase {
    private let playing = Song(id: "lantern", title: "Paper Lantern", artistName: "Mira Vale", duration: 200,
                               fileFormat: .flac, filePath: "/lantern.flac", sourceID: "local")
    private let other = Song(id: "orchard", title: "Glass Orchard", artistName: "Tove Lind", duration: 180,
                             fileFormat: .flac, filePath: "/orchard.flac", sourceID: "local")
    /// 在能改成员的服务器歌单里的两首。
    private let served = Song(id: "willow", title: "Willow Steps", artistName: "Mira Vale", duration: 210,
                              fileFormat: .flac, filePath: SongloftAPIProtocol.trackPath(id: 41, fileExtension: "flac"),
                              sourceID: "shelf")
    private let servedNext = Song(id: "harbor", title: "Quiet Harbor", artistName: "Tove Lind", duration: 190,
                                  fileFormat: .flac, filePath: SongloftAPIProtocol.trackPath(id: 42, fileExtension: "flac"),
                                  sourceID: "shelf")
    private let serverPlaylistID = ServerPlaylistIdentity.playlistID(sourceID: "shelf", serverPlaylistID: "7")

    private func makeStore() async throws -> (store: TVStore, library: MusicLibrary, sources: SourcesStore) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "song-menu-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "local", name: "Local", type: .local))
        try sources.addDurably(MusicSource(id: "shelf", name: "Shelf", type: .songloft))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        addTeardownBlock { @MainActor in
            store.engine.stop()
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        library.addSongs([playing, other, served, servedNext])
        await library.waitForCatalogMirror()
        return (store, library, sources)
    }

    /// 后台刮到了新的歌名和封面。
    private func scrape(_ song: Song, in library: MusicLibrary) async throws {
        var scraped = song
        scraped.title += " (Live)"
        scraped.coverArtFileName = "cover-\(song.id).jpg"
        library.replaceSong(scraped)
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.song(id: song.id)?.title, scraped.title)
    }

    private func waitUntil(_ reached: () -> Bool) async throws {
        for _ in 0..<150 where !reached() { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// 菜单内容一共换到第几份:等够这个数,再多等一轮,看有没有接着换。
    private func expectSources(
        _ count: Int, in probe: StableMenuContentProbe, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await waitUntil { probe.sourcesMade.count >= count }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(probe.sourcesMade.count, count, "\(message) \(probe.sourcesMade)", file: file, line: line)
    }

    func testOnlyWhatTheArtworkMenuShowsCountsAsAChange() async throws {
        let (store, library, _) = try await makeStore()
        store.queue = [playing.id]
        store.queueIndex = 0
        func shown() -> TVNowPlayingArtworkMenu.Shown {
            TVNowPlayingArtworkMenu.shown(in: store, finishesTrack: false)
        }
        let opened = shown()
        XCTAssertEqual(opened.songID, playing.id)
        XCTAssertEqual(opened.isDisliked, false)
        for song in [other, playing] {
            try await scrape(song, in: library)
            XCTAssertEqual(shown(), opened, "Rewriting \(song.id) must not rebuild the open menu")
        }

        store.toggleShuffle()
        XCTAssertNotEqual(shown(), opened)
        XCTAssertNotEqual(TVNowPlayingArtworkMenu.shown(in: store, finishesTrack: true), shown())
        library.toggleLiked(songID: playing.id)
        XCTAssertEqual(shown().isLiked, true)
    }

    /// 歌曲行(歌曲页、歌单、专辑页曲目)的菜单:喜欢、加歌单、服务器歌单里的三项和移除同在一份内容里,
    /// `TVSongRowMenu.body` 的类型写着没有别的。扫描写回歌、改源的歌曲数,这一份都不换。
    func testSongRowMenuKeepsOneContentUntilItShowsSomethingElse() async throws {
        let (store, library, sources) = try await makeStore()
        let driver = SongRowMenuDriver(songID: served.id)
        let probe = StableMenuContentProbe()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: SongRowMenuHarness(store: store, driver: driver, serverPlaylistID: serverPlaylistID)
                .environment(\.stableMenuContentProbe, probe)
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        try await expectSources(1, in: probe)

        // 扫描写回别的歌、写回这一首自己、改源的歌曲数:行照样重画,菜单不动。
        for song in [other, served] {
            let redraws = driver.redraws
            try await scrape(song, in: library)
            try await waitUntil { driver.redraws > redraws }
            XCTAssertGreaterThan(driver.redraws, redraws, "The row itself still follows the library")
        }
        sources.updateLocal("shelf") { $0.songCount = 12 }
        try await expectSources(1, in: probe, "Nothing on the menu has changed")

        driver.songID = servedNext.id
        try await expectSources(2, in: probe, "The row shows another song")
        library.toggleLiked(songID: servedNext.id)
        try await expectSources(3, in: probe, "The like item shows something else")
    }

    /// 服务器歌单里的上移、下移、移出只在那张歌单里给,认的是歌单和服务器上的曲目,不是源的歌曲数。
    func testSongRowMenuKnowsItsSongAndItsServerPlaylist() async throws {
        let (store, _, sources) = try await makeStore()
        let row = try XCTUnwrap(store.song(served.id))
        let opened = TVSongRowMenu.shown(for: row, serverPlaylistID: serverPlaylistID, in: store)
        XCTAssertEqual(opened.serverMember, TVSongloftMember(playlistID: serverPlaylistID, trackID: 41))
        sources.updateLocal("shelf") { $0.songCount = 12 }
        XCTAssertEqual(TVSongRowMenu.shown(for: row, serverPlaylistID: serverPlaylistID, in: store), opened)

        XCTAssertNil(TVSongRowMenu.shown(for: row, in: store).serverMember)
        let local = try XCTUnwrap(store.song(playing.id))
        XCTAssertNil(TVSongRowMenu.shown(for: local, serverPlaylistID: serverPlaylistID, in: store).serverMember)

        // 按位置排的列表里同一行会换歌:两首别的都一样也不是同一份,不然点下去动的还是上一首。
        let another = try XCTUnwrap(store.song(other.id))
        XCTAssertNotEqual(TVSongRowMenu.shown(for: local, in: store), TVSongRowMenu.shown(for: another, in: store))
    }
}

/// 宿主修饰器真的把播放页盖在最上面那一层上。`TVPlayerPresentationCenter.shared` 是全局的:
/// 每个用例收尾时关掉播放页和弹出的页,别把宿主留在栈上。
@MainActor
final class TVPlayerCoverHostTests: XCTestCase {
    @Observable final class Probe {
        var showsPage = false
    }

    private struct Harness: View {
        let probe: Probe

        var body: some View {
            Color.clear
                .tvFullScreenCover(isPresented: Binding(get: { probe.showsPage }, set: { probe.showsPage = $0 })) {
                    Color.black.ignoresSafeArea()
                }
                .modifier(TVPlayerCoverHost())
        }
    }

    func testAmbientGlowStopsStayOrderedDuringPlayerPresentation() {
        for width: CGFloat in [0, 1, 120, 400, 505, 1920, 3840] {
            for (diameter, softness) in [(width * 1.1, CGFloat(220)), (width * 0.95, CGFloat(240))] {
                let glow = TVAmbientGlow(color: .blue, diameter: diameter, softness: softness)
                let positions = glow.stops.map(\.location)
                XCTAssertEqual(positions.first, 0)
                XCTAssertEqual(positions.last, 1)
                XCTAssertEqual(positions, positions.sorted())
                XCTAssertTrue(positions.allSatisfy { (0...1).contains($0) })
                if width >= 1920 {
                    XCTAssertEqual(positions[1], (diameter / 2 - softness) / (diameter / 2 + softness))
                }
            }
        }
    }

    func testPlayerCoversTheTopmostPageAndClosingReturnsToIt() async throws {
        let store = try await makeStore()
        let probe = Probe()
        try await withHost(probe: probe, store: store) { host in
            probe.showsPage = true
            let page = try await waitFor { host.presentedViewController }
            TVPlayerPresentationCenter.shared.present()
            _ = try await waitFor { page.presentedViewController }
            XCTAssertTrue(TVPlayerPresentationCenter.shared.isPresented)
            XCTAssertTrue(host.presentedViewController === page,
                          "The player is presented by the page on top instead of replacing it")
            TVPlayerPresentationCenter.shared.dismiss()
            try await waitUntil { page.presentedViewController == nil }
            XCTAssertTrue(host.presentedViewController === page,
                          "Closing the player returns to the page it was opened from")
        }
    }

    func testPlayerClosesWhenThePlayQueueEnds() async throws {
        let store = try await makeStore()
        store.nowPlaying.songID = "queue-ending"
        store.nowPlaying.title = "Queue Ending"
        store.hasNowPlaying = true
        try await withHost(probe: Probe(), store: store) { host in
            TVPlayerPresentationCenter.shared.present()
            _ = try await waitFor { host.presentedViewController }
            store.hasNowPlaying = false
            try await waitUntil {
                !TVPlayerPresentationCenter.shared.isPresented && host.presentedViewController == nil
            }
        }
    }

    func testLyricsWindowSurvivesSwitchToShorterDocumentWithReusedIDs() async throws {
        let store = try await makeStore()
        defer { store.engine.stop() }
        store.lyrics = (0..<4_000).map { index in
            TVLyricLine(id: "repeated", time: Double(index), text: "Paper moon \(index)")
        }
        let window = TVNowPlayingView.LyricsWindow(store: store, time: 2_000, showsMarkers: true,
                                                   showsRestingMarkers: true)
        store.lyrics = [TVLyricLine(id: "repeated", time: 0, text: "Starlit harbor")]
        let replacement = TVNowPlayingView.LyricsWindow(store: store, time: 2_000, showsMarkers: true,
                                                        showsRestingMarkers: true)
        XCTAssertLessThan(window.rows.count, 40)
        XCTAssertEqual(Set(window.rows.map(\.id)).count, window.rows.count)
        guard case let .line(_, prior, handover) = window.rows[window.center],
              case let .line(_, current, _) = replacement.rows[replacement.center] else {
            return XCTFail("Expected a lyric line in both versions")
        }
        XCTAssertEqual(prior.text, "Paper moon 2000")
        XCTAssertEqual(handover, 2_001)
        XCTAssertEqual(replacement.rows.count, 1)
        XCTAssertEqual(current.text, "Starlit harbor")
    }

    func testLyricsWindowCentersDuetAndInterludesWhenEnabled() async throws {
        let store = try await makeStore()
        defer { store.engine.stop() }
        store.lyrics = [
            TVLyricLine(time: 10, text: "Amber sails", endTimestamp: 15),
            TVLyricLine(time: 12, text: "Teal sky", voice: .secondary, endTimestamp: 16),
            TVLyricLine(time: 36, text: "Morning tide")
        ]
        func window(at time: Double, markers: Bool = true) -> TVNowPlayingView.LyricsWindow {
            TVNowPlayingView.LyricsWindow(store: store, time: time, showsMarkers: markers, showsRestingMarkers: false)
        }

        let intro = window(at: 0)
        XCTAssertEqual(intro.rows[intro.center].id, .intro)
        let duet = window(at: 13)
        XCTAssertEqual(duet.concurrent?.rows, [0, 1])
        XCTAssertEqual(duet.rows[duet.center].id, .line(0))
        let interlude = window(at: 22)
        XCTAssertEqual(interlude.rows[interlude.center].id, .interlude(1))
        let hidden = window(at: 22, markers: false)
        XCTAssertEqual(hidden.rows[hidden.center].id, .line(1))
        XCTAssertFalse(hidden.interludeActive)
        let resumed = window(at: 36)
        XCTAssertEqual(resumed.rows[resumed.center].id, .line(2))
    }

    private struct MeasuredLine: UIViewRepresentable {
        let view: UIView
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ uiView: UIView, context: Context) {}
    }

    @Observable final class CenterProbe {
        var center = 0
    }

    private struct MeasuredLyrics: View {
        let probe: CenterProbe
        let lines: [UIView]

        var body: some View {
            let first = max(0, probe.center - 1)
            TVNowPlayingView.CenteredLyricsLayout(center: probe.center - first) {
                ForEach(first..<lines.count, id: \.self) { index in
                    MeasuredLine(view: lines[index]).frame(height: [170, 86, 38][index])
                }
            }
            .animation(.smooth(duration: 0.55, extraBounce: 0), value: probe.center)
            .frame(width: 720, height: 840)
            .ignoresSafeArea()
        }
    }

    func testLyricLayoutMovesSmoothlyBetweenUnevenFirstAndLastLines() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let probe = CenterProbe()
        let lines = [UIView(), UIView(), UIView()]
        let host = UIHostingController(rootView: MeasuredLyrics(probe: probe, lines: lines))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        func frame(_ index: Int) -> CGRect {
            let layer = lines[index].layer
            let displayed = layer.presentation() ?? layer
            return displayed.convert(displayed.bounds, to: host.view.layer.presentation() ?? host.view.layer)
        }
        try await waitUntil { lines.allSatisfy { $0.window === window && $0.bounds.height > 0 } }
        let center = host.view.bounds.midY
        try await waitUntil { abs(frame(0).midY - center) < 1 }
        XCTAssertEqual(frame(1).minY - frame(0).maxY, 30, accuracy: 1)
        let start = frame(1).midY
        probe.center = 1
        try await waitUntil { frame(1).midY < start - 1 && frame(1).midY > center + 1 }
        try await waitUntil { abs(frame(1).midY - center) < 1 }
        XCTAssertEqual(frame(1).height, 86, accuracy: 1)
        let lastStart = frame(2).midY
        probe.center = 2
        try await waitUntil { frame(2).midY < lastStart - 1 && frame(2).midY > center + 1 }
        try await waitUntil { abs(frame(2).midY - center) < 1 }
        XCTAssertEqual(frame(2).minY - frame(1).maxY, 30, accuracy: 1)
    }

    /// 加载中按播放键是停下,按钮也得这么画;停下以后才是三角。
    func testPlayButtonShowsWhatAPressDoesWhileLoading() async throws {
        let store = try await makeStore()
        XCTAssertEqual(store.playPauseAction, .play)
        let cases: [(isLive: Bool, action: PlaybackGlyph.Action)] = [(false, .pause), (true, .stop)]
        for (isLive, action) in cases {
            store.engine.beginExternalPlayback(
                duration: 180,
                transport: .init(pause: {}, resume: {}, seek: { _ in }, stop: {})
            )
            store.isLiveRadio = isLive
            XCTAssertTrue(store.isLoading)
            XCTAssertFalse(store.isPlaying)
            XCTAssertEqual(store.playPauseAction, action)
            store.togglePlayPause()
            XCTAssertFalse(store.isLoading, "A press while loading stops the pending start")
            XCTAssertEqual(store.playPauseAction, .play)
        }
        store.engine.stop()
    }

    func testPlayerCanReplaceLyricsMidScrollAndCloseDuringASeek() async throws {
        let store = try await makeStore()
        store.nowPlaying.songID = "night-lanterns"
        store.nowPlaying.title = "Night Lanterns"
        store.hasNowPlaying = true
        store.engine.beginExternalPlayback(
            duration: 600,
            transport: .init(pause: {}, resume: {}, seek: { _ in }, stop: {})
        )
        store.engine.updateExternalPlayback(currentTime: 0, duration: 600, isPlaying: true)
        let long: [TVLyricLine] = (0..<240).map { index in
            let time = Double(index) * 2
            let text = "Silver lantern \(index) turns"
            return TVLyricLine(time: time, text: text, syllables: [.init(w: text, start: time, end: time + 1)],
                               background: [TVLyricLine(time: time, text: "Echo")])
        }
        let short = [
            TVLyricLine(time: 10, text: "Teal dawn", endTimestamp: 12),
            TVLyricLine(time: 32, text: "A rising sail")
        ]
        store.lyrics = long
        try await withHost(probe: Probe(), store: store) { host in
            let player = TVPlayerPresentationCenter.shared
            player.present()
            let page = try await waitFor { host.presentedViewController }
            try await waitUntil { page.viewIfLoaded?.window != nil && !page.isBeingPresented }
            for step in 0..<3 {
                store.engine.seek(to: Double(470 - step * 2))
                try await Task.sleep(for: .milliseconds(80))
                store.lyrics = short
                store.engine.seek(to: 16)
                try await Task.sleep(for: .milliseconds(80))
                store.lyrics = [TVLyricLine(time: 0, text: "Blue glass", isSynchronized: false)]
                try await Task.sleep(for: .milliseconds(80))
                store.lyrics = long
                try await Task.sleep(for: .milliseconds(80))
            }
            XCTAssertTrue(host.presentedViewController === page)
            store.engine.seek(to: 460)
            try await Task.sleep(for: .milliseconds(80))
            player.dismiss()
            store.lyrics = []
            try await waitUntil { host.presentedViewController == nil }
        }
    }

    // MARK: - 辅助

    private func makeStore() async throws -> TVStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: SourcesStore(storageDirectoryURL: directory),
                            library: library,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        addTeardownBlock { @MainActor in
            await library.waitForCatalogMirror()
            let catalog = library.catalogHost?.mirror.caughtUpCatalog?.live
            await library.stopCatalogMirror()
            catalog?.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return store
    }

    private func withHost(
        probe: Probe,
        store: TVStore,
        run: (UIViewController) async throws -> Void
    ) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let host = UIHostingController(rootView: Harness(probe: probe)
            .environment(store)
            .environment(MusicIntelligenceService())
            .environment(TVThemeState.shared)
            .environment(TVAppearanceState()))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(300))
        var failure: Error?
        do {
            try await run(host)
        } catch {
            failure = error
        }
        TVPlayerPresentationCenter.shared.dismiss()
        probe.showsPage = false
        try? await waitUntil { host.presentedViewController == nil }
        window.isHidden = true
        window.rootViewController = nil
        previous?.makeKeyAndVisible()
        store.engine.stop()
        if let failure { throw failure }
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the presentation to settle")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitFor<T: AnyObject>(timeout: Duration = .seconds(3), _ value: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let found = value() { return found }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try XCTUnwrap(value(), "Timed out waiting for the presented view controller")
    }
}

/// The player shelf reads "Up Next" once per song. These cover the queue changing under cards that are
/// already on screen while the same song keeps playing.
@MainActor
final class TVPlayerShelfQueueTests: XCTestCase {
    func testShelfCardPlaysItsOwnSongAfterTheQueueIsReordered() async throws {
        let store = try await makeStore(
            queue: ["shelf-now", "shelf-a", "shelf-b", "shelf-a", "shelf-c"], shuffledIndices: [0, 3, 4, 2, 1]
        )
        let cards = await TVPlayerShelfContext.current(store: store).items(for: .upNext, store: store)
        XCTAssertEqual(cards.map(\.id), ["q0#shelf-a", "q0#shelf-c", "q0#shelf-b", "q1#shelf-a"])

        store.toggleShuffle()
        XCTAssertEqual(store.currentSongID, "shelf-now", "Nothing tells the shelf to read its cards again")
        XCTAssertEqual(store.queueUpNextIDs, ["shelf-a", "shelf-b", "shelf-a", "shelf-c"])
        XCTAssertEqual(cards.map { $0.upNextOffset(in: store.queueUpNextIDs) }, [0, 3, 1, 2])

        XCTAssertTrue(cards[1].playFromUpNext(in: store))
        XCTAssertEqual(store.currentSongID, "shelf-c", "The card must play the song it shows")
    }

    func testShelfCardWhoseLaterCopyDisappearedDoesNotJumpToAnEarlierOne() async throws {
        let store = try await makeStore(queue: ["shelf-now", "shelf-b", "shelf-a", "shelf-c", "shelf-a"])
        let cards = await TVPlayerShelfContext.current(store: store).items(for: .upNext, store: store)
        XCTAssertEqual(cards.map(\.id), ["q0#shelf-b", "q0#shelf-a", "q0#shelf-c", "q1#shelf-a"])

        // Another list that starts with the song already playing replaces the queue.
        XCTAssertTrue(store.playResolvedQueue(songIDs: ["shelf-now", "shelf-a", "shelf-b"], shuffled: false,
                                              startingAt: "shelf-now"))
        XCTAssertEqual(store.currentSongID, "shelf-now", "The song ID the shelf follows did not change")
        XCTAssertEqual(store.queueUpNextIDs, ["shelf-a", "shelf-b"])

        XCTAssertNil(cards[3].upNextOffset(in: store.queueUpNextIDs), "Only one copy is left")
        XCTAssertFalse(cards[3].playFromUpNext(in: store))
        XCTAssertEqual(store.queueIndex, 0, "The other copy is a different place in the queue")
        XCTAssertEqual(store.currentSongID, "shelf-now")
        XCTAssertTrue(cards[1].playFromUpNext(in: store), "The first copy is still coming up")
        XCTAssertEqual(store.queueIndex, 1)
        XCTAssertEqual(store.currentSongID, "shelf-a")
    }

    func testShelfCardKeepsItsOwnCopyWhenAnEarlierCopyStartsPlaying() async throws {
        let store = try await makeStore(queue: ["shelf-a", "shelf-a", "shelf-b", "shelf-a"])
        let cards = await TVPlayerShelfContext.current(store: store).items(for: .upNext, store: store)
        XCTAssertEqual(cards.map(\.id), ["q0#shelf-a", "q0#shelf-b", "q1#shelf-a"])

        store.next(isManualSkip: false)
        XCTAssertEqual(store.queueIndex, 1)
        XCTAssertEqual(store.queueUpNextIDs, ["shelf-b", "shelf-a"])

        XCTAssertFalse(cards[0].playFromUpNext(in: store), "Its copy is playing; it must not skip to the last one")
        XCTAssertEqual(store.queueIndex, 1)
        XCTAssertTrue(cards[2].playFromUpNext(in: store), "Its copy is still coming up, now as the only one")
        XCTAssertEqual(store.queueIndex, 3)
        XCTAssertEqual(store.currentSongID, "shelf-a")
    }

    func testShelfCardsStayValidWhenTheSameSongPlaysTwiceInARow() async throws {
        let store = try await makeStore(queue: ["shelf-a", "shelf-a", "shelf-b"])
        let cards = await TVPlayerShelfContext.current(store: store).items(for: .upNext, store: store)
        XCTAssertEqual(cards.map(\.id), ["q0#shelf-a", "q0#shelf-b"])

        store.next(isManualSkip: false)
        XCTAssertEqual(store.queueIndex, 1)
        XCTAssertEqual(store.currentSongID, "shelf-a", "The song ID the shelf follows did not change")
        XCTAssertEqual(store.queueUpNextIDs, ["shelf-b"])

        XCTAssertFalse(cards[0].playFromUpNext(in: store), "That repeat is the one already playing")
        XCTAssertEqual(store.queueIndex, 1)
        XCTAssertTrue(cards[1].playFromUpNext(in: store))
        XCTAssertEqual(store.currentSongID, "shelf-b")
    }

    func testMissingSavedSongStopsTheRestoredQueueAtTheNextOne() async throws {
        let store = try await makeStore(queue: ["gone", "shelf-a", "shelf-b"], missing: ["gone"], restored: "shelf-a")
        XCTAssertEqual(store.queueSongIDs, ["shelf-a", "shelf-b"])
        XCTAssertEqual(store.queueIndex, 0)
        XCTAssertFalse(store.isPlaying)
    }

    /// Restores a paused session at the first song, so the queue order is fixed instead of random.
    ///
    /// Each teardown block is added as soon as there is something to clean up, so it also runs when the
    /// rest of the setup or the test throws. They run last to first: stop playback, close the catalog,
    /// then remove the files and defaults.
    private func makeStore(queue: [String], shuffledIndices: [Int] = [], missing: Set<String> = [],
                           restored: String? = nil) async throws -> TVStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let defaultsName = "TVPlayerShelfQueueTests.\(UUID().uuidString)"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: UUID().uuidString, name: "Shelf Queue", type: .local)
        try sources.addDurably(source)
        let library = MusicLibrary(storageDirectory: directory)
        addTeardownBlock { @MainActor in
            await library.whenReady()
            await library.waitForPendingIndex()
            _ = await library.persistNowAndWait()
            await library.waitForCatalogMirror()
            let mirror = library.catalogHost?.mirror
            let catalog = (mirror?.caughtUpCatalog ?? mirror?.readableCatalog)?.live
            await library.stopCatalogMirror()
            catalog?.close()
        }
        library.addSongs(Set(queue).subtracting(missing).sorted().map { id in
            Song(id: id, title: "Track \(id)", duration: 240, fileFormat: .mp3,
                 filePath: "/\(id).mp3", sourceID: source.id)
        })
        await library.waitForPendingIndex()
        let session = PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        try session.save(.init(queueSongIDs: queue, currentSongID: queue[0], currentIndex: 0,
                               currentTime: 0, duration: 240, wasPlaying: false,
                               shuffleEnabled: !shuffledIndices.isEmpty, shuffledIndices: shuffledIndices,
                               shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false))
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults, sessionStore: session)
        addTeardownBlock { @MainActor in
            store.pausePlayback() // Cancels a track that is still loading, which `stop()` alone doesn't.
            store.engine.stop()
        }
        await store.prepareLocalLibrary()
        XCTAssertEqual(store.currentSongID, restored ?? queue[0])
        return store
    }
}
#endif
