import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 整库范围的用户操作(批量删源文件、删整个分轨文件警告、整库标签整理)经曲库目录执行;曲库尚未可用时不误删文件、不打开空整理页。
@MainActor
final class WholeLibraryActionHoldTests: LibraryReleasedTwinTestCase {
    private struct Deletion: Equatable {
        var attempts: [String]
        var removed: Int
        var failed: Int
        var remaining: [String]
        var failureMessage: String?
    }

    private func deleteSourceFiles(
        in library: MusicLibrary,
        selected: [Song],
        _ name: String,
        refusing refused: Set<String> = [],
        timeout: Duration = .seconds(60)
    ) async throws -> Deletion {
        let suite = "WholeLibraryActionHold-\(name)-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = directory.appendingPathComponent("\(name)-services", isDirectory: true)
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        let paths = Self.fixture(prefix: "ua").filter { $0.sourceID == Self.sourceA }.map(\.filePath)
        let connector = ActionHoldConnector(sourceID: Self.sourceA, files: Set(paths), refused: refused)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let settings = PlaybackSettingsStore(
            defaults: defaults, cloudSync: CloudKVSSync(store: nil, defaults: defaults, observing: nil)
        )
        let player = AudioPlayerService(
            sourceManager: manager, library: library, playbackSettings: settings,
            playbackSessionStore: PlaybackSessionStore(url: root.appendingPathComponent("session.json")),
            musicSessionMemoryStore: MusicSessionMemoryStore(defaults: defaults, url: root.appendingPathComponent("music.json")),
            activateAudioSession: { _ in XCTFail("An empty queue must stay silent") }
        )
        let service = SongBatchRemovalService(library: library, sourceManager: manager, sourcesStore: store, player: player)
        service.songModelTimeout = timeout
        let task = try XCTUnwrap(service.remove(selected, mode: .sourceFiles))
        await task.value
        let outcome = try XCTUnwrap(service.lastOutcome)
        let attempts = await connector.deletionAttempts
        let remaining = library.isUsable ? library.songs.map(\.id).sorted() : []
        return Deletion(attempts: attempts.sorted(), removed: outcome.removed, failed: outcome.failed,
                        remaining: remaining, failureMessage: outcome.failureMessage)
    }

    func testBatchSourceDeletionDecidesSharedSidecarsAndRowsFromCatalog() async throws {
        let (first, _) = try makeLaunchedTwin("ua-loaded", songs: Self.fixture(prefix: "ua"))
        let firstSelected = try ["ua-cue-1", "ua-loose"].map { id in
            try XCTUnwrap(first.storedSong(id: id), "first: \(id)")
        }
        let expected = try await deleteSourceFiles(in: first, selected: firstSelected, "loaded")
        XCTAssertEqual(expected.removed, 2)
        XCTAssertEqual(expected.failed, 0)
        XCTAssertTrue(expected.attempts.contains("/Music/Live/set.flac"))
        XCTAssertTrue(expected.attempts.contains("/Music/Loose/loose.mp3"))
        XCTAssertFalse(expected.attempts.contains("/Music/Live/set.lrc"), "the other CUE track keeps the shared sidecars")
        XCTAssertTrue(expected.attempts.contains("/Music/Loose/loose.lrc"), "a song's own sidecars are deleted")
        XCTAssertFalse(expected.remaining.contains("ua-loose"))

        let (_, storage) = try await launchFixture("ua-launch", songs: Self.fixture(prefix: "ua"))
        let reopened = await launch(try copyOfDirectory(storage, "ua-unloaded"), unloaded: true)
        try await waitUntilUsable(reopened)
        let reopenedSelected = try ["ua-cue-1", "ua-loose"].map { id in
            try XCTUnwrap(reopened.storedSong(id: id), "reopened: \(id)")
        }
        let afterLaunch = try await deleteSourceFiles(in: reopened, selected: reopenedSelected, "unloaded")
        XCTAssertEqual(afterLaunch, expected)
    }

