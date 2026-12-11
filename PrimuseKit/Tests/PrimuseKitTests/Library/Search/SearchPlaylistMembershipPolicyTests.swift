import Foundation
import Testing
@testable import PrimuseKit

@Suite("Search playlist membership")
struct SearchPlaylistMembershipPolicyTests {
    private typealias Policy = SearchPlaylistMembershipPolicy

    @Test("收着排得靠前的歌的歌单排在前面，每张只认最靠前的那一首")
    func ordersByBestRankedSong() {
        let hits = Policy.hits(
            songIDs: ["a", "b", "c"],
            candidates: [
                .init(playlistID: "p1", memberIDs: ["x", "c", "y"]),
                .init(playlistID: "p2", memberIDs: ["b", "a"]),
                .init(playlistID: "p3", memberIDs: ["z"]),
                .init(playlistID: "p4", memberIDs: ["b"]),
            ]
        )
        #expect(hits == [
            .init(playlistID: "p2", songID: "a"),
            .init(playlistID: "p4", songID: "b"),
            .init(playlistID: "p1", songID: "c"),
        ])
    }

    @Test("只看前几首歌，最多列出几张，按名字列过的和重复的不再列")
    func boundedAndDeduplicated() {
        let songIDs = (0..<10).map { "s\($0)" }
        let late = Policy.hits(songIDs: songIDs, candidates: [.init(playlistID: "late", memberIDs: ["s9"])])
        #expect(late.isEmpty)

        let many = (0..<20).map { Policy.Candidate(playlistID: "p\($0)", memberIDs: ["s0"]) }
        let capped = Policy.hits(songIDs: songIDs, candidates: many)
        #expect(capped.count == Policy.maximumPlaylists)
        #expect(capped.first?.playlistID == "p0")

        let excluded = Policy.hits(
            songIDs: ["s0"],
            candidates: [.init(playlistID: "named", memberIDs: ["s0"]), .init(playlistID: "named", memberIDs: ["s0"]),
                         .init(playlistID: "other", memberIDs: ["s0"])],
            excludingPlaylistIDs: ["named"]
        )
        #expect(excluded == [.init(playlistID: "other", songID: "s0")])
    }

    @Test("没有搜到歌、取消了都不列")
    func emptyAndCancelled() {
        #expect(Policy.hits(songIDs: [], candidates: [.init(playlistID: "p", memberIDs: ["a"])]).isEmpty)
        #expect(Policy.hits(songIDs: ["a"], candidates: [.init(playlistID: "p", memberIDs: ["a"])],
                            isCancelled: { true }).isEmpty)
        // 重复的歌只占一个名次：第二首不同的歌仍算第二名。
        let hits = Policy.hits(songIDs: ["a", "a", "b"], candidates: [.init(playlistID: "p", memberIDs: ["b"])])
        #expect(hits == [.init(playlistID: "p", songID: "b")])
    }
}
