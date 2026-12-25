import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 文件夹标成「不放进资料库」(#651)之后的播放队列:已经排着的照放,接下一批时不再要它们;从音乐源的文件页放这个文件夹时
/// 一直接到底;退出再打开,停着的那条队列原样回来。
@MainActor
final class ExcludedFolderQueueTests: XCTestCase {
    private static let sourceID = "excluded-folder-queue"
    private static let folder = "/Samples"
    private var cleanups: [() -> Void] = []

    override func setUp() async throws {
        try await super.setUp()
        SpokenWordStore.shared.updateFolderTagSources(
            [MusicSource(id: Self.sourceID, name: "NAS", type: .smb)], pruningStaleTags: false
        )
    }

    override func tearDown() async throws {
        SpokenWordStore.shared.setSpokenWordFolder(false, sourceID: Self.sourceID, path: Self.folder)
        SpokenWordStore.shared.updateFolderTagSources([], pruningStaleTags: false)
        cleanups.forEach { $0() }
        cleanups = []
        try await super.tearDown()
    }

    private func songs(_ count: Int, folder: (Int) -> String) -> [Song] {
        (0..<count).map {
            Song(id: "xq-\($0)", title: "Song \($0)", duration: 180, fileFormat: .flac,
                 filePath: "\(folder($0))/\($0).flac", sourceID: Self.sourceID)
        }
    }

    private func makePlayer(librarySongs: [Song]) async throws -> (player: AudioPlayerService, library: MusicLibrary) {
        let suite = "excluded-queue-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanups.append {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory.appendingPathComponent("library"), catalogMirroring: .automatic)
        library.addSongs(librarySongs, affectedSourceIDs: [Self.sourceID])
        await library.waitForCatalogMirror()
        XCTAssertNotNil(library.unobservedVisibleSong(id: try XCTUnwrap(librarySongs.last).id))
        let musicMemory = MusicSessionMemoryStore(defaults: defaults, url: directory.appendingPathComponent("music-memory.json"))
        addTeardownBlock { @MainActor in await musicMemory.waitForPendingPersistence() }
        let player = AudioPlayerService(
            library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")),
            musicSessionMemoryStore: musicMemory,
            queueBookmarkStore: QueueBookmarkStore(directory: directory.appendingPathComponent("bookmarks")),
            activateAudioSession: { _ in XCTFail("Queue tests must not start audio") }
        )
        return (player, library)
    }

    private func excludeTheFolder(in library: MusicLibrary) async {
        SpokenWordStore.shared.setFolderKind(.excluded, sourceID: Self.sourceID, path: Self.folder)
        library.refreshContentClassification()
        await library.waitForCatalogMirror()
    }

    private func refill(_ player: AudioPlayerService) async {
        player.refillQueueFromContinuationIfNeeded()
        await player.queueContinuationReadTask?.value
    }

    func testWhatIsQueuedKeepsPlayingAndTheNextBatchLeavesTheFolderOut() async throws {
        let catalog = songs(700) { $0.isMultiple(of: 2) ? "/Music" : Self.folder }
        let (player, library) = try await makePlayer(librarySongs: catalog)
        player.setQueue(Array(catalog.prefix(12)), startAt: 9)
        player.currentSong = catalog[9]
        player.setQueueContinuation(.init(requestedIDs: catalog.map(\.id), window: 0..<12))
        await excludeTheFolder(in: library)
        XCTAssertNil(library.unobservedVisibleSong(id: catalog[9].id))
        XCTAssertFalse(player.playsOnlyExcludedSongs)
        XCTAssertEqual(player.queue.map(\.id), catalog.prefix(12).map(\.id))
        XCTAssertEqual(player.currentSong?.id, catalog[9].id)

        await refill(player)
        XCTAssertEqual(
            player.queue.dropFirst(12).map(\.id),
            catalog.dropFirst(12).filter { !$0.filePath.hasPrefix(Self.folder + "/") }.map(\.id)
        )
    }

    func testAQueueStartedFromTheFolderItselfIsRefilledFromIt() async throws {
        let catalog = songs(700) { _ in Self.folder }
        let (player, library) = try await makePlayer(librarySongs: catalog)
        await excludeTheFolder(in: library)
        player.setQueue(Array(catalog.prefix(12)), startAt: 9)
        player.currentSong = catalog[9]
        player.setQueueContinuation(.init(requestedIDs: catalog.map(\.id), window: 0..<12))
        XCTAssertTrue(player.playsOnlyExcludedSongs)
        await refill(player)
        XCTAssertEqual(player.queueCount, 12 + QueueWindowPolicy.refillBatch)
        XCTAssertEqual(player.queuedSong(at: 12)?.id, catalog[12].id)
    }

    func testTheSavedQueueComesBackAsItWas() async throws {
        let catalog = songs(6) { $0 < 3 ? Self.folder : "/Music" }
        let (player, library) = try await makePlayer(librarySongs: catalog)
        await excludeTheFolder(in: library)
        try player.playbackSessionStore.save(.init(
            queueSongIDs: catalog.map(\.id), currentSongID: catalog[1].id, currentIndex: 1,
            currentTime: 47, duration: 180, wasPlaying: false, shuffleEnabled: false,
            shuffledIndices: [], shufflePosition: 0, repeatMode: .off, isAtTrackEnd: false
        ))
        await player.restorePlaybackSessionIfAvailable()
        XCTAssertEqual(player.queue.map(\.id), catalog.map(\.id))
        XCTAssertEqual(player.currentSong?.id, catalog[1].id)
        XCTAssertEqual(player.currentTime, 47)
    }
}
