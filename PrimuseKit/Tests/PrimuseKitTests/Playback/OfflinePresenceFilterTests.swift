import Testing
@testable import PrimuseKit

@Suite struct OfflinePresenceFilterTests {
    private struct Card: Equatable {
        let id: String
        let songID: String?
    }

    private let cards = [
        Card(id: "hero-1", songID: "downloaded"),
        Card(id: "hero-2", songID: "streaming-only"),
        Card(id: "album", songID: nil),
        Card(id: "hero-3", songID: "local-file"),
    ]

    private func visible(offline: Bool, playable: Set<String>?) -> [String] {
        OfflinePresenceFilter.visible(cards, isOfflineModeActive: offline, playableIDs: playable, songID: \.songID).map(\.id)
    }

    @Test func offlineModeKeepsOnlySongsThatCanPlayOffline() {
        #expect(visible(offline: true, playable: ["downloaded", "local-file"]) == ["hero-1", "album", "hero-3"])
    }

    @Test func outsideOfflineModeEverythingShows() {
        #expect(visible(offline: false, playable: nil) == cards.map(\.id))
        #expect(visible(offline: false, playable: []) == cards.map(\.id))
    }

    @Test func songsAreHiddenUntilTheyHaveBeenChecked() {
        // 还没核对完:放不了的不先露出来再收回;不是歌的条目照常显示。
        #expect(visible(offline: true, playable: nil) == ["album"])
    }

    @Test func queryOnlyCarriesSongsWhileOfflineModeIsOn() {
        let off = OfflinePresenceFilter.Query(isOfflineModeActive: false, songIDs: ["a"], offlineRevision: 7)
        #expect(off == OfflinePresenceFilter.Query(isOfflineModeActive: false, songIDs: ["b"], offlineRevision: 9))
        let on = OfflinePresenceFilter.Query(isOfflineModeActive: true, songIDs: ["a"], offlineRevision: 7)
        #expect(on != OfflinePresenceFilter.Query(isOfflineModeActive: true, songIDs: ["a"], offlineRevision: 8))
        #expect(on.songIDs == ["a"])
    }

    @Test func shownIDsIsNilWhenNothingWasFilteredOut() {
        #expect(OfflinePresenceFilter.shownIDs(["a", "b"], totalCount: 2) == nil)
        #expect(OfflinePresenceFilter.shownIDs(["b"], totalCount: 2) == ["b"])
        #expect(OfflinePresenceFilter.shownIDs([], totalCount: 2) == [])
    }
}
