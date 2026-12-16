#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 「关于」那一行和右栏共用的版本信息。
enum TVSettingsAppInfo {
    static var version: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0" }
    static var build: String { (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1" }
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion)"
    }
}

/// 右栏下半部分按焦点行换的专门展示;`.general` 只有说明和当前值。
enum TVSettingsContextKind: Equatable {
    case general
    /// 曲库规模:同步那几行、曲库、歌单。
    case library
    case appIcon
    case themeColor
    case backdrop
    case tabBar
    case homeSections
    case sources
    case scraper
    case scrobble
    case backdropCache
    case diagnostics
    case about
    /// 焦点停在左栏的一类上：只写这一类的名字和通用说明。
    case category
}

/// 右栏的说明只存键,显示时才查表:设置页整页重绘时不用把几十段说明都查一遍。
enum TVSettingsContextNote: Equatable {
    /// App 自己的 Localizable.strings。
    case app(String)
    /// PrimuseKit 的表(`PMString`)。
    case kit(String)
    /// 行上本来就查好的文字(开关行的 detail、全屏效果的简介)。
    case text(String)

    var resolved: String {
        switch self {
        case .app(let key): String(localized: String.LocalizationValue(key))
        case .kit(let key): PMString(key)
        case .text(let text): text
        }
    }
}

/// 一行报给右栏的内容。
struct TVSettingsContextEntry: Equatable {
    let icon: String
    let title: String
    var value: String? = nil
    /// 开关行的状态,右栏写成「已开启 / 已关闭」。
    var isOn: Bool? = nil
    var note: TVSettingsContextNote? = nil
    var kind: TVSettingsContextKind = .general

    /// 同一页里行标题不重复,拿它认是不是同一行。左栏的分类另成一组:英文里分类「Library」
    /// 和「曲库」那一行同名,不能认成同一行。
    var id: String { kind == .category ? "category." + title : title }
}

/// 焦点停在哪一行。行在得到焦点时写,只有右栏的说明卡读:焦点移动只重绘那张卡。
/// 焦点离开(打开了子页面)时不清掉,回来时还是这一行,也不会闪一下通用说明。
@MainActor
@Observable
final class TVSettingsFocusContext {
    private(set) var entry: TVSettingsContextEntry?
    /// 焦点回到同一行时加一(比如关掉从这一行打开的页面回来):右栏另外取的值以它为准重取。
    private(set) var refreshToken = 0
    /// 日志占用。在日志自己的队列上算,同一个 `refreshToken` 只算一次,不随焦点移动扫磁盘。
    private(set) var logSize: Int?
    @ObservationIgnored private var logSizeToken: Int?
    /// Last.fm / ListenBrainz 连上没有(要查钥匙串),同样按 `refreshToken` 缓存。
    private(set) var scrobbleConnections: [ScrobbleProviderID: Bool] = [:]
    @ObservationIgnored private var scrobbleToken: Int?
}

extension TVSettingsFocusContext {
    func focus(_ entry: TVSettingsContextEntry) {
        if entry.id == self.entry?.id { refreshToken &+= 1 }
        if self.entry != entry { self.entry = entry }
    }

    /// 焦点还在这一行时行上的值变了(同步完成、换了一档)。
    func refresh(_ entry: TVSettingsContextEntry) {
        guard self.entry?.id == entry.id, self.entry != entry else { return }
        self.entry = entry
    }

    func loadLogSize() async {
        let token = refreshToken
        guard logSizeToken != token else { return }
        logSizeToken = token
        let size = await FileLogger.shared.storedLogSize()
        logSize = size
    }

    func loadScrobbleConnections() {
        let token = refreshToken
        guard scrobbleToken != token else { return }
        scrobbleToken = token
        var listenBrainzReady = false
        if case .ready = ListenBrainzCredentialsStore.resolve() { listenBrainzReady = true }
        scrobbleConnections = [
            .lastFm: LastFmCredentialsStore.isConnected(),
            .listenBrainz: listenBrainzReady,
        ]
    }
}

/// 系统按钮这类不经过 `TVFocusButton` 的控件,用它把焦点报给右栏。
struct TVSettingsContextReporting: ViewModifier {
    let entry: TVSettingsContextEntry
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .onChange(of: focused) { _, isFocused in
                if isFocused { focusContext?.focus(entry) }
            }
            .onChange(of: entry) { _, newEntry in focusContext?.refresh(newEntry) }
    }
}

