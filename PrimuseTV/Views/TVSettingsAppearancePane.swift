#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 设置 › 外观:外观模式、主题色、封面色氛围、氛围强度、应用图标、「喜欢」的图标、默认封面。
/// 主题色、封面色氛围、氛围强度管的是同一件事,挨着放。
struct TVSettingsAppearancePane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @Environment(TVAppearanceState.self) private var appearanceState
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.colorModeKey)
    private var themeColorModeRawValue = AppThemePreferences.colorMode().rawValue
    @AppStorage(AppThemePreferences.coverDrivenAmbientKey)
    private var coverDrivenAmbient = AppThemePreferences.defaultCoverDrivenAmbient
    @AppStorage(AppThemePreferences.ambientStrengthKey)
    private var ambientStrength = AppThemePreferences.defaultAmbientStrength
    @AppStorage(LikeSymbolStyle.storageKey) private var likeSymbolStyle = LikeSymbolStyle.defaultValue
    @AppStorage(MissingArtworkStyle.storageKey) private var missingArtworkStyle = MissingArtworkStyle.standard.rawValue
    @AppStorage(TVTransportStyle.storageKey) private var transportStyle = TVTransportStyle.glass
    @State private var showsTransportStyles = false
    @State private var showsDefaultArtworkPicker = false

    private static let ambientChoices: [(value: Double, key: String)] = [
        (0.40, "ext.tv.settings.intensity.low"),
        (0.70, "ext.tv.settings.intensity.medium"),
        (1.00, "ext.tv.settings.intensity.high"),
    ]

    var body: some View {
        TVSettingsSection {
            appearanceRow
            settingDivider
            navRow(
                "paintpalette.fill",
                PMString("ext.tv.settings.themeColor"),
                currentThemeTitle,
                note: .app("tv_settings_context_theme_color"),
                kind: .themeColor,
                action: { pageState.showsThemePicker = true }
            )
            settingDivider
            toggleRow(
                "photo.on.rectangle.angled",
                PMString("ext.tv.settings.coverColor"),
                note: .app("tv_settings_context_cover_ambient"),
                isOn: $coverDrivenAmbient
            )
            settingDivider
            ambientIntensityRow
            settingDivider
            navRow("playpause", String(localized: "keyboard_shortcuts_playback_section"), transportStyle.title) {
                showsTransportStyles = true
            }
            settingDivider
            navRow("app", String(localized: "app_icon"),
                   AppIconService.shared.availableOptions.first {
                       $0.id == AppIconService.shared.currentIconID
                   }?.displayName ?? String(localized: "icon_default"),
                   note: .app("tv_settings_context_app_icon"),
                   kind: .appIcon) {
                pageState.showsAppIconPicker = true
            }
            settingDivider
            // 「喜欢」画成心形还是五角星,点一下换另一种。
            navRow(likeSymbolStyle.filled, String(localized: "like_symbol_style_title"),
                   String(localized: String.LocalizationValue(likeSymbolStyle.titleKey)),
                   trailing: "arrow.triangle.2.circlepath", note: .app("like_symbol_style_description")) {
                likeSymbolStyle = Self.next(after: likeSymbolStyle, in: LikeSymbolStyle.allCases)
            }
            .accessibilityIdentifier("tv.settings.likeSymbolStyle")
            settingDivider
            navRow("photo", PMString("default_artwork_title"),
                   PMString(MissingArtworkStyle(storedValue: missingArtworkStyle).localizationKey),
                   note: .app("tv_settings_context_default_artwork")) {
                showsDefaultArtworkPicker = true
            }
        }
        .modifier(TVTransportStylePicker(showing: $showsTransportStyles))
        .confirmationDialog(PMString("default_artwork_title"), isPresented: $showsDefaultArtworkPicker, titleVisibility: .visible) {
            ForEach(MissingArtworkStyle.allCases, id: \.self) { style in
                Button(PMString(style.localizationKey)) {
                    missingArtworkStyle = style.rawValue
                }
            }
        }
    }

    /// 三个选项都可独立聚焦，Siri Remote 无需循环点按即可直接选择外观。
    private var appearanceRow: some View {
        let current = appearanceState.preference
        let title = PMString("ext.tv.settings.appearance")
        return TVSettingsSegmentedRow(
            icon: "circle.lefthalf.filled",
            title: title,
            options: TVAppearancePreference.allCases.map { preference in
                TVSettingsSegmentOption(
                    id: preference.rawValue,
                    title: appearanceTitle(preference),
                    isSelected: current == preference,
                    action: { appearanceState.select(preference) }
                )
            },
            contextEntry: TVSettingsContextEntry(
                icon: "circle.lefthalf.filled",
                title: title,
                value: appearanceTitle(current),
                note: .app("tv_settings_context_appearance")
            )
        )
    }

    private var ambientIntensityRow: some View {
        let choices = Self.ambientChoices
        let selectedValue = choices.min {
            abs(ambientStrength - $0.value) < abs(ambientStrength - $1.value)
        }?.value ?? 0.70
        let selectedKey: String? = choices.first(where: { $0.value == selectedValue })?.key
        let title = PMString("ext.tv.settings.ambientIntensity")
        return TVSettingsSegmentedRow(
            icon: "sun.haze.fill",
            title: title,
            options: choices.map { choice in
                TVSettingsSegmentOption(
                    id: choice.key,
                    title: PMString(choice.key),
                    isSelected: choice.value == selectedValue,
                    action: { ambientStrength = choice.value }
                )
            },
            contextEntry: TVSettingsContextEntry(
                icon: "sun.haze.fill",
                title: title,
                value: selectedKey.map { PMString($0) },
                note: .app("tv_settings_context_ambient_strength")
            )
        )
    }

    private var currentThemeTitle: String {
        if themeColorMode == .automatic {
            return PMString("theme_color_mode_auto")
        }
        guard let swatch = AppThemePreferences.swatches.first(where: { $0.id == accentHex }) else {
            return "#\(accentHex)"
        }
        return PMString(swatch.localizationKey)
    }

    private var themeColorMode: AppThemeColorMode {
        AppThemeColorMode(rawValue: themeColorModeRawValue)
            ?? AppThemePreferences.defaultColorMode
    }

    private func appearanceTitle(_ preference: TVAppearancePreference) -> String {
        switch preference {
        case .system: PMString("ext.tv.settings.appearance.system")
        case .light: PMString("ext.tv.settings.appearance.light")
        case .dark: PMString("ext.tv.settings.appearance.dark")
        }
    }
}
#endif
