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
        alsoOnTheServer present: Set<String> = [],
        untilTried wanted: Set<String> = [],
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
        let connector = ActionHoldConnector(sourceID: Self.sourceA, files: Set(paths).union(present), refused: refused)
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
        let attempts = try await deletions(on: connector, until: wanted)
        let remaining = library.isUsable ? library.songs.map(\.id).sorted() : []
        return Deletion(attempts: attempts.sorted(), removed: outcome.removed, failed: outcome.failed,
                        remaining: remaining, failureMessage: outcome.failureMessage)
    }

    /// 整轨文件和重复歌曲旁边的歌词、封面在歌曲出库之后才清，等它试过 `wanted` 再看。
    private func deletions(on connector: ActionHoldConnector, until wanted: Set<String>) async throws -> [String] {
        var tried = await connector.deletionAttempts
        for _ in 0..<400 where !wanted.isSubset(of: tried) {
            try await Task.sleep(for: .milliseconds(25))
            tried = await connector.deletionAttempts
        }
        return tried
    }

    func testBatchDeletionProtectsOtherRecordingsWhenTheFolderSpellingChanged() async throws {
        func track(_ id: String, _ path: String, _ format: AudioFormat) -> Song {
            Song(id: id, title: "River", albumTitle: "Songs", artistName: "Band", trackNumber: 1, discNumber: 1,
                 duration: 60, fileFormat: format, filePath: path, sourceID: Self.sourceA, genre: "Pop", year: 2010)
        }
        let kept = track("kept", "/Music/Mixes/Live/river.mp3", .mp3)
        let selected = track("selected", "/Music/mixes/live/River.flac", .flac)
        let other = track("other", "/Music/mixes/live/Other.flac", .flac)
        let different = track("different", "/Music/Mixes/Studio/Other.mp3", .mp3)
        let songs = [kept, selected, other, different]
        let (library, _) = try makeLaunchedTwin("ua-folders", songs: Self.fixture(prefix: "ua"), extra: songs)
        let result = try await deleteSourceFiles(
            in: library, selected: [selected, other], "folders", alsoOnTheServer: Set(songs.map(\.filePath))
        )
        XCTAssertEqual(result.removed, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(result.attempts.contains(selected.filePath))
        XCTAssertTrue(result.attempts.contains(other.filePath))
        XCTAssertTrue(result.attempts.contains("/Music/mixes/live/Other.lrc"))
        let attempted = Set(result.attempts.map { $0.lowercased() })
        XCTAssertFalse(attempted.contains(kept.filePath.lowercased()))
        XCTAssertTrue(Set(SourceManager.sidecarPathsToDelete(for: kept).map { $0.lowercased() }).isDisjoint(with: attempted))
    }

    func testKeptRemoteCopyStillOwnsItsLyricsAfterLocalRemoval() async throws {
        func recording(_ name: String, _ format: AudioFormat) -> Song {
            Song(
                id: "kept-\(name)", title: "River", albumTitle: "Songs", artistName: "Band", trackNumber: 1, discNumber: 1,
                duration: 60, fileFormat: format, filePath: "/Music/Kept/\(name)", sourceID: Self.sourceA, genre: "Pop", year: 2010
            )
        }
        let hidden = recording("river.mp3", .mp3)
        let target = recording("river.flac", .flac)
        let separate = recording("other.flac", .flac)
        let (library, _) = try makeLaunchedTwin(
            "ua-kept", songs: Self.fixture(prefix: "ua"), extra: [hidden, target, separate]
        )
        _ = try library.removeSongsFromThisDevice([hidden], reason: .userKeptRemoteFile)
        await library.waitForCatalogMirror()
        XCTAssertTrue(library.locallyRemovedSongIDs(forSourceID: Self.sourceA).contains(hidden.id))
        let sharedAllowed = await CatalogSidecarDeletion.shouldDeleteSidecars(for: target, in: library)
        let separateAllowed = await CatalogSidecarDeletion.shouldDeleteSidecars(for: separate, in: library)
        XCTAssertFalse(sharedAllowed)
        XCTAssertTrue(separateAllowed)
        let result = try await deleteSourceFiles(
            in: library, selected: [target, separate], "kept", alsoOnTheServer: [hidden.filePath, target.filePath, separate.filePath]
        )
        XCTAssertEqual(result.removed, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(result.attempts.contains(separate.filePath))
        XCTAssertTrue(result.attempts.contains(target.filePath))
        XCTAssertTrue(result.attempts.contains("/Music/Kept/other.lrc"))
        XCTAssertFalse(result.attempts.contains(hidden.filePath))
        XCTAssertTrue(Set(SourceManager.sidecarPathsToDelete(for: hidden)).isDisjoint(with: result.attempts))
        XCTAssertTrue(library.locallyRemovedSongIDs(forSourceID: Self.sourceA).contains(hidden.id))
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

    /// 整轨文件的歌词、封面在整批删完后另外清。服务器说「本来就没有」的那张排在前面：照旧出库，旁边的文件不跟着清。
    func testTheLateCleanupLeavesTheLyricsOfADiscThatWasAlreadyMissing() async throws {
        func disc(_ name: String) -> [Song] {
            (1...2).map { number in
                var song = Song(
                    id: "ua-\(name)-\(number)", title: "Segment \(number)", albumTitle: "Concert", artistName: "Band",
                    trackNumber: number, discNumber: 1, duration: 60, fileFormat: .flac,
                    filePath: "/Music/Concert/\(name).flac", sourceID: Self.sourceA, genre: "Pop", year: 2010
                )
                song.cueSheetPath = "/Music/Concert/\(name).cue"
                song.cueStartTime = Double(number - 1) * 60
                song.dateAdded = Date(timeIntervalSince1970: 1_700_000_100 + Double(number))
                return song
            }
        }
        let missing = disc("missing"), present = disc("present")
        let (library, _) = try makeLaunchedTwin("ua-late", songs: Self.fixture(prefix: "ua"), extra: missing + present)
        let selected = try (missing + present).map { try XCTUnwrap(library.storedSong(id: $0.id)) }
        let cleaned = Set(SourceManager.sidecarPathsToDelete(for: present[0]))
        let result = try await deleteSourceFiles(
            in: library, selected: selected, "late", alsoOnTheServer: [present[0].filePath], untilTried: cleaned
        )
        XCTAssertEqual(result.removed, 4)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(cleaned.isSubset(of: result.attempts))
        XCTAssertTrue(Set(SourceManager.sidecarPathsToDelete(for: missing[0])).isDisjoint(with: result.attempts))
    }

    func testWholeDiscRemovalKeepsAnotherUnicodeSpellingInTheLibrary() async throws {
        func track(_ id: String, _ name: String, _ number: Int) -> Song {
            let base = "/Music/Concert/" + name
            var song = Song(
                id: id, title: "Segment \(number)", albumTitle: "Concert", artistName: "Band",
                trackNumber: number, discNumber: 1, duration: 60, fileFormat: .flac,
                filePath: base + ".flac", sourceID: Self.sourceA, genre: "Pop", year: 2010
            )
            song.cueSheetPath = base + ".cue"
            song.cueStartTime = Double(number - 1) * 60
            return song
        }
        let a = track("a1", "Café", 1), b = track("a2", "Café", 2)
        let kept = track("b1", "Cafe\u{301}", 1)
        let separate = track("other", "Other", 1)
        let (library, _) = try makeLaunchedTwin(
            "ua-unicode", songs: Self.fixture(prefix: "ua"), extra: [a, b, kept, separate]
        )
        let keptPath = try XCTUnwrap(library.storedSong(id: kept.id)).filePath
        XCTAssertFalse(keptPath.utf8.elementsEqual(a.filePath.utf8))
        let canDelete = await CatalogSidecarDeletion.shouldDeleteSidecars(
            for: a, in: library, excludingSameFilePath: true
        )
        XCTAssertFalse(canDelete)
        let cleaned = Set(SourceManager.sidecarPathsToDelete(for: separate))
        let result = try await deleteSourceFiles(
            in: library, selected: [a, separate], "unicode", alsoOnTheServer: [a.filePath, separate.filePath],
            untilTried: cleaned
        )
        XCTAssertEqual(result.removed, 3)
        XCTAssertEqual(result.failed, 0)
        XCTAssertTrue(result.remaining.contains(kept.id))
        XCTAssertFalse(result.remaining.contains(b.id))
        XCTAssertFalse(result.attempts.contains { $0.utf8.elementsEqual(keptPath.utf8) })
        XCTAssertTrue(cleaned.isSubset(of: result.attempts))
        XCTAssertTrue(Set(SourceManager.sidecarPathsToDelete(for: kept)).isDisjoint(with: result.attempts))
    }

    /// 清重复：服务器说「本来就没有」的那几份照旧出库，旁边的歌词、封面留着；`pair.flac` 删掉了，`pair.mp3` 没确认，共用的也留着。
    func testDuplicateCleanupLeavesTheLyricsOfACopyThatWasAlreadyMissing() async throws {
        func copy(_ name: String, _ format: AudioFormat, in folder: String = "Twins") -> Song {
            var song = Song(
                id: "ua-dup-\(name)", title: "Echoes", albumTitle: "Twins", artistName: "Band", trackNumber: 1, discNumber: 1,
                duration: 60, fileFormat: format, filePath: "/Music/\(folder)/\(name)", sourceID: Self.sourceA, genre: "Pop", year: 2010
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_000_200)
            return song
        }
        let copies = [copy("missing.flac", .flac), copy("pair.flac", .flac), copy("pair.mp3", .mp3), copy("present.flac", .flac)]
        let hidden = copy("kept.mp3", .mp3)
        let shared = copy("kept.flac", .flac)
        let retained = copy("river.mp3", .mp3, in: "Études/Live")
        let alternate = copy("River.flac", .flac, in: "études/live")
        let targets = [shared, alternate] + copies
        let (library, _) = try makeLaunchedTwin(
            "ua-duplicates", songs: Self.fixture(prefix: "ua"), extra: targets + [hidden, retained]
        )
        _ = try library.removeSongsFromThisDevice([hidden], reason: .userKeptRemoteFile)
        await library.waitForCatalogMirror()
        XCTAssertTrue(library.locallyRemovedSongIDs(forSourceID: Self.sourceA).contains(hidden.id))
        let selected = try targets.map { try XCTUnwrap(library.storedSong(id: $0.id)) }
        let source = MusicSource(id: Self.sourceA, name: "A", type: .webdav)
        let store = SourcesStore(storageDirectoryURL: directory.appendingPathComponent("duplicates-sources"))
        store.add(source)
        let present = [copies[1], copies[3], shared, hidden, retained, alternate]
        let connector = ActionHoldConnector(sourceID: Self.sourceA, files: Set(present.map(\.filePath)))
        let service = DuplicateCleanupService(
            library: library,
            sourceManager: SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector }),
            sourcesStore: store
        )
        await service.cleanup(selected)?.value
        XCTAssertEqual(service.lastCompletedCount, targets.count)
        XCTAssertNotNil(library.storedSong(id: retained.id))
        let cleaned = Set(SourceManager.sidecarPathsToDelete(for: copies[3]))
        let tried = try await deletions(on: connector, until: cleaned)
        XCTAssertEqual(Set(tried), cleaned.union(targets.map(\.filePath)), "only the lyrics and cover of the copy that was deleted and shares nothing")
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
