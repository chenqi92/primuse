import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// I1:扫描入库的一批在主线程上不再等连接池里的读连接。真机上主线程被占住的栈停在 `GRDB.Pool.get`:连接池只有两条读连接,
/// 整库读占着它们时,入库那一批里的整表聚合与按 id 的存在性读都排在后面。这里:
/// - 用两个后台读把连接池的两条读连接都占住,在主线程上落一批两千行,必须在它们放手之前就返回,而且主线程上没有跑过
///   任何连接池里的语句(DEBUG 的跟踪记录,先用一次对照读确认这个记录真的看得到主线程上的池读);
/// - 每源歌数账本跟着每一批的改动走,与整表聚合(以前每批在主线程上做的)逐项相同,账本不可信时保留上一次的值、
///   不让可播放集合缩小,重数之后与聚合相同。
@MainActor
final class IngestWithoutPooledReadsTests: IncomingRowsTwinTestCase {
    private static let playableSource = "i1-playable"
    private static let unplayableSource = "i1-unplayable"

    override func tearDown() async throws {
        MusicLibrary.incrementalSourceCountsForTesting = true
        MusicLibrary.sourceCountRecountSpacingForTesting = nil
        LibraryCatalog.mainThreadPooledStatementsForTesting = nil
        try await super.tearDown()
    }

    /// 占住连接池读连接的后台读(放手之前不返回)。
    private final class ReaderHold: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false
        private let entered = DispatchSemaphore(value: 0)
        private let gate = DispatchSemaphore(value: 0)
        private let count: Int

        init(catalog: LibraryCatalog, count: Int) {
            self.count = count
            for _ in 0..<count {
                DispatchQueue.global().async { [entered, gate] in
                    _ = try? catalog.readingOneVersion { _ in
                        entered.signal()
                        gate.wait()
                    }
                }
            }
        }

        func waitUntilHeld() -> Bool {
            for _ in 0..<count where entered.wait(timeout: .now() + 10) != .success { return false }
            return true
        }

