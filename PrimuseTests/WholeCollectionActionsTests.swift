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

    /// 命中的歌比一批还多、缓存又没留 id 时:歌单卡片的首数照样对,只拿前面几首,不为它重扫整库;
    /// 详情页(与整张加进别的歌单)拿到的仍是全部命中的歌,先后不变。
    func testSmartPlaylistCardStaysSmallWhileThePageStillGetsEveryMatch() async throws {
        let (library, _) = try makeTwin("whole-collection-smart-card", songs: bigSongs())
        await library.waitForCatalogMirror()
        let smart = SmartPlaylist(name: "Tracks", rules: [.init(field: .title, op: .contains, value: "Track")],
                                  sortField: .title, sortDirection: .ascending)
        let original = SmartPlaylistEngine.catalogMatchCachedIDLimit
        SmartPlaylistEngine.catalogMatchCachedIDLimit = 100
        defer { SmartPlaylistEngine.catalogMatchCachedIDLimit = original }
        let streamed = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: .shared)
        XCTAssertEqual(streamed.count, Self.big)

        let card = SmartPlaylistEngine.currentMatchCard(smart, in: library, history: .shared)
        XCTAssertEqual(card.count, Self.big)
        XCTAssertEqual(card.songIDs, Array(streamed.prefix(SmartPlaylistEngine.catalogMatchLeadingIDLimit)))
        XCTAssertFalse(card.isComplete)
        let songs = await SmartPlaylistEngine.matchedSongsReportingFailure(smart, in: library, history: .shared)
        XCTAssertEqual(songs?.map(\.id), streamed, "every match in order, not the first \(LibraryScale.maxMaterializedRows)")

        SmartPlaylistEngine.catalogMatchCachedIDLimit = original
        library.smartPlaylistCatalogMatchCache.removeAll()
        _ = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: .shared)
        let kept = SmartPlaylistEngine.currentMatchCard(smart, in: library, history: .shared)
        XCTAssertEqual(kept.songIDs, streamed)
        XCTAssertTrue(kept.isComplete)
    }

    /// 歌单导出分批写文件:无论分几批,内容与整份一次导出相同;JSON 能被导入端解回;读到一半读不出来时抛错并不留半份文件。
    func testStreamedPlaylistExportMatchesTheWholeExportAndFailsCleanly() throws {
        let sources = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("export-sources"))
        let songs = Self.fixture(prefix: "exp")
        let playlist = Playlist(name: "Export Check")
        for format in [PlaylistExporter.Format.m3u8, .json, .csv] {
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

    /// 随机放点名的歌单:整张都在抽歌范围里(按标题排的大歌单不再只剩前 5,000 首),跳过「不喜欢」的;
    /// 智能歌单给它命中的全部;不随机时照旧。
    func testShufflingANamedPlaylistDrawsFromEveryMemberAndSkipsDislikedSongs() async throws {
        let songs = bigSongs()
        let (library, _) = try makeTwin("whole-collection-shuffled", songs: songs)
        await library.waitForCatalogMirror()
        let playlist = library.createPlaylist(name: "Evening Drive", songIDs: songs.map(\.id))
        let smart = SmartPlaylist(name: "Tracks", rules: [.init(field: .title, op: .contains, value: "Track")])
        library.saveSmartPlaylist(smart)
        let suite = "shuffled-named-playlist-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(
            LibrarySongSortOrder.title.rawValue,
            forKey: PlaylistSongSortOrderPreference.storageKey(for: playlist.id, isLikedSongs: false)
        )

        let inOrder = await library.playbackMemberIDs(ofPlaylistOrSmart: playlist.id, defaults: defaults)
        XCTAssertEqual(inOrder?.count, LibraryScale.maxMaterializedRows, "in page order: the first batch, as before")
        let shuffled = await library.playbackMemberIDs(ofPlaylistOrSmart: playlist.id, shuffled: true, defaults: defaults)
        XCTAssertEqual(shuffled?.count, Self.big)
        XCTAssertEqual(Set(shuffled ?? []), Set(songs.map(\.id)), "every member can come up")

        let disliked = songs[2].id
        library.setDisliked(songID: disliked, isDisliked: true)
        await library.waitForCatalogMirror()
        let kept = await library.playbackMemberIDs(ofPlaylistOrSmart: playlist.id, shuffled: true, defaults: defaults)
        XCTAssertEqual(kept?.count, Self.big - 1)
        XCTAssertEqual(kept?.contains(disliked), false)
        let smartKept = await library.playbackMemberIDs(ofPlaylistOrSmart: smart.id, shuffled: true, defaults: defaults)
        XCTAssertEqual(smartKept?.isEmpty, false)
        XCTAssertEqual(smartKept?.contains(disliked), false)
    }

    /// 语音点名放「我喜欢」照歌单页选的排序,同车机:没选过时最近喜欢的在前、置顶的在最前;选了歌单顺序照存的先后;
    /// 按标题排时放排好的那一份。
    func testSpokenLikedSongsFollowThePlaylistPageOrder() async throws {
        let prefix = "spk-liked"
        let (library, _) = try makeTwin("whole-collection-spoken-liked", songs: Self.fixture(prefix: prefix))
        await library.waitForCatalogMirror()
        let liked = ["comp-2", "blue-3", "comp-1"].map { "\(prefix)-\($0)" }
        for id in liked { library.setLiked(songID: id, isLiked: true, propagatesServerMutation: false) }
        let likedID = MusicLibrary.likedSongsPlaylistID
        XCTAssertEqual(library.playlistMemberIDs(likedID), liked, "a new like goes to the end")
        let suite = "spoken-liked-order-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = PlaylistSongSortOrderPreference.storageKey(for: likedID, isLikedSongs: true)
        func spoken() async -> [String]? { await library.playbackMemberIDs(ofPlaylistOrSmart: likedID, defaults: defaults) }

        let unset = await spoken()
        XCTAssertEqual(unset, Array(liked.reversed()), "unset: the newest likes first")
        defaults.set("", forKey: key)
        let playlistOrder = await spoken()
        XCTAssertEqual(playlistOrder, liked, "playlist order")
        defaults.set(LibrarySongSortOrder.title.rawValue, forKey: key)
        let byTitle = await spoken()
        XCTAssertEqual(byTitle, [liked[1], liked[2], liked[0]], "by title: Blue 3, Comp 1, Comp 2")
        XCTAssertTrue(library.pinSongs([liked[0]], inPlaylist: likedID))
        let pinnedByTitle = await spoken()
        XCTAssertEqual(pinnedByTitle, [liked[0], liked[1], liked[2]], "the pinned song on top, the rest by title")
        defaults.removeObject(forKey: key)
        let pinned = await spoken()
        XCTAssertEqual(pinned, [liked[0], liked[2], liked[1]], "the pinned song on top, the rest newest first")
    }
}

