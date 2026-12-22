#if os(tvOS)
import SwiftUI
import PrimuseKit

extension TVSettingsCategory {
    /// 左栏的名字,复用已有的设置段名(「播放器」与 Mac 设置里同一组同名)。
    var title: String {
        switch self {
        case .general: PMString("ext.tv.settings.general")
        case .appearance: String(localized: "appearance")
        case .playback: String(localized: "playback")
        case .player: String(localized: "player_appearance_title")
        case .lyrics: String(localized: "Lyrics")
        case .library: String(localized: "library")
        case .search: PMString("ext.tv.nav.search")
        case .sync: String(localized: "sync")
        case .about: String(localized: "about")
        }
    }

    /// 焦点停在左栏这一类时右栏说明卡写什么。
    var contextEntry: TVSettingsContextEntry {
        TVSettingsContextEntry(icon: symbolName, title: title, note: .app("tv_settings_context_default"), kind: .category)
    }
}

/// 这台电视用的导航样式:设置页据此给「顶栏菜单 / 菜单页面」换说法和列表。
enum TVSettingsNavigationStyleReader {
    /// 系统侧栏要 tvOS 26。
    static var systemSupportsSidebar: Bool {
        if #available(tvOS 26, *) { return true }
        return false
    }

    static func current(_ storedRawValue: String?) -> TVNavigationStyle {
        TVNavigationStyle.resolved(storedRawValue, supportsSidebar: systemSupportsSidebar)
    }
}

// MARK: - 共享状态

/// 设置页两栏之间共享的状态。读它的只有左栏、右栏容器和 Menu 修饰器;`TVSettingsView` 只持有不读,
/// 换类、跨栏都不让整页重算。
@MainActor
@Observable
final class TVSettingsFocusBridge {
    /// 右栏正在显示的那一类(左栏焦点停稳以后才换)。
    var category: TVSettingsCategory
    /// 焦点在左栏里。
    var isInCategoryColumn = true
    /// 右栏按 Menu 时加一:左栏把焦点拿回当前分类。
    var restoreToken = 0

    init(category: TVSettingsCategory) {
        self.category = category
    }
}

/// 设置这一次打开期间的状态:各个子页开没开、诊断模式、手动同步的进度与结果。
/// 放在页面这一层,换类时不丢(同步到一半切到别的类再回来,仍显示同步中);覆盖层都挂在 `TVSettingsView` 外层。
@MainActor
@Observable
final class TVSettingsPageState {
    var showsEffectPicker: Bool
    var showsThemePicker: Bool
    var showsAppIconPicker = false
    var showsHiddenAppIcons = false
    var showsAISettings = false
    var showsBuildNotes = false
    var showsDeveloperTips = false
    var showsDiagnostics: Bool
    var showsMetadata = false
    var showsScraperSettings: Bool
    var showsScrobbleSettings: Bool
    var showsCommentSettings = false
    var showsMedleySettings = false
    var showsTabBarSettings = false
    var showsHomeStyle = false
    var showsHomeSectionsSettings = false
    var showsBackdropSettings: Bool
    var showsBackdropCache = false
    var showsTranslationPanel = false
    /// 诊断模式开着时「诊断报告」那一行写「已启用」,提醒还在多记日志;关掉诊断页时重读。
    var diagnosticModeActive = FileLogger.isDiagnosticModeActive
    var isSyncing = false
    /// 上一次手动同步的结果(一句话);改了 iCloud 同步开关就清掉。
    var syncMessage: String?

    init(
        showsEffectPicker: Bool = false,
        showsThemePicker: Bool = false,
        showsDiagnostics: Bool = false,
        showsScraperSettings: Bool = false,
        showsScrobbleSettings: Bool = false,
        showsBackdropSettings: Bool = false
    ) {
        self.showsEffectPicker = showsEffectPicker
        self.showsThemePicker = showsThemePicker
        self.showsDiagnostics = showsDiagnostics
        self.showsScraperSettings = showsScraperSettings
        self.showsScrobbleSettings = showsScrobbleSettings
        self.showsBackdropSettings = showsBackdropSettings
    }
}

