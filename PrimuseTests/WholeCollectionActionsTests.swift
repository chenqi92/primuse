import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 对一整个集合做事的入口(歌单、艺人、专辑、源)覆盖集合里的每一首,不止前 `LibraryScale.maxMaterializedRows` 首:
/// 夹具里的集合比上限多一首,`artistSongs` 之类给显示用的读法仍然有界,按批的读法与按 id 的读法给全。
@MainActor
final class WholeCollectionActionsTests: LibraryReleasedTwinTestCase {
    private static let big = LibraryScale.maxMaterializedRows + 1

    private func bigSongs() -> [Song] {
        (0..<Self.big).map { index in
            Song(
                id: "wc-\(index)", title: "Track \(index)", albumTitle: "Album \(index / 500)", artistName: "Solo Artist",
                albumArtistName: "Solo Artist", trackNumber: index % 500 + 1, discNumber: 1, duration: 200,
                fileFormat: .flac, filePath: "/Music/wc/\(index).flac", sourceID: Self.sourceA
            )
        }
    }

    func testBatchedReadsCoverACollectionLargerThanTheCap() async throws {
        let songs = bigSongs()
        let (library, _) = try makeTwin("whole-collection", songs: songs)
        await library.waitForCatalogMirror()
        let allIDs = Set(songs.map(\.id))
        let artistID = try XCTUnwrap(library.catalogArtists(limit: 10).first?.id)

        // 显示用的读法仍然有界,全集合的读法给全。
        XCTAssertEqual(library.artistSongs(artistID).count, LibraryScale.maxMaterializedRows)
        var seen = Set<String>()
        var largestBatch = 0
        XCTAssertTrue(library.forEachArtistSongBatch(artistID) { batch in
            largestBatch = max(largestBatch, batch.count)
            seen.formUnion(batch.map(\.id))
            return true
        })
        XCTAssertEqual(seen, allIDs, "every song of the artist, not the first \(LibraryScale.maxMaterializedRows)")
        XCTAssertLessThanOrEqual(largestBatch, LibraryScale.maxMaterializedRows)
        XCTAssertEqual(library.artistSongIDs(artistID)?.count, Self.big)

        let albumID = try XCTUnwrap(songs.first?.albumID ?? library.catalogAlbums(limit: 1).first?.id)
        let albumIDs = try XCTUnwrap(library.albumSongIDs(albumID, batchSize: 100))
        XCTAssertEqual(Set(albumIDs), Set(library.albumSongs(albumID).map(\.id)))
        var albumBatches = 0
        library.forEachAlbumSongBatch(albumID, batchSize: 100) { _ in albumBatches += 1; return true }
        XCTAssertGreaterThan(albumBatches, 1, "a small batch size splits the album")

        // 歌单:成员全部可见。
        let playlist = library.createPlaylist(name: "Huge", songIDs: songs.map(\.id))
        XCTAssertEqual(library.playlistSongs(playlist.id).count, LibraryScale.maxMaterializedRows)
        let members = try XCTUnwrap(library.playlistSongIDs(visibleMembersOf: playlist.id))
        XCTAssertEqual(members, library.playlistMemberIDs(playlist.id).filter { allIDs.contains($0) })
        XCTAssertEqual(members.count, Self.big)

        // 一个源:走完整个源,不是前 5,000 首。
        var sourceCount = 0
        XCTAssertTrue(library.forEachSourceVisibleSongBatch(Self.sourceA) { sourceCount += $0.count; return true })
        XCTAssertEqual(sourceCount, Self.big)

        // 认领身份的存在性:排在 5,000 之后的歌也认得出来(截断时它们「不在库里」)。
        library.deviceLocalSourceIDsProvider = { [Self.sourceA] }
        let identities = songs.map {
            SongIdentity(songID: "other-\($0.id)", title: $0.title, artistName: nil, duration: $0.duration,
                         cloudAccountID: nil, filePath: $0.filePath)
        }
        let index = library.makeDeviceLocalPathIndex(for: identities)
        XCTAssertEqual(index.presentSongIDs, allIDs, "no existing song looks absent")
        XCTAssertEqual(index.deviceLocalPathCandidates.count, Self.big)

        // 电视单源扫描剪枝:要剪的行是整个源里不在这次扫描里的,不止前 5,000 首。
        XCTAssertEqual(library.sourceStoredSongs(Self.sourceA, notIn: []).count, Self.big)
        XCTAssertEqual(library.sourceStoredSongs(Self.sourceA, notIn: allIDs).count, 0)
        XCTAssertEqual(library.sourceStoredSongs(Self.sourceA, notIn: Set(songs.dropLast(3).map(\.id))).count, 3)
    }

