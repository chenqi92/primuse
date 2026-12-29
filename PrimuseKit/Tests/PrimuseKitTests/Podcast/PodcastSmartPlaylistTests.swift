import Foundation
import PrimuseKit
import Testing

@Suite("Podcast Smart Playlists Policy and Merge")
struct PodcastSmartPlaylistTests {

    private func makeShow(
        id: String,
        title: String = "Show",
        artworkURL: URL? = nil,
        playedThrough: Date? = nil,
        reopenedEpisodeIDs: Set<String> = []
    ) -> PodcastShow {
        PodcastShow(
            id: id,
            feedURL: URL(string: "https://example.com/\(id).xml")!,
            title: title,
            artworkURL: artworkURL,
            subscribedAt: Date(timeIntervalSince1970: 1_700_000_000),
            playedThrough: playedThrough,
            reopenedEpisodeIDs: reopenedEpisodeIDs
        )
    }

    private func makeEpisode(
        id: String,
        showID: String,
        publishedAt: Date,
        duration: TimeInterval? = 1800,
        artworkURL: URL? = nil
    ) -> PodcastEpisode {
        PodcastEpisode(
            id: id,
            showID: showID,
            guid: id,
            title: id,
            publishedAt: publishedAt,
            duration: duration,
            enclosureURL: URL(string: "https://example.com/\(id).mp3")!,
            artworkURL: artworkURL,
            firstSeenAt: publishedAt
        )
    }

    @Test("Bounded selection keeps stable ties, the first priority rank and filtered input order")
    func boundedPlaylistMatchesFullOrdering() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let lengths: [Double?] = [nil, -1, 0, 120, 30, .nan, 120]
        let episodes = (0..<360).map { index in
            var episode = makeEpisode(
                id: "item\(index % 9)", showID: "feed\(index % 4)",
                publishedAt: base.addingTimeInterval(Double(index % 5)),
                duration: lengths[index % lengths.count]
            )
            episode.title = "row\(index)"
            return episode
        }
        for order in PodcastSmartPlaylist.SortOrder.allCases {
            let playlist = PodcastSmartPlaylist(
                name: "Mixed", showScopeMode: .exclude, selectedShowIDs: ["feed3"],
                priorityShowIDs: ["feed2", "feed1", "feed2"], filter: .all, sort: order
            )
            let complete = PodcastSmartPlaylistPolicy.episodes(
                for: playlist, from: episodes, state: { _ in .untouched }, limit: .max
            )
            #expect(complete.prefix(90).allSatisfy { $0.showID == "feed2" })
            for limit in [0, 1, 12, 200, 300] {
                var visited: [String] = []
                let selected = PodcastSmartPlaylistPolicy.episodes(
                    for: playlist, from: episodes, state: { visited.append($0.title); return .untouched }, limit: limit
                )
                #expect(selected.map(\.title) == complete.prefix(limit).map(\.title))
                let expected = limit == 0 ? [] : episodes.filter { $0.showID != "feed3" }.map(\.title)
                #expect(visited == expected)
            }
        }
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

    @Test("Oldest and longest sort orders and episode limits behave predictably")
    func sortOrdersAndLimit() {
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
    }

