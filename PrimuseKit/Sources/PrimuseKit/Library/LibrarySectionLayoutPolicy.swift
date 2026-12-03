import Foundation

/// 资料库分类(经典外壳的资料库首页、极简外壳的顶栏胶囊、iPad / Mac 侧栏共用一份)
/// 的顺序与显隐存档规则。分类本身定义在 App 里,这里按分类的 rawValue 处理,
/// 所以泛型参数只要求能和字符串互转。
///
/// 两个存档都是 JSON 字符串数组,只存本机:
/// - 顺序:用户拖过就存完整顺序;从没拖过是空串,跟着默认顺序走。
/// - 隐藏:空串表示「从没设过」,用默认隐藏的那几类;设过就照存的来(`[]` 也算设过)。
///
/// 默认隐藏是后来才有的:在那之前空串的意思是「全部显示」。升级时已经自定义过
/// 资料库的人(顺序存过值)不能因为新默认而少掉原本看得到的分类,见 `upgradeAction`。
public enum LibrarySectionLayoutPolicy {
    public static let orderKey = "primuse.library.sectionOrder.v1"
    public static let hiddenKey = "primuse.library.hiddenSections.v1"
    /// 「空串 = 默认隐藏」这条规则对这台设备生效过的标记。只在第一次启动新版本时判一次。
    public static let defaultHiddenMigrationKey = "primuse.library.defaultHiddenSections.v2"

    // MARK: 顺序

    /// 存档里的顺序补成完整顺序:先去掉重复与认不出的,再把存档里没有的分类
    /// (新版本加的)插到默认顺序里它前一个邻居的后面;前面没有邻居就放最前。
    /// 这样新分类出现在用户熟悉的位置旁边,而不是被挤到列表最前或最后。
    public static func completedOrder<Section: Hashable>(
        _ stored: [Section],
        defaultOrder: [Section]
    ) -> [Section] {
        let known = Set(defaultOrder)
        var seen = Set<Section>()
        var order = stored.filter { known.contains($0) && seen.insert($0).inserted }
        for (defaultIndex, section) in defaultOrder.enumerated() where !seen.contains(section) {
            let anchor = defaultOrder[..<defaultIndex].reversed().first { seen.contains($0) }
            let insertAt = anchor.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            order.insert(section, at: insertAt)
            seen.insert(section)
        }
        return order
    }

    // MARK: 隐藏

    /// 用户设过的隐藏集合;没设过(空串)或存档坏了返回 nil,调用方用默认隐藏。
    public static func storedHidden<Section: Hashable>(
        _ rawValue: String,
        section: (String) -> Section?
    ) -> Set<Section>? {
        guard let names = decodeNames(rawValue) else { return nil }
        return Set(names.compactMap(section))
    }

    /// 实际隐藏的分类。
    public static func hidden<Section: Hashable>(
        rawValue: String,
        defaultHidden: Set<Section>,
        section: (String) -> Section?
    ) -> Set<Section> {
        storedHidden(rawValue, section: section) ?? defaultHidden
    }

    // MARK: 升级

    public enum UpgradeAction: Equatable, Sendable {
        /// 什么都不用写。
        case none
        /// 把隐藏存档写成 `[]`:这个人在旧版本里所有分类都看得到,升级后保持原样。
        case keepEverythingVisible
    }

    /// 第一次启动带默认隐藏的版本时要不要改写隐藏存档。
    ///
    /// - 隐藏存档已经有值:用户自己设过显隐,照旧。
    /// - 隐藏存档是空的、顺序存档有值:用户调过资料库的顺序,只是没关过任何分类。
    ///   旧版本里空串就是「全部显示」,得把这个状态写实,否则默认隐藏的两类会凭空消失。
    /// - 两个存档都空:新装或从没动过,直接用新的默认。
    public static func upgradeAction(
        storedOrderRawValue: String?,
        storedHiddenRawValue: String?,
        alreadyMigrated: Bool
    ) -> UpgradeAction {
        guard !alreadyMigrated else { return .none }
        let hasStoredHidden = !(storedHiddenRawValue ?? "").isEmpty
        let hasStoredOrder = !(storedOrderRawValue ?? "").isEmpty
        guard !hasStoredHidden, hasStoredOrder else { return .none }
        return .keepEverythingVisible
    }

