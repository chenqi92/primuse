import Foundation

/// 首页当前启用的整体排版模式。
///
/// 默认是 `.classic`(当前首页),老用户升级后零感知;在「设置 › 外观 › 首页」右上角可切到任意一套用户保存的自由排版方案。
public enum HomeLayoutModeSelection: Codable, Equatable, Hashable, Sendable {
    case classic
    case freeform(schemeID: String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case schemeID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = (try? container.decode(String.self, forKey: .kind)) ?? "classic"
        if kind == "freeform", let id = try? container.decode(String.self, forKey: .schemeID), !id.isEmpty {
            self = .freeform(schemeID: id)
        } else {
            self = .classic
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .classic:
            try container.encode("classic", forKey: .kind)
        case .freeform(let schemeID):
            try container.encode("freeform", forKey: .kind)
            try container.encode(schemeID, forKey: .schemeID)
        }
    }
}

/// 自由首页的区域展示方案,外加只给「常听艺人」用的人像卡片。
///
/// 按 rawValue 存盘,不认识的名字(更新的版本加的)读回来是 nil,那一块按它的来源退回默认方案,不会整块丢掉。
public enum HomeFreeformDisplayStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 块状磁贴:带主题色调渐变、角落小封面或图标、标题与曲数的圆角色块网格。
    case colorBlocks
    /// 小卡片:双列紧凑横条卡片(左圆角小封面 + 右标题与副标题),极省纵向空间。
    case compactCards
    /// 列表:单栏纵向精致列表,点按即播或进入详情。
    case verticalList
    /// 横向列表:多行(2–4 行)横向翻页滑动的歌曲/条目条,兼顾高信息密度与短屏高。
    case horizontalList
    /// 横向封面卡:正方形封面卡横向滚动,支持 1–2 行与大小两档封面尺寸。
    case coverCarousel
    case depthCarousel
    case editorial
    /// 封面网格:2–3 列正方形封面纵向铺开成唱片墙。
    case coverGrid
    /// 焦点大卡:置顶或穿插的宽幅主视觉横幅/翻页大卡,带氛围底色与一键播放/随机胶囊。
    case heroBanner
    /// 封面拼贴:四宫格/主副封面拼贴卡,把一类数据的代表封面浓缩成一张精选卡片。
    case collageCard
    /// 人像卡片:横着一排方形卡片,上面一条是从照片里取的颜色,下面是照片(和默认首页的 `HomeArtistStyle.portraitCard` 是同一张卡)。
    case artistCards

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_style_" + rawValue }

    public var icon: String {
        switch self {
        case .colorBlocks: "rectangle.grid.2x2.fill"
        case .compactCards: "rectangle.split.2x2.fill"
        case .verticalList: "list.bullet"
        case .horizontalList: "list.bullet.below.rectangle"
        case .coverCarousel: "square.grid.2x2"
        case .depthCarousel: "rectangle.on.rectangle.angled"
        case .editorial: "text.below.photo"
        case .coverGrid: "square.grid.3x2.fill"
        case .heroBanner: "photo.artframe"
        case .collageCard: "square.split.2x2.fill"
        case .artistCards: "person.crop.square"
        }
    }
}

/// 分类数据源在区块内展开的内容粒度。
public enum HomeFreeformContentGranularity: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 直接展示该分类匹配出的单曲。
    case songs
    /// 自动聚合并展示该分类下的专辑。
    case albums
    /// 把整个分类浓缩成单张汇总入口卡(适合拼贴卡、焦点大卡或单块磁贴)。
    case summaryCard

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_granularity_" + rawValue }
    public var icon: String {
        switch self {
        case .songs: "music.note"
        case .albums: "square.stack"
        case .summaryCard: "rectangle.on.rectangle.angled"
        }
    }
}

