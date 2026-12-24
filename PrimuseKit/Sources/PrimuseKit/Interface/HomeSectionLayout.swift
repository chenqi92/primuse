import Foundation

/// 首页的一块区域。
///
/// 顺序、显隐与每块的视图方案都按这个枚举存盘,所以它必须留在 Kit 里:
/// 存的是 rawValue,一旦某个 case 消失,用户攒下来的整份配置就解不出来了。
public enum HomeSectionKind: String, CaseIterable, Codable, Identifiable, Sendable {
    /// 「接着听」:音乐、电台、有声各一张接续卡。
    case continueSpaces
    /// 「开始听」:按听歌意图(流行、九十年代、安静一点……)一点就播的卡片行。
    case startListening
    /// 「情景推荐专辑」:按此刻的情景挑一整张专辑,标题随情景变(通勤路上、睡前…)。
    case albumPick
    case continueListening
    case radio
    /// 「在听的书」:听到一半的书。
    case booksInProgress
    /// 「有声书」:书架里挑出来放到首页的书。
    case audiobooks
    /// 「播客更新」:订阅里最近出的单集。默认关着,用播客的人在界面编辑里打开。
    case podcasts
    case quickAccess
    case forYou
    case playlists
    case folders
    case listeningRanking
    case topArtists
    case recentlyAdded
    /// 「最近添加的歌曲」:最近入库的歌,一键从最新的一首放起。
    case recentlyAddedSongs
    case stats
    /// 「MV」:按常听的艺人、新加的挑几支 MV 横着排。曲库里没有 MV 时不出现。
    case musicVideos

    public var id: String { rawValue }

    /// 首页的每一块都能在界面编辑里显隐、排序。
    public var isUserConfigurable: Bool { true }

    /// 横跨音乐、电台、有声三类的区块:只在「全部」里出现,筛到某一类时不画。
    public var isCrossSpace: Bool {
        switch self {
        case .continueSpaces, .radio, .booksInProgress, .audiobooks, .podcasts: true
        default: false
        }
    }

    public var icon: String {
        switch self {
        case .continueSpaces: "arrow.uturn.forward.circle"
        case .startListening: "play.square.stack"
        case .albumPick: "opticaldisc"
        case .continueListening: "play.circle"
        case .radio: "radio.fill"
        case .booksInProgress: "book"
        case .audiobooks: "books.vertical"
        case .podcasts: "antenna.radiowaves.left.and.right"
        case .quickAccess: "pin"
        case .forYou: "sparkles"
        case .playlists: "music.note.list"
        case .folders: "folder"
        case .listeningRanking: "chart.bar.fill"
        case .topArtists: "music.mic"
        case .recentlyAdded: "clock.badge.checkmark"
        case .recentlyAddedSongs: "music.note"
        case .stats: "chart.bar.xaxis"
        case .musicVideos: "play.rectangle.fill"
        }
    }
}

/// 一块区域的呈现方式。
///
/// 同一批内容换个排布,占的竖向空间能差好几倍 —— issue #106 就是「最近添加」
/// 的 2×3 网格一次吃掉六个大方格,把下面的「继续听」挤出首屏。所以方案是
/// 每块各存一份,而不是全局一个开关。
public enum HomeSectionLayoutStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 纵向列表,一行一条,最省横向空间。
    case list
    /// 横向滚动。行数单独配置(1–3 行),不再为「双行」单开一个方案 ——
    /// 双行本来就是横排的一个参数,当成两种排布只会让选项互相打架。
    case carousel
    /// 纵向网格,视觉最重,适合封面本身就是内容的区域。
    case grid

    public var id: String { rawValue }
    public var titleKey: String { "home_layout_" + rawValue }
    public var icon: String {
        switch self {
        case .list: "list.bullet"
        case .carousel: "rectangle.grid.1x2.fill"
        case .grid: "square.grid.3x2.fill"
        }
    }

    /// 老版本把「双行横排」当成独立方案存过。读回来映射成横排 + 2 行,
    /// 而不是让整块配置解不出来退回默认。
    public static let legacyDoubleCarouselRawValue = "carouselDouble"
}

public enum HomeSectionLayoutPolicy {
    /// 哪几块能换方案,以及各自换得动哪些。
    ///
    /// 不是每块都该给选择:统计概览是一张固定卡片,硬塞一个「网格」只会做出
    /// 难看的东西。给不出第二种像样排布的区域就返回空数组 —— 编辑态据此不显示
    /// 方案按钮。听歌排行的两种是「领奖台 + 名次榜」和「大数字封面货架」。
    public static func supportedStyles(for section: HomeSectionKind) -> [HomeSectionLayoutStyle] {
        switch section {
        case .continueListening: [.carousel, .list]
        case .forYou: [.carousel, .list]
        case .playlists: [.list, .carousel, .grid]
        case .topArtists: [.carousel, .grid]
        case .recentlyAdded: [.grid, .carousel, .list]
        case .recentlyAddedSongs: [.carousel, .list, .grid]
        // 横排是一张张宽卡;网格两列铺开;列表左边小画面、右边歌名。
        case .musicVideos: [.carousel, .grid, .list]
        case .quickAccess: [.grid, .carousel]
        case .folders: [.list, .grid, .carousel]
        case .listeningRanking: [.list, .carousel]
        // 意图一多,横着滑找不到想要的那张:默认两列(iPad 四列)铺开,横排留作选项。
        case .startListening: [.grid, .carousel]
        case .continueSpaces, .albumPick, .radio, .booksInProgress, .audiobooks, .podcasts, .stats: []
        }
    }

