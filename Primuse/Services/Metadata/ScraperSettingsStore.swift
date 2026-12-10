import Foundation
import PrimuseKit

struct ScraperSettings: Codable, Sendable {
    static let defaultsKey = "primuse_scraper_settings_v3"
    private static let v2Key = "primuse_scraper_settings_v2"

    var sources: [ScraperSourceConfig]
    var onlyFillMissingFields: Bool
    var fieldRules: ScrapeFieldRules
    /// 本地/网盘等普通源确实没有歌词时，播放时自动按启用顺序向在线歌词源取一次。
    var autoFetchOnlineLyrics: Bool
    /// 在艺人详情页显示按需获取的结构化艺人档案（MusicBrainz + Wikidata），默认关闭。
    var artistProfilesEnabled: Bool

    init(
        sources: [ScraperSourceConfig]? = nil,
        onlyFillMissingFields: Bool = true,
        autoFetchOnlineLyrics: Bool = true,
        artistProfilesEnabled: Bool = false,
        fieldRules: ScrapeFieldRules = .init()
    ) {
        self.sources = sources ?? ScraperSourceConfig.defaultSources()
        self.onlyFillMissingFields = onlyFillMissingFields
        self.fieldRules = fieldRules
        self.autoFetchOnlineLyrics = autoFetchOnlineLyrics
        self.artistProfilesEnabled = artistProfilesEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case sources
        case onlyFillMissingFields
        case fieldRules
        case autoFetchOnlineLyrics
        case artistProfilesEnabled
    }

