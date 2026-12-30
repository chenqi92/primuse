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
        tokens.allSatisfy { primaryText.contains($0) || summaryText?.contains($0) == true }
    }
}

/// 跨节目与单节目单集搜索的纯值缓存索引：预先按发布时间降序排好，单次扫描即可给出上限内的命中单集 ID。
public struct PodcastEpisodeSearchIndex: Sendable, Equatable {
    public static let defaultSummaryLimit = 400

    public let entries: [PodcastEpisodeSearchEntry]

    public init(entries: [PodcastEpisodeSearchEntry]) {
        self.entries = entries.sorted { lhs, rhs in
            let left = lhs.publishedAt ?? .distantPast
            let right = rhs.publishedAt ?? .distantPast
            return left != right ? left > right : lhs.episodeID < rhs.episodeID
        }
    }

    public init(
        episodesByShow: [String: [PodcastEpisode]],
        showTitles: [String: String],
        summaryLimit: Int = Self.defaultSummaryLimit
    ) {
        self.init(entries: episodesByShow.flatMap { showID, episodes in
            episodes.map { PodcastEpisodeSearchEntry(episode: $0, showTitle: showTitles[showID], summaryLimit: summaryLimit) }
        })
    }

    /// Scan in release order, stopping once the requested number of eligible episodes is found.
    public func matchingEpisodeIDs(
        query: String,
        limit: Int,
        including predicate: (PodcastEpisodeSearchEntry) -> Bool = { _ in true }
    ) -> [String] {
        guard limit > 0 else { return [] }
        let tokens = PodcastEpisodeSearchPolicy.tokens(from: query)
        var results: [String] = []
        results.reserveCapacity(min(limit, entries.count))
        for entry in entries {
            if Task.isCancelled { return [] }
            guard predicate(entry), entry.matches(tokens: tokens) else { continue }
            results.append(entry.episodeID)
            if results.count >= limit { break }
        }
        return results
    }

    public func matchingEpisodeIDSet(inShowID showID: String, query: String) -> Set<String> {
        Set(matchingEpisodeIDs(query: query, limit: entries.count) { $0.showID == showID })
    }
}

/// A history search keeps listening order and only uses the episode and show labels.
public struct PodcastHistoryFilter: Sendable {
    private let words: [String]

    public init(_ query: String) {
        words = PodcastEpisodeSearchPolicy.tokens(from: query)
    }

    public var isActive: Bool { !words.isEmpty }

    public func matches(title: String, subtitle: String?, showTitle: String) -> Bool {
        guard isActive else { return true }
        let text = PodcastEpisodeSearchPolicy.normalized([title, subtitle ?? "", showTitle].joined(separator: " "))
        return words.allSatisfy { text.contains($0) }
    }

    public static func visibleSelection(_ selected: Set<String>, in visibleIDs: [String]) -> Set<String> {
        selected.intersection(visibleIDs)
    }
}
