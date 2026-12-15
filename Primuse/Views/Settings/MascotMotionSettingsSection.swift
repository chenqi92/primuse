#if os(iOS)
import PrimuseKit
import SwiftUI

/// 设置 › 界面 › App 图标下面的「萌宠动画」：冷启动的声波开场和整页加载的小猴一起管，默认打开。
/// 不论选的哪个图标都能开关：开场对所有图标生效，加载的小猴要选了「萌宠」图标才出现，说明文字跟着图标换。
struct MascotMotionSettingsSection: View {
    @AppStorage(MascotMotionPreferences.storageKey)
    private var isEnabled = MascotMotionPreferences.enabledByDefault

    var body: some View {
        Section {
            Toggle(isOn: $isEnabled) {
                Label {
                    SettingsInfoLabel("mascot_animations_title") {
                        Text(Self.footerKey(isMascotIconSelected: MascotIconSelection.isSelected))
                    }
                } icon: {
                    Image(systemName: "sparkles")
                }
            }
            // 主题色选了「白色」时开关圆钮要换色，外观代理只作用于新建的开关。
            .id(ThemeColorSettings.shared.isWhiteTheme)
            .accessibilityIdentifier("appearance.mascotAnimations")
        }
    }

    /// 选了萌宠图标：开场和加载小猴都说；没选：只说开场，并提一句加载小猴随萌宠图标出现。
    static func footerKey(isMascotIconSelected: Bool) -> LocalizedStringKey {
        isMascotIconSelected ? "mascot_animations_footer" : "mascot_animations_footer_launch_only"
    }
}
#endif
