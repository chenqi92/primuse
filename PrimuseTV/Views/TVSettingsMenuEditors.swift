#if os(tvOS)
import SwiftUI
import PrimuseKit

// MARK: - 顶栏菜单

/// 设置 → 顶栏菜单(侧栏样式下叫菜单页面):调整各页的顺序、关掉不常用的页。
///
/// tvOS 的列表拖不动,每行给「上移 / 下移」两颗按钮。设置是顶栏右上角(侧栏最下面)的独立入口,
/// 不在这张表里,也关不掉;不看内容的页至少留一个打开(`TVTabBarConfiguration.canHide`)。
/// 侧栏样式下搜索固定在侧栏最上、不认隐藏标记,也不列;两种样式共用同一份顺序。
/// 改动立刻写进 UserDefaults,根视图读同一个键,关掉当前所在的页就回到第一页。
struct TVTabBarSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TVTabBarConfiguration.storageKey) private var rawValue = ""
    @AppStorage(TVLibraryFilterConfiguration.storageKey) private var libraryFilterRawValue = ""
    @AppStorage(TVNavigationStyle.storageKey) private var navigationStyleRawValue: String?
    @FocusState private var focusedID: String?
    @State private var notice: String?

    private var configuration: TVTabBarConfiguration { .decode(rawValue) }

    private var usesSidebar: Bool {
        TVSettingsNavigationStyleReader.current(navigationStyleRawValue) == .sidebar
    }

    var body: some View {
        let configuration = self.configuration
        let sidebar = usesSidebar
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    Text(PMString(sidebar ? "ext.tv.settings.menuPages" : "ext.tv.settings.tabBar"))
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                    if sidebar {
                        // 列表里少了搜索和设置,说一声它们去哪了。
                        Text(PMString("ext.tv.settings.menuPages.footer"))
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(configuration.listedItems(sidebar: sidebar).enumerated()), id: \.element) { index, item in
                            if index > 0 {
                                Rectangle().fill(TVColor.divider).frame(height: 1).padding(.leading, 80)
                            }
                            row(item, in: configuration, sidebar: sidebar)
                        }
                    }
                    .tvPanel(radius: 20)
                    .focusSection()

                    if let notice {
                        Label(notice, systemImage: "exclamationmark.circle")
                            .tvFont(.caption, weight: .semibold)
                            .foregroundStyle(TVColor.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    TVPillButton(
                        title: PMString("ext.tv.settings.tabBar.reset"),
                        systemImage: "arrow.counterclockwise",
                        focusBinding: $focusedID,
                        focusID: Self.resetFocusID
                    ) {
                        rawValue = ""
                        notice = nil
                        focusedID = Self.toggleFocusID(TVTabBarConfiguration.defaultOrder[0])
                    }
                    .disabled(configuration.isDefault)
                    .padding(.top, 8)

                    libraryFilterSection
                        .padding(.top, 24)
                }
                .frame(maxWidth: 1200, alignment: .leading)
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            }
        }
        .onExitCommand { dismiss() }
    }

    // MARK: 资料库分类

    private var libraryFilterConfiguration: TVLibraryFilterConfiguration {
        .decode(libraryFilterRawValue)
    }

    /// 资料库页头「分类」菜单里能关掉的几项。专辑、歌曲这些藏品本身一直在。
    private var libraryFilterSection: some View {
        let configuration = libraryFilterConfiguration
        let optional = TVLibraryFilter.allCases.filter(\.isOptional)
        return VStack(alignment: .leading, spacing: 16) {
            Text("library_filters_settings_title")
                .tvFont(.sectionTitle)
                .foregroundStyle(TVColor.text)
            VStack(spacing: 0) {
                ForEach(Array(optional.enumerated()), id: \.element) { index, filter in
                    if index > 0 {
                        Rectangle().fill(TVColor.divider).frame(height: 1).padding(.leading, 80)
                    }
                    libraryFilterRow(filter, isShown: configuration.isShown(filter))
                }
            }
            .tvPanel(radius: 20)
            .focusSection()
        }
    }

    private func libraryFilterRow(_ filter: TVLibraryFilter, isShown: Bool) -> some View {
        TVFocusButton(
            radius: 14, scale: 1.0, lift: 0,
            action: {
                var updated = libraryFilterConfiguration
                updated.setShown(!isShown, for: filter)
                libraryFilterRawValue = updated.encoded()
            },
            focusBinding: $focusedID,
            focusID: "libraryFilter." + filter.rawValue
        ) { focused in
            HStack(spacing: 18) {
                Image(systemName: filter.icon)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(isShown ? TVColor.text : TVColor.textGhost)
                    .frame(width: 44)
                Text(filter.display)
                    .tvFont(.cardTitle, weight: focused ? .bold : .medium)
                    .foregroundStyle(isShown ? TVColor.text : TVColor.textMuted)
                Spacer(minLength: 0)
                ZStack(alignment: isShown ? .trailing : .leading) {
                    Capsule().fill(isShown ? AnyShapeStyle(TVColor.brand)
                                           : AnyShapeStyle(TVColor.surfaceStrong))
                        .frame(width: 62, height: 34)
                    Circle().fill(.white).frame(width: 28, height: 28).padding(3)
                }
                .animation(.easeOut(duration: 0.18), value: isShown)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : .clear,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 16)
        .accessibilityLabel(Text(filter.display))
        .accessibilityValue(Text(isShown
            ? PMString("ext.tv.sources.status.enabled")
            : PMString("ext.tv.sources.status.disabled")))
    }

    private static let resetFocusID = "tabBar.reset"
    private static func toggleFocusID(_ item: TVTabBarItem) -> String { "tabBar.toggle." + item.rawValue }
    private static func upFocusID(_ item: TVTabBarItem) -> String { "tabBar.up." + item.rawValue }
    private static func downFocusID(_ item: TVTabBarItem) -> String { "tabBar.down." + item.rawValue }

    private func row(_ item: TVTabBarItem, in configuration: TVTabBarConfiguration, sidebar: Bool) -> some View {
        TVOrderedSettingRow(
            icon: item.tvIcon,
            title: item.tvTitle,
            hint: item.dependsOnContent ? PMString("ext.tv.settings.tabBar.contentHint") : nil,
            isShown: configuration.isShown(item),
            canMoveUp: configuration.canMoveListed(item, by: -1, sidebar: sidebar),
            canMoveDown: configuration.canMoveListed(item, by: 1, sidebar: sidebar),
            focusBinding: $focusedID,
            toggleFocusID: Self.toggleFocusID(item),
            upFocusID: Self.upFocusID(item),
            downFocusID: Self.downFocusID(item),
            onToggle: { toggle(item) },
            onMove: { move(item, by: $0) }
        )
    }

    private func toggle(_ item: TVTabBarItem) {
        var updated = configuration
        if updated.isShown(item) {
            guard updated.setShown(false, for: item) else {
                notice = PMString("ext.tv.settings.tabBar.keepOne")
                return
            }
        } else {
            updated.setShown(true, for: item)
        }
        notice = nil
        rawValue = updated.encoded()
    }

    /// 挪完焦点跟着这一行走;挪到头了那颗按钮会变成不可用,焦点换到反方向那颗上。
    /// 侧栏样式下存盘顺序里隔着没列出的搜索时一起越过(`moveListed`)。
    private func move(_ item: TVTabBarItem, by offset: Int) {
        let sidebar = usesSidebar
        var updated = configuration
        updated.moveListed(item, by: offset, sidebar: sidebar)
        notice = nil
        rawValue = updated.encoded()
        if updated.canMoveListed(item, by: offset, sidebar: sidebar) {
            focusedID = offset < 0 ? Self.upFocusID(item) : Self.downFocusID(item)
        } else {
            focusedID = offset < 0 ? Self.downFocusID(item) : Self.upFocusID(item)
        }
    }
}
// MARK: - 可排序的开关行

