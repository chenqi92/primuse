import Foundation

/// 用户藏起来的歌单、智能歌单与歌单分组(#589)。只管浏览:歌单页的主列表、Mac 侧栏、首页的歌单区块和车机的歌单列表
/// 不列它们,歌单页最下面「已隐藏的歌单」里列;「加入歌单」、搜索、Siri 照样找得到。
///
/// 歌单与智能歌单的引用同 `PlaylistGrouping.reference`(`playlist:<id>` / `smart:<id>`),分组是 `group:<分组 id>`;
/// 分组藏起来时组里的歌单一起算藏起来。单独存一个键、随 iCloud 键值同步,不并进分组那份 JSON:老版本改分组时会把
/// 不认识的字段写丢。没在本机加载的歌单的引用照样留着(歌单可能只在别的设备上、还没同步过来,或在「最近删除」里等着恢复)。
public struct PlaylistVisibility: Equatable, Sendable {
    /// 键名不带点号:带点号的键会让 `@AppStorage` 去听整个 UserDefaults 的变更通知(#344)。
    public static let storageKey = "libraryHiddenPlaylists"
    private static let groupPrefix = "group:"

    public private(set) var hiddenReferences: Set<String>

    public init(hiding references: [String] = []) {
        hiddenReferences = Set(references.filter { !$0.isEmpty })
    }

    public static func groupReference(id: String) -> String {
        groupPrefix + id
    }

    /// 存的是 JSON 字符串数组;读不出来时当作什么都没藏。
    public static func decode(_ rawValue: String) -> Self {
        guard let data = rawValue.data(using: .utf8),
              let references = try? JSONDecoder().decode([String].self, from: data) else { return Self() }
        return Self(hiding: references)
    }

    /// 排好序再编:内容一样时字符串也一样,同步不会因为先后不同来回推。什么都没藏时是空字符串(同没设过)。
    public func encoded() -> String {
        guard !hiddenReferences.isEmpty,
              let data = try? JSONEncoder().encode(hiddenReferences.sorted()) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    public var isEmpty: Bool { hiddenReferences.isEmpty }

    /// 这一项本身藏没藏(不看所在的分组)。
    public func contains(_ reference: String) -> Bool {
        hiddenReferences.contains(reference)
    }

    public func isGroupHidden(_ groupID: String) -> Bool {
        contains(Self.groupReference(id: groupID))
    }

    /// 本身藏起来,或所在的分组藏起来。
    public func isHidden(_ reference: String, in grouping: PlaylistGrouping) -> Bool {
        if contains(reference) { return true }
        guard let groupID = grouping.groupID(for: reference) else { return false }
        return isGroupHidden(groupID)
    }

    public mutating func hide(_ references: [String]) {
        hiddenReferences.formUnion(references.filter { !$0.isEmpty })
    }

    public mutating func unhide(_ references: [String]) {
        hiddenReferences.subtract(references)
    }

    /// 清理已经不存在的引用:不在 `grouping` 里的分组。分组整份一起同步,不在里面就是解散了(别的设备、旧版本上解散的也算)。
    /// 歌单的引用不在这里清:本机没有的歌单不当成不存在(见类型说明)。
    public mutating func pruneGroups(notIn grouping: PlaylistGrouping) {
        let existing = Set(grouping.groups.map { Self.groupReference(id: $0.id) })
        hiddenReferences = hiddenReferences.filter { !$0.hasPrefix(Self.groupPrefix) || existing.contains($0) }
    }

    /// 列表里没藏起来的那些(本身没藏、所在分组也没藏),先后不变。
    public func visible(_ playlists: [Playlist], grouping: PlaylistGrouping) -> [Playlist] {
        guard !isEmpty else { return playlists }
        return playlists.filter { !isHidden(PlaylistGrouping.reference(id: $0.id), in: grouping) }
    }

    public func visible(_ smartPlaylists: [SmartPlaylist], grouping: PlaylistGrouping) -> [SmartPlaylist] {
        guard !isEmpty else { return smartPlaylists }
        return smartPlaylists.filter { !isHidden(PlaylistGrouping.reference(id: $0.id, smart: true), in: grouping) }
    }
}

// MARK: - 歌单页的分区

extension PlaylistVisibility {
    /// 歌单页一页上列什么。主列表:没藏起来的分组(组里没藏起来的歌单)与没分组、没藏起来的歌单。
    /// 「已隐藏的歌单」那一页:藏起来的分组(组里只因分组藏起来的歌单)与本身藏起来的歌单(不管在哪个分组里),
    /// 本身藏起来的那些取消隐藏就回到原处,只因分组藏起来的跟着分组走。
    public struct PageSections: Equatable, Sendable {
        public struct Group: Identifiable, Equatable, Sendable {
            public let group: PlaylistGrouping.Group
            public let playlists: [Playlist]
            public let smartPlaylists: [SmartPlaylist]

            public var id: String { group.id }
            public var count: Int { playlists.count + smartPlaylists.count }
        }

        /// 按 `PlaylistGrouping.groups` 的先后。
        public let groups: [Group]
        /// 主列表里是没分组的;隐藏页里是本身藏起来的。
        public let playlists: [Playlist]
        public let smartPlaylists: [SmartPlaylist]

        public var isEmpty: Bool {
            groups.isEmpty && playlists.isEmpty && smartPlaylists.isEmpty
        }

        /// 「已隐藏的歌单」那一行上的数:列出来的歌单各算一项,一张都没列的分组也算一项(免得藏起来的空分组没处找回)。
        public var entryCount: Int {
            groups.reduce(playlists.count + smartPlaylists.count) { $0 + max($1.count, 1) }
        }
    }

    private enum Slot: Hashable {
        case group(String)
        case loose
    }

    /// 各自保持传进来的先后。`hiddenPage` 为 true 时排的是「已隐藏的歌单」那一页。
    public func pageSections(
        playlists: [Playlist], smartPlaylists: [SmartPlaylist], grouping: PlaylistGrouping, hiddenPage: Bool
    ) -> PageSections {
        let liveGroupIDs = Set(grouping.groups.map(\.id))
        func place(_ reference: String) -> Slot? {
            let groupID = grouping.memberships[reference].flatMap { liveGroupIDs.contains($0) ? $0 : nil }
            let groupHidden = groupID.map(isGroupHidden) ?? false
            if hiddenPage {
                if contains(reference) { return .loose }
                return groupHidden ? groupID.map(Slot.group) : nil
            }
            guard !contains(reference), !groupHidden else { return nil }
            return groupID.map(Slot.group) ?? .loose
        }
        var ordinary: [Slot: [Playlist]] = [:]
        for playlist in playlists {
            guard let slot = place(PlaylistGrouping.reference(id: playlist.id)) else { continue }
            ordinary[slot, default: []].append(playlist)
        }
        var smart: [Slot: [SmartPlaylist]] = [:]
        for playlist in smartPlaylists {
            guard let slot = place(PlaylistGrouping.reference(id: playlist.id, smart: true)) else { continue }
            smart[slot, default: []].append(playlist)
        }
        let groups = grouping.groups.filter { isGroupHidden($0.id) == hiddenPage }.map { group in
            PageSections.Group(
                group: group, playlists: ordinary[.group(group.id)] ?? [], smartPlaylists: smart[.group(group.id)] ?? []
            )
        }
        return PageSections(groups: groups, playlists: ordinary[.loose] ?? [], smartPlaylists: smart[.loose] ?? [])
    }
}
