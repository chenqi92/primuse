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

    @Test("Disabled setting removes nothing and keeps every auto-download target")
    func disabledNoOp() {
        let show = makeShow(keepOnlyLatest: false)
        let episodes = [
            makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000),
            makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]
        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1", "podcast:ep2"],
            automaticDownloadEpisodeIDs: ["podcast:ep1", "podcast:ep2"],
            addedEpisodeIDs: ["podcast:ep2", "podcast:ep3"],
            nowPlayingEpisodeID: nil
        )
        #expect(plan.keptEpisodeID == nil)
        #expect(plan.downloadEpisodeIDsToRemove.isEmpty)
        #expect(plan.autoDownloadEpisodeIDs == ["podcast:ep2", "podcast:ep3"])
    }

    @Test("Removes only older automatic downloads; manual and unrecorded downloads stay")
    func removesOnlyAutomaticOlderDownloads() {
        let show = makeShow(keepOnlyLatest: true)
        let episodes = [
            makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000),
            makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]
        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1", "podcast:ep2", "podcast:ep3"],
            automaticDownloadEpisodeIDs: ["podcast:ep2", "podcast:ep3"],
            addedEpisodeIDs: ["podcast:ep3"]
        )
        #expect(plan.keptEpisodeID == "podcast:ep3")
        // ep1 is a manual (or pre-record) download; the kept episode is never removed.
        #expect(plan.downloadEpisodeIDsToRemove == ["podcast:ep2"])
        #expect(plan.autoDownloadEpisodeIDs == ["podcast:ep3"])
    }

    @Test("Episodes in progress keep their automatic downloads")
    func inProgressEpisodeIsKept() {
        let show = makeShow(keepOnlyLatest: true)
        let episodes = [
            makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000),
            makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]
        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1", "podcast:ep2"],
            automaticDownloadEpisodeIDs: ["podcast:ep1", "podcast:ep2"],
            inProgressEpisodeIDs: ["podcast:ep2"]
        )
        #expect(plan.downloadEpisodeIDsToRemove == ["podcast:ep1"])
    }

    @Test("Exempts currently playing older episode from deletion until playback finishes")
    func exemptsNowPlayingEpisodeUntilFinished() {
        let show = makeShow(keepOnlyLatest: true)
        let episodes = [
            makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000),
            makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]
        let all: Set<String> = ["podcast:ep1", "podcast:ep2", "podcast:ep3"]

        let duringPlay = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: all,
            automaticDownloadEpisodeIDs: all,
            addedEpisodeIDs: ["podcast:ep3"],
            nowPlayingEpisodeID: "podcast:ep2"
        )
        #expect(duringPlay.keptEpisodeID == "podcast:ep3")
        #expect(duringPlay.downloadEpisodeIDsToRemove == ["podcast:ep1"])

        let afterPlay = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: episodes,
            downloadedOrQueuedEpisodeIDs: ["podcast:ep2", "podcast:ep3"],
            automaticDownloadEpisodeIDs: all,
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
        let downloaded: Set<String> = ["podcast:trailer", "podcast:ep3", "podcast:ep2", "podcast:undated"]

        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: [trailer, ep3, ep2SameSecond, undated, ep1],
            downloadedOrQueuedEpisodeIDs: downloaded,
            automaticDownloadEpisodeIDs: downloaded,
            addedEpisodeIDs: ["podcast:trailer", "podcast:ep3", "podcast:ep2"],
            nowPlayingEpisodeID: "podcast:undated"
        )
        #expect(plan.keptEpisodeID == "podcast:ep3")
        #expect(plan.downloadEpisodeIDsToRemove == ["podcast:trailer", "podcast:ep2"])
        #expect(plan.autoDownloadEpisodeIDs == ["podcast:ep3"])
    }

    @Test("With the user's confirmation older manual downloads are removed too; the playing and in-progress episodes stay")
    func confirmedRemovalIncludesManualDownloads() {
        let show = makeShow(keepOnlyLatest: true)
        let episodes = [
            makeEpisode("podcast:ep4", publishedAt: 4_000), makeEpisode("podcast:ep3", publishedAt: 3_000),
            makeEpisode("podcast:ep2", publishedAt: 2_000), makeEpisode("podcast:ep1", publishedAt: 1_000),
        ]
        let downloaded: Set<String> = ["podcast:ep4", "podcast:ep3", "podcast:ep2", "podcast:ep1"]
        // 平时:这些都不是自动下载的,一个也不删。
        let usual = PodcastKeepLatestPolicy.evaluate(
            show: show, episodes: episodes, downloadedOrQueuedEpisodeIDs: downloaded,
            inProgressEpisodeIDs: ["podcast:ep2"], nowPlayingEpisodeID: "podcast:ep1"
        )
        #expect(usual.downloadEpisodeIDsToRemove.isEmpty)
        // 用户确认过:较早的下载不分手动自动都删,最新一集、正在放的、听到一半的留着。
        let confirmed = PodcastKeepLatestPolicy.evaluate(
            show: show, episodes: episodes, downloadedOrQueuedEpisodeIDs: downloaded,
            inProgressEpisodeIDs: ["podcast:ep2"], includesManualDownloads: true, nowPlayingEpisodeID: "podcast:ep1"
        )
        #expect(confirmed.keptEpisodeID == "podcast:ep4")
        #expect(confirmed.downloadEpisodeIDsToRemove == ["podcast:ep3"])
        // 开关关着时确认也不起作用。
        let off = PodcastKeepLatestPolicy.evaluate(
            show: makeShow(keepOnlyLatest: false), episodes: episodes, downloadedOrQueuedEpisodeIDs: downloaded,
            includesManualDownloads: true
        )
        #expect(off.downloadEpisodeIDsToRemove.isEmpty)
    }

    @Test("The policy no longer carries any listening-state change")
    func planHasNoListeningStateEffects() {
        // The plan type has no finished set, watermark or reopened set at all: a show's
        // played-through watermark and reopened episodes are never part of the outcome.
        let show = makeShow(keepOnlyLatest: true, playedThrough: Date(timeIntervalSince1970: 500), reopened: ["podcast:ep1"])
        let plan = PodcastKeepLatestPolicy.evaluate(
            show: show,
            episodes: [makeEpisode("podcast:ep2", publishedAt: 2_000), makeEpisode("podcast:ep1", publishedAt: 1_000)],
            downloadedOrQueuedEpisodeIDs: ["podcast:ep1"],
            automaticDownloadEpisodeIDs: ["podcast:ep1"]
        )
        #expect(Mirror(reflecting: plan).children.map { $0.label ?? "" }.sorted()
            == ["autoDownloadEpisodeIDs", "downloadEpisodeIDsToRemove", "keptEpisodeID", "keptEpisodeIDs"])
    }
}