/// 对一整张歌单做的「会跑很久」的动作(批量刮削缺的元数据、下载离线):歌单比一批大时手里只有 id,歌一批一批读,
/// 每一首恰好走到一次;某一批读不出来时这一轮停在那里并说出来,不当成「歌单到此为止」;续跑从做完的位置接着。
@MainActor
final class PlaylistBatchActionsTests: LibraryReleasedTwinTestCase {
    private static let big = LibraryScale.maxMaterializedRows + 1

    private func songs(_ count: Int) -> [Song] {
        (0..<count).map { index in
            Song(
                id: "pb-\(index)", title: "Track \(index)", albumTitle: "Album \(index / 500)", artistName: "Solo Artist",
                albumArtistName: "Solo Artist", trackNumber: index % 500 + 1, discNumber: 1, duration: 200,
                fileFormat: .flac, filePath: "/Music/pb/\(index).flac", sourceID: Self.sourceA
            )
        }
    }

    override func tearDown() async throws {
        VisibleSongIDPager.batchSize = LibraryScale.maxMaterializedRows
        VisibleSongIDPager.failsReadAt = nil
        OfflinePlaylistPages.pageSize = LibraryScale.maxMaterializedRows
        OfflinePlaylistPages.failsReadOfPage = nil
        try await super.tearDown()
    }

    private func playlistIDs(_ name: String, count: Int) async throws -> (MusicLibrary, [Song], [String]) {
        let all = songs(count)
        let (library, _) = try makeTwin(name, songs: all)
        await library.waitForCatalogMirror()
        let playlist = library.createPlaylist(name: "Big", songIDs: all.map(\.id))
        let ids = try XCTUnwrap(library.playlistSongIDs(visibleMembersOf: playlist.id))
        return (library, all, ids)
    }

    // MARK: scrape

