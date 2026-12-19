#if os(tvOS)
import SwiftUI
import PrimuseKit

private var tvDebugShowsEffectPicker: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "effectPicker"
    #else
    false
    #endif
}

private var tvDebugShowsThemePicker: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "themePicker"
    #else
    false
    #endif
}

/// 截图:TV_SCREEN=playerBackdrop 直接打开「播放页背景」。
private var tvDebugShowsBackdropSettings: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "playerBackdrop"
    #else
    false
    #endif
}

/// 截图:TV_SCREEN=diagnostics 直接打开「诊断报告」。
private var tvDebugShowsDiagnostics: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "diagnostics"
    #else
    false
    #endif
}

/// 截图:TV_SCREEN=scrobble 直接打开「听歌记录」。
private var tvDebugShowsScrobbleSettings: Bool {
    #if DEBUG
    TVDebugLaunch.screen == "scrobble"
    #else
    false
    #endif
}

/// 截图 / 取证:TV_SCREEN=settings 配 TV_SCRAPE_DEBUG=settings 直接打开刮削设置。
private var tvDebugShowsScraperSettings: Bool {
    #if DEBUG
    ProcessInfo.processInfo.environment["TV_SCRAPE_DEBUG"] == "settings"
    #else
    false
    #endif
}

/// 截图 / 取证路由打开设置时停在哪一类:直接打开的子页在哪一类就停在哪一类;
/// TV_SCREEN=settings 配 TV_SETTINGS_CATEGORY=<分类 rawValue> 停在指定的那一类。没有路由时是 nil。
private var tvDebugSettingsCategory: TVSettingsCategory? {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    guard TVDebugLaunch.screen != nil || environment["TV_SCRAPE_DEBUG"] != nil
            || environment["TV_SETTINGS_CATEGORY"] != nil else { return nil }
    return TVSettingsCategory.debugLanding(
        screen: TVDebugLaunch.screen,
        scrapeDebug: environment["TV_SCRAPE_DEBUG"],
        requested: environment["TV_SETTINGS_CATEGORY"]
    )
    #else
    nil
    #endif
}

/// 设置:左栏分类,中间选中那一类的设置行,右栏遥控提示和焦点这一项的说明。
///
/// 经典顶栏下由顶栏齿轮整页弹出;系统侧栏下嵌在侧栏最后一页(`isEmbeddedInSidebar`)。
/// 选中哪一类、焦点在哪一栏放在 `TVSettingsFocusBridge` 里,子页开关放在 `TVSettingsPageState` 里,
/// 这个视图只持有、不读它们:换类、跨栏、开关子页都不让整页重算。
struct TVSettingsView: View {
    let isEmbeddedInSidebar: Bool
    let onNavigate: (TVRoot.Tab) -> Void
    /// 截图路由要停的那一类:出现后再把左栏焦点设一次(冷启动时默认焦点不总是及时)。
    private let debugLanding: TVSettingsCategory?
    @Environment(TVAppearanceState.self) private var appearanceState
    @Environment(\.dismiss) private var dismiss
    @State private var bridge: TVSettingsFocusBridge
    @State private var pageState: TVSettingsPageState
    /// 焦点停在哪一行。行在得到焦点时写它,只有右栏的说明卡读它:整页 body 不随焦点重算。
    @State private var focusContext = TVSettingsFocusContext()

    init(isEmbeddedInSidebar: Bool = false, onNavigate: @escaping (TVRoot.Tab) -> Void = { _ in }) {
        let landing = tvDebugSettingsCategory
        self.init(
            initialCategory: landing ?? .general,
            isEmbeddedInSidebar: isEmbeddedInSidebar,
            onNavigate: onNavigate,
            debugLanding: landing
        )
    }

    /// 直接停在某一类(测试用;以后从别处带着目标跳进设置也走这里)。
    init(
        initialCategory: TVSettingsCategory,
        isEmbeddedInSidebar: Bool = false,
        onNavigate: @escaping (TVRoot.Tab) -> Void = { _ in }
    ) {
        self.init(
            initialCategory: initialCategory,
            isEmbeddedInSidebar: isEmbeddedInSidebar,
            onNavigate: onNavigate,
            debugLanding: nil
        )
    }