/// 自由区块内条目的排序方式。
public enum HomeFreeformSortOrder: String, Codable, CaseIterable, Identifiable, Sendable {
    case recentlyAdded
    case mostPlayed
    case recentlyPlayed
    case random
    case title
    case artistName
    case releaseYear

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_sort_" + rawValue }
    public var icon: String {
        switch self {
        case .recentlyAdded: "clock.badge.checkmark"
        case .mostPlayed: "flame"
        case .recentlyPlayed: "clock.arrow.circlepath"
        case .random: "shuffle"
        case .title: "textformat.abc"
        case .artistName: "music.mic"
        case .releaseYear: "calendar"
        }
    }

    public var smartPlaylistSortField: SmartPlaylistSortField {
        switch self {
        case .recentlyAdded: .dateAdded
        case .mostPlayed: .playCount
        case .recentlyPlayed: .lastPlayedAt
        case .random: .random
        case .title: .title
        case .artistName: .artistName
        case .releaseYear: .dateAdded
        }
    }

    public var smartPlaylistSortDirection: SmartPlaylistSortDirection {
        switch self {
        case .title, .artistName: .ascending
        case .recentlyAdded, .mostPlayed, .recentlyPlayed, .random, .releaseYear: .descending
        }
    }
}

/// 点击自由区块内条目的行为。
public enum HomeFreeformTapBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 自动:单曲直接起播,专辑/歌单/分类集合进入详情页。
    case automatic
    /// 一点即播:无论单曲还是分类磁贴/专辑/歌单,点击直接装入播放队列起播。
    case playImmediately
    /// 打开详情:点击进入该区块或该集合的完整列表页。
    case openDetail

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_tap_" + rawValue }
}

/// 单值标签维度(语言、情绪、发行年代)。
public enum HomeFreeformTagField: String, Codable, CaseIterable, Identifiable, Sendable {
    case language
    case mood
    case decade

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_tag_" + rawValue }
    public var icon: String {
        switch self {
        case .language: "globe"
        case .mood: "heart.text.square"
        case .decade: "calendar"
        }
    }
}

/// 自选组合块(`curatedGroup`)里的单张磁贴/卡片定义。
public struct HomeFreeformCuratedEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case presetRule
        case customRule
        case genre
        case language
        case mood
        case decade
        case playlist
        case smartPlaylist
        case folder
        case artist
        case album

        public var id: String { rawValue }
        public var titleKey: String { "home_freeform_entry_kind_" + rawValue }
        public var icon: String {
            switch self {
            case .presetRule: "sparkles.rectangle.stack"
            case .customRule: "slider.horizontal.3"
            case .genre: "guitars"
            case .language: "globe"
            case .mood: "heart.text.square"
            case .decade: "calendar"
            case .playlist: "music.note.list"
            case .smartPlaylist: "gearshape.2"
            case .folder: "folder"
            case .artist: "music.mic"
            case .album: "square.stack"
            }
        }
    }

    public var id: String
    public var kind: Kind
    public var targetID: String
    public var title: String
    public var subtitle: String?
    public var tintHex: String?
    public var symbolName: String?
    public var ruleGroup: SmartPlaylistRuleGroup?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        targetID: String,
        title: String,
        subtitle: String? = nil,
        tintHex: String? = nil,
        symbolName: String? = nil,
        ruleGroup: SmartPlaylistRuleGroup? = nil
    ) {
        self.id = id
        self.kind = kind
        self.targetID = targetID
        self.title = title
        self.subtitle = subtitle
        self.tintHex = tintHex
        self.symbolName = symbolName
        self.ruleGroup = ruleGroup
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, targetID, title, subtitle, tintHex, symbolName, ruleGroup
    }

    /// 种类认不出、没有指向的读不出来，由所在的组跳过这一张；名字、图标这些缺了照样能用。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let targetID = try container.decode(String.self, forKey: .targetID)
        self.init(
            id: container.storedID(forKey: .id) ?? "entry",
            kind: kind,
            targetID: targetID,
            title: (try? container.decode(String.self, forKey: .title)) ?? "",
            subtitle: try? container.decodeIfPresent(String.self, forKey: .subtitle),
            tintHex: try? container.decodeIfPresent(String.self, forKey: .tintHex),
            symbolName: try? container.decodeIfPresent(String.self, forKey: .symbolName),
            ruleGroup: try? container.decodeIfPresent(SmartPlaylistRuleGroup.self, forKey: .ruleGroup)
        )
    }
}

