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

/// 唱盘样式下切到歌词用哪种动画。
struct TurntableLyricsTransitionRow: View {
    @AppStorage(TurntableLyricsTransitionStyle.storageKey)
    private var rawValue = TurntableLyricsTransitionStyle.defaultValue.rawValue

    var body: some View {
        Picker(selection: Binding(
            get: { TurntableLyricsTransitionStyle(storedValue: rawValue) },
            set: { rawValue = $0.rawValue }
        )) {
            ForEach(TurntableLyricsTransitionStyle.allCases) { style in
                Text(LocalizedStringKey(style.titleKey)).tag(style)
            }
        } label: {
            SettingsInfoLabel("turntable_lyrics_transition") {
                Text("turntable_lyrics_transition_description")
            }
        }
        .accessibilityIdentifier("playerTurntableLyricsTransitionPicker")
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

/// 播客、电台那一页的封面(台标)样式:卡片或铺满,各存各的键(没有全屏,见 `NowPlayingArtworkStyle.offered`);
/// 音乐的在 `MusicArtworkStyleSections`。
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
    let page: NowPlayingArtworkStyle.Page

    init(
        key: String, scaleKey: String, page: NowPlayingArtworkStyle.Page, title: LocalizedStringKey,
        footer: LocalizedStringKey, offersTopSoftening: Bool = false, offersCardLook: Bool = false
    ) {
        _rawValue = AppStorage(wrappedValue: NowPlayingArtworkStyle.card.rawValue, key)
        self.scaleKey = scaleKey
        self.page = page
        self.title = title
        self.footer = footer
        self.offersTopSoftening = offersTopSoftening
        self.offersCardLook = offersCardLook
    }

    var body: some View {
        Section {
            Picker(selection: Binding(
                get: { NowPlayingArtworkStyle(storedValue: rawValue, on: page) },
                set: { rawValue = $0.rawValue }
            )) {
                ForEach(NowPlayingArtworkStyle.offered(on: page), id: \.self) { style in
                    Text(LocalizedStringKey(style.titleKey)).tag(style)
                }
            } label: {
                Text(title)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if NowPlayingArtworkStyle(storedValue: rawValue, on: page) == .card {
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

/// 音乐播放页封面那一面的样子:封面样式与封面下的歌词。
/// 原来在「设置 › 播放器」,挪到这里和顶上的实时预览放在一起,改了立刻看得到。
struct MusicArtworkStyleSections: View {
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    @AppStorage(PlayerAppearancePreferences.fullBleedTopSofteningKey)
    private var fullBleedTopSoftening = PlayerAppearancePreferences.fullBleedTopSofteningByDefault
    @AppStorage(PlayerAppearancePreferences.showsArtworkLyricsKey)
    private var showsArtworkLyrics = PlayerAppearancePreferences.showsArtworkLyricsByDefault
    @AppStorage(PlayerAppearancePreferences.artworkLyricsLinesKey)
    private var artworkLyricsLinesRawValue = NowPlayingArtworkLyricsLines.one.rawValue
    @AppStorage(PlayerAppearancePreferences.artworkLyricsFontScaleKey)
    private var artworkLyricsFontScale = PlayerAppearancePreferences.artworkLyricsFontScaleByDefault
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        Section {
            Picker(selection: Binding(
                get: { PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue) },
                set: { artworkStyleRawValue = $0.rawValue }
            )) {
                ForEach(NowPlayingArtworkStyle.offered(on: .music), id: \.self) { style in
                    Text(LocalizedStringKey(style.titleKey)).tag(style)
                }
            } label: {
                Text("player_artwork_style_title")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .settingsAnchor("appearance.playerArtworkStyle")
            // 「封面播放」小组件跟着换卡片 / 铺满(全屏也按铺满), 立刻重新发布一次。
            .onChange(of: artworkStyleRawValue) { player.updatePlaybackState() }
            let style = PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue)
            if style.bleeds {
                FullBleedTopSofteningToggle(isOn: $fullBleedTopSoftening)
                // 全屏的封面铺满整页,下沿没有渐隐与延伸那一截。
                if style == .fullBleed {
                    FullBleedMiddleSofteningToggle()
                }
            } else if style == .turntable {
                ArtworkCardSizeSlider(key: NowPlayingArtworkCardSize.musicKey)
                VinylPressingStyleSettingsRow()
                TurntableLyricsTransitionRow()
            } else {
                ArtworkCardSizeSlider(key: NowPlayingArtworkCardSize.musicKey)
                ArtworkCardLookRows()
            }
            Toggle(isOn: $showsArtworkLyrics) {
                SettingsInfoLabel("player_artwork_lyrics") {
                    Text("player_artwork_lyrics_description")
                }
            }
            .settingsAnchor("appearance.artworkLyrics")
            if showsArtworkLyrics {
                Picker(selection: Binding(
                    get: { PlayerAppearancePreferences.artworkLyricsLines(rawValue: artworkLyricsLinesRawValue) },
                    set: { artworkLyricsLinesRawValue = $0.rawValue }
                )) {
                    ForEach(NowPlayingArtworkLyricsLines.allCases, id: \.self) { lines in
                        Text(LocalizedStringKey(lines.titleKey)).tag(lines)
                    }
                } label: {
                    SettingsInfoLabel("player_artwork_lyrics_lines") {
                        Text("player_artwork_lyrics_lines_description")
                    }
                }
                // 和「歌词」设置里那把字号滑块同一种写法,只管封面下这几行。
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("player_artwork_lyrics_font_size")
                        Spacer(minLength: 12)
                        Text(verbatim: "\(Int((artworkLyricsFontScale * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: $artworkLyricsFontScale,
                        in: PlayerAppearancePreferences.artworkLyricsFontScaleRange,
                        step: 0.05
                    ) {
                        Text("player_artwork_lyrics_font_size")
                    }
                }
            }
        } header: {
            SettingsInfoHeader("player_artwork_style_title") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("player_artwork_style_footer")
                    Text("player_artwork_style_full_screen_footer")
                }
            }
        }
    }
}
#endif
