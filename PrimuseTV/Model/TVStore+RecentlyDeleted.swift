#if os(tvOS)
import Foundation
import PrimuseKit

/// 「最近删除」的清除。两类音乐源分开处理,都只动这台电视:
/// - 别的设备删掉、同步过来的:删掉它在这台电视上的歌、本机登录信息、凭据包副本里那一项和钥匙串令牌;
/// - 只在这台电视上移除、别的设备还在用的:同样删这台电视上的歌和本机登录信息,但可同步的钥匙串项不动,
///   它继续藏着、不再扫描。
/// 两类都不往云端写任何删除、不改 iCloud 凭据包、不上传音乐源快照;那一行还在快照和删除账本里,
/// 装快照时会回来,所以用一条本机记录(`ClearedSourceMark`)让它不再出现在列表里。
extension TVStore {
    private static let clearedMarksKey = "tv.recentlyDeletedClearedSources"

    var recentlyDeletedClearMarks: [String: ClearedSourceMark] {
        guard let data = defaults.data(forKey: Self.clearedMarksKey),
              let marks = try? JSONDecoder().decode([ClearedSourceMark].self, from: data) else { return [:] }
        return Dictionary(marks.map { ($0.sourceID, $0) }, uniquingKeysWith: { _, newer in newer })
    }

    /// 清除过、仍在「本机移除」或「别处删除」里的源:装快照时不收它们的歌。歌已经从这台电视上删掉了,
    /// 不该随整库快照回来、藏着占空间;源恢复(移出最近删除)以后就不在这里,歌照常装回来。
    var clearedSourceIDsExcludedFromSnapshots: Set<String> {
        let marks = recentlyDeletedClearMarks
        guard !marks.isEmpty else { return [] }
        return Set(sourcesStore.allSources.filter {
            ($0.isDeleted || isRemovedOnThisTVOnly($0.id))
                && RecentlyDeletedSourceClearPolicy.isCleared(sourceID: $0.id, deletedAt: $0.isDeleted ? $0.deletedAt : nil, marks: marks)
        }.map(\.id))
    }

    /// 清除列表里现在这些音乐源。返回清掉的和没清掉的个数;没清掉的留在原处。
    @discardableResult
    func clearRecentlyDeletedSources() async -> (cleared: Int, failed: Int) {
        await clearRecentlyDeletedSources(ids: deletedSources.map(\.id), automatic: false)
    }

    /// 别的设备删掉、同步过来、删除已满 30 天的,和 iPhone、Mac 的最近删除同一个期限,启动引导时清一次。
    func clearExpiredRecentlyDeletedSources(now: Date = Date()) async {
        let tombstones = sourcesStore.allSources.filter(\.isDeleted).map { (sourceID: $0.id, deletedAt: $0.deletedAt) }
        let expired = RecentlyDeletedSourceClearPolicy.expiredDeletedElsewhere(
            tombstones, marks: recentlyDeletedClearMarks, now: now
        )
        guard !expired.isEmpty else { return }
        await clearRecentlyDeletedSources(ids: expired, automatic: true)
    }

    @discardableResult
    private func clearRecentlyDeletedSources(ids: [String], automatic: Bool) async -> (cleared: Int, failed: Int) {
        guard canMutateLibrary, !ids.isEmpty else { return (0, ids.count) }
        let targets: [(source: MusicSource, deletedElsewhere: Bool)] = ids.compactMap { id in
            guard let source = sourcesStore.source(id: id) else { return nil }
            if source.isDeleted { return (source, true) }
            return isRemovedOnThisTVOnly(id) ? (source, false) : nil
        }
        // 钥匙串是同步的系统调用,一个个删不放在主线程上。
        let keychainOutcomes: [String: Bool] = await Task.detached(priority: .utility) {
            var outcomes: [String: Bool] = [:]
            for target in targets {
                let id = target.source.id
                let tokensCleared = target.deletedElsewhere
                    ? CloudTokenManager.deleteStoredCredentials(for: id)
                    : CloudTokenManager.deleteDeviceLocalCredentials(for: id)
                let localCleared = TVCredentialStore.clearLocalCredential(sourceID: id)
                let plexCleared = TVCredentialStore.clearPlexAccountToken(sourceID: id)
                outcomes[id] = tokensCleared && localCleared && plexCleared
            }
            return outcomes
        }.value
        // 等待期间曲库可能进入装快照等不能改的状态:到时再确认一次。
        guard canMutateLibrary else { return (0, ids.count) }
        let clearedTargets = targets.filter { keychainOutcomes[$0.source.id] == true }
        let clearedIDs = Set(clearedTargets.map(\.source.id))
        if !clearedIDs.isEmpty {
            library.addSongs([], affectedSourceIDs: clearedIDs)
            library.persistNow()
            if var bundle = credentialBundle {
                bundle.entries = bundle.entries.filter { !clearedIDs.contains($0.key) }
                credentialBundle = bundle
            }
            if var paired = TVCredentialStore.loadPairedBundle() {
                paired.entries = paired.entries.filter { !clearedIDs.contains($0.key) }
                _ = TVCredentialStore.savePairedBundle(paired)
            }
            locallyScannedSourceIDs.subtract(clearedIDs)
            defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
            var marks = recentlyDeletedClearMarks
            let now = Date()
            for target in clearedTargets {
                let id = target.source.id
                setCatalogDeletionHold(nil, for: id)
                sourceAuthenticationFailures.remove(id)
                CloudCredentialOwnership.setOwnsChain(false, sourceID: id)
                scanner.invalidateFnMusicClient(sourceID: id)
                marks[id] = ClearedSourceMark(
                    sourceID: id,
                    deletedAt: target.deletedElsewhere ? target.source.deletedAt : nil,
                    clearedAt: now
                )
                let source = target.source
                Task { await StreamResolverRegistry.shared.invalidateSession(for: source) }
            }
            defaults.set(try? JSONEncoder().encode(Array(marks.values)), forKey: Self.clearedMarksKey)
            sourcesRevision &+= 1
        }
        let failed = ids.count - clearedIDs.count
        plog("🗑️ TV recently deleted cleared=\(clearedIDs.count) failed=\(failed) automatic=\(automatic)")
        return (clearedIDs.count, failed)
    }
}
#endif
