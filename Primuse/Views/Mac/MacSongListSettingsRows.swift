#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观 › 资料库显示里管歌曲列表的两行:单击一首歌做什么,和显不显示序号。
/// 「单击歌曲」只存在这台 Mac 上;序号开关和 iPhone、iPad 共用同一个键。
struct MacSongListSettingsRows: View {
    @AppStorage(SongRowClickBehavior.storageKey)
    private var songRowClick = SongRowClickBehavior.defaultValue
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue

    var body: some View {
        MacSTRow(
            String(localized: "song_row_click_title"),
            hint: String(localized: "song_row_click_hint")
        ) {
            MacSTPicker(
                selection: $songRowClick,
                options: SongRowClickBehavior.allCases.map { ($0, String(localized: String.LocalizationValue($0.titleKey))) }
            )
        }
        .settingsAnchor("library.songRowClick")
        .accessibilityIdentifier("library.songRowClick")
        MacSTRow(String(localized: "library_show_row_numbers")) {
            MacSTToggle(isOn: $showsRowNumbers)
        }
        .settingsAnchor("library.showRowNumbers")
        .accessibilityIdentifier("library.showRowNumbers")
    }
}
#endif
