#if os(iOS)
import SwiftUI
import PrimuseKit

/// 设置 › 歌词里逐字效果的几项:正在唱的字带柔光、逐字波浪(`LyricSyllableWavePolicy`),波浪打开时再选起伏的快慢。
/// 和 Mac 设置、电视读同一组键,随 iCloud 同步。
struct LyricsSyllableEffectToggles: View {
    @AppStorage(PlayerAppearancePreferences.lyricsSyllableGlowKey)
    private var glows = PlayerAppearancePreferences.lyricsSyllableGlowByDefault
    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    private var waves = LyricSyllableWavePolicy.enabledByDefault
    @AppStorage(LyricSyllableWaveFeel.preferenceKey)
    private var waveFeelRawValue = LyricSyllableWaveFeel.defaultValue.rawValue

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

        if waves {
            Picker(selection: Binding(
                get: { LyricSyllableWaveFeel.resolved(rawValue: waveFeelRawValue) },
                set: { waveFeelRawValue = $0.rawValue }
            )) {
                ForEach(LyricSyllableWaveFeel.allCases, id: \.self) { feel in
                    Text(LocalizedStringKey(feel.titleKey)).tag(feel)
                }
            } label: {
                SettingsInfoLabel("player_lyrics_wave_feel") {
                    Text("player_lyrics_wave_feel_description")
                }
            }
            .accessibilityIdentifier("playerLyricsWaveFeelPicker")
        }
    }
}
#endif
