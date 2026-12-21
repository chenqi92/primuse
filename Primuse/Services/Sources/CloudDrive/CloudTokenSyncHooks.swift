import Foundation
import os
import PrimuseKit

/// 与活着的连接器同寿命。同源的扫描和播放共享一次读取和轮换，最后一个管理器释放后不保留凭据。
final class CloudTokenSourceState: @unchecked Sendable {
    typealias Tokens = CloudTokenManager.Tokens
    typealias Coordinator = PersistedTaskDeduplicator<Tokens>

    private struct Reference: Sendable {
        weak var state: CloudTokenSourceState?
    }
    private static let sources = OSAllocatedUnfairLock(initialState: [String: Reference]())

    static func shared(for sourceID: String) -> CloudTokenSourceState {
        sources.withLock { sources in
            if let state = sources[sourceID]?.state { return state }
            if sources.count >= 64 { sources = sources.filter { $0.value.state != nil } }
            let state = CloudTokenSourceState()
            sources[sourceID] = Reference(state: state)
            return state
        }
    }

    struct Session {
        let coordinator = Coordinator()
        private(set) var pendingRotation: Tokens?
        private var recent: (tokens: Tokens, sync: Bool, deadline: ContinuousClock.Instant)?
        fileprivate var deadline: ContinuousClock.Instant? { recent?.deadline }

        /// 只复用主动检查中读到的有效凭据。截止时间不随命中延长，401、强刷和管理界面都直读。
        mutating func lookup(
            reuseForSyncMode mode: Bool?, now: ContinuousClock.Instant = .now,
            read: () -> CloudTokenManager.LookupResult<Tokens>
        ) -> CloudTokenManager.LookupResult<Tokens> {
            if let pendingRotation { return .found(pendingRotation) }
            if let mode, let recent, recent.sync == mode, now < recent.deadline, !recent.tokens.isExpired {
                return .found(recent.tokens)
            }
            recent = nil
            let result = read()
            if let mode, case .found(let tokens) = result, !Task.isCancelled, !tokens.isExpired,
               !tokens.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                recent = (tokens, mode, now + .seconds(10))
            }
            return result
        }

        mutating func finishRotation(_ tokens: Tokens, persisted: Bool) {
            recent = nil
            pendingRotation = persisted ? nil : tokens
        }

        mutating func invalidateRead() {
            recent = nil
        }
    }

    /// 锁只覆盖该源的同步钥匙串操作和内存状态切换，网络刷新和同步回调都在锁外。
    private let lock = NSLock()
    private var session = Session()

    func access<T>(_ operation: (inout Session) throws -> T) rethrows -> T {
        try lock.withLock {
            let previous = session.deadline
            let result = try operation(&session)
            if let deadline = session.deadline, deadline != previous {
                // 长期存活的连接器在闲置时也释放这一份，旧计时器不能清掉新读到的凭据。
                Task.detached(priority: .utility) { [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    self?.access { if $0.deadline == deadline { $0.invalidateRead() } }
                }
            }
            return result
        }
    }

    func checkCurrent(_ coordinator: Coordinator) throws {
        guard access({ $0.coordinator === coordinator }) else { throw CancellationError() }
    }

    func replace<T>(_ operation: () -> T) -> T {
        access { session in
            session = Session()
            return operation()
        }
    }
}

/// `CloudTokenManager` 刷新令牌被拒后去哪儿取「同步来的那一对」、刷新成功后往哪儿回写。
/// iPhone、Mac 直接读写 iCloud 凭据包;Apple TV 要按这台电视的令牌归属来(自己登录的那条链不进凭据包),
/// 由 TVStore 启动时接上。
enum CloudTokenSyncHooks {
    struct Handlers: Sendable {
        /// 这个源在「同步来的那一份」里的令牌。
        var syncedTokens: @Sendable (_ sourceID: String) async -> CloudTokenManager.SyncedTokens?
        /// 自己这条被拒、改用了同步来的那一对。
        var syncedTokensAdopted: @Sendable (_ sourceID: String) async -> Void
        /// 刷新换来的新一对已经写进钥匙串。
        var refreshedTokensPersisted: @Sendable (_ sourceID: String, _ tokens: CloudTokenManager.Tokens) async -> Void
    }

    private static let installed = OSAllocatedUnfairLock<Handlers?>(initialState: nil)

    static func install(_ handlers: Handlers?) {
        installed.withLock { $0 = handlers }
    }

    static var current: Handlers? {
        installed.withLock { $0 }
    }

    /// iPhone / Mac:下载一次 iCloud 凭据包,取这个源的令牌;最多等 `timeout`,读不到当作没有。
    static func downloadSyncedTokens(
        sourceID: String,
        timeout: Duration = .seconds(10)
    ) async -> CloudTokenManager.SyncedTokens? {
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (CloudTokenManager.SyncedTokens?) -> Void = { value in
                let first = resumed.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: value) }
            }
            Task.detached(priority: .utility) {
                guard let entry = await LibrarySnapshotSync.shared.downloadCredentials()?.entries[sourceID] else {
                    finish(nil)
                    return
                }
                finish(CloudTokenManager.SyncedTokens(accessToken: entry.token, refreshToken: entry.refreshToken))
            }
            Task.detached {
                try? await Task.sleep(for: timeout)
                finish(nil)
            }
        }
    }
}

extension CloudTokenManager {
    /// iOS/macOS 轮换 OAuth token 后窄化更新 CloudKit 凭据包,使未同步到 iCloud 钥匙串的 Apple TV
    /// 下次读取凭据包也能拿到最新 refresh_token。tvOS 交给 TVStore 按这台电视的令牌归属回写
    /// (扫描刷新和播放刷新走同一个入口)。
    nonisolated static func propagateRefreshedTokensToCloudBundle(sourceID: String, tokens: Tokens) async {
        #if os(tvOS)
        await CloudTokenSyncHooks.current?.refreshedTokensPersisted(sourceID, tokens)
        #else
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              CloudSyncChannel.isEnabled(.credentials),
              !SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID) else { return }
        let credential = SourceCredential(
            token: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            extra: tokens.extra ?? [:]
        )
        Task.detached(priority: .utility) {
            _ = await LibrarySnapshotSync.shared.updateRefreshedCredential(credential, forSourceID: sourceID)
        }
        #endif
    }

    nonisolated static func loadSyncedTokens(sourceID: String) async -> SyncedTokens? {
        #if os(tvOS)
        return await CloudTokenSyncHooks.current?.syncedTokens(sourceID)
        #else
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              CloudSyncChannel.isEnabled(.credentials),
              !SourceCloudSyncOptOutRegistry.isOptedOut(account: sourceID) else { return nil }
        return await CloudTokenSyncHooks.downloadSyncedTokens(sourceID: sourceID)
        #endif
    }

    nonisolated static func syncedTokensAdopted(sourceID: String) async {
        await CloudTokenSyncHooks.current?.syncedTokensAdopted(sourceID)
    }
}
