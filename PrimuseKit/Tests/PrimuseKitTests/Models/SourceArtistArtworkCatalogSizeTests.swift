import Foundation
import Testing
@testable import PrimuseKit

/// 每首歌的目录表常驻内存并写进快照,只留够得着歌手图的行;每首歌得到的引用与整张表一致。
@Suite("Artist artwork table keeps only useful rows")
struct SourceArtistArtworkCatalogSizeTests {
    @Test("Songs and folders that cannot reach an artist image take no resident row")
    func keepsOnlyRowsThatReachAnImage() throws {
        var items = [
            item(path: "/Music", name: "Music", parent: "/", directory: true),
            item(path: "/Music/Testora", name: "Testora", parent: "/Music", directory: true),
            item(path: "/Music/Testora/Live", name: "Live", parent: "/Music/Testora", directory: true),
            item(path: "/Music/Testora/Testora.jpg", name: "Testora.jpg", parent: "/Music/Testora"),
            item(path: "/Music/Testora/Live/one.flac", name: "one.flac", parent: "/Music/Testora/Live", songIDs: ["near"]),
        ]
        for folder in 0..<40 {
            let directory = "/Music/Folder \(folder)"
            items.append(item(path: directory, name: "Folder \(folder)", parent: "/Music", directory: true))
            for track in 0..<50 {
                items.append(item(path: "\(directory)/\(track).flac", name: "\(track).flac", parent: directory,
                                  songIDs: ["far-\(folder)-\(track)"]))
            }
        }
        let index = makeIndex(items)
        let whole = SourceArtistArtworkCatalog(sourceID: "source", index: index)
        let compact = SourceArtistArtworkCatalog.resolvable(sourceID: "source", index: index)

        #expect(whole.residentRowCount == 2_044)
        // 一首歌,加上它往上走到图片所在目录的那一层。
        #expect(compact.residentRowCount == 2)
        #expect(compact == whole.keepingOnlyResolvable())
        #expect(compact == SourceArtistArtworkCatalog.resolvable(sourceID: "source", index: SourceSyncIndex(index)))
        #expect(compact.automaticReference(forSongID: "near", artistNames: ["Testora"]) != nil)
        for songID in whole.songParentDirectories.keys {
            #expect(compact.automaticReference(forSongID: songID, artistNames: ["Testora"])
                == whole.automaticReference(forSongID: songID, artistNames: ["Testora"]))
        }
    }

    @Test("A server song titled like an image does not keep a row for every song")
    func imageLikeServerTitleStaysSmall() {
        var index = SourceSyncIndexFixtures.server(songs: 2_000, albums: 100)
        let folder = index.values.first { !$0.isDirectory }?.parentPath ?? ""
        index["hierarchy-song:odd"] = SourceSyncIndexFixtures.item(
            "hierarchy-song:odd", path: "/songs/odd.flac", name: "Sample Picture.jpg", parent: folder, songs: ["odd"]
        )
        let whole = SourceArtistArtworkCatalog(sourceID: "source", index: index)
        let compact = SourceArtistArtworkCatalog.resolvable(sourceID: "source", index: index)

        #expect(whole.songParentDirectories.count == 2_001)
        #expect(compact.candidatesByDirectory == whole.candidatesByDirectory)
        // 只有那一张专辑目录里的歌:2,000 首分在 100 张专辑里,每张 20 首。
        #expect(compact.songParentDirectories.count == 21)
        #expect(compact.directoryParents.isEmpty)
    }

    @Test("Every index shape resolves the same references with the compact table")
    func compactTableResolvesTheSame() {
        for (name, dictionary) in SourceSyncIndexFixtures.allShapes {
            let whole = SourceArtistArtworkCatalog(sourceID: "s", index: dictionary)
            let compact = SourceArtistArtworkCatalog.resolvable(sourceID: "s", index: dictionary)
            #expect(compact == whole.keepingOnlyResolvable(), "\(name)")
            #expect(compact.keepingOnlyResolvable() == compact, "\(name)")
            let artists = whole.candidatesByDirectory.values.joined().map(\.normalizedArtistName) + ["Nobody"]
            for songID in whole.songParentDirectories.keys {
                #expect(compact.automaticReference(forSongID: songID, artistNames: artists)
                    == whole.automaticReference(forSongID: songID, artistNames: artists), "\(name) \(songID)")
            }
        }
    }

    @Test("A folder chain that loops ends, reaching an image or not")
    func loopingFoldersEnd() {
        let index = makeIndex([
            item(path: "/A", name: "A", parent: "/B", directory: true),
            item(path: "/B", name: "B", parent: "/A", directory: true),
            item(path: "/A/song.flac", name: "song.flac", parent: "/A", songIDs: ["looping"]),
            item(path: "/C", name: "C", parent: "/D", directory: true),
            item(path: "/D", name: "D", parent: "/C", directory: true),
            item(path: "/D/Testora.jpg", name: "Testora.jpg", parent: "/D"),
            item(path: "/C/song.flac", name: "song.flac", parent: "/C", songIDs: ["reaching"]),
        ])
        let compact = SourceArtistArtworkCatalog.resolvable(sourceID: "source", index: index)
        #expect(Set(compact.songParentDirectories.keys) == ["reaching"])
        #expect(compact.automaticReference(forSongID: "reaching", artistNames: ["Testora"]) != nil)
    }

    /// 上百万行的索引多走一遍就是几秒处理器时间:有图片时走两遍(找图片、比对名字并收歌),没有就一遍。
    @Test("The table is built in two passes over the index, one when there is no image")
    func passesOverTheIndex() {
        let songs = (0..<20).map { track in
            item(path: "/Music/Testora/\(track).flac", name: "\(track).flac", parent: "/Music/Testora", songIDs: ["song-\(track)"])
        }
        let folder = item(path: "/Music/Testora", name: "Testora", parent: "/Music", directory: true)
        let image = item(path: "/Music/Testora/Testora.jpg", name: "Testora.jpg", parent: "/Music/Testora")

        let withImage = CountedIndex(items: makeIndex(songs + [folder, image]))
        let table = SourceArtistArtworkCatalog.resolvable(sourceID: "source", index: withImage)
        #expect(table.songParentDirectories.count == 20)
        #expect(withImage.passes.count == 2)

        let withoutImage = CountedIndex(items: makeIndex(songs + [folder]))
        #expect(SourceArtistArtworkCatalog.resolvable(sourceID: "source", index: withoutImage).residentRowCount == 0)
        #expect(withoutImage.passes.count == 1)
    }

    /// 数一数整份条目被走了几遍。
    private struct CountedIndex: SourceSyncIndexContents {
        final class Passes { var count = 0 }

        var items: [String: SourceSyncIndexedItem]
        let passes = Passes()

        var values: Dictionary<String, SourceSyncIndexedItem>.Values {
            passes.count += 1
            return items.values
        }
        var isEmpty: Bool { items.isEmpty }
        var count: Int { items.count }
        subscript(key: String) -> SourceSyncIndexedItem? {
            get { items[key] }
            set { items[key] = newValue }
        }
        func item(forKey key: String) -> SourceSyncIndexedItem? { items[key] }
        func makeIterator() -> Dictionary<String, SourceSyncIndexedItem>.Iterator { items.makeIterator() }
    }

    private func makeIndex(
        _ items: [SourceSyncIndexedItem]
    ) -> [String: SourceSyncIndexedItem] {
        Dictionary(uniqueKeysWithValues: items.map { ($0.stableKey, $0) })
    }

    private func item(
        path: String,
        name: String,
        parent: String,
        directory: Bool = false,
        songIDs: [String] = [],
        revision: String? = nil
    ) -> SourceSyncIndexedItem {
        SourceSyncIndexedItem(
            stableKey: "path:\(path.lowercased())",
            path: path,
            displayName: name,
            parentPath: parent,
            isDirectory: directory,
            songIDs: songIDs,
            size: directory ? 0 : 123,
            modifiedDate: nil,
            revision: revision
        )
    }
}
