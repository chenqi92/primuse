import Foundation

extension MusicLibrary {
    struct ArtistDisplayNameCacheKey: Hashable {
        let rawName: String?
        let sourceNames: [String]?
    }

    /// 字典值要能装下 `nil`(字段为空时显示名就是 nil),裸 `String?` 当值会让赋 nil
    /// 变成删键,下次照样重算。
    struct ArtistDisplayNameCacheEntry {
        let value: String?
    }
}
