import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 按 id、按名字取几张专辑、几位艺人时,「有没有可见音乐」按行查统计表的主键,不把整张统计表扫一遍。
///
/// 旧写法 `key IN (SELECT albumKey FROM albumSourceStat WHERE kind = 0 AND sourceKey IN (…))` 每执行一次都扫整张
/// `albumSourceStat` 建临时表(真机 8.8 万行,取一张专辑几十毫秒;界面在主线程上一张一张地取)。这里把这些入口
/// 发出去的语句抓下来看执行计划。抓语句用的慢语句日志是进程里共用的设置,所以串行跑、用完卸掉;别的测试同时开的
/// 目录记进来的语句只要碰了统计表也得守这条规矩。
@Suite("Library catalog visible album and artist lookups", .serialized)
struct LibraryCatalogVisibleProbePlanTests {
    private final class Statements: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        private var recording = false

        func start() { lock.withLock { recording = true } }
        func append(_ sql: String) { lock.withLock { if recording { seen.append(sql) } } }
        var all: [String] { lock.withLock { seen } }
    }

    /// 两个源上的歌,停用其中一个:可见的专辑、艺人与整库不同,查询才会带上「有可见音乐」的条件。
    private static func makeCatalog() throws -> TemporaryCatalog {
        let temporary = try TemporaryCatalog()
        var songs: [Song] = []
        for index in 0..<40 {
            // 每三张专辑里一张整张在 B 上:停用 B 之后它不可见。
            let source = index / 4 % 3 == 0 ? "B" : "A"
            songs.append(Song(
                id: "s\(index)", title: "t\(index)", albumTitle: "Album \(index / 4)",
                artistName: index % 3 == 0 ? "Singer \(index % 5)、Guest" : "Singer \(index % 5)",
                albumArtistName: "Singer \(index / 4 % 5)", trackNumber: index % 4 + 1, discNumber: 1,
                duration: 100 + Double(index), fileFormat: .flac,
                filePath: "/\(source)/Album \(index / 4)/\(index).flac", sourceID: source, genre: "Pop"
            ))
        }
        try temporary.catalog.apply(upserts: songs)
        try temporary.catalog.setSourceEnabled(false, sourceID: "B")
        return temporary
    }

    @Test("Album and artist lookups by id or name never scan a statistics table, and answer like the visible lists")
    func lookupsProbeTheStatisticsPerRow() throws {
        let temporary = try Self.makeCatalog()
        let statements = Statements()
        SlowStatementLogTesting.install(LibraryCatalogSlowStatementLog(threshold: 0) { _, _, sql in
            statements.append(sql)
        })
        defer { SlowStatementLogTesting.uninstall() }
        // 新开一份句柄:连接是在装上日志之后准备的,语句才抓得到。
        let traced = try LibraryCatalog(path: temporary.path)
        defer { traced.close() }

        // 整份列表(专辑墙、艺人列表)本来就要看每一行,不在这里查;从这之后才记语句。
        let albums = try traced.albums(keys: traced.albumKeys(visibleOnly: true).keys)
        let artists = try traced.artists(keys: traced.artistKeys(visibleOnly: true).keys)
        let hiddenAlbums = try traced.albums(keys: traced.albumKeys(visibleOnly: false).keys, visibleCounts: false)
            .filter { !albums.map(\.id).contains($0.id) }
        #expect(!albums.isEmpty && !artists.isEmpty && !hiddenAlbums.isEmpty, "a disabled source hides some albums")
        statements.start()

        for album in albums {
            #expect(try traced.visibleAlbum(id: album.id) == album)
            #expect(try traced.visibleAlbumCandidates(titled: album.title).contains(album))
        }
        for album in hiddenAlbums { #expect(try traced.visibleAlbum(id: album.id) == nil) }
        #expect(try traced.albums(visibleIDs: albums.reversed().map(\.id) + hiddenAlbums.map(\.id)) == albums.reversed())
        for artist in artists {
            #expect(try traced.visibleArtist(id: artist.id) == artist)
            #expect(try traced.visibleArtistCandidates(named: artist.name).contains(artist))
        }
        for artist in try traced.albumArtistIndexForReference().artists {
            #expect(try traced.visibleAlbumArtist(id: artist.id) == artist)
        }
        _ = try traced.albumReleaseCategories(albumIDs: albums.map(\.id) + hiddenAlbums.map(\.id))

        // 只看按 id、按名字挑行的语句(别的测试同时跑的整份列表也会记进来,那些本来就要扫)。
        let lookupShapes = [
            "FROM album WHERE id = ?", "FROM album WHERE id IN (", "FROM album WHERE titleKey = ?",
            "FROM artistRef WHERE id = ?", "FROM artist WHERE nameKey = ?", "artistRef = ?1", "a.id IN (",
        ]
        let probing = Set(statements.all.filter { sql in
            (sql.contains("albumSourceStat") || sql.contains("artistSourceStat")) && lookupShapes.contains { sql.contains($0) }
        })
        #expect(probing.count >= 6, "each lookup ran its own statement")
        let creditQueries = probing.filter { $0.contains("FROM albumArtistCredit WHERE artistRef") }
        #expect(!creditQueries.isEmpty)
        // 对照:旧写法在同一个目录上的计划确实是整表扫,这条测试拦得住改回去的写法。
        let old = "SELECT key FROM album WHERE id = NULL AND key IN (SELECT albumKey FROM albumSourceStat"
            + " WHERE kind = 0 AND sourceKey IN (\(LibraryCatalog.enabledSourcesSQL)))"
        let oldPlan = try traced.pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(old)").map { row -> String in row["detail"] }
        }
        #expect(oldPlan.contains { $0.hasPrefix("SCAN albumSourceStat") }, "\(oldPlan)")
        for sql in probing {
            // 执行计划不看值:占位符(含 `?1`)换成 NULL。
            let unbound = sql.replacingOccurrences(of: "?1", with: "NULL").replacingOccurrences(of: "?", with: "NULL")
            let plan = try traced.pool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(unbound)").map { row -> String in row["detail"] }
            }
            let description = plan.joined(separator: " | ")
            if creditQueries.contains(sql) {
                #expect(plan.contains { $0.contains("albumArtistCredit_artist") }, "\(description)")
                #expect(plan.contains { $0.hasPrefix("SEARCH album USING INTEGER PRIMARY KEY") }, "\(description)")
                #expect(!plan.contains { $0.hasPrefix("SCAN album ") && !$0.contains("album_bullet") }, "\(description)")
            }
            #expect(
                !plan.contains { $0.hasPrefix("SCAN albumSourceStat") || $0.hasPrefix("SCAN artistSourceStat") },
                "scans a statistics table: \(description)"
            )
        }
    }

    @Test("A source switch changes whole-name and split credits, including before background indexes are ready")
    func switchedArtistCredits() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        func song(_ id: String, _ singer: String, _ owner: String, _ source: String, _ names: [String]? = nil) -> Song {
            Song(id: id, title: id, albumTitle: "Record \(id)", artistName: singer, albumArtistName: owner,
                 trackNumber: 1, discNumber: 1, duration: 90, fileFormat: .flac,
                 filePath: "/\(source)/\(id).flac", sourceID: source, sourceAlbumArtistNames: names)
        }
        try catalog.apply(upserts: [
            song("1", "Ada", "Various Artists", "A"), song("2", "Bea", "Bea", "B"),
            song("3", "Cora", "Ada • Bea", "A"), song("4", "Cora", "Dara • Eli", "A", ["Dara", "Eli"]),
        ])
        try catalog.pool.write { db in
            try db.execute(sql: "DROP INDEX album_artistRef; DROP INDEX album_bullet")
        }
        var ids = Set<String>()
        for enabled in [true, false, true, false] {
            try catalog.setSourceEnabled(enabled, sourceID: "B")
            let index = try catalog.albumArtistIndexForReference()
            ids.formUnion(index.artists.map(\.id))
            #expect(ids.count >= 4)
            for id in ids {
                let expected = index.artists.first { $0.id == id }
                #expect(try catalog.visibleAlbumArtist(id: id) == expected)
                #expect(try catalog.creditedAlbumIDs(artistID: id) == (index.albumIDsByArtistID[id] ?? []))
                #expect(try catalog.albumOnlyArtistAlbumIDs(id: id) == (index.albumIDsByAlbumOnlyArtistID[id] ?? []))
            }
            if !enabled { #expect(try catalog.buildPendingSortIndexes()) }
        }
    }
}
