import Foundation
import Testing
@testable import PrimuseKit

@Suite("Local podcast preview on the library hub")
struct LocalPodcastPreviewPolicyTests {
    @Test func takesTheFirstEpisodeOfEachShowInLibraryOrder() {
        let shows = ["e1": "a", "e2": "a", "e3": "b", "e4": "c", "e5": "d"]
        let ids = LocalPodcastPreviewPolicy.previewIDs(["e1", "e2", "e3", "e4", "e5"], showID: { shows[$0] })
        #expect(ids == ["e1", "e3", "e4"])
    }

    @Test func skipsEpisodesWithoutAShowAndStopsAtTheLimit() {
        let shows = ["e2": "a", "e3": "a", "e4": "b"]
        let all = LocalPodcastPreviewPolicy.previewIDs(["e1", "e2", "e3", "e4"], showID: { shows[$0] })
        let one = LocalPodcastPreviewPolicy.previewIDs(["e2", "e4"], showID: { shows[$0] }, limit: 1)
        let none = LocalPodcastPreviewPolicy.previewIDs(["e2"], showID: { shows[$0] }, limit: 0)
        let empty = LocalPodcastPreviewPolicy.previewIDs([String](), showID: { shows[$0] })
        #expect(all == ["e2", "e4"])
        #expect(one == ["e2"])
        #expect(none == [])
        #expect(empty == [])
    }
}
