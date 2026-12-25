import Foundation

/// iPhone Duo 开着首页开合时，页面停在哪。
///
/// 外屏是一栏，内屏并成两栏、封面网格多排几列，整页短了一半多。滚动位置按点数留着的话，展开后露出来的就不是
/// 刚才那一块了。所以开合前先认下最上面露着的是哪一块、看到了它的哪里，换完排法再把那里放回来。
public enum HomeFoldPlacePolicy {
    /// 一块在滚动内容里的位置。
    public struct Slot: Equatable, Sendable {
        public var id: String
        public var minX: Double
        public var minY: Double
        public var height: Double

        public init(id: String, minX: Double, minY: Double, height: Double) {
            self.id = id
            self.minX = minX
            self.minY = minY
            self.height = height
        }

        public var maxY: Double { minY + height }
    }

    /// 停在哪：哪一块，视口上沿在它顶边下面多少点（还没滚到它的顶边时是负数），以及认下的那一刻它有多高。
    public struct Place: Equatable, Sendable {
        public var id: String
        public var offset: Double
        public var height: Double

        public init(id: String, offset: Double, height: Double) {
            self.id = id
            self.offset = offset
            self.height = height
        }

        /// 视口上沿在这一块的几分之几处，0 是顶边。
        public var fraction: Double { height > 0 ? min(1, offset / height) : 0 }
    }

    /// 视口上沿下面还剩这么多的块才算「正在看」；只剩一条边的不算，看的是它下面那一块。
    static let minimumVisibleHeight: Double = 80
    static let minimumVisibleFraction: Double = 0.35

    /// 视口上沿在 `scrollY` 时停在哪一块。整页还在顶上、或者一块都没量到时返回 nil：换完排法照样停在顶上。
    /// 并排的两块取前面那一栏的。
    public static func place(scrollY: Double, slots: [Slot]) -> Place? {
        guard scrollY.isFinite, scrollY > 0 else { return nil }
        let shown = slots
            .filter { $0.height > 0 && $0.minY.isFinite && $0.height.isFinite }
            .sorted { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
        // 第一块的顶边还在视口里：看的是它上面的顶部封面、筛选胶囊。
        guard let first = shown.first, scrollY > first.minY else { return nil }
        let slot = shown.first {
            $0.maxY - scrollY > min(minimumVisibleHeight, $0.height * minimumVisibleFraction)
        } ?? shown[shown.count - 1]
        return Place(id: slot.id, offset: scrollY - slot.minY, height: slot.height)
    }

    /// 换完排法以后该滚到哪儿。
    ///
    /// 这一块和认下时一样高（开了又合上，或者它在两块屏幕上排得一样）：照点数回到原来那一点，一点不差。高度变了的，
    /// 一屏放得下就从它的顶边看起，更高的回到原来看到的几分之几处；开合前它的顶边还没到视口上沿的，也从顶边看起。
    public static func scrollY(for place: Place, slots: [Slot], viewportHeight: Double) -> Double? {
        guard let slot = slots.first(where: { $0.id == place.id }), slot.height > 0, slot.minY.isFinite else { return nil }
        if abs(slot.height - place.height) < 1 { return max(0, slot.minY + place.offset) }
        guard viewportHeight > 0, slot.height > viewportHeight, place.fraction > 0 else { return max(0, slot.minY) }
        return max(0, min(slot.minY + place.fraction * slot.height, slot.maxY - viewportHeight / 2))
    }
}
