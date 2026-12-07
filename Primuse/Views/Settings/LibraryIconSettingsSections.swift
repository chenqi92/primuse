#if os(iOS)
import PrimuseKit
import SwiftUI

/// 「界面编辑 › 资料库」里管图标的两组:资料库分类图标的样式,和「喜欢」画成心形还是五角星。
struct LibraryIconSettingsSections: View {
    @AppStorage(LibraryIconStyle.storageKey) private var libraryIconStyle = LibraryIconStyle.colorful
    @AppStorage(LikeSymbolStyle.storageKey) private var likeSymbolStyle = LikeSymbolStyle.defaultValue

    var body: some View {
        // 分类图标的方块只画在 iPhone / iPad 的资料库总览上; Mac 侧栏本来就是单色图标。
        Section {
            Picker(selection: $libraryIconStyle) {
                ForEach(LibraryIconStyle.allCases) { style in
                    Text(verbatim: style.localizedTitle).tag(style)
                }
            } label: {
                SettingsInfoLabel("library_icon_style_title") {
                    Text("library_icon_style_description")
                }
            }
            .pickerStyle(.menu)
            .settingsAnchor("library.iconStyle")

            LikeSymbolStylePicker(selection: $likeSymbolStyle)
                .settingsAnchor("library.likeSymbolStyle")
                .accessibilityIdentifier("library.likeSymbolStyle")
        }
    }
}

/// 「喜欢的图标」那一行:每一档前面画上这一档的实心图标。
private struct LikeSymbolStylePicker: View {
    @Binding var selection: LikeSymbolStyle

    var body: some View {
        Picker(selection: $selection) {
            ForEach(LikeSymbolStyle.allCases, id: \.self) { style in
                Label(LocalizedStringKey(style.titleKey), systemImage: style.filled).tag(style)
            }
        } label: {
            SettingsInfoLabel("like_symbol_style_title") {
                Text("like_symbol_style_description")
            }
        }
        .pickerStyle(.menu)
    }
}
#endif
