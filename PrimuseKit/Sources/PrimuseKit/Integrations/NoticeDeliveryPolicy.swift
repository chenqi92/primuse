import Foundation

/// 一条通知怎么送到用户面前:系统通知(响或不响)、App 内提示、只记录,还是不记。
///
/// 规矩(2026-09-25 定、12-12 整改):系统通知只给用户要的、在 App 外会错过的事。要用户处理的问题
/// (登录失效、文件夹没了、iCloud 满了)和用户自己打开了提醒的完成才响;自动扫描遇到要处理的问题只静静
/// 进通知中心(passive,每源每类一天一次);会自己续上的中断不是失败,只写日志,不到这里来。App 在前台时
/// 一律不发系统通知,改成 App 内提示(可关)。每条到这里的都写进通知记录,除了完成类里本来就不该提醒的。
public enum NoticeDeliveryPolicy {
    public struct Context: Sendable, Equatable {
        public var isApplicationActive: Bool
        public var completionNotificationsEnabled: Bool
        public var inAppNoticesEnabled: Bool

        public init(isApplicationActive: Bool, completionNotificationsEnabled: Bool, inAppNoticesEnabled: Bool) {
            self.isApplicationActive = isApplicationActive
            self.completionNotificationsEnabled = completionNotificationsEnabled
            self.inAppNoticesEnabled = inAppNoticesEnabled
        }
    }

    public enum Route: Sendable, Equatable {
        /// `isPassive`:不响、不亮屏,只进通知中心。
        case systemNotification(isPassive: Bool)
        case inAppBanner
        case recordOnly
        /// 不提醒也不记(完成类里开关关着、不是用户发起的、太少的)。
        case skip(UserNotificationPolicy.SkipReason)

        /// 日志里的写法。
        public var logName: String {
            switch self {
            case .systemNotification(let isPassive): isPassive ? "system(passive)" : "system"
            case .inAppBanner: "inApp"
            case .recordOnly: "record"
            case .skip(let reason): "skip:\(reason.rawValue)"
            }
        }
    }

    public static func route(for draft: NoticeDraft, context: Context) -> Route {
        if UserNotificationPolicy.isBlank(draft.title) || UserNotificationPolicy.isBlank(draft.body) {
            return .skip(.blankContent)
        }
        let banner: Route = context.inAppNoticesEnabled ? .inAppBanner : .recordOnly
        switch draft.category.urgency {
        case .completed:
            let decision = UserNotificationPolicy.decision(
                kind: .completion, title: draft.title, body: draft.body, isApplicationActive: false,
                isUserInitiated: draft.isUserInitiated,
                completionNotificationsEnabled: context.completionNotificationsEnabled, itemCount: draft.itemCount
            )
            if case .skip(let reason) = decision { return .skip(reason) }
            // 开关是用户自己打开的:开了就该听得见。前台时结果已经在屏幕上的,只记一条。
            guard context.isApplicationActive else { return .systemNotification(isPassive: false) }
            return draft.category.showsOwnResultInApp ? .recordOnly : banner
        case .needsAction:
            // 不响:多半是用户自己刚在另一台设备上删的。但歌一下子全没了,在前台时一定要当场说明。
            if draft.category == .sourceRemovedElsewhere {
                return context.isApplicationActive ? banner : .systemNotification(isPassive: true)
            }
            if draft.isUserInitiated || draft.category.alertsWhoeverStarted {
                guard context.isApplicationActive else { return .systemNotification(isPassive: false) }
                // 登录失效在前台时已经有登录弹窗,不再叠一条提示。
                return draft.category == .scanNeedsSignIn ? .recordOnly : banner
            }
            // 自动扫描遇到的:进通知中心但不响,回来时看得见。
            return context.isApplicationActive ? .recordOnly : .systemNotification(isPassive: true)
        case .failed:
            guard draft.isUserInitiated, context.isApplicationActive else { return .recordOnly }
            return banner
        case .paused:
            return .recordOnly
        }
    }

    /// 同一件事(`NoticeDraft.coalescingKey`)发过系统通知之后多久不再发:要处理的问题一天一次,
    /// 完成与失败 5 分钟。
    public static func repeatInterval(for draft: NoticeDraft) -> TimeInterval {
        // 删了、恢复、又删了是几件事,不按「每天一次」合并。
        if draft.category == .sourceRemovedElsewhere { return UserNotificationPolicy.repeatInterval(for: .failure) }
        return switch draft.category.urgency {
        case .needsAction: UserNotificationPolicy.repeatInterval(for: .actionRequired)
        case .completed: UserNotificationPolicy.repeatInterval(for: .completion)
        case .failed, .paused: UserNotificationPolicy.repeatInterval(for: .failure)
        }
    }
}