    /// 默认维持首页原本的样子 —— 用户没动过的区域不应该因为上了这套机制就变样。
    public static func defaultStyle(for section: HomeSectionKind) -> HomeSectionLayoutStyle {
        supportedStyles(for: section).first ?? .list
    }

    public static func isConfigurable(_ section: HomeSectionKind) -> Bool {
        supportedStyles(for: section).count > 1
    }

    /// 横排的行数范围。只有横排才有行数可言。
    public static func rowsRange(
        for section: HomeSectionKind,
        style: HomeSectionLayoutStyle
    ) -> ClosedRange<Int>? {
        guard style == .carousel, supportedStyles(for: section).contains(.carousel) else { return nil }
        // 排行的货架靠大数字读名次,叠成多行之后名次是先横着数还是先竖着数就说不清了。
        // MV 卡一张就有半屏宽,叠成多行一块就占掉大半屏。
        guard section != .listeningRanking, section != .musicVideos else { return nil }
        return 1...3
    }

    /// 继续听原本就是双行,换成「横排 + 行数」之后默认值要维持原样。最近添加的歌曲是同样的小条,也是两行。
    public static func defaultRows(for section: HomeSectionKind) -> Int {
        section == .continueListening || section == .recentlyAddedSongs ? 2 : 1
    }

    /// 手机横屏下横排最多铺几行。
    public static let compactHeightRowLimit = 1

    /// 这次渲染真正用几行。
    ///
    /// 行数是用户显式设过并存盘的,横屏不能替他改存档 —— 只在渲染时夹:
    /// 一行横排光行高就有一百五十点上下,三行叠起来超过手机横屏整个视口,
    /// 后面的区块一个也露不出来。设置页读的仍是存下来的值。
    public static func renderedRowCount(configured: Int, isCompactHeight: Bool) -> Int {
        let bounded = max(configured, 1)
        guard isCompactHeight else { return bounded }
        return min(bounded, compactHeightRowLimit)
    }

    /// 可以自定义条目数的区域及其范围。
    ///
    /// 上限受首页快照本身的取数上限约束 —— 调到比快照更多没有意义,只会让用户
    /// 以为设置没生效。文件夹另有自己的条目数设置,不在这里重复一份。收藏不设上限之后,
    /// 首页收藏区摆几项就在这里调。
    public static func itemCountRange(for section: HomeSectionKind) -> ClosedRange<Int>? {
        switch section {
        case .continueListening: 4...24
        case .playlists: 3...30
        case .topArtists: 4...20
        case .recentlyAdded: 4...24
        case .recentlyAddedSongs: 4...30
        case .forYou: 3...12
        // 列表:展开后最多列到第几名,调到 5 及以下就是不提供展开。横排:货架铺到第几名。
        case .listeningRanking: 0...20
        case .radio: 4...30
        case .booksInProgress: 2...20
        case .audiobooks: 3...30
        case .podcasts: 3...30
        // 铺开时是收起状态放几张,其余点「展开」;横排时是一共放几张。
        case .startListening: 2...24
        // 一张是原来的大卡片,多张时横着滑。
        case .albumPick: AlbumPickBatchPolicy.visibleCountRange
        case .quickAccess: 3...30
        case .musicVideos: 3...24
        case .folders, .stats, .continueSpaces: nil
        }
    }

    /// 用户没设过条目数时的基准值，各种样式都一样的那几块直接用它。
    ///
    /// 专辑、歌单、歌曲、艺人这几块还看样式与尺寸类（iPad 一行放得下更多），见
    /// `defaultItemCount(for:style:usesPadMetrics:)`；铺成网格的在宽画布上会补满最后
    /// 一行，编辑条上写的是补满以后的数（`HomeGridPolicy.automaticItemCount`）。
    public static func defaultItemCount(for section: HomeSectionKind) -> Int {
        switch section {
        case .continueListening: 12
        case .playlists: 4
        case .topArtists: 8
        case .recentlyAdded: 6
        case .recentlyAddedSongs: 12
        case .forYou: 5
        case .listeningRanking: 20
        case .radio: 12
        case .booksInProgress: 12
        case .audiobooks: 10
        case .podcasts: 10
        case .startListening: 6
        case .albumPick: 1
        // 网格是三列,三行正好九个。
        case .quickAccess: 9
        case .musicVideos: 10
        case .folders, .stats, .continueSpaces: 0
        }
    }

    /// 这块此刻的排布里有没有能调大小的封面卡。
    ///
    /// 只算边长固定、各块共用一套尺寸(`HomeCoverCardMetrics`)的封面卡:接着听、电台、书、播客
    /// 一直是横排卡片;歌单、文件夹的横排与网格都按卡片边长排(网格的列宽就是卡片宽)。
    /// 列表没有封面卡;「最近添加」的网格按列宽铺满;开始听是色块;排行、艺人、收藏、为你推荐
    /// 各有自己的尺寸 —— 这些都不给选项,编辑态据此不显示封面大小按钮。
    public static func supportsCoverSize(_ section: HomeSectionKind, style: HomeSectionLayoutStyle) -> Bool {
        switch section {
        case .continueSpaces, .radio, .booksInProgress, .audiobooks, .podcasts: true
        case .playlists, .folders: style != .list
        case .recentlyAdded: style == .carousel
        case .startListening, .albumPick, .continueListening, .quickAccess, .forYou,
             .listeningRanking, .topArtists, .stats, .musicVideos, .recentlyAddedSongs: false
        }
    }

