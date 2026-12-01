import Foundation
import os
import PrimuseKit

/// 这台设备单独关了 iCloud 同步的音乐源。钥匙串在任意线程上被调用,读不到 SourcesStore,
/// 所以由它把名单(连同各源的附属钥匙串账号)同步到这里。
enum SourceCloudSyncOptOutRegistry {
    private static let accounts = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    static func update(optedOutSourceIDs: Set<String>) {
        var expanded = Set<String>()
        for sourceID in optedOutSourceIDs {
            expanded.insert(sourceID)
            expanded.insert(FnMusicAPIProtocol.fnConnectAccessCodeAccount(sourceID: sourceID))
            expanded.insert(FnConnectGatewayProtocol.sourceCredentialAccount(sourceID: sourceID))
            expanded.insert(PlexAccountAPI.accountTokenKeychainAccount(sourceID: sourceID))
            expanded.insert(SourceCustomHeaders.keychainAccount(sourceID: sourceID))
        }
        let snapshot = expanded
        accounts.withLock { $0 = snapshot }
    }

    /// 这个钥匙串账号属于一个关了 iCloud 同步的音乐源。
    static func isOptedOut(account: String) -> Bool {
        accounts.withLock { $0.contains(account) }
    }
}
