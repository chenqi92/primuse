#if os(macOS)
import SwiftUI
import PrimuseKit

/// Mac 设置 › 歌词里逐字效果的两行:正在唱的字带柔光、逐字波浪(`LyricSyllableWavePolicy`)。
/// 和 iPhone 设置、电视读同一对键,随 iCloud 同步。
struct MacLyricsSyllableEffectRows: View {
    @AppStorage(PlayerAppearancePreferences.lyricsSyllableGlowKey)
    private var glows = PlayerAppearancePreferences.lyricsSyllableGlowByDefault
    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    private var waves = LyricSyllableWavePolicy.enabledByDefault

    var body: some View {
        MacSTRow(
            String(localized: "player_lyrics_syllable_glow"),
            hint: String(localized: "player_lyrics_syllable_glow_description"),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $glows)
                .accessibilityLabel(Text("player_lyrics_syllable_glow"))
                .accessibilityHint(Text("player_lyrics_syllable_glow_description"))
        }
        .settingsAnchor("lyrics.syllableGlow")
        MacSTRow(
            String(localized: "player_lyrics_syllable_wave"),
            hint: String(localized: "player_lyrics_syllable_wave_description"),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $waves)
                .accessibilityLabel(Text("player_lyrics_syllable_wave"))
                .accessibilityHint(Text("player_lyrics_syllable_wave_description"))
        }
        .settingsAnchor("lyrics.syllableWave")
    }
}
#endif