/// 可套用 8 种自由展示方案的内置动态数据源。
public enum HomeFreeformDynamicFeedKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case recentlyPlayed
    case recentlyAddedSongs
    case recentlyAddedAlbums
    case forYou
    case topArtists
    case allPlaylists
    case favorites
    case listeningIntents
    case radioStations
    case audiobooks
    case podcasts
    case musicVideos

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_feed_" + rawValue }

    public var icon: String {
        switch self {
        case .recentlyPlayed: "play.circle"
        case .recentlyAddedSongs: "music.note"
        case .recentlyAddedAlbums: "clock.badge.checkmark"
        case .forYou: "sparkles"
        case .topArtists: "music.mic"
        case .allPlaylists: "music.note.list"
        case .favorites: "pin"
        case .listeningIntents: "play.square.stack"
        case .radioStations: "radio.fill"
        case .audiobooks: "books.vertical"
        case .podcasts: "antenna.radiowaves.left.and.right"
        case .musicVideos: "play.rectangle.fill"
        }
    }
}

/// 原首页里的特色复合组件,允许用户在自由首页里按需混排插入。
public enum HomeFreeformClassicWidgetKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case continueSpaces
    case albumPick
    case listeningRanking
    case listeningStats

    public var id: String { rawValue }
    public var titleKey: String { "home_freeform_widget_" + rawValue }

    public var icon: String {
        switch self {
        case .continueSpaces: "arrow.uturn.forward.circle"
        case .albumPick: "opticaldisc"
        case .listeningRanking: "chart.bar.fill"
        case .listeningStats: "chart.bar.xaxis"
        }
    }
}

/// 单个自由区块的数据来源定义。
public enum HomeFreeformBlockSource: Codable, Equatable, Hashable, Sendable {
    /// 自定义多条件筛选规则(如「国语流行」「粤语歌曲」「90年代无损」),可设为展示单曲、专辑或单卡汇总。
    case customRule(group: SmartPlaylistRuleGroup, granularity: HomeFreeformContentGranularity, presetID: String?)
    /// 指定某个流派。
    case genre(genreID: String, genreName: String, granularity: HomeFreeformContentGranularity)
    /// 指定某个语言、情绪或年代标签值。
    case tagValue(field: HomeFreeformTagField, value: String, granularity: HomeFreeformContentGranularity)
    /// 指定某张普通歌单。
    case playlist(playlistID: String, playlistName: String)
    /// 指定某张已有智能歌单。
    case smartPlaylist(smartPlaylistID: String, smartPlaylistName: String, granularity: HomeFreeformContentGranularity)
    /// 指定某个音乐源目录。
    case folder(encodedFolderID: String, folderTitle: String, granularity: HomeFreeformContentGranularity)
    /// 指定某位艺人。
    case artist(artistID: String, artistName: String, granularity: HomeFreeformContentGranularity)
    /// 自选组合块:将多个分类/歌单/文件夹/艺人/规则拼成一组块状磁贴或小卡片。
    case curatedGroup(entries: [HomeFreeformCuratedEntry])
    /// 内置动态曲库数据源。
    case dynamicFeed(HomeFreeformDynamicFeedKind)
    /// 原生特色组件。
    case classicWidget(HomeFreeformClassicWidgetKind)

