import Foundation
import PrimuseKit

/// 播客单集跨节目与单节目搜索的后台索引引擎。
///
/// 避免在 SwiftUI `body` 与主线程上随每次按键逐集解析 HTML 节目说明：
/// 索引按节目增量维护（未变的节目与单集直接复用已剥离标签的摘要），
/// 视图在防抖后的异步任务中查询，拿到现成结果再渲染。
actor PodcastEpisodeSearchEngine {
    static let shared = PodcastEpisodeSearchEngine()

    private struct CachedShow {
        var showTitle: String?
        var episodes: [PodcastEpisode]
        var entries: [PodcastEpisodeSearchEntry]
        var entriesByID: [String: PodcastEpisodeSearchEntry]
    }

    private var subscribedShows: [String: CachedShow] = [:]
    private var subscribedIndex = PodcastEpisodeSearchIndex(entriesByShow: [:])
    private var subscribedEpisodesByID: [String: PodcastEpisode] = [:]

    private var previewShows: [String: CachedShow] = [:]
    private var previewOrder: [String] = []
    private static let maximumPreviewShows = 8

    /// 测试用：统计实际新构建（含 `plainSummary` 解析）的索引项数量，验证重复按键不会重跑 HTML 解析。
    private(set) var builtEntryCount = 0

    func searchAll(
        episodesByShow: [String: [PodcastEpisode]],
        showTitles: [String: String],
        query: String,
        limit: Int,
        filter: PodcastEpisodeFilterSnapshot? = nil
    ) -> [PodcastEpisode] {
        guard limit > 0 else { return [] }
        updateSubscribedCache(episodesByShow: episodesByShow, showTitles: showTitles)
        let episodesLookup = subscribedEpisodesByID
        let idPredicate: ((String) -> Bool)? = filter.map { snapshot in
            { id in
                guard let episode = episodesLookup[id] else { return false }
                return snapshot.includes(episode)
            }
        }
        let ids = subscribedIndex.matchingEpisodeIDs(query: query, limit: limit, including: idPredicate)
        return ids.compactMap { episodesLookup[$0] }
    }

    func matchingEpisodeIDs(
        showID: String,
        showTitle: String?,
        episodes: [PodcastEpisode],
        query: String
    ) -> Set<String> {
        let tokens = PodcastEpisodeSearchPolicy.tokens(from: query)
        if tokens.isEmpty {
            return Set(episodes.map(\.id))
        }
        let entries: [PodcastEpisodeSearchEntry]
        if let cached = subscribedShows[showID],
           cached.showTitle == showTitle,
           cached.episodes == episodes {
            entries = cached.entries
        } else {
            entries = cachedPreviewShowEntries(showID: showID, showTitle: showTitle, episodes: episodes)
        }
        var matches: Set<String> = []
        for entry in entries where entry.matches(tokens: tokens) {
            matches.insert(entry.episodeID)
        }
        return matches
    }

    private func updateSubscribedCache(
        episodesByShow: [String: [PodcastEpisode]],
        showTitles: [String: String]
    ) {
        var changed = subscribedShows.count != episodesByShow.count
        var nextShows: [String: CachedShow] = [:]
        nextShows.reserveCapacity(episodesByShow.count)

        for (showID, episodes) in episodesByShow {
            let title = showTitles[showID]
            if let existing = subscribedShows[showID],
               existing.showTitle == title,
               existing.episodes == episodes {
                nextShows[showID] = existing
            } else {
                changed = true
                nextShows[showID] = buildCachedShow(
                    previous: subscribedShows[showID],
                    showTitle: title,
                    episodes: episodes
                )
            }
        }

        guard changed else { return }
        subscribedShows = nextShows
        var entriesByShow: [String: [PodcastEpisodeSearchEntry]] = [:]
        entriesByShow.reserveCapacity(nextShows.count)
        var episodesByID: [String: PodcastEpisode] = [:]
        for (showID, cached) in nextShows {
            entriesByShow[showID] = cached.entries
            for episode in cached.episodes {
                episodesByID[episode.id] = episode
            }
        }
        subscribedIndex = PodcastEpisodeSearchIndex(entriesByShow: entriesByShow)
        subscribedEpisodesByID = episodesByID
    }

    private func cachedPreviewShowEntries(
        showID: String,
        showTitle: String?,
        episodes: [PodcastEpisode]
    ) -> [PodcastEpisodeSearchEntry] {
        if let existing = previewShows[showID],
           existing.showTitle == showTitle,
           existing.episodes == episodes {
            return existing.entries
        }
        let built = buildCachedShow(
            previous: previewShows[showID] ?? subscribedShows[showID],
            showTitle: showTitle,
            episodes: episodes
        )
        previewShows[showID] = built
        previewOrder.removeAll { $0 == showID }
        previewOrder.append(showID)
        while previewOrder.count > Self.maximumPreviewShows {
            let evicted = previewOrder.removeFirst()
            previewShows.removeValue(forKey: evicted)
        }
        return built.entries
    }

    private func buildCachedShow(
        previous: CachedShow?,
        showTitle: String?,
        episodes: [PodcastEpisode]
    ) -> CachedShow {
        let canReuseEntries = previous?.showTitle == showTitle
        let previousEpisodesByID: [String: PodcastEpisode] = canReuseEntries
            ? Dictionary(
                (previous?.episodes ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            : [:]
        var entries: [PodcastEpisodeSearchEntry] = []
        entries.reserveCapacity(episodes.count)
        var entriesByID: [String: PodcastEpisodeSearchEntry] = [:]
        entriesByID.reserveCapacity(episodes.count)

        for episode in episodes {
            if canReuseEntries,
               let oldEpisode = previousEpisodesByID[episode.id],
               oldEpisode == episode,
               let reused = previous?.entriesByID[episode.id] {
                entries.append(reused)
                entriesByID[episode.id] = reused
            } else {
                let entry = PodcastEpisodeSearchEntry(episode: episode, showTitle: showTitle)
                builtEntryCount += 1
                entries.append(entry)
                entriesByID[episode.id] = entry
            }
        }
        return CachedShow(
            showTitle: showTitle,
            episodes: episodes,
            entries: entries,
            entriesByID: entriesByID
        )
    }
}

/// 跨节目筛选单集状态的可跨并发域传递快照：供 `PodcastEpisodeFeedView` 在后台线程一次完成状态筛选与搜索。
struct PodcastEpisodeFilterSnapshot: Sendable {
    let filter: PodcastEpisodeFilter
    let finishedEpisodeIDs: Set<String>
    let inProgressEpisodeIDs: Set<String>
    let downloadedEpisodeIDs: Set<String>
    let playedThroughByShow: [String: Date]
    let reopenedByShow: [String: Set<String>]

    @MainActor
    static func capture(
        filter: PodcastEpisodeFilter,
        store: PodcastStore
    ) -> Self {
        let spokenWord = SpokenWordStore.shared
        let downloads = PodcastDownloadStore.shared
        var playedThrough: [String: Date] = [:]
        var reopened: [String: Set<String>] = [:]
        for show in store.shows {
            if let watermark = show.playedThrough {
                playedThrough[show.id] = watermark
            }
            if !show.reopenedEpisodeIDs.isEmpty {
                reopened[show.id] = show.reopenedEpisodeIDs
            }
        }
        let finishedIDs = Set(spokenWord.finishedAt.keys.filter(PodcastIdentity.isEpisodeID))
        let inProgressIDs = Set(spokenWord.positions.keys.filter(PodcastIdentity.isEpisodeID))
        let downloadedIDs = Set(downloads.records.keys)
        return Self(
            filter: filter,
            finishedEpisodeIDs: finishedIDs,
            inProgressEpisodeIDs: inProgressIDs,
            downloadedEpisodeIDs: downloadedIDs,
            playedThroughByShow: playedThrough,
            reopenedByShow: reopened
        )
    }

    func includes(_ episode: PodcastEpisode) -> Bool {
        if filter == .all { return true }
        let watermarkFinished: Bool = {
            guard let watermark = playedThroughByShow[episode.showID],
                  let published = episode.publishedAt,
                  published <= watermark else { return false }
            return !(reopenedByShow[episode.showID]?.contains(episode.id) ?? false)
        }()
        let isFinished = finishedEpisodeIDs.contains(episode.id) || watermarkFinished
        let state = PodcastEpisodeState(
            position: isFinished ? nil : (inProgressEpisodeIDs.contains(episode.id) ? 1 : nil),
            isFinished: isFinished,
            isDownloaded: downloadedEpisodeIDs.contains(episode.id)
        )
        return filter.includes(state)
    }
}

extension PodcastStore {
    /// 供后台搜索索引抓取当前可见节目的单集与标题快照。
    func searchableSnapshot() -> (episodesByShow: [String: [PodcastEpisode]], showTitles: [String: String]) {
        let visibleShows = shows
        var titles: [String: String] = [:]
        titles.reserveCapacity(visibleShows.count)
        var byShow: [String: [PodcastEpisode]] = [:]
        byShow.reserveCapacity(visibleShows.count)
        for show in visibleShows {
            titles[show.id] = show.title
            if let list = episodesByShow[show.id], !list.isEmpty {
                byShow[show.id] = list
            }
        }
        return (byShow, titles)
    }

    /// 供 `.task(id:)` 感知可见节目或单集列表变化的轻量签名。
    var searchCatalogSignature: Int {
        var hasher = Hasher()
        let visibleShows = shows
        hasher.combine(visibleShows.count)
        for show in visibleShows {
            hasher.combine(show.id)
            hasher.combine(show.title)
            let episodes = episodesByShow[show.id] ?? []
            hasher.combine(episodes.count)
            hasher.combine(episodes.first?.id)
            hasher.combine(episodes.last?.id)
        }
        return hasher.finalize()
    }
}
