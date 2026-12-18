import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 别的设备的歌单成员、播放记录按标题或路径认本机的歌(CK-b)要的候选(`identityCandidateRowids`):键可信时按 `song_match`、
/// `song_path` 两条索引找,不把整库读一遍(真机 40 万首一遍 6–7 秒,占着读连接,主线程上的读排在后面);物化、按原文比过之后
/// 与原来整库读标题、路径两列筛出来的相同(规范等价的写法、NUL、字面上的 U+FFFD、停用源、超过上限)。
/// 整库导出前的计数(`exportSizeInputs`、`songIDBytes`)只走覆盖索引,数出来的与逐行数的相同。
/// 例子里的标题、路径都是合成的。抓语句用的慢语句日志是进程里共用的设置:这一套串行跑,用完卸掉。
@Suite("Library catalog identity candidates and export counts", .serialized)
struct LibraryCatalogIdentityCandidatesTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []

        func append(_ sql: String) { lock.withLock { seen.append(sql) } }
        var all: [String] { lock.withLock { seen } }
    }

    static func song(_ id: String, title: String, path: String, source: String = "a") -> Song {
        Song(id: id, title: title, artistName: "Syn Artist", duration: 200, fileFormat: .flac, filePath: path, sourceID: source)
    }

    static func fixture() -> [Song] {
        var songs = [
            song("x01", title: "Syn Night", path: "Music/a/01.flac"),
            song("x02", title: "Syn Night (Live)", path: "Music/a/02.flac"),
            song("x03", title: "syn night", path: "Music/a/03.flac"),
            song("x04", title: "Caf\u{E9}", path: "Music/Caf\u{E9}/04.flac"),
            song("x05", title: "Cafe\u{301}", path: "Music/Cafe\u{301}/05.flac"),
            song("x06", title: "Syn A\0B", path: "Music/a/06.flac"),
            song("x07", title: "Syn Other", path: "Music/a/x\0y.flac"),
            song("x08", title: "Syn Lit\0", path: "Music/a/08.flac"),
            song("x09", title: "Syn Night", path: "Music/b/09.flac", source: "b"),
            song("x10", title: "Syn Unrelated", path: "Music/a/shared.flac"),
            song("x11", title: "Syn Unrelated", path: "Music/b/shared.flac", source: "b"),
            song("x12", title: "Syn Elsewhere \u{FFFD}", path: "Music/a/12.flac"),
        ]
        songs += (0..<200).map { song(String(format: "f%03d", $0), title: "Syn Filler \($0)", path: "Music/fill/\($0).flac") }
        songs += (0..<30).map { song(String(format: "m%03d", $0), title: "Syn Many", path: "Music/many/\($0).flac") }
        return songs
    }

    static let titles: Set<String> = ["Syn Night", "Caf\u{E9}", "Syn A\0B", "Syn Lit\u{FFFD}", "Syn Missing"]
    static let paths: Set<String> = ["Music/Caf\u{E9}/05.flac", "Music/a/x\0y.flac", "Music/a/shared.flac", "Music/a/missing.flac"]

    /// 原来那一遍(`LibraryCatalogSongLookup.identityCandidates` 改之前):整库读标题、路径两列筛,带 U+FFFD 的行先算进来,
    /// 命中的物化后按原文再比。
    static func walked(_ catalog: LibraryCatalog, titles: Set<String>, paths: Set<String>, limit: Int = 5_000) throws -> [String]? {
        var rowids: [Int32] = []
        var overflowed = false
        try catalog.forEachSongTitleAndPath(.everything) { rowid, title, path in
            guard titles.contains(title) || paths.contains(path)
                || title.unicodeScalars.contains("\u{FFFD}") || path.unicodeScalars.contains("\u{FFFD}") else { return true }
            guard rowids.count < limit else {
                overflowed = true
                return false
            }
            rowids.append(rowid)
            return true
        }
        guard !overflowed else { return nil }
        return try catalog.songs(rowids: rowids).filter { titles.contains($0.title) || paths.contains($0.filePath) }.map(\.id)
    }

    static func found(
        _ catalog: LibraryCatalog, titles: Set<String>, paths: Set<String>, limit: Int = 5_000
    ) throws -> (ids: [String], usedIndexes: Bool)? {
        guard let found = try catalog.identityCandidateRowids(titles: titles, paths: paths, limit: limit) else { return nil }
        let ids = try catalog.songs(rowids: found.rowids).filter { titles.contains($0.title) || paths.contains($0.filePath) }.map(\.id)
        return (ids, found.usedIndexes)
    }

    @Test("By the indexes, the candidates are what the walk over every title and path finds")
    func indexedCandidatesMatchTheWalk() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: Self.fixture())
        try catalog.setSourceEnabled(false, sourceID: "b")

        let expected = try #require(try Self.walked(catalog, titles: Self.titles, paths: Self.paths))
        #expect(Set(expected) == ["x01", "x04", "x05", "x06", "x07", "x09", "x10"], "the walk itself, spelled out")
        let indexed = try #require(try Self.found(catalog, titles: Self.titles, paths: Self.paths))
        #expect(indexed.usedIndexes, "a catalog written through the API has verified keys")
        #expect(indexed.ids == expected)
        #expect(indexed.ids.contains("x05"), "a title and a path in the other normalization form are the same string")
        #expect(!indexed.ids.contains("x02") && !indexed.ids.contains("x03"), "the same core title is not the same title")
        #expect(!indexed.ids.contains("x08"), "a literal U+FFFD asked for is not the NUL stored in its place")
        #expect(!indexed.ids.contains("x12"), "a row whose column holds U+FFFD is only a candidate")

        for (titles, paths) in [(Set(["Syn Many"]), Set<String>()), (Set<String>(), Set(["Music/many/3.flac"])),
                                (Set(["Cafe\u{301}"]), Set(["Music/Cafe\u{301}/04.flac"]))] {
            #expect(try Self.found(catalog, titles: titles, paths: paths)?.ids == Self.walked(catalog, titles: titles, paths: paths))
        }
        #expect(try Self.found(catalog, titles: ["Syn Many"], paths: [], limit: 10)?.ids == nil, "more hits than the limit: not complete")
        #expect(try Self.walked(catalog, titles: ["Syn Many"], paths: [], limit: 10) == nil)

        // 旧版的写:修订号动了、键的记号没跟上 —— 照旧整库读两列,答案相同。
        try catalog.pool.write { db in
            try db.execute(sql: "UPDATE catalogMeta SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'revision'")
        }
        let walkedAgain = try #require(try Self.found(catalog, titles: Self.titles, paths: Self.paths))
        #expect(!walkedAgain.usedIndexes, "unverified keys: the walk answers")
        #expect(walkedAgain.ids == expected)
        let raw = try #require(try catalog.identityCandidateRowids(titles: Self.titles, paths: Self.paths))
        var everyFFFD: [Int32] = []
        try catalog.forEachSongTitleAndPath(.everything) { rowid, title, path in
            if Self.titles.contains(title) || Self.paths.contains(path)
                || title.unicodeScalars.contains("\u{FFFD}") || path.unicodeScalars.contains("\u{FFFD}") { everyFFFD.append(rowid) }
            return true
        }
        #expect(raw.rowids == everyFFFD, "the walk keeps the rows it always kept")
    }

    @Test("The candidate statements search song_match and song_path and never scan the song table")
    func candidatePlansSearchTheIndexes() throws {
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: Self.fixture())
        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }
        let found = try #require(try traced.identityCandidateRowids(titles: Self.titles, paths: Self.paths))
        #expect(found.usedIndexes)

        let candidates = Set(statements.all.filter { $0.contains("matchKey IN (") || $0.contains("pathHash IN (") })
        #expect(candidates.count == 2, "one statement per index: \(candidates)")
        for sql in candidates {
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { $0["detail"] as String }
            }
            let description = plan.joined(separator: " | ")
            let index = sql.contains("matchKey IN (") ? "song_match" : "song_path"
            #expect(plan.contains { $0.hasPrefix("SEARCH s ") && $0.contains(index) }, "searches \(index): \(description)")
            #expect(!plan.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") }, "scans the song table: \(description)")
        }
        #expect(
            !statements.all.contains { $0.contains("SELECT s.rowid, s.title, s.filePath FROM song s WHERE 1") },
            "the walk over every title and path was not issued"
        )
    }

    @Test("The export counts agree with counting row by row, and read only covering indexes")
    func exportCountsReadCoveringIndexes() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let longSource = "syn-source-\(String(repeating: "x", count: 30))"
        var songs = (0..<40).map { Self.song("e\($0)", title: "Syn \($0)", path: "Music/e/\($0).flac", source: $0 % 3 == 0 ? longSource : "a") }
        songs.append(Self.song("e-\u{E9}-wide", title: "Syn Wide", path: "Music/e/wide.flac", source: "b"))
        try catalog.apply(upserts: songs)
        try catalog.setSourceEnabled(false, sourceID: "b")

        let (inputs, idBytes) = try catalog.readingOneVersion { read in
            (try read.exportSizeInputs(), try read.songIDBytes())
        }.value
        let rowCount = try catalog.readingOneVersion { read in try read.rowids(.everything).count }.value
        #expect(inputs.songCount == rowCount)
        #expect(inputs.songCount == songs.count)
        #expect(inputs.sourceIDBytes == songs.reduce(0) { $0 + $1.sourceID.utf8.count })
        #expect(idBytes == songs.reduce(0) { $0 + LibraryCatalogDerivedFields.columnText($1.id).utf8.count })
        let empty = try TemporaryCatalog()
        let nothing = try empty.catalog.readingOneVersion { read in (try read.exportSizeInputs(), try read.songIDBytes()) }.value
        #expect(nothing.0 == LibraryCatalogExportSizeInputs(songCount: 0, sourceIDBytes: 0))
        #expect(nothing.1 == 0)

        for sql in ["SELECT s.sourceKey, count(*) FROM song s GROUP BY s.sourceKey", "SELECT sum(length(CAST(s.id AS BLOB))) FROM song s"] {
            let plan = try catalog.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }
            }
            let description = plan.joined(separator: " | ")
            #expect(plan.contains { $0.hasPrefix("SCAN s USING COVERING INDEX") }, "reads a covering index: \(description)")
            #expect(!plan.contains { $0 == "SCAN s" }, "reads the song table: \(description)")
        }
    }

    @Test("authoritativeExportSongCountPastLimit detects deterministic over-limit catalogs via covering indexes")
    func authoritativeExportLowerBoundProbe() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let path = temporary.path
        // Not authoritative yet -> nil.
        #expect(LibraryCatalog.authoritativeExportSongCountPastLimit(
            atCatalogPath: path, minimumEncodedSongBytes: 120, byteLimit: 100
        ) == nil)

        let source = "src-\(String(repeating: "a", count: 32))"
        let songs = (0..<50).map { Self.song("id-\(String(repeating: "b", count: 12))-\($0)", title: "T\($0)", path: "/p/\($0).flac", source: source) }
        try catalog.apply(upserts: songs)
        try catalog.markAuthoritative(minimumSongsContentRevision: try catalog.songsContentRevision())

        let perSong = 120
        let baseFloor = songs.count * perSong + (songs.count - 1) + songs.reduce(0) { $0 + $1.sourceID.utf8.count }
        let idBytes = songs.reduce(0) { $0 + $1.id.utf8.count }
        // Above baseFloor -> skipped without songIDBytes lookup.
        #expect(LibraryCatalog.authoritativeExportSongCountPastLimit(
            atCatalogPath: path, minimumEncodedSongBytes: perSong, byteLimit: baseFloor - 1
        ) == songs.count)
        // Between baseFloor and baseFloor + idBytes -> uses songIDBytes and detects limit exceeded.
        #expect(LibraryCatalog.authoritativeExportSongCountPastLimit(
            atCatalogPath: path, minimumEncodedSongBytes: perSong, byteLimit: baseFloor + idBytes - 1
        ) == songs.count)
        // Exactly at baseFloor + idBytes -> not past limit.
        #expect(LibraryCatalog.authoritativeExportSongCountPastLimit(
            atCatalogPath: path, minimumEncodedSongBytes: perSong, byteLimit: baseFloor + idBytes
        ) == nil)
    }
}
