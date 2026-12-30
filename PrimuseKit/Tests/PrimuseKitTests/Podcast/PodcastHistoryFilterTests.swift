import Testing
@testable import PrimuseKit

struct PodcastHistoryFilterTests {
    @Test func searchCrossesTitleSubtitleAndShowWithoutCrossingEpisodes() {
        let query = PodcastHistoryFilter(" CAFE  \nＢａｙ   tides")
        #expect(query.matches(title: "Tides", subtitle: "Café", showTitle: "Misty Bay"))
        #expect(!query.matches(title: "Sun", subtitle: "Café", showTitle: "Misty Bay"))
        #expect(PodcastHistoryFilter(" \n　").matches(title: "Sea", subtitle: nil, showTitle: ""))
    }

    @Test func changingVisibleEpisodesCannotKeepOrActOnHiddenSelections() {
        let recent = ["g", "a", "f"]
        let selected = Set(["f", "b", "g"])
        let stillVisible = PodcastHistoryFilter.visibleSelection(selected, in: recent)
        #expect(stillVisible == ["g", "f"])
        #expect(PodcastHistoryFilter.visibleSelection(stillVisible, in: recent + ["b"]) == stillVisible)
        #expect(PodcastHistoryFilter.visibleSelection(stillVisible, in: []).isEmpty)
    }
}
