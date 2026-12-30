import Foundation

public enum HomeFreeformPolicy {
    /// 离中线一个卡位时达到最大转角，恢复时不依赖上一帧的滚动状态。
    public static func carouselPose(position: Double, reduceMotion: Bool) -> (degrees: Double, scale: Double) {
        guard !reduceMotion, position.isFinite else { return (0, 1) }
        let turn = min(1, max(-1, position))
        return (-34 * turn, 1 - abs(turn) * 0.20)
    }

    public static let maximumSchemeCount = 24
    public static let maximumBlocksPerScheme = 40

    /// 每种数据源支持的展示形态。
    ///
    /// 原生复合组件(`classicWidget`)自带专属视图,不切换卡片形态;其余数据源均可自由选择展示方案,「常听艺人」另有人像卡片。
    public static func supportedStyles(for source: HomeFreeformBlockSource, showsPlaylistSongs: Bool = false) -> [HomeFreeformDisplayStyle] {
        var styles = standardStyles(for: source)
        if styles.contains(.verticalList), let index = styles.firstIndex(of: .coverCarousel) {
            styles.insert(.depthCarousel, at: index + 1)
        }
        if supportsEditorial(source, showsPlaylistSongs: showsPlaylistSongs), let index = styles.firstIndex(of: .coverCarousel) {
            styles.insert(.editorial, at: index + 1)
        }
        return styles
    }

    private static func supportsEditorial(_ source: HomeFreeformBlockSource, showsPlaylistSongs: Bool) -> Bool {
        switch source {
        case .dynamicFeed(.recentlyAddedAlbums), .dynamicFeed(.topArtists), .dynamicFeed(.allPlaylists),
             .dynamicFeed(.favorites), .playlist, .artist(_, _, .summaryCard), .smartPlaylist(_, _, .summaryCard),
             .customRule(_, .albums, _), .genre(_, _, .albums), .tagValue(_, _, .albums),
             .smartPlaylist(_, _, .albums), .folder(_, _, .albums), .artist(_, _, .albums):
            true
        case .curatedGroup(let entries):
            !showsPlaylistSongs && (entries.isEmpty || entries.contains {
                [.playlist, .smartPlaylist, .album, .artist].contains($0.kind)
            })
        default: false
        }
    }

    private static func standardStyles(for source: HomeFreeformBlockSource) -> [HomeFreeformDisplayStyle] {
        switch source {
        case .classicWidget:
            return []
        case .curatedGroup:
            return [.colorBlocks, .compactCards, .coverCarousel, .coverGrid, .verticalList, .horizontalList, .heroBanner, .collageCard]
        case .customRule(_, let granularity, _),
             .genre(_, _, let granularity),
             .tagValue(_, _, let granularity),
             .smartPlaylist(_, _, let granularity),
             .folder(_, _, let granularity),
             .artist(_, _, let granularity):
            switch granularity {
            case .summaryCard:
                return [.collageCard, .heroBanner, .colorBlocks, .compactCards, .coverCarousel]
            case .albums:
                return [.coverCarousel, .coverGrid, .compactCards, .colorBlocks, .heroBanner, .collageCard, .verticalList, .horizontalList]
            case .songs:
                return [.horizontalList, .verticalList, .compactCards, .coverCarousel, .coverGrid, .heroBanner, .collageCard, .colorBlocks]
            }
        case .playlist:
            return [.horizontalList, .verticalList, .compactCards, .coverCarousel, .heroBanner, .collageCard, .coverGrid, .colorBlocks]
        case .dynamicFeed(let feed):
            switch feed {
            case .recentlyPlayed, .recentlyAddedSongs, .forYou, .musicVideos:
                return [.horizontalList, .verticalList, .compactCards, .coverCarousel, .coverGrid, .heroBanner, .collageCard, .colorBlocks]
            case .recentlyAddedAlbums, .allPlaylists, .audiobooks, .podcasts:
                return [.coverCarousel, .coverGrid, .compactCards, .verticalList, .horizontalList, .heroBanner, .collageCard, .colorBlocks]
            case .favorites, .listeningIntents, .radioStations:
                return [.colorBlocks, .compactCards, .coverCarousel, .coverGrid, .verticalList, .horizontalList, .heroBanner, .collageCard]
            case .topArtists:
                return [.colorBlocks, .artistCards, .compactCards, .coverCarousel, .coverGrid, .verticalList, .horizontalList, .heroBanner, .collageCard]
            }
        }
    }

