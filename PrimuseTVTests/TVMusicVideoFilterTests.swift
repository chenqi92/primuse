import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 电视「MV」页的曲风、地区筛选:归类在主线程外算好才给菜单,筛选之后页头的数和列表是同一份。
@MainActor
final class TVMusicVideoFilterTests: XCTestCase {
    func testFiltersNarrowTheListAndTheCount() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVMusicVideoFilterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaultsName = "TVMusicVideoFilterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer {
            defaults.removePersistentDomain(forName: defaultsName)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        let source = MusicSource(id: "tv-mv-source", name: "Fixture", type: .local)
        try sources.addDurably(source)
        let library = MusicLibrary(
            storageDirectory: directory, artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true }, catalogMirroring: .enabled(startDelay: .zero)
        )
        func video(_ path: String, genre: String? = nil, added: TimeInterval) -> Song {
            var song = Song(id: path, title: ((path as NSString).lastPathComponent as NSString).deletingPathExtension,
                            duration: 0, fileFormat: .mp3, filePath: path, sourceID: source.id, genre: genre,
                            dateAdded: Date(timeIntervalSince1970: added))
            song.mvPath = path
            return song
        }
        let rap = "/MV/陈试声 - 试听歌.mkv", cantonese = "/MV/林小测-某首歌-粤语.mkv", unknown = "/MV/clip 01.mp4"
        library.addSongs([
            Song(id: "song", title: "试听歌", albumTitle: "某张专辑", artistName: "陈试声", duration: 200, fileFormat: .flac,
                 filePath: "/Music/song.flac", sourceID: source.id, genre: "华语说唱"),
            video(rap, added: 100), video(cantonese, genre: "Cantopop", added: 300), video(unknown, genre: "Music", added: 200),
        ], affectedSourceIDs: [source.id])
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()

        let store = TVStore(
            sourcesStore: sources, library: library, defaults: defaults,
            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json"))
        )
        _ = await store.prepareMusicVideoSongIDs()
        XCTAssertEqual(store.shownMusicVideoSongIDs, [cantonese, unknown, rap], "newest first")
        XCTAssertNil(store.musicVideoFilterOptions, "no menus before the videos are classified")
        await store.classifyMusicVideos()
        let options = try XCTUnwrap(store.musicVideoFilterOptions)
        XCTAssertTrue(options.offersStyles && options.offersRegions)
        XCTAssertEqual(options.styles.map(\.choice), [.any, .value(.pop), .value(.hipHop), .unclassified])

        store.musicVideoBrowse.filter.region = .value(.chinese)
        XCTAssertEqual(store.shownMusicVideoSongIDs, [cantonese, rap], "Cantonese songs are Chinese songs too")
        store.musicVideoBrowse.filter.style = .value(.hipHop)
        XCTAssertEqual(store.shownMusicVideoSongIDs, [rap])
        store.musicVideoBrowse.filter = MusicVideoFilter(style: .unclassified)
        XCTAssertEqual(store.shownMusicVideoSongIDs, [unknown])
        XCTAssertEqual(store.musicVideoSongIDs.count, 3, "the full list is untouched")
        await library.stopCatalogMirror()
    }
}
