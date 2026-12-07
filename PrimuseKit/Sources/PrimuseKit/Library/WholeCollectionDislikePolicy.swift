import Foundation

/// 整张专辑、整个歌单播放(全部播放、随机、点其中一首)时跳过标了「不喜欢」的歌,和首页、资料库整库播放一致。
/// - 点的那一首照放:点了就是想听它;
/// - 整张都是不喜欢的照常放:按了播放不能没有声音;
/// - 「不喜欢的歌」那张系统歌单本身不跳,调用方传空集合。
public enum WholeCollectionDislikePolicy {
    public static func keeps(_ id: String, disliked: Set<String>, chosenID: String?) -> Bool {
        id == chosenID || !disliked.contains(id)
    }
}

public extension Array where Element == Song {
    func skippingDisliked(_ disliked: Set<String>, keeping chosenID: String? = nil) -> [Song] {
        guard !disliked.isEmpty else { return self }
        let kept = filter { WholeCollectionDislikePolicy.keeps($0.id, disliked: disliked, chosenID: chosenID) }
        return kept.isEmpty ? self : kept
    }
}

public extension Array where Element == String {
    func skippingDisliked(_ disliked: Set<String>, keeping chosenID: String? = nil) -> [String] {
        guard !disliked.isEmpty else { return self }
        let kept = filter { WholeCollectionDislikePolicy.keeps($0, disliked: disliked, chosenID: chosenID) }
        return kept.isEmpty ? self : kept
    }
}
