import Foundation
import Testing
@testable import PrimuseKit

/// 冻结视图:实时目录随后整库重建分组、增删歌曲,视图里的查询仍是冻结那一刻的样子;写落到实时目录。
@Suite("Frozen catalog views")
struct LibraryCatalogFrozenViewTests {
    private static func songs(count: Int) -> [Song] {
        var rng = CatalogTestRandom(seed: 31)
        var songs = (0..<count).map { CatalogSongFactory.randomSong(&rng, index: $0, exotic: false) }
        for index in songs.indices where index % 3 == 0 {
            songs[index].genre = rng.pick(["Pop/Rock", "Jazz, Blues", "流行", "Rock"])
        }
        return songs
    }

    @Test("Queries on a frozen view keep the moment it was frozen")
    func frozenViewKeepsItsMoment() throws {
        let temporary = try TemporaryCatalog()
        let live = temporary.catalog
        let original = LibraryGroupingConfiguration(unknownArtist: "Unknown Artist")
        try live.setGroupingConfiguration(original)
        let songs = Self.songs(count: 400)
        try live.apply(upserts: songs)

        let genres = try live.genres()
        let count = try live.songCount(.everything)
        let revision = try live.revision()
        let order = try live.rowList(.everything).rowids
        let frozen = try live.frozenView()
        #expect(frozen.isFrozenView && !live.isFrozenView)
        #expect(frozen.live === live && live.live === live)
        #expect(try !live.groupingRebuildInProgress)

        // 实时目录:换流派分隔符整库重建分组,删掉几首、加几首。
        try live.setGroupingConfiguration(LibraryGroupingConfiguration(
            unknownArtist: "Unknown Artist", genreSeparators: [.slash, .comma]
        ))
        let removed = songs.prefix(25).map(\.id)
        var rng = CatalogTestRandom(seed: 77)
        let added = (0..<30).map { CatalogSongFactory.randomSong(&rng, index: 10_000 + $0, exotic: false) }
        try live.apply(upserts: added, deletingIDs: removed)
        #expect(try live.genres() != genres, "the live catalog regrouped")
        #expect(try live.songCount(.everything) == count - 25 + 30)

        #expect(try frozen.genres() == genres)
        #expect(try frozen.songCount(.everything) == count)
        #expect(try frozen.revision() == revision)
        #expect(try frozen.rowList(.everything).rowids == order)
        #expect(try frozen.song(id: removed[0])?.id == removed[0])
        #expect(try frozen.song(id: added[0].id) == nil)
        #expect(frozen.groupingConfiguration == original, "the view keeps the configuration its tables were built with")

        // 新冻结的视图看到的是此刻的实时目录。
        let refrozen = try live.frozenView()
        #expect(try refrozen.genres() == live.genres())
        #expect(try refrozen.songCount(.everything) == count - 25 + 30)
    }