/// 顶栏菜单、首页内容这类「开关 + 上移 / 下移」的设置行。tvOS 的列表拖不动,挪动靠两颗按钮;
/// 挪到头的那颗变成不可用,焦点由父视图换到反方向那颗上。
struct TVOrderedSettingRow: View {
    let icon: String
    let title: String
    var hint: String?
    let isShown: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    var focusBinding: FocusState<String?>.Binding
    let toggleFocusID: String
    let upFocusID: String
    let downFocusID: String
    let onToggle: () -> Void
    let onMove: (Int) -> Void

    var body: some View {
        HStack(spacing: 14) {
            TVFocusButton(
                radius: 14, scale: 1.0, lift: 0,
                action: onToggle,
                focusBinding: focusBinding,
                focusID: toggleFocusID
            ) { focused in
                HStack(spacing: 18) {
                    Image(systemName: icon)
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(isShown ? TVColor.text : TVColor.textGhost)
                        .frame(width: 44)
                    Text(title)
                        .tvFont(.cardTitle, weight: focused ? .bold : .medium)
                        .foregroundStyle(isShown ? TVColor.text : TVColor.textMuted)
                    Spacer(minLength: 0)
                    ZStack(alignment: isShown ? .trailing : .leading) {
                        Capsule().fill(isShown ? AnyShapeStyle(TVColor.brand)
                                               : AnyShapeStyle(TVColor.surfaceStrong))
                            .frame(width: 62, height: 34)
                        Circle().fill(.white).frame(width: 28, height: 28).padding(3)
                    }
                    .animation(.easeOut(duration: 0.18), value: isShown)
                }
                .padding(.horizontal, 22).padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                .background(focused ? TVColor.surfaceStrong : .clear,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .accessibilityLabel(Text(title))
            .accessibilityHint(Text(hint ?? ""))
            .accessibilityValue(Text(isShown
                ? PMString("ext.tv.sources.status.enabled")
                : PMString("ext.tv.sources.status.disabled")))

            moveButton(by: -1, icon: "chevron.up", enabled: canMoveUp,
                       label: PMString("ext.tv.settings.tabBar.moveUp"), focusID: upFocusID)
            moveButton(by: 1, icon: "chevron.down", enabled: canMoveDown,
                       label: PMString("ext.tv.settings.tabBar.moveDown"), focusID: downFocusID)
        }
        .padding(.vertical, 6)
        .padding(.trailing, 16)
    }

    private func moveButton(by offset: Int, icon: String, enabled: Bool, label: String, focusID: String) -> some View {
        TVFocusButton(
            radius: 14, scale: 1.06, lift: 0,
            action: { onMove(offset) },
            focusBinding: focusBinding,
            focusID: focusID
        ) { focused in
            Image(systemName: icon)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(!enabled ? TVColor.textGhost : (focused ? TVColor.bg : TVColor.text))
                .frame(width: 64, height: 64)
                .background(focused ? AnyShapeStyle(TVColor.text) : AnyShapeStyle(TVColor.surfaceStrong),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .disabled(!enabled)
        .accessibilityLabel(Text(label))
    }
}

// MARK: - 首页内容

/// 设置 → 首页内容:调整电视首页各排的顺序、关掉不想看的排。至少留一排
/// (`TVHomeSectionConfiguration.canHide`)。改动立刻写进 UserDefaults,首页读同一个键。
struct TVHomeSectionsSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MusicIntelligenceService.self) private var intelligence
    @AppStorage(TVHomeSectionConfiguration.storageKey) private var rawValue = ""
    @AppStorage(TVHomeLayout.storageKey) private var layoutRawValue = ""
    @FocusState private var focusedID: String?
    @State private var notice: String?

    private var configuration: TVHomeSectionConfiguration { .decode(rawValue) }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    Text(PMString("ext.tv.settings.homeSections"))
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                    TVHomeLayoutEditor(rawValue: $layoutRawValue)
                    if !HomeFreeformWorkspace.decode(layoutRawValue).isFreeformActive {
                        classicSections
                    }
                }
                .frame(maxWidth: 1200, alignment: .leading)
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            }
        }
        .onExitCommand { dismiss() }
    }

    @ViewBuilder private var classicSections: some View {
        let configuration = self.configuration
        VStack(spacing: 0) {
            ForEach(Array(configuration.order.enumerated()), id: \.element) { index, section in
                if index > 0 {
                    Rectangle().fill(TVColor.divider).frame(height: 1).padding(.leading, 80)
                }
                TVOrderedSettingRow(
                    icon: Self.icon(section),
                    title: title(section),
                    hint: section == .albumPick ? String(localized: "home_section_album_pick_hint") : nil,
                    isShown: configuration.isShown(section),
                    canMoveUp: configuration.canMove(section, by: -1),
                    canMoveDown: configuration.canMove(section, by: 1),
                    focusBinding: $focusedID,
                    toggleFocusID: Self.toggleFocusID(section),
                    upFocusID: Self.upFocusID(section),
                    downFocusID: Self.downFocusID(section),
                    onToggle: { toggle(section) },
                    onMove: { move(section, by: $0) }
                )
            }
        }
        .tvPanel(radius: 20)
        .focusSection()

        if let notice {
            Label(notice, systemImage: "exclamationmark.circle")
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(TVColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }

        TVPillButton(
            title: PMString("ext.tv.settings.tabBar.reset"),
            systemImage: "arrow.counterclockwise",
            focusBinding: $focusedID,
            focusID: "homeSections.reset"
        ) {
            rawValue = ""
            notice = nil
            focusedID = Self.toggleFocusID(TVHomeSectionConfiguration.defaultOrder[0])
        }
        .disabled(configuration.isDefault)
        .padding(.top, 8)
    }

    static func summary(_ rawValue: String) -> String {
        let configuration = TVHomeSectionConfiguration.decode(rawValue)
        guard !configuration.isDefault else { return PMString("ext.tv.settings.tabBar.default") }
        return PMString("ext.tv.settings.tabBar.shownCount", configuration.visibleSections.count)
    }

    private func title(_ section: TVHomeSection) -> String {
        Self.title(section, remoteRecommendations: intelligence.shouldShowRemoteRecommendations)
    }

    /// 与首页上这一排的标题一致:推荐那一排开着智能服务时叫「场景推荐」。设置主页右栏也用它。
    static func title(_ section: TVHomeSection, remoteRecommendations: Bool) -> String {
        switch section {
        case .albumPick: String(localized: "home_section_album_pick")
        case .homeScenes: String(localized: "listening_scene_row_title")
        case .recommendations:
            remoteRecommendations
                ? PMString("ai_recommendation_home_title")
                : PMString("ext.tv.home.madeForYou")
        case .recentlyPlayed: PMString("ext.tv.home.recentlyPlayed")
        case .genres: String(localized: "tab_genres")
        case .likedAlbums: String(localized: "library_liked_albums_title")
        case .recentlyAdded: PMString("ext.tv.home.recentlyAdded")
        case .allSongs: PMString("ext.tv.home.allSongs")
        case .radio: PMString("ext.tv.radio.title")
        }
    }

    static func icon(_ section: TVHomeSection) -> String {
        switch section {
        case .albumPick: "opticaldisc"
        case .homeScenes: "sofa.fill"
        case .recommendations: "sparkles"
        case .recentlyPlayed: "clock.arrow.circlepath"
        case .genres: "guitars"
        case .likedAlbums: LikeSymbolStyle.current.filled
        case .recentlyAdded: "clock.badge.checkmark"
        case .allSongs: "music.note"
        case .radio: "radio.fill"
        }
    }

    private static func toggleFocusID(_ section: TVHomeSection) -> String { "homeSections.toggle." + section.rawValue }
    private static func upFocusID(_ section: TVHomeSection) -> String { "homeSections.up." + section.rawValue }
    private static func downFocusID(_ section: TVHomeSection) -> String { "homeSections.down." + section.rawValue }

    private func toggle(_ section: TVHomeSection) {
        var updated = configuration
        if updated.isShown(section) {
            guard updated.setShown(false, for: section) else {
                notice = PMString("ext.tv.settings.homeSections.keepOne")
                return
            }
        } else {
            updated.setShown(true, for: section)
        }
        notice = nil
        rawValue = updated.encoded()
    }

    /// 挪完焦点跟着这一行走;挪到头了那颗按钮会变成不可用,焦点换到反方向那颗上。
    private func move(_ section: TVHomeSection, by offset: Int) {
        var updated = configuration
        updated.move(section, by: offset)
        notice = nil
        rawValue = updated.encoded()
        if updated.canMove(section, by: offset) {
            focusedID = offset < 0 ? Self.upFocusID(section) : Self.downFocusID(section)
        } else {
            focusedID = offset < 0 ? Self.downFocusID(section) : Self.upFocusID(section)
        }
    }
}
#endif
