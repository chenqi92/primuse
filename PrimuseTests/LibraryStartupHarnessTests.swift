import CryptoKit
import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

@MainActor
final class LibraryStartupHarnessTests: XCTestCase {

    func testUnchangedMirrorSkipsRematchingButNewSongsStillResolve() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PendingMatch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MusicLibrary(storageDirectory: directory)
        let sourceID = UUID().uuidString
        let playlistID = ServerPlaylistIdentity.playlistID(sourceID: sourceID, serverPlaylistID: "mirror")
        let entry = PlaylistPendingEntry(title: "Orbit Window", artists: ["Paper Satellites"], duration: 180,
                                         origin: "jellyfin", externalID: "target", serverSourceID: sourceID)
        library.addSongs([Song(id: "existing", title: "Quiet Compass", fileFormat: .flac,
                               filePath: "/items/existing.flac", sourceID: sourceID)])
        await library.waitForPendingIndex()
        library.ensurePlaylist(id: playlistID, name: "Mirror")
        library.replaceMirrorPlaylistSongs(playlistID: playlistID, songIDs: [entry.id],
                                           coverArtPath: nil, pendingEntries: [entry])
        await library.waitForPendingPlaylistResolution()
        let passes = library.playlistPendingMatchPassCount
        XCTAssertEqual(passes, 1)
        XCTAssertNotNil(library.pendingEntry(id: entry.id))

        for _ in 0..<3 {
            library.replaceMirrorPlaylistSongs(playlistID: playlistID, songIDs: [entry.id],
                                               coverArtPath: nil, pendingEntries: [entry])
        }
        await library.waitForPendingPlaylistResolution()
        XCTAssertEqual(library.playlistPendingMatchPassCount, passes)

