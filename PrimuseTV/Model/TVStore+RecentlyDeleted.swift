#if os(tvOS)
import Foundation
import PrimuseKit

/// 「最近删除」的清除。两类音乐源分开处理,都只动这台电视:
/// - 别的设备删掉、同步过来的:删掉它在这台电视上的歌、本机登录信息、凭据包副本里那一项和钥匙串令牌;
/// - 只在这台电视上移除、别的设备还在用的:同样删这台电视上的歌和本机登录信息,但可同步的钥匙串项不动,
///   它继续藏着、不再扫描。
/// 两类都不往云端写任何删除、不改 iCloud 凭据包、不上传音乐源快照;那一行还在快照和删除账本里,
/// 装快照时会回来,所以用一条本机记录(`ClearedSourceMark`)让它不再出现在列表里。
/// Coordinates in-flight recently-deleted clearances per `TVStore` instance
/// without modifying `TVStore.swift`.
@MainActor
private enum TVRecentlyDeletedClearCoordinator {
    static var activeIDsByStore: [ObjectIdentifier: Set<String>] = [:]
}

#if DEBUG
/// Test hooks to deterministically exercise post-await races and Keychain/bundle
/// persistence failures in `clearRecentlyDeletedSources`.
struct TVRecentlyDeletedClearHooks: Sendable {
    var loadPairedBundle: @Sendable () -> CredentialBundle? = { TVCredentialStore.loadPairedBundle() }
    var savePairedBundle: @Sendable (CredentialBundle) -> Bool = { TVCredentialStore.savePairedBundle($0) }
    var deleteKeychain: @Sendable (_ sourceID: String, _ deletedElsewhere: Bool) -> Bool = { id, deletedElsewhere in
        let tokensCleared = deletedElsewhere
            ? CloudTokenManager.deleteStoredCredentials(for: id)
            : CloudTokenManager.deleteDeviceLocalCredentials(for: id)
        let localCleared = TVCredentialStore.clearLocalCredential(sourceID: id)
        let plexCleared = TVCredentialStore.clearPlexAccountToken(sourceID: id)
        return tokensCleared && localCleared && plexCleared
    }
    var afterPairedBundleSaved: (@MainActor @Sendable () async -> Void)?
    var overridePersistLibrary: (@MainActor @Sendable () async -> Bool)?
}

@MainActor
private enum TVRecentlyDeletedClearTestHooksSlot {
    static var hooks: TVRecentlyDeletedClearHooks?
}
#endif

extension TVStore {
    private static let clearedMarksKey = "tv.recentlyDeletedClearedSources"

    #if DEBUG
    static func setRecentlyDeletedClearHooksForTesting(_ hooks: TVRecentlyDeletedClearHooks?) {
        TVRecentlyDeletedClearTestHooksSlot.hooks = hooks
    }
    #endif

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

    private func eligibleRecentlyDeletedTargets(for ids: [String]) -> [(source: MusicSource, deletedElsewhere: Bool)] {
        ids.compactMap { id in
            guard let source = sourcesStore.source(id: id) else { return nil }
            if source.isDeleted { return (source, true) }
            return isRemovedOnThisTVOnly(id) ? (source, false) : nil
        }
    }

