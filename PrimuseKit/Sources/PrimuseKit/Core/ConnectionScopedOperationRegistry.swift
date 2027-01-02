import Foundation

/// Owns cancellable operations for exactly one connection generation.
/// Closing a generation forms a latch: registrations that race or arrive
/// afterward are cancelled immediately, while a stale close cannot affect a
/// newer connection.
public final class ConnectionScopedOperationRegistry: @unchecked Sendable {
    public struct Generation: Hashable, Sendable {
        fileprivate let value: UInt64
    }

    private let lock = NSLock()
    private var nextGeneration: UInt64 = 0
    private var activeGeneration: Generation?
    private var actions: [UUID: @Sendable () -> Void] = [:]

    public init() {}

    /// Opens a fresh generation and cancels any operations left behind by a
    /// previous generation before returning its token.
    @discardableResult
    public func open() -> Generation {
        lock.lock()
        nextGeneration &+= 1
        let generation = Generation(value: nextGeneration)
        activeGeneration = generation
        let stale = Array(actions.values)
        actions.removeAll()
        lock.unlock()
        stale.forEach { $0() }
        return generation
    }

    /// Returns an ID only when the supplied generation is still open. A
    /// rejected registration is cancelled synchronously and is never retained.
    @discardableResult
    public func register(
        for generation: Generation,
        _ action: @escaping @Sendable () -> Void
    ) -> UUID? {
        let id = UUID()
        lock.lock()
        guard activeGeneration == generation else {
            lock.unlock()
            action()
            return nil
        }
        actions[id] = action
        lock.unlock()
        return id
    }

    public func unregister(_ id: UUID) {
        lock.lock()
        actions[id] = nil
        lock.unlock()
    }

    public func isActive(_ generation: Generation) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeGeneration == generation
    }

    /// Closes only the matching generation. Every retained operation is
    /// cancelled exactly once; later registrations for that token cancel
    /// themselves immediately.
    @discardableResult
    public func close(_ generation: Generation) -> Int {
        lock.lock()
        guard activeGeneration == generation else {
            lock.unlock()
            return 0
        }
        activeGeneration = nil
        let pending = Array(actions.values)
        actions.removeAll()
        lock.unlock()
        pending.forEach { $0() }
        return pending.count
    }

    public var activeOperationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return actions.count
    }
}

/// 同一连接器上只跑一次连通性检查。切歌可立即退出等待，最后一位等待者离开才取消网络操作。
public actor SharedConnectionProbe {
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var worker: Task<Void, Never>?
    private var retiring: Task<Void, Never>?

    public init() {}

    public func run(_ check: @escaping @Sendable () async throws -> Void) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
                guard worker == nil else { return }
                let previous = retiring
                retiring = nil
                worker = Task {
                    // 旧请求取消后的收尾可能会关闭会话，不能让它碰到下一次连接。
                    await previous?.value
                    guard !Task.isCancelled else { return }
                    let result: Result<Void, Error>
                    do {
                        try await check()
                        result = .success(())
                    } catch {
                        result = .failure(error)
                    }
                    if !Task.isCancelled { finish(result) }
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        try Task.checkCancellation()
    }

    public func cancelAll() {
        if let worker {
            worker.cancel()
            retiring = worker
        }
        finish(.failure(CancellationError()))
    }

    private func cancel(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if waiters.isEmpty { cancelAll() }
    }

    private func finish(_ result: Result<Void, Error>) {
        worker = nil
        for waiter in waiters.values { waiter.resume(with: result) }
        waiters.removeAll()
    }
}
