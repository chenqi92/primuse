import Foundation
import os
import PrimuseKit
import SQLite3
import XCTest
@testable import Primuse

/// 数剩余只读还有事的那几行:随便改什么(歌、逐首的账、设置、还在路上的写入、重新启动),数出来的每一项都与从头数整库相同;
/// 没有变化的重新启动一首都不走;接不上账时照旧整库数。最怕的是还有歌没读、却说一首不剩。
@MainActor
final class RemainingRowsLedgerTests: XCTestCase {
    typealias Flags = MetadataBackfillMaintenanceFlags
    typealias Service = MetadataBackfillService

    private static let closed: Flags = [.titleChecked, .albumArtistChecked, .artistChecked, .artworkGivenUp]
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RemainingRows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    /// 一份曲库目录、逐首的账、各项设置和还在路上的写入。同一份输入既接着账数,也从头数。
    @MainActor
    private final class Bench {
        let catalog: LibraryCatalog
        var store: MetadataBackfillMaintenanceStore
        var tracking = RemainingRowsTracking()
        var maximumRows = LibraryInspectionLedger.maximumRows
        var checkpointRows = 50_000
        var sources: Set<String> = ["drive", "nas", "server"]
        var bareOnly: Set<String> = ["nas"]
        var codecOnly: Set<String> = ["server"]
        var disabled: Set<String> = []
        var failures: [String: Int] = [:]
        var waitsForWiFi = false
        var spokenWord: Set<String> = []
        var excluded: Set<String> = []
        /// 「不放进资料库」的文件夹标签(#651)。
        var hiddenFolders: SpokenWordFolderRules?
        var pending: [String: LibrarySongOverlay.Lookup] = [:]

        init(at folder: URL) async throws {
            catalog = try LibraryCatalog(path: folder.appendingPathComponent("library-catalog.sqlite").path)
            try catalog.markAuthoritative()
            store = MetadataBackfillMaintenanceStore(storage: .catalog)
            try await store.attach(catalog: catalog, reader: try catalog.makeMaintenanceReader())
        }

        /// 重新启动:内存里的都没了,目录里的还在。
        func relaunch() async throws {
            await store.flushNow()
            store = MetadataBackfillMaintenanceStore(storage: .catalog)
            try await store.attach(catalog: catalog, reader: try catalog.makeMaintenanceReader())
            tracking = RemainingRowsTracking()
            (tracking.maximumRows, tracking.checkpointRows) = (maximumRows, checkpointRows)
        }

        /// 看到第 `stop` 首时进程没了:只有途中存过的那一份留下。
        func relaunchDuringACount(after stop: Int) async throws {
            var doomed = tracking
            (doomed.maximumRows, doomed.checkpointRows) = (maximumRows, checkpointRows)
            doomed.loadIfNeeded(from: catalog)
            var seen = 0
            try doomed.walk(catalog, rules: rules, pending: Array(pending.keys)) { _, _ in
                seen += 1
                return seen < stop
            }
            await doomed.writer.settle()
            try await relaunch()
        }

        func input(tracked: Bool) -> Service.RemainingCountsInput {
            let hidden = self.excluded
            return Service.RemainingCountsInput(
                sourceIDs: sources, bareOnlySourceIDs: bareOnly, containerCodecOnlySourceIDs: codecOnly, songs: [],
                disabledSourceIDs: disabled, maintenance: store, sourceTransientFailureCounts: failures,
                isWaitingForWiFi: waitsForWiFi, spokenWordSongIDs: spokenWord, displaySourceID: nil,
                catalog: Service.CatalogRemainingCountsSource(catalog: catalog, pending: pending, hiddenFolders: hiddenFolders) { !hidden.contains($0.id) },
                requiresCatalog: true, tracking: tracked ? tracking : nil
            )
        }

        func count() async -> Service.RemainingCountsComputation {
            let result = await Service.countRemainingRows(input(tracked: true))
            tracking.adopt(result.tracking)
            await tracking.writer.settle()
            return result
        }

        func countWhole() -> Service.RemainingCountsComputation {
            Service.computeRemainingCounts(input(tracked: false))
        }

        var rules: [String: Int] { Service.rowRules(of: sources, bareOnly: bareOnly, containerCodecOnly: codecOnly) }
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// 时长、封面、歌手、专辑、格式各有各没有的几种歌。
    private static func song(_ id: String, shape: Int, source: String) -> Song {
        func has(_ bit: Int) -> Bool { shape & bit != 0 }
        let formats: [AudioFormat] = [.flac, .mp3, .m4a, .wav]
        let format = formats[(shape / 16) % formats.count]
        var song = Song(
            id: id, title: "Lantern \(id)", duration: has(4) ? 200 : 0, fileFormat: format,
            filePath: "/Music/\(id).\(format.rawValue)", sourceID: source, bitRate: 256,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000)
        )
        if has(1) { song.albumTitle = "Harbour Lights" }
        if has(2) { song.artistName = "Mira Sol" }
        if has(1), has(2) { song.albumArtistName = "Mira Sol" }
        if has(8) { song.coverArtFileName = "\(id).jpg" }
        if has(32) { song.bitDepth = 24 }
        if has(64), format == .m4a { song.audioCodec = .aac }
        if has(128) { song.effectiveBitDepth = 24 }
        return song
    }

    private func assertSame(
        _ counted: Service.RemainingCountsComputation, _ whole: Service.RemainingCountsComputation,
        inOrder: Bool = true, _ step: String, line: UInt = #line
    ) {
        XCTAssertFalse(counted.catalogUnanswered, step, line: line)
        XCTAssertEqual(counted.remainingBySource, whole.remainingBySource, "\(step): remaining", line: line)
        XCTAssertEqual(counted.deferredBySource, whole.deferredBySource, "\(step): deferred", line: line)
        XCTAssertEqual(counted.statusBySource, whole.statusBySource, "\(step): status", line: line)
        XCTAssertEqual(counted.summaries, whole.summaries, "\(step): summaries", line: line)
        XCTAssertEqual(
            [counted.remainingTotal, counted.deferredTotal, counted.statusTotal, counted.failedTotal],
            [whole.remainingTotal, whole.deferredTotal, whole.statusTotal, whole.failedTotal], "\(step): totals", line: line
        )
        if inOrder { XCTAssertEqual(counted.displayItemsSignature, whole.displayItemsSignature, "\(step): listed rows", line: line) }
    }

    // MARK: - Same numbers as a full count