    public static func defaultStyle(for source: HomeFreeformBlockSource) -> HomeFreeformDisplayStyle {
        supportedStyles(for: source).first ?? .horizontalList
    }

    public static func resolvedStyle(
        _ style: HomeFreeformDisplayStyle?,
        for source: HomeFreeformBlockSource, showsPlaylistSongs: Bool = false
    ) -> HomeFreeformDisplayStyle {
        let supported = supportedStyles(for: source, showsPlaylistSongs: showsPlaylistSongs)
        guard !supported.isEmpty else { return style ?? .verticalList }
        if let style, supported.contains(style) {
            return style
        }
        return supported[0]
    }

    public static func rowsRange(for style: HomeFreeformDisplayStyle) -> ClosedRange<Int>? {
        switch style {
        case .horizontalList: 2...4
        case .coverCarousel, .artistCards: 1...2
        default: nil
        }
    }

    public static func defaultRows(for style: HomeFreeformDisplayStyle) -> Int {
        switch style {
        case .horizontalList: 3
        case .coverCarousel: 1
        default: 1
        }
    }

    public static func clampedRowCount(_ count: Int, style: HomeFreeformDisplayStyle) -> Int {
        guard let range = rowsRange(for: style) else { return defaultRows(for: style) }
        return min(max(count, range.lowerBound), range.upperBound)
    }

    public static func columnsRange(for style: HomeFreeformDisplayStyle) -> ClosedRange<Int>? {
        switch style {
        case .colorBlocks: 2...3
        case .compactCards: 1...2
        case .coverGrid: 2...3
        default: nil
        }
    }

    public static func defaultColumns(for style: HomeFreeformDisplayStyle) -> Int {
        switch style {
        case .colorBlocks, .compactCards, .coverGrid: 2
        default: 1
        }
    }

    public static func clampedColumnCount(_ count: Int, style: HomeFreeformDisplayStyle) -> Int {
        guard let range = columnsRange(for: style) else { return defaultColumns(for: style) }
        return min(max(count, range.lowerBound), range.upperBound)
    }

    public static func itemLimitRange(for style: HomeFreeformDisplayStyle) -> ClosedRange<Int> {
        switch style {
        case .heroBanner: 1...8
        case .editorial: 1...20
        case .collageCard: 1...8
        case .verticalList: 3...20
        case .horizontalList: 4...32
        case .compactCards: 2...16
        case .colorBlocks: 2...18
        case .coverCarousel, .depthCarousel: 3...24
        // 首页的艺人一共只取到 20 位。
        case .artistCards: 3...20
        case .coverGrid: 2...18
        }
    }

    public static func defaultItemLimit(for style: HomeFreeformDisplayStyle) -> Int {
        switch style {
        case .heroBanner: 3
        case .editorial: 8
        case .collageCard: 4
        case .verticalList: 6
        case .horizontalList: 12
        case .compactCards: 6
        case .colorBlocks: 6
        case .coverCarousel, .depthCarousel, .artistCards: 10
        case .coverGrid: 6
        }
    }

    public static func clampedItemLimit(_ limit: Int, style: HomeFreeformDisplayStyle) -> Int {
        let range = itemLimitRange(for: style)
        return min(max(limit, range.lowerBound), range.upperBound)
    }

    public static func supportsCoverSize(_ style: HomeFreeformDisplayStyle) -> Bool {
        switch style {
        case .coverCarousel, .depthCarousel, .editorial, .artistCards, .heroBanner, .collageCard: true
        default: false
        }
    }

    public static func supportsSortOrder(_ source: HomeFreeformBlockSource) -> Bool {
        switch source {
        case .customRule, .genre, .tagValue, .folder, .artist:
            true
        case .playlist, .smartPlaylist, .curatedGroup, .dynamicFeed, .classicWidget:
            false
        }
    }

    /// 存下来的年代（「1990」）从哪一年开始。认不出、或者大得不像年份的给 nil：
    /// 这个数会拿去算「往后九年」，存档里一个写坏的超大数字加九就溢出闪退，而且每次打开首页都会再来一次。
    public static func decadeStart(_ value: String) -> Int? {
        guard let year = Int(value), (0...9_990).contains(year) else { return nil }
        return year
    }
}

