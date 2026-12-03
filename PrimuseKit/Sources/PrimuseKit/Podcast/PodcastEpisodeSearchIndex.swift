import Foundation

/// 预折叠、去标签的单集搜索索引项：构造索引时一次性剥离 HTML 节目说明，
/// 按键搜索时只在已归一化的纯文本上做子串匹配，不再在主线程或 `body` 中反复解析 HTML。
public struct PodcastEpisodeSearchEntry: Sendable, Hashable {
    public let episodeID: String
    public let showID: String
    public let publishedAt: Date?
    public let primaryText: String
    public let summaryText: String?

    public init(
        episodeID: String,
        showID: String,
        publishedAt: Date?,
        primaryText: String,
        summaryText: String?
    ) {
        self.episodeID = episodeID
        self.showID = showID
        self.publishedAt = publishedAt
        self.primaryText = primaryText
        self.summaryText = summaryText
    }

    public init(
        episode: PodcastEpisode,
        showTitle: String?,
        summaryLimit: Int = PodcastEpisodeSearchIndex.defaultSummaryLimit
    ) {
        self.episodeID = episode.id
        self.showID = episode.showID
        self.publishedAt = episode.publishedAt
        let primaryRaw = [episode.title, episode.subtitle, showTitle]
            .compactMap { $0 }
            .joined(separator: " ")
        self.primaryText = PodcastEpisodeSearchPolicy.normalized(primaryRaw)
        if let summary = PodcastShowNotes.plainSummary(episode.showNotes, limit: summaryLimit) {
            self.summaryText = PodcastEpisodeSearchPolicy.normalized(summary)
        } else {
            self.summaryText = nil
        }
    }

    public func matches(tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return true }
        if tokens.allSatisfy({ primaryText.contains($0) }) { return true }
        guard let summaryText else { return false }
        let combined = primaryText + " " + summaryText
        return tokens.allSatisfy { combined.contains($0) }
    }
}

/// 跨节目与单节目单集搜索的纯值缓存索引：预先按发布时间降序排好，单次扫描即可给出上限内的命中单集 ID。
public struct PodcastEpisodeSearchIndex: Sendable, Equatable {
    public static let defaultSummaryLimit = 400

    public let entries: [PodcastEpisodeSearchEntry]
    public let entriesByShow: [String: [PodcastEpisodeSearchEntry]]

    public init(entriesByShow: [String: [PodcastEpisodeSearchEntry]]) {
        self.entriesByShow = entriesByShow
        var all: [PodcastEpisodeSearchEntry] = []
        all.reserveCapacity(entriesByShow.values.reduce(0) { $0 + $1.count })
        for list in entriesByShow.values {
            all.append(contentsOf: list)
        }
        all.sort { lhs, rhs in
            let l = lhs.publishedAt ?? .distantPast
            let r = rhs.publishedAt ?? .distantPast
            return l != r ? l > r : lhs.episodeID < rhs.episodeID
        }
        self.entries = all
    }

    public init(
        episodesByShow: [String: [PodcastEpisode]],
        showTitles: [String: String],
        summaryLimit: Int = Self.defaultSummaryLimit
    ) {
        var byShow: [String: [PodcastEpisodeSearchEntry]] = [:]
        byShow.reserveCapacity(episodesByShow.count)
        for (showID, episodes) in episodesByShow {
            let showTitle = showTitles[showID]
            byShow[showID] = episodes.map {
                PodcastEpisodeSearchEntry(episode: $0, showTitle: showTitle, summaryLimit: summaryLimit)
            }
        }
        self.init(entriesByShow: byShow)
    }

    /// 跨节目按时间从新到旧单遍匹配，命中满 `limit` 条即停。
    public func matchingEpisodeIDs(
        query: String,
        limit: Int,
        including predicate: ((String) -> Bool)? = nil
    ) -> [String] {
        guard limit > 0 else { return [] }
        let tokens = PodcastEpisodeSearchPolicy.tokens(from: query)
        var results: [String] = []
        results.reserveCapacity(min(limit, entries.count))
        for entry in entries {
            if let predicate, !predicate(entry.episodeID) { continue }
            guard entry.matches(tokens: tokens) else { continue }
            results.append(entry.episodeID)
            if results.count >= limit { break }
        }
        return results
    }

    /// 单档节目内命中的单集 ID 集合；关键词为空时返回该节目全部已索引单集 ID。
    public func matchingEpisodeIDSet(inShowID showID: String, query: String) -> Set<String> {
        guard let list = entriesByShow[showID] else { return [] }
        let tokens = PodcastEpisodeSearchPolicy.tokens(from: query)
        if tokens.isEmpty {
            return Set(list.map(\.episodeID))
        }
        var matches: Set<String> = []
        for entry in list where entry.matches(tokens: tokens) {
            matches.insert(entry.episodeID)
        }
        return matches
    }
}
