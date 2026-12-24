import PrimuseKit
import SwiftUI

#if os(iOS)
/// 设置 › 歌词 ›「歌词行距」:歌词页里一句和下一句之间留多宽(`LyricLineSpacing`)。
/// 和 Mac、电视读同一个键,随 iCloud 同步。
struct LyricsLineSpacingPicker: View {
    @AppStorage(LyricLineSpacing.preferenceKey) private var rawValue = LyricLineSpacing.defaultValue.rawValue

    var body: some View {
        Picker("player_lyrics_line_spacing", selection: Binding(
            get: { LyricLineSpacing.resolved(rawValue: rawValue) },
            set: { rawValue = $0.rawValue }
        )) {
            ForEach(LyricLineSpacing.allCases, id: \.self) { spacing in
                Text(LocalizedStringKey(spacing.titleKey)).tag(spacing)
            }
        }
        .settingsAnchor("lyrics.lineSpacing")
        .accessibilityIdentifier("playerLyricsLineSpacingPicker")
    }
}
#elseif os(macOS)
/// Mac 设置 › 歌词 ›「歌词行距」,和 iPhone 设置、电视读同一个键。
struct MacLyricsLineSpacingRow: View {
    @AppStorage(LyricLineSpacing.preferenceKey) private var rawValue = LyricLineSpacing.defaultValue.rawValue

    var body: some View {
        MacSTRow(String(localized: "player_lyrics_line_spacing")) {
            MacSTPicker(
                selection: Binding(
                    snapshot: LyricLineSpacing.resolved(rawValue: rawValue).rawValue,
                    set: { rawValue = $0 }
                ),
                options: LyricLineSpacing.allCases.map { (value: $0.rawValue, label: $0.titleKey) },
                width: 180
            )
        }
        .settingsAnchor("lyrics.lineSpacing")
    }
}
#endif