    @Test("A grouping rebuild left half-done is reported as in progress")
    func interruptedRebuildIsInProgress() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.setGroupingConfiguration(LibraryGroupingConfiguration(unknownArtist: "Unknown Artist"))
        try catalog.apply(upserts: Self.songs(count: 120))
        #expect(throws: LibraryCatalogError.self) {
            try catalog.setGroupingConfiguration(
                LibraryGroupingConfiguration(unknownArtist: "Unknown Artist", genreSeparators: [.slash]),
                isCancelled: { true }
            )
        }
        #expect(try catalog.groupingRebuildInProgress)
        try catalog.rebuildGrouping()
        #expect(try !catalog.groupingRebuildInProgress)
        #expect(try !catalog.groupingNeedsRebuild)
    }

    @Test("Grouping fingerprint is deterministic across folder rule ordering and item-folder revision counter")
    func groupingFingerprintDeterministicAcrossLaunches() throws {
        defer { SpokenWordBookSourcePaths.update(itemFolders: [:]) }

        let sourcesForward: [LibraryFolderSourceDescriptor] = [
            .init(source: MusicSource(id: "src-webdav-a", name: "A", type: .webdav)),
            .init(source: MusicSource(id: "src-smb-b", name: "B", type: .smb)),
            .init(source: MusicSource(id: "src-jellyfin", name: "J", type: .jellyfin)),
        ]
        let rules1 = SpokenWordFolderRules(
            folderTags: [
                "src-webdav-a": ["/Books": .spokenWord, "/Books/Music": .music],
                "src-smb-b": ["/Podcasts": .podcast],
                "src-jellyfin": [SpokenWordFolderTag.libraryPath(libraryID: "lib-1"): .spokenWord,
                                 SpokenWordFolderTag.libraryPath(libraryID: "lib-2"): .podcast],
            ],
            sources: sourcesForward,
            declaredSpokenWordSourceIDs: ["abs-1", "abs-2", "ting-1"],
            audiobookshelfSourceIDs: ["abs-2", "abs-1"],
            taggedFileKinds: ["cloud-1": ["f2": .podcast, "f1": .spokenWord]]
        )
        let rules2 = SpokenWordFolderRules(
            folderTags: [
                "src-jellyfin": [SpokenWordFolderTag.libraryPath(libraryID: "lib-2"): .podcast,
                                 SpokenWordFolderTag.libraryPath(libraryID: "lib-1"): .spokenWord],
                "src-smb-b": ["/Podcasts": .podcast],
                "src-webdav-a": ["/Books/Music": .music, "/Books": .spokenWord],
            ],
            sources: Array(sourcesForward.reversed()),
            declaredSpokenWordSourceIDs: ["ting-1", "abs-2", "abs-1"],
            audiobookshelfSourceIDs: ["abs-1", "abs-2"],
            taggedFileKinds: ["cloud-1": ["f1": .spokenWord, "f2": .podcast]]
        )
        #expect(rules1.fingerprint == rules2.fingerprint)

        let foldersTarget: [String: SpokenWordBookItemFolders] = [
            "drive-1": SpokenWordBookItemFolders(
                fileParents: ["file-1": "dir-a", "file-2": "dir-a"],
                directoryParents: ["dir-a": "root"],
                names: ["dir-a": "Paperhaven", "file-1": "01.m4b", "file-2": "02.m4b"],
                rootNames: ["root": "Audiobooks"]
            )
        ]
        let foldersOther: [String: SpokenWordBookItemFolders] = [
            "drive-1": SpokenWordBookItemFolders(
                fileParents: ["file-1": "dir-b"],
                directoryParents: [:],
                names: ["dir-b": "Other"]
            )
        ]
        SpokenWordBookSourcePaths.update(itemFolders: foldersOther)
        SpokenWordBookSourcePaths.update(itemFolders: [:])
        SpokenWordBookSourcePaths.update(itemFolders: foldersTarget)
        let sessionOneRev = SpokenWordBookSourcePaths.itemFoldersRevision
        let configSessionOne = LibraryGroupingConfiguration(
            unknownArtist: "未知艺术家",
            classification: SpokenWordClassificationInputs(
                overrides: ["s-2": .podcast, "s-1": .spokenWord],
                folderRules: rules1,
                collectionOnlySongIDs: ["c-2", "c-1"],
                catalogPathSourceIDs: ["nav-2", "nav-1"],
                itemFoldersRevision: sessionOneRev
            ),
            genreSeparators: [.slash]
        )

        // Simulate a new launch that sets the exact same itemFolders at a different revision number.
        SpokenWordBookSourcePaths.update(itemFolders: foldersOther)
        SpokenWordBookSourcePaths.update(itemFolders: foldersTarget)
        let sessionTwoRev = SpokenWordBookSourcePaths.itemFoldersRevision
        #expect(sessionTwoRev != sessionOneRev)
        let configSessionTwo = LibraryGroupingConfiguration(
            unknownArtist: "未知艺术家",
            classification: SpokenWordClassificationInputs(
                overrides: ["s-1": .spokenWord, "s-2": .podcast],
                folderRules: rules2,
                collectionOnlySongIDs: ["c-1", "c-2"],
                catalogPathSourceIDs: ["nav-1", "nav-2"],
                itemFoldersRevision: sessionTwoRev
            ),
            genreSeparators: [.slash]
        )
        #expect(configSessionOne.fingerprint == configSessionTwo.fingerprint)

        let temporary = try TemporaryCatalog()
        try temporary.catalog.apply(upserts: Self.songs(count: 40))
        try temporary.catalog.setGroupingConfiguration(configSessionOne)
        let generationAfterSetup = try temporary.catalog.groupingGeneration()
        #expect(generationAfterSetup == 1)

        let reopened = try LibraryCatalog(path: temporary.catalog.path)
        defer { reopened.close() }
        #expect(try reopened.adoptGroupingConfigurationIfCurrent(configSessionTwo))
        #expect(try !reopened.groupingNeedsRebuild)
        #expect(try reopened.groupingGeneration() == generationAfterSetup)
    }
}