    /// 旧版本写入的设置没有 autoFetchOnlineLyrics（缺省开启）或 artistProfilesEnabled（缺省关闭）。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sources = try container.decode([ScraperSourceConfig].self, forKey: .sources)
        self.onlyFillMissingFields = try container.decode(Bool.self, forKey: .onlyFillMissingFields)
        self.fieldRules = try container.decodeIfPresent(ScrapeFieldRules.self, forKey: .fieldRules) ?? .init()
        self.autoFetchOnlineLyrics = try container.decodeIfPresent(Bool.self, forKey: .autoFetchOnlineLyrics) ?? true
        self.artistProfilesEnabled = try container.decodeIfPresent(Bool.self, forKey: .artistProfilesEnabled) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sources, forKey: .sources)
        try container.encode(onlyFillMissingFields, forKey: .onlyFillMissingFields)
        try container.encode(fieldRules, forKey: .fieldRules)
        try container.encode(autoFetchOnlineLyrics, forKey: .autoFetchOnlineLyrics)
        try container.encode(artistProfilesEnabled, forKey: .artistProfilesEnabled)
    }

    static func load(defaults: UserDefaults = .standard) -> ScraperSettings {
        load(defaults: defaults, persistReconciliation: false)
    }

    /// Loads and reconciles settings without mutating UserDefaults. Background
    /// scraper tasks call `load()` concurrently, so persistence is deliberately
    /// confined to the main-actor settings store.
    ///
    /// 旧版本写进 blob 的 Cookie 也只在 store 这条路径上搬进钥匙串（见
    /// `finishLoad`）；后台的 `load()` 读到残留值就原样带着，由
    /// `ScraperSourceCookieStore.cookie(for:)` 兜底。
    private static func load(
        defaults: UserDefaults,
        persistReconciliation: Bool
    ) -> ScraperSettings {
        // Try v3 first
        if let data = defaults.data(forKey: defaultsKey),
           let settings = try? JSONDecoder().decode(ScraperSettings.self, from: data) {
            let (reconciled, didChange) = reconcileLoadedSettings(settings)
            return finishLoad(
                reconciled,
                defaults: defaults,
                persist: persistReconciliation,
                needsSave: didChange
            )
        }

        // Migrate from v2 (had hardcoded third-party scraper types)
        if let data = defaults.data(forKey: v2Key),
           let settings = try? JSONDecoder().decode(ScraperSettings.self, from: data) {
            // v2 sources with old hardcoded types are auto-migrated by MusicScraperType.init(rawValue:)
            // which converts unknown raw values to .custom(id)
            // Filter out custom sources whose configs don't exist (removed hardcoded scrapers)
            var migrated = settings
            migrated.sources = settings.sources.filter { source in
                switch source.type {
                case .musicBrainz, .lrclib, .amll, .itunes, .lyricsServer, .openSubsonic: true
                case .custom(let id): ScraperConfigStore.shared.exists(id: id)
                }
            }
            // Ensure built-in sources exist
            for builtIn in MusicScraperType.builtInOrder {
                if !migrated.sources.contains(where: { $0.type == builtIn }) {
                    migrated.sources.append(ScraperSourceConfig(
                        id: UUID().uuidString,
                        type: builtIn,
                        // v2 时代的内置源都默认开启；歌词服务器、AMLL 是后来加的，按新默认值处理。
                        isEnabled: [.musicBrainz, .lrclib, .itunes].contains(builtIn)
                            ? true : ScraperSourceConfig.defaultEnabled(for: builtIn),
                        priority: migrated.sources.count
                    ))
                }
            }
            let (reconciled, _) = reconcileLoadedSettings(migrated)
            let finished = finishLoad(
                reconciled,
                defaults: defaults,
                persist: persistReconciliation,
                needsSave: true
            )
            if persistReconciliation {
                defaults.removeObject(forKey: v2Key)
            }
            return finished
        }

        let (reconciled, didChange) = reconcileLoadedSettings(ScraperSettings())
        return finishLoad(
            reconciled,
            defaults: defaults,
            persist: persistReconciliation,
            needsSave: didChange
        )
    }

    /// 主线程 store 路径的收尾：把旧 blob 里的 Cookie 搬进钥匙串，再把抹白后的 blob
    /// 写回本机。这里只写 UserDefaults、不 `markChanged`，和补齐内置源的对账一样不算编辑。
    private static func finishLoad(
        _ settings: ScraperSettings,
        defaults: UserDefaults,
        persist: Bool,
        needsSave: Bool
    ) -> ScraperSettings {
        guard persist else { return settings }
        var result = settings
        let migratedCookies = ScraperSourceCookieStore.migrateLegacyCookies(in: &result)
        if needsSave || migratedCookies {
            result.save(defaults: defaults)
        }
        return result
    }

    fileprivate static func loadPersistingReconciliation(
        defaults: UserDefaults = .standard
    ) -> ScraperSettings {
        load(defaults: defaults, persistReconciliation: true)
    }

    /// 落盘的 blob 会经 iCloud 键值同步：Cookie 一律抹掉，只留在钥匙串里。
    func save(defaults: UserDefaults = .standard) {
        var stripped = self
        for index in stripped.sources.indices {
            stripped.sources[index].cookie = nil
        }
        guard let data = try? JSONEncoder().encode(stripped) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Sorted enabled sources
    var enabledSources: [ScraperSourceConfig] {
        sources.filter(\.isEnabled).sorted { $0.priority < $1.priority }
    }

    /// `assets` 是调用方在后台核对好的封面、歌词状态；不传时按 `checkingAssetCache` 当场查
    /// （会读本机文件，别在主线程的热路径上这样用）。
    func request(for song: Song, parts: ScrapeParts = .all, force: Bool = false,
                 fillOnly: Bool = false, titleIsPlaceholder: Bool = false, checkingAssetCache: Bool = true,
                 assets: ScrapeAssetPresence? = nil) -> ScrapeFieldRequest {
        let presence = assets ?? (checkingAssetCache
            ? Self.assetPresence(for: song)
            : .referencesOnly(cover: song.coverArtFileName, lyrics: song.lyricsFileName))
        return fieldRules.request(parts: parts, overwriteByDefault: force || !onlyFillMissingFields, fillOnly: fillOnly)
            .needed(for: song.scrapeFields, hasCover: presence.cover.hasLocalCopy,
                    hasLyrics: presence.lyrics.hasLocalCopy, titleIsPlaceholder: titleIsPlaceholder)
    }

    /// 这一轮在范围里的字段（选了这部分、字段规则不是跳过），还没按歌曲已有的内容收窄。
    func consideredFields(parts: ScrapeParts, force: Bool = false, fillOnly: Bool = false) -> Set<ScrapeField> {
        fieldRules.request(parts: parts, overwriteByDefault: force || !onlyFillMissingFields, fillOnly: fillOnly).fields
    }

    /// 歌曲记着的封面、歌词还在不在。只查本机文件和「已知缺失」的记录，不碰网络：本机缓存的引用
    /// 查文件（被容量清理掉、等着按需恢复的不算丢），指着音乐源旁路文件的引用按有处理。
    /// 每首最多多一次本机文件判断；调用方放在后台做。
    static func assetPresence(
        for song: Song,
        store: MetadataAssetStore = .shared
    ) -> ScrapeAssetPresence {
        let coverReference = song.coverArtFileName
        let cover = ScrapeAssetPresencePolicy.coverState(
            reference: coverReference,
            isLocalCacheName: coverReference.map { MetadataAssetStore.isLocalCoverFileName($0) } ?? false,
            referenceReadable: store.hasReadableCoverFile(named: coverReference ?? ""),
            contentEvicted: store.isCoverContentEvicted(named: coverReference ?? ""),
            songCacheReadable: store.hasReadableCoverFile(named: store.expectedCoverFileName(for: song.id))
        )
        let lyricsReference = song.lyricsFileName
        let lyrics = ScrapeAssetPresencePolicy.lyricsState(
            reference: lyricsReference,
            isLocalCacheName: lyricsReference.map { ScrapeAssetPresencePolicy.isLocalLyricsCacheName($0) } ?? false,
            songCacheExists: store.hasCachedLyricsFile(forSongID: song.id),
            referenceExists: store.hasLyricsFile(named: lyricsReference ?? ""),
            sourceConfirmedAbsent: store.hasConfirmedSourceLyricsAbsence(for: song)
        )
        return ScrapeAssetPresence(cover: cover, lyrics: lyrics)
    }

    func orderedSources(for field: ScrapeField) -> [ScraperSourceConfig] {
        var ordered = enabledSources
        if let preferred = fieldRules[field].preferredSource,
           let index = ordered.firstIndex(where: { $0.type.rawValue == preferred }) {
            let first = ordered.remove(at: index)
            ordered.insert(first, at: 0)
        }
        return ordered
    }

    var configuredMotionArtworkEndpoints: [MotionArtworkEndpoint] {
        sources.sorted { $0.priority < $1.priority }.compactMap { source in
            guard case .custom(let id) = source.type,
                  let config = ScraperConfigStore.shared.config(for: id),
                  config.isDeleted != true, let endpoint = config.dynamicCover else { return nil }
            return MotionArtworkEndpoint(id: (source.type.isBuiltIn ? "builtin-" : "scraper:") + id, name: config.name,
                url: endpoint.url, isEnabled: source.isEnabled, scraperID: id)
        }
    }

    /// 刮削入口放行时数的源：默认开着的 AMLL 只在只找歌词的请求里算。
    func gateSourceCount(for parts: ScrapeParts) -> Int {
        let allowed = fieldRules.request(parts: parts, overwriteByDefault: false).fields
            .reduce(into: ScrapeParts()) { $0.formUnion($1.part) }
        return ScraperSourceGatePolicy.usableSourceCount(
            enabledSourcesOnByDefault: enabledSources.filter {
                (allowed.contains(.metadata) && $0.type.supportsMetadata)
                    || (allowed.contains(.cover) && $0.type.supportsCover)
                    || (allowed.contains(.lyrics) && $0.type.supportsLyrics)
            }.map(\.type.isEnabledByDefault),
            for: allowed
        )
    }

    /// 新内置源在按优先级排好的列表里该插在哪：默认顺序里排在它后面、且已经在列表里的第一个内置源的位置。
    /// 后面没有这样的源时返回 nil（追加到末尾）。
    static func builtInInsertionIndex(
        for builtIn: MusicScraperType,
        in sources: [ScraperSourceConfig]
    ) -> Int? {
        let order = MusicScraperType.builtInOrder
        guard let position = order.firstIndex(of: builtIn) else { return nil }
        let followers = Set(order[order.index(after: position)...])
        let sorted = sources.sorted { $0.priority < $1.priority }
        return sorted.firstIndex { followers.contains($0.type) }
    }

    private static func reconcileLoadedSettings(_ settings: ScraperSettings) -> (ScraperSettings, Bool) {
        var reconciled = settings
        var didChange = false
        var seenTypes = Set<MusicScraperType>()

        reconciled.sources = reconciled.sources
            .sorted { $0.priority < $1.priority }
            .filter { source in
                if case .custom(let id) = source.type,
                   !ScraperConfigStore.shared.exists(id: id) {
                    didChange = true
                    return false
                }
                guard seenTypes.insert(source.type).inserted else {
                    didChange = true
                    return false
                }
                return true
            }

        var nextPriority = (reconciled.sources.map(\.priority).max() ?? -1) + 1
        let hadITunes = reconciled.sources.contains(where: { $0.type == .itunes })

        for builtIn in MusicScraperType.builtInOrder where !reconciled.sources.contains(where: { $0.type == builtIn }) {
            let added = ScraperSourceConfig(
                id: UUID().uuidString,
                type: builtIn,
                isEnabled: ScraperSourceConfig.defaultEnabled(for: builtIn),
                priority: nextPriority
            )
            // 后来加的内置源排到默认顺序里紧跟它的那个内置源前面（AMLL 在 LRCLIB 前），
            // 不然它落到列表末尾，歌词按顺序问、拿到之后最多再问两个源，常常轮不到它；
            // 优先级随后统一重排。
            if let insertionIndex = Self.builtInInsertionIndex(for: builtIn, in: reconciled.sources) {
                reconciled.sources.sort { $0.priority < $1.priority }
                reconciled.sources.insert(added, at: insertionIndex)
                for index in reconciled.sources.indices {
                    reconciled.sources[index].priority = index
                }
                nextPriority = reconciled.sources.count
            } else {
                reconciled.sources.append(added)
                nextPriority += 1
            }
            didChange = true
        }

        // First-time iTunes migration: when iTunes is being added to existing
        // settings (which had MusicBrainz/LRCLIB enabled by the old defaults),
        // realign with the new defaults — iTunes on top, others demoted to
        // disabled. Built-in sources can't be removed via UI, so this branch
        // runs at most once per install.
        if !hadITunes, reconciled.sources.contains(where: { $0.type == .itunes }) {
            for index in reconciled.sources.indices {
                switch reconciled.sources[index].type {
                case .musicBrainz, .lrclib:
                    if reconciled.sources[index].isEnabled {
                        reconciled.sources[index].isEnabled = false
                        didChange = true
                    }
                default: break
                }
            }
            if let itunesIdx = reconciled.sources.firstIndex(where: { $0.type == .itunes }), itunesIdx != 0 {
                let itunes = reconciled.sources.remove(at: itunesIdx)
                reconciled.sources.insert(itunes, at: 0)
                didChange = true
            }
        }

        for config in ScraperConfigStore.shared.allConfigs where !reconciled.sources.contains(where: { $0.type == .custom(config.id) }) {
            var source = ScraperSourceConfig.fromCustomConfig(config)
            source.priority = nextPriority
            reconciled.sources.append(source)
            nextPriority += 1
            didChange = true
        }

        reconciled.sources.sort { $0.priority < $1.priority }
        for index in reconciled.sources.indices {
            if reconciled.sources[index].priority != index {
                reconciled.sources[index].priority = index
                didChange = true
            }
        }

        return (reconciled, didChange)
    }
}

