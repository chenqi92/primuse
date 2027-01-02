import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class FolderRescanMoveTests: XCTestCase {
    private func makeFixture(type: MusicSourceType = .webdav) throws -> Fixture {
        let env = try Fixture(type: type)
        let cache = CueSheetScanCache.directory(sourceID: env.source.id).deletingLastPathComponent()
        addTeardownBlock { @MainActor [root = env.root] in
            await withCheckedContinuation { continuation in
                SourceCacheReclamationQueue.enqueue { continuation.resume() }
            }
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: cache)
        }
        _ = closingAtTeardown(env.library)
        return env
    }

    func testArtistPictureDiscoveryByPathAndProviderID() async throws {
        let sources: [MusicSourceType] = [
            .webdav, .smb, .ftp, .sftp, .nfs, .s3, .openList, .infiniCloud, .oneDrive, .aliyunDrive,
            .googleDrive, .dropbox, .drime, .pan115, .pan123, .guangya, .pcloud
        ]
        for type in sources {
            let env = try makeFixture(type: type)
            var files = ["Track.flac": Data(count: 2048), "cover.jpg": Data(count: 100)]
            await env.files.set(["Album": files])
            await env.scan()
            let song = try XCTUnwrap(env.library.songs.first, type.rawValue)
            func picture() -> String? {
                let index = env.service.libraryFolderSyncIndex(for: env.source.id)
                let catalog = SourceArtistArtworkCatalog.resolvable(sourceID: env.source.id, index: index)
                let ref = catalog.automaticReference(forSongID: song.id, artistNames: ["Singer"])
                return AutomaticArtistArtworkReference.resolve(ref)?.entry(forArtistName: "Singer")?.reference
            }
            XCTAssertNil(picture(), type.rawValue)
            files["Singer.jpg"] = Data(count: 120)
            await env.files.set(["Album": files])
            await env.scan()
            let expected = type.usesOpaqueDirectoryIdentifiers ? "Album-Singer.jpg" : "/Music/Album/Singer.jpg"
            XCTAssertEqual(picture(), expected, type.rawValue)
            XCTAssertEqual(env.library.songs.map(\.id), [song.id], type.rawValue)
        }
    }

    func testRescanningOnlyDestinationPreservesTracksAndAllowsReusingOldPath() async throws {
        let env = try makeFixture()
        let album = ["CD1.cue": cue("A"), "CD1.flac": Data(count: 1024), "Single.flac": Data(count: 512)]
        await env.files.set(["Old": album, "Elsewhere": ["Other.flac": Data(count: 20)]])
        await env.scan()
        let initial = env.library.songs
        XCTAssertEqual(initial.count, 4)
        let moved = initial.filter { $0.filePath.hasPrefix("/Music/Old/") }
        XCTAssertEqual(moved.filter(\.isCueTrack).count, 2)
        let liked = try XCTUnwrap(moved.first(where: \.isCueTrack))
        env.library.setLiked(songID: liked.id, isLiked: true, propagatesServerMutation: false)
        let playlist = env.library.createPlaylist(name: "Saved", songIDs: moved.map(\.id))

        // 整个旧目录已消失，另一个目录有变化也不能扫进来。
        await env.files.set(["New": album, "Elsewhere": ["Extra.flac": Data(count: 20)]])
        await env.scan("New")
        XCTAssertEqual(Set(env.library.songs.map(\.id)), Set(initial.map(\.id)))
        XCTAssertTrue(env.library.isLiked(songID: liked.id))
        XCTAssertEqual(env.library.rawSongIDs(forPlaylist: playlist.id), moved.map(\.id))
        for original in moved {
            let row = try XCTUnwrap(env.library.storedSong(id: original.id))
            XCTAssertEqual(row.filePath, original.filePath.replacingOccurrences(of: "/Old/", with: "/New/"))
            XCTAssertEqual(row.dateAdded, original.dateAdded)
            if row.isCueTrack { XCTAssertEqual(row.cueSheetPath, "/Music/New/CD1.cue") }
        }
        let index = env.service.libraryFolderSyncIndex(for: env.source.id)
        XCTAssertNil(index["path:/music/old/cd1.flac"])
        XCTAssertEqual(Set(index["path:/music/new/cd1.flac"]?.songIDs ?? []), Set(moved.filter(\.isCueTrack).map(\.id)))
        await env.scan("New")
        XCTAssertEqual(env.library.songs.count, 4)

        await env.files.set(["Old": album, "New": album])
        await env.scan("Old")
        XCTAssertEqual(env.library.songs.count, 7)
        await env.scan()
        XCTAssertEqual(Set(env.library.songs.map(\.id)).count, 6)
        XCTAssertEqual(env.library.songs.filter(\.isCueTrack).count, 4)
        for row in moved { XCTAssertTrue(env.library.storedSong(id: row.id)?.filePath.hasPrefix("/Music/New/") == true) }
    }

    func testRescanningMovedTwinsPreservesFavoritesAndPlaylistOrder() async throws {
        for names in [["caf\u{E9}.flac", "cafe\u{301}.flac"], ["Song.flac", "song.flac"]] {
            let env = try makeFixture()
            await env.files.setTwins(names, in: "Old")
            await env.scan()
            let original = try names.map { name in
                try XCTUnwrap(env.library.songs.first { $0.filePath.utf8.elementsEqual(("/Music/Old/" + name).utf8) })
            }
            XCTAssertNotEqual(original[0].id, original[1].id)
            env.library.setLiked(songID: original[0].id, isLiked: true, propagatesServerMutation: false)
            let playlist = env.library.createPlaylist(name: "Saved", songIDs: original.map(\.id))
            await env.files.setTwins(Array(names.reversed()), in: "New")
            await env.scan("New")
            XCTAssertEqual(env.library.songs.count, 2)
            XCTAssertEqual(env.library.rawSongIDs(forPlaylist: playlist.id), original.map(\.id))
            for (offset, old) in original.enumerated() {
                let moved = try XCTUnwrap(env.library.storedSong(id: old.id))
                XCTAssertTrue(moved.filePath.utf8.elementsEqual(("/Music/New/" + names[offset]).utf8))
                XCTAssertTrue(env.service.sourceFileName(for: moved)?.utf8.elementsEqual(names[offset].utf8) == true)
                XCTAssertEqual(env.library.isLiked(songID: moved.id), offset == 0)
            }
        }
    }

    func testRealCopiesAndInconclusiveListingsRemainSeparate() async throws {
        for condition in [Files.Condition.normal, .denied, .missingOnce, .noVersion, .differentVersion] {
            let env = try makeFixture()
            let album = ["01.flac": Data(count: 500)]
            await env.files.set(["Old": album], condition: condition == .noVersion ? .noVersion : .normal)
            await env.scan()
            let id = try XCTUnwrap(env.library.songs.first?.id)
            let missing = condition == .noVersion || condition == .differentVersion
            await env.files.set(["Old": missing ? [:] : album, "New": album], condition: condition)
            await env.scan("New")
            XCTAssertEqual(env.library.songs.count, 2, "\(condition)")
            XCTAssertEqual(env.library.storedSong(id: id)?.filePath, "/Music/Old/01.flac")
        }
    }

    func testStaleIDsInTheSyncIndexDoNotDuplicateCatalogRowsAtTheSamePath() async throws {
        let env = try makeFixture()
        await env.files.set(["Old": ["CD1.cue": cue("A"), "CD1.flac": Data(count: 1024), "Single.flac": Data(count: 512)]])
        await env.scan()
        let migrated = env.library.songs.map { song -> Song in
            var row = song
            row.id = "imported-" + row.id
            return row
        }
        XCTAssertEqual(migrated.count, 3)
        env.library.addSongs(migrated, affectedSourceIDs: [env.source.id], pruneMissingSongs: true)
        await env.library.waitForPendingIndex()
        let ids = Set(migrated.map(\.id))
        XCTAssertEqual(Set(env.library.songs.map(\.id)), ids)
        let originalState = try XCTUnwrap(env.service.syncStates[env.source.id])
        XCTAssertTrue(Set(originalState.index.values.flatMap(\.songIDs)).isDisjoint(with: ids))
        await env.scan("Old")
        XCTAssertEqual(Set(env.library.songs.map(\.id)), ids)
        XCTAssertEqual(Set(env.service.libraryFolderSyncIndex(for: env.source.id).values.flatMap(\.songIDs)), ids)
        try await env.service.persistSyncState(originalState)
        await env.scan()
        XCTAssertEqual(Set(env.library.songs.map(\.id)), ids)
    }

    func testStaleOldPathCannotOverwriteAnotherDirectoryOrPruneIt() async throws {
        let env = try makeFixture()
        let album = ["CD1.cue": cue("A"), "CD1.flac": Data(count: 1024), "Single.flac": Data(count: 512)]
        await env.files.set(["Old": album])
        await env.scan()
        let relocated = env.library.songs.map { song -> Song in
            var row = song
            row.filePath = row.filePath.replacingOccurrences(of: "/Old/", with: "/New/")
            row.cueSheetPath = row.cueSheetPath?.replacingOccurrences(of: "/Old/", with: "/New/")
            return row
        }
        env.library.replaceSongs(relocated)
        await env.library.waitForPendingIndex()
        await env.files.set(["Old": album, "New": album])
        await env.scan("Old")
        XCTAssertEqual(env.library.songs.count, 6)
        for row in relocated { XCTAssertEqual(env.library.storedSong(id: row.id)?.filePath, row.filePath) }
        await env.files.set(["Old": [:], "New": album])
        await env.scan("Old")
        XCTAssertEqual(Set(env.library.songs.map(\.id)), Set(relocated.map(\.id)))
    }

    func testMoveStillRecognizedWhenOnlyTheCatalogSurvives() async throws {
        let env = try makeFixture(type: .openList)
        let album = ["CD1.cue": cue("A"), "CD1.flac": Data(count: 1024), "Single.flac": Data(count: 512)]
        await env.files.set(["Old": album])
        await env.scan()
        let original = Set(env.library.songs.map(\.id))
        XCTAssertEqual(original.count, 3)
        var state = try XCTUnwrap(env.service.syncStates[env.source.id])
        state.index = SourceSyncIndex()
        state.indexBaselineLost = true
        try await env.service.persistSyncState(state)
        XCTAssertTrue(env.service.libraryFolderSyncIndex(for: env.source.id).isEmpty)
        var updated = album
        updated["CD1.cue"] = cue("B")
        await env.files.set(["Old": [:], "New": updated])
        await env.scan("New")
        XCTAssertEqual(Set(env.library.songs.map(\.id)), original)
        XCTAssertTrue(env.library.songs.allSatisfy { $0.filePath.hasPrefix("/Music/New/") })
        XCTAssertEqual(env.library.songs.filter(\.isCueTrack).map(\.title).sorted(), ["B1", "B2"])
    }

    func testAmbiguousOriginalsAreNeverMatchedByNameAndSize() async throws {
        let env = try makeFixture()
        let album = ["01.flac": Data(count: 500)]
        await env.files.set(["Old": album, "Copy": album])
        await env.scan()
        await env.files.set(["New": album])
        await env.scan("New")
        XCTAssertEqual(env.library.songs.count, 3)
        let requests = await env.files.listings
        XCTAssertEqual(requests, ["/Music/New"])
    }

    func testDeepRescanRefreshesSameVersionSheetAndUpdatesIncrementalCache() async throws {
        let env = try makeFixture()
        await env.files.set(["Old": ["CD1.cue": cue("A"), "CD1.flac": Data(count: 1024)]])
        await env.scan()
        let originalIDs = Set(env.library.songs.map(\.id))
        XCTAssertEqual(originalIDs.count, 2)
        await env.files.set(["Old": ["CD1.cue": cue("B"), "CD1.flac": Data(count: 1024)]])
        await env.scan("Old")
        let cachedReads = await env.files.reads
        XCTAssertEqual(cachedReads, 0)
        await env.scan("Old", mode: .deep)
        XCTAssertEqual(env.library.songs.map(\.title).sorted(), ["B1", "B2"])
        await env.scan()
        let reads = await env.files.reads
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(env.library.songs.map(\.title).sorted(), ["B1", "B2"])
        XCTAssertEqual(Set(env.library.songs.map(\.id)), originalIDs)
    }

    func testPartialCatalogLossRestoresMissingTrackAtOriginalPath() async throws {
        let env = try makeFixture()
        await env.files.set(["Old": ["CD1.cue": cue("A"), "CD1.flac": Data(count: 1024), "01.flac": Data(count: 512)]])
        await env.scan()
        let original = env.library.songs
        XCTAssertEqual(original.count, 3)
        for folder in ["Old", nil] {
            env.library.addSongs(original.filter { $0.isCueTrack && $0.trackNumber == 1 },
                                 affectedSourceIDs: [env.source.id], pruneMissingSongs: true)
            await env.library.waitForPendingIndex()
            XCTAssertEqual(env.library.songs.count, 1)
            await env.scan(folder)
            XCTAssertEqual(Set(env.library.songs.map(\.id)), Set(original.map(\.id)))
        }
    }

    func testDuplicateSheetsShareOneTimelineButOtherCutsAndDiscsRemainSeparate() async throws {
        let env = try makeFixture()
        let fallback = String(decoding: cue("B"), as: UTF8.self).replacingOccurrences(of: "CD1.flac", with: "CD1.wav")
        var album = ["CD1.flac": Data(count: 1024), "A.cue": Data(fallback.utf8),
                     "CD1.cue": cue("A"), "CD1.utf8.cue": cue("A")]
        await env.files.set(["Old": album, "Second": ["CD1.flac": Data(count: 1024), "CD1.cue": cue("C")]])
        await env.scan()
        XCTAssertEqual(env.library.songs.map(\.title).sorted(), ["A1", "A2", "C1", "C2"])
        let ids = Set(env.library.songs.map(\.id))
        await env.scan("Old")
        XCTAssertEqual(Set(env.library.songs.map(\.id)), ids)
        let alternative = String(decoding: cue("D"), as: UTF8.self).replacingOccurrences(of: "03:00:00", with: "04:00:00")
        album["other.cue"] = Data(alternative.utf8)
        await env.files.set(["Old": album])
        await env.scan("Old")
        XCTAssertEqual(env.library.songs.map(\.title).sorted(), ["A1", "A2", "C1", "C2", "D1", "D2"])
        XCTAssertTrue(ids.isSubset(of: Set(env.library.songs.map(\.id))))
    }

    /// 一张八轨的整轨镜像:先找到,再扫一遍、自动刷新一遍、读过标签、单独重扫、完整重扫,一直是八轨,还是原来那几行,
    /// 读标签补上的专辑艺术家和最后一轨的时长也不丢。
    func testEveryTrackOfADiscSurvivesRescansAnAutomaticRefreshAndTheTagRead() async throws {
        let env = try makeFixture(type: .smb)
        await env.files.set(["Disc": disc(tracks: 8)])
        await env.scan()
        let first = tracks(env)
        XCTAssertEqual(first.compactMap(\.trackNumber), Array(1...8))
        let tags = MetadataService.SongMetadata(title: "Sample", albumArtist: "Sample Band", duration: 1_592.72, sampleRate: 44_100, bitDepth: 16)
        env.library.replaceSongs(first.map {
            MetadataBackfillService.mergeSong(bare: $0, metadata: tags, restrictsToBareRows: false, sourceFileName: "Sample.wav")
        })
        await env.library.waitForPendingIndex()
        func check(_ step: String) {
            let rows = tracks(env)
            XCTAssertEqual(rows.map(\.id), first.map(\.id), step)
            XCTAssertEqual(rows.map(\.title), first.map(\.title), step)
            XCTAssertEqual(rows.compactMap(\.albumArtistName), Array(repeating: "Sample Band", count: 8), step)
            XCTAssertEqual(rows.last?.duration ?? 0, 192.72, accuracy: 0.01, step)
        }
        check("tags read")
        await env.scan()
        check("second scan")
        await env.scan(context: .foregroundResume)
        check("automatic refresh")
        await env.scan("Disc")
        check("folder rescan")
        await env.scan(mode: .deep)
        check("full rescan")
    }

    /// 表里没写专辑名、整轨的标签里有:重扫后八轨还在同一张专辑里。旧版本把前七轨退回没有专辑、只有重读过的最后一轨有,
    /// 那样留下来的曲库重扫一次也合回一张。
    func testTracksOfOneDiscStayInOneAlbumWhenTheSheetNamesNone() async throws {
        let env = try makeFixture(type: .smb)
        await env.files.set(["Disc": disc(tracks: 8, album: nil)])
        await env.scan()
        let bare = tracks(env)
        XCTAssertEqual(bare.count, 8)
        XCTAssertTrue(bare.allSatisfy { $0.albumTitle == nil })
        let tags = MetadataService.SongMetadata(title: "Sample", albumTitle: "Tagged Album", albumArtist: "Tagged Band", duration: 1_592.72)
        func read(_ songs: some Sequence<Song>) -> [Song] {
            songs.map { MetadataBackfillService.mergeSong(bare: $0, metadata: tags, restrictsToBareRows: false, sourceFileName: "Sample.wav") }
        }
        let onlyLastRead: [Song] = Array(bare.prefix(7)) + read(bare.suffix(1))
        for (step, rows) in [("every track read", read(bare)), ("only the last track read", onlyLastRead)] {
            env.library.replaceSongs(rows)
            await env.library.waitForPendingIndex()
            await env.scan(context: .foregroundResume)
            let rescanned = tracks(env)
            XCTAssertEqual(rescanned.map(\.id), bare.map(\.id), step)
            XCTAssertEqual(rescanned.compactMap(\.albumTitle), Array(repeating: "Tagged Album", count: 8), step)
            XCTAssertEqual(Set(rescanned.map(\.albumID)).count, 1, step)
        }
    }

    /// 整源扫描停在一个列不出来的文件夹上;用户单独重扫专辑的文件夹,最后一轨回来了。之后整源续扫收尾时不能又把它删掉。
    func testTrackFoundByAFolderRescanSurvivesThePausedWholeScan() async throws {
        let env = try makeFixture(type: .smb)
        let single = ["Single.flac": Data(count: 512)]
        await env.files.set(["Disc": disc(tracks: 7), "Stuck": single])
        await env.scan()
        XCTAssertEqual(tracks(env).count, 7)
        await env.files.setFailing(["/Music/Stuck"])
        await env.scan(expectsFailure: true)
        XCTAssertEqual(env.service.checkpoints[env.source.id]?.directoryState?.pendingDirectories, ["/Music/Stuck"])

        await env.files.set(["Disc": disc(tracks: 8), "Stuck": single])
        await env.scan("Disc")
        XCTAssertEqual(tracks(env).compactMap(\.trackNumber), Array(1...8))
        XCTAssertEqual(env.service.checkpoints[env.source.id]?.directoryState?.pendingDirectories, ["/Music/Stuck"])

        await env.files.setFailing([])
        try await env.resumeAfterServerFailure()
        XCTAssertNil(env.service.checkpoints[env.source.id])
        XCTAssertEqual(tracks(env).compactMap(\.trackNumber), Array(1...8), "the resumed scan must not undo the folder rescan")
        XCTAssertTrue(env.library.songs.contains { $0.filePath == "/Music/Stuck/Single.flac" })
        XCTAssertEqual(Set(env.service.libraryFolderSyncIndex(for: env.source.id)["path:/music/disc/sample.wav"]?.songIDs ?? []),
                       Set(tracks(env).map(\.id)))
        let requests = await env.files.listings
        XCTAssertEqual(requests, ["/Music/Disc", "/Music/Stuck"], "the paused scan only lists what is still missing")
    }

    /// 停着的整源扫描还差一个文件夹时,用户单独重扫了整个扫描目录:续扫只剩收尾,不把整棵树再列一遍。没列出来的重扫不算数。
    func testRescanningTheScanRootLeavesThePausedScanNothingToList() async throws {
        let env = try makeFixture(type: .smb)
        let folders = ["Disc": disc(tracks: 7), "Stuck": ["Single.flac": Data(count: 512)]]
        await env.files.set(folders)
        await env.scan()
        await env.files.setFailing(["/Music/Stuck"])
        await env.scan(expectsFailure: true)
        await env.scan("", expectsFailure: true)
        XCTAssertEqual(env.service.checkpoints[env.source.id]?.directoryState?.pendingDirectories, ["/Music/Stuck"],
                       "a rescan that failed changed nothing and leaves the paused scan as it was")

        await env.files.setFailing([])
        await env.files.set(folders.merging(["Disc": disc(tracks: 8)]) { _, new in new })
        await env.scan("")
        XCTAssertEqual(env.service.checkpoints[env.source.id]?.directoryState?.pendingDirectories, [])
        let listed = await env.files.listings
        XCTAssertEqual(Set(listed), ["/Music", "/Music/Disc", "/Music/Stuck"])
        try await env.resumeAfterServerFailure()
        XCTAssertNil(env.service.checkpoints[env.source.id])
        let requests = await env.files.listings
        XCTAssertEqual(requests, listed)
        XCTAssertEqual(tracks(env).compactMap(\.trackNumber), Array(1...8))
        XCTAssertEqual(env.library.songs.count, 9)
    }

    /// 停着的整源扫描断点里还带着当时读到的行。之后补上了 .cue、改过表的文件夹单独重扫过,续扫收尾不能把旧的写回去,
    /// 也不能把已经拆开的整轨放回来。
    func testThePausedScanDoesNotWriteBackWhatFolderRescansReplaced() async throws {
        let env = try makeFixture(type: .smb)
        var unsplit = disc(tracks: 8)
        unsplit["Sample.cue"] = nil
        let single = ["Single.flac": Data(count: 512)]
        await env.files.set(["Disc": unsplit, "Edited": disc(tracks: 7), "Stuck": single])
        await env.files.setFailing(["/Music/Stuck"])
        await env.scan(expectsFailure: true)
        await env.library.waitForPendingIndex()
        XCTAssertEqual(env.library.songs.count, 8)
        var paused = try XCTUnwrap(env.service.checkpoints[env.source.id])
        paused.songs = env.library.songs
        env.service.checkpoints[env.source.id] = paused

        await env.files.set(["Disc": disc(tracks: 8), "Edited": disc(tracks: 7, album: "Renamed Album"), "Stuck": single])
        await env.scan("Disc")
        await env.scan("Edited")
        XCTAssertEqual(env.service.checkpoints[env.source.id]?.songs.count, 0)
        await env.files.setFailing([])
        try await env.resumeAfterServerFailure()
        XCTAssertNil(env.service.checkpoints[env.source.id])
        let albums = Dictionary(grouping: env.library.songs.filter(\.isCueTrack)) { $0.albumTitle ?? "" }
        XCTAssertEqual(albums.mapValues(\.count), ["Sample Album": 8, "Renamed Album": 7])
        XCTAssertEqual(env.library.songs.count, 16)
    }

    /// 刮削或改标签把曲库里的轨号整张挪了一号:重扫后八轨还是八轨,喜欢、改过的轨号都在原来那一行上。
    func testRescanKeepsEveryTrackAfterItsNumberWasEdited() async throws {
        let env = try makeFixture(type: .smb)
        await env.files.set(["Disc": disc(tracks: 8)])
        await env.scan()
        let first = tracks(env)
        let liked = try XCTUnwrap(first.last)
        env.library.setLiked(songID: liked.id, isLiked: true, propagatesServerMutation: false)
        env.library.replaceSongs(first.map { song in
            var edited = song
            edited.trackNumber = song.trackNumber.map { $0 + 1 }
            edited.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_100)
            return edited
        })
        await env.library.waitForPendingIndex()
        for folder in [nil, "Disc"] as [String?] {
            await env.scan(folder)
            let rows = tracks(env)
            XCTAssertEqual(rows.map(\.id), first.map(\.id))
            XCTAssertEqual(rows.map(\.title), first.map(\.title))
            XCTAssertEqual(rows.compactMap(\.trackNumber), Array(2...9))
            XCTAssertTrue(env.library.isLiked(songID: liked.id))
        }
    }

    /// 旧版本已经弄坏的曲库:轨号整张加了一,重扫以后每一行挪到了下一轨的切点上、标题还是原来的,最后一轨没有了,扫描索引里
    /// 第一行记了两次。重扫一次八轨都回来,各是各的名字,喜欢还在原来那一首上;再扫也不变。
    func testLibraryDamagedByAnEarlierVersionGetsEveryTrackBack() async throws {
        let env = try makeFixture(type: .smb)
        await env.files.set(["Disc": disc(tracks: 8)])
        await env.scan()
        let first = tracks(env)
        XCTAssertEqual(first.count, 8)
        let damaged = (0..<7).map { offset -> Song in
            var row = first[offset]
            row.cueStartTime = first[offset + 1].cueStartTime
            row.cueEndTime = first[offset + 1].cueEndTime
            row.trackNumber = offset + 2
            row.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_100)
            return row
        }
        env.library.replaceSongs(damaged)
        env.library.addSongs(damaged, affectedSourceIDs: [env.source.id], pruneMissingSongs: true)
        await env.library.waitForPendingIndex()
        XCTAssertEqual(tracks(env).map(\.title), first.prefix(7).map(\.title))
        XCTAssertEqual(tracks(env).map(\.cueStartTime), first.dropFirst().map(\.cueStartTime))
        let liked = first[6]
        env.library.setLiked(songID: liked.id, isLiked: true, propagatesServerMutation: false)
        var state = try XCTUnwrap(env.service.syncStates[env.source.id])
        let key = "path:/music/disc/sample.wav"
        var entry = try XCTUnwrap(state.index[key])
        entry.songIDs = [damaged[0].id] + damaged.map(\.id)
        state.index[key] = entry
        try await env.service.persistSyncState(state)
        for step in ["first rescan", "second rescan"] {
            await env.scan()
            let rows = tracks(env)
            XCTAssertEqual(rows.map(\.title), first.map(\.title), step)
            XCTAssertEqual(rows.map(\.id), first.map(\.id), step)
            XCTAssertEqual(rows.map(\.cueStartTime), first.map(\.cueStartTime), step)
            XCTAssertTrue(env.library.isLiked(songID: liked.id), step)
        }
    }

    /// 网盘的文件路径只是一个 ID。换了设备、改了扫描目录之后扫描索引是空的,这时又下载不了 .cue:八轨照旧留着,
    /// 不把整轨另当成一首歌;旧索引没了也认得出改过轨号的那几行。
    func testTracksOnAnIDAddressedDriveSurviveALostIndexAndAnUnreadableSheet() async throws {
        let env = try makeFixture(type: .aliyunDrive)
        await env.files.set(["Disc": disc(tracks: 8)])
        await env.scan()
        let first = tracks(env)
        XCTAssertEqual(first.compactMap(\.trackNumber), Array(1...8))
        XCTAssertFalse(first.contains { $0.filePath.contains("/") })
        env.library.replaceSongs(first.map { song in
            var edited = song
            edited.trackNumber = song.trackNumber.map { $0 + 1 }
            edited.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_100)
            return edited
        })
        await env.library.waitForPendingIndex()
        for refusal in [CloudDriveError.downloadQuotaExceeded(service: "Sample", detail: ""), CloudDriveError.permissionDenied(.fileRead), nil] {
            var state = try XCTUnwrap(env.service.syncStates[env.source.id])
            state.index = SourceSyncIndex()
            state.indexBaselineLost = true
            try await env.service.persistSyncState(state)
            try? FileManager.default.removeItem(at: CueSheetScanCache.directory(sourceID: env.source.id))
            await env.files.refuseReads(with: refusal)
            await env.scan()
            XCTAssertEqual(env.library.songs.map(\.isCueTrack), Array(repeating: true, count: 8), "\(String(describing: refusal))")
            XCTAssertEqual(tracks(env).map(\.id), first.map(\.id), "\(String(describing: refusal))")
            XCTAssertEqual(tracks(env).map(\.title), first.map(\.title), "\(String(describing: refusal))")
        }
    }

    /// 服务器不肯给一份 .cue:新的一张盘先当成一首歌收进来,源卡片上说清楚;能读了以后重扫就拆开,提示也没了。
    func testTheSourceCardSaysWhenACUESheetCouldNotBeRead() async throws {
        let env = try makeFixture(type: .smb)
        await env.files.set(["Disc": disc(tracks: 8)])
        await env.files.refuseReads(with: SourceError.authenticationFailed)
        let message = String(format: String(localized: "scan_refused_cue_sheets_format"), 1)
        for folder in [nil, "Disc"] as [String?] {
            await env.scan(folder)
            XCTAssertEqual(env.library.songs.map(\.isCueTrack), [false])
            XCTAssertEqual(env.service.scanStates[env.source.id]?.reconciliationMessage, message)
        }
        await env.files.refuseReads(with: nil)
        await env.scan()
        XCTAssertEqual(tracks(env).count, 8)
        XCTAssertEqual(env.library.songs.count, 8)
        XCTAssertNil(env.service.scanStates[env.source.id]?.reconciliationMessage)
    }

    /// 共享上的磁盘掉了,扫描目录还在、读出来是空的:只有一两首歌的源也先留着,接回来原样不动;
    /// 连着两次都是空的才删。列不出来(出错)的那次不算。还列得到别的歌时,少掉的照旧一次就删。
    func testATinyShareSurvivesOneEmptyScanAndIsClearedByTheSecond() async throws {
        for (type, count) in [(MusicSourceType.smb, 1), (.nfs, 3), (.sftp, 4)] {
            let env = try makeFixture(type: type)
            let album = Dictionary(uniqueKeysWithValues: (0..<count).map { ("Track \($0).flac", Data(count: 2048 + $0)) })
            func held() -> Bool { env.service.syncStates[env.source.id]?.reconciliation?.kind == .serverCatalogMassDisappearance }
            await env.files.set(["Album": album])
            await env.scan()
            let first = Set(env.library.songs.map(\.id))
            XCTAssertEqual(first.count, count, type.rawValue)

            await env.files.set([:])
            await env.files.setFailing(["/Music"])
            await env.scan(expectsFailure: true)
            XCTAssertEqual(Set(env.library.songs.map(\.id)), first, "\(type.rawValue): a failed scan removes nothing")
            await env.files.setFailing([])
            await env.scan()
            XCTAssertEqual(Set(env.library.songs.map(\.id)), first, "\(type.rawValue): one empty scan is not proof")
            XCTAssertTrue(held(), type.rawValue)

            await env.files.set(["Album": album])
            await env.scan()
            XCTAssertEqual(Set(env.library.songs.map(\.id)), first, "\(type.rawValue): back again")
            XCTAssertFalse(held(), type.rawValue)

            await env.files.set([:])
            await env.scan()
            XCTAssertEqual(env.library.songs.count, count, "\(type.rawValue): the count starts over after a reconnect")
            await env.scan()
            XCTAssertTrue(env.library.songs.isEmpty, "\(type.rawValue): still empty the second time")
            XCTAssertFalse(held(), type.rawValue)
        }
        let env = try makeFixture(type: .smb)
        await env.files.set(["Gone": ["A.flac": Data(count: 2048)], "Kept": ["B.flac": Data(count: 2049)]])
        await env.scan()
        await env.files.set(["Kept": ["B.flac": Data(count: 2049)]])
        await env.scan()
        XCTAssertEqual(env.library.songs.map(\.filePath), ["/Music/Kept/B.flac"])
    }

    private func tracks(_ env: Fixture) -> [Song] {
        env.library.songs.filter(\.isCueTrack).sorted { ($0.cueStartTime ?? 0) < ($1.cueStartTime ?? 0) }
    }

    /// 每轨 200 秒的整轨镜像和它的表,表里没写艺术家;最后一行后面照有些抓轨软件的写法补一个 NUL。名字都是虚构的。
    private func disc(tracks count: Int, album: String? = "Sample Album") -> [String: Data] {
        var lines = (album.map { ["TITLE \"\($0)\""] } ?? []) + ["FILE \"Sample.wav\" WAVE"]
        for track in 1...count {
            let start = (track - 1) * 200
            lines += [String(format: "  TRACK %02d AUDIO", track), "    TITLE \"Sample Track \(track)\"",
                      String(format: "    INDEX 01 %02d:%02d:00", start / 60, start % 60)]
        }
        return ["Sample.cue": Data((lines.joined(separator: "\r\n") + "\u{0}").utf8), "Sample.wav": Data(count: 4_096)]
    }

    private func cue(_ label: String) -> Data {
        Data("""
        TITLE "Paper Kites"
        FILE "CD1.flac" WAVE
          TRACK 01 AUDIO
            TITLE "\(label)1"
            INDEX 01 00:00:00
          TRACK 02 AUDIO
            TITLE "\(label)2"
            INDEX 01 03:00:00
        """.utf8)
    }

    @MainActor
    private final class Fixture {
        let source: MusicSource
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = SourceManager(sourcesProvider: { [] })
        let library: MusicLibrary
        let store: SourcesStore
        let service: ScanService
        let files: Files

        init(type: MusicSourceType) throws {
            let config = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: type)
            source = MusicSource(id: UUID().uuidString, name: "Files", type: type, extraConfig: config)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
            store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
            let connector = Files(sourceID: source.id, addressesByID: type.usesOpaqueDirectoryIdentifiers)
            files = connector
            service = ScanService(
                fileManager: TestFileManager(root: root), connectorProvider: { _ in connector },
                diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
                reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
            )
            store.add(source)
            service.folderTagRereadHandler = { ids, _, _ in MetadataTagRereadProgress(total: ids.count) }
        }

        func resumeAfterServerFailure() async throws {
            let checkpoint = try XCTUnwrap(service.checkpoints[source.id])
            XCTAssertTrue(checkpoint.requiresUserAction)
            XCTAssertFalse(service.mayResumeUnattended(source.id, at: .distantFuture))
            XCTAssertFalse(service.scanSource(
                source, snapshotExecutionContext: .foregroundResume, sourceManager: manager,
                library: library, sourceStore: store
            ))
            await scan(context: .userInitiatedForeground)
        }

        func scan(
            _ folder: String? = nil, mode: SourceSyncMode = .automatic,
            context: BaiduSnapshotExecutionContext = .userInitiatedForeground, expectsFailure: Bool = false
        ) async {
            // 空串是扫描目录本身。
            let request = folder.map { SourceFolderRescanRequest(directoryCandidates: $0.isEmpty ? ["/Music"] : ["/Music/" + $0, "/Music"]) }
            XCTAssertTrue(service.scanSource(
                source, mode: mode, snapshotExecutionContext: context, sourceManager: manager, library: library,
                sourceStore: store, folderRescan: request
            ))
            await service.waitForActiveScansToComplete()
            if expectsFailure {
                XCTAssertNotNil(service.scanStates[source.id]?.failureMessage)
            } else {
                XCTAssertNil(service.scanStates[source.id]?.failureMessage)
            }
        }

    }

    private final class TestFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: FileManager.SearchPathDirectory, in domainMask: FileManager.SearchPathDomainMask) -> [URL] {
            [root]
        }
    }

    private actor Files: MusicSourceConnector {
        enum Condition { case normal, denied, missingOnce, noVersion, differentVersion }
        let sourceID: String
        /// 网盘按 ID 寻址:文件夹和文件的路径都只是一个 ID(这里用不带斜杠的名字代替)。
        let addressesByID: Bool
        // String 字典会合并规范等价的文件名，目录响应单独保留枚举顺序和原始拼写。
        private var twinListing: (folder: String, names: [String])?
        func setTwins(_ names: [String], in folder: String) {
            twinListing = (folder, names)
            folders = [folder: [:]]
        }
        private var folders: [String: [String: Data]] = [:]
        private var condition = Condition.normal
        private var failing: Set<String> = []
        private var refusal: (any Error)?
        private(set) var listings: [String] = []
        private(set) var reads = 0

        init(sourceID: String, addressesByID: Bool = false) {
            self.sourceID = sourceID
            self.addressesByID = addressesByID
        }
        func set(_ folders: [String: [String: Data]], condition: Condition = .normal) {
            self.folders = folders
            self.condition = condition
            listings = []
            reads = 0
        }
        /// 这些文件夹一直列不出来(服务器出错),别的照常;不随 `set` 清掉。
        func setFailing(_ paths: Set<String>) { failing = paths }
        /// 列得出文件夹,文件的内容一个都不给;给 nil 恢复正常。
        func refuseReads(with error: (any Error)?) { refusal = error }
        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] {
            listings.append(path)
            if failing.contains(path) { throw HTTPResponseFailure(statusCode: 500) }
            if path == "/Music" {
                return folders.keys.sorted().map {
                    RemoteFileItem(name: $0, path: addressesByID ? "folder-" + $0 : path + "/" + $0, isDirectory: true, size: 0, modifiedDate: nil,
                                   providerID: addressesByID ? "folder-" + $0 : nil, parentPath: addressesByID ? path : nil)
                }
            }
            if addressesByID {
                let name = String(path.dropFirst("folder-".count))
                guard let files = folders[name] else { throw SourceError.pathNotFound(path) }
                return files.keys.sorted().map {
                    RemoteFileItem(name: $0, path: name + "-" + $0, isDirectory: false, size: Int64(files[$0]?.count ?? 0),
                                   modifiedDate: Date(timeIntervalSince1970: 1_700_000_000), providerID: name + "-" + $0, parentPath: path)
                }
            }
            if let twins = twinListing, path == "/Music/" + twins.folder {
                return twins.names.map {
                    RemoteFileItem(name: $0, path: path + "/" + $0, isDirectory: false, size: 1024,
                                   modifiedDate: Date(timeIntervalSince1970: 1_700_000_000))
                }
            }
            if path == "/Music/Old" {
                if condition == .denied { throw SourceError.authenticationFailed }
                if condition == .missingOnce { condition = .normal; return [] }
            }
            guard let files = folders[(path as NSString).lastPathComponent] else { throw SourceError.pathNotFound(path) }
            return files.keys.sorted().map {
                RemoteFileItem(name: $0, path: path + "/" + $0, isDirectory: false, size: Int64(files[$0]?.count ?? 0),
                               modifiedDate: condition == .noVersion ? nil :
                                   Date(timeIntervalSince1970: condition == .differentVersion ? 1_700_010_000 : 1_700_000_000))
            }
        }
        func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
            if let refusal { throw refusal }
            let parts = addressesByID ? path.split(separator: "-", maxSplits: 1).map(String.init)
                : [((path as NSString).deletingLastPathComponent as NSString).lastPathComponent, (path as NSString).lastPathComponent]
            guard parts.count == 2, let data = folders[parts[0]]?[parts[1]] else { throw SourceError.fileNotFound(path) }
            reads += 1
            return data.dropFirst(Int(offset)).prefix(Int(length))
        }
        func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    }
}

