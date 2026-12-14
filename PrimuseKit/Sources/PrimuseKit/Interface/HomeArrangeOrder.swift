import Foundation

/// 首页「调整顺序」面板:只在显示中的区块之间排先后。
///
/// 隐藏的区块不出现在面板里,它们在完整顺序里占的位置原样留着;显示中的区块按新的先后依次填回
/// 自己原来占的那些位置。这样隐藏的块重新打开时还在原来的地方,不会被挤到最前或最后。
public enum HomeArrangeOrderPolicy {
    /// 显示中的区块按 `visibleOrder` 重排。`visibleOrder` 必须正好是 `order` 里显示中的那些区块(换了先后),
    /// 否则原样返回 `order`(面板打开期间顺序被别处改过时,宁可这一下不生效,也不丢区块)。
    public static func reorderingVisible<ID: Hashable>(
        _ order: [ID],
        visibleOrder: [ID],
        isVisible: (ID) -> Bool
    ) -> [ID] {
        let slots = order.indices.filter { isVisible(order[$0]) }
        guard slots.count == visibleOrder.count,
              Set(slots.map { order[$0] }) == Set(visibleOrder),
              Set(visibleOrder).count == visibleOrder.count else {
            return order
        }
        var result = order
        for (slot, id) in zip(slots, visibleOrder) {
            result[slot] = id
        }
        return result
    }

    /// 显示中的区块里,把 `source` 那几行挪到 `destination` 之前(与列表拖动排序的下标约定一致)。
    public static func movingVisible<ID: Hashable>(
        _ order: [ID],
        fromOffsets source: IndexSet,
        toOffset destination: Int,
        isVisible: (ID) -> Bool
    ) -> [ID] {
        let visible = order.filter(isVisible)
        let moved = moving(visible, fromOffsets: source, toOffset: destination)
        return reorderingVisible(order, visibleOrder: moved, isVisible: isVisible)
    }

    /// 把 `id` 挪到显示中的区块里的第 `position` 位(从 0 数,超出范围就放到头或尾)。
    public static func placingVisible<ID: Hashable>(
        _ order: [ID],
        id: ID,
        atVisiblePosition position: Int,
        isVisible: (ID) -> Bool
    ) -> [ID] {
        var visible = order.filter(isVisible)
        guard let from = visible.firstIndex(of: id) else { return order }
        visible.remove(at: from)
        visible.insert(id, at: min(max(position, 0), visible.count))
        return reorderingVisible(order, visibleOrder: visible, isVisible: isVisible)
    }

    /// 列表拖动排序的通用挪法:`destination` 是挪之前的下标空间里「插到谁前面」。
    public static func moving<Element>(_ items: [Element], fromOffsets source: IndexSet, toOffset destination: Int) -> [Element] {
        let valid = source.filter { items.indices.contains($0) }
        guard !valid.isEmpty else { return items }
        let picked = valid.map { items[$0] }
        var remaining: [Element] = []
        remaining.reserveCapacity(items.count)
        for (index, item) in items.enumerated() where !valid.contains(index) {
            remaining.append(item)
        }
        let clampedDestination = min(max(destination, 0), items.count)
        let insertion = clampedDestination - valid.filter { $0 < clampedDestination }.count
        remaining.insert(contentsOf: picked, at: min(max(insertion, 0), remaining.count))
        return remaining
    }
}