    private enum CodingKeys: String, CodingKey {
        case kind
        case group
        case granularity
        case presetID
        case targetID
        case targetName
        case tagField
        case entries
        case feedKind
        case widgetKind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = (try? container.decode(String.self, forKey: .kind)) ?? "dynamicFeed"
        let granularity = (try? container.decode(HomeFreeformContentGranularity.self, forKey: .granularity)) ?? .songs
        switch kind {
        case "customRule":
            let group = (try? container.decode(SmartPlaylistRuleGroup.self, forKey: .group))
                ?? SmartPlaylistRuleGroup(id: "rules", rules: [], combinator: .and)
            let presetID = try? container.decodeIfPresent(String.self, forKey: .presetID)
            self = .customRule(group: group, granularity: granularity, presetID: presetID)
        case "genre":
            let id = (try? container.decode(String.self, forKey: .targetID)) ?? ""
            let name = (try? container.decode(String.self, forKey: .targetName)) ?? id
            self = .genre(genreID: id, genreName: name, granularity: granularity)
        case "tagValue":
            let field = (try? container.decode(HomeFreeformTagField.self, forKey: .tagField)) ?? .language
            let value = (try? container.decode(String.self, forKey: .targetName)) ?? ""
            self = .tagValue(field: field, value: value, granularity: granularity)
        case "playlist":
            let id = (try? container.decode(String.self, forKey: .targetID)) ?? ""
            let name = (try? container.decode(String.self, forKey: .targetName)) ?? ""
            self = .playlist(playlistID: id, playlistName: name)
        case "smartPlaylist":
            let id = (try? container.decode(String.self, forKey: .targetID)) ?? ""
            let name = (try? container.decode(String.self, forKey: .targetName)) ?? ""
            self = .smartPlaylist(smartPlaylistID: id, smartPlaylistName: name, granularity: granularity)
        case "folder":
            let id = (try? container.decode(String.self, forKey: .targetID)) ?? ""
            let name = (try? container.decode(String.self, forKey: .targetName)) ?? ""
            self = .folder(encodedFolderID: id, folderTitle: name, granularity: granularity)
        case "artist":
            let id = (try? container.decode(String.self, forKey: .targetID)) ?? ""
            let name = (try? container.decode(String.self, forKey: .targetName)) ?? ""
            self = .artist(artistID: id, artistName: name, granularity: granularity)
        case "curatedGroup":
            let entries = (try? container.decode(ReadableList<HomeFreeformCuratedEntry>.self, forKey: .entries))?.elements ?? []
            self = .curatedGroup(entries: StoredItemIdentity.distinct(entries, by: \.id))
        case "classicWidget":
            let widget = (try? container.decode(HomeFreeformClassicWidgetKind.self, forKey: .widgetKind)) ?? .listeningStats
            self = .classicWidget(widget)
        default:
            let feed = (try? container.decode(HomeFreeformDynamicFeedKind.self, forKey: .feedKind)) ?? .recentlyPlayed
            self = .dynamicFeed(feed)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .customRule(let group, let granularity, let presetID):
            try container.encode("customRule", forKey: .kind)
            try container.encode(group, forKey: .group)
            try container.encode(granularity, forKey: .granularity)
            try container.encodeIfPresent(presetID, forKey: .presetID)
        case .genre(let id, let name, let granularity):
            try container.encode("genre", forKey: .kind)
            try container.encode(id, forKey: .targetID)
            try container.encode(name, forKey: .targetName)
            try container.encode(granularity, forKey: .granularity)
        case .tagValue(let field, let value, let granularity):
            try container.encode("tagValue", forKey: .kind)
            try container.encode(field, forKey: .tagField)
            try container.encode(value, forKey: .targetName)
            try container.encode(granularity, forKey: .granularity)
        case .playlist(let id, let name):
            try container.encode("playlist", forKey: .kind)
            try container.encode(id, forKey: .targetID)
            try container.encode(name, forKey: .targetName)
        case .smartPlaylist(let id, let name, let granularity):
            try container.encode("smartPlaylist", forKey: .kind)
            try container.encode(id, forKey: .targetID)
            try container.encode(name, forKey: .targetName)
            try container.encode(granularity, forKey: .granularity)
        case .folder(let id, let title, let granularity):
            try container.encode("folder", forKey: .kind)
            try container.encode(id, forKey: .targetID)
            try container.encode(title, forKey: .targetName)
            try container.encode(granularity, forKey: .granularity)
        case .artist(let id, let name, let granularity):
            try container.encode("artist", forKey: .kind)
            try container.encode(id, forKey: .targetID)
            try container.encode(name, forKey: .targetName)
            try container.encode(granularity, forKey: .granularity)
        case .curatedGroup(let entries):
            try container.encode("curatedGroup", forKey: .kind)
            try container.encode(entries, forKey: .entries)
        case .dynamicFeed(let feed):
            try container.encode("dynamicFeed", forKey: .kind)
            try container.encode(feed, forKey: .feedKind)
        case .classicWidget(let widget):
            try container.encode("classicWidget", forKey: .kind)
            try container.encode(widget, forKey: .widgetKind)
        }
    }
}

