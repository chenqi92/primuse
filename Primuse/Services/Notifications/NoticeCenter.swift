import Foundation
import PrimuseKit

/// 所有通知的入口:按 `NoticeDeliveryPolicy` 定这一条是发系统通知(响或不响)、改成 App 内提示、只记录,
/// 还是不记;写进通知记录;每一步写一行 `🔔 Notice` 日志(带记录 id 前 8 位,查日志时搜 `🔔 Notice`,
/// 不要只搜 `🔔`:无缝播放的日志也用它)。
@MainActor
final class NoticeCenter {
    static let shared = NoticeCenter()

    private static let lastSystemPostKey = "primuse.notice.lastSystemPostAt"

    private init() {}

    /// 同一件事(`NoticeDraft.coalescingKey`)上一次发系统通知的时刻,用来按 `repeatInterval` 限频。存在本机
    /// UserDefaults 里(不进设置备份):后台被系统拉起时常常是新进程,只放内存的话「一天一次」守不住。只留一天内的。
    private var lastSystemPostAt: [String: Date] {
        get { UserDefaults.standard.dictionary(forKey: Self.lastSystemPostKey) as? [String: Date] ?? [:] }
        set {
            let now = Date()
            let recent = newValue.filter { now.timeIntervalSince($0.value) < UserNotificationPolicy.repeatInterval(for: .actionRequired) }
            UserDefaults.standard.set(recent, forKey: Self.lastSystemPostKey)
        }
    }

    var soundChoice: NoticeSoundChoice {
        UserDefaults.standard.string(forKey: NoticeSoundChoice.storageKey).flatMap(NoticeSoundChoice.init(rawValue:))
            ?? NoticeSoundChoice.defaultValue
    }

    var inAppNoticesEnabled: Bool {
        UserDefaults.standard.object(forKey: NoticeInAppSetting.storageKey) as? Bool ?? NoticeInAppSetting.defaultValue
    }

    func post(_ draft: NoticeDraft) {
        let context = NoticeDeliveryPolicy.Context(
            isApplicationActive: UserNotificationService.isApplicationActive,
            completionNotificationsEnabled: UserNotificationService.shared.notifyLongTasksEnabled,
            inAppNoticesEnabled: inAppNoticesEnabled
        )
        let route = NoticeDeliveryPolicy.route(for: draft, context: context)
        let source = draft.sourceID.map(LogRedactionPolicy.digest) ?? "-"
        let store = NoticeRecordStore.shared
        switch route {
        case .skip(let reason):
            plog("🔔 Notice skipped cat=\(draft.category.rawValue) reason=\(reason.rawValue) src=\(source)")
        case .recordOnly:
            let id = store.record(draft, delivery: .recordOnly)
            log(id, draft, route: route.logName, source: source)
        case .inAppBanner:
            let id = store.record(draft, delivery: .inAppBanner)
            log(id, draft, route: route.logName, source: source)
            if let record = store.record(id: id) { NoticeRouting.shared.showBanner(for: record) }
        case .systemNotification(let isPassive):
            let now = Date()
            if let last = lastSystemPostAt[draft.coalescingKey],
               now.timeIntervalSince(last) < NoticeDeliveryPolicy.repeatInterval(for: draft) {
                let id = store.record(draft, delivery: .recordOnly)
                log(id, draft, route: "record", source: source, note: "held=repeat")
                return
            }
            // 先占上,等权限的这一会儿再来一条同样的不会再发一次。
            lastSystemPostAt[draft.coalescingKey] = now
            let sound = soundChoice
            let id = store.record(draft, delivery: .systemNotification(sound: sound, isPassive: isPassive))
            Task { @MainActor in
                let delivery = await UserNotificationService.shared.deliver(draft, recordID: id, sound: sound, isPassive: isPassive)
                switch delivery {
                case .posted(let soundLabel):
                    self.log(id, draft, route: route.logName, source: source,
                             note: "level=\(isPassive ? "passive" : "active") sound=\(soundLabel)")
                case .notAuthorized:
                    self.lastSystemPostAt[draft.coalescingKey] = nil
                    store.setDelivery(.recordOnly, for: id)
                    self.log(id, draft, route: "record", source: source, note: "held=notAuthorized")
                case .applicationBecameActive:
                    self.lastSystemPostAt[draft.coalescingKey] = nil
                    // 按「在前台」重新分一次:登录类、结果已经在屏幕上的、自动扫描遇到的都只记一条。
                    var inFront = context
                    inFront.isApplicationActive = true
                    let banner = NoticeDeliveryPolicy.route(for: draft, context: inFront) == .inAppBanner
                    store.setDelivery(banner ? .inAppBanner : .recordOnly, for: id)
                    self.log(id, draft, route: banner ? "inApp" : "record", source: source, note: "held=becameActive")
                    if banner, let record = store.record(id: id) { NoticeRouting.shared.showBanner(for: record) }
                }
            }
        }
    }

    /// 系统通知到达时 App 刚好在前台(`willPresent`):不弹横幅不响,只进通知中心,按 App 内提示处理
    /// (与 `NoticeDeliveryPolicy` 在前台时的分法一致:登录类、结果已经在屏幕上的、不响的那种都不出提示条)。
    func noticeArrivedInForeground(_ id: UUID?) {
        plog("🔔 Notice arrived in foreground id=\(id.map(NoticeRouting.shortID) ?? "-") → list only")
        guard inAppNoticesEnabled, let id, let record = NoticeRecordStore.shared.record(id: id),
              case .systemNotification(_, false) = record.delivery,
              record.category != .scanNeedsSignIn, !record.category.showsOwnResultInApp else { return }
        NoticeRouting.shared.showBanner(for: record)
    }

    private func log(_ id: UUID, _ draft: NoticeDraft, route: String, source: String, note: String = "") {
        let suffix = note.isEmpty ? "" : " \(note)"
        plog("🔔 Notice id=\(NoticeRouting.shortID(id)) cat=\(draft.category.rawValue) route=\(route) src=\(source) reason=\(draft.reason.isEmpty ? "-" : draft.reason)\(suffix)")
    }
}
