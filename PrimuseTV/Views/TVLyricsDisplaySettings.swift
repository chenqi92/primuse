#if os(tvOS)
import PrimuseKit
import SwiftUI

/// 设置 › 歌词里管歌词怎么动、排多松的几行:逐字波浪(打开时再选起伏的快慢)和歌词行距。
/// 和 iPhone、Mac 设置同一组键(启动时在 App 里登记),改了推上 iCloud。
struct TVLyricsDisplaySettingsRows: View, TVSettingsRowBuilding {
    @AppStorage(LyricSyllableWavePolicy.preferenceKey)
    private var waves = LyricSyllableWavePolicy.enabledByDefault
    @AppStorage(LyricSyllableWaveFeel.preferenceKey)
    private var waveFeelRawValue = LyricSyllableWaveFeel.defaultValue.rawValue
    @AppStorage(LyricLineSpacing.preferenceKey)
    private var lineSpacingRawValue = LyricLineSpacing.defaultValue.rawValue

    var body: some View {
        toggleRow(
            "water.waves",
            String(localized: "player_lyrics_syllable_wave"),
            detail: String(localized: "tv_lyrics_syllable_wave_description"),
            isOn: Binding(
                get: { waves },
                set: { isOn in
                    waves = isOn
                    CloudKVSSync.shared.markChanged(key: LyricSyllableWavePolicy.preferenceKey)
                }
            )
        )
        .accessibilityIdentifier("tv.lyrics.syllableWave")
        if waves {
            settingDivider
            waveFeelRow
        }
        settingDivider
        lineSpacingRow
    }

    private var waveFeelRow: some View {
        let selected = LyricSyllableWaveFeel.resolved(rawValue: waveFeelRawValue)
        return choiceRow(
            icon: "water.waves",
            titleKey: "player_lyrics_wave_feel",
            noteKey: "player_lyrics_wave_feel_description",
            choices: LyricSyllableWaveFeel.allCases.map { (id: $0.rawValue, titleKey: $0.titleKey) },
            selectedID: selected.rawValue
        ) { id in
            waveFeelRawValue = id
            CloudKVSSync.shared.markChanged(key: LyricSyllableWaveFeel.preferenceKey)
        }
    }

    private var lineSpacingRow: some View {
        let selected = LyricLineSpacing.resolved(rawValue: lineSpacingRawValue)
        return choiceRow(
            icon: "arrow.up.and.down",
            titleKey: "player_lyrics_line_spacing",
            noteKey: "player_lyrics_line_spacing_description",
            choices: LyricLineSpacing.allCases.map { (id: $0.rawValue, titleKey: $0.titleKey) },
            selectedID: selected.rawValue
        ) { id in
            lineSpacingRawValue = id
            CloudKVSSync.shared.markChanged(key: LyricLineSpacing.preferenceKey)
        }
    }

    /// 一行几颗互斥按钮,右栏写着现在选的是哪一档和说明。
    private func choiceRow(
        icon: String,
        titleKey: String,
        noteKey: String,
        choices: [(id: String, titleKey: String)],
        selectedID: String,
        select: @escaping (String) -> Void
    ) -> TVSettingsSegmentedRow {
        let title = String(localized: String.LocalizationValue(titleKey))
        let options = choices.map { choice in
            TVSettingsSegmentOption(
                id: choice.id,
                title: String(localized: String.LocalizationValue(choice.titleKey)),
                isSelected: choice.id == selectedID,
                action: { select(choice.id) }
            )
        }
        return TVSettingsSegmentedRow(
            icon: icon,
            title: title,
            options: options,
            contextEntry: TVSettingsContextEntry(
                icon: icon,
                title: title,
                value: options.first { $0.isSelected }?.title,
                note: .app(noteKey)
            )
        )
    }
}
#endif
