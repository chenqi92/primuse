import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 每次打开都要把整库走一遍的「只差封面的先不读」:经整库任务的门,没人在等它。热着、别的在跑时不走,走着时让位,
/// 让过位的接着往后走、结果一首不差;补读等着它的时候会去催,用户点的不等。
@MainActor
final class BackfillArtworkFilterGateTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FilterGate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    /// 已经核过标题、只差封面的 `count` 首,加一首还没读过的。
    private func makeBackfill(_ count: Int) async throws -> (MetadataBackfillService, checked: Set<String>) {
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let ids = (0..<count).map { "tide-\($0)" }
        var songs = ids.map { id -> Song in
            var song = Song(id: id, title: "Tagged", duration: 180, fileFormat: .mp3, filePath: "/Music/\(id).mp3", sourceID: "drive-1")
            song.artistName = "Singer"
            return song
        }
        songs.append(Song(id: "unread", title: "New", fileFormat: .mp3, filePath: "/Music/new.mp3", sourceID: "drive-1"))
        await library.addSongsAndWaitForCatalog(songs)
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try JSONEncoder().encode(ids).write(to: state.appendingPathComponent("backfill-title-checked.json"))
        let backfill = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [] }),
            backfillableSourceIDs: { ["drive-1"] }, storageDirectory: state
        ))
        try await until { backfill.maintenance.isReady }
        return (backfill, Set(ids))
    }

    private func until(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), line: line)
    }

    func testAHotDeviceWaitsAndTheReaderHurriesItOnlyForTheUser() async throws {
        let (backfill, _) = try await makeBackfill(60)
        backfill.passGate.update { $0.isHot = true }
        let filter = try XCTUnwrap(backfill.deferInspectedArtworkOnlyRows())
        try await until { backfill.passGate.occupancy == [0, 1] }

        // 平常的补读跟着等(最多半分钟);补读被叫停就不再等,那一趟照旧排着。
        let worker = Task { await backfill.waitForArtworkFilter() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backfill.passGate.occupancy, [0, 1])
        worker.cancel()
        await worker.value
        XCTAssertEqual(backfill.passGate.occupancy, [0, 1])

        // 用户点了读取:热着也马上走。
        backfill.setExecutionMode(.userInitiated)
        await backfill.waitForArtworkFilter()
        await filter.value
        XCTAssertEqual(backfill.passGate.occupancy, [0, 0])
        backfill.refreshStatusSnapshot()
        XCTAssertEqual(backfill.remainingCount(forSource: "drive-1"), 1, "only the unread song is left for the queue")
        backfill.stop()
    }

    func testItStepsAsideForAnotherPassAndPicksUpWhereItStopped() async throws {
        let (backfill, checked) = try await makeBackfill(2_600)
        let whole = try XCTUnwrap(backfill.artworkFilterInput())
        let uninterrupted = try XCTUnwrap(MetadataBackfillService.artworkOnlyRows(whole, after: 0) { false })
        XCTAssertEqual(uninterrupted.ids, checked)
        XCTAssertNil(uninterrupted.stoppedAt)
        let firstPart = try XCTUnwrap(MetadataBackfillService.artworkOnlyRows(whole, after: 0) { true })
        XCTAssertLessThan(firstPart.ids.count, checked.count)
        XCTAssertNotNil(firstPart.stoppedAt)

        let gate = LibraryPassGate()
        var urgent: LibraryPassGate.Ticket?
        var parts = 0
        let filter = Task { @MainActor in
            await MetadataBackfillService.artworkOnlyCandidates(through: gate) {
                parts += 1
                // 头一段刚要走,界面等着的那一趟来了。
                if parts == 1 { urgent = gate.begin(as: "home") }
                return backfill.artworkFilterInput()
            }
        }
        try await until { gate.occupancy == [1, 1] }
        XCTAssertEqual(parts, 1)
        urgent?.finish()
        let candidates = await filter.value
        XCTAssertEqual(candidates, checked, "nothing is skipped or lost over the stop")
        XCTAssertEqual(parts, 2)
        XCTAssertEqual(gate.occupancy, [0, 0])
    }

    func testCancellingItFreesTheGate() async throws {
        let (backfill, _) = try await makeBackfill(20)
        let gate = LibraryPassGate(conditions: .init(isInBackground: true))
        let filter = Task { @MainActor in
            await MetadataBackfillService.artworkOnlyCandidates(through: gate) { backfill.artworkFilterInput() }
        }
        try await until { gate.load.waiting == 1 }
        filter.cancel()
        let candidates = await filter.value
        XCTAssertNil(candidates)
        XCTAssertEqual(gate.occupancy, [0, 0])
    }
}

private extension LibraryPassGate {
    /// 在走的、在排的各几趟。
    var occupancy: [Int] { [load.running, load.waiting] }
}