extension TVSettingsPageState {
    /// 有子页开着。子页自己都处理 Menu;这是冒泡上来时的兜底。串烧、播放页背景、背景缓存以前不在兜底链条里
    /// (冒泡上来会把设置整个关掉),现在也算上。
    var hasOpenSubpage: Bool {
        showsHiddenAppIcons || showsAppIconPicker || showsTabBarSettings || showsHomeStyle || showsHomeSectionsSettings
            || showsMetadata || showsScraperSettings || showsScrobbleSettings || showsCommentSettings
            || showsTranslationPanel || showsAISettings || showsDiagnostics || showsBuildNotes || showsDeveloperTips || showsThemePicker
            || showsEffectPicker || showsMedleySettings || showsBackdropSettings || showsBackdropCache
    }

    /// 冒泡上来的 Menu 关掉最上层那个子页;前面的顺序同拆分前。
    func closeTopmostSubpage() {
        if showsHiddenAppIcons {
            showsHiddenAppIcons = false
        } else if showsAppIconPicker {
            showsAppIconPicker = false
        } else if showsTabBarSettings {
            showsTabBarSettings = false
        } else if showsHomeStyle {
            showsHomeStyle = false
        } else if showsHomeSectionsSettings {
            showsHomeSectionsSettings = false
        } else if showsMetadata {
            showsMetadata = false
        } else if showsScraperSettings {
            showsScraperSettings = false
        } else if showsScrobbleSettings {
            showsScrobbleSettings = false
        } else if showsCommentSettings {
            showsCommentSettings = false
        } else if showsTranslationPanel {
            showsTranslationPanel = false
        } else if showsAISettings {
            showsAISettings = false
        } else if showsBuildNotes {
            showsBuildNotes = false
        } else if showsDeveloperTips {
            showsDeveloperTips = false
        } else if showsDiagnostics {
            showsDiagnostics = false
        } else if showsThemePicker {
            showsThemePicker = false
        } else if showsEffectPicker {
            showsEffectPicker = false
        } else if showsMedleySettings {
            showsMedleySettings = false
        } else if showsBackdropSettings {
            showsBackdropSettings = false
        } else if showsBackdropCache {
            showsBackdropCache = false
        }
    }
}

// MARK: - Menu

/// Menu 怎么退(见 `TVSettingsExitPolicy`)。只在这一层读跨栏状态和子页开关:焦点跨栏、开关子页时只重算这个修饰器。
struct TVSettingsExitModifier: ViewModifier {
    let pageState: TVSettingsPageState
    let bridge: TVSettingsFocusBridge
    let isEmbeddedInSidebar: Bool
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        let action = TVSettingsExitPolicy.action(
            hasOpenSubpage: pageState.hasOpenSubpage,
            isInCategoryColumn: bridge.isInCategoryColumn,
            isEmbeddedInSidebar: isEmbeddedInSidebar
        )
        // 嵌在侧栏里、焦点在左栏时不拦:交给系统展开侧栏。
        content.onExitCommand(perform: action == .passToSystem ? nil : { perform(action) })
    }

    private func perform(_ action: TVSettingsExitAction) {
        switch action {
        case .closeSubpage: pageState.closeTopmostSubpage()
        case .returnToCategories: bridge.restoreToken &+= 1
        case .dismissSettings: dismiss()
        case .passToSystem: break
        }
    }
}

// MARK: - 左栏

/// 设置左栏:分类。`@FocusState` 和停稳计时都局部化在这里,上下浏览只重画这一栏。
struct TVSettingsCategoryColumn: View {
    let bridge: TVSettingsFocusBridge
    let focusContext: TVSettingsFocusContext
    /// 整页弹出时左栏顶上写「设置」;嵌在侧栏里不写(侧栏上已经写着)。
    let showsTitle: Bool
    let topInset: CGFloat
    let debugLanding: TVSettingsCategory?

