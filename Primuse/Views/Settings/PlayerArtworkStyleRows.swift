#if os(iOS)
import PrimuseKit
import SwiftUI

// 「播放页样式与按钮」里封面那一组的几行:铺满时的柔化、卡片大小、卡片的柔光 / 经典与浮动,
// 以及播客、电台那一页的封面样式。音乐那一组在 `MusicArtworkStyleSections`。

/// 卡片式封面的样子:柔光(默认)或经典,柔光下还有「封面悬浮」。音乐与播客共用这两个键,
/// 哪一页选了卡片就在哪一页出现。设置搜索落在同一组的「封面样式」那一行上。
struct ArtworkCardLookRows: View {
    @AppStorage(NowPlayingArtworkCardLook.storageKey)
    private var lookRawValue = NowPlayingArtworkCardLook.defaultValue.rawValue
    @AppStorage(NowPlayingArtworkCardLook.floatsStorageKey)
    private var floats = NowPlayingArtworkCardLook.floatsByDefault

    var body: some View {
        Picker(selection: Binding(
            get: { NowPlayingArtworkCardLook(storedValue: lookRawValue) },
            set: { lookRawValue = $0.rawValue }
        )) {
            ForEach(NowPlayingArtworkCardLook.allCases, id: \.self) { look in
                Text(LocalizedStringKey(look.titleKey)).tag(look)
            }
        } label: {
            SettingsInfoLabel("player_artwork_card_look_title") {
                Text("player_artwork_card_look_description")
            }
        }
        .accessibilityIdentifier("playerArtworkCardLookPicker")
        if NowPlayingArtworkCardLook(storedValue: lookRawValue) == .soft {
            Toggle(isOn: $floats) {
                SettingsInfoLabel("player_artwork_card_float") {
                    Text("player_artwork_card_float_description")
                }
            }
            .accessibilityIdentifier("playerArtworkCardFloatToggle")
        }
    }
}

/// 铺满时顶部柔化的开关(#338),音乐与播客共用一个键,哪一页选了铺满就在哪一页出现。
struct FullBleedTopSofteningToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingsInfoLabel("player_full_bleed_top_softening") {
                Text("player_full_bleed_top_softening_description")
            }
        }
        .settingsAnchor("appearance.fullBleedTopSoftening")
    }
}

struct FullBleedMiddleSofteningToggle: View {
    @AppStorage(PlayerAppearancePreferences.fullBleedMiddleSofteningKey)
    private var isOn = PlayerAppearancePreferences.fullBleedMiddleSofteningByDefault

    var body: some View {
        Toggle("player_full_bleed_middle_softening", isOn: $isOn)
            .settingsAnchor("appearance.fullBleedMiddleSoftening")
    }
}

struct ArtworkCardSizeSlider: View {
    @AppStorage private var storedScale: Double

    init(key: String) {
        _storedScale = AppStorage(wrappedValue: NowPlayingArtworkCardSize.defaultScale, key)
    }

    var body: some View {
        let scale = Binding(
            get: { NowPlayingArtworkCardSize.scale(storedScale) },
            set: { storedScale = $0 }
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("home_cover_size_title")
                Spacer()
                Text(scale.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: scale, in: NowPlayingArtworkCardSize.range, step: 0.01) {
                Text("home_cover_size_title")
            }
            .accessibilityValue(Text(scale.wrappedValue, format: .percent.precision(.fractionLength(0))))
        }
    }
}

/// 播客、电台那一页的封面(台标)样式:卡片或铺满,各存各的键;音乐的在 `MusicArtworkStyleSections`。
struct PlayerArtworkStyleSection: View {
    @AppStorage private var rawValue: String
    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var fullBleedTopSoftening = PlayerAppearancePreferences.fullBleedTopSofteningByDefault
    let title: LocalizedStringKey
    let footer: LocalizedStringKey
    /// 播客的单集封面铺满时也做顶部柔化;电台台标不做。
    let offersTopSoftening: Bool
    /// 播客的单集封面和音乐封面是同一层,卡片的柔光 / 经典也一样能选;电台台标是另一套,不给。
    let offersCardLook: Bool
    let scaleKey: String

    init(
        key: String, scaleKey: String, title: LocalizedStringKey, footer: LocalizedStringKey,
        offersTopSoftening: Bool = false, offersCardLook: Bool = false
    ) {
        _rawValue = AppStorage(wrappedValue: NowPlayingArtworkStyle.card.rawValue, key)
        self.scaleKey = scaleKey
        self.title = title
        self.footer = footer
        self.offersTopSoftening = offersTopSoftening
        self.offersCardLook = offersCardLook
    }

    var body: some View {
        Section {
            Picker(selection: Binding(
                get: { PlayerAppearancePreferences.artworkStyle(rawValue: rawValue) },
                set: { rawValue = $0.rawValue }
            )) {
                ForEach(NowPlayingArtworkStyle.allCases, id: \.self) { style in
                    Text(LocalizedStringKey(style.titleKey)).tag(style)
                }
            } label: {
                Text(title)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if PlayerAppearancePreferences.artworkStyle(rawValue: rawValue) == .card {
                ArtworkCardSizeSlider(key: scaleKey)
                if offersCardLook {
                    ArtworkCardLookRows()
                }
            } else if offersTopSoftening {
                FullBleedTopSofteningToggle(isOn: $fullBleedTopSoftening)
                FullBleedMiddleSofteningToggle()
            }
        } header: {
            SettingsInfoHeader(title) {
                Text(footer)
            }
        }
    }
}
#endif
