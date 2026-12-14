#if os(iOS)
import PrimuseKit
import SwiftUI

/// 设置 › 界面 › App 图标下面的「萌宠动画」：萌宠模式里的细项，冷启动的声波开场和整页加载的小猴一起管。
/// 只在选了「萌宠」图标时出现（没选时什么都不变）；选了以后默认打开，可以单独关掉。
struct MascotMotionSettingsSection: View {
    @AppStorage(MascotMotionPreferences.storageKey)
    private var isEnabled = MascotMotionPreferences.enabledByDefault

    var body: some View {
        if MascotIconSelection.isSelected {
            Section {
                Toggle(isOn: $isEnabled) {
                    Label {
                        SettingsInfoLabel("mascot_animations_title") {
                            Text("mascot_animations_footer")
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
    }
}
#endif
