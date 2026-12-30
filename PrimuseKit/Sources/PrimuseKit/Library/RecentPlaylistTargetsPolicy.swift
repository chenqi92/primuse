import Foundation

/// Persisted MRU list of recently used playlist targets in "Add to Playlist" sheets.
public enum RecentPlaylistTargetsPolicy {
    public static let storageKey = "primuse.playlists.recentTargets.v1"
    public static let maximumRecentCount = 12

    private struct StoredID: Decodable {
        let value: String?

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = try? container.decode(String.self)
        }
    }

    private static func unique(_ ids: some Sequence<String>, limit: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in ids {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            result.append(value)
            if result.count == limit { break }
        }
        return result
    }

    public static func decode(_ rawJSON: String) -> [String] {
        guard let decoded = try? JSONDecoder().decode([StoredID].self, from: Data(rawJSON.utf8)) else { return [] }
        return unique(decoded.lazy.compactMap(\.value), limit: maximumRecentCount)
    }

    public static func encode(_ ids: [String]) -> String {
        guard let data = try? JSONEncoder().encode(unique(ids, limit: maximumRecentCount)),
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
        return unique([trimmed] + existing, limit: maxCount)
    }

    public static func recentPlaylists<P>(
        from all: [P],
        recentIDs: [String],
        id: (P) -> String,
        limit: Int = 8
    ) -> [P] {
        guard !recentIDs.isEmpty, limit > 0 else { return [] }
        let wanted = unique(recentIDs, limit: recentIDs.count)
        guard !wanted.isEmpty else { return [] }
        var missing = Set(wanted)
        var lookup: [String: P] = [:]
        for item in all {
            let key = id(item)
            if missing.remove(key) != nil {
                lookup[key] = item
                if missing.isEmpty { break }
            }
        }
        return Array(wanted.lazy.compactMap { lookup[$0] }.prefix(limit))
    }
}
