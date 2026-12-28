import Foundation

/// Persisted MRU list of recently used playlist targets in "Add to Playlist" sheets.
public enum RecentPlaylistTargetsPolicy {
    public static let storageKey = "primuse.playlists.recentTargets.v1"
    public static let maximumRecentCount = 12

    public static func decode(_ rawJSON: String) -> [String] {
        guard let data = rawJSON.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        var seen: Set<String> = []
        return decoded.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func encode(_ ids: [String]) -> String {
        guard let data = try? JSONEncoder().encode(ids),
              let text = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return text
    }

    public static func record(
        playlistID: String,
        into existing: [String],
        maxCount: Int = maximumRecentCount
    ) -> [String] {
        let trimmed = playlistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxCount > 0 else { return existing }
        var next = existing.filter { !$0.isEmpty && $0 != trimmed }
        next.insert(trimmed, at: 0)
        if next.count > maxCount {
            next.removeLast(next.count - maxCount)
        }
        return next
    }

    public static func recentPlaylists<P>(
        from all: [P],
        recentIDs: [String],
        id: (P) -> String,
        limit: Int = 8
    ) -> [P] {
        guard !recentIDs.isEmpty, limit > 0 else { return [] }
        var lookup: [String: P] = [:]
        for item in all {
            let key = id(item)
            if lookup[key] == nil {
                lookup[key] = item
            }
        }
        var result: [P] = []
        result.reserveCapacity(min(limit, recentIDs.count))
        for recentID in recentIDs {
            if let matched = lookup[recentID] {
                result.append(matched)
                if result.count == limit { break }
            }
        }
        return result
    }
}