        /// 兜底:测试出了问题(入库的一批排在读连接后面)时到点放手,不让测试一直挂着。
        func releaseAfter(_ seconds: Double) {
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in release() }
        }

        func release() {
            let first = lock.withLock { () -> Bool in
                defer { released = true }
                return !released
            }
            if first { for _ in 0..<count { gate.signal() } }
        }

        var isReleased: Bool { lock.withLock { released } }
    }

    private func launchedLibrary(_ name: String) async throws -> MusicLibrary {
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name))
        return try await launchedLibrary(from: storage)
    }

    private func launchedLibrary(from storage: URL) async throws -> MusicLibrary {
        let library = await launch(storage, unloaded: true)
        try await waitUntilUsable(library)
        await library.waitForCatalogMirror()
        // 账本由一次权威读播种(启动时的刷新也会播;这里显式做一次,不依赖那个时序)。
        library.refreshSourceCounts(publishing: .lookup)
        return library
    }

    private func settledCatalog(_ library: MusicLibrary) async throws -> LibraryCatalog {
        await library.waitForCatalogMirror()
        let host = try XCTUnwrap(library.catalogHost)
        let acknowledged = await host.pendingWrites.waitUntilAcknowledged(through: host.pendingWrites.lastSequence, timeout: .seconds(20))
        XCTAssertTrue(acknowledged, "the catalog acknowledged every write")
        await host.mirror.waitUntilIdle()
        return try XCTUnwrap(host.mirror.caughtUpCatalog)
    }

    private func ingest(_ library: MusicLibrary, _ rows: [Song], sources: Set<String>? = nil) {
        library.addSongs(
            rows, affectedSourceIDs: sources ?? Set(rows.map(\.sourceID)), notifyRemovals: false,
            pruneMissingSongs: false, indexMaintenance: .deferredIncremental
        )
    }

    private func newRows(_ prefix: String, count: Int, source: String = sourceA) -> [Song] {
        (0..<count).map { index in
            Self.row(
                "\(prefix)-\(index)", "Track \(index)", album: "Album \(index / 20)", artist: "Artist \(index / 50)",
                path: "/Music/\(prefix)/\(index).flac", source: source
            )
        }
    }

    private func positive(_ counts: [String: Int]) -> [String: Int] { counts.filter { $0.value > 0 } }

    // MARK: Test A: the batch does not wait for a pooled reader

    func testIngestDoesNotWaitForThePooledReaders() async throws {
        let library = try await launchedLibrary("i1-starved")
        let catalog = try XCTUnwrap(library.catalogHost?.mirror.caughtUpCatalog)
        let memberIDs = Self.fixture(prefix: "i1-starved").prefix(6).map(\.id)
        // 歌单成员与最近播放都有,「还在不在曲库里」的核对才会去问目录;成员变了,歌单清理也不再是「核对过」。
        library.playlistSongIDs = ["i1-list": memberIDs]
        library.recentPlaybackSongIDs = Array(memberIDs.prefix(3))

        // 对照:主线程上的一次池读必须出现在记录里(没有它,下面「记录为空」什么也证明不了)。
        LibraryCatalog.mainThreadPooledStatementsForTesting = []
        _ = try catalog.songCount(.everything)
        XCTAssertFalse(
            (LibraryCatalog.mainThreadPooledStatementsForTesting ?? []).isEmpty,
            "the trace sees a pooled read taken on the main thread"
        )

        // 第一批:两千行新歌;第二批:其中一千行改了标题(已有的行 → 按 id 读行号)。
        let fresh = newRows("i1-starved-new", count: 2_000)
        var changed = Array(fresh.prefix(1_000))
        for index in changed.indices { changed[index].title = "Changed \(index)" }
        for (name, rows) in [("new rows", fresh), ("changed rows", changed)] {
            if name == "changed rows" { _ = try await settledCatalog(library) }
            let hold = ReaderHold(catalog: catalog, count: LibraryScale.maximumReaderCount)
            XCTAssertTrue(hold.waitUntilHeld(), "both pooled readers are taken")
            hold.releaseAfter(8)
            LibraryCatalog.mainThreadPooledStatementsForTesting = []
            ingest(library, rows)
            let returnedBeforeRelease = !hold.isReleased
            let pooledOnMain = LibraryCatalog.mainThreadPooledStatementsForTesting ?? []
            hold.release()
            XCTAssertTrue(returnedBeforeRelease, "\(name): the batch returned while both pooled readers were still held")
            XCTAssertEqual(pooledOnMain, [], "\(name): no pooled statement ran on the main thread")
        }

        // 账本给出的数与整表聚合相同。
        let catalogAfter = try await settledCatalog(library)
        await library.waitForSourceCountRecount()
        XCTAssertEqual(positive(library.songCountsBySourceID()), positive(try catalogAfter.songCountsBySource(.everything)))
    }

    // MARK: Test C: the ledger publishes what the per-batch aggregate published

    private struct Step {
        let name: String
        let run: @MainActor (MusicLibrary) -> Void
    }

    private func steps(_ prefix: String) -> [Step] {
        let a1 = Self.row("\(prefix)-a1", "A1", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/1.flac")
        let a2 = Self.row("\(prefix)-a2", "A2", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/2.flac")
        let p1 = Self.row("\(prefix)-p1", "P1", album: "Fresh", artist: "Nova", path: "/Music/Nova/Fresh/3.flac", source: Self.playableSource)
        let u1 = Self.row("\(prefix)-u1", "U1", album: nil, artist: nil, path: "", source: Self.unplayableSource, duration: 0)
        var a1Retitled = a1
        a1Retitled.title = "A1 retitled"
        var a2Moved = a2
        a2Moved.sourceID = Self.playableSource
        var a2Gone = a2Moved
        a2Gone.duration = 0
        a2Gone.filePath = ""
        var p1Twice = p1
        p1Twice.title = "P1 again"
        return [
            Step(name: "new rows in three sources") { self.ingest($0, [a1, a2, p1, u1]) },
            Step(name: "a content change") { self.ingest($0, [a1Retitled]) },
            Step(name: "a row changes source") { self.ingest($0, [a2Moved]) },
            Step(name: "a playable row becomes unplayable") { self.ingest($0, [a2Gone]) },
            Step(name: "the same id twice in one batch") { self.ingest($0, [p1, p1Twice]) },
            Step(name: "the only playable row of a source is deleted") { _ = $0.deleteSong(p1Twice) },
            Step(name: "an unplayable-only source is deleted") { _ = $0.deleteSong(u1) },
        ]
    }

    private struct Observed: Equatable {
        var totals: [String: Int]
        var playable: Set<String>
        var members: [String: [String]]
        var recent: [String]
    }

    private func runSequence(incremental: Bool, name: String) async throws -> [(step: String, immediate: [String: Int], settled: Observed)] {
        MusicLibrary.incrementalSourceCountsForTesting = incremental
        MusicLibrary.sourceCountRecountSpacingForTesting = .zero
        let storage = try await fixtureDirectory(name, songs: Self.fixture(prefix: name))
        let library = try await launchedLibrary(from: storage)
        let memberIDs = Self.fixture(prefix: name).prefix(5).map(\.id)
        library.playlistSongIDs = ["i1-list": memberIDs + ["\(name)-a1"]]
        library.recentPlaybackSongIDs = Array(memberIDs.prefix(3)) + ["\(name)-a1"]
        var observed: [(step: String, immediate: [String: Int], settled: Observed)] = []
        for step in steps(name) {
            step.run(library)
            let immediate = positive(library.songCountBySourceID)
            _ = try await settledCatalog(library)
            await library.waitForSourceCountRecount()
            library.refreshSourceCounts(publishing: .lookup)
            observed.append((step.name, immediate, Observed(
                totals: positive(library.songCountBySourceID), playable: library.sourceIDsWithPlayableSongs,
                members: library.playlistSongIDs, recent: library.recentPlaybackSongIDs
            )))
        }
        return observed
    }

    /// 同样的几批交给两个同一份目录起步的库,一个走账本、一个照旧每批整表聚合:每一批之后的按源总数(落盘之前就要对)、
    /// 落定之后的总数、可播放的源、歌单成员与最近播放都相同。
    func testTheLedgerPublishesWhatThePerBatchAggregatePublished() async throws {
        let incremental = try await runSequence(incremental: true, name: "i1-ledger")
        let aggregate = try await runSequence(incremental: false, name: "i1-aggregate")
        XCTAssertEqual(incremental.count, aggregate.count)
        func normalized(_ prefix: String, _ text: String) -> String { text.replacingOccurrences(of: prefix, with: "p") }
        for (left, right) in zip(incremental, aggregate) {
            XCTAssertEqual(left.step, right.step)
            // 夹具里源 A/B 与新来的两个源的 id 在两个库里相同;歌曲 id 带库名前缀,比较前换掉。
            XCTAssertEqual(left.immediate, right.immediate, "\(left.step): totals before the catalog settles")
            XCTAssertEqual(left.settled.totals, right.settled.totals, "\(left.step): settled totals")
            XCTAssertEqual(left.settled.playable, right.settled.playable, "\(left.step): playable sources")
            XCTAssertEqual(
                left.settled.members.mapValues { $0.map { normalized("i1-ledger", $0) } },
                right.settled.members.mapValues { $0.map { normalized("i1-aggregate", $0) } }, "\(left.step): playlist members"
            )
            XCTAssertEqual(
                left.settled.recent.map { normalized("i1-ledger", $0) },
                right.settled.recent.map { normalized("i1-aggregate", $0) }, "\(left.step): recent playback"
            )
        }
    }

    // MARK: Test D: ledger against the aggregate, invalidation, "invalid keeps the last value"

    private struct Lcg {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    func testTheLedgerFollowsRandomBatchesLikeTheAggregate() async throws {
        let library = try await launchedLibrary("i1-random")
        let sources = [Self.sourceA, Self.sourceB, Self.playableSource, Self.unplayableSource]
        var generator = Lcg(state: 20_261_201)
        var live: [String: Song] = [:]
        var compared = 0
        for step in 0..<80 {
            switch generator.next(3) {
            case 0 where !live.isEmpty:
                let id = live.keys.sorted()[generator.next(live.count)]
                var song = live[id]!
                song.sourceID = sources[generator.next(sources.count)]
                if generator.next(2) == 0 { song.duration = 0; song.filePath = "" }
                live[id] = song
                ingest(library, [song])
            case 1 where !live.isEmpty:
                let id = live.keys.sorted()[generator.next(live.count)]
                _ = library.deleteSong(live[id]!)
                live[id] = nil
            default:
                let source = sources[generator.next(sources.count)]
                let playable = generator.next(4) != 0
                let song = Self.row(
                    "i1-random-\(step)", "R\(step)", album: "Random", artist: "Nova",
                    path: playable ? "/Music/random/\(step).flac" : "", source: source, duration: playable ? 200 : 0
                )
                live[song.id] = song
                ingest(library, [song])
            }
            // 账本中途被镜像的对账作废时值只是「上一次的值」,那几步不比;比过的步数要够多,否则这个测试什么也没验证。
            if library.sourceCountLedger.valid {
                let lookup = try XCTUnwrap(library.lookupOutsideTheModel)
                XCTAssertEqual(
                    positive(library.songCountBySourceID), positive(try lookup.songCountsBySource()),
                    "step \(step): totals equal the overlay-aware aggregate"
                )
                compared += 1
            }
            if step % 10 == 9, library.sourceCountLedger.valid {
                let catalog = try await settledCatalog(library)
                let separate = try catalog.songCountsBySource(LibrarySongScope(includesDisabledSources: false, playableOnly: true))
                if library.sourceCountLedger.valid {
                    XCTAssertEqual(
                        library.sourceIDsWithPlayableSongs, Set(separate.filter { $0.value > 0 }.keys),
                        "step \(step): playable sources equal the catalog's"
                    )
                }
            }
        }
        XCTAssertGreaterThanOrEqual(compared, 60, "the ledger was trusted for most steps")
    }

    func testAnInvalidLedgerKeepsTheLastValuesAndNeverShrinksThePlayableSet() async throws {
        MusicLibrary.sourceCountRecountSpacingForTesting = .zero
        let library = try await launchedLibrary("i1-invalid")
        ingest(library, newRows("i1-invalid-a", count: 3))
        _ = try await settledCatalog(library)
        await library.waitForSourceCountRecount()
        library.refreshSourceCounts(publishing: .lookup)
        let knownTotals = library.songCountBySourceID
        let knownPlayable = library.sourceIDsWithPlayableSongs
        XCTAssertTrue(knownPlayable.contains(Self.sourceA))

        // 账本被作废(例如停用的源变了)之后落一批:总数不动(上一次的值),可播放集合不缩小,新来的可播放源算有。
        library.invalidateSourceCountLedger()
        let more = newRows("i1-invalid-b", count: 2, source: Self.playableSource)
        ingest(library, more)
        XCTAssertEqual(library.songCountBySourceID, knownTotals, "the last published totals stay until the recount")
        XCTAssertTrue(knownPlayable.isSubset(of: library.sourceIDsWithPlayableSongs), "the playable set does not shrink")
        XCTAssertTrue(library.sourceIDsWithPlayableSongs.contains(Self.playableSource), "a new playable source counts at once")
        XCTAssertEqual(library.ledgerSongCountsBySourceID(), positive(knownTotals), "the ledger answers with its last value")

        // 重数之后与聚合相同。
        let catalog = try await settledCatalog(library)
        await library.waitForSourceCountRecount()
        XCTAssertEqual(positive(library.songCountBySourceID), positive(try catalog.songCountsBySource(.everything)))
        let exact = await library.settledSongCount(forSourceID: Self.playableSource)
        XCTAssertEqual(exact, 2)
    }

    /// 一批超过物化上限的行:原来的行读不全,账本不跟,等重数。
    func testABatchOverTheMaterializationCapInvalidatesTheLedgerAndIsRecounted() async throws {
        MusicLibrary.sourceCountRecountSpacingForTesting = .zero
        let library = try await launchedLibrary("i1-big")
        let rows = newRows("i1-big", count: LibraryScale.maxMaterializedRows + 1, source: Self.playableSource)
        ingest(library, rows)
        XCTAssertTrue(library.sourceIDsWithPlayableSongs.contains(Self.playableSource), "the monotone half still applies")
        let catalog = try await settledCatalog(library)
        await library.waitForSourceCountRecount()
        XCTAssertEqual(library.songCountBySourceID[Self.playableSource], LibraryScale.maxMaterializedRows + 1)
        XCTAssertEqual(positive(library.songCountBySourceID), positive(try catalog.songCountsBySource(.everything)))
    }

    // MARK: The delta itself

    func testTheDeltaFollowsTheRowsAndGivesUpWhereItCannotBeExact() {
        func song(_ id: String, _ source: String, playable: Bool = true) -> Song {
            Self.row(id, id, album: nil, artist: nil, path: playable ? "/x/\(id).flac" : "", source: source, duration: playable ? 100 : 0)
        }
        let disabled: Set<String> = [Self.sourceB]
        let moved = song("m", "s2")
        let delta = SourceCountDelta.make(
            upserts: [song("n", "s1"), moved, song("f", "s1", playable: false), song("d", Self.sourceB)],
            previousRows: [nil, song("m", "s1"), song("f", "s1"), nil],
            removedRows: [song("x", "s1"), song("y", Self.sourceB)],
            hasRenames: false, hasExclusions: false, disabled: disabled
        )
        XCTAssertTrue(delta.isKnown)
        // s1: +n, -m(moved away), f stays but becomes unplayable, -x;  s2: +m;  B: +d, -y (totals only).
        XCTAssertEqual(delta.totals, ["s1": 1 - 1 + 0 - 1, "s2": 1, Self.sourceB: 0])
        XCTAssertEqual(delta.playable, ["s1": 1 - 1 - 1 - 1, "s2": 1])
        XCTAssertEqual(delta.gainedPlayable, ["s1", "s2"], "a disabled source never gains")

        func unknown(_ delta: SourceCountDelta, _ why: String) {
            XCTAssertFalse(delta.isKnown, why)
            XCTAssertEqual(delta.gainedPlayable, ["s1"], "\(why): the monotone half survives")
        }
        let one = [song("n", "s1")]
        unknown(SourceCountDelta.make(upserts: one, previousRows: [nil], removedRows: [], hasRenames: true,
                                      hasExclusions: false, disabled: disabled), "a rename")
        unknown(SourceCountDelta.make(upserts: one, previousRows: [nil], removedRows: [], hasRenames: false,
                                      hasExclusions: true, disabled: disabled), "device-local exclusions")
        unknown(SourceCountDelta.make(upserts: one, previousRows: nil, removedRows: [], hasRenames: false,
                                      hasExclusions: false, disabled: disabled), "the previous rows could not be read")
        unknown(SourceCountDelta.make(upserts: one, previousRows: [nil], removedRows: nil, hasRenames: false,
                                      hasExclusions: false, disabled: disabled), "the removed rows could not be read")
        unknown(SourceCountDelta.make(upserts: one + one, previousRows: [nil, nil], removedRows: [], hasRenames: false,
                                      hasExclusions: false, disabled: disabled), "the same id twice")
        unknown(SourceCountDelta.make(upserts: one, previousRows: [nil], removedRows: [song("n", "s1")], hasRenames: false,
                                      hasExclusions: false, disabled: disabled), "an id both written and removed")
    }
}
