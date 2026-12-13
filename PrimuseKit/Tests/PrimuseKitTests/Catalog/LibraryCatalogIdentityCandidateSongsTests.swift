import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// AI 歌单按路径、标题重新认歌要的候选(`identityCandidateSongs`):行由 `song_path`、`song_match` 两条索引挑,范围只做过滤;
/// 找出来的与把范围逐首解码(`forEachSong`)再按路径、标题筛出来的完全相同 —— 规范等价的两种写法、NUL、字面上的 U+FFFD、
/// 停用源、只在歌单里的歌、同一个文件的几轨,键还没验证(读标题一列)时也一样;多于上限时只物化上限那么多(路径对上的先留),
/// 物化守卫不报。例子里的标题、路径都是合成的。抓语句用的慢语句日志、物化守卫的处理器是进程里共用的设置:这一套串行跑,用完卸掉。
@Suite("Library catalog identity candidate songs", .serialized)
struct LibraryCatalogIdentityCandidateSongsTests {
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []

        func append(_ value: String) { lock.withLock { values.append(value) } }
        var all: [String] { lock.withLock { values } }
    }

    static func song(_ id: String, title: String, path: String, source: String = "a") -> Song {
        Song(id: id, title: title, artistName: "Syn Artist", duration: 200, fileFormat: .flac, filePath: path, sourceID: source)
    }

    /// 源 a、c 启用,b 停用;x17 只在歌单里(类别 `collectionOnly`)。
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
            song("x10", title: "Syn Unrelated", path: "Music/shared.flac"),
            song("x11", title: "Syn Unrelated", path: "Music/shared.flac", source: "b"),
            song("x12", title: "Syn Elsewhere \u{FFFD}", path: "Music/a/12.flac"),
            song("x13", title: "Syn Unrelated", path: "Music/shared.flac", source: "c"),
            song("x14", title: "Syn Night", path: "Music/c/14.flac", source: "c"),
            song("x15", title: "Syn Cue One", path: "Music/a/album.flac"),
            song("x16", title: "Syn Cue Two", path: "Music/a/album.flac"),
            song("x17", title: "Syn Night", path: "Music/a/17.flac"),
            song("x18", title: "Syn Lone", path: "Music/a/x\u{FFFD}y.flac"),
        ]
        songs += (0..<200).map { song(String(format: "f%03d", $0), title: "Syn Filler \($0)", path: "Music/fill/\($0).flac") }
        songs += (0..<30).map { song(String(format: "m%03d", $0), title: "Syn Many", path: "Music/many/\($0).flac") }
        return songs
    }

    static let titles: Set<String> = ["Syn Night", "Caf\u{E9}", "Syn A\0B", "Syn Lit\u{FFFD}", "Syn Missing"]
    static let paths: Set<String> = [
        "Music/Caf\u{E9}/05.flac", "Music/Cafe\u{301}/04.flac", "Music/a/x\0y.flac", "Music/shared.flac",
        "Music/a/album.flac", "Music/a/missing.flac",
    ]

    static func catalog(_ temporary: TemporaryCatalog) throws -> LibraryCatalog {
        let catalog = temporary.catalog
        var classification = SpokenWordClassificationInputs.empty
        classification.collectionOnlySongIDs = ["x17"]
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", classification: classification))
        try catalog.apply(upserts: fixture())
        try catalog.setSourceEnabled(false, sourceID: "b")
        return catalog
    }

    /// 原来那一遍:把范围逐首解码,按路径、标题筛(`resolveAIIdentities` 改之前就是这样拿 `.visible` 找候选的)。
    static func walked(_ catalog: LibraryCatalog, _ scope: LibrarySongScope, paths: Set<String>, titles: Set<String>) throws -> [Song] {
        var songs: [Song] = []
        try catalog.forEachSong(scope) { _, song in
            if paths.contains(song.filePath) || titles.contains(song.title) { songs.append(song) }
            return true
        }
        return songs
    }

    /// 旧版的写:修订号动了、标题主体键的记号没跟上,键不再可信。
    static func invalidateMatchKeys(_ catalog: LibraryCatalog) throws {
        try catalog.pool.write { db in
            try db.execute(sql: "UPDATE catalogMeta SET value = CAST(CAST(value AS INTEGER) + 1 AS TEXT) WHERE key = 'revision'")
        }
    }

    static let scopes: [LibrarySongScope] = [.visible, .visibleMusic, .everything, .source("c"), .source("b", includesDisabled: false)]

    @Test("The candidates are the rows the walk over the scope keeps, with and without trusted title keys")
    func candidatesMatchTheWalk() throws {
        let temporary = try TemporaryCatalog()
        let catalog = try Self.catalog(temporary)
        #expect(try catalog.contentKind(songID: "x17") == .collectionOnly)

        let expected = try Self.walked(catalog, .visible, paths: Self.paths, titles: Self.titles)
        #expect(expected.map(\.id) == ["x01", "x04", "x05", "x06", "x07", "x10", "x13", "x14", "x15", "x16", "x17"], "the walk itself, spelled out")
        let found = try catalog.identityCandidateSongs(.visible, paths: Self.paths, titles: Self.titles)
        #expect(!found.readEveryTitle, "a catalog written through the API has verified title keys")
        #expect(found.isComplete)
        #expect(found.songs == expected)
        #expect(found.songs.contains { $0.id == "x05" }, "a title and a path in the other normalization form are the same string")
        #expect(!found.songs.contains { ["x02", "x03"].contains($0.id) }, "the same core title is not the same title")
        #expect(!found.songs.contains { $0.id == "x08" }, "a literal U+FFFD asked for is not the NUL stored in its place")
        #expect(!found.songs.contains { $0.id == "x18" }, "a NUL asked for is not a literal U+FFFD in the path")
        #expect(!found.songs.contains { ["x09", "x11"].contains($0.id) }, "rows of a disabled source are not visible")

        let asked: [(paths: Set<String>, titles: Set<String>)] = [
            (Self.paths, Self.titles), (Self.paths, []), ([], Self.titles), (["Music/many/3.flac"], ["Syn Many"]),
        ]
        for (paths, titles) in asked {
            for scope in Self.scopes {
                let walk = try Self.walked(catalog, scope, paths: paths, titles: titles)
                #expect(try catalog.identityCandidateSongs(scope, paths: paths, titles: titles).songs == walk)
            }
        }
        #expect(try catalog.identityCandidateSongs(.visible, paths: [], titles: []) == LibraryIdentityCandidateSongs(
            songs: [], isComplete: true, readEveryTitle: false
        ))

        // 键不可信:标题一列读一遍,答案相同。
        try Self.invalidateMatchKeys(catalog)
        let read = try catalog.identityCandidateSongs(.visible, paths: Self.paths, titles: Self.titles)
        #expect(read.readEveryTitle, "unverified keys: every title in the scope is read")
        #expect(read.isComplete)
        #expect(read.songs == expected)
        for scope in Self.scopes {
            let walk = try Self.walked(catalog, scope, paths: Self.paths, titles: Self.titles)
            #expect(try catalog.identityCandidateSongs(scope, paths: Self.paths, titles: Self.titles).songs == walk)
        }
        #expect(try !catalog.identityCandidateSongs(.visible, paths: Self.paths, titles: []).readEveryTitle, "no titles asked: none read")
    }

    @Test("Over the limit: the path hits first, then the title hits in library order, never more than the limit")
    func limitKeepsPathHitsFirst() throws {
        let temporary = try TemporaryCatalog()
        let catalog = try Self.catalog(temporary)
        let walk = try Self.walked(catalog, .visible, paths: Self.paths, titles: Self.titles)
        let pathHits = walk.filter { Self.paths.contains($0.filePath) }
        let titleOnly = walk.filter { !Self.paths.contains($0.filePath) }
        #expect(pathHits.count == 7 && titleOnly.count == 4)

        for trusted in [true, false] {
            if !trusted { try Self.invalidateMatchKeys(catalog) }
            for limit in [0, 3, pathHits.count, pathHits.count + 1, walk.count - 1, walk.count, walk.count + 5] {
                let found = try catalog.identityCandidateSongs(.visible, paths: Self.paths, titles: Self.titles, limit: limit)
                let kept = Set((pathHits.prefix(limit) + titleOnly.prefix(max(0, limit - pathHits.count))).map(\.id))
                #expect(found.songs == walk.filter { kept.contains($0.id) }, "limit \(limit), trusted keys \(trusted)")
                #expect(found.isComplete == (limit >= walk.count), "limit \(limit), trusted keys \(trusted)")
                #expect(found.readEveryTitle == !trusted)
            }
        }
    }

    @Test("More candidates than the materialization cap: a path hit at the end of the library is kept and the guard stays quiet")
    func materializationCapKeepsTheGuardQuiet() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let crowd = (0...LibraryScale.maxMaterializedRows).map {
            Self.song(String(format: "c%05d", $0), title: "Syn Crowd", path: "Music/crowd/\($0).flac")
        }
        try catalog.apply(upserts: crowd + [Self.song("last", title: "Syn Last", path: "Music/last.flac")])

        let violations = Collected()
        LibraryScaleGuard.setViolationHandlerForTesting { violations.append($0) }
        defer { LibraryScaleGuard.setViolationHandlerForTesting(nil) }
        for trusted in [true, false] {
            if !trusted { try Self.invalidateMatchKeys(catalog) }
            let found = try catalog.identityCandidateSongs(.visible, paths: ["Music/last.flac"], titles: ["Syn Crowd"])
            #expect(found.readEveryTitle == !trusted)
            #expect(!found.isComplete)
            #expect(found.songs.count == LibraryScale.maxMaterializedRows)
            #expect(found.songs.map(\.id) == crowd.prefix(LibraryScale.maxMaterializedRows - 1).map(\.id) + ["last"])
        }
        #expect(violations.all.filter { $0.contains("IdentityCandidateSongs") }.isEmpty, "\(violations.all)")
    }

    @Test("The candidate statements search song_path and song_match; only unverified keys read the title column")
    func candidatePlansSearchTheIndexes() throws {
        let temporary = try TemporaryCatalog()
        _ = try Self.catalog(temporary)
        let statements = Collected()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }

        func plan(_ sql: String) throws -> [String] {
            let placeholders = sql.filter { $0 == "?" }.count
            let arguments = StatementArguments(Array(repeating: DatabaseValue.null, count: placeholders))
            return try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments).map { $0["detail"] as String }
            }
        }
        func isTitleRead(_ sql: String) -> Bool {
            sql.hasPrefix("SELECT s.rowid, s.title FROM song s WHERE") && !sql.contains(" IN (?")
        }

        #expect(try !traced.identityCandidateSongs(.visible, paths: Self.paths, titles: Self.titles).readEveryTitle)
        let indexed = Set(statements.all.filter { $0.contains("pathHash IN (") || $0.contains("matchKey IN (") })
        #expect(indexed.count == 2, "one statement per index: \(indexed)")
        for sql in indexed.sorted() {
            let detail = try plan(sql)
            let description = detail.joined(separator: " | ")
            print("identity-candidate-songs plan: \(sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")) => \(description)")
            let index = sql.contains("pathHash IN (") ? "song_path" : "song_match"
            #expect(sql.contains("+s.sourceKey NOT IN (SELECT key FROM source WHERE enabled = 0)"), "the scope only filters: \(sql)")
            #expect(detail.contains { $0.hasPrefix("SEARCH s ") && $0.contains(index) }, "searches \(index): \(description)")
            #expect(!detail.contains { $0 == "SCAN s" || $0.hasPrefix("SCAN s ") }, "scans the song table: \(description)")
        }
        #expect(!statements.all.contains(where: isTitleRead), "trusted keys: the title column is not read")

        try Self.invalidateMatchKeys(traced)
        #expect(try traced.identityCandidateSongs(.visible, paths: Self.paths, titles: Self.titles).readEveryTitle)
        let titleReads = Set(statements.all.filter(isTitleRead))
        #expect(titleReads.count == 1, "\(titleReads)")
        for sql in titleReads {
            let detail = try plan(sql)
            let description = detail.joined(separator: " | ")
            print("identity-candidate-songs plan: \(sql) => \(description)")
            #expect(!detail.contains { $0.contains("TEMP B-TREE") }, "no sort for the title column: \(description)")
        }
    }
}