/// 右栏:上面遥控提示,下面焦点所在这一项的说明。纯展示,不可聚焦,不抢遥控器焦点。
struct TVSettingsSidePanel: View {
    let context: TVSettingsFocusContext

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            TVSettingsRemoteTips()
            TVSettingsContextCard(context: context)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// 焦点这一项:图标、标题、当前值,一段说明,再加这一项专门的展示。
/// 高度不够时先截短说明(优先级最低),专门的展示和标题保持完整。
private struct TVSettingsContextCard: View {
    let context: TVSettingsFocusContext

    var body: some View {
        let entry = context.entry
        VStack(alignment: .leading, spacing: 16) {
            TVSettingsContextHeader(entry: entry)
                .layoutPriority(2)
            if let note = Self.note(for: entry) {
                Text(note)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            TVSettingsContextDetail(kind: entry?.kind ?? .general, context: context)
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
        .padding(24)
        .tvPanel(radius: 20)
        .accessibilityElement(children: .combine)
    }

    /// 还没有焦点时给一句通用说明;这一行没写说明时不占位置。
    private static func note(for entry: TVSettingsContextEntry?) -> String? {
        guard let entry else { return String(localized: "tv_settings_context_default") }
        return entry.note?.resolved
    }
}

private struct TVSettingsContextHeader: View {
    let entry: TVSettingsContextEntry?

    var body: some View {
        let value = valueText
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: entry?.icon ?? "info.circle")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(TVColor.onBrand)
                .frame(width: 48, height: 48)
                .background(TVColor.brand, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(entry?.title ?? PMString("ext.tv.settings.eyebrow"))
                    .tvFont(.cardTitle, weight: .bold)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                // 没有当前值时这一行留着位置(透明),换行时标题不上下跳。
                Text(value ?? " ")
                    .tvFont(.eyebrow)
                    .foregroundStyle(entry?.isOn == false ? TVColor.textMuted : TVColor.brand)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(value == nil ? 0 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var valueText: String? {
        guard let entry else { return nil }
        if let isOn = entry.isOn {
            return String(localized: isOn ? "a11y_value_on" : "a11y_value_off")
        }
        return entry.value
    }
}

private struct TVSettingsContextDetail: View {
    let kind: TVSettingsContextKind
    let context: TVSettingsFocusContext

    var body: some View {
        switch kind {
        case .general, .category: EmptyView()
        case .library: TVSettingsLibraryStats()
        case .appIcon: TVSettingsIconGallery()
        case .themeColor: TVSettingsThemeSwatches()
        case .backdrop: TVSettingsBackdropHint()
        case .tabBar: TVSettingsTabBarOrder()
        case .homeSections: TVSettingsHomeSectionOrder()
        case .sources: TVSettingsSourceList()
        case .scraper: TVSettingsScraperList()
        case .scrobble: TVSettingsScrobbleStatus(context: context)
        case .backdropCache: TVSettingsBackdropCacheList()
        case .diagnostics: TVSettingsDiagnosticsStatus(context: context)
        case .about: TVSettingsAboutDetail()
        }
    }
}

/// 右栏列表的一行:图标、名称,右边一个状态。
private struct TVSettingsContextLine: View {
    let icon: String
    let title: String
    var value: String? = nil
    var iconTint: Color = TVColor.textMuted
    var valueTint: Color = TVColor.textMuted

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(iconTint)
                .frame(width: 30)
            Text(title)
                .tvFont(.caption, weight: .medium)
                .foregroundStyle(TVColor.text)
                .lineLimit(1)
            Spacer(minLength: 10)
            if let value {
                Text(value)
                    .tvFont(.meta, weight: .semibold)
                    .foregroundStyle(valueTint)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
    }
}

/// 列表只列前几个时,最后一行写「还有 N 个」。
private struct TVSettingsMoreLine: View {
    let count: Int

    var body: some View {
        Text(String(format: String(localized: "tv_settings_context_more_format"), count))
            .tvFont(.meta)
            .foregroundStyle(TVColor.textFaint)
            .padding(.leading, 42)
    }
}

// MARK: 各项专门的展示

/// 曲库规模:歌曲、专辑、艺术家、歌单各一格。
private struct TVSettingsLibraryStats: View {
    @Environment(TVStore.self) private var store

    var body: some View {
        if store.hasRealLibrary {
            HStack(spacing: 10) {
                TVSettingsStatTile(value: store.libraryCounts.songs, label: String(localized: "tab_songs"))
                TVSettingsStatTile(value: store.libraryCounts.albums, label: String(localized: "tab_albums"))
                TVSettingsStatTile(value: store.libraryCounts.artists, label: String(localized: "tab_artists"))
                TVSettingsStatTile(value: store.playlistCount, label: String(localized: "tab_playlists"))
            }
        } else {
            TVSettingsContextLine(icon: "icloud.slash", title: store.cloudSnapshotNeedsUpload ? PMString("ext.tv.settings.snapshotMissing") : PMString("ext.tv.settings.notSynced"))
        }
    }
}

private struct TVSettingsStatTile: View {
    let value: Int
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(TVFmt.count(value))
                .tvFont(.cardTitle, weight: .bold)
                .foregroundStyle(TVColor.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .tvFont(.meta)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 主题色色板:第一格是跟随封面,其余是固定色,当前选中的那格套一圈。
private struct TVSettingsThemeSwatches: View {
    @Environment(TVStore.self) private var store
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.colorModeKey)
    private var colorModeRawValue = AppThemePreferences.colorMode().rawValue

    var body: some View {
        let mode = AppThemeColorMode(rawValue: colorModeRawValue) ?? AppThemePreferences.defaultColorMode
        let automatic = mode == .automatic
        let coverColors = store.nowPlayingPresentationColors
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 7),
            alignment: .leading,
            spacing: 14
        ) {
            TVSettingsSwatch(
                fill: AnyShapeStyle(LinearGradient(
                    colors: [coverColors.primary, coverColors.secondary],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )),
                symbol: "photo.on.rectangle.angled",
                isSelected: automatic
            )
            ForEach(AppThemePreferences.swatchesWithoutMonochrome) { swatch in
                TVSettingsSwatch(
                    fill: AnyShapeStyle(Color(hex: swatch.id)),
                    symbol: nil,
                    isSelected: !automatic && accentHex == swatch.id
                )
            }
        }
    }
}

private struct TVSettingsSwatch: View {
    let fill: AnyShapeStyle
    /// 跟随封面那一格常驻一个图标;固定色只在选中时打勾。
    let symbol: String?
    let isSelected: Bool

    var body: some View {
        Circle()
            .fill(fill)
            .frame(width: 38, height: 38)
            .overlay {
                Image(systemName: symbol ?? "checkmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .opacity(symbol != nil || isSelected ? 1 : 0)
            }
            .padding(4)
            .overlay {
                Circle()
                    .strokeBorder(TVColor.text, lineWidth: 3)
                    .opacity(isSelected ? 1 : 0)
            }
    }
}

/// 播放页背景当前来源的说明,和「播放页背景」页里选中那一项下面的是同一句。
private struct TVSettingsBackdropHint: View {
    private var store: PlayerBackdropSettingsStore { .shared }

    var body: some View {
        Text(hint(for: store.settings.source))
            .tvFont(.meta)
            .foregroundStyle(TVColor.text)
            .lineLimit(3)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func hint(for source: PlayerBackdropSource) -> String {
        switch source {
        case .coverAmbient: String(localized: "player_backdrop_cover_ambient_hint")
        case .liquid: String(localized: "player_backdrop_liquid_hint")
        case .visualizer: String(localized: "player_backdrop_liquid_tv_hint")
        case .coverBlur: String(localized: "player_backdrop_cover_blur_hint")
        case .albumBack: String(localized: "player_backdrop_album_back_hint")
        case .customImages:
            store.hasCustomImages
                ? String(format: String(localized: "player_backdrop_tv_images_count"), store.customImageIDs.count)
                : String(localized: "player_backdrop_tv_images_empty")
        }
    }
}

private struct TVSettingsOrderItem: Identifiable {
    let id: String
    let icon: String
    let title: String
    let isShown: Bool
}

/// 顶栏、首页各项的当前顺序:显示的按顺序编号,关掉的不编号、变淡。
private struct TVSettingsOrderGrid: View {
    let items: [TVSettingsOrderItem]

    var body: some View {
        let numbers = Self.numbers(for: items)
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading), count: 2),
            alignment: .leading,
            spacing: 10
        ) {
            ForEach(items) { item in
                TVSettingsOrderCell(item: item, number: numbers[item.id])
            }
        }
    }

    private static func numbers(for items: [TVSettingsOrderItem]) -> [String: Int] {
        var result: [String: Int] = [:]
        var next = 1
        for item in items where item.isShown {
            result[item.id] = next
            next += 1
        }
        return result
    }
}

private struct TVSettingsOrderCell: View {
    let item: TVSettingsOrderItem
    let number: Int?

    var body: some View {
        HStack(spacing: 8) {
            // 关掉的项不编号,数字位置照样留着,各行图标对齐。
            Text(verbatim: "\(number ?? 0)")
                .tvFont(.meta, weight: .bold)
                .foregroundStyle(TVColor.textFaint)
                .frame(width: 26, alignment: .trailing)
                .opacity(number == nil ? 0 : 1)
            Image(systemName: item.isShown ? item.icon : "eye.slash")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(item.isShown ? TVColor.text : TVColor.textGhost)
                .frame(width: 26)
            Text(item.title)
                .tvFont(.caption, weight: .medium)
                .foregroundStyle(item.isShown ? TVColor.text : TVColor.textGhost)
                .lineLimit(1)
        }
    }
}

private struct TVSettingsTabBarOrder: View {
    @AppStorage(TVTabBarConfiguration.storageKey) private var rawValue = ""
    @AppStorage(TVNavigationStyle.storageKey) private var navigationStyleRawValue: String?

    var body: some View {
        let configuration = TVTabBarConfiguration.decode(rawValue)
        // 和菜单编辑页列的一样:侧栏样式下搜索固定在最上,不列。
        let sidebar = TVSettingsNavigationStyleReader.current(navigationStyleRawValue) == .sidebar
        TVSettingsOrderGrid(items: configuration.listedItems(sidebar: sidebar).map { item in
            TVSettingsOrderItem(
                id: item.rawValue,
                icon: item.tvIcon,
                title: item.tvTitle,
                isShown: configuration.isShown(item)
            )
        })
    }
}

private struct TVSettingsHomeSectionOrder: View {
    @Environment(MusicIntelligenceService.self) private var intelligence
    @AppStorage(TVHomeSectionConfiguration.storageKey) private var rawValue = ""
    @AppStorage(TVHomeLayout.storageKey) private var layoutRawValue = ""

    var body: some View {
        let configuration = TVHomeSectionConfiguration.decode(rawValue)
        let remoteRecommendations = intelligence.shouldShowRemoteRecommendations
        if let scheme = HomeFreeformWorkspace.decode(layoutRawValue).activeFreeformScheme {
            TVSettingsOrderGrid(items: scheme.blocks.map { block in
                TVSettingsOrderItem(id: block.id, icon: block.iconName ?? "music.note", title: block.title,
                                    isShown: block.isVisible)
            })
        } else {
            TVSettingsOrderGrid(items: configuration.order.map { section in
                TVSettingsOrderItem(
                    id: section.rawValue,
                    icon: TVHomeSectionsSettingsView.icon(section),
                    title: TVHomeSectionsSettingsView.title(section, remoteRecommendations: remoteRecommendations),
                    isShown: configuration.isShown(section)
                )
            })
        }
    }
}

/// 已添加的音乐源:类型图标、名称,右边是歌曲数或状态。太多时只列前几个。
private struct TVSettingsSourceList: View {
    @Environment(TVStore.self) private var store
    private static let limit = 4

    var body: some View {
        let sources = store.sources
        VStack(alignment: .leading, spacing: 10) {
            if sources.isEmpty {
                TVSettingsContextLine(icon: "server.rack", title: PMString("ext.tv.sources.emptyTitle"))
            }
            ForEach(Array(sources.prefix(Self.limit))) { source in
                TVSettingsSourceLine(source: source)
            }
            if sources.count > Self.limit {
                TVSettingsMoreLine(count: sources.count - Self.limit)
            }
        }
    }
}

private struct TVSettingsSourceLine: View {
    let source: TVSource

    var body: some View {
        let state = Self.state(of: source)
        HStack(spacing: 12) {
            TVSourceTypeIcon(type: MusicSourceType(rawValue: source.type), symbol: source.iconName,
                             size: 30, glyphSize: 15, cornerRadius: 7, fill: source.color,
                             isEnabled: source.status != .disabled)
            Text(source.name)
                .tvFont(.caption, weight: .medium)
                .foregroundStyle(source.status == .disabled ? TVColor.textGhost : TVColor.text)
                .lineLimit(1)
            Spacer(minLength: 10)
            Text(state.label)
                .tvFont(.meta, weight: .semibold)
                .foregroundStyle(state.color)
                .lineLimit(1)
                .layoutPriority(1)
        }
    }

    /// 和音乐源页每一行的状态同一套说法;正常连着的写歌曲数。
    private static func state(of source: TVSource) -> (label: String, color: Color) {
        if source.needsInitialScan {
            return (PMString("ext.tv.sources.status.pendingScan"), TVColor.warn)
        }
        switch source.status {
        case .connected: return (PMString("ext.tv.songsCount", source.songs), TVColor.textMuted)
        case .scanning: return (PMString("ext.tv.sources.status.scanning"), source.color)
        case .authFailed: return (PMString("ext.tv.sources.status.authFailed"), TVColor.bad)
        case .disabled: return (PMString("ext.tv.sources.status.disabled"), TVColor.textGhost)
        }
    }
}

/// 启用的刮削源,按尝试顺序列前几个。
private struct TVSettingsScraperList: View {
    @Environment(TVStore.self) private var store
    private static let limit = 4

    var body: some View {
        let sources = store.scraperSettings.enabledSources
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(sources.prefix(Self.limit))) { source in
                TVSettingsContextLine(icon: "checkmark.circle.fill", title: source.displayName, iconTint: TVColor.ok)
            }
            if sources.count > Self.limit {
                TVSettingsMoreLine(count: sources.count - Self.limit)
            }
        }
    }
}

/// Last.fm / ListenBrainz 连上没有、开着没有,以及向服务器回传播放记录的开关。
private struct TVSettingsScrobbleStatus: View {
    let context: TVSettingsFocusContext
    private var settings: ScrobbleSettingsStore { .shared }

