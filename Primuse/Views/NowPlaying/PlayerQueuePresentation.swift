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

/// 播放页「接下来」那一面一直挂着。以前是翻到这一面、转到位以后才定位到正在播放,当着人跳一下;
/// 横滑时列表又被带着滚过,每次翻过来几乎都要跳。现在这一面一离开(转到别的页停稳)就放回正在播放,
/// 不在跟前时换了正在播放的歌也再放一次,翻进来时已经停在那儿。停在这一面时不动,不去抢正在看的位置。
/// 单独一个小视图读这个环境值,换页时只有它跟着变,整张列表不重算。
struct QueueParkingReposition: View {
    let currentEntryID: UUID
    let reposition: () -> Void

    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .onChange(of: parks, initial: true) { wasParked, parks in
                guard !wasParked else { return }
                if !parks {
                    // 队列刚出现(弹出来、右栏打开),盖住了点开它的那个键:紧跟着落在原处的那一下不切歌。
                    TapTargetReplacement.note()
                } else if surfaceIsAwake, scenePhase == .active {
                    reposition()
                }
            }
            .onChange(of: currentEntryID) { _, _ in
                if parks, surfaceIsAwake, scenePhase == .active { reposition() }
            }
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
