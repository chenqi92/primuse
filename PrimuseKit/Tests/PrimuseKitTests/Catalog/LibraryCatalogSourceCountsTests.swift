import Foundation
import Testing
@testable import PrimuseKit

@Suite("Library catalog per-source counts in one read", .serialized)
struct LibraryCatalogSourceCountsTests {
    private static func song(_ id: String, source: String, path: String = "Music/x.flac", duration: Double = 100) -> Song {
        Song(id: id, title: id, duration: duration, fileFormat: .flac, filePath: path, sourceID: source)
    }

    /// 几个源:A 全可播;B 有一行不可播放(没有路径也没有时长;同源里路径要不同,所以每个源至多一行);C 全部不可播放;D 停用;E 的歌全删光(只剩空源)。
    private static func seed(_ catalog: LibraryCatalog) throws {
        try catalog.apply(upserts: [
            song("a1", source: "A"), song("a2", source: "A", path: "Music/y.flac"), song("a3", source: "A", path: "Music/z.flac"),
            song("b1", source: "B"), song("b2", source: "B", path: "", duration: 0),
            song("c1", source: "C", path: "", duration: 0),
            song("d1", source: "D"), song("d2", source: "D", path: "", duration: 0),
            song("e1", source: "E"), song("e2", source: "E", path: "Music/e2.flac"),
        ])
        try catalog.setSourceEnabled(false, sourceID: "D")
        _ = try catalog.apply(upserts: [], deletingIDs: ["e1", "e2"])
    }

    private static let playableScope = LibrarySongScope(includesDisabledSources: false, playableOnly: true)

    /// 融合的一次读,逐个源地等于分别问两次(今天的两个查询)。
    @Test("The fused query equals the two separate queries")
    func fusedEqualsSeparate() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try Self.seed(catalog)
        let fused = try catalog.songAndPlayableCountsBySource()
        let separateTotals = try catalog.songCountsBySource(.everything)
        let separatePlayable = try catalog.songCountsBySource(Self.playableScope)
        #expect(fused.totals == separateTotals)
        #expect(fused.playableCounts == separatePlayable)
        // 具体数,免得两边一起错:停用源 D 的总数算、可播放数不算;C 总数算、没有可播放;空源 E 哪边都没有。
        #expect(fused["A"] == LibrarySourceSongCounts(total: 3, playable: 3))
        #expect(fused["B"] == LibrarySourceSongCounts(total: 2, playable: 1))
        #expect(fused["C"] == LibrarySourceSongCounts(total: 1, playable: 0))
        #expect(fused["D"] == LibrarySourceSongCounts(total: 2, playable: 0))
        #expect(fused["E"] == nil)
    }

    /// 重新启用 D 以后,两边仍然一致(停用与否只影响可播放数)。
    @Test("Enabling a source moves only its playable count")
    func enablingFollows() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try Self.seed(catalog)
        try catalog.setSourceEnabled(true, sourceID: "D")
        let fused = try catalog.songAndPlayableCountsBySource()
        let separateTotals = try catalog.songCountsBySource(.everything)
        let separatePlayable = try catalog.songCountsBySource(Self.playableScope)
        #expect(fused.totals == separateTotals)
        #expect(fused.playableCounts == separatePlayable)
        #expect(fused["D"] == LibrarySourceSongCounts(total: 2, playable: 1))
    }

    /// 空库不报错,答案是空。
    @Test("An empty catalog answers an empty result")
    func emptyCatalog() throws {
        let temporary = try TemporaryCatalog()
        let counts = try temporary.catalog.songAndPlayableCountsBySource()
        #expect(counts.isEmpty)
    }

    /// 同一个读版本里的融合读,与单独的版本读加按 id 查的源一致。
    @Test("The one-version read returns the same counts and the sources of the asked ids")
    func versionRead() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try Self.seed(catalog)
        let (value, _) = try catalog.readingOneVersion { version in
            try version.songAndPlayableCountsAndSources(forIDs: ["a1", "d2", "missing"])
        }
        let reference = try catalog.readingOneVersion { try $0.songCountsAndSources(.everything, forIDs: ["a1", "d2", "missing"]) }.value
        #expect(value.counts.totals == reference.counts)
        #expect(value.sourcesByID == reference.sourcesByID)
        #expect(value.sourcesByID == ["a1": "A", "d2": "D"])
        let separatePlayable = try catalog.songCountsBySource(Self.playableScope)
        #expect(value.counts.playableCounts == separatePlayable)
    }
}
