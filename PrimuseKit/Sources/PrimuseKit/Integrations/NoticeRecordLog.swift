import Foundation

/// 应用内通知记录:发过的系统通知、改成 App 内提示的和只记录下来的都在这里,最新的在前。
///
/// 只留在本机(不进 iCloud、不进设置备份),有条数与时间上限。同一件事(类别 + 源 + 原因,见
/// `NoticeDraft.coalescingKey`)几小时内反复发生只合成一条、记次数,免得被一次次自动重试刷满。
public struct NoticeRecordLog: Codable, Equatable, Sendable {
    public static let maximumRecords = 200
    public static let maximumAge: TimeInterval = 60 * 24 * 3600
    public static let coalescingWindow: TimeInterval = 6 * 3600

    public private(set) var records: [NoticeRecord]

    public init(records: [NoticeRecord] = []) {
        self.records = records
    }

    public var unreadCount: Int { records.reduce(0) { $0 + ($1.isRead ? 0 : 1) } }

    public func record(id: UUID) -> NoticeRecord? {
        records.first { $0.id == id }
    }

    /// 记一条,返回它的 id。与窗口内同一件事的那条合并:文字与送达方式换成这一次的、次数加一、挪到最前、
    /// 重新算未读;id 不变,通知中心里那条点进来仍找得到。
    @discardableResult
    public mutating func record(_ draft: NoticeDraft, delivery: NoticeDelivery, at date: Date, newID: UUID = UUID()) -> UUID {
        trim(now: date)
        if let index = records.firstIndex(where: {
            $0.coalescingKey == draft.coalescingKey && date.timeIntervalSince($0.updatedAt) < Self.coalescingWindow
        }) {
            var merged = records.remove(at: index)
            merged.updatedAt = date
            merged.occurrences += 1
            merged.title = draft.title
            merged.subtitle = draft.subtitle
            merged.body = draft.body
            merged.whatHappened = draft.whatHappened
            merged.why = draft.why
            merged.whatNext = draft.whatNext
            merged.actions = draft.actions
            merged.delivery = Self.louder(merged.delivery, delivery)
            merged.isRead = false
            records.insert(merged, at: 0)
            return merged.id
        }
        let record = NoticeRecord(id: newID, draft: draft, delivery: delivery, at: date)
        records.insert(record, at: 0)
        if records.count > Self.maximumRecords { records.removeLast(records.count - Self.maximumRecords) }
        return record.id
    }

    /// 发系统通知时用户没给权限等:把这一条的送达方式改回实际发生的样子。
    public mutating func setDelivery(_ delivery: NoticeDelivery, for id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].delivery = delivery
    }

    public mutating func markRead(_ id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }), !records[index].isRead else { return }
        records[index].isRead = true
    }

    public mutating func markAllRead() {
        for index in records.indices where !records[index].isRead { records[index].isRead = true }
    }

    public mutating func remove(_ id: UUID) {
        records.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        records.removeAll()
    }

    /// 去掉超过保留期的,再按条数截。
    public mutating func trim(now: Date) {
        records.removeAll { now.timeIntervalSince($0.updatedAt) > Self.maximumAge }
        if records.count > Self.maximumRecords { records.removeLast(records.count - Self.maximumRecords) }
    }

    /// 合并时留下更醒目的那种送达方式:这段时间里只要响过一次,记录上就写响过。
    static func louder(_ old: NoticeDelivery, _ new: NoticeDelivery) -> NoticeDelivery {
        rank(new) >= rank(old) ? new : old
    }

    private static func rank(_ delivery: NoticeDelivery) -> Int {
        switch delivery {
        case .recordOnly: 0
        case .inAppBanner: 1
        case .systemNotification(_, let isPassive): isPassive ? 2 : 3
        }
    }
}
