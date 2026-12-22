#if os(tvOS)
import SwiftUI
import PrimuseKit

// 设置的子页都从这里整页弹出,关掉时系统把焦点还给打开它的那一行。只有这几个修饰器读子页开关,
// 开关子页时 `TVSettingsView` 本身不重算。子页自己处理 Menu;冒泡上来的由 `TVSettingsExitModifier` 兜底。

/// 主题色、全屏效果两个选择器。以前叠在设置页上面:关掉时焦点由系统重找、回不到原来那一行;
/// 嵌在侧栏里时焦点还能从选择器跑进系统侧栏;带淡出过渡移除停着焦点的视图也有焦点断言闪退的风险。
/// 改成整页弹出,这三件都由系统保证。它们自己不处理 Menu,在这里关。
struct TVSettingsPickerCovers: ViewModifier {
    @Bindable var pageState: TVSettingsPageState
    @Environment(TVStore.self) private var store
    @AppStorage(FullscreenPlayerEffect.storageKey)
    private var immersiveEffectRawValue = FullscreenPlayerEffect.defaultValue.rawValue
    @AppStorage(ImmersiveLyricsMotionSettings.storageKey)
    private var lyricsMotionEnabled = ImmersiveLyricsMotionSettings.defaultValue
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.colorModeKey)
    private var themeColorModeRawValue = AppThemePreferences.colorMode().rawValue

    func body(content: Content) -> some View {
        content
            .tvFullScreenCover(isPresented: $pageState.showsEffectPicker) {
                TVFullscreenEffectPicker(
                    selectedRawValue: $immersiveEffectRawValue,
                    lyricsMotionEnabled: $lyricsMotionEnabled,
                    onDismiss: { pageState.showsEffectPicker = false }
                )
                .environment(store)
                .onExitCommand { pageState.showsEffectPicker = false }
            }
            .tvFullScreenCover(isPresented: $pageState.showsThemePicker) {
                TVThemeColorPicker(
                    selectedHex: $accentHex,
                    selectedModeRawValue: $themeColorModeRawValue,
                    onDismiss: { pageState.showsThemePicker = false }
                )
                .environment(store)
                .onExitCommand { pageState.showsThemePicker = false }
            }
    }
}

/// 通用、外观、播放、播放器几类打开的子页。
struct TVSettingsSubpageCovers: ViewModifier {
    @Environment(TVStore.self) private var store
    @Bindable var pageState: TVSettingsPageState
    @Environment(MusicIntelligenceService.self) private var intelligence

    func body(content: Content) -> some View {
        content
            .tvFullScreenCover(isPresented: $pageState.showsMedleySettings) { TVMedleySettingsView() }
            .tvFullScreenCover(isPresented: $pageState.showsAppIconPicker) { TVAppIconSettingsView() }
            .tvFullScreenCover(isPresented: $pageState.showsHiddenAppIcons) { TVAppIconSettingsView(hiddenOnly: true) }
            .tvFullScreenCover(isPresented: $pageState.showsTabBarSettings) { TVTabBarSettingsView() }
            .tvFullScreenCover(isPresented: $pageState.showsHomeStyle) { TVHomeStylePicker(defaults: store.defaults) }
            .tvFullScreenCover(isPresented: $pageState.showsHomeSectionsSettings) {
                TVHomeSectionsSettingsView().environment(intelligence)
            }
            .tvFullScreenCover(isPresented: $pageState.showsBackdropSettings) { TVPlayerBackdropSettingsView() }
            .tvFullScreenCover(isPresented: $pageState.showsBackdropCache) { TVPlayerBackdropCacheView() }
    }
}

/// 歌词、资料库、搜索、关于几类打开的子页。
struct TVSettingsServiceCovers: ViewModifier {
    @Bindable var pageState: TVSettingsPageState
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence

    func body(content: Content) -> some View {
        content
            .tvFullScreenCover(isPresented: $pageState.showsAISettings) {
                TVAISettingsView()
                    .environment(intelligence)
            }
            .tvFullScreenCover(isPresented: $pageState.showsBuildNotes) {
                if let notes = BuildReleaseNotes.current { TVBuildNotesView(notes: notes) }
            }
            .tvFullScreenCover(isPresented: $pageState.showsDeveloperTips) { DeveloperTipView() }
            .tvFullScreenCover(isPresented: $pageState.showsDiagnostics, onDismiss: {
                pageState.diagnosticModeActive = FileLogger.isDiagnosticModeActive
            }) {
                TVDiagnosticsView()
                    .environment(intelligence)
            }
            .tvFullScreenCover(isPresented: $pageState.showsTranslationPanel) {
                TVLyricsTranslationPanel(showsCurrentSong: false)
                    .environment(store)
                    .environment(intelligence)
            }
            .tvFullScreenCover(isPresented: $pageState.showsMetadata) {
                TVMetadataMaintenanceView().environment(store)
            }
            .tvFullScreenCover(isPresented: $pageState.showsScraperSettings) {
                TVScraperSettingsView().environment(store)
            }
            .tvFullScreenCover(isPresented: $pageState.showsScrobbleSettings) { TVScrobbleSettingsView() }
            .tvFullScreenCover(isPresented: $pageState.showsCommentSettings) { TVCommentSettingsView() }
    }
}
#endif