/// 同一个文件夹里只差大小写或 Unicode 写法的两个文件,重扫之后在扫描索引里各占一条;删掉一个,曲库里那首跟着没有。
final class FolderRescanTwinIndexTests: XCTestCase {
    private typealias File = (path: String, size: Int64)

    private struct Folder: MusicSourceConnector {
        let sourceID = "twins"
        let supportsSidecarWriting = false
        let files: [File]
        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] {
            files.map { .init(name: ($0.path as NSString).lastPathComponent, path: $0.path, isDirectory: false,
                              size: $0.size, modifiedDate: nil, revision: "\($0.size)") }
        }
        func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    }

    /// 只重扫这个文件夹。每个文件恰好一首歌、一条索引,索引里是它自己的编号,没有多出来的。
    private static func rescan(
        _ files: [File], songs: [Song] = [], index: SourceSyncIndex = SourceSyncIndex()
    ) async throws -> (songs: [Song], index: SourceSyncIndex) {
        let scanner = ConnectorScanner(connector: Folder(files: files), sourceID: "twins")
        let result = try await scanner.reconcileChangedDirectories(
            ["/Music"], deletedStableKeys: [], existingSongs: songs, existingIndex: index, scanEpoch: 1
        )
        let entries = result.index.values.filter { !$0.isDirectory }
        XCTAssertEqual(entries.count, files.count)
        XCTAssertEqual(result.songs.count, files.count)
        for file in files {
            let song = result.songs.first { $0.filePath.utf8.elementsEqual(file.path.utf8) }
            XCTAssertEqual(song?.fileSize, file.size)
            XCTAssertEqual(entries.first { $0.path.utf8.elementsEqual(file.path.utf8) }?.songIDs, song.map { [$0.id] })
        }
        return (result.songs, result.index)
    }

    @MainActor
    func testPlaylistAndLikesFollowTheOriginalAfterItsOldSpellingIsReused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory, deferredMaintenanceAllowed: { false })
        await library.whenReady()
        let old = "/Music/caf\u{e9}.flac"
        let renamed = "/Music/cafe\u{301}.flac"
        let first = try await Self.rescan([(old, 1000)])
        let originalID = try XCTUnwrap(first.songs.first?.id)
        library.addSongs(first.songs)
        await library.waitForPendingIndex()
        library.setLiked(songID: originalID, isLiked: true, propagatesServerMutation: false)
        let saved = library.createPlaylist(name: "Saved", songIDs: [originalID])
        var state = first
        let stages: [[File]] = [
            [(renamed, 1000)], [(old, 2000), (renamed, 1000)],
            [(renamed, 1000), (old, 2000)], [(renamed, 1000)]
        ]
        for files in stages {
            state = try await Self.rescan(files, songs: state.songs, index: state.index)
            library.addSongs(state.songs, affectedSourceIDs: ["twins"])
            await library.waitForPendingIndex()
            let savedSong = try XCTUnwrap(library.songs(forPlaylist: saved.id).first)
            XCTAssertEqual(library.rawSongIDs(forPlaylist: saved.id), [originalID])
            XCTAssertTrue(library.isLiked(songID: originalID))
            XCTAssertEqual(Array(savedSong.filePath.utf8), Array(renamed.utf8))
            XCTAssertEqual(savedSong.fileSize, 1000)
            if let other = state.songs.first(where: { $0.fileSize == 2000 }) {
                XCTAssertNotEqual(other.id, originalID)
                XCTAssertFalse(library.isLiked(songID: other.id))
            }
        }
    }

    func testTwinsHaveTheirOwnEntriesAndADeletedOneLeavesNoRow() async throws {
        for (one, other) in [("/Music/caf\u{E9}.flac", "/Music/cafe\u{301}.flac"), ("/Music/Song.flac", "/Music/song.flac")] {
            let both: [File] = [(one, 1000), (other, 2000)]
            for listed in [both, both.reversed()] {
                let first = try await Self.rescan(listed)
                let ids = Dictionary(uniqueKeysWithValues: first.songs.map { ($0.fileSize, $0.id) })
                let again = try await Self.rescan(listed.reversed(), songs: first.songs, index: first.index)
                XCTAssertEqual(Dictionary(uniqueKeysWithValues: again.songs.map { ($0.fileSize, $0.id) }), ids)
                for (kept, gone) in [(both[0], both[1]), (both[1], both[0])] {
                    let plainKey = "path:\(kept.path.lowercased())"
                    var indexes = [again.index]
                    // 以前的版本把两个文件记成一条:记下的可能是留着的那个,也可能是删掉的那个。
                    for remembered in [kept, gone] {
                        var merged = SourceSyncIndex()
                        merged[plainKey] = first.index.values.first { $0.path.utf8.elementsEqual(remembered.path.utf8) }
                        indexes.append(merged)
                    }
                    for index in indexes {
                        let left = try await Self.rescan([kept], songs: again.songs, index: index)
                        XCTAssertEqual(left.songs.map(\.id), [ids[kept.size]])
                        XCTAssertNotNil(left.index[plainKey], "A file with no twin keeps its usual key")
                    }
                }
            }
        }
    }
}