    func testScrapeFeedVisitsEverySongOfA5001PlaylistExactlyOnce() async throws {
        let (library, _, ids) = try await playlistIDs("pb-feed", count: Self.big)
        XCTAssertEqual(ids.count, Self.big)
        var feed = ScrapeSongFeed(pendingSongs: [], pagedIDs: ids, library: library, resumeIndex: 0)
        var visited: [String] = []
        var batchSizes: [Int] = []
        while let song = await feed.next() {
            if let batch = feed.takeNewBatch() { batchSizes.append(batch.count) }
            visited.append(song.id)
        }
        XCTAssertFalse(feed.failed)
        XCTAssertEqual(visited, ids, "every song once, in playlist order")
        XCTAssertEqual(batchSizes, [LibraryScale.maxMaterializedRows, 1], "no batch above the cap, none held at the same time")

        // 续跑:从做完的位置接着,不从头来。
        var resumed = ScrapeSongFeed(pendingSongs: [], pagedIDs: ids, library: library, resumeIndex: LibraryScale.maxMaterializedRows)
        let rest = await resumed.next()
        XCTAssertEqual(rest?.id, ids.last)
        let end = await resumed.next()
        XCTAssertNil(end)
        XCTAssertFalse(resumed.failed)
    }

    func testScrapeFeedReportsAFailedBatchInsteadOfEndingThePlaylist() async throws {
        let (library, _, ids) = try await playlistIDs("pb-feed-fail", count: Self.big)
        VisibleSongIDPager.failsReadAt = { $0 > 0 }
        var feed = ScrapeSongFeed(pendingSongs: [], pagedIDs: ids, library: library, resumeIndex: 0)
        var visited = 0
        while await feed.next() != nil { visited += 1 }
        XCTAssertEqual(visited, LibraryScale.maxMaterializedRows, "the first batch is handed out")
        XCTAssertTrue(feed.failed, "the unread rest is not 'the end of the playlist'")
    }

    func testTheArrayFeedStillHandsOutItsSongsAsOneBatch() async throws {
        let (library, all, _) = try await playlistIDs("pb-feed-array", count: 4)
        var feed = ScrapeSongFeed(pendingSongs: all, pagedIDs: nil, library: library, resumeIndex: 0)
        var visited: [String] = []
        while let song = await feed.next() {
            XCTAssertNil(feed.takeNewBatch(), "the array entry keeps its whole-run duplicate seeds")
            visited.append(song.id)
        }
        XCTAssertEqual(visited, all.map(\.id))
        XCTAssertFalse(feed.failed)
    }

    private struct ScrapeRun {
        let service: MusicScraperService
        let probe: BatchLyricsProbe
        let library: MusicLibrary
        let ids: [String]
        let checkpointDirectory: URL
        let playlistID: String
        let source: MusicSource
    }

