import Foundation
import Testing
@testable import PrimuseKit

/// 改一首歌时只有推断专辑艺人读的列变了才让它所在的范围重推:打开「合并同名合作专辑」时一个范围是全库同名的歌,
/// 只改歌名这类改动不该把整个标题重读一遍;改了署名照样重推,结果与参考模型、整库重建一致。
@Suite("Library catalog regroup seeds", .serialized)
struct LibraryCatalogRegroupSeedTests {
    typealias Reference = LibraryGroupingDifferentialTests

    @Test("Every column the inference reads is one the writer compares")
    func groupingInputsAreCompared() {
        let names = SongWriteContext.groupingInputColumnNames
        #expect(names.count == LibraryCatalogSongCodec.groupingColumnCount - 2, "\(names)")
        #expect(Set(names).isSubset(of: Set(SongWriteContext.writeColumns)), "\(names)")
        #expect(SongWriteContext.groupingInputIndices.count == names.count)
    }

    @Test("A title edit can turn an apparent compilation into independent singles and back")
    func titleEditChangesSingleGrouping() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var a = Reference.song("a", path: "/mix/a.flac", album: "归舟", artist: "声岚", albumArtist: "声岚", track: 1)
        var b = Reference.song("b", path: "/mix/b.flac", album: "归舟", artist: "纸船", track: 2)
        a.title = "归舟"
        b.title = "片尾曲"
        b.contentMetadata = SongContentMetadata(releaseType: "Single")
        let other = Reference.song("c", path: "/other/c.flac", album: "远岸", artist: "纸船")
        try catalog.apply(upserts: [a, b, other])
        func credits() throws -> [String] {
            let ids = try catalog.visibleAlbumIDs(forSongIDs: ["a", "b"])
            #expect(ids.count == 2)
            return try Set(ids.values).compactMap { try catalog.visibleAlbum(id: $0)?.artistName }.sorted()
        }
        #expect(try credits() == ["Various Artists"])
        b.title = "归舟"
        try catalog.apply(upserts: [b])
        #expect(try credits() == ["声岚", "纸船"])
        try catalog.rebuildGrouping()
        #expect(try credits() == ["声岚", "纸船"])
        var config = LibraryGroupingConfiguration()
        config.artistNames.mergesSameNamedAlbums = true
        try catalog.setGroupingConfiguration(config)
        #expect(try credits() == ["Various Artists"])
        config.artistNames.mergesSameNamedAlbums = false
        config.artistNames.mergesCollaborativeAlbums = false
        try catalog.setGroupingConfiguration(config)
        #expect(try credits() == ["声岚", "纸船"])
        b.title = "片尾曲"
        try catalog.apply(upserts: [b])
        #expect(try credits() == ["Various Artists"])
    }

    @Test("A server refresh for covers and play counts preserves grouping and still publishes changes")
    func refreshAssetsWithoutRegrouping() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var tracks = (1...48).map { (index: Int) in
            Reference.song("track-\(index)", path: "/record/\(index).flac", album: "Lights", artist: "Band", track: index)
        }
        let original = try catalog.apply(upserts: tracks)
        for index in tracks.indices {
            tracks[index].coverArtFileName = "lights.jpg"
            tracks[index].serverPlayCount = index + 1
        }
        let refresh = try catalog.apply(upserts: tracks)
        #expect(refresh.updatedRowids == original.insertedRowids)
        #expect(refresh.revision > original.revision)
        #expect(catalog.lastWriteWork.rowsWritten == tracks.count)
        let restored = try #require(try catalog.song(id: tracks[2].id))
        #expect(restored.serverPlayCount == 3)
        #expect(restored.coverArtFileName == "lights.jpg")
        let snapshot = try Reference.catalogSnapshot(catalog)
        try catalog.rebuildGrouping()
        #expect(try Reference.catalogSnapshot(catalog) == snapshot)
        var illustrated = restored
        illustrated.artistArtworkFileName = "band.jpg"
        try catalog.apply(upserts: [illustrated])
        #expect(catalog.lastWriteWork.rowsWritten > 1)
        let withArtist = try Reference.catalogSnapshot(catalog)
        try catalog.rebuildGrouping()
        #expect(try Reference.catalogSnapshot(catalog) == withArtist)
    }

    @Test("A title-only edit leaves the same-titled albums alone; a credit edit still regroups them like a rebuild")
    func titleOnlyEditSkipsTheWholeTitle() throws {
        var model = Reference.Model()
        model.configuration.artistNames.mergesCollaborativeAlbums = true
        model.configuration = LibraryGroupingConfiguration(
            artistNames: model.configuration.artistNames, unknownArtist: Reference.unknownArtist
        )
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(model.configuration)
        // 同名专辑 Hits 散在 40 个文件夹、两个源里;另有一张 A & B 合作的,打开合并后并到 A 那张。
        var songs: [Song] = []
        for folder in 0..<40 {
            for track in 1...3 {
                songs.append(Reference.song(
                    "h\(folder)-\(track)", source: folder.isMultiple(of: 2) ? "nas" : "smb",
                    path: "/m/\(folder)/\(track).flac", album: "Hits", artist: "Artist \(folder)", track: track
                ))
            }
        }
        songs.append(Reference.song("a1", path: "/t/a/1.flac", album: "Together", artist: "A", track: 1))
        songs.append(Reference.song("a2", source: "smb", path: "/t/b/2.flac", album: "Together", artist: "A & B", track: 2))
        for var song in songs {
            Reference.fill(&song, configuration: model.configuration)
            model.upsert(song)
        }
        try catalog.apply(upserts: model.songs)
        #expect(try Reference.catalogSnapshot(catalog) == Reference.referenceSnapshot(model))

        // 只改歌名:不重读别的 Hits。
        var renamed = try #require(model.songs.first { $0.id == "h7-2" })
        renamed.title += " (live)"
        Reference.fill(&renamed, configuration: model.configuration)
        model.upsert(renamed)
        try catalog.apply(upserts: [renamed])
        // 同名的 Hits 一共 120 首:重推整个标题至少要读这么多行。
        #expect(catalog.lastWriteWork.rowsRead < 60, "rowsRead \(catalog.lastWriteWork.rowsRead)")
        #expect(try Reference.catalogSnapshot(catalog) == Reference.referenceSnapshot(model))

        // 改署名:整个标题照样重推(合并要看全库同名的歌),结果与参考模型、整库重建一致。
        var recredited = try #require(model.songs.first { $0.id == "a1" })
        recredited.artistName = "B"
        Reference.fill(&recredited, configuration: model.configuration)
        model.upsert(recredited)
        try catalog.apply(upserts: [recredited])
        let expected = Reference.referenceSnapshot(model)
        let actual = try Reference.catalogSnapshot(catalog)
        #expect(actual == expected, "\(Reference.describeDifference(actual, expected))")

        var moved = try #require(model.songs.first { $0.id == "h3-1" })
        moved.albumArtistName = "Artist 4"
        Reference.fill(&moved, configuration: model.configuration)
        model.upsert(moved)
        try catalog.apply(upserts: [moved])
        #expect(catalog.lastWriteWork.rowsRead >= 120, "rowsRead \(catalog.lastWriteWork.rowsRead)")
        let afterMove = Reference.referenceSnapshot(model)
        #expect(try Reference.catalogSnapshot(catalog) == afterMove)
        try catalog.rebuildGrouping()
        #expect(try Reference.catalogSnapshot(catalog) == afterMove)
    }
}
