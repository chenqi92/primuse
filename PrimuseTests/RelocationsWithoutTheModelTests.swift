import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7g:文件与文件夹改名、挪位置(`recordMetadataFileReplacement` / `recordFolderRelocation`)在歌曲模型不在内存里时
/// 从一致的曲库目录版本取受影响的行、改写路径与旁挂文件、按 id 替换并发出位置变更通知(离线固定与路径缓存跟着迁),
/// 扫描同步状态与断点也照原样改写;三个库(装着的、真放掉的、从没装过的)每一步落地的行、通知、歌单引用、喜欢、
/// 同步状态完全一致,没装模型的两个不排队、不占用、不装、不读整库数组;超过上限或目录答不了时占回模型按整库数组搬。
@MainActor
final class RelocationsWithoutTheModelTests: IncomingRowsTwinTestCase {
    override func tearDown() async throws {
        MusicLibrary.folderRelocationRowLimitForTesting = nil
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        try await super.tearDown()
    }

    private func waitUntilSmallStateIsWritable(_ trio: Trio) async throws {
        for library in trio.outside {
            for _ in 0..<250 where !library.appliesSmallStateWithoutTheModel { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(library.appliesSmallStateWithoutTheModel, "small state is writable without the model")
        }
    }

    private static func relocatedSong(
        _ id: String, title: String, album: String, artist: String, path: String,
        lyrics: String? = nil, cover: String? = nil, mv: String? = nil, cue: String? = nil, track: Int = 1
    ) -> Song {
        var song = Song(
            id: id, title: title, albumTitle: album, artistName: artist, trackNumber: track, discNumber: 1,
            duration: 210, fileFormat: .flac, filePath: path, sourceID: sourceA,
            coverArtFileName: cover, lyricsFileName: lyrics, cueSheetPath: cue,
            cueStartTime: cue == nil ? nil : Double(track - 1) * 180,
            cueEndTime: cue == nil ? nil : Double(track) * 180
        )
        song.mvPath = mv
        song.fileSize = 8_192 + Int64(track)
        song.revision = "rev-1"
        song.dateAdded = Date(timeIntervalSince1970: 1_700_650_000 + Double(track))
        return song
    }

    private func makeScanService(_ label: String, sourceID: String, initialPaths: [String]) async throws -> ScanService {
        let root = directory.appendingPathComponent("\(label)-reloc-scan-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let scan = ScanService(
            fileManager: ScanStateRootFileManager(root: root),
            connectorProvider: { ScanTreeConnector(sourceID: $0.id, tree: [:]) },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) }
        )
        var entries: [String: SourceSyncIndexedItem] = [:]
        for path in initialPaths {
            let parent = (path as NSString).deletingLastPathComponent
            entries["path:\(path)"] = SourceSyncIndexedItem(
                stableKey: "path:\(path)", path: path, parentPath: parent, isDirectory: false,
                size: 8_192, modifiedDate: nil, revision: "rev-1"
            )
            entries["dir:\(parent)"] = SourceSyncIndexedItem(
                stableKey: "dir:\(parent)", path: parent, parentPath: (parent as NSString).deletingLastPathComponent,
                isDirectory: true, size: 0, modifiedDate: nil, revision: nil
            )
        }
        let state = SourceSyncState(
            sourceID: sourceID, scopeFingerprint: "scope-a", identityScopeFingerprint: "id-a",
            index: SourceSyncIndex(entries), scanEpoch: 1, lastFullScanAt: Date(timeIntervalSince1970: 1_700_650_000),
            lastSuccessfulSyncAt: Date(timeIntervalSince1970: 1_700_650_000)
        )
        try await scan.persistSyncState(state)
        return scan
    }

    /// 捕获 `.primuseSongLocationChanged` 里报告的新旧路径对(离线固定缓存据此搬移本地音频文件)。
    private func capturingLocationNotifications(
        _ body: () async throws -> Void
    ) async rethrows -> [(previous: [String], updated: [String])] {
        var events: [(previous: [String], updated: [String])] = []
        let token = NotificationCenter.default.addObserver(
            forName: .primuseSongLocationChanged, object: nil, queue: nil
        ) { note in
            let prev = (note.userInfo?["previousSongs"] as? [Song])?.map(\.filePath) ?? []
            let next = (note.userInfo?["songs"] as? [Song])?.map(\.filePath) ?? []
            events.append((prev, next))
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await body()
        return events
    }

    func testFileAndFolderRelocationsWhileTheModelIsOutLandLikeTheLoadedLibrary() async throws {
        let name = "s7g-reloc"
        // `/Music/Comp` 里两首不同艺人(同目录合辑推断成 Various Artists);把其中一首单文件搬到 `/Music/Solo` 后拆开;
        // `/Music/Box` 里有带歌词/封面/MV 旁挂的歌、子目录的歌和两轨 CUE,整目录改名搬到 `/Music/Archive/BoxRenamed`。
        let relocRows: [Song] = [
            Self.relocatedSong("\(name)-comp-1", title: "Comp One", album: "Shared Mix", artist: "Singer A",
                               path: "/Music/Comp/01.flac", lyrics: "/Music/Comp/01.lrc", cover: "/Music/Comp/cover.jpg", track: 1),
            Self.relocatedSong("\(name)-comp-2", title: "Comp Two", album: "Shared Mix", artist: "Singer B",
                               path: "/Music/Comp/02.flac", lyrics: "/Music/Comp/02.lrc", track: 2),
            Self.relocatedSong("\(name)-box-1", title: "Box Lead", album: "Box Set", artist: "Band X",
                               path: "/Music/Box/01.flac", lyrics: "/Music/Box/01.lrc", cover: "/Music/Box/folder.jpg",
                               mv: "/Music/Box/01.mp4", track: 1),
            Self.relocatedSong("\(name)-box-sub", title: "Box Bonus", album: "Box Set", artist: "Band X",
                               path: "/Music/Box/Disc2/02.flac", lyrics: "/Music/Box/Disc2/02.lrc", track: 2),
            Self.relocatedSong("\(name)-box-cue1", title: "Live Pt 1", album: "Box Live", artist: "Band X",
                               path: "/Music/Box/Live/cd.flac#track=1", cue: "/Music/Box/Live/cd.cue", track: 1),
            Self.relocatedSong("\(name)-box-cue2", title: "Live Pt 2", album: "Box Live", artist: "Band X",
                               path: "/Music/Box/Live/cd.flac#track=2", cue: "/Music/Box/Live/cd.cue", track: 2),
            Self.relocatedSong("\(name)-box-other", title: "Untouched Prefix", album: "Other", artist: "Band Y",
                               path: "/Music/BoxExtra/stay.flac", track: 1)
        ]
        var playlistID = ""
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name) + relocRows) { library in
            let list = library.createPlaylist(
                name: "Relocated Picks",
                songIDs: ["\(name)-comp-2", "\(name)-box-1", "\(name)-box-cue2"]
            )
            playlistID = list.id
            _ = library.pinSongs(["\(name)-box-1"], inPlaylist: list.id)
            library.toggleLiked(songID: "\(name)-comp-2")
            library.toggleLiked(songID: "\(name)-box-sub")
        }

        let trio = try await launchTrio(storage, name)
        try await waitUntilSmallStateIsWritable(trio)
        let trackedPaths = [
            "/Music/Comp/01.flac", "/Music/Comp/02.flac", "/Music/Box/01.flac",
            "/Music/Box/Disc2/02.flac", "/Music/Box/Live/cd.flac", "/Music/BoxExtra/stay.flac"
        ]
        var scans: [ScanService] = []
        for index in 0..<trio.all.count {
            scans.append(try await makeScanService("\(name)-\(index)", sourceID: Self.sourceA, initialPaths: trackedPaths))
        }

        // 1) 单文件搬迁 + 改旁挂歌词名: `/Music/Comp/02.flac` → `/Music/Solo/02-renamed.flac`
        var fileEvents: [[(previous: [String], updated: [String])]] = []
        var fileLandings: [Landing] = []
        for (library, scan) in zip(trio.all, scans) {
            guard let original = library.storedSong(id: "\(name)-comp-2") else {
                XCTFail("missing comp-2")
                return
            }
            var updated = original
            updated.filePath = "/Music/Solo/02-renamed.flac"
            updated.lyricsFileName = "/Music/Solo/02-renamed.lrc"
            updated.fileSize = 9_999
            updated.revision = "rev-2"
            var captured: [(previous: [String], updated: [String])] = []
            let landing = try await land(library) {
                captured = try await self.capturingLocationNotifications {
                    try await scan.recordMetadataFileReplacement(original: original, updated: updated, in: library)
                }
                await library.waitForPendingIndex()
            }
            fileEvents.append(captured)
            fileLandings.append(landing)
        }
        assertOutsideTheModel(trio, "single file relocation")
        for index in 1..<trio.all.count {
            let label = index == 1 ? "released" : "never loaded"
            assertSameRelocationLanding(fileLandings[index], fileLandings[0], "file relocation \(label)")
            XCTAssertEqual(fileEvents[index].map(\.previous), fileEvents[0].map(\.previous), "\(label): previous location payload")
            XCTAssertEqual(fileEvents[index].map(\.updated), fileEvents[0].map(\.updated), "\(label): updated location payload")
            XCTAssertEqual(scans[index].syncStates[Self.sourceA]?.index, scans[0].syncStates[Self.sourceA]?.index, "\(label): sync index")
        }

        // 2) 整目录改名搬迁: `/Music/Box` → `/Music/Archive/BoxRenamed`(不应误伤 `/Music/BoxExtra`)
        var folderEvents: [[(previous: [String], updated: [String])]] = []
        var folderLandings: [Landing] = []
        var movedCounts: [Int] = []
        for (library, scan) in zip(trio.all, scans) {
            var captured: [(previous: [String], updated: [String])] = []
            var moved: [Song] = []
            let landing = try await land(library) {
                captured = try await self.capturingLocationNotifications {
                    moved = try await scan.recordFolderRelocation(
                        sourceID: Self.sourceA, from: "/Music/Box", to: "/Music/Archive/BoxRenamed", in: library
                    )
                }
                await library.waitForPendingIndex()
            }
            movedCounts.append(moved.count)
            folderEvents.append(captured)
            folderLandings.append(landing)
        }
        XCTAssertEqual(movedCounts, [4, 4, 4], "4 rows inside /Music/Box moved; /Music/BoxExtra untouched")
        assertOutsideTheModel(trio, "folder relocation")
        let outsideIDs = Set(trio.outside.map(ObjectIdentifier.init))
        XCTAssertFalse((MusicLibrary.songModelHoldRequestsForTesting ?? []).contains { outsideIDs.contains($0.library) },
                       "relocations took no song-model hold")
        for index in 1..<trio.all.count {
            let label = index == 1 ? "released" : "never loaded"
            assertSameRelocationLanding(folderLandings[index], folderLandings[0], "folder relocation \(label)")
            XCTAssertEqual(folderEvents[index].map(\.previous), folderEvents[0].map(\.previous), "\(label): folder previous payload")
            XCTAssertEqual(folderEvents[index].map(\.updated), folderEvents[0].map(\.updated), "\(label): folder updated payload")
            XCTAssertEqual(scans[index].syncStates[Self.sourceA]?.index, scans[0].syncStates[Self.sourceA]?.index, "\(label): folder sync index")
            XCTAssertEqual(trio.all[index].rawSongIDs(forPlaylist: playlistID), trio.loaded.rawSongIDs(forPlaylist: playlistID))
            XCTAssertEqual(trio.all[index].pinnedSongIDs(forPlaylist: playlistID), ["\(name)-box-1"])
            XCTAssertTrue(trio.all[index].isLiked(songID: "\(name)-comp-2"))
            XCTAssertTrue(trio.all[index].isLiked(songID: "\(name)-box-sub"))
            XCTAssertEqual(trio.all[index].storedSong(id: "\(name)-box-1")?.mvPath, "/Music/Archive/BoxRenamed/01.mp4")
            XCTAssertEqual(trio.all[index].storedSong(id: "\(name)-box-cue1")?.cueSheetPath, "/Music/Archive/BoxRenamed/Live/cd.cue")
            XCTAssertEqual(trio.all[index].storedSong(id: "\(name)-box-other")?.filePath, "/Music/BoxExtra/stay.flac")
        }

        try await assertEverythingEqualAfterLoading(
            trio, songIDs: relocRows.map(\.id), "file and folder relocations"
        )
    }

    func testRelocationsFallBackToTheSongModelWhenAboveCapOrWhenTheCatalogCannotAnswer() async throws {
        let name = "s7g-reloc-fallback"
        let rows = (0..<6).map { index in
            Self.relocatedSong("\(name)-f-\(index)", title: "Track \(index)", album: "Album", artist: "Artist",
                               path: "/Music/Big/0\(index).flac", track: index + 1)
        }
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name) + rows)
        let trio = try await launchTrio(storage, name)
        try await waitUntilSmallStateIsWritable(trio)
        var scans: [ScanService] = []
        for index in 0..<trio.all.count {
            scans.append(try await makeScanService("\(name)-\(index)", sourceID: Self.sourceA, initialPaths: rows.map(\.filePath)))
        }

        // 1) `released` 上把目录搬迁物化上限压到 3(实际有 6 首):不能半截搬,必须占回模型完整搬完 6 首。
        MusicLibrary.folderRelocationRowLimitForTesting = 3
        let movedLoaded = try await scans[0].recordFolderRelocation(
            sourceID: Self.sourceA, from: "/Music/Big", to: "/Music/BigMoved", in: trio.loaded
        )
        let movedReleased = try await scans[1].recordFolderRelocation(
            sourceID: Self.sourceA, from: "/Music/Big", to: "/Music/BigMoved", in: trio.released
        )
        XCTAssertEqual(movedReleased.map(\.filePath), movedLoaded.map(\.filePath), "above-cap fallback moved all 6 rows")

        // 2) `neverLoaded` 上让服务端/搬迁一致读拒绝作答:单文件与整目录搬迁都占回模型,结果与 `loaded` 完全一致。
        MusicLibrary.folderRelocationRowLimitForTesting = nil
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = true
        let movedNever = try await scans[2].recordFolderRelocation(
            sourceID: Self.sourceA, from: "/Music/Big", to: "/Music/BigMoved", in: trio.neverLoaded
        )
        XCTAssertEqual(movedNever.map(\.filePath), movedLoaded.map(\.filePath))

        for (library, scan) in zip(trio.all, scans) {
            guard let original = library.storedSong(id: "\(name)-f-0") else {
                XCTFail("missing f-0")
                return
            }
            var updated = original
            updated.filePath = "/Music/BigMoved/00-renamed.flac"
            try await scan.recordMetadataFileReplacement(original: original, updated: updated, in: library)
            await library.waitForPendingIndex()
        }
        MusicLibrary.serverSyncReadsCannotAnswerForTesting = false
        for library in trio.outside {
            assertSameSongs(library.songs, trio.loaded.songs, "fallback relocations match loaded")
        }
    }

    /// 内存里的 `replaceSongs` 按 `Set` 遍历顺序发 `upserts`(见 `RegroupedRowsWithoutTheModelTests`),排序后逐项比对。
    private func assertSameRelocationLanding(
        _ actual: Landing, _ expected: Landing, _ step: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        var sortedActual = actual
        var sortedExpected = expected
        for index in sortedActual.changeSets.indices { sortedActual.changeSets[index].upserts.sort { $0.id < $1.id } }
        for index in sortedExpected.changeSets.indices { sortedExpected.changeSets[index].upserts.sort { $0.id < $1.id } }
        assertSameLanding(sortedActual, sortedExpected, step, file: file, line: line)
    }
}