@MainActor
@Observable
final class ScraperSettingsStore {
    /// 行里不带 Cookie（加载时已搬进钥匙串），界面判断有没有 Cookie 看 `cookieSourceIDs`。
    var sources: [ScraperSourceConfig] { didSet { persist() } }
    var onlyFillMissingFields: Bool { didSet { persist() } }
    var fieldRules: ScrapeFieldRules { didSet { persist() } }
    var autoFetchOnlineLyrics: Bool { didSet { persist() } }
    var artistProfilesEnabled: Bool { didSet { persist() } }
    /// 钥匙串里存着 Cookie 的源（按行 id）。Cookie 改动不经 `sources`，界面靠这个集合刷新。
    private(set) var cookieSourceIDs: Set<String> = []

    private let defaults: UserDefaults
    private var suppressPersist = false
    @ObservationIgnored private var subscriptionRefreshTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let settings = ScraperSettings.loadPersistingReconciliation(defaults: defaults)
        self.sources = settings.sources.sorted { $0.priority < $1.priority }
        self.onlyFillMissingFields = settings.onlyFillMissingFields
        self.fieldRules = settings.fieldRules
        self.autoFetchOnlineLyrics = settings.autoFetchOnlineLyrics
        self.artistProfilesEnabled = settings.artistProfilesEnabled
        self.cookieSourceIDs = Self.sourceIDsWithCookie(in: self.sources)