        library.addSongs([Song(id: "arrived", title: entry.title, fileFormat: .flac,
                               filePath: "/items/target.flac", sourceID: sourceID)])
        await library.waitForPendingIndex()
        await library.waitForPendingPlaylistResolution()
        XCTAssertGreaterThan(library.playlistPendingMatchPassCount, passes)
        XCTAssertEqual(library.songIDs(forPlaylist: playlistID), ["arrived"])
        XCTAssertNil(library.pendingEntry(id: entry.id))
        await Self.drainLaunchCacheWrites(library)
    }

    func testInteractionWindowsHoldBackgroundWorkUntilTheyEndWithinTheMaximumHold() async {
        let monitor = UserScrollActivityMonitor.shared
        monitor.recordInteraction(lasting: 0.4)
        var startedAt = Date()
        await monitor.waitUntilSettled(maximumHold: 10)
        var waited = Date().timeIntervalSince(startedAt)
        XCTAssertGreaterThanOrEqual(waited, 1.2)
        XCTAssertLessThan(waited, 5)

        monitor.recordInteraction(lasting: 1.5)
        monitor.recordInteraction()
        startedAt = Date()
        await monitor.waitUntilSettled(maximumHold: 10)
        waited = Date().timeIntervalSince(startedAt)
        XCTAssertGreaterThanOrEqual(waited, 2.3)

        // The hold runs out halfway through a transition: let that transition finish, but not the quiet second after it.
        monitor.recordInteraction(lasting: 1)
        startedAt = Date()
        await monitor.waitUntilSettled(maximumHold: 0.5)
        waited = Date().timeIntervalSince(startedAt)
        XCTAssertGreaterThanOrEqual(waited, 0.95)
        XCTAssertLessThan(waited, 1.9)
        await monitor.waitUntilSettled(maximumHold: 5)
    }

    private final class PlayerRefreshFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: FileManager.SearchPathDirectory,
                           in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
    }

    private struct SequentialPlaylists: ServerPlaylistConnector {
        let sourceID: String
        let beforeSecondRequest: @MainActor @Sendable () -> Void

        func connect() async throws {}
        func disconnect() async {}
        func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
        func localURL(for path: String) async throws -> URL { throw URLError(.unsupportedURL) }
        func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { throw URLError(.unsupportedURL) }
        func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { throw URLError(.unsupportedURL) }
        func fetchServerPlaylists() async throws -> ServerPlaylistSnapshot {
            try await fetchServerPlaylists(progress: { _ in })
        }
        func fetchServerPlaylists(progress: @escaping ServerPlaylistProgress) async throws -> ServerPlaylistSnapshot {
            let first = ServerPlaylist(id: "first", name: "First", trackIDs: [])
            await UserScrollActivityMonitor.shared.recordInteraction()
            await progress(first)
            await beforeSecondRequest()
            let second = ServerPlaylist(id: "second", name: "Second", trackIDs: [])
            await progress(second)
            return ServerPlaylistSnapshot(playlists: [first, second])
        }
    }

    func testOnlyAutomaticMirrorRefreshWaitsBetweenPlaylistRequests() async throws {
        let directory = try Self.makeStorageDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = makePlaylistFixtureLibrary(at: directory)
        await library.waitForPendingIndex()
        let source = MusicSource(id: UUID().uuidString, name: "Mirror", type: .navidrome, host: "https://fixture.invalid")
        for automatic in [true, false] {
            var settled: Bool?
            let connector = SequentialPlaylists(sourceID: source.id) {
                let now = Date()
                settled = LibraryPublishTimingPolicy.isSettled(UserScrollActivityMonitor.shared.activity(now: now), now: now)
            }
            let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
            let result = await ServerPlaylistSyncService.sync(
                source: source, sourceManager: manager, library: library, automaticRefresh: automatic
            )
            XCTAssertEqual(settled, automatic)
            XCTAssertEqual(result.syncedPlaylistCount, 2)
        }
        await Self.drainLaunchCacheWrites(library)
    }

    func testMirrorRefreshWaitsOutInteractionWindowsWithoutBeingCancelled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PlayerMirror-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        var configuration = MusicSource(id: UUID().uuidString, name: "Mirror fixture", type: .navidrome,
                                        host: "https://fixture.invalid")
        configuration.songCount = 1
        let source = configuration
        let connector = LocalFileSource(sourceID: source.id, basePath: root)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        let scanner = ScanService(fileManager: PlayerRefreshFileManager(root: root.appendingPathComponent("Scan")),
                                  connectorProvider: { _ in connector })
        var attempts = 0
        var completedFence: Bool?
        let coordinator = ServerMirrorRefreshCoordinator(
            sourcesStore: store, sourceManager: manager, library: library, scanService: scanner,
            launchDelay: .zero
        ) { _, fence, _ in
            attempts += 1
            completedFence = fence()
        }
        UserScrollActivityMonitor.shared.recordInteraction(lasting: 0.5)
        let startedAt = Date()
        coordinator.startColdLaunchRefresh()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(attempts, 0)
        for _ in 0..<400 where completedFence == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(completedFence, true)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), 1.3)
        coordinator.applicationDidBecomeActive()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 1)
        await Self.drainLaunchCacheWrites(library)
    }

    /// 上次没做完的扫描收尾在启动时接着做,里面已经有歌单、收藏和电台:启动那一轮镜像刷新不再为同一个源重做一遍,
    /// 做完之后也按冷却算。收尾失败了、或者这个源没有收尾,镜像刷新照旧。
    func testMirrorRefreshLeavesSourcesToTheirPostScanMaintenance() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PostScanMirror-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = ["resumed", "failing", "plain"].map { name in
            var source = MusicSource(id: "\(name)-\(UUID().uuidString)", name: name, type: .navidrome,
                                     host: "https://fixture.invalid")
            source.songCount = 1
            return source
        }
        let connector = LocalFileSource(sourceID: sources[0].id, basePath: root)
        let manager = SourceManager(sourcesProvider: { sources }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        for source in sources { store.add(source) }
        let scanner = ScanService(fileManager: PlayerRefreshFileManager(root: root.appendingPathComponent("Scan")),
                                  connectorProvider: { _ in connector })
        let queue = scanner.postScanMaintenance
        defer { for source in sources { queue.discard(sourceID: source.id) } }
        struct Refused: Error {}
        queue.enqueue(sourceID: sources[1].id) { throw Refused() }
        for _ in 0..<400 where queue.isUnderway(sourceID: sources[1].id) { try await Task.sleep(for: .milliseconds(10)) }
        let (gate, open) = AsyncStream<Void>.makeStream()
        queue.enqueue(sourceID: sources[0].id) { for await _ in gate { break } }

        var refreshed: [String] = []
        let coordinator = ServerMirrorRefreshCoordinator(
            sourcesStore: store, sourceManager: manager, library: library, scanService: scanner, launchDelay: .zero
        ) { source, _, _ in refreshed.append(source.name) }
        coordinator.startColdLaunchRefresh()
        for _ in 0..<400 where refreshed.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Set(refreshed), ["failing", "plain"])

        open.yield()
        for _ in 0..<400 where queue.lastCompleted(sourceID: sources[0].id) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(queue.lastCompleted(sourceID: sources[0].id))
        coordinator.applicationDidBecomeActive()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(refreshed.count, 2, "the finished maintenance counts as this source's refresh")
        await Self.drainLaunchCacheWrites(library)
    }

    func testBackgroundClassificationKeepsEditsMadeDuringPreparation() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let song = Song(id: UUID().uuidString, title: "A Story", duration: 180,
                        fileFormat: .flac, filePath: "/story.flac", sourceID: "classification-fixture")
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([song], affectedSourceIDs: [song.sourceID])
        await library.waitForPendingIndex()
        let store = SpokenWordStore.shared
        defer { store.setKind(nil, forSongIDs: [song.id]) }
        store.setKind(.spokenWord, forSongIDs: [song.id])
        let refresh = Task { await library.refreshContentClassificationInBackground() }
        library.updateLyricsText([song.id: "A paper boat crosses the quiet pond."])
        await refresh.value
        await library.waitForCatalogMirror()
        XCTAssertEqual(library.spokenWordSongs.map(\.id), [song.id])
        XCTAssertEqual(library.spokenWordSongs.first?.lyricsText, "A paper boat crosses the quiet pond.")
        XCTAssertTrue(library.musicSongs.isEmpty)
        await Self.drainLaunchCacheWrites(library)
    }

    func testExplicitClassificationSupersedesAnOlderBackgroundResult() async throws {
        let directory = try Self.makeStorageDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let song = Song(id: UUID().uuidString, title: "A Story", duration: 180,
                        fileFormat: .flac, filePath: "/story.flac", sourceID: "classification-fixture")
        let library = MusicLibrary(storageDirectory: directory)
        library.addSongs([song], affectedSourceIDs: [song.sourceID])
        await library.waitForPendingIndex()
        let store = SpokenWordStore.shared
        defer { store.setKind(nil, forSongIDs: [song.id]) }
        store.setKind(.spokenWord, forSongIDs: [song.id])
        let refresh = Task { await library.refreshContentClassificationInBackground() }
        store.setKind(.podcast, forSongIDs: [song.id])
        library.refreshContentClassification()
        await refresh.value
        await library.waitForCatalogMirror()
        XCTAssertTrue(library.spokenWordSongs.isEmpty)
        XCTAssertEqual(library.localPodcastSongs.map(\.id), [song.id])
        XCTAssertEqual(library.songs.map(\.id), [song.id])
        await Self.drainLaunchCacheWrites(library)
    }

    // MARK: - Startup fixture & parity measurements

    private static var songCount: Int {
        guard let raw = ProcessInfo.processInfo.environment["PRIMUSE_HARNESS_SONGS"],
              let value = Int(raw), value > 0 else { return 2_000 }
        return value
    }

    private static func makeStorageDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrimuseLibraryStartupHarness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func copyDirectory(_ source: URL) throws -> URL {
        let destination = try makeStorageDirectory()
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private static func makeFixture(songCount: Int) async throws -> URL {
        let directory = try makeStorageDirectory()
        let library = MusicLibrary(storageDirectory: directory)
        let sourceIDs = (0..<4).map { "harness-source-\($0)" }
        let albumCount = max(1, songCount / 12)
        let artistCount = max(1, songCount / 40)

        let familyNames = ["周", "林", "陈", "王", "张", "李", "刘", "杨", "黄", "吴"]
        let givenNames = ["杰伦", "俊杰", "奕迅", "菲", "学友", "宇春", "绮贞", "楚生", "鹏", "若昀"]
        func artistName(_ artistIndex: Int) -> String {
            guard artistIndex % 3 != 0 else { return "Artist \(artistIndex)" }
            return familyNames[artistIndex % familyNames.count]
                + givenNames[(artistIndex / familyNames.count) % givenNames.count]
                + "\(artistIndex)"
        }
        let genres = ["流行", "Rock", "Jazz", "古典", "民谣", "Electronic", "R&B", "说唱"]

        var songsBySource: [String: [Song]] = [:]
        for index in 0..<songCount {
            let sourceID = sourceIDs[index % sourceIDs.count]
            let albumIndex = index % albumCount
            let artistIndex = index % artistCount
            let performer: String
            switch index % 10 {
            case 0: performer = artistName(artistIndex) + "、" + artistName((artistIndex + 7) % artistCount)
            case 1: performer = artistName(artistIndex) + "/" + artistName((artistIndex + 3) % artistCount)
            default: performer = artistName(artistIndex)
            }
            let song = Song(
                id: "harness-\(index)",
                title: "Track \(index)",
                albumTitle: "Album \(albumIndex)",
                artistName: performer,
                albumArtistName: artistName(albumIndex % artistCount),
                trackNumber: index % 12 + 1,
                discNumber: 1,
                duration: 180 + Double(index % 120),
                fileFormat: .flac,
                filePath: "/Music/\(sourceID)/\(albumIndex)/\(index).flac",
                sourceID: sourceID,
                genre: genres[albumIndex % genres.count],
                year: 1990 + albumIndex % 35,
                coverArtFileName: index % 12 == 0 ? "cover-\(albumIndex).jpg" : nil
            )
            songsBySource[sourceID, default: []].append(song)
        }
        for sourceID in sourceIDs {
            library.addSongs(songsBySource[sourceID] ?? [], affectedSourceIDs: [sourceID])
        }

        let allIDs = library.songs.map(\.id)
        let playlistSize = max(1, min(allIDs.count, 200))
        for playlistIndex in 0..<20 {
            let start = (playlistIndex * playlistSize) % max(1, allIDs.count)
            let end = min(allIDs.count, start + playlistSize)
            let members = start < end ? Array(allIDs[start..<end]) : []
            _ = library.createPlaylist(name: "Harness \(playlistIndex)", songIDs: members)
        }

        guard case .success = await library.persistNowAndWait() else {
            throw XCTSkip("The harness fixture did not finish persistence")
        }
        await library.waitForCatalogMirror()
        await library.stopCatalogMirror()
        return directory
    }

    func testColdStartupMatchesSynchronousLoad() async throws {
        let songCount = Self.songCount
        let fixture = try await Self.makeFixture(songCount: songCount)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let synchronousDirectory = try Self.copyDirectory(fixture)
        defer { try? FileManager.default.removeItem(at: synchronousDirectory) }
        let preparedDirectory = try Self.copyDirectory(fixture)
        defer { try? FileManager.default.removeItem(at: preparedDirectory) }

        let synchronous = MusicLibrary(storageDirectory: synchronousDirectory)
        let prepared = await MusicLibrary.prepareStartup(storageDirectory: preparedDirectory)
        let library = MusicLibrary.makePreparing(storageDirectory: preparedDirectory)
        library.publish(prepared)

        XCTAssertEqual(synchronous.songs.count, songCount)
        assertLibraryStartupParity(synchronous: synchronous, prepared: library)
        await synchronous.stopCatalogMirror()
        await library.stopCatalogMirror()
    }

    func testStartupPublishAdvancesVisibleSongCollectionRevision() async throws {
        let fixture = try await Self.makeFixture(songCount: 48)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let library = MusicLibrary.makePreparing(storageDirectory: fixture)
        let before = library.visibleSongCollectionRevision
        library.publish(await MusicLibrary.prepareStartup(storageDirectory: fixture))
        XCTAssertEqual(library.songs.count, 48)
        XCTAssertNotEqual(library.visibleSongCollectionRevision, before)
        await library.stopCatalogMirror()
    }

    private static func drainLaunchCacheWrites(_ library: MusicLibrary) async {
        await library.beginExternalSnapshotWrite()
        library.endExternalSnapshotWrite()
    }
}

