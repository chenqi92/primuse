import Foundation

/// 电视搜索页还没输入时右边的建议:最近听过的艺人,按最后一次听的先后排、不重复
/// (比较时去掉首尾空白、不分大小写),空名字跳过。以前取曲库里按名字排在最前的几个艺人,
/// 多半是标点开头的名字,而且每次都要在主线程上把全部艺人按本地化规则排一遍。
public enum RecentArtistSuggestions {
    public static let defaultLimit = 5

    /// `artistNames`:播放记录里的艺人名,新的在前。
    public static func names<S: Sequence>(from artistNames: S, limit: Int = defaultLimit) -> [String]
    where S.Element == String {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for raw in artistNames {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            result.append(name)
            if result.count >= limit { break }
        }
        return result
    }
}