    func testRefusedDeletionKeepsTheSongAndReportsWhatTheSourceSaid() async throws {
        let (library, _) = try makeLaunchedTwin("ua-refused", songs: Self.fixture(prefix: "ua"))
        let song = try XCTUnwrap(library.storedSong(id: "ua-loose"))
        let result = try await deleteSourceFiles(in: library, selected: [song], "refused", refusing: [song.filePath])
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.failed, 1)
        XCTAssertTrue(result.remaining.contains("ua-loose"))
        XCTAssertEqual(result.failureMessage, SourceError.timeout.localizedDescription)
    }

    func testBatchSourceDeletionWhenLibraryIsNotUsableDeletesNothing() async throws {
        let (reference, _) = try makeLaunchedTwin("ua-ref", songs: Self.fixture(prefix: "ua"))
        let selected = ["ua-cue-1", "ua-loose"].compactMap { id in reference.storedSong(id: id) }
        XCTAssertEqual(selected.count, 2)

        let stuckDir = directory.appendingPathComponent("ua-stuck-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: stuckDir, withIntermediateDirectories: true)
        let stuck = MusicLibrary.makePreparing(storageDirectory: stuckDir)
        libraries.append(stuck)
        let result = try await deleteSourceFiles(in: stuck, selected: selected, "stuck", timeout: .milliseconds(300))
        XCTAssertEqual(result.attempts, [], "cannot answer: nothing is deleted")
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.failed, 2, "reported as failed deletions")
    }

    func testWholeFileWarningCountsSharedCueTracksFromCatalog() async throws {
        func segment(_ number: Int) -> Song {
            var song = Song(
                id: "ua-seg-\(number)", title: "Segment \(number)", albumTitle: "Concert", artistName: "Band",
                trackNumber: number, discNumber: 1, duration: 60, fileFormat: .flac,
                filePath: "/Music/Concert/whole.flac", sourceID: Self.sourceA, genre: "Pop", year: 2010
            )
            song.cueSheetPath = "/Music/Concert/whole.cue"
            song.cueStartTime = Double(number - 1) * 60
            song.dateAdded = Date(timeIntervalSince1970: 1_700_000_100 + Double(number))
            return song
        }
        let (library, _) = try makeLaunchedTwin(
            "ua-whole-file", songs: Self.fixture(prefix: "ua"), extra: (1...3).map(segment)
        )
        let selected = try XCTUnwrap(library.storedSong(id: "ua-seg-1"))
        let warning = try XCTUnwrap(SourceFileDeletionPolicy.wholeFileWarning(for: [selected]))
        let message = warning.message(for: [selected], in: library)
        let tracks = SourceFileDeletionPolicy.WholeFileWarning.tracksSharingFiles(of: [selected], in: library)
        XCTAssertEqual(SourceFileDeletionPolicy.affectedSongs(deleting: [selected], in: tracks).count, 3)
        let before = try await releaseForReal(library)
        XCTAssertEqual(warning.message(for: [selected], in: library), message)
        assertNoLoadAndNoArrayRead(library, since: before, "the whole-file warning")
    }

    func testTidyingTheWholeLibraryReadsFromCatalogAndReturnsNilWhilePreparing() async throws {
        let (library, _) = try makeLaunchedTwin("ua-tidy", songs: Self.fixture(prefix: "ua-tidy"))
        let selection = await BatchSongSelection.wholeLibraryForTidy(library)
        let selectedIDs = try XCTUnwrap(selection).songs.map(\.id)
        XCTAssertFalse(selectedIDs.isEmpty)

        let stuckDir = directory.appendingPathComponent("ua-tidy-stuck-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: stuckDir, withIntermediateDirectories: true)
        let stuck = MusicLibrary.makePreparing(storageDirectory: stuckDir)
        libraries.append(stuck)
        let none = await BatchSongSelection.wholeLibraryForTidy(stuck)
        XCTAssertNil(none, "cannot answer while preparing: no selection, not an empty one")
    }
}

private actor ActionHoldConnector: MusicSourceConnector {
    let sourceID: String
    private(set) var files: Set<String>
    private let refused: Set<String>
    private(set) var deletionAttempts: [String] = []

    init(sourceID: String, files: Set<String>, refused: Set<String> = []) {
        self.sourceID = sourceID
        self.files = files
        self.refused = refused
    }

    func deleteFile(at path: String) async throws {
        deletionAttempts.append(path)
        if refused.contains(path) { throw SourceError.timeout }
        guard files.remove(path) != nil else { throw SourceError.fileNotFound(path) }
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