    /// 标成「不放进资料库」的文件夹不计数;账照样把里面的行判过,改回来时不用把整库重看一遍。
    func testAFolderKeptOutOfTheLibraryIsNotCountedAndComesBackWithoutAFullRead() async throws {
        let bench = try await Bench(at: root)
        let drive = LibraryFolderSourceDescriptor(source: MusicSource(id: "drive", name: "Drive", type: .smb))
        func rules(_ tags: [String: [String: ListeningContentKind]]) -> LibraryGroupingConfiguration {
            .init(classification: .init(folderRules: SpokenWordFolderRules(folderTags: tags, sources: [drive])))
        }
        func row(_ id: String, _ folder: String) -> Song {
            Song(id: id, title: "Lantern \(id)", fileFormat: .flac, filePath: "\(folder)/\(id).flac", sourceID: "drive")
        }
        let samples = ["drive": ["/Samples": ListeningContentKind.excluded]]
        try bench.catalog.setGroupingConfiguration(rules(samples))
        bench.hiddenFolders = SpokenWordFolderRules(folderTags: samples, sources: [drive])
        _ = try bench.catalog.apply(upserts: [row("a", "/Music"), row("b", "/Samples"), row("c", "/Samples")])

        let hidden = await bench.count()
        assertSame(hidden, bench.countWhole(), "with the folder left out")
        XCTAssertEqual(hidden.remainingTotal, 1, "only the song outside the folder waits to be read")
        XCTAssertEqual(bench.tracking.ledger?.rowCount, 3, "the rows inside are judged all the same")

        _ = try bench.catalog.apply(upserts: [row("d", "/Samples")])
        bench.pending = ["e": .present(row("e", "/Samples")), "f": .present(row("f", "/Music"))]
        let added = await bench.count()
        assertSame(added, bench.countWhole(), inOrder: false, "a new song inside and two still on their way")
        XCTAssertEqual(added.remainingTotal, 2)
        bench.pending = [:]

        XCTAssertEqual(try bench.catalog.reclassifyTaggedFolders(to: rules([:])), 3)
        bench.hiddenFolders = nil
        let shown = await bench.count()
        assertSame(shown, bench.countWhole(), inOrder: false, "the folder is back")
        XCTAssertEqual(shown.remainingTotal, 4)
        XCTAssertFalse(bench.tracking.readWholeLibrary, "nothing is looked through again")
    }

