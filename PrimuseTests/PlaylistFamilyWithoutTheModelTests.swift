import CloudKit
import Foundation
import os
import PrimuseKit
import XCTest
@testable import Primuse

/// S7c:歌单这一族在歌曲模型不在内存里时 —— iCloud 冲突时的歌单与播放记录合并、歌单占位与带走的标记的自动匹配、建歌单、导入、
/// 合并导入、亲手点亮占位、「我喜欢」的整份替换、文件夹歌单的成员 —— 与模型一直在内存里的库落地的结果逐项相同。三个库从同一份
/// 落了盘的目录启动(S7a 的办法):一个一直装着,一个装好后真放掉,一个从没装过;同样的几步交给三个库,每一步之后比小状态
/// (歌单与成员、占位、等认领的身份、喜欢、最近播放、评价、带走的标记)和要发给 iCloud 的那条记录;没装模型的两个不排队、不占用、
/// 不装、不读整库数组。最后把两个装回来再比一次。
@MainActor
final class PlaylistFamilyWithoutTheModelTests: IncomingRowsTwinTestCase {
    override func tearDown() async throws {
        MusicLibrary.placeholderMatchingCannotAnswerForTesting = false
        MusicLibrary.placeholderCandidateReadsForTesting = nil
        MusicLibrary.placeholderCandidatePathsForTesting = nil
        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = nil
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = nil
        MusicLibrary.launchMaintenanceEventsForTesting = nil
        try await super.tearDown()
    }

    /// 镜像刷新那一轮之类在启动之后才开始;这里的几步也要等启动窗口里的收尾做完、小状态落得了盘(同 S7e)。
    private func waitUntilSmallStateIsWritable(_ trio: Trio) async throws {
        for library in trio.outside {
            for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(library.appliesSmallStateWithoutTheModel, "small state is writable without the model")
        }
    }

    /// 整库快照里评分的修订时刻是落地那一刻取的(还回带走的标记时写的评分),三个库各不相同:换成记号再比。
    override func normalizedExport(_ export: MusicLibrary.PortableSnapshotExport, _ step: String) throws -> NSDictionary {
        let object = try super.normalizedExport(export, step)
        guard let reviews = object["libraryReviews"] as? [[String: Any]] else { return object }
        let copy = NSMutableDictionary(dictionary: object)
        copy["libraryReviews"] = reviews.map { review -> [String: Any] in
            var masked = review
            for key in ["ratingModifiedAt", "commentModifiedAt"] where masked[key] != nil { masked[key] = "<time>" }
            return masked
        }
        return copy
    }