/// 一键创建分类区块的内置预设模板。
public enum HomeFreeformPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case chineseHub
    case mandopop
    case cantopop
    case westernPop
    case japanese
    case korean
    case rock
    case jazz
    case classical
    case folk
    case hipHop
    case electronic
    case soundtrack
    case nineties
    case twoThousands
    case lossless
    case favorites

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_preset_" + rawValue }

    public var icon: String {
        switch self {
        case .chineseHub: "square.grid.2x2.fill"
        case .mandopop: "music.quarternote.3"
        case .cantopop: "sparkles"
        case .westernPop: "globe.americas.fill"
        case .japanese: "leaf.fill"
        case .korean: "star.fill"
        case .rock: "guitars.fill"
        case .jazz: "music.mic"
        case .classical: "pianokeys"
        case .folk: "waveform"
        case .hipHop: "headphones"
        case .electronic: "bolt.fill"
        case .soundtrack: "film.fill"
        case .nineties: "opticaldisc.fill"
        case .twoThousands: "opticaldisc"
        case .lossless: "waveform.badge.magnifyingglass"
        case .favorites: "heart.fill"
        }
    }

    public var tintHex: String {
        switch self {
        case .chineseHub: "D95D39"
        case .mandopop: "E0533C"
        case .cantopop: "2D7DD2"
        case .westernPop: "7B61FF"
        case .japanese: "E86A92"
        case .korean: "9B5DE5"
        case .rock: "C83E37"
        case .jazz: "B67B32"
        case .classical: "5B6C8F"
        case .folk: "3D8B6E"
        case .hipHop: "495057"
        case .electronic: "0096C7"
        case .soundtrack: "6C584C"
        case .nineties: "C97A3E"
        case .twoThousands: "3B82F6"
        case .lossless: "1F9D8B"
        case .favorites: "E63956"
        }
    }

    public var recommendedStyle: HomeFreeformDisplayStyle {
        switch self {
        case .chineseHub: .colorBlocks
        case .mandopop: .compactCards
        case .cantopop: .horizontalList
        case .nineties, .twoThousands: .coverCarousel
        case .lossless, .favorites: .heroBanner
        case .classical, .jazz, .soundtrack: .collageCard
        default: .horizontalList
        }
    }

    public var recommendedGranularity: HomeFreeformContentGranularity {
        switch self {
        case .nineties, .twoThousands: .albums
        case .classical, .soundtrack: .summaryCard
        default: .songs
        }
    }

    /// 生成多字段(语言、流派、目录)联合匹配的规则组,兼容未写 TLAN 语言标签的本地与 NAS 曲库。
    public var ruleGroup: SmartPlaylistRuleGroup {
        switch self {
        case .chineseHub:
            return Self.keywordORGroup(
                languages: ["\u{56FD}\u{8BED}", "\u{570B}\u{8A9E}", "\u{534E}\u{8BED}", "\u{83EF}\u{8A9E}", "\u{7CA4}\u{8BED}", "\u{7CB5}\u{8A9E}"],
                genres: ["Mandopop", "Cantopop", "C-Pop", "\u{534E}\u{8BED}", "\u{83EF}\u{8A9E}", "\u{56FD}\u{8BED}", "\u{7CA4}\u{8BED}"],
                directories: ["\u{534E}\u{8BED}", "\u{56FD}\u{8BED}", "\u{7CA4}\u{8BED}"]
            )
        case .mandopop:
            return Self.keywordORGroup(
                languages: ["\u{56FD}\u{8BED}", "\u{570B}\u{8A9E}", "\u{534E}\u{8BED}", "\u{83EF}\u{8A9E}", "\u{666E}\u{901A}\u{8BDD}", "Mandarin", "Chinese"],
                genres: ["Mandopop", "C-Pop", "CPop", "\u{56FD}\u{8BED}", "\u{570B}\u{8A9E}", "\u{534E}\u{8BED}\u{6D41}\u{884C}", "\u{83EF}\u{8A9E}\u{6D41}\u{884C}"],
                directories: ["\u{56FD}\u{8BED}", "\u{570B}\u{8A9E}", "\u{534E}\u{8BED}", "Mandopop"]
            )
        case .cantopop:
            return Self.keywordORGroup(
                languages: ["\u{7CA4}\u{8BED}", "\u{7CB5}\u{8A9E}", "\u{5E7F}\u{4E1C}", "\u{5EE3}\u{6771}", "Cantonese"],
                genres: ["Cantopop", "HK-Pop", "\u{7CA4}\u{8BED}", "\u{7CB5}\u{8A9E}", "\u{6E2F}\u{4E50}", "\u{6E2F}\u{6A02}"],
                directories: ["\u{7CA4}\u{8BED}", "\u{7CB5}\u{8A9E}", "\u{6E2F}\u{4E50}", "Cantopop"]
            )
        case .westernPop:
            return Self.keywordORGroup(
                languages: ["English", "\u{82F1}\u{8BED}", "\u{82F1}\u{8A9E}"],
                genres: ["Pop", "Dance-Pop", "Synth-Pop", "Indie Pop", "\u{6B27}\u{7F8E}"],
                directories: ["\u{6B27}\u{7F8E}", "\u{82F1}\u{8BED}", "English"]
            )
        case .japanese:
            return Self.keywordORGroup(
                languages: ["Japanese", "\u{65E5}\u{8BED}", "\u{65E5}\u{8A9E}", "\u{65E5}\u{6587}"],
                genres: ["J-Pop", "JPop", "J-Rock", "Anime", "City Pop", "\u{65E5}\u{8BED}", "\u{65E5}\u{8A9E}"],
                directories: ["\u{65E5}\u{8BED}", "\u{65E5}\u{6587}", "J-Pop", "ACG"]
            )
        case .korean:
            return Self.keywordORGroup(
                languages: ["Korean", "\u{97E9}\u{8BED}", "\u{97D3}\u{8A9E}"],
                genres: ["K-Pop", "KPop", "K-Indie", "\u{97E9}\u{8BED}", "\u{97D3}\u{8A9E}"],
                directories: ["\u{97E9}\u{8BED}", "K-Pop"]
            )
        case .rock:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Rock", "Indie", "Alternative", "Punk", "Metal", "\u{6447}\u{6EDA}", "\u{6416}\u{6EFE}"],
                directories: ["\u{6447}\u{6EDA}", "Rock"]
            )
        case .jazz:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Jazz", "Blues", "Bossa", "Swing", "\u{7235}\u{58EB}"],
                directories: ["\u{7235}\u{58EB}", "Jazz"]
            )
        case .classical:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Classical", "Orchestra", "Symphony", "Baroque", "Opera", "\u{53E4}\u{5178}"],
                directories: ["\u{53E4}\u{5178}", "Classical"]
            )
        case .folk:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Folk", "Acoustic", "Country", "Songwriter", "\u{6C11}\u{8C23}", "\u{6C11}\u{8B20}"],
                directories: ["\u{6C11}\u{8C23}", "Folk"]
            )
        case .hipHop:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Hip-Hop", "Rap", "R&B", "Soul", "Trap", "\u{8BF4}\u{5531}", "\u{563B}\u{54C8}"],
                directories: ["\u{8BF4}\u{5531}", "Hip-Hop"]
            )
        case .electronic:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Electronic", "EDM", "House", "Techno", "Synthwave", "Ambient", "\u{7535}\u{5B50}", "\u{96FB}\u{5B50}"],
                directories: ["\u{7535}\u{5B50}", "Electronic"]
            )
        case .soundtrack:
            return Self.keywordORGroup(
                languages: [],
                genres: ["Soundtrack", "OST", "Score", "\u{539F}\u{58F0}", "\u{539F}\u{8072}"],
                directories: ["\u{539F}\u{58F0}", "OST", "Soundtrack"]
            )
        case .nineties:
            return SmartPlaylistRuleGroup(
                rules: [SmartPlaylistRule(field: .year, op: .between, value: "1990|1999")],
                combinator: .and
            )
        case .twoThousands:
            return SmartPlaylistRuleGroup(
                rules: [SmartPlaylistRule(field: .year, op: .between, value: "2000|2009")],
                combinator: .and
            )
        case .lossless:
            return SmartPlaylistRuleGroup(
                rules: [
                    SmartPlaylistRule(field: .fileFormat, op: .equals, value: "flac"),
                    SmartPlaylistRule(field: .fileFormat, op: .equals, value: "alac"),
                    SmartPlaylistRule(field: .fileFormat, op: .equals, value: "wav"),
                    SmartPlaylistRule(field: .fileFormat, op: .equals, value: "aiff"),
                    SmartPlaylistRule(field: .fileFormat, op: .equals, value: "dsf"),
                    SmartPlaylistRule(field: .fileFormat, op: .equals, value: "dff"),
                    SmartPlaylistRule(field: .sampleRate, op: .greaterThan, value: "48000"),
                ],
                combinator: .or
            )
        case .favorites:
            return SmartPlaylistRuleGroup(
                rules: [SmartPlaylistRule(field: .isFavorite, op: .equals, value: "true")],
                combinator: .and
            )
        }
    }

    public func makeBlock(localizedTitle: (HomeFreeformPreset) -> String) -> HomeFreeformBlock {
        if self == .chineseHub {
            let subPresets: [HomeFreeformPreset] = [.mandopop, .cantopop, .folk, .nineties]
            let entries = subPresets.map { sub in
                HomeFreeformCuratedEntry(
                    kind: .presetRule,
                    targetID: sub.rawValue,
                    title: localizedTitle(sub),
                    tintHex: sub.tintHex,
                    symbolName: sub.icon,
                    ruleGroup: sub.ruleGroup
                )
            }
            return HomeFreeformBlock(
                title: localizedTitle(self),
                iconName: icon,
                tintHex: tintHex,
                displayStyle: .colorBlocks,
                itemLimit: 6,
                columnCount: 2,
                tapBehavior: .openDetail,
                source: .curatedGroup(entries: entries)
            )
        }
        let style = recommendedStyle
        return HomeFreeformBlock(
            title: localizedTitle(self),
            iconName: icon,
            tintHex: tintHex,
            displayStyle: style,
            itemLimit: HomeFreeformPolicy.defaultItemLimit(for: style),
            rowCount: HomeFreeformPolicy.defaultRows(for: style),
            columnCount: HomeFreeformPolicy.defaultColumns(for: style),
            sortOrder: .recentlyAdded,
            tapBehavior: .automatic,
            source: .customRule(
                group: ruleGroup,
                granularity: recommendedGranularity,
                presetID: rawValue
            )
        )
    }

    /// 创建一套开箱即用的示例自由排版方案:展示块状、小卡片、横向列表、横向封面卡、焦点大卡等多种区域形态。
    public static func makeStarterBlocks(
        localizedPresetTitle: (HomeFreeformPreset) -> String,
        recentlyPlayedTitle: String,
        recentAlbumsTitle: String
    ) -> [HomeFreeformBlock] {
        var blocks: [HomeFreeformBlock] = []

        blocks.append(HomeFreeformPreset.chineseHub.makeBlock(localizedTitle: localizedPresetTitle))

        var mandopop = HomeFreeformPreset.mandopop.makeBlock(localizedTitle: localizedPresetTitle)
        mandopop.displayStyle = .compactCards
        mandopop.itemLimit = 6
        blocks.append(mandopop)

        var cantopop = HomeFreeformPreset.cantopop.makeBlock(localizedTitle: localizedPresetTitle)
        cantopop.displayStyle = .horizontalList
        cantopop.rowCount = 3
        cantopop.itemLimit = 12
        blocks.append(cantopop)

        blocks.append(HomeFreeformBlock(
            title: recentAlbumsTitle,
            iconName: "clock.badge.checkmark",
            displayStyle: .coverCarousel,
            itemLimit: 10,
            rowCount: 1,
            source: .dynamicFeed(.recentlyAddedAlbums)
        ))

        blocks.append(HomeFreeformBlock(
            title: recentlyPlayedTitle,
            iconName: "play.circle",
            displayStyle: .verticalList,
            itemLimit: 5,
            source: .dynamicFeed(.recentlyPlayed)
        ))

        return blocks
    }

    private static func keywordORGroup(
        languages: [String],
        genres: [String],
        directories: [String]
    ) -> SmartPlaylistRuleGroup {
        var rules: [SmartPlaylistRule] = []
        for term in languages {
            rules.append(SmartPlaylistRule(field: .language, op: .contains, value: term))
        }
        for term in genres {
            rules.append(SmartPlaylistRule(field: .genre, op: .contains, value: term))
        }
        for term in directories {
            rules.append(SmartPlaylistRule(field: .directory, op: .contains, value: term))
        }
        return SmartPlaylistRuleGroup(rules: rules, combinator: .or)
    }
}