    /// 铺开网格的列数范围。只有「开始听」的网格:手机竖着拿时可选 1–4 列;
    /// 更宽的画布(iPad、横屏、Mac)照旧按宽度分列,见 `ListeningIntentShelfPolicy.gridColumns`。
    public static func columnsRange(
        for section: HomeSectionKind,
        style: HomeSectionLayoutStyle
    ) -> ClosedRange<Int>? {
        guard section == .startListening, style == .grid else { return nil }
        return ListeningIntentShelfPolicy.narrowGridColumnRange
    }

    /// 没调过列数时的列数,就是原来手机上按宽度分出来的两列。
    public static func defaultColumns(for section: HomeSectionKind) -> Int {
        ListeningIntentShelfPolicy.gridColumnRange.lowerBound
    }

    /// 把存下来的值夹回该区域真正支持的范围。
    ///
    /// 存盘的是字符串,后续版本删掉某个方案、或某块不再支持某个方案时,旧值必须
    /// 退回默认而不是让界面渲染出一个不存在的排布。
    public static func resolved(
        _ style: HomeSectionLayoutStyle?,
        for section: HomeSectionKind
    ) -> HomeSectionLayoutStyle {
        guard let style, supportedStyles(for: section).contains(style) else {
            return defaultStyle(for: section)
        }
        return style
    }
}

/// 首页冷启动骨架画哪几块。
///
/// 骨架照用户自己排的版面画:关掉的区块不画,挪到前面的在骨架里也在前面,内容换上来时
/// 不会整页变个样子。只画到填满一屏 —— 首屏以下的块看不见,多画只是多算布局。
/// 手机、iPad 与 Mac 首页共用,区块类型各自传进来。
public enum HomeLoadingSkeletonPolicy {
    /// 视口还没量到(首页刚出现那一帧)时按这个高度估。
    public static let unmeasuredViewportHeight: Double = 900

    /// 按 `order` 的先后挑出要画的区块,累计估高到 `availableHeight` 为止;
    /// 越过这条线的那一块也画上,首屏底部不会空一截。
    public static func sections<Section>(
        in order: [Section],
        isShown: (Section) -> Bool,
        estimatedHeight: (Section) -> Double,
        spacing: Double,
        availableHeight: Double
    ) -> [Section] {
        let budget = availableHeight.isFinite && availableHeight > 0
            ? availableHeight
            : unmeasuredViewportHeight
        var result: [Section] = []
        var used = 0.0
        for section in order where isShown(section) {
            guard used < budget else { break }
            if !result.isEmpty { used += spacing }
            result.append(section)
            used += max(estimatedHeight(section), 0)
        }
        return result
    }
}

/// 首页「收藏」横排的列宽。
///
/// 条目很窄(图标 52 点),一屏放得下四五列;按固定宽度从左排,列数一少右边就空出一大截,
/// 和左边的留白对不上。这里按视口宽度排下整数列,把余下的宽度分给每一列:
/// 第一列图标离左边与最后一列图标离右边一样远,往后滑也是一整屏一整屏地停。
/// 列间距与左右留白一样宽,屏幕外的下一列正好从右边缘开始,不会露出一条说明文字的残边。
public struct HomeQuickAccessCarouselMetrics: Equatable, Sendable {
    /// 左右留白,与首页其它区块一致。
    public static let inset: Double = 20
    public static let spacing: Double = inset
    /// 一列至少这么宽:放得下 52 点图标和四五个字的说明;375 点宽的手机也排得下四列。
    public static let minimumItemWidth: Double = 66
    /// 还没量到视口时的列宽,即改动前的固定宽度。
    public static let unmeasuredItemWidth: Double = 76

    /// 一屏排几列。
    public let columnsPerScreen: Int
    public let itemWidth: Double

    /// 还没量到视口(宽度为 0)时按改动前的固定宽度排。
    public init(viewportWidth: Double) {
        let usable = viewportWidth - Self.inset * 2
        guard usable >= Self.minimumItemWidth else {
            columnsPerScreen = 1
            itemWidth = Self.unmeasuredItemWidth
            return
        }
        let columns = max(1, Int(((usable + Self.spacing) / (Self.minimumItemWidth + Self.spacing)).rounded(.down)))
        columnsPerScreen = columns
        itemWidth = (usable - Self.spacing * Double(columns - 1)) / Double(columns)
    }

    /// 实际铺几行。`rows` 是用户设的上限;条目不够一屏时行数跟着收:只收藏两本书时它们并排在
    /// 第一行,而不是一列两行(#155)。
    public static func renderedRowCount(itemCount: Int, rows: Int, columnsPerScreen: Int) -> Int {
        let columns = max(columnsPerScreen, 1)
        let needed = (max(itemCount, 0) + columns - 1) / columns
        return max(1, min(max(rows, 1), needed))
    }

    /// `LazyHGrid` 按列填格(第一列从上到下,再第二列),人读的却是先横后竖:8 项两行时第一行
    /// 会是 1、3、5、7,看起来和收藏里排的顺序对不上。这里把条目下标换成按列填充时每个格子该放
    /// 第几项:一屏一页、页内先横后竖,翻到下一屏仍从第一行接着读。
    ///
    /// 页内空着的格子是 nil,必须占位,否则后面的条目会顶到上一行;末尾连着的 nil 去掉。
    /// 行数先按 `renderedRowCount(itemCount:rows:columnsPerScreen:)` 收过再排,调用方画网格时用同一个行数。
    /// 例:5 项、2 行、一屏 4 列 → [0, 4, 1, nil, 2, nil, 3];2 项、2 行、4 列 → 实际一行 → [0, 1]。
    public static func cellOrder(itemCount: Int, rows: Int, columnsPerScreen: Int) -> [Int?] {
        let count = max(itemCount, 0)
        guard count > 0 else { return [] }
        let columns = max(columnsPerScreen, 1)
        let rows = renderedRowCount(itemCount: count, rows: rows, columnsPerScreen: columns)
        let perPage = rows * columns
        let pages = (count + perPage - 1) / perPage
        var cells: [Int?] = []
        cells.reserveCapacity(pages * perPage)
        for page in 0..<pages {
            for column in 0..<columns {
                for row in 0..<rows {
                    let index = page * perPage + row * columns + column
                    cells.append(index < count ? index : nil)
                }
            }
        }
        while let last = cells.last, last == nil {
            cells.removeLast()
        }
        return cells
    }
}

