import Foundation

/// A source identifies a stable account even when its access token rotates.
/// Task-local scope survives actor reentrancy without mixing simultaneous sources.
struct CloudResolverRequests: Sendable {
    struct Account: Sendable {
        let source: MusicSource
        let credential: SourceCredential
    }
    @TaskLocal static var account: Account?

    let registry: RequestQuotaRegistry

    private static func service(id: String, interval: TimeInterval, concurrency: Int = 6) -> RequestQuota.Service {
        .init(id: id, policy: .init(minimumInterval: interval, maximumConcurrentRequests: concurrency,
            maximumAttempts: 5, maximumRetryWait: 8, timeout: 3600,
            rateLimitStatusCodes: [429], defaultCooldown: 2))
    }
    private static let cloud = service(id: "cloud.resolver", interval: 0)
    private static let baidu = service(id: "cloud.resolver.baidu", interval: 0.1)
    /// 115 接口按账号限频(见 `Pan115APIProtocol.minimumRequestInterval`),和手机端连接器同一个节奏。
    private static let pan115 = service(id: "cloud.resolver.pan115",
                                        interval: Pan115APIProtocol.minimumRequestInterval,
                                        concurrency: Pan115APIProtocol.maximumConcurrentRequests)
    private static let pan115Passport = service(id: "cloud.resolver.pan115.passport",
                                                interval: Pan115APIProtocol.minimumRequestInterval,
                                                concurrency: 1)
    private static let guangyaBuckets: [GuangYaAPIProtocol.QuotaBucket: RequestQuota.Service] = Dictionary(
        uniqueKeysWithValues: GuangYaAPIProtocol.QuotaBucket.allCases.map { bucket in
            (
                bucket,
                .init(
                    id: "cloud.resolver.guangya.\(bucket.rawValue)",
                    policy: .init(
                        minimumInterval: bucket.minimumInterval,
                        maximumConcurrentRequests: bucket.maximumConcurrentRequests,
                        maximumAttempts: 5,
                        maximumRetryWait: 8,
                        timeout: 3600,
                        rateLimitStatusCodes: [429],
                        defaultCooldown: GuangYaAPIProtocol.rateLimitCooldown
                    )
                )
            )
        }
    )

    func execute<Value: Sendable>(url: URL, account: Account,
        replay: RequestExecutor.Replay = .never,
        recover: (@Sendable (Error) async throws -> Bool)? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let service: RequestQuota.Service
        let owner: RequestQuota.Account
        if GuangYaAPIProtocol.isBusinessAPIHost(url.host) {
            let bucket = GuangYaAPIProtocol.quotaBucket(for: url)
            service = Self.guangyaBuckets[bucket] ?? Self.cloud
            owner = .anonymous // GuangYa limits an IP, independently of accounts.
        } else {
            if url.host == "pan.baidu.com" {
                service = Self.baidu
            } else if url.host?.lowercased() == Pan115APIProtocol.passportHost {
                service = Self.pan115Passport
            } else if Pan115APIProtocol.isAPIHost(url.host) {
                service = Self.pan115
            } else {
                service = Self.cloud
            }
            let identity = account.source.cloudAccountID.map { "account:" + $0 } ?? "source:" + account.source.id
            owner = .init(stableID: account.source.type.rawValue + "|" + identity)
        }
        guard let quota = RequestQuota(service: service, url: url, account: owner) else { throw URLError(.badURL) }
        return try await registry.execute(for: quota, replay: replay, timeout: 60, recover: recover, operation: operation)
    }

    static func isAuthenticationFailure(_ error: Error) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            return [401, 403].contains(failure.statusCode) && failure.retryAfter == nil && !failure.isRateLimited
        }
        return error as? StreamResolveError == .authFailed
    }

    static func validate(_ data: Data, response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            throw HTTPResponseFailure(statusCode: http.statusCode, body: data,
                retryAfter: HTTPResponseFailure.retryDelay(from: http))
        }
        return http
    }

    /// Cancelling one caller must not cancel a refresh shared by other callers.
    static func wait<Value: Sendable>(for task: Task<Value, Error>) async throws -> Value {
        let race = CancellableResultRace<Value>()
        Task {
            do { race.resolve(.success(try await task.value)) }
            catch { race.resolve(.failure(error)) }
        }
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { race.install($0) }
            } onCancel: { race.cancel() }
        } catch {
            try Task.checkCancellation()
            // Invalidating a shared credential task is not cancellation of its
            // caller. Let playback leave its loading state and show an auth
            // error, without restarting refresh using the old credentials.
            if task.isCancelled { throw URLError(.userAuthenticationRequired) }
            throw error
        }
    }
}

actor CloudResolverReadAttempt {
    private var recovered = false
    private(set) var token: String?
    func record(token: String) { self.token = token }
    func claimRecovery() -> Bool {
        guard !recovered else { return false }
        recovered = true
        return true
    }
}
