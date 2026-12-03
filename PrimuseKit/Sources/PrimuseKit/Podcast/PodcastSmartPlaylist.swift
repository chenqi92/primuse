import Foundation

/// Custom podcast smart playlist rule definition supporting show scoping,
/// priority show pinning, playback status filter, duration cap, sort order,
/// and tombstone-based cross-device merge sync.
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
    public var priorityShowIDs: [String]
    public var filter: PodcastEpisodeFilter
    public var sort: SortOrder
    public var maxDurationMinutes: Int?
    public var sortOrderIndex: Int
    public var updatedAt: Date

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
        updatedAt: Date = Date()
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
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, symbol, showScopeMode, selectedShowIDs, priorityShowIDs
        case filter, sort, maxDurationMinutes, sortOrderIndex, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "list.bullet.rectangle"
        showScopeMode = try c.decodeIfPresent(ShowScopeMode.self, forKey: .showScopeMode) ?? .all
        selectedShowIDs = try c.decodeIfPresent([String].self, forKey: .selectedShowIDs) ?? []
        priorityShowIDs = try c.decodeIfPresent([String].self, forKey: .priorityShowIDs) ?? []
        filter = try c.decodeIfPresent(PodcastEpisodeFilter.self, forKey: .filter) ?? .unplayed
        sort = try c.decodeIfPresent(SortOrder.self, forKey: .sort) ?? .newestFirst
        maxDurationMinutes = (try c.decodeIfPresent(Int.self, forKey: .maxDurationMinutes)).flatMap { $0 > 0 ? $0 : nil }
        sortOrderIndex = try c.decodeIfPresent(Int.self, forKey: .sortOrderIndex) ?? 0
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
    }
}

public struct PodcastSmartPlaylistSummary: Equatable, Sendable {
    public static let empty = PodcastSmartPlaylistSummary()

    public var episodeIDs: [String]
    public var remainingSeconds: TimeInterval
    public var displayedRemainingMinutes: Int
    public var previewArtworkURLs: [URL]

    public var episodeCount: Int { episodeIDs.count }
    public var isEmpty: Bool { episodeIDs.isEmpty }

    public init(
        episodeIDs: [String] = [],
        remainingSeconds: TimeInterval = 0,
        displayedRemainingMinutes: Int? = nil,
        previewArtworkURLs: [URL] = []
    ) {
        self.episodeIDs = episodeIDs
        self.remainingSeconds = remainingSeconds
        self.displayedRemainingMinutes = displayedRemainingMinutes
            ?? PodcastSmartPlaylistPolicy.displayedRemainingMinutes(for: remainingSeconds)
        self.previewArtworkURLs = previewArtworkURLs
    }
}

public struct PodcastSmartPlaylistEvaluation: Equatable, Sendable {
    public var episodes: [PodcastEpisode]
    public var summary: PodcastSmartPlaylistSummary

    public init(episodes: [PodcastEpisode], summary: PodcastSmartPlaylistSummary) {
        self.episodes = episodes
        self.summary = summary
    }
}

public struct PodcastSmartPlaylistDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let tombstoneLifetime: TimeInterval = FavoriteCollectionSyncPolicy.tombstoneLifetime
    public static let stampStep: TimeInterval = 0.001
    public static let cloudByteBudget = 64 * 1024

    public var version: Int
    public var items: [PodcastSmartPlaylist]
    /// Compact deletion tombstones: deleted playlist ID mapped to deletion timestamp only.
    public var tombstones: [String: Date]

    public init(
        version: Int = currentVersion,
        items: [PodcastSmartPlaylist] = [],
        tombstones: [String: Date] = [:]
    ) {
        self.version = version
        self.items = items
        self.tombstones = tombstones
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case items
        case tombstones
    }

    private enum LegacyItemCodingKeys: String, CodingKey {
        case id
        case isDeleted
        case updatedAt
        case deletedAt
    }

    private enum DecodedItem: Decodable {
        case live(PodcastSmartPlaylist)
        case legacyTombstone(id: String, deletedAt: Date)

        init(from decoder: Decoder) throws {
            let meta = try decoder.container(keyedBy: LegacyItemCodingKeys.self)
            let deleted = try meta.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
            if deleted {
                let id = try meta.decode(String.self, forKey: .id)
                let deletedAt = try meta.decodeIfPresent(Date.self, forKey: .deletedAt)
                    ?? meta.decodeIfPresent(Date.self, forKey: .updatedAt)
                    ?? .distantPast
                self = .legacyTombstone(id: id, deletedAt: deletedAt)
            } else {
                self = .live(try PodcastSmartPlaylist(from: decoder))
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        var decodedTombstones = try c.decodeIfPresent([String: Date].self, forKey: .tombstones) ?? [:]
        let decodedItems = try c.decodeIfPresent([DecodedItem].self, forKey: .items) ?? []
        var liveByID: [String: PodcastSmartPlaylist] = [:]
        for entry in decodedItems {
            switch entry {
            case .live(let playlist):
                if let existing = liveByID[playlist.id] {
                    liveByID[playlist.id] = Self.newer(existing, playlist)
                } else {
                    liveByID[playlist.id] = playlist
                }
            case .legacyTombstone(let id, let deletedAt):
                if let existing = decodedTombstones[id] {
                    if deletedAt.timeIntervalSince1970 > existing.timeIntervalSince1970 {
                        decodedTombstones[id] = deletedAt
                    }
                } else {
                    decodedTombstones[id] = deletedAt
                }
            }
        }
        for (id, deletedAt) in decodedTombstones {
            if let live = liveByID[id] {
                if live.updatedAt.timeIntervalSince1970 > deletedAt.timeIntervalSince1970 {
                    decodedTombstones.removeValue(forKey: id)
                } else {
                    liveByID.removeValue(forKey: id)
                }
            }
        }
        items = liveByID.values.sorted { $0.id < $1.id }
        tombstones = decodedTombstones
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(items.sorted { $0.id < $1.id }, forKey: .items)
        if !tombstones.isEmpty {
            try c.encode(tombstones, forKey: .tombstones)
        }
    }

    public var activePlaylists: [PodcastSmartPlaylist] {
        items.sorted { lhs, rhs in
            if lhs.sortOrderIndex != rhs.sortOrderIndex { return lhs.sortOrderIndex < rhs.sortOrderIndex }
            let lt = lhs.updatedAt.timeIntervalSince1970
            let rt = rhs.updatedAt.timeIntervalSince1970
            if lt != rt { return lt < rt }
            return lhs.id < rhs.id
        }
    }

    public func latestStamp(for id: String) -> Date? {
        let liveStamp = items.first(where: { $0.id == id })?.updatedAt
        let tombstoneStamp = tombstones[id]
        switch (liveStamp, tombstoneStamp) {
        case let (l?, r?):
            return l.timeIntervalSince1970 >= r.timeIntervalSince1970 ? l : r
        case let (l?, nil):
            return l
        case let (nil, r?):
            return r
        case (nil, nil):
            return nil
        }
    }

    public static func nextStamp(after previous: Date?, now: Date) -> Date {
        guard let previous else { return now }
        let minimum = previous.timeIntervalSince1970 + stampStep
        return Date(timeIntervalSince1970: max(now.timeIntervalSince1970, minimum))
    }

    public func merged(with other: Self) -> Self {
        var liveByID: [String: PodcastSmartPlaylist] = Dictionary(
            items.map { ($0.id, $0) },
            uniquingKeysWith: { lhs, rhs in Self.newer(lhs, rhs) }
        )
        for incoming in other.items {
            if let existing = liveByID[incoming.id] {
                liveByID[incoming.id] = Self.newer(existing, incoming)
            } else {
                liveByID[incoming.id] = incoming
            }
        }

        var mergedTombstones = tombstones
        for (id, deletedAt) in other.tombstones {
            if let existing = mergedTombstones[id] {
                if deletedAt.timeIntervalSince1970 > existing.timeIntervalSince1970 {
                    mergedTombstones[id] = deletedAt
                }
            } else {
                mergedTombstones[id] = deletedAt
            }
        }

        for (id, deletedAt) in mergedTombstones {
            if let live = liveByID[id] {
                if live.updatedAt.timeIntervalSince1970 > deletedAt.timeIntervalSince1970 {
                    mergedTombstones.removeValue(forKey: id)
                } else {
                    liveByID.removeValue(forKey: id)
                }
            }
        }

        let sorted = liveByID.values.sorted { $0.id < $1.id }
        return Self(version: max(version, other.version), items: sorted, tombstones: mergedTombstones)
    }

    public func retained(now: Date) -> Self {
        let cutoff = now.timeIntervalSince1970 - Self.tombstoneLifetime
        let keptTombstones = tombstones.filter { $0.value.timeIntervalSince1970 >= cutoff }
        return Self(version: version, items: items.sorted { $0.id < $1.id }, tombstones: keptTombstones)
    }

    /// Returns a cloud-ready document and JSON payload within `byteBudget`, pruning expired
    /// tombstones first and then the oldest remaining tombstones if needed. Returns `nil` when
    /// live playlists alone exceed `byteBudget` so callers skip pushing instead of dropping playlists.
    public func fittingCloudBudget(
        _ byteBudget: Int = cloudByteBudget,
        now: Date
    ) -> (document: Self, encoded: String)? {
        guard byteBudget > 0 else { return nil }
        let base = retained(now: now)
        if let encoded = base.encoded(), encoded.utf8.count <= byteBudget {
            return (base, encoded)
        }
        guard !base.tombstones.isEmpty else { return nil }

        let withoutTombstones = Self(version: base.version, items: base.items, tombstones: [:])
        guard let minEncoded = withoutTombstones.encoded(), minEncoded.utf8.count <= byteBudget else {
            return nil
        }

        let orderedTombstones = base.tombstones.sorted { lhs, rhs in
            let lt = lhs.value.timeIntervalSince1970
            let rt = rhs.value.timeIntervalSince1970
            if lt != rt { return lt < rt }
            return lhs.key < rhs.key
        }

        var lo = 1
        var hi = orderedTombstones.count
        var best: (document: Self, encoded: String) = (withoutTombstones, minEncoded)

        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let kept = Dictionary(uniqueKeysWithValues: orderedTombstones.dropFirst(mid).map { ($0.key, $0.value) })
            let candidate = Self(version: base.version, items: base.items, tombstones: kept)
            if let encoded = candidate.encoded(), encoded.utf8.count <= byteBudget {
                best = (candidate, encoded)
                hi = mid - 1
            } else {
                lo = mid + 1
            }
        }
        return best
    }

    /// Cloud payload to push over `remote`; `nil` if the cloud already holds the same retained
    /// document or if live playlists exceed `byteBudget`.
    public func cloudUpload(
        over remote: Self?,
        now: Date,
        byteBudget: Int = cloudByteBudget
    ) -> (document: Self, encoded: String)? {
        guard let upload = fittingCloudBudget(byteBudget, now: now) else { return nil }
        if let remote, remote.fittingCloudBudget(byteBudget, now: now)?.document == upload.document {
            return nil
        }
        return upload
    }

    static func newer(_ lhs: PodcastSmartPlaylist, _ rhs: PodcastSmartPlaylist) -> PodcastSmartPlaylist {
        let lt = lhs.updatedAt.timeIntervalSince1970
        let rt = rhs.updatedAt.timeIntervalSince1970
        if lt != rt { return lt > rt ? lhs : rhs }
        if lhs == rhs { return lhs }
        if lhs.name != rhs.name { return lhs.name < rhs.name ? lhs : rhs }
        if lhs.symbol != rhs.symbol { return lhs.symbol < rhs.symbol ? lhs : rhs }
        if lhs.showScopeMode != rhs.showScopeMode {
            return lhs.showScopeMode.rawValue < rhs.showScopeMode.rawValue ? lhs : rhs
        }
        if lhs.selectedShowIDs != rhs.selectedShowIDs {
            return lhs.selectedShowIDs.lexicographicallyPrecedes(rhs.selectedShowIDs) ? lhs : rhs
        }
        if lhs.priorityShowIDs != rhs.priorityShowIDs {
            return lhs.priorityShowIDs.lexicographicallyPrecedes(rhs.priorityShowIDs) ? lhs : rhs
        }
        if lhs.filter != rhs.filter {
            return lhs.filter.rawValue < rhs.filter.rawValue ? lhs : rhs
        }
        if lhs.sort != rhs.sort {
            return lhs.sort.rawValue < rhs.sort.rawValue ? lhs : rhs
        }
        let lMax = lhs.maxDurationMinutes ?? -1
        let rMax = rhs.maxDurationMinutes ?? -1
        if lMax != rMax { return lMax < rMax ? lhs : rhs }
        if lhs.sortOrderIndex != rhs.sortOrderIndex { return lhs.sortOrderIndex < rhs.sortOrderIndex ? lhs : rhs }
        return lhs.id <= rhs.id ? lhs : rhs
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
    public static let previewArtworkLimit = 4

    public static func displayedRemainingMinutes(for seconds: TimeInterval) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return max(1, Int((seconds / 60).rounded()))
    }

    public static func stateLookup(
        showsByID: [String: PodcastShow],
        finishedIDs: Set<String>,
        positions: [String: TimeInterval],
        downloadedIDs: Set<String>
    ) -> (PodcastEpisode) -> PodcastEpisodeState {
        { episode in
            let finished = finishedIDs.contains(episode.id) || (showsByID[episode.showID]?.isMarkedPlayed(episode) ?? false)
            return PodcastEpisodeState(
                position: finished ? nil : positions[episode.id],
                isFinished: finished,
                isDownloaded: downloadedIDs.contains(episode.id)
            )
        }
    }

    public static func evaluate(
        playlist: PodcastSmartPlaylist,
        from episodes: [PodcastEpisode],
        showsByID: [String: PodcastShow],
        state: (PodcastEpisode) -> PodcastEpisodeState,
        limit: Int = defaultEpisodeLimit
    ) -> PodcastSmartPlaylistEvaluation {
        let resolved = self.episodes(for: playlist, from: episodes, state: state, limit: limit)
        let remaining = totalRemainingSeconds(for: resolved, state: state)
        var artworkURLs: [URL] = []
        var seenURLs = Set<URL>()
        for episode in resolved {
            if let url = episode.artworkURL ?? showsByID[episode.showID]?.artworkURL,
               seenURLs.insert(url).inserted {
                artworkURLs.append(url)
                if artworkURLs.count >= previewArtworkLimit { break }
            }
        }
        let summary = PodcastSmartPlaylistSummary(
            episodeIDs: resolved.map(\.id),
            remainingSeconds: remaining,
            displayedRemainingMinutes: displayedRemainingMinutes(for: remaining),
            previewArtworkURLs: artworkURLs
        )
        return PodcastSmartPlaylistEvaluation(episodes: resolved, summary: summary)
    }

    public static func summaryUpdatingRemaining(
        for existing: PodcastSmartPlaylistSummary,
        episodes: [PodcastEpisode],
        state: (PodcastEpisode) -> PodcastEpisodeState
    ) -> PodcastSmartPlaylistSummary {
        let remaining = totalRemainingSeconds(for: episodes, state: state)
        return PodcastSmartPlaylistSummary(
            episodeIDs: existing.episodeIDs,
            remainingSeconds: remaining,
            displayedRemainingMinutes: displayedRemainingMinutes(for: remaining),
            previewArtworkURLs: existing.previewArtworkURLs
        )
    }

    public static func carPlaySectionCounts(
        inProgressCount: Int,
        smartPlaylistCount: Int,
        totalBudget: Int,
        inProgressLimit: Int = 6
    ) -> (continueListening: Int, smartPlaylists: Int, remaining: Int) {
        let clampedBudget = max(0, totalBudget)
        let continueCount = min(max(0, inProgressCount), max(0, inProgressLimit), clampedBudget)
        let afterContinue = clampedBudget - continueCount
        let smartCount = min(max(0, smartPlaylistCount), afterContinue)
        return (continueCount, smartCount, afterContinue - smartCount)
    }

    public static func episodes(
        for playlist: PodcastSmartPlaylist,
        from episodes: [PodcastEpisode],
        state: (PodcastEpisode) -> PodcastEpisodeState,
        limit: Int = defaultEpisodeLimit
    ) -> [PodcastEpisode] {
        guard limit > 0 else { return [] }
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
        let ld = (lhs.publishedAt ?? lhs.firstSeenAt).timeIntervalSinceReferenceDate
        let rd = (rhs.publishedAt ?? rhs.firstSeenAt).timeIntervalSinceReferenceDate
        switch sort {
        case .newestFirst:
            if ld != rd { return ld > rd }
            return lhs.id < rhs.id
        case .oldestFirst:
            if ld != rd { return ld < rd }
            return lhs.id < rhs.id
        case .shortestFirst:
            let lDur = effectiveDuration(of: lhs) ?? .greatestFiniteMagnitude
            let rDur = effectiveDuration(of: rhs) ?? .greatestFiniteMagnitude
            if lDur != rDur { return lDur < rDur }
            if ld != rd { return ld > rd }
            return lhs.id < rhs.id
        case .longestFirst:
            let lDur = effectiveDuration(of: lhs) ?? -1
            let rDur = effectiveDuration(of: rhs) ?? -1
            if lDur != rDur { return lDur > rDur }
            if ld != rd { return ld > rd }
            return lhs.id < rhs.id
        }
    }
}
