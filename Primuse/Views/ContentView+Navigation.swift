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

    func tabConfiguration(hiddenMask: Int) -> AppTabConfiguration {
        switch self {
        case .standardTabs: AppTabConfiguration(hiddenMask: hiddenMask)
        case .standardSidebar, .minimal: AppTabConfiguration()
        case .homeOnly: AppTabConfiguration.homeOnly
        }
    }
}

enum AppTabSelectionPolicy {
    static func resolve(_ storedValue: Int) -> Int {
        (0...3).contains(storedValue) ? storedValue : 0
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
    private(set) var hiddenMask: Int

    init(hiddenMask: Int = 0) {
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
#endif
