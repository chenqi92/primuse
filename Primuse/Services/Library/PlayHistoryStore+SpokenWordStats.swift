import Foundation
import PrimuseKit

extension PlayHistoryStore {
    struct SnapshotRevision: Equatable {
        let history: Int
        let classification: Int
    }

    var snapshotRevision: SnapshotRevision {
        _ = entries
        return SnapshotRevision(history: revision &+ ledgerRevision, classification: classificationRevision)
    }

    func beginObservingPodcastStats(_ observer: UUID, now: Date = Date()) {
        podcastStatsObservers.insert(observer)
        refreshPodcastListeningTotalsIfNeeded(now: now)
    }

    func endObservingPodcastStats(_ observer: UUID) {
        podcastStatsObservers.remove(observer)
        guard podcastStatsObservers.isEmpty else { return }
        podcastStatsRefresh?.cancel()
        podcastStatsRefresh = nil
    }

    func invalidatePodcastListeningTotals() {
        podcastListeningTotalsCache = nil
        if entries.isEmpty {
            podcastStatsRefresh?.cancel()
            podcastStatsRefresh = nil
            if podcastListeningTotals != .zero { podcastListeningTotals = .zero }
        }
        refreshPodcastListeningTotalsIfNeeded()
    }

    func updatePodcastListeningTotals(afterRecording entry: Entry, evicted: [Entry], now: Date = Date()) {
        let weekStart = Range.week.statisticsStartDate(now: now, calendar: ListeningCalendar.current)
        let baseline = podcastListeningTotalsCache ?? (entries.count == 1
            ? PodcastListeningTotalsCache(weekStart: weekStart, measuredAt: now) : nil)
        guard var baseline, baseline.isCurrent(weekStart: weekStart, now: now) else {
            refreshPodcastListeningTotalsIfNeeded(now: now)
            return
        }
        baseline.record(entry, evicted: evicted, now: now)
        publishPodcastListeningTotals(baseline)
    }

    func refreshPodcastListeningTotalsIfNeeded(now: Date = Date()) {
        guard !podcastStatsObservers.isEmpty, podcastStatsRefresh == nil else { return }
        let weekStart = Range.week.statisticsStartDate(now: now, calendar: ListeningCalendar.current)
        guard podcastListeningTotalsCache?.isCurrent(weekStart: weekStart, now: now) != true else { return }
        let empty = PodcastListeningTotalsCache(weekStart: weekStart, measuredAt: now)
        guard !entries.isEmpty else { publishPodcastListeningTotals(empty); return }

        let snapshot = entries
        let mutation = entriesMutation
        podcastStatsScanCount += 1
        podcastStatsRefresh = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { empty.scanning(snapshot) }
            let totals = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            self.podcastStatsRefresh = nil
            guard self.entriesMutation == mutation else {
                self.refreshPodcastListeningTotalsIfNeeded()
                return
            }
            self.publishPodcastListeningTotals(totals)
        }
    }

    private func publishPodcastListeningTotals(_ cache: PodcastListeningTotalsCache) {
        podcastListeningTotalsCache = cache
        let totals = cache.totals
        if totals != podcastListeningTotals { podcastListeningTotals = totals }
    }
}

struct PodcastListeningTotalsCache: Sendable {
    let weekStart: Date
    private(set) var measuredAt: Date
    private var nextFutureListen: Date?
    private var weekSeconds: TimeInterval = 0
    private var allTimeSeconds: TimeInterval = 0

    init(weekStart: Date, measuredAt: Date) {
        self.weekStart = weekStart
        self.measuredAt = measuredAt
    }

    var totals: SpokenWordListeningTotals {
        SpokenWordListeningTotals(weekSeconds: weekSeconds, allTimeSeconds: allTimeSeconds)
    }

    func isCurrent(weekStart: Date, now: Date) -> Bool {
        self.weekStart == weekStart
            && measuredAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate
            && (nextFutureListen ?? .distantFuture) > now
    }

    func scanning(_ entries: [PlayHistoryStore.Entry]) -> Self {
        var result = self
        for entry in entries {
            if Task.isCancelled { break }
            result.apply(entry, direction: 1)
        }
        return result
    }

    mutating func record(_ entry: PlayHistoryStore.Entry, evicted: [PlayHistoryStore.Entry], now: Date) {
        measuredAt = now
        for old in evicted { apply(old, direction: -1) }
        apply(entry, direction: 1)
    }

    private mutating func apply(_ entry: PlayHistoryStore.Entry, direction: Double) {
        let kind = entry.content?.kind ?? ListeningHistorySpacePolicy.space(
            songID: entry.songID, sourceID: entry.sourceID, spokenWordSongIDs: []
        )
        guard kind == .podcast, entry.listenedSec.isFinite, entry.listenedSec > 0 else { return }
        guard entry.playedAt.timeIntervalSinceReferenceDate <= measuredAt.timeIntervalSinceReferenceDate else {
            if direction > 0 { nextFutureListen = min(entry.playedAt, nextFutureListen ?? .distantFuture) }
            return
        }
        let delta = entry.listenedSec * direction
        allTimeSeconds += delta
        if entry.playedAt.timeIntervalSinceReferenceDate >= weekStart.timeIntervalSinceReferenceDate { weekSeconds += delta }
    }
}
