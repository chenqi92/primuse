#if os(tvOS)
import Foundation
import ImageIO
import PrimuseKit
import SQLite3
import UIKit
import XCTest
@testable import PrimuseTV

/// 假的整库型服务器:曲目逐首给出,专辑的补充信息走完才有(Navidrome、Subsonic 就是这样)。偶数的歌有专辑。
private actor SpoolTestConnector: SongScanningConnector, ServerCatalogEnrichingConnector {
    let sourceID: String
    let count: Int
    private var activeScanID: UUID?
    init(sourceID: String = "subsonic-spool-src", count: Int) {
        self.sourceID = sourceID
        self.count = count
    }
    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { throw SourceError.fileNotFound(path) }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
    func scanSongs(from path: String) async throws -> AsyncThrowingStream<ConnectorScannedSong, Error> {
        let sourceID = self.sourceID
        let count = self.count
        return .init { continuation in
            for idx in 0..<count {
                let ref: ServerCatalogAlbumReference? = idx.isMultiple(of: 2)
                    ? .init(id: "alb-enriched", taggedArtist: nil)
                    : nil
                let song = Song(
                    id: "sp-\(idx)",
                    title: "Track \(idx)",
                    artistName: "Soloist",
                    fileFormat: .flac,
                    filePath: "/music/\(idx).flac",
                    sourceID: sourceID,
                    serverCatalogAlbum: ref
                )
                continuation.yield(.init(song: song, displayName: song.title, titleMetadataInspected: true))
            }
            continuation.finish()
        }
    }
    func beginCatalogEnrichment(scanID: UUID, revision: String?) async throws { activeScanID = scanID }
    func finishCatalogEnrichment(
        scanID: UUID,
        progress: (@Sendable (Int) async -> Void)?
    ) async throws -> ServerCatalogEnrichment? {
        guard activeScanID == scanID else { return nil }
        return .init(albums: [
            "alb-enriched": .init(
                id: "alb-enriched",
                artist: "Various Artists",
                created: Date(timeIntervalSince1970: 500),
                libraryID: "lib-1"
            )
        ])
    }
    func endCatalogEnrichment(scanID: UUID) async {
        if activeScanID == scanID { activeScanID = nil }
    }
}

private struct StaticLister: TVDirectoryLister {
    let entries: [String: [TVDirEntry]]
    func list(_ path: String) async throws -> [TVDirEntry] { entries[path] ?? [] }
}

