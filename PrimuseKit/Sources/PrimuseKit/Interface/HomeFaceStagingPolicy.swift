import Foundation

/// 首页顶部换了一面（全部、音乐、电台……）、那一面整块重建时，哪些区块当场建、其余按什么顺序补建。
///
/// 一面里十来块区块一次全建，SwiftUI 建图要两三百毫秒，正好压在换场动画上。所以首帧只建屏幕上会露出来的、
/// 以及它上面的区块，屏幕下方的先放同高度的空白，换场停稳后从近到远补建，滚到跟前时当场建。
///
/// 依据是上次显示这一面时量到的各区块位置（滚动内容里的上沿，单位点）：
/// - 没量过的区块（第一次进这一面、画布宽度变了、新打开的区块）当场建，和以前一样；
/// - 上沿在视口下沿之上的当场建。视口上方的也当场建：补建时高度若有出入，只会挪动视口以下的内容，看着的那屏不跳；
/// - 上沿在视口下沿或更下面的先占位，按上沿从上到下补建。
public enum HomeFaceStagingPolicy {
    public struct Plan: Equatable, Sendable {
        /// 先占位、之后补建的区块下标，按补建先后排。不在里面的都当场建。
        public var deferred: [Int]

        public init(deferred: [Int]) {
            self.deferred = deferred
        }

        public static let buildsEverything = Plan(deferred: [])
    }

    /// 滚到占位跟前多远时当场建它，按视口高度的比例。换场还没停稳时只在真露出来时建，免得挤进换场动画。
    public static let approachFraction = 0.5

    /// - Parameters:
    ///   - tops: 每块上次量到的上沿（滚动内容坐标），nil 是没量过或这一块不许占位。
    ///   - viewportBottom: 这一面恢复到的滚动位置加视口高度，即首屏的下沿。
    public static func plan(tops: [Double?], viewportBottom: Double) -> Plan {
        guard viewportBottom.isFinite else { return .buildsEverything }
        let deferred = tops.enumerated()
            .compactMap { index, top -> (index: Int, top: Double)? in
                guard let top, top.isFinite, top >= viewportBottom else { return nil }
                return (index, top)
            }
            .sorted { $0.top != $1.top ? $0.top < $1.top : $0.index < $1.index }
            .map(\.index)
        return Plan(deferred: deferred)
    }

    /// 一块占位离视口下沿还有 `distanceBelowViewport` 点（负数是已经露出来了）时，要不要当场建它。
    public static func buildsOnApproach(
        distanceBelowViewport: Double,
        viewportHeight: Double,
        isPastTransition: Bool
    ) -> Bool {
        guard distanceBelowViewport.isFinite else { return false }
        if distanceBelowViewport <= 0 { return true }
        guard isPastTransition, viewportHeight.isFinite, viewportHeight > 0 else { return false }
        return distanceBelowViewport <= viewportHeight * approachFraction
    }
}
