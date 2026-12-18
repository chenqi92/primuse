import Foundation

/// 批量编辑「情绪」(#616)：情绪可以当自定义标签用，几个值用分号分开(和流派同一种写法)，
/// 智能歌单按其中任意一个都能匹配。批量编辑时在原有的值上加上、去掉，或者整串换掉。
public enum MoodTagEdit: String, CaseIterable, Identifiable, Sendable {
    case add
    case remove
    case replace

    public var id: String { rawValue }

    /// `entered` 是输入框里的内容，按分号拆成几个值。返回这首歌改完的情绪，一个值都不剩时为 nil。
    /// 加上已有的值、去掉没有的值时原样返回，不为改个空格或分号写一遍文件。
    public func applied(_ entered: String, to current: String?) -> String? {
        let existing = GenreTagValues.names(in: current)
        let typed = GenreTagValues.names(in: entered)
        let key = { (name: String) in LibraryGenreIndexBuilder.normalizedID(for: name) }
        let result: [String]
        switch self {
        case .replace:
            result = typed
        case .add:
            var seen = Set(existing.map(key))
            result = existing + typed.filter { seen.insert(key($0)).inserted }
        case .remove:
            let dropped = Set(typed.map(key))
            result = existing.filter { !dropped.contains(key($0)) }
        }
        if self != .replace, result == existing { return current }
        return result.isEmpty ? nil : result.joined(separator: "; ")
    }

    /// 选了「加上」「去掉」却没填值时什么也不改。
    public func changesNothing(_ entered: String) -> Bool {
        self != .replace && GenreTagValues.names(in: entered).isEmpty
    }
}