/// 自由首页单个区块标题栏右侧播放键的显隐策略。
public enum HomeFreeformPlayButtonVisibility: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 跟随当前自由首页方案的「显示区块右侧播放键」总开关。
    case automatic
    /// 单独强制显示。
    case shown
    /// 单独强制隐藏。
    case hidden

    public var id: String { rawValue }
    public var titleKey: String {
        switch self {
        case .automatic: "home_freeform_play_button_follow_scheme"
        case .shown: "home_freeform_play_button_show"
        case .hidden: "home_freeform_play_button_hide"
        }
    }
}

/// 自由首页上的单个区块配置。
public struct HomeFreeformBlock: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var subtitle: String
    public var iconName: String?
    public var tintHex: String?
    public var isVisible: Bool
    public var showsHeader: Bool
    public var headerPlayButton: HomeFreeformPlayButtonVisibility
    public var displayStyle: HomeFreeformDisplayStyle
    public var itemLimit: Int
    public var rowCount: Int
    public var columnCount: Int
    public var coverSize: HomeCoverSize
    public var sortOrder: HomeFreeformSortOrder
    public var tapBehavior: HomeFreeformTapBehavior
    public var source: HomeFreeformBlockSource
    public var showsPlaylistSongs: Bool
    /// 宽画布(iPad 横屏、iPhone Duo 横握)上占整行还是半栏;自动时跟着方案的 `wideArrangement`。
    public var wideSpan: HomeWideSpan

    public init(
        id: String = UUID().uuidString,
        title: String = "",
        subtitle: String = "",
        iconName: String? = nil,
        tintHex: String? = nil,
        isVisible: Bool = true,
        showsHeader: Bool = true,
        headerPlayButton: HomeFreeformPlayButtonVisibility = .automatic,
        displayStyle: HomeFreeformDisplayStyle? = nil,
        itemLimit: Int = 12,
        rowCount: Int = 2,
        columnCount: Int = 2,
        coverSize: HomeCoverSize = .large,
        sortOrder: HomeFreeformSortOrder = .recentlyAdded,
        tapBehavior: HomeFreeformTapBehavior = .automatic,
        wideSpan: HomeWideSpan = .automatic,
        showsPlaylistSongs: Bool = false,
        source: HomeFreeformBlockSource
    ) {
        self.id = id
        self.title = String(title.prefix(80))
        self.subtitle = String(subtitle.prefix(120))
        self.iconName = iconName
        self.tintHex = tintHex
        self.isVisible = isVisible
        self.showsHeader = showsHeader
        self.headerPlayButton = headerPlayButton
        let resolvedStyle = HomeFreeformPolicy.resolvedStyle(displayStyle, for: source, showsPlaylistSongs: showsPlaylistSongs)
        self.displayStyle = resolvedStyle
        self.itemLimit = HomeFreeformPolicy.clampedItemLimit(itemLimit, style: resolvedStyle)
        self.rowCount = HomeFreeformPolicy.clampedRowCount(rowCount, style: resolvedStyle)
        self.columnCount = HomeFreeformPolicy.clampedColumnCount(columnCount, style: resolvedStyle)
        self.coverSize = coverSize
        self.sortOrder = sortOrder
        self.tapBehavior = tapBehavior
        self.wideSpan = wideSpan
        self.showsPlaylistSongs = showsPlaylistSongs && HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(source)
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, subtitle, iconName, tintHex, isVisible, showsHeader, headerPlayButton
        case displayStyle, itemLimit, rowCount, columnCount, coverSize, sortOrder, tapBehavior, source, wideSpan, showsPlaylistSongs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = container.storedID(forKey: .id) ?? "block"
        let source = (try? container.decode(HomeFreeformBlockSource.self, forKey: .source)) ?? .dynamicFeed(.recentlyPlayed)
        let rawStyle = try? container.decode(HomeFreeformDisplayStyle.self, forKey: .displayStyle)
        self.init(
            id: id,
            title: (try? container.decode(String.self, forKey: .title)) ?? "",
            subtitle: (try? container.decode(String.self, forKey: .subtitle)) ?? "",
            iconName: try? container.decodeIfPresent(String.self, forKey: .iconName),
            tintHex: try? container.decodeIfPresent(String.self, forKey: .tintHex),
            isVisible: (try? container.decode(Bool.self, forKey: .isVisible)) ?? true,
            showsHeader: (try? container.decode(Bool.self, forKey: .showsHeader)) ?? true,
            headerPlayButton: (try? container.decode(HomeFreeformPlayButtonVisibility.self, forKey: .headerPlayButton)) ?? .automatic,
            displayStyle: rawStyle,
            itemLimit: (try? container.decode(Int.self, forKey: .itemLimit)) ?? 12,
            rowCount: (try? container.decode(Int.self, forKey: .rowCount)) ?? 2,
            columnCount: (try? container.decode(Int.self, forKey: .columnCount)) ?? 2,
            coverSize: (try? container.decode(HomeCoverSize.self, forKey: .coverSize)) ?? .large,
            sortOrder: (try? container.decode(HomeFreeformSortOrder.self, forKey: .sortOrder)) ?? .recentlyAdded,
            tapBehavior: (try? container.decode(HomeFreeformTapBehavior.self, forKey: .tapBehavior)) ?? .automatic,
            wideSpan: (try? container.decode(HomeWideSpan.self, forKey: .wideSpan)) ?? .automatic,
            showsPlaylistSongs: (try? container.decode(Bool.self, forKey: .showsPlaylistSongs)) ?? false,
            source: source
        )
    }
}