// MARK: - Workspace & Scheme Mutations

public extension HomeFreeformWorkspace {
    mutating func selectClassic() {
        activeMode = .classic
    }

    mutating func selectScheme(id: String) {
        guard schemes.contains(where: { $0.id == id }) else { return }
        activeMode = .freeform(schemeID: id)
    }

    @discardableResult
    mutating func createScheme(
        name: String,
        blocks: [HomeFreeformBlock] = [],
        showsSpaceFilterBar: Bool = false,
        showsClassicHero: Bool = false,
        wideArrangement: HomeWideArrangement = .automatic,
        activate: Bool = true
    ) -> HomeFreeformScheme {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = HomeFreeformScheme(
            name: trimmed.isEmpty ? "Freeform" : trimmed,
            showsSpaceFilterBar: showsSpaceFilterBar,
            showsClassicHero: showsClassicHero,
            wideArrangement: wideArrangement,
            blocks: blocks
        )
        if schemes.count >= HomeFreeformPolicy.maximumSchemeCount {
            schemes.removeLast()
        }
        schemes.append(scheme)
        if activate {
            activeMode = .freeform(schemeID: scheme.id)
        }
        return scheme
    }

    @discardableResult
    mutating func duplicateScheme(id: String, newName: String, activate: Bool = true) -> HomeFreeformScheme? {
        guard let original = schemes.first(where: { $0.id == id }) else { return nil }
        let clonedBlocks = original.blocks.map { block in
            var copy = block
            copy.id = UUID().uuidString
            return copy
        }
        return createScheme(
            name: newName,
            blocks: clonedBlocks,
            showsSpaceFilterBar: original.showsSpaceFilterBar,
            showsClassicHero: original.showsClassicHero,
            wideArrangement: original.wideArrangement,
            activate: activate
        )
    }

