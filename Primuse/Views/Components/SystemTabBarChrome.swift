#if os(iOS)
import SwiftUI

extension View {
    /// 挂在每个标签页的内容上(导航栈外面),推进去的每一页都算:标签栏显不显(多选、极简模式时藏起来),
    /// iOS 26 以前顺带让标签栏的底一直铺着。
    ///
    /// iOS 18 的标签栏在列表滚到底边时用 `scrollEdgeAppearance`,底是透明的。刚推进去的一页(歌曲、艺术家、
    /// 专辑、流派、歌单详情……)列表还没排出来、或者目录还没读回来,系统就当它停在底边,标签栏的磨砂先没了,
    /// 列表排好才回来;上面那条迷你条是自己的磨砂,不跟着变,两层一明一暗地闪一下(留言 #36 / REQ-237)。底一直铺着,
    /// 推入、返回都不变。iOS 26 起是玻璃标签栏,不动它。
    func systemTabBarChrome(_ visibility: Visibility) -> some View {
        modifier(SystemTabBarChrome(visibility: visibility))
    }
}

private struct SystemTabBarChrome: ViewModifier {
    let visibility: Visibility

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.toolbar(visibility, for: .tabBar)
        } else {
            content
                .toolbar(visibility, for: .tabBar)
                .toolbarBackground(.visible, for: .tabBar)
        }
    }
}
#endif
