import Foundation

/// 在歌单里把几首拖到另一首的前面或后面之后的新先后(Mac 上直接拖动调先后,同 Spotify)。
///
/// 拖的几首按它们原来的先后挨在一起放下;放在被拖的歌自己身上、拖的歌有不在这张歌单里的、
/// 或者放下后先后没变时没有新先后(nil)。
public enum PlaylistDropReorder {
    public static func order(
        _ current: [String],
        moving: [String],
        onto target: String,
        after: Bool
    ) -> [String]? {
        let moving = Set(moving)
        guard !moving.isEmpty, !moving.contains(target) else { return nil }
        // 拖放只带标识，无法区分同一首的多个位置；不涉及的重复项仍按原顺序保留。
        var remaining = moving
        var moved: [String] = []
        var rest: [String] = []
        var targetIndex: Int?
        for id in current {
            if moving.contains(id) {
                guard remaining.remove(id) != nil else { return nil }
                moved.append(id)
            } else {
                if id == target {
                    guard targetIndex == nil else { return nil }
                    targetIndex = rest.count
                }
                rest.append(id)
            }
        }
        guard remaining.isEmpty, let targetIndex else { return nil }
        rest.insert(contentsOf: moved, at: after ? targetIndex + 1 : targetIndex)
        return rest == current ? nil : rest
    }
}
