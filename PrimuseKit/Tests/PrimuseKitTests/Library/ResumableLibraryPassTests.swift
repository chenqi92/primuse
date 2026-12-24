import Foundation
import Testing
@testable import PrimuseKit

/// 切标签页、打开播放页打断的整库遍历:停在两批之间、留着走到哪儿,输入没变就接着走,每一批只读一次;停着的时候不占准入。
@Suite("Resumable library passes")
struct ResumableLibraryPassTests {
    private typealias Pass = ResumableLibraryPass<String, Int, LibraryCatalogWalk<[Int32]>>

    /// 走一遍 `library`,记下看过的行号;`Start` 是第几次从头走。
    private final class Walker {
        let pass: Pass
        /// 连着临时目录一起拿着,用完才删。
        var library: TemporaryCatalog
        private let rowsSeen = Rows()
        var visited: [Int32] { rowsSeen.seen }
        private(set) var walksStarted = 0
        private(set) var lastStart: Int?

        init(_ library: TemporaryCatalog, in shelf: ParkedLibraryWalks, hold: Duration = ParkedLibraryWalks.holdTime) {
            self.library = library
            pass = Pass(in: shelf, hold: hold)
        }

        /// 看过 `batches` 批之后叫停(nil:不停);叫停的那一刻先做 `whenStopped`。
        func run(_ key: String = "monday", batches: Int? = nil, whenStopped: () -> Void = {}) throws -> [Int32]? {
            var asked = 0
            let finished = try pass.run(key, in: library.catalog, shouldStop: {
                asked += 1
                guard let batches, asked > batches else { return false }
                whenStopped()
                return true
            }, start: {
                walksStarted += 1
                return (walksStarted, walk())
            })
            lastStart = finished?.start
            return finished?.output
        }

        private func walk() -> LibraryCatalogWalk<[Int32]> {
            let (rows, all) = (Rows(), rowsSeen)
            return LibraryCatalogWalk(.visibleMusic) { rowid, _ in
                rows.seen.append(rowid)
                all.seen.append(rowid)
            } finish: { _ in rows.seen }
        }
    }

    private final class Rows {
        var seen: [Int32] = []
    }

    private static let batch = LibraryCatalogWalk<[Int32]>.batchSize

    private static func song(_ index: Int) -> Song {
        Song(
            id: "harbor-\(index)", title: "Track \(index)", albumID: "album-\(index / 10)", albumTitle: "Harbour \(index / 10)",
            artistName: "Nora Sample", trackNumber: index % 10 + 1, duration: 200, fileFormat: .flac,
            filePath: "/Music/Harbour \(index / 10)/\(index).flac", sourceID: "nas",
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
        )
    }

