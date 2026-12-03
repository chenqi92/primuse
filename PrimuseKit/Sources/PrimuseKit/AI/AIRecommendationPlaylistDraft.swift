import Foundation

/// 智能推荐的一组(资料库「智能推荐」页眼前的场景或选歌方向、首页「为你推荐」)存成歌单、或加进已有歌单时,
/// 歌单叫什么、放哪些歌。推荐生成一次要等一阵、换个场景就没了,存下来就不浪费。
public enum AIRecommendationPlaylistDraft {
    /// 建议的歌单名:这一组的标题(场景名、选歌方向名);标题是空白时用后备名。用户在弹框里还能改。
    public static func suggestedName(groupTitle: String, fallback: String) -> String {
        let title = groupTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? fallback.trimmingCharacters(in: .whitespacesAndNewlines) : title
    }

    /// 用户填好的名字:去掉首尾空白;空的不能存。
    public static func playlistName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 要放进歌单的歌:按推荐的先后,去掉重复的;只留曲库里有的。曲库外的歌(例如 Apple Music 目录里、还没加进
    /// 资料库的)和其它「加入歌单」入口一样不能直接进本地歌单,算在 `skipped` 里。
    public static func memberIDs(_ ids: [String], isInLibrary: (String) -> Bool) -> (ids: [String], skipped: Int) {
        var seen = Set<String>()
        var kept: [String] = []
        var skipped = 0
        for id in ids where seen.insert(id).inserted {
            if isInLibrary(id) {
                kept.append(id)
            } else {
                skipped += 1
            }
        }
        return (kept, skipped)
    }
}
