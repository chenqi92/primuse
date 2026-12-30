#if os(iOS)
import SwiftUI

enum AppNavigationMode: String, CaseIterable, Sendable {
    case standard
    case minimal
    case homeOnly

    static let storageKey = "primuse.navigation.mode.v1"

    static func resolve(_ rawValue: String) -> AppNavigationMode {
        AppNavigationMode(rawValue: rawValue) ?? .standard
    }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "navigation_standard_mode"
        case .minimal: "minimal_mode_title"
        case .homeOnly: "navigation_home_only_mode"
        }
    }
}

enum AppNavigationRootLayout: Equatable, Sendable {
    case standardTabs
    case standardSidebar
    case minimal
    case homeOnly

    func tabConfiguration(hiddenMask: Int, extraSection: LibrarySection? = nil) -> AppTabConfiguration {
        switch self {
        case .standardTabs: AppTabConfiguration(hiddenMask: hiddenMask, extraSection: extraSection)
        case .standardSidebar, .minimal: AppTabConfiguration()
        case .homeOnly: AppTabConfiguration.homeOnly
        }
    }
}

enum AppTabSelectionPolicy {
    static func resolve(_ storedValue: Int, extraSection: LibrarySection? = nil) -> Int {
        if storedValue == AppTabConfiguration.extraTabValue, extraSection != nil { return storedValue }
        return (AppNavigationTab(rawValue: storedValue) ?? .home).rawValue
    }
}

enum AppNavigationTab: Int, CaseIterable, Identifiable {
    case home, library, search, settings

    var id: Int { rawValue }
    var titleKey: String {
        switch self {
        case .home: "home_title"
        case .library: "library_title"
        case .search: "search_title"
        case .settings: "settings_title"
        }
    }
    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .library: "books.vertical"
        case .search: "magnifyingglass"
        case .settings: "gearshape"
        }
    }
}

struct AppTabConfiguration: Equatable {
    static let homeOnly: Self = {
        var configuration = Self()
        for tab in AppNavigationTab.allCases where tab != .home {
            configuration.setVisible(false, for: tab)
        }
        return configuration
    }()

    static let storageKey = "primuse.navigation.hiddenTabs.v1"
    /// 搜索是否和其余标签排在同一条里。默认关:系统把搜索单独放成右边的一颗圆键。
    static let joinsSearchTabStorageKey = "primuse.navigation.joinsSearchTab"
    // 原有四项的编号也用于快捷键、恢复和隐藏掩码。附加标签只由所选分类决定。
    static let extraTabValue = 4
    static let extraSectionStorageKey = "primuse.navigation.extraSection.v1"
    static let scrollToTopStorageKey = "primuse.navigation.scrollToTopOnReselect"
    let extraSection: LibrarySection?
    private(set) var hiddenMask: Int

    init(hiddenMask: Int = 0, extraSection: LibrarySection? = nil) {
        self.extraSection = extraSection
        let mask = hiddenMask & 15
        self.hiddenMask = mask == 15 ? 14 : mask
    }

    var visibleTabs: [AppNavigationTab] { AppNavigationTab.allCases.filter(isVisible) }

    func isVisible(_ tab: AppNavigationTab) -> Bool {
        hiddenMask & (1 << tab.rawValue) == 0
    }

    mutating func setVisible(_ visible: Bool, for tab: AppNavigationTab) {
        if visible {
            hiddenMask &= ~(1 << tab.rawValue)
        } else if visibleTabs.count > 1 {
            hiddenMask |= 1 << tab.rawValue
        }
    }

    func selection(for storedValue: Int) -> Int {
        if storedValue == Self.extraTabValue, extraSection != nil { return storedValue }
        if let tab = AppNavigationTab(rawValue: storedValue), isVisible(tab) { return storedValue }
        return visibleTabs.first!.rawValue
    }
}

enum AppNavigationLayoutPolicy {
    /// `allowsSidebar` 只在 iPad 上为 true。iPhone 的宽度等级会随开合
    /// (iPhone Duo 内外屏)和大屏机型横竖屏来回翻转，整棵根视图在侧边栏和
    /// 标签栏之间互换会把各页已经推进去的详情页全部清掉；TabView 自己就能
    /// 适配这些形态，所以 iPhone 始终留在标签栏。
    static func rootLayout(
        mode: AppNavigationMode,
        usesRegularWidth: Bool,
        allowsSidebar: Bool
    ) -> AppNavigationRootLayout {
        switch mode {
        case .standard: usesRegularWidth && allowsSidebar ? .standardSidebar : .standardTabs
        case .minimal: .minimal
        case .homeOnly: .homeOnly
        }
    }
}

enum AppBottomChromeOwner: Equatable, Sendable {
    case systemTabBar
    case minimalNavigation
    case batchSelection
}

enum AppNavigationChromePolicy {
    static func bottomChromeOwner(
        mode: AppNavigationMode,
        batchSelectionActive: Bool
    ) -> AppBottomChromeOwner {
        if batchSelectionActive { return .batchSelection }
        return mode == .standard ? .systemTabBar : .minimalNavigation
    }

