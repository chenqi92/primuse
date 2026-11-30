import Foundation
import XCTest
@testable import Primuse
@testable import PrimuseKit

/// C4:大歌单与整源文件夹成员的存在性只读通路(零整行解码)、「我喜欢」在途覆盖层下的本地播客分流、
/// 放掉/未装载时自动续播复用共享 `MusicDiscoveryCatalogTable`、以及装着模型时的两项既有行为对齐
/// (`R2` 混合曲库改名即时反映到 `musicSongs` 与推荐;`S7a` 剪枝即时从「我喜欢」与最近播放清掉已删歌曲)。
@MainActor
final class CoreFollowUpParityTests: IncomingRowsTwinTestCase {
    private final class LockedViolations: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ message: String) { lock.withLock { items.append(message) } }
        var values: [String] { lock.withLock { items } }
    }

    override func tearDown() async throws {
        MusicLibrary.smallStatePresenceReadsForTesting = nil
        MusicLibrary.smallStateRowReadsForTesting = nil
        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        MusicDiscoveryCatalogTable.setNowForTesting(nil)
        MusicDiscoveryEngine.releaseFeatureIndex()
        LibraryScaleGuard.setViolationHandlerForTesting(nil)
        try await super.tearDown()
    }

    private func waitUntilSmallStateIsWritable(_ trio: Trio) async throws {
        for library in trio.outside {
            for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(library.appliesSmallStateWithoutTheModel, "small state is writable without the model")
        }
    }

    private func playlistSnapshot(_ library: MusicLibrary, songIDs: [String]) -> [String] {
        func member(_ id: String) -> String {
            guard let entry = library.playlistPendingEntries[id] else { return id }
            return "pending(\(entry.formerSongID ?? entry.title))"
        }
        var lines = library.allPlaylists.map { playlist in
            "\(playlist.name) deleted=\(playlist.isDeleted) folder=\(playlist.folderBinding != nil): "
                + library.rawSongIDs(forPlaylist: playlist.id).map(member).joined(separator: ",")
        }.sorted()
        lines.append("liked " + library.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID).joined(separator: ","))
        lines.append("disliked " + songIDs.filter { library.isDisliked(songID: $0) }.joined(separator: ","))
        return lines
    }

    private func discoverySongs(_ prefix: String, count: Int) -> [Song] {
        let artists = ["Ada", "Ben", "Chai", "Dara", "Eli", "Faye", "Gus", "Hana", "Ivo", "Jun", "Koa", "Lin"]
        let genres = ["Pop", "Rock", "Jazz", "Indie", "Electronic", "Classical"]
        return (0..<count).map { index in
            let albumSlot = index / 6
            let artist = artists[albumSlot % artists.count]
            let genre = genres[albumSlot % genres.count]
            var song = Song(
                id: "\(prefix)-m-\(index)",
                title: "Song \(index)",
                albumTitle: "Album \(albumSlot)",
                artistName: artist,
                albumArtistName: artist,
                trackNumber: (index % 6) + 1,
                discNumber: 1,
                duration: Double(165 + (index % 9) * 14),
                fileFormat: .flac,
                filePath: "/Music/\(artist)/Album-\(albumSlot)/\(index).flac",
                sourceID: Self.sourceA,
                genre: genre,
                year: 1995 + (albumSlot % 28),
                coverArtFileName: index.isMultiple(of: 3) ? "cover-\(albumSlot).jpg" : nil
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_701_000_000 + Double(index * 60))
            return song
        }
    }

    private func makePlayer(_ library: MusicLibrary, name: String) throws -> (player: AudioPlayerService, cleanup: () -> Void) {
        let suite = "c4-player-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("\(name)-session.json")),
            activateAudioSession: { _ in XCTFail("Queue tests must not activate audio") }
        )
        player.shuffleEnabled = false
        player.repeatMode = .off
        return (player, { defaults.removePersistentDomain(forName: suite) })
    }

    // MARK: - 1. S7c Must-Fix 1: 大歌单与文件夹成员的存在性只读访问(零整行解码、不触物化上限)

    func testLargePresenceOnlyPlaylistAndFolderOperationsWithoutRowDecodes() async throws {
        let prefix = "c4p"
        let base = Self.fixture(prefix: prefix)
        let bulk = (0..<6_400).map { index -> Song in
            Self.row(
                "\(prefix)-bulk-\(index)",
                "Bulk \(index)",
                album: "Shelf \(index / 20)",
                artist: "Artist \(index % 40)",
                path: "/Music/Bulk/\(index / 100)/\(index).flac",
                duration: Double(180 + (index % 60))
            )
        }
        let allSongs = base + bulk
        let folderNode = LibraryFolderNodeID(sourceID: Self.sourceA, kind: .folder, normalizedRelativePath: "/music/bulk")
        let mergeSeed = PlaylistPendingEntry(
            title: bulk[15].title, artists: [bulk[15].artistName ?? ""], album: bulk[15].albumTitle,
            duration: bulk[15].duration, origin: "import"
        )
        let storage = try await fixtureDirectory(prefix, songs: allSongs) { library in
            library.createFolderPlaylist(name: "Bulk Folder", nodeID: folderNode, cloudAccountID: nil, songIDs: [bulk[0].id])
            _ = library.createPlaylist(name: "Merge Target", members: [.song(bulk[1].id), .pending(mergeSeed)])
        }
        let trio = try await launchTrio(storage, prefix)
        try await waitUntilSmallStateIsWritable(trio)

        let violations = LockedViolations()
        LibraryScaleGuard.setViolationHandlerForTesting { violations.append($0) }

        // >6,000 个成员的导入建歌单(含重复、缺失 id 与置灰占位)。
        var largeMembers: [MusicLibrary.PlaylistImportMember] = bulk.prefix(6_200).map { .song($0.id) }
        largeMembers.append(contentsOf: bulk.prefix(50).map { .song($0.id) })
        largeMembers.append(contentsOf: (0..<220).map { .song("\(prefix)-missing-\($0)") })
        let handPicked = PlaylistPendingEntry(title: "Hand Picked", artists: ["Guest"], duration: 201, origin: "import")
        let pendingTail = (0..<30).map {
            PlaylistPendingEntry(title: "Pending \($0)", artists: ["Unknown"], duration: Double(120 + $0), origin: "import")
        }
        largeMembers.append(.pending(handPicked))
        largeMembers.append(contentsOf: pendingTail.map(MusicLibrary.PlaylistImportMember.pending))
        XCTAssertGreaterThan(largeMembers.count, 6_500)

        MusicLibrary.smallStatePresenceReadsForTesting = []
        MusicLibrary.smallStateRowReadsForTesting = []
        for library in trio.all {
            _ = library.createPlaylist(name: "Imported 6500", members: largeMembers)
        }
        XCTAssertEqual(violations.values, [], "no whole-row materialization cap violation on >6,000-member createPlaylist")
        XCTAssertEqual(MusicLibrary.smallStateRowReadsForTesting, [], "zero Song blob decodes on createPlaylist(name:members:)")
        XCTAssertEqual(MusicLibrary.smallStatePresenceReadsForTesting?.count, 3, "all three libraries answered by id/source columns")
        XCTAssertTrue((MusicLibrary.smallStatePresenceReadsForTesting ?? []).allSatisfy { $0 > 6_000 })
        assertOutsideTheModel(trio, "large createPlaylist(name:members:)")

        // >6,000 个成员的文件夹歌单整源成员替换,加上亲手点亮一条占位。
        var folderIncoming = bulk.suffix(6_250).map(\.id)
        folderIncoming.append(contentsOf: bulk.suffix(40).map(\.id))
        folderIncoming.append(contentsOf: (0..<150).map { "\(prefix)-folder-missing-\($0)" })
        XCTAssertGreaterThan(folderIncoming.count, 6_400)

        MusicLibrary.smallStatePresenceReadsForTesting = []
        MusicLibrary.smallStateRowReadsForTesting = []
        for library in trio.all {
            let folderPlaylist = try XCTUnwrap(library.allPlaylists.first { $0.name == "Bulk Folder" })
            let binding = try XCTUnwrap(folderPlaylist.folderBinding)
            library.applyFolderPlaylistMemberships([folderPlaylist.id: folderIncoming], expectedBindings: [folderPlaylist.id: binding])
            let importedPlaylist = try XCTUnwrap(library.allPlaylists.first { $0.name == "Imported 6500" })
            library.resolvePendingEntry(handPicked.id, inPlaylist: importedPlaylist.id, with: bulk[6_300].id)
        }
        XCTAssertEqual(violations.values, [], "no materialization cap violation on >6,000-member applyFolderPlaylistMemberships")
        XCTAssertEqual(MusicLibrary.smallStateRowReadsForTesting, [], "zero Song blob decodes on folder memberships & resolvePendingEntry")
        assertOutsideTheModel(trio, "large applyFolderPlaylistMemberships & resolvePendingEntry")

        // 批量导入同时含 >6,000 首的新建歌单与小规模合并导入:只有合并导入解码整行,新建歌单仍走存在性只读通路。
        let batchNewMembers: [MusicLibrary.PlaylistImportMember] = bulk.prefix(6_100).map { .song($0.id) }
            + (0..<80).map { .song("\(prefix)-batch-missing-\($0)") }
        let smallMergeMembers: [MusicLibrary.PlaylistImportMember] = [
            .song(bulk[1].id), .song(bulk[15].id), .song(bulk[25].id), .song("\(prefix)-merge-missing"),
        ]
        MusicLibrary.smallStatePresenceReadsForTesting = []
        MusicLibrary.smallStateRowReadsForTesting = []
        for library in trio.all {
            let mergeID = try XCTUnwrap(library.allPlaylists.first { $0.name == "Merge Target" }?.id)
            library.importPlaylists([
                .newPlaylist(name: "Batch 6100", members: batchNewMembers),
                .merge(members: smallMergeMembers, playlistID: mergeID),
            ])
        }
        XCTAssertEqual(violations.values, [])
        XCTAssertTrue((MusicLibrary.smallStatePresenceReadsForTesting ?? []).allSatisfy { $0 > 6_000 })
        XCTAssertTrue((MusicLibrary.smallStateRowReadsForTesting ?? []).allSatisfy { $0 < 20 },
                      "only mergeImportedPlaylist's small target+incoming set decoded full Song rows")
        assertOutsideTheModel(trio, "batch import with large newPlaylist + small merge")

        let keySongIDs = base.map(\.id) + [bulk[0].id, bulk[1].id, bulk[15].id, bulk[25].id, bulk[6_300].id]
        let expected = playlistSnapshot(trio.loaded, songIDs: keySongIDs)
        XCTAssertEqual(playlistSnapshot(trio.released, songIDs: keySongIDs), expected, "released matches loaded")
        XCTAssertEqual(playlistSnapshot(trio.neverLoaded, songIDs: keySongIDs), expected, "neverLoaded matches loaded")
    }

    // MARK: - 2. S7c Must-Fix 2: 在途未确认目录写入期间替换「我喜欢」保留本地播客单集

    func testLikedReplacementPreservesLocalPodcastsAcrossInFlightWrites() async throws {
        let prefix = "c4l"
        var songs = Self.fixture(prefix: prefix)
        var committedEpisode = Song(
            id: "\(prefix)-ep-committed", title: "Committed Episode", albumTitle: "Tech Talk", artistName: "Host",
            trackNumber: 1, duration: 900, fileFormat: .mp3, filePath: "/Podcasts/Tech/1.mp3", sourceID: Self.sourceA,
            genre: "Podcast"
        )
        committedEpisode.dateAdded = Date(timeIntervalSince1970: 1_700_002_000)
        var doomedEpisode = Song(
            id: "\(prefix)-ep-doomed", title: "Doomed Episode", albumTitle: "Tech Talk", artistName: "Host",
            trackNumber: 2, duration: 850, fileFormat: .mp3, filePath: "/Podcasts/Tech/2.mp3", sourceID: Self.sourceA,
            genre: "Podcast"
        )
        doomedEpisode.dateAdded = Date(timeIntervalSince1970: 1_700_002_100)
        var retaggedEpisode = Song(
            id: "\(prefix)-ep-retagged", title: "Former Episode", albumTitle: "Rock Hour", artistName: "Host",
            trackNumber: 1, duration: 240, fileFormat: .mp3, filePath: "/Music/Host/retagged.mp3", sourceID: Self.sourceA,
            genre: "Podcast"
        )
        retaggedEpisode.dateAdded = Date(timeIntervalSince1970: 1_700_002_150)
        songs.append(contentsOf: [committedEpisode, doomedEpisode, retaggedEpisode])

        var inFlightEpisode = Song(
            id: "\(prefix)-ep-inflight", title: "In-Flight Episode", albumTitle: "Tech Talk", artistName: "Host",
            trackNumber: 3, duration: 920, fileFormat: .mp3, filePath: "/Podcasts/Tech/3.mp3", sourceID: Self.sourceA,
            genre: "Podcast"
        )
        inFlightEpisode.dateAdded = Date(timeIntervalSince1970: 1_700_002_200)
        var retaggedAsMusic = retaggedEpisode
        retaggedAsMusic.genre = "Rock"
        let inFlightMusic = Self.row(
            "\(prefix)-music-inflight", "Fresh Single", album: "Now", artist: "Ada",
            path: "/Music/Ada/fresh.flac", duration: 205
        )
        let chapter = try XCTUnwrap(songs.first { $0.id.hasSuffix("book-1") })

        let storage = try await fixtureDirectory(prefix, songs: songs) { library in
            for id in [songs[0].id, songs[1].id, chapter.id, committedEpisode.id, doomedEpisode.id, retaggedEpisode.id] {
                library.setLiked(songID: id, isLiked: true, propagatesServerMutation: false)
            }
        }
        let trio = try await launchTrio(storage, prefix)
        try await waitUntilSmallStateIsWritable(trio)
        XCTAssertNotNil(trio.loaded.localPodcastShowID(forSongID: committedEpisode.id), "fixture episode is a local podcast")
        XCTAssertNotNil(trio.loaded.localPodcastShowID(forSongID: retaggedEpisode.id), "retagged fixture started as podcast")

        MusicLibrary.smallStateRowReadsForTesting = []
        for library in trio.all {
            // 同一轮主线程里写入新播客、把已提交播客改成摇滚歌、加新歌并删掉旧播客:待写登记已有未确认写入,目录尚未镜像。
            library.addSongs([inFlightEpisode, retaggedAsMusic, inFlightMusic], affectedSourceIDs: [Self.sourceA],
                             notifyRemovals: false, pruneMissingSongs: false)
            library.setLiked(songID: inFlightEpisode.id, isLiked: true, propagatesServerMutation: false)
            _ = library.deleteSongs([doomedEpisode])
            if library.isReady {
                await library.waitForPendingIndex()
            } else {
                XCTAssertGreaterThan(library.catalogHost?.pendingWrites.pendingCount ?? 0, 0,
                                     "unacknowledged writes are in flight before replacePlaylistSongs")
            }
            library.replacePlaylistSongs(
                playlistID: MusicLibrary.likedSongsPlaylistID,
                songIDs: [chapter.id, inFlightMusic.id, songs[2].id, songs[0].id]
            )
        }

        XCTAssertEqual(MusicLibrary.smallStateRowReadsForTesting, [], "liked replacement decoded zero full Song rows")
        assertOutsideTheModel(trio, "replacePlaylistSongs on liked while writes are in flight")

        let expectedLiked = trio.loaded.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID)
        XCTAssertTrue(expectedLiked.contains(committedEpisode.id), "committed local podcast preserved")
        XCTAssertTrue(expectedLiked.contains(inFlightEpisode.id), "in-flight overlay local podcast preserved")
        XCTAssertFalse(expectedLiked.contains(retaggedEpisode.id), "in-flight retagged-to-music row no longer preserved as podcast")
        XCTAssertFalse(expectedLiked.contains(doomedEpisode.id), "in-flight deleted podcast excluded")
        XCTAssertFalse(expectedLiked.contains(songs[1].id), "unlisted music song removed by replacement")
        XCTAssertEqual(trio.released.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID), expectedLiked)
        XCTAssertEqual(trio.neverLoaded.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID), expectedLiked)

        let allIDs = songs.map(\.id) + [inFlightEpisode.id, inFlightMusic.id]
        try await assertEverythingEqualAfterLoading(trio, songIDs: allIDs, "liked split across in-flight writes")
    }

    // MARK: - 3. 20s Must-Fix 4: 自动续播在放掉与从未装载下复用共享 `MusicDiscoveryCatalogTable`

    func testAutoContinuationReusesCatalogTableAcrossMultipleBatchesInReleasedAndNeverLoaded() async throws {
        let prefix = "c4c"
        let base = Self.fixture(prefix: prefix)
        let extra = discoverySongs(prefix, count: 180)
        let storage = try await fixtureDirectory(prefix, songs: base + extra) { library in
            library.setDisliked(songID: extra[11].id, isDisliked: true)
            library.recordPlayback(of: extra[2].id)
        }
        let trio = try await launchTrio(storage, prefix)
        try await waitUntilSmallStateIsWritable(trio)

        let (loadedPlayer, cleanLoaded) = try makePlayer(trio.loaded, name: "loaded")
        let (releasedPlayer, cleanReleased) = try makePlayer(trio.released, name: "released")
        let (neverPlayer, cleanNever) = try makePlayer(trio.neverLoaded, name: "never")
        defer {
            loadedPlayer.resetAutoContinuation()
            releasedPlayer.resetAutoContinuation()
            neverPlayer.resetAutoContinuation()
            cleanLoaded()
            cleanReleased()
            cleanNever()
        }

        MusicDiscoveryEngine.releaseFeatureIndex()
        try? FileManager.default.removeItem(at: MusicDiscoveryCatalogTable.fileURLForTesting)

        let seed = try XCTUnwrap(trio.loaded.unobservedVisibleSong(id: extra[6].id))
        for player in [loadedPlayer, releasedPlayer, neverPlayer] {
            player.setQueue([seed], startAt: 0)
        }

        func advanceAndContinue(_ player: AudioPlayerService) async -> [String] {
            player.currentIndex = max(0, player.queueEntries.count - 1)
            XCTAssertEqual(player.autoContinuationDecision, .similarSongs)
            player.scheduleAutoContinuationIfNeeded()
            await player.autoContinuationTask?.value
            return player.queueEntries.map(\.song.id)
        }

        // 先在 loadedPlayer 上取出三批续播作为基准,再清空特征表缓存验证单实例连续三批的建表与映射复用。
        let loadedBatch1 = await advanceAndContinue(loadedPlayer)
        let loadedBatch2 = await advanceAndContinue(loadedPlayer)
        let loadedBatch3 = await advanceAndContinue(loadedPlayer)
        XCTAssertEqual(loadedBatch1.count, 1 + QueueContinuationPolicy.batchSize)
        XCTAssertEqual(loadedBatch2.count, 1 + QueueContinuationPolicy.batchSize * 2)
        XCTAssertEqual(loadedBatch3.count, 1 + QueueContinuationPolicy.batchSize * 3)

        MusicDiscoveryEngine.releaseFeatureIndex()
        try? FileManager.default.removeItem(at: MusicDiscoveryCatalogTable.fileURLForTesting)

        // Released:连续三批续播,第一批建表一次,第二批内存热表直取(0 次重建),清内存后第三批从落盘文件映射回来(0 次重建)。
        let beforeReleased = MusicDiscoveryCatalogTable.snapshotForTesting
        let releasedBatch1 = await advanceAndContinue(releasedPlayer)
        XCTAssertEqual(releasedBatch1, loadedBatch1, "batch 1 exact IDs & order")
        let afterBatch1 = MusicDiscoveryCatalogTable.snapshotForTesting
        XCTAssertEqual(afterBatch1.builds, beforeReleased.builds + 1, "cold batch built table once")

        let releasedBatch2 = await advanceAndContinue(releasedPlayer)
        XCTAssertEqual(releasedBatch2, loadedBatch2, "batch 2 exact IDs & order")
        let afterBatch2 = MusicDiscoveryCatalogTable.snapshotForTesting
        XCTAssertEqual(afterBatch2.builds, afterBatch1.builds, "warm batch reused table without rebuilding")
        XCTAssertEqual(afterBatch2.mapBacks, afterBatch1.mapBacks, "in-process table stayed resident")

        MusicDiscoveryEngine.releaseFeatureIndex()
        let releasedBatch3 = await advanceAndContinue(releasedPlayer)
        XCTAssertEqual(releasedBatch3, loadedBatch3, "batch 3 exact IDs & order after map-back")
        let afterBatch3 = MusicDiscoveryCatalogTable.snapshotForTesting
        XCTAssertEqual(afterBatch3.builds, afterBatch1.builds, "still 1 build across 3 continuation batches")
        XCTAssertEqual(afterBatch3.mapBacks, afterBatch2.mapBacks + 1, "mapped back persisted table")

        // Never-loaded(独立拷贝目录):第一批建一次表,第二批复用同一张表,两批结果与 loaded 完全一致。
        MusicDiscoveryEngine.releaseFeatureIndex()
        let beforeNever = MusicDiscoveryCatalogTable.snapshotForTesting
        let neverBatch1 = await advanceAndContinue(neverPlayer)
        XCTAssertEqual(neverBatch1, loadedBatch1, "never-loaded batch 1 exact IDs & order")
        let afterNever1 = MusicDiscoveryCatalogTable.snapshotForTesting
        XCTAssertEqual(afterNever1.builds, beforeNever.builds + 1, "built once for never-loaded catalog")

        let neverBatch2 = await advanceAndContinue(neverPlayer)
        XCTAssertEqual(neverBatch2, loadedBatch2, "never-loaded batch 2 exact IDs & order")
        XCTAssertEqual(MusicDiscoveryCatalogTable.snapshotForTesting.builds, afterNever1.builds,
                       "never-loaded batch 2 reused shared table without rebuilding")
        assertOutsideTheModel(trio, "multi-batch auto-continuation in released & never-loaded")

        // 目录暂不可答时:不错误记成死胡同,恢复可答后继续按目录续播并与基准一致。
        MusicDiscoveryCatalogTable.setRefusesForTesting(true)
        let countBeforeRefusal = neverPlayer.queueCount
        neverPlayer.currentIndex = neverPlayer.queueEntries.count - 1
        neverPlayer.scheduleAutoContinuationIfNeeded()
        await neverPlayer.autoContinuationTask?.value
        XCTAssertEqual(neverPlayer.queueCount, countBeforeRefusal)
        XCTAssertNil(neverPlayer.autoContinuationDeadEndEntryID)

        MusicDiscoveryCatalogTable.setRefusesForTesting(false)
        let neverBatch3 = await advanceAndContinue(neverPlayer)
        XCTAssertEqual(neverBatch3, loadedBatch3, "resumed catalog continuation matches reference")
    }

    // MARK: - 4. 两项既有行为对齐:R2 混合曲库改名即时更新 `musicSongs` 与推荐;S7a 剪枝即时清掉「我喜欢」与最近播放

    func testShippedBehaviourParityFixesForLoadedMusicSongsPatchAndLoadedPruneCleanup() async throws {
        // Part A — R2:混合曲库(含有声书、播客、环境音)装着模型时 `replaceSongs` / `replaceSong` 改名当场反映到 `musicSongs` 与推荐。
        let prefix = "c4q"
        let mixedBase = Self.fixture(prefix: prefix)
        let extra = discoverySongs(prefix, count: 48)
        let (mixedLibrary, _) = try makeLaunchedTwin(prefix, songs: mixedBase, extra: extra)
        await mixedLibrary.waitForPendingIndex()
        XCTAssertLessThan(mixedLibrary.musicSongs.count, mixedLibrary.visibleSongs.count, "mixed library splits musicSongs from visibleSongs")

        let history = PlayHistoryStore(storeURL: directory.appendingPathComponent("c4-history.json"))
        let seed = extra[0]
        history.record(song: seed, startedAt: Date().addingTimeInterval(-3_600), listenedSec: 180)

        // 先热起推荐特征表缓存。
        if let catalog = mixedLibrary.discoveryCatalogNow {
            _ = await MusicDiscoveryCatalogTable.table(for: catalog)
        }
        let warmSimilar = MusicDiscoveryEngine.similarSongs(to: seed, in: mixedLibrary, history: history, limit: 20)
        XCTAssertTrue(warmSimilar.contains { $0.song.id == extra[1].id })
        let revisionBeforeBatch = mixedLibrary.musicSongsRevision

        var batchRenamed = try XCTUnwrap(mixedLibrary.song(id: extra[1].id))
        batchRenamed.title = "Renamed Immediately By Batch"
        mixedLibrary.replaceSongs([batchRenamed])

        // 不等 `waitForPendingIndex()`:同一主线程轮次结束后 `musicSongs`、修订号与推荐结果都已经是新标题。
        XCTAssertGreaterThan(mixedLibrary.musicSongsRevision, revisionBeforeBatch)
        XCTAssertEqual(mixedLibrary.musicSongs.first { $0.id == extra[1].id }?.title, "Renamed Immediately By Batch")
        let afterBatchSimilar = MusicDiscoveryEngine.similarSongs(to: seed, in: mixedLibrary, history: history, limit: 20)
        XCTAssertEqual(afterBatchSimilar.first { $0.song.id == extra[1].id }?.song.title, "Renamed Immediately By Batch")

        let revisionBeforeSingle = mixedLibrary.musicSongsRevision
        var singleRenamed = try XCTUnwrap(mixedLibrary.song(id: extra[2].id))
        singleRenamed.title = "Renamed Immediately By Single"
        mixedLibrary.replaceSong(singleRenamed)
        XCTAssertGreaterThan(mixedLibrary.musicSongsRevision, revisionBeforeSingle)
        XCTAssertEqual(mixedLibrary.musicSongs.first { $0.id == extra[2].id }?.title, "Renamed Immediately By Single")
        let afterSingleDaily = MusicDiscoveryEngine.dailyRecommendations(
            from: MusicDiscoveryEngine.recommendationInput(in: mixedLibrary, history: history),
            limit: 30
        )
        XCTAssertEqual(afterSingleDaily.first { $0.song.id == extra[2].id }?.song.title, "Renamed Immediately By Single")

        // 流派跨过「音乐 → 环境音」分界时,`replaceSong` 也当场把这一首移出 `musicSongs`、放进 `ambientSongs`。
        var turnedAmbient = try XCTUnwrap(mixedLibrary.song(id: extra[3].id))
        turnedAmbient.genre = "White Noise"
        mixedLibrary.replaceSong(turnedAmbient)
        XCTAssertFalse(mixedLibrary.musicSongs.contains { $0.id == extra[3].id })
        XCTAssertTrue(mixedLibrary.ambientSongs.contains { $0.id == extra[3].id })

        // Part B — S7a:装着模型时剪枝 `addSongs(..., pruneMissingSongs: true)` 当场清掉没换到副本的已删歌曲(喜欢 + 最近播放)。
        let prunePrefix = "c4s"
        let keptAM = Self.row("\(prunePrefix)-am-keep", "Keep AM", album: "AM Album", artist: "Taylor",
                              path: "am-keep", source: Self.appleMusic, duration: 210)
        let prunedNoSibling = Self.row("\(prunePrefix)-am-gone", "Gone Forever", album: "AM Album", artist: "Unique",
                                       path: "am-gone", source: Self.appleMusic, duration: 215)
        let prunedWithSibling = Self.row("\(prunePrefix)-am-twin", "Shared Ballad", album: "Shared", artist: "Duet",
                                         path: "am-twin", source: Self.appleMusic, duration: 240)
        let localSibling = Self.row("\(prunePrefix)-local-twin", "Shared Ballad", album: "Shared", artist: "Duet",
                                    path: "/Music/Duet/ballad.flac", source: Self.sourceA, duration: 240)
        let pruneFixture = Self.fixture(prefix: prunePrefix) + [localSibling, keptAM, prunedNoSibling, prunedWithSibling]
        let pruneStorage = try await fixtureDirectory(prunePrefix, songs: pruneFixture) { library in
            _ = library.createPlaylist(name: "Road", songIDs: [prunedWithSibling.id, prunedNoSibling.id, keptAM.id])
            for id in [keptAM.id, prunedNoSibling.id, prunedWithSibling.id] {
                library.setLiked(songID: id, isLiked: true, propagatesServerMutation: false)
                library.recordPlayback(of: id)
            }
            library.updateLibraryReview(for: .song(prunedNoSibling.id), rating: 5, comment: "")
        }
        let trio = try await launchTrio(pruneStorage, prunePrefix)
        await trio.loaded.waitForPendingIndex()

        // 装着模型的库剪枝落地:不调 `cleanPlaylistAndHistoryEntriesForTesting`、不等 `waitForPendingIndex()`,当场已经清干净。
        trio.loaded.addSongs([keptAM], affectedSourceIDs: [Self.appleMusic], notifyRemovals: true, pruneMissingSongs: true)
        XCTAssertFalse(trio.loaded.isLiked(songID: prunedNoSibling.id), "pruned song removed from liked immediately")
        XCTAssertFalse(trio.loaded.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID).contains(prunedNoSibling.id))
        XCTAssertTrue(trio.loaded.isLiked(songID: localSibling.id), "pruned song with sibling reassigned in liked")
        XCTAssertTrue(trio.loaded.isLiked(songID: keptAM.id))
        XCTAssertFalse(trio.loaded.recentPlaybackSongIDsForSync.contains(prunedNoSibling.id),
                       "pruned song removed from recentPlaybackSongIDs immediately")
        XCTAssertFalse(trio.loaded.recentPlaybackSongIDsForSync.contains(prunedWithSibling.id),
                       "removed source song ID removed from recentPlaybackSongIDs immediately")
        XCTAssertTrue(trio.loaded.recentPlaybackSongIDsForSync.contains(keptAM.id))
        XCTAssertEqual(trio.loaded.carriedSongMarksForTesting[prunedNoSibling.id]?.liked, true,
                       "carried marks recorded before liked cleanup dropped the song")

        // 与没装模型的两条路落地后的小状态当场一致(不再欠任何清理)。
        for (index, library) in trio.outside.enumerated() {
            let prepared = await library.prepareIncomingSongsOffMain([keptAM])
            let ready = await library.prepareIncomingSongsWithoutTheModel(
                prepared, affectedSourceIDs: [Self.appleMusic], notifyRemovals: true, pruneMissingSongs: true,
                mergeServerCatalogRows: false, indexMaintenance: .immediate
            )
            let preparation = try XCTUnwrap(ready, "outside[\(index)] prepared")
            XCTAssertTrue(library.applyPreparedIncomingSongs(preparation))
        }
        assertOutsideTheModel(trio, "pruning parity")

        let allPruneIDs = pruneFixture.map(\.id)
        let immediateLoadedState = smallStatePicture(trio.loaded, songIDs: allPruneIDs)
        XCTAssertEqual(smallStatePicture(trio.released, songIDs: allPruneIDs), immediateLoadedState,
                       "loaded and released small state match immediately without owed cleanup")
        XCTAssertEqual(smallStatePicture(trio.neverLoaded, songIDs: allPruneIDs), immediateLoadedState,
                       "loaded and neverLoaded small state match immediately without owed cleanup")
    }
}