    private func makeCloudSync(_ library: MusicLibrary, _ name: String) throws -> CloudKitSyncService {
        let suite = "s7c-cloud-\(name)-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return CloudKitSyncService(
            library: library,
            sourcesStore: SourcesStore(storageDirectoryURL: directory.appendingPathComponent("sources-\(name)")),
            radioStationsStore: RadioStationsStore(storeURL: directory.appendingPathComponent("radio-\(name).json")),
            scraperSettingsStore: ScraperSettingsStore(defaults: defaults)
        )
    }

    private static func identity(_ song: Song, as id: String? = nil, path: String? = nil, duration: Double? = nil) -> SongIdentity {
        SongIdentity(songID: id ?? song.id, title: song.title, artistName: song.artistName,
                     duration: duration ?? song.duration, cloudAccountID: nil, filePath: path ?? song.filePath)
    }

    private static func remotePlaylistRecord(_ playlist: Playlist, identities: [SongIdentity]) throws -> CKRecord {
        let type = CloudKitSyncService.RecordType.playlist
        let record = CKRecord(
            recordType: type, recordID: CKRecord.ID(recordName: "\(type)/\(playlist.id)", zoneID: CloudKitSyncService.zoneID)
        )
        record["name"] = playlist.name
        record["createdAt"] = playlist.createdAt
        record["updatedAt"] = playlist.updatedAt
        record["songIDs"] = identities.map(\.songID)
        record[CloudKitSyncService.songIdentitiesField] = try JSONEncoder().encode(
            PlaylistCloudSyncEnvelope(playlist: playlist, songIdentities: identities)
        )
        return record
    }

    private static func remoteHistoryRecord(_ identities: [SongIdentity]) throws -> CKRecord {
        let type = CloudKitSyncService.RecordType.playbackHistory
        let record = CKRecord(recordType: type, recordID: CKRecord.ID(
            recordName: "\(type)/\(CloudKitSyncService.playbackHistoryRecordName)", zoneID: CloudKitSyncService.zoneID
        ))
        record["songIDs"] = identities.map(\.songID)
        record["updatedAt"] = Date(timeIntervalSince1970: 1_720_000_000)
        record[CloudKitSyncService.songIdentitiesField] = try JSONEncoder().encode(identities)
        return record
    }

    /// 一次合并之后看得见的一切:成员(原样,含占位与等着的 id)、等着的身份、置顶、歌单本身(随机的操作 id 换成记号)、
    /// 最近播放与它等着的身份、占位的 id,以及此刻要发给 iCloud 的那条记录(成员 id、身份、信封里的歌单)。
    private struct MergeOutcome: Equatable {
        var members: [String]
        var pending: [SongIdentity]
        var playlist: String
        var history: [String]
        var historyPending: [SongIdentity]
        var placeholders: [String]
        var outgoing: [String]
    }

    private func mergeOutcome(_ library: MusicLibrary, _ sync: CloudKitSyncService, playlistID: String) -> MergeOutcome {
        func describe(_ playlist: Playlist?) -> String {
            guard var playlist else { return "none" }
            playlist.syncOperationID = playlist.syncOperationID.isEmpty ? "" : "<operation>"
            return "\(playlist.name) deleted=\(playlist.isDeleted) purged=\(playlist.isPurged) rev=\(playlist.syncRevision) "
                + "writer=\(playlist.syncWriterID) op=\(playlist.syncOperationID) pinned=\(playlist.pinnedSongIDs)"
        }
        var outgoing: [String] = []
        for (type, id) in [(CloudKitSyncService.RecordType.playlist, playlistID),
                           (CloudKitSyncService.RecordType.playbackHistory, CloudKitSyncService.playbackHistoryRecordName)] {
            switch sync.recordBuildOutcomeForTesting(recordType: type, localID: id) {
            case .built(let record):
                outgoing.append("\(type) ids=\((record["songIDs"] as? [String]) ?? [])")
                if let data = record[CloudKitSyncService.songIdentitiesField] as? Data {
                    if let envelope = try? JSONDecoder().decode(PlaylistCloudSyncEnvelope.self, from: data) {
                        outgoing.append("identities=\(envelope.songIdentities.map(\.songID)) playlist=\(describe(envelope.playlist))")
                    } else if let identities = try? JSONDecoder().decode([SongIdentity].self, from: data) {
                        outgoing.append("identities=\(identities.map { "\($0.songID)|\($0.title)|\($0.filePath)" })")
                    }
                }
            case .cannotAnswerNow:
                outgoing.append("\(type) cannot answer")
            case .gone:
                outgoing.append("\(type) gone")
            }
        }
        return MergeOutcome(
            members: library.rawSongIDs(forPlaylist: playlistID),
            pending: library.pendingSongIdentities(forPlaylist: playlistID),
            playlist: describe(library.allPlaylists.first { $0.id == playlistID }),
            history: library.recentPlaybackSongIDsForSync,
            historyPending: library.pendingHistoryIdentitiesForTesting,
            placeholders: library.playlistPendingEntries.keys.sorted(),
            outgoing: outgoing
        )
    }

    // MARK: - iCloud 冲突时的合并

    /// 两边都改过的歌单与播放记录走合并(拉到一条本机有待传的记录、本机这条保存撞上服务器更新的一份,都到这里):
    /// 1. 一首歌晚到(按 id 写进曲库,S7a),之后一张远端较新的歌单合并进来:本机自上次同步之后删了一首、加了一首,远端删了一首、
    ///    还有一首本机没有的(进等认领的身份)、一首按标题与时长认出来的、一首在停用源上的;
    /// 2. 一张本机较新的歌单(在等的身份里有那首晚到的歌,合并时先换成它);
    /// 3. 远端删掉的那张;
    /// 4. 播放记录:重复的、一首本机没有的(等着)。
    /// 每一步之后成员、等着的身份、置顶、最近播放与要发出去的记录三个库相同;没装模型的两个不占用、不装、不读整库数组,候选是从目录读的。
    /// 最后:目录答不了(不再跟写)时合并占用模型、装回来做,结果仍相同;装回来之后一切相同。
    func testCloudKitConflictMergesWithoutTheModelLikeTheLoadedLibrary() async throws {
        let songs = Self.fixture(prefix: "ckm")
        let later = Self.row("ckm-later", "Later Song", album: "Soon", artist: "Newcomer", path: "/Music/Soon/later.flac", duration: 210)
        let remoteOnly = Playlist(id: "ckm-remote", name: "From the other phone", syncRevision: 3, syncWriterID: "phone-2")
        var sharedID = ""
        let storage = try await fixtureDirectory("ckm", songs: songs) { library in
            let shared = library.createPlaylist(name: "Shared", songIDs: [songs[0].id, songs[4].id, songs[9].id])
            sharedID = shared.id
            library.markPlaylistSynced(id: shared.id, songIDs: [songs[0].id, songs[4].id, songs[9].id])
            library.replacePlaylistSongs(playlistID: shared.id, songIDs: [songs[0].id, songs[9].id, songs[2].id])
            _ = library.applyRemotePlaylist(remoteOnly, songIDs: [], identities: [
                Self.identity(songs[1]),
                Self.identity(later, as: "phone-2-later", path: "/Elsewhere/later.flac"),
                SongIdentity(songID: "phone-2-none", title: "Nowhere", artistName: nil, duration: 9, cloudAccountID: nil, filePath: "/x.flac"),
            ])
            library.recordPlayback(of: songs[2].id)
            library.recordPlayback(of: songs[5].id)
        }
        let trio = try await launchTrio(storage, "ckm")
        try await waitUntilSmallStateIsWritable(trio)
        XCTAssertEqual(trio.released.pendingSongIdentities(forPlaylist: remoteOnly.id).map(\.songID), ["phone-2-later", "phone-2-none"])
        let syncs = try trio.all.enumerated().map { index, library in try makeCloudSync(library, "ckm-\(index)") }

        // 保存失败的计划:没有服务器副本的歌单失败(条目没了、网络)只动小状态,不认身份;播放记录同样;音乐源照旧要模型。
        let failure: (CKRecord) -> (record: CKRecord, error: CKError) = { ($0, CKError(.networkFailure)) }
        let failedPlan = await syncs[1].failedSavePlan([
            failure(try Self.remotePlaylistRecord(remoteOnly, identities: [Self.identity(songs[1])])),
            failure(try Self.remoteHistoryRecord([Self.identity(songs[2])])),
        ])
        XCTAssertFalse(failedPlan.needsSongModel)
        XCTAssertTrue(failedPlan.writesSmallState)
        XCTAssertTrue(failedPlan.identities.isEmpty, "no server copy: nothing to resolve")
        let sourceFailure = CKRecord(recordType: CloudKitSyncService.RecordType.musicSource,
                                     recordID: CKRecord.ID(recordName: "MusicSource/x", zoneID: CloudKitSyncService.zoneID))
        let sourcePlan = await syncs[1].failedSavePlan([failure(sourceFailure)])
        XCTAssertTrue(sourcePlan.needsSongModel, "other types as before")

        // 1. 晚到的那首按 id 写进曲库(扫描的一批,S7a),认领要等下一次重试或合并。
        for library in trio.all {
            await library.waitForPendingIndex()
            library.addSongs([later], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
        }
        assertOutsideTheModel(trio, "the late song")

        func merge(_ step: String, playlistID: String, _ server: (MusicLibrary) throws -> CKRecord,
                   file: StaticString = #filePath, line: UInt = #line) async throws {
            var outcomes: [MergeOutcome] = []
            for (index, library) in trio.all.enumerated() {
                let sync = syncs[index]
                let localType = try server(library).recordType
                let localID = localType == CloudKitSyncService.RecordType.playbackHistory
                    ? CloudKitSyncService.playbackHistoryRecordName : playlistID
                guard case .built(let local) = sync.recordBuildOutcomeForTesting(recordType: localType, localID: localID) else {
                    return XCTFail("\(step) [\(index)]: the local record is built", file: file, line: line)
                }
                let plan = await sync.mergeConflictsForTesting([(local, try server(library))])
                XCTAssertFalse(plan.needsSongModel, "\(step) [\(index)]: a merge needs no whole-library arrays", file: file, line: line)
                if index > 0 {
                    XCTAssertNotNil(plan.resolution, "\(step) [\(index)]: the candidates came from the catalog", file: file, line: line)
                }
                library.flushRemotePlaylistDurabilityLedger()
                outcomes.append(mergeOutcome(library, sync, playlistID: playlistID))
            }
            XCTAssertEqual(outcomes[1], outcomes[0], "\(step): released", file: file, line: line)
            XCTAssertEqual(outcomes[2], outcomes[0], "\(step): never loaded", file: file, line: line)
            assertOutsideTheModel(trio, step, file: file, line: line)
        }

        // 2. 远端较新:基线是 [0, 4, 9];本机删了 4、加了 2;远端删了 9,还有一首本机没有的、一首按标题认的、一首停用源上的。
        try await merge("a newer remote playlist", playlistID: sharedID) { library in
            var remote = try XCTUnwrap(library.allPlaylists.first { $0.id == sharedID })
            remote.syncRevision += 5
            remote.syncWriterID = "phone-2"
            remote.syncOperationID = "remote-op-1"
            remote.name = "Shared (renamed)"
            return try Self.remotePlaylistRecord(remote, identities: [
                Self.identity(songs[0]), Self.identity(songs[4]),
                Self.identity(songs[5], as: "phone-2-comp", path: "/Elsewhere/comp.flac", duration: songs[5].duration + 0.4),
                Self.identity(songs[7], as: "phone-2-disabled", path: "/Elsewhere/b.flac"),
                SongIdentity(songID: "phone-2-gone", title: "Gone Song", artistName: "Nobody", duration: 120, cloudAccountID: nil, filePath: "/gone.flac"),
            ])
        }
        let merged = trio.loaded.rawSongIDs(forPlaylist: sharedID)
        XCTAssertFalse(merged.contains(songs[4].id), "removed locally since the base: not merged back")
        XCTAssertFalse(merged.contains(songs[9].id), "removed remotely since the base: dropped")
        XCTAssertTrue(merged.contains(songs[5].id), "resolved by title, duration and artist")
        XCTAssertTrue(merged.contains("phone-2-gone"), "a member this device does not have keeps its slot")
        XCTAssertEqual(trio.loaded.pendingSongIdentities(forPlaylist: sharedID).map(\.songID), ["phone-2-gone"])

        // 3. 本机较新:合并时把等着的「晚到的那首」换成本机的歌(远端那份里它还在,不算远端删掉的),远端多出的一首接在后面。
        try await merge("a newer local playlist with a waiting identity that now resolves", playlistID: remoteOnly.id) { library in
            var remote = try XCTUnwrap(library.allPlaylists.first { $0.id == remoteOnly.id })
            remote.syncRevision = 1
            return try Self.remotePlaylistRecord(remote, identities: [
                Self.identity(songs[1]),
                Self.identity(later, as: "phone-2-later", path: "/Elsewhere/later.flac"),
                SongIdentity(songID: "phone-2-none", title: "Nowhere", artistName: nil, duration: 9, cloudAccountID: nil, filePath: "/x.flac"),
                Self.identity(songs[3]),
            ])
        }
        XCTAssertTrue(trio.loaded.rawSongIDs(forPlaylist: remoteOnly.id).contains(later.id), "the waiting identity resolved")

        // 4. 远端删掉了这张歌单。
        try await merge("a remote deletion", playlistID: remoteOnly.id) { library in
            var remote = try XCTUnwrap(library.allPlaylists.first { $0.id == remoteOnly.id })
            remote.syncRevision += 7
            remote.syncWriterID = "phone-2"
            remote.isDeleted = true
            remote.deletedAt = Date(timeIntervalSince1970: 1_720_000_100)
            return try Self.remotePlaylistRecord(remote, identities: [Self.identity(songs[1])])
        }

        // 5. 播放记录:与本机重复的一首、一首新的、一首本机没有的。
        try await merge("a playback history merge", playlistID: sharedID) { _ in
            try Self.remoteHistoryRecord([
                Self.identity(songs[5]), Self.identity(songs[6]),
                SongIdentity(songID: "phone-2-old", title: "Old Song", artistName: nil, duration: 77, cloudAccountID: nil, filePath: "/old.flac"),
            ])
        }
        XCTAssertEqual(trio.loaded.pendingHistoryIdentitiesForTesting.map(\.songID), ["phone-2-old"])

        let ids = songs.map(\.id) + [later.id]
        for library in trio.outside {
            XCTAssertEqual(smallStatePicture(library, songIDs: ids), smallStatePicture(trio.loaded, songIDs: ids), "small state while out")
        }

        try await assertEverythingEqualAfterLoading(trio, songIDs: ids, "cloudkit merges")
    }

    // MARK: - 等认领的身份只按 id 重试(iOS 前台)

    /// 扫描的一批按 id 落地之后 8 秒的那一次重试,在 iOS 前台只按 id 认(同一个 id、本机文件源的相对路径):以前模型不在时它要可见数组,
    /// 拿占用装回来;现在从 CK-b 的候选答。三个库认出的、还等着的相同;没装模型的两个不占用、不装。
    func testTheExactIDRetryInTheForegroundAnswersFromTheCatalog() async throws {
        let songs = Self.fixture(prefix: "exr")
        let byID = Self.row("exr-by-id", "By ID", album: "Late", artist: "Comer", path: "/Music/Late/byid.flac")
        let local = Self.row("exr-local", "Local File", album: "Late", artist: "Comer", path: "/Music/Late/local.flac", duration: 205)
        let remote = Playlist(id: "exr-remote", name: "Remote", syncRevision: 2, syncWriterID: "phone-2")
        let identities = [
            Self.identity(byID),
            SongIdentity(songID: "phone-2-local", title: "Local File", artistName: nil, duration: 205, cloudAccountID: nil, filePath: local.filePath),
            SongIdentity(songID: "phone-2-title", title: songs[5].title, artistName: songs[5].artistName,
                         duration: songs[5].duration, cloudAccountID: nil, filePath: "/Elsewhere/title.flac"),
        ]
        let storage = try await fixtureDirectory("exr", songs: songs) { library in
            library.deviceLocalSourceIDsProvider = { [Self.sourceA] }
            _ = library.applyRemotePlaylist(remote, songIDs: [], identities: identities)
        }
        let trio = try await launchTrio(storage, "exr")
        try await waitUntilSmallStateIsWritable(trio)
        for library in trio.all {
            library.deviceLocalSourceIDsProvider = { [Self.sourceA] }
            library.suspendPendingIdentityResolution()
        }
        XCTAssertEqual(trio.loaded.pendingSongIdentities(forPlaylist: remote.id).count, 2, "the title identity resolved at the fixture; two wait")
        MusicLibrary.BackgroundMaintenanceTimer.delayForTesting = .seconds(1)
        MusicLibrary.BackgroundMaintenanceTimer.firedAfterSuspensionForTesting = false
        MusicLibrary.launchMaintenanceEventsForTesting = []
        for library in trio.all {
            library.addSongs([byID, local], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
            await library.waitForPendingIndex()
        }
        for library in trio.all {
            for _ in 0..<250 where !library.pendingSongIdentities(forPlaylist: remote.id).isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let expected = trio.loaded.rawSongIDs(forPlaylist: remote.id)
        XCTAssertTrue(expected.contains(byID.id), "loaded: the same id resolved")
        XCTAssertTrue(expected.contains(local.id), "loaded: the device-local path resolved")
        for library in trio.outside {
            XCTAssertEqual(library.rawSongIDs(forPlaylist: remote.id), expected, "the same members")
            XCTAssertEqual(library.pendingSongIdentities(forPlaylist: remote.id), trio.loaded.pendingSongIdentities(forPlaylist: remote.id))
        }
        assertOutsideTheModel(trio, "the exact-id retry")
        let events = MusicLibrary.launchMaintenanceEventsForTesting ?? []
        XCTAssertTrue(events.contains { $0.site == .pendingIdentities && $0.event == "without the song model" }, "answered from the catalog: \(events)")
        XCTAssertFalse(events.contains { $0.event.hasPrefix("hold") }, "no hold: \(events)")
    }

    // MARK: - 占位与带走的标记

    /// 歌单占位与带走的标记的自动匹配:剪枝留下的占位(原来那首的 id)、导入留下的占位(歌名、艺人、时长)、一条「可能是」不再成立的、
    /// 一首离开曲库时带走的喜欢与评分;之后那几首按 id 写回曲库(扫描的一批,S7a)。没装模型的两个从目录读候选、点亮、还回标记,
    /// 与装着的相同;目录答不了时什么都不动(不当成「没有」),答得了之后照样点亮。
    func testPlaceholdersAndCarriedMarksMatchFromTheCatalogLikeTheLoadedLibrary() async throws {
        let songs = Self.fixture(prefix: "phm")
        let returning = Self.row("phm-back", "Coming Back", album: "Return", artist: "Wanderer", path: "/Music/Wanderer/back.flac", duration: 230)
        let carried = Self.row("phm-carried", "Carried Tune", album: "Marks", artist: "Keeper", path: "/Music/Keeper/carried.flac", duration: 190)
        let nightDrive = Self.row("phm-night", "Night Drive", album: "Roads", artist: "Kai", path: "/Music/Kai/night.flac", duration: 200)
        let carriedAgain = Self.row("phm-carried-2", "Carried Tune", album: "Marks", artist: "Keeper", path: "/Music/Keeper/carried-2.flac", duration: 190)
        let imported = PlaylistPendingEntry(title: "Night Drive", artists: ["Kai"], album: "Roads", duration: 200, origin: "import")
        var stale = PlaylistPendingEntry(title: "Unmatchable Tune", artists: ["Nobody"], duration: 99, origin: "import")
        stale.suggestedSongID = songs[0].id
        let storage = try await fixtureDirectory("phm", songs: songs + [returning, carried]) { library in
            _ = library.createPlaylist(name: "Keep", songIDs: [songs[0].id, returning.id, songs[2].id])
            _ = library.createPlaylist(name: "Imported", members: [.song(songs[1].id), .pending(imported), .pending(stale)])
            library.setLiked(songID: carried.id, isLiked: true, propagatesServerMutation: false)
            library.updateLibraryReview(for: .song(carried.id), rating: 4, comment: "")
            // 一次扫描剪掉了这两首:歌单里留下占位,喜欢与评分带走。
            let kept = (songs + [returning, carried]).filter { $0.sourceID == Self.sourceA && $0.id != returning.id && $0.id != carried.id }
            library.addSongs(kept, affectedSourceIDs: [Self.sourceA])
        }
        let trio = try await launchTrio(storage, "phm")
        try await waitUntilSmallStateIsWritable(trio)
        XCTAssertFalse(trio.loaded.playlistPendingEntries.isEmpty, "the prune left placeholders")
        XCTAssertFalse(trio.loaded.carriedSongMarksForTesting.isEmpty, "the prune carried the marks")
        let ids = songs.map(\.id) + [returning.id, carried.id, nightDrive.id, carriedAgain.id]
        MusicLibrary.placeholderCandidateReadsForTesting = []

        func picture(_ library: MusicLibrary) -> [String] {
            smallStatePicture(library, songIDs: ids)
                + library.playlistPendingEntries.values.sorted { $0.id < $1.id }.map { "pending \($0.title) suggested=\($0.suggestedSongID ?? "-")" }
                + library.allLibraryReviews.sorted { $0.subject.storageKey < $1.subject.storageKey }
                    .map { "review \($0.subject.storageKey) \($0.rating.map(String.init) ?? "-") deleted=\($0.isDeleted)" }
        }
        func match(_ step: String) async {
            for library in trio.all {
                await library.waitForPendingIndex()
                library.schedulePlaylistPendingResolution(after: .milliseconds(10))
                library.scheduleCarriedMarksResolution(after: .milliseconds(10))
                await library.waitForPendingPlaylistResolution()
                await library.waitForCarriedMarksResolution()
            }
        }

        // 1. 那几首回来了(只合并的一批):回来的那首带着原来的 id,另一首按歌名、艺人、时长对上,带走的标记的那首换了文件。
        for library in trio.all {
            await library.waitForPendingIndex()
            library.addSongs([returning, nightDrive, carriedAgain], affectedSourceIDs: [Self.sourceA], notifyRemovals: false,
                             pruneMissingSongs: false)
        }
        // 目录答不了:没装模型的两个什么都不动。
        MusicLibrary.placeholderMatchingCannotAnswerForTesting = true
        let before = trio.outside.map(picture)
        await match("the catalog cannot answer")
        XCTAssertEqual(trio.outside.map(picture), before, "nothing lit, dropped or restored while the catalog cannot answer")
        assertOutsideTheModel(trio, "the catalog cannot answer")
        MusicLibrary.placeholderMatchingCannotAnswerForTesting = false

        await match("matched")
        assertOutsideTheModel(trio, "matched")
        XCTAssertFalse((MusicLibrary.placeholderCandidateReadsForTesting ?? []).isEmpty, "the candidates came from the catalog")
        let expected = picture(trio.loaded)
        let keepID = try XCTUnwrap(trio.loaded.allPlaylists.first { $0.name == "Keep" }?.id)
        let keepMembers = trio.loaded.rawSongIDs(forPlaylist: keepID)
        XCTAssertTrue(keepMembers.contains(returning.id), "the prune's placeholder lit up again")
        let nightLit = trio.loaded.allPlaylists.contains { trio.loaded.rawSongIDs(forPlaylist: $0.id).contains(nightDrive.id) }
        XCTAssertTrue(nightLit, "the imported placeholder lit up by title, artist and duration")
        let staleSuggestion = trio.loaded.playlistPendingEntries[stale.id]?.suggestedSongID
        XCTAssertNil(staleSuggestion, "a suggestion that no longer holds is withdrawn")
        for (index, library) in trio.outside.enumerated() {
            XCTAssertEqual(picture(library), expected, "[\(index)]: the same placeholders, suggestions, likes and reviews")
        }
        try await assertEverythingEqualAfterLoading(trio, songIDs: ids, "placeholders")
    }

    /// 标题主体的键验证过之后,元数据候选从键的索引里找,不是把整库的标题现算一遍(37 万首的库里那一遍要 6 到 9 秒)。
    func testPlaceholderCandidatesComeFromTheStoredMatchKeys() async throws {
        let songs = Self.fixture(prefix: "pmk")
        let nightDrive = Self.row("pmk-night", "Night Drive", album: "Roads", artist: "Kai", path: "/Music/Kai/night.flac", duration: 200)
        let imported = PlaylistPendingEntry(title: "Night Drive", artists: ["Kai"], album: "Roads", duration: 200, origin: "import")
        let storage = try await fixtureDirectory("pmk", songs: songs) { library in
            _ = library.createPlaylist(name: "Imported", members: [.song(songs[1].id), .pending(imported)])
        }
        let trio = try await launchTrio(storage, "pmk")
        try await waitUntilSmallStateIsWritable(trio)
        for library in trio.outside {
            let catalog = try XCTUnwrap(library.catalogHost?.mirror.readableCatalog)
            XCTAssertTrue(try catalog.buildPendingSortIndexes(), "the verification pass finishes")
            XCTAssertFalse(try catalog.hasPendingSortIndexes(), "the keys are verified")
        }
        MusicLibrary.placeholderCandidatePathsForTesting = []
        for library in trio.outside {
            await library.waitForPendingIndex()
            library.addSongs([nightDrive], affectedSourceIDs: [Self.sourceA], notifyRemovals: false, pruneMissingSongs: false)
            library.schedulePlaylistPendingResolution(after: .milliseconds(10))
            await library.waitForPendingPlaylistResolution()
        }
        let paths = MusicLibrary.placeholderCandidatePathsForTesting ?? []
        XCTAssertFalse(paths.isEmpty, "the candidates came from the catalog")
        XCTAssertEqual(Set(paths), ["index"], "every metadata read used the stored keys, none walked every title")
    }

    // MARK: - 建歌单、导入、合并导入、亲手点亮、「我喜欢」、文件夹歌单

    /// 歌单的名字与成员(占位换成它代替的那首),按名字排(新建的歌单 id 是随机的,三个库各不相同)。
    private func playlistPicture(_ library: MusicLibrary, songIDs: [String]) -> [String] {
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
        lines.append("pending " + library.playlistPendingEntries.values.map { "\($0.title)|\($0.suggestedSongID ?? "-")" }.sorted().joined(separator: ","))
        return lines
    }

    /// 建一张空的、一张带成员(有一首不在曲库里)、一张从导入建(对上的、没对上的、占位);一次导入好几份(新歌单、合并进已有的
    /// —— 重复的、新的、一个原来置灰的这次点亮 ——、「我喜欢」);再合并一次导入;亲手点亮一个占位;整份替换一张手动歌单和「我喜欢」
    /// (「我喜欢」里有一集本地播客、一章有声书:播客没列出来也留着);文件夹歌单换成员。每一步之后三个库相同,没装模型的两个
    /// 不排队、不占用、不装;最后装回来再比。
    func testCreateImportMergeLikedAndFolderPlaylistsWithoutTheModelLikeTheLoadedLibrary() async throws {
        var songs = Self.fixture(prefix: "pcm")
        var episode = Song(id: "pcm-ep-1", title: "Episode A1", albumTitle: "Daily Show", artistName: "Host", trackNumber: 1,
                           duration: 600, fileFormat: .mp3, filePath: "/Podcasts/Daily/1.mp3", sourceID: Self.sourceA, genre: "Podcast")
        episode.dateAdded = Date(timeIntervalSince1970: 1_700_000_900)
        songs.append(episode)
        let chapter = songs.first { $0.id.hasSuffix("book-1") }!
        let blue3 = songs.first { $0.id.hasSuffix("blue-3") }!
        let waitingBlue = PlaylistPendingEntry(title: blue3.title, artists: ["Ada"], album: "Blue Room", duration: blue3.duration, origin: "import")
        let unmatched = PlaylistPendingEntry(title: "Never Heard", artists: ["Ghost"], duration: 111, origin: "import")
        let handPicked = PlaylistPendingEntry(title: "Pick Me", artists: ["Someone"], duration: 150, origin: "import")
        let folderNode = LibraryFolderNodeID(sourceID: Self.sourceA, kind: .folder, normalizedRelativePath: "/music/mixtape")
        let storage = try await fixtureDirectory("pcm", songs: songs) { library in
            _ = library.createPlaylist(name: "Mix", songIDs: [songs[0].id, songs[9].id, songs[4].id])
            _ = library.createPlaylist(name: "Base", members: [.song(songs[2].id), .pending(waitingBlue)])
            for id in [songs[1].id, episode.id, chapter.id] {
                library.setLiked(songID: id, isLiked: true, propagatesServerMutation: false)
            }
            library.createFolderPlaylist(name: "Mixtape", nodeID: folderNode, cloudAccountID: nil, songIDs: [songs[4].id])
        }
        let trio = try await launchTrio(storage, "pcm")
        try await waitUntilSmallStateIsWritable(trio)
        let ids = songs.map(\.id)
        if trio.loaded.localPodcastShowID(forSongID: episode.id) == nil {
            print("REPORT_S7C_EPISODE_NOT_A_LOCAL_PODCAST the liked split is compared without a local podcast episode")
        }

        func step(_ name: String, file: StaticString = #filePath, line: UInt = #line, _ work: (MusicLibrary) throws -> Void) rethrows {
            for library in trio.all { try work(library) }
            let expected = playlistPicture(trio.loaded, songIDs: ids)
            XCTAssertEqual(playlistPicture(trio.released, songIDs: ids), expected, "\(name): released", file: file, line: line)
            XCTAssertEqual(playlistPicture(trio.neverLoaded, songIDs: ids), expected, "\(name): never loaded", file: file, line: line)
            assertOutsideTheModel(trio, name, file: file, line: line)
        }
        func playlistID(_ library: MusicLibrary, _ name: String) -> String {
            library.allPlaylists.first { $0.name == name && !$0.isDeleted }?.id ?? "missing-\(name)"
        }

        step("create an empty playlist") { _ = $0.createPlaylist(name: "Empty") }
        step("create a playlist with members") { _ = $0.createPlaylist(name: "With", songIDs: [songs[2].id, "pcm-missing", songs[3].id, songs[2].id]) }
        step("create a playlist from an import") { library in
            _ = library.createPlaylist(name: "Imported", members: [.song(songs[5].id), .song("pcm-missing-2"), .pending(unmatched), .pending(handPicked)])
        }
        step("import several playlists at once") { library in
            library.importPlaylists([
                .newPlaylist(name: "Batch new", members: [.song(songs[6].id), .song(songs[0].id), .song("pcm-missing-3")]),
                .merge(members: [.song(songs[0].id), .song(songs[8].id), .song(blue3.id), .song(songs[8].id)], playlistID: playlistID(library, "Base")),
                .merge(members: [.song(songs[9].id), .song(songs[3].id)], playlistID: playlistID(library, "Mix")),
                .likedSongs(songIDs: [songs[3].id]),
            ])
        }
        step("merge an import into an existing playlist") { library in
            library.mergeImportedPlaylist([.song(songs[3].id), .song(songs[0].id), .pending(unmatched), .song(songs[5].id)],
                                          intoPlaylist: playlistID(library, "Mix"))
        }
        step("resolve a placeholder by hand") { library in
            library.resolvePendingEntry(handPicked.id, inPlaylist: playlistID(library, "Imported"), with: songs[8].id)
        }
        step("replace the members of a manual playlist") { library in
            library.replacePlaylistSongs(playlistID: playlistID(library, "Mix"), songIDs: [songs[3].id, "pcm-missing-4", songs[0].id])
        }
        step("replace the liked list") { library in
            library.replacePlaylistSongs(playlistID: MusicLibrary.likedSongsPlaylistID, songIDs: [chapter.id, songs[3].id, songs[1].id])
        }
        try step("folder playlist memberships after a scan commit") { library in
            let id = playlistID(library, "Mixtape")
            let binding = try XCTUnwrap(library.allPlaylists.first { $0.id == id }?.folderBinding)
            library.applyFolderPlaylistMemberships([id: [songs[5].id, songs[4].id, "pcm-missing-5", songs[6].id]], expectedBindings: [id: binding])
        }
        step("create a folder playlist") { library in
            let node = LibraryFolderNodeID(sourceID: Self.sourceA, kind: .folder, normalizedRelativePath: "/music/loose")
            library.createFolderPlaylist(name: "Loose", nodeID: node, cloudAccountID: nil, songIDs: [songs[10].id])
        }
        XCTAssertTrue(trio.loaded.rawSongIDs(forPlaylist: MusicLibrary.likedSongsPlaylistID).contains(episode.id)
                      || trio.loaded.localPodcastShowID(forSongID: episode.id) == nil, "the unlisted episode stays liked")

        let expected = playlistPicture(trio.loaded, songIDs: ids)
        for library in trio.outside {
            await library.waitForPendingIndex()
            XCTAssertEqual(playlistPicture(library, songIDs: ids), expected, "after settling")
        }
    }

    func testPruningBatchAndPlaylistImportApplyDirectlyOnAuthoritativeCatalog() async throws {
        let songs = Self.fixture(prefix: "pcq")
        let storage = try await fixtureDirectory("pcq", songs: songs) { library in
            _ = library.createPlaylist(name: "Mix", songIDs: [songs[0].id])
        }
        let trio = try await launchTrio(storage, "pcq")
        try await waitUntilSmallStateIsWritable(trio)
        let ids = songs.map(\.id)
        func mixID(_ library: MusicLibrary) -> String { library.allPlaylists.first { $0.name == "Mix" }?.id ?? "" }

        let never = trio.neverLoaded
        never.addSongs(songs.filter { $0.sourceID == Self.sourceA }, affectedSourceIDs: [Self.sourceA])
        XCTAssertEqual(never.deferredMutationCountForTesting, 0, "a pruning batch applies directly on the authoritative catalog")
        never.mergeImportedPlaylist([.song(songs[3].id), .song(songs[0].id)], intoPlaylist: mixID(never))
        XCTAssertEqual(never.deferredMutationCountForTesting, 0, "the import applies directly after it")
        trio.loaded.addSongs(songs.filter { $0.sourceID == Self.sourceA }, affectedSourceIDs: [Self.sourceA])
        trio.loaded.mergeImportedPlaylist([.song(songs[3].id), .song(songs[0].id)], intoPlaylist: mixID(trio.loaded))
        await never.waitForCatalogMirror()
        await trio.loaded.waitForPendingIndex()
        XCTAssertEqual(playlistPicture(never, songIDs: ids), playlistPicture(trio.loaded, songIDs: ids), "applied in order")
    }

    func testServerPlaylistMirrorApply61Playlists2045SongsBatchesOutsideTheModel() async throws {
        var songs: [Song] = []
        songs.reserveCapacity(2_045)
        for index in 0..<2_045 {
            var song = Self.row(
                "fnm-song-\(index)",
                "Track \(index)",
                album: "Album \(index / 20)",
                artist: "Artist \(index % 15)",
                path: "/songs/fn-\(index).flac",
                duration: 210
            )
            song.sourceID = "64d56c-fn"
            songs.append(song)
        }
        let storage = try await fixtureDirectory("fnm-batch", songs: songs)
        let trio = try await launchTrio(storage, "fnm-batch")
        try await waitUntilSmallStateIsWritable(trio)
        let ids = songs.map(\.id)
        let fnSource = MusicSource(id: "64d56c-fn", name: "fnMusic", type: .fnMusic)

        var playlists: [ServerPlaylist] = []
        playlists.reserveCapacity(61)
        for pIndex in 0..<61 {
            let start = (pIndex * 33) % 2_045
            var trackIDs: [String] = []
            trackIDs.reserveCapacity(35)
            for offset in 0..<35 {
                let idx = (start + offset) % 2_045
                trackIDs.append("fn-\(idx)")
            }
            playlists.append(ServerPlaylist(
                id: "sp-\(pIndex)",
                name: "Playlist \(pIndex)",
                coverArtReference: "/cover/\(pIndex).jpg",
                trackIDs: trackIDs,
                reportedTrackCount: trackIDs.count,
                descriptionText: "Desc \(pIndex)"
            ))
        }
        let snapshot = ServerPlaylistSnapshot(playlists: playlists)

        let never = trio.neverLoaded
        let loaded = trio.loaded
        MusicLibrary.smallStatePresenceReadsForTesting = []
        defer { MusicLibrary.smallStatePresenceReadsForTesting = nil }

        let notificationCount = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: .primusePlaylistsDidChange, object: nil, queue: .main
        ) { _ in
            notificationCount.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let initialResult = ServerPlaylistMirror.apply(snapshot: snapshot, source: fnSource, library: never)
        XCTAssertEqual(initialResult.syncedPlaylistCount, 61)
        XCTAssertEqual(MusicLibrary.smallStatePresenceReadsForTesting?.count, 1, "Initial 61-playlist apply must batch presence checks into 1 SQLite read")
        XCTAssertEqual(notificationCount.withLock { $0 }, 1, "Initial 61-playlist apply must coalesce into 1 playlist-change notification")

        let loadedResult = ServerPlaylistMirror.apply(snapshot: snapshot, source: fnSource, library: loaded)
        XCTAssertEqual(loadedResult.syncedPlaylistCount, 61)
        XCTAssertEqual(playlistPicture(never, songIDs: ids), playlistPicture(loaded, songIDs: ids), "batched outside-model apply must match loaded library")

        // Second unchanged sync with verified cleanup performs 0 SQLite presence reads and 0 notifications.
        never.cleanPlaylistAndHistoryEntriesForTesting()
        loaded.cleanPlaylistAndHistoryEntriesForTesting()
        MusicLibrary.smallStatePresenceReadsForTesting = []
        notificationCount.withLock { $0 = 0 }
        let unchangedResult = ServerPlaylistMirror.apply(snapshot: snapshot, source: fnSource, library: never)
        XCTAssertEqual(unchangedResult.syncedPlaylistCount, 61)
        XCTAssertEqual(MusicLibrary.smallStatePresenceReadsForTesting?.count, 0)
        XCTAssertEqual(notificationCount.withLock { $0 }, 0)

        // Partial update + prune: rename 1 playlist, swap members on 1 playlist, drop 1 playlist.
        var updatedPlaylists = playlists.dropLast().map { $0 }
        updatedPlaylists[0] = ServerPlaylist(
            id: "sp-0", name: "Playlist 0 Renamed", coverArtReference: "/cover/new.jpg",
            trackIDs: ["fn-10", "fn-20", "fn-30"], reportedTrackCount: 3, descriptionText: "Updated desc"
        )
        let partialSnapshot = ServerPlaylistSnapshot(playlists: updatedPlaylists)
        MusicLibrary.smallStatePresenceReadsForTesting = []
        notificationCount.withLock { $0 = 0 }
        _ = ServerPlaylistMirror.apply(snapshot: partialSnapshot, source: fnSource, library: never)
        XCTAssertEqual(MusicLibrary.smallStatePresenceReadsForTesting?.count, 1)
        XCTAssertEqual(notificationCount.withLock { $0 }, 1)
        _ = ServerPlaylistMirror.apply(snapshot: partialSnapshot, source: fnSource, library: loaded)
        XCTAssertEqual(playlistPicture(never, songIDs: ids), playlistPicture(loaded, songIDs: ids))
    }
}
