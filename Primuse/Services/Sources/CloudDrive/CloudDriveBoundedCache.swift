import Foundation

/// 固定上限的轻量键值缓存，按写入顺序环形淘汰旧条目，避免云盘辅助索引随大曲库无限增长。
struct CloudDriveBoundedCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    let capacity: Int
    private var storage: [Key: Value] = [:]
    private var slots: [Key] = []
    private var nextSlot = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { storage.count }

    subscript(key: Key) -> Value? {
        get { storage[key] }
        set {
            guard let newValue else {
                removeValue(forKey: key)
                return
            }
            if storage[key] == nil {
                if slots.count < capacity {
                    slots.append(key)
                } else {
                    let evicted = slots[nextSlot]
                    storage.removeValue(forKey: evicted)
                    slots[nextSlot] = key
                    nextSlot = (nextSlot + 1) % capacity
                }
            }
            storage[key] = newValue
        }
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        guard let removed = storage.removeValue(forKey: key) else { return nil }
        slots.removeAll { $0 == key }
        if slots.isEmpty {
            nextSlot = 0
        } else if nextSlot >= slots.count {
            nextSlot = 0
        }
        return removed
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        storage.removeAll(keepingCapacity: keepingCapacity)
        slots.removeAll(keepingCapacity: keepingCapacity)
        nextSlot = 0
    }
}
