#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

/// 首页「全部歌曲」一排(#742)。
@MainActor
final class TVHomeAllSongsRowTests: XCTestCase {
    private struct Host: View {
        let memory: TVHomeBrowseMemory
        @FocusState private var focused: String?

        var body: some View {
            TVHomeAllSongsRow(
                rule: true, memory: memory, focusBinding: $focused, cardID: { "all:" + $0 }, openPlayer: {}, openSongs: {}
            )
            .frame(width: 1920, height: 1080, alignment: .topLeading)
            .background(TVColor.bg)
        }
    }

    func testRowFollowsTheSongsPageAndStaysBounded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tv-all-songs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "TVAllSongs-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "local", name: "Local", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(
            sourcesStore: sources, library: library, defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        addTeardownBlock { @MainActor in
            store.engine.stop()
            await library.waitForCatalogMirror()
            await library.stopCatalogMirror()
            library.catalogHost?.mirror.caughtUpCatalog?.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        // 入库先后和标题先后相反。
        library.addSongs((1...25).reversed().map { number in
            Song(id: "s\(number)", title: "Track \(String(format: "%02d", number))", albumTitle: "Reel \(number)",
                 artistName: "Ensemble", duration: 200, fileFormat: .flac, filePath: "/\(number).flac", sourceID: "local")
        })
        await library.waitForPendingIndex()

        var read: TVLeadingSongs?
        for _ in 0..<60 {
            read = await store.leadingSongsOfSongsPage(limit: TVHomeAllSongsRow.limit)
            if read?.total == 25 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let leading = try XCTUnwrap(read)
        XCTAssertEqual(leading.total, 25)
        XCTAssertEqual(leading.songs.map(\.id), (1...20).map { "s\($0)" })
        let page = try XCTUnwrap(store.songBrowseLayout()).items
        XCTAssertEqual(leading.songs.map(\.id), (0..<20).map { page[$0] }, "The row must lead the Songs page")
        // 点一首从它开始放时,排在后面的就是「歌曲」页的先后。
        let queue = await store.catalogSongsPageQueue()
        XCTAssertEqual(queue, (1...25).map { "s\($0)" })

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        let memory = TVHomeBrowseMemory()
        window.rootViewController = UIHostingController(
            rootView: Host(memory: memory)
                .defaultAppStorage(defaults)
                .environment(store)
                .environment(TVThemeState.shared)
                .environment(TVAppearanceState())
                .environment(MusicIntelligenceService())
        )
        window.makeKeyAndVisible()
        for _ in 0..<60 where memory.allSongs == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(memory.allSongs, leading, "Coming back to Home shows the same songs at once")
        memory.releaseRebuildableCaches()
        XCTAssertNil(memory.allSongs)
    }
}
#endif
