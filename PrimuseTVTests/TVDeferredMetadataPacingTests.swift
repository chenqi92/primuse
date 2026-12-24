#if os(tvOS)
import Foundation
import PrimuseKit
import XCTest
@testable import PrimuseTV

/// 扫描之后在后台补读标签:放歌时放慢,机器热了停下,凉了从停下的那首接着读。
@MainActor
final class TVDeferredMetadataPacingTests: XCTestCase {
    private actor Reads {
        private(set) var times: [TimeInterval] = []
        func read(_ song: Song) -> TVMetadataEnrichmentResult {
            times.append(ProcessInfo.processInfo.systemUptime)
            return TVMetadataEnrichmentResult(song: song, status: .enriched, errorDescription: nil, inspectionComplete: true)
        }
    }

    @MainActor
    private final class Surroundings {
        var environment = MetadataReadingEnvironment()
        /// 从第几次来问起算热的。
        var hotFromQuestion: Int?
        private var questions = 0

        func answer() -> MetadataReadingEnvironment {
            questions += 1
            var answer = environment
            if let hotFromQuestion, questions >= hotFromQuestion { answer.thermalState = .serious }
            return answer
        }
    }

    private let source = MusicSource(id: "paced", name: "Files", type: .webdav)
    private var record: URL!

    override func setUp() async throws {
        record = FileManager.default.temporaryDirectory.appendingPathComponent("tv-pacing-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: record)
        try? FileManager.default.removeItem(at: record.appendingPathExtension("log"))
    }

    private func songs(_ count: Int) -> [Song] {
        (0..<count).map {
            Song(id: "song-\($0)", title: "Track \($0)", fileFormat: .mp3, filePath: "/\($0).mp3", sourceID: source.id)
        }
    }

    private func scanner(_ surroundings: Surroundings, _ reads: Reads) -> TVSourceScanner {
        TVSourceScanner(
            metadataInspections: TVMetadataInspectionStore(url: record),
            readingEnvironment: { _ in surroundings.answer() },
            readingMode: { .automatic },
            readMetadata: { song, _, _ in await reads.read(song) }
        )
    }

    func testTheRuleIsTheOneScansFollow() {
        func step(_ thermal: MetadataReadingThermalState, playing: Bool, _ mode: MetadataReadingMode = .automatic)
            -> TVDeferredMetadataPacing.Step {
            TVDeferredMetadataPacing.step(
                environment: .init(thermalState: thermal, playbackActive: playing), preference: mode, recentProcessingDuration: 0.1
            )
        }
        XCTAssertEqual(step(.nominal, playing: false), .read(after: 0))
        XCTAssertEqual(step(.nominal, playing: true), .read(after: 1.5))
        XCTAssertEqual(step(.nominal, playing: true, .fast), .read(after: 0), "The user chose full speed")
        for playing in [false, true] {
            guard case .read(let warm) = step(.fair, playing: playing) else { return XCTFail("Warm still reads") }
            XCTAssertGreaterThan(warm, 0)
            XCTAssertEqual(step(.serious, playing: playing), .wait)
            XCTAssertEqual(step(.critical, playing: playing), .wait)
            XCTAssertEqual(step(.serious, playing: playing, .fast), .wait)
        }
    }

    func testReadingRestsBetweenSongsWhilePlaying() async throws {
        let surroundings = Surroundings(), reads = Reads()
        surroundings.environment.playbackActive = true
        try await scanner(surroundings, reads).enrichDeferredMetadata(songs: songs(3), source: source, credential: nil) { _ in }
        let times = await reads.times
        XCTAssertEqual(times.count, 3)
        for (earlier, later) in zip(times, times.dropFirst()) { XCTAssertGreaterThanOrEqual(later - earlier, 1.4) }
    }

    func testAHotDeviceStopsReadingAndContinuesOnceItCools() async throws {
        let surroundings = Surroundings(), reads = Reads()
        surroundings.hotFromQuestion = 3
        let scanner = scanner(surroundings, reads)
        var delivered: [String] = []
        let rows = songs(6)
        let task = Task {
            try await scanner.enrichDeferredMetadata(songs: rows, source: source, credential: nil) { batch in
                delivered += batch.map(\.id)
            }
        }
        for _ in 0..<2_000 where delivered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delivered, ["song-0", "song-1"], "What was read is handed over before waiting")
        try await Task.sleep(for: .milliseconds(1_500))
        let paused = await reads.times.count
        XCTAssertEqual(paused, 2, "Nothing is read while it is hot")
        surroundings.hotFromQuestion = nil
        let failures = try await task.value
        XCTAssertTrue(failures.isEmpty)
        let total = await reads.times.count
        XCTAssertEqual(total, 6, "No song is read twice or skipped")
        XCTAssertEqual(delivered, rows.map(\.id))
    }

    func testWaitingForTheDeviceToCoolCanBeCancelled() async throws {
        let surroundings = Surroundings(), reads = Reads()
        surroundings.environment.thermalState = .critical
        let scanner = scanner(surroundings, reads)
        let rows = songs(2)
        let task = Task { try await scanner.enrichDeferredMetadata(songs: rows, source: source, credential: nil) { _ in } }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled work must not report success")
        } catch is CancellationError {}
        let total = await reads.times.count
        XCTAssertEqual(total, 0)
    }
}
#endif
