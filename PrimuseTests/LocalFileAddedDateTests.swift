import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LocalFileAddedDateTests: XCTestCase {
    private let oldFileDate = Date(timeIntervalSince1970: 1_420_070_400) // 2015-01-01
    private let firstScan = Date(timeIntervalSince1970: 1_700_000_000)
    private let secondScan = Date(timeIntervalSince1970: 1_700_000_001)
    private let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDown() async throws {
        await withCheckedContinuation { finished in
            SourceCacheReclamationQueue.enqueue { finished.resume() }
        }
        try? FileManager.default.removeItem(at: temp)
    }

    private func scanService(for local: LocalFileSource) -> ScanService {
        ScanService(
            fileManager: ScanFileManager(root: temp),
            connectorProvider: { _ in local },
            diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
            // Complete startup housekeeping before removing the temporary SQLite files.
            reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
        )
    }

    private func openLibrary() -> MusicLibrary {
        closingAtTeardown(MusicLibrary(storageDirectory: temp.appendingPathComponent("Library")))
    }

    private func writeMP3(_ title: String, to url: URL, fileDate: Date, artist: String? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        func frame(_ key: String, _ value: String) -> Data {
            let text = Data([0]) + Data(value.utf8)
            return Data(key.utf8) + Data([0, 0, 0, UInt8(text.count), 0, 0]) + text
        }
        var tags = frame("TIT2", title) + frame("TALB", url.deletingLastPathComponent().lastPathComponent)
        if let artist { tags.append(frame("TPE1", artist)) }
        tags.append(Data(repeating: 0, count: 128 - tags.count))
        var bytes = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 1, 0]) + tags
        let audio = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 413)
        for _ in 0..<40 { bytes.append(audio) }
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.creationDate: fileDate, .modificationDate: fileDate], ofItemAtPath: url.path)
    }

    private func scan(
        _ local: LocalFileSource, at date: Date, directories: [String] = ["/"],
        existing: [Song] = [], catalog: ScanExistingSongsFromCatalog? = nil
    ) async throws -> (songs: [Song], changed: [Song]) {
        let scanner = ConnectorScanner(connector: local, sourceID: await local.sourceID)
        var songs: [Song] = []
        for try await update in await scanner.scan(directories: directories, existingSongs: existing, existingCatalog: catalog, scanStartedAt: date) {
            if update.carriesFullSnapshot { songs = update.songs }
        }
        return (songs, await scanner.takePendingChangedSongs())
    }

    func testFirstScanAndLaterCopyUseTheirOwnBatchDatesAcrossRootsAndRestarts() async throws {
        let music = temp.appendingPathComponent("Music")
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: music)
        try writeMP3("One", to: music.appendingPathComponent("Zebra/One.mp3"), fileDate: oldFileDate)
        try writeMP3("Two", to: music.appendingPathComponent("Alpha/Two.mp3"), fileDate: oldFileDate.addingTimeInterval(86_400))
        let initial = try await scan(local, at: firstScan.addingTimeInterval(0.25), directories: ["/Zebra", "/Alpha"]).songs
        XCTAssertEqual(initial.count, 2)
        XCTAssertEqual(Set(initial.map(\.dateAdded)), [firstScan])
        try writeMP3("Three", to: music.appendingPathComponent("Middle/Three.mp3"), fileDate: oldFileDate)
        let sameSecond = try await scan(local, at: firstScan.addingTimeInterval(0.75), existing: initial).songs
        XCTAssertEqual(sameSecond.count, 3)
        XCTAssertEqual(Set(sameSecond.map(\.dateAdded)), [firstScan])

        let original = temp.appendingPathComponent("Copy.mp3")
        try writeMP3("Copy", to: original, fileDate: oldFileDate)
        let newAlbum = music.appendingPathComponent("Later")
        try FileManager.default.createDirectory(at: newAlbum, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original, to: newAlbum.appendingPathComponent("Copy.mp3"))
        let rows = try await scan(local, at: secondScan.addingTimeInterval(0.25), existing: sameSecond).songs
        XCTAssertEqual(rows.count, 4)
        var enriched: [Song] = []
        for var song in rows {
            let album = URL(fileURLWithPath: song.filePath).deletingLastPathComponent().lastPathComponent
            XCTAssertEqual(song.dateAdded, album == "Later" ? secondScan : firstScan, song.filePath)
            song.albumTitle = album
            song.albumID = album
            enriched.append(song)
        }
        let albums = try enriched.map { song in Album(id: try XCTUnwrap(song.albumID), title: try XCTUnwrap(song.albumTitle)) }
        func ordered(_ songs: [Song]) -> [String] {
            RecentlyAddedAlbumPolicy.sorted(albums: albums, songs: songs).map(\.title)
        }
        XCTAssertEqual(ordered(enriched), ["Later", "Alpha", "Middle", "Zebra"])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode([Song].self, from: encoder.encode(enriched))
        XCTAssertEqual(restored.map(\.dateAdded), enriched.map(\.dateAdded))
        XCTAssertEqual(ordered(restored), ordered(enriched))

        let storage = temp.appendingPathComponent("Library")
        let library = openLibrary()
        library.addSongs(enriched, pruneMissingSongs: false)
        try await library.persistNowAndWait().get()
        let catalog = try LibraryCatalog(path: storage.appendingPathComponent("library-catalog.sqlite").path)
        defer { catalog.close() }
        for rule in [LibraryRecentlyAddedDateRule.policy, .songDateAdded] {
            let keys = try catalog.recentlyAddedAlbumBrowseKeys(dateRule: rule).keys
            let result = try catalog.albums(keys: keys)
            XCTAssertEqual(result.first?.title, "Later")
            XCTAssertEqual(Set(result.dropFirst().map(\.title)), ["Alpha", "Middle", "Zebra"])
            XCTAssertEqual(result.dropFirst().map(\.id), result.dropFirst().map(\.id).sorted())
        }
    }

    func testCatalogRescanAndAtomicRetagKeepAnExistingImportDate() async throws {
        let music = temp.appendingPathComponent("Music")
        let file = music.appendingPathComponent("Album/Track.mp3")
        try writeMP3("Original", to: file, fileDate: oldFileDate)
        let sourceID = UUID().uuidString
        let local = LocalFileSource(sourceID: sourceID, basePath: music)
        let scanned = try await scan(local, at: firstScan).songs
        let bare = try XCTUnwrap(scanned.first)
        let tagged = try await local.refreshedLocalSong(bare, notified: true)
        var prior = try XCTUnwrap(tagged)
        XCTAssertEqual(prior.title, "Original")
        prior.dateAdded = Date(timeIntervalSince1970: 1_672_531_200.375) // Existing 2023 SQLite import
        let storage = temp.appendingPathComponent("Library")
        let library = openLibrary()
        library.addSongs([prior], pruneMissingSongs: false)
        try await library.persistNowAndWait().get()
        let catalog = try LibraryCatalog(path: storage.appendingPathComponent("library-catalog.sqlite").path)
        defer { catalog.close() }
        var start = ScanStartIndex(sourceID: sourceID, matchesOriginalPaths: false)
        start.append(id: prior.id, filePath: prior.filePath, isCueTrack: false, isDiscImageTrack: false, isLibraryRow: true)
        func rescan() async throws -> [Song] {
            let existing = ScanExistingSongsFromCatalog(start: start, overrides: [], catalog: catalog, pendingWrites: LibraryPendingSongWrites())
            return try await scan(local, at: secondScan, catalog: existing).changed
        }
        let unchanged = try await rescan()
        XCTAssertTrue(unchanged.isEmpty)
        try writeMP3("Retagged", to: file, fileDate: oldFileDate.addingTimeInterval(86_400))
        let changed = try await rescan()
        XCTAssertEqual(changed.map(\.title), ["Retagged"])
        XCTAssertEqual(changed.map(\.dateAdded), [prior.dateAdded])
        library.addSongs(changed, pruneMissingSongs: false)
        try await library.persistNowAndWait().get()
        XCTAssertEqual(try catalog.song(id: prior.id)?.dateAdded, prior.dateAdded)
    }

    func testLocalArtistImageChangesWithoutRetaggingAudio() async throws {
        let music = temp.appendingPathComponent("Music")
        let album = music.appendingPathComponent("Singer/Album")
        let parent = music.appendingPathComponent("Singer/Singer.jpg")
        let nearby = album.appendingPathComponent("Singer.PNG")
        try writeMP3("Track", to: album.appendingPathComponent("Track.mp3"), fileDate: oldFileDate, artist: "Singer")
        try Data(count: 50).write(to: album.appendingPathComponent("cover.jpg"))
        let source = MusicSource(id: UUID().uuidString, name: "Music", type: .local, basePath: music.path)
        let connector = LocalFileSource(sourceID: source.id, basePath: music)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = openLibrary()
        await library.whenUsable()
        let store = SourcesStore(storageDirectoryURL: temp.appendingPathComponent("Sources"))
        store.add(source)
        let service = scanService(for: connector)
        defer { service.postScanMaintenance.discard(sourceID: source.id) }
        func rescan(_ folder: String? = nil) async throws {
            let request = folder.map { SourceFolderRescanRequest(directoryCandidates: [$0]) }
            XCTAssertTrue(service.scanSource(
                source, sourceManager: manager, library: library, sourceStore: store,
                folderRescan: request, requestsContinuedProcessing: false
            ))
            await service.waitForActiveScansToComplete()
            for _ in 0..<200 where service.postScanMaintenance.isUnderway(sourceID: source.id) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(service.postScanMaintenance.pendingSourceIDs.contains(source.id))
            await library.waitForPendingIndex()
            XCTAssertNil(service.scanStates[source.id]?.failureMessage)
        }
        func artwork() -> SourceOwnedArtworkReference.Resolved? {
            SourceOwnedArtworkReference.resolve(library.visibleArtist(named: "Singer")?.thumbnailPath)
        }

        try await rescan()
        let first = try XCTUnwrap(library.songs.first)
        let reader = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager, backfillableSourceIDs: { [source.id] },
            offlineReadableSourceIDs: { [source.id] }, localFileSourceIDs: { [source.id] },
            directFileSourceIDs: { [source.id] }, storageDirectory: temp.appendingPathComponent("Backfill")
        ))
        _ = await reader.rereadTags(songID: first.id, expectedSourceID: source.id)
        await library.waitForPendingIndex()
        XCTAssertNotNil(library.visibleArtist(named: "Singer"))
        XCTAssertNil(artwork())
        try Data(count: 60).write(to: parent)
        try await rescan()
        XCTAssertEqual(artwork()?.reference, "/Singer/Singer.jpg")
        try Data(count: 70).write(to: nearby)
        try await rescan("/Singer/Album")
        let previous = try XCTUnwrap(artwork())
        XCTAssertEqual(previous.reference, "/Singer/Album/Singer.PNG")
        try Data(count: 80).write(to: nearby, options: .atomic)
        try await rescan("/Singer/Album")
        XCTAssertEqual(artwork()?.reference, previous.reference)
        XCTAssertNotEqual(artwork()?.cacheDiscriminator, previous.cacheDiscriminator)
        try FileManager.default.removeItem(at: nearby)
        try await rescan("/Singer/Album")
        XCTAssertEqual(artwork()?.reference, "/Singer/Singer.jpg")
        try FileManager.default.removeItem(at: parent)
        try await rescan()
        XCTAssertNil(artwork())
        XCTAssertEqual(library.songs.map(\.id), [first.id])
        XCTAssertEqual(library.storedSong(id: first.id)?.coverArtFileName, first.coverArtFileName)

        try Data(count: 60).write(to: parent)
        try await rescan("/Singer")
        XCTAssertEqual(artwork()?.reference, "/Singer/Singer.jpg")
        // 新专辑在上次整源扫描时还不存在，重扫它也要能找到之前已经扫过的艺人图。
        try writeMP3("New", to: music.appendingPathComponent("Singer/New/New.mp3"), fileDate: oldFileDate, artist: "Singer")
        try await rescan("/Singer/New")
        let newTrack = try XCTUnwrap(library.songs.first { $0.id != first.id })
        let catalog = try XCTUnwrap(library.automaticArtistArtworkCatalogsBySource[source.id])
        let value = catalog.automaticReference(forSongID: newTrack.id, artistNames: ["Singer"])
        XCTAssertEqual(AutomaticArtistArtworkReference.resolve(value)?.entry(forArtistName: "Singer")?.reference, "/Singer/Singer.jpg")
    }

    func testLocalArtistPicturesReachEveryCueTrackButExcludeSongCovers() async throws {
        let sourceID = UUID().uuidString
        let local = LocalFileSource(sourceID: sourceID, basePath: temp)
        try writeMP3("Disc", to: temp.appendingPathComponent("Disc.mp3"), fileDate: oldFileDate)
        let cue = "FILE \"Disc.mp3\" MP3\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\n  TRACK 02 AUDIO\n    INDEX 01 00:00:30\n"
        try Data(cue.utf8).write(to: temp.appendingPathComponent("Disc.cue"))
        for image in ["Singer.jpeg", "Disc.jpg", "Disc-cover.jpg", "cover.png", ".Hidden.jpg"] {
            try Data(count: 40).write(to: temp.appendingPathComponent(image))
        }
        let scanner = ConnectorScanner(connector: local, sourceID: sourceID)
        var tracks: [Song] = []
        for try await update in await scanner.scan(directories: ["/"], existingSongs: [], scanStartedAt: firstScan) {
            if update.carriesFullSnapshot { tracks = update.songs }
        }
        XCTAssertEqual(tracks.filter(\.isCueTrack).count, 2)
        let index = await scanner.syncIndexSnapshot()
        let catalog = SourceArtistArtworkCatalog.resolvable(sourceID: sourceID, index: index)
        XCTAssertEqual(catalog.candidatesByDirectory.values.flatMap { $0.map(\.reference) }, ["/Singer.jpeg"])
        for track in tracks {
            let value = catalog.automaticReference(forSongID: track.id, artistNames: ["Singer"])
            XCTAssertEqual(AutomaticArtistArtworkReference.resolve(value)?.entry(forArtistName: "Singer")?.reference, "/Singer.jpeg")
        }
    }

    func testFolderRescanDatesNewFilesTogetherAndKeepsPriorImports() async throws {
        let music = temp.appendingPathComponent("Music")
        let album = music.appendingPathComponent("Album")
        try writeMP3("First", to: album.appendingPathComponent("First.mp3"), fileDate: oldFileDate)
        let source = MusicSource(id: UUID().uuidString, name: "Music", type: .local, basePath: music.path)
        let connector = LocalFileSource(sourceID: source.id, basePath: music)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = openLibrary()
        let store = SourcesStore(storageDirectoryURL: temp.appendingPathComponent("Sources"))
        store.add(source)
        let service = scanService(for: connector)
        defer { service.postScanMaintenance.discard(sourceID: source.id) }
        XCTAssertTrue(service.scanSource(source, sourceManager: manager, library: library, sourceStore: store))
        await service.waitForActiveScansToComplete()
        let first = try XCTUnwrap(library.songs.first)
        try writeMP3("Second", to: album.appendingPathComponent("Second.mp3"), fileDate: oldFileDate)
        try writeMP3("Third", to: album.appendingPathComponent("Disc/Third.mp3"), fileDate: oldFileDate)
        let before = Date()
        XCTAssertTrue(service.rescanFolder(of: source, request: .init(directoryCandidates: ["/Album"]),
                                          sourceManager: manager, library: library, sourceStore: store))
        await service.waitForActiveScansToComplete()
        XCTAssertNil(service.scanStates[source.id]?.failureMessage)
        let added = library.songs.filter { $0.id != first.id }
        XCTAssertEqual(added.count, 2)
        let date = try XCTUnwrap(added.first?.dateAdded)
        XCTAssertEqual(Set(added.map(\.dateAdded)), [date])
        XCTAssertEqual(date.timeIntervalSince1970, floor(date.timeIntervalSince1970))
        XCTAssertGreaterThanOrEqual(date.timeIntervalSince1970, floor(before.timeIntervalSince1970))
        XCTAssertLessThanOrEqual(date, Date())
        XCTAssertEqual(library.storedSong(id: first.id)?.dateAdded, first.dateAdded)
    }

    /// 文件夹突然空了(磁盘拔掉后挂载点还在、同步盘还没下载完):歌先留着,源卡片说明原因,再重扫一次还是没有才删。
    /// 期间文件回来了就当没发生过;只少一首的照旧马上删。
    func testFolderRescanThatFindsNothingKeepsSongsUntilAnotherOneConfirms() async throws {
        let music = temp.appendingPathComponent("Music")
        let album = music.appendingPathComponent("Album")
        let titles = ["Pier", "Quay", "Reef", "Sound"]
        func fillAlbum() throws {
            for title in titles { try writeMP3(title, to: album.appendingPathComponent("\(title).mp3"), fileDate: oldFileDate) }
        }
        func emptyAlbum() throws {
            for title in titles { try FileManager.default.removeItem(at: album.appendingPathComponent("\(title).mp3")) }
        }
        try fillAlbum()
        try writeMP3("Elsewhere", to: music.appendingPathComponent("Other/Elsewhere.mp3"), fileDate: oldFileDate)
        let source = MusicSource(id: UUID().uuidString, name: "Music", type: .local, basePath: music.path)
        let connector = LocalFileSource(sourceID: source.id, basePath: music)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = openLibrary()
        let store = SourcesStore(storageDirectoryURL: temp.appendingPathComponent("Sources"))
        store.add(source)
        let service = scanService(for: connector)
        defer { service.postScanMaintenance.discard(sourceID: source.id) }
        XCTAssertTrue(service.scanSource(source, sourceManager: manager, library: library, sourceStore: store))
        await service.waitForActiveScansToComplete()
        let ids = Set(library.songs.map(\.id))
        XCTAssertEqual(ids.count, 5)

        func rescanAlbum() async {
            XCTAssertTrue(service.rescanFolder(of: source, request: .init(directoryCandidates: ["/Album"]),
                                              sourceManager: manager, library: library, sourceStore: store))
            await service.waitForActiveScansToComplete()
            await library.waitForPendingIndex()
            XCTAssertNil(service.scanStates[source.id]?.failureMessage)
        }

        try emptyAlbum()
        await rescanAlbum()
        XCTAssertEqual(Set(library.songs.map(\.id)), ids)
        XCTAssertNotNil(service.scanStates[source.id]?.reconciliationMessage)
        XCTAssertEqual(service.syncStates[source.id]?.reconciliation?.unresolvedStableKeys.count, 4)

        try fillAlbum()
        await rescanAlbum()
        XCTAssertEqual(Set(library.songs.map(\.id)), ids)
        XCTAssertNil(service.scanStates[source.id]?.reconciliationMessage)
        XCTAssertEqual(service.syncStates[source.id]?.missingCatalogSongIDs, [:])

        try emptyAlbum()
        await rescanAlbum()
        XCTAssertEqual(Set(library.songs.map(\.id)), ids)
        await rescanAlbum()
        XCTAssertEqual(library.songs.map(\.filePath), ["/Other/Elsewhere.mp3"])
        XCTAssertNil(service.scanStates[source.id]?.reconciliationMessage)
        XCTAssertNil(service.syncStates[source.id]?.reconciliation)

        try fillAlbum()
        await rescanAlbum()
        XCTAssertEqual(library.songs.count, 5)
        try FileManager.default.removeItem(at: album.appendingPathComponent("Reef.mp3"))
        await rescanAlbum()
        XCTAssertEqual(Set(library.songs.map(\.filePath)), ["/Album/Pier.mp3", "/Album/Quay.mp3", "/Album/Sound.mp3", "/Other/Elsewhere.mp3"])
    }

    func testRelaunchResumesTheSameLocalImportBatch() async throws {
        try await assertLocalResume(checkpointAge: 300, expectsNewBatch: false)
    }

    func testRelaunchAfterTwoDaysDatesOnlyNewTracksAtResume() async throws {
        try await assertLocalResume(checkpointAge: 2 * 86_400, expectsNewBatch: true)
    }

    private func assertLocalResume(checkpointAge: TimeInterval, expectsNewBatch: Bool) async throws {
        let music = temp.appendingPathComponent("Music")
        try writeMP3("Already stored", to: music.appendingPathComponent("A.mp3"), fileDate: oldFileDate)
        let store = SourcesStore(storageDirectoryURL: temp.appendingPathComponent("Sources"))
        let draft = MusicSource(id: UUID().uuidString, name: "Music", type: .local, basePath: music.path)
        try store.addDurably(draft)
        let source = try XCTUnwrap(store.source(id: draft.id))
        let local = LocalFileSource(sourceID: source.id, basePath: music)
        let prior = try await scan(local, at: firstScan).songs
        let library = openLibrary()
        library.addSongs(prior, pruneMissingSongs: false)
        try await library.persistNowAndWait().get()
        try writeMP3("Still to scan", to: music.appendingPathComponent("B.mp3"), fileDate: oldFileDate)
        var checkpoint = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil, directories: ["/"], mode: .deep,
            scopeFingerprint: ScanService.scopeFingerprint(for: source, directories: ["/"]), localImportDate: firstScan
        )
        checkpoint.phase = .scanning
        checkpoint.scannedSongCount = 1
        let before = Date()
        checkpoint.updatedAt = before.addingTimeInterval(-checkpointAge)
        let storage = temp.appendingPathComponent("Primuse")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([source.id: checkpoint]).write(to: storage.appendingPathComponent("scan-checkpoints.json"))
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in local })
        let service = scanService(for: local)
        defer { service.postScanMaintenance.discard(sourceID: source.id) }
        await service.whenStartupStateReady()
        XCTAssertEqual(service.scanStates[source.id]?.canResume, true)
        XCTAssertTrue(service.scanSource(source, sourceManager: manager, library: library, sourceStore: store))
        await service.waitForActiveScansToComplete()
        XCTAssertNil(service.scanStates[source.id]?.failureMessage)
        let songs = Dictionary(uniqueKeysWithValues: library.songs.map { ($0.filePath, $0.dateAdded) })
        XCTAssertEqual(Set(songs.keys), ["/A.mp3", "/B.mp3"])
        XCTAssertEqual(songs["/A.mp3"], firstScan)
        let added = try XCTUnwrap(songs["/B.mp3"])
        if expectsNewBatch {
            XCTAssertGreaterThanOrEqual(added.timeIntervalSince1970, floor(before.timeIntervalSince1970))
            XCTAssertLessThanOrEqual(added, Date())
            XCTAssertEqual(added.timeIntervalSince1970, floor(added.timeIntervalSince1970))
        } else {
            XCTAssertEqual(added, firstScan)
        }
    }

    private final class ScanFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: SearchPathDirectory, in domainMask: SearchPathDomainMask) -> [URL] { [root] }
    }

    func testEditedStreamDescriptorAndExtendedCueSheetPreserveEachExistingTrackDate() async throws {
        let root = temp
        try writeMP3("Disc", to: root.appendingPathComponent("Disc.mp3"), fileDate: oldFileDate)
        let sheet = root.appendingPathComponent("Disc.cue")
        let cue = "FILE \"Disc.mp3\" MP3\n  TRACK 01 AUDIO\n    TITLE \"One\"\n    INDEX 01 00:00:00\n"
        try Data(cue.utf8).write(to: sheet)
        let descriptor = root.appendingPathComponent("Radio.strm")
        try Data("https://example.invalid/one.flac\n".utf8).write(to: descriptor)
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        let initial = try await scan(local, at: firstScan).songs
        XCTAssertEqual(initial.count, 2)
        XCTAssertEqual(Set(initial.map(\.dateAdded)), [firstScan])
        try Data((cue + "  TRACK 02 AUDIO\n    TITLE \"Two\"\n    INDEX 01 00:00:30\n").utf8).write(to: sheet, options: .atomic)
        try Data("https://example.invalid/replacement.flac\n".utf8).write(to: descriptor, options: .atomic)
        let updated = try await scan(local, at: secondScan, existing: initial).songs
        XCTAssertEqual(updated.count, 3)
        XCTAssertEqual(updated.filter { $0.isCueTrack && $0.trackNumber == 1 }.map(\.dateAdded), [firstScan])
        XCTAssertEqual(updated.filter { $0.isCueTrack && $0.trackNumber == 2 }.map(\.dateAdded), [secondScan])
        let originalStream = try XCTUnwrap(initial.first(where: \.isStreamDescriptor))
        let editedStream = try XCTUnwrap(updated.first(where: \.isStreamDescriptor))
        XCTAssertEqual(editedStream.id, originalStream.id)
        XCTAssertNotEqual(editedStream.revision, originalStream.revision)
        XCTAssertEqual(editedStream.dateAdded, firstScan)
    }

    /// 表这一次读不出内容(正在写、写坏了):它切的分轨照旧留着;表删掉了才并回一首。
    func testUnreadableLocalSheetKeepsTheTracksItCut() async throws {
        let root = temp
        try writeMP3("Disc", to: root.appendingPathComponent("Disc.mp3"), fileDate: oldFileDate)
        let sheet = root.appendingPathComponent("Disc.cue")
        let cue = "FILE \"Disc.mp3\" MP3\n  TRACK 01 AUDIO\n    TITLE \"One\"\n    INDEX 01 00:00:00\n"
            + "  TRACK 02 AUDIO\n    TITLE \"Two\"\n    INDEX 01 00:00:30\n"
        try Data(cue.utf8).write(to: sheet)
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        let initial = try await scan(local, at: firstScan).songs
        XCTAssertEqual(initial.filter(\.isCueTrack).count, 2)
        try Data("half written".utf8).write(to: sheet, options: .atomic)
        let unreadable = try await scan(local, at: secondScan, existing: initial).songs
        XCTAssertEqual(Set(unreadable.map(\.id)), Set(initial.map(\.id)))
        try FileManager.default.removeItem(at: sheet)
        let unsplit = try await scan(local, at: secondScan, existing: unreadable).songs
        XCTAssertEqual(unsplit.map(\.isCueTrack), [false])
    }

    /// 一张整轨配了两份表,其中一份这一次读不出内容:切法不同的,两份切的分轨都留着;切点相同的两份平时只算一份,不变成两套。
    func testAnUnreadableSecondLocalSheetNeitherDropsNorDoublesTracks() async throws {
        func cue(_ seconds: [Int]) -> Data {
            var text = "FILE \"Disc.mp3\" MP3\n"
            for (offset, second) in seconds.enumerated() {
                text += String(format: "  TRACK %02d AUDIO\n", offset + 1)
                text += "    TITLE \"Sample \(offset + 1)\"\n" + String(format: "    INDEX 01 00:%02d:00\n", second)
            }
            return Data(text.utf8)
        }
        for (label, secondCuts, count) in [("Other cuts", [0, 20], 5), ("Same cuts", [0, 10, 30], 3)] {
            let root = temp.appendingPathComponent(label)
            try writeMP3("Disc", to: root.appendingPathComponent("Disc.mp3"), fileDate: oldFileDate)
            let sheets = ["Disc.cue", "Disc.second.cue"].map { root.appendingPathComponent($0) }
            try cue([0, 10, 30]).write(to: sheets[0])
            try cue(secondCuts).write(to: sheets[1])
            let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
            let initial = try await scan(local, at: firstScan).songs
            XCTAssertEqual(initial.map(\.isCueTrack), Array(repeating: true, count: count), label)
            for sheet in sheets {
                let content = try Data(contentsOf: sheet)
                try Data("half written".utf8).write(to: sheet, options: .atomic)
                let rescan = try await scan(local, at: secondScan, existing: initial).songs
                XCTAssertEqual(rescan.map(\.id).sorted(), initial.map(\.id).sorted(), "\(label), \(sheet.lastPathComponent)")
                try content.write(to: sheet, options: .atomic)
            }
        }
    }

    func testImmediateRescanOfNewLocalSourceDoesNotReparseBareFiles() async throws {
        let music = temp.appendingPathComponent("Music")
        try writeMP3("Embedded One", to: music.appendingPathComponent("01 - File One.mp3"), fileDate: oldFileDate)
        try writeMP3("Embedded Two", to: music.appendingPathComponent("02 - File Two.mp3"), fileDate: oldFileDate)
        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: music)

        let initial = try await scan(local, at: firstScan)
        XCTAssertEqual(initial.songs.map(\.title).sorted(), ["File One", "File Two"])
        XCTAssertTrue(initial.songs.allSatisfy { $0.duration == 0 })

        let followUp = try await scan(local, at: secondScan, existing: initial.songs)
        XCTAssertTrue(followUp.changed.isEmpty)
        XCTAssertEqual(followUp.songs.map(\.title).sorted(), ["File One", "File Two"])
    }

    func testLegacyLocalTitleRepairUpdatesPositiveDurationRowsAndSkipsBareRows() async throws {
        let music = temp.appendingPathComponent("Music")
        try writeMP3("Embedded Legacy", to: music.appendingPathComponent("01 - Legacy.mp3"), fileDate: oldFileDate)
        try writeMP3("Embedded Bare", to: music.appendingPathComponent("02 - Bare.mp3"), fileDate: oldFileDate)
        let sourceID = UUID().uuidString
        let local = LocalFileSource(sourceID: sourceID, basePath: music)

        let discovered = try await scan(local, at: firstScan).songs
        XCTAssertEqual(discovered.count, 2)
        // Clear the migration marker written by the initial scan to simulate an upgraded pre-v2026_08 source.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(sourceID) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        defer {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(sourceID) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let seeded = discovered.map { song -> Song in
            var copy = song
            if song.filePath.hasSuffix("01 - Legacy.mp3") {
                copy.duration = 180
            }
            return copy
        }

        let repaired = try await scan(local, at: secondScan, existing: seeded)
        let byPath = Dictionary(uniqueKeysWithValues: repaired.songs.map { ($0.filePath, $0) })
        XCTAssertEqual(byPath["/01 - Legacy.mp3"]?.title, "Embedded Legacy")
        XCTAssertEqual(byPath["/02 - Bare.mp3"]?.title, "Bare")
        XCTAssertEqual(repaired.changed.map(\.title), ["Embedded Legacy"])

        let afterCompletion = try await scan(local, at: secondScan.addingTimeInterval(1), existing: repaired.songs)
        XCTAssertTrue(afterCompletion.changed.isEmpty)
    }
}