    static func hidesSystemTabBar(
        mode: AppNavigationMode,
        batchSelectionActive: Bool
    ) -> Bool {
        bottomChromeOwner(
            mode: mode,
            batchSelectionActive: batchSelectionActive
        ) != .systemTabBar
    }
}

/// 菜单跟随首页的导航项，推入详情后由详情自己的返回键和工具栏接管。
struct HomeOnlyMenu: View {
    @Environment(\.playerNavigationAction) private var navigate
    @Environment(\.openLibraryDestination) private var openLibrary
    @State private var editing = false

    var body: some View {
        Menu {
            Button("search_title", systemImage: "magnifyingglass") { navigate?(.search) }
            Button("library_title", systemImage: "books.vertical") { openLibrary?(.root) }
            Divider()
            Button("navigation_edit_home", systemImage: "square.and.pencil") { editing = true }
            Button("settings_title", systemImage: "gearshape") { navigate?(.settings) }
        } label: {
            Label("more", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .accessibilityIdentifier("navigation.homeOnly.menu")
        .sheet(isPresented: $editing) {
            NavigationStack {
                HomeInterfaceEditor()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("done") { editing = false }
                                .accessibilityIdentifier("navigation.homeOnly.finishEditing")
                        }
                    }
            }
        }
    }
}

/// 资料库这一页签本身，同 `HomeTabPage`：外壳重算时不跟着整页重跑。深链要靠父视图送进来，
/// 所以比较建页时那一刻的深链值（绑定两边读到的都是同一份当前值，比不出变化）。
struct LibraryTabPage: View, @MainActor Equatable {
    let deepLink: Binding<LibraryDeepLink?>
    let deepLinkValue: LibraryDeepLink?
    let targetMinimalSection: LibrarySection?
    let onActiveSectionChange: (LibrarySection?) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.deepLinkValue == rhs.deepLinkValue && lhs.targetMinimalSection == rhs.targetMinimalSection
    }

    var body: some View { LibraryView(deepLink: deepLink, targetMinimalSection: targetMinimalSection, onActiveSectionChange: onActiveSectionChange) }
}

struct AppTabVisibilityEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var configuration: AppTabConfiguration
    let apply: (AppTabConfiguration) -> Void
    @State private var joinsSearchTab = UserDefaults.standard.bool(
        forKey: AppTabConfiguration.joinsSearchTabStorageKey
    )

    @State private var extraSection = LibrarySection(
        rawValue: UserDefaults.standard.string(forKey: AppTabConfiguration.extraSectionStorageKey) ?? ""
    )
    @State private var scrollToTop = UserDefaults.standard.bool(forKey: AppTabConfiguration.scrollToTopStorageKey)

    /// 只有系统会把搜索单独放成一颗键的版本才有这个选择。
    private var offersSearchTabJoining: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(AppNavigationTab.allCases) { tab in
                    Toggle(isOn: Binding(
                        get: { configuration.isVisible(tab) },
                        set: { configuration.setVisible($0, for: tab) }
                    )) {
                        Label(LocalizedStringKey(tab.titleKey), systemImage: tab.symbol)
                    }
                    .disabled(configuration.isVisible(tab) && configuration.visibleTabs.count == 1)
                    .accessibilityIdentifier("navigation.tab.\(tab.rawValue)")
                }
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Section {
                        Picker("navigation_tabs_extra", selection: $extraSection) {
                            Text("status_disabled").tag(nil as LibrarySection?)
                            ForEach(LibraryDisplayConfiguration.defaultSectionOrder) { section in
                                Label(section.title, systemImage: section.icon).tag(Optional(section))
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("navigation.extraTab")
                        Toggle("navigation_tabs_scroll_to_top", isOn: $scrollToTop)
                            .accessibilityIdentifier("navigation.scrollToTop")
                    }
                }
                if offersSearchTabJoining {
                    Section {
                        Toggle(isOn: $joinsSearchTab) {
                            SettingsInfoLabel("navigation_tabs_join_search") { Text("navigation_tabs_join_search_footer") }
                        }
                        .disabled(!configuration.isVisible(.search))
                        .accessibilityIdentifier("navigation.joinSearchTab")
                    }
                }
            }
            .navigationTitle("navigation_tabs_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") {
                        dismiss()
                        apply(configuration)
                        if UIDevice.current.userInterfaceIdiom == .phone {
                            let defaults = UserDefaults.standard
                            defaults.set(extraSection?.rawValue ?? "", forKey: AppTabConfiguration.extraSectionStorageKey)
                            defaults.set(scrollToTop, forKey: AppTabConfiguration.scrollToTopStorageKey)
                        }
                        UserDefaults.standard.set(
                            joinsSearchTab,
                            forKey: AppTabConfiguration.joinsSearchTabStorageKey
                        )
                    }
                    .accessibilityIdentifier("navigation.applyTabs")
                }
            }
        }
    }
}
#endif
