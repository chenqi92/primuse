import Foundation
import os

/// Media-server API quotas survive connector and session recreation. The
/// caller supplies the stable account identity; credentials never enter logs.
/// Authentication, response bounds, trust and redirects remain in the transport.
public final class ServerRequestScheduler: @unchecked Sendable {
    public static let shared = ServerRequestScheduler()
    private let lock = NSLock()
    private var executors: [String: RequestExecutor] = [:]
    private let timing: RequestExecutor.Timing

    public init(timing: RequestExecutor.Timing = .init()) { self.timing = timing }

    public func executor(baseURL: URL, account: String) -> RequestExecutor {
        let endpoint = NetworkEndpointIdentity(url: baseURL)?.key ?? baseURL.absoluteString
        let key = endpoint + "|" + baseURL.path + "|" + account
        return lock.withLock {
            if let existing = executors[key] { return existing }
            let executor = RequestExecutor(policy: .init(
                timeout: 600, defaultCooldown: 2, retriesTransportFailures: false
            ), timing: timing)
            executors[key] = executor
            return executor
        }
    }
}

/// 断开后拒绝新请求。已取到会话的请求还可能在等网关、重试或准备重定向，
/// 必须等它们退出才能作废会话，否则下一次创建 URLSessionTask 会触发 ObjC 异常。
public final class SourceRequestSession: Sendable {
    private enum Retirement { case finish, cancel }
    private struct State: Sendable {
        var retirement: Retirement?
        var active: [UUID: @Sendable () -> Void] = [:]
    }

    private let session: URLSession
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(_ session: URLSession) { self.session = session }

    deinit { finishTasksAndInvalidate() }

    public func withSession<Value: Sendable>(
        _ operation: @escaping @Sendable (URLSession) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let id = UUID()
        let task = try state.withLock { state in
            guard state.retirement == nil else { throw CancellationError() }
            let task = Task { [session] in
                try Task.checkCancellation()
                return try await operation(session)
            }
            state.active[id] = { task.cancel() }
            return task
        }
        defer {
            let retirement = state.withLock { state -> Retirement? in
                state.active[id] = nil
                return state.active.isEmpty ? state.retirement : nil
            }
            if let retirement { invalidate(retirement) }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func invalidateAndCancel() { retire(.cancel) }
    public func finishTasksAndInvalidate() { retire(.finish) }

    private func retire(_ retirement: Retirement) {
        let pending = state.withLock { state -> [@Sendable () -> Void]? in
            guard state.retirement == nil else { return nil }
            state.retirement = retirement
            return Array(state.active.values)
        }
        guard let pending else { return }
        if pending.isEmpty {
            invalidate(retirement)
        } else if retirement == .cancel {
            pending.forEach { $0() }
        }
    }

    private func invalidate(_ retirement: Retirement) {
        switch retirement {
        case .finish: session.finishTasksAndInvalidate()
        case .cancel: session.invalidateAndCancel()
        }
    }
}