    func testBatchesAreInLibraryOrderAndReleasedPerBatch() async throws {
        let (library, _) = try makeTwin("whole-collection-small", songs: Self.fixture(prefix: "wcs"))
        await library.waitForCatalogMirror()
        let artistID = try XCTUnwrap(library.catalogArtists(limit: 50).first { $0.name == "Ada" }?.id)
        let whole = library.artistSongs(artistID).map(\.id)
        XCTAssertGreaterThan(whole.count, 2)
        var batches: [[String]] = []
        library.forEachArtistSongBatch(artistID, batchSize: 2) { batches.append($0.map(\.id)); return true }
        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertTrue(batches.allSatisfy { $0.count <= 2 })
        XCTAssertEqual(batches.flatMap { $0 }, whole)
        var calls = 0
        library.forEachArtistSongBatch(artistID, batchSize: 2) { _ in calls += 1; return false }
        XCTAssertEqual(calls, 1, "the caller can stop early")
    }

    /// 集合真的没有歌时,读得出来的答案是空数组(不是 nil);「读不出来」才是 nil,两者调用方分得开。
    func testAnEmptyCollectionAnswersEmptyNotUnreadable() async throws {
        let (library, _) = try makeTwin("whole-collection-empty", songs: Self.fixture(prefix: "wce"))
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.artistSongIDs("nobody"), [])
        XCTAssertEqual(library.albumSongIDs("nothing"), [])
        XCTAssertEqual(library.playlistSongIDs(visibleMembersOf: "no-such-playlist"), [])
        var pager = try XCTUnwrap(CatalogSongPager(library: library, scope: .source("no-such-source", includesDisabled: true)))
        XCTAssertNil(pager.next())
        XCTAssertFalse(pager.failed)
    }

    /// 游标按批交出整个范围,每批不超过给定大小,合起来与一次读完相同。
    func testThePagerWalksTheWholeScopeInBatches() async throws {
        let (library, _) = try makeTwin("whole-collection-pager", songs: Self.fixture(prefix: "wcp"))
        await library.waitForCatalogMirror()
        let expected = library.catalogScopedSongs(.visibleMusic).map(\.id)
        XCTAssertGreaterThan(expected.count, 3)
        var pager = try XCTUnwrap(CatalogSongPager(library: library, scope: .visibleMusic, batchSize: 3))
        var ids: [String] = []
        var batches = 0
        while let batch = pager.next() {
            XCTAssertLessThanOrEqual(batch.count, 3)
            ids += batch.map(\.id)
            batches += 1
        }
        XCTAssertEqual(ids, expected)
        XCTAssertGreaterThan(batches, 1)
        XCTAssertFalse(pager.failed)
    }

    /// 服务器收藏同步:一位艺人的歌多于一批,这个源上的歌排在第一批之后时也找得到(只看前 5,000 首会判成「这个源上没有」)。
    func testServerFavoriteSyncFindsASongOnTheSourceBeyondTheFirstBatch() async throws {
        let other = Song(
            id: "wc-other", title: "Other", albumTitle: "Other Album", artistName: "Solo Artist",
            albumArtistName: "Solo Artist", trackNumber: 1, discNumber: 1, duration: 200, fileFormat: .flac,
            filePath: "/Elsewhere/other.flac", sourceID: "wc-source-two"
        )
        let (library, _) = try makeTwin("whole-collection-favorites", songs: bigSongs(), extra: [other])
        await library.waitForCatalogMirror()
        let artistID = try XCTUnwrap(library.catalogArtists(limit: 10).first { $0.name == "Solo Artist" }?.id)
        XCTAssertFalse(library.artistSongs(artistID).contains { $0.id == other.id }, "the song sits beyond the first batch")
        let entry = LibraryFavorite(kind: .artist, albumTitle: "", artistName: "Solo Artist", likedAt: Date())
        let found = ServerCollectionFavoriteSyncService.librarySong(
            for: entry, sourceID: "wc-source-two", library: library, favorites: .shared
        )
        XCTAssertEqual(found?.id, other.id)
    }

    /// 智能歌单命中的歌比一批还多、缓存又没留 id 时:按 id 取的读法给全部命中,不是前 5,000 首(电视歌单墙、搜索结果据此计数与排队)。
    func testSmartPlaylistIDsCoverEveryMatchBeyondTheCap() async throws {
        let (library, _) = try makeTwin("whole-collection-smart", songs: bigSongs())
        await library.waitForCatalogMirror()
        let smart = SmartPlaylist(name: "Tracks", rules: [.init(field: .title, op: .contains, value: "Track")])
        let original = SmartPlaylistEngine.catalogMatchCachedIDLimit
        SmartPlaylistEngine.catalogMatchCachedIDLimit = 100
        defer { SmartPlaylistEngine.catalogMatchCachedIDLimit = original }
        // 先让后台算一遍(结果多于缓存的 id 上限,缓存只留曲数)。
        let streamed = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: .shared)
        XCTAssertEqual(streamed.count, Self.big)
        let ids = SmartPlaylistEngine.currentMatchedSongIDs(smart, in: library, history: .shared)
        XCTAssertEqual(ids.count, Self.big, "every match, not the first \(LibraryScale.maxMaterializedRows)")
        XCTAssertEqual(Set(ids), Set(streamed))
    }

    /// 歌单导出分批写文件:无论分几批,内容与整份一次导出相同;JSON 能被导入端解回;读到一半读不出来时抛错并不留半份文件。
    func testStreamedPlaylistExportMatchesTheWholeExportAndFailsCleanly() throws {
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("export-sources"))
        let songs = Self.fixture(prefix: "exp")
        let playlist = Playlist(name: "Export Check")
        for format in [PlaylistExporter.Format.m3u8, .json] {
            let whole = try PlaylistExporter.export(playlist: playlist, songs: songs, format: format, sourcesStore: sources)
            let wholeData = try Data(contentsOf: whole)
            try FileManager.default.removeItem(at: whole)
            let chunked = try PlaylistExporter.export(playlist: playlist, format: format, sourcesStore: sources) { visit in
                for start in stride(from: 0, to: songs.count, by: 4) where !visit(Array(songs[start..<min(songs.count, start + 4)])) {
                    return true
                }
                return true
            }
            func stable(_ data: Data) -> [Substring] {
                String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.contains("exportedAt") }
            }
            XCTAssertEqual(stable(try Data(contentsOf: chunked)), stable(wholeData), "\(format): batches do not change the file")
            if format == .json {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let file = try decoder.decode(PlaylistExporter.PrimusePlaylistFile.self, from: wholeData)
                XCTAssertEqual(file.tracks.map(\.songID), songs.map(\.id))
            }
            try FileManager.default.removeItem(at: chunked)
            XCTAssertThrowsError(try PlaylistExporter.export(playlist: playlist, format: format, sourcesStore: sources) { visit in
                _ = visit(Array(songs.prefix(3)))
                return false
            })
            let leftover = FileManager.default.temporaryDirectory
                .appendingPathComponent("Export Check.\(format.fileExtension)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path), "no half-written file after a failed read")
        }
    }

    /// 语音点名的歌单只给成员 id(不取歌曲行);没有可放的歌或没有这张歌单时是 nil。艺人游标走完全部艺人。
    func testSpokenPlaylistsAnswerWithIDsAndTheArtistPagerWalksEveryArtist() async throws {
        let songs = Self.fixture(prefix: "spk")
        let (library, _) = try makeTwin("whole-collection-spoken", songs: songs)
        await library.waitForCatalogMirror()
        let members = songs.prefix(4).map(\.id)
        let playlist = library.createPlaylist(name: "Spoken", songIDs: members)
        let answered = await library.playbackMemberIDs(ofPlaylistOrSmart: playlist.id)
        XCTAssertEqual(answered, library.playlistMemberIDs(playlist.id))
        let none = await library.playbackMemberIDs(ofPlaylistOrSmart: "no-such-playlist")
        XCTAssertNil(none)

        var pager = try XCTUnwrap(CatalogArtistPager(library: library, albumArtists: false))
        var ids = Set<String>()
        while let batch = pager.next() { ids.formUnion(batch.map(\.id)) }
        XCTAssertFalse(pager.failed)
        XCTAssertEqual(ids, Set(library.catalogArtists().map(\.id)))
        var albumArtistPager = try XCTUnwrap(CatalogArtistPager(library: library, albumArtists: true))
        var albumArtistIDs = Set<String>()
        while let batch = albumArtistPager.next() { albumArtistIDs.formUnion(batch.map(\.id)) }
        XCTAssertEqual(albumArtistIDs, Set(library.catalogAlbumArtists().map(\.id)))
    }
}