        CloudKVSSync.shared.register(key: ScraperSettings.defaultsKey) { [weak self] in
            self?.reloadFromDefaults()
        }
    }
}

extension ScraperSettingsStore {
    /// 从 UserDefaults 重读一遍。iCloud 键值同步到达时由 `CloudKVSSync` 调用；
    /// 别的通道(如 Apple TV 的扫码直传)直接写了同一个键之后也调它，界面随即刷新。
    /// 重读不算编辑：不写回、不推 iCloud。
    func reloadFromDefaults() {
        let settings = ScraperSettings.loadPersistingReconciliation(defaults: defaults)
        suppressPersist = true
        defer { suppressPersist = false }
        sources = settings.sources.sorted { $0.priority < $1.priority }
        onlyFillMissingFields = settings.onlyFillMissingFields
        fieldRules = settings.fieldRules
        autoFetchOnlineLyrics = settings.autoFetchOnlineLyrics
        artistProfilesEnabled = settings.artistProfilesEnabled
        cookieSourceIDs = Self.sourceIDsWithCookie(in: sources)
    }

    func refreshSubscriptionsAfterLaunch() {
        guard subscriptionRefreshTask == nil else { return }
        subscriptionRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled else { return }
            let updated = await ScraperConfigStore.shared.refreshSubscriptionsIfDue()
            for config in updated {
                guard self.sources.contains(where: { $0.type == .custom(config.id) }),
                      let current = ScraperConfigStore.shared.config(for: config.id), current.isDeleted != true else { continue }
                self.updateMotionArtworkSource(current)
            }
            self.reloadFromDefaults()
            self.subscriptionRefreshTask = nil
        }
    }

    private static func sourceIDsWithCookie(in sources: [ScraperSourceConfig]) -> Set<String> {
        Set(sources.filter { ScraperSourceCookieStore.cookie(for: $0) != nil }.map(\.id))
    }

    func hasCookie(for id: String) -> Bool {
        cookieSourceIDs.contains(id)
    }

    /// 编辑框回填用：从钥匙串取。
    func cookie(for id: String) -> String? {
        guard let source = sources.first(where: { $0.id == id }) else { return nil }
        return ScraperSourceCookieStore.cookie(for: source)
    }

    var enabledSources: [ScraperSourceConfig] {
        sources.filter(\.isEnabled)
    }

    /// 同 `ScraperSettings.gateSourceCount(for:)`，UI 读这一份以便开关变化时刷新。
    func gateSourceCount(for parts: ScrapeParts) -> Int {
        snapshot().gateSourceCount(for: parts)
    }

    func isSourceEnabled(_ source: ScraperSourceConfig) -> Bool {
        guard source.type.supportsDynamicCover, !source.type.supportsMetadata,
              !source.type.supportsCover, !source.type.supportsLyrics else { return source.isEnabled }
        guard source.isEnabled, AnimatedArtworkPreferences.motionSourcesAreEnabled(in: defaults) else { return false }
        guard case .custom(let configID) = source.type else { return true }
        let saved = MotionArtworkEndpointList(data: defaults.data(forKey: PlayerAppearancePreferences.motionArtworkEndpointsKey))
        return !saved.endpoints.contains { $0.scraperID == configID && !$0.isEnabled }
    }

    func toggleSource(id: String) {
        guard let source = sources.first(where: { $0.id == id }) else { return }
        setSourceEnabled(!isSourceEnabled(source), id: id)
    }

    func setSourceEnabled(_ enabled: Bool, id: String) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        let type = sources[index].type
        if case .custom(let configID) = type, type.supportsDynamicCover {
            AnimatedArtworkPreferences.setEndpointEnabled(enabled, id: id, scraperID: configID, in: defaults)
        }
        sources[index].isEnabled = enabled
    }

    func reorderSources(fromOffsets: IndexSet, toOffset: Int) {
        sources.move(fromOffsets: fromOffsets, toOffset: toOffset)
        for i in sources.indices {
            sources[i].priority = i
        }
    }

    /// Cookie 只进钥匙串，不动 `sources`、不推 KVS；ScraperManager 的 cacheKey 每次
    /// 都从钥匙串取值，改了自然换新实例。
    func updateCookie(id: String, cookie: String?) {
        guard let source = sources.first(where: { $0.id == id }) else { return }
        guard ScraperSourceCookieStore.save(cookie, for: source) else {
            plog("⚠️ Scraper cookie save failed for source \(id.prefix(8))…")
            return
        }
        if ScraperSourceCookieStore.cookie(for: source) != nil {
            cookieSourceIDs.insert(id)
        } else {
            cookieSourceIDs.remove(id)
        }
    }

    /// Add a custom scraper source from an imported config
    func addCustomSource(_ config: ScraperConfig) {
        updateMotionArtworkSource(config)
        if sources.contains(where: { $0.type == .custom(config.id) }) { return }
        var newSource = ScraperSourceConfig.fromCustomConfig(config)
        newSource.priority = sources.count
        sources.append(newSource)
    }

    private func updateMotionArtworkSource(_ config: ScraperConfig) {
        guard !MusicScraperType.custom(config.id).isBuiltIn else { return }
        let preferences = AnimatedArtworkPreferences.shared
        var list = preferences.motionArtworkEndpoints
        if config.isDeleted != true, let endpoint = config.dynamicCover,
           MotionArtworkEndpointList.endpointURL(endpoint.url) != nil {
            list.updateScraper(id: config.id, name: config.name, url: endpoint.url)
        } else {
            list.removeScraper(id: config.id)
        }
        preferences.setMotionArtworkEndpoints(list)
    }

    /// Idempotent: ensure a custom-source row exists for the given config (used by
    /// CloudKit sync after a remote config arrives).
    func ensureCustomSourcePresent(for config: ScraperConfig) {
        let alreadyPresent = sources.contains { source in
            if case .custom(let id) = source.type, id == config.id { return true }
            return false
        }
        if alreadyPresent {
            if AnimatedArtworkPreferences.shared.motionArtworkEndpoints.endpoints.contains(where: { $0.scraperID == config.id }) {
                updateMotionArtworkSource(config)
            }
            return
        }
        addCustomSource(config)
    }

    /// Remove a custom scraper source, its config and its Keychain cookie
    func removeCustomSource(id: String) {
        if let index = sources.firstIndex(where: { $0.id == id }) {
            if case .custom(let configId) = sources[index].type {
                var list = AnimatedArtworkPreferences.shared.motionArtworkEndpoints
                list.removeScraper(id: configId)
                AnimatedArtworkPreferences.shared.setMotionArtworkEndpoints(list)
                ScraperConfigStore.shared.delete(id: configId)
            }
            ScraperSourceCookieStore.remove(for: sources[index])
            cookieSourceIDs.remove(id)
            sources.remove(at: index)
        }
    }

    func resetToDefaults() {
        // Keep custom sources, reset built-in only
        let customSources = sources.filter { !$0.type.isBuiltIn }
        var defaults = ScraperSourceConfig.defaultSources()
        defaults.append(contentsOf: customSources)
        for i in defaults.indices { defaults[i].priority = i }
        sources = defaults
        onlyFillMissingFields = true
        fieldRules = .init()
        autoFetchOnlineLyrics = true
        artistProfilesEnabled = false
        #if !os(tvOS)
        UserDefaults.standard.set(PlaybackArtworkAutoFill.enabledByDefault, forKey: PlaybackArtworkAutoFill.enabledKey)
        #endif
    }

    func snapshot() -> ScraperSettings {
        ScraperSettings(
            sources: sources,
            onlyFillMissingFields: onlyFillMissingFields,
            autoFetchOnlineLyrics: autoFetchOnlineLyrics,
            artistProfilesEnabled: artistProfilesEnabled,
            fieldRules: fieldRules
        )
    }

    private func persist() {
        guard !suppressPersist else { return }
        snapshot().save(defaults: defaults)
        CloudKVSSync.shared.markChanged(key: ScraperSettings.defaultsKey)
    }
}

