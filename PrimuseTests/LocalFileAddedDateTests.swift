import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LocalFileAddedDateTests: XCTestCase {
    private func writeMP3(
        title: String,
        album: String,
        to file: URL,
        creationDate: Date,
        modificationDate: Date? = nil,
        atomically: Bool = false
    ) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        func frame(_ key: String, _ value: String) -> Data {
            let text = Data([0]) + Data(value.utf8)
            return Data(key.utf8) + Data([0, 0, 0, UInt8(text.count), 0, 0]) + text
        }
        var tags = frame("TIT2", title)
        tags.append(frame("TALB", album))
        tags.append(Data(repeating: 0, count: max(0, 128 - tags.count)))
        var bytes = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 1, 0]) + tags
        let audio = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 413)
        for _ in 0..<40 { bytes.append(audio) }
        try bytes.write(to: file, options: atomically ? .atomic : [])
        try FileManager.default.setAttributes([
            .creationDate: creationDate,
            .modificationDate: modificationDate ?? creationDate,
        ], ofItemAtPath: file.path)
    }

    private func scanViaConnector(
        _ local: LocalFileSource,
        existing: [Song] = []
    ) async throws -> (all: [Song], changed: [Song]) {
        let sourceID = await local.sourceID
        let scanner = ConnectorScanner(connector: local, sourceID: sourceID)
        var finalSongs: [Song] = []
        var changed: [Song] = []
        for try await update in await scanner.scan(directories: ["/"], existingSongs: existing) {
            changed.append(contentsOf: await scanner.takePendingChangedSongs())
            if update.carriesFullSnapshot {
                finalSongs = update.songs
            }
        }
        changed.append(contentsOf: await scanner.takePendingChangedSongs())
        return (finalSongs, changed)
    }

    func testScanOrdersLocalAlbumsByFileCreationDateDescendingAcrossPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        // Ascending path order (Album-A, Album-B, Album-C) is intentionally NOT reverse of creation dates:
        // Album-A is newest, Album-C is middle, and Album-B is oldest even after a newer in-place mtime edit.
        let now = Date()
        let newest = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 60)
        let middle = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 3_600)
        let oldest = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 86_400)
        let recentEditMtime = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 5)

        try writeMP3(
            title: "Alpha", album: "Album A",
            to: root.appendingPathComponent("Album-A/01.mp3"),
            creationDate: newest
        )
        try writeMP3(
            title: "Beta", album: "Album B",
            to: root.appendingPathComponent("Album-B/01.mp3"),
            creationDate: oldest, modificationDate: recentEditMtime
        )
        try writeMP3(
            title: "Gamma", album: "Album C",
            to: root.appendingPathComponent("Album-C/01.mp3"),
            creationDate: middle
        )

        let sourceID = UUID().uuidString
        let local = LocalFileSource(sourceID: sourceID, basePath: root)
        let scanned = try await scanViaConnector(local).all
        XCTAssertEqual(scanned.count, 3)

        let byPath = Dictionary(uniqueKeysWithValues: scanned.map { ($0.filePath, $0) })
        let songA = try XCTUnwrap(byPath["/Album-A/01.mp3"])
        let songB = try XCTUnwrap(byPath["/Album-B/01.mp3"])
        let songC = try XCTUnwrap(byPath["/Album-C/01.mp3"])

        XCTAssertEqual(songA.dateAdded, newest)
        XCTAssertEqual(songB.dateAdded, oldest)
        XCTAssertEqual(songC.dateAdded, middle)

        var enriched = [songA, songB, songC]
        enriched[0].albumID = "album-a"; enriched[0].albumTitle = "Album A"
        enriched[1].albumID = "album-b"; enriched[1].albumTitle = "Album B"
        enriched[2].albumID = "album-c"; enriched[2].albumTitle = "Album C"

        let albums = [
            Album(id: "album-a", title: "Album A", songCount: 1),
            Album(id: "album-b", title: "Album B", songCount: 1),
            Album(id: "album-c", title: "Album C", songCount: 1),
        ]
        let orderedBefore = RecentlyAddedAlbumPolicy.sorted(albums: albums, songs: enriched).map(\.id)
        XCTAssertEqual(orderedBefore, ["album-a", "album-c", "album-b"])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let roundTripped = try decoder.decode([Song].self, from: encoder.encode(enriched))
        XCTAssertEqual(roundTripped.map(\.dateAdded), enriched.map(\.dateAdded))
        let orderedAfter = RecentlyAddedAlbumPolicy.sorted(albums: albums, songs: roundTripped).map(\.id)
        XCTAssertEqual(orderedAfter, orderedBefore)

        let libraryDir = root.appendingPathComponent("Library", isDirectory: true)
        let library = MusicLibrary(storageDirectory: libraryDir)
        library.addSongs(enriched, pruneMissingSongs: false)
        try await library.persistNowAndWait().get()

        let catalog = try LibraryCatalog(path: libraryDir.appendingPathComponent("library-catalog.sqlite").path)
        let policyKeys = try catalog.recentlyAddedAlbumBrowseKeys(scope: .visible, dateRule: .policy).keys
        let songDateKeys = try catalog.recentlyAddedAlbumBrowseKeys(scope: .visible, dateRule: .songDateAdded).keys
        let policyOrder = try catalog.albums(keys: policyKeys).map(\.title)
        let songDateOrder = try catalog.albums(keys: songDateKeys).map(\.title)
        XCTAssertEqual(policyOrder, ["Album A", "Album C", "Album B"])
        XCTAssertEqual(songDateOrder, ["Album A", "Album C", "Album B"])
    }

    func testCueAndStrmTracksUseFileCreationDate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        let cueDate = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 7_200)
        let strmDate = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 1_800)

        let imageURL = root.appendingPathComponent("CueAlbum/Disc.mp3")
        try writeMP3(title: "Disc", album: "Cue Album", to: imageURL, creationDate: cueDate)
        let cueURL = root.appendingPathComponent("CueAlbum/Disc.cue")
        try Data("""
            FILE "Disc.mp3" MP3
              TRACK 01 AUDIO
                TITLE "Track One"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Track Two"
                INDEX 01 00:00:30
            """.utf8).write(to: cueURL)

        let strmURL = root.appendingPathComponent("StreamAlbum/Live.strm")
        try FileManager.default.createDirectory(at: strmURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("https://example.com/live.flac\n".utf8).write(to: strmURL)
        try FileManager.default.setAttributes([
            .creationDate: strmDate,
            .modificationDate: strmDate,
        ], ofItemAtPath: strmURL.path)

        let local = LocalFileSource(sourceID: UUID().uuidString, basePath: root)
        let scanned = try await scanViaConnector(local).all
        let cueTracks = scanned.filter(\.isCueTrack)
        let strmTrack = try XCTUnwrap(scanned.first(where: \.isStreamDescriptor))

        XCTAssertEqual(cueTracks.count, 2)
        XCTAssertEqual(cueTracks.map(\.dateAdded), [cueDate, cueDate])
        XCTAssertEqual(strmTrack.dateAdded, strmDate)
    }

    func testRescanPreservesDateAddedOnAtomicEditAndBackfillsLegacyRowsWithoutContentInvalidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        let originalCreated = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 86_400)
        let file = root.appendingPathComponent("Album/Track.mp3")
        try writeMP3(title: "Original", album: "Album", to: file, creationDate: originalCreated)

        let sourceID = UUID().uuidString
        let local = LocalFileSource(sourceID: sourceID, basePath: root)

        // Part A: Simulate a legacy v1.13.1 row (unstamped local:<digest> revision, later scan-time dateAdded).
        let initialScan = try await scanViaConnector(local).all
        let read = try await local.refreshedLocalSong(try XCTUnwrap(initialScan.first), notified: true)
        var legacy = try XCTUnwrap(read)
        let unstampedRevision = try XCTUnwrap(legacy.revision?.components(separatedBy: "|").first)
        let legacyScanTime = Date().addingTimeInterval(5)
        legacy.revision = unstampedRevision
        legacy.dateAdded = legacyScanTime

        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library", isDirectory: true))
        library.addSongs([legacy], pruneMissingSongs: false)

        var contentChangedNotifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .primuseSongContentChanged,
            object: nil,
            queue: nil
        ) { _ in
            contentChangedNotifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let rescan = try await scanViaConnector(local, existing: [legacy])
        let upgraded = try XCTUnwrap(rescan.all.first)
        XCTAssertEqual(upgraded.dateAdded, originalCreated)
        XCTAssertTrue(upgraded.revision?.contains("|") == true)
        XCTAssertEqual(rescan.changed.count, 1)

        library.addSongs(rescan.changed, pruneMissingSongs: false)
        XCTAssertEqual(contentChangedNotifications, 0)
        XCTAssertEqual(library.storedSong(id: legacy.id)?.dateAdded, originalCreated)
        XCTAssertEqual(library.storedSong(id: legacy.id)?.revision, upgraded.revision)

        let writebackState = try await local.metadataWritebackState(for: upgraded.filePath)
        XCTAssertTrue(writebackState.matchesScannedSong(upgraded))

        // Steady-state rescan must be a no-op.
        let steady = try await scanViaConnector(local, existing: [upgraded])
        XCTAssertTrue(steady.changed.isEmpty)

        // Part B: Atomic rewrite (newer creationDate on disk) must NEVER advance dateAdded.
        let newerAtomicDate = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 10)
        try writeMP3(
            title: "Retagged", album: "Album",
            to: file,
            creationDate: newerAtomicDate,
            modificationDate: newerAtomicDate,
            atomically: true
        )
        let afterAtomicEdit = try await scanViaConnector(local, existing: [upgraded])
        let edited = try XCTUnwrap(afterAtomicEdit.all.first)
        XCTAssertEqual(edited.title, "Retagged")
        XCTAssertEqual(edited.dateAdded, originalCreated)
    }

    func testCatalogBackedScanReconcilesEarlierCreationDateAndKeepsNoOpAfterward() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let now = Date()
        let created = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 43_200)
        let file = root.appendingPathComponent("Album/Track.mp3")
        try writeMP3(title: "Catalog Track", album: "Album", to: file, creationDate: created)

        let sourceID = UUID().uuidString
        let local = LocalFileSource(sourceID: sourceID, basePath: root)
        let initial = try await scanViaConnector(local).all
        var stale = try XCTUnwrap(initial.first)
        stale.dateAdded = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) + 10)

        let libraryDir = root.appendingPathComponent("Library", isDirectory: true)
        let library = MusicLibrary(storageDirectory: libraryDir)
        library.addSongs([stale], pruneMissingSongs: false)
        try await library.persistNowAndWait().get()

        let catalog = try LibraryCatalog(path: libraryDir.appendingPathComponent("library-catalog.sqlite").path)
        func runCatalogScan() async throws -> [Song] {
            var start = ScanStartIndex(sourceID: sourceID, matchesOriginalPaths: false)
            start.append(id: stale.id, filePath: stale.filePath, isCueTrack: false, isDiscImageTrack: false, isLibraryRow: true)
            let pending = LibraryPendingSongWrites()
            let existingCatalog = ScanExistingSongsFromCatalog(
                start: start, overrides: [], catalog: catalog, pendingWrites: pending
            )
            let scanner = ConnectorScanner(connector: local, sourceID: sourceID)
            var changed: [Song] = []
            for try await _ in await scanner.scan(directories: ["/"], existingCatalog: existingCatalog) {
                changed.append(contentsOf: await scanner.takePendingChangedSongs())
            }
            changed.append(contentsOf: await scanner.takePendingChangedSongs())
            return changed
        }

        let firstChanged = try await runCatalogScan()
        XCTAssertEqual(firstChanged.count, 1)
        XCTAssertEqual(firstChanged.first?.dateAdded, created)

        library.addSongs(firstChanged, pruneMissingSongs: false)
        try await library.persistNowAndWait().get()

        let secondChanged = try await runCatalogScan()
        XCTAssertTrue(secondChanged.isEmpty)
    }
}
