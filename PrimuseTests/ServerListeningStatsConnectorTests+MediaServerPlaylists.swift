import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// Jellyfin、Emby、Plex 的歌单里有曲库没有的歌时。Jellyfin、Emby 的歌单明细带着整首歌的信息,这样的歌按曲目编号直接
/// 入库成「仅歌单」的歌:歌单里照原来的先后显示、能播,不进歌曲列表。Plex 的明细不够,先是置灰占位,等歌扫进来再换上。
extension AllSourcePlaylistPendingTests {
    func testJellyfinPlaylistPendingLifecycle() async throws { try await playlistOnlySongs(.jellyfin, type: .jellyfin) }
    func testEmbyPlaylistPendingLifecycle() async throws { try await playlistOnlySongs(.emby, type: .emby) }

    func testPlexPlaylistPendingLifecycle() async throws {
        let connector = mediaServer(.plex, sourceID: MusicSourceType.plex.rawValue)
        try await lifecycle(try await playlist(from: connector, type: .plex), type: .plex)
        await connector.disconnect()
    }

    private func mediaServer(_ kind: MediaServerSource.Kind, sourceID: String) -> MediaServerSource {
        MediaServerSource(sourceID: sourceID, kind: kind, host: "pending.invalid",
            port: nil, useSsl: true, basePath: nil, username: "qa", secret: "test", authType: .apiKey,
            requestDataLoader: { request in
                let path = request.url!.path
                let body: String
                switch path {
                case "/Users/Me": body = #"{"Id":"user"}"#
                case "/Users/user/Items":
                    body = #"{"Items":[{"Id":"playlist","Name":"歌单"}],"TotalRecordCount":1}"#
                case "/Playlists/playlist/Items":
                    body = #"{"Items":[{"Id":"missing","Name":"某首歌","Artists":["原唱","嘉宾"],"Album":"专辑","RunTimeTicks":1800000000},{"Id":"known","Name":"已入库"},{"Id":"id-only"}],"TotalRecordCount":3}"#
                case "", "/": body = #"{"MediaContainer":{"machineIdentifier":"fixture"}}"#
                case "/playlists":
                    body = #"{"MediaContainer":{"size":1,"totalSize":1,"Metadata":[{"ratingKey":"playlist","title":"歌单","playlistType":"audio"}]}}"#
                case "/playlists/playlist/items":
                    body = #"{"MediaContainer":{"size":3,"totalSize":3,"Metadata":[{"ratingKey":"missing","title":"某首歌","originalTitle":"原唱 / 嘉宾","grandparentTitle":"合集歌手","parentTitle":"专辑","duration":180000},{"ratingKey":"known","title":"已入库"},{"ratingKey":"id-only"}]}}"#
                default: throw URLError(.unsupportedURL)
                }
                return try Self.response(request, body)
            })
    }

    private func playlist(from connector: MediaServerSource, type: MusicSourceType) async throws -> ServerPlaylist {
        let snapshot = try await connector.fetchServerPlaylists()
        XCTAssertTrue(snapshot.failedPlaylistIDs.isEmpty)
        let playlist = try XCTUnwrap(snapshot.playlists.first)
        XCTAssertEqual(playlist.tracks[0].duration, 180)
        XCTAssertEqual(playlist.tracks[0].album, "专辑")
        XCTAssertEqual(playlist.tracks[0].artists, type == .plex ? ["原唱 / 嘉宾"] : ["原唱", "嘉宾"])
        return playlist
    }

    private func playlistOnlySongs(_ kind: MediaServerSource.Kind, type: MusicSourceType) async throws {
        // 连接器和源是同一个 id,和 App 里建连接器时一样:入库只认这个源自己的歌。
        let source = MusicSource(id: "playlist-only-\(type.rawValue)", name: type.rawValue, type: type, host: "pending.invalid")
        let connector = mediaServer(kind, sourceID: source.id)
        let playlist = try await playlist(from: connector, type: type)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PlaylistOnly-\(UUID().uuidString)")
        addTeardownBlock { @MainActor in
            CollectionOnlySongStore.shared.replace([], forSourceID: source.id)
            try? FileManager.default.removeItem(at: root)
        }
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root))
        await library.addSongsAndWaitForCatalog([
            Song(id: "known", title: "已入库", fileFormat: .flac, filePath: "/items/known.flac", sourceID: source.id),
        ])
        let id = ServerPlaylistIdentity.playlistID(sourceID: source.id, serverPlaylistID: playlist.id)

        // 读全一张先显示一张。
        ServerPlaylistMirror.ProgressiveApplier(source: source, library: library).apply(playlist)
        let members = library.rawSongIDs(forPlaylist: id)
        XCTAssertEqual(members.count, 3, type.rawValue)
        guard members.count == 3 else { return }
        XCTAssertEqual(members[1], "known")
        XCTAssertEqual(library.entries(forPlaylist: id).map(\.id), members, "every track has a row, in the server's order")
        XCTAssertEqual(library.pendingEntryCount(forPlaylist: id), 0, "nothing is greyed out")
        let songs = library.songs(forPlaylist: id)
        XCTAssertEqual(songs.map(\.id), members)
        XCTAssertTrue(songs.allSatisfy(\.isPlayable))
        let first = try XCTUnwrap(songs.first)
        XCTAssertEqual(first.title, "某首歌")
        XCTAssertEqual(first.albumTitle, "专辑")
        XCTAssertEqual(first.duration, 180)
        XCTAssertEqual(library.musicSongs.map(\.id), ["known"], "they stay out of the song list")
        XCTAssertEqual(CollectionOnlySongStore.shared.songIDs(forSourceID: source.id), [members[0], members[2]])

        // 扫描之后、自动刷新时整轮同步,走的是 App 里那条路。
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let ledger = ServerPlaylistReadLedger(url: root.appendingPathComponent("reads.json"))
        let result = await ServerPlaylistSyncService.sync(
            source: source, sourceManager: manager, library: library, readLedger: ledger
        )
        XCTAssertEqual(result.matchedTrackCount, 3)
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id), members)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("persist") }
        library.reloadFromDisk(preferExternalSnapshot: false)
        XCTAssertEqual(library.entries(forPlaylist: id).map(\.id), members)

        // 从资料库里移除的歌,不会借歌单又回来。
        library.deleteSongs([first])
        _ = await ServerPlaylistSyncService.sync(source: source, sourceManager: manager, library: library, readLedger: ledger)
        XCTAssertNil(library.storedSong(id: first.id))
        XCTAssertEqual(library.rawSongIDs(forPlaylist: id), Array(members.dropFirst()))
        await connector.disconnect()
    }
}