    mutating func renameScheme(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = schemes.firstIndex(where: { $0.id == id }) else { return }
        schemes[index].name = String(trimmed.prefix(60))
    }

    mutating func deleteScheme(id: String) {
        guard let index = schemes.firstIndex(where: { $0.id == id }) else { return }
        schemes.remove(at: index)
        if activeMode == .freeform(schemeID: id) {
            if let fallback = schemes[safeIndex: min(index, schemes.count - 1)] {
                activeMode = .freeform(schemeID: fallback.id)
            } else {
                activeMode = .classic
            }
        }
    }

    mutating func updateScheme(id: String, _ mutation: (inout HomeFreeformScheme) -> Void) {
        guard let index = schemes.firstIndex(where: { $0.id == id }) else { return }
        mutation(&schemes[index])
    }

    mutating func updateActiveScheme(_ mutation: (inout HomeFreeformScheme) -> Void) {
        guard case .freeform(let id) = activeMode else { return }
        updateScheme(id: id, mutation)
    }

    /// 界面上改一套方案里的东西都走这里:拿此刻存着的 `rawValue` 重读,按编号找到动手改的那一套再改,返回要存回去的内容。
    /// 那一套已经没有了,或者改完没有变化,返回 nil,不用存。
    ///
    /// 编辑页、区块面板开着的时候,别的设备可能经 iCloud 换掉或删掉正在用的方案:「现在用着的那一套」不一定还是动手改的
    /// 那一套,把画面上的整份写回去还会盖掉刚传来的改动。
    static func editing(
        _ rawValue: String,
        schemeID: String,
        _ mutation: (inout HomeFreeformScheme) -> Void
    ) -> String? {
        let stored = decode(rawValue)
        var edited = stored
        edited.updateScheme(id: schemeID, mutation)
        return edited == stored ? nil : edited.encoded()
    }
}

