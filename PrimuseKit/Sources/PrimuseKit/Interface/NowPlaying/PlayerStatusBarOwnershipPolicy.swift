import Foundation

/// 播放页宿主被系统问到「状态栏听谁的」时怎么答。
///
/// 播放页挂在根控制器下面的一个子控制器里；SwiftUI 的根控制器自己没定状态栏时，交给最后加进来的那个
/// 子控制器，播放页第一次展开以后就是它。下面的资料库、首页的导航控制器不再管状态栏，iOS 18 上
/// 整条导航栏从状态栏底下挪到安全区顶（灵动岛机型差 5pt），展开时往下跳、收起又跳回来。
/// 所以播放页没开着、或开着但没要求藏状态栏、没定字色时，都交还给下层页面。
public enum PlayerStatusBarOwnershipPolicy {
    public enum Owner: Equatable, Sendable {
        /// 播放页自己定。
        case player
        /// 交给下层页面（标签页、导航栈），和播放页没挂上时一样。
        case underlyingContent
    }

    /// 藏不藏状态栏听谁的。播放页里的全屏效果、MV 要藏，这时听播放页的。
    public static func visibilityOwner(
        isPlayerShowing: Bool,
        playerHidesStatusBar: Bool,
        hasUnderlyingContent: Bool
    ) -> Owner {
        guard hasUnderlyingContent else { return .player }
        return isPlayerShowing && playerHidesStatusBar ? .player : .underlyingContent
    }

    /// 状态栏字色听谁的。播放页自己定了字色（深色的有声书、卡拉OK）或者要藏状态栏时听播放页的。
    public static func styleOwner(
        isPlayerShowing: Bool,
        playerHidesStatusBar: Bool,
        playerDeclaresStyle: Bool,
        hasUnderlyingContent: Bool
    ) -> Owner {
        guard hasUnderlyingContent else { return .player }
        return isPlayerShowing && (playerHidesStatusBar || playerDeclaresStyle) ? .player : .underlyingContent
    }

    /// 播放页醒来、收进休眠或换字色时,要不要让系统重新问一遍状态栏(`setNeedsStatusBarAppearanceUpdate`)。
    ///
    /// iOS 26 以下只在字色变了、或者藏不藏/字色改听别人的时候才问:问一次,iOS 18 灵动岛机型上的下层导航控制器
    /// 就按状态栏底(54pt)与安全区顶(59pt)重摆一次导航栏,展开那一拍往下跳、收起又跳回来(留言 #19),
    /// 而这两样都没变时系统问到的还是同一个答案,问了没有用。iOS 26 起照旧每次都问。
    public static func needsAppearanceRefresh(
        lightContentChanged: Bool,
        visibilityOwnerChanged: Bool,
        styleOwnerChanged: Bool,
        refreshesOnEveryChange: Bool
    ) -> Bool {
        refreshesOnEveryChange || lightContentChanged || visibilityOwnerChanged || styleOwnerChanged
    }
}

/// 播放页各阶段对触摸拦截、读屏模态与下层重活暂停的门控。
///
/// 触摸与读屏全部由播放页宿主视图自身承载,不再直接翻转下层 `TabView` / `UINavigationController`
/// 的 `allowsHitTesting`、`accessibilityHidden` 或容器级环境变量:在 iOS 18 灵动岛机型上,展开第一拍
/// 与收起落定后对下层容器宿主做修饰符/偏好翻转会触发状态栏与导航栏安全区重算(53.67pt↔59.00pt)。
public enum PlayerOverlayCoveragePolicy {
    /// 是否由播放页透明护盾吃掉屏外空白处触摸:备场与可见阶段拦住误触,开始收起立即放行下层滚动与点按。
    public static func blocksUnderlyingTouches(
        isStaging: Bool,
        isVisible: Bool,
        isDismissing: Bool
    ) -> Bool {
        (isStaging || isVisible) && !isDismissing
    }

    /// 播放页内容自身是否接手触摸与读屏焦点。
    public static func isSurfaceInteractive(
        isVisible: Bool,
        isDismissing: Bool
    ) -> Bool {
        isVisible && !isDismissing
    }

    /// 播放页是否已铺满停稳并完全盖住下层页面(用于 `accessibilityViewIsModal` 与首页后台推算暂停)。
    public static func coversUnderlyingContent(
        isPresented: Bool,
        isVisible: Bool,
        isSurfaceLive: Bool,
        isDismissing: Bool
    ) -> Bool {
        isPresented && isVisible && isSurfaceLive && !isDismissing
    }
}
