import Foundation
import PrimuseKit

/// 「收藏」小组件点开 App 的链接。这个小组件只上 iPhone / iPad，别的平台不认。
@MainActor
enum PinnedWidgetLinkHandler {
    static func handle(_ url: URL) -> Bool {
        #if os(iOS)
        guard let target = PinnedWidgetLink.target(from: url) else { return false }
        Task { await SystemActivityRouter.shared.openPinnedWidgetTarget(target) }
        return true
        #else
        return false
        #endif
    }
}