@MainActor
final class WaveC3TVMemoryDisciplineTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WaveC3TV-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsName = "WaveC3TV.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
    }

    override func tearDown() {
        if let defaultsName { defaults?.removePersistentDomain(forName: defaultsName) }
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    private func makeFixture(
        songs: [Song],
        sources list: [MusicSource] = [MusicSource(id: "tv-c3-src", name: "Local", type: .local)]
    ) async throws -> (SourcesStore, MusicLibrary, TVStore) {
        let sources = SourcesStore(storageDirectoryURL: tempRoot)
        for src in list { try sources.addDurably(src) }
        let library = MusicLibrary(
            storageDirectory: tempRoot,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        if !songs.isEmpty {
            library.addSongs(songs, affectedSourceIDs: Set(list.map(\.id)))
            await library.waitForPendingIndex()
        }
        await library.waitForCatalogMirror()
        let store = TVStore(
            sourcesStore: sources,
            library: library,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: tempRoot.appendingPathComponent("session.json"))
        )
        return (sources, library, store)
    }

    // MARK: - TV-29: Off-main queue-around on TVStore.play(_:)

    private static func queueID(_ index: Int) -> String { String(format: "tv29-%04d", index) }

    private func makeQueueFixture(count: Int) async throws -> (library: MusicLibrary, store: TVStore) {
        let songs = (0..<count).map { idx in
            Song(
                id: Self.queueID(idx),
                title: "Song \(idx)",
                albumTitle: "Big Album",
                artistName: "Big Artist",
                trackNumber: idx + 1,
                duration: 180,
                fileFormat: .mp3,
                filePath: "/Music/\(idx).mp3",
                sourceID: "tv-c3-src"
            )
        }
        let (_, library, store) = try await makeFixture(songs: songs)
        return (library, store)
    }

    private func waitForLibraryQueue(_ store: TVStore) async throws {
        for _ in 0..<500 where store.isQueueAroundPending {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.isQueueAroundPending)
    }

    /// 点一首歌马上开播,队列随后换成整个曲库:先装一千首的窗口,窗口之后的歌接着放,一首不漏。
    func testPlaySongStartsAtOnceThenTheRestOfTheLibraryFollows() async throws {
        let count = QueueWindowPolicy.windowLimit + 620
        let (library, store) = try await makeQueueFixture(count: count)
        defer { Task { await library.stopCatalogMirror() } }
        store.play(try XCTUnwrap(store.song(Self.queueID(500))))
        XCTAssertEqual(store.queue, [Self.queueID(500)], "开播不等整库的先后列好")

        try await waitForLibraryQueue(store)
        XCTAssertEqual(store.queue.count, QueueWindowPolicy.windowLimit)
        XCTAssertEqual(store.queue[store.queueIndex], Self.queueID(500))
        XCTAssertEqual(store.queueUpNextIDs.first, Self.queueID(501), "「接下来」要跟着换")
        XCTAssertTrue(store.autoContinuationSongIDs.isEmpty, "曲库的先后还没列好时不找相似歌曲")

        // 放到窗口末尾,后面的歌接上来,直到曲库的最后一首。
        XCTAssertTrue(store.playQueueEntry(at: store.queue.count - 1))
        XCTAssertEqual(store.queue.last, Self.queueID(count - 1))
        XCTAssertEqual(store.queue[store.queueIndex + 1], Self.queueID(1_450))
    }

    func testPlaySongWithShuffleReachesEverySongOnce() async throws {
        let count = QueueWindowPolicy.windowLimit + 620
        let (library, store) = try await makeQueueFixture(count: count)
        defer { Task { await library.stopCatalogMirror() } }
        store.toggleShuffle()
        XCTAssertTrue(store.shuffleEnabled)
        store.play(try XCTUnwrap(store.song(Self.queueID(500))))
        try await waitForLibraryQueue(store)
        XCTAssertEqual(store.queue.first, Self.queueID(500))
        XCTAssertEqual(store.queue.count, QueueWindowPolicy.windowLimit)
        for _ in 0..<4 where store.queue.count < count {
            XCTAssertTrue(store.playQueueEntry(at: store.queue.count - 1))
        }
        XCTAssertEqual(store.queue.count, count)
        XCTAssertEqual(Set(store.queue), Set((0..<count).map(Self.queueID)))
    }

    /// 还在加载时按了暂停、曲库还没列好就要切歌:队列照样换成整个曲库,不留在只有一首的样子。
    func testPauseAndNextBeforeTheLibraryIsListedStillGetTheWholeQueue() async throws {
        let (library, store) = try await makeQueueFixture(count: 40)
        defer { Task { await library.stopCatalogMirror() } }
        store.play(try XCTUnwrap(store.song(Self.queueID(10))))
        store.pausePlayback()
        try await waitForLibraryQueue(store)
        XCTAssertEqual(store.queue.count, 40)
        XCTAssertEqual(store.queue[store.queueIndex], Self.queueID(10))

        store.play(try XCTUnwrap(store.song(Self.queueID(20))))
        store.next()
        try await waitForLibraryQueue(store)
        for _ in 0..<200 where store.currentSongID != Self.queueID(21) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.currentSongID, Self.queueID(21))
    }

    // MARK: - TV-30: Streaming scanner avoids retaining whole-source [Song]

    func testScannerStreamingModeOmitsResultSongsArrayWhileRecordingListedIdentities() async throws {
        let existing = Song(
            id: TVScanPipelinePolicy.songID(sourceID: "tv-c3-src", path: "/Folder/Track1.flac"),
            title: "Existing Title",
            albumTitle: "Existing Album",
            artistName: "Existing Artist",
            duration: 210,
            fileFormat: .flac,
            filePath: "/Folder/Track1.flac",
            sourceID: "tv-c3-src",
            fileSize: 4096
        )
        let (_, library, store) = try await makeFixture(songs: [existing])
        defer { Task { await library.stopCatalogMirror() } }
        let catalog = try XCTUnwrap(store.caughtUpCatalog)

        let lister = StaticLister(entries: ["/Folder": [
            TVDirEntry(name: "Track1.flac", isDir: false, size: 4096, path: "/Folder/Track1.flac"),
            TVDirEntry(name: "Track2.flac", isDir: false, size: 4096, path: "/Folder/Track2.flac"),
        ]])
        var deliveredIDs: [String] = []
        let result = await store.scanner.scan(
            source: MusicSource(id: "tv-c3-src", name: "Local", type: .local),
            lister: lister,
            dirs: ["/Folder"],
            credential: nil,
            existingSongs: [],
            existingCatalog: catalog,
            retainsResultSongs: false,
            defersMetadata: true,
            onSkeletonBatch: { batch in deliveredIDs.append(contentsOf: batch.map(\.id)) },
            onMetadataBatch: { _ in }
        )
        XCTAssertTrue(result.canCommit)
        XCTAssertTrue(result.songs.isEmpty, "Streaming mode must not hold whole-source [Song] in TVScanResult")
        XCTAssertEqual(result.listedIdentities.count, 2)
        XCTAssertEqual(Set(deliveredIDs), result.listedIdentities)
    }

    func testStreamingCatalogEnrichmentUsesDiskSpoolAndCleansUpTempFiles() async throws {
        let beforeSpools = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
                .filter { $0.hasPrefix("tv-enrichment-spool-") } ?? []
        )
        let connector = SpoolTestConnector(count: 600)
        let scanner = TVSourceScanner()
        var latestByID: [String: Song] = [:]
        var deliveryCount = 0
        try await scanner.collectCatalogStreaming(from: connector) { song in
            deliveryCount += 1
            latestByID[song.id] = song
        }

        XCTAssertEqual(latestByID.count, 600)
        // 600 initial streaming deliveries + 300 enriched deliveries for album-tagged tracks.
        XCTAssertEqual(deliveryCount, 900)
        XCTAssertEqual(latestByID["sp-0"]?.albumArtistName, "Various Artists")
        XCTAssertEqual(latestByID["sp-0"]?.serverAlbumDateAdded, Date(timeIntervalSince1970: 500))
        XCTAssertEqual(latestByID["sp-0"]?.serverLibraryID, "lib-1")
        XCTAssertNil(latestByID["sp-1"]?.albumArtistName)

        let afterSpools = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
                .filter { $0.hasPrefix("tv-enrichment-spool-") } ?? []
        )
        XCTAssertEqual(afterSpools.subtracting(beforeSpools), [], "Temporary enrichment spool file must be removed after scan")
    }

    // MARK: - 整趟扫描:读库、写库与最后那行 SQL 都是真的

    /// 曲目多于一批时前几批早就写进曲库了,专辑的补充信息(专辑艺人、添加日期、服务端的库)走完才有:第一次扫描就要写进去,
    /// 不能等下一次;重扫一遍没有变化,也不能把它冲掉。
    func testFirstServerScanKeepsTheAlbumDetailsThatArriveLast() async throws {
        let server = MusicSource(id: "tv-c3-server", name: "Server", type: .navidrome, host: "music.invalid")
        let count = TVScanPipelinePolicy.publicationBatchSize * 2 + 30
        defaults.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        let (_, library, store) = try await makeFixture(songs: [], sources: [server])
        defer { Task { await library.stopCatalogMirror() } }
        store.scanner.makeServerCatalogConnector = { source, _ in SpoolTestConnector(sourceID: source.id, count: count) }

        for pass in ["first scan", "scanned again"] {
            let started = await store.runScan(source: server, lister: StaticLister(entries: [:]), dirs: ["/"])
            XCTAssertTrue(started, pass)
            XCTAssertEqual(store.scanner.phase, .done, pass)
            await library.waitForCatalogMirror()
            let catalog = try XCTUnwrap(store.caughtUpCatalog)
            XCTAssertEqual(try catalog.songCount(.source(server.id)), count, pass)
            let rows = try catalog.songs(ids: ["sp-0", "sp-\(count - 2)", "sp-1"])
            XCTAssertEqual(rows.map(\.albumArtistName), ["Various Artists", "Various Artists", nil], pass)
            XCTAssertEqual(rows.map(\.serverLibraryID), ["lib-1", "lib-1", nil], pass)
            XCTAssertEqual(rows.first?.serverAlbumDateAdded, Date(timeIntervalSince1970: 500), pass)
        }
    }

    /// 扫描要对照的行读不出来:停在这里,不当成库里没有这首歌 —— 否则手动改过的资料会被新扫的一行冲掉。
    func testScanStopsWhenAStoredRowCannotBeRead() async throws {
        let files = MusicSource(id: "tv-c3-files", name: "Files", type: .webdav)
        let path = "/Music/Track.mp3"
        var stored = Song(id: TVScanPipelinePolicy.songID(sourceID: files.id, path: path), title: "Named by hand",
                          fileFormat: .mp3, filePath: path, sourceID: files.id, fileSize: 4096)
        stored.userMetadataEditedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let (_, library, store) = try await makeFixture(songs: [stored], sources: [files])
        defer { Task { await library.stopCatalogMirror() } }
        let catalog = try XCTUnwrap(store.caughtUpCatalog)
        try execute("UPDATE song SET fileFormat = 'not-a-format'", at: catalog.path)

        let lister = StaticLister(entries: ["/Music": [TVDirEntry(name: "Track.mp3", isDir: false, size: 8192, path: path)]])
        var delivered: [Song] = []
        let result = await store.scanner.scan(
            source: files, lister: lister, dirs: ["/Music"], credential: nil, existingSongs: [], existingCatalog: catalog,
            retainsResultSongs: false, defersMetadata: true, onSkeletonBatch: { delivered += $0 }, onMetadataBatch: { _ in }
        )
        XCTAssertFalse(result.canCommit)
        XCTAssertFalse(result.canPrune)
        XCTAssertTrue(delivered.isEmpty)
    }

    /// 以前扫进来、落在系统文件夹里的歌还留着(那一层不再走),NFS 编过码的路径也认得。
    func testSongsInsideSystemFoldersStayListed() async throws {
        for type in [MusicSourceType.webdav, .nfs] {
            let source = MusicSource(id: "tv-c3-system-\(type.rawValue)", name: "NAS", type: type)
            func path(_ relative: String) -> String {
                type == .nfs ? TVNFSPathPolicy.selectionPath(export: "/volume1", relative: relative) : relative
            }
            func song(_ id: String, _ relative: String) -> Song {
                Song(id: id, title: id, fileFormat: .mp3, filePath: path(relative), sourceID: source.id, fileSize: 4096)
            }
            let (_, library, store) = try await makeFixture(
                songs: [song("in-system-folder", "/Music/@eaDir/old.mp3"), song("deleted-on-server", "/Music/gone.mp3")],
                sources: [source]
            )
            defer { Task { await library.stopCatalogMirror() } }
            let result = await store.scanner.scan(
                source: source,
                lister: StaticLister(entries: [path("/Music"): [
                    TVDirEntry(name: "@eaDir", isDir: true, size: 0, path: path("/Music/@eaDir")),
                    TVDirEntry(name: "Track.mp3", isDir: false, size: 4096, path: path("/Music/Track.mp3")),
                ]]),
                dirs: [path("/Music")], credential: nil, existingSongs: [], existingCatalog: try XCTUnwrap(store.caughtUpCatalog),
                retainsResultSongs: false, defersMetadata: true, onSkeletonBatch: { _ in }, onMetadataBatch: { _ in }
            )
            XCTAssertTrue(result.canPrune, "\(type)")
            XCTAssertTrue(result.listedIdentities.contains("in-system-folder"), "\(type)")
            XCTAssertFalse(result.listedIdentities.contains("deleted-on-server"), "\(type)")
            XCTAssertEqual(result.listedIdentities.count, 2, "\(type)")
        }
    }

    /// 服务器曲库扫到一半取消:已经收到、还没交进曲库的那一批照样交出去,不白扫。
    func testRowsAlreadyReceivedAreDeliveredWhenTheServerScanIsCancelled() async throws {
        let batchSize = TVScanPipelinePolicy.publicationBatchSize
        let server = MusicSource(id: "tv-c3-server", name: "Server", type: .navidrome, host: "music.invalid")
        let scanner = TVSourceScanner()
        scanner.makeServerCatalogConnector = { source, _ in SpoolTestConnector(sourceID: source.id, count: batchSize * 3) }
        var attempts = 0
        var delivered = Set<String>()
        let result = await scanner.scan(
            source: server, lister: StaticLister(entries: [:]), dirs: ["/"], credential: nil, existingSongs: [],
            retainsResultSongs: false,
            onSkeletonBatch: { batch in
                attempts += 1
                if attempts == 2 { throw CancellationError() }
                delivered.formUnion(batch.map(\.id))
            },
            onMetadataBatch: { _ in }
        )
        XCTAssertEqual(result.completion, .cancelled)
        XCTAssertEqual(delivered, Set((0..<batchSize * 2).map { "sp-\($0)" }))
    }

    /// 改了服务器地址:旧服务器的歌、断点和检查记录清掉,「服务端删掉的歌立即移除」是用户给这个源的选择,留着。
    func testChangingTheServerKeepsTheRemovalChoice() async throws {
        var files = MusicSource(id: "tv-c3-files", name: "Files", type: .webdav, host: "old.invalid", authType: .none)
        defaults.set(false, forKey: CloudSyncChannel.masterDefaultsKey)
        defaults.set([files.id], forKey: TVStore.immediateCatalogRemovalKey)
        let (sources, library, store) = try await makeFixture(
            songs: [Song(id: "old", title: "Old", fileFormat: .mp3, filePath: "/old.mp3", sourceID: files.id)], sources: [files]
        )
        defer { Task { await library.stopCatalogMirror() } }
        let checkpoints = tempRoot.appendingPathComponent("scan-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: checkpoints, withIntermediateDirectories: true)
        let checkpoint = checkpoints.appendingPathComponent(TVScanPipelinePolicy.hash32(files.id) + ".json")
        try Data("{}".utf8).write(to: checkpoint)
        XCTAssertEqual(store.immediateCatalogRemovalSourceIDs, [files.id])

        files.host = "new.invalid"
        XCTAssertTrue(store.updateSource(files, password: nil))
        await library.waitForPendingIndex()
        for _ in 0..<300 where FileManager.default.fileExists(atPath: checkpoint.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoint.path), "the old server's checkpoint is gone")
        XCTAssertEqual(store.immediateCatalogRemovalSourceIDs, [files.id])
        XCTAssertEqual(sources.source(id: files.id)?.host, "new.invalid")
    }

    private func execute(_ sql: String, at path: String) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        sqlite3_busy_timeout(database, 5_000)
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(database)))
    }

    // MARK: - TV-31: Off-main SQLite cloud folder topology migration & pruning

    func testCloudFolderTopologyStoreMigratesLegacyJSONAndPrunesDeletedSources() async throws {
        let legacyFileParents: [String: [String: String]] = ["cloud-1": ["f1": "d1"], "dead-src": ["f2": "d2"]]
        let legacyDirParents: [String: [String: String]] = ["cloud-1": ["d1": "root"]]
        let legacyNames: [String: [String: String]] = ["cloud-1": ["d1": "Audiobook One"]]
        let fileURL = tempRoot.appendingPathComponent("album-artist-folders.json")
        let dirURL = tempRoot.appendingPathComponent("folder-directory-parents.json")
        let nameURL = tempRoot.appendingPathComponent("folder-item-names.json")
        try JSONEncoder().encode(legacyFileParents).write(to: fileURL)
        try JSONEncoder().encode(legacyDirParents).write(to: dirURL)
        try JSONEncoder().encode(legacyNames).write(to: nameURL)

        let topologyStore = TVCloudFolderTopologyStore(directoryURL: tempRoot)
        // 源列表没读全(nil)时谁的目录也不清。
        let everything = try await topologyStore.hydrate(liveSourceIDs: nil, rootNames: [:])
        XCTAssertEqual(everything.map { Set($0.spokenWordTopologies.keys) }, ["cloud-1", "dead-src"])
        let read = try await topologyStore.hydrate(liveSourceIDs: ["cloud-1"], rootNames: [:])
        let hydrated = try XCTUnwrap(read)
        XCTAssertTrue(hydrated.hasEntries)
        XCTAssertEqual(hydrated.spokenWordTopologies["cloud-1"]?.fileParents, ["f1": "d1"])
        XCTAssertNil(hydrated.spokenWordTopologies["dead-src"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "Legacy JSON removed after SQLite migration")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nameURL.path))

        let removal = try await topologyStore.removeSources(["cloud-1"], rootNames: [:])
        let afterRemoval = try XCTUnwrap(removal)
        XCTAssertFalse(afterRemoval.hasEntries)
        XCTAssertTrue(afterRemoval.spokenWordTopologies.isEmpty)

        // When the last cloud source is pruned during startup hydrate, TVStore must still
        // push the empty AlbumArtistFolderIndex into MusicLibrary so stale mirror rows are cleared.
        let pruneRoot = tempRoot.appendingPathComponent("prune-last-source", isDirectory: true)
        try FileManager.default.createDirectory(at: pruneRoot, withIntermediateDirectories: true)
        let staleFileURL = pruneRoot.appendingPathComponent("album-artist-folders.json")
        try JSONEncoder().encode(["pruned-cloud": ["f9": "d9"]]).write(to: staleFileURL)
        let pruneSources = SourcesStore(storageDirectoryURL: pruneRoot)
        let pruneLibrary = MusicLibrary(
            storageDirectory: pruneRoot,
            artistNameConfiguration: .defaultValue,
            deferredMaintenanceAllowed: { true },
            catalogMirroring: .enabled(startDelay: .zero)
        )
        defer { Task { await pruneLibrary.stopCatalogMirror() } }
        await pruneLibrary.waitForPendingIndex()
        await pruneLibrary.waitForCatalogMirror()
        let pruneStore = TVStore(
            sourcesStore: pruneSources,
            library: pruneLibrary,
            defaults: defaults,
            sessionStore: PlaybackSessionStore(url: pruneRoot.appendingPathComponent("session.json"))
        )
        pruneLibrary.updateAlbumArtistFolders(AlbumArtistFolderIndex(parentsBySource: ["pruned-cloud": ["f9": "d9"]]))
        XCTAssertEqual(pruneLibrary.receivedAlbumArtistFolders?.parentsBySource["pruned-cloud"], ["f9": "d9"])
        await pruneStore.hydrateCloudFolderTopologies()
        XCTAssertEqual(pruneLibrary.receivedAlbumArtistFolders, .empty)
    }

    /// 记着目录的库坏了、读不出:不能当成「没有目录」交出去(专辑艺人会按没有目录整个重分一遍),手上的那份照用。
    /// 坏文件删掉,下次扫完重新记。
    func testDamagedFolderNamesAreNotPublishedAsEmpty() async throws {
        let database = tempRoot.appendingPathComponent("tv-folder-topology.sqlite")
        try Data(repeating: 0x41, count: 4_096).write(to: database)
        let topologyStore = TVCloudFolderTopologyStore(directoryURL: tempRoot)
        do {
            _ = try await topologyStore.hydrate(liveSourceIDs: ["cloud-1"], rootNames: [:])
            XCTFail("a damaged file is not an empty list of folders")
        } catch {
            XCTAssertEqual((error as? TVFolderTopologyUnreadable)?.isDamaged, true)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        let nothingRecorded = try await topologyStore.hydrate(liveSourceIDs: ["cloud-1"], rootNames: [:])
        XCTAssertNil(nothingRecorded)

        let (_, library, store) = try await makeFixture(songs: [])
        defer { Task { await library.stopCatalogMirror() } }
        library.updateAlbumArtistFolders(AlbumArtistFolderIndex(parentsBySource: ["cloud-1": ["f1": "d1"]]))
        try Data(repeating: 0x41, count: 4_096).write(to: database)
        await store.hydrateCloudFolderTopologies()
        XCTAssertEqual(library.receivedAlbumArtistFolders?.parentsBySource["cloud-1"], ["f1": "d1"])
    }

    // MARK: - TV-37: Palette scope parity between read (hasCachedPalette) and write (accept)

    func testArtworkViewPaletteScopeConsistency() {
        // Album card (coverKey present, requestedSongID nil): album-scoped even when a fallback songID is resolved.
        XCTAssertFalse(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: nil, resolvedSongID: "song-1", override: .automatic
        ))
        // Song-scoped caller passing both album coverKey and songID without album override: song-scoped.
        XCTAssertTrue(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: .automatic
        ))
        XCTAssertTrue(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: nil
        ))
        // Song-scoped caller with explicit album override (.uploaded / .selectedSong): album-scoped.
        XCTAssertFalse(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: .uploaded("up-1")
        ))
        XCTAssertFalse(TVArtworkView.isSongScopedPalette(
            coverKey: "album-1", requestedSongID: "song-1", resolvedSongID: "song-1", override: .selectedSong("song-2")
        ))
        // Pure song view without album coverKey: song-scoped.
        XCTAssertTrue(TVArtworkView.isSongScopedPalette(
            coverKey: "", requestedSongID: nil, resolvedSongID: "song-1", override: nil
        ))
    }

    // MARK: - TV-33: Bounded LRU TVMetadataInspectionStore with disk sidecar & source pruning

    func testMetadataInspectionStoreBoundsResidentMemoryPrunesSourcesAndReleasesCaches() async throws {
        let storeURL = tempRoot.appendingPathComponent("inspections.json")
        let store = TVMetadataInspectionStore(url: storeURL, flushDelay: .seconds(600), maxResidentEntries: 24)
        let songsA = (0..<60).map { idx in
            Song(id: "a-\(idx)", title: "Track A \(idx)", artistName: "Artist", duration: 180,
                 fileFormat: .mp3, filePath: "/A/\(idx).mp3", sourceID: "src-a")
        }
        let songsB = (0..<10).map { idx in
            Song(id: "b-\(idx)", title: "Track B \(idx)", artistName: "Artist", duration: 180,
                 fileFormat: .mp3, filePath: "/B/\(idx).mp3", sourceID: "src-b")
        }
        for song in songsA + songsB {
            await store.record(song, complete: true)
        }
        await store.flush()
        let residentCount = await store.residentEntryCount
        XCTAssertLessThanOrEqual(residentCount, 24, "Resident cache must enforce LRU cap")

        // Evicted entries remain readable via the SQLite sidecar index.
        let firstCurrent = await store.isCurrent(songsA[0])
        let lastCurrent = await store.isCurrent(songsB[9])
        XCTAssertTrue(firstCurrent)
        XCTAssertTrue(lastCurrent)

        // Source removal prunes entries from memory and disk.
        await store.removeEntries(forSourceIDs: ["src-a"])
        let removedCurrent = await store.isCurrent(songsA[0])
        let keptCurrent = await store.isCurrent(songsB[0])
        XCTAssertFalse(removedCurrent)
        XCTAssertTrue(keptCurrent)

        // Memory pressure releases all resident entries.
        await store.releaseMemoryCaches()
        let afterRelease = await store.residentEntryCount
        XCTAssertEqual(afterRelease, 0)
    }

    // MARK: - TV-34 & TV-38: Memory pressure trim and source artifact cleanup

    func testMemoryPressureTrimClearsRebuildableCachesAndSourceCleanupDeletesCheckpoints() async throws {
        let song = Song(
            id: "c3-clean-1", title: "Track", albumTitle: "Alb", artistName: "Art",
            duration: 180, fileFormat: .mp3, filePath: "/Music/1.mp3", sourceID: "tv-c3-src"
        )
        let (_, library, store) = try await makeFixture(songs: [song])
        defer { Task { await library.stopCatalogMirror() } }

        // Populate rebuildable caches
        store.likedAlbumsCache = (1, 1, [Album(id: "a1", title: "A1")])
        store.recentlyAddedAlbumIDsCache = (false, ["a1"])
        store.musicVideoBrowse.songIDsCache = (1, ["mv-1"])
        store.releaseRebuildableCachesForMemoryPressure(keepingActivePlayback: false)
        XCTAssertNil(store.likedAlbumsCache)
        XCTAssertNil(store.recentlyAddedAlbumIDsCache)
        XCTAssertNil(store.musicVideoBrowse.songIDsCache)

        // Create scan checkpoints + deletion hold + auth failure and verify cleanupSourceState removes them
        let cpDir = tempRoot.appendingPathComponent("scan-checkpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: cpDir, withIntermediateDirectories: true)
        let hash = TVScanPipelinePolicy.hash32("tv-c3-src")
        let cpFile = cpDir.appendingPathComponent(hash + ".json")
        let missingFile = cpDir.appendingPathComponent(hash + "-missing.json")
        try Data("{}".utf8).write(to: cpFile)
        try Data("{}".utf8).write(to: missingFile)
        store.sourceAuthenticationFailures.insert("tv-c3-src")
        store.setCatalogDeletionHold(TVCatalogDeletionHold(songCount: 3, remainingScans: 1), for: "tv-c3-src")

        store.cleanupSourceState(sourceIDs: ["tv-c3-src"], removesPersistedArtifacts: true)
        XCTAssertFalse(store.sourceAuthenticationFailures.contains("tv-c3-src"))
        XCTAssertNil(store.catalogDeletionHolds["tv-c3-src"])
        for _ in 0..<100 where FileManager.default.fileExists(atPath: missingFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cpFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingFile.path))
    }

    // MARK: - TV-36: Untruncated folderMarkAlbumPlan past 5,000 rows

    func testFolderMarkAlbumPlanCoversAlbumsPast5000Rows() async throws {
        let total = LibraryScale.maxMaterializedRows + 40
        let songs = (0..<total).map { idx -> Song in
            let alb = idx / 10
            var song = Song(
                id: "tv36-\(idx)", title: "Track \(idx)", albumTitle: "Album \(alb)", artistName: "Artist",
                trackNumber: idx % 10 + 1, duration: 120, fileFormat: .flac,
                filePath: "/Music/Album-\(alb)/\(idx).flac", sourceID: "tv-c3-src"
            )
            song.albumID = "alb-\(alb)"
            return song
        }
        let (_, library, store) = try await makeFixture(songs: songs)
        defer { Task { await library.stopCatalogMirror() } }
        let maybePlan = await store.folderMarkAlbumPlan(sourceID: "tv-c3-src")
        let plan = try XCTUnwrap(maybePlan)
        let expectedFolder = "/Music/Album-\((total - 1) / 10)"
        XCTAssertEqual(plan.folders.count, total / 10, "All albums across 5,040 rows must be present without 5,000-row truncation")
        let lastAlbumEntry = try XCTUnwrap(plan.folders.first { $0.value == expectedFolder })
        let maybeAlbumSongs = await store.folderMarkSongsForAlbum(
            sourceID: "tv-c3-src",
            rowids: plan.rowidsByAlbum[lastAlbumEntry.key] ?? [],
            pendingSongs: plan.pendingSongsByAlbum[lastAlbumEntry.key] ?? []
        )
        let albumSongs = try XCTUnwrap(maybeAlbumSongs)
        XCTAssertEqual(albumSongs.count, 10)
    }

    // MARK: - TV-39: Off-main rating playlists, MV IDs & no sync recommendation fallback

    func testOffMainRatingPlaylistsAndRecommendationReturnsEmptyWhenCatalogUnreadable() async throws {
        let songs = (0..<4).map { idx in
            Song(
                id: "tv39-\(idx)", title: "Song \(idx)", albumTitle: "Alb", artistName: "Art",
                trackNumber: idx + 1, duration: 180, fileFormat: .flac,
                filePath: "/Music/\(idx).flac", sourceID: "tv-c3-src"
            )
        }
        let (_, library, store) = try await makeFixture(songs: songs)
        defer { Task { await library.stopCatalogMirror() } }
        library.updateLibraryReview(for: .song("tv39-0"), rating: 5, comment: "")
        library.updateLibraryReview(for: .song("tv39-1"), rating: 4, comment: "")
        await store.prepareRatingPlaylists()
        XCTAssertEqual(store.ratingPlaylists.map(\.count), [1, 2, 2])

        // When catalog mirror is unreadable, recommendations return [] instead of running a sync main-thread scan.
        library.catalogHost?.mirror.holdUnreadableForTesting(true)
        TVRecommendationCandidatesCache.shared.clear()
        let empty = await store.recommendationCandidates(limit: 8)
        library.catalogHost?.mirror.holdUnreadableForTesting(false)
        XCTAssertTrue(empty.isEmpty)
    }

    // MARK: - TV-60: Top Shelf strict ImageIO downsampling & zero raw passthrough

    func testTopShelfDownsamplingBoundsOversizedImageAndRejectsCorruptData() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let big = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 2400), format: format).image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 2400))
        }
        let pngData = try XCTUnwrap(big.pngData())

        let downsampled = try XCTUnwrap(TopShelfPublisher.downsampledTopShelfJPEG(pngData))
        let src = try XCTUnwrap(CGImageSourceCreateWithData(downsampled as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let width = try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(max(width, height), 1_216)

        let logoJPEG = try XCTUnwrap(TopShelfPublisher.radioLogoCover(pngData))
        let logoSrc = try XCTUnwrap(CGImageSourceCreateWithData(logoJPEG as CFData, nil))
        let logoProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(logoSrc, 0, nil) as? [CFString: Any])
        XCTAssertLessThanOrEqual(try XCTUnwrap(logoProps[kCGImagePropertyPixelWidth] as? Int), 1_216)

        // Corrupt bytes must return nil (never raw un-downsampled pass-through).
        XCTAssertNil(TopShelfPublisher.downsampledTopShelfJPEG(Data("corrupt-image-bytes".utf8)))
        XCTAssertNil(TopShelfPublisher.downsampledTopShelfJPEG(Data()))
        XCTAssertNil(TopShelfPublisher.radioLogoCover(Data("corrupt-logo-bytes".utf8)))
    }

    // MARK: - Folder index fallback without whole-library materialization

    func testMakeFolderIndexFallsBackToSourceSkeletonWhenCatalogIsUnreadableOrFails() async throws {
        var active = MusicSource(id: "tv-folder-active", name: "Active NAS", type: .smb, host: "nas.invalid")
        active.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: .smb)
        var removedHere = MusicSource(id: "tv-folder-removed", name: "Removed NAS", type: .smb, host: "nas2.invalid")
        removedHere.extraConfig = MusicSource.encodeScannedDirectories(["/Hidden"], into: nil, type: .smb)
        let unsupported = MusicSource(id: "tv-folder-unsupported", name: "Apple Music Library", type: .appleMusicLibrary)
        defaults.set([removedHere.id], forKey: "tv.removedSourceIDs")

        let songs = [
            Song(
                id: "tv-folder-1", title: "Track 1", albumTitle: "Alb", artistName: "Art",
                trackNumber: 1, duration: 180, fileFormat: .flac,
                filePath: "/Music/Album/01.flac", sourceID: active.id
            ),
            Song(
                id: "tv-folder-2", title: "Track 2", albumTitle: "Alb", artistName: "Art",
                trackNumber: 2, duration: 180, fileFormat: .flac,
                filePath: "/Music/Album/02.flac", sourceID: active.id
            ),
        ]
        let (_, library, store) = try await makeFixture(songs: songs, sources: [active, removedHere, unsupported])
        defer {
            library.catalogHost?.mirror.holdUnreadableForTesting(false)
            Task { await library.stopCatalogMirror() }
        }

        let readable = await store.makeFolderIndex()
        XCTAssertEqual(readable.sourceNodes.map(\.id.sourceID), [active.id])
        let readableSource = try XCTUnwrap(readable.sourceNodes.first)
        XCTAssertEqual(readableSource.descendantSongCount, 2)
        let readableRoot = try XCTUnwrap(readable.children(of: readableSource.id).first)
        XCTAssertEqual(readable.children(of: readableRoot.id).map(\.displayName), ["Album"])

        // Catalog unreadable: falls back to source + scan-root skeleton with zero songs.
        library.catalogHost?.mirror.holdUnreadableForTesting(true)
        for _ in 0..<200 where library.readableCatalogReader != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(library.readableCatalogReader)

        let unreadableFallback = await store.makeFolderIndex()
        XCTAssertEqual(unreadableFallback.sourceNodes.map(\.id.sourceID), [active.id])
        let fallbackSource = try XCTUnwrap(unreadableFallback.sourceNodes.first)
        XCTAssertEqual(fallbackSource.descendantSongCount, 0)
        let fallbackRoot = try XCTUnwrap(unreadableFallback.children(of: fallbackSource.id).first)
        XCTAssertEqual(fallbackRoot.kind, .scanRoot)
        XCTAssertEqual(fallbackRoot.descendantSongCount, 0)
        XCTAssertTrue(unreadableFallback.children(of: fallbackRoot.id).isEmpty)
        // 页面上已经列出来的那份接着用:文件夹和歌数都还在,也不会从打开的文件夹里退出来。
        let kept = await store.makeFolderIndex(keeping: readable)
        XCTAssertEqual(kept.sourceNodes.first?.descendantSongCount, 2)
        let openFolder = try XCTUnwrap(readable.children(of: readableRoot.id).first)
        XCTAssertNotNil(kept.node(withID: openFolder.id))

        // Catalog becomes readable again: songs return cleanly.
        library.catalogHost?.mirror.holdUnreadableForTesting(false)
        for _ in 0..<200 where library.readableCatalogReader == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(library.readableCatalogReader)

        let recovered = await store.makeFolderIndex()
        XCTAssertEqual(recovered.sourceNodes.first?.descendantSongCount, 2)

        // Catalog reader present, but SQLite read fails: catches and returns source skeleton.
        let catalog = try XCTUnwrap(store.caughtUpCatalog)
        try execute("DROP TABLE song", at: catalog.path)
        let failedReadFallback = await store.makeFolderIndex()
        XCTAssertEqual(failedReadFallback.sourceNodes.map(\.id.sourceID), [active.id])
        XCTAssertEqual(failedReadFallback.sourceNodes.first?.descendantSongCount, 0)
        let keptAfterFailure = await store.makeFolderIndex(keeping: recovered)
        XCTAssertEqual(keptAfterFailure.sourceNodes.first?.descendantSongCount, 2)
    }
}
#endif
