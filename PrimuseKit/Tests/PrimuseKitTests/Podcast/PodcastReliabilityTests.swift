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