    /// 两批半。
    private static func library() throws -> (temporary: TemporaryCatalog, rowids: [Int32]) {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: (0..<(batch * 5 / 2)).map(song))
        var rowids: [Int32] = []
        try temporary.catalog.forEachSong(.visibleMusic) { rowid, _ in
            rowids.append(rowid)
            return true
        }
        #expect(rowids.count == batch * 5 / 2)
        return (temporary, rowids)
    }

    @Test func aStoppedPassGoesOnAndReadsEachBatchOnce() throws {
        let (temporary, rowids) = try Self.library()
        let walker = Walker(temporary, in: ParkedLibraryWalks())
        #expect(try walker.run(batches: 0) == nil, "cancelled before it read anything")
        #expect(walker.visited.isEmpty)
        for stop in 1...2 {
            #expect(try walker.run(batches: 1) == nil)
            #expect(walker.pass.holdsWalk)
            #expect(walker.visited.count == stop * Self.batch, "stops at the end of the batch it was in")
        }
        #expect(try walker.run() == rowids)
        #expect(walker.visited == rowids, "no batch is read twice, none is skipped")
        #expect(walker.lastStart == 1, "the result still says when the walk began")

        // 走完了、调用方正好在这时被打断没用上:下一次直接给,不再读。用上之后才放。
        #expect(try walker.run() == rowids)
        #expect(walker.visited == rowids)
        walker.pass.finishedWalkWasUsed()
        #expect(!walker.pass.holdsWalk)
        #expect(try walker.run() == rowids)
        #expect(walker.walksStarted == 2)
        #expect(walker.lastStart == 2)
    }

    @Test func changedInputsStartOver() throws {
        let (temporary, rowids) = try Self.library()
        let walker = Walker(temporary, in: ParkedLibraryWalks())

        // 换了一天、换了设置。
        #expect(try walker.run("monday", batches: 1) == nil)
        #expect(try walker.run("tuesday") == rowids)
        #expect(walker.walksStarted == 2)
        #expect(walker.visited.count == Self.batch + rowids.count)
        walker.pass.finishedWalkWasUsed()

        // 停着的时候曲库里多了一首、有一首换了流派。
        var retagged = Self.song(3)
        retagged.genre = "Jazz"
        for change in [Self.song(90_000), retagged] {
            let before = walker.walksStarted
            #expect(try walker.run(batches: 1) == nil)
            try temporary.catalog.apply(upserts: [change])
            #expect(try walker.run()?.count == rowids.count + 1)
            #expect(walker.walksStarted == before + 2)
            walker.pass.finishedWalkWasUsed()
        }

        // 换了一份目录。
        #expect(try walker.run(batches: 1) == nil)
        let (other, otherRowids) = try Self.library()
        walker.library = other
        let before = walker.walksStarted
        #expect(try walker.run() == otherRowids)
        #expect(walker.walksStarted == before + 1)
    }

    /// 停着的一趟是一件已经结束的任务:准入空着,用户点的、别的后台任务都马上能开,走完自己的整库也不碰它。
    @Test func aStoppedPassBlocksNobody() async throws {
        let (temporary, rowids) = try Self.library()
        let gate = LibraryPassGate()
        let stopped = Walker(temporary, in: ParkedLibraryWalks())
        let ticket = try #require(gate.beginIfFree(as: "harbor"))
        #expect(try stopped.run(batches: 1) == nil)
        ticket.pause()
        #expect(stopped.pass.holdsWalk)
        #expect(gate.load == .init(running: 0, waiting: 0))

        let user = gate.begin(as: "search")
        #expect(try Walker(temporary, in: ParkedLibraryWalks()).run() == rowids)
        user.finish()
        let other = try #require(await gate.admit(.passive, as: "meadow"))
        #expect(try Walker(temporary, in: ParkedLibraryWalks()).run() == rowids)
        other.finish()

        let again = try #require(await gate.admit(.refreshing, as: "harbor"))
        #expect(try stopped.run() == rowids)
        again.finish()
        #expect(stopped.visited == rowids, "it went on from where it stopped")
    }

    /// 两处同时来走同一种:停着的只交给先来的那一处,另一处自己从头走。
    @Test func aStoppedWalkIsHandedToOneCaller() throws {
        let (temporary, rowids) = try Self.library()
        let walker = Walker(temporary, in: ParkedLibraryWalks())
        #expect(try walker.run(batches: 1) == nil)
        var second: [Int32]?
        let first = try walker.pass.run("monday", in: temporary.catalog, shouldStop: {
            if second == nil { second = try? walker.run() }
            return false
        }, start: {
            Issue.record("the stopped walk was not taken")
            throw CancellationError()
        })
        #expect(first?.output == rowids)
        #expect(second == rowids)
        #expect(walker.walksStarted == 2)
    }

    @Test func theBackgroundAndMemoryPressureTakeTheMemoryBack() throws {
        let (temporary, rowids) = try Self.library()
        let shelf = ParkedLibraryWalks()
        let walker = Walker(temporary, in: shelf)

        #expect(try walker.run(batches: 1) == nil)
        shelf.releaseAll()
        #expect(!walker.pass.holdsWalk)
        #expect(try walker.run(batches: 1) == nil)
        #expect(walker.walksStarted == 2)

        // 正在走的那一趟是在告警之前开始的:停下之后也不留。
        #expect(try walker.run(batches: 1, whenStopped: { shelf.releaseAll() }) == nil)
        #expect(!walker.pass.holdsWalk)

        // 在后台停下的不留,回到前台之后照常留。
        shelf.close()
        #expect(try walker.run(batches: 1) == nil)
        #expect(!walker.pass.holdsWalk)
        shelf.open()
        #expect(try walker.run(batches: 1) == nil)
        #expect(walker.pass.holdsWalk)
        shelf.close()
        #expect(!walker.pass.holdsWalk)
        shelf.open()
        #expect(try walker.run() == rowids)
    }

    @Test func aStoppedPassIsNotKeptForever() async throws {
        let (temporary, _) = try Self.library()
        let walker = Walker(temporary, in: ParkedLibraryWalks(), hold: .milliseconds(50))
        #expect(try walker.run(batches: 1) == nil)
        for _ in 0..<500 where walker.pass.holdsWalk { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!walker.pass.holdsWalk)
    }

    /// 前台也只留两趟,舍走得最少的。
    @Test func onlyTheFarthestPassesAreKept() throws {
        let (temporary, _) = try Self.library()
        let shelf = ParkedLibraryWalks()
        let walkers = (0..<3).map { _ in Walker(temporary, in: shelf) }
        for (walker, batches) in zip(walkers, [2, 1, 2]) {
            #expect(try walker.run(batches: batches) == nil)
        }
        #expect(walkers.map(\.pass.holdsWalk) == [true, false, true])
    }

    @Test func severalScopesAreReadOneAfterTheOther() throws {
        let (temporary, rowids) = try Self.library()
        let rows = Rows()
        typealias Walk = LibraryCatalogWalk<[Int32]>
        let walk = Walk([
            Walk.Leg(.visibleMusic) { rowid, _ in rows.seen.append(rowid) },
            Walk.Leg(.visibleMusic) { rowid, _ in rows.seen.append(-rowid) },
        ]) { _ in rows.seen }.finishing { seen, _ in seen + [0] }
        var stops = 0
        var output: [Int32]?
        while output == nil, stops < 20 {
            stops += 1
            var asked = 0
            output = try walk.advance(in: temporary.catalog) {
                asked += 1
                return asked > 1
            }
        }
        #expect(output == rowids + rowids.map { -$0 } + [0])
        #expect(walk.rowsRead == rowids.count * 2)
        #expect(walk.isFinished)
        #expect(stops > 5)
    }
}
