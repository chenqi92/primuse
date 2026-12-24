import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7a:Apple Music 资料库刷新带着改动(新行、少了的行、改了标题换分组的行、换了封面的行)在歌曲模型不在内存里时,
/// 事先在主线程外读好(路上的写都确认、目录的一个版本里读这一批的行、这个源的全部 id、要删的行、要换到另一份的歌单成员的
/// 候选),落地时不装模型 —— 与一直装着模型的库 `addSongs` 落地的结果逐项相同:被删的歌在手动歌单里换到另一个源的同一首,
/// 没有另一份的留置灰占位,喜欢与评分记成带走的标记,最近播放清掉,删除与剪枝的通知照发。
@MainActor
final class AppleMusicRefreshWithoutTheModelTests: IncomingRowsTwinTestCase {
    private struct Fixture {
        let songs: [Song]
        let stored: [Song]
        let fetched: [Song]
        let sibling: Song
    }

    /// 样例库加 Apple Music 的六首(一首有补读来的歌词,一首用户改过标题),另一个源里有第二首的另一份;「Road」歌单里有
    /// 第一、二、三首,第四首喜欢过、打过分,第一、二首放过。
    private func fixture(_ prefix: String) -> Fixture {
        let fetched = (1...6).map { n -> Song in
            var song = Song(
                id: "\(prefix)-am-\(n)", title: "AM \(n)", albumTitle: "AM Album", artistName: "AM Artist",
                trackNumber: n, duration: 200 + Double(n), fileFormat: .aac, filePath: "\(prefix)-item-\(n)", sourceID: Self.appleMusic
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_100_000 + Double(n))
            return song
        }
        var stored = fetched
        stored[1].lyricsText = "la la la"
        stored[2].title = "Edited by me"
        stored[2].userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_200_000)
        var sibling = Self.row("\(prefix)-am2-copy", "AM 2", album: "AM Album", artist: "AM Artist",
                               path: "/Music/AM Artist/AM Album/2.flac", duration: 202)
        sibling.trackNumber = 2
        return Fixture(songs: Self.fixture(prefix: prefix) + stored + [sibling], stored: stored, fetched: fetched, sibling: sibling)
    }

    private func setup(_ fixture: Fixture) -> (MusicLibrary) throws -> Void {
        { library in
            let stored = fixture.stored
            _ = library.createPlaylist(name: "Road", songIDs: [stored[1].id, stored[2].id, stored[0].id])
            library.setLiked(songID: stored[3].id, isLiked: true, propagatesServerMutation: false)
            library.updateLibraryReview(for: .song(stored[3].id), rating: 5, comment: "")
            library.recordPlayback(of: stored[1].id)
            library.recordPlayback(of: stored[0].id)
        }
    }

    /// 这一次刷新交来的:第一首原样,第五首改了标题,第六首换了封面,两首新的;第二、三、四首不见了。
    private func refresh(_ fixture: Fixture, prefix: String) -> [Song] {
        var retitled = fixture.fetched[4]
        retitled.title = "AM 5 (Live)"
        var cover = fixture.fetched[5]
        cover.coverArtFileName = "musicKit://artwork/library/L/600x600?at=item&fas=cloud&fat=Music221%2Fv4%2F4c%2Fcover%2Ejpg&id=87"
        let new = (7...8).map { n -> Song in
            var song = Song(
                id: "\(prefix)-am-\(n)", title: "AM \(n)", albumTitle: "AM New", artistName: "AM Artist",
                trackNumber: n, duration: 300, fileFormat: .aac, filePath: "\(prefix)-item-\(n)", sourceID: Self.appleMusic
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_300_000 + Double(n))
            return song
        }
        return [fixture.fetched[0], retitled, cover] + new
    }

    /// 模型不在时按 Apple Music 服务落地的那一串(与 `runSync` 相同):先比「不改」,有改动就事先读好,落地。
    private func landWithoutTheModel(_ library: MusicLibrary, _ incoming: [Song], _ step: String) async throws {
        let prepared = await library.prepareIncomingSongsOffMain(incoming)
        let unchanged = await library.prepareUnchangedIncomingSongs(
            prepared, affectedSourceIDs: [Self.appleMusic], pruneMissingSongs: true, mergeServerCatalogRows: false
        )
        XCTAssertNil(unchanged, "\(step): AM-a does not take a batch with new and missing rows")
        let readyToLand = await library.prepareIncomingSongsWithoutTheModel(
            prepared, affectedSourceIDs: [Self.appleMusic], notifyRemovals: true, pruneMissingSongs: true,
            mergeServerCatalogRows: false, indexMaintenance: .immediate
        )
        let preparation = try XCTUnwrap(readyToLand, "\(step): prepared (\(MusicLibrary.incomingRowsRefusalsForTesting ?? []))")
        XCTAssertTrue(library.applyPreparedIncomingSongs(preparation), "\(step): applied")
    }

    private func landLoaded(_ library: MusicLibrary, _ incoming: [Song]) async {
        library.addSongs(
            await library.prepareIncomingSongsOffMain(incoming), affectedSourceIDs: [Self.appleMusic], notifyRemovals: true,
            pruneMissingSongs: true, mergeServerCatalogRows: false, indexMaintenance: .immediate
        )
    }

    func testAnAppleMusicRefreshWithChangesWhileTheModelIsOutLandsLikeTheLoadedLibrary() async throws {
        let fixture = fixture("s7m")
        let storage = try await fixtureDirectory("s7m", songs: fixture.songs, setup: setup(fixture))
        let trio = try await launchTrio(storage, "s7m")
        let stored = fixture.stored
        let incoming = refresh(fixture, prefix: "s7m")

        await trio.loaded.waitForPendingIndex()
        let expected = await land(trio.loaded) { await landLoaded(trio.loaded, incoming) }
        XCTAssertEqual(expected.changeSets.flatMap(\.deletingIDs).sorted(), [stored[1].id, stored[2].id, stored[3].id].sorted())
        XCTAssertTrue(expected.notes.contains { $0.hasPrefix("removed ") }, "the removal is announced")
        XCTAssertTrue(expected.notes.contains { $0.hasPrefix("pruned ") }, "the prune is announced")
        for (index, library) in trio.outside.enumerated() {
            let step = index == 0 ? "released" : "never loaded"
            let actual = try await land(library) { try await landWithoutTheModel(library, incoming, step) }
            assertSameLanding(actual, expected, step)
        }
        assertOutsideTheModel(trio, "the refresh")
        let songIDs = fixture.songs.map(\.id) + incoming.map(\.id)
        let road = try XCTUnwrap(trio.loaded.allPlaylists.first { $0.name == "Road" })
        let expectedRoad = trio.loaded.rawSongIDs(forPlaylist: road.id)
        XCTAssertEqual(expectedRoad.first, fixture.sibling.id, "the removed song moves to its other copy")
        XCTAssertTrue(expectedRoad.dropFirst().first.map { trio.loaded.playlistPendingEntries[$0] != nil } == true,
                      "the removed song without another copy leaves a placeholder: \(expectedRoad)")
        XCTAssertEqual(trio.loaded.carriedSongMarksForTesting.keys.sorted(), [stored[3].id], "the liked, rated song's marks are carried")
        await settleLoadedCleanup(trio, songIDs: songIDs, "the refresh")
        for library in trio.outside {
            XCTAssertEqual(smallStatePicture(library, songIDs: songIDs), smallStatePicture(trio.loaded, songIDs: songIDs),
                           "small state while the model is out")
            XCTAssertEqual(library.storedSong(id: fixture.fetched[4].id)?.title, "AM 5 (Live)")
            XCTAssertNil(library.storedSong(id: stored[1].id))
        }
        let expectedCatalog = try await catalogPicture(trio.loaded)
        for library in trio.outside {
            let picture = try await catalogPicture(library)
            XCTAssertEqual(picture, expectedCatalog, "the catalog while the model is out")
        }

        // 第二次刷新经 Apple Music 服务本身落地(`commitLibrarySongs`:先「不改」的凭据,再事先读好的那一份,最后才 `addSongs`),
        // 接着镜像歌单、取消不喜欢的对账照常:又少一首、多一首。
        var second = incoming.filter { $0.id != "s7m-am-8" }
        var extra = incoming[3]
        extra.id = "s7m-am-9"
        extra.filePath = "s7m-item-9"
        second.append(extra)
        let access = AppleMusicLibraryAccess(storefrontCountryCode: nil, canPlayCatalogContent: false, canBecomeSubscriber: true)
        let mode = access.syncMode(hasCompleteDeviceLibrary: true)
        XCTAssertTrue(mode.shouldPruneMissingSongs)
        var services: [AppleMusicLibraryService] = []
        let suite = "s7m-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for library in trio.all {
            let appleMusic = AppleMusicService(playbackSettings: PlaybackSettingsStore(), library: library)
            services.append(AppleMusicLibraryService(library: library, appleMusic: appleMusic, defaults: defaults))
        }
        await trio.loaded.waitForPendingIndex()
        let expectedSecond = await land(trio.loaded) {
            let prepared = await trio.loaded.prepareIncomingSongsOffMain(second)
            services[0].commitLibrarySongs(prepared, librarySongIDs: second.map(\.id), syncMode: mode)
        }
        XCTAssertEqual(expectedSecond.changeSets.flatMap(\.deletingIDs), ["s7m-am-8"])
        for (index, library) in trio.outside.enumerated() {
            let step = index == 0 ? "released, through the service" : "never loaded, through the service"
            let actual = await land(library) {
                let prepared = await library.prepareIncomingSongsOffMain(second)
                let unchanged = await library.prepareUnchangedIncomingSongs(
                    prepared, affectedSourceIDs: [Self.appleMusic], pruneMissingSongs: true, mergeServerCatalogRows: false
                )
                let preparation = unchanged == nil ? await library.prepareIncomingSongsWithoutTheModel(
                    prepared, affectedSourceIDs: [Self.appleMusic], notifyRemovals: true, pruneMissingSongs: true,
                    mergeServerCatalogRows: false, indexMaintenance: .immediate
                ) : nil
                XCTAssertNotNil(preparation, step)
                services[index + 1].commitLibrarySongs(
                    prepared, librarySongIDs: second.map(\.id), syncMode: mode, unchanged: unchanged, incoming: preparation
                )
            }
            assertSameLanding(actual, expectedSecond, step)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: AppleMusicLibraryService.systemPlaylistID),
                           trio.loaded.rawSongIDs(forPlaylist: AppleMusicLibraryService.systemPlaylistID), "\(step): the mirror")
        }
        assertOutsideTheModel(trio, "the refresh through the service")
        try await assertEverythingEqualAfterLoading(trio, songIDs: songIDs + ["s7m-am-9"], "Apple Music")
    }

    /// 读的途中别处的一笔写落下来(补读的歌词):等它确认后从头再读,照样不装模型落地;读完、落地之前开始了一次装载:
    /// 读好的那一份不再作数,这一批跟在装载后面排队,装好后重放。两种都与装着的库(同样先写歌词)落地的相同。
    func testAPreparationIsReadAgainAfterAWriteAndQueuesBehindALoadThatStartsBeforeTheCommit() async throws {
        let fixture = fixture("s7r")
        let storage = try await fixtureDirectory("s7r", songs: fixture.songs, setup: setup(fixture))
        let trio = try await launchTrio(storage, "s7r")
        let incoming = refresh(fixture, prefix: "s7r")
        let lyricID = fixture.songs[2].id

        trio.loaded.updateLyricsText([lyricID: "words written during the read"])
        await trio.loaded.waitForPendingIndex()
        await landLoaded(trio.loaded, incoming)

        // 读的途中落一笔写:第二次读才作数。
        let never = trio.neverLoaded
        MusicLibrary.incomingRowsReadDidFinishForTesting = { [weak never] in
            MusicLibrary.incomingRowsReadDidFinishForTesting = nil
            never?.updateLyricsText([lyricID: "words written during the read"])
        }
        try await landWithoutTheModel(never, incoming, "a write during the read")
        XCTAssertNil(MusicLibrary.incomingRowsReadDidFinishForTesting, "the write landed during the read")
        XCTAssertEqual(never.storedSong(id: lyricID)?.lyricsText, "words written during the read")
        assertNoLoadAndNoArrayRead(never, since: trio.neverBefore, "read again after a write")
        XCTAssertEqual(never.deferredMutationCountForTesting, 0)

        // 读好之后、落地之前又进了一笔写:陈旧准备拒绝落地,随后走权威目录重新提交仍与基准一致。
        let released = trio.released
        let prepared = await released.prepareIncomingSongsOffMain(incoming)
        let maybePreparation = await released.prepareIncomingSongsWithoutTheModel(
            prepared, affectedSourceIDs: [Self.appleMusic], notifyRemovals: true, pruneMissingSongs: true,
            mergeServerCatalogRows: false, indexMaintenance: .immediate
        )
        let preparation = try XCTUnwrap(maybePreparation)
        released.updateLyricsText([lyricID: "words written during the read"])
        XCTAssertFalse(released.applyPreparedIncomingSongs(preparation), "the preparation no longer holds after an intervening write")
        try await landWithoutTheModel(released, incoming, "re-prepared after intervening write")
        XCTAssertEqual(released.deferredMutationCountForTesting, 0)
        MusicLibrary.incomingRowsRefusalsForTesting = []
        try await assertEverythingEqualAfterLoading(trio, songIDs: fixture.songs.map(\.id) + incoming.map(\.id), "reads and loads")
    }

    /// 播放页每次重绘都问「这首目录歌在曲库里是哪一行」:别的源入库、读标签时索引不动(以前每次都在主线程上把整个
    /// Apple Music 源重新解码一遍),这个源自己多了一首才跟着换。
    func testTheLibraryRowIndexFollowsOnlyTheAppleMusicRows() async throws {
        let fixture = fixture("s7i")
        let (library, _) = try makeLaunchedTwin("s7i", songs: fixture.songs)
        await library.waitForPendingIndex()
        await library.waitForCatalogMirror()
        func playing(_ n: Int) -> AppleMusicTrackIdentity {
            AppleMusicTrackIdentity(
                itemID: "100\(n)", title: "AM \(n)", artist: "AM Artist", album: "AM Album", duration: 200 + Double(n)
            )
        }
        let rows = AppleMusicLibraryRowIndex()
        let first = await rows.settledRowID(for: playing(1), in: library)
        XCTAssertEqual(first, fixture.stored[0].id)
        let absent = await rows.settledRowID(for: playing(7), in: library)
        XCTAssertNil(absent)

        let revisions = try XCTUnwrap(library.catalogHost?.revisions)
        let settled = rows.revision
        let sibling = fixture.sibling.sourceID
        let token = revisions.token(forSourceID: sibling)
        library.updateLyricsText([fixture.sibling.id: "words from another source"])
        for _ in 0..<500 where revisions.token(forSourceID: sibling) == token { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotEqual(revisions.token(forSourceID: sibling), token, "the other source's change arrived")
        XCTAssertEqual(rows.revision, settled, "another source's rows leave the index alone")

        var added = fixture.fetched[0]
        (added.id, added.title, added.filePath, added.duration) = ("s7i-am-7", "AM 7", "s7i-item-7", 207)
        library.addSongs([added], affectedSourceIDs: [Self.appleMusic], pruneMissingSongs: false)
        for _ in 0..<500 where await rows.settledRowID(for: playing(7), in: library) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rows.rowID(for: playing(7), in: library), added.id)
        XCTAssertEqual(rows.rowID(for: playing(1), in: library), fixture.stored[0].id)
    }
}
