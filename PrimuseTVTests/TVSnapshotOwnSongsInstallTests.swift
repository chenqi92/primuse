#if os(tvOS)
import CryptoKit
import Foundation
import PrimuseKit
import SQLite3
import XCTest
@testable import PrimuseTV

/// 电视自己扫过的歌,手机快照里又以手机的 id 出现时,装快照只写真正不同的行。
/// 以前同一首歌先按手机的 id 插一遍,再整批删掉:一万多首的飞牛曲库每次快照变了都要多写约 1.4 GB。
@MainActor
final class TVSnapshotOwnSongsInstallTests: XCTestCase {
    private struct RowWrites: Equatable, CustomStringConvertible {
        var inserted = 0
        var deleted = 0
        var updated = 0
        var description: String { "inserted=\(inserted) deleted=\(deleted) updated=\(updated)" }
    }

    /// 一台电视:飞牛(整串与前 32 位)、网盘(路径与文件 id)两个源的 id 与手机不同,NAS 的相同。
    @MainActor
    private final class Television {
        static let added = Date(timeIntervalSince1970: 1_800_000_000)
        let directory: URL
        let defaults: UserDefaults
        let defaultsName: String
        let sources: SourcesStore
        let library: MusicLibrary
        let store: TVStore
        let feiniu: MusicSource
        let drive: MusicSource
        let nas: MusicSource

