#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVThemeColorPicker: View {
    @Environment(TVStore.self) private var store
    @Binding var selectedHex: String
    @Binding var selectedModeRawValue: String
    let onDismiss: () -> Void

    @FocusState private var focusedID: String?

    private static let automaticFocusID = "__automatic_theme__"

    private var mode: AppThemeColorMode {
        AppThemeColorMode(rawValue: selectedModeRawValue)
            ?? AppThemePreferences.defaultColorMode
    }

    private var previewColors: (primary: Color, secondary: Color) {
        if mode == .automatic {
            return store.nowPlayingPresentationColors
        }
        return (
            TVColor.brand(hex: selectedHex),
            TVColor.brandSecondary(hex: selectedHex)
        )
    }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(
                tint: previewColors.primary,
                tint2: previewColors.secondary,
                strength: 0.65
            )
            TVColor.bg.opacity(0.48).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        TVEyebrow(text: PMString("ext.tv.settings.eyebrow"))
                        Text(PMString("ext.tv.settings.themeColor"))
                            .tvFont(size: 44, weight: .bold, relativeTo: .title)
                            .foregroundStyle(TVColor.text)
                    }
                    Spacer()
                    Text("#\(selectedHex)")
                        .tvFont(.caption, design: .monospaced)
                        .foregroundStyle(TVColor.textMuted)
                }

                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 18), count: 6),
                    spacing: 18
                ) {
                    automaticButton
                    ForEach(AppThemePreferences.swatchesWithoutMonochrome) { swatch in
                        swatchButton(swatch)
                    }
                }
            }
            .padding(42)
            .frame(maxWidth: 1500)
            .tvPanel(radius: 26)
            .padding(.horizontal, 84)
        }
        .focusSection()
        .onAppear {
            focusedID = mode == .automatic ? Self.automaticFocusID : selectedHex
        }
        .accessibilityAddTraits(.isModal)
    }

    private var automaticButton: some View {
        let focused = focusedID == Self.automaticFocusID
        let selected = mode == .automatic

        return Button {
            selectedModeRawValue = AppThemeColorMode.automatic.rawValue
            TVThemeState.shared.setMode(.automatic)
            onDismiss()
        } label: {
            VStack(spacing: 12) {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [previewColors.primary, previewColors.secondary],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 66, height: 66)
                    .overlay {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 25, weight: .bold))
                            .foregroundStyle(TVColor.onBrand)
                    }
                Text(PMString("theme_color_mode_auto"))
                    .tvFont(.caption, weight: selected ? .bold : .semibold)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .background(
                focused ? TVColor.surfaceStrong : TVColor.card,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(selected ? TVColor.brand : TVColor.cardBorder,
                                  lineWidth: selected ? 3 : 1)
            }
            .tvFocusRing(focused, radius: 16, accent: TVColor.brand, scale: 1.05, lift: 6)
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedID, equals: Self.automaticFocusID)
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func swatchButton(_ swatch: AppThemePreferences.Swatch) -> some View {
        let focused = focusedID == swatch.id
        let selected = mode == .fixed && selectedHex == swatch.id

        return Button {
            selectedModeRawValue = AppThemeColorMode.fixed.rawValue
            selectedHex = swatch.id
            TVThemeState.shared.setMode(.fixed)
            TVThemeState.shared.setFixedHex(swatch.id)
            onDismiss()
        } label: {
            VStack(spacing: 12) {
                Circle()
                    .fill(Color(hex: swatch.id))
                    .frame(width: 66, height: 66)
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 24, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.42), radius: 2)
                        }
                    }
                Text(PMString(swatch.localizationKey))
                    .tvFont(.caption, weight: selected ? .bold : .semibold)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .background(
                focused ? TVColor.surfaceStrong : TVColor.card,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        selected ? TVColor.brand(hex: swatch.id) : TVColor.cardBorder,
                        lineWidth: selected ? 3 : 1
                    )
            }
            .tvFocusRing(focused, radius: 16, accent: TVColor.brand(hex: swatch.id), scale: 1.05, lift: 6)
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedID, equals: swatch.id)
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

#endif