    @discardableResult
    private func clearRecentlyDeletedSources(ids: [String], automatic: Bool) async -> (cleared: Int, failed: Int) {
        guard canMutateLibrary, !ids.isEmpty else { return (0, ids.count) }
        let storeKey = ObjectIdentifier(self)
        let active = TVRecentlyDeletedClearCoordinator.activeIDsByStore[storeKey] ?? []
        let candidateIDs = ids.filter { !active.contains($0) }
        guard !candidateIDs.isEmpty else { return (0, ids.count) }
        let initialTargets = eligibleRecentlyDeletedTargets(for: candidateIDs)
        guard !initialTargets.isEmpty else { return (0, ids.count) }

        let claimedIDs = Set(initialTargets.map(\.source.id))
        TVRecentlyDeletedClearCoordinator.activeIDsByStore[storeKey, default: []].formUnion(claimedIDs)
        defer {
            TVRecentlyDeletedClearCoordinator.activeIDsByStore[storeKey]?.subtract(claimedIDs)
            if TVRecentlyDeletedClearCoordinator.activeIDsByStore[storeKey]?.isEmpty == true {
                TVRecentlyDeletedClearCoordinator.activeIDsByStore.removeValue(forKey: storeKey)
            }
        }

        #if DEBUG
        let hooks = TVRecentlyDeletedClearTestHooksSlot.hooks ?? TVRecentlyDeletedClearHooks()
        #endif

        // 1. Update paired bundle first (if present) and abort BEFORE mutating catalog
        //    or touching Keychain items if `savePairedBundle` fails.
        let loadPaired: @Sendable () -> CredentialBundle? = {
            #if DEBUG
            return hooks.loadPairedBundle()
            #else
            return TVCredentialStore.loadPairedBundle()
            #endif
        }
        let savePaired: @Sendable (CredentialBundle) -> Bool = { bundle in
            #if DEBUG
            return hooks.savePairedBundle(bundle)
            #else
            return TVCredentialStore.savePairedBundle(bundle)
            #endif
        }
        let deleteKeychainForSource: @Sendable (String, Bool) -> Bool = { id, deletedElsewhere in
            #if DEBUG
            return hooks.deleteKeychain(id, deletedElsewhere)
            #else
            let tokensCleared = deletedElsewhere
                ? CloudTokenManager.deleteStoredCredentials(for: id)
                : CloudTokenManager.deleteDeviceLocalCredentials(for: id)
            let localCleared = TVCredentialStore.clearLocalCredential(sourceID: id)
            let plexCleared = TVCredentialStore.clearPlexAccountToken(sourceID: id)
            return tokensCleared && localCleared && plexCleared
            #endif
        }

        let pairedBefore = await Task.detached(priority: .utility) { loadPaired() }.value
        var pairedModified = false
        var pairedSavedBundle = pairedBefore
        if var paired = pairedBefore, paired.entries.keys.contains(where: { claimedIDs.contains($0) }) {
            paired.entries = paired.entries.filter { !claimedIDs.contains($0.key) }
            let saved = await Task.detached(priority: .utility) { savePaired(paired) }.value
            guard saved else {
                plog("⚠️ TV recently deleted aborted: paired bundle persistence failed (Keychain preserved)")
                return (0, ids.count)
            }
            pairedModified = true
            pairedSavedBundle = paired
        }

        #if DEBUG
        if let afterPaired = hooks.afterPairedBundleSaved {
            await afterPaired()
        }
        #endif

        func rollbackPairedBundle(restoring restoredIDs: Set<String>? = nil) async {
            guard pairedModified, let original = pairedBefore else { return }
            let toRestore: CredentialBundle
            if let restoredIDs, var current = pairedSavedBundle {
                for id in restoredIDs {
                    if let entry = original.entries[id] { current.entries[id] = entry }
                }
                toRestore = current
            } else {
                toRestore = original
            }
            _ = await Task.detached(priority: .utility) { savePaired(toRestore) }.value
            pairedSavedBundle = toRestore
        }

        // 2. Re-verify `canMutateLibrary` AND each source's `isDeleted` / `isRemovedOnThisTVOnly`
        //    state AFTER awaiting paired bundle persistence — BEFORE mutating catalog or deleting Keychain!
        guard canMutateLibrary else {
            await rollbackPairedBundle()
            return (0, ids.count)
        }
        let confirmedTargets = eligibleRecentlyDeletedTargets(for: initialTargets.map(\.source.id))
        let confirmedIDs = Set(confirmedTargets.map(\.source.id))
        let restoredDuringAwait = claimedIDs.subtracting(confirmedIDs)
        if !restoredDuringAwait.isEmpty {
            await rollbackPairedBundle(restoring: restoredDuringAwait)
        }
        guard !confirmedIDs.isEmpty else {
            return (0, ids.count)
        }

        // 3. Validate `ClearedSourceMark` encoding BEFORE mutating catalog/marks.
        var marks = recentlyDeletedClearMarks
        let now = Date()
        for target in confirmedTargets {
            let id = target.source.id
            marks[id] = ClearedSourceMark(
                sourceID: id,
                deletedAt: target.deletedElsewhere ? target.source.deletedAt : nil,
                clearedAt: now
            )
        }
        guard let encodedMarks = try? JSONEncoder().encode(Array(marks.values)) else {
            await rollbackPairedBundle()
            plog("⚠️ TV recently deleted aborted: failed to encode clear marks")
            return (0, ids.count)
        }

        // 4. Remove catalog songs and persist durably BEFORE deleting Keychain items.
        //    If library persistence fails, roll back paired bundle and preserve Keychain.
        library.addSongs([], affectedSourceIDs: confirmedIDs)
        let persistedLibrary: Bool
        #if DEBUG
        if let overridePersist = hooks.overridePersistLibrary {
            persistedLibrary = await overridePersist()
        } else if case .success = await library.persistNowAndWait() {
            persistedLibrary = true
        } else {
            persistedLibrary = false
        }
        #else
        if case .success = await library.persistNowAndWait() {
            persistedLibrary = true
        } else {
            persistedLibrary = false
        }
        #endif
        guard persistedLibrary else {
            await rollbackPairedBundle()
            plog("⚠️ TV recently deleted aborted: library persistence failed (Keychain preserved)")
            return (0, ids.count)
        }

        // 5. Final post-await verification before committing marks and deleting Keychain items.
        guard canMutateLibrary else {
            await rollbackPairedBundle()
            return (0, ids.count)
        }
        let finalTargets = eligibleRecentlyDeletedTargets(for: confirmedTargets.map(\.source.id))
        let finalIDs = Set(finalTargets.map(\.source.id))
        let restoredAfterPersist = confirmedIDs.subtracting(finalIDs)
        if !restoredAfterPersist.isEmpty {
            await rollbackPairedBundle(restoring: restoredAfterPersist)
            for id in restoredAfterPersist { marks.removeValue(forKey: id) }
        }
        guard !finalIDs.isEmpty else {
            return (0, ids.count)
        }

        // 6. Commit local state & marks, then delete Keychain items for confirmed targets.
        if var bundle = credentialBundle {
            bundle.entries = bundle.entries.filter { !finalIDs.contains($0.key) }
            credentialBundle = bundle
        }
        locallyScannedSourceIDs.subtract(finalIDs)
        defaults.set(Array(locallyScannedSourceIDs), forKey: "tv.scannedSourceIDs")
        for target in finalTargets {
            let id = target.source.id
            setCatalogDeletionHold(nil, for: id)
            sourceAuthenticationFailures.remove(id)
            CloudCredentialOwnership.setOwnsChain(false, sourceID: id)
            scanner.invalidateFnMusicClient(sourceID: id)
            let source = target.source
            Task { await StreamResolverRegistry.shared.invalidateSession(for: source) }
        }
        let finalEncodedMarks = restoredAfterPersist.isEmpty
            ? encodedMarks
            : (try? JSONEncoder().encode(Array(marks.values)))
        if let finalEncodedMarks {
            defaults.set(finalEncodedMarks, forKey: Self.clearedMarksKey)
        }
        sourcesRevision &+= 1

        // 7. Delete Keychain credentials AFTER catalog & marks are durably committed.
        //    Any source whose Keychain delete fails loses its clear mark so it stays retryable.
        let keychainOutcomes: [String: Bool] = await Task.detached(priority: .utility) {
            var outcomes: [String: Bool] = [:]
            for target in finalTargets {
                outcomes[target.source.id] = deleteKeychainForSource(target.source.id, target.deletedElsewhere)
            }
            return outcomes
        }.value

        let keychainFailedIDs = finalIDs.filter { keychainOutcomes[$0] != true }
        if !keychainFailedIDs.isEmpty {
            var updatedMarks = recentlyDeletedClearMarks
            for id in keychainFailedIDs { updatedMarks.removeValue(forKey: id) }
            if let reencoded = try? JSONEncoder().encode(Array(updatedMarks.values)) {
                defaults.set(reencoded, forKey: Self.clearedMarksKey)
            }
            sourcesRevision &+= 1
        }

        let clearedCount = finalIDs.count - keychainFailedIDs.count
        let failedCount = ids.count - clearedCount
        plog("🗑️ TV recently deleted cleared=\(clearedCount) failed=\(failedCount) automatic=\(automatic)")
        return (clearedCount, failedCount)
    }
}
#endif