        init() throws {
            let feiniu = MusicSource(id: "tv-own-feiniu", name: "Feiniu", type: .fnMusic)
            let drive = MusicSource(id: "tv-own-drive", name: "Drive", type: .googleDrive)
            let nas = MusicSource(id: "tv-own-nas", name: "NAS", type: .webdav)
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("TVSnapshotOwnSongs-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let defaultsName = "TVSnapshotOwnSongs.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
            let sources = SourcesStore(storageDirectoryURL: directory)
            let library = MusicLibrary(storageDirectory: directory)
            for source in [feiniu, drive, nas] { try sources.addDurably(source) }
            defaults.set([feiniu.id, drive.id, nas.id], forKey: "tv.scannedSourceIDs")
            store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
            (self.feiniu, self.drive, self.nas) = (feiniu, drive, nas)
            (self.directory, self.defaultsName, self.defaults) = (directory, defaultsName, defaults)
            (self.sources, self.library) = (sources, library)
        }

        func cleanup() { defaults.removePersistentDomain(forName: defaultsName) }

        static func digest(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        private func song(_ id: String, _ index: Int, _ source: MusicSource, _ path: String, genre: String) -> Song {
            Song(id: id, title: "Track \(index)", albumTitle: "Album \(index / 10)", artistName: "Test Artist",
                 trackNumber: index % 10 + 1, duration: 180, fileFormat: .flac, filePath: path,
                 sourceID: source.id, fileSize: 1_000, genre: genre, dateAdded: Self.added)
        }

        func feiniuPhoneID(_ index: Int) -> String { Self.digest("\(feiniu.id):fnmusic:guid-\(index)") }
        func feiniuTVID(_ index: Int) -> String { TVScanPipelinePolicy.canonicalSongID(feiniuPhoneID(index)) }
        func drivePath(_ index: Int) -> String { "/Music/Drive/\(index).flac" }
        func drivePhoneID(_ index: Int) -> String {
            TVScanPipelinePolicy.songID(sourceID: drive.id, path: drivePath(index))
        }
        func driveTVID(_ index: Int) -> String {
            TVScanPipelinePolicy.songID(sourceID: drive.id, path: drivePath(index),
                                        providerID: "file-\(index)", usesStableProviderIdentity: true)
        }

        func feiniuSong(_ index: Int, onTV: Bool) -> Song {
            song(onTV ? feiniuTVID(index) : feiniuPhoneID(index), index, feiniu, "/song/guid-\(index).flac",
                 genre: onTV ? "read on the TV" : "read on the phone")
        }
        func driveSong(_ index: Int, onTV: Bool) -> Song {
            song(onTV ? driveTVID(index) : drivePhoneID(index), index, drive, drivePath(index),
                 genre: onTV ? "read on the TV" : "read on the phone")
        }
        func nasSong(_ index: Int, genre: String = "shared") -> Song {
            let path = "/Music/NAS/\(index).flac"
            return song(TVScanPipelinePolicy.songID(sourceID: nas.id, path: path), index, nas, path, genre: genre)
        }

        /// 两边都写过快照之后才有的那种完整状态。
        func scan(feiniu: Int, drive: Int, nas: Int) async {
            library.addSongs((0..<feiniu).map { feiniuSong($0, onTV: true) }
                + (0..<drive).map { driveSong($0, onTV: true) } + (0..<nas).map { nasSong($0) })
            await library.waitForPendingIndex()
            _ = await library.persistNowAndWait()
        }

        func payload(_ snapshot: MusicLibrary.Snapshot, lyrics: [String: String] = [:]) throws -> LANSyncPayload {
            let encoder = LibrarySnapshotSync.makeSnapshotEncoder()
            var payload = LANSyncPayload(
                libraryGz: LibrarySnapshotSync.gzip(try encoder.encode(snapshot)),
                sourcesGz: LibrarySnapshotSync.gzip(try encoder.encode([feiniu, drive, nas])),
                credentials: CredentialBundle()
            )
            if !lyrics.isEmpty { payload.lyricsGz = LibrarySnapshotSync.gzip(try JSONEncoder().encode(lyrics)) }
            return payload
        }

        /// 与 `installSnapshot` 相同的几步,只是文件落在测试目录里。
        @discardableResult
        func install(_ payload: LANSyncPayload) async throws -> LibrarySnapshotSync.TVPayloadInstallPlan {
            let sync = LibrarySnapshotSync.shared
            _ = await library.persistNowAndWait()
            await library.beginExternalSnapshotWrite()
            let scanned = await store.locallyScannedSongs()
            let own = try XCTUnwrap(scanned)
            let local = try sources.validatedSourcesForSnapshot()
            let baseline = try XCTUnwrap(sync.readTVPayloadInstallBaseline(localSources: local, destinationDirectory: directory))
            let plan = try XCTUnwrap(sync.prepareTVPayloadInstall(
                payload, credentialReference: nil, fromCloud: true, preservingSongs: own, localSources: local,
                existingLibraryData: baseline.existingLibraryData, hasExistingRadioStations: true,
                destinationDirectory: directory, pageSize: 16
            ))
            XCTAssertTrue(sync.applyTVPayloadInstall(plan.files, destinationDirectory: directory))
            await store.reloadMerging(before: own, installed: plan)
            await library.waitForPendingIndex()
            library.endExternalSnapshotWrite()
            _ = await library.persistNowAndWait()
            try LibrarySnapshotSync.finishTVSnapshotImport(directory: directory)
            return plan
        }

        /// 旧版装快照的样子:手机的行照手机的 id 整份写进目录,同一首歌两行。`addSongs` 认得出是同一个文件,造不出这种状态。
        func installLikeAnOlderVersion(adding phoneSongs: [Song]) async throws {
            _ = await library.persistNowAndWait()
            let rows = await store.locallyScannedSongs()
            let own = try XCTUnwrap(rows)
            await library.beginExternalSnapshotWrite()
            let file = directory.appendingPathComponent("library-cache.json")
            var snapshot = try LibrarySnapshotSync.makeSnapshotDecoder().decode(
                MusicLibrary.Snapshot.self, from: LibrarySnapshotSync.persistedSmallStateSnapshotData(at: file)
            )
            snapshot.songs = phoneSongs + own
            snapshot.separateSongStore = nil
            try LibrarySnapshotSync.makeSnapshotEncoder().encode(snapshot).write(to: file, options: .atomic)
            await library.reloadFromDiskInBackground()
            library.endExternalSnapshotWrite()
            _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
        }

        /// 服务器已经认下的喜欢。直接点心会去连服务器,测试里没有服务器,会被撤回。
        func like(_ songID: String) { library.setLiked(songID: songID, isLiked: true, propagatesServerMutation: false) }

        // MARK: 数曲库目录里 song 表的行写入(触发器跨连接生效;写专辑归属的那一次不算)

        private var catalogPath: String { directory.appendingPathComponent("library-catalog.sqlite").path }

        private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
            var opened: OpaquePointer?
            defer { sqlite3_close(opened) }
            guard sqlite3_open_v2(catalogPath, &opened, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let opened else {
                throw CocoaError(.fileReadUnknown)
            }
            sqlite3_busy_timeout(opened, 5_000)
            return try body(opened)
        }

        func startCountingRowWrites() throws {
            try withDatabase { db in
                let sql = """
                    CREATE TABLE testRowWrite(kind TEXT NOT NULL);
                    CREATE TRIGGER testRowInserted AFTER INSERT ON song BEGIN INSERT INTO testRowWrite VALUES('i'); END;
                    CREATE TRIGGER testRowDeleted AFTER DELETE ON song BEGIN INSERT INTO testRowWrite VALUES('d'); END;
                    CREATE TRIGGER testRowUpdated AFTER UPDATE ON song WHEN OLD.effectiveAlbumRef IS NEW.effectiveAlbumRef
                    BEGIN INSERT INTO testRowWrite VALUES('u'); END;
                    """
                XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
            }
        }

        func takeRowWrites() async throws -> RowWrites {
            _ = await library.catalogHost?.waitUntilAuthoritativeWritesCommitted()
            return try withDatabase { db in
                var writes = RowWrites()
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT kind, count(*) FROM testRowWrite GROUP BY kind",
                                                  -1, &statement, nil), SQLITE_OK)
                while sqlite3_step(statement) == SQLITE_ROW {
                    let count = Int(sqlite3_column_int64(statement, 1))
                    switch String(cString: sqlite3_column_text(statement, 0)) {
                    case "i": writes.inserted = count
                    case "d": writes.deleted = count
                    default: writes.updated = count
                    }
                }
                XCTAssertEqual(sqlite3_exec(db, "DELETE FROM testRowWrite", nil, nil, nil), SQLITE_OK)
                return writes
            }
        }
    }

