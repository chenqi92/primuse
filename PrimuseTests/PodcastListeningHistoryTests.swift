import Foundation
import PrimuseKit
import Testing
@testable import Primuse

@Suite("Podcast listening history")
struct PodcastListeningHistoryTests {
    private func makeEpisode(showID: String, guid: String, title: String, duration: TimeInterval = 1800) -> PodcastEpisode {
        PodcastEpisode(
            id: PodcastIdentity.episodeID(showID: showID, guid: guid),
            showID: showID,
            guid: guid,
            title: title,
            duration: duration,
            enclosureURL: URL(string: "https://example.com/\(guid).mp3")!,
            firstSeenAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    @Test("Builds descending listening history combining finished and in-progress episodes")
    func buildsDescendingHistoryIgnoringNonPodcastIDs() {
        let showID = PodcastIdentity.showID(feedURL: URL(string: "https://example.com/feed.xml")!)
        let ep1 = makeEpisode(showID: showID, guid: "ep1", title: "Episode 1", duration: 1200)
        let ep2 = makeEpisode(showID: showID, guid: "ep2", title: "Episode 2", duration: 2400)
        let ep3 = makeEpisode(showID: showID, guid: "ep3", title: "Episode 3", duration: 3600)
        let map = [ep1.id: ep1, ep2.id: ep2, ep3.id: ep3]

        let t1 = Date(timeIntervalSinceReferenceDate: 1000)
        let t2 = Date(timeIntervalSinceReferenceDate: 2000)
        let t3 = Date(timeIntervalSinceReferenceDate: 3000)

        let positions: [String: SpokenWordStore.StoredPosition] = [
            ep1.id: .init(position: 420, duration: 1200, updatedAt: t1),
            ep2.id: .init(position: 900, duration: 2400, updatedAt: t3),
            "music-song-1": .init(position: 30, duration: 180, updatedAt: Date(timeIntervalSinceReferenceDate: 9999)),
        ]
        let finishedAt: [String: Date] = [
            ep2.id: t2,
            ep3.id: Date(timeIntervalSinceReferenceDate: 2500),
            "audiobook-track-9": Date(timeIntervalSinceReferenceDate: 8888),
        ]

        let history = PodcastStore.buildListeningHistory(
            positions: positions,
            finishedAt: finishedAt,
            resolve: { id in
                guard let episode = map[id] else { return nil }
                return (episode, nil, "Night Show")
            }
        )

        #expect(history.map(\.id) == [ep2.id, ep3.id, ep1.id])
        #expect(history[0].isFinished)
        #expect(history[0].lastListenedAt == t3)
        #expect(history[1].isFinished)
        #expect(!history[2].isFinished)
        #expect(history[2].position == 420)
        #expect(history[2].fractionComplete == 420.0 / 1200.0)
    }

    @Test("Respects bounded history limit")
    func enforcesHistoryLimit() {
        let showID = PodcastIdentity.showID(feedURL: URL(string: "https://example.com/feed.xml")!)
        var episodes: [String: PodcastEpisode] = [:]
        var finishedAt: [String: Date] = [:]
        for i in 1...10 {
            let ep = makeEpisode(showID: showID, guid: "ep-\(i)", title: "Ep \(i)")
            episodes[ep.id] = ep
            finishedAt[ep.id] = Date(timeIntervalSinceReferenceDate: Double(i * 100))
        }

        let limited = PodcastStore.buildListeningHistory(
            positions: [:],
            finishedAt: finishedAt,
            resolve: { id in episodes[id].map { ($0, nil, "Show") } },
            limit: 3
        )

        #expect(limited.count == 3)
        #expect(limited.map(\.episode.guid) == ["ep-10", "ep-9", "ep-8"])
    }
}
