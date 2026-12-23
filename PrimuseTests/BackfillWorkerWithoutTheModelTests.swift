import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// S7f:补读的工作线程在歌曲模型不在内存里时照常跑 —— 选批从曲库目录来(同样的行、同样的先后)、不占模型、不等装载,
/// 剩余计数从目录数,一批的结果按 id 落地(S7b);三个库(装着的、真放掉的、从没装过的)从同一份落了盘的目录启动,
/// 结果与一直装着模型的库相同,没装模型的两个不排队、不占用、不装、不读整库数组。
@MainActor
final class BackfillWorkerWithoutTheModelTests: IncomingRowsTwinTestCase {
    /// 夹具:样例库加 `count` 首没读过标签的歌(时长 0,标题是文件名),在 `folders` 个文件夹里。
    func bareRows(_ prefix: String, count: Int, folders: Int, source: String = sourceA) -> [Song] {
        (0..<count).map { index in
            var song = Song(id: "\(prefix)-bare-\(index)", title: "bare \(index)", duration: 0, fileFormat: .mp3,
                            filePath: "/Bare/F\(index % folders)/\(index).mp3", sourceID: source)
            song.dateAdded = Date(timeIntervalSince1970: 1_700_600_000 + Double(index))
            return song
        }
    }

    func backfill(for library: MusicLibrary, _ name: String) async throws -> MetadataBackfillService {
        let state = directory.appendingPathComponent("\(name)-backfill-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let service = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: state
        ))
        let deadline = ContinuousClock.now + .seconds(10)
        while !service.maintenance.isReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(service.maintenance.isReady, "\(name): the maintenance ledger is attached")
        return service
    }

    /// 一批一批选下去(不读、不写),直到又从头选回第一批:每一批的 id。
    func pickList(_ service: MetadataBackfillService, limit: Int) async -> [[String]] {
        var batches: [[String]] = []
        for _ in 0..<200 {
            let batch = await service.pickNextBatchOffMain(limit: limit, allowedSourceIDs: nil).map(\.id)
            if batch.isEmpty || batch == batches.first { break }
            batches.append(batch)
        }
        return batches
    }

    func testTheWorkersPickListFromTheCatalogIsTheLoadedOne() async throws {
        let name = "s7f-pick"
        var songs = Self.fixture(prefix: name) + bareRows(name, count: 140, folders: 7)
        // 读过的、只差技术信息的(有时长与标签,缺专辑艺人)。
        for index in 0..<20 {
            var song = Self.row("\(name)-tagged-\(index)", "Tagged \(index)", album: "Album \(index % 3)", artist: "Artist", path: "/Tagged/\(index).flac")
            song.albumArtistName = nil
            songs.append(song)
        }
        let storage = try await fixtureDirectory(name, songs: songs)
        let trio = try await launchTrio(storage, name)
        var services: [MetadataBackfillService] = []
        for (index, library) in trio.all.enumerated() { services.append(try await backfill(for: library, "\(name)-\(index)")) }
        defer { services.forEach { $0.stop() } }
        // 记过失败的几首不再选(账在目录里,三个库各记一遍)。
        for service in services { service.markFailedForTesting(["\(name)-bare-3", "\(name)-bare-77"]) }
        for service in services.dropFirst() { XCTAssertTrue(service.answersFromTheCatalog, "the catalog answers for the worker") }
        let expected = await pickList(services[0], limit: 17)
        XCTAssertGreaterThan(expected.count, 4, "several batches")
        XCTAssertFalse(expected.joined().contains("\(name)-bare-3"), "a failed row is not picked")
        for (index, service) in services.enumerated().dropFirst() {
            let actual = await pickList(service, limit: 17)
            XCTAssertEqual(actual, expected, "\(index == 1 ? "released" : "never loaded"): the same rows in the same order")
        }
        assertOutsideTheModel(trio, "pick list")
    }

    /// 从很旧的版本升上来(或者偏好丢了、曲库还在):一次性修复要把整库走好几趟。以前全在建服务的那一拍、主线程上走完才轮到
    /// 首屏;现在那一拍不等它们,补读等它们做完才开工,修好的行、没动的行和各自的完成标记与原来相同。
    func testOneTimeRepairsDoNotRunInsideTheLaunchTurnAndFinishBeforeReadingStarts() async throws {
        let name = "s7f-repairs"
        let defaults = UserDefaults.standard
        let keys = [
            "primuse.backfillFailedReset.v2026_05_truncatedDuration",
            "primuse.backfillFailedReset.v2026_05_truncatedDurationFallbackBitrate",
            "primuse.backfillFailedReset.v2026_05_streamDurationRewrite",
            "primuse.backfillReset.v2026_07_waveRangeDuration",
            "primuse.backfillState.v2026_08_cloudTitleAndDuration",
            "primuse.backfillState.v2026_08_expandedTagContainers",
            "primuse.backfillState.v2026_08_formatSpecificTitles",
            "primuse.backfillState.v2026_09_duplicatedArtistCopyCounter",
        ]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { defaults.set(value, forKey: key) } }

        func song(_ id: String, _ title: String, _ format: AudioFormat, duration: TimeInterval, bitRate: Int?) -> Song {
            Song(id: "\(name)-\(id)", title: title, albumTitle: "岸边", artistName: "林舟", duration: duration, fileFormat: format,
                 filePath: "/Repairs/\(id).\(format.rawValue)", sourceID: Self.sourceA, fileSize: 10_000_000, bitRate: bitRate)
        }
        // 10 MB:320 kbps 时约 250 秒。前三首的时长是当年只读到文件头算出来的,最后一首是对的。
        let songs = [
            song("cut", "纸灯", .mp3, duration: 30, bitRate: 320), song("loose", "夜渡", .mp3, duration: 30, bitRate: nil),
            song("wave", "潮声", .wav, duration: 1, bitRate: nil), song("whole", "归帆", .mp3, duration: 250, bitRate: 320),
        ]
        let (library, _) = try makeTwin(name, songs: songs)
        await assertShadowMatches(library, "fixture")
        func durations() -> [TimeInterval?] { songs.map { library.storedSong(id: $0.id)?.duration } }
        XCTAssertEqual(durations(), [30, 30, 1, 250], "fixture")
        let state = directory.appendingPathComponent("\(name)-state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for key in keys { defaults.removeObject(forKey: key) }

        let service = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: state
        ))
        defer { service.stop() }
        // 从建服务到这里没有让出过主线程:这时已经改好的,就是在这一拍里走完整库改的。
        XCTAssertTrue(service.maintenance.isReady, "fixture: the repairs are due right away")
        XCTAssertEqual(durations(), [30, 30, 1, 250], "the launch turn walked and rewrote the library")
        XCTAssertEqual(keys.filter { defaults.bool(forKey: $0) }, [], "nothing is recorded as done before it was read")

        service.start()
        await service.waitUntilIdle()
        XCTAssertEqual(keys.filter { !defaults.bool(forKey: $0) }, [], "every repair is done before the wait ends")
        XCTAssertEqual(durations(), [0, 0, 0, 250])
        XCTAssertGreaterThan(service.processedCount, 0, "reading started once the repairs were done")
    }

    func testTheWorkerRunsWithoutTheModelAndEndsLikeTheLoadedLibrary() async throws {
        let name = "s7f-worker"
        let songs = Self.fixture(prefix: name) + bareRows(name, count: 60, folders: 4)
        let storage = try await fixtureDirectory(name, songs: songs)
        let trio = try await launchTrio(storage, name)
        var services: [MetadataBackfillService] = []
        for (index, library) in trio.all.enumerated() { services.append(try await backfill(for: library, "\(name)-\(index)")) }
        defer { services.forEach { $0.stop() } }
        // 这个测试里没有能读的音乐源:每首都读不出来,工作线程照样选批、读、记账、熔断,直到没有可选的。
        for service in services {
            service.start()
            await service.waitUntilIdle()
        }
        for (index, service) in services.enumerated().dropFirst() {
            let name = index == 1 ? "released" : "never loaded"
            XCTAssertEqual(service.processedCount, services[0].processedCount, "\(name): rows the worker went through")
            XCTAssertEqual(service.remainingCount, services[0].remainingCount, "\(name): rows left")
            XCTAssertEqual(service.remainingCount(forSource: Self.sourceA), services[0].remainingCount(forSource: Self.sourceA))
            XCTAssertEqual(service.hasPendingWork, services[0].hasPendingWork, "\(name): pending work")
        }
        XCTAssertGreaterThan(services[0].processedCount, 0, "the loaded worker ran")
        assertOutsideTheModel(trio, "worker run")
    }

    func testBackfillBatchesInterleavedWithAScanCommitLandLikeTheLoadedLibrary() async throws {
        let name = "s7f-batches"
        let bare = bareRows(name, count: 1_000, folders: 50)
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name) + bare)
        let trio = try await launchTrio(storage, name)
        let ids = bare.map(\.id)
        /// 补读读出来的样子:每个文件夹一张专辑一位艺人,每张里有一首客串。
        func tagged(_ song: Song, index: Int) -> Song {
            var song = song
            let folder = index % 50
            song.title = "Track \(index)"
            song.albumTitle = "Album \(folder)"
            song.artistName = index % 20 == 0 ? "Guest \(folder)" : "Artist \(folder)"
            song.trackNumber = index / 50 + 1
            song.duration = 200 + Double(index % 7)
            song.bitRate = 320
            return song
        }
        var step = 0
        for batchStart in stride(from: 0, to: ids.count, by: 64) {
            step += 1
            let batchIDs = Array(ids[batchStart..<min(ids.count, batchStart + 64)])
            var landings: [Landing] = []
            for library in trio.all {
                landings.append(await land(library) {
                    let rows = batchIDs.compactMap { id in library.storedSong(id: id).map { tagged($0, index: Int(id.split(separator: "-").last!)!) } }
                    await library.replaceSongsPreparedOffMain(rows, maintenance: .deferred)
                    await library.waitForPendingIndex()
                })
            }
            for (index, landing) in landings.enumerated().dropFirst() {
                assertSameLandingMerged(landing, landings[0], "batch \(step) \(index == 1 ? "released" : "never loaded")")
            }
            assertOutsideTheModel(trio, "batch \(step)")
            // 第八批之后一次扫描提交:同一个源多了二十首,五首换了文件(大小变了)。
            if step == 8 {
                let scanned = (0..<20).map { index -> Song in
                    var song = Song(id: "\(name)-scan-\(index)", title: "scan \(index)", duration: 0, fileFormat: .mp3,
                                    filePath: "/Bare/F\(index)/scan\(index).mp3", sourceID: Self.sourceA)
                    song.dateAdded = Date(timeIntervalSince1970: 1_700_700_000)
                    return song
                }
                var scanLandings: [Landing] = []
                for library in trio.all {
                    let changed = ids.suffix(5).compactMap { library.storedSong(id: $0) }.map { song -> Song in
                        var bare = Song(id: song.id, title: song.title, duration: 0, fileFormat: .mp3, filePath: song.filePath, sourceID: song.sourceID)
                        bare.fileSize = 4_096
                        bare.dateAdded = song.dateAdded
                        return bare
                    }
                    scanLandings.append(await land(library) {
                        library.addSongs(scanned + changed, affectedSourceIDs: [Self.sourceA], notifyRemovals: false,
                                         pruneMissingSongs: false, indexMaintenance: .deferredIncremental)
                        await library.waitForPendingIndex()
                    })
                }
                for (index, landing) in scanLandings.enumerated().dropFirst() {
                    assertSameLandingMerged(landing, scanLandings[0], "scan commit \(index == 1 ? "released" : "never loaded")")
                }
                assertOutsideTheModel(trio, "scan commit")
            }
        }
        try await assertEverythingEqualAfterLoading(trio, songIDs: Array(ids.prefix(10)), "batches")
    }

    func assertSameLandingMerged(_ actual: Landing, _ expected: Landing, _ step: String, file: StaticString = #filePath, line: UInt = #line) {
        func merged(_ landing: Landing) -> (upserts: [Song], deletes: Set<String>) {
            var upserts: [String: Song] = [:]
            var deletes = Set<String>()
            for set in landing.changeSets {
                for song in set.upserts { upserts[song.id] = song; deletes.remove(song.id) }
                for id in set.deletingIDs { deletes.insert(id); upserts[id] = nil }
            }
            return (upserts.values.sorted { $0.id < $1.id }, deletes)
        }
        let left = merged(actual)
        let right = merged(expected)
        assertSameSongs(left.upserts, right.upserts, "\(step): rows written", file: file, line: line)
        XCTAssertEqual(left.deletes, right.deletes, "\(step): rows deleted", file: file, line: line)
        XCTAssertEqual(actual.notes.sorted(), expected.notes.sorted(), "\(step): notifications", file: file, line: line)
        XCTAssertEqual(actual.counts, expected.counts, "\(step): songs by source", file: file, line: line)
    }

    // MARK: - Residency pin release & fallback (S7g)

    /// 44 字节 RIFF/WAVE 头 + 1 秒 8kHz 单声道 16-bit PCM 静音。
    private static func makeOneSecondPCM16WAV() -> Data {
        let sampleRate: UInt32 = 8_000
        let dataBytes: UInt32 = sampleRate * 2
        let riffSize: UInt32 = 36 + dataBytes
        var out = Data()
        out.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffSize.littleEndian) { out.append(contentsOf: $0) }
        out.append(contentsOf: "WAVEfmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { out.append(contentsOf: $0) }   // PCM
        withUnsafeBytes(of: UInt16(1).littleEndian) { out.append(contentsOf: $0) }   // 1 ch
        withUnsafeBytes(of: sampleRate.littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: (sampleRate * 2).littleEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(2).littleEndian) { out.append(contentsOf: $0) }   // align
        withUnsafeBytes(of: UInt16(16).littleEndian) { out.append(contentsOf: $0) }  // 16-bit
        out.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataBytes.littleEndian) { out.append(contentsOf: $0) }
        out.append(Data(count: Int(dataBytes)))
        return out
    }

    private func makeWAVBackfill(
        for library: MusicLibrary, _ label: String, source: MusicSource, connector: GatedWAVBackfillConnector
    ) async throws -> MetadataBackfillService {
        let state = directory.appendingPathComponent("\(label)-wav-bf-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let manager = SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector })
        let service = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager,
            backfillableSourceIDs: { [source.id] },
            offlineReadableSourceIDs: { [source.id] },
            storageDirectory: state
        ))
        let deadline = ContinuousClock.now + .seconds(10)
        while !service.maintenance.isReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(service.maintenance.isReady)
        return service
    }

    func testResidencyBackfillDoesNotPinTheSongModelAndContinuesAcrossMidRunRelease() async throws {
        let defaults = UserDefaults.standard
        let modeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousMode = defaults.object(forKey: modeKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: modeKey)
        defer {
            if let previousMode { defaults.set(previousMode, forKey: modeKey) }
            else { defaults.removeObject(forKey: modeKey) }
        }

        let name = "s7g-res-bf"
        let wavSourceID = "\(name)-wav-src"
        let wavURL = directory.appendingPathComponent("silence.wav")
        let wavData = Self.makeOneSecondPCM16WAV()
        try wavData.write(to: wavURL)
        let bare: [Song] = (0..<18).map { index in
            var song = Song(
                id: "\(name)-wav-\(index)", title: "bare-\(index)", duration: 0, fileFormat: .wav,
                filePath: "/WAV/F\(index % 3)/\(index).wav", sourceID: wavSourceID, fileSize: Int64(wavData.count)
            )
            song.dateAdded = Date(timeIntervalSince1970: 1_700_610_000 + Double(index))
            return song
        }
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name) + bare)
        let trio = try await launchTrio(storage, name)
        let midStorage = try copyOfDirectory(storage, "\(name)-mid")
        let midLibrary = await launch(midStorage, unloaded: false, residency: true)
        try await waitUntilReady(midLibrary)
        await midLibrary.waitForPendingIndex()
        await midLibrary.waitForCatalogMirror()

        let source = MusicSource(id: wavSourceID, name: "WAV Source", type: .webdav)
        let midConnector = GatedWAVBackfillConnector(sourceID: source.id, wavURL: wavURL, pauseAtRead: 3)
        let midService = try await makeWAVBackfill(for: midLibrary, "\(name)-mid", source: source, connector: midConnector)
        defer { midService.stop() }

        midService.start()
        await midConnector.waitUntilPaused()
        await midLibrary.releaseDatabaseMemoryAndWait()
        let midAfterRelease = try await releaseForReal(midLibrary)

        await midConnector.resume()
        await midService.waitUntilIdle()
        await midLibrary.waitForPendingIndex()
        assertNoLoadAndNoArrayRead(midLibrary, since: midAfterRelease, "remaining backfill finished cleanly")

        // 对照三库跑同样的 WAV 补读。
        var refServices: [MetadataBackfillService] = []
        for (index, library) in trio.all.enumerated() {
            let conn = GatedWAVBackfillConnector(sourceID: source.id, wavURL: wavURL, pauseAtRead: nil)
            let svc = try await makeWAVBackfill(for: library, "\(name)-\(index)", source: source, connector: conn)
            refServices.append(svc)
            svc.start()
            await svc.waitUntilIdle()
            await library.waitForPendingIndex()
        }
        defer { refServices.forEach { $0.stop() } }

        XCTAssertEqual(midService.processedCount, 18)
        XCTAssertEqual(midService.remainingCount, 0)
        for svc in refServices {
            XCTAssertEqual(svc.processedCount, 18)
            XCTAssertEqual(svc.remainingCount, 0)
        }
        assertOutsideTheModel(trio, "WAV backfill on released and never-loaded")
        for id in bare.map(\.id) {
            XCTAssertEqual(midLibrary.storedSong(id: id)?.duration ?? 0, 1.0, accuracy: 0.05)
            XCTAssertEqual(trio.released.storedSong(id: id)?.duration ?? 0, 1.0, accuracy: 0.05)
            XCTAssertEqual(trio.neverLoaded.storedSong(id: id)?.duration ?? 0, 1.0, accuracy: 0.05)
        }
        assertSameSongs(midLibrary.songs, trio.loaded.songs, "mid-run library matches reference")
        try await assertEverythingEqualAfterLoading(trio, songIDs: Array(bare.map(\.id).prefix(6)), "residency WAV backfill")
    }
}

private actor GatedWAVBackfillConnector: MusicSourceConnector {
    let sourceID: String
    private let wavURL: URL
    private let pauseAtRead: Int?
    private var reads = 0
    private var isPaused = false
    private var pausedWaiter: CheckedContinuation<Void, Never>?
    private var resumeWaiter: CheckedContinuation<Void, Never>?

    init(sourceID: String, wavURL: URL, pauseAtRead: Int?) {
        self.sourceID = sourceID
        self.wavURL = wavURL
        self.pauseAtRead = pauseAtRead
    }

    func waitUntilPaused() async {
        if isPaused { return }
        await withCheckedContinuation { pausedWaiter = $0 }
    }

    func resume() {
        isPaused = false
        resumeWaiter?.resume()
        resumeWaiter = nil
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL {
        reads += 1
        if let pauseAtRead, reads == pauseAtRead {
            isPaused = true
            pausedWaiter?.resume()
            pausedWaiter = nil
            await withCheckedContinuation { resumeWaiter = $0 }
        }
        return wavURL
    }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