    @FocusState private var focusedID: String?
    /// 焦点还在这一栏(过滤 tvOS 在相邻两行之间切换时瞬时落空的那一次 nil)。
    @State private var isColumnFocused = true
    /// 这一栏拿到过焦点没有。刚打开设置时 tvOS 常把焦点给第一行、不认 `defaultFocus`。
    @State private var hasReceivedFocus = false
    @State private var switchTask: Task<Void, Never>?
    @State private var leaveTask: Task<Void, Never>?

    /// 等单步焦点起落(约 130ms)稳定后再换右栏:连续扫过中间几类时不拆建右栏。
    private static let switchDelay = Duration.milliseconds(160)
    private static let leaveDelay = Duration.milliseconds(40)

    /// 焦点是不是进了系统侧栏(侧栏样式)。从左栏往左进系统侧栏不算进了右栏,不改跨栏状态。
    /// 只在计时任务里读,不在 body 里读:侧栏进出不让左栏重算。
    private static var isSystemSidebarFocused: Bool { TVSidebarFocusState.shared.isSidebarFocused }

    var body: some View {
        let selected = bridge.category
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                if showsTitle {
                    Text(PMString("ext.tv.settings.eyebrow"))
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                        .padding(.leading, 24)
                        .padding(.bottom, 18)
                }
                ForEach(TVSettingsCategory.allCases, id: \.self) { item in
                    TVSettingsCategoryRow(
                        item: item,
                        isSelected: item == selected,
                        showsRestSelection: item == selected && !isColumnFocused,
                        focus: $focusedID,
                        onSelect: { select(item) }
                    )
                }
            }
            .padding(.top, topInset)
            .padding(.bottom, TVSettingsLayout.verticalInset)
        }
        .scrollClipDisabled()
        .focusSection()
        .defaultFocus($focusedID, selected.rawValue, priority: .userInitiated)
        #if DEBUG
        .task {
            guard let debugLanding else { return }
            try? await Task.sleep(for: .milliseconds(600))
            focusedID = debugLanding.rawValue
        }
        #endif
        .onChange(of: bridge.restoreToken) { _, _ in
            focusedID = bridge.category.rawValue
        }
        .onChange(of: focusedID) { _, id in
            focusChanged(to: id)
        }
        .onDisappear {
            switchTask?.cancel()
            leaveTask?.cancel()
        }
    }

    /// 按下一类:不等停稳,马上换右栏。
    private func select(_ item: TVSettingsCategory) {
        switchTask?.cancel()
        if bridge.category != item { bridge.category = item }
    }

    private func focusChanged(to id: String?) {
        if let id, let item = TVSettingsCategory(rawValue: id) {
            leaveTask?.cancel()
            leaveTask = nil
            // 焦点从栏外进来(刚打开设置、从右栏或系统侧栏回来)却落在别的一类上:放回当前这一类,
            // 不换右栏。只有在这一栏里上下移动才换类。
            let isEntering = !hasReceivedFocus || !isColumnFocused
            hasReceivedFocus = true
            if !isColumnFocused { isColumnFocused = true }
            if !bridge.isInCategoryColumn { bridge.isInCategoryColumn = true }
            switchTask?.cancel()
            if isEntering, item != bridge.category {
                focusedID = bridge.category.rawValue
                return
            }
            focusContext.focus(item.contextEntry)
            guard item != bridge.category else { return }
            // 每次焦点变化都先取消上一个计时,所以没被取消就说明焦点一直停在这一类上。
            // 不在计时里回读 `focusedID`:在 body 外读 FocusState 拿到的是初值(SwiftUI 会报运行时警告)。
            switchTask = Task { @MainActor in
                try? await Task.sleep(for: Self.switchDelay)
                guard !Task.isCancelled else { return }
                bridge.category = item
            }
        } else {
            switchTask?.cancel()
            leaveTask?.cancel()
            leaveTask = Task { @MainActor in
                try? await Task.sleep(for: Self.leaveDelay)
                // 焦点回到这一栏时这个计时已被取消。
                guard !Task.isCancelled, !Self.isSystemSidebarFocused else { return }
                if isColumnFocused { isColumnFocused = false }
                if bridge.isInCategoryColumn { bridge.isInCategoryColumn = false }
            }
        }
    }
}

