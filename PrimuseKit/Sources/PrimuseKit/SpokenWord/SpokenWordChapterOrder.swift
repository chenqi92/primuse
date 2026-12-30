import Foundation

/// 一本书的章节怎么排(#573)。整批导入、编号只写在标题里的书,按曲目号排会乱,
/// 可以改按标题排,或者自己拖出顺序。
public enum SpokenWordChapterOrder: String, CaseIterable, Codable, Sendable {
    /// 书本来的顺序:碟号、曲目号,再按文件名(`SpokenWordBookGrouping`)。
    case standard
    /// 按章节标题,数字按大小比:「2」在「10」前面,「001 …」「002 …」照编号排。
    case title
    /// 自己拖出来的顺序;之后才加进来的章节按本来的顺序接在最后。
    case custom
}

/// 一本书在本机记住的章节顺序。
public struct SpokenWordChapterOrderSettings: Hashable, Sendable {
    public var order: SpokenWordChapterOrder
    /// `custom` 用的顺序(章节 id)。换成别的排法时留着,切回来不用重新拖。
    public var customOrder: [String]

    public init(order: SpokenWordChapterOrder = .standard, customOrder: [String] = []) {
        self.order = order
        self.customOrder = customOrder
    }

    public static let `default` = SpokenWordChapterOrderSettings()
}

extension SpokenWordChapterOrderSettings: Codable {
    private enum CodingKeys: String, CodingKey {
        case order, customOrder
    }

    /// 认不出的排法回到本来的顺序,不让一项读不懂把整份设置丢掉。
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        order = (try? container.decodeIfPresent(String.self, forKey: .order))
            .flatMap(SpokenWordChapterOrder.init(rawValue:)) ?? .standard
        customOrder = (try? container.decodeIfPresent([String].self, forKey: .customOrder)) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(order.rawValue, forKey: .order)
        if !customOrder.isEmpty {
            try container.encode(customOrder, forKey: .customOrder)
        }
    }
}

/// 把一本书按本来顺序排好的章节换成它自己的排法。分书(`SpokenWordBookGrouping`)排好章节后
/// 调这里,所以书架、详情页、播放队列、CarPlay、电视与 Siri 看到的是同一个顺序。
public enum SpokenWordChapterOrderPolicy {
    /// 部分章节尚未解析成可拖动的曲目，保留它们在整本书中的位置。
    public static func mergingDraft(_ draft: [String], visible: [String], all: [String]) -> [String]? {
        let movable = Set(visible)
        guard !draft.isEmpty, draft.count == visible.count, movable.count == visible.count,
              Set(draft) == movable, Set(all).count == all.count,
              all.filter({ movable.contains($0) }) == visible else { return nil }

        var result = all
        var next = draft.makeIterator()
        for index in all.indices where movable.contains(all[index]) {
            guard let id = next.next() else { return nil }
            result[index] = id
        }
        return result
    }

    public static func ordered(
        _ items: [SpokenWordBookItem],
        settings: SpokenWordChapterOrderSettings?
    ) -> [SpokenWordBookItem] {
        guard let settings, items.count > 1 else { return items }
        switch settings.order {
        case .standard:
            return items
        case .title:
            // 标题相同的保持本来的先后。
            return Array(items.enumerated()).sorted { lhs, rhs in
                let order = lhs.element.title.localizedStandardCompare(rhs.element.title)
                return order != .orderedSame ? order == .orderedAscending : lhs.offset < rhs.offset
            }.map(\.element)
        case .custom:
            guard !settings.customOrder.isEmpty else { return items }
            let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var placed = Set<String>()
            let saved = settings.customOrder.compactMap { id -> SpokenWordBookItem? in
                guard placed.insert(id).inserted else { return nil }
                return byID[id]
            }
            return saved + items.filter { !placed.contains($0.id) }
        }
    }
}

/// 各本书的章节顺序,按书 id(`SpokenWordBook.id`)。
///
/// 只记在本机(`UserDefaults`),和本地播客节目的单集排法一样不进 iCloud:书 id 由各台设备自己的
/// 曲库分组得出。分书在哪个线程都可能发生(目录读取、播放器、Siri),所以这一份放在锁后面,
/// 第一次读时从本机设置装进来,不必等 App 启动时先报。界面改它走 App 那边的
/// `SpokenWordChapterOrderStore`。
public enum SpokenWordBookChapterOrders {
    public typealias Table = [String: SpokenWordChapterOrderSettings]

    public static let storageKey = "primuse.spokenWord.chapterOrders.v1"

    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var table: Table?
    }

    private static let storage = Storage()

    /// 分书此刻用的那一份。
    public static var current: Table {
        storage.lock.withLock {
            if let table = storage.table { return table }
            let loaded = decode(UserDefaults.standard.data(forKey: storageKey))
            storage.table = loaded
            return loaded
        }
    }

    /// 换成 `table` 并存进本机设置;和原来一样时返回 false。默认排法的书不记。
    @discardableResult
    public static func replace(with table: Table) -> Bool {
        let kept = table.filter { $0.value != .default }
        return storage.lock.withLock {
            let defaults = UserDefaults.standard
            let previous = storage.table ?? decode(defaults.data(forKey: storageKey))
            storage.table = kept
            guard previous != kept else { return false }
            if let data = encoded(kept) {
                defaults.set(data, forKey: storageKey)
            } else {
                defaults.removeObject(forKey: storageKey)
            }
            return true
        }
    }

    /// 读不懂的整份当作没有。
    public static func decode(_ data: Data?) -> Table {
        guard let data, let table = try? JSONDecoder().decode(Table.self, from: data) else { return [:] }
        return table.filter { $0.value != .default }
    }

    /// 空的不存:返回 nil。
    public static func encoded(_ table: Table) -> Data? {
        let kept = table.filter { $0.value != .default }
        guard !kept.isEmpty else { return nil }
        return try? JSONEncoder().encode(kept)
    }
}