/// 首页封面卡大一档还是小一档。按 rawValue 存盘,case 名不能改。
public enum HomeCoverSize: String, CaseIterable, Codable, Identifiable, Sendable {
    case large
    case small

    public var id: String { rawValue }
}

public enum SpokenWordContinueStyle: String, CaseIterable, Identifiable, Sendable {
    case carousel
    case featured
    case list

    public var id: String { rawValue }
    public var titleKey: String { "spoken_word_continue_style_" + rawValue }
    public var supportsCoverSize: Bool { self != .list }
    public var icon: String {
        switch self {
        case .carousel: "rectangle.grid.1x2.fill"
        case .featured: "rectangle.topthird.inset.filled"
        case .list: "list.bullet"
        }
    }
}

/// 每块区域选定的方案。整体作为一个 JSON 字符串存进 AppStorage。
public struct HomeSectionLayoutConfiguration: Codable, Equatable, Sendable {
    public static let storageKey = "primuse.home.sectionLayout.v1"

    /// key 是 HomeSectionKind.rawValue,value 是 HomeSectionLayoutStyle.rawValue。
    /// 只存用户改过的区域,没有条目就按默认走。
    public var styles: [String: String]

    /// 用户自定义的显示条目数,同样只存改过的。没有条目时由界面按当前尺寸类
    /// 给默认值 —— iPad 一行放得下更多,默认值本就该和 iPhone 不同。
    public var itemCounts: [String: Int]

    /// 横排的行数,同样只存改过的。
    public var rows: [String: Int]

    /// 铺开网格的列数(手机竖着拿时用),同样只存改过的。
    public var columns: [String: Int]

    /// 各块的封面大小(`HomeCoverSize.rawValue`),同样只存和跟随值不同的。
    public var coverSizes: [String: String]

    public init(
        styles: [String: String] = [:],
        itemCounts: [String: Int] = [:],
        rows: [String: Int] = [:],
        columns: [String: Int] = [:],
        coverSizes: [String: String] = [:]
    ) {
        self.styles = styles
        self.itemCounts = itemCounts
        self.rows = rows
        self.columns = columns
        self.coverSizes = coverSizes
    }

    public func columnCount(for section: HomeSectionKind) -> Int {
        let style = style(for: section)
        let fallback = HomeSectionLayoutPolicy.defaultColumns(for: section)
        guard let range = HomeSectionLayoutPolicy.columnsRange(for: section, style: style) else { return fallback }
        let stored = columns[section.rawValue] ?? fallback
        return min(max(stored, range.lowerBound), range.upperBound)
    }

    /// 选回默认列数时删掉条目,以后调整默认值,没主动改过的人跟着走。
    public mutating func setColumnCount(_ count: Int, for section: HomeSectionKind) {
        let style = style(for: section)
        guard let range = HomeSectionLayoutPolicy.columnsRange(for: section, style: style) else { return }
        let clamped = min(max(count, range.lowerBound), range.upperBound)
        if clamped == HomeSectionLayoutPolicy.defaultColumns(for: section) {
            columns.removeValue(forKey: section.rawValue)
        } else {
            columns[section.rawValue] = clamped
        }
    }

    /// 编辑态点一下列数按钮就换下一档,到头回到最少。
    public mutating func advanceColumnCount(for section: HomeSectionKind) {
        let style = style(for: section)
        guard let range = HomeSectionLayoutPolicy.columnsRange(for: section, style: style) else { return }
        let current = columnCount(for: section)
        setColumnCount(current >= range.upperBound ? range.lowerBound : current + 1, for: section)
    }

    /// 这块的封面大小。没单独调过的块跟着 `following`:老版本整个首页只有一个大小,
    /// 调过的人升级之后各块仍是那个大小。
    public func coverSize(for section: HomeSectionKind, following: HomeCoverSize = .large) -> HomeCoverSize {
        coverSizes[section.rawValue].flatMap(HomeCoverSize.init(rawValue:)) ?? following
    }

    public var booksInProgressStyle: SpokenWordContinueStyle {
        get {
            styles[HomeSectionKind.booksInProgress.rawValue]
                .flatMap(SpokenWordContinueStyle.init(rawValue:)) ?? .carousel
        }
        set {
            styles[HomeSectionKind.booksInProgress.rawValue] = newValue.rawValue
        }
    }

    public func supportsCoverSize(for section: HomeSectionKind) -> Bool {
        section == .booksInProgress ? booksInProgressStyle.supportsCoverSize
            : section == .topArtists ? artistCardsHaveCoverSize
            : HomeSectionLayoutPolicy.supportsCoverSize(section, style: style(for: section))
    }

    /// 选成跟随值时删掉条目,只存这块与众不同的那一份。
    public mutating func setCoverSize(
        _ size: HomeCoverSize,
        for section: HomeSectionKind,
        following: HomeCoverSize = .large
    ) {
        if size == following {
            coverSizes.removeValue(forKey: section.rawValue)
        } else {
            coverSizes[section.rawValue] = size.rawValue
        }
    }

