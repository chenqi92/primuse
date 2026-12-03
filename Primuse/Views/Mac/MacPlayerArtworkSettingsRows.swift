#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观 › 播放页里封面那几行:缺封面时的默认图、卡片封面的柔光 / 经典、柔光下的「封面悬浮」。
/// 卡片样式与悬浮和 iPhone、iPad 共用同一对键(随 iCloud 同步)。
struct MacPlayerArtworkSettingsRows: View {
    @AppStorage(MissingArtworkStyle.storageKey) private var missingArtworkStyle = MissingArtworkStyle.standard.rawValue
    @AppStorage(NowPlayingArtworkCardLook.storageKey)
    private var cardLookRawValue = NowPlayingArtworkCardLook.defaultValue.rawValue
    @AppStorage(NowPlayingArtworkCardLook.floatsStorageKey)
    private var cardFloats = NowPlayingArtworkCardLook.floatsByDefault

    var body: some View {
        MacSTRow(String(localized: "default_artwork_title"), divider: false) {
            MacSTPicker(
                selection: $missingArtworkStyle,
                options: MissingArtworkStyle.allCases.map { ($0.rawValue, PMString($0.localizationKey)) },
                width: 180
            )
        }
        .settingsAnchor("appearance.defaultArtwork")
        MacSTRow(
            String(localized: "player_artwork_card_look_title"),
            hint: String(localized: "player_artwork_card_look_description"),
            hintLineLimit: 4
        ) {
            MacSTPicker(
                selection: Binding(
                    get: { NowPlayingArtworkCardLook(storedValue: cardLookRawValue) },
                    set: { cardLookRawValue = $0.rawValue }
                ),
                options: NowPlayingArtworkCardLook.allCases.map { ($0, $0.titleKey) },
                width: 180
            )
        }
        .settingsAnchor("appearance.playerArtworkCardLook")
        MacSTRow(
            String(localized: "player_artwork_card_float"),
            hint: String(localized: "player_artwork_card_float_description"),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $cardFloats)
                .disabled(NowPlayingArtworkCardLook(storedValue: cardLookRawValue) != .soft)
        }
        .settingsAnchor("appearance.playerArtworkCardFloat")
    }
}
#endif