    @Test("Compact tombstones strip deleted payload fields and decode legacy tombstones backward-compatibly")
    func compactTombstoneEncodingAndLegacyDecoding() throws {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let doc = PodcastSmartPlaylistDocument(
            items: [
                PodcastSmartPlaylist(id: "live-1", name: "Commute", updatedAt: t2),
            ],
            tombstones: [
                "deleted-1": t2,
            ]
        )
        let encoded = try #require(doc.encoded())
        #expect(encoded.contains("\"tombstones\":{\"deleted-1\":"))
        #expect(!encoded.contains("isDeleted"))

        let decoded = try #require(PodcastSmartPlaylistDocument.decode(encoded))
        #expect(decoded == doc)

        // Legacy tombstone JSON carrying full playlist fields decodes into compact tombstones only.
        let legacyJSON = """
        {
          "items": [
            {
              "filter": "unplayed",
              "id": "legacy-del",
              "isDeleted": true,
              "name": "Sensitive Deleted Name",
              "priorityShowIDs": ["secret-show-1"],
              "selectedShowIDs": ["secret-show-2"],
              "showScopeMode": "include",
              "sort": "newestFirst",
              "sortOrderIndex": 0,
              "symbol": "car",
              "updatedAt": \(Int64(t2.timeIntervalSince1970 * 1000))
            },
            {
              "id": "legacy-minimal-del",
              "isDeleted": true,
              "updatedAt": \(Int64(t1.timeIntervalSince1970 * 1000))
            },
            {
              "filter": "unplayed",
              "id": "live-1",
              "isDeleted": false,
              "name": "Commute",
              "priorityShowIDs": [],
              "selectedShowIDs": [],
              "showScopeMode": "all",
              "sort": "newestFirst",
              "sortOrderIndex": 0,
              "symbol": "car",
              "updatedAt": \(Int64(t2.timeIntervalSince1970 * 1000))
            }
          ],
          "version": 1
        }
        """
        let migrated = try #require(PodcastSmartPlaylistDocument.decode(legacyJSON))
        #expect(migrated.activePlaylists.map(\.id) == ["live-1"])
        #expect(migrated.tombstones["legacy-del"] == t2)
        #expect(migrated.tombstones["legacy-minimal-del"] == t1)

        let reencoded = try #require(migrated.encoded())
        #expect(!reencoded.contains("Sensitive Deleted Name"))
        #expect(!reencoded.contains("secret-show-1"))
        #expect(!reencoded.contains("secret-show-2"))
    }

    @Test("Tombstones expire after 120 days matching FavoriteCollectionSyncPolicy")
    func tombstoneExpirationAfter120Days() {
        #expect(PodcastSmartPlaylistDocument.tombstoneLifetime == FavoriteCollectionSyncPolicy.tombstoneLifetime)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let almostExpired = now.addingTimeInterval(-(PodcastSmartPlaylistDocument.tombstoneLifetime - 60))
        let justExpired = now.addingTimeInterval(-(PodcastSmartPlaylistDocument.tombstoneLifetime + 1))

        let doc = PodcastSmartPlaylistDocument(
            items: [PodcastSmartPlaylist(id: "live", name: "Live", updatedAt: now)],
            tombstones: [
                "keep-me": almostExpired,
                "drop-me": justExpired,
            ]
        )

        let retained = doc.retained(now: now)
        #expect(retained.tombstones["keep-me"] == almostExpired)
        #expect(retained.tombstones["drop-me"] == nil)

        // Cloud upload does not ping-pong when remote only differs by an already-expired tombstone.
        let remoteWithExpired = PodcastSmartPlaylistDocument(
            items: doc.items,
            tombstones: ["keep-me": almostExpired, "drop-me": justExpired]
        )
        #expect(retained.cloudUpload(over: remoteWithExpired, now: now) == nil)
    }

    @Test("KVS byte budget drops oldest tombstones first and skips cloud upload if live playlists alone exceed budget")
    func cloudByteBudgetEnforcement() throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let live = PodcastSmartPlaylist(id: "live", name: "Daily Queue", updatedAt: base)
        var tombstones: [String: Date] = [:]
        for idx in 0..<25 {
            tombstones[String(format: "tomb-%02d", idx)] = base.addingTimeInterval(Double(idx) * 10)
        }
        let doc = PodcastSmartPlaylistDocument(items: [live], tombstones: tombstones)
        let fullBytes = try #require(doc.encoded()).utf8.count
        let liveOnlyBytes = try #require(PodcastSmartPlaylistDocument(items: [live]).encoded()).utf8.count
        let tightBudget = liveOnlyBytes + (fullBytes - liveOnlyBytes) / 2

