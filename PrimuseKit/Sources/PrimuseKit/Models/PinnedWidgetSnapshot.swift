import Foundation

/// 「收藏」小组件的内容：资料库「收藏」里排在前面的几项，按收藏顺序。App 写进 App Group，
/// 小组件只读。
public struct PinnedWidgetSnapshot: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case album
        case artist
        case playlist
        /// 「我喜欢」：小组件自己画心形封面，不写封面文件。
        case likedSongs
        case book
    }

    public struct Item: Codable, Sendable, Hashable, Identifiable {
        /// `QuickAccessPinReference.id`，同一项在每次发布里不变。
        public var id: String
        public var kind: Kind
        /// 专辑、艺人、歌单或有声书自己的 id，点开时按它找。
        public var itemID: String
        public var title: String
        /// App Group 容器里的方形封面文件；没有时小组件画占位图。
        public var coverImageName: String?

        public init(id: String, kind: Kind, itemID: String, title: String, coverImageName: String? = nil) {
            self.id = id
            self.kind = kind
            self.itemID = itemID
            self.title = title
            self.coverImageName = coverImageName
        }

        /// 点这一项打开的地方：有声书打开有声书页，其余打开各自的详情页。
        public var url: URL? {
            kind == .book
                ? ListeningSpaceLink.url(for: .spokenWord)
                : PinnedWidgetLink.url(kind: kind, itemID: itemID)
        }
    }

    public var items: [Item]
    public var updatedAt: Date

    public init(items: [Item], updatedAt: Date = Date()) {
        self.items = items
        self.updatedAt = updatedAt
    }

    public static func load() -> PinnedWidgetSnapshot? {
        WidgetSharedStore.load(PinnedWidgetSnapshot.self, key: PrimuseConstants.pinnedWidgetSnapshotKey)
    }

    public func save() {
        WidgetSharedStore.save(self, key: PrimuseConstants.pinnedWidgetSnapshotKey)
    }

    public static func clear() {
        WidgetSharedStore.defaults?.removeObject(forKey: PrimuseConstants.pinnedWidgetSnapshotKey)
    }
}

public enum PinnedWidgetPolicy {
    public static let widgetKind = "PinnedFavoritesWidget"
    /// 大号一屏摆得下的项数（两行、每行三项）；中号取前三项，小号取前四项。
    public static let itemLimit = 6
    /// 收藏封面在共享容器里都以它开头，清理共享封面时据此找到它们。
    public static let coverFilePrefix = "widget_pin_"

    /// 一项封面的文件名：稳定、可作文件名。收藏的 id 里有专辑名、路径，二者都不是。
    public static func coverFileName(forPinID pinID: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in pinID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return coverFilePrefix + String(hash, radix: 16) + ".jpg"
    }
}

/// 「收藏」小组件点开 App 的链接：`primuse://favorites` 打开「收藏」页，
/// `primuse://favorites/<类型>?id=<id>` 打开那一项。
public enum PinnedWidgetLink {
    public static let host = "favorites"

    public enum Target: Equatable, Sendable {
        case favorites
        case item(PinnedWidgetSnapshot.Kind, String)
    }

    public static var favoritesURL: URL? {
        URL(string: "\(ListeningSpaceLink.scheme)://\(host)")
    }

    public static func url(kind: PinnedWidgetSnapshot.Kind, itemID: String) -> URL? {
        var components = URLComponents()
        components.scheme = ListeningSpaceLink.scheme
        components.host = host
        components.path = "/" + kind.rawValue
        components.queryItems = [URLQueryItem(name: "id", value: itemID)]
        return components.url
    }

    /// 不是这种链接时为 nil；认不出的类型或缺了 id 时退回「收藏」页。
    public static func target(from url: URL) -> Target? {
        guard url.scheme?.lowercased() == ListeningSpaceLink.scheme,
              url.host?.lowercased() == host else { return nil }
        guard let name = url.pathComponents.first(where: { $0 != "/" }) else { return .favorites }
        guard let kind = PinnedWidgetSnapshot.Kind(rawValue: name),
              let itemID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "id" })?.value,
              !itemID.isEmpty else { return .favorites }
        return .item(kind, itemID)
    }
}
