import Foundation

/// An HTTP failure retains the response needed by provider-specific adapters.
public struct HTTPResponseFailure: Error, Sendable, LocalizedError {
    public let statusCode: Int
    public let body: Data
    public let retryAfter: TimeInterval?
    /// Provider adapters may classify a business error without replacing its HTTP status.
    public let isRateLimited: Bool
    public let isRetryable: Bool?

    public init(
        statusCode: Int, body: Data = Data(), retryAfter: TimeInterval? = nil,
        isRateLimited: Bool = false, isRetryable: Bool? = nil
    ) {
        self.statusCode = statusCode
        self.body = body
        self.retryAfter = retryAfter
        self.isRateLimited = isRateLimited
        self.isRetryable = isRetryable
    }

    /// Retry-After can express a provider cooldown on statuses such as 403 or
    /// 503. Keep this presentation classification separate from replay safety.
    public var isRateLimitFailure: Bool {
        isRateLimited || statusCode == 429 ||
            (retryAfter.map { $0.isFinite && $0 >= 0 } ?? false)
    }

    public var errorDescription: String? {
        guard isRateLimitFailure else { return PMString("ext.tv.playback.httpError", statusCode) }
        // Do not convert untrusted server durations to an integer or Duration
        // before bounding them. An impractically large value is still retained
        // in retryAfter for the scheduler, while the user gets a readable
        // generic message.
        guard let retryAfter, retryAfter.isFinite, retryAfter >= 0, retryAfter < 1e12 else {
            return PMString("request.rateLimited")
        }
        let seconds = ceil(retryAfter)
        // Count down seconds only within a minute; an hour-long or daily quota
        // reads as days, hours and minutes instead of thousands of seconds.
        guard seconds >= 60 else { return PMString("request.rateLimited.wait", seconds) }
        let remaining = Duration.seconds(seconds).formatted(.units(
            allowed: [.days, .hours, .minutes],
            width: .abbreviated,
            maximumUnitCount: 2,
            fractionalPart: .hide(rounded: .up)
        ))
        return PMString("request.rateLimited.after", remaining)
    }

    public static func retryDelay(from response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        retryDelay(from: response.value(forHTTPHeaderField: "Retry-After"), now: now)
    }

    /// Parses an HTTP field when an adapter retains headers separately from its response.
    public static func retryDelay(from header: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }),
           let seconds = TimeInterval(value), seconds.isFinite { return seconds }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return max(0, date.timeIntervalSince(now))
            }
        }
        return nil
    }
}