public extension HomeFreeformScheme {
    mutating func addBlock(_ block: HomeFreeformBlock) {
        guard blocks.count < HomeFreeformPolicy.maximumBlocksPerScheme else { return }
        blocks.append(block)
    }

    mutating func updateBlock(id: String, _ mutation: (inout HomeFreeformBlock) -> Void) {
        guard let index = blocks.firstIndex(where: { $0.id == id }) else { return }
        mutation(&blocks[index])
        let resolvedStyle = HomeFreeformPolicy.resolvedStyle(blocks[index].displayStyle, for: blocks[index].source,
                                                           showsPlaylistSongs: blocks[index].showsPlaylistSongs)
        blocks[index].displayStyle = resolvedStyle
        blocks[index].itemLimit = HomeFreeformPolicy.clampedItemLimit(blocks[index].itemLimit, style: resolvedStyle)
        blocks[index].rowCount = HomeFreeformPolicy.clampedRowCount(blocks[index].rowCount, style: resolvedStyle)
        blocks[index].columnCount = HomeFreeformPolicy.clampedColumnCount(blocks[index].columnCount, style: resolvedStyle)
    }

    mutating func replaceBlock(_ updated: HomeFreeformBlock) {
        if let index = blocks.firstIndex(where: { $0.id == updated.id }) {
            blocks[index] = updated
        } else {
            addBlock(updated)
        }
    }