    private init(
        initialCategory: TVSettingsCategory,
        isEmbeddedInSidebar: Bool,
        onNavigate: @escaping (TVRoot.Tab) -> Void,
        debugLanding: TVSettingsCategory?
    ) {
        self.isEmbeddedInSidebar = isEmbeddedInSidebar
        self.onNavigate = onNavigate
        self.debugLanding = debugLanding
        _bridge = State(initialValue: TVSettingsFocusBridge(category: initialCategory))
        _pageState = State(initialValue: TVSettingsPageState(
            showsEffectPicker: tvDebugShowsEffectPicker,
            showsThemePicker: tvDebugShowsThemePicker,
            showsDiagnostics: tvDebugShowsDiagnostics,
            showsScraperSettings: tvDebugShowsScraperSettings,
            showsScrobbleSettings: tvDebugShowsScrobbleSettings,
            showsBackdropSettings: tvDebugShowsBackdropSettings
        ))
    }

    /// 嵌在侧栏里时顶部只留焦点放大的余量。
    private var topInset: CGFloat {
        isEmbeddedInSidebar ? TVSettingsLayout.embeddedTopInset : TVSettingsLayout.verticalInset
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            HStack(alignment: .top, spacing: TVSettingsLayout.columnGap) {
                TVSettingsCategoryColumn(
                    bridge: bridge,
                    focusContext: focusContext,
                    showsTitle: !isEmbeddedInSidebar,
                    topInset: topInset,
                    debugLanding: debugLanding
                )
                .frame(width: TVSettingsLayout.categoryWidth)

                TVSettingsCategoryPane(
                    bridge: bridge,
                    pageState: pageState,
                    topInset: topInset,
                    navigate: { navigate(to: $0) }
                )
                .padding(.trailing, isEmbeddedInSidebar ? TVSettingsLayout.sidebarDetailTrailingInset : 0)
                .frame(maxWidth: .infinity)

                TVSettingsSidePanel(context: focusContext)
                    .frame(width: TVSettingsLayout.sideWidth)
                    .padding(.top, topInset)
                    .padding(.bottom, TVSettingsLayout.verticalInset)
            }
            .padding(.leading, TVSettingsLayout.outerInset)
            .padding(.trailing, isEmbeddedInSidebar
                ? TVSettingsLayout.outerInset + TVSettingsLayout.sidebarTrailingPadding
                : TVSettingsLayout.outerInset)
            // 左右边距一律由布局常量控制,不再叠系统的水平安全区;嵌在系统侧栏里时右侧额外让出安全边距,避免控件贴边裁切。
            .ignoresSafeArea(.container, edges: .horizontal)
            // 行在得到焦点时从环境里取到它;只写不读,两栏都不会因焦点变化重算。
            .environment(focusContext)
        }
        .modifier(TVSettingsPickerCovers(pageState: pageState))
        .modifier(TVSettingsSubpageCovers(pageState: pageState))
        .modifier(TVSettingsServiceCovers(pageState: pageState))
        .modifier(TVSettingsExitModifier(
            pageState: pageState,
            bridge: bridge,
            isEmbeddedInSidebar: isEmbeddedInSidebar
        ))
        .preferredColorScheme(appearanceState.preference.colorScheme)
        .onAppear { FullscreenPlayerEffectSync.shared.install() }
    }

    /// 资料库 / 歌单 / 音乐源那几行:整页弹出的设置先关掉自己;嵌在侧栏里只换页。
    private func navigate(to tab: TVRoot.Tab) {
        onNavigate(tab)
        if !isEmbeddedInSidebar { dismiss() }
    }
}

// MARK: - 尺寸

/// 设置页三栏的尺寸:左栏分类,中间设置行(滚动),右栏遥控提示与说明(固定)。
enum TVSettingsLayout {
    /// 屏幕左右边到内容的距离(不另叠系统的水平安全区)。
    static let outerInset: CGFloat = 80
    /// 嵌在 `.sidebarAdaptable` 时外层与详情列额外留出的右安全边距，防止右侧开关和胶囊贴边裁切。
    static let sidebarTrailingPadding: CGFloat = 24
    static let sidebarDetailTrailingInset: CGFloat = 12
    static let columnGap: CGFloat = 40
    static let verticalInset: CGFloat = 48
    /// 嵌在系统侧栏里时顶部只留焦点放大的余量:系统已给左上角的侧栏标签让出安全区。
    static let embeddedTopInset: CGFloat = 8
    /// 左栏宽度:最长的分类名(德语 Erscheinungsbild 这类)一行放得下。
    static let categoryWidth: CGFloat = 360
    static let sideWidth: CGFloat = 460
    /// 中间一栏的滚动区左右各多让出这么多,面板的阴影不被裁掉(内容再往回缩同样多,位置不变)。
    static let paneGutter: CGFloat = 24
    /// 遥控器示意图缩小到原来的几分之几,下半部分留给焦点这一项的说明。
    static let remoteScale: CGFloat = 0.45
}
#endif
