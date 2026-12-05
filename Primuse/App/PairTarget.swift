import Foundation
import PrimuseKit

/// `primuse://pair` 扫码端点的 Identifiable 包装,供 `.sheet(item:)` 驱动「直传到 Apple TV」。
struct PairTarget: Identifiable {
    let id = UUID()
    let link: LANPairLink
}