    mutating func removeBlock(id: String) {
        blocks.removeAll { $0.id == id }
    }

    @discardableResult
    mutating func duplicateBlock(id: String, copySuffix: String) -> HomeFreeformBlock? {
        guard blocks.count < HomeFreeformPolicy.maximumBlocksPerScheme,
              let index = blocks.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = blocks[index]
        copy.id = UUID().uuidString
        if !copy.title.isEmpty {
            copy.title = String((copy.title + copySuffix).prefix(80))
        }
        blocks.insert(copy, at: index + 1)
        return copy
    }

    mutating func moveBlock(id movedID: String, onto targetID: String) {
        guard movedID != targetID,
              let from = blocks.firstIndex(where: { $0.id == movedID }),
              let to = blocks.firstIndex(where: { $0.id == targetID }) else { return }
        let item = blocks.remove(at: from)
        blocks.insert(item, at: to)
    }

    /// 「调整顺序」面板:显示中的区块按 `visibleIDs` 重排,隐藏的区块留在原来的位置上。
    mutating func reorderVisibleBlocks(_ visibleIDs: [String]) {
        let order = blocks.map(\.id)
        let visibility = Dictionary(blocks.map { ($0.id, $0.isVisible) }, uniquingKeysWith: { first, _ in first })
        let next = HomeArrangeOrderPolicy.reorderingVisible(order, visibleOrder: visibleIDs) { visibility[$0] ?? false }
        guard next != order else { return }
        let byID = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        blocks = next.compactMap { byID[$0] }
    }

    mutating func moveBlock(id: String, by offset: Int) {
        guard let from = blocks.firstIndex(where: { $0.id == id }) else { return }
        let to = from + offset
        guard blocks.indices.contains(to) else { return }
        blocks.swapAt(from, to)
    }

    mutating func advanceBlockStyle(id: String) {
        updateBlock(id: id) { block in
            let options = HomeFreeformPolicy.supportedStyles(for: block.source, showsPlaylistSongs: block.showsPlaylistSongs)
            guard options.count > 1 else { return }
            let nextIndex = ((options.firstIndex(of: block.displayStyle) ?? 0) + 1) % options.count
            let nextStyle = options[nextIndex]
            block.displayStyle = nextStyle
            block.itemLimit = HomeFreeformPolicy.clampedItemLimit(block.itemLimit, style: nextStyle)
            block.rowCount = HomeFreeformPolicy.defaultRows(for: nextStyle)
            block.columnCount = HomeFreeformPolicy.defaultColumns(for: nextStyle)
        }
    }

    mutating func advanceBlockRows(id: String) {
        updateBlock(id: id) { block in
            guard let range = HomeFreeformPolicy.rowsRange(for: block.displayStyle) else { return }
            block.rowCount = block.rowCount >= range.upperBound ? range.lowerBound : block.rowCount + 1
        }
    }

    mutating func advanceBlockColumns(id: String) {
        updateBlock(id: id) { block in
            guard let range = HomeFreeformPolicy.columnsRange(for: block.displayStyle) else { return }
            block.columnCount = block.columnCount >= range.upperBound ? range.lowerBound : block.columnCount + 1
        }
    }

    mutating func adjustBlockItemLimit(id: String, by delta: Int) {
        updateBlock(id: id) { block in
            block.itemLimit = HomeFreeformPolicy.clampedItemLimit(block.itemLimit + delta, style: block.displayStyle)
        }
    }
}

private extension Array {
    subscript(safeIndex index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
