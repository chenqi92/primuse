import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

@MainActor
final class HomeTopArtistsAndShelfLayoutTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TopArtistsShelf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: directory.lastPathComponent)
        try? FileManager.default.removeItem(at: directory)
    }

    func testFreeformTopArtistsBlockExposesViewAllAndRanksDescendingByPlayCount() async throws {
        let spoken = SpokenWordStore(storeURL: directory.appendingPathComponent("spoken.json"))
        let history = PlayHistoryStore(
            storeURL: directory.appendingPathComponent("history.json"),
            temporaryLedger: true,
            defaults: defaults,
            spokenWordStore: spoken
        )
        defer { history.flush() }

        let songYanzi = Song(
            id: "yanzi-1", title: "Kezhan", albumTitle: "Kezhan", artistName: "孙燕姿",
            duration: 240, fileFormat: .flac, filePath: "/music/yanzi-1.flac", sourceID: "nas"
        )
        let songYoasobi = Song(
            id: "yoasobi-1", title: "Idol", albumTitle: "THE BOOK 3", artistName: "YOASOBI",
            duration: 213, fileFormat: .flac, filePath: "/music/yoasobi-1.flac", sourceID: "nas"
        )
        let songTaeyeon = Song(
            id: "taeyeon-1", title: "INVU", albumTitle: "INVU", artistName: "TAEYEON",
            duration: 205, fileFormat: .flac, filePath: "/music/taeyeon-1.flac", sourceID: "nas"
        )
        let songUnplayed = Song(
            id: "unplayed-1", title: "Quiet", albumTitle: "Quiet", artistName: "Unplayed Artist",
            duration: 190, fileFormat: .flac, filePath: "/music/unplayed-1.flac", sourceID: "nas"
        )

        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("library")))
        await library.whenReady()
        library.addSongs([songYanzi, songYoasobi, songTaeyeon, songUnplayed])
        for _ in 0..<200 where library.visibleSongs.count != 4 {
            try await Task.sleep(for: .milliseconds(15))
        }
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let now = Date()
        for index in 0..<5 {
            history.record(song: songYanzi, startedAt: now.addingTimeInterval(TimeInterval(-600 - index * 300)), listenedSec: 180)
        }
        for index in 0..<3 {
            history.record(song: songYoasobi, startedAt: now.addingTimeInterval(TimeInterval(-3600 - index * 300)), listenedSec: 180)
        }
        history.record(song: songTaeyeon, startedAt: now.addingTimeInterval(-7200), listenedSec: 180)
        history.flush()
        try await history.waitForHistoryWrites()

        // 1) 二级排行页按播放次数严格从多到少排列，不含 0 次播放艺人，并关联曲库 Artist。
        let rawLoaded = await HomeTopArtistsRanking.loadRows(period: .all, limit: 20, library: library, historyStore: history)
        let loaded = try XCTUnwrap(rawLoaded)
        XCTAssertEqual(loaded.rows.map(\.displayName), ["孙燕姿", "YOASOBI", "TAEYEON"])
        XCTAssertEqual(loaded.rows.map(\.playCount), [5, 3, 1])
        XCTAssertEqual(loaded.rows.map(\.position), [1, 2, 3])
        XCTAssertEqual(loaded.rows.compactMap { $0.artist?.songCount }, [1, 1, 1])

        // 2) 未按播放次数排序的快照（如 Mac）走 shelfArtists 时同样优先按播放次数降序，再补齐未播放艺人。
        let shelf = await HomeTopArtistsRanking.shelfArtists(
            snapshot: [], isRankedSnapshot: false, limit: 4, library: library, historyStore: history
        )
        XCTAssertEqual(shelf.map(\.name), ["孙燕姿", "YOASOBI", "TAEYEON", "Unplayed Artist"])

        // 3) 自由排版「常听艺人」区块暴露 .topArtists 二级跳转入口（标题右侧可点开）。
        let block = HomeFreeformBlock(id: "top-artists", displayStyle: .coverCarousel, itemLimit: 8, source: .dynamicFeed(.topArtists))
        var context = HomeFreeformSnapshotContext()
        context.topArtists = shelf
        let radioStore = RadioStationsStore(storeURL: directory.appendingPathComponent("radio.json"))
        let resolved = await HomeFreeformDataResolver.resolve(
            block: block, library: library, snapshot: context, books: nil, radioStore: radioStore
        )
        XCTAssertEqual(resolved.builtinDestination, .topArtists)

        // 4) 真实挂载二级页视图，确认三位艺人与播放次数按从上到下的顺序渲染在屏幕上。
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            activateAudioSession: { _ in }
        )
        let pageView = NavigationStack {
            HomeTopArtistsAllView(historyStore: history)
        }
        .environment(library)
        .environment(player)
        .environment(radioStore)
        .environment(SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources", isDirectory: true)))
        .environment(AppServices.shared.sourceManager)

        let hostView = try mountInWindow(pageView)
        var row1: NSObject?
        var row2: NSObject?
        var row3: NSObject?
        for _ in 0..<60 {
            hostView.layoutIfNeeded()
            row1 = AccessibilityTreeForTests.first(in: hostView) {
                AccessibilityTreeForTests.identifier(of: $0) == "home.topArtists.all.row.1"
            }
            row2 = AccessibilityTreeForTests.first(in: hostView) {
                AccessibilityTreeForTests.identifier(of: $0) == "home.topArtists.all.row.2"
            }
            row3 = AccessibilityTreeForTests.first(in: hostView) {
                AccessibilityTreeForTests.identifier(of: $0) == "home.topArtists.all.row.3"
            }
            if row1 != nil, row2 != nil, row3 != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let firstRow = try XCTUnwrap(row1)
        let secondRow = try XCTUnwrap(row2)
        let thirdRow = try XCTUnwrap(row3)
        XCTAssertLessThan(firstRow.accessibilityFrame.minY, secondRow.accessibilityFrame.minY)
        XCTAssertLessThan(secondRow.accessibilityFrame.minY, thirdRow.accessibilityFrame.minY)
        XCTAssertTrue((firstRow.accessibilityLabel ?? "").contains("孙燕姿"))
        XCTAssertTrue((firstRow.accessibilityLabel ?? "").contains(LibraryCountText.plays(5)))
        XCTAssertTrue((secondRow.accessibilityLabel ?? "").contains("YOASOBI"))
        XCTAssertTrue((secondRow.accessibilityLabel ?? "").contains(LibraryCountText.plays(3)))
        XCTAssertTrue((thirdRow.accessibilityLabel ?? "").contains("TAEYEON"))
        XCTAssertTrue((thirdRow.accessibilityLabel ?? "").contains(LibraryCountText.plays(1)))
    }

    func testArtistSinglesAndEPsShelfWithSegmentedFilterDoesNotClipTitlesOrYears() async throws {
        let library = closingAtTeardown(MusicLibrary(storageDirectory: directory.appendingPathComponent("artist-shelf-lib")))
        await library.whenReady()

        let singleSong = Song(
            id: "single-1", title: "Heaven", albumTitle: "Heaven - Single", artistName: "TAEYEON",
            albumArtistName: "TAEYEON", trackNumber: 1, duration: 188,
            fileFormat: .flac, filePath: "/taeyeon/Heaven/01.flac", sourceID: "nas", year: 2024
        )
        let epSongs = (1...4).map { (track: Int) -> Song in
            let n = String(track)
            return Song(
                id: "ep-" + n, title: "To. X Track " + n, albumTitle: "To. X - The 5th Mini Album - EP",
                artistName: "TAEYEON", albumArtistName: "TAEYEON", trackNumber: track, duration: 195,
                fileFormat: .flac, filePath: "/taeyeon/ToX/0" + n + ".flac", sourceID: "nas", year: 2023
            )
        }
        library.addSongs([singleSong] + epSongs)
        for _ in 0..<200 where library.visibleSongs.count != 5 {
            try await Task.sleep(for: .milliseconds(15))
        }
        _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()

        let artist = try XCTUnwrap(library.visibleArtist(named: "TAEYEON"))
        let services = AppServices.shared
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("artist-session.json")),
            activateAudioSession: { _ in }
        )
        let detail = NavigationStack {
            ArtistDetailView(artist: artist)
        }
        .environment(library)
        .environment(SourcesStore(storageDirectoryURL: directory.appendingPathComponent("artist-sources", isDirectory: true)))
        .environment(player)
        .environment(RadioStationsStore(storeURL: directory.appendingPathComponent("artist-radio.json")))
        .environment(services.sourceManager)
        .environment(services.scanService)
        .environment(services.metadataBackfill)
        .environment(services.scraperService)
        .environment(services.scraperSettingsStore)
        .environment(services.themeService)
        .environment(services.batchRemoval)
        .environment(services.musicIntelligence)
        .environment(services.playbackSettingsStore)
        .environment(services.coverTintProvider)
        .environment(services.updateChecker)
        .environment(services.appleMusic)
        .defaultAppStorage(defaults)

        let hostView = try mountInWindow(detail, size: CGSize(width: 390, height: 1600))
        var segmentedFound = false
        var shelfScrollView: UIScrollView?
        var shelfCards: [NSObject] = []
        for _ in 0..<80 {
            hostView.layoutIfNeeded()
            segmentedFound = containsSegmentedControl(in: hostView)
            let scrolls = horizontalScrollViews(in: hostView)
            let candidates = AccessibilityTreeForTests.all(in: hostView) {
                let label = $0.accessibilityLabel ?? ""
                return (label.contains("Heaven") && label.contains("2024"))
                    || (label.contains("To. X") && label.contains("2023"))
            }
            for scroll in scrolls {
                let screenRect = scroll.convert(scroll.bounds, to: nil)
                let inside = candidates.filter {
                    screenRect.contains(CGPoint(x: $0.accessibilityFrame.midX, y: $0.accessibilityFrame.midY))
                }
                if !inside.isEmpty {
                    shelfScrollView = scroll
                    shelfCards = inside
                    break
                }
            }
            if segmentedFound, shelfScrollView != nil, !shelfCards.isEmpty {
                try await Task.sleep(for: .milliseconds(80))
                hostView.layoutIfNeeded()
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertTrue(segmentedFound, "Singles & EPs shelf should mount the All / Single / EP segmented filter")
        let scroll = try XCTUnwrap(shelfScrollView, "Singles & EPs horizontal UIScrollView should exist")
        XCTAssertFalse(shelfCards.isEmpty, "Release cards with year subtitles should exist inside shelf")
        XCTAssertGreaterThanOrEqual(scroll.bounds.height, 180, "Horizontal shelf must not be compressed by the segmented filter")

        let scrollScreenFrame = scroll.convert(scroll.bounds, to: nil)
        for cardNode in shelfCards {
            XCTAssertLessThanOrEqual(
                cardNode.accessibilityFrame.maxY, scrollScreenFrame.maxY + 1.0,
                "Card bottom (\(cardNode.accessibilityFrame.maxY)) must not be clipped by scroll bounds (\(scrollScreenFrame.maxY))"
            )
        }
    }

    // MARK: - UIKit Helpers

    private func mountInWindow<V: View>(_ rootView: V, size: CGSize = CGSize(width: 390, height: 844)) throws -> UIView {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = AccessibilityTreeForTests.makeWindow(in: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let host = UIHostingController(rootView: rootView)
        host.safeAreaRegions = []
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        addTeardownBlock { @MainActor in
            window.rootViewController = nil
            AccessibilityTreeForTests.tearDown(window)
            original?.makeKeyAndVisible()
        }
        return host.view
    }

    private func containsSegmentedControl(in view: UIView) -> Bool {
        if view is UISegmentedControl { return true }
        return view.subviews.contains { containsSegmentedControl(in: $0) }
    }

    private func horizontalScrollViews(in view: UIView) -> [UIScrollView] {
        var found: [UIScrollView] = []
        if let scroll = view as? UIScrollView, scroll.enclosingScrollView != nil {
            found.append(scroll)
        }
        for subview in view.subviews {
            found.append(contentsOf: horizontalScrollViews(in: subview))
        }
        return found
    }
}

private extension UIView {
    var enclosingScrollView: UIScrollView? {
        var cursor = superview
        while let current = cursor {
            if let scroll = current as? UIScrollView { return scroll }
            cursor = current.superview
        }
        return nil
    }
}