    /// 在 UserDefaults 上做一次 `upgradeAction`。启动时、任何界面读这两个键之前调用。
    @discardableResult
    public static func migrateDefaultHiddenIfNeeded(defaults: UserDefaults = .standard) -> UpgradeAction {
        let action = upgradeAction(
            storedOrderRawValue: defaults.string(forKey: orderKey),
            storedHiddenRawValue: defaults.string(forKey: hiddenKey),
            alreadyMigrated: defaults.bool(forKey: defaultHiddenMigrationKey)
        )
        switch action {
        case .none:
            break
        case .keepEverythingVisible:
            defaults.set(encodeNames([]), forKey: hiddenKey)
        }
        if !defaults.bool(forKey: defaultHiddenMigrationKey) {
            defaults.set(true, forKey: defaultHiddenMigrationKey)
        }
        return action
    }

    // MARK: 新加的默认隐藏分类

    /// 新版本加了一个默认收起的分类时,已经存过隐藏集合的人要把它补进去:
    /// 存过的集合照存的来,不补的话新分类会直接出现在他们的资料库里。
    /// 没存过(空串)的人本来就走默认隐藏,不用动。返回要写回的新存档,不用写时返回 nil。
    public static func hidingNewSection(
        _ name: String,
        storedHiddenRawValue: String?,
        alreadyMigrated: Bool
    ) -> String? {
        guard !alreadyMigrated, let raw = storedHiddenRawValue, var names = decodeNames(raw) else { return nil }
        guard !names.contains(name) else { return nil }
        names.append(name)
        return encodeNames(names)
    }

    /// 在 UserDefaults 上做一次 `hidingNewSection`。启动时、`migrateDefaultHiddenIfNeeded` 之后调用。
    @discardableResult
    public static func hideNewSectionIfNeeded(
        _ name: String,
        migrationKey: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let migrated = defaults.bool(forKey: migrationKey)
        let updated = hidingNewSection(
            name,
            storedHiddenRawValue: defaults.string(forKey: hiddenKey),
            alreadyMigrated: migrated
        )
        if let updated { defaults.set(updated, forKey: hiddenKey) }
        if !migrated { defaults.set(true, forKey: migrationKey) }
        return updated != nil
    }

    // MARK: 默认收起的分类第一次有了内容

    /// 默认收起的分类第一次有了内容时亮出来一次(本机下载的播客从书架挪到播客那天,
    /// 播客分类还收着,东西就像没了)。之后再收起就照用户的来。不用写时返回 nil。
    public static func revealingSection(
        _ name: String,
        storedHiddenRawValue: String?,
        defaultHidden: [String],
        alreadyRevealed: Bool
    ) -> String? {
        guard !alreadyRevealed else { return nil }
        let stored = storedHiddenRawValue ?? ""
        let names: [String]
        if stored.isEmpty {
            names = defaultHidden
        } else {
            guard let decoded = decodeNames(stored) else { return nil }
            names = decoded
        }
        guard names.contains(name) else { return nil }
        return encodeNames(names.filter { $0 != name })
    }

    /// 在 UserDefaults 上做一次 `revealingSection`。
    @discardableResult
    public static func revealSectionIfNeeded(
        _ name: String,
        defaultHidden: [String],
        migrationKey: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let revealed = defaults.bool(forKey: migrationKey)
        let updated = revealingSection(
            name,
            storedHiddenRawValue: defaults.string(forKey: hiddenKey),
            defaultHidden: defaultHidden,
            alreadyRevealed: revealed
        )
        if let updated { defaults.set(updated, forKey: hiddenKey) }
        if !revealed { defaults.set(true, forKey: migrationKey) }
        return updated != nil
    }

    // MARK: 存档格式

    /// 解出存档里的名字;空串或不是字符串数组时返回 nil。
    /// 按字符串解:以后删掉的分类、更新的版本写进来的新分类都只丢那一项。
    public static func decodeNames(_ rawValue: String) -> [String]? {
        guard !rawValue.isEmpty,
              let data = rawValue.data(using: .utf8),
              let names = try? JSONDecoder().decode([String].self, from: data) else {
            return nil
        }
        return names
    }

