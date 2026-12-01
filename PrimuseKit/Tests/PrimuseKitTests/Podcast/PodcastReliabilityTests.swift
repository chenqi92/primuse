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

    @Test("Episode feed filter applies before truncating to limit")
    func latestWithFilterAppliesFilterBeforeLimit() {
        let showA = "podcast-show:a"
        let showB = "podcast-show:b"
        var episodesA: [PodcastEpisode] = []
        for idx in 0..<10 {
            let published = baseDate.addingTimeInterval(Double(100 - idx) * 3600)
            episodesA.append(PodcastEpisode(
                id: PodcastIdentity.episodeID(showID: showA, guid: "a-\(idx)"),
                showID: showA,
                guid: "a-\(idx)",
                title: "Recent \(idx)",
                publishedAt: published,
                enclosureURL: URL(string: "https://media.example.com/a-\(idx).mp3")!,
                firstSeenAt: published
            ))
        }
        let olderDownloaded = PodcastEpisode(
            id: PodcastIdentity.episodeID(showID: showB, guid: "b-downloaded"),
            showID: showB,
            guid: "b-downloaded",
            title: "Older Downloaded",
            publishedAt: baseDate.addingTimeInterval(-3600),
            enclosureURL: URL(string: "https://media.example.com/b-downloaded.mp3")!,
            firstSeenAt: baseDate
        )
        let olderInProgress = PodcastEpisode(
            id: PodcastIdentity.episodeID(showID: showB, guid: "b-progress"),
            showID: showB,
            guid: "b-progress",
            title: "Older In Progress",
            publishedAt: baseDate.addingTimeInterval(-7200),
            enclosureURL: URL(string: "https://media.example.com/b-progress.mp3")!,
            firstSeenAt: baseDate
        )
        let byShow: [String: [PodcastEpisode]] = [
            showA: episodesA,
            showB: [olderDownloaded, olderInProgress],
        ]
        let states: [String: PodcastEpisodeState] = [
            olderDownloaded.id: PodcastEpisodeState(isDownloaded: true),
            olderInProgress.id: PodcastEpisodeState(position: 120),
        ]

        let downloaded = PodcastEpisodeListPolicy.latest(
            episodesByShow: byShow,
            state: { states[$0.id] ?? .untouched },
            filter: .downloaded,
            limit: 3
        )
        #expect(downloaded.map(\.id) == [olderDownloaded.id])

        let inProgress = PodcastEpisodeListPolicy.latest(
            episodesByShow: byShow,
            state: { states[$0.id] ?? .untouched },
            filter: .inProgress,
            limit: 3
        )
        #expect(inProgress.map(\.id) == [olderInProgress.id])
    }
}
