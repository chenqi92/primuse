import Testing
@testable import PrimuseKit

struct HomePlaylistSelectionRecoveryTests {
    @Test func oneUnreadableReferenceDoesNotResetChosenLists() {
        let value = HomePlaylistSelection.decode(
            #"{"scope":"chosen","references":["smart:a",12,null,"playlist:b",{},"smart:a"," ","future:x"]}"#
        )
        #expect(value.scope == .chosen)
        #expect(value.references == ["smart:a", "playlist:b", "future:x"])
        #expect(HomePlaylistSelection.decode(value.encoded()) == value)
    }

    @Test func badScopeDoesNotDiscardFutureAndOfflineReferences() {
        let value = HomePlaylistSelection.decode(#"{"scope":[],"references":["folder:z","server:a"]}"#)
        #expect(value.scope == .all)
        #expect(value.references == ["folder:z", "server:a"])
        #expect(HomePlaylistSelection.decode(#"{"scope":"chosen","references":[null,""]}"#).scope == .chosen)
        #expect(HomePlaylistSelection.decode(#"{"scope":"chosen","references":43}"#) == HomePlaylistSelection())
    }
}
