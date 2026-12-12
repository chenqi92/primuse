import Foundation
import PrimuseKit
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 系统通知的唯一出口(`UNUserNotificationCenter`)。发不发、怎么发由 `NoticeCenter` 按
/// `NoticeDeliveryPolicy` 定好再交到这里;这里只管权限和把一条记录排成系统通知:标题、副标题(源或任务)、
/// 正文、按类分组、带记录 id(点开直接进那一条的详情)、响不响和用哪个声音。
///
/// 权限在第一次要发时才问,不在启动时问。
@MainActor
final class UserNotificationService {
    static let shared = UserNotificationService()

    /// 「长任务完成时通知我」(设置里用 `@AppStorage` 直接读写)。
    static let notifyLongTasksKey = "primuse.notifyLongTasks"
    /// 系统通知 `userInfo` 里记录 id 的键。
    nonisolated static let noticeIDKey = "primuse.noticeID"

    /// 完成提醒默认关,与设置里开关的默认值一致。
    var notifyLongTasksEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.notifyLongTasksKey) as? Bool
            ?? UserNotificationPolicy.completionNotificationsDefault
    }

    private var permissionRequested = false
    private var permissionGranted = false

    private init() {}

    enum Delivery: Equatable {
        /// 发出去了;`soundLabel` 是日志里的写法(primuse、system、system(fallback)、silent、passive)。
        case posted(soundLabel: String)
        /// 没有通知权限(被拒、或者还没问过而这次也没给)。
        case notAuthorized
        /// 等权限的这一会儿 App 回到了前台:改成 App 内提示。
        case applicationBecameActive
    }

    /// 把一条记录排成系统通知。`isPassive` 时不响、不亮屏,只进通知中心。
    func deliver(_ draft: NoticeDraft, recordID: UUID, sound: NoticeSoundChoice, isPassive: Bool) async -> Delivery {
        guard await ensureAuthorized() else { return .notAuthorized }
        guard !Self.isApplicationActive else { return .applicationBecameActive }
        let content = UNMutableNotificationContent()
        content.title = draft.title
        content.subtitle = draft.subtitle
        content.body = draft.body
        content.threadIdentifier = draft.category.threadIdentifier
        content.categoryIdentifier = draft.category.rawValue
        content.userInfo = [Self.noticeIDKey: recordID.uuidString, "primuse.noticeCategory": draft.category.rawValue]
        content.interruptionLevel = isPassive ? .passive : .active
        let soundLabel: String
        if isPassive {
            content.sound = nil
            soundLabel = "passive"
        } else {
            let resolved = Self.notificationSound(for: sound)
            content.sound = resolved.sound
            soundLabel = resolved.label
        }
        // 同一件事(类别 + 源 + 原因)的新通知替换通知中心里旧的那条,不堆。
        let request = UNNotificationRequest(
            identifier: "primuse.notice.\(draft.coalescingKey)", content: content, trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
            return .posted(soundLabel: soundLabel)
        } catch {
            plog("🔔 Notice add failed: \(error.localizedDescription)")
            return .notAuthorized
        }
    }

    /// 自己的提示音在包里找不到(将来的目标、Mac 上被裁掉)就退回系统默认声。
    static func notificationSound(for choice: NoticeSoundChoice) -> (sound: UNNotificationSound?, label: String) {
        switch choice {
        case .silent:
            return (nil, "silent")
        case .system:
            return (.default, "system")
        case .primuse:
            let name = NoticeSoundChoice.primuseSoundFileName
            guard Bundle.main.url(forResource: (name as NSString).deletingPathExtension,
                                  withExtension: (name as NSString).pathExtension) != nil else {
                return (.default, "system(fallback)")
            }
            return (UNNotificationSound(named: UNNotificationSoundName(name)), "primuse")
        }
    }

    // MARK: - Settings

    /// 用户在设置里打开提醒时问权限。被拒(或刚被拒)返回 false。
    func requestAuthorizationIfNeeded() async -> Bool {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            permissionRequested = true
            permissionGranted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            return permissionGranted
        default:
            return false
        }
    }

    func isAuthorizationDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    // MARK: - Internals

    static var isApplicationActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #elseif os(macOS)
        NSApp.isActive
        #else
        true
        #endif
    }

    private func ensureAuthorized() async -> Bool {
        let center = UNUserNotificationCenter.current()
        // 每次都看现在的状态:用户可能刚在系统设置里关掉了。
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            #if DEBUG
            // 无人值守的模拟器运行:系统弹框会盖住每一张截图,脚本也答不了它。
            if ProcessInfo.processInfo.environment["PRIMUSE_NO_NOTIFICATION_PROMPT"] == "1" {
                return false
            }
            #endif
            guard !permissionRequested else { return permissionGranted }
            permissionRequested = true
            do {
                permissionGranted = try await center.requestAuthorization(options: [.alert, .sound])
                return permissionGranted
            } catch {
                return false
            }
        @unknown default:
            return false
        }
    }
}