/// 左栏的一类:图标和名字。焦点在它上面时反白;焦点在右栏时当前这一类垫一层浅底;
/// 在左栏上下浏览时只反白焦点那一行,不给旧的选中项垫底(免得滞后拖影)。
struct TVSettingsCategoryRow: View {
    let item: TVSettingsCategory
    let isSelected: Bool
    let showsRestSelection: Bool
    let focus: FocusState<String?>.Binding
    let onSelect: () -> Void

    var body: some View {
        TVFocusButton(
            radius: 14, scale: 1.0, lift: 0, ring: false,
            action: onSelect,
            focusBinding: focus,
            focusID: item.rawValue
        ) { focused in
            HStack(spacing: 18) {
                Image(systemName: item.symbolName)
                    .font(.system(size: 24, weight: .semibold))
                    .frame(width: 36)
                    .foregroundStyle(focused ? TVColor.onFocusFill : (showsRestSelection ? TVColor.text : TVColor.textFaint))
                    .accessibilityHidden(true)
                Text(item.title)
                    .tvFont(.rowTitle)
                    .foregroundStyle(focused ? TVColor.onFocusFill : (showsRestSelection ? TVColor.text : TVColor.textMuted))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                focused ? TVColor.focusFill : (showsRestSelection ? TVColor.surface : Color.clear),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .accessibilityLabel(Text(item.title))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("tv.settings.category.\(item.rawValue)")
    }
}

// MARK: - 右栏

/// 中间一栏:选中那一类的设置行。只有这一层读 `bridge.category`,换类时只重建这里(并回到顶上)。
struct TVSettingsCategoryPane: View {
    let bridge: TVSettingsFocusBridge
    let pageState: TVSettingsPageState
    let topInset: CGFloat
    let navigate: (TVRoot.Tab) -> Void

    var body: some View {
        let category = bridge.category
        ScrollView(.vertical, showsIndicators: false) {
            TVSettingsCategoryContent(category: category, pageState: pageState, navigate: navigate)
                .padding(.horizontal, TVSettingsLayout.paneGutter)
                .padding(.top, topInset)
                .padding(.bottom, TVSettingsLayout.verticalInset)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, -TVSettingsLayout.paneGutter)
        .focusSection()
        .id(category)
    }
}

/// 按类挑视图:每一类只声明自己用到的设置,换类只构建那一类。
private struct TVSettingsCategoryContent: View {
    let category: TVSettingsCategory
    let pageState: TVSettingsPageState
    let navigate: (TVRoot.Tab) -> Void

    var body: some View {
        switch category {
        case .general: TVSettingsGeneralPane(pageState: pageState)
        case .appearance: TVSettingsAppearancePane(pageState: pageState)
        case .playback: TVSettingsPlaybackPane(pageState: pageState)
        case .player: TVSettingsPlayerPane(pageState: pageState)
        case .lyrics: TVSettingsLyricsPane(pageState: pageState)
        case .library: TVSettingsLibraryPane(pageState: pageState, navigate: navigate)
        case .search: TVSettingsSearchPane(pageState: pageState)
        case .sync: TVSettingsSyncPane(pageState: pageState)
        case .about: TVSettingsAboutPane(pageState: pageState)
        }
    }
}
#endif
