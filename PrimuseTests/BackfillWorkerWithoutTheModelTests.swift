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
        let service = MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { [Self.sourceA] }, storageDirectory: state
        )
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
        let outside = Set(trio.outside.map(ObjectIdentifier.init))
        XCTAssertFalse((MusicLibrary.songModelHoldRequestsForTesting ?? []).contains { $0.reason == .backfill && outside.contains($0.library) },
                       "no backfill hold without the model")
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
}
