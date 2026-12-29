#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观 › 播放页里封面那几行：缺封面时的默认图、封面样式（卡片 / 唱盘）、唱盘胶片样式，以及卡片下的柔光与悬浮。
struct MacPlayerArtworkSettingsRows: View {
    @AppStorage(MissingArtworkStyle.storageKey) private var missingArtworkStyle = MissingArtworkStyle.standard.rawValue
    @AppStorage(PlayerAppearancePreferences.artworkStyleKey)
    private var artworkStyleRawValue = NowPlayingArtworkStyle.card.rawValue
    private var pressing = TurntablePressingPreferences()
    @AppStorage(NowPlayingArtworkCardLook.storageKey)
    private var cardLookRawValue = NowPlayingArtworkCardLook.defaultValue.rawValue
    @AppStorage(NowPlayingArtworkCardLook.floatsStorageKey)
    private var cardFloats = NowPlayingArtworkCardLook.floatsByDefault

    private var macOfferedArtworkStyles: [NowPlayingArtworkStyle] {
        [.card, .turntable]
    }

    private var selectedMacArtworkStyle: NowPlayingArtworkStyle {
        PlayerAppearancePreferences.artworkStyle(rawValue: artworkStyleRawValue) == .turntable ? .turntable : .card
    }

    var body: some View {
        MacSTRow(String(localized: "default_artwork_title"), divider: false) {
            MacSTPicker(
                selection: $missingArtworkStyle,
                options: MissingArtworkStyle.allCases.map { ($0.rawValue, PMString($0.localizationKey)) },
                width: 180
            )
        }
        .settingsAnchor("appearance.defaultArtwork")

        MacSTRow(String(localized: "player_artwork_style_title")) {
            MacSTPicker(
                selection: Binding(
                    get: { selectedMacArtworkStyle },
                    set: { artworkStyleRawValue = $0.rawValue }
                ),
                options: macOfferedArtworkStyles.map { ($0, PMString($0.titleKey)) },
                width: 180
            )
        }
        .settingsAnchor("appearance.playerArtworkStyle")

        if selectedMacArtworkStyle == .turntable {
            MacSTRow(String(localized: "vinyl_pressing_title")) {
                MacSTPicker(
                    selection: pressing.binding,
                    options: VinylPressingStyle.allCases.map { ($0, PMString($0.titleKey)) },
                    width: 180
                )
            }
            if let tint = pressing.tint, let base = pressing.style.defaultTintHex {
                MacSTRow(String(localized: "vinyl_pressing_color")) {
                    TurntableTintControls(hex: tint, defaultHex: base).id(pressing.style)
                }
            }
            MacSTRow(String(localized: "vinyl_cover_rotates")) {
                MacSTToggle(isOn: pressing.$rotatesCover)
            }
            .settingsAnchor("appearance.playerTurntableCoverRotates")
        } else {
            MacSTRow(
                String(localized: "player_artwork_card_look_title"),
                help: String(localized: "player_artwork_card_look_description")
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
                help: String(localized: "player_artwork_card_float_description")
            ) {
                MacSTToggle(isOn: $cardFloats)
                    .disabled(NowPlayingArtworkCardLook(storedValue: cardLookRawValue) != .soft)
            }
            .settingsAnchor("appearance.playerArtworkCardFloat")
        }
    }
}
#endif