    var body: some View {
        let reportsToServer = settings.reportPlaybackToServer
        VStack(alignment: .leading, spacing: 10) {
            ForEach(ScrobbleProviderID.allCases, id: \.self) { provider in
                let state = providerState(provider)
                TVSettingsContextLine(
                    icon: provider == .lastFm ? "dot.radiowaves.left.and.right" : "waveform",
                    title: provider.displayName,
                    value: state.label,
                    valueTint: state.color
                )
            }
            TVSettingsContextLine(
                icon: "server.rack",
                title: String(localized: "scrobble_report_to_server"),
                value: String(localized: reportsToServer ? "a11y_value_on" : "a11y_value_off"),
                valueTint: reportsToServer ? TVColor.ok : TVColor.textMuted
            )
        }
        .task(id: context.refreshToken) { context.loadScrobbleConnections() }
    }

    private func providerState(_ provider: ScrobbleProviderID) -> (label: String, color: Color) {
        guard let connected = context.scrobbleConnections[provider] else { return ("…", TVColor.textFaint) }
        guard connected else {
            return (String(localized: "tv_settings_context_not_connected"), TVColor.textMuted)
        }
        let connectedLabel = String(localized: "scrobble_lastfm_connected")
        guard settings.isEnabled, settings.enabledProviders.contains(provider) else {
            return (connectedLabel + " · " + String(localized: "a11y_value_off"), TVColor.textMuted)
        }
        return (connectedLabel, TVColor.ok)
    }
}

/// 背景图片缓存:占用最大的几张专辑和各自的大小。
private struct TVSettingsBackdropCacheList: View {
    private var cache: TVAlbumBackdropCache { .shared }
    private static let limit = 4

