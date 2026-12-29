import Foundation

/// 「新增音乐源」类型目录的分组顺序、展开状态与关键词检索规则。
public enum SourceCatalogPresentationPolicy {
    /// 远端与网络类来源按常见度排列。
    public static let collapsibleCategoryOrder: [SourceCategory] = [
        .mediaServer,
        .nas,
        .protocol,
        .cloudDrive,
    ]

    public static let initiallyExpandedCategories = Set(collapsibleCategoryOrder)

    public static func normalizedQuery(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func collapsibleGroups(
        from catalog: [MusicSourceType] = MusicSourceType.catalogCases
    ) -> [(category: SourceCategory, types: [MusicSourceType])] {
        collapsibleCategoryOrder.compactMap { category in
            let types = catalog.filter { type in
                type.category == category
                    && type != .local
                    && type != .appleMusic
                    && type != .appleMusicLibrary
            }
            return types.isEmpty ? nil : (category, types)
        }
    }

    public static func filteredGroups(
        query: String,
        groups: [(category: SourceCategory, types: [MusicSourceType])] = collapsibleGroups()
    ) -> [(category: SourceCategory, types: [MusicSourceType])] {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty else { return groups }
        return groups.compactMap { group in
            let matched = group.types.filter { matches(type: $0, query: needle) }
            return matched.isEmpty ? nil : (group.category, matched)
        }
    }

    public static func isCategoryExpanded(
        _ category: SourceCategory,
        query: String,
        manuallyExpanded: Set<SourceCategory>
    ) -> Bool {
        if !normalizedQuery(query).isEmpty {
            return true
        }
        return manuallyExpanded.contains(category)
    }

    public static func matches(type: MusicSourceType, query: String) -> Bool {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty else { return true }
        let haystacks = [
            type.displayName,
            type.subtitle,
            type.rawValue,
            type.category.displayName,
        ] + aliases(for: type)
        return haystacks.contains { candidate in
            candidate.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    public static func matchesLocalSection(
        query: String,
        localizedTitles: [String] = []
    ) -> Bool {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty else { return true }
        if matches(type: .local, query: needle) { return true }
        let extra = ["wi-fi", "wifi", "files", "local"] + localizedTitles
        return extra.contains { candidate in
            candidate.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    public static func matchesDevice(
        name: String,
        host: String,
        sourceType: MusicSourceType,
        query: String
    ) -> Bool {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty else { return true }
        if name.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        if host.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return true
        }
        return matches(type: sourceType, query: needle)
    }

    public static func iconName(for category: SourceCategory) -> String {
        switch category {
        case .mediaServer: return "server.rack"
        case .nas: return "externaldrive.connected.to.line.below"
        case .protocol: return "network"
        case .cloudDrive: return "icloud"
        case .streaming: return "dot.radiowaves.left.and.right"
        case .local: return "folder"
        }
    }

    private static func aliases(for type: MusicSourceType) -> [String] {
        switch type {
        case .upnp:
            return ["dlna", "upnp", "avr"]
        case .openList:
            return ["alist", "openlist"]
        case .synology, .synologyAudioStation:
            return ["dsm", "synology"]
        case .qnap:
            return ["qnap"]
        case .fnMusic, .fnos:
            return ["fnos", "feiniu"]
        case .zspace:
            return ["zspace"]
        case .pan115:
            return ["115"]
        case .pan123:
            return ["123"]
        case .aliyunDrive:
            return ["aliyun", "adrive"]
        case .baiduPan:
            return ["baidu"]
        case .subsonic, .navidrome, .airsonic, .gonic:
            return ["subsonic", "opensubsonic"]
        default:
            return []
        }
    }
}