/// 单套自由首页排版方案。
public struct HomeFreeformScheme: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// 默认隐藏顶部「音乐/电台/有声/播客」筛选胶囊,保持自由画布纯净;用户可按需开启。
    public var showsSpaceFilterBar: Bool
    /// 默认隐藏原首页顶部欢迎轮播,可按需开启。
    public var showsClassicHero: Bool
    /// 是否显示各区块标题栏右侧的播放键(默认开启;关闭时一次性隐藏全部区块右侧播放键,单区块仍可单独覆盖)。
    public var showsHeaderPlayButtons: Bool
    /// 宽画布(iPad 横屏、iPhone Duo 横握、Mac 宽窗口)上区块怎么排。
    public var wideArrangement: HomeWideArrangement
    public var blocks: [HomeFreeformBlock]

    public init(
        id: String = UUID().uuidString,
        name: String,
        showsSpaceFilterBar: Bool = false,
        showsClassicHero: Bool = false,
        showsHeaderPlayButtons: Bool = true,
        wideArrangement: HomeWideArrangement = .automatic,
        blocks: [HomeFreeformBlock] = []
    ) {
        self.id = id
        self.name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        self.showsSpaceFilterBar = showsSpaceFilterBar
        self.showsClassicHero = showsClassicHero
        self.showsHeaderPlayButtons = showsHeaderPlayButtons
        self.wideArrangement = wideArrangement
        self.blocks = Array(blocks.prefix(HomeFreeformPolicy.maximumBlocksPerScheme))
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, showsSpaceFilterBar, showsClassicHero, showsHeaderPlayButtons, wideArrangement, blocks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let blocks = (try? container.decode(ReadableList<HomeFreeformBlock>.self, forKey: .blocks))?.elements ?? []
        self.init(
            id: container.storedID(forKey: .id) ?? "scheme",
            name: (try? container.decode(String.self, forKey: .name)) ?? "",
            showsSpaceFilterBar: (try? container.decode(Bool.self, forKey: .showsSpaceFilterBar)) ?? false,
            showsClassicHero: (try? container.decode(Bool.self, forKey: .showsClassicHero)) ?? false,
            showsHeaderPlayButtons: (try? container.decode(Bool.self, forKey: .showsHeaderPlayButtons)) ?? true,
            wideArrangement: (try? container.decode(HomeWideArrangement.self, forKey: .wideArrangement)) ?? .automatic,
            blocks: StoredItemIdentity.distinct(blocks, by: \.id)
        )
    }

    public func showsPlayButton(for block: HomeFreeformBlock) -> Bool {
        switch block.headerPlayButton {
        case .automatic: showsHeaderPlayButtons
        case .shown: true
        case .hidden: false
        }
    }

    /// 一次性开启或关闭整套方案全部区块的右侧播放键,并清空此前单区块覆盖,后续仍可对单个区块单独开关。
    public mutating func setAllHeaderPlayButtons(_ enabled: Bool) {
        showsHeaderPlayButtons = enabled
        for index in blocks.indices where blocks[index].headerPlayButton != .automatic {
            blocks[index].headerPlayButton = .automatic
        }
    }

    /// 单独开关某一个区块的右侧播放键。
    public mutating func setBlockHeaderPlayButton(_ visible: Bool, blockID: String) {
        guard let index = blocks.firstIndex(where: { $0.id == blockID }) else { return }
        blocks[index].headerPlayButton = (visible == showsHeaderPlayButtons)
            ? .automatic
            : (visible ? .shown : .hidden)
    }
}