    var body: some View {
        let usage = cache.usage.sorted { $0.bytes > $1.bytes }
        VStack(alignment: .leading, spacing: 10) {
            if usage.isEmpty {
                TVSettingsContextLine(icon: "photo.stack", title: String(localized: "player_backdrop_cache_empty"))
            }
            ForEach(Array(usage.prefix(Self.limit))) { item in
                TVSettingsContextLine(
                    icon: "photo",
                    title: item.snapshot.collection.title,
                    value: ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
                )
            }
            if usage.count > Self.limit {
                TVSettingsMoreLine(count: usage.count - Self.limit)
            }
        }
    }
}

/// 诊断模式开着没有、开到什么时候,以及现在的日志有多大。
private struct TVSettingsDiagnosticsStatus: View {
    let context: TVSettingsFocusContext

    var body: some View {
        // `refreshToken` 变了才重读:关掉诊断页回来时开关和日志大小都重新取。
        let token = context.refreshToken
        let expiry = FileLogger.shared.diagnosticLoggingExpiresAt.flatMap { $0 > Date() ? $0 : nil }
        let logSize = context.logSize.map {
            ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file)
        }
        VStack(alignment: .leading, spacing: 10) {
            TVSettingsContextLine(
                icon: "stethoscope",
                title: String(localized: "diagnostics_mode_toggle"),
                value: String(localized: expiry == nil ? "a11y_value_off" : "a11y_value_on"),
                valueTint: expiry == nil ? TVColor.textMuted : TVColor.ok
            )
            if let expiry {
                Text(String(
                    format: String(localized: "diagnostics_mode_until_format"),
                    expiry.formatted(date: .abbreviated, time: .shortened)
                ))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textMuted)
                .padding(.leading, 42)
            }
            TVSettingsContextLine(
                icon: "doc.text",
                title: String(localized: "diagnostics_logs_title"),
                value: logSize ?? "…"
            )
        }
        .task(id: token) { await context.loadLogSize() }
    }
}

