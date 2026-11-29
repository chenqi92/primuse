import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// S7f:一轮文件走查在歌曲模型不在内存里时从曲库目录起步、收尾要在一个版本里读的两样 —— 一个源的开始索引(id、路径、
/// CUE / 光盘分轨标记,库内顺序)、一个源里不在「留下的 id」中的 id(库内顺序,超过上限答不全)—— 与目录的普通读法答案相同;
/// 读的途中别处提交的写看不见。
@Suite("Library catalog reads for a file walk without the song model", .serialized)
struct LibraryCatalogScanStartTests {
    private static func song(_ id: String, path: String, source: String = "nas") -> Song {
        Song(id: id, title: id, duration: 100, fileFormat: .flac, filePath: path, sourceID: source)
    }

    private static func library() -> [Song] {
        var songs = (0..<300).map { index in
            song(String(format: "s%04d", index), path: "/Music/\(index % 9)/\(index).flac", source: index % 4 == 0 ? "other" : "nas")
        }
        for track in 1...3 {
            songs.append(Song(id: "cue-\(track)", title: "Cue \(track)", duration: 200, fileFormat: .flac,
                              filePath: "/Music/Live/image.flac", sourceID: "nas", cueSheetPath: "/Music/Live/image.cue",
                              cueStartTime: Double(track - 1) * 200, cueEndTime: Double(track) * 200))
        }
        for track in 1...2 {
            songs.append(Song(id: "sacd-\(track)", title: "SACD \(track)", duration: 180, fileFormat: .sacdISO,
                              filePath: "/Music/Album.iso", sourceID: "nas", cueSheetPath: "/Music/Album.iso",
                              cueStartTime: Double(track - 1) * 180, cueEndTime: Double(track) * 180, sacdTrackNumber: track))
        }
        return songs
    }

    @Test("The start entries and the removed ids agree with the ordinary reads")
    func readsAgree() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = Self.library()
        try catalog.apply(upserts: songs)
        try catalog.apply(upserts: [], deletingIDs: ["s0005"])
        try catalog.setSourceEnabled(false, sourceID: "nas")
        let excluded: Set<String> = ["s0001", "s0002"]
        let refused: Set<String> = ["s0003"]
        let kept = Set(songs.filter { $0.sourceID == "nas" }.map(\.id).prefix(200))
        let read = try catalog.readingOneVersion { version in
            var entries: [LibraryCatalogVersionRead.ScanStartEntry] = []
            try version.forEachScanStartEntry(sourceID: "nas", excluding: excluded, admits: { !refused.contains($0.id) }) {
                entries.append($0)
                return true
            }
            return (
                entries: entries,
                removed: try version.songIDs(.source("nas"), notIn: kept, limit: 1_000),
                capped: try version.songIDs(.source("nas"), notIn: kept, limit: 3)
            )
        }.value
        var expected: [Song] = []
        try catalog.forEachSong(.source("nas")) { _, song in
            if !excluded.contains(song.id), !refused.contains(song.id) { expected.append(song) }
            return true
        }
        #expect(read.entries.map(\.id) == expected.map(\.id), "library order, a disabled source included")
        #expect(read.entries.map(\.filePath) == expected.map(\.filePath))
        #expect(read.entries.filter(\.isCueTrack).map(\.id) == expected.filter(\.isCueTrack).map(\.id))
        #expect(read.entries.filter(\.isDiscImageTrack).map(\.id) == ["sacd-1", "sacd-2"])
        #expect(read.entries.map(\.rowid) == (try catalog.rowids(forIDs: expected.map(\.id))).compactMap { $0 })
        let allNas = expected.map(\.id) + ["s0001", "s0002", "s0003"]
        let expectedRemoved = try catalog.rowids(forIDs: allNas).enumerated()
            .compactMap { offset, rowid in rowid.map { ($0, allNas[offset]) } }
            .sorted { $0.0 < $1.0 }.map(\.1).filter { !kept.contains($0) }
        #expect(read.removed == expectedRemoved)
        #expect(read.capped == nil, "more removals than the limit: the answer is not complete")
    }

    @Test("A write committed during the read is not seen by it")
    func oneVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<10).map { Self.song("v\($0)", path: "/Music/v\($0).flac") })
        let seen = try catalog.readingOneVersion { version -> (start: [String], removed: [String]?) in
            var first: [String] = []
            try version.forEachScanStartEntry(sourceID: "nas", excluding: []) { first.append($0.id); return first.count < 3 }
            let committed = DispatchSemaphore(value: 0)
            Thread {
                _ = try? catalog.apply(upserts: [Self.song("v10", path: "/Music/v10.flac")], deletingIDs: ["v7"])
                committed.signal()
            }.start()
            committed.wait()
            var start: [String] = []
            try version.forEachScanStartEntry(sourceID: "nas", excluding: []) { start.append($0.id); return true }
            return (start, try version.songIDs(.source("nas"), notIn: ["v0"], limit: 100))
        }.value
        #expect(seen.start == (0..<10).map { "v\($0)" }, "the version does not see the later commit")
        #expect(seen.removed == (1..<10).map { "v\($0)" })
    }

    @Test("A directory's rows come back in library order, capped")
    func directoryRows() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = Self.library()
        try catalog.apply(upserts: songs)
        let rows = try catalog.scanDirectorySongs(sourceID: "nas", directory: "/Music/3")
        #expect(rows.map(\.id) == songs.filter { $0.sourceID == "nas" && $0.filePath.hasPrefix("/Music/3/") }.map(\.id))
        #expect(try catalog.scanDirectorySongs(sourceID: "nas", directory: "/Nowhere").isEmpty)
    }
}
