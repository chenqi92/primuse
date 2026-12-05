import Foundation

/// Directory PROPFIND has its own quota: some servers continue serving media
/// Range reads while directory enumeration is throttled.
public enum WebDAVDirectoryRequestPolicy {
    private static let service = RequestQuota.Service(id: "webdav.directory", policy: .init(
        maximumConcurrentRequests: 8, maximumAttempts: 1, timeout: 600,
        rateLimitStatusCodes: [429], defaultCooldown: 2
    ))

    /// Basic-auth usernames identify accounts independently of connector IDs,
    /// configured root folders and password rotation. The registry retains a digest.
    public static func quota(url: URL, username: String) -> RequestQuota? {
        RequestQuota(service: service, url: url, account: .init(stableID: username))
    }

    public static func failure(
        statusCode: Int, retryAfter: TimeInterval?, completedWaits: Int
    ) -> HTTPResponseFailure {
        let explicitDelay = retryAfter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        // An ordinary 503 can be a single expensive directory timing out.
        let limited = statusCode == 429 || (statusCode == 503 && explicitDelay != nil)
        let ladder = RemoteDirectoryRateLimitPolicy.fallbackDelays
        let fallback = ladder[min(max(completedWaits, 0), ladder.count - 1)]
        let cooldown = explicitDelay.flatMap { $0 > 0 ? $0 : nil } ?? fallback
        return HTTPResponseFailure(statusCode: statusCode,
                                   retryAfter: limited ? cooldown : nil,
                                   isRateLimited: limited)
    }
}

/// 有的 WebDAV 服务器(或它前面的代理)在几个目录同时列的时候,对其中一部分回 401,而同一个连接刚用同样的账号密码
/// 列过别的目录(体检只发一个请求,能过)。这样的 401 不当成密码错:这个连接改成一次只列一个目录
/// (`WebDAVDirectoryListingTurns`),隔一会儿再列同一个目录;再试完仍是 401 才算认证失败。
/// 403 是这个目录不许看,照旧当场失败。
public enum WebDAVDirectoryRejectionPolicy {
    public static let retryDelays: [TimeInterval] = [1, 3]

    /// 再试之前等多久;nil = 不再试(这个连接还没成功列过目录,或已经试满)。
    public static func retryDelay(credentialsAcceptedOnThisConnection: Bool, completedRetries: Int) -> TimeInterval? {
        guard credentialsAcceptedOnThisConnection, retryDelays.indices.contains(completedRetries) else { return nil }
        return retryDelays[completedRetries]
    }
}

/// 一次只放一个列目录请求过去(见 `WebDAVDirectoryRejectionPolicy`)。按先来后到交接;等着的时候可以取消。
public actor WebDAVDirectoryListingTurns {
    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    public init() {}

    public func acquire() async throws {
        try Task.checkCancellation()
        guard busy else {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// 交给下一个等着的;没人等就空出来。
    public func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    /// 断开连接时:等着的全部取消。
    public func cancelAll() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.continuation.resume(throwing: CancellationError()) }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// 目录列表里藏起来的东西:群晖的回收站 `#recycle` 和它下面的一切。
public enum WebDAVDirectoryVisibilityPolicy {
    public static func includes(path: String, isDirectory: Bool) -> Bool {
        let components = path.split(separator: "/")
        let directories = isDirectory ? components[...] : components.dropLast()
        return !directories.contains { $0.caseInsensitiveCompare("#recycle") == .orderedSame }
    }
}

public enum WebDAVDirectoryListingConfirmationPolicy {
    public static func missingPaths(
        previouslyObserved: Set<String>,
        listed: Set<String>
    ) -> Set<String> {
        let listed = Set(listed.map(normalizedPath))
        return Set(previouslyObserved.map(normalizedPath)).subtracting(listed)
    }

    public static func acceptsIndependentConfirmation(
        firstMissing: Set<String>,
        secondMissing: Set<String>
    ) -> Bool {
        secondMissing.isEmpty || secondMissing == firstMissing
    }

    private static func normalizedPath(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }
}
