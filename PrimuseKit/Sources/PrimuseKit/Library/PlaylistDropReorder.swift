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
        guard !moving.isEmpty, !moving.contains(target),
              moving.isSubset(of: Set(current)) else { return nil }
        let moved = current.filter { moving.contains($0) }
        var rest = current.filter { !moving.contains($0) }
        guard let targetIndex = rest.firstIndex(of: target) else { return nil }
        rest.insert(contentsOf: moved, at: after ? targetIndex + 1 : targetIndex)
        return rest == current ? nil : rest
    }
}
