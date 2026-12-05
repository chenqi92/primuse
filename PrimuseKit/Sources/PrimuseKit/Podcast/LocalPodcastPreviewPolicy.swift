import Foundation

/// 资料库入口上「播客」那一行的本机单集小封面。
public enum LocalPodcastPreviewPolicy {
    public static let limit = 3

    /// 按库内顺序,每档节目只取它最先出现的那一集,至多 `limit` 集;没有节目归属的不算。
    public static func previewIDs(
        _ orderedIDs: some Sequence<String>,
        showID: (String) -> String?,
        limit: Int = LocalPodcastPreviewPolicy.limit
    ) -> [String] {
        guard limit > 0 else { return [] }
        var seenShows = Set<String>()
        var previewIDs: [String] = []
        previewIDs.reserveCapacity(limit)
        for id in orderedIDs {
            guard let show = showID(id), seenShows.insert(show).inserted else { continue }
            previewIDs.append(id)
            if previewIDs.count >= limit { break }
        }
        return previewIDs
    }
}