    public func rowCount(for section: HomeSectionKind) -> Int {
        let style = style(for: section)
        guard let range = HomeSectionLayoutPolicy.rowsRange(for: section, style: style) else { return 1 }
        let stored = rows[section.rawValue] ?? HomeSectionLayoutPolicy.defaultRows(for: section)
        return min(max(stored, range.lowerBound), range.upperBound)
    }

    public mutating func setRowCount(_ count: Int, for section: HomeSectionKind) {
        let style = style(for: section)
        guard let range = HomeSectionLayoutPolicy.rowsRange(for: section, style: style) else { return }
        rows[section.rawValue] = min(max(count, range.lowerBound), range.upperBound)
    }

    /// 用户没设过就返回 nil,由调用方决定默认值。
    public func itemCount(for section: HomeSectionKind) -> Int? {
        guard let range = HomeSectionLayoutPolicy.itemCountRange(for: section),
              let stored = itemCounts[section.rawValue] else { return nil }
        return min(max(stored, range.lowerBound), range.upperBound)
    }

    public mutating func setItemCount(_ count: Int, for section: HomeSectionKind) {
        guard let range = HomeSectionLayoutPolicy.itemCountRange(for: section) else { return }
        itemCounts[section.rawValue] = min(max(count, range.lowerBound), range.upperBound)
    }

    /// 恢复到「跟随默认」而不是写死一个数字。
    public mutating func clearItemCount(for section: HomeSectionKind) {
        itemCounts.removeValue(forKey: section.rawValue)
    }

    public func style(for section: HomeSectionKind) -> HomeSectionLayoutStyle {
        let stored = styles[section.rawValue]
        // 老存档里的「双行横排」现在是横排 + 2 行。
        let parsed = stored == HomeSectionLayoutStyle.legacyDoubleCarouselRawValue
            ? HomeSectionLayoutStyle.carousel
            : stored.flatMap(HomeSectionLayoutStyle.init(rawValue:))
        return HomeSectionLayoutPolicy.resolved(parsed, for: section)
    }

    /// 选回默认值时把条目删掉,而不是写一条等于默认的记录 —— 这样以后调整默认值,
    /// 没主动改过的用户会跟着走。
    public mutating func setStyle(_ style: HomeSectionLayoutStyle, for section: HomeSectionKind) {
        guard HomeSectionLayoutPolicy.supportedStyles(for: section).contains(style) else { return }
        if style == HomeSectionLayoutPolicy.defaultStyle(for: section) {
            styles.removeValue(forKey: section.rawValue)
        } else {
            styles[section.rawValue] = style.rawValue
        }
    }

    /// 在该区域支持的方案里向后轮换一格 —— 编辑态点一下方案按钮就换下一种。
    public mutating func advanceStyle(for section: HomeSectionKind) {
        let options = HomeSectionLayoutPolicy.supportedStyles(for: section)
        guard options.count > 1 else { return }
        let current = style(for: section)
        let next = options[((options.firstIndex(of: current) ?? 0) + 1) % options.count]
        setStyle(next, for: section)
    }

    // 老版本存下来的 JSON 没有 itemCounts、columns、coverSizes 字段,缺省解成空字典而不是整份作废;
    // 哪一项写坏了也只丢那一项。老版本读到新加的字段时直接忽略,方案、行数、条目数照常认。
    private enum CodingKeys: String, CodingKey { case styles, itemCounts, rows, columns, coverSizes }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let storedStyles = (try? container.decodeIfPresent([String: String].self, forKey: .styles)) ?? [:]
        itemCounts = (try? container.decodeIfPresent([String: Int].self, forKey: .itemCounts)) ?? [:]
        columns = (try? container.decodeIfPresent([String: Int].self, forKey: .columns)) ?? [:]
        coverSizes = (try? container.decodeIfPresent([String: String].self, forKey: .coverSizes)) ?? [:]
        var migratedRows = (try? container.decodeIfPresent([String: Int].self, forKey: .rows)) ?? [:]
        // 把老的「双行横排」就地迁成横排 + 2 行,之后写回去的就是新格式。
        var migratedStyles: [String: String] = [:]
        for (key, value) in storedStyles {
            if value == HomeSectionLayoutStyle.legacyDoubleCarouselRawValue {
                migratedStyles[key] = HomeSectionLayoutStyle.carousel.rawValue
                if migratedRows[key] == nil { migratedRows[key] = 2 }
            } else {
                migratedStyles[key] = value
            }
        }
        styles = migratedStyles
        rows = migratedRows
    }

    public static func decode(_ rawValue: String) -> Self {
        guard let data = rawValue.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return decoded
    }

    public func encoded() -> String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

public struct HomeSubtabPresentation: Equatable, Sendable {
    public static let pullDownKey = "primuse.home.subtabs.pullDown.v1"
    public static let doubleTapKey = "primuse.home.subtabs.doubleTap.v1"

    public var pullDown: Bool
    public var doubleTap: Bool

    public init(pullDown: Bool = false, doubleTap: Bool = false) {
        self.pullDown = pullDown
        self.doubleTap = doubleTap
    }

    public var usesGestures: Bool { pullDown || doubleTap }

    public func isVisible(enabled: Bool, expanded: Bool) -> Bool {
        enabled && (!usesGestures || expanded)
    }

    public static func acceptsPull(translationX: Double, translationY: Double) -> Bool {
        abs(translationY) >= 28 && abs(translationY) > abs(translationX) * 1.5
    }
}

