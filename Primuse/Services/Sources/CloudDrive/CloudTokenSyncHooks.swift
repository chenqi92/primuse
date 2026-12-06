import Foundation
import os
import PrimuseKit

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
