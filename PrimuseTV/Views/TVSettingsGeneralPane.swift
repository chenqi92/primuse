#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 设置 › 通用:导航样式、顶栏菜单(侧栏样式下叫菜单页面)、首页内容、遥控器连按与三击。
struct TVSettingsGeneralPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @AppStorage(TVHomeStyle.storageKey) private var homeStyle: String?
    @AppStorage(TVNavigationStyle.storageKey) private var navigationStyleRawValue: String?
    @AppStorage(TVTabBarConfiguration.storageKey) private var tabBarConfigurationRawValue = ""
    @AppStorage(TVHomeSectionConfiguration.storageKey) private var homeSectionsRawValue = ""
    @AppStorage(TVHomeLayout.storageKey) private var layoutRawValue = ""
    @AppStorage(TVRemoteShortcutPreferences.multiPressEnabledKey)
    private var remoteMultiPressShortcutsEnabled = TVRemoteShortcutPreferences.multiPressEnabledDefault
    @AppStorage(TVRemoteShortcutPreferences.triplePressEnabledKey)
    private var remoteTriplePressShortcutEnabled = TVRemoteShortcutPreferences.triplePressEnabledDefault

    var body: some View {
        TVSettingsSection {
            TVSettingsNavigationStyleRow()
            settingDivider
            menuPagesRow
            settingDivider
            navRow(
                "rectangle.3.group", PMString("ext.tv.homeStyle.title"), TVHomeStyle.resolved(homeStyle).title,
                note: .text(TVHomeStyle.resolved(homeStyle).summary),
                action: { pageState.showsHomeStyle = true }
            )
            .accessibilityIdentifier("tv.settings.homeStyle")
            settingDivider
            navRow(
                "rectangle.grid.1x2",
                PMString("ext.tv.settings.homeSections"),
                HomeFreeformWorkspace.decode(layoutRawValue).activeFreeformScheme?.name
                    ?? TVHomeSectionsSettingsView.summary(homeSectionsRawValue),
                note: .kit("ext.tv.settings.homeSections.footer"),
                kind: .homeSections,
                action: { pageState.showsHomeSectionsSettings = true }
            )
            settingDivider
            toggleRow(
                "playpause.fill",
                PMString("ext.tv.settings.remoteMultiPress"),
                detail: PMString("ext.tv.settings.remoteMultiPress.desc"),
                isOn: $remoteMultiPressShortcutsEnabled
            )
            if remoteMultiPressShortcutsEnabled {
                settingDivider
                toggleRow(
                    "backward.end.fill",
                    PMString("ext.tv.settings.remoteTriplePress"),
                    detail: PMString("ext.tv.settings.remoteTriplePress.desc"),
                    isOn: $remoteTriplePressShortcutEnabled
                )
            }
        }
    }

    /// 顶栏菜单。侧栏样式下没有顶栏,改叫「菜单页面」,说明也换成侧栏的说法。
    private var menuPagesRow: TVSettingsNavigationRow {
        let sidebar = TVSettingsNavigationStyleReader.current(navigationStyleRawValue) == .sidebar
        return navRow(
            sidebar ? "sidebar.left" : "menubar.rectangle",
            PMString(sidebar ? "ext.tv.settings.menuPages" : "ext.tv.settings.tabBar"),
            tabBarSummary(sidebar: sidebar),
            note: .kit(sidebar ? "ext.tv.settings.menuPages.footer" : "ext.tv.settings.tabBar.footer"),
            kind: .tabBar,
            action: { pageState.showsTabBarSettings = true }
        )
    }

    private func tabBarSummary(sidebar: Bool) -> String {
        let configuration = TVTabBarConfiguration.decode(tabBarConfigurationRawValue)
        guard !configuration.isDefault else { return PMString("ext.tv.settings.tabBar.default") }
        return PMString(
            "ext.tv.settings.tabBar.shownCount",
            configuration.listedItems(sidebar: sidebar).filter(configuration.isShown).count
        )
    }
}

/// 设置 › 通用 › 导航样式:两颗按钮选系统侧栏或经典顶栏,当前那颗用品牌色底。根视图读同一个键,
/// 选了当场换外壳。系统低于 tvOS 26 时「系统侧栏」字色调淡、照样能按,按了说明要 tvOS 26,
/// 不切换、不写任何键(见 `TVNavigationStyleChoice`)。
struct TVSettingsNavigationStyleRow: View {
    @AppStorage(TVNavigationStyle.storageKey) private var storedRawValue: String?
    @AppStorage(TVNavigationStyle.promptedKey) private var hasBeenPrompted = false
    @State private var explainsRequirement = false

    private static let icon = "sidebar.left"

    var body: some View {
        let supportsSidebar = TVSettingsNavigationStyleReader.systemSupportsSidebar
        let current = TVNavigationStyle.resolved(storedRawValue, supportsSidebar: supportsSidebar)
        let title = PMString("ext.tv.settings.navigationStyle")
        TVSettingsSegmentedRow(
            icon: Self.icon,
            title: title,
            options: [TVNavigationStyle.sidebar, .classic].map { style in
                TVSettingsSegmentOption(
                    id: style.rawValue,
                    title: Self.title(style),
                    isSelected: style == current,
                    isDimmed: style == .sidebar && !supportsSidebar,
                    action: { choose(style, supportsSidebar: supportsSidebar) }
                )
            },
            contextEntry: TVSettingsContextEntry(
                icon: Self.icon,
                title: title,
                value: Self.title(current),
                note: supportsSidebar
                    ? .kit("ext.tv.settings.navigationStyle.footer")
                    : .text(PMString("ext.tv.settings.navigationStyle.footer") + "\n"
                        + PMString("ext.tv.settings.navigationStyle.requiresTVOS26"))
            )
        )
        .alert(PMString("ext.tv.settings.navigationStyle.sidebar"), isPresented: $explainsRequirement) {
            Button("done", role: .cancel) {}
        } message: {
            Text(PMString("ext.tv.settings.navigationStyle.requiresTVOS26"))
        }
    }

    static func title(_ style: TVNavigationStyle) -> String {
        switch style {
        case .sidebar: PMString("ext.tv.settings.navigationStyle.sidebar")
        case .classic: PMString("ext.tv.settings.navigationStyle.classic")
        }
    }

    private func choose(_ style: TVNavigationStyle, supportsSidebar: Bool) {
        switch TVNavigationStyleChoice.choose(style, supportsSidebar: supportsSidebar) {
        case .store(let chosen):
            hasBeenPrompted = true
            storedRawValue = chosen.rawValue
        case .explainRequirement:
            explainsRequirement = true
        case .ignore:
            break
        }
    }
}
#endif
