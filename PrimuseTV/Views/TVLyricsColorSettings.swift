#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVLyricsColorSettings: View {
    private var colors = PlayerLyricsColors()
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(TVSettingsFocusContext.self) private var focusContext: TVSettingsFocusContext?
    @State private var editingColor: ColorSlot?

    /// 这一组按钮在右栏共用一项:标题、当前档位和说明。
    private var contextEntry: TVSettingsContextEntry {
        let modeKey = switch colors.mode {
        case .defaultColor: "player_lyrics_color_default"
        case .custom: "player_lyrics_color_custom"
        case .gradient: "player_lyrics_color_gradient"
        case .artwork: "player_lyrics_color_artwork"
        }
        return TVSettingsContextEntry(
            icon: "paintbrush.pointed",
            title: String(localized: "player_current_lyric_color"),
            value: String(localized: String.LocalizationValue(modeKey)),
            note: .app("player_current_lyric_color_description")
        )
    }

    private enum ColorSlot: String, Identifiable {
        case custom, start, end
        var id: String { rawValue }
        var titleKey: String {
            switch self {
            case .custom: "player_lyrics_custom_color"
            case .start: "player_lyrics_gradient_start_color"
            case .end: "player_lyrics_gradient_end_color"
            }
        }
        var storageKey: String {
            switch self {
            case .custom: PlayerAppearancePreferences.customLyricsColorHexKey
            case .start: PlayerAppearancePreferences.gradientLyricsStartColorHexKey
            case .end: PlayerAppearancePreferences.gradientLyricsEndColorHexKey
            }
        }
        var fallback: String {
            switch self {
            case .custom: PlayerAppearancePreferences.defaultCustomLyricsColorHex
            case .start: PlayerAppearancePreferences.defaultGradientLyricsStartColorHex
            case .end: PlayerAppearancePreferences.defaultGradientLyricsEndColorHex
            }
        }
    }

    /// 标题和四个模式按钮各自的自然宽度、这一行能用的宽度。设置页分成三栏后中间一栏变窄,
    /// 长文案(德语、俄语这类)放不下一行时按钮排到标题下面;量宽度后用 `AnyLayout` 换排法,
    /// 按钮还是同一组(不用 `ViewThatFits`:它在后台线程量候选分支会触发 MainActor 断言)。
    @State private var titleWidth: CGFloat = 0
    @State private var modesWidth: CGFloat = 0
    @State private var rowWidth: CGFloat = 0

    private static let rowSpacing: CGFloat = 18
    private static let minimumGap: CGFloat = 12

    /// 还没量到宽度时先按一行排(和以前一样)。
    private var modesFitBesideTitle: Bool {
        rowWidth == 0 || titleWidth + modesWidth + Self.rowSpacing * 2 + Self.minimumGap <= rowWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            let oneLine = modesFitBesideTitle
            let layout = oneLine
                ? AnyLayout(HStackLayout(spacing: Self.rowSpacing))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            layout {
                Text("player_current_lyric_color").tvFont(.cardTitle, weight: .medium)
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { titleWidth = $0 }
                if oneLine {
                    Spacer(minLength: Self.minimumGap)
                }
                modeButtons
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { modesWidth = $0 }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            HStack(spacing: 24) {
                if colors.mode == .custom {
                    colorButton(.custom)
                } else if colors.mode == .gradient {
                    colorButton(.start)
                    colorButton(.end)
                }
                Spacer(minLength: 12)
                Text("player_lyrics_color_preview_sample")
                    .tvFont(.cardTitle, weight: .bold)
                    .foregroundStyle(colors.style(defaultColor: TVColor.text, layoutDirection: layoutDirection))
            }
        }
        .foregroundStyle(TVColor.text)
        .padding(22)
        .onChange(of: contextEntry) { _, entry in focusContext?.refresh(entry) }
        .tvFullScreenCover(item: $editingColor) { slot in
            TVLyricsColorPicker(titleKey: slot.titleKey, selection: binding(for: slot), fallback: slot.fallback) {
                editingColor = nil
            }
        }
    }

    private var modeButtons: some View {
        HStack(spacing: Self.rowSpacing) {
            ForEach(PlayerLyricsColorMode.allCases) { mode in
                TVFocusButton(radius: 10, scale: 1.04, lift: 0, action: {
                    colors.modeRawValue = mode.rawValue
                    CloudKVSSync.shared.markChanged(key: PlayerAppearancePreferences.lyricsColorModeKey)
                }, onFocusChanged: { focused in
                    if focused { focusContext?.focus(contextEntry) }
                }) { _ in
                    Text(mode.localizedTitle)
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(colors.mode == mode ? TVColor.onBrand : TVColor.text)
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .background(colors.mode == mode ? TVColor.brand : TVColor.cardElev,
                                    in: RoundedRectangle(cornerRadius: 10))
                }
                .accessibilityIdentifier("tv.lyricsColor.mode.\(mode.rawValue)")
                .accessibilityAddTraits(colors.mode == mode ? .isSelected : [])
            }
        }
    }

    private func binding(for slot: ColorSlot) -> Binding<String> {
        let storage: Binding<String> = switch slot {
        case .custom: colors.$customHex
        case .start: colors.$startHex
        case .end: colors.$endHex
        }
        return Binding(get: { storage.wrappedValue }, set: {
            storage.wrappedValue = $0
            CloudKVSSync.shared.markChanged(key: slot.storageKey)
        })
    }

    private func colorButton(_ slot: ColorSlot) -> some View {
        TVFocusButton(radius: 12, scale: 1.03, lift: 0, action: {
            editingColor = slot
        }, onFocusChanged: { focused in
            if focused { focusContext?.focus(contextEntry) }
        }) { _ in
            HStack(spacing: 12) {
                Circle().fill(PlayerLyricsColors.color(binding(for: slot).wrappedValue, fallback: slot.fallback))
                    .frame(width: 28, height: 28)
                Text(LocalizedStringKey(slot.titleKey)).tvFont(.caption)
            }
            .padding(14)
            .background(TVColor.cardElev, in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityIdentifier("tv.lyricsColor.\(slot.rawValue)")
    }
}

struct TVLyricsColorPicker: View {
    let titleKey: String
    @Binding var selection: String
    let fallback: String
    let onDismiss: () -> Void
    @State private var hexInput = ""

    private var normalizedInput: String {
        PlayerAppearancePreferences.normalizedLyricsColorHex(hexInput, fallback: "")
    }

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                Text(LocalizedStringKey(titleKey)).tvFont(.pageTitle, weight: .bold)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: 7), spacing: 18) {
                    ForEach(AppThemePreferences.swatches) { swatch in
                        TVFocusButton(radius: 16, scale: 1.05, lift: 4) {
                            selection = swatch.id
                            onDismiss()
                        } label: { _ in
                            VStack(spacing: 12) {
                                Circle().fill(Color(hex: swatch.id)).frame(width: 56, height: 56)
                                    .overlay {
                                        if selection == swatch.id {
                                            Image(systemName: "checkmark").foregroundStyle(.black)
                                        }
                                    }
                                Text(PMString(swatch.localizationKey)).tvFont(.caption)
                                    .lineLimit(1).minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                            .background(TVColor.cardElev, in: RoundedRectangle(cornerRadius: 16))
                        }
                        .accessibilityAddTraits(selection == swatch.id ? .isSelected : [])
                    }
                }
                HStack(spacing: 24) {
                    TextField("#RRGGBB", text: $hexInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .frame(width: 360)
                        .accessibilityLabel(Text(LocalizedStringKey(titleKey)))
                    Button("save") {
                        guard !normalizedInput.isEmpty else { return }
                        selection = normalizedInput
                        onDismiss()
                    }
                    .disabled(normalizedInput.isEmpty)
                    Spacer()
                    Text("player_lyrics_color_preview_sample")
                        .tvFont(.cardTitle, weight: .bold)
                        .foregroundStyle(PlayerLyricsColors.color(hexInput, fallback: fallback))
                }
                Button("cancel", action: onDismiss)
            }
            .padding(42).frame(maxWidth: 1500)
        }
        .foregroundStyle(TVColor.text)
        .onAppear { hexInput = selection }
        .onExitCommand(perform: onDismiss)
    }
}

#endif