    public static func encodeNames(_ names: [String]) -> String {
        guard let data = try? JSONEncoder().encode(names) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Seed discovery preferences before services or views write their first defaults.
/// Existing installs keep even implicit defaults, including never-opened podcasts.
public enum ListeningDiscoveryDefaults {
    public enum Platform: CaseIterable, Sendable {
        case iOS, macOS, tvOS
    }

    public static let initializedKey = "primuse.listening.discoveryDefaults.v1"
    public static let podcastsMigrationKey = "primuse.library.podcastsDefaultHidden.v1"
    public static let homePodcastsKey = "primuse.home.showPodcasts"
    public static let homeAudiobooksKey = "primuse.home.showAudiobooks"

    @discardableResult
    public static func initializeIfNeeded(
        platform: Platform,
        defaults: UserDefaults = .standard,
        domainName: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        guard let domainName else { return false }
        let stored = defaults.persistentDomain(forName: domainName) ?? [:]
        guard stored[initializedKey] == nil else { return false }
        // Read only the app's persisted domain: system and registered defaults
        // must not make a fresh install look like an upgrade.
        let hasExistingPreferences = stored.keys.contains {
            $0.hasPrefix("primuse.") || $0.hasPrefix("primuse_")
                || $0.hasPrefix("pm.") || $0.hasPrefix("tv.") || $0 == "tvAppearance"
        }
        defaults.set(true, forKey: initializedKey)
        guard !hasExistingPreferences else { return false }

        switch platform {
        case .iOS, .macOS:
            let hidden = platform == .macOS ? ["recommendations"] : ["recommendations", "statistics"]
            defaults.set(LibrarySectionLayoutPolicy.encodeNames(hidden), forKey: LibrarySectionLayoutPolicy.hiddenKey)
            // The older rollout must not hide podcasts again after this seed.
            defaults.set(true, forKey: podcastsMigrationKey)
            defaults.set(true, forKey: homePodcastsKey)
            defaults.set(true, forKey: homeAudiobooksKey)
        case .tvOS:
            var tabs = TVTabBarConfiguration.default
            tabs.setShown(true, for: .podcasts)
            tabs.setShown(true, for: .spokenWord)
            defaults.set(tabs.encoded(), forKey: TVTabBarConfiguration.storageKey)
        }
        return true
    }
}

public enum LibraryRowNumberPreferences {
    public static let storageKey = "primuse.library.showRowNumbers"
    public static let defaultValue = true
}

/// 艺人页正文里的一块。
///
/// 头图、播放与随机那一行、「关于这位艺人」不算区块,固定在最上面;「全部歌曲」那一行固定在最下面,
/// 也不参与排序。顺序与显隐按 rawValue 存盘(`ArtistPageSectionLayout`),case 名一旦发布就不能改:
/// 读回来认不出的名字只丢那一项,不让整份配置退回默认。
public enum ArtistPageSection: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    /// 「最新发行」:曲库里这位艺人最新的一张,一张大卡片。只有 iPhone / iPad 有。
    case latestRelease
    /// 「常听歌曲」:按本机与服务器的播放次数排出的前几首。
    case popular
    /// 「最常听的专辑」。
    case mostPlayedAlbums
    /// 发行的专辑按分类分成的三排:专辑、单曲与 EP、现场(`AlbumReleaseCategory`)。
    case albums
    case singlesAndEPs
    case liveAlbums
    /// 「参与作品」:署名里有他、但不是他发行的专辑。
    case appearsOn

    public var id: String { rawValue }

    /// 发行分类对应的那一排。
    public init(releaseCategory: AlbumReleaseCategory) {
        switch releaseCategory {
        case .album: self = .albums
        case .singleEP: self = .singlesAndEPs
        case .live: self = .liveAlbums
        }
    }

    /// 三排发行对应的分类;别的块是 nil。
    public var releaseCategory: AlbumReleaseCategory? {
        switch self {
        case .albums: .album
        case .singlesAndEPs: .singleEP
        case .liveAlbums: .live
        case .latestRelease, .popular, .mostPlayedAlbums, .appearsOn: nil
        }
    }

    /// 标题的本地化键,在 App 的 Localizable 表里。编辑页的行名和页面上这一块的标题是同一个词,
    /// 三排发行沿用 `AlbumReleaseCategory.titleKey`。
    public var titleKey: String {
        switch self {
        case .latestRelease: "artist_section_latest_release"
        case .popular: "artist_popular"
        case .mostPlayedAlbums: "artist_most_played_albums"
        case .albums, .singlesAndEPs, .liveAlbums: releaseCategory?.titleKey ?? ""
        case .appearsOn: "artist_appears_on"
        }
    }

    public var icon: String {
        switch self {
        case .latestRelease: "sparkles"
        case .popular: "flame"
        case .mostPlayedAlbums: "chart.bar.fill"
        case .albums: "square.stack"
        case .singlesAndEPs: "opticaldisc"
        case .liveAlbums: "music.mic"
        case .appearsOn: "person.2"
        }
    }

    /// 这一端的艺人页有没有这一块:「最新发行」只有 iPhone / iPad 画,Apple TV 只有几排专辑。
    public func isAvailable(on platform: ArtistPageSectionLayout.Platform) -> Bool {
        switch self {
        case .latestRelease: platform == .iOS
        case .popular, .mostPlayedAlbums: platform != .tvOS
        case .albums, .singlesAndEPs, .liveAlbums, .appearsOn: true
        }
    }
}

/// 艺人页各区块的先后与显隐(#549)。整份存成一个 JSON 字符串(`storageKey`),随界面布局一起走 iCloud;
/// 没改过(或恢复默认)时存空串,以后版本调整默认顺序,没动过的人跟着走。
///
/// 几端共用一份:iPhone / iPad、Mac、Apple TV 各自只摆自己有的那几块(`ArtistPageSection.isAvailable(on:)`),
/// 这一端没有的块的位置与开关原样留着,在另一端编辑时不会被打乱。
public struct ArtistPageSectionLayout: Equatable, Sendable {
    public enum Platform: Sendable {
        case iOS, macOS, tvOS
    }

