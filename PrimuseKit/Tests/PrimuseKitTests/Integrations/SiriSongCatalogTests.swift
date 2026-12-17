import Foundation
import GRDB
import Testing
@testable import PrimuseKit

@Suite("Short song title shortcuts")
struct SiriSongCatalogTests {
    @Test func cancelledCatalogDoesNotReturnPartialSuggestions() async {
        let input = (0..<1_200).map { song("cancelled-\($0)", "初晴") }
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return SiriSongCatalog.shortcuts(from: input, priorityIDs: [], limit: 80)
        }.value
        #expect(result.isEmpty)
    }

    @Test func boundedSelectionPreservesNewestDuplicateAndPriorityOrder() {
        var newest = song("duplicate", "清晨")
        newest.dateAdded = Date(timeIntervalSince1970: 30)
        var older = song("older", "晚霞")
        older.dateAdded = Date(timeIntervalSince1970: 20)
        let input = [song("duplicate", "山海"), older, song("priority", " 微风\n"), newest]
        let selected = SiriSongCatalog.shortcuts(from: input, priorityIDs: ["priority", "priority"], limit: 2)
        #expect(selected.map(\.id) == ["priority", "duplicate"])
        #expect(selected.last?.title == "清晨")
    }

    @Test func keepsDistinctRecordingsAndPrioritizesRecentSelections() {
        let songs = [song("a", "晨光"), song("b", "晨光"), song("c", "山海间"), song("long", "听见微风")]
        let selected = SiriSongCatalog.shortcuts(from: songs, priorityIDs: ["b", "b", "missing"], limit: 3)
        #expect(selected.map(\.id) == ["b", "a", "c"])
        #expect(SiriSongCatalog.shortcuts(from: songs, priorityIDs: ["b"], limit: 1).map(\.id) == ["b"])
    }

    @Test func reflectsRenamesAndRemovalInsteadOfRememberingTitles() {
        let before = SiriSongCatalog.shortcuts(from: [song("a", "晨光"), song("b", "山海间")], priorityIDs: [], limit: 10)
        let after = SiriSongCatalog.shortcuts(from: [song("a", "初晴")], priorityIDs: ["b"], limit: 10)
        #expect(before.count == 2)
        #expect(after.map(\.id) == ["a"])
        #expect(after.map(\.title) == ["初晴"])
    }

    @Test func excludesUnplayableEmptyAndUnsafeEntries() {
        var unplayable = song("empty", "某首歌")
        unplayable.filePath = ""
        let selected = SiriSongCatalog.shortcuts(
            from: [song("blank", "  "), song("file:///private/song", "山海"), unplayable, song("good", " 山海 ")],
            priorityIDs: [], limit: 10
        )
        #expect(selected.map(\.id) == ["good"])
    }

    @Test func boundsLargeLibrariesAndUsesStableOrdering() {
        let songs = (0..<1_200).map { song(String(format: "%04d", $0), "初晴") }
        let selected = SiriSongCatalog.shortcuts(from: songs.reversed(), priorityIDs: ["1199"], limit: 80)
        #expect(selected.count == 80)
        #expect(selected.first?.id == "1199")
        #expect(selected.last?.id == "0078")
        #expect(SiriSongCatalog.shortcuts(from: songs, priorityIDs: [], limit: 0).isEmpty)
    }

    @Test func protectsTheSharedLocalizedPhraseBudget() {
        for names in 1...4 {
            for stations in [0, 10, 50] {
                let slots = SiriSongCatalog.shortcutLimit(appNameCount: names, settingsCount: 36, stationCount: stations, bookCount: 8, podcastCount: 8)
                let reserved = 5 + 18 + 32 + 36 + stations * 4 + 24 + 24
                #expect(slots >= 0)
                if reserved * names <= 1_000 {
                    #expect((slots + reserved) * names <= 1_000)
                    #expect((slots + reserved + 1) * names > 1_000)
                } else {
                    #expect(slots == 0)
                }
            }
        }
    }

    /// 流式那一版(只留够格的优先歌和最新的 `limit` 首)与原来先建整库 id 表、再有界挑选的结果相同。
    @Test(arguments: [1, 2, 3, 4, 5] as [UInt64])
    func streamingSelectionMatchesTheWholeLibraryAlgorithm(seed: UInt64) {
        var state = seed
        func next(_ upperBound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(upperBound))
        }
        let titles = ["初晴", "某首歌", "海", "山海间", "不能再作为短歌名", "Hi", "Kite Story", "  ", "晚风"]
        for round in 0..<40 {
            let songs: [Song] = (0..<(20 + next(300))).map { index in
                var value = song("s\(seed)-\(round)-\(index)", titles[next(titles.count)])
                value.dateAdded = Date(timeIntervalSince1970: TimeInterval(next(12)))
                if next(10) == 0 { value.filePath = "" }
                return value
            }
            var priority: [String] = (0..<next(8)).map { _ in songs[next(songs.count)].id }
            if next(3) == 0 { priority.append("missing") }
            if let first = priority.first, next(2) == 0 { priority.append(first) }
            let limit = next(30)
            let streamed = SiriSongCatalog.shortcuts(priorityIDs: priority, limit: limit) { body in
                for song in songs where !body(song) { return }
            }
            #expect(streamed.map(\.id) == Self.reference(songs, priorityIDs: priority, limit: limit).map(\.id),
                    "seed \(seed) round \(round) limit \(limit)")
        }
    }

    /// 原来的整库算法(改成流式之前的 `shortcuts(from:priorityIDs:limit:)`),作对照。
    private static func reference(_ songs: [Song], priorityIDs: [String], limit: Int) -> [Song] {
        guard limit > 0 else { return [] }
        var byID: [String: Int] = [:]
        for index in songs.indices {
            let song = songs[index]
            guard song.isPlayable else { continue }
            let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty && title.count <= 3
                && SiriRadioStationCatalog.safeDisplayName(title) != nil
                && SiriRadioStationCatalog.isSafeIdentifier(song.id) {
                byID[song.id] = index
            }
        }
        var selected: [Song] = []
        for id in priorityIDs {
            if let index = byID.removeValue(forKey: id) {
                selected.append(songs[index])
                if selected.count == limit { return selected }
            }
        }
        let remaining = byID.values.sorted {
            songs[$0].dateAdded != songs[$1].dateAdded ? songs[$0].dateAdded > songs[$1].dateAdded : songs[$0].id < songs[$1].id
        }.prefix(limit - selected.count)
        return selected + remaining.map { songs[$0] }
    }

    // MARK: - 曲库目录上挑

    /// 目录上挑(`shortcuts(in:…)`:优先的按 id 找、其余按加入时间从新到旧读几列、只解码挑中的)与拿可见音乐整库流式挑的相同:
    /// 停用源、加入时间相同按 id 排、路径为空(看时长)、标题里的 NUL、不安全的 id、重复与不在的优先 id。
    @Test(arguments: [11, 12, 13] as [UInt64])
    func catalogSelectionMatchesTheStreamingOne(seed: UInt64) throws {
        var state = seed
        func next(_ upperBound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(upperBound))
        }
        let titles = ["初晴", "某首歌", "海", "山海间", "不能再作为短歌名", "Hi", "Kite Story", "  ", "夜\0", " 微风\n", "晚风"]
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var undecidable = 0
        let songs: [Song] = (0..<600).map { index in
            var value = song(next(25) == 0 ? "file:///s\(index)" : "s\(seed)-\(index)", titles[next(titles.count)])
            value.sourceID = next(5) == 0 ? "b" : "a"
            value.dateAdded = Date(timeIntervalSince1970: TimeInterval(next(40)))
            if next(12) == 0 {
                value.filePath = ""
                value.duration = next(2) == 0 ? 0 : 180
            }
            if value.filePath.isEmpty || value.title.utf8.contains(0) { undecidable += 1 }
            return value
        }
        try catalog.apply(upserts: songs)
        try catalog.setSourceEnabled(false, sourceID: "b")
        for round in 0..<12 {
            var priority: [String] = (0..<next(10)).map { _ in songs[next(songs.count)].id }
            if next(3) == 0 { priority.append("missing") }
            if let first = priority.first, next(2) == 0 { priority.append(first) }
            let limit = [0, 1, 3, 20, 80, 700][round % 6]
            let streamed = try SiriSongCatalog.shortcuts(priorityIDs: priority, limit: limit) { body in
                try catalog.forEachSong(.visibleMusic) { _, song in body(song) }
            }
            let selection = try catalog.readingOneVersion { read in
                try SiriSongCatalog.catalogShortcuts(in: read, priorityIDs: priority, limit: limit)
            }.value
            #expect(selection.songs.map(\.id) == streamed.map(\.id), "seed \(seed) round \(round) limit \(limit)")
            #expect(selection.songs.map(\.title) == streamed.map(\.title))
            #expect(selection.decodedRows <= streamed.count + undecidable, "decoded only the chosen and the undecidable rows")
        }
    }

    /// 大曲库里短歌名不少:按加入时间从新到旧读到够了就停,不把整库读一遍,只解码挑中的那几首。
    @Test func catalogSelectionStopsOnceItHasEnough() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs: [Song] = (0..<3_000).map { index in
            var value = song(String(format: "big-%05d", index), index % 3 == 0 ? "某首歌" : "Syn Long Title \(index)")
            value.dateAdded = Date(timeIntervalSince1970: TimeInterval(index / 2))
            return value
        }
        try catalog.apply(upserts: songs)
        let priority = ["big-00003", "big-00004", "big-00006"]
        let selection = try catalog.readingOneVersion { read in
            try SiriSongCatalog.catalogShortcuts(in: read, priorityIDs: priority, limit: 80)
        }.value
        let streamed = try SiriSongCatalog.shortcuts(priorityIDs: priority, limit: 80) { body in
            try catalog.forEachSong(.visibleMusic) { _, song in body(song) }
        }
        #expect(selection.songs.map(\.id) == streamed.map(\.id))
        #expect(selection.songs.count == 80)
        #expect(selection.examinedRows < 300, "read \(selection.examinedRows) rows of 3,000")
        #expect(selection.decodedRows == 80, "decoded only the chosen songs")
    }

    /// 按加入时间读走 `song_sort_dateAdded`(倒着读、不排序),优先的按 id 的唯一索引找;都不整表扫描。
    @Test func catalogSelectionStatementsUseTheIndexes() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: (0..<50).map { song("plan-\($0)", $0 % 2 == 0 ? "某首歌" : "Syn Long") })
        final class Statements: @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [String] = []
            func append(_ sql: String) { lock.withLock { seen.append(sql) } }
            var all: [String] { lock.withLock { seen } }
        }
        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in statements.append(sql) })
        defer { SlowStatementLogTesting.uninstall() }
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }
        _ = try traced.readingOneVersion { read in
            try SiriSongCatalog.shortcuts(in: read, priorityIDs: ["plan-3", "plan-4"], limit: 5)
        }
        let newestFirst = statements.all.filter { $0.contains("ORDER BY s.dateAdded DESC") && $0.contains("s.filePath <> ''") }
        let byID = statements.all.filter { $0.contains("s.id IN (") && $0.contains("s.filePath <> ''") }
        #expect(!newestFirst.isEmpty && !byID.isEmpty)
        for sql in Set(newestFirst + byID) {
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { $0["detail"] as String }
            }
            let description = plan.joined(separator: " | ")
            #expect(!plan.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") }, "scans the song table: \(description)")
            #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "sorts: \(description)")
            let index = sql.contains("s.id IN (") ? "song_id" : "song_sort_dateAdded"
            #expect(plan.contains { $0.hasPrefix("SEARCH s ") && $0.contains(index) }, "uses \(index): \(description)")
        }
    }

    private func song(_ id: String, _ title: String) -> Song {
        Song(id: id, title: title, fileFormat: .mp3, filePath: "\(id).mp3", sourceID: "fixture", dateAdded: Date(timeIntervalSince1970: 0))
    }
}