/// 首页顶上筛选胶囊(音乐、电台、有声、播客)的顺序、显隐与显示方式。
///
/// 没调过时(存空串)每颗胶囊跟着首页编辑里对应区块的开关走:关掉「电台」那块,电台胶囊也收起,
/// 和改版前一样。在「顶部切换」里调过一次之后,顺序与显隐就只认这里,区块收起了胶囊照样常驻。
/// 整份存成一个 JSON 字符串,按 rawValue 存盘,所以 `ListeningSpace` 的 case 名不能改:
/// 读回来认不出的名字只丢那一项。
///
/// 显示方式(`labelStyle`)和显隐互不牵连:只改了显示方式、显隐仍跟着区块走时,存的 JSON 里
/// 只有 `labelStyle`、没有 `order`,不认识这个字段的老版本解不出来,照旧当成跟着区块走。
public struct HomeFilterBarConfiguration: Equatable, Sendable {
    public static let storageKey = "primuse.home.filterBar.v1"
    public static let showsLibrarySectionsKey = "primuse.home.showsLibrarySections.v1"

    public static let defaultOrder: [ListeningSpace] = [.music, .radio, .spokenWord, .podcast, .ambient]

    /// 没调过:默认顺序,显隐跟着区块开关。
    public static let followingSections = HomeFilterBarConfiguration(
        order: defaultOrder,
        hidden: [],
        followsSections: true
    )

    /// 全部胶囊,按用户排的顺序(含收起的)。
    public private(set) var order: [ListeningSpace]
    /// 调过之后收起的胶囊;跟着区块开关走时不用。
    public private(set) var hidden: Set<ListeningSpace>
    /// 还没调过:显隐跟着首页区块的开关。
    public private(set) var followsSections: Bool
    /// 胶囊怎么写:自动(按宽度退让)或固定一种写法。和显隐、顺序无关。
    public var labelStyle: HomeFilterBarLabelStyle
    public var appearance: HomeFilterBarAppearance
    public var swipeEnabled: Bool
    public var monochrome: Bool

    public init(
        order: [ListeningSpace],
        hidden: Set<ListeningSpace>,
        followsSections: Bool = false,
        labelStyle: HomeFilterBarLabelStyle = .automatic,
        appearance: HomeFilterBarAppearance = .classic,
        swipeEnabled: Bool = true,
        monochrome: Bool = false
    ) {
        self.order = Self.completedOrder(order)
        self.hidden = followsSections ? [] : hidden
        self.followsSections = followsSections
        self.labelStyle = labelStyle
        self.appearance = appearance
        self.swipeEnabled = swipeEnabled
        self.monochrome = monochrome
    }

    // MARK: 存取

    public static func decode(_ rawValue: String) -> HomeFilterBarConfiguration {
        guard !rawValue.isEmpty,
              let data = rawValue.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            return .followingSections
        }
        // 认不出的显示方式(新版本加的)按自动算,不连累顺序与显隐。
        let labelStyle = stored.labelStyle.flatMap(HomeFilterBarLabelStyle.init(rawValue:)) ?? .automatic
        let appearance = stored.appearance.flatMap(HomeFilterBarAppearance.init(rawValue:)) ?? .classic
        let swipeEnabled = stored.swipeEnabled ?? true
        let monochrome = stored.monochrome ?? false
        // 没有 order:只改过显示方式,显隐仍跟着区块走。
        guard let storedOrder = stored.order else {
            return HomeFilterBarConfiguration(
                order: defaultOrder,
                hidden: [],
                followsSections: true,
                labelStyle: labelStyle,
                appearance: appearance,
                swipeEnabled: swipeEnabled,
                monochrome: monochrome
            )
        }
        return HomeFilterBarConfiguration(
            order: storedOrder.compactMap(ListeningSpace.init(rawValue:)),
            hidden: Set((stored.hidden ?? []).compactMap(ListeningSpace.init(rawValue:))),
            labelStyle: labelStyle,
            appearance: appearance,
            swipeEnabled: swipeEnabled,
            monochrome: monochrome
        )
    }

    /// 跟着区块开关走、显示方式也是自动时编成空串:「恢复」之后又回到跟着区块走。
    /// 显示方式是自动时不写这个字段,调过顺序的老数据存回去不多出东西。
    public func encoded() -> String {
        let storedLabelStyle = labelStyle == .automatic ? nil : labelStyle.rawValue
        let storedAppearance = appearance == .classic ? nil : appearance.rawValue
        let storedSwipeEnabled: Bool? = swipeEnabled ? nil : false
        let storedMonochrome: Bool? = monochrome ? true : nil
        let stored: Stored
        if followsSections {
            guard storedLabelStyle != nil || storedAppearance != nil || storedSwipeEnabled != nil || storedMonochrome != nil else { return "" }
            stored = Stored(order: nil, hidden: nil, labelStyle: storedLabelStyle,
                            appearance: storedAppearance, swipeEnabled: storedSwipeEnabled,
                            monochrome: storedMonochrome)
        } else {
            stored = Stored(
                order: order.map(\.rawValue),
                hidden: order.filter { hidden.contains($0) }.map(\.rawValue),
                labelStyle: storedLabelStyle,
                appearance: storedAppearance,
                swipeEnabled: storedSwipeEnabled,
                monochrome: storedMonochrome
            )
        }
        guard let data = try? JSONEncoder().encode(stored) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// 老版本只认 `order` 与 `hidden` 两个必有字段;`labelStyle` 是后加的,缺省为自动。
    private struct Stored: Codable {
        var order: [String]?
        var hidden: [String]?
        var labelStyle: String?
        var appearance: String?
        var swipeEnabled: Bool?
        var monochrome: Bool?
    }

    // MARK: 查询

    /// 这颗胶囊打没打开。`sectionShown` 是首页对应区块的开关(音乐恒为开),只在没调过时用。
    public func isShown(_ space: ListeningSpace, sectionShown: (ListeningSpace) -> Bool) -> Bool {
        followsSections ? sectionShown(space) : !hidden.contains(space)
    }

    /// 顶上真正出现的胶囊:打开的、且这一类当下能筛出东西来的(有声要真有有声内容)。
    /// 只剩一颗时整排不出现:一颗胶囊筛不出别的。
    public func visibleSpaces(
        sectionShown: (ListeningSpace) -> Bool,
        isAvailable: (ListeningSpace) -> Bool
    ) -> [ListeningSpace] {
        let spaces = order.filter { isShown($0, sectionShown: sectionShown) && isAvailable($0) }
        return spaces.count > 1 ? spaces : []
    }

    // MARK: 修改

    /// 第一次调整时把跟着区块开关算出来的显隐落成自己的一份,往后与区块无关。
    public func customized(sectionShown: (ListeningSpace) -> Bool) -> HomeFilterBarConfiguration {
        guard followsSections else { return self }
        return HomeFilterBarConfiguration(
            order: order,
            hidden: Set(order.filter { !sectionShown($0) }),
            labelStyle: labelStyle,
            appearance: appearance,
            swipeEnabled: swipeEnabled,
            monochrome: monochrome
        )
    }

    /// 「跟随首页区块」:顺序与显隐交回区块开关,显示方式留着。
    public func followingSectionsAgain() -> HomeFilterBarConfiguration {
        HomeFilterBarConfiguration(
            order: Self.defaultOrder,
            hidden: [],
            followsSections: true,
            labelStyle: labelStyle,
            appearance: appearance,
            swipeEnabled: swipeEnabled,
            monochrome: monochrome
        )
    }

    /// 调用方先 `customized(sectionShown:)`:跟着区块走的那份没有自己的显隐可改。
    public mutating func setShown(_ shown: Bool, for space: ListeningSpace) {
        assert(!followsSections, "call customized(sectionShown:) first")
        followsSections = false
        if shown {
            hidden.remove(space)
        } else {
            hidden.insert(space)
        }
    }

    /// 列表拖动排序(`onMove`)的偏移。
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        assert(!followsSections, "call customized(sectionShown:) first")
        followsSections = false
        let moving = source.sorted().compactMap { order.indices.contains($0) ? order[$0] : nil }
        guard !moving.isEmpty else { return }
        let before = order[..<min(max(destination, 0), order.count)].filter { !moving.contains($0) }.count
        var remaining = order.filter { !moving.contains($0) }
        remaining.insert(contentsOf: moving, at: before)
        order = remaining
    }

    // MARK: 归一

    /// 去重,再把存盘里没有的胶囊(新版本加的)插回默认顺序里它前一个邻居的后面。
    private static func completedOrder(_ stored: [ListeningSpace]) -> [ListeningSpace] {
        var seen = Set<ListeningSpace>()
        var order = stored.filter { seen.insert($0).inserted }
        for (defaultIndex, space) in defaultOrder.enumerated() where !seen.contains(space) {
            let anchor = defaultOrder[..<defaultIndex].reversed().first { seen.contains($0) }
            let insertAt = anchor.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            order.insert(space, at: insertAt)
            seen.insert(space)
        }
        return order
    }
}