    /// 一步改一样,每一步之后接着账数与从头数比。
    func testEveryKindOfChangeGivesTheNumbersOfAFullCount() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<40).map { Self.song("s\($0)", shape: 255, source: ["drive", "nas", "server"][$0 % 3]) })
        bench.store.update((0..<40).map { "s\($0)" }, .init(setFlags: Self.closed))
        await bench.store.flushNow()
        func check(_ step: String, remaining: Int, line: UInt = #line) async {
            let counted = await bench.count()
            assertSame(counted, bench.countWhole(), inOrder: false, step, line: line)
            XCTAssertEqual(counted.remainingTotal, remaining, step, line: line)
        }
        await check("everything read", remaining: 0)
        XCTAssertTrue(bench.tracking.readWholeLibrary, "the first count goes through everything")

        _ = try bench.catalog.apply(upserts: [Self.song("new", shape: 0, source: "drive")])
        await check("a song added", remaining: 1)
        XCTAssertFalse(bench.tracking.readWholeLibrary)
        XCTAssertLessThanOrEqual(bench.tracking.rowsRead, 2)
        _ = try bench.catalog.apply(upserts: [], renaming: ["new": "renamed", "s3": "s3-renamed"])
        await check("two songs renamed: their flags stay under the old ids", remaining: 2)
        _ = try bench.catalog.apply(upserts: [Self.song("s6", shape: 4, source: "drive")])
        await check("a song lost its cover", remaining: 2)
        bench.store.update("s6", .init(clearFlags: .artworkGivenUp))
        await check("and may be read for it again", remaining: 3)
        _ = try bench.catalog.apply(upserts: [Self.song("s6", shape: 255, source: "drive")])
        await check("the cover was read", remaining: 2)
        _ = try bench.catalog.apply(upserts: [], deletingIDs: ["renamed", "s3-renamed"])
        await check("songs removed", remaining: 0)

        bench.store.update(["s9", "s12"], .init(setFlags: .failed))
        await check("reads failed", remaining: 0)
        bench.store.update(["s9", "s12"], .init(clearFlags: [.failed, .titleChecked]))
        await check("retried", remaining: 2)
        bench.store.update("s9", .init(setFlags: [.sessionGivenUp, .deferredRetry], retryCount: 1))
        await check("one is waiting for another try", remaining: 1)
        try await bench.relaunch()
        await check("after a relaunch it is tried again", remaining: 2)
        XCTAssertFalse(bench.tracking.readWholeLibrary)
        bench.store.removeAll(.titleChecked)
        await check("every title is due again", remaining: 13)
        await bench.store.flushNow()
        await check("and once that is in the catalog", remaining: 13)
        XCTAssertFalse(bench.tracking.readWholeLibrary)

        bench.bareOnly = ["drive", "nas"]
        await check("the drive reads bare rows only", remaining: 0)
        bench.bareOnly = ["nas"]
        await check("and back", remaining: 13)
        bench.disabled = ["drive"]
        bench.waitsForWiFi = true
        bench.failures = ["drive": 99]
        await check("settings that only decide how a row is shown", remaining: 0)
        bench.disabled = []
        bench.failures = [:]
        bench.sources = ["nas"]
        await check("the drive is switched off", remaining: 0)
        bench.sources = ["drive", "nas"]
        await check("and on again", remaining: 13)
        XCTAssertEqual(bench.tracking.rowsRead, 13, "a source that comes back is not walked again")
    }

    /// 几百步随机改动,含还没写进目录的歌、没落库的账、丢掉的写入和重新启动。
    func testRandomChangesAlwaysMatchAFullCount() async throws {
        let (withoutAWalk, unsure) = try await countAfterRandomChanges(seed: 20_261, steps: 420)
        XCTAssertGreaterThan(withoutAWalk, 400, "only the first count walks the library")
        XCTAssertLessThan(unsure, 30, "and those made while a whole flag is being cleared")
    }

    /// 同上,再加上记到上限(停用着的源先放掉)、没几行就存一次、数到一半进程没了。
    func testRandomChangesWithAFullListAndInterruptedCounts() async throws {
        for seed: UInt64 in 31...34 { _ = try await countAfterRandomChanges(seed: seed, steps: 160, interrupts: true) }
    }

    /// 返回:没把整库走一遍的有几次;说不准改了哪几首、没用账的有几次。
    private func countAfterRandomChanges(
        seed: UInt64, steps: Int, interrupts: Bool = false
    ) async throws -> (withoutAWalk: Int, unsure: Int) {
        let folder = root.appendingPathComponent("\(seed)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bench = try await Bench(at: folder)
        var rng = SeededGenerator(state: seed)
        let sourceIDs = ["drive", "nas", "server", "locker"]
        let flags = MetadataBackfillMaintenanceStore.singleFlags
        var songs: [String: Song] = [:]
        var serial = 0
        func makeSong(_ id: String) -> Song {
            Self.song(id, shape: Int.random(in: 0..<256, using: &rng), source: sourceIDs.randomElement(using: &rng)!)
        }
        func someIDs() -> [String] { (0..<Int.random(in: 1...3, using: &rng)).compactMap { _ in songs.keys.sorted().randomElement(using: &rng) } }
        func newID() -> String {
            serial += 1
            return "r\(serial)"
        }
        for _ in 0..<90 {
            let id = newID()
            songs[id] = makeSong(id)
        }
        _ = try bench.catalog.apply(upserts: songs.keys.sorted().map { songs[$0]! })
        bench.store.update(songs.keys.filter { _ in Bool.random(using: &rng) }, .init(setFlags: Self.closed))

        var (withoutAWalk, unsure) = (0, 0)
        for step in 0..<steps {
            let kind = Int.random(in: 0..<17, using: &rng)
            var commit: (() throws -> Void)?
            switch kind {
            case 0, 1:
                let added = (0..<Int.random(in: 1...3, using: &rng)).map { _ in makeSong(newID()) }
                for song in added { songs[song.id] = song }
                _ = try bench.catalog.apply(upserts: added)
            case 2, 3:
                for id in someIDs() {
                    songs[id] = makeSong(id)
                    _ = try bench.catalog.apply(upserts: [songs[id]!])
                }
            case 4:
                guard let old = someIDs().first, var song = songs.removeValue(forKey: old) else { continue }
                song.id = newID()
                songs[song.id] = song
                _ = try bench.catalog.apply(upserts: [], renaming: [old: song.id])
            case 5:
                let removed = someIDs()
                for id in removed { songs[id] = nil }
                _ = try bench.catalog.apply(upserts: [], deletingIDs: removed)
            case 6, 7, 8:
                let flag = flags.randomElement(using: &rng)!
                let isSet = Bool.random(using: &rng)
                bench.store.update(someIDs(), .init(setFlags: isSet ? flag : [], clearFlags: isSet ? [] : flag))
            case 9:
                let states = MetadataBackfillItemState.allCases
                let note = MetadataBackfillMaintenanceStore.note(for: MetadataBackfillDiagnosticRecord(
                    state: states.randomElement(using: &rng)!, reason: "slow", attemptCount: 1, lastAttemptAt: Date(timeIntervalSinceReferenceDate: 9)
                ))
                let change: LibraryCatalogMaintenanceDelta.NoteChange = Bool.random(using: &rng) ? .set(note) : .clear
                bench.store.update(someIDs(), .init(retryCount: Int.random(in: 0...6, using: &rng), note: change))
            case 10:
                bench.store.removeAll(flags.randomElement(using: &rng)!)
            case 11:
                bench.sources.formSymmetricDifference([sourceIDs.randomElement(using: &rng)!])
            case 12:
                let id = sourceIDs.randomElement(using: &rng)!
                if Bool.random(using: &rng) { bench.bareOnly.formSymmetricDifference([id]) } else { bench.codecOnly.formSymmetricDifference([id]) }
            case 13:
                bench.disabled.formSymmetricDifference([sourceIDs.randomElement(using: &rng)!])
                bench.failures[sourceIDs.randomElement(using: &rng)!] = Int.random(in: 0...6, using: &rng)
                bench.waitsForWiFi.toggle()
            case 14:
                bench.spokenWord.formSymmetricDifference(someIDs())
                bench.excluded.formSymmetricDifference(someIDs())
            case 15:
                if interrupts {
                    (bench.maximumRows, bench.checkpointRows) = (Int.random(in: 20...260, using: &rng), Int.random(in: 1...20, using: &rng))
                    try await bench.relaunchDuringACount(after: Int.random(in: 1...150, using: &rng))
                } else {
                    try await bench.relaunch()
                }
            default:
                // 改了还没写进目录:新来的、改过的、删了的、改名的各一种,随后写进去,或者(进程没了)就此丢掉。
                let ids = someIDs()
                let added = makeSong(newID())
                bench.pending[added.id] = .present(added)
                var upserts = [added], deleted: [String] = [], renamed: [String: String] = [:]
                for (index, id) in Set(ids).sorted().enumerated() {
                    switch index {
                    case 0:
                        upserts.append(makeSong(id))
                        bench.pending[id] = .present(upserts[1])
                    case 1:
                        deleted.append(id)
                        bench.pending[id] = .deleted
                    default:
                        renamed[id] = newID()
                        bench.pending[renamed[id]!] = .renamed(from: id)
                        bench.pending[id] = .deleted
                    }
                }
                if Bool.random(using: &rng) { bench.store.update(upserts.map(\.id), .init(setFlags: Self.closed)) }
                if Bool.random(using: &rng) {
                    commit = {
                        _ = try bench.catalog.apply(upserts: upserts, deletingIDs: deleted, renaming: renamed)
                        for song in upserts { songs[song.id] = song }
                        for id in deleted { songs[id] = nil }
                        for (old, new) in renamed {
                            guard var song = songs.removeValue(forKey: old) else { continue }
                            song.id = new
                            songs[new] = song
                        }
                    }
                }
            }

            // 有的源要单独从头看时,列出来的先后可以不同,数不许不同。
            let stored = bench.tracking.isLoaded ? bench.tracking.ledger : try bench.catalog.inspectionLedger()
            let inOrder = stored?.covers(bench.rules) ?? true
            let counted = await bench.count()
            assertSame(counted, bench.countWhole(), inOrder: inOrder, "seed \(seed) step \(step) kind \(kind)")
            if !bench.tracking.readWholeLibrary { withoutAWalk += 1 }
            if counted.tracking == nil { unsure += 1 }
            if let commit {
                // 写进目录了,登记还没来得及去掉的那一刻也要对。
                try commit()
                assertSame(await bench.count(), bench.countWhole(), "step \(step) committed")
            }
            bench.pending = [:]
            if kind == 16 { assertSame(await bench.count(), bench.countWhole(), "step \(step) settled") }
            // 整个清空一位的那一笔落了库,往后才又接得上账。
            if bench.store.unsavedIDs() == nil { await bench.store.flushNow() }
            if testRun?.failureCount ?? 0 > 0 { break }
        }
        return (withoutAWalk, unsure)
    }

    /// 账的流水只记 `reopensWhenCleared`、`reopensWhenSet` 那几位:其余任何一位翻过来,都不能让没事的歌变得有事。
    /// 以后谁让判断多看一位账而没有加进去,这里会失败。
    func testNoFlagOutsideTheRecordedOnesReopensASong() {
        let relevant: [Flags] = [
            .titleChecked, .albumArtistChecked, .artistChecked, .artworkGivenUp, .incomplete, .failed, .sourceIssue, .albumArtistUnconfirmed,
        ]
        let songs = (0..<24).map { Self.song("mask\($0)", shape: $0 * 11, source: "drive") }
        var reopened = Set<String>()
        for combination in 0..<(1 << relevant.count) {
            var flags: Flags = []
            for (index, flag) in relevant.enumerated() where combination & (1 << index) != 0 { flags.insert(flag) }
            for song in songs {
                for rule in 0..<4 where !Service.isUnfinished(song, .init(flags: flags), rule: rule) {
                    for flag in MetadataBackfillMaintenanceStore.singleFlags {
                        let isSet = flags.contains(flag)
                        guard Service.isUnfinished(song, .init(flags: flags.symmetricDifference(flag)), rule: rule) else { continue }
                        let recorded = isSet ? Flags.reopensWhenCleared : .reopensWhenSet
                        if !recorded.contains(flag) { reopened.insert("flag \(flag.rawValue) \(isSet ? "cleared" : "set") rule \(rule) \(song.id)") }
                    }
                }
            }
        }
        XCTAssertEqual(reopened, [], "these changes would leave no trace")
    }

    // MARK: - What gets read

    func testARelaunchWithoutChangesReadsNoSongs() async throws {
        let bench = try await Bench(at: root)
        let ids = (0..<3_000).map { "s\($0)" }
        _ = try bench.catalog.apply(upserts: ids.map { Self.song($0, shape: 255, source: "drive") })
        bench.store.update(ids, .init(setFlags: Self.closed))
        bench.store.update("s7", .init(clearFlags: .titleChecked))
        await bench.store.flushNow()
        let first = await bench.count()
        XCTAssertEqual(first.remainingTotal, 1)
        XCTAssertEqual(bench.tracking.rowsRead, 3_000)

        for relaunch in 1...2 {
            try await bench.relaunch()
            let before = bench.catalog.walkedRows
            let again = await bench.count()
            XCTAssertEqual(again.remainingTotal, 1)
            XCTAssertEqual(bench.catalog.walkedRows.maintained, before.maintained, "relaunch \(relaunch) walked the library")
            XCTAssertEqual(bench.catalog.walkedRows.songs, before.songs)
            XCTAssertEqual(bench.catalog.walkedRows.inspected - before.inspected, 1, "only the unread song is looked at")
        }
        _ = try bench.catalog.apply(upserts: [Self.song("s99", shape: 251, source: "drive")])
        try await bench.relaunch()
        let changed = await bench.count()
        XCTAssertEqual(changed.remainingTotal, 2, "a retagged song that lost its duration")
        XCTAssertEqual(bench.tracking.rowsRead, 2)
    }

    /// 选批、挑只差封面的行只看有事的那几行,结果与整库走一样。
    func testPickingFromTheUnfinishedRowsPicksTheSameSongs() async throws {
        let bench = try await Bench(at: root)
        var rng = SeededGenerator(state: 77)
        let songs = (0..<300).map { Self.song("p\($0)", shape: Int.random(in: 0..<256, using: &rng), source: ["drive", "nas"][$0 % 2]) }
        _ = try bench.catalog.apply(upserts: songs)
        bench.sources = ["drive", "nas"]
        bench.store.update(songs.map(\.id).filter { _ in Int.random(in: 0..<4, using: &rng) > 0 }, .init(setFlags: Self.closed))
        bench.store.update(songs.prefix(80).map(\.id), .init(clearFlags: .artworkGivenUp))
        await bench.store.flushNow()
        _ = await bench.count()
        // 数完之后又变了几首:改过的、新来的、账放开的、还没写进目录的。
        _ = try bench.catalog.apply(upserts: [Self.song("p9", shape: 0, source: "drive"), Self.song("fresh", shape: 0, source: "nas")])
        bench.store.update("p201", .init(clearFlags: [.titleChecked, .artworkGivenUp]))
        bench.pending["p44"] = .present(Self.song("p44", shape: 0, source: "drive"))
        bench.pending["arriving"] = .present(Self.song("arriving", shape: 2, source: "drive"))
        func planned(rules: [String: Int]) -> LibraryInspectionPlan? {
            Service.UnfinishedRows(
                tracking: bench.tracking, catalog: bench.catalog, maintenance: bench.store, rules: rules,
                pendingIDs: Array(bench.pending.keys)
            ).plan()
        }
        let plan = try XCTUnwrap(planned(rules: bench.rules))
        XCTAssertLessThan(plan.rowids.count, songs.count)
        XCTAssertTrue(plan.rowids.count > 20)

        let input = Service.BatchSelectionInput(
            songs: [], limit: 7, scopedSourceID: nil, allowedSourceIDs: nil, sourceIDs: bench.sources, bareOnlySourceIDs: bench.bareOnly,
            disabledSourceIDs: [], manuallyReadingSongIDs: [], pendingFlushSongIDs: [], failedSongIDs: [], sourceIssueSongIDs: [],
            sessionGivenUpIDs: [], transientFailureCounts: [:], sourceTransientFailureCounts: [:], artworkGivenUpIDs: [],
            titleCheckedIDs: [], albumArtistCheckedIDs: [], albumArtistUnconfirmedIDs: [], artistCheckedIDs: [], incompleteSongIDs: [],
            spokenWordSongIDs: Set(songs.filter { $0.id.hasSuffix("3") }.map(\.id)), maintenance: bench.store
        )
        func batches(_ plan: LibraryInspectionPlan?) throws -> [[String]] {
            var selection = Service.CatalogBatchSelection(catalog: bench.catalog, pending: bench.pending) { _ in true }
            selection.plan = plan
            var cursor = Service.BatchSelectionCursor()
            var picked: [[String]] = []
            while let batch = try Optional(Service.selectBatchFromCatalog(input, from: selection, cursor: &cursor)), !batch.isEmpty {
                picked.append(batch.map(\.id))
            }
            return picked
        }
        let whole = try batches(nil)
        XCTAssertGreaterThan(whole.count, 5)
        let before = bench.catalog.walkedRows.maintained
        XCTAssertEqual(try batches(plan), whole, "the same songs in the same order")
        XCTAssertLessThan(bench.catalog.walkedRows.maintained - before, songs.count, "only the row after the ledger is walked to")

        let bareOnly = bench.bareOnly
        var filter = Service.ArtworkFilterInput(
            stream: Service.CatalogSongStreamSnapshot(catalog: bench.catalog, pending: bench.pending) { _ in true },
            store: bench.store, readable: bench.sources, peerCovers: [:],
            workReasons: { song, row in
                Service.workReasons(song, restrictToBareRows: bareOnly.contains(song.sourceID), row: row, containerCodecOnly: false)
            }
        )
        let everywhere = try XCTUnwrap(Service.artworkOnlyRows(filter, after: 0) { false })
        filter.plan = plan
        let named = try XCTUnwrap(Service.artworkOnlyRows(filter, after: 0) { false })
        XCTAssertFalse(everywhere.ids.isEmpty)
        XCTAssertEqual(named.ids, everywhere.ids)

        // 规则变了、有没判过的源:不许用这份账。
        XCTAssertNil(planned(rules: ["drive": 1]))
        XCTAssertNil(planned(rules: ["locker": 0]))
        // 有一位正等着整个清空:放开的是哪些行还不知道,同样照旧整段走。
        bench.store.removeAll(.artworkGivenUp)
        XCTAssertNil(planned(rules: bench.rules))
    }

    func testANewSourceIsWalkedAloneAndAMissingOneIsKept() async throws {
        let bench = try await Bench(at: root)
        bench.sources = ["drive"]
        _ = try bench.catalog.apply(upserts: (0..<200).map { Self.song("d\($0)", shape: 255, source: "drive") })
        _ = try bench.catalog.apply(upserts: (0..<30).map { Self.song("l\($0)", shape: 0, source: "locker") })
        bench.store.update((1..<200).map { "d\($0)" }, .init(setFlags: Self.closed))
        let first = await bench.count()
        XCTAssertEqual(first.remainingTotal, 1)

        bench.sources = ["drive", "locker"]
        var before = bench.catalog.walkedRows.maintained
        let both = await bench.count()
        XCTAssertEqual(both.remainingTotal, 31)
        XCTAssertEqual(bench.catalog.walkedRows.maintained - before, 30, "only the new source")

        // 音乐源列表一时读不出来:一个源都没有。存着的账不能被这一次冲掉。
        try await bench.relaunch()
        bench.sources = []
        let none = await bench.count()
        XCTAssertEqual(none.remainingTotal, 0)
        try await bench.relaunch()
        bench.sources = ["drive", "locker"]
        before = bench.catalog.walkedRows.maintained
        let back = await bench.count()
        XCTAssertEqual(back.remainingTotal, 31)
        XCTAssertEqual(bench.catalog.walkedRows.maintained, before)
    }

    /// 停用着的源有一堆没读的:它的行记着,不读;它的歌改了照样记得上,回来时不用重看。
    func testUnreadSongsOfASourceThatIsOffAreNotRead() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<20).map { Self.song("d\($0)", shape: 255, source: "drive") })
        _ = try bench.catalog.apply(upserts: (0..<30).map { Self.song("l\($0)", shape: $0 < 29 ? 0 : 255, source: "locker") })
        bench.store.update((1..<20).map { "d\($0)" } + ["l29"], .init(setFlags: Self.closed))
        await bench.store.flushNow()
        bench.sources = ["drive", "locker"]
        let both = await bench.count()
        XCTAssertEqual(both.remainingTotal, 30)

        bench.sources = ["drive"]
        let alone = await bench.count()
        XCTAssertEqual(alone.remainingTotal, 1)
        XCTAssertEqual(bench.tracking.rowsRead, 1, "the 29 songs of the source that is off are left alone")
        XCTAssertEqual(bench.tracking.ledger?.sources["locker"]?.rowids.count, 29)

        // 停用期间读好了一首,又放开了一首。
        _ = try bench.catalog.apply(upserts: [Self.song("l3", shape: 255, source: "locker")])
        bench.store.update("l3", .init(setFlags: Self.closed))
        bench.store.update("l29", .init(clearFlags: .titleChecked))
        await bench.store.flushNow()
        let changed = await bench.count()
        XCTAssertEqual(changed.remainingTotal, 1)
        XCTAssertEqual(bench.tracking.rowsRead, 3, "one of its own and the two that changed")

        try await bench.relaunch()
        bench.sources = ["drive", "locker"]
        let before = bench.catalog.walkedRows.maintained
        let back = await bench.count()
        XCTAssertEqual(bench.catalog.walkedRows.maintained, before)
        assertSame(back, bench.countWhole(), "back")
        XCTAssertEqual(back.remainingTotal, 30)
    }

    /// 记到上限时先放掉停用着的源,别的源照样只读有事的那几行;它回来时单独看一遍。
    func testAFullListDropsTheSourcesThatAreOffFirst() async throws {
        let bench = try await Bench(at: root)
        let drive = (0..<40).map { "d\($0)" }
        _ = try bench.catalog.apply(upserts: drive.map { Self.song($0, shape: 255, source: "drive") })
        _ = try bench.catalog.apply(upserts: (0..<30).map { Self.song("l\($0)", shape: 0, source: "locker") })
        bench.store.update(drive, .init(setFlags: Self.closed))
        await bench.store.flushNow()
        bench.sources = ["drive", "locker"]
        let both = await bench.count()
        XCTAssertEqual(both.remainingTotal, 30)

        bench.tracking.maximumRows = 35
        bench.sources = ["drive"]
        bench.store.update(drive.prefix(10), .init(clearFlags: .titleChecked))
        await bench.store.flushNow()
        let reopened = await bench.count()
        XCTAssertEqual(reopened.remainingTotal, 10)
        XCTAssertFalse(bench.tracking.readWholeLibrary)
        XCTAssertFalse(bench.tracking.isOverLimit)
        XCTAssertEqual(bench.tracking.ledger?.sources.keys.sorted(), ["drive"])
        XCTAssertEqual(bench.tracking.ledger?.rowCount, 10)

        bench.store.update(drive.prefix(10), .init(setFlags: .titleChecked))
        await bench.store.flushNow()
        bench.sources = ["drive", "locker"]
        for walked in [30, 0] {
            let before = bench.catalog.walkedRows.maintained
            let back = await bench.count()
            XCTAssertEqual(back.remainingTotal, 30)
            XCTAssertEqual(bench.catalog.walkedRows.maintained - before, walked, "the source that came back is walked once, alone")
        }

        // 在用的源加起来就超了:这一次不留账,照旧整库数。
        bench.store.update(drive.prefix(10), .init(clearFlags: .titleChecked))
        await bench.store.flushNow()
        let many = await bench.count()
        XCTAssertEqual(many.remainingTotal, 40)
        XCTAssertTrue(bench.tracking.isOverLimit)
        XCTAssertNil(bench.tracking.ledger)
    }

    // MARK: - When the ledger cannot be used

    /// 更新之后第一次数时音乐源列表还读不出来:没有要数的,不走,也不存一份哪个源都没判过的。
    func testACountWithoutSourcesReadsAndKeepsNothing() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<30).map { Self.song("s\($0)", shape: 0, source: "drive") })
        bench.sources = []
        let before = bench.catalog.walkedRows
        let none = await bench.count()
        XCTAssertEqual(none.remainingTotal, 0)
        XCTAssertEqual(bench.catalog.walkedRows, before)
        XCTAssertNil(try bench.catalog.inspectionLedger())
        bench.sources = ["drive"]
        let first = await bench.count()
        XCTAssertEqual(first.remainingTotal, 30)
        XCTAssertTrue(bench.tracking.readWholeLibrary)
        XCTAssertEqual(try bench.catalog.inspectionLedger(), bench.tracking.ledger)
    }

    /// 写连接被别人占着(补一条索引要几十秒,在后台还歇着建):数剩余、挑要读的都不等它,账等它放手再写。
    func testCountingAndPickingDoNotWaitForTheWriter() async throws {
        let bench = try await Bench(at: root)
        let ids = (0..<40).map { "s\($0)" }
        _ = try bench.catalog.apply(upserts: ids.map { Self.song($0, shape: 255, source: "drive") })
        bench.store.update(ids, .init(setFlags: Self.closed))
        await bench.store.flushNow()

        var holder: OpaquePointer?
        XCTAssertEqual(sqlite3_open(bench.catalog.path, &holder), SQLITE_OK)
        defer { sqlite3_close(holder) }
        sqlite3_busy_timeout(holder, 5_000)
        XCTAssertEqual(sqlite3_exec(holder, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        bench.store.update("s7", .init(clearFlags: .titleChecked))
        let counted = await Service.countRemainingRows(bench.input(tracked: true))
        bench.tracking.adopt(counted.tracking)
        XCTAssertEqual(counted.remainingTotal, 1, "a change that is not in the catalog yet counts")
        XCTAssertEqual(bench.tracking.ledger?.rowCount, 0, "the list goes by what the catalog holds")
        let rows = Service.UnfinishedRows(
            tracking: bench.tracking, catalog: bench.catalog, maintenance: bench.store, rules: bench.rules, pendingIDs: []
        )
        XCTAssertEqual(rows.plan()?.rowids.count, 1)
        XCTAssertNil(try bench.catalog.inspectionLedger(), "nothing could be written while the writer was held")

        XCTAssertEqual(sqlite3_exec(holder, "COMMIT", nil, nil, nil), SQLITE_OK)
        await bench.tracking.writer.settle()
        XCTAssertEqual(try bench.catalog.inspectionLedger(), bench.tracking.ledger, "the list is written once it is free")
        try await bench.relaunch()
        let next = await bench.count()
        XCTAssertEqual(next.remainingTotal, 1, "and the change was named when it was saved")
        XCTAssertFalse(bench.tracking.readWholeLibrary)
    }

    func testAnotherProgramOrTooManyRowsMeansAFullCount() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<60).map { Self.song("s\($0)", shape: $0 < 20 ? 0 : 255, source: "drive") })
        bench.store.update((20..<60).map { "s\($0)" }, .init(setFlags: Self.closed))
        await bench.store.flushNow()
        _ = await bench.count()

        // 系统或 App 更新过、自己装的另一个构建:判法可能不同。
        var foreign = try XCTUnwrap(try bench.catalog.inspectionLedger())
        XCTAssertEqual(foreign.program, RemainingRowsTracking.program)
        XCTAssertEqual(foreign.rowCount, 20)
        foreign.program = "another build"
        foreign.sources = foreign.sources.mapValues { .init(rule: $0.rule) }
        try bench.catalog.saveInspectionLedger(foreign)
        try await bench.relaunch()
        let recounted = await bench.count()
        XCTAssertEqual(recounted.remainingTotal, 20, "an empty list from another build is not believed")
        XCTAssertTrue(bench.tracking.readWholeLibrary)
        XCTAssertEqual(try bench.catalog.inspectionLedger()?.program, RemainingRowsTracking.program)

        // 有事的太多:不记账,每次照旧整库数。
        try await bench.relaunch()
        bench.tracking.maximumRows = 19
        for _ in 0..<2 {
            let many = await bench.count()
            XCTAssertEqual(many.remainingTotal, 20)
            XCTAssertTrue(bench.tracking.readWholeLibrary)
            XCTAssertTrue(bench.tracking.isOverLimit)
            XCTAssertNil(bench.tracking.ledger)
        }

        // 逐首的账还没接上目录:哪几首改了、落没落都说不准,这一次不用它。
        bench.store = MetadataBackfillMaintenanceStore(storage: .catalog)
        bench.store.update("s30", .init(clearFlags: .titleChecked))
        let unflushed = await bench.count()
        XCTAssertNil(unflushed.tracking)
        XCTAssertEqual(unflushed.remainingTotal, 21, "the change that could not be saved still counts")
    }

    /// 从头看的那一遍走到一半被系统结束:下次从存过的地方接着走,走完与从头数一样。
    func testAnInterruptedFirstCountIsContinued() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<350).map { Self.song("s\($0)", shape: $0 % 50 == 0 ? 0 : 255, source: "drive") })
        bench.store.update((0..<350).filter { $0 % 50 != 0 }.map { "s\($0)" }, .init(setFlags: Self.closed))
        await bench.store.flushNow()
        var interrupted = RemainingRowsTracking()
        interrupted.checkpointRows = 100
        interrupted.loadIfNeeded(from: bench.catalog)
        var seen = 0
        try interrupted.walk(bench.catalog, rules: bench.rules, pending: []) { _, _ in
            seen += 1
            return seen < 250
        }
        await interrupted.writer.settle()
        XCTAssertEqual(try bench.catalog.inspectionLedger()?.rowCount, 4, "rows 1, 51, 101 and 151 of the first 200")

        // 存下的那一段里又放开一首。
        bench.store.update("s60", .init(clearFlags: .titleChecked))
        try await bench.relaunch()
        let continued = await bench.count()
        assertSame(continued, bench.countWhole(), "continued")
        XCTAssertEqual(continued.remainingTotal, 8)
        XCTAssertFalse(bench.tracking.readWholeLibrary)
        XCTAssertEqual(bench.tracking.rowsRead, 4 + 1 + 150)
    }

    /// 停用过的大源回来,单独从头看它的那一遍走到一半被系统结束:下次从存过的地方接着看,不从它的第一首重来。
    func testAnInterruptedWalkOfOneSourceIsContinued() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<20).map { Self.song("d\($0)", shape: 255, source: "drive") })
        _ = try bench.catalog.apply(upserts: (0..<350).map { Self.song("l\($0)", shape: $0 % 50 == 0 ? 0 : 255, source: "locker") })
        bench.store.update((0..<20).map { "d\($0)" }, .init(setFlags: Self.closed))
        bench.store.update((0..<350).filter { $0 % 50 != 0 }.map { "l\($0)" }, .init(setFlags: Self.closed))
        await bench.store.flushNow()
        bench.sources = ["drive"]
        let first = await bench.count()
        XCTAssertEqual(first.remainingTotal, 0)

        bench.sources = ["drive", "locker"]
        bench.checkpointRows = 100
        try await bench.relaunchDuringACount(after: 250)
        let saved = try XCTUnwrap(try bench.catalog.inspectionLedger())
        XCTAssertEqual(saved.sources["locker"]?.rowids.count, 4, "songs 0, 50, 100 and 150 of the first 200")
        XCTAssertTrue(saved.covers(["drive": 0]))
        XCTAssertFalse(saved.covers(bench.rules))
        let rows = Service.UnfinishedRows(
            tracking: bench.tracking, catalog: bench.catalog, maintenance: bench.store, rules: bench.rules, pendingIDs: []
        )
        XCTAssertNil(rows.plan(), "a source that was only half read cannot be picked from the list")

        // 看过的那一段、没看到的那一段各放开一首。
        bench.store.update(["l60", "l260"], .init(clearFlags: .titleChecked))
        await bench.store.flushNow()
        let before = bench.catalog.walkedRows.maintained
        let continued = await bench.count()
        XCTAssertEqual(bench.catalog.walkedRows.maintained - before, 150, "the first 200 are not read again")
        XCTAssertEqual(bench.tracking.rowsRead, 4 + 1 + 150)
        assertSame(continued, bench.countWhole(), inOrder: false, "continued")
        XCTAssertEqual(continued.remainingTotal, 9)
        XCTAssertEqual(try bench.catalog.inspectionLedger()?.covers(bench.rules), true)
    }

    /// 账存下之后标记又放开、那次没来得及数;或者数的时候歌还没写进目录、随后丢了。下次启动都要找得到。
    func testNothingIsLostWhenTheAppEndsBetweenTwoWrites() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<20).map { Self.song("s\($0)", shape: $0 == 5 ? 0 : 255, source: "drive") })
        bench.store.update((0..<20).filter { $0 != 5 }.map { "s\($0)" }, .init(setFlags: Self.closed))
        let first = await bench.count()
        XCTAssertEqual(first.remainingTotal, 1)

        bench.store.update("s11", .init(clearFlags: .artistChecked))
        bench.store.update("s12", .init(clearFlags: .titleChecked))
        try await bench.relaunch()
        let reopened = await bench.count()
        XCTAssertEqual(reopened.remainingTotal, 2, "s11 has an artist; s12 has no checked title")

        // 读好的 s5 还在路上,数的时候照它算;进程随即没了,这一行没写成。
        bench.pending["s5"] = .present(Self.song("s5", shape: 255, source: "drive"))
        bench.store.update("s12", .init(setFlags: .titleChecked))
        bench.store.update("s5", .init(setFlags: Self.closed))
        let optimistic = await bench.count()
        XCTAssertEqual(optimistic.remainingTotal, 0)
        bench.pending = [:]
        try await bench.relaunch()
        let lost = await bench.count()
        XCTAssertEqual(lost.remainingTotal, 1, "the song in the catalog still has no duration")
    }

    /// 同时来的两趟排着数:后一趟接着前一趟的账,不各把整库走一遍。
    func testTheSecondOfTwoCountsStartsFromTheFirst() async throws {
        let bench = try await Bench(at: root)
        _ = try bench.catalog.apply(upserts: (0..<100).map { Self.song("s\($0)", shape: 255, source: "drive") })
        let input = bench.input(tracked: true)
        let first = Task { await Service.countRemainingRows(input) }
        let second = await Service.countRemainingRows(input, after: first)
        let firstResult = await first.value
        XCTAssertEqual(firstResult.tracking?.readWholeLibrary, true)
        XCTAssertEqual(second.tracking?.readWholeLibrary, false)
        XCTAssertEqual(second.remainingTotal, firstResult.remainingTotal)

        // 旧的结果后到:不换掉新的。
        _ = try bench.catalog.apply(upserts: [Self.song("later", shape: 0, source: "drive")])
        var tracking = try XCTUnwrap(second.tracking)
        let newer = await Service.countRemainingRows(bench.input(tracked: true), after: Task { second })
        tracking.adopt(newer.tracking)
        let position = tracking.ledger?.cursor
        tracking.adopt(firstResult.tracking)
        XCTAssertEqual(tracking.ledger?.cursor, position)
        await tracking.writer.settle()
    }

    // MARK: - The service

    private func makeService(_ library: MusicLibrary, source: MusicSource, file: URL? = nil) async throws -> MetadataBackfillService {
        let state = root.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let connector = OneFileConnector(sourceID: source.id, file: file ?? root)
        let service = stoppingAtTeardown(MetadataBackfillService(
            library: library, sourceManager: SourceManager(sourcesProvider: { [source] }, connectorFactory: { _ in connector }),
            backfillableSourceIDs: { [source.id] }, offlineReadableSourceIDs: { [source.id] }, storageDirectory: state
        ))
        for _ in 0..<1_000 where !service.maintenance.isReady { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(service.maintenance.isReady)
        while let walk = service.oneTimeRepairs.walk { await walk.value }
        return service
    }

    /// 三千首都读过了,存过一次账。
    private func settledLibrary(_ source: MusicSource, count: Int) async throws -> (MusicLibrary, LibraryCatalog) {
        let library = closingAtTeardown(MusicLibrary(storageDirectory: root.appendingPathComponent("library")))
        let songs = (0..<count).map { index in
            Song(id: "read-\(index)", title: "Lantern \(index)", artistName: "Mira Sol", duration: 200, fileFormat: .flac,
                 filePath: "/Music/\(index).flac", sourceID: source.id)
        }
        await library.addSongsAndWaitForCatalog(songs)
        await library.waitForPendingIndex()
        let service = try await makeService(library, source: source)
        service.maintenance.update(songs.map(\.id), .init(setFlags: Self.closed))
        await service.maintenance.flushNow()
        await service.refreshStatusSnapshotOffMain()
        XCTAssertEqual(service.remainingCount, 0)
        service.stop()
        await service.waitUntilIdle()
        await service.remainingRows.writer.settle()
        return (library, try XCTUnwrap(library.catalogHost?.mirror.readableCatalog?.live))
    }

    /// 重新启动后没有要读的:不起工作线程,不走整库。来了一首没读的:读掉它,也不走整库(挑只差封面的、选批、收尾再确认一遍都算)。
    func testStartReadsOneUnreadSongWithoutWalkingTheLibrary() async throws {
        let defaults = UserDefaults.standard
        let modeKey = MetadataBackfillExecutionPolicy.readingModeDefaultsKey
        let previousMode = defaults.object(forKey: modeKey)
        defaults.set(MetadataReadingMode.automatic.rawValue, forKey: modeKey)
        defer { defaults.set(previousMode, forKey: modeKey) }
        let source = MusicSource(id: "drive-\(UUID().uuidString)", name: "Drive", type: .webdav)
        let (library, catalog) = try await settledLibrary(source, count: 3_000)
        let wav = root.appendingPathComponent("one-second.wav")
        let audio = Self.oneSecondOfSilence()
        try audio.write(to: wav)

        let before = catalog.walkedRows.maintained
        let service = try await makeService(library, source: source, file: wav)
        service.refreshQueue(startImmediately: false)
        service.start()
        await service.waitUntilIdle()
        XCTAssertGreaterThan(service.remainingCountsComputationCount, 0)
        XCTAssertEqual(service.processedCount, 0)
        XCTAssertFalse(service.hasPendingWork)
        XCTAssertEqual(catalog.walkedRows.maintained, before, "nothing changed since the last launch")

        let unread = Song(id: "unread", title: "one-second", fileFormat: .wav, filePath: "/Music/one-second.wav", sourceID: source.id,
                          fileSize: Int64(audio.count))
        await library.addSongsAndWaitForCatalog([unread])
        service.refreshQueue(startImmediately: false)
        service.start()
        await service.waitUntilIdle()
        await library.waitForCatalogMirror()
        XCTAssertEqual(service.processedCount, 1)
        XCTAssertEqual(library.storedSong(id: "unread")?.duration ?? 0, 1, accuracy: 0.05)
        XCTAssertEqual(service.remainingCount, 0)
        XCTAssertLessThan(catalog.walkedRows.maintained - before, 100, "each pass reads the new row, never the 3,000 others")
    }

    /// 每次扫描成功(什么都没变的也算)都会找这个源里还没读完的:只看还有事的那几行,不把整个源再走一遍。
    func testAScanThatChangedNothingDoesNotWalkTheSource() async throws {
        let source = MusicSource(id: "drive-\(UUID().uuidString)", name: "Drive", type: .webdav)
        let (library, catalog) = try await settledLibrary(source, count: 3_000)
        let service = try await makeService(library, source: source)
        await service.deferInspectedArtworkOnlyRows()?.value
        // 读不出来的一首:账上有它,扫描之后也会看它一眼,看见了就知道那一趟走过了。
        service.maintenance.update("read-1", .init(setFlags: .failed))
        await service.refreshStatusSnapshotOffMain()
        XCTAssertEqual(service.remainingCount, 0)
        let before = catalog.walkedRows.maintained
        for scan in 1...2 {
            let seen = catalog.walkedRows.inspected
            service.sourceScanSucceeded(forSourceID: source.id)
            for _ in 0..<500 where catalog.walkedRows.inspected == seen { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertGreaterThan(catalog.walkedRows.inspected, seen, "scan \(scan) looked at the unfinished song")
        }
        // 用户点「重试」同样只看那一首。
        let reopened = await service.retryFailed(forSource: source.id, startImmediately: false)
        XCTAssertEqual(reopened, 1)
        // 主线程上当场重数的那一条路也一样;重开的那一笔还没落库也认得出。
        service.refreshStatusSnapshot()
        XCTAssertEqual(service.remainingCount, 1)
        XCTAssertEqual(catalog.walkedRows.maintained, before, "the other 2,999 songs were not read")
    }

    /// 还没落库的是哪几首定下来了、行还没读的那一刻又放开一首:这一次数出来一首不剩,不能就此算完。
    func testASongReopenedWhileCountingKeepsTheQueueDirty() async throws {
        let source = MusicSource(id: "drive-\(UUID().uuidString)", name: "Drive", type: .webdav)
        let (library, _) = try await settledLibrary(source, count: 40)
        let service = try await makeService(library, source: source)
        await service.refreshStatusSnapshotOffMain()
        XCTAssertFalse(service.hasPendingWork)

        let store = service.maintenance
        store.update("read-1", .init(setFlags: .deferredRetry)) // 账变过才会重数,这一笔本身不影响剩几首
        Service.remainingRowsReadForTesting.withLock { $0.run = { store.update("read-7", .init(clearFlags: .titleChecked)) } }
        defer { Service.remainingRowsReadForTesting.withLock { $0.run = nil } }
        service.refreshQueue(startImmediately: false)
        await service.refreshStatusSnapshotOffMain()
        Service.remainingRowsReadForTesting.withLock { $0.run = nil }
        XCTAssertEqual(service.remainingCount, 0)
        XCTAssertTrue(service.hasPendingWork, "none left, but one was reopened on the way")
        await service.refreshStatusSnapshotOffMain()
        XCTAssertEqual(service.remainingCount, 1)
    }

    /// 上次说「一首不剩」的是别的构建:判法可能变了,要重新数一次才算。
    func testACleanQueueFromAnotherBuildIsCountedAgain() async throws {
        let source = MusicSource(id: "drive-\(UUID().uuidString)", name: "Drive", type: .webdav)
        let (library, _) = try await settledLibrary(source, count: 40)
        let defaults = LibraryMaintenanceDefaults.store
        let (dirtyKey, generationKey) = ("primuse.metadataBackfill.queueDirty.v1", "primuse.metadataBackfill.queueMutationGeneration.v1")
        let saved = (defaults.object(forKey: dirtyKey), defaults.object(forKey: generationKey))
        defer {
            defaults.set(saved.0, forKey: dirtyKey)
            defaults.set(saved.1, forKey: generationKey)
        }
        let stateFile = root.appendingPathComponent("state/backfill-queue-state.json")
        // 上一个服务数完之后在后台写它,等它写完再换成要试的内容。
        for _ in 0..<500 {
            if let text = try? String(contentsOf: stateFile, encoding: .utf8), text.contains("\"needsRefresh\":false") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        func isPending(after program: String?) async throws -> Bool {
            defaults.set(false, forKey: dirtyKey)
            var state: [String: Any] = [
                "needsRefresh": false, "reconciledGeneration": defaults.integer(forKey: generationKey), "remainingCount": 0,
                "failedCount": 0, "deferredRetryCount": 0, "statusCount": 0, "remainingCountBySourceID": [String: Int](),
                "deferredRetryCountBySourceID": [String: Int](), "statusCountBySourceID": [String: Int](),
            ]
            if let program { state["program"] = program }
            try JSONSerialization.data(withJSONObject: state).write(to: stateFile, options: .atomic)
            return try await makeService(library, source: source).hasPendingWork
        }
        let same = try await isPending(after: RemainingRowsTracking.program)
        XCTAssertFalse(same)
        let other = try await isPending(after: "another build")
        XCTAssertTrue(other)
        let older = try await isPending(after: nil)
        XCTAssertTrue(older, "written before the program was recorded")
    }

    /// 44 字节 RIFF/WAVE 头加 1 秒 8 kHz 单声道 16 bit 静音。
    private static func oneSecondOfSilence() -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let (rate, size) = (UInt32(8_000), UInt32(16_000))
        var data = Data("RIFF".utf8) + bytes(36 + size) + Data("WAVEfmt ".utf8) + bytes(UInt32(16))
        data += bytes(UInt16(1)) + bytes(UInt16(1)) + bytes(rate) + bytes(rate * 2) + bytes(UInt16(2)) + bytes(UInt16(16))
        data += Data("data".utf8) + bytes(size) + Data(count: Int(size))
        return data
    }
}

/// 每首都给同一个本机文件。
private actor OneFileConnector: MusicSourceConnector {
    let sourceID: String
    private let file: URL

    init(sourceID: String, file: URL) {
        self.sourceID = sourceID
        self.file = file
    }

    func connect() async throws {}
    func disconnect() async {}
    func listFiles(at path: String) async throws -> [RemoteFileItem] { [] }
    func localURL(for path: String) async throws -> URL { file }
    func streamData(for path: String) async throws -> AsyncThrowingStream<Data, Error> { .init { $0.finish() } }
    func scanAudioFiles(from path: String) async throws -> AsyncThrowingStream<RemoteFileItem, Error> { .init { $0.finish() } }
}