private struct TVSettingsAboutDetail: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TVSettingsContextLine(icon: "app.badge", title: String(localized: "version"), value: TVSettingsAppInfo.version)
            TVSettingsContextLine(icon: "hammer", title: String(localized: "build"), value: TVSettingsAppInfo.build)
            TVSettingsContextLine(icon: "appletv", title: "tvOS", value: TVSettingsAppInfo.osVersion)
        }
    }
}

struct TVRemoteHint: View {
    let binding: String
    let label: String
    init(_ binding: String, _ label: String) { self.binding = binding; self.label = label }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(binding).tvFont(.caption, weight: .semibold).foregroundStyle(TVColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(label).tvFont(.meta).foregroundStyle(TVColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TVSiriRemote: View {
    /// 画出来的原始尺寸;右栏按比例缩小后摆放。
    static let size = CGSize(width: 108, height: 416)
    private let buttonColor = Color(white: 0.12)

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Spacer()
                remoteButton("power", size: 17, symbolSize: 9)
            }
            ZStack {
                Circle().fill(buttonColor)
                Circle().fill(Color(white: 0.19)).padding(16)
                    .overlay { Circle().strokeBorder(.black.opacity(0.6), lineWidth: 1).padding(16) }
                ForEach([0.0, 90.0, 180.0, 270.0], id: \.self) { degrees in
                    Circle().fill(.white.opacity(0.6)).frame(width: 3, height: 3)
                        .offset(y: -35).rotationEffect(.degrees(degrees))
                }
            }
            .frame(width: 88, height: 88)

            HStack(spacing: 14) {
                remoteButton("chevron.left", outlined: true)
                remoteButton("tv")
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 14) {
                    remoteButton("playpause.fill")
                    remoteButton("speaker.slash.fill")
                }
                VStack {
                    Image(systemName: "plus")
                    Spacer()
                    Image(systemName: "minus")
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .padding(.vertical, 12)
                .frame(width: 34, height: 82)
                .background(buttonColor, in: Capsule())
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, 18)
        .padding(.bottom, 24)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(
            LinearGradient(colors: [Color(white: 0.92), Color(white: 0.68), Color(white: 0.84)],
                           startPoint: .leading, endPoint: .trailing),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.6), lineWidth: 1)
        }
        .overlay(alignment: .topTrailing) {
            Capsule().fill(Color(white: 0.55)).frame(width: 3, height: 44)
                .offset(x: 2, y: 104)
        }
        .shadow(color: .black.opacity(0.25), radius: 18, y: 10)
        .accessibilityHidden(true)
    }

    private func remoteButton(
        _ symbol: String,
        size: CGFloat = 34,
        symbolSize: CGFloat = 14,
        outlined: Bool = false
    ) -> some View {
        Image(systemName: symbol)
            .font(.system(size: symbolSize, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(buttonColor, in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(outlined ? 0.9 : 0), lineWidth: 2) }
    }
}
#endif
