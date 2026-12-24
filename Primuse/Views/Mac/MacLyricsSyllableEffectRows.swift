#if os(macOS)
import SwiftUI
import PrimuseKit

/// 歌词页什么时候要滚到当前这一句:轮到下一句,或者开着歌词页改了行距(设置是另一个窗口,上面每一行都跟着变高变矮)。
struct MacLyricsFollowKey<Anchor: Equatable>: Equatable {
    let anchor: Anchor
    let rowSpacing: CGFloat
}

/// Mac 设置 › 歌词里逐字效果的几行:正在唱的字带柔光、逐字波浪(`LyricSyllableWavePolicy`),波浪打开时再选起伏的快慢。
/// 和 iPhone 设置、电视读同一组键,随 iCloud 同步。
struct MacLyricsSyllableEffectRows: View {
    @AppStorage(PlayerAppearancePreferences.lyricsSyllableGlowKey)
    private var glows = PlayerAppearancePreferences.lyricsSyllableGlowByDefault
    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    private var waves = LyricSyllableWavePolicy.enabledByDefault
    @AppStorage(LyricSyllableWaveFeel.preferenceKey)
    private var waveFeelRawValue = LyricSyllableWaveFeel.defaultValue.rawValue

    var body: some View {
        MacSTRow(
            String(localized: "player_lyrics_syllable_glow"),
            help: String(localized: "player_lyrics_syllable_glow_description")
        ) {
            MacSTToggle(isOn: $glows)
                .accessibilityLabel(Text("player_lyrics_syllable_glow"))
                .accessibilityHint(Text("player_lyrics_syllable_glow_description"))
        }
        .settingsAnchor("lyrics.syllableGlow")
        MacSTRow(
            String(localized: "player_lyrics_syllable_wave"),
            help: String(localized: "player_lyrics_syllable_wave_description")
        ) {
            MacSTToggle(isOn: $waves)
                .accessibilityLabel(Text("player_lyrics_syllable_wave"))
                .accessibilityHint(Text("player_lyrics_syllable_wave_description"))
        }
        .settingsAnchor("lyrics.syllableWave")
        if waves {
            MacSTRow(
                String(localized: "player_lyrics_wave_feel"),
                help: String(localized: "player_lyrics_wave_feel_description")
            ) {
                MacSTPicker(
                    selection: Binding(
                        snapshot: LyricSyllableWaveFeel.resolved(rawValue: waveFeelRawValue).rawValue,
                        set: { waveFeelRawValue = $0 }
                    ),
                    options: LyricSyllableWaveFeel.allCases.map { (value: $0.rawValue, label: $0.titleKey) },
                    width: 180
                )
            }
        }
    }
}
#endif
