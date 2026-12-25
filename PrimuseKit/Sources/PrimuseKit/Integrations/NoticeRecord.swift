import Foundation

/// 一条通知(以及改成 App 内提示、只记录下来的那些)说的是哪类事。
public enum NoticeCategory: String, Codable, Sendable, CaseIterable {
    /// 扫描停下了:服务器不再接受保存的登录信息。
    case scanNeedsSignIn
    /// 扫描停下了:选中的文件夹在服务器上找不到了。
    case scanFolderMissing
    /// 扫描没有完成(别的错误)。
    case scanFailed
    /// 系统收回了后台时间,或者停在网络上试了几次都没接上:扫描暂停,要点「继续扫描」。
    case scanPaused
    case scanCompleted
    case tagReadingFinished
    case tagRereadFinished
    case scrapeMissingFinished
    case rescrapeFinished
    case iCloudStorageFull
    /// 别的设备删掉了这台设备正在用的音乐源,歌跟着没了。
    case sourceRemovedElsewhere

    public var urgency: NoticeUrgency {
        switch self {
        case .scanNeedsSignIn, .scanFolderMissing, .iCloudStorageFull, .sourceRemovedElsewhere: .needsAction
        case .scanFailed: .failed
        case .scanPaused: .paused
        case .scanCompleted, .tagReadingFinished, .tagRereadFinished, .scrapeMissingFinished, .rescrapeFinished: .completed
        }
    }

    /// 系统通知按这个分组(`threadIdentifier`)。
    public var threadIdentifier: String {
        switch self {
        case .scanNeedsSignIn, .scanFolderMissing, .scanFailed, .scanPaused, .scanCompleted: "primuse.notice.scan"
        case .tagReadingFinished, .tagRereadFinished: "primuse.notice.tags"
        case .scrapeMissingFinished, .rescrapeFinished: "primuse.notice.scrape"
        case .iCloudStorageFull, .sourceRemovedElsewhere: "primuse.notice.icloud"
        }
    }

    /// 不论谁发起的都要告诉用户(现在只有 iCloud 空间已满:同步一直卡在这里,只有用户能腾出空间)。
    public var alertsWhoeverStarted: Bool { self == .iCloudStorageFull }

    /// App 在前台时自己就把结果摆出来了(批量刮削的结果提示条、重新读取标签的页面结果),不再叠一条 App 内提示。
    public var showsOwnResultInApp: Bool {
        self == .tagRereadFinished || self == .scrapeMissingFinished || self == .rescrapeFinished
    }

    /// 列表与提示条上的图标(SF Symbol 名)。
    public var symbolName: String {
        switch self {
        case .scanNeedsSignIn: "person.crop.circle.badge.exclamationmark"
        case .scanFolderMissing: "folder.badge.questionmark"
        case .scanFailed: "exclamationmark.triangle"
        case .scanPaused: "pause.circle"
        case .scanCompleted: "checkmark.circle"
        case .tagReadingFinished, .tagRereadFinished: "tag"
        case .scrapeMissingFinished, .rescrapeFinished: "wand.and.stars"
        case .iCloudStorageFull: "icloud.slash"
        case .sourceRemovedElsewhere: "externaldrive.badge.xmark"
        }
    }
}

public enum NoticeUrgency: String, Codable, Sendable {
    /// 只有用户能解决的问题。
    case needsAction
    /// 这一次没做成,下次再试可能就好了。
    case failed
    /// 停下了,等用户点继续。
    case paused
    /// 用户开始的长任务做完了。
    case completed
}

/// 提示音:自己合成的(默认)、系统默认,或者不响。
public enum NoticeSoundChoice: String, Codable, Sendable, CaseIterable {
    case primuse
    case system
    case silent

    public static let storageKey = "primuse.notice.sound"
    public static let defaultValue: NoticeSoundChoice = .primuse
    /// 包里那段提示音的文件名(`UNNotificationSound(named:)` 要带扩展名)。
    public static let primuseSoundFileName = "PrimuseNotice.wav"
}

/// 「App 内提示」开关:App 在前台时不发系统通知,改在底部显示一条可点、会自动收起的提示。
public enum NoticeInAppSetting {
    public static let storageKey = "primuse.notice.inApp"
    public static let defaultValue = true
}

/// 记录详情里可以点的操作。
public enum NoticeAction: Codable, Hashable, Sendable {
    case openSource(sourceID: String)
    case resumeScan(sourceID: String)
    case rescan(sourceID: String)
    case signIn(sourceID: String)
    /// 存储管理页(标签读取的进度和重试在那里)。
    case openStorageSettings
    case openCloudSettings
    /// 从「最近删除」恢复音乐源,然后重新扫描。
    case restoreSource(sourceID: String)
}

/// 这一条最后是怎么送到用户面前的。
public enum NoticeDelivery: Codable, Hashable, Sendable {
    /// 发了系统通知;`isPassive` 为真时不响、不亮屏,只进通知中心。
    case systemNotification(sound: NoticeSoundChoice, isPassive: Bool)
    /// App 在前台,改成了 App 内提示。
    case inAppBanner
    /// 只记了下来,没有提醒。
    case recordOnly
}

/// 要发的一条:文字都已按当时的语言写好。
public struct NoticeDraft: Sendable, Equatable {
    public var category: NoticeCategory
    /// 同一类里再细分的原因(例如「哪种错误」),参与合并与重复抑制,不显示。
    public var reason: String
    public var sourceID: String?
    public var title: String
    public var subtitle: String
    public var body: String
    public var whatHappened: String
    public var why: String
    public var whatNext: String
    public var actions: [NoticeAction]
    public var isUserInitiated: Bool
    /// 完成类的项数(少于几项的不算长任务)。
    public var itemCount: Int?

    public init(
        category: NoticeCategory, reason: String = "", sourceID: String? = nil,
        title: String, subtitle: String, body: String,
        whatHappened: String = "", why: String = "", whatNext: String = "",
        actions: [NoticeAction] = [], isUserInitiated: Bool, itemCount: Int? = nil
    ) {
        self.category = category
        self.reason = reason
        self.sourceID = sourceID
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.whatHappened = whatHappened
        self.why = why
        self.whatNext = whatNext
        self.actions = actions
        self.isUserInitiated = isUserInitiated
        self.itemCount = itemCount
    }

    /// 同一类、同一个源、同一种原因算「同一件事」:记录合并、系统通知按它替换和限频。
    public var coalescingKey: String {
        [category.rawValue, sourceID ?? "-", reason].joined(separator: "|")
    }
}

/// 应用内通知记录的一条。
public struct NoticeRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let category: NoticeCategory
    public let coalescingKey: String
    public var createdAt: Date
    public var updatedAt: Date
    /// 合并进来的次数(第一次是 1)。
    public var occurrences: Int
    public var title: String
    public var subtitle: String
    public var body: String
    public var whatHappened: String
    public var why: String
    public var whatNext: String
    public var sourceID: String?
    public var actions: [NoticeAction]
    public var delivery: NoticeDelivery
    public var isRead: Bool

    public init(id: UUID = UUID(), draft: NoticeDraft, delivery: NoticeDelivery, at date: Date) {
        self.id = id
        self.category = draft.category
        self.coalescingKey = draft.coalescingKey
        self.createdAt = date
        self.updatedAt = date
        self.occurrences = 1
        self.title = draft.title
        self.subtitle = draft.subtitle
        self.body = draft.body
        self.whatHappened = draft.whatHappened
        self.why = draft.why
        self.whatNext = draft.whatNext
        self.sourceID = draft.sourceID
        self.actions = draft.actions
        self.delivery = delivery
        self.isRead = false
    }
}
