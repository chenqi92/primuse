import Foundation
import PrimuseKit
import XCTest
@testable import Primuse

/// 标签补读逐首记账的存储:迁移前在内存(与原来的几套集合一致),迁进目录后读写走 `songMaintenance`,
/// 迁移期间的改动、整套清空、落库前后的读都要与逐笔改内存集合的结果一样。
final class MetadataBackfillMaintenanceStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackfillMaintenance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCatalog() throws -> LibraryCatalog {
        try LibraryCatalog(path: directory.appendingPathComponent("library-catalog.sqlite").path)
    }

    @MainActor
    private func localBatch(limit: Int) -> MetadataBackfillService.BatchSelectionInput {
        .init(songs: [], limit: limit, scopedSourceID: "local", allowedSourceIDs: nil,
              sourceIDs: ["local", "server"], bareOnlySourceIDs: ["local"], disabledSourceIDs: [],
              manuallyReadingSongIDs: [], pendingFlushSongIDs: [], failedSongIDs: [],
              sourceIssueSongIDs: [], sessionGivenUpIDs: [], transientFailureCounts: [:],
              sourceTransientFailureCounts: [:], artworkGivenUpIDs: [], titleCheckedIDs: [],
              albumArtistCheckedIDs: [], albumArtistUnconfirmedIDs: [], artistCheckedIDs: [],
              incompleteSongIDs: [], maintenance: MetadataBackfillMaintenanceStore(storage: .memory))
    }

    private func bareSong(_ id: String, source: String) -> Song {
        Song(id: id, title: "Track", fileFormat: .flac, filePath: "/Music/\(id).flac", sourceID: source)
    }

    @MainActor
    func testLocalBackfillAdvancesWhenAnUnrelatedServerAddsSongs() throws {
        let catalog = try makeCatalog()
        _ = try catalog.apply(upserts: [
            bareSong("a", source: "local"), bareSong("b", source: "server"), bareSong("c", source: "local")
        ])
        let selection = MetadataBackfillService.CatalogBatchSelection(catalog: catalog, pending: [:], admits: { _ in true })
        let input = localBatch(limit: 1)
        var cursor = MetadataBackfillService.BatchSelectionCursor()
        func next() throws -> [String] {
            try MetadataBackfillService.selectBatchFromCatalog(input, from: selection, cursor: &cursor).map(\.id)
        }
        XCTAssertEqual(try next(), ["a"])
        _ = try catalog.apply(upserts: [bareSong("d", source: "server")])
        XCTAssertEqual(try next(), ["c"])
        XCTAssertEqual(try next(), [])
    }

    /// 三遍(音乐 / 有声 / 只补技术信息)里,前面走过时一首都没见过的优先级不再整库空走一遍;选出来的与先后不变。
    @MainActor
    func testAPriorityNoRowNeedsIsNotWalkedAgain() throws {
        let catalog = try makeCatalog()
        _ = try catalog.apply(upserts: ["a", "book", "b"].map { bareSong($0, source: "local") })
        let selection = MetadataBackfillService.CatalogBatchSelection(catalog: catalog, pending: [:], admits: { _ in true })
        var input = localBatch(limit: 1)
        input.spokenWordSongIDs = ["book"]
        var cursor = MetadataBackfillService.BatchSelectionCursor()
        for expected in [["a"], ["b"], ["book"], []] {
            let next = try MetadataBackfillService.selectBatchFromCatalog(input, from: selection, cursor: &cursor)
            XCTAssertEqual(next.map(\.id), expected)
        }
        XCTAssertEqual(Array(cursor.laterStarts.keys), [1], "spoken word was seen on the music pass, technical details never")
        XCTAssertEqual(cursor.priority, 3)

        cursor = MetadataBackfillService.BatchSelectionCursor()
        cursor.noteLater(2, startingAfter: 60)
        cursor.noteLater(2, startingAfter: 41)
        cursor.advanceToTheNextPresentPriority()
        XCTAssertEqual([cursor.priority, cursor.offset], [2, 41])
        cursor.advanceToTheNextPresentPriority()
        XCTAssertEqual([cursor.priority, cursor.offset], [3, 0])
    }

    @MainActor
    func testLocalBackfillAppliesPendingSourceMovesInCatalogOrder() throws {
        let catalog = try makeCatalog()
        _ = try catalog.apply(upserts: [
            bareSong("a", source: "server"), bareSong("b", source: "local"), bareSong("c", source: "local")
        ])
        let selection = MetadataBackfillService.CatalogBatchSelection(catalog: catalog, pending: [
            "a": .present(bareSong("a", source: "local")),
            "b": .present(bareSong("b", source: "server")),
            "d": .present(bareSong("d", source: "local"))
        ], admits: { _ in true })
        var cursor = MetadataBackfillService.BatchSelectionCursor()
        let batch = try MetadataBackfillService.selectBatchFromCatalog(localBatch(limit: 8), from: selection, cursor: &cursor)
        XCTAssertEqual(batch.map(\.id), ["a", "c", "d"])

        let input = localBatch(limit: 1)
        cursor = MetadataBackfillService.BatchSelectionCursor()
        for expected in [["a"], ["c"], ["d"], []] {
            let next = try MetadataBackfillService.selectBatchFromCatalog(input, from: selection, cursor: &cursor)
            XCTAssertEqual(next.map(\.id), expected)
        }
    }

    /// 标成「不放进资料库」的文件夹(#651):选批、数剩余、扫描后重试要走大半个曲库,目录里的照它记着的类别去掉,不逐行拿路径去比
    /// 标签;还在路上的改动目录还不知道,只有那几首才拿路径问 —— 挪出来的照读,挪进去的、新来在里面的不读。
    @MainActor
    func testTheKindInTheCatalogDecidesWhichRowsAreLeftOut() throws {
        let nas = MusicSource(id: "local", name: "Local", type: .smb)
        let tags = SpokenWordFolderRules(
            folderTags: [nas.id: ["/Samples": .excluded]], sources: [LibraryFolderSourceDescriptor(source: nas)]
        )
        func row(_ id: String, _ folder: String) -> Song {
            Song(id: id, title: "Track", fileFormat: .flac, filePath: "\(folder)/\(id).flac", sourceID: nas.id)
        }
        let catalog = try makeCatalog()
        try catalog.setGroupingConfiguration(.init(classification: .init(folderRules: tags)))
        _ = try catalog.apply(upserts: [row("a", "/Music"), row("b", "/Samples"), row("c", "/Music"), row("d", "/Samples")])
        let store = MetadataBackfillMaintenanceStore(storage: .memory)

        func picked(_ pending: [String: LibrarySongOverlay.Lookup], limit: Int) throws -> [String] {
            let selection = MetadataBackfillService.CatalogBatchSelection(
                catalog: catalog, pending: pending, hiddenFolders: tags, admits: { _ in true }
            )
            var cursor = MetadataBackfillService.BatchSelectionCursor()
            var ids: [String] = []
            for _ in 0..<12 {
                let batch = try MetadataBackfillService.selectBatchFromCatalog(localBatch(limit: limit), from: selection, cursor: &cursor)
                if batch.isEmpty { return ids }
                ids += batch.map(\.id)
            }
            XCTFail("choosing never ends: \(ids)")
            return ids
        }
        func counted(_ pending: [String: LibrarySongOverlay.Lookup]) throws -> [String] {
            var ids: [String] = []
            var tracking: RemainingRowsTracking?
            let source = MetadataBackfillService.CatalogRemainingCountsSource(
                catalog: catalog, pending: pending, hiddenFolders: tags, admits: { _ in true }
            )
            try MetadataBackfillService.streamRemainingCounts(
                from: source,
                input: .init(
                    sourceIDs: [nas.id], bareOnlySourceIDs: [], containerCodecOnlySourceIDs: [], songs: [],
                    disabledSourceIDs: [], maintenance: store, sourceTransientFailureCounts: [:], isWaitingForWiFi: false,
                    spokenWordSongIDs: [], catalog: source, requiresCatalog: true
                ),
                tracking: &tracking
            ) { song, _ in ids.append(song.id); return true }
            return ids
        }
        func streamed(_ pending: [String: LibrarySongOverlay.Lookup], skipsExcluded: Bool = true) throws -> [[String]] {
            let stream = MetadataBackfillService.CatalogSongStreamSnapshot(
                catalog: catalog, pending: pending, skipsExcluded: skipsExcluded, hiddenFolders: skipsExcluded ? tags : nil,
                admits: { _ in true }
            )
            return try [LibrarySongScope.everything, .source(nas.id)].flatMap { scope -> [[String]] in
                var plain: [String] = [], withRows: [String] = []
                try stream.forEachSong(scope: scope) { plain.append($0.id); return true }
                try stream.forEachSongWithMaintenance(scope: scope, store: store) { song, _ in withRows.append(song.id); return true }
                return [plain, withRows]
            }
        }

        let settled = try SpokenWordFolderMatches.during {
            XCTAssertEqual(try picked([:], limit: 8), ["a", "c"])
            XCTAssertEqual(try picked([:], limit: 1), ["a", "c"])
            XCTAssertEqual(try counted([:]), ["a", "c"])
            XCTAssertEqual(try streamed([:]), Array(repeating: ["a", "c"], count: 4))
        }
        XCTAssertEqual(settled.matches, 0, "the kind stored in the catalog is enough")

        let pending: [String: LibrarySongOverlay.Lookup] = [
            "b": .present(row("b", "/Music")), "c": .present(row("c", "/Samples")), "e": .present(row("e", "/Samples")),
        ]
        XCTAssertEqual(try picked(pending, limit: 8), ["a", "b"])
        XCTAssertEqual(try picked(pending, limit: 1), ["a", "b"])
        XCTAssertEqual(try counted(pending), ["a", "b"])
        XCTAssertEqual(try streamed(pending), Array(repeating: ["a", "b"], count: 4))
        XCTAssertEqual(
            try streamed(pending, skipsExcluded: false), Array(repeating: ["a", "b", "c", "d", "e"], count: 4),
            "repairs that run once still see every row"
        )
    }

    func testMemoryStorageBehavesLikeTheOldSets() {
        let store = MetadataBackfillMaintenanceStore(storage: .memory)
        let failed = MetadataBackfillFlagSet(.failed, store)
        let checked = MetadataBackfillFlagSet(.titleChecked, store)
        failed.formUnion(["a", "b"])
        checked.insert("a")
        XCTAssertTrue(failed.contains("a"))
        XCTAssertEqual(failed.remove("a"), "a")
        XCTAssertNil(failed.remove("a"))
        XCTAssertEqual(failed.members(), ["b"])
        XCTAssertEqual(failed.count, 1)
        checked.removeAll()
        XCTAssertTrue(checked.isEmpty)
        let counts = MetadataBackfillRetryCounts(store: store)
        counts["b"] = 3
        XCTAssertEqual(counts["b"], 3)
        XCTAssertEqual(counts.removeValue(forKey: "b"), 3)
        XCTAssertNil(counts["b"])
        let diagnostics = MetadataBackfillDiagnostics(store: store)
        let record = MetadataBackfillDiagnosticRecord(
            state: .retryPending, reason: "timeout\u{1F}x", attemptCount: 2, lastAttemptAt: Date(timeIntervalSinceReferenceDate: 12.5)
        )
        diagnostics["b"] = record
        XCTAssertEqual(diagnostics["b"], record)
        diagnostics.removeValues(forKeys: ["b"], ifStateIn: [.unreadableTags])
        XCTAssertEqual(diagnostics["b"], record)
        diagnostics.removeValues(forKeys: ["b"], ifStateIn: [.retryPending, .stalled])
        XCTAssertNil(diagnostics["b"])
        XCTAssertNotNil(store.legacySnapshot())
    }

    func testMigrationCarriesTheStateAndChangesMadeMeanwhile() async throws {
        let store = MetadataBackfillMaintenanceStore(storage: .memory)
        var legacy = MetadataBackfillMaintenanceStore.LegacyState()
        legacy.sets[MetadataBackfillMaintenanceFlags.titleChecked.rawValue] = Set((0..<500).map { "song-\($0)" })
        legacy.sets[MetadataBackfillMaintenanceFlags.failed.rawValue] = ["song-1", "song-2"]
        legacy.sets[MetadataBackfillMaintenanceFlags.sessionGivenUp.rawValue] = ["song-3"]
        legacy.retryCounts = ["song-4": 2]
        legacy.diagnostics = ["song-5": MetadataBackfillDiagnosticRecord(
            state: .fileUnavailable, reason: "gone", attemptCount: 1, lastAttemptAt: Date(timeIntervalSinceReferenceDate: 99)
        )]
        store.loadLegacy(legacy)
        let catalog = try makeCatalog()
        let reader = try catalog.makeMaintenanceReader()
        try await store.migrate(to: catalog, reader: reader)

        XCTAssertEqual(store.storage, .catalog)
        XCTAssertNil(store.legacySnapshot())
        XCTAssertTrue(store.contains("song-499", .titleChecked))
        XCTAssertTrue(store.contains("song-1", .failed))
        XCTAssertTrue(store.contains("song-3", .sessionGivenUp))
        XCTAssertEqual(store.row("song-4").retryCount, 2)
        XCTAssertEqual(store.row("song-5").diagnostic?.reason, "gone")
        XCTAssertEqual(try catalog.maintenanceCount(withAny: .failed), 2)

        // 迁移之后的改动先在待写里(读得到),落库后从目录读回一样。
        let failed = MetadataBackfillFlagSet(.failed, store)
        failed.subtract(["song-1"])
        failed.insert("song-9")
        XCTAssertEqual(failed.members(), ["song-2", "song-9"])
        await store.flushNow()
        XCTAssertEqual(Set(try catalog.maintenanceSongIDs(withAny: .failed)), ["song-2", "song-9"])
        XCTAssertEqual(failed.members(), ["song-2", "song-9"])

        // 整套清空之后再置的位留着。
        failed.removeAll()
        failed.insert("song-7")
        XCTAssertEqual(failed.members(), ["song-7"])
        await store.flushNow()
        XCTAssertEqual(try catalog.maintenanceSongIDs(withAny: .failed), ["song-7"])

        // 下次启动接上同一个目录:本次有效的位清掉,其余照旧。
        let next = MetadataBackfillMaintenanceStore(storage: .catalog)
        XCTAssertFalse(next.isReady)
        try await next.attach(catalog: catalog, reader: try catalog.makeMaintenanceReader())
        XCTAssertTrue(next.isReady)
        XCTAssertFalse(next.contains("song-3", .sessionGivenUp))
        XCTAssertTrue(next.contains("song-7", .failed))
        XCTAssertTrue(next.contains("song-0", .titleChecked))
    }

    func testWritesBeforeAttachLandAfterwards() async throws {
        let store = MetadataBackfillMaintenanceStore(storage: .catalog)
        store.update(["x", "y"], .init(setFlags: .titleChecked))
        XCTAssertTrue(store.contains("x", .titleChecked))
        let catalog = try makeCatalog()
        try await store.attach(catalog: catalog, reader: try catalog.makeMaintenanceReader())
        await store.flushNow()
        XCTAssertEqual(try catalog.maintenanceCount(withAny: .titleChecked), 2)
        XCTAssertEqual(store.rows(["x", "z"]).map { $0.flags.contains(.titleChecked) }, [true, false])
    }

    /// 一趟整库遍历已经读出了迁移提交之前的目录行(还没有记账行,底行是空的),逐行叠账时迁移刚好写完:以前马上换成
    /// 目录存法、放掉内存那一份,这一趟叠出的就是空行,标记全丢(整包测试里偶发 500 行只认出 389 行、状态多算 80 行)。
    /// 现在换存法等这一趟走完,其间叠出的仍是内存那一份;走完才换。
    func testMigrationWaitsForAWalkThatReadTheCatalogBeforeIt() async throws {
        let store = MetadataBackfillMaintenanceStore(storage: .memory)
        var legacy = MetadataBackfillMaintenanceStore.LegacyState()
        legacy.sets[MetadataBackfillMaintenanceFlags.titleChecked.rawValue] = ["song-0", "song-1"]
        store.loadLegacy(legacy)
        let catalog = try makeCatalog()
        let reader = try catalog.makeMaintenanceReader()
        let walk = store.beginWalk()
        let migration = Task { try await store.migrate(to: catalog, reader: reader) }
        let deadline = ContinuousClock.now + .seconds(10)
        while try catalog.maintenanceCount(withAny: .titleChecked) < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try catalog.maintenanceCount(withAny: .titleChecked), 2, "the migration wrote the state")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.storage, .memory, "the storage switched under a walk")
        XCTAssertTrue(store.overlaid(.empty, for: "song-1", in: walk).flags.contains(.titleChecked), "the walk lost the flag")
        store.endWalk(walk)
        try await migration.value
        XCTAssertEqual(store.storage, .catalog)
        XCTAssertTrue(store.contains("song-1", .titleChecked))
        let next = store.beginWalk()
        XCTAssertTrue(store.overlaid(.empty, for: "song-1", in: next).flags.isEmpty, "after the switch rows come from the catalog")
        store.endWalk(next)
    }

    /// 遍历早读了一批行(那时目录里还没有这几首的记账),之后刷写把改动落库、从待写里清掉:以前再叠就两头都没有,标记丢掉
    /// (剩余计数多算后按没变的修订号缓存一整个会话、选批重读已核过的歌)。现在遍历期间落库的改动按序重放到早读的底行上。
    func testWalkKeepsChangesFlushedAfterItReadTheRow() async throws {
        let store = MetadataBackfillMaintenanceStore(storage: .catalog)
        let catalog = try makeCatalog()
        try await store.attach(catalog: catalog, reader: try catalog.makeMaintenanceReader())
        let walk = store.beginWalk()
        store.update("x", .init(setFlags: .titleChecked))
        store.update("y", .init(setFlags: [.titleChecked, .failed]))
        await store.flushNow()
        store.update("y", .init(clearFlags: .failed))
        await store.flushNow()
        XCTAssertEqual(try catalog.maintenanceCount(withAny: .titleChecked), 2, "both rows reached the catalog")
        XCTAssertTrue(store.overlaid(.empty, for: "x", in: walk).flags.contains(.titleChecked), "the walk lost a flushed flag")
        XCTAssertEqual(store.overlaid(.empty, for: "y", in: walk).flags, .titleChecked, "the later clear replays after the set")
        let late = LibraryCatalogMaintenanceRow(flags: .titleChecked)
        XCTAssertEqual(store.overlaid(late, for: "y", in: walk).flags, .titleChecked, "a row read after the flush stays as read")
        store.endWalk(walk)
        let next = store.beginWalk()
        XCTAssertTrue(store.overlaid(.empty, for: "x", in: next).flags.isEmpty, "a walk started after the flush reads the catalog")
        store.endWalk(next)
    }
}
