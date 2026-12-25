import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// 同一句 SQL 两处都用:一处交给 GRDB 执行,一处为了快自己绑参数。GRDB 执行完不复位,两处拿到的又是同一条语句。
@Suite("Library catalog statements shared between two writers")
struct LibraryCatalogSharedStatementTests {
    @Test("A statement the library just ran can be bound and run directly, again and again")
    func boundAfterTheLibraryRanIt() throws {
        let queue = try DatabaseQueue()
        try queue.write { db in
            try db.execute(sql: "CREATE TABLE shared (number INTEGER, writer TEXT)")
            let sql = "INSERT INTO shared (number, writer) VALUES (?, ?)"
            for number in 1...3 {
                try db.cachedStatement(sql: sql).execute(arguments: [number, "library"])
                let statement = try db.cachedStatement(sql: sql)
                CatalogStatement.bind([.int(Int64(number)), .text("direct")], to: statement)
                try CatalogStatement.execute(statement, in: db)
                let handle = statement.readyHandle
                CatalogStatement.bindInt(Int64(number), handle: handle, index: 1)
                CatalogStatement.bindText("handle", handle: handle, index: 2)
                try CatalogStatement.execute(statement, in: db)
            }
            #expect(try String.fetchAll(db, sql: "SELECT writer || number FROM shared ORDER BY rowid") == [
                "library1", "direct1", "handle1", "library2", "direct2", "handle2", "library3", "direct3", "handle3",
            ])
        }
    }

    @Test("Songs are written right after a folder tag changed, for every kind the tag can give")
    func writesAfterATagChange() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let nas = MusicSource(id: "nas", name: "NAS", type: .webdav, extraConfig: "[\"/Shelf\"]")
        func configuration(_ kind: ListeningContentKind?) -> LibraryGroupingConfiguration {
            var classification = SpokenWordClassificationInputs.empty
            classification.folderRules = SpokenWordFolderRules(
                folderTags: ["nas": kind.map { ["/Shelf": $0] } ?? [:]], sources: [LibraryFolderSourceDescriptor(source: nas)]
            )
            return LibraryGroupingConfiguration(classification: classification)
        }
        func song(_ number: Int, title: String) -> Song {
            Song(
                id: "shelf-\(number)", title: title, albumTitle: "Harbour", artistName: "Ada Harbor", trackNumber: number,
                duration: 60, fileFormat: .mp3, filePath: "/Shelf/Harbour/\(number).mp3", sourceID: "nas"
            )
        }
        try catalog.setGroupingConfiguration(configuration(nil))
        try catalog.apply(upserts: (1...3).map { song($0, title: "Part \($0)") })
        for (round, kind) in [ListeningContentKind.spokenWord, .podcast, .excluded, .music, .spokenWord].enumerated() {
            try catalog.setGroupingConfiguration(configuration(kind))
            // 紧接着的一批写入:一首新的,一首改了名的。
            try catalog.apply(upserts: [song(10 + round, title: "New \(round)"), song(1, title: "Renamed \(round)")])
            #expect(try catalog.contentKind(songID: "shelf-\(10 + round)") == catalog.contentKind(songID: "shelf-1"))
            #expect(try catalog.song(id: "shelf-1")?.title == "Renamed \(round)")
        }
        withExtendedLifetime(temporary) {}
    }
}