@MainActor
final class ImportLoadMatrixTests: XCTestCase {
    private final class IsolatedFileManager: FileManager, @unchecked Sendable {
        let root: URL
        init(root: URL) { self.root = root; super.init() }
        override func urls(for directory: FileManager.SearchPathDirectory,
                           in domainMask: FileManager.SearchPathDomainMask) -> [URL] { [root] }
    }

    @MainActor private final class Pulse {
        var maximumGap: TimeInterval = 0
        private var task: Task<Void, Never>?
        func start() {
            task = Task { @MainActor [weak self] in
                var last = ProcessInfo.processInfo.systemUptime
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                    let now = ProcessInfo.processInfo.systemUptime
                    self?.maximumGap = max(self?.maximumGap ?? 0, now - last)
                    last = now
                }
            }
        }
        func stop() { task?.cancel(); task = nil }
    }

    fileprivate static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    private func measured<T>(_ label: String, operation: () async throws -> T) async rethrows -> T {
        let pulse = Pulse()
        pulse.start()
        let started = ProcessInfo.processInfo.systemUptime
        let cpu = Self.cpuSeconds()
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        defer {
            pulse.stop()
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            print(String(format: "LOAD_MATRIX %@ wall=%.3fs cpu=%.3fs mainGap=%.1fms memory=%.1fMB thermal=%d->%d",
                         label, elapsed, Self.cpuSeconds() - cpu, pulse.maximumGap * 1_000,
                         Self.footprintMB(), thermal, ProcessInfo.processInfo.thermalState.rawValue))
        }
        return try await operation()
    }

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ImportLoadMatrix-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func wave(seed: Int) -> Data {
        let frames = 22_050
        var data = Data()
        func u16(_ v: UInt16) { var v = v.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { var v = v.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + frames * 2))
        data.append(contentsOf: "WAVEfmt ".utf8); u32(16); u16(1); u16(1)
        u32(22_050); u32(44_100); u16(2); u16(16)
        data.append(contentsOf: "data".utf8); u32(UInt32(frames * 2))
        for index in 0..<frames { u16(UInt16(truncatingIfNeeded: (index * 13 + seed * 97) % 8192)) }
        return data
    }

    private func files(in root: URL, count: Int, offset: Int = 0) throws -> [URL] {
        try (0..<count).map { index in
            let folder = root.appendingPathComponent("Group \(index % 4)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("曲目 \(index + offset).wav")
            try wave(seed: index + offset).write(to: file)
            return file
        }
    }

    private func scan(_ source: MusicSource, connector: any MusicSourceConnector,
                      root: URL, library: MusicLibrary, store: SourcesStore,
                      scan: ScanService, manager: SourceManager) async throws {
        XCTAssertTrue(scan.scanSource(source, sourceManager: manager, library: library, sourceStore: store))
        let deadline = Date().addingTimeInterval(240)
        while scan.scanStates[source.id]?.isScanning == true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        if scan.scanStates[source.id]?.isScanning == true {
            scan.cancelScan(for: source.id, automaticallyResumes: false)
            XCTFail("Source scan did not finish within its test budget")
        }
        XCTAssertNil(scan.scanStates[source.id]?.failureMessage)
        await scan.waitForActiveScansToComplete()
        await library.waitForPendingIndex()
    }

    private func copyFiles(_ files: [URL]) async -> LocalImportService.CopyResult {
        let session = LocalImportService.copySession(files)
        for await event in session.events {
            if case .finished(let result) = event { return result }
        }
        XCTFail("Import session ended without a final result")
        return .init()
    }

    private func exercisePlayback(_ songs: [Song], manager: SourceManager, label: String) async throws {
        guard ProcessInfo.processInfo.environment["PRIMUSE_LIVE_PLAYBACK"] == "1", !songs.isEmpty else { return }
        let root = try root()
        let suite = "ImportLoadPlayback.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        library.addSongs(songs)
        await library.waitForPendingIndex()
        let player = AudioPlayerService(sourceManager: manager, library: library,
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            playbackSessionStore: PlaybackSessionStore(url: root.appendingPathComponent("Playback.json")))
        player.audioEngine.setVolume(0, persist: false)
        defer { player.stop() }
        await measured("play-start-\(label)") { await player.play(queue: songs, startingAt: 0) }
        let deadline = Date().addingTimeInterval(30)
        while !player.isPlaying, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(player.isPlaying, "Playback did not start: \(label)")
        XCTAssertEqual(player.currentSong?.id, songs[0].id)
        try await Task.sleep(for: .seconds(2))
        XCTAssertGreaterThan(player.currentTime, 0)
        player.pause()
        XCTAssertFalse(player.isPlaying)
        player.resume()
        let resumeDeadline = Date().addingTimeInterval(30)
        while !player.isPlaying, Date() < resumeDeadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(player.isPlaying)
        let seekTarget = min(5, max(0, player.duration / 2))
        player.seek(to: seekTarget, startPlaying: true)
        let seekDeadline = Date().addingTimeInterval(30)
        while (player.isLoading || !player.isPlaying), Date() < seekDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(player.isPlaying)
        XCTAssertGreaterThanOrEqual(player.currentTime, seekTarget - 1)
        if songs.count > 1 {
            let next = await measured("play-next-\(label)") { await player.next() }
            XCTAssertTrue(next)
            XCTAssertEqual(player.currentSong?.id, songs[1].id)
        }
        player.stop()
        await library.beginExternalSnapshotWrite(); library.endExternalSnapshotWrite()
    }

    func testLocalImportCopyRescanBackfillCancelAndResume() async throws {
        let root = try root()
        let target = root.appendingPathComponent("Imported")
        let key = "PRIMUSE_LOCAL_MUSIC_DIR"
        let previous = ProcessInfo.processInfo.environment[key]
        let requestedCount = Int(ProcessInfo.processInfo.environment["PRIMUSE_LOCAL_MATRIX_COUNT"] ?? "32") ?? 32
        let usesInstalledFiles = ProcessInfo.processInfo.environment["PRIMUSE_INSTALLED_LOCAL_IMPORT"] == "1"
        let originals: [URL]
        if let fixturePath = ProcessInfo.processInfo.environment["PRIMUSE_LOCAL_MATRIX_FIXTURE"] {
            let fixtureRoot = fixturePath.hasPrefix("/") ? URL(fileURLWithPath: fixturePath)
                : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(fixturePath)
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: fixtureRoot,
                includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]))
            originals = enumerator.compactMap { $0 as? URL }.filter {
                AudioFormat.from(fileExtension: $0.pathExtension) != nil
            }.sorted { $0.path < $1.path }.prefix(requestedCount).map { $0 }
            XCTAssertFalse(originals.isEmpty)
        } else if usesInstalledFiles {
            let services = AppServices.shared
            let ready = await services.musicLibrary.whenReady(timeout: .seconds(180))
            XCTAssertTrue(ready)
            let originalSource = try XCTUnwrap(services.sourcesStore.sources.first { $0.type == .local && $0.isEnabled })
            let originalConnector = try XCTUnwrap(services.sourceManager.connector(for: originalSource) as? LocalFileSource)
            try await originalConnector.connect()
            var urls: [URL] = []
            for song in services.musicLibrary.songs.lazy.filter({ $0.sourceID == originalSource.id && $0.isPlayable }).prefix(requestedCount) {
                urls.append(try await originalConnector.localURL(for: song.filePath))
            }
            originals = urls
            XCTAssertFalse(originals.isEmpty)
        } else {
            originals = try files(in: root.appendingPathComponent("Input"), count: requestedCount)
        }
        setenv(key, target.path, 1)
        defer { if let previous { setenv(key, previous, 1) } else { unsetenv(key) } }
        let count = originals.count
        let first = await measured("local-copy-\(count)") { await copyFiles(originals) }
        XCTAssertEqual(first.copied + first.duplicateSkipped, count)
        XCTAssertGreaterThan(first.copied, 0)
        XCTAssertEqual(first.failed, 0)
        let duplicate = await measured("local-duplicate-\(count)") {
            await copyFiles(originals)
        }
        XCTAssertEqual(duplicate.copied, 0)
        XCTAssertEqual(duplicate.duplicateSkipped, count)

        let additional = try files(in: root.appendingPathComponent("Additional"), count: 64, offset: 10_000)
        setenv("PRIMUSE_IMPORT_DELAY_MS", "5", 1)
        let session = LocalImportService.copySession(additional)
        var cancelled = false
        for await event in session.events {
            switch event {
            case .progress(let progress): if progress.copied >= 3 { session.cancel() }
            case .finished(let result): cancelled = result.cancelled
            }
        }
        unsetenv("PRIMUSE_IMPORT_DELAY_MS")
        XCTAssertTrue(cancelled)
        let resumed = await copyFiles([root.appendingPathComponent("Additional")])
        XCTAssertEqual(resumed.copied + resumed.duplicateSkipped, 64)
        XCTAssertEqual(resumed.failed, 0)

        let source = MusicSource(id: UUID().uuidString, name: "Local matrix", type: .local, basePath: target.path)
        let connector = LocalFileSource(sourceID: source.id, basePath: target)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
        let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
        store.add(source)
        let scanner = ScanService(fileManager: IsolatedFileManager(root: root.appendingPathComponent("Scan")),
                                  connectorProvider: { _ in connector })
        let importedCount = first.copied + 64
        try await measured("local-first-scan-\(importedCount)") {
            try await scan(source, connector: connector, root: root, library: library,
                           store: store, scan: scanner, manager: manager)
        }
        XCTAssertEqual(library.songs.count, importedCount)
        let ids = Set(library.songs.map(\.id))
        try await measured("local-rescan-\(importedCount)") {
            try await scan(source, connector: connector, root: root, library: library,
                           store: store, scan: scanner, manager: manager)
        }
        XCTAssertEqual(Set(library.songs.map(\.id)), ids)
        let backfill = MetadataBackfillService(library: library, sourceManager: manager,
            backfillableSourceIDs: { [source.id] }, offlineReadableSourceIDs: { [source.id] },
            localFileSourceIDs: { [source.id] }, directFileSourceIDs: { [source.id] },
            storageDirectory: root.appendingPathComponent("Backfill"))
        defer { backfill.stop() }
        backfill.automaticWorkIsAllowed = { true }
        await measured("local-backfill-\(importedCount)") {
            backfill.start()
            print("LOAD_MATRIX local-backfill-mode=\(backfill.readingMode.rawValue)")
            await backfill.waitUntilIdle()
        }
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: source.id), 0)
        XCTAssertEqual(library.songs.filter { $0.duration > 0 }.count, importedCount)
        guard case .success = await library.persistNowAndWait() else { return XCTFail("Persistence failed") }
        await library.waitForCatalogMirror()
        let restarted = MusicLibrary.makePreparing(storageDirectory: root.appendingPathComponent("Library"))
        await measured("local-reopen-\(importedCount)") {
            restarted.publish(await MusicLibrary.prepareStartup(storageDirectory: root.appendingPathComponent("Library")))
        }
        XCTAssertEqual(Set(restarted.songs.map(\.id)), ids)
        XCTAssertEqual(Set(restarted.musicSongIDsExcludingDisliked), Set(library.musicSongIDsExcludingDisliked))
        await connector.disconnect()
        await library.beginExternalSnapshotWrite(); library.endExternalSnapshotWrite()
        await restarted.beginExternalSnapshotWrite(); restarted.endExternalSnapshotWrite()
    }

    func testConfiguredRemoteScanRescanAndAudioReads() async throws {
        guard let path = ProcessInfo.processInfo.environment["PRIMUSE_LIVE_CREDENTIALS_FILE"] else {
            throw XCTSkip("Requires the local test-account file")
        }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        var sections: [String: [String: String]] = [:]
        var section = ""
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { section = String(line.dropFirst().dropLast()); continue }
            guard !line.hasPrefix("#"), let split = line.firstIndex(of: "=") else { continue }
            sections[section, default: [:]][line[..<split].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        let requested = Set((ProcessInfo.processInfo.environment["PRIMUSE_LIVE_SOURCE_KINDS"]
            ?? "fnMusic,jellyfin,ftp,smb,webdav").split(separator: ",").map(String.init))
        for kind in ["fnMusic", "jellyfin", "ftp", "smb", "webdav", "alist"] where requested.contains(kind) {
            let root = try root()
            let id = "load-matrix-\(kind)-\(UUID())"
            let nas = sections["jellyfin_lan_20260928"] ?? [:]
            let config = sections[kind == "fnMusic" ? "fn_music_lan_playlist_20260928" :
                                  kind == "alist" ? "primuse-qa-alist-tv-20261018" : "jellyfin_lan_20260928"] ?? [:]
            let address = URLComponents(string: config["base_url"] ?? config["login_url"] ?? "")
            let host = ["fnMusic", "jellyfin", "alist"].contains(kind) ? (address?.host ?? "") : (nas["fnos_qa_host"] ?? "")
            let type: MusicSourceType = kind == "fnMusic" ? .fnMusic : kind == "jellyfin" ? .jellyfin :
                kind == "ftp" ? .ftp : kind == "smb" ? .smb : .webdav
            let port = kind == "ftp" ? 2121 : kind == "smb" ? 445 : kind == "webdav" ? 3211 : address?.port
            var source = MusicSource(id: id, name: "Load matrix \(kind)", type: type, host: host, port: port,
                                     useSsl: address?.scheme == "https", authType: .none)
            if type == .ftp || type == .webdav {
                source.extraConfig = MusicSource.encodeScannedDirectories(["/"], into: nil, type: type)
            }
            if kind == "smb" {
                source.shareName = "Media"
                source.extraConfig = MusicSource.encodeScannedDirectories(["/Music"], into: nil, type: .smb)
            }
            let configuredSource = source
            let manager = SourceManager(sourcesProvider: { [configuredSource] }, connectorFactory: { _ in
                switch kind {
                case "fnMusic":
                    return FnMusicSource(sourceID: id, host: host, port: port, useSSL: configuredSource.useSsl,
                        basePath: nil, connectionMode: .address, accessCode: nil,
                        username: config["username"] ?? "", password: config["password"] ?? "")
                case "jellyfin":
                    return MediaServerSource(sourceID: id, kind: .jellyfin, host: host, port: port,
                        useSsl: configuredSource.useSsl, basePath: nil, username: config["username"] ?? "",
                        secret: config["password"] ?? "", authType: .password)
                case "ftp":
                    return FTPSource(sourceID: id, host: host, port: port,
                        username: nas["ftp_qa_username"] ?? "", password: nas["ftp_qa_password"] ?? "", encryption: .none)
                case "smb":
                    return SMBSource(sourceID: id, host: host, sharePath: "Media",
                        username: nas["fnos_qa_user"] ?? "", password: nas["fnos_qa_password"] ?? "")
                default:
                    return WebDAVSource(sourceID: id, host: host, port: port, useSsl: configuredSource.useSsl,
                        basePath: kind == "alist" ? "/dav" : nil,
                        username: kind == "alist" ? (config["username"] ?? "") : "",
                        password: kind == "alist" ? (config["password"] ?? "") : "")
                }
            })
            let connector = manager.connector(for: configuredSource)
            let library = MusicLibrary(storageDirectory: root.appendingPathComponent("Library"))
            let store = SourcesStore(storageDirectoryURL: root.appendingPathComponent("Sources"))
            store.add(source)
            let scanner = ScanService(fileManager: IsolatedFileManager(root: root.appendingPathComponent("Scan")),
                                      connectorProvider: { _ in connector })
            do {
                try await measured("live-connect-\(kind)") { try await connector.connect() }
                try await measured("live-first-scan-\(kind)") {
                    try await scan(source, connector: connector, root: root, library: library,
                                   store: store, scan: scanner, manager: manager)
                }
                XCTAssertFalse(library.songs.isEmpty, "Live fixture must contain songs: \(kind)")
                let ids = Set(library.songs.map(\.id))
                print("LOAD_MATRIX live-rows \(kind)=\(ids.count)")
                try await measured("live-rescan-\(kind)") {
                    try await scan(source, connector: connector, root: root, library: library,
                                   store: store, scan: scanner, manager: manager)
                }
                XCTAssertEqual(Set(library.songs.map(\.id)), ids)
                try await exercisePlayback(Array(library.songs.filter { $0.isPlayable && $0.duration > 10 }.prefix(2)),
                                           manager: manager, label: kind)
                for (index, song) in library.songs.filter({ $0.isPlayable }).prefix(3).enumerated() {
                    let bytes = try await measured("live-audio-window-\(kind)-\(index)") {
                        try await connector.fetchRange(path: song.filePath, offset: 0, length: 65_536)
                    }
                    XCTAssertFalse(bytes.isEmpty)
                    XCTAssertLessThanOrEqual(bytes.count, 65_536)
                }
                guard case .success = await library.persistNowAndWait() else { return XCTFail("Live fixture persistence failed") }
                await library.waitForCatalogMirror()
                let restored = MusicLibrary.makePreparing(storageDirectory: root.appendingPathComponent("Library"))
                await measured("live-reopen-\(kind)") {
                    restored.publish(await MusicLibrary.prepareStartup(storageDirectory: root.appendingPathComponent("Library")))
                }
                XCTAssertEqual(Set(restored.songs.map(\.id)), ids)
                await restored.beginExternalSnapshotWrite(); restored.endExternalSnapshotWrite()
            } catch {
                XCTFail("Live \(kind) failed: \(String(reflecting: Swift.type(of: error)))")
            }
            await connector.disconnect()
            await library.beginExternalSnapshotWrite(); library.endExternalSnapshotWrite()
        }
    }

    func testInstalledLibraryIdleAndSourceReads() async throws {
        guard ProcessInfo.processInfo.environment["PRIMUSE_INSTALLED_LIBRARY_AUDIT"] == "1" else {
            throw XCTSkip("Requires an explicitly selected device library")
        }
        let services = AppServices.shared
        let ready = await services.musicLibrary.whenReady(timeout: .seconds(180))
        XCTAssertTrue(ready)
        let sources = services.sourcesStore.sources
        print("LOAD_MATRIX installed songs=\(services.musicLibrary.songs.count) sources=\(sources.count)")
        try await measured("installed-idle-120s") {
            for interval in 1...4 {
                print("LOAD_MATRIX idle-interval=\(interval) scanning=\(services.scanService.hasActiveScans)")
                try await measured("installed-idle-30s-\(interval)") { try await Task.sleep(for: .seconds(30)) }
            }
        }
        let requested = Set((ProcessInfo.processInfo.environment["PRIMUSE_LIVE_SOURCE_IDS"] ?? "").split(separator: ",").map(String.init))
        for source in sources where requested.contains(source.id) {
            do {
                let connector = services.sourceManager.connector(for: source)
                try await measured("installed-connect-\(source.type.rawValue)") { try await connector.connect() }
                var candidates = Array(services.musicLibrary.songs.lazy.filter {
                    $0.sourceID == source.id && $0.isPlayable && $0.duration > 0
                }.prefix(3))
                if candidates.isEmpty {
                    var directories = source.scannedDirectories.isEmpty ? ["/"] : source.scannedDirectories
                    var visited = Set<String>()
                    while let path = directories.first, candidates.count < 3, visited.count < 64 {
                        directories.removeFirst()
                        guard visited.insert(path).inserted else { continue }
                        for item in try await connector.listFiles(at: path) {
                            if item.isDirectory {
                                if !visited.contains(item.path) { directories.append(item.path) }
                            } else if let format = AudioFormat.from(fileExtension: (item.name as NSString).pathExtension),
                                      candidates.count < 3 {
                                candidates.append(Song(id: UUID().uuidString, title: item.name,
                                    fileFormat: format, filePath: item.path, sourceID: source.id, fileSize: item.size))
                            }
                        }
                    }
                    print("LOAD_MATRIX installed-browse-\(source.type.rawValue) folders=\(visited.count) files=\(candidates.count)")
                }
                XCTAssertFalse(candidates.isEmpty, "Selected source needs playable fixtures: \(source.type.rawValue)")
                for (index, song) in candidates.enumerated() {
                    let data = try await measured("installed-read-\(source.type.rawValue)-\(index)") {
                        try await connector.fetchRange(path: song.filePath, offset: 0, length: 65_536)
                    }
                    XCTAssertFalse(data.isEmpty)
                    XCTAssertLessThanOrEqual(data.count, 65_536)
                }
                try await exercisePlayback(Array(candidates.prefix(2)), manager: services.sourceManager,
                                           label: source.type.rawValue)
            } catch {
                XCTFail("Installed \(source.type.rawValue) failed: \(String(reflecting: Swift.type(of: error)))")
            }
        }
        XCTAssertEqual(services.sourcesStore.sources.map(\.id), sources.map(\.id))
    }
}
