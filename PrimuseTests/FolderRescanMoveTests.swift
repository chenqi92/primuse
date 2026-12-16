import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class FolderRescanMoveTests: XCTestCase {
    private func makeFixture(type: MusicSourceType = .webdav) throws -> Fixture {
        let env = try Fixture(type: type)
        let cache = CueSheetScanCache.directory(sourceID: env.source.id).deletingLastPathComponent()
        addTeardownBlock { @MainActor [library = env.library, root = env.root] in
            await withCheckedContinuation { continuation in
                SourceCacheReclamationQueue.enqueue { continuation.resume() }
            }
            await library.waitForCatalogMirror()
            let catalog = library.catalogHost?.mirror.caughtUpCatalog
            await library.stopCatalogMirror()
            catalog?.close()
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: cache)
        }
        return env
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
            source = MusicSource(id: UUID().uuidString, name: "Files", type: type, extraConfig: "[\"/Music\"]")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
            store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
            let connector = Files(sourceID: source.id)
            files = connector
            service = ScanService(
                fileManager: TestFileManager(root: root), connectorProvider: { _ in connector },
                diagnosticProvider: { source, _ in SourceDiagnosticReport(source: source, startedAt: Date(), checks: []) },
                reclaimDiscardedStages: { _, store in store.reclaimDiskLoggingSizes() }
            )
            store.add(source)
            service.folderTagRereadHandler = { ids, _, _ in MetadataTagRereadProgress(total: ids.count) }
        }

        func scan(_ folder: String? = nil, mode: SourceSyncMode = .automatic) async {
            let request = folder.map { SourceFolderRescanRequest(directoryCandidates: ["/Music/" + $0, "/Music"]) }
            XCTAssertTrue(service.scanSource(
                source, mode: mode, sourceManager: manager, library: library, sourceStore: store, folderRescan: request
            ))
            await service.waitForActiveScansToComplete()
            XCTAssertNil(service.scanStates[source.id]?.failureMessage)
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
        private var folders: [String: [String: Data]] = [:]
        private var condition = Condition.normal
        private(set) var listings: [String] = []
        private(set) var reads = 0

        init(sourceID: String) { self.sourceID = sourceID }
        func set(_ folders: [String: [String: Data]], condition: Condition = .normal) {
            self.folders = folders
            self.condition = condition
            listings = []
            reads = 0
        }
        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] {
            listings.append(path)
            if path == "/Music" {
                return folders.keys.sorted().map {
                    RemoteFileItem(name: $0, path: path + "/" + $0, isDirectory: true, size: 0, modifiedDate: nil)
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
            let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            guard let data = folders[parent]?[(path as NSString).lastPathComponent] else { throw SourceError.fileNotFound(path) }
            reads += 1
            return data.dropFirst(Int(offset)).prefix(Int(length))
        }
        func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    }
}
