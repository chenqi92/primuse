import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// S7g:文件与文件夹搬迁在歌曲模型不在内存里时要向曲库目录问的两样 —— 按目录前缀筛出受影响的整首歌(库内顺序、超过上限返回 nil)、
/// 搬完这一批之后每个新位置的推断目录表示与音乐源的目录权威(`hasDirectoryAuthority`)—— 与内存参考算法答案一致。
@Suite("Library catalog reads for file and folder relocations without the song model", .serialized)
struct LibraryCatalogRelocationsTests {
    private static func song(
        _ id: String, title: String? = nil, album: String = "Mix", artist: String = "A", albumArtist: String? = nil,
        path: String, source: String = "nas", cueSheet: String? = nil
    ) -> Song {
        Song(id: id, title: title ?? id, albumTitle: album, artistName: artist, albumArtistName: albumArtist,
             duration: 180, fileFormat: .flac, filePath: path, sourceID: source, cueSheetPath: cueSheet)
    }

    @Test("Folder relocation query returns affected rows in library order, honours boundaries and exclusions, and refuses above the cap")
    func relocatableSongsMatchesPolicyAndCap() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = [
            Self.song("pop-1", path: "/Music/Pop/01.flac"),
            Self.song("poprock-1", path: "/Music/PopRock/01.flac"),
            Self.song("other-src", path: "/Music/Pop/02.flac", source: "other"),
            Self.song("pop-excluded", path: "/Music/Pop/Sub/03.flac"),
            Self.song("pop-sub", path: "/Music/Pop/Sub/04.flac"),
            Self.song("pop-cue-1", path: "/Music/Pop/Live/cd.flac#track=1", cueSheet: "/Music/Pop/Live/cd.cue"),
            Self.song("pop-cue-2", path: "/Music/Pop/Live/cd.flac#track=2", cueSheet: "/Music/Pop/Live/cd.cue")
        ]
        try catalog.apply(upserts: songs)

        let outcome = try catalog.readingOneVersion { version in
            (
                all: try version.relocatableSongs(
                    sourceID: "nas", from: "/Music/Pop/", to: "/Archive/Pop",
                    admits: { $0.id != "pop-excluded" }, limit: 10
                ),
                capped: try version.relocatableSongs(
                    sourceID: "nas", from: "/Music/Pop", to: "/Archive/Pop",
                    admits: { $0.id != "pop-excluded" }, limit: 3
                ),
                missingSource: try version.relocatableSongs(
                    sourceID: "missing", from: "/Music/Pop", to: "/Archive/Pop", limit: 10
                )
            )
        }.value

        #expect(outcome.all?.map(\.id) == ["pop-1", "pop-sub", "pop-cue-1", "pop-cue-2"])
        #expect(outcome.capped == nil, "more matched rows than the cap must refuse rather than truncate")
        #expect(outcome.missingSource == [])
    }

    @Test("Relocatable songs read stays isolated to one catalog version while concurrent writes commit")
    func relocatableSongsOneVersionIsolation() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<6).map { Self.song("m\($0)", path: "/Music/Move/f\($0).flac") })

        let ids = try catalog.readingOneVersion { version -> [String]? in
            _ = try version.relocatableSongs(sourceID: "nas", from: "/Music/Move", to: "/Music/Moved", limit: 2)
            let committed = DispatchSemaphore(value: 0)
            Thread {
                _ = try? catalog.apply(
                    upserts: [Self.song("m6", path: "/Music/Move/f6.flac")],
                    deletingIDs: ["m1"]
                )
                committed.signal()
            }.start()
            committed.wait()
            return try version.relocatableSongs(sourceID: "nas", from: "/Music/Move", to: "/Music/Moved", limit: 20)?.map(\.id)
        }.value

        #expect(ids == (0..<6).map { "m\($0)" })
    }

    @Test("Relocated directories and post-move authority agree with in-memory grouping across folder gain, loss, and opaque cloud parents")
    func relocatedDirectoriesAndAuthorityMatchGrouping() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        // 源 s1: 一开始都在同一个目录 /One 下(没有目录权威),搬一首去新目录 /BrandNew 后获得权威(2 个目录)。
        // 源 s2: 一开始分布在 /A 与 /B 两个目录(有目录权威),把 /B 搬进 /A 后失去权威(只剩 1 个目录)。
        // 源 cloud: 按父文件夹表推断(`usesFolderParents`),查 `fileParent`。
        let initial: [Song] = [
            Self.song("s1-1", album: "Comp", artist: "A1", path: "/One/01.flac", source: "s1"),
            Self.song("s1-2", album: "Comp", artist: "A2", path: "/One/02.flac", source: "s1"),
            Self.song("s2-1", album: "Comp", artist: "B1", path: "/A/01.flac", source: "s2"),
            Self.song("s2-2", album: "Comp", artist: "B2", path: "/B/02.flac", source: "s2"),
            Self.song("c-1", album: "CloudComp", artist: "C1", path: "fid-1", source: "cloud"),
            Self.song("c-2", album: "CloudComp", artist: "C2", path: "fid-2", source: "cloud")
        ]
        try catalog.setFolderParents(
            sourceID: "cloud",
            parents: ["fid-1": "folder-a", "fid-2": "folder-a", "fid-2-new": "folder-b"]
        )
        try catalog.apply(upserts: initial)

        let moves: [String: LibraryCatalogFileLocation] = [
            "s1-2": .init(sourceID: "s1", filePath: "/BrandNew/02.flac"),
            "s2-2": .init(sourceID: "s2", filePath: "/A/02.flac"),
            "c-2": .init(sourceID: "cloud", filePath: "fid-2-new")
        ]
        let locations = Set(moves.values).union([.init(sourceID: "s2", filePath: "/A/01.flac")])

        let resolved = try catalog.readingOneVersion { version in
            try version.relocatedDirectoriesAndAuthority(
                locations: locations, finalMovesBySongID: moves, amongSourceIDs: ["s1", "s2", "cloud"]
            )
        }.value

        #expect(resolved.authority == ["s1", "cloud"], "s1 and cloud now span two folders; s2 collapsed into one")
        #expect(resolved.directories[.init(sourceID: "s1", filePath: "/BrandNew/02.flac")] == "/BrandNew")
        let existingA = resolved.directories[.init(sourceID: "s2", filePath: "/A/01.flac")] ?? nil
        let movedIntoA = resolved.directories[.init(sourceID: "s2", filePath: "/A/02.flac")] ?? nil
        let regroupA = try catalog.readingOneVersion { try $0.regroupRows(ids: ["s2-1"]) }.value["s2-1"]?.directory
        #expect(existingA == "/A" && movedIntoA == existingA && movedIntoA == regroupA)
        #expect(resolved.directories[.init(sourceID: "cloud", filePath: "fid-2-new")] == "folder-b")
    }

    @Test("按源计数与指定 id 的归属在同一个读版本里一致")
    func songCountsAndSourcesReadsConsistentVersionSnapshot() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: [
            Self.song("a-1", path: "/M/1.flac", source: "s1"),
            Self.song("a-2", path: "/M/2.flac", source: "s1"),
            Self.song("b-1", path: "/M/3.flac", source: "s2")
        ])
        let snapshot = try catalog.readingOneVersion { version in
            try version.songCountsAndSources(.everything, forIDs: ["a-2", "b-1", "missing"])
        }.value
        #expect(snapshot.counts == ["s1": 2, "s2": 1])
        #expect(snapshot.sourcesByID == ["a-2": "s1", "b-1": "s2"])
    }
}
