import SwiftUI

/// 菜单内容晚一点建:`contextMenu`、`Menu` 在建视图时就调用内容闭包。书架一屏十几本书、「在听」一排十来张卡,
/// 每本的整份书本菜单(十几项,各读一遍收藏、离线、首页挑选这些状态)原来在切到这一面的那一帧全建一遍。
/// 包一层后建视图时只存下闭包,菜单里的内容放进这个小视图自己的 body(道理同 Mac 的 `MacDeferredSongMenu`)。
struct DeferredMenuItems<Items: View>: View {
    @ViewBuilder let items: () -> Items

    var body: some View {
        items()
    }
}
