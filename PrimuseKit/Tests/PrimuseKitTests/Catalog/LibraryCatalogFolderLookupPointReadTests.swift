import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 按歌曲 id 找它在哪个文件夹(`folderLookups(ids:)`,首页的文件夹发现在主线程上用播放记录问)走按 id 读专用的连接:
/// 连接池里的两条读连接都被整库遍历占着时照样马上答完,答案与直接在池里查的一样。
@Suite("Library catalog folder lookups by song id")
struct LibraryCatalogFolderLookupPointReadTests {
    @Test("Folder lookups answer while both pooled readers are held, with the same rows as a pooled query")
    func folderLookupsDoNotWaitForThePool() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = (0..<1_200).map { index in
            Song(id: "f\(index)", title: "t\(index)", duration: 100, fileFormat: .flac,
                 filePath: "Music/\(index % 7)/\(index).flac", sourceID: index % 3 == 0 ? "B" : "A")
        }
        try catalog.apply(upserts: songs)
        let asked = songs.map(\.id) + ["missing-1", "missing-2"]

        // 直接在池里查同一句,作为答案。
        let expected = try catalog.reader.read { db -> [String: String] in
            var rows: [String: String] = [:]
            for chunk in LibraryCatalog.chunks(of: asked) {
                let cursor = try Row.fetchCursor(db, sql: """
                    SELECT s.id, s.rowid, source.id, s.kind FROM song s JOIN source ON source.key = s.sourceKey
                    WHERE s.id IN (\(LibraryCatalog.placeholders(chunk.count)))
                    """, arguments: StatementArguments(chunk))
                while let row = try cursor.next() {
                    let id: String = row[0]
                    let rowid: Int64 = row[1]
                    let source: String = row[2]
                    let kind: Int = row[3]
                    rows[id] = "\(rowid) \(source) \(kind)"
                }
            }
            return rows
        }
        #expect(expected.count == songs.count)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        for _ in 0..<LibraryScale.maximumReaderCount {
            DispatchQueue.global().async {
                try? catalog.forEachSongIdentity(.everything) { _, _, _ in
                    entered.signal()
                    release.wait()
                    return false
                }
            }
        }
        for _ in 0..<LibraryScale.maximumReaderCount { entered.wait() }
        // 看门狗:出了问题也在八秒后放开占着的连接,测试不会整个挂住。
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
            for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }
        }

        let started = ContinuousClock.now
        let lookups = try catalog.folderLookups(ids: asked)
        let elapsed = started.duration(to: .now)
        for _ in 0..<LibraryScale.maximumReaderCount { release.signal() }

        #expect(elapsed < .seconds(4), "the folder lookup waited for a pooled reader")
        #expect(lookups.mapValues { "\($0.rowid) \($0.sourceID) \($0.kind)" } == expected)
    }
}
