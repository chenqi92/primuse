import Foundation

/// 首页顶上点选换一面（全部、音乐、播客、电台、有声、环境音）时的「同向横推」：旧的一面朝离开的方向移一段并淡出，
/// 新的一面从所点那一颗的一侧推进来同样一段。方向按栏上的顺序：「全部」排在最前，后面依次是栏上的各面。
/// 手指横滑翻页不走这里（那是整页跟手滑）；减少动态效果时只淡不移。
public enum HomeFaceSwitchTransitionPolicy {
    /// 新旧两面各移动的距离（点）。
    public static let travel = 30.0
    /// 旧的一面淡出、新的一面推到位的时长（秒），easeOut。
    public static let duration = 0.28

    /// 「全部」是 0，栏上的各面按顺序从 1 起；不在栏上（被隐藏了）的是 nil。
    public static func position(of space: ListeningSpace?, in spaces: [ListeningSpace]) -> Int? {
        guard let space else { return 0 }
        return spaces.firstIndex(of: space).map { $0 + 1 }
    }

    /// 新的一面从哪一侧进来：+1 右侧、-1 左侧（屏幕方向），旧的一面往反方向走。排在后面的 LTR 从右边进、RTL 从左边进；
    /// 说不清方向（不在栏上、没换面）时 nil，只淡不移。
    public static func entrySide(
        from: ListeningSpace?, to: ListeningSpace?, in spaces: [ListeningSpace], isRightToLeft: Bool
    ) -> Double? {
        MinimalPageSwitchPolicy.entrySide(
            fromIndex: position(of: from, in: spaces), toIndex: position(of: to, in: spaces), isRightToLeft: isRightToLeft
        )
    }
}

/// 底部标签（首页、资料库、设置……）换页时的「淡出淡入」：旧页先淡出，新页随后淡入，同时从略小一点放大到原大。
/// 标签栏和迷你播放条不动。搜索标签有系统自己的展开动画，进出它都不加；减少动态效果时新页只淡入不缩放。
public enum TabSwitchTransitionPolicy {
    /// 旧页淡出的时长（秒）；新页在它之后开始淡入。
    public static let fadeOutDuration = 0.09
    /// 新页淡入、放大到原大的时长（秒）。
    public static let fadeInDuration = 0.21
    /// 新页开始时的缩放。
    public static let startScale = 0.98
    /// 搜索标签的值（`AppNavigationTab.search`）。
    public static let searchTab = 2

    public static func animates(from: Int, to: Int) -> Bool {
        from != to && from != searchTab && to != searchTab
    }

    public static func startScale(reduceMotion: Bool) -> Double {
        reduceMotion ? 1 : startScale
    }
}
