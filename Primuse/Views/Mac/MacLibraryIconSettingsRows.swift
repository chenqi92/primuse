#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观 › 资料库显示里管图标的两行:收藏区封面的样式,和「喜欢」画成心形还是五角星。
/// 「喜欢的图标」和 iPhone、iPad 共用同一个键(随 iCloud 同步)。
struct MacLibraryIconSettingsRows: View {
    @AppStorage(QuickAccessCoverStyle.storageKey) private var quickAccessCoverStyle = QuickAccessCoverStyle.automatic
    @AppStorage(LikeSymbolStyle.storageKey) private var likeSymbolStyle = LikeSymbolStyle.defaultValue

    var body: some View {
        MacSTRow(String(localized: "library_quick_access_cover_style")) {
            MacSTPicker(
                selection: $quickAccessCoverStyle,
                options: QuickAccessCoverStyle.allCases.map { ($0, $0.localizedTitle) }
            )
            .accessibilityHint(Text("library_quick_access_cover_description"))
        }
        .settingsAnchor("library.quickAccessCoverStyle")
        MacSTRow(
            String(localized: "like_symbol_style_title"),
            hint: String(localized: "like_symbol_style_description")
        ) {
            MacSTPicker(
                selection: $likeSymbolStyle,
                options: LikeSymbolStyle.allCases.map { ($0, String(localized: String.LocalizationValue($0.titleKey))) }
            )
        }
        .settingsAnchor("library.likeSymbolStyle")
        .accessibilityIdentifier("library.likeSymbolStyle")
    }
}
#endif