extension ScraperSettings {
    /// 清掉失效引用之前再核一次：引用还是那个、本机确实读不到、也不是被容量清理掉的。
    /// 只查本机文件，调用方放在后台做。
    static func coverReferenceIsDead(_ reference: String, store: MetadataAssetStore = .shared) -> Bool {
        MetadataAssetStore.isLocalCoverFileName(reference)
            && !store.hasReadableCoverFile(named: reference)
            && !store.isCoverContentEvicted(named: reference)
    }

    static func lyricsReferenceIsDead(_ reference: String, songID: String, store: MetadataAssetStore = .shared) -> Bool {
        ScrapeAssetPresencePolicy.isLocalLyricsCacheName(reference)
            && !store.hasLyricsFile(named: reference)
            && !store.hasCachedLyricsFile(forSongID: songID)
    }
}

extension ScraperSettings {
    /// 用户点名的单曲刮削(结果页、「暂无歌词」上的刮削)数能用的源：只看这几部分有没有开着的源，
    /// 不看刮削规则里的「跳过」——跳过只管批量和后台。默认开着的 AMLL 照旧只在只找歌词时算。
    func userRequestedSourceCount(for parts: ScrapeParts) -> Int {
        ScraperSourceGatePolicy.usableSourceCount(
            enabledSourcesOnByDefault: enabledSources.filter {
                (parts.contains(.metadata) && $0.type.supportsMetadata)
                    || (parts.contains(.cover) && $0.type.supportsCover)
                    || (parts.contains(.lyrics) && $0.type.supportsLyrics)
            }.map(\.type.isEnabledByDefault),
            for: parts
        )
    }
}
