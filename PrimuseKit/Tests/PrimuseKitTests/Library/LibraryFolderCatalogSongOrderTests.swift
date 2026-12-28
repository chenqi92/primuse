import Foundation
import Testing
@testable import PrimuseKit

/// 「目录」页的歌曲先后在曲库目录上排(`LibraryFolderCatalogSongOrder`,6c 单元 4 U9a):每个节点、页面列出的与整棵子树、
/// 「目录」页提供的每一种顺序,都与模型在内存里时按可见歌排的(`LibraryFolderBrowsePolicy.sortedSongs`)逐首相同 ——
/// 目录版与内存版分区(Apple Music 虚拟集合)、整夹有声(书架顺序)、建完之后删掉的行;要整首歌而超过上限时由目录排行号,先后不变。
@Suite("Folder song order from the catalog", .serialized)
struct LibraryFolderCatalogSongOrderTests {
    static let orders: [HomeFolderSongOrder] = [
        .trackOrder, .originalName(ascending: true), .originalName(ascending: false),
        .sorted(.title), .sorted(.titleDescending), .sorted(.artist), .sorted(.artistDescending),
        .sorted(.album), .sorted(.albumDescending), .sorted(.genre), .sorted(.genreDescending),
        .sorted(.dateAdded), .sorted(.dateAddedOldest),
        .sorted(.sourceDate), .sorted(.sourceDateOldest), .sorted(.format), .sorted(.formatDescending),
        .titleLanguageFirst(.englishFirst, ascending: true), .titleLanguageFirst(.chineseFirst, ascending: false),
    ]

    /// 给随机库的歌补上整首歌才有的列(艺人、专辑、加入时间、来源日期、格式),按这些排的顺序才有东西可比。
    static func decorated(_ songs: [Song], seed: UInt64) -> [Song] {
        var rng = CatalogTestRandom(seed: seed &* 7_919)
        return songs.map { song in
            var song = song
            song.albumTitle = rng.pick(["Blue", "blue", "Café", "Cafe\u{301}", "第一季", ""] as [String?] + [nil])
            song.albumID = song.albumTitle.map { "album-\($0)-\(rng.int(0...1))" }
            song.artistName = rng.pick(["Ada", "ada", "Ben", "陈试声", ""] as [String?] + [nil])
            song.genre = rng.pick(["Ambient", "Rock", "rock", "古典", "", "  "] as [String?] + [nil])
            song.dateAdded = Date(timeIntervalSince1970: Double(rng.int(0...5)))
            song.lastModified = rng.maybe(70) { Date(timeIntervalSince1970: Double($0.int(0...4))) }
            song.fileFormat = rng.pick([.flac, .mp3, .m4a, .wav])
            return song
        }
    }

    /// 内存里那条路:页面列出的(或整棵子树的)id 在可见歌里查到的,交给同一个排序函数。
    static func memoryOrder(
        _ id: LibraryFolderNodeID, scope: LibraryFolderCatalogSongOrder.Scope, index: LibraryFolderIndex,
        order: HomeFolderSongOrder, spoken: Set<String>, songForID: (String) -> Song?
    ) -> [String] {
        let ids = scope == .displayed
            ? LibraryFolderBrowsePolicy.displayedSongIDs(in: index, of: id)
            : index.songIDs(in: id, scope: .descendants)
        return LibraryFolderBrowsePolicy.sortedSongs(ids.compactMap(songForID), order: order, spokenWordSongIDs: spoken).map(\.id)
    }

