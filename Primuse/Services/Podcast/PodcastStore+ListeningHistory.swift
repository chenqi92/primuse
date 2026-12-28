import Foundation
import PrimuseKit

struct PodcastListeningHistoryEntry: Identifiable, Equatable {
    let episode: PodcastEpisode
    let show: PodcastShow?
    let showTitle: String
    let lastListenedAt: Date
    let position: TimeInterval
    let duration: TimeInterval
    let isFinished: Bool

    var id: String { episode.id }

    var fractionComplete: Double {
        if isFinished { return 1 }
        guard duration > 0, position.isFinite else { return 0 }
        return min(1, max(0, position / duration))
    }
}

extension PodcastStore {
    nonisolated static func buildListeningHistory(
        positions: [String: SpokenWordStore.StoredPosition],
        finishedAt: [String: Date],
        resolve: (String) -> (episode: PodcastEpisode, show: PodcastShow?, showTitle: String)?,
        limit: Int = 500
    ) -> [PodcastListeningHistoryEntry] {
        guard limit > 0 else { return [] }

        var episodeIDs = Set<String>()
        episodeIDs.reserveCapacity(positions.count + finishedAt.count)
        for id in positions.keys where PodcastIdentity.isEpisodeID(id) {
            episodeIDs.insert(id)
        }
        for id in finishedAt.keys where PodcastIdentity.isEpisodeID(id) {
            episodeIDs.insert(id)
        }
        guard !episodeIDs.isEmpty else { return [] }

        var entries: [PodcastListeningHistoryEntry] = []
        entries.reserveCapacity(min(episodeIDs.count, limit))

        for id in episodeIDs {
            let stored = positions[id]
            let finished = finishedAt[id]
            guard let lastListenedAt = latestTimestamp(stored?.updatedAt, finished) else { continue }
            guard let resolved = resolve(id) else { continue }
            let duration = (stored?.duration ?? 0) > 0
                ? (stored?.duration ?? 0)
                : (resolved.episode.duration ?? 0)
            let isFinished = finished != nil
            entries.append(PodcastListeningHistoryEntry(
                episode: resolved.episode,
                show: resolved.show,
                showTitle: resolved.showTitle,
                lastListenedAt: lastListenedAt,
                position: isFinished ? 0 : (stored?.position ?? 0),
                duration: duration,
                isFinished: isFinished
            ))
        }

        entries.sort { lhs, rhs in
            let lt = lhs.lastListenedAt.timeIntervalSinceReferenceDate
            let rt = rhs.lastListenedAt.timeIntervalSinceReferenceDate
            if lt != rt { return lt > rt }
            return lhs.id < rhs.id
        }
        if entries.count > limit {
            entries.removeSubrange(limit...)
        }
        return entries
    }

    private nonisolated static func latestTimestamp(_ first: Date?, _ second: Date?) -> Date? {
        switch (first, second) {
        case let (a?, b?):
            return a.timeIntervalSinceReferenceDate >= b.timeIntervalSinceReferenceDate ? a : b
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }

    func listeningHistory(
        spokenWord: SpokenWordStore = .shared,
        limit: Int = 500
    ) -> [PodcastListeningHistoryEntry] {
        var likedFallback: [String: PodcastLikedEpisodeItem]?
        return Self.buildListeningHistory(
            positions: spokenWord.positions,
            finishedAt: spokenWord.finishedAt,
            resolve: { id in
                if let found = self.episode(id: id) {
                    return (found.episode, found.show, found.show.title)
                }
                let fallback = likedFallback ?? Dictionary(
                    self.likedEpisodes().map { ($0.episode.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                likedFallback = fallback
                if let item = fallback[id] {
                    return (item.episode, item.show, item.showTitle)
                }
                return nil
            },
            limit: limit
        )
    }

    func markEpisodeUnplayed(_ episode: PodcastEpisode) {
        setPlayed(false, episode: episode)
    }

    func markEpisodesUnplayed(_ episodes: [PodcastEpisode]) {
        var seen = Set<String>()
        for episode in episodes where seen.insert(episode.id).inserted {
            setPlayed(false, episode: episode)
        }
    }
}
