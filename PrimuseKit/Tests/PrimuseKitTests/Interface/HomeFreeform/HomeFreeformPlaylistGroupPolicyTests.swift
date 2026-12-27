import Foundation
import Testing
@testable import PrimuseKit

@Suite("Home freeform playlist group policy and workspace persistence")
struct HomeFreeformPlaylistGroupPolicyTests {
    @Test("Identifies pure playlist groups versus mixed curated tiles and empty blocks")
    func identifiesPlaylistGroup() {
        let regular = Playlist(id: "p1", name: "Commute")
        let smart = SmartPlaylist(id: "s1", name: "Lossless 90s")
        let entries = HomeFreeformPlaylistGroupPolicy.adding(
            [.playlist(regular), .smart(smart)],
            to: []
        )

        #expect(entries.count == 2)
        #expect(HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(entries))
        #expect(HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(.curatedGroup(entries: entries)))
        #expect(!HomeFreeformPlaylistGroupPolicy.isPlaylistGroup([HomeFreeformCuratedEntry]()))

        var mixed = entries
        mixed.append(HomeFreeformCuratedEntry(kind: .genre, targetID: "rock", title: "Rock"))
        #expect(!HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(mixed))
    }

    @Test("Reordering visible playlists preserves unlisted cross-device playlists in place")
    func reorderingPreservesUnlistedEntries() {
        let morning = Playlist(id: "morning", name: "Morning")
        let remoteNAS = Playlist(id: "nas-only", name: "NAS Favorites")
        let eveningSmart = SmartPlaylist(id: "evening", name: "Evening Mix")

        var entries = HomeFreeformPlaylistGroupPolicy.adding(
            [.playlist(morning), .playlist(remoteNAS), .smart(eveningSmart)],
            to: []
        )
        // Simulate another device where `nas-only` is currently unlisted.
        let listedRefs = ["playlist:morning", "smart:evening"]
        #expect(HomeFreeformPlaylistGroupPolicy.missingReferences(in: entries, from: listedRefs) == ["playlist:nas-only"])

        // Move `smart:evening` before `playlist:morning`.
        entries = HomeFreeformPlaylistGroupPolicy.movingSingle(
            listedReferences: listedRefs,
            reference: "smart:evening",
            by: -1,
            in: entries
        )
        #expect(
            HomeFreeformPlaylistGroupPolicy.references(in: entries)
                == ["smart:evening", "playlist:nas-only", "playlist:morning"]
        )

        // If `nas-only` comes back before the user confirms removal, `forgetting` leaves it untouched.
        let keptWhenReturned = HomeFreeformPlaylistGroupPolicy.forgetting(
            asked: ["playlist:nas-only"],
            listedReferences: ["smart:evening", "playlist:nas-only", "playlist:morning"],
            in: entries
        )
        #expect(keptWhenReturned.count == 3)

        // Confirming removal while still missing drops only the missing reference.
        let afterForget = HomeFreeformPlaylistGroupPolicy.forgetting(
            asked: ["playlist:nas-only"],
            listedReferences: listedRefs,
            in: entries
        )
        #expect(HomeFreeformPlaylistGroupPolicy.references(in: afterForget) == ["smart:evening", "playlist:morning"])
    }

    @Test("Adjusting item limit expands with selection unless user set a custom smaller cap")
    func itemLimitFollowsSelectionAndRespectsCustomCap() {
        let expandFromDefault = HomeFreeformPlaylistGroupPolicy.adjustedItemLimit(
            afterSelecting: 8,
            previousCount: 6,
            currentLimit: 6,
            style: .compactCards
        )
        #expect(expandFromDefault == 8)

        // User intentionally capped an 8-playlist block to show 4 items on Home.
        let preservesCustomCap = HomeFreeformPlaylistGroupPolicy.adjustedItemLimit(
            afterSelecting: 9,
            previousCount: 8,
            currentLimit: 4,
            style: .compactCards
        )
        #expect(preservesCustomCap == 4)

        // Clamps to display style upper bound (e.g. heroBanner max is 8).
        let clampedToStyleMax = HomeFreeformPlaylistGroupPolicy.adjustedItemLimit(
            afterSelecting: 14,
            previousCount: 3,
            currentLimit: 3,
            style: .heroBanner
        )
        #expect(clampedToStyleMax == 8)
    }

    @Test("Playlist group block round-trips cleanly through HomeFreeformWorkspace JSON")
    func workspaceCodableRoundTrip() {
        let p1 = Playlist(id: "focus", name: "Deep Focus")
        let s1 = SmartPlaylist(id: "recent-fav", name: "Recent Favorites")
        let entries = HomeFreeformPlaylistGroupPolicy.adding([.playlist(p1), .smart(s1)], to: [])
        let block = HomeFreeformBlock(
            title: "Work Playlists",
            displayStyle: .coverGrid,
            itemLimit: 6,
            columnCount: 3,
            source: .curatedGroup(entries: entries)
        )
        var workspace = HomeFreeformWorkspace()
        let scheme = workspace.createScheme(name: "Custom", blocks: [block], activate: true)

        let decoded = HomeFreeformWorkspace.decode(workspace.encoded())
        #expect(decoded == workspace)
        let decodedBlock = decoded.schemes.first(where: { $0.id == scheme.id })?.blocks.first
        #expect(decodedBlock?.displayStyle == .coverGrid)
        #expect(decodedBlock.map { HomeFreeformPlaylistGroupPolicy.isPlaylistGroup($0.source) } == true)
    }
}