    /// 每个节点、两种范围、每种顺序都相同;返回比过的歌数。
    @discardableResult
    static func expectSameOrder(
        memory: LibraryFolderIndex, catalog: LibraryFolderIndex, store: LibraryCatalog, spoken: Set<String>,
        songForID: (String) -> Song?, _ label: String
    ) throws -> Int {
        var pending = memory.sourceNodeIDs
        var compared = 0
        while let id = pending.popLast() {
            for scope in [LibraryFolderSongScope.direct, .descendants] {
                #expect(
                    try LibraryFolderCatalogSongOrder.songIDs(in: id, scope: scope, index: catalog, catalog: store)
                        == catalog.songIDs(in: id, scope: scope),
                    "\(label): ids of \(id) \(scope)"
                )
            }
            for scope in [LibraryFolderCatalogSongOrder.Scope.displayed, .descendants] {
                for order in orders {
                    let expected = memoryOrder(id, scope: scope, index: memory, order: order, spoken: spoken, songForID: songForID)
                    let answered = try LibraryFolderCatalogSongOrder.ordered(
                        in: id, scope: scope, index: catalog, order: order, spokenWordSongIDs: spoken, catalog: store
                    )
                    #expect(answered?.ids == expected, "\(label): node \(id) \(scope) \(order)")
                    if let answered {
                        #expect(answered.rowids.count == answered.ids.count, "\(label): rowids \(id)")
                        #expect(try store.songIDs(rowids: answered.rowids) == answered.ids, "\(label): rowids line up \(id)")
                    }
                    compared += expected.count
                }
            }
            pending.append(contentsOf: memory.children(of: id).map(\.id))
        }
        return compared
    }

    @Test("Random libraries: every node, scope and order matches the in-memory sort", arguments: Array(UInt64(1)...UInt64(16)))
    func randomLibraries(seed: UInt64) throws {
        var library = LibraryFolderCatalogIndexTests.randomLibrary(seed: seed)
        library.songs = Self.decorated(library.songs, seed: seed)
        let temporary = try LibraryFolderCatalogIndexTests.makeCatalog(library)
        let kinds = try LibraryFolderCatalogIndexTests.kinds(library.songs, in: temporary.catalog)
        let spoken = Set(kinds.filter { $0.value == .spokenWord || $0.value == .podcast }.keys)
        let byID = Dictionary(library.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unlisted: (String) -> LibraryFolderSourceDescriptor? = { $0 == library.unlisted.sourceID ? library.unlisted : nil }
        for shelf in [false, true] {
            let spokenSet: Set<String> = shelf ? spoken : []
            let memory = LibraryFolderIndexBuilder.build(
                sources: LibraryFolderCatalogIndexTests.memoryDescriptors(library, songs: library.songs),
                songs: library.songs, spokenWordSongIDs: spokenSet
            )
            let built = try LibraryFolderIndexBuilder.build(
                sources: library.configured,
                catalog: LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: shelf),
                unlistedSource: unlisted
            )
            let compared = try Self.expectSameOrder(
                memory: memory, catalog: built, store: temporary.catalog, spoken: spokenSet,
                songForID: { byID[$0] }, "seed \(seed) shelf \(shelf)"
            )
            #expect(compared > 0, "seed \(seed): something was compared")
        }

        // 建完之后删掉的歌两边都不再排(内存那边同一时刻也不在可见歌里了)。
        let memory = LibraryFolderIndexBuilder.build(
            sources: LibraryFolderCatalogIndexTests.memoryDescriptors(library, songs: library.songs), songs: library.songs
        )
        let built = try LibraryFolderIndexBuilder.build(
            sources: library.configured,
            catalog: LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: false),
            unlistedSource: unlisted
        )
        let removed = library.songs.filter { built.nodeID(containingSongID: $0.id) != nil }.prefix(4)
        try temporary.catalog.apply(upserts: [], deletingIDs: removed.map(\.id))
        let gone = Set(removed.map(\.id))
        try Self.expectSameOrder(
            memory: memory, catalog: built, store: temporary.catalog, spoken: [],
            songForID: { gone.contains($0) ? nil : byID[$0] }, "seed \(seed) after deletes"
        )
    }

    /// 以前按艺人、专辑这些排、文件夹又比上限大时答 nil,页面就一直转圈,「播放」点了也没反应。
    @Test("Every order still answers past the limit, in the same order", arguments: Array(UInt64(3)...UInt64(8)))
    func songLimit(seed: UInt64) throws {
        var library = LibraryFolderCatalogIndexTests.randomLibrary(seed: seed)
        library.songs = Self.decorated(library.songs, seed: seed)
        let temporary = try LibraryFolderCatalogIndexTests.makeCatalog(library)
        let built = try LibraryFolderIndexBuilder.build(
            sources: library.configured,
            catalog: LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        )
        let root = try #require(built.sourceNodeIDs.first { (built.rowids(in: $0, scope: .descendants)?.count ?? 0) > 3 })
        for order in Self.orders {
            let whole = try LibraryFolderCatalogSongOrder.ordered(
                in: root, scope: .descendants, index: built, order: order, spokenWordSongIDs: [], catalog: temporary.catalog
            )
            let answered = try #require(try LibraryFolderCatalogSongOrder.ordered(
                in: root, scope: .descendants, index: built, order: order, spokenWordSongIDs: [], catalog: temporary.catalog,
                songLimit: 3
            ))
            #expect(answered.ids == whole?.ids, "\(order)")
            #expect(try temporary.catalog.songIDs(rowids: answered.rowids) == answered.ids, "\(order): rowids line up")
        }
        // 整夹都是有声、又比上限大:照样给出整夹的歌(按曲目顺序),不是「答不了」。
        let everything = Set(library.songs.map(\.id))
        let spoken = try #require(try LibraryFolderCatalogSongOrder.ordered(
            in: root, scope: .descendants, index: built, order: .trackOrder, spokenWordSongIDs: everything,
            catalog: temporary.catalog, songLimit: 3
        ))
        let track = try LibraryFolderCatalogSongOrder.ordered(
            in: root, scope: .descendants, index: built, order: .trackOrder, spokenWordSongIDs: [], catalog: temporary.catalog
        )
        #expect(spoken.ids == track?.ids)
        #expect(throws: CancellationError.self) {
            _ = try LibraryFolderCatalogSongOrder.ordered(
                in: root, scope: .descendants, index: built, order: .trackOrder, spokenWordSongIDs: [],
                catalog: temporary.catalog, isCancelled: { true }
            )
        }
    }

    @Test("Apple Music virtual collections (in-memory partition) order by id")
    func virtualCollections() throws {
        let appleMusic = "primuse.appleMusic.system"
        var songs = (0..<12).map { index in
            Song(id: "am\(index)", title: ["Zeta", "alpha", "第3集", "Beta"][index % 4], trackNumber: (index * 7) % 5,
                 duration: 1, fileFormat: .m4a, filePath: "am://\(index)", sourceID: appleMusic)
        }
        songs += (0..<6).map { index in
            Song(id: "nas\(index)", title: "NAS \(index)", trackNumber: 6 - index, duration: 1, fileFormat: .flac,
                 filePath: "/Music/Album/\(index).flac", sourceID: "smb")
        }
        songs = Self.decorated(songs, seed: 11)
        let descriptors = [
            LibraryFolderSourceDescriptor(sourceID: "smb", displayName: "NAS", scanRoots: ["/Music"],
                                          pathSemantics: .hierarchical, pathEncoding: .native),
            LibraryFolderSourceDescriptor(sourceID: appleMusic, displayName: "Apple Music", scanRoots: [], pathSemantics: .opaque),
        ]
        let collections = [
            LibraryFolderVirtualCollectionDescriptor(sourceID: appleMusic, identity: "library", displayName: "Songs",
                                                     kind: .librarySongs, songIDs: ["am3", "am1", "am6", "am9", "am0", "am2"]),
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
            memorySongs: songs.filter { $0.sourceID == appleMusic },
            virtualCollections: collections
        )
        #expect(!built.isCatalogBacked(sourceID: appleMusic))
        let compared = try Self.expectSameOrder(
            memory: memory, catalog: built, store: temporary.catalog, spoken: [], songForID: { byID[$0] }, "virtual"
        )
        #expect(compared > 0)
    }

    @Test("Large opaque server bucket preserves every song across mid-finish cancellation and matches every order past limit")
    func largeOpaqueServerBucketResumesMidFinishAndOrdersWithoutDroppingSongs() throws {
        let serverID = "navidrome-large"
        let count = 3_200
        let sampleTitles = [
            "Alpha Song", "alpha song", "第 12 期 现场", "云端夜航", "10 Miles", "2 Miles", "Prelude", "终曲"
        ]
        let songs: [Song] = (0..<count).map { index in
            var song = Song(
                id: String(format: "nd-%05d", index),
                title: "\(sampleTitles[index % sampleTitles.count]) \((index * 37) % 199)",
                albumTitle: "Album \(index % 40)",
                artistName: "Artist \(index % 25)",
                trackNumber: (index % 14 == 0) ? nil : ((index % 12) + 1),
                discNumber: (index % 30 == 0) ? 2 : 1,
                duration: 210,
                fileFormat: index.isMultiple(of: 2) ? .flac : .mp3,
                filePath: "subsonic://track/\(index)",
                sourceID: serverID,
                genre: index.isMultiple(of: 3) ? "Pop" : "Rock"
            )
            song.dateAdded = Date(timeIntervalSince1970: Double(1_700_000_000 + (index % 50)))
            return song
        }
        let descriptors = [
            LibraryFolderSourceDescriptor(
                sourceID: serverID, displayName: "Navidrome", scanRoots: [], pathSemantics: .opaque
            )
        ]
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)

        let memory = LibraryFolderIndexBuilder.build(sources: descriptors, songs: songs)
        let input = LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        let walk = LibraryFolderIndexBuild(sources: descriptors, catalog: input)

        // Read all rows first, then trigger a stop right as `CatalogSourceBuild.finish` starts sorting.
        var stepCount = 0
        let firstAttempt = try walk.advance(in: temporary.catalog) {
            stepCount += 1
            return stepCount == 3
        }
        #expect(firstAttempt == nil)
        #expect(!walk.isFinished)

        let resumed = try #require(try walk.advance(in: temporary.catalog, shouldStop: { false }))
        #expect(resumed.songCount == count)
        let rootID = try #require(resumed.sourceNode(for: serverID)?.id)
        #expect(resumed.songIDs(in: rootID, scope: .descendants) == memory.songIDs(in: rootID, scope: .descendants))

        let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for order: HomeFolderSongOrder in [
            .trackOrder,
            .sorted(.title),
            .sorted(.titleDescending),
            .titleLanguageFirst(.chineseFirst, ascending: true),
            .originalName(ascending: true),
            .originalName(ascending: false),
            .sorted(.artist),
        ] {
            let expected = Self.memoryOrder(
                rootID, scope: .displayed, index: memory, order: order, spoken: [], songForID: { byID[$0] }
            )
            let answered = try #require(try LibraryFolderCatalogSongOrder.ordered(
                in: rootID, scope: .displayed, index: resumed, order: order,
                spokenWordSongIDs: [], catalog: temporary.catalog, songLimit: 64
            ))
            #expect(answered.ids == expected, "large opaque bucket order \(order)")
            #expect(answered.rowids.count == count)
        }
    }

    @Test("Oversized bucket skips single-book chapter path heuristic and keeps disc/track order")
    func oversizedBucketSkipsChapterPathHeuristic() throws {
        let sourceID = "oversized-mixed"
        let count = LibraryScale.maxMaterializedRows + 24
        var songs: [Song] = []
        songs.reserveCapacity(count)
        // Two songs that would otherwise satisfy `agrees && renamed` in `pathsIfRenamed`
        songs.append(Song(
            id: "s-agree", title: "第1章 序幕", trackNumber: 2, discNumber: 1,
            duration: 120, fileFormat: .flac, filePath: "/music/第1章.flac", sourceID: sourceID
        ))
        songs.append(Song(
            id: "s-renamed", title: "第2章 尾声", trackNumber: 1, discNumber: 1,
            duration: 120, fileFormat: .flac, filePath: "/music/000_zzz.flac", sourceID: sourceID
        ))
        for index in 2..<count {
            songs.append(Song(
                id: String(format: "s-%05d", index),
                title: "Track \(index)",
                trackNumber: 10 + (index % 20),
                discNumber: 1,
                duration: 180,
                fileFormat: .mp3,
                filePath: "/music/\(String(format: "%05d", count - index)).mp3",
                sourceID: sourceID
            ))
        }
        let descriptors = [
            LibraryFolderSourceDescriptor(sourceID: sourceID, displayName: "Huge", scanRoots: [], pathSemantics: .opaque)
        ]
        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: songs)
        let index = try LibraryFolderIndexBuilder.build(
            sources: descriptors,
            catalog: LibraryFolderCatalogInput(catalog: temporary.catalog, kinds: nil, ordersSpokenWordLikeShelf: false)
        )
        let rootID = try #require(index.sourceNode(for: sourceID)?.id)
        let ordered = try #require(try LibraryFolderCatalogSongOrder.ordered(
            in: rootID, scope: .displayed, index: index, order: .trackOrder,
            spokenWordSongIDs: [], catalog: temporary.catalog
        ))
        #expect(ordered.ids.count == count)
        // Track 1 (`s-renamed`, path `/music/000_zzz.flac`) precedes Track 2 (`s-agree`, path `/music/第1章.flac`) by track order.
        #expect(ordered.ids.first == "s-renamed")
        #expect(ordered.ids[1] == "s-agree")
    }
}
