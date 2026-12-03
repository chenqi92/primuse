import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// S7c:歌单占位与带走的标记在歌曲模型不在内存里时从目录找候选 —— 原来那首的 id、服务器条目、元数据匹配会选中的歌 —— 与拿
/// 整份数组一遍筛、再交给匹配器的答案相同(同样的行、库内顺序、去重、含停用源);标题主体相同而匹配器不会选的不收(几万首同名的
/// 「Intro」不会撑破上限);命中超过上限时答不了;读的途中别处提交的写看不见。
@Suite("Library catalog reads for playlist placeholders", .serialized)
struct LibraryCatalogPlaylistMatchingTests {
    private static func song(_ id: String, title: String, artist: String? = nil, duration: Double = 100,
                             path: String? = nil, source: String = "a") -> Song {
        Song(id: id, title: title, artistName: artist, duration: duration, fileFormat: .flac,
             filePath: path ?? "Music/\(id).flac", sourceID: source)
    }

    private static func serverItem(_ path: String) -> String? { ServerPlaylistIdentity.serverItemID(fromFilePath: path) }

    /// 内存那一遍:整份数组里 id 对得上、那几个源上路径认成要找的条目、匹配器对某个读法给出「可能是」以上的,原顺序。
    /// 匹配器那一半用的就是 `ExternalTrackMatchIndex`(App 里 `PlaylistEntryMatcher` 建的同一个索引)。
    private static func expected(_ songs: [Song], _ query: LibraryPlaylistMatchQuery) -> [String] {
        let titles = Set(query.subjects.map { ExternalTrackMatchPolicy.normalizedCoreTitle($0.title) }).subtracting([""])
        let candidates = songs.enumerated().filter { titles.contains(ExternalTrackMatchPolicy.normalizedCoreTitle($0.element.title)) }
        let index = ExternalTrackMatchIndex(candidates.map { (id: $0.offset, subject: ExternalTrackMatchPolicy.Subject(
            title: $0.element.title, artists: ExternalTrackMatchPolicy.artists(of: $0.element), duration: $0.element.duration
        )) })
        let hits = Set(query.subjects.flatMap { index.matches(for: $0).map(\.id) })
        return songs.enumerated().filter { offset, song in
            query.ids.contains(song.id)
                || (query.serverItems[song.sourceID].map { items in serverItem(song.filePath).map(items.contains) == true } ?? false)
                || hits.contains(offset)
        }.map(\.element.id)
    }

