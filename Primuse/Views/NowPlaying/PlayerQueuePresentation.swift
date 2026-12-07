import SwiftUI

extension PlayerAppearancePreferences {
    /// 播放页是深色(「播放页始终用深色」或鲜艳 Mesh)时,从播放页拉上来的播放队列也用深色(#553)。
    /// 默认关:队列照 App 的外观画(#423)。键名不带点号(#344)。
    static let queueFollowsDarkPlayerKey = "playerQueueFollowsDarkPlayer"
    static let queueFollowsDarkPlayerByDefault = false
    /// 随 iCloud、设置备份与扫码直传一起走(`InterfaceLayoutSync.keys`)。
    static let queuePresentationPreferenceKeys = [queueFollowsDarkPlayerKey]
}

/// 播放页弹出的播放队列:开关开着时跟播放页一起深色(`playerPresentationColorScheme`),
/// 关着时照 App 的外观(`playerLibraryPagePresentation`)。播放页本来就照系统外观时两者一样。
private struct PlayerQueuePresentation: ViewModifier {
    @AppStorage(PlayerAppearancePreferences.queueFollowsDarkPlayerKey)
    private var followsDarkPlayer = PlayerAppearancePreferences.queueFollowsDarkPlayerByDefault

    @ViewBuilder
    func body(content: Content) -> some View {
        if followsDarkPlayer {
            content.playerPresentationColorScheme()
        } else {
            content.playerLibraryPagePresentation()
        }
    }
}

extension View {
    /// 见 `PlayerQueuePresentation`。
    func playerQueuePresentation() -> some View {
        modifier(PlayerQueuePresentation())
    }
}

#if os(iOS)
/// 「播放页样式与按钮」里「播放页始终用深色」下面那一行。
struct PlayerQueueFollowsDarkToggle: View {
    @AppStorage(PlayerAppearancePreferences.queueFollowsDarkPlayerKey)
    private var followsDarkPlayer = PlayerAppearancePreferences.queueFollowsDarkPlayerByDefault

    var body: some View {
        Toggle(isOn: $followsDarkPlayer) {
            Label {
                SettingsInfoLabel("player_queue_follows_dark_title") {
                    Text("player_queue_follows_dark_footer")
                }
            } icon: {
                Image(systemName: "list.bullet.rectangle")
            }
        }
        .settingsAnchor("appearance.playerQueueFollowsDark")
    }
}
#endif
