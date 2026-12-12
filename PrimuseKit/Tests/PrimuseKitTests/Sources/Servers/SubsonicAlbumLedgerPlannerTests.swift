import Foundation
import Testing
@testable import PrimuseKit

@Suite("Subsonic album ledger planner")
struct SubsonicAlbumLedgerPlannerTests {
    private typealias Planner = SubsonicAlbumLedgerPlanner

    private func album(_ json: String) throws -> SubsonicLedgerJSON {
        try JSONDecoder().decode(SubsonicLedgerJSON.self, from: Data(json.utf8))
    }

    @Test("Album signatures ignore key order and per-user state, but see every catalogue field")
    func signatures() throws {
        let base = try album(#"{"id":"al-1","name":"Hits","songCount":12,"duration":2400,"coverArt":"al-1_ab","genres":[{"name":"Pop"}]}"#)
        let reordered = try album(#"{"duration":2400,"genres":[{"name":"Pop"}],"coverArt":"al-1_ab","songCount":12,"name":"Hits","id":"al-1"}"#)
        let played = try album(#"{"id":"al-1","name":"Hits","songCount":12,"duration":2400,"coverArt":"al-1_ab","genres":[{"name":"Pop"}],"playCount":7,"played":"2026-12-11T10:00:00Z","starred":"2026-12-01T00:00:00Z","userRating":4}"#)
        let regenred = try album(#"{"id":"al-1","name":"Hits","songCount":12,"duration":2400,"coverArt":"al-1_ab","genres":[{"name":"Rock"}]}"#)
        let shorter = try album(#"{"id":"al-1","name":"Hits","songCount":11,"duration":2200,"coverArt":"al-1_ab","genres":[{"name":"Pop"}]}"#)
        let signature = SubsonicAlbumSignature.signature(scope: "", album: base)
        #expect(SubsonicAlbumSignature.signature(scope: "", album: reordered) == signature)
        #expect(SubsonicAlbumSignature.signature(scope: "", album: played) == signature)
        #expect(SubsonicAlbumSignature.signature(scope: "", album: regenred) != signature)
        #expect(SubsonicAlbumSignature.signature(scope: "", album: shorter) != signature)
        #expect(SubsonicAlbumSignature.signature(scope: "2", album: base) != signature)
        #expect(base["id"]?.identifier == "al-1")
        #expect(try album(#"{"id":42}"#)["id"]?.identifier == "42")
        // 数字不会被当成布尔值(0/1 与 false/true 是两回事)。
        #expect(try album(#"{"x":1}"#) != album(#"{"x":true}"#))
    }

    @Test("Changed, new and vanished albums are refetched; the change feed adds the ones a signature cannot see")
    func albumDiff() {
        let diff = Planner.diff(
            committed: ["a": "1", "b": "2", "c": "3"],
            listed: ["a": "1", "b": "2*", "d": "4"],
            alsoChanged: ["a", "e"]
        )
        #expect(diff.changed == ["a", "b", "d"])
        #expect(diff.vanished == ["c", "e"])
        #expect(diff.count == 5)
        #expect(Planner.diff(committed: ["a": "1"], listed: ["a": "1"]).count == 0)
    }

    @Test("The refetch budget keeps small edits incremental and hands big ones to the bulk walk")
    func budget() {
        #expect(Planner.refetchBudget(albumCount: 100) == 300)
        #expect(Planner.refetchBudget(albumCount: 6_000) == 1_500)
    }

    @Test("Songs gone from refetched albums, gone albums and missing files are removed; moved songs are not")
    func outcome() {
        let outcome = Planner.outcome(
            committedSongCount: 10,
            previousMembers: ["s1": "A", "s2": "A", "s3": "B", "s4": "C", "s5": "X", "s9": "Z"],
            affectedAlbumIDs: ["A", "B", "D"],
            fetched: [
                .init(albumID: "A", songIDs: ["s1", "s4"]),   // s2 删了;s4 从 C 挪进来
                .init(albumID: "B", songIDs: nil),            // 整张专辑没了
                .init(albumID: "D", songIDs: ["s7"]),         // 新专辑
            ],
            listedSignatures: ["A": "a2", "D": "d1"],
            missingSongIDs: ["s5", "s8"]                      // s5 在没重拉的专辑里丢了;s8 账本里本来就没有
        )
        #expect(outcome.removedSongIDs == ["s2", "s3", "s5"])
        #expect(outcome.addedSongIDs == ["s7"])
        #expect(outcome.songCount == 8)
        let expectedMembers: [String: String?] = ["s4": "A", "s7": "D", "s2": nil, "s3": nil, "s5": nil]
        #expect(outcome.memberUpdates == expectedMembers, "unchanged memberships (s1) and untouched albums (s9) are not rewritten")
        let expectedAlbums: [String: String?] = ["A": "a2", "B": nil, "D": "d1"]
        #expect(outcome.albumUpdates == expectedAlbums)
    }

    @Test("Server deletions are removed after one verified pass; only a mass loss waits for more")
    func deletionAuthority() {
        let authority = MusicSourceType.navidrome.catalogDeletionAuthority
        #expect(authority == .authoritative)
        #expect(ServerCatalogDeletionConfirmationPolicy.requiredWitnesses(for: authority, isMassDisappearance: false) == 1)
        #expect(ServerCatalogDeletionConfirmationPolicy.requiredWitnesses(for: authority, isMassDisappearance: true) == 3)
        #expect(ServerCatalogDeletionConfirmationPolicy.requiredWitnesses(
            for: authority, isMassDisappearance: true, removalMode: .immediate) == 1)
    }

    @Test("Counts are compared only when the last walk matched the server")
    func counts() {
        #expect(Planner.itemCount(fromRevision: "2026-12-06T17:09:58.727+08:00|4366") == 4366)
        #expect(Planner.itemCount(fromRevision: "1700000000000|") == nil)
        #expect(Planner.itemCount(fromRevision: nil) == nil)
        #expect(Planner.countDisagrees(countComparable: true, ledgerSongCount: 4366, serverItemCount: 4365))
        #expect(!Planner.countDisagrees(countComparable: true, ledgerSongCount: 4366, serverItemCount: 4366))
        #expect(!Planner.countDisagrees(countComparable: false, ledgerSongCount: 1, serverItemCount: 4366))
        #expect(!Planner.countDisagrees(countComparable: true, ledgerSongCount: 1, serverItemCount: nil))
    }
}