    func testSongsTheTVScannedAreNotWrittenAgainUnderThePhonesIDs() async throws {
        let tv = try Television()
        defer { tv.cleanup() }
        await tv.scan(feiniu: 120, drive: 40, nas: 40)
        // 电视上:点了喜欢、建了歌单、播过,正停在一首歌上(队列里还有一个手机的 id)。
        tv.like(tv.feiniuTVID(3))
        let tvPlaylist = tv.library.createPlaylist(name: "Living room")
        tv.library.add(songIDs: [tv.feiniuTVID(5), tv.driveTVID(5), tv.nasSong(5).id], toPlaylist: tvPlaylist.id)
        tv.library.recordPlayback(of: tv.driveTVID(7))
        let sessionStore = PlaybackSessionStore(url: tv.directory.appendingPathComponent("session.json"))
        try sessionStore.save(PlaybackSessionSnapshot(
            queueSongIDs: [tv.feiniuTVID(1), tv.feiniuPhoneID(2)], currentSongID: tv.feiniuPhoneID(2), currentIndex: 1,
            currentTime: 30, duration: 180, wasPlaying: false, shuffleEnabled: false, shuffledIndices: [0, 1],
            shufflePosition: 1, repeatMode: .off, isAtTrackEnd: false
        ))
        _ = await tv.library.persistNowAndWait()
        try tv.startCountingRowWrites()

        // 手机上:同样的文件,飞牛与网盘用手机自己的 id;另有三首电视还没扫到的。
        var phonePlaylist = Playlist(id: "phone-playlist", name: "Commute", syncRevision: 1)
        phonePlaylist.pinnedSongIDs = [tv.feiniuPhoneID(9)]
        var snapshot = MusicLibrary.Snapshot(
            songs: (0..<123).map { tv.feiniuSong($0, onTV: false) } + (0..<40).map { tv.driveSong($0, onTV: false) }
                + (0..<40).map { tv.nasSong($0) },
            playlists: [phonePlaylist]
        )
        snapshot.playlistSongIDs = [phonePlaylist.id: [
            tv.feiniuPhoneID(9), tv.drivePhoneID(9), tv.nasSong(9).id, tv.feiniuPhoneID(121),
        ]]
        snapshot.recentPlaybackSongIDs = [tv.feiniuPhoneID(11), tv.drivePhoneID(11)]
        snapshot.libraryReviews = [LibraryReview(
            subject: .song(tv.feiniuPhoneID(12)), rating: 5, comment: "Rated on the phone",
            updatedAt: Television.added, deletedAt: nil
        )]
        snapshot.generatedChapters = [SpokenChapterRecord(
            id: tv.drivePhoneID(13), chapters: [], transcriptFingerprint: "", providerName: "file", updatedAt: Television.added
        )]
        let lyricsName = MetadataAssetStore.shared.expectedLyricsFileName(for: tv.feiniuPhoneID(14))
        let lyrics = [lyricsName: Data(#"[{"id":"1","timestamp":1,"text":"la"}]"#.utf8).base64EncodedString()]

        let first = try await tv.install(tv.payload(snapshot, lyrics: lyrics))
        let firstWrites = try await tv.takeRowWrites()
        print("TV_SNAPSHOT_WRITES first \(firstWrites) of \(snapshot.songs.count) phone rows, named differently: \(first.replacedSongIDs.count)")
        XCTAssertEqual(firstWrites.inserted, 3, "Only the songs this TV did not have")
        XCTAssertEqual(firstWrites.deleted, 0)
        XCTAssertEqual(firstWrites.updated, 0)
        XCTAssertEqual(first.replacedSongIDs.count, 163)
        XCTAssertEqual(first.replacedLyricsSongIDs, [tv.feiniuPhoneID(14): tv.feiniuTVID(14)])
        XCTAssertEqual(tv.library.catalogTotalSongCount(), 203)

        // 电视扫到的那一行留着,手机独有的歌用电视的 id。
        XCTAssertEqual(tv.library.song(id: tv.feiniuTVID(0))?.genre, "read on the TV")
        XCTAssertEqual(tv.library.song(id: tv.driveTVID(0))?.genre, "read on the TV")
        XCTAssertEqual(tv.library.song(id: tv.feiniuTVID(121))?.genre, "read on the phone")
        XCTAssertNil(tv.library.song(id: tv.feiniuPhoneID(121)))
        XCTAssertNil(tv.library.song(id: tv.drivePhoneID(0)))

        func assertUserData(_ line: UInt = #line) throws {
            XCTAssertTrue(tv.library.isLiked(songID: tv.feiniuTVID(3)), line: line)
            XCTAssertEqual(tv.library.songIDs(forPlaylist: tvPlaylist.id),
                           [tv.feiniuTVID(5), tv.driveTVID(5), tv.nasSong(5).id], line: line)
            XCTAssertEqual(tv.library.songIDs(forPlaylist: phonePlaylist.id),
                           [tv.feiniuTVID(9), tv.driveTVID(9), tv.nasSong(9).id, tv.feiniuTVID(121)], line: line)
            XCTAssertEqual(tv.library.playlists.first { $0.id == phonePlaylist.id }?.pinnedSongIDs,
                           [tv.feiniuTVID(9)], line: line)
            XCTAssertEqual(tv.library.recentPlaybackSongIDsForSync,
                           [tv.driveTVID(7), tv.feiniuTVID(11), tv.driveTVID(11)], line: line)
            XCTAssertEqual(tv.library.libraryReview(for: .song(tv.feiniuTVID(12)))?.rating, 5, line: line)
            XCTAssertNotNil(tv.library.generatedChapterRecord(id: tv.driveTVID(13)), line: line)
            let session = try XCTUnwrap(try sessionStore.load(), line: line)
            XCTAssertEqual(session.queueSongIDs, [tv.feiniuTVID(1), tv.feiniuTVID(2)], line: line)
            XCTAssertEqual(session.currentSongID, tv.feiniuTVID(2), line: line)
        }
        try assertUserData()

        // 手机又变了:加了一首飞牛的歌,改了一首 NAS 歌的流派。只写这两行,歌词没变也不重写。
        snapshot.songs.append(tv.feiniuSong(123, onTV: false))
        snapshot.songs = snapshot.songs.map { $0.id == tv.nasSong(1).id ? tv.nasSong(1, genre: "edited") : $0 }
        let second = try await tv.install(tv.payload(snapshot, lyrics: lyrics))
        let secondWrites = try await tv.takeRowWrites()
        print("TV_SNAPSHOT_WRITES second \(secondWrites)")
        XCTAssertEqual(secondWrites, RowWrites(inserted: 1, deleted: 0, updated: 1))
        XCTAssertFalse(second.files.keys.contains { $0.lastPathComponent == lyricsName })
        XCTAssertEqual(tv.library.song(id: tv.nasSong(1).id)?.genre, "edited")
        try assertUserData()

        // 只有歌单变了:一行歌也不写。
        snapshot.playlists.append(Playlist(id: "phone-second", name: "Gym", syncRevision: 1))
        snapshot.playlistSongIDs?["phone-second"] = [tv.drivePhoneID(20)]
        try await tv.install(tv.payload(snapshot, lyrics: lyrics))
        let thirdWrites = try await tv.takeRowWrites()
        print("TV_SNAPSHOT_WRITES third \(thirdWrites)")
        XCTAssertEqual(thirdWrites, RowWrites())
        XCTAssertEqual(tv.library.songIDs(forPlaylist: "phone-second"), [tv.driveTVID(20)])
        try assertUserData()

        // 重开一次,磁盘上也是这样。
        let reopened = MusicLibrary(storageDirectory: tv.directory)
        await reopened.whenReady()
        XCTAssertEqual(reopened.catalogTotalSongCount(), 204)
        XCTAssertTrue(reopened.isLiked(songID: tv.feiniuTVID(3)))
    }

    /// 旧版同步到一半退出留下的重复行:收一次就收干净,之后不再写。
    func testDuplicateRowsLeftByAnOlderVersionAreCollapsedOnce() async throws {
        let tv = try Television()
        defer { tv.cleanup() }
        await tv.scan(feiniu: 60, drive: 20, nas: 0)
        tv.like(tv.feiniuTVID(3))
        _ = await tv.library.persistNowAndWait()
        try tv.startCountingRowWrites()
        try await tv.installLikeAnOlderVersion(
            adding: (0..<60).map { tv.feiniuSong($0, onTV: false) } + (0..<20).map { tv.driveSong($0, onTV: false) }
        )
        tv.like(tv.feiniuPhoneID(4))
        let duplicated = try await tv.takeRowWrites()
        print("TV_SNAPSHOT_WRITES older-version insert \(duplicated)")
        XCTAssertEqual(duplicated, RowWrites(inserted: 80))
        XCTAssertEqual(tv.library.catalogTotalSongCount(), 160)

        let finished = await tv.store.canonicalizeLegacySongIDs()
        XCTAssertTrue(finished)
        // 返回时目录已经落定:总数当场就对。
        XCTAssertEqual(tv.library.catalogTotalSongCount(), 100)
        let own = (0..<60).map { tv.feiniuSong($0, onTV: true) } + (0..<20).map { tv.driveSong($0, onTV: true) }
        await tv.store.adoptTVSongIDsForLocallyScannedFiles(before: own)
        await tv.library.waitForPendingIndex()
        let collapsed = try await tv.takeRowWrites()
        print("TV_SNAPSHOT_WRITES older-version delete \(collapsed)")
        XCTAssertEqual(collapsed.deleted, 80)
        XCTAssertEqual(collapsed.inserted, 0)
        XCTAssertEqual(tv.library.catalogTotalSongCount(), 80)
        XCTAssertTrue(tv.library.isLiked(songID: tv.feiniuTVID(3)))
        XCTAssertTrue(tv.library.isLiked(songID: tv.feiniuTVID(4)))

        _ = await tv.store.canonicalizeLegacySongIDs()
        await tv.store.adoptTVSongIDsForLocallyScannedFiles(before: own)
        let again = try await tv.takeRowWrites()
        XCTAssertEqual(again, RowWrites())

        try await tv.install(tv.payload(MusicLibrary.Snapshot(
            songs: (0..<60).map { tv.feiniuSong($0, onTV: false) } + (0..<20).map { tv.driveSong($0, onTV: false) },
            playlists: []
        )))
        let installed = try await tv.takeRowWrites()
        XCTAssertEqual(installed, RowWrites())
        XCTAssertTrue(tv.library.isLiked(songID: tv.feiniuTVID(4)))
    }
}
#endif
