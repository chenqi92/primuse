import Foundation
import Testing
@testable import PrimuseKit

@Suite("Recent playlist targets policy")
struct RecentPlaylistTargetsPolicyTests {
    @Test("Records target at front, deduplicates, and bounds length")
    func recordOrdersAndCaps() {
        var ids: [String] = []
        for i in 1...15 {
            ids = RecentPlaylistTargetsPolicy.record(playlistID: "pl-\(i)", into: ids)
        }
        #expect(ids.count == RecentPlaylistTargetsPolicy.maximumRecentCount)
        #expect(ids.first == "pl-15")
        #expect(ids.last == "pl-4")

        ids = RecentPlaylistTargetsPolicy.record(playlistID: "pl-10", into: ids)
        #expect(ids.count == RecentPlaylistTargetsPolicy.maximumRecentCount)
        #expect(ids.first == "pl-10")
        #expect(ids.filter { $0 == "pl-10" }.count == 1)

        let unchanged = RecentPlaylistTargetsPolicy.record(playlistID: "   ", into: ids)
        #expect(unchanged == ids)
    }

    @Test("JSON encode/decode round-trip filters blanks and duplicates")
    func encodeDecodeRoundTrip() {
        let encoded = RecentPlaylistTargetsPolicy.encode(["a", "b", "c"])
        #expect(RecentPlaylistTargetsPolicy.decode(encoded) == ["a", "b", "c"])
        #expect(RecentPlaylistTargetsPolicy.decode(#"["a","","b","a"]"#) == ["a", "b"])
        #expect(RecentPlaylistTargetsPolicy.decode("not-json") == [])
    }

    @Test("Projects matching playlists in MRU order and drops missing IDs")
    func projectsRecentPlaylists() {
        struct Stub { let id: String }
        let all = [Stub(id: "1"), Stub(id: "2"), Stub(id: "3")]
        let ordered = RecentPlaylistTargetsPolicy.recentPlaylists(
            from: all,
            recentIDs: ["missing", "3", "1", "2"],
            id: \.id,
            limit: 2
        )
        #expect(ordered.map(\.id) == ["3", "1"])
    }
}
