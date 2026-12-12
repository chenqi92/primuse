import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 首页「最近播放」的「全部」页在主线程外读出的条目(`RecentPlaybackTiles.pageTiles`),前面几张与首页那一块在 body 里
/// 同步读出的(`sectionTiles`)逐张相同:同一份排法、同一份口径(停用源里的、不在了的条目跳过),只看歌曲时也一样;
/// 整页比那一块往前看得多。专辑与艺人一次在主线程外读(`visibleCollectionsOffTheMain`),与逐个同步读的相同。
@MainActor
final class RecentPlaybackTilesCatalogTests: LibraryReadyCatalogFixture {
    func testPageTilesReadOffTheMainMatchTheSectionTiles() async throws {
        let name = "recent-tiles"
        let songs = Self.catalogFixture(prefix: name)
        let (library, _) = try makeLaunchedTwin(name, songs: songs)
        await assertShadowMatches(library, "fixture")
        let suite = "RecentPlaybackTiles-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("\(name)-session.json")),
            activateAudioSession: { _ in XCTFail("Reading recently played must not start playback") }
        )
        // 每首歌各放过一次,越往后越近;停用源里的、不算音乐的也记着,两条路都得跳过。
        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("\(name)-history.json"))
        let now = Date()
        let start = now.addingTimeInterval(-Double(songs.count + 10) * 600)
        for (index, song) in songs.enumerated() {
            history.record(song: song, startedAt: start.addingTimeInterval(Double(index) * 600), listenedSec: 120)
        }
        let albumOnly = try XCTUnwrap(library.visibleAlbumArtists.first { $0.name == "Various Artists" })
        let playlist = library.createPlaylist(name: "Kept", songIDs: [songs[0].id])
        let recorded: [RecentPlaybackItem] = [
            .init(kind: .song, entityID: "\(name)-missing-song", playedAt: now.addingTimeInterval(-20)),
            .init(kind: .album, entityID: "\(name)-missing-album", playedAt: now.addingTimeInterval(-30)),
            .init(kind: .artist, entityID: albumOnly.id, playedAt: now.addingTimeInterval(-60)),
            .init(kind: .playlist, entityID: playlist.id, playedAt: now.addingTimeInterval(-120))
        ]
        await library.waitForCatalogMirror()

        for songsOnly in [false, true] {
            let step = "songsOnly=\(songsOnly)"
            let section = RecentPlaybackTiles.sectionTiles(
                songsOnly: songsOnly, limit: 6, library: library, player: player, history: history, recorded: recorded
            )
            let read = await RecentPlaybackTiles.pageTiles(
                songsOnly: songsOnly, library: library, player: player, history: history, recorded: recorded
            )
            let page = try XCTUnwrap(read, "\(step): the catalog answers")
            XCTAssertEqual(section.count, 6, step)
            XCTAssertEqual(Array(page.prefix(section.count)), section, "\(step): same tiles in the same order")
            XCTAssertGreaterThan(page.count, section.count, "\(step): the page goes further back")
            XCTAssertEqual(Set(page.map(\.id)).count, page.count, "\(step): each entity once")
            XCTAssertFalse(page.contains { $0.id.contains("missing") }, "\(step): entities that are gone are skipped")
            XCTAssertFalse(page.contains { $0.song?.sourceID == Self.sourceB }, "\(step): disabled source")
            XCTAssertEqual(page.map(\.playedAt), page.map(\.playedAt).sorted { ($0 ?? .distantPast) > ($1 ?? .distantPast) },
                           "\(step): newest first")
            if songsOnly {
                XCTAssertTrue(page.allSatisfy { $0.song != nil }, "\(step): only songs")
            } else {
                XCTAssertEqual(page.first?.id, "artist:\(albumOnly.id)", "\(step): the newest entrance first")
                XCTAssertTrue(page.contains { $0.id == "playlist:\(playlist.id)" }, step)
                XCTAssertTrue(page.contains { $0.id.hasPrefix("album:") }, "\(step): albums of what was heard")
            }
        }

        let albumIDs = library.visibleAlbums.map(\.id) + ["\(name)-missing-album"]
        let artistIDs = library.visibleArtists.map(\.id) + [albumOnly.id, "\(name)-missing-artist"]
        let read = await library.visibleCollectionsOffTheMain(albumIDs: albumIDs, artistIDs: artistIDs)
        let collections = try XCTUnwrap(read, "the catalog answers albums and artists")
        for id in albumIDs {
            XCTAssertEqual(collections.albums[id], library.visibleAlbum(id: id), "album \(id)")
        }
        for id in artistIDs {
            XCTAssertEqual(collections.artists[id], library.visibleArtist(id: id) ?? library.visibleAlbumArtist(id: id), "artist \(id)")
        }
        XCTAssertNotNil(collections.artists[albumOnly.id], "an album-only artist")
        XCTAssertNil(collections.albums["\(name)-missing-album"])
    }
}
