import Foundation
import PrimuseKit
import Testing

@Suite("Podcast Smart Playlists Policy and Merge")
struct PodcastSmartPlaylistTests {

    private func makeEpisode(
        id: String,
        showID: String,
        publishedAt: Date,
        duration: TimeInterval? = 1800
    ) -> PodcastEpisode {
        PodcastEpisode(
            id: id,
            showID: showID,
            guid: id,
            title: id,
            publishedAt: publishedAt,
            duration: duration,
            enclosureURL: URL(string: "https://example.com/\(id).mp3")!,
            firstSeenAt: publishedAt
        )
    }

    @Test("Priority shows sort ahead of non-priority shows in exact priority order")
    func priorityShowOrderingAndScope() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let episodes = [
            makeEpisode(id: "reg-newest", showID: "show-regular", publishedAt: base.addingTimeInterval(300), duration: 2400),
            makeEpisode(id: "p2-old", showID: "show-p2", publishedAt: base.addingTimeInterval(100), duration: 1200),
            makeEpisode(id: "p1-old", showID: "show-p1", publishedAt: base.addingTimeInterval(50), duration: 900),
            makeEpisode(id: "p1-new", showID: "show-p1", publishedAt: base.addingTimeInterval(200), duration: 1000),
            makeEpisode(id: "excluded", showID: "show-excluded", publishedAt: base.addingTimeInterval(500), duration: 600),
        ]

        let playlist = PodcastSmartPlaylist(
            name: "Morning Commute",
            showScopeMode: .exclude,
            selectedShowIDs: ["show-excluded"],
            priorityShowIDs: ["show-p1", "show-p2"],
            filter: .unplayed,
            sort: .newestFirst
        )

        let resolved = PodcastSmartPlaylistPolicy.episodes(
            for: playlist,
            from: episodes,
            state: { _ in PodcastEpisodeState() }
        )

        #expect(resolved.map(\.id) == ["p1-new", "p1-old", "p2-old", "reg-newest"])
    }

    @Test("Duration cap, shortest sort, downloaded filter, and remaining time work together")
    func durationCapAndFilters() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let episodes = [
            makeEpisode(id: "short-10m", showID: "s1", publishedAt: base, duration: 600),
            makeEpisode(id: "med-25m", showID: "s1", publishedAt: base.addingTimeInterval(60), duration: 1500),
            makeEpisode(id: "long-45m", showID: "s1", publishedAt: base.addingTimeInterval(120), duration: 2700),
            makeEpisode(id: "unknown", showID: "s1", publishedAt: base.addingTimeInterval(180), duration: nil),
        ]

        let playlist = PodcastSmartPlaylist(
            name: "Quick",
            showScopeMode: .include,
            selectedShowIDs: ["s1"],
            filter: .downloaded,
            sort: .shortestFirst,
            maxDurationMinutes: 30
        )

        let downloaded: Set<String> = ["short-10m", "med-25m", "long-45m", "unknown"]
        let stateProvider: (PodcastEpisode) -> PodcastEpisodeState = { ep in
            PodcastEpisodeState(
                position: ep.id == "med-25m" ? 300 : nil,
                isFinished: false,
                isDownloaded: downloaded.contains(ep.id)
            )
        }
        let resolved = PodcastSmartPlaylistPolicy.episodes(
            for: playlist,
            from: episodes,
            state: stateProvider
        )

        #expect(resolved.map(\.id) == ["short-10m", "med-25m"])
        let remaining = PodcastSmartPlaylistPolicy.totalRemainingSeconds(for: resolved, state: stateProvider)
        #expect(abs(remaining - 1800) < 0.01)
    }

    @Test("Oldest and longest sort orders, episode limits, and deleted playlists behave predictably")
    func sortOrdersLimitAndDeletedGuard() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let episodes = [
            makeEpisode(id: "ep-mid", showID: "s1", publishedAt: base.addingTimeInterval(100), duration: 1200),
            makeEpisode(id: "ep-old", showID: "s1", publishedAt: base, duration: 2400),
            makeEpisode(id: "ep-new", showID: "s1", publishedAt: base.addingTimeInterval(200), duration: 600),
        ]

        let oldest = PodcastSmartPlaylist(name: "Oldest", filter: .all, sort: .oldestFirst)
        #expect(
            PodcastSmartPlaylistPolicy.episodes(for: oldest, from: episodes, state: { _ in .untouched }, limit: 2)
                .map(\.id) == ["ep-old", "ep-mid"]
        )

        let longest = PodcastSmartPlaylist(name: "Longest", filter: .all, sort: .longestFirst)
        #expect(
            PodcastSmartPlaylistPolicy.episodes(for: longest, from: episodes, state: { _ in .untouched })
                .map(\.id) == ["ep-old", "ep-mid", "ep-new"]
        )

        let deleted = PodcastSmartPlaylist(name: "Deleted", isDeleted: true)
        #expect(
            PodcastSmartPlaylistPolicy.episodes(for: deleted, from: episodes, state: { _ in .untouched }).isEmpty
        )
    }

    @Test("Document merge honors tombstones and newer edits without resurrection")
    func tombstoneMergeRoundTrip() throws {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let local = PodcastSmartPlaylistDocument(items: [
            PodcastSmartPlaylist(id: "a", name: "Local Old", updatedAt: t1),
            PodcastSmartPlaylist(id: "b", name: "Deleted Local", updatedAt: t2, isDeleted: true),
            PodcastSmartPlaylist(id: "d", name: "Equal Timestamp Alive", updatedAt: t2, isDeleted: false),
        ])
        let remote = PodcastSmartPlaylistDocument(items: [
            PodcastSmartPlaylist(id: "a", name: "Remote New", sortOrderIndex: 0, updatedAt: t2),
            PodcastSmartPlaylist(id: "b", name: "Still Alive On Old Device", sortOrderIndex: 1, updatedAt: t1, isDeleted: false),
            PodcastSmartPlaylist(id: "c", name: "Remote Added", sortOrderIndex: 2, updatedAt: t1),
            PodcastSmartPlaylist(id: "d", name: "Equal Timestamp Deleted", sortOrderIndex: 3, updatedAt: t2, isDeleted: true),
        ])

        let merged = local.merged(with: remote)
        let encoded = try #require(merged.encoded())
        let decoded = try #require(PodcastSmartPlaylistDocument.decode(encoded))

        #expect(decoded.activePlaylists.map(\.id) == ["a", "c"])
        #expect(decoded.activePlaylists.first(where: { $0.id == "a" })?.name == "Remote New")
        #expect(decoded.items.first(where: { $0.id == "b" })?.isDeleted == true)
        #expect(decoded.items.first(where: { $0.id == "d" })?.isDeleted == true)
    }
}