/// One instance owns one service/account quota. Share it across that quota's
/// callers; use separate instances for independent services or accounts.
/// The transport remains injectable so each adapter keeps its authentication,
/// trust, redirect and response-size rules. A send closure must honor cancellation.
/// Long server cooldowns are returned as HTTPResponseFailure with the remaining
/// delay instead of holding a task open or shortening the server's limit.
public actor RequestExecutor {
    private struct Waiter {
        let id: UUID
        let priority: Priority
        let sequence: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private var cooldownUntil: TimeInterval = 0
    private var cooldownFailure = HTTPResponseFailure(statusCode: 429)
    private var nextStart: TimeInterval = 0
    private var active = 0
    private var waiters: [Waiter] = []
    private var nextWaiterSequence: UInt64 = 0

    /// Scheduling priority for admission when all concurrency slots are busy.
    /// Higher priorities jump ahead of lower ones; same-priority callers stay FIFO.
    public enum Priority: Int, Comparable, Sendable {
        case background = 0
        case normal = 1
        case high = 2

        public static func < (lhs: Priority, rhs: Priority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        public var urlSessionTaskPriority: Float {
            switch self {
            case .high: return 0.9
            case .normal: return URLSessionTask.defaultPriority
            case .background: return 0.2
            }
        }
    }

    /// Only opt in when repeating the complete operation is safe, including after
    /// a response is lost. Writes and paid generation default to no replay.
    public enum Replay: Sendable { case never, idempotent }
    public enum AdmissionError: Error, Sendable { case queueFull }

    public struct Policy: Sendable, Equatable {
        public let minimumInterval: TimeInterval
        public let maximumConcurrentRequests: Int
        public let maximumPendingRequests: Int
        public let maximumAttempts: Int
        public let maximumRetryWait: TimeInterval
        public let timeout: TimeInterval
        public let defaultCooldown: TimeInterval
        /// Route-aware clients hand transport failures to their failover layer;
        /// transient HTTP responses can still use the executor's retry budget.
        public let retriesTransportFailures: Bool
        /// Statuses that start a shared cooldown even without Retry-After.
        /// Some services signal their quota with another status (iTunes: 403).
        public let rateLimitStatusCodes: Set<Int>
        public init(
            minimumInterval: TimeInterval = 0, maximumConcurrentRequests: Int = 4,
            maximumPendingRequests: Int = 128,
            maximumAttempts: Int = 3, maximumRetryWait: TimeInterval = 2,
            timeout: TimeInterval = 30, rateLimitStatusCodes: Set<Int> = [429, 503],
            defaultCooldown: TimeInterval = 30,
            retriesTransportFailures: Bool = true
        ) {
            precondition(minimumInterval >= 0 && minimumInterval.isFinite)
            precondition(maximumConcurrentRequests > 0 && maximumPendingRequests >= 0)
            self.maximumPendingRequests = maximumPendingRequests
            precondition(maximumAttempts > 0 && maximumAttempts <= 10)
            precondition(maximumRetryWait >= 0 && maximumRetryWait.isFinite)
            precondition(timeout > 0 && timeout.isFinite)
            precondition(defaultCooldown >= 0 && defaultCooldown.isFinite)
            self.defaultCooldown = defaultCooldown
            self.retriesTransportFailures = retriesTransportFailures
            self.timeout = timeout
            self.maximumAttempts = maximumAttempts
            self.maximumRetryWait = maximumRetryWait
            self.minimumInterval = minimumInterval
            self.maximumConcurrentRequests = maximumConcurrentRequests
            self.rateLimitStatusCodes = rateLimitStatusCodes
        }
    }

    public struct Timing: Sendable {
        public var now: @Sendable () -> TimeInterval
        public var date: @Sendable () -> Date
        public var sleep: @Sendable (TimeInterval) async throws -> Void
        /// 设备确定没有网络。这时「连不上互联网」不再按暂时失败重试。
        public var networkUnavailable: @Sendable () -> Bool
        public init(
            now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            date: @escaping @Sendable () -> Date = { Date() },
            sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
                try await Task.sleep(for: .seconds($0))
            },
            networkUnavailable: @escaping @Sendable () -> Bool = { NetworkPathState.isUnavailable }
        ) {
            self.now = now
            self.date = date
            self.sleep = sleep
            self.networkUnavailable = networkUnavailable
        }
    }

    private let policy: Policy
    private let timing: Timing
    private let jitter: @Sendable (TimeInterval) -> TimeInterval
    public init(
        policy: Policy = Policy(), timing: Timing = Timing(),
        jitter: @escaping @Sendable (TimeInterval) -> TimeInterval = { .random(in: 0...$0) }
    ) {
        self.policy = policy
        self.timing = timing
        self.jitter = jitter
    }

    /// Schedulers can skip unavailable sources without duplicating or shortening
    /// this executor's cooldown deadline.
    public var isCoolingDown: Bool { cooldownUntil > timing.now() }
    public var cooldownRemaining: TimeInterval { max(0, cooldownUntil - timing.now()) }

    /// An idle registry entry still owns pacing reservations after a success.
    /// Dropping it before that reservation expires would allow an early request.
    var canDiscardQuotaState: Bool {
        active == 0 && waiters.isEmpty && cooldownUntil <= timing.now() && nextStart <= timing.now()
    }

    public func execute(
        minimumInterval: TimeInterval? = nil,
        replay: Replay = .never,
        timeout: TimeInterval? = nil,
        priority: Priority = .normal,
        maximumAttempts: Int? = nil,
        retriesTransportFailures: Bool? = nil,
        _ send: @escaping @Sendable () async throws -> (Data, URLResponse)
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let timing = self.timing
        return try await execute(
            minimumInterval: minimumInterval,
            replay: replay,
            timeout: timeout,
            priority: priority,
            maximumAttempts: maximumAttempts,
            retriesTransportFailures: retriesTransportFailures,
            operation: {
                let (data, response) = try await send()
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                guard (200...299).contains(http.statusCode) else {
                    throw HTTPResponseFailure(
                        statusCode: http.statusCode, body: data,
                        retryAfter: HTTPResponseFailure.retryDelay(from: http, now: timing.date())
                    )
                }
                return (data, http)
            }
        )
    }

    /// Uses the same scheduler for bounded Range reads, streamed file downloads,
    /// and provider envelopes. The operation owns response validation and throws
    /// HTTPResponseFailure when appropriate. It must clean up unreturned resources
    /// and cooperate with cancellation. Recovery (e.g. one token refresh) consumes
    /// the same attempt/time budget as every other retry, even for a rejected write.
    /// - Parameters:
    ///   - timeout: 从排队算起到收完整个回答，最多这么久。
    ///   - replayWindow: 没成的只在头这么久之内重发，不给就一直到 `timeout`。整份要收上几分钟的大回答才给：数据还在陆续到
    ///     就让它收完，断在半路的不必把那几分钟再走好几遍。
    public func execute<Value: Sendable>(
        minimumInterval: TimeInterval? = nil,
        replay: Replay = .never,
        timeout: TimeInterval? = nil,
        replayWindow: TimeInterval? = nil,
        priority: Priority = .normal,
        maximumAttempts: Int? = nil,
        retriesTransportFailures: Bool? = nil,
        recover: (@Sendable (Error) async throws -> Bool)? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let interval = minimumInterval ?? policy.minimumInterval
        precondition(interval >= 0 && interval.isFinite)
        let timeout = timeout ?? policy.timeout
        precondition(timeout > 0 && timeout.isFinite)
        let window = replayWindow ?? timeout
        precondition(window >= 0 && window.isFinite)
        let attempts = maximumAttempts.map { max(1, min($0, policy.maximumAttempts)) } ?? policy.maximumAttempts
        let retryTransport = retriesTransportFailures ?? policy.retriesTransportFailures
        let started = timing.now()
        let deadline = started + min(timeout, policy.timeout)
        let replayDeadline = min(deadline, started + window)
        let timing = self.timing
        return try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask {
                try await self.run(
                    replay: replay, deadline: deadline, replayDeadline: replayDeadline,
                    minimumInterval: interval, priority: priority,
                    maximumAttempts: attempts, retriesTransportFailures: retryTransport,
                    recover: recover, operation
                )
            }
            group.addTask {
                let remaining = deadline - timing.now()
                if remaining > 0 { try await timing.sleep(remaining) }
                try Task.checkCancellation()
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func run<Value: Sendable>(
        replay: Replay, deadline: TimeInterval, replayDeadline: TimeInterval, minimumInterval: TimeInterval,
        priority: Priority, maximumAttempts: Int, retriesTransportFailures: Bool,
        recover: (@Sendable (Error) async throws -> Bool)?,
        _ send: @Sendable () async throws -> Value
    ) async throws -> Value {
        for attempt in 1...maximumAttempts {
            do {
                return try await perform(
                    deadline: deadline, minimumInterval: minimumInterval, priority: priority, send
                )
            }
            catch {
                try Task.checkCancellation()
                guard attempt < maximumAttempts else { throw error }
                if let recover, try await recover(error) { continue }
                guard replay == .idempotent, isTransient(error, retriesTransportFailures: retriesTransportFailures) else { throw error }
                let backoff = min(0.5 * pow(2, Double(attempt - 1)), 8)
                let serverDelay = (error as? HTTPResponseFailure)?.retryAfter ?? 0
                let delay = max(backoff + max(0, jitter(backoff * 0.25)),
                                serverDelay, cooldownUntil - timing.now())
                guard delay <= policy.maximumRetryWait,
                      timing.now() + delay < replayDeadline else { throw error }
                try await timing.sleep(delay)
            }
        }
        preconditionFailure("An attempt either returns or throws")
    }

    private func isTransient(_ error: Error, retriesTransportFailures: Bool) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            return failure.isRetryable ?? (failure.isRateLimited ||
                [408, 429, 500, 502, 503, 504].contains(failure.statusCode))
        }
        guard retriesTransportFailures, let error = error as? URLError else { return false }
        // 没网时重试只会原样失败，还把错误往上交的时间拖长了好几秒。
        if [.notConnectedToInternet, .dataNotAllowed].contains(error.code), timing.networkUnavailable() {
            return false
        }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
                .resourceUnavailable].contains(error.code)
    }

    private func checkCooldown(maximumWait: TimeInterval, deadline: TimeInterval) throws {
        let remaining = cooldownUntil - timing.now()
        if remaining > 0 && (remaining > maximumWait || cooldownUntil >= deadline) {
            throw HTTPResponseFailure(
                statusCode: cooldownFailure.statusCode, body: cooldownFailure.body,
                retryAfter: remaining, isRateLimited: cooldownFailure.isRateLimited,
                isRetryable: cooldownFailure.isRetryable
            )
        }
    }

    private func perform<Value: Sendable>(
        deadline: TimeInterval, minimumInterval: TimeInterval, priority: Priority,
        _ send: @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        // Waiting before the first send is safe even for a non-replayable write.
        // Reject long cooldowns before occupying a bounded admission slot.
        try checkCooldown(maximumWait: policy.maximumRetryWait, deadline: deadline)
        try await acquire(priority: priority)
        defer { release() }
        var cooldownWaitDeadline: TimeInterval?
        while true {
            try Task.checkCancellation()
            let now = timing.now()
            if cooldownUntil > now, cooldownWaitDeadline == nil {
                cooldownWaitDeadline = now + policy.maximumRetryWait
            }
            try checkCooldown(
                maximumWait: max(0, (cooldownWaitDeadline ?? now) - now),
                deadline: deadline
            )
            let delay = max(nextStart, cooldownUntil) - now
            guard delay > 0 else { break }
            try await timing.sleep(delay)
        }
        try Task.checkCancellation()
        guard timing.now() < deadline else { throw URLError(.timedOut) }
        nextStart = timing.now() + minimumInterval
        do {
            let value = try await send()
            try Task.checkCancellation()
            guard timing.now() < deadline else { throw URLError(.timedOut) }
            return value
        } catch let failure as HTTPResponseFailure {
            if failure.retryAfter != nil || failure.isRateLimited ||
                policy.rateLimitStatusCodes.contains(failure.statusCode) {
                let until = timing.now() + (failure.retryAfter ?? policy.defaultCooldown)
                if until > cooldownUntil {
                    cooldownUntil = until
                    cooldownFailure = failure
                }
            }
            throw failure
        }
    }

    private func acquire(priority: Priority) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if active < policy.maximumConcurrentRequests {
                active += 1
                return
            }
            guard waiters.count < policy.maximumPendingRequests else { throw AdmissionError.queueFull }
            let sequence = nextWaiterSequence
            nextWaiterSequence &+= 1
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(
                    id: id,
                    priority: priority,
                    sequence: sequence,
                    continuation: continuation
                ))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        guard !waiters.isEmpty else {
            active -= 1
            return
        }
        var bestIndex = 0
        for index in 1..<waiters.count {
            let candidate = waiters[index]
            let best = waiters[bestIndex]
            if candidate.priority > best.priority
                || (candidate.priority == best.priority && candidate.sequence < best.sequence) {
                bestIndex = index
            }
        }
        waiters.remove(at: bestIndex).continuation.resume()
    }
}
