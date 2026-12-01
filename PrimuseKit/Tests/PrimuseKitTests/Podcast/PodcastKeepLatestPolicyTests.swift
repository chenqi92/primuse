import Foundation
import Testing
@testable import PrimuseKit

private func makeShow(
    id: String = "podcast-show:test",
    keepOnlyLatest: Bool = true,
    autoDownload: Bool = false,
    playedThrough: Date? = nil,
    reopened: Set<String> = []
) -> PodcastShow {
    PodcastShow(
        id: id,
        feedURL: URL(string: "https://feeds.example.com/test.xml")!,
        title: "Test Podcast",
        subscribedAt: Date(timeIntervalSince1970: 1_700_000_000),
        settings: PodcastShowSettings(
            autoDownloadsNewEpisodes: autoDownload,
            keepOnlyLatestEpisode: keepOnlyLatest
        ),
        playedThrough: playedThrough,
        reopenedEpisodeIDs: reopened
    )
}

private func makeEpisode(
    _ id: String,
    showID: String = "podcast-show:test",
    publishedAt: TimeInterval?,
    kind: PodcastEpisodeKind = .full
) -> PodcastEpisode {
    PodcastEpisode(
        id: id,
        showID: showID,
        guid: id,
        title: id,
        publishedAt: publishedAt.map(Date.init(timeIntervalSince1970:)),
        enclosureURL: URL(string: "https://cdn.example.com/\(id).mp3")!,
        kind: kind,
        firstSeenAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
}

@Suite("Podcast keep-only-latest policy")
struct PodcastKeepLatestPolicyTests {
    @Test("Settings default to false, decode legacy JSON without the key, and sync via record")
    func codableBackwardCompatibilityAndSync() throws {
        let legacyJSON = #"{"autoDownloadsNewEpisodes":true,"skipIntroSeconds":15,"skipOutroSeconds":30}"#
        let decoded = try JSONDecoder().decode(PodcastShowSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.autoDownloadsNewEpisodes == true)
        #expect(decoded.keepOnlyLatestEpisode == false)
        #expect(decoded.skipIntroSeconds == 15)
        #expect(decoded.skipOutroSeconds == 30)

        var enabled = decoded
        enabled.keepOnlyLatestEpisode = true
        let roundTripped = try JSONDecoder().decode(
            PodcastShowSettings.self,
            from: JSONEncoder().encode(enabled)
        )
        #expect(roundTripped.keepOnlyLatestEpisode == true)

        var show = makeShow(keepOnlyLatest: true)
        let record = PodcastSubscriptionRecord(show: show)
        show.settings.keepOnlyLatestEpisode = false
        record.apply(to: &show)
        #expect(show.settings.keepOnlyLatestEpisode == true)
    }

    @Test("Disabled setting leaves watermark, downloads, and auto-download targets untouched")
    func disabledNoOp() {
        let show = makeShow(
            keepOnlyLatest: false,
            playedThrough: Date(timeIntervalSince1970: 1_000),
            reopened: ["podcast:ep1", "podcast:ep2"]
        )
        let episodes = [
            makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000),
            makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]
        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1", "podcast:ep2"],
            addedEpisodeIDs: ["podcast:ep2", "podcast:ep3"],
            nowPlayingEpisodeID: nil
        )
        #expect(plan.keptEpisodeID == nil)
        #expect(plan.playedThrough == show.playedThrough)
        #expect(plan.reopenedEpisodeIDs == show.reopenedEpisodeIDs)
        #expect(plan.additionalFinishedEpisodeIDs.isEmpty)
        #expect(plan.downloadEpisodeIDsToRemove.isEmpty)
        #expect(plan.autoDownloadEpisodeIDs == ["podcast:ep2", "podcast:ep3"])
    }

    @Test("Advances watermark to cover older episodes while keeping latest unplayed and downloaded")
    func advancesWatermarkAndPurgesOlderDownloads() {
        var show = makeShow(keepOnlyLatest: true, reopened: ["podcast:ep1", "podcast:ep3"])
        let ep3 = makeEpisode("podcast:ep3", publishedAt: 3_000.2)
        let ep2 = makeEpisode("podcast:ep2", publishedAt: 3_000.0)
        let ep1 = makeEpisode("podcast:ep1", publishedAt: 1_000.0)

        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: [ep1, ep3, ep2],
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1", "podcast:ep2", "podcast:ep3"],
            addedEpisodeIDs: ["podcast:ep2", "podcast:ep3"]
        )
        #expect(plan.keptEpisodeID == "podcast:ep3")
        #expect(plan.playedThrough == ep2.publishedAt)
        #expect(plan.reopenedEpisodeIDs == ["podcast:ep3"])
        #expect(plan.additionalFinishedEpisodeIDs.isEmpty)
        #expect(plan.downloadEpisodeIDsToRemove == ["podcast:ep1", "podcast:ep2"])
        #expect(plan.autoDownloadEpisodeIDs == ["podcast:ep3"])

        show.playedThrough = plan.playedThrough
        show.reopenedEpisodeIDs = plan.reopenedEpisodeIDs
        #expect(!show.isMarkedPlayed(ep3))
        #expect(show.isMarkedPlayed(ep2))
        #expect(show.isMarkedPlayed(ep1))
    }

    @Test("Exempts currently playing older episode from deletion until playback finishes")
    func exemptsNowPlayingEpisodeUntilFinished() {
        let show = makeShow(keepOnlyLatest: true)
        let episodes = [
            makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000),
            makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]

        let duringPlay = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1", "podcast:ep2", "podcast:ep3"],
            addedEpisodeIDs: ["podcast:ep3"],
            nowPlayingEpisodeID: "podcast:ep2"
        )
        #expect(duringPlay.keptEpisodeID == "podcast:ep3")
        #expect(duringPlay.downloadEpisodeIDsToRemove == ["podcast:ep1"])

        let afterPlay = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep2", "podcast:ep3"],
            nowPlayingEpisodeID: nil
        )
        #expect(afterPlay.downloadEpisodeIDsToRemove == ["podcast:ep2"])
    }

    @Test("Handles same-second and undated episodes plus trailers without losing the latest full episode")
    func handlesSameTimestampUndatedAndTrailer() {
        let show = makeShow(keepOnlyLatest: true)
        let trailer = makeEpisode("podcast:trailer", publishedAt: 5_000, kind: .trailer)
        let ep3 = makeEpisode("podcast:ep3", publishedAt: 4_000)
        let ep2SameSecond = makeEpisode("podcast:ep2", publishedAt: 4_000)
        let undated = makeEpisode("podcast:undated", publishedAt: nil)
        let ep1 = makeEpisode("podcast:ep1", publishedAt: 2_000)

        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: [trailer, ep3, ep2SameSecond, undated, ep1],
            downloadedOrQueuedEpisodeIDs: ["podcast:trailer", "podcast:ep3", "podcast:ep2", "podcast:undated"],
            addedEpisodeIDs: ["podcast:trailer", "podcast:ep3", "podcast:ep2"],
            nowPlayingEpisodeID: "podcast:undated"
        )
        #expect(plan.keptEpisodeID == "podcast:ep3")
        #expect(plan.playedThrough == ep1.publishedAt)
        #expect(plan.additionalFinishedEpisodeIDs == ["podcast:trailer", "podcast:ep2"])
        #expect(plan.downloadEpisodeIDsToRemove == ["podcast:trailer", "podcast:ep2"])
        #expect(plan.autoDownloadEpisodeIDs == ["podcast:ep3"])
    }
}
