import Testing
@testable import PrimuseKit

struct RecentTargetRecoveryTests {
    private typealias Targets = RecentPlaylistTargetsPolicy

    @Test func corruptValuesOnlyInvalidateTheirOwnEntry() {
        let legacy = #"["  C ",true,null,"C",3,{"id":"q"}," a ","A","\n ",["t"],"B"]"#
        let recovered = Targets.decode(legacy)
        #expect(recovered == ["C", "a", "A", "B"])
        #expect(Targets.decode(Targets.encode(recovered)) == recovered)
        #expect(Targets.decode(#"{"id":"abc"}"#).isEmpty)
        #expect(Targets.record(playlistID: " B ", into: [" C ", "a", " B", "C", "A"], maxCount: 4) == ["B", "C", "a", "A"])
    }

    @Test func duplicateAndMissingTargetsNeverCrowdOutValidRows() {
        let all = ["b.original", "a.first", "a.other", "d.last"]
        let rows = Targets.recentPlaylists(
            from: all, recentIDs: ["deleted", " a ", "a", "b", "b", "d"], id: { String($0.prefix(1)) }, limit: 3
        )
        #expect(rows == ["a.first", "b.original", "d.last"])
        let many = (0..<100).map { "p\($0)" }
        #expect(Targets.decode(Targets.encode(many)) == Array(many.prefix(Targets.maximumRecentCount)))
    }
}