/// 顶部切换的胶囊怎么写。存的是 rawValue,case 名不能改。
public enum HomeFilterBarLabelStyle: String, CaseIterable, Sendable {
    /// 放得下就图标加文字;放不下时选中那颗仍完整,其余先只留文字、再只留图标。
    case automatic
    case iconAndTitle
    case iconOnly
    case titleOnly
}

public enum HomeFilterBarAppearance: String, CaseIterable, Sendable {
    case classic, inlineTitle, underline, segmented, icons, kinetic, tuner, sleeves
}

public enum HomeFilterPagingPolicy {
    /// 综合首页从两侧进入可见序列的首尾；栏目首尾相接，沿用用户排序并跳过隐藏项。
    public static func neighbor(
        in spaces: [ListeningSpace], selection: ListeningSpace?, forward: Bool
    ) -> ListeningSpace? {
        guard spaces.count > 1 else { return nil }
        guard let selection, let index = spaces.firstIndex(of: selection) else {
            return forward ? spaces.first : spaces.last
        }
        return spaces[(index + (forward ? 1 : -1) + spaces.count) % spaces.count]
    }

    public static func progress(translation: Double, width: Double) -> Double {
        guard width.isFinite, width > 0, translation.isFinite else { return 0 }
        return min(abs(translation) / width, 1)
    }
}

/// 一颗胶囊此刻画成什么样。
public enum HomeFilterBarChipContent: String, CaseIterable, Sendable {
    case iconAndTitle
    case titleOnly
    case iconOnly

    public var showsIcon: Bool { self != .titleOnly }
    public var showsTitle: Bool { self != .iconOnly }
}

/// 顶部切换按这一排实际有多宽,给每颗胶囊挑写法。
///
/// 胶囊一律按自己不折行、不截字时的宽度摆,挤不下的部分横向滚动,所以这里只决定写法:
/// 自动时依次试「全部图标加文字」「选中的图标加文字、其余只留文字」「选中的图标加文字、其余只留图标」,
/// 取第一种整排放得下的;都放不下(特大字号)时用最后一种,剩下的交给横向滚动。
/// 选中的那颗在自动时永远是图标加文字。挑写法看的是各写法的固有宽度,与眼下摆出来的样子无关,
/// 不会因为换了写法又量出另一个结果来回跳。固定写法时所有胶囊都照那一种写。
public enum HomeFilterBarFitPolicy {
    /// 自动时依次尝试的排法:选中那颗之外的胶囊用哪种写法。
    static let automaticSteps: [HomeFilterBarChipContent] = [.iconAndTitle, .titleOnly, .iconOnly]

