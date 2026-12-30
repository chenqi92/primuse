import Foundation

/// 首页「我的歌单」那一块放哪些歌单、叫什么标题(MSG-202)。
///
/// 没设过时放全部歌单,先后跟着歌单页、条数在首页编辑里调。换成「选中的歌单」之后只放选中的,按用户拖出来的先后;
/// 换回全部时选中的仍记着。
///
/// 记的是 `PlaylistGrouping.reference`(`playlist:<id>` / `smart:<id>`)。这台设备上此刻列不出来的 —— 藏起来了、删掉了、
/// 音乐源停用了、别的设备选的还没同步过来 —— 只是不放,不从选择里清掉:这一份随 iCloud 同步,歌单没装齐的设备替用户清一遍,
/// 别的设备选好的就没了。要不要清由用户在挑选页里定。
public struct HomePlaylistSelection: Equatable, Sendable {
    public enum Scope: String, CaseIterable, Sendable {
        case all
        case chosen

        public var titleKey: String { "home_playlists_scope_" + rawValue }
    }

    /// 两个键都不带点号:带点号的键会让 `@AppStorage` 去听整个 UserDefaults 的变更通知(#344)。
    public static let storageKey = "homePlaylistSelection"
    /// 标题单独存一个键:一台设备改标题、另一台换歌单,同步时各算各的,两边改的都留得住。
    public static let titleStorageKey = "homePlaylistTitle"
    public static let preferenceKeys = [storageKey, titleStorageKey]
    public static let maximumTitleLength = 40

    public var scope: Scope
    /// 选中的,按首页上的先后,不重复。
    public private(set) var references: [String]

    public init(scope: Scope = .all, references: [String] = []) {
        self.scope = scope
        self.references = []
        add(references)
    }

    // MARK: 存取

    private struct Stored: Codable {
        var scope: String?
        var references: [String]?

        init(scope: String, references: [String]) {
            self.scope = scope
            self.references = references
        }

        private struct Reference: Decodable {
            let value: String?

            init(from decoder: Decoder) throws {
                value = try? decoder.singleValueContainer().decode(String.self)
            }
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            scope = try? fields.decode(String.self, forKey: .scope)
            references = try fields.decodeIfPresent([Reference].self, forKey: .references)?.compactMap(\.value)
        }
    }

    /// 读不出来的当没设过;认不出的 `scope`(更新的版本写的)按放全部算,选中的照样留着。
    public static func decode(_ rawValue: String) -> Self {
        guard let data = rawValue.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return Self() }
        return Self(
            scope: stored.scope.flatMap(Scope.init(rawValue:)) ?? .all,
            references: stored.references ?? []
        )
    }

    /// 和没设过一样时是空字符串。键排好序再编:内容一样字符串就一样,同步不会来回推。
    public func encoded() -> String {
        guard self != Self() else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Stored(scope: scope.rawValue, references: references)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// 用户给这一块起的标题:去掉两头的空白,太长的截断;空的是 nil,用原来的标题。
    public static func title(_ stored: String) -> String? {
        let trimmed = String(stored.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maximumTitleLength))
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: 修改

    public func contains(_ reference: String) -> Bool { references.contains(reference) }

    /// 新选的接在后面,已经选过的留在原位。
    public mutating func add(_ added: [String]) {
        var seen = Set(references)
        references += added.filter { !$0.allSatisfy(\.isWhitespace) && seen.insert($0).inserted }
    }

    public mutating func remove(_ removed: [String]) {
        let removed = Set(removed)
        references.removeAll { removed.contains($0) }
    }

    public mutating func toggle(_ reference: String) {
        if contains(reference) { remove([reference]) } else { add([reference]) }
    }

    /// 选中了、却不在 `listed`(这台设备上此刻列得出来的)里的。
    public func missing(from listed: [String]) -> [String] {
        let listed = Set(listed)
        return references.filter { !listed.contains($0) }
    }

    /// 挑选页里问过一句才拿掉列不出来的。`asked` 是问的那一刻列不出来的,`listed` 是点头这一刻列得出来的:
    /// 问的这会儿回来了的留着,没问到的也不动。
    public mutating func forget(_ asked: [String], listed: [String]) {
        let asked = Set(asked)
        remove(missing(from: listed).filter { asked.contains($0) })
    }

    /// 挑选页里拖动:`listed` 是那一段此刻列出来的。列不出来的留在原来的位置,不会因为拖了一次就丢掉或挪到最后。
    public mutating func move(listed: [String], fromOffsets source: IndexSet, toOffset destination: Int) {
        references = PlaylistMemberOrderPolicy.reordered(
            references, listedOrder: HomeArrangeOrderPolicy.moving(listed, fromOffsets: source, toOffset: destination)
        )
    }

    // MARK: 放哪些

    /// 首页实际放的,按选中的先后。传进来的是这台设备上此刻看得见的歌单:删掉的、藏起来的、停用源里的已经不在里面。
    public func resolve(playlists: [Playlist], smartPlaylists: [SmartPlaylist]) -> [HomePlaylistEntry] {
        guard !references.isEmpty else { return [] }
        let wanted = Set(references)
        var listed: [String: HomePlaylistEntry] = [:]
        for entry in playlists.map(HomePlaylistEntry.playlist) + smartPlaylists.map(HomePlaylistEntry.smart) {
            let reference = entry.reference
            if wanted.contains(reference), listed[reference] == nil { listed[reference] = entry }
        }
        return references.compactMap { listed[$0] }
    }
}

/// 首页「我的歌单」那一块的一项。
public enum HomePlaylistEntry: Identifiable, Hashable, Sendable {
    case playlist(Playlist)
    case smart(SmartPlaylist)

    /// 普通歌单和智能歌单同一个 id 也是两样东西,同 `PlaylistGrouping.reference`。
    public var reference: String {
        switch self {
        case .playlist(let playlist): PlaylistGrouping.reference(id: playlist.id)
        case .smart(let smart): PlaylistGrouping.reference(id: smart.id, smart: true)
        }
    }

    public var id: String { reference }

    public var name: String {
        switch self {
        case .playlist(let playlist): playlist.name
        case .smart(let smart): smart.name
        }
    }
}
