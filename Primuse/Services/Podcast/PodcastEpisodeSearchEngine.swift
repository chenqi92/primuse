import Foundation
import PrimuseKit

struct PodcastEpisodeSearchVersion: Equatable, Sendable {
    let title: String
    let episodes: UUID?
}

struct PodcastEpisodeSearchSource: Sendable {
    let version: PodcastEpisodeSearchVersion
    let episodes: [PodcastEpisode]
}

struct PodcastEpisodeSearchRequest: Equatable {
    let query: String
    let shows: [String: PodcastEpisodeSearchVersion]
    let filter: PodcastEpisodeFilterSnapshot
}

/// One active search owns this index. Episode arrays are inputs to a query and only the compact entries are retained.
actor PodcastEpisodeSearchEngine {
    private var versions: [String: PodcastEpisodeSearchVersion] = [:]
    private var index = PodcastEpisodeSearchIndex(entries: [])
    private(set) var builtEntryCount = 0

    var indexedEpisodeCount: Int { index.entries.count }

    func matchingEpisodeIDs(
        sources: [String: PodcastEpisodeSearchSource],
        query: String,
        limit: Int,
        filter: PodcastEpisodeFilterSnapshot = .all
    ) -> [String] {
        guard limit > 0, !Task.isCancelled else { return [] }
        let latestVersions = sources.mapValues(\.version)
        if latestVersions != versions {
            var entries = index.entries.filter { latestVersions[$0.showID] == versions[$0.showID] }
            for (showID, source) in sources where latestVersions[showID] != versions[showID] {
                for episode in source.episodes {
                    guard !Task.isCancelled else { return [] }
                    entries.append(PodcastEpisodeSearchEntry(episode: episode, showTitle: source.version.title))
                    builtEntryCount += 1
                }
            }
            index = PodcastEpisodeSearchIndex(entries: entries)
            versions = latestVersions
        }
        return index.matchingEpisodeIDs(query: query, limit: limit, including: filter.includes)
    }

    func discardIndex() {
        versions.removeAll()
        index = PodcastEpisodeSearchIndex(entries: [])
    }
}

enum PodcastEpisodeFilterSnapshot: Equatable, Sendable {
    struct Played: Equatable, Sendable {
        let episodeIDs: Set<String>
        let shows: [String: Watermark]

        struct Watermark: Equatable, Sendable {
            let date: Date
            let reopenedIDs: Set<String>
        }

        func contains(_ entry: PodcastEpisodeSearchEntry) -> Bool {
            if episodeIDs.contains(entry.episodeID) { return true }
            guard let watermark = shows[entry.showID],
                  let publishedAt = entry.publishedAt,
                  publishedAt.timeIntervalSinceReferenceDate <= watermark.date.timeIntervalSinceReferenceDate else { return false }
            return !watermark.reopenedIDs.contains(entry.episodeID)
        }
    }

    case all
    case unplayed(Played)
    case inProgress(Played, positionIDs: Set<String>)
    case downloaded(Set<String>)

    @MainActor
    static func capture(
        filter: PodcastEpisodeFilter,
        shows: [PodcastShow],
        spokenWord: SpokenWordStore = .shared
    ) -> Self {
        switch filter {
        case .all:
            return .all
        case .downloaded:
            return .downloaded(Set(PodcastDownloadStore.shared.records.keys))
        case .unplayed:
            return .unplayed(playedSnapshot(shows, spokenWord: spokenWord))
        case .inProgress:
            let positionIDs = Set(spokenWord.positions.compactMap { id, stored in
                stored.position > 0 && PodcastIdentity.isEpisodeID(id) ? id : nil
            })
            return .inProgress(playedSnapshot(shows, spokenWord: spokenWord), positionIDs: positionIDs)
        }
    }

    @MainActor
    private static func playedSnapshot(_ shows: [PodcastShow], spokenWord: SpokenWordStore) -> Played {
        var watermarks: [String: Played.Watermark] = [:]
        for show in shows {
            if let playedThrough = show.playedThrough {
                watermarks[show.id] = Played.Watermark(date: playedThrough, reopenedIDs: show.reopenedEpisodeIDs)
            }
        }
        return Played(
            episodeIDs: Set(spokenWord.finishedAt.keys.filter(PodcastIdentity.isEpisodeID)),
            shows: watermarks
        )
    }

    func includes(_ entry: PodcastEpisodeSearchEntry) -> Bool {
        switch self {
        case .all: true
        case .downloaded(let ids): ids.contains(entry.episodeID)
        case .unplayed(let played): !played.contains(entry)
        case .inProgress(let played, let ids): ids.contains(entry.episodeID) && !played.contains(entry)
        }
    }
}

extension PodcastStore {
    func latestEpisodes(limit: Int, includeFinished: Bool = false) -> [PodcastEpisode] {
        latestEpisodes(limit: limit, filter: includeFinished ? .all : .unplayed)
    }

    func latestEpisodes(limit: Int, filter: PodcastEpisodeFilter) -> [PodcastEpisode] {
        PodcastEpisodeListPolicy.latest(episodesByShow: visibleEpisodesByShow, state: state(for:), filter: filter, limit: limit)
    }

    private var visibleEpisodesByShow: [String: [PodcastEpisode]] {
        guard !PodcastAvailabilityService.shared.policy.allowsCustomFeeds else { return episodesByShow }
        let visible = Set(shows.map(\.id))
        return episodesByShow.filter { visible.contains($0.key) }
    }

    func episodeSearchVersion(for show: PodcastShow) -> PodcastEpisodeSearchVersion {
        PodcastEpisodeSearchVersion(title: show.title, episodes: episodeSearchVersions[show.id])
    }

    func episodeSearchRequest(query: String, filter: PodcastEpisodeFilter = .all) -> PodcastEpisodeSearchRequest? {
        guard !PodcastEpisodeSearchPolicy.tokens(from: query).isEmpty else { return nil }
        let visibleShows = shows
        return PodcastEpisodeSearchRequest(
            query: query,
            shows: Dictionary(visibleShows.map { ($0.id, episodeSearchVersion(for: $0)) }, uniquingKeysWith: { first, _ in first }),
            filter: .capture(filter: filter, shows: visibleShows)
        )
    }

    func searchEpisodes(
        _ request: PodcastEpisodeSearchRequest,
        limit: Int,
        using engine: PodcastEpisodeSearchEngine
    ) async -> [PodcastEpisode] {
        var sources: [String: PodcastEpisodeSearchSource] = [:]
        for show in shows {
            let version = episodeSearchVersion(for: show)
            guard request.shows[show.id] == version, let episodes = episodesByShow[show.id] else { continue }
            sources[show.id] = PodcastEpisodeSearchSource(version: version, episodes: episodes)
        }
        let ids = await engine.matchingEpisodeIDs(sources: sources, query: request.query, limit: limit, filter: request.filter)
        guard !Task.isCancelled else { return [] }
        return ids.compactMap { episode(id: $0)?.episode }
    }
}
