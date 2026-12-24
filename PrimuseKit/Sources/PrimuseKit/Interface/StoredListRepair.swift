import Foundation

/// 界面设置里存下来的一个列表：读不出来的那几项跳过，其余照用。
///
/// 这些设置经 iCloud 在新旧版本之间来回。更新的版本加的种类、写坏的一项要是让整份设置解不出来，
/// 界面就退回默认，下一次改动再把空的写回去，用户排好的顺序和方案全没了。
public struct ReadableList<Element: Decodable>: Decodable {
    public let elements: [Element]

    private struct Slot: Decodable {
        let element: Element?

        init(from decoder: Decoder) throws {
            element = try? Element(from: decoder)
        }
    }

    public init(from decoder: Decoder) throws {
        elements = try decoder.singleValueContainer().decode([Slot].self).compactMap(\.element)
    }
}

/// 存档里列表项的编号。
///
/// 编号决定一块区块、一张卡片是不是「同一个」：界面按它复用视图，改设置按它找到那一块。
/// 同一份存档每次读出来必须一样，所以缺了编号的不能现生成随机的：编辑页每次重画都重新读存档，
/// 那样每读一次整页就全部重建，改动也对不上任何一块。重复的编号会让列表把两项当成一项。
public enum StoredItemIdentity {
    /// 编号重复的，第一项不动，后面的依次改成「原编号#2」「原编号#3」。先后不变，结果只跟输入有关。
    public static func distinct<Item>(_ items: [Item], by id: WritableKeyPath<Item, String>) -> [Item] {
        var taken = Set(items.map { $0[keyPath: id] })
        guard taken.count < items.count else { return items }
        var seen = Set<String>()
        return items.map { item in
            let original = item[keyPath: id]
            guard !seen.insert(original).inserted else { return item }
            var copy = 2
            while !taken.insert("\(original)#\(copy)").inserted { copy += 1 }
            var renamed = item
            renamed[keyPath: id] = "\(original)#\(copy)"
            return renamed
        }
    }
}

extension KeyedDecodingContainer {
    /// 存下来的编号；缺了、不是文字或是空的给 nil。
    func storedID(forKey key: Key) -> String? {
        guard let id = try? decode(String.self, forKey: key), !id.isEmpty else { return nil }
        return id
    }
}
