#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观「全屏效果」一组里的「播放时屏幕常亮」：档位一行，选了常亮档再给「非全屏时也常亮」一行。
/// 全屏播放页底部的面板里也能改（`MacImmersiveEffectPicker`），是同一组键。只存在这台 Mac 上，不随 iCloud 同步。
struct MacScreenIdleSettingsRows: View {
    @AppStorage(ScreenIdleHoldMode.storageKey)
    private var modeRawValue = ScreenIdleHoldMode.defaultValue.rawValue
    @AppStorage(ScreenIdleHoldMode.outsideImmersiveStorageKey)
    private var outsideImmersive = ScreenIdleHoldMode.outsideImmersiveByDefault

    var body: some View {
        MacSTRow(
            String(localized: "screen_idle_title"),
            help: String(localized: "screen_idle_info_mac")
        ) {
            MacSTPicker(
                selection: Binding(
                    get: { ScreenIdleHoldMode(storedValue: modeRawValue) },
                    set: { mode in
                        modeRawValue = mode.rawValue
                        ScreenIdleHoldController.shared.settingsDidChange()
                    }
                ),
                options: ScreenIdleHoldMode.allCases.map {
                    ($0, String(localized: String.LocalizationValue($0.titleKey)))
                },
                width: 160
            )
        }
        .settingsAnchor("player.keepScreenAwake")
        .accessibilityIdentifier("screenIdleModePicker")
        if ScreenIdleHoldMode(storedValue: modeRawValue).holdsWhilePlaying {
            MacSTRow(
                String(localized: "screen_idle_outside_immersive_title"),
                hint: String(localized: "screen_idle_outside_immersive_subtitle")
            ) {
                MacSTToggle(isOn: Binding(
                    get: { outsideImmersive },
                    set: { value in
                        outsideImmersive = value
                        ScreenIdleHoldController.shared.settingsDidChange()
                    }
                ))
            }
            .accessibilityIdentifier("screenIdleOutsideImmersiveToggle")
            .pmAppearFade(.contentAppear)
        }
    }
}
#endif
