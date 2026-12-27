import Foundation

/// Bounded LRU cache with optional per-entry expiration.
///
/// Value type designed to be owned directly by an actor (such as a cloud drive
/// connector) without additional locking overhead. Expired entries are dropped
/// lazily on read and evicted ahead of live entries when space is needed.
public struct BoundedExpiringCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Node: Sendable {
        var value: Value
        var expiresAt: Date?
        var prev: Key?
        var next: Key?

        func isExpired(at now: Date) -> Bool {
            guard let expiresAt else { return false }
            return BoundedExpiringCache.isOver(expiresAt, at: now)
        }
    }

    public let capacity: Int
    private var nodes: [Key: Node] = [:]
    private var head: Key?
    private var tail: Key?

    public init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    public var count: Int { nodes.count }
    public var isEmpty: Bool { nodes.isEmpty }
    public var keys: [Key] { Array(nodes.keys) }

    /// Returns a live value and promotes its entry to most-recently-used.
    /// Expired entries are removed and return `nil`.
    public mutating func value(forKey key: Key, now: Date = Date()) -> Value? {
        guard let node = nodes[key] else { return nil }
        if node.isExpired(at: now) {
            removeValue(forKey: key)
            return nil
        }
        moveToHead(key)
        return node.value
    }

    /// Reads a live value without modifying LRU order or mutating storage.
    public func peek(forKey key: Key, now: Date = Date()) -> Value? {
        guard let node = nodes[key], !node.isExpired(at: now) else { return nil }
        return node.value
    }

    /// Inserts or replaces an entry with an explicit expiration timestamp (`nil` = no TTL).
    public mutating func insert(
        _ value: Value,
        forKey key: Key,
        expiresAt: Date?,
        now: Date = Date()
    ) {
        guard capacity > 0 else { return }
        if let expiresAt, Self.isOver(expiresAt, at: now) {
            removeValue(forKey: key)
            return
        }
        if var existing = nodes[key] {
            existing.value = value
            existing.expiresAt = expiresAt
            nodes[key] = existing
            moveToHead(key)
            return
        }
        if nodes.count >= capacity {
            // Prefer reclaiming expired entries before evicting live ones when small.
            if capacity <= 512 {
                pruneExpired(now: now)
            }
            while nodes.count >= capacity {
                guard let victim = tail else { break }
                removeValue(forKey: victim)
            }
        }
        nodes[key] = Node(value: value, expiresAt: expiresAt, prev: nil, next: nil)
        linkAtHead(key)
    }

    /// Convenience overload computing `expiresAt = now.addingTimeInterval(ttl)`.
    public mutating func insert(
        _ value: Value,
        forKey key: Key,
        ttl: TimeInterval,
        now: Date = Date()
    ) {
        insert(value, forKey: key, expiresAt: now.addingTimeInterval(ttl), now: now)
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let removed = nodes[key] else { return nil }
        unlink(key)
        nodes.removeValue(forKey: key)
        return removed.value
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        nodes.removeAll(keepingCapacity: keepingCapacity)
        head = nil
        tail = nil
    }

    /// Drops all entries whose `expiresAt` is at or before `now`.
    public mutating func pruneExpired(now: Date = Date()) {
        let expired = nodes.compactMap { key, node in
            node.isExpired(at: now) ? key : nil
        }
        for key in expired {
            removeValue(forKey: key)
        }
    }

    /// Returns all unexpired entries ordered from most-recently-used to least-recently-used.
    public func liveEntries(now: Date = Date()) -> [(key: Key, value: Value, expiresAt: Date?)] {
        var result: [(key: Key, value: Value, expiresAt: Date?)] = []
        result.reserveCapacity(nodes.count)
        var cursor = head
        while let key = cursor, let node = nodes[key] {
            if !node.isExpired(at: now) {
                result.append((key, node.value, node.expiresAt))
            }
            cursor = node.next
        }
        return result
    }

    /// 到点那一刻就算过期。比秒数而不是直接比 `Date`:有的系统测试版里没有 `Date` 的 `<=`、`>=`,一用到就闪退。
    private static func isOver(_ expiresAt: Date, at now: Date) -> Bool {
        expiresAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate
    }

    // MARK: - Doubly-linked LRU list

    private mutating func linkAtHead(_ key: Key) {
        let previousHead = head
        nodes[key]?.prev = nil
        nodes[key]?.next = previousHead
        if let previousHead {
            nodes[previousHead]?.prev = key
        } else {
            tail = key
        }
        head = key
    }

    private mutating func unlink(_ key: Key) {
        guard let node = nodes[key] else { return }
        if let prev = node.prev {
            nodes[prev]?.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            nodes[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
        nodes[key]?.prev = nil
        nodes[key]?.next = nil
    }

    private mutating func moveToHead(_ key: Key) {
        guard head != key else { return }
        unlink(key)
        linkAtHead(key)
    }
}

/// Coalesces concurrent async operations sharing the same key so only one
/// underlying network/IO request executes at a time.
///
/// Cancellation semantics:
/// - Cancelling one waiter wakes that waiter immediately with `CancellationError`
///   without aborting other waiters awaiting the same key.
/// - Cancelling the *last* remaining waiter cancels the shared underlying task.
public actor InFlightTaskCoalescer<Key: Hashable & Sendable, Value: Sendable> {
    private final class WaiterBox: @unchecked Sendable {
        enum State {
            case pending
            case attached(slotID: UUID, continuation: CheckedContinuation<Value, Error>)
            case cancelled
            case resumed
        }

        let id = UUID()
        private let lock = NSLock()
        private var state: State = .pending

        func tryCancelSynchronously() -> (slotID: UUID?, continuation: CheckedContinuation<Value, Error>?) {
            lock.lock()
            defer { lock.unlock() }
            switch state {
            case .pending:
                state = .cancelled
                return (nil, nil)
            case .attached(let slotID, let continuation):
                state = .resumed
                return (slotID, continuation)
            case .cancelled, .resumed:
                return (nil, nil)
            }
        }

        func tryAttach(slotID: UUID, continuation: CheckedContinuation<Value, Error>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            switch state {
            case .pending:
                state = .attached(slotID: slotID, continuation: continuation)
                return true
            case .cancelled:
                state = .resumed
                return false
            case .attached, .resumed:
                return false
            }
        }

        func takeContinuationForCompletion() -> CheckedContinuation<Value, Error>? {
            lock.lock()
            defer { lock.unlock() }
            guard case .attached(_, let continuation) = state else { return nil }
            state = .resumed
            return continuation
        }
    }

    private struct Slot {
        let id = UUID()
        var task: Task<Void, Never>?
        var waiters: [UUID: WaiterBox] = [:]
    }

    private var slots: [Key: Slot] = [:]
    /// Slots removed from `slots` by `invalidate(forKey:)` / `invalidateAll()` while
    /// earlier waiters are still attached, so their continuations always resume and
    /// late cancellations still propagate to the detached task.
    private var detachedSlots: [UUID: Slot] = [:]

    public init() {}

    public var inFlightCount: Int { slots.count + detachedSlots.count }

    /// Runs `operation` for `key`, or joins an already in-flight execution for `key`.
    public func run(
        forKey key: Key,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let box = WaiterBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task {
                    self.attach(
                        box: box,
                        key: key,
                        continuation: continuation,
                        operation: operation
                    )
                }
            }
        } onCancel: {
            let outcome = box.tryCancelSynchronously()
            if let continuation = outcome.continuation {
                continuation.resume(throwing: CancellationError())
            }
            if let slotID = outcome.slotID {
                Task {
                    await self.detachCancelledWaiter(key: key, slotID: slotID, waiterID: box.id)
                }
            }
        }
    }

    /// Detaches any in-flight slot for `key` so subsequent callers start a fresh
    /// operation instead of joining a pre-invalidation fetch. Existing waiters stay
    /// tracked in `detachedSlots` until their operation finishes or they cancel.
    public func invalidate(forKey key: Key) {
        guard let removed = slots.removeValue(forKey: key) else { return }
        if removed.waiters.isEmpty {
            removed.task?.cancel()
        } else {
            detachedSlots[removed.id] = removed
        }
    }

    public func invalidateAll() {
        let existing = slots
        slots.removeAll()
        for slot in existing.values {
            if slot.waiters.isEmpty {
                slot.task?.cancel()
            } else {
                detachedSlots[slot.id] = slot
            }
        }
    }

    private func attach(
        box: WaiterBox,
        key: Key,
        continuation: CheckedContinuation<Value, Error>,
        operation: @escaping @Sendable () async throws -> Value
    ) {
        var isNewSlot = false
        var slot: Slot
        if let existing = slots[key] {
            slot = existing
        } else {
            slot = Slot()
            isNewSlot = true
        }

        guard box.tryAttach(slotID: slot.id, continuation: continuation) else {
            continuation.resume(throwing: CancellationError())
            return
        }

        slot.waiters[box.id] = box
        if isNewSlot {
            let slotID = slot.id
            slot.task = Task { [weak self] in
                let result: Result<Value, Error>
                do {
                    result = .success(try await operation())
                } catch {
                    result = .failure(error)
                }
                await self?.complete(key: key, slotID: slotID, result: result)
            }
        }
        slots[key] = slot
    }

    private func detachCancelledWaiter(key: Key, slotID: UUID, waiterID: UUID) {
        if var slot = slots[key], slot.id == slotID {
            slot.waiters.removeValue(forKey: waiterID)
            if slot.waiters.isEmpty {
                slots.removeValue(forKey: key)
                slot.task?.cancel()
            } else {
                slots[key] = slot
            }
            return
        }
        if var detached = detachedSlots[slotID] {
            detached.waiters.removeValue(forKey: waiterID)
            if detached.waiters.isEmpty {
                detachedSlots.removeValue(forKey: slotID)
                detached.task?.cancel()
            } else {
                detachedSlots[slotID] = detached
            }
        }
    }

    private func complete(key: Key, slotID: UUID, result: Result<Value, Error>) {
        let finishedSlot: Slot?
        if let active = slots[key], active.id == slotID {
            slots.removeValue(forKey: key)
            finishedSlot = active
        } else {
            finishedSlot = detachedSlots.removeValue(forKey: slotID)
        }
        guard let slot = finishedSlot else { return }
        for box in slot.waiters.values {
            if let continuation = box.takeContinuationForCompletion() {
                continuation.resume(with: result)
            }
        }
    }
}
