import Foundation

/// Mac 上跟着页面一起滚动的卡片、行,点按面用系统按钮还是点按手势,以及首页大看板要不要按区块回收。
///
/// macOS 15 的 SwiftUI 给滚动内容里的按钮、菜单、悬停提示、悬停区域和手势响应器维护窗口拖拽排除
/// 指针区域(`PointerRegionUpdater` → `updatePointerRegionWindowDrag`)。单棵 `ScrollView + LazyVStack`
/// 里所有已滚过的区块都常驻在同一棵 `NSHostingView` 视图图中,内容一滚就逐块重算坐标并往同一队列追加
/// 动作(`Update.enqueueAction`),数组非唯一引用下的整条拷贝让开销按区域数二次方增长:区块一多,首页
/// 滚动就掉帧、CPU 单核占满。macOS 26 起系统改成整块内容轮廓(`WindowDragPreventionContentPathObserver`),
/// 且 `LazyVStack` 会卸载离屏区块,所以只在老系统上规避,新系统照旧用原生按钮与 `ScrollView`。
///
/// 1.13.1 构建 135(`PM-W2Z0Z9`)把按钮换成点按手势后峰值从 3.7 秒降到 1.3 秒;1.15.0 构建 140
/// (`PM-KSMJCH`)实测证明滚动期间切换 `allowsHitTesting` 不能停掉区域更新,反而在起滑与停滑两端各触发
/// 一次整棵子树批量刷新(0.75–1.28 秒)。老系统首页因此改为不翻转 `allowsHitTesting`,而用按行回收离屏
/// 区块、每块各自独立宿主视图的列表容器承载纵向区块,从源头把同时在场的区块与单宿主区域数压在阈值内。
public enum ScrollingControlSurfacePolicy {
    public enum Surface: Equatable, Sendable {
        /// 系统按钮:按下变暗、键盘焦点、默认动作都由系统给。
        case button
        /// 点按手势加按钮的辅助功能特征和默认动作,少登记按钮级指针区域。
        case tapGesture
    }

    /// 调试开关:在新系统上也走老系统那条路,好在编译机上看点按面与区块回收容器的样子和行为。
    public static let legacyOverrideEnvironmentKey = "PRIMUSE_DEBUG_LEGACY_POINTER_REGIONS"

    /// 从这一版 macOS 起按钮不再各自登记拖窗口用的指针区域,`LazyVStack` 也会卸载离屏区块。
    public static let firstMacOSWithoutPerButtonRegions = 26

    public static func surface(macOSMajorVersion: Int, forcesLegacy: Bool = false) -> Surface {
        if forcesLegacy { return .tapGesture }
        return macOSMajorVersion >= firstMacOSWithoutPerButtonRegions ? .button : .tapGesture
    }

    /// 首页纵向大看板是否改用按视口回收离屏区块、每块独立 `NSHostingView` 的列表容器。
    public static func recyclesDashboardSections(macOSMajorVersion: Int, forcesLegacy: Bool = false) -> Bool {
        surface(macOSMajorVersion: macOSMajorVersion, forcesLegacy: forcesLegacy) == .tapGesture
    }
}