    public static let storageKey = "primuse.artist.pageSections.v1"

    /// 默认就是原来 iPhone 艺人页的先后,没动过的人看到的和原来一样;
    /// Mac 和电视去掉自己没有的块之后,也正好是它们原来的先后。
    public static let defaultOrder: [ArtistPageSection] = [
        .latestRelease, .popular, .mostPlayedAlbums, .albums, .singlesAndEPs, .liveAlbums, .appearsOn,
    ]

    /// 全部的块,按用户排的先后(含关掉的和这一端没有的)。
    public private(set) var order: [ArtistPageSection]
    public private(set) var hidden: Set<ArtistPageSection>

    /// 顺序去掉重复;缺的块(新版本加的)插回默认顺序里它前一个邻居的后面,默认显示。
    public init(order: [ArtistPageSection] = Self.defaultOrder, hidden: Set<ArtistPageSection> = []) {
        self.order = LibrarySectionLayoutPolicy.completedOrder(order, defaultOrder: Self.defaultOrder)
        self.hidden = hidden
    }

    public var isDefault: Bool { self == Self() }

    public func isVisible(_ section: ArtistPageSection) -> Bool {
        !hidden.contains(section)
    }

    /// 编辑页列出的几块:这一端有的,按先后;关掉的也列,开关在行上。
    public func sections(on platform: Platform) -> [ArtistPageSection] {
        order.filter { $0.isAvailable(on: platform) }
    }

    /// 页面要画的几块,按先后,关掉的不在里面。某一块此刻有没有内容由页面自己判断。
    public func visibleSections(on platform: Platform) -> [ArtistPageSection] {
        sections(on: platform).filter { !hidden.contains($0) }
    }

    /// 把页面上现成的几项按这份布局摆:关掉的、这一端没有的拿掉,其余按先后;同一块里的几项保持原来的先后。
    public func arranged<Item>(
        _ items: [Item],
        on platform: Platform,
        section: (Item) -> ArtistPageSection
    ) -> [Item] {
        visibleSections(on: platform).flatMap { wanted in
            items.filter { section($0) == wanted }
        }
    }

    public mutating func setVisible(_ visible: Bool, for section: ArtistPageSection) {
        if visible {
            hidden.remove(section)
        } else {
            hidden.insert(section)
        }
    }

    /// 编辑页里拖动(`onMove` 的两个参数)。下标相对于这一端列出来的那几块(`sections(on:)`);
    /// 这一端没有的块原地不动,只在列出来的几块占的位置之间重排。
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int, on platform: Platform) {
        let slots = order.indices.filter { order[$0].isAvailable(on: platform) }
        var rows = slots.map { order[$0] }
        let moving = source.filter { rows.indices.contains($0) }
        guard !moving.isEmpty else { return }
        let target = min(max(destination, 0), rows.count)
        let picked = moving.map { rows[$0] }
        let insertAt = target - moving.filter { $0 < target }.count
        for index in moving.reversed() {
            rows.remove(at: index)
        }
        rows.insert(contentsOf: picked, at: insertAt)
        for (slot, section) in zip(slots, rows) {
            order[slot] = section
        }
    }

    // MARK: 存档

    /// 两项都可以缺:手改过或别的版本写进来的存档少一项时,只当那一项是空的。
    private struct Stored: Codable {
        var order: [String]?
        var hidden: [String]?
    }

    /// 空串或坏掉的存档按默认来。按字符串逐个解:以后删掉的块、更新的版本写进来的新块都只丢那一项。
    public static func decode(_ rawValue: String) -> Self {
        guard !rawValue.isEmpty,
              let data = rawValue.data(using: .utf8),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            return Self()
        }
        return Self(
            order: (stored.order ?? []).compactMap(ArtistPageSection.init(rawValue:)),
            hidden: Set((stored.hidden ?? []).compactMap(ArtistPageSection.init(rawValue:)))
        )
    }

    /// 默认状态存空串:没动过的设备不往 iCloud 写一份默认值。
    public var encoded: String {
        guard !isDefault else { return "" }
        let stored = Stored(
            order: order.map(\.rawValue),
            hidden: order.filter { hidden.contains($0) }.map(\.rawValue)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(stored) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