    /// 7 首的歌单、一批 3 首:比一批大,走按批的入口;只补歌词、只开 lrclib,探针记下每首被查了几次。
    private func withScrapeFixture(_ body: (ScrapeRun) async throws -> Void) async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ScraperSettings.defaultsKey)
        defer {
            if let previous { defaults.set(previous, forKey: ScraperSettings.defaultsKey) }
            else { defaults.removeObject(forKey: ScraperSettings.defaultsKey) }
        }
        var settings = ScraperSettings.load()
        for index in settings.sources.indices { settings.sources[index].isEnabled = settings.sources[index].type == .lrclib }
        settings.save()
        let all = songs(7)
        let (library, storage) = try makeTwin("pb-scrape", songs: all)
        await library.waitForCatalogMirror()
        let playlist = library.createPlaylist(name: "Seven", songIDs: all.map(\.id))
        let ids = try XCTUnwrap(library.playlistSongIDs(visibleMembersOf: playlist.id))
        VisibleSongIDPager.batchSize = 3
        let source = MusicSource(id: Self.sourceA, name: "A", type: .local, basePath: storage.path)
        let probe = BatchLyricsProbe()
        let checkpointDirectory = storage.appendingPathComponent("checkpoint", isDirectory: true)
        let service = MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [source] }),
            metadataService: MetadataService(scraperManager: ScraperManager(scraperFactory: { _ in probe })),
            checkpointDirectory: checkpointDirectory, scrapeRetrySleep: { _ in }
        )
        defer { service.cancel() }
        try await body(ScrapeRun(service: service, probe: probe, library: library, ids: ids,
                                 checkpointDirectory: checkpointDirectory, playlistID: playlist.id, source: source))
    }

    func testScrapingAPlaylistLargerThanABatchWalksItBatchByBatchInOneRun() async throws {
        try await withScrapeFixture { run in
            let writesBefore = ScrapeIDsFile.writeCount
            let result = run.service.scrapeMissingMetadata(
                playlistID: run.playlistID, in: run.library, originPlaylistID: run.playlistID,
                parts: .lyrics, askToEmbedLyrics: false
            )
            guard case .started(_, let count) = result else { return XCTFail("expected a started run, got \(result)") }
            XCTAssertEqual(count, 7, "one run, one progress for the whole playlist")
            XCTAssertTrue(run.service.isScraping, "busy from the tap on, while the songs are still being read")
            await run.service.waitUntilScrapeIdle()
            XCTAssertEqual(ScrapeIDsFile.writeCount - writesBefore, 1, "the ids are written once per run, not with the progress checkpoints")
            XCTAssertTrue(idsFiles(run).isEmpty, "the ids file goes with the checkpoint when the run completes")
            XCTAssertEqual(run.service.lastCompletion?.processedSongCount, 7)
            XCTAssertFalse(run.service.hasPendingScrape)
        }
    }

    func testAFailedBatchReadStopsTheScrapeKeepsTheCheckpointAndResumesAfterTheLastDoneBatch() async throws {
        try await withScrapeFixture { run in
            let writesBefore = ScrapeIDsFile.writeCount
            VisibleSongIDPager.failsReadAt = { $0 >= 3 }
            _ = run.service.scrapeMissingMetadata(
                playlistID: run.playlistID, in: run.library, originPlaylistID: run.playlistID,
                parts: .lyrics, askToEmbedLyrics: false
            )
            await run.service.waitUntilScrapeIdle()
            XCTAssertFalse(run.service.isScraping)
            XCTAssertNil(run.service.lastCompletion, "a run that could not read its songs is not reported as complete")
            XCTAssertTrue(run.service.hasPendingScrape, "the checkpoint stays so the rest can be resumed")
            XCTAssertEqual(run.service.processedCount, 3, "only the first batch was done")
            let written = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: run.checkpointDirectory.appendingPathComponent("scrape-checkpoint.json"))
            ) as? [String: Any])
            XCTAssertEqual(written["songIDs"] as? [String], [], "the progress checkpoint does not carry the ids")
            let largeIDs = try XCTUnwrap(written["largeIDs"] as? [String: Any])
            XCTAssertEqual(largeIDs["count"] as? Int, 7, "…only the name and count of the ids file")
            XCTAssertEqual(idsFiles(run), [largeIDs["name"] as? String].compactMap { $0 }, "the ids file stays with the kept checkpoint")

            VisibleSongIDPager.failsReadAt = nil
            run.service.resumePendingScrape(in: run.library)
            await run.service.waitUntilScrapeIdle()
            XCTAssertEqual(run.service.lastCompletion?.processedSongCount, 7)
            XCTAssertFalse(run.service.hasPendingScrape)
            XCTAssertEqual(ScrapeIDsFile.writeCount - writesBefore, 1, "the resume reads the ids file, it does not write it again")
            XCTAssertTrue(idsFiles(run).isEmpty)
        }
    }

    private func idsFiles(_ run: ScrapeRun) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: run.checkpointDirectory.path)) ?? []).filter { $0.hasPrefix("scrape-ids-") }
    }

    /// 写一份只带名字和个数的大断点(位置 `next`),id 文件按 `fileIDs` 写(nil = 不写)。
    private func writeLargeCheckpoint(_ run: ScrapeRun, next: Int, refCount: Int, fileIDs: [String]?) throws {
        let ref = ScrapeIDsFileRef(name: "scrape-ids-\(UUID().uuidString).json", count: refCount)
        var checkpoint = MusicScraperService.ScrapeCheckpoint(
            songIDs: run.ids, forceRescrape: false, nextSongIndex: next, updatedCount: 0, skippedCount: next, failedCount: 0,
            runID: UUID(), originPlaylistID: run.playlistID, parts: .lyrics,
            tally: BatchScrapeTally(), tallyIsPartial: false, embedsLyrics: false
        )
        checkpoint.largeIDs = ref
        try FileManager.default.createDirectory(at: run.checkpointDirectory, withIntermediateDirectories: true)
        let url = run.checkpointDirectory.appendingPathComponent("scrape-checkpoint.json")
        if let fileIDs { ScrapeIDsFile.write(fileIDs, ref: ref, beside: url) }
        try JSONEncoder().encode(checkpoint.persisted).write(to: url)
    }

    private func makeResumer(_ run: ScrapeRun) -> MusicScraperService {
        let source = run.source
        let probe = BatchLyricsProbe()
        return MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [source] }),
            metadataService: MetadataService(scraperManager: ScraperManager(scraperFactory: { _ in probe })),
            checkpointDirectory: run.checkpointDirectory, scrapeRetrySleep: { _ in }
        )
    }

    private func assertDoesNotResume(_ label: String, fileIDs: [String]?) async throws {
        try await withScrapeFixture { run in
            try writeLargeCheckpoint(run, next: 6, refCount: 7, fileIDs: fileIDs)
            let checkpointURL = run.checkpointDirectory.appendingPathComponent("scrape-checkpoint.json")
            let before = try Data(contentsOf: checkpointURL)
            let resumed = makeResumer(run)
            XCTAssertTrue(resumed.hasPendingScrape, "\(label): the checkpoint is kept")
            resumed.resumePendingScrape(in: run.library)
            await resumed.waitUntilScrapeIdle()
            XCTAssertFalse(resumed.isScraping, "\(label): nothing is started, not even from the beginning")
            XCTAssertNil(resumed.lastCompletion, label)
            XCTAssertEqual(resumed.processedCount, 0, label)
            XCTAssertEqual(try Data(contentsOf: checkpointURL), before, "\(label): the checkpoint file is untouched")
        }
    }

    func testAMissingIdsFileDoesNotResumeAndDoesNotRestart() async throws {
        try await assertDoesNotResume("missing", fileIDs: nil)
    }

    func testAMismatchedIdsFileDoesNotResumeAndDoesNotRestart() async throws {
        try await assertDoesNotResume("mismatched", fileIDs: ["x", "y"])
    }

    func testAnOversizedCheckpointResumesFromItsPositionWithoutLoadingTheWholePlaylist() async throws {
        try await withScrapeFixture { run in
            try writeLargeCheckpoint(run, next: 6, refCount: 7, fileIDs: run.ids)
            let resumed = makeResumer(run)
            defer { resumed.cancel() }
            resumed.resumePendingScrape(in: run.library)
            await resumed.waitUntilScrapeIdle()
            XCTAssertEqual(resumed.lastCompletion?.processedSongCount, 7, "6 carried over + the one song after the saved position")
            XCTAssertFalse(resumed.hasPendingScrape)
        }
    }

    func testAPlaylistThatFitsOneBatchKeepsTheArrayEntry() async throws {
        let (library, all, _) = try await playlistIDs("pb-small", count: 4)
        let playlist = library.createPlaylist(name: "Small", songIDs: all.map(\.id))
        let service = MusicScraperService(
            sourceManager: SourceManager(sourcesProvider: { [] }),
            checkpointDirectory: directory.appendingPathComponent("small-checkpoint", isDirectory: true)
        )
        defer { service.cancel() }
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: ScraperSettings.defaultsKey)
        defer {
            if let previous { defaults.set(previous, forKey: ScraperSettings.defaultsKey) }
            else { defaults.removeObject(forKey: ScraperSettings.defaultsKey) }
        }
        var settings = ScraperSettings.load()
        for index in settings.sources.indices { settings.sources[index].isEnabled = settings.sources[index].type == .lrclib }
        settings.save()
        let result = service.scrapeMissingMetadata(playlistID: playlist.id, in: library, parts: .lyrics, askToEmbedLyrics: false)
        guard case .started(_, let count) = result else { return XCTFail("expected a started run, got \(result)") }
        XCTAssertEqual(count, 4)
    }

    // MARK: download

    func testOfflinePlaylistFeedVisitsEverySongOfA5001PlaylistOnceAndSaysSoWhenAPageCannotBeRead() async throws {
        let (library, all, ids) = try await playlistIDs("pb-offline", count: Self.big)
        let pages = OfflinePlaylistPages(songIDs: ids)
        XCTAssertEqual(pages.pageCount, 2)
        let expected = SourceManager.offlineBatchCandidates(all).map(\.id)

        let feed = OfflinePlaylistPageFeed(pages: pages, library: library)
        var visited: [String] = []
        var skipped = 0
        var pageSizes: [Int] = []
        while true {
            await feed.fill(onPage: { pageSizes.append($0.count) })
            guard let song = feed.nextAdmitted(OfflineBatchFailureBreaker(), skipped: &skipped) else { break }
            feed.advance()
            visited.append(song.id)
        }
        XCTAssertEqual(visited, expected, "every downloadable song once, in playlist order")
        XCTAssertEqual(pageSizes.map { min($0, LibraryScale.maxMaterializedRows) }, pageSizes, "no page above the cap")
        XCTAssertFalse(feed.readFailed)
        XCTAssertEqual(skipped, 0)

        OfflinePlaylistPages.failsReadOfPage = { $0 == 1 }
        let previousRetries = OfflineSourceCachePageFeed.pageRetries
        OfflineSourceCachePageFeed.pageRetries = 0
        defer { OfflineSourceCachePageFeed.pageRetries = previousRetries }
        let failing = OfflinePlaylistPageFeed(pages: pages, library: library)
        var firstPass = 0
        var skippedAfterFailure = 0
        while true {
            await failing.fill(onPage: nil)
            guard failing.nextAdmitted(OfflineBatchFailureBreaker(), skipped: &skippedAfterFailure) != nil else { break }
            failing.advance()
            firstPass += 1
        }
        let firstPageIDs = Set(ids.prefix(LibraryScale.maxMaterializedRows))
        XCTAssertEqual(firstPass, expected.filter { firstPageIDs.contains($0) }.count, "the first page was handed out")
        XCTAssertTrue(failing.readFailed, "a page that cannot be read stops the run and is reported")
        XCTAssertEqual(skippedAfterFailure, ids.count - LibraryScale.maxMaterializedRows, "what was not read is counted as skipped, not as 'done'")
    }

    func testOfflinePlaylistRunRegistersTheOwnerCountsAndCleansUpWhenAPageFails() async throws {
        let (library, all, ids) = try await playlistIDs("pb-offline-run", count: 6)
        OfflinePlaylistPages.pageSize = 2
        OfflinePlaylistPages.failsReadOfPage = { $0 == 1 }
        let previousRetries = OfflineSourceCachePageFeed.pageRetries
        OfflineSourceCachePageFeed.pageRetries = 0
        defer { OfflineSourceCachePageFeed.pageRetries = previousRetries }
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        let manager = SourceManager(sourcesProvider: { [source] }, songsProvider: { all },
                                    connectorFactory: { _ in PlaylistLoginRequiredConnector(sourceID: source.id) })
        defer { manager.deleteSourceCaches(sourceID: source.id) }
        await manager.ensureOfflineAudioSnapshot(for: all[0])
        manager.downloadForOffline(playlistPages: OfflinePlaylistPages(songIDs: ids), library: library, ownerID: "playlist:test")
        XCTAssertTrue(manager.activeOfflineBatchOwnerIDs.contains("playlist:test"))
        XCTAssertEqual(manager.offlineBatchRemainingSongCount, 6)
        manager.downloadForOffline(playlistPages: OfflinePlaylistPages(songIDs: ids), library: library, ownerID: "playlist:test")
        XCTAssertEqual(manager.offlineBatchRemainingSongCount, 6, "the same playlist does not start a second run")
        let deadline = ContinuousClock.now + .seconds(20)
        while !manager.activeOfflineBatchOwnerIDs.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(manager.activeOfflineBatchOwnerIDs.isEmpty, "the run ends and is cleaned up")
        XCTAssertEqual(manager.offlineBatchRemainingSongCount, 0)
    }
}

