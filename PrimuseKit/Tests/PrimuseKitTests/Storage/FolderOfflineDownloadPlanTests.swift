import Foundation
import Testing
@testable import PrimuseKit

/// U12:「下载整个文件夹」从曲库目录按页挑出来的(`FolderOfflineDownloadPlan`)与模型在内存里时建的请求
/// (`FolderOfflineDownloadRequest`)同一批、同一个先后、同样的排除 —— 每个源的每个节点、一页三首(跨页)、
/// 启用的网络源、停用的源、本机源(不下)、没有源;Apple Music 虚拟集合(内存版分区,同一首在几个集合里)
/// 答出来的与内存里相同(那个源的歌本来就不给下);建完之后删掉的行不要;取消时抛出。
@Suite("Folder offline download plan from the catalog", .serialized)
struct FolderOfflineDownloadPlanTests {
    private static func sources(_ id: String) -> [MusicSource?] {
        var disabled = MusicSource(id: id, name: id, type: .webdav)
        disabled.isEnabled = false
        return [MusicSource(id: id, name: id, type: .webdav), disabled, MusicSource(id: id, name: id, type: .local), nil]
    }

    private static func expectSamePlan(
        memory: LibraryFolderIndex, catalog: LibraryFolderIndex, store: LibraryCatalog,
        songForID: (String) -> Song?, _ label: String
    ) throws -> Int {
        var pending = memory.sourceNodeIDs
        var compared = 0
        while let id = pending.popLast() {
            for source in sources(id.sourceID) {
                let expected = FolderOfflineDownloadRequest(
                    nodeID: id, index: memory, source: source, songForID: songForID
                )?.songs.map(\.id) ?? []
                let plan = try FolderOfflineDownloadPlan.rowids(
                    nodeID: id, index: catalog, source: source, catalog: store, pageSize: 3
                )
                #expect(try store.songIDs(atRowids: Array(plan)).compactMap { $0 } == expected,
                        "\(label): node \(id) source \(source.map { "\($0.type) enabled=\($0.isEnabled)" } ?? "none")")
                compared += expected.count
            }
            pending.append(contentsOf: memory.children(of: id).map(\.id))
        }
        return compared
    }

    @Test("Random libraries: every node and source picks what the in-memory request picks", arguments: Array(UInt64(1)...UInt64(8)))
    func randomLibraries(seed: UInt64) throws {
        let library = LibraryFolderCatalogIndexTests.randomLibrary(seed: seed)
        let temporary = try LibraryFolderCatalogIndexTests.makeCatalog(library)
        let byID = Dictionary(library.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unlisted: (String) -> LibraryFolderSourceDescriptor? = { $0 == library.unlisted.sourceID ? library.unlisted : nil }
        let memory = LibraryFolderIndexBuilder.build(
            sources: LibraryFolderCatalogIndexTests.memoryDescriptors(library, songs: library.songs), songs: library.songs
        )
        let built = try LibraryFolderIndexBuilder.build(
            sources: library.configured,
            catalog: LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: false),
            unlistedSource: unlisted
        )
        let compared = try Self.expectSamePlan(
            memory: memory, catalog: built, store: temporary.catalog, songForID: { byID[$0] }, "seed \(seed)"
        )
        #expect(compared > 0, "seed \(seed): something was picked")

        // 建完之后删掉的歌两边都不要。
        let removed = library.songs.filter { built.nodeID(containingSongID: $0.id) != nil }.prefix(4)
        _ = try temporary.catalog.apply(upserts: [], deletingIDs: removed.map(\.id))
        let gone = Set(removed.map(\.id))
        _ = try Self.expectSamePlan(
            memory: memory, catalog: built, store: temporary.catalog,
            songForID: { gone.contains($0) ? nil : byID[$0] }, "seed \(seed) after deletes"
        )
        let root = try #require(built.sourceNodeIDs.first)
        #expect(throws: CancellationError.self) {
            _ = try FolderOfflineDownloadPlan.rowids(
                nodeID: root, index: built, source: MusicSource(id: root.sourceID, name: "x", type: .webdav),
                catalog: temporary.catalog, isCancelled: { true }
            )
        }
    }

    @Test("Apple Music virtual collections: an in-memory partition answers as in memory")
    func virtualCollections() throws {
        let appleMusic = "primuse.appleMusic.system"
        let songs = (0..<8).map { index in
            Song(id: "am\(index)", title: "T\(index)", duration: 1, fileFormat: .m4a, filePath: "am://\(index)", sourceID: appleMusic)
        }
        let descriptors = [
            LibraryFolderSourceDescriptor(sourceID: appleMusic, displayName: "Apple Music", scanRoots: [], pathSemantics: .opaque),
        ]
        let collections = [
            LibraryFolderVirtualCollectionDescriptor(sourceID: appleMusic, identity: "library", displayName: "Songs",
                                                     kind: .librarySongs, songIDs: ["am3", "am1", "am6", "am0", "am2"]),
            LibraryFolderVirtualCollectionDescriptor(sourceID: appleMusic, identity: "p1", displayName: "Mix",
                                                     kind: .playlist, songIDs: ["am5", "am2", "gone", "am3"]),
        ]
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)
        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let memory = LibraryFolderIndexBuilder.build(sources: descriptors, songs: songs, virtualCollections: collections)
        let built = try LibraryFolderIndexBuilder.build(
            sources: descriptors,
            catalog: LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: false),
            memorySongs: songs, virtualCollections: collections
        )
        #expect(!built.isCatalogBacked(sourceID: appleMusic))
        // Apple Music 资料库的歌不给下(`allowsDownload` 认 id),源类型换成可下的也一样:两边都是空的。
        let root = try #require(built.sourceNodeIDs.first)
        let source = MusicSource(id: appleMusic, name: "AM", type: .webdav)
        let expected = FolderOfflineDownloadRequest(nodeID: root, index: memory, source: source, songForID: { byID[$0] })?
            .songs.map(\.id) ?? []
        let plan = try FolderOfflineDownloadPlan.rowids(nodeID: root, index: built, source: source, catalog: temporary.catalog)
        #expect(try temporary.catalog.songIDs(atRowids: Array(plan)).compactMap { $0 } == expected)
        #expect(plan.isEmpty)
        _ = try Self.expectSamePlan(memory: memory, catalog: built, store: temporary.catalog, songForID: { byID[$0] }, "virtual")
    }
}
