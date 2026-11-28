import Foundation
import Testing
@testable import PrimuseKit

/// U12:设备互传发送一侧从曲库目录建的源(`WiFiTransferCatalogIndex`)与按源的歌建的(`WiFiTransferLibraryIndex`)
/// 给出的相同 —— 组与先后、每组几首、能发几首,一组展开后的先后,勾一组、整个源、全选给出的 id,建的时候已勾的歌
/// 认出的组与计数。随机曲库(怪路径、CUE、流、不支持的格式、大小为 0),四种源类型,几个查找词。
@Suite("Wi-Fi transfer catalog index")
struct WiFiTransferCatalogIndexTests {
    private static let sources: [(id: String, type: MusicSourceType)] = [
        ("src-smb", .smb), ("src-nas", .local), ("src-webdav", .webdav), ("primuse.appleMusic.system", .appleMusic),
    ]

    private static func sourceSongs(_ catalog: LibraryCatalog, _ sourceID: String) throws -> [Song] {
        let rowids = try catalog.rowList(LibrarySongScope(sourceID: sourceID)).rowids
        var songs: [Song] = []
        var start = 0
        while start < rowids.count {
            let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
            songs += try catalog.songs(rowids: rowids[start..<end])
            start = end
        }
        return songs
    }

    /// 组的先后:同 `build` 的比较;比较相等的几组(内存那一份按字典的次序摆,本来就不定)按名字排开再比。
    private static func less(_ lhs: WiFiTransferLibraryGroupID, _ rhs: WiFiTransferLibraryGroupID) -> Bool {
        let order = (lhs.album?.albumTitle ?? "").localizedStandardCompare(rhs.album?.albumTitle ?? "")
        return order == .orderedSame ? (lhs.album?.artistName ?? "") < (rhs.album?.artistName ?? "") : order == .orderedAscending
    }

    private static func ordered(_ albums: [WiFiTransferLibraryIndex.Album]) -> [String] {
        var result: [String] = []
        var run: [String] = []
        for (offset, album) in albums.enumerated() {
            let key = "\(album.id.album?.albumTitle ?? "-")|\(album.id.album?.artistName ?? "-")|\(album.count)|\(album.eligibleCount)"
            if offset > 0, less(albums[offset - 1].id, album.id) {
                result += run.sorted()
                run = []
            }
            run.append(key)
        }
        return result + run.sorted()
    }

