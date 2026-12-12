import Foundation
import PrimuseKit

/// 点系统通知、点 App 内提示的「查看」之后要打开哪一条记录,以及要弹出的 App 内提示。服务只写这里,
/// 场景根上的修饰器(`NoticePresentationModifier`)读它来弹详情、显示提示条:冷启动时通知回调可能比界面先到。
@MainActor
@Observable
final class NoticeRouting {
    private(set) var pendingDetail: PendingDetail?
    private(set) var pendingBanner: NoticeRecord?

    init() {}
}

extension NoticeRouting {
    static let shared = NoticeRouting()

    enum Origin: String, Sendable {
        case notification
        case banner
        case list
    }

    /// 要弹出的详情。记录已被清掉(或是升级前发的、没带记录 id 的旧通知)时 `recordID` 为 nil,改开记录列表。
    struct PendingDetail: Identifiable, Equatable {
        let id = UUID()
        let recordID: UUID?
    }

    func open(_ recordID: UUID?, from origin: Origin) {
        let exists = recordID.flatMap { NoticeRecordStore.shared.record(id: $0) } != nil
        plog("🔔 Notice opened id=\(recordID.map(Self.shortID) ?? "-") from=\(origin.rawValue) found=\(exists)")
        if let recordID, exists { NoticeRecordStore.shared.markRead(recordID) }
        pendingDetail = PendingDetail(recordID: exists ? recordID : nil)
    }

    func consumeDetail() -> PendingDetail? {
        defer { pendingDetail = nil }
        return pendingDetail
    }

    func showBanner(for record: NoticeRecord) {
        pendingBanner = record
    }

    func consumeBanner() -> NoticeRecord? {
        defer { pendingBanner = nil }
        return pendingBanner
    }

    /// 日志里记录 id 只写前 8 位。
    nonisolated static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8))
    }
}
