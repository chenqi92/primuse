import Foundation
import PrimuseKit
import UserNotifications

/// 系统通知的回调:点通知 → 打开那一条记录的详情;App 在前台时到达的 → 不弹横幅不响,只进通知中心,
/// 改成 App 内提示。在 App 委托启动时装上(冷启动点通知也接得到)。
final class NotificationResponseRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    @MainActor static let shared = NotificationResponseRouter()

    @MainActor
    static func install() {
        UNUserNotificationCenter.current().delegate = shared
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let recordID = Self.recordID(in: response.notification)
        completionHandler()
        Task { @MainActor in NoticeRouting.shared.open(recordID, from: .notification) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let recordID = Self.recordID(in: notification)
        completionHandler([.list])
        Task { @MainActor in NoticeCenter.shared.noticeArrivedInForeground(recordID) }
    }

    private nonisolated static func recordID(in notification: UNNotification) -> UUID? {
        (notification.request.content.userInfo[UserNotificationService.noticeIDKey] as? String).flatMap(UUID.init(uuidString:))
    }
}
