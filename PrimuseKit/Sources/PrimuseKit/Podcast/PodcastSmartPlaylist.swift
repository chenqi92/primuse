import Foundation

/// 参考 Overcast Smart Playlists 的播客智能列表定义：
/// 支持按节目范围（全部 / 仅包含 / 排除）、置顶优先节目顺序、收听状态筛选、
/// 时长上限以及最新/最旧/最短/最长排序自动编排单集队列，并以墓碑标记支持跨设备无冲突合并。
public struct PodcastSmartPlaylist: Identifiable, Codable, Equatable, Hashable, Sendable {
    public enum ShowScopeMode: String, Codable, CaseIterable, Sendable {
        case all
        case include
        case exclude
    }

    public enum SortOrder: String, Codable, CaseIterable, Sendable {
        case newestFirst
        case oldestFirst
        case shortestFirst
        case longestFirst
    }

    public static let symbolChoices: [String] = [
        "list.bullet.rectangle",
        "sun.max",
        "car",
        "sparkles",
        "bolt",
        "headphones",
        "clock",
        "newspaper",
        "flame",
        "moon.stars",
    ]

    public static let maxDurationChoices: [Int?] = [nil, 15, 30, 45, 60]

    public var id: String
    public var name: String
    public var symbol: String
    public var showScopeMode: ShowScopeMode
    public var selectedShowIDs: [String]
    /// 按置顶优先级排列的节目 ID（排在前面的节目在列表中始终优先出现）。
    public var priorityShowIDs: [String]
    public var filter: PodcastEpisodeFilter
    public var sort: SortOrder
    /// 可选单集时长上限（分钟）；例如通勤列表设为 30 分钟。
    public var maxDurationMinutes: Int?
    public var sortOrderIndex: Int
    public var updatedAt: Date
    public var isDeleted: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        symbol: String = "list.bullet.rectangle",
        showScopeMode: ShowScopeMode = .all,
        selectedShowIDs: [String] = [],
        priorityShowIDs: [String] = [],
        filter: PodcastEpisodeFilter = .unplayed,
        sort: SortOrder = .newestFirst,
        maxDurationMinutes: Int? = nil,
        sortOrderIndex: Int = 0,
        updatedAt: Date = Date(),
        isDeleted: Bool = false
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.showScopeMode = showScopeMode
        self.selectedShowIDs = selectedShowIDs
        self.priorityShowIDs = priorityShowIDs
        self.filter = filter
        self.sort = sort
        self.maxDurationMinutes = maxDurationMinutes.flatMap { $0 > 0 ? $0 : nil }
        self.sortOrderIndex = sortOrderIndex
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
    }
}

/// 带墓碑时间戳的智能列表文档，用于本地存档与 CloudKVS 双向无冲突合并。
public struct PodcastSmartPlaylistDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var items: [PodcastSmartPlaylist]

    public init(version: Int = currentVersion, items: [PodcastSmartPlaylist] = []) {
        self.version = version
        self.items = items
    }

    public var activePlaylists: [PodcastSmartPlaylist] {
        items
            .filter { !$0.isDeleted }
            .sorted { lhs, rhs in
                if lhs.sortOrderIndex != rhs.sortOrderIndex { return lhs.sortOrderIndex < rhs.sortOrderIndex }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
                return lhs.id < rhs.id
            }
    }

    /// 逐项按 `updatedAt` 最后写入获胜合并，保留已删除墓碑以免跨设备复活。
    public func merged(with other: Self) -> Self {
        var byID: [String: PodcastSmartPlaylist] = Dictionary(
            items.map { ($0.id, $0) },
            uniquingKeysWith: { lhs, rhs in Self.newer(lhs, rhs) }
        )
        for incoming in other.items {
            if let existing = byID[incoming.id] {
                byID[incoming.id] = Self.newer(existing, incoming)
            } else {
                byID[incoming.id] = incoming
            }
        }
        let sorted = byID.values.sorted { $0.id < $1.id }
        return Self(version: max(version, other.version), items: sorted)
    }

    private static func newer(_ lhs: PodcastSmartPlaylist, _ rhs: PodcastSmartPlaylist) -> PodcastSmartPlaylist {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt ? lhs : rhs
        }
        if lhs.isDeleted != rhs.isDeleted {
            return lhs.isDeleted ? lhs : rhs
        }
        return lhs
    }

    public func encoded() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(_ raw: String?) -> Self? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(Self.self, from: data)
    }
}

