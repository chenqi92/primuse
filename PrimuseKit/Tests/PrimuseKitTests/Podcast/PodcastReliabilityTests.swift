import Foundation
import Testing
@testable import PrimuseKit

@Suite("Podcast reliability")
struct PodcastReliabilityTests {
    private let oldURL = URL(string: "https://old.example.com/feed.xml")!
    private let newURL = URL(string: "https://new.example.com/feed.xml")!
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Synced feed migration updates feedURL and clears stale HTTP validators")
    func feedMoveSyncsFeedURLAndClearsValidators() {
        let showID = PodcastIdentity.showID(feedURL: oldURL)
        let localShow = PodcastShow(
            id: showID,
            feedURL: oldURL,
            title: "Show",
            subscribedAt: baseDate,
            httpETag: "\"v1\"",
            httpLastModified: "Mon, 01 Jan 2026 00:00:00 GMT",
            definitionModifiedAt: baseDate
        )
        var movedShow = localShow
        movedShow.feedURL = newURL
        movedShow.definitionModifiedAt = baseDate.addingTimeInterval(600)

        let remoteDoc = PodcastSubscriptionSync.document(
            shows: [movedShow],
            removed: [:],
            now: baseDate.addingTimeInterval(600)
        )
        let outcome = PodcastSubscriptionSync.merge(
            local: [localShow],
            localRemoved: [:],
            remote: remoteDoc,
            now: baseDate.addingTimeInterval(700)
        )

        #expect(outcome.shows.count == 1)
        #expect(outcome.shows[0].id == showID)
        #expect(outcome.shows[0].feedURL == newURL)
        #expect(outcome.shows[0].httpETag == nil)
        #expect(outcome.shows[0].httpLastModified == nil)
    }

    @Test("Unchanged feedURL preserves local HTTP validators during sync")
    func unchangedFeedURLKeepsValidatorsOnSync() {
        let showID = PodcastIdentity.showID(feedURL: oldURL)
        let localShow = PodcastShow(
            id: showID,
            feedURL: oldURL,
            title: "Show",
            subscribedAt: baseDate,
            httpETag: "\"v1\"",
            httpLastModified: "Mon, 01 Jan 2026 00:00:00 GMT",
            definitionModifiedAt: baseDate
        )
        var updatedShow = localShow
        updatedShow.settings.skipIntroSeconds = 15
        updatedShow.definitionModifiedAt = baseDate.addingTimeInterval(600)

        let remoteDoc = PodcastSubscriptionSync.document(
            shows: [updatedShow],
            removed: [:],
            now: baseDate.addingTimeInterval(600)
        )
        let outcome = PodcastSubscriptionSync.merge(
            local: [localShow],
            localRemoved: [:],
            remote: remoteDoc,
            now: baseDate.addingTimeInterval(700)
        )

        #expect(outcome.shows[0].feedURL == oldURL)
        #expect(outcome.shows[0].httpETag == "\"v1\"")
        #expect(outcome.shows[0].httpLastModified == "Mon, 01 Jan 2026 00:00:00 GMT")
        #expect(outcome.shows[0].settings.skipIntroSeconds == 15)
    }

    @Test("Intro/outro skip choices extend up to 5 minutes and default to off")
    func introOutroSkipChoicesExtendToFiveMinutes() {
        #expect(PodcastShowSettings().skipIntroSeconds == 0)
        #expect(PodcastShowSettings().skipOutroSeconds == 0)
        #expect(PodcastShowSettings.skipChoices.first == 0)
        #expect(PodcastShowSettings.skipChoices.last == 300)
        #expect(PodcastShowSettings.skipChoices.contains(150))
        #expect(PodcastShowSettings.skipChoices.contains(180))
        #expect(PodcastShowSettings.skipChoices.contains(240))
        #expect(PodcastShowSettings.skipChoices.contains(300))
    }
}

extension PodcastReliabilityTests {
    @Test func invalidXMLControlsDoNotTruncateTheExportedList() throws {
        let shows = [
            PodcastShow(id: "first", feedURL: oldURL, title: "A\u{1}&B\nC", subscribedAt: baseDate),
            PodcastShow(id: "next", feedURL: newURL, title: "Next", subscribedAt: baseDate)
        ]
        let entries = try PodcastOPML.parse(PodcastOPML.export(shows, title: "Favorites\u{0}"))
        #expect(entries.map(\.title) == ["A&B\nC", "Next"])
    }

    @Test func mixedOutlineImportSkipsWebBookmarksAndRecoversMissingTitles() throws {
        let opml = """
        <opml version="2.0"><body><outline text="Saved">
          <outline type="link" url="https://example.org/article" text="Site"/>
          <outline type="rss" xmlUrl=" " url="https://a.example.org/feed"/>
          <outline type="atom" url="https://b.example.org/feed" title=" " text="Second"/>
          <outline xmlUrl="http://a.example.org/feed/" text="First"/>
          <outline xmlUrl="https://a.example.org/feed" title="Later"/>
        </outline></body></opml>
        """
        let entries = try PodcastOPML.parse(Data(opml.utf8))
        #expect(entries.map(\.feedURL.absoluteString) == ["https://a.example.org/feed", "https://b.example.org/feed"])
        #expect(entries.map(\.title) == ["First", "Second"])
    }
}
