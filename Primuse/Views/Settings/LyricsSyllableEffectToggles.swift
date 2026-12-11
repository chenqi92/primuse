#if os(iOS)
import SwiftUI
import PrimuseKit

/// 设置 › 歌词里逐字效果的两个开关:正在唱的字带柔光、逐字波浪(`LyricSyllableWavePolicy`)。
/// 和 Mac 设置、电视读同一对键,随 iCloud 同步。
struct LyricsSyllableEffectToggles: View {
    @AppStorage(PlayerAppearancePreferences.lyricsSyllableGlowKey)
    private var glows = PlayerAppearancePreferences.lyricsSyllableGlowByDefault
    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    private var waves = LyricSyllableWavePolicy.enabledByDefault

    var body: some View {
        Toggle(isOn: $glows) {
            SettingsInfoLabel("player_lyrics_syllable_glow") {
                Text("player_lyrics_syllable_glow_description")
            }
        }
        .settingsAnchor("lyrics.syllableGlow")
        .accessibilityIdentifier("playerLyricsSyllableGlowToggle")

        Toggle(isOn: $waves) {
            SettingsInfoLabel("player_lyrics_syllable_wave") {
                Text("player_lyrics_syllable_wave_description")
            }
        }
        .settingsAnchor("lyrics.syllableWave")
        .accessibilityIdentifier("playerLyricsSyllableWaveToggle")
    }
}
#endif
