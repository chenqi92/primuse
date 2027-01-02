import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// S7a:交来的歌在歌曲模型不在内存里时剪枝要在一个版本里读的两样 —— 一个源的 id 表、标题粗筛出的候选(带行号、
/// 库内顺序)—— 与目录的普通读法答案相同;读的途中别处提交的写看不见。
@Suite("Library catalog reads for incoming rows", .serialized)
struct LibraryCatalogIncomingRowsTests {
    private static func song(_ id: String, title: String = "t", source: String = "src") -> Song {
        Song(id: id, title: title, duration: 100, fileFormat: .flac, filePath: "Music/\(id).flac", sourceID: source)
    }

    @Test("A spelling-only path update survives reopening and adding the old name")
    func renamedSongKeepsItsPathBytes() throws {
        let temporary = try TemporaryCatalog()
        let first = "/Music/caf\u{e9}.flac", second = "/Music/cafe\u{301}.flac"
        var original = Self.song("liked")
        original.filePath = first
        try temporary.catalog.apply(upserts: [original])
        var renamed = original
        renamed.filePath = second
        #expect(original != renamed)
        try temporary.catalog.apply(upserts: [renamed])
        var extra = Self.song("new")
        extra.filePath = first
        try temporary.catalog.apply(upserts: [extra])
        let reopened = try LibraryCatalog(path: temporary.path)
        let saved = try #require(try reopened.song(id: original.id))
        let added = try #require(try reopened.song(id: extra.id))
        #expect(saved.filePath.utf8.elementsEqual(second.utf8))
        #expect(added.filePath.utf8.elementsEqual(first.utf8))
        #expect(saved.dateAdded == original.dateAdded)
    }

    @Test("A source's ids and the title candidates agree with the ordinary reads")
    func readsAgree() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = (0..<1_200).map {
            Self.song(String(format: "s%04d", $0), title: $0 % 7 == 0 ? "Blue \($0 % 3)" : "Title \($0)", source: $0 % 3 == 0 ? "b" : "a")
        }
        try catalog.apply(upserts: songs)
        try catalog.apply(upserts: [], deletingIDs: ["s0007", "s0500"])
        try catalog.apply(upserts: [Self.song("s0003", title: "Blue edited", source: "b")])
        try catalog.setSourceEnabled(false, sourceID: "b")
        let matches: (String) -> Bool = { $0.hasPrefix("Blue") }
        let (read, revision) = try catalog.readingOneVersion { version in
            (
                a: try version.songIDSet(.source("a")),
                b: try version.songIDSet(.source("b")),
                visibleB: try version.songIDSet(.source("b", includesDisabled: false)),
                candidates: try version.songs(titleMatching: matches),
                capped: try version.songs(titleMatching: matches, limit: 10)
            )
        }
        #expect(revision == (try catalog.revision()))
        #expect(read.a == (try catalog.songIDSet(.source("a"))))
        #expect(read.b == (try catalog.songIDSet(.source("b"))))
        #expect(read.a.isDisjoint(with: read.b))
        #expect(read.a.count + read.b.count == songs.count - 2)
        #expect(read.visibleB.isEmpty, "a disabled source is left out unless asked for")
        let candidates = try #require(read.candidates)
        // 库内顺序(行号),改过标题的那首在原来的位置,删掉的不在;停用源里的也算(含停用源的范围)。
        let expectedIDs = songs.filter { matches($0.title) || $0.id == "s0003" }.map(\.id).filter { $0 != "s0007" }
        #expect(candidates.map(\.song.id) == expectedIDs)
        #expect(candidates.map(\.rowid) == (try catalog.rowids(forIDs: expectedIDs)).compactMap { $0 })
        #expect(candidates.map(\.song) == (try catalog.songs(ids: expectedIDs)))
        #expect(candidates.first { $0.song.id == "s0003" }?.song.title == "Blue edited")
        #expect(read.capped == nil, "more matches than the limit: the candidates are not complete")
    }

    @Test("A write committed during the read is not seen by it")
    func oneVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<10).map { Self.song("v\($0)", title: "Blue \($0)") })
        let seen = try catalog.readingOneVersion { version -> (before: Set<String>, after: Set<String>, titles: [String]) in
            let before = try version.songIDSet(.source("src"))
            let committed = DispatchSemaphore(value: 0)
            Thread {
                _ = try? catalog.apply(upserts: [Self.song("v10", title: "Blue 10")], deletingIDs: ["v3"])
                committed.signal()
            }.start()
            committed.wait()
            let titles = try version.songs(titleMatching: { $0.hasPrefix("Blue") })?.map(\.song.id) ?? []
            return (before, try version.songIDSet(.source("src")), titles)
        }.value
        #expect(seen.before == Set((0..<10).map { "v\($0)" }))
        #expect(seen.after == seen.before, "the version does not see the later commit")
        #expect(seen.titles == (0..<10).map { "v\($0)" })
        #expect(try catalog.songIDSet(.source("src")) == Set((0..<11).map { "v\($0)" }).subtracting(["v3"]))
    }

    @Test("Sibling candidates filter by confident track matches before enforcing the materialization cap")
    func siblingCandidatesFilterBeforeCap() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let coarseKey: (String) -> String = { title in
            let head = title.prefix { !"([（【［".contains($0) }
            return String(head.lowercased().filter { !$0.isWhitespace })
        }
        var rows: [Song] = []
        for index in 0..<80 {
            rows.append(Song(
                id: String(format: "noise-%03d", index),
                title: "Morning Light (Session \(index))",
                artistName: "Artist \(index)",
                duration: 210,
                fileFormat: .flac,
                filePath: "Noise/\(index).flac",
                sourceID: "other"
            ))
        }
        let removed = Song(
            id: "removed-copy",
            title: "Morning Light (Remastered)",
            artistName: "Target Band",
            duration: 210,
            fileFormat: .mp3,
            filePath: "Old/morning.mp3",
            sourceID: "pruned"
        )
        let sibling1 = Song(
            id: "kept-copy-1",
            title: "Morning Light",
            artistName: "Target Band",
            duration: 211,
            fileFormat: .flac,
            filePath: "New/morning1.flac",
            sourceID: "other"
        )
        let sibling2 = Song(
            id: "kept-copy-2",
            title: "Morning Light (Album Version)",
            artistName: "Target Band",
            duration: 209,
            fileFormat: .aac,
            filePath: "New/morning2.m4a",
            sourceID: "other"
        )
        rows.append(contentsOf: [removed, sibling1, sibling2])
        try catalog.apply(upserts: rows)

        let subject = ExternalTrackMatchPolicy.Subject(
            title: removed.title, artists: ExternalTrackMatchPolicy.artists(of: removed), duration: removed.duration
        )
        let read = try catalog.readingOneVersion { version in
            (
                coarseCapped: try version.songs(titleMatching: { coarseKey($0) == coarseKey(removed.title) }, limit: 10),
                siblings: try version.siblingCandidates(
                    for: [subject], coarseTitleKey: coarseKey, excludingIDs: [removed.id], limit: 10
                ),
                tightCap: try version.siblingCandidates(
                    for: [subject], coarseTitleKey: coarseKey, excludingIDs: [removed.id], limit: 1
                )
            )
        }.value
        #expect(read.coarseCapped == nil, "coarse title hits alone exceed the cap")
        let siblings = try #require(read.siblings)
        #expect(siblings.map(\.song.id) == ["kept-copy-1", "kept-copy-2"])
        #expect(read.tightCap == nil, "true confident hits above the cap still report incomplete")
    }
}
