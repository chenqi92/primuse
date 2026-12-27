import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// #693:音乐源回「请求太多」时,自动读标签让它歇一会儿再接着读。歇着的时候别的源照常读,歇着的歌不算失败、也不算停滞;
/// 歇完先只读一首去试;歇了几回还是不行,才和连不上的源一样先放下。
@MainActor
final class RateLimitedSourceReadingTests: LibraryReadyCatalogFixture {
    private static let atticID = "rate-limit-attic"
    private static let cellarID = "rate-limit-cellar"

    private struct Setup {
        let library: MusicLibrary
        let service: MetadataBackfillService
        let cellar: CrowdedConnector
        let atticSongs: [String]
        let cellarSongs: [String]
    }

    private var wifiOnly: Any?

    override func setUp() async throws {
        try await super.setUp()
        wifiOnly = UserDefaults.standard.object(forKey: MetadataBackfillService.wifiOnlyDefaultsKey)
        UserDefaults.standard.set(false, forKey: MetadataBackfillService.wifiOnlyDefaultsKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(wifiOnly, forKey: MetadataBackfillService.wifiOnlyDefaultsKey)
        try await super.tearDown()
    }

    /// 两个源里都是没读过标签的 MP3,会被限流的那个排在前面。
    private func makeSetup(_ name: String, attic: Int, cellar: Int) async throws -> Setup {
        let (cellarSongs, cellarConnector) = try makeSongs("\(name)-cellar", count: cellar, sourceID: Self.cellarID)
        let (atticSongs, atticConnector) = try makeSongs("\(name)-attic", count: attic, sourceID: Self.atticID)
        let library = makeLibrary()
        library.addSongs(cellarSongs, affectedSourceIDs: [Self.cellarID])
        library.addSongs(atticSongs, affectedSourceIDs: [Self.atticID])
        await assertShadowMatches(library, name)
        let sources = [
            MusicSource(id: Self.cellarID, name: "Cellar Cloud", type: .smb),
            MusicSource(id: Self.atticID, name: "Attic NAS", type: .smb),
        ]
        let manager = SourceManager(sourcesProvider: { sources }, connectorFactory: {
            $0.id == Self.cellarID ? cellarConnector : atticConnector
        })
        let service = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: manager,
            backfillableSourceIDs: { [Self.atticID, Self.cellarID] },
            storageDirectory: directory.appendingPathComponent("\(name)-state", isDirectory: true)
        ))
        service.automaticWorkIsAllowed = { true }
        service.foregroundIsActive = { true }
        try await waitUntil("the ledger is attached") { service.maintenance.isReady }
        return Setup(
            library: library, service: service, cellar: cellarConnector,
            atticSongs: atticSongs.map(\.id), cellarSongs: cellarSongs.map(\.id)
        )
    }

    private func makeSongs(_ name: String, count: Int, sourceID: String) throws -> ([Song], CrowdedConnector) {
        let root = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let songs = try (0..<count).map { index in
            let file = String(format: "%03d.mp3", index)
            let data = TagRereadBatchTests.mp3(title: "\(name) \(index)", picture: nil)
            try data.write(to: root.appendingPathComponent(file))
            var song = Song(
                id: "\(name)-\(file)", title: file, albumTitle: name, artistName: "Lin", duration: 0,
                fileFormat: .mp3, filePath: "/\(file)", sourceID: sourceID
            )
            song.fileSize = Int64(data.count)
            return song
        }
        return (songs, CrowdedConnector(sourceID: sourceID, root: root))
    }

    private func unread(_ ids: [String], _ setup: Setup) -> Int {
        ids.filter { (setup.library.storedSong(id: $0)?.duration ?? 0) <= 0 }.count
    }

    /// 当作已经歇过 `rests` 回,最后这一回也歇够了。
    private func endRest(_ setup: Setup, rests: Int = 1) {
        setup.service.rateLimitBackoff.recordSuccess(sourceID: Self.cellarID)
        for index in 0..<rests {
            let hit = setup.service.rateLimitBackoff.recordHit(
                sourceID: Self.cellarID, suggestedRetryAfter: nil, now: Date(timeIntervalSince1970: Double(index) * 1_000)
            )
            XCTAssertNotEqual(hit, .givesUp)
        }
    }

    func testOtherSourcesAreReadWhileOneIsRateLimited() async throws {
        let setup = try await makeSetup("crowded", attic: 60, cellar: 80)
        let service = setup.service
        await setup.cellar.refuse(retryAfter: 240)
        service.start()
        try await waitUntil("the other source is read to the end", timeout: .seconds(90)) { unread(setup.atticSongs, setup) == 0 }
        let asked = await setup.cellar.asked
        XCTAssertGreaterThanOrEqual(asked, 1)
        XCTAssertLessThanOrEqual(asked, 40, "the first refusal is enough, the rest of its songs are not tried")
        XCTAssertTrue(service.isRunning, "it waits for the source by itself")
        XCTAssertEqual(service.maintenance.count(.failed), 0)
        XCTAssertEqual(service.maintenance.count(.sessionGivenUp), 0)

        let batches = await setup.cellar.linkBatches
        await setup.cellar.answer(holding: true)
        endRest(setup)
        let start = ContinuousClock.now
        while await setup.cellar.asked == asked, start.duration(to: .now) < .seconds(30) { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(600))
        let probing = (asked: await setup.cellar.asked, batches: await setup.cellar.linkBatches)
        XCTAssertEqual(probing.asked, asked + 1, "one song goes first")
        XCTAssertEqual(probing.batches, batches, "and no batch of download links")

        await setup.cellar.answer(holding: false)
        try await waitUntil("the source is read to the end", timeout: .seconds(90)) { unread(setup.cellarSongs, setup) == 0 }
        try await waitUntil("the run ends", timeout: .seconds(30)) { !service.isRunning }
        XCTAssertEqual(service.maintenance.count(.failed), 0)
        XCTAssertEqual(service.maintenance.count(.sessionGivenUp), 0, "coming back to the same songs is not a stall")
        XCTAssertFalse(service.isRestingForRateLimit(Self.cellarID))
    }

    func testASourceThatStaysRateLimitedIsSetAsideInTheEnd() async throws {
        let setup = try await makeSetup("stubborn", attic: 10, cellar: 30)
        let service = setup.service
        await setup.cellar.refuse(retryAfter: 5)
        endRest(setup, rests: MetadataBackfillRateLimitState.maximumConsecutiveHits)
        service.start()
        try await waitUntil("the run ends", timeout: .seconds(90)) { !service.isRunning && unread(setup.atticSongs, setup) == 0 }
        let asked = await setup.cellar.asked
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(service.maintenance.members(.sessionGivenUp), Set(setup.cellarSongs))
        XCTAssertEqual(service.maintenance.count(.failed), 0)
        XCTAssertFalse(service.isRestingForRateLimit(Self.cellarID), "checking the source again starts over")
    }

    /// 用户点了「重新检查」:不等剩下的几分钟,当场再试。
    func testCheckingTheSourceAgainEndsTheRest() async throws {
        let setup = try await makeSetup("recheck", attic: 1, cellar: 30)
        let service = setup.service
        await setup.cellar.refuse(retryAfter: 240)
        service.start()
        try await waitUntil("the source rests", timeout: .seconds(60)) {
            service.isRestingForRateLimit(Self.cellarID) && unread(setup.atticSongs, setup) == 0
        }
        await setup.cellar.answer(holding: false)
        service.resetSourcePauses(sourceID: Self.cellarID)
        try await waitUntil("it is read to the end", timeout: .seconds(60)) { unread(setup.cellarSongs, setup) == 0 }
    }
}

/// 从一个本机目录里读的「网盘」。`refuse(retryAfter:)`:每个请求都回「请求太多」;`answer(holding:)`:又肯答了,`true` 时先不答完。
private actor CrowdedConnector: MusicSourceConnector {
    let sourceID: String
    private let root: URL
    private var retryAfter: TimeInterval?
    private var isHolding = false
    private(set) var asked = 0
    /// 成批换过几次下载链接。
    private(set) var linkBatches = 0

    init(sourceID: String, root: URL) {
        self.sourceID = sourceID
        self.root = root
    }

    func refuse(retryAfter: TimeInterval) { self.retryAfter = retryAfter }
    func answer(holding: Bool) { (retryAfter, isHolding) = (nil, holding) }

    func prefetchMetadata(paths: [String]) async { linkBatches += 1 }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }

    func localURL(for path: String) async throws -> URL {
        guard path.hasSuffix(".mp3") else { throw SourceError.fileNotFound(path) }
        asked += 1
        if let retryAfter { throw HTTPResponseFailure(statusCode: 429, retryAfter: retryAfter, isRateLimited: true) }
        while isHolding { try await Task.sleep(for: .milliseconds(10)) }
        return root.appendingPathComponent(String(path.dropFirst()))
    }

    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