        let fitted = try #require(doc.fittingCloudBudget(tightBudget, now: base.addingTimeInterval(1000)))
        #expect(fitted.encoded.utf8.count <= tightBudget)
        #expect(fitted.document.items == [live])
        #expect(!fitted.document.tombstones.isEmpty)
        #expect(fitted.document.tombstones.count < tombstones.count)
        // Oldest tombstones dropped first; newest retained.
        #expect(fitted.document.tombstones["tomb-00"] == nil)
        #expect(fitted.document.tombstones["tomb-24"] == base.addingTimeInterval(240))

        // When live playlists alone exceed budget, return nil so cloud push is skipped without deleting live playlists.
        #expect(doc.fittingCloudBudget(liveOnlyBytes - 10, now: base.addingTimeInterval(1000)) == nil)
    }

    @Test("Monotonic nextStamp advances by at least 1 ms even when clock is behind or equal")
    func monotonicStamping() {
        let previous = Date(timeIntervalSince1970: 1_700_000_100.000)
        let behind = Date(timeIntervalSince1970: 1_699_999_000.000)
        let same = previous
        let subMillisecondAhead = Date(timeIntervalSince1970: 1_700_000_100.0004)
        let ahead = Date(timeIntervalSince1970: 1_700_000_200.000)

        let expectedMin = previous.timeIntervalSince1970 + 0.001
        #expect(abs(PodcastSmartPlaylistDocument.nextStamp(after: previous, now: behind).timeIntervalSince1970 - expectedMin) < 1e-6)
        #expect(abs(PodcastSmartPlaylistDocument.nextStamp(after: previous, now: same).timeIntervalSince1970 - expectedMin) < 1e-6)
        #expect(abs(PodcastSmartPlaylistDocument.nextStamp(after: previous, now: subMillisecondAhead).timeIntervalSince1970 - expectedMin) < 1e-6)
        #expect(PodcastSmartPlaylistDocument.nextStamp(after: previous, now: ahead) == ahead)
        #expect(PodcastSmartPlaylistDocument.nextStamp(after: nil, now: behind) == behind)
    }

    @Test("Document merge is commutative, associative, and breaks equal-timestamp ties deterministically")
    func symmetricDeterministicMerge() throws {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)

        let local = PodcastSmartPlaylistDocument(
            items: [
                PodcastSmartPlaylist(id: "a", name: "Local Old", updatedAt: t1),
                PodcastSmartPlaylist(id: "d", name: "Equal Timestamp Alive", updatedAt: t2),
                PodcastSmartPlaylist(
                    id: "tie-name",
                    name: "Bravo",
                    symbol: "car",
                    filter: .unplayed,
                    sort: .newestFirst,
                    updatedAt: t2
                ),
                PodcastSmartPlaylist(
                    id: "tie-rules",
                    name: "Same Name",
                    symbol: "car",
                    showScopeMode: .include,
                    selectedShowIDs: ["s2"],
                    priorityShowIDs: ["s2"],
                    filter: .downloaded,
                    sort: .longestFirst,
                    maxDurationMinutes: 45,
                    updatedAt: t2
                ),
            ],
            tombstones: [
                "b": t2,
            ]
        )

        let remote = PodcastSmartPlaylistDocument(
            items: [
                PodcastSmartPlaylist(id: "a", name: "Remote New", sortOrderIndex: 0, updatedAt: t2),
                PodcastSmartPlaylist(id: "b", name: "Still Alive On Old Device", sortOrderIndex: 1, updatedAt: t1),
                PodcastSmartPlaylist(id: "c", name: "Remote Added", sortOrderIndex: 2, updatedAt: t1),
                PodcastSmartPlaylist(
                    id: "tie-name",
                    name: "Alpha",
                    symbol: "sun.max",
                    filter: .downloaded,
                    sort: .shortestFirst,
                    updatedAt: t2
                ),
                PodcastSmartPlaylist(
                    id: "tie-rules",
                    name: "Same Name",
                    symbol: "car",
                    showScopeMode: .include,
                    selectedShowIDs: ["s1"],
                    priorityShowIDs: ["s1"],
                    filter: .unplayed,
                    sort: .shortestFirst,
                    maxDurationMinutes: 30,
                    updatedAt: t2
                ),
            ],
            tombstones: [
                "d": t2,
            ]
        )

        let ab = local.merged(with: remote)
        let ba = remote.merged(with: local)
        #expect(ab == ba)
        #expect(ab.encoded() == ba.encoded())

        let decoded = try #require(PodcastSmartPlaylistDocument.decode(try #require(ab.encoded())))
        #expect(decoded.activePlaylists.map(\.id) == ["a", "tie-name", "tie-rules", "c"])
        #expect(decoded.activePlaylists.first(where: { $0.id == "a" })?.name == "Remote New")
        #expect(decoded.activePlaylists.first(where: { $0.id == "tie-name" })?.name == "Alpha")
        #expect(decoded.activePlaylists.first(where: { $0.id == "tie-rules" })?.selectedShowIDs == ["s1"])
        #expect(decoded.tombstones["b"] == t2)
        #expect(decoded.tombstones["d"] == t2)

        // Associativity with a third concurrent edit at the exact same timestamp.
        let third = PodcastSmartPlaylistDocument(
            items: [
                PodcastSmartPlaylist(id: "tie-name", name: "Charlie", symbol: "bolt", updatedAt: t2),
            ]
        )
        #expect(local.merged(with: remote).merged(with: third) == local.merged(with: remote.merged(with: third)))
    }

    @Test("Precomputed summary evaluation uses O(1) show lookup and updates remaining minutes cleanly")
    func precomputedSummaryAndO1StateLookup() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let showArtA = URL(string: "https://example.com/art-a.jpg")!
        let epArtB = URL(string: "https://example.com/art-b.jpg")!
        let showsByID: [String: PodcastShow] = [
            "s1": makeShow(id: "s1", title: "Show 1", artworkURL: showArtA, playedThrough: base),
            "s2": makeShow(id: "s2", title: "Show 2", artworkURL: nil),
        ]
        let episodes = [
            makeEpisode(id: "ep-played-watermark", showID: "s1", publishedAt: base, duration: 1200),
            makeEpisode(id: "ep-new-s1", showID: "s1", publishedAt: base.addingTimeInterval(600), duration: 1800),
            makeEpisode(id: "ep-new-s2", showID: "s2", publishedAt: base.addingTimeInterval(300), duration: 900, artworkURL: epArtB),
        ]

        let playlist = PodcastSmartPlaylist(name: "Daily", filter: .unplayed, sort: .newestFirst)
        let state = PodcastSmartPlaylistPolicy.stateLookup(
            showsByID: showsByID,
            finishedIDs: [],
            positions: ["ep-new-s1": 300],
            downloadedIDs: []
        )
        let evaluation = PodcastSmartPlaylistPolicy.evaluate(
            playlist: playlist,
            from: episodes,
            showsByID: showsByID,
            state: state
        )

        #expect(evaluation.summary.episodeIDs == ["ep-new-s1", "ep-new-s2"])
        #expect(evaluation.summary.episodeCount == 2)
        #expect(abs(evaluation.summary.remainingSeconds - 2400) < 0.01)
        #expect(evaluation.summary.displayedRemainingMinutes == 40)
        #expect(evaluation.summary.previewArtworkURLs == [showArtA, epArtB])

        let updatedState = PodcastSmartPlaylistPolicy.stateLookup(
            showsByID: showsByID,
            finishedIDs: [],
            positions: ["ep-new-s1": 600],
            downloadedIDs: []
        )
        let updated = PodcastSmartPlaylistPolicy.summaryUpdatingRemaining(
            for: evaluation.summary,
            episodes: evaluation.episodes,
            state: updatedState
        )
        #expect(updated.episodeIDs == evaluation.summary.episodeIDs)
        #expect(abs(updated.remainingSeconds - 2100) < 0.01)
        #expect(updated.displayedRemainingMinutes == 35)
    }

}
