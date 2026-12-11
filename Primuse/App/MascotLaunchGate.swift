#if os(iOS)
import PrimuseKit
import UIKit
import UserNotifications

/// 决定这一次进程要不要播冷启动的小猴开场，并在播放中途收到「直接进某一页」的请求时通知它收掉。
///
/// 只有选了「萌宠」图标（`MascotIconSelection`）且「萌宠动画」开着才播；刚选中图标时不补放，下次冷启动才播。
/// - 场景连接时（`PrimuseAppDelegate` 配场景那一刻）记下这次是不是由深链接、快捷菜单、Spotlight、
///   通知这类入口直接打开的，CarPlay 是不是先把进程拉起来了；
/// - 主窗口第一次搭界面时领一次开场，之后的窗口、从后台回来都不再播。
@MainActor
@Observable
final class MascotLaunchGate {
    /// App 还在开场时又收到直接进某一页的请求，每来一次加一。
    private(set) var directEntryRequests = 0
    @ObservationIgnored private var hasClaimedLaunch = false
    @ObservationIgnored private var isDirectEntryLaunch = false
    @ObservationIgnored private var otherSceneConnectedFirst = false

    init() {}
}

extension MascotLaunchGate {
    static let shared = MascotLaunchGate()

    /// 由 `application(_:configurationForConnecting:options:)` 在每个场景连接时调用。
    func noteSceneConnection(role: UISceneSession.Role, options: UIScene.ConnectionOptions) {
        if role == .windowApplication {
            guard !hasClaimedLaunch else { return }
            if !options.urlContexts.isEmpty || !options.userActivities.isEmpty || options.shortcutItem != nil
                || options.notificationResponse != nil || options.cloudKitShareMetadata != nil {
                isDirectEntryLaunch = true
            }
        } else if role.rawValue == "CPTemplateApplicationSceneSessionRoleApplication", !hasClaimedLaunch {
            // CarPlay 先把进程拉起来，之后再打开手机上的 App 不算冷启动。
            otherSceneConnectedFirst = true
        }
    }

    /// App 已经开着时收到快捷菜单、Spotlight 等直接进某一页的请求：正在开场就收掉。
    func noteDirectEntry() {
        directEntryRequests += 1
    }

    /// 主窗口第一次搭界面时调用：这一次要播就返回开场的状态机，否则 nil。只有第一次有效。
    func claimColdLaunch(now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> MascotLaunchSequence? {
        guard !hasClaimedLaunch else { return nil }
        hasClaimedLaunch = true
        let plan = MascotLaunchSequence.plan(
            isMascotIconSelected: MascotIconSelection.isSelected,
            isEnabled: MascotMotionPreferences.isEnabled(),
            reduceMotion: UIAccessibility.isReduceMotionEnabled || Self.debugOverride == "still",
            isColdLaunch: !otherSceneConnectedFirst && UIApplication.shared.applicationState != .background,
            isDirectEntry: isDirectEntryLaunch,
            isAvailable: Self.isAvailable
        )
        plog("🐒 Mascot launch plan: \(plan)")
        guard case .play(let style) = plan else { return nil }
        return MascotLaunchSequence(style: style, startedAt: now)
    }

    /// 安全模式的落地页、单元测试和 UI 测试都要立刻可用，不盖开场。
    private static var isAvailable: Bool {
        let environment = ProcessInfo.processInfo.environment
        if LaunchDiagnostics.isSafeModeActive { return false }
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil { return false }
        return debugOverride != "skip"
    }

    /// 调试构建的录屏开关 `PRIMUSE_DEBUG_MASCOT_LAUNCH`：`hold` 不等首屏（看满待机循环和 2.5 秒超时），
    /// `still` 按「减弱动态效果」播，`skip` 不播。正式版恒为 nil。
    static var debugOverride: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_MASCOT_LAUNCH"]
        #else
        nil
        #endif
    }
}
#endif
