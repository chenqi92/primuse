import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// C3:搜索索引从曲库目录准备时在一个版本里读的几样 —— 计数、按 id 取(按库内顺序)、一批 id 里哪些在、变更流水 ——
/// 与目录的普通读法答案相同;读的途中别处提交的写看不见(删索引行的依据不会是两个版本拼出来的)。
@Suite("Library catalog reads for the search index", .serialized)
struct LibraryCatalogSearchIndexSourceTests {
    private static func song(_ id: String, title: String = "t", source: String = "src") -> Song {
        Song(id: id, title: title, duration: 100, fileFormat: .flac, filePath: "Music/\(id).flac", sourceID: source)
    }

    @Test("Count, rows in library order and presence agree with the ordinary reads")
    func readsAgree() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = (0..<1_200).map { Self.song(String(format: "s%04d", $0), title: "Title \($0)", source: $0 % 3 == 0 ? "b" : "a") }
        try catalog.apply(upserts: songs)
        try catalog.apply(upserts: [], deletingIDs: ["s0007", "s0500"])
        try catalog.apply(upserts: [Self.song("s0003", title: "edited")])
        let asked = ["s1100", "missing", "s0003", "s0007", "s0002", "s0999", "s0500", "s0003"]
        let (read, revision) = try catalog.readingOneVersion { version in
            (
                count: try version.songCount(.everything),
                visible: try version.songCount(.visible),
                rows: try version.songsInLibraryOrder(ids: asked),
                present: try version.presentIDs(among: asked + songs.map(\.id))
            )
        }
        #expect(revision == (try catalog.revision()))
        #expect(read.count == (try catalog.songCount(.everything)))
        #expect(read.count == songs.count - 2)
        #expect(read.visible == (try catalog.songCount(.visible)))
        // 库内顺序 = 行号顺序;改过的那首还在原来的位置,重复、不存在、删掉的不在。
        #expect(read.rows.map(\.song.id) == ["s0002", "s0003", "s0999", "s1100"])
        #expect(read.rows.map(\.rowid) == (try catalog.rowids(forIDs: ["s0002", "s0003", "s0999", "s1100"])).compactMap { $0 })
        #expect(read.rows[1].song.title == "edited")
        #expect(read.rows.map(\.song) == (try catalog.songs(ids: ["s0002", "s0003", "s0999", "s1100"])))
        #expect(read.present == Set(songs.map(\.id)).subtracting(["s0007", "s0500"]))
    }

    @Test("The change feed read inside a version equals the ordinary read")
    func changeFeedInsideAVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [Self.song("a"), Self.song("b"), Self.song("c")])
        try LibraryCatalogChangeFeedTests.markImported(catalog)
        let start = try #require(try catalog.changeCursor())
        try catalog.apply(upserts: [Self.song("b", title: "changed"), Self.song("d")])
        try catalog.apply(upserts: [], deletingIDs: ["a"])
        try catalog.apply(upserts: [], renaming: ["c": "c2"])
        for limit in [100, 2] {
            let inside = try catalog.readingOneVersion { try catalog.changedSongIDs(since: start, limit: limit, in: $0) }.value
            #expect(inside == (try catalog.changedSongIDs(since: start, limit: limit)), "limit \(limit)")
        }
        let stale = LibraryCatalogChangeCursor(epoch: "other", seq: start.seq)
        #expect(try catalog.readingOneVersion { try catalog.changedSongIDs(since: stale, limit: 10, in: $0) }.value == nil)
    }

    @Test("A write committed during the read is not seen by it")
    func oneVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<10).map { Self.song("v\($0)") })
        let (seen, revision) = try catalog.readingOneVersion { version -> (before: Set<String>, after: Set<String>, count: Int) in
            let ids = (0..<12).map { "v\($0)" }
            let before = try version.presentIDs(among: ids)
            // 另一个线程在读事务开着时删一首、加两首,并提交。
            let committed = DispatchSemaphore(value: 0)
            Thread {
                _ = try? catalog.apply(upserts: [Self.song("v10"), Self.song("v11")], deletingIDs: ["v3"])
                committed.signal()
            }.start()
            committed.wait()
            return (before, try version.presentIDs(among: ids), try version.songCount(.everything))
        }
        #expect(seen.before == Set((0..<10).map { "v\($0)" }))
        #expect(seen.after == seen.before, "the version does not see the later commit")
        #expect(seen.count == 10)
        #expect(try catalog.revision() != revision)
        #expect(try catalog.songCount(.everything) == 11)
    }
}