public enum PodcastSmartPlaylistPolicy {
    public static let defaultEpisodeLimit = 200

    /// 按智能列表规则筛选并排序单集：优先节目按指定顺序置顶，其余节目按列表排序规则排列。
    public static func episodes(
        for playlist: PodcastSmartPlaylist,
        from episodes: [PodcastEpisode],
        state: (PodcastEpisode) -> PodcastEpisodeState,
        limit: Int = defaultEpisodeLimit
    ) -> [PodcastEpisode] {
        guard !playlist.isDeleted, limit > 0 else { return [] }
        let selectedSet = Set(playlist.selectedShowIDs)
        let maxSeconds = playlist.maxDurationMinutes.map { TimeInterval($0 * 60) }

        let matched = episodes.filter { episode in
            switch playlist.showScopeMode {
            case .all:
                break
            case .include:
                guard selectedSet.contains(episode.showID) else { return false }
            case .exclude:
                guard !selectedSet.contains(episode.showID) else { return false }
            }

            let episodeState = state(episode)
            guard playlist.filter.includes(episodeState) else { return false }

            if let maxSeconds {
                guard let total = effectiveDuration(of: episode), total > 0, total <= maxSeconds else { return false }
            }
            return true
        }

        var priorityRank: [String: Int] = [:]
        for (index, showID) in playlist.priorityShowIDs.enumerated() where priorityRank[showID] == nil {
            priorityRank[showID] = index
        }

        let sorted = matched.sorted { lhs, rhs in
            let leftRank = priorityRank[lhs.showID] ?? Int.max
            let rightRank = priorityRank[rhs.showID] ?? Int.max
            if leftRank != rightRank { return leftRank < rightRank }
            return compare(lhs, rhs, by: playlist.sort)
        }
        return Array(sorted.prefix(limit))
    }

    public static func totalRemainingSeconds(
        for episodes: [PodcastEpisode],
        state: (PodcastEpisode) -> PodcastEpisodeState
    ) -> TimeInterval {
        episodes.reduce(0) { sum, episode in
            let epState = state(episode)
            if epState.isFinished { return sum }
            guard let total = effectiveDuration(of: episode), total > 0 else { return sum }
            let remaining = max(0, total - max(0, epState.position ?? 0))
            return sum + remaining
        }
    }

    private static func effectiveDuration(of episode: PodcastEpisode) -> TimeInterval? {
        if let listed = episode.duration, listed.isFinite, listed > 0 { return listed }
        return nil
    }

    private static func compare(
        _ lhs: PodcastEpisode,
        _ rhs: PodcastEpisode,
        by sort: PodcastSmartPlaylist.SortOrder
    ) -> Bool {
        switch sort {
        case .newestFirst:
            let ld = lhs.publishedAt ?? lhs.firstSeenAt
            let rd = rhs.publishedAt ?? rhs.firstSeenAt
            if ld != rd { return ld > rd }
            return lhs.id < rhs.id
        case .oldestFirst:
            let ld = lhs.publishedAt ?? lhs.firstSeenAt
            let rd = rhs.publishedAt ?? rhs.firstSeenAt
            if ld != rd { return ld < rd }
            return lhs.id < rhs.id
        case .shortestFirst:
            let ld = effectiveDuration(of: lhs) ?? .greatestFiniteMagnitude
            let rd = effectiveDuration(of: rhs) ?? .greatestFiniteMagnitude
            if ld != rd { return ld < rd }
            return (lhs.publishedAt ?? lhs.firstSeenAt) > (rhs.publishedAt ?? rhs.firstSeenAt)
        case .longestFirst:
            let ld = effectiveDuration(of: lhs) ?? -1
            let rd = effectiveDuration(of: rhs) ?? -1
            if ld != rd { return ld > rd }
            return (lhs.publishedAt ?? lhs.firstSeenAt) > (rhs.publishedAt ?? rhs.firstSeenAt)
        }
    }
}