    /// - Parameters:
    ///   - availableWidth: 这一排能用的宽度(已扣掉两侧留白);还没量到时传 nil。
    ///   - spacing: 胶囊之间的间距。
    ///   - chipWidth: 某颗胶囊用某种写法、选中或未选中时不折行的宽度;还没量到时返回 nil。
    /// - Returns: 每颗胶囊的写法。还没量全时按改版前的样子,全部图标加文字。
    public static func contents(
        spaces: [ListeningSpace],
        selection: ListeningSpace?,
        labelStyle: HomeFilterBarLabelStyle,
        availableWidth: Double?,
        spacing: Double,
        chipWidth: (ListeningSpace, HomeFilterBarChipContent, Bool) -> Double?
    ) -> [ListeningSpace: HomeFilterBarChipContent] {
        func uniform(_ content: HomeFilterBarChipContent) -> [ListeningSpace: HomeFilterBarChipContent] {
            Dictionary(uniqueKeysWithValues: spaces.map { ($0, content) })
        }

        switch labelStyle {
        case .iconAndTitle: return uniform(.iconAndTitle)
        case .iconOnly: return uniform(.iconOnly)
        case .titleOnly: return uniform(.titleOnly)
        case .automatic: break
        }

        guard let availableWidth, availableWidth > 0 else { return uniform(.iconAndTitle) }
        let gaps = spacing * Double(max(spaces.count - 1, 0))
        var lastStep: [ListeningSpace: HomeFilterBarChipContent] = uniform(.iconAndTitle)
        for others in automaticSteps {
            var step: [ListeningSpace: HomeFilterBarChipContent] = [:]
            var total = gaps
            for space in spaces {
                let isSelected = space == selection
                let content: HomeFilterBarChipContent = isSelected ? .iconAndTitle : others
                guard let width = chipWidth(space, content, isSelected) else { return uniform(.iconAndTitle) }
                step[space] = content
                total += width
            }
            // 半个点的余量:量出来的理想宽度与实际摆放的宽度会差一点浮点零头。
            if total <= availableWidth + 0.5 { return step }
            lastStep = step
        }
        return lastStep
    }
}

/// 首页筛到电台、有声、播客那一面时,左右划一下回到「全部」(#320)。
///
/// 只认明显横着起手的一划,竖着走留给页面滚动;按住停了一会儿才动的(长按菜单、书架拖动排序)不接。
/// 往左往右一样:划得够远,或者够快又不是太短,就退出;松手前往回拉得快算反悔。
public enum HomeFaceSwipePolicy {
    /// 横向至少是纵向的这么多倍才算横划。
    public static let horizontalDominanceRatio = 1.6
    /// 手指刚动时,动了这么远或这么快才判断方向。
    public static let minimumIntentDistance = 10.0
    public static let minimumIntentVelocity = 60.0
    /// 按下后过了这么久才开始动,是长按或拖动排序,不算划。
    public static let maximumHoldBeforeMove: Double = 0.35
    /// 退出:划过这么远,或者划得这么快且至少划过 `flickMinimumDistance`。
    public static let exitDistance = 96.0
    public static let exitVelocity = 700.0
    public static let flickMinimumDistance = 40.0
    /// 松手前往回拉得这么快,算是反悔了。
    public static let reversalVelocity = 120.0

    /// 手指刚动时:横着走、而且不是按住一会儿才动,才接手。
    public static func shouldBegin(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double,
        heldBeforeMove: Double
    ) -> Bool {
        guard heldBeforeMove < maximumHoldBeforeMove else { return false }
        let distance = hypot(translationX, translationY)
        let speed = hypot(velocityX, velocityY)
        guard distance >= minimumIntentDistance || speed >= minimumIntentVelocity else { return false }
        let usesVelocity = speed >= minimumIntentVelocity
        let horizontal = abs(usesVelocity ? velocityX : translationX)
        let vertical = abs(usesVelocity ? velocityY : translationY)
        return horizontal >= max(1, vertical * horizontalDominanceRatio)
    }

    /// 松手时退不退出这一面。
    public static func exits(translationX: Double, velocityX: Double) -> Bool {
        let distance = abs(translationX)
        if translationX * velocityX < 0, abs(velocityX) >= reversalVelocity { return false }
        return distance >= exitDistance || (abs(velocityX) >= exitVelocity && distance >= flickMinimumDistance)
    }
}

public struct HomeOverviewPullPolicy: Sendable {
    public static let activationDistance: Double = 64
    public static let holdDuration: TimeInterval = 0.4 // 短拉仍是刷新,再短就容易把刷新误当成返回(#477)

    public private(set) var holdStartedAt: TimeInterval?
    public private(set) var suppressesRefresh = false
    private var wasInteracting = false
    private var didTrigger = false

    public init() {}

    @discardableResult
    public mutating func update(
        pullDistance: Double,
        isInteracting: Bool,
        isEnabled: Bool,
        now: TimeInterval
    ) -> Bool {
        if isInteracting && !wasInteracting {
            suppressesRefresh = false
            didTrigger = false
        }
        wasInteracting = isInteracting
        guard isEnabled, isInteracting, pullDistance.isFinite, now.isFinite,
              pullDistance >= Self.activationDistance, !didTrigger else {
            holdStartedAt = nil
            return false
        }
        guard let holdStartedAt else {
            self.holdStartedAt = now
            return false
        }
        guard now - holdStartedAt >= Self.holdDuration else { return false }
        self.holdStartedAt = nil
        didTrigger = true
        suppressesRefresh = true
        return true
    }
}