/// 每首的歌词请求都记下是哪一首(标题),返回「没有歌词」。
private actor BatchLyricsProbe: MusicScraper, DirectLyricsLookup {
    let type = MusicScraperType.lrclib
    private(set) var titles: [String] = []
    func reset() { titles = [] }
    func search(query: String, artist: String?, album: String?, limit: Int) async throws -> ScraperSearchResult { .empty(.lrclib) }
    func getDetail(externalId: String) async throws -> ScraperDetail? { nil }
    func getCoverArt(externalId: String) async throws -> [ScraperCoverResult] { [] }
    func getLyrics(externalId: String) async throws -> ScraperLyricsResult? { nil }
    func fetchLyrics(title: String, artist: String?, album: String?, duration: TimeInterval?) async throws -> ScraperLyricsResult? {
        titles.append(title)
        return nil
    }
}

private actor PlaylistLoginRequiredConnector: MusicSourceConnector {
    nonisolated let sourceID: String
    init(sourceID: String) { self.sourceID = sourceID }
    func connect() async throws { throw SourceError.authenticationFailed }
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { throw SourceError.authenticationFailed }
    func localURL(for path: String) async throws -> URL { throw SourceError.authenticationFailed }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw SourceError.authenticationFailed }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { throw SourceError.authenticationFailed }
}