    @Test("The candidates are what one pass over the array and the matcher would pick")
    func candidatesAgree() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        var songs = (0..<600).map { index in
            Self.song(String(format: "m%04d", index), title: index % 50 == 0 ? "Night Drive" : "Title \(index)",
                      artist: index % 100 == 0 ? "Kai" : "Other \(index)", duration: 200, source: index % 4 == 0 ? "b" : "a")
        }
        // 全角括号里的是注记:标题主体与「夜曲」相同。
        songs.append(Self.song("m-trad", title: "夜曲（第3首）", artist: "周", duration: 240))
        songs.append(Self.song("m-trad-other", title: "夜曲", artist: "别人", duration: 90))
        songs.append(Self.song("m-server-1", title: "Other", path: "/songs/item-1.mp3", source: "nav"))
        songs.append(Self.song("m-server-1b", title: "Other copy", path: "/songs/item-1.mp3", source: "nav"))
        songs.append(Self.song("m-server-2", title: "Other 2", path: "/songs/item-2.mp3", source: "nav"))
        try catalog.apply(upserts: songs)
        try catalog.apply(upserts: [], deletingIDs: ["m0050"])
        try catalog.setSourceEnabled(false, sourceID: "b")
        let current = songs.filter { $0.id != "m0050" }
        let query = LibraryPlaylistMatchQuery(
            ids: ["m0007", "m0100", "m-missing"],
            serverItems: ["nav": ["item-1"]],
            subjects: [
                .init(title: "Night Drive", artists: ["Kai"], duration: 200),
                .init(title: "夜曲", artists: ["周"], duration: 240),
            ]
        )
        let read = try catalog.readingOneVersion { version in
            try version.playlistMatchCandidates(query, serverItemID: Self.serverItem, coreTitle: ExternalTrackMatchPolicy.normalizedCoreTitle)
        }.value
        let candidates = try #require(read)
        #expect(candidates.songs.map(\.id) == Self.expected(current, query))
        #expect(candidates.songs.contains { $0.id == "m-trad" }, "the annotation in full-width brackets is not part of the core title")
        #expect(!candidates.songs.contains { $0.id == "m-trad-other" }, "same core title, another artist and length: not a hit")
        #expect(candidates.songs.contains { $0.id == "m0100" }, "a row of a disabled source is a candidate; the caller filters")
        #expect(candidates.songs.filter { $0.sourceID == "nav" }.map(\.id) == ["m-server-1", "m-server-1b"], "every row of the item, in order")
        #expect(candidates.sourcesWithSongs == Set(current.map(\.sourceID)), "every source that has a song, disabled ones included")
        #expect(candidates.usedMatchKeyIndex, "a catalog written through the API has verified keys")
        let capped = try catalog.readingOneVersion { version in
            try version.playlistMatchCandidates(query, serverItemID: Self.serverItem, coreTitle: ExternalTrackMatchPolicy.normalizedCoreTitle, limit: 5)
        }.value
        #expect(capped == nil, "more candidates than the limit: not complete")
        let empty = try catalog.readingOneVersion { version in
            try version.playlistMatchCandidates(LibraryPlaylistMatchQuery(subjects: [.init(title: "", artists: [], duration: nil)]),
                                                serverItemID: Self.serverItem, coreTitle: ExternalTrackMatchPolicy.normalizedCoreTitle)
        }.value
        #expect(empty?.songs.isEmpty == true, "an empty title never matches")
    }

    @Test("Thousands of rows with the same core title count only their hits against the limit")
    func sameCoreTitleCountsHitsOnly() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        let songs = (0..<3_000).map { index in
            Self.song("i\(index)", title: "Intro（第\(index)首）", artist: index % 1_000 == 7 ? "Kai" : "Artist \(index % 97)",
                      duration: 100 + Double(index % 50))
        }
        try catalog.apply(upserts: songs)
        let query = LibraryPlaylistMatchQuery(subjects: [.init(title: "Intro", artists: ["Kai"], duration: 107)])
        let read = try catalog.readingOneVersion { version in
            try version.playlistMatchCandidates(query, serverItemID: Self.serverItem, coreTitle: ExternalTrackMatchPolicy.normalizedCoreTitle, limit: 100)
        }.value
        let candidates = try #require(read, "the hits fit under the limit although 3,000 rows share the core title")
        #expect(candidates.songs.map(\.id) == Self.expected(songs, query))
        #expect(candidates.songs.count < 100)
    }

    @Test("A write committed during the read is not seen by it")
    func oneVersion() throws {
        let temporary = try TemporaryCatalog()
        let catalog = temporary.catalog
        try catalog.apply(upserts: (0..<10).map { Self.song("v\($0)", title: "Blue \($0 % 2)", artist: "Ada") })
        let query = LibraryPlaylistMatchQuery(subjects: [.init(title: "Blue 1", artists: ["Ada"], duration: 100)])
        let seen = try catalog.readingOneVersion { version -> [String] in
            let committed = DispatchSemaphore(value: 0)
            Thread {
                _ = try? catalog.apply(upserts: [Self.song("v10", title: "Blue 1", artist: "Ada")], deletingIDs: ["v3"])
                committed.signal()
            }.start()
            committed.wait()
            return try version.playlistMatchCandidates(query, serverItemID: Self.serverItem,
                                                       coreTitle: ExternalTrackMatchPolicy.normalizedCoreTitle)?.songs.map(\.id) ?? []
        }.value
        #expect(seen == ["v1", "v3", "v5", "v7", "v9"], "the version does not see the later commit")
    }
}