    @Test("Groups, counts, order, toggles and selection equal the index built from the songs", arguments: [UInt64(5), 23])
    func matchesTheSongIndex(seed: UInt64) async throws {
        for disabled in [Set<String>(), ["src-webdav"]] {
            let temporary = try LibraryCatalogBrowseOrderTests.makeCatalog(seed: seed, count: 500, disabled: disabled)
            let catalog = temporary.catalog
            for (sourceID, type) in Self.sources {
                let songs = try Self.sourceSongs(catalog, sourceID)
                for query in ["", "a", "Ada", "zz-none"] {
                    let context = "seed \(seed) disabled \(disabled.sorted()) source \(sourceID) query '\(query)'"
                    let loaded = try await WiFiTransferLibraryIndex.build(
                        sourceID: sourceID, sourceType: type, songs: songs, query: query
                    )
                    let index = try WiFiTransferCatalogIndex.build(
                        sourceID: sourceID, sourceType: type, query: query, selected: [], catalog: catalog
                    )
                    #expect(index.songCount == loaded.songCount, "\(context): songs")
                    #expect(index.eligibleCount == loaded.eligibleCount, "\(context): eligible")
                    #expect(Self.ordered(index.albums) == Self.ordered(loaded.albums), "\(context): groups, order and counts")
                    #expect(zip(index.albums, index.albums.dropFirst()).allSatisfy { !Self.less($1.id, $0.id) },
                            "\(context): sorted")
                    #expect(Set(index.albumsByID.keys) == Set(loaded.albumsByID.keys), "\(context): groups by id")
                    if disabled.contains(sourceID) { #expect(index.songCount == 0, "\(context): a disabled source lists nothing") }

                    // 一组展开后的先后;列出来的能发的歌认得出组,不能发的认不出(同内存那一份)。
                    for album in index.albums {
                        let ordered = try index.orderedSongIDs(in: album.id)
                        #expect(ordered == (try loaded.orderedSongIDs(in: album.id)), "\(context): order in \(album.id)")
                        for id in ordered {
                            #expect(index.group(forEligibleSongID: id) == loaded.group(forEligibleSongID: id),
                                    "\(context): group of \(id)")
                        }
                    }
                    // 勾一组、整个源、全选。
                    for album in index.albums where album.eligibleCount <= WiFiTransferLibraryGrouping.selectionLimit {
                        #expect(try index.toggling(album.id, in: []) == (try loaded.toggling(album.id, in: [])),
                                "\(context): toggle \(album.id)")
                    }
                    #expect(try index.toggling(nil, in: []) == (try loaded.toggling(nil, in: [])), "\(context): toggle source")
                    #expect(try index.selectingAll(in: []) == (try loaded.selectingAll(in: [])), "\(context): select all")
                    let missing = WiFiTransferLibraryGroupID(song: Song(
                        id: "x", title: "x", albumTitle: "No such album \(seed)", fileFormat: .flac, filePath: "/x.flac",
                        sourceID: sourceID
                    ))
                    #expect(try index.toggling(missing, in: ["keep"]) == (try loaded.toggling(missing, in: ["keep"])),
                            "\(context): an unknown group changes nothing")
                }

                // 建的时候已勾的歌:能发的认出组,计数与内存那一份相同;别的源的、不能发的、不认识的不算。
                let loaded = try await WiFiTransferLibraryIndex.build(sourceID: sourceID, sourceType: type, songs: songs, query: "")
                var selected = Set(songs.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.id))
                selected.insert("no-such-song")
                selected.insert("other-\(seed)")
                let index = try WiFiTransferCatalogIndex.build(
                    sourceID: sourceID, sourceType: type, query: "", selected: selected, catalog: catalog
                )
                let context = "seed \(seed) disabled \(disabled.sorted()) source \(sourceID) selection"
                #expect(index.selectionCounts(in: selected) == loaded.selectionCounts(in: selected), "\(context): counts")
                for id in selected {
                    #expect(index.group(forEligibleSongID: id) == loaded.group(forEligibleSongID: id), "\(context): \(id)")
                }
            }
        }
    }

    @Test("A toggle above the selection limit is refused before reading ids; cancellation stops the build")
    func limitsAndCancellation() throws {
        let temporary = try TemporaryCatalog()
        let songs = (0..<(WiFiTransferLibraryGrouping.selectionLimit + 5)).map { index in
            Song(id: "big-\(index)", title: "Track \(index)", albumTitle: "Huge", artistName: "Ada", fileFormat: .flac,
                 filePath: "/Huge/\(index).flac", sourceID: "big", fileSize: 1_000)
        }
        try temporary.catalog.apply(upserts: songs)
        let index = try WiFiTransferCatalogIndex.build(
            sourceID: "big", sourceType: .smb, query: "", selected: [], catalog: temporary.catalog
        )
        #expect(index.eligibleCount == songs.count)
        let group = try #require(index.albums.first?.id)
        #expect(throws: WiFiTransferError.tooLarge) { try index.toggling(group, in: []) }
        #expect(throws: WiFiTransferError.tooLarge) { try index.selectingAll(in: []) }
        #expect(throws: CancellationError.self) {
            try WiFiTransferCatalogIndex.build(
                sourceID: "big", sourceType: .smb, query: "", selected: [], catalog: temporary.catalog, isCancelled: { true }
            )
        }
    }
}
