#if os(macOS)
import PrimuseKit
import SwiftUI

/// 设置 › 外观 › App 图标下面的「萌宠动画」：Mac 上管整页加载的小猴（开场只在 iPhone、iPad 上有）。
/// 只在选了「萌宠」图标时出现；和 iPhone、iPad 用同一个键，各台设备各存各的。
struct MacMascotMotionSettingsSection: View {
    @AppStorage(MascotMotionPreferences.storageKey)
    private var isEnabled = MascotMotionPreferences.enabledByDefault

    var body: some View {
        if MascotIconSelection.isSelected {
            MacSTSection(String(localized: "mascot_animations_title")) {
                MacSTGroup {
                    MacSTRow(
                        String(localized: "mascot_animations_title"),
                        help: String(localized: "mascot_animations_footer_mac"),
                        divider: false
                    ) {
                        MacSTToggle(isOn: $isEnabled)
                    }
                    .accessibilityIdentifier("appearance.mascotAnimations")
                }
            }
        }
    }
}
#endif
