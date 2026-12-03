import Foundation
import Observation
import PrimuseKit

/// 界面上「这个地址上的不是之前那台服务器」的提示：手机、Mac、电视共用。
/// 记录在 `ServerIdentityPinStore`（本机），这里只把它变成界面能观察的状态。
/// 条数与源的个数同阶（每个源至多 `ServerIdentityPinPolicy.maximumNoticesPerSource` 条）。
@MainActor
@Observable
final class ServerIdentityNoticeBoard {
    private(set) var noticesBySourceID: [String: [ServerIdentityNotice]] = [:]
    @ObservationIgnored private var changeObserver: NSObjectProtocol?

    init(store: ServerIdentityPinStore = .shared, notificationCenter: NotificationCenter = .default) {
        noticesBySourceID = Self.grouped(store.allVisibleNotices())
        changeObserver = notificationCenter.addObserver(
            forName: ServerIdentityPinStore.didChangeNotification,
            object: store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noticesBySourceID = Self.grouped(store.allVisibleNotices())
            }
        }
    }
}

extension ServerIdentityNoticeBoard {
    static let shared = ServerIdentityNoticeBoard()

    /// 这个源还要提示的记录，最近的在前。
    func notices(for sourceID: String) -> [ServerIdentityNotice] {
        noticesBySourceID[sourceID] ?? []
    }

    /// 「信任这台服务器」：改钉成这次读到的身份，并让这个源的线路记忆从头来，
    /// 被冷却的私网线路下一次请求就重新试。
    func trust(_ notice: ServerIdentityNotice) {
        drop(notice)
        Task {
            await ServerIdentityGate.shared.trust(notice)
            await SourceConnectionRuntime.shared.invalidate(sourceID: notice.sourceID)
        }
    }

    /// 「保持不连接」：不再提示，照旧不连。
    func keepNotConnecting(_ notice: ServerIdentityNotice) {
        drop(notice)
        Task { await ServerIdentityGate.shared.keepNotConnecting(notice) }
    }

    /// 先在界面上收起，存储写完后的通知会再对一遍。
    private func drop(_ notice: ServerIdentityNotice) {
        noticesBySourceID[notice.sourceID]?.removeAll { $0.id == notice.id }
    }

    private static func grouped(_ notices: [ServerIdentityNotice]) -> [String: [ServerIdentityNotice]] {
        Dictionary(grouping: notices, by: \.sourceID)
    }
}