/// 自由首页多方案工作区存档(AppStorage + iCloud KVS 同步)。
///
/// 读的时候逐项读:一套方案、一块区块读不出来只少那一项,别的方案照样能用、能切;整份都读不出来才算没有方案。
/// 缺的、重复的编号按位置补成固定的,同一份存档每次读出来都一样。
public struct HomeFreeformWorkspace: Codable, Equatable, Sendable {
    public static let storageKey = "primuse.home.freeformWorkspace.v1"

    public var activeMode: HomeLayoutModeSelection
    public var schemes: [HomeFreeformScheme]

    public init(
        activeMode: HomeLayoutModeSelection = .classic,
        schemes: [HomeFreeformScheme] = []
    ) {
        self.schemes = Array(schemes.prefix(HomeFreeformPolicy.maximumSchemeCount))
        switch activeMode {
        case .classic:
            self.activeMode = .classic
        case .freeform(let id):
            if self.schemes.contains(where: { $0.id == id }) {
                self.activeMode = .freeform(schemeID: id)
            } else {
                self.activeMode = .classic
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case activeMode, schemes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemes = (try? container.decode(ReadableList<HomeFreeformScheme>.self, forKey: .schemes))?.elements ?? []
        self.init(
            activeMode: (try? container.decode(HomeLayoutModeSelection.self, forKey: .activeMode)) ?? .classic,
            schemes: StoredItemIdentity.distinct(schemes, by: \.id)
        )
    }

    public var activeFreeformScheme: HomeFreeformScheme? {
        guard case .freeform(let id) = activeMode else { return nil }
        return schemes.first(where: { $0.id == id })
    }

    public var isFreeformActive: Bool {
        activeFreeformScheme != nil
    }

    public static func decode(_ rawValue: String) -> HomeFreeformWorkspace {
        guard !rawValue.isEmpty,
              let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(HomeFreeformWorkspace.self, from: data) else {
            return HomeFreeformWorkspace()
        }
        return decoded
    }

    public func encoded() -> String {
        if activeMode == .classic && schemes.isEmpty {
            return ""
        }
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
