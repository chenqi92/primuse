import Foundation

/// 通用连接器走查(`scanConnectorSource`)收尾时构造已提交同步状态(`SourceSyncState`)的规则。
///
/// 当走查在途中观测到目录漂移、单书详情展开超时跳过(`AudiobookshelfSource` 的 `skippedItems > 0`)
/// 或回退到无强修订保证的走查(`allowsAuthoritativeCatalogPrune == false`)时,本轮只增改不删歌,
/// 但已走通的目录层级(`hierarchy-root:` / `hierarchy-folder:` / `hierarchy-song:`)仍须合并上一份
/// 未被删掉歌曲的目录节点后一并落盘:
/// - 否则 `syncStates[sourceID]` 留空会让下次启动的 `startFolderTopologyRebuildsIfNeeded`
///   每次都误判缺失目录拓扑,在用户未开启「自动刷新」时反复触发整库深扫;
/// - 同时保留原有的增量游标、删除证词与 `requiresDeepScan = true`,避免把不完整走查当成删歌或增量基线,
///   也不会在文件夹视图里弄丢本轮因超时跳过的旧书目录。
public enum ConnectorCatalogSyncStatePolicy {
    public static func mergedIndexForNonPruningWalk(
        walkedIndex: SourceSyncIndex,
        previousIndex: SourceSyncIndex?,
        retainsExistingSongID: (String) -> Bool
    ) -> SourceSyncIndex {
        guard let previousIndex, !previousIndex.isEmpty else {
            return walkedIndex
        }
        var merged = walkedIndex
        var didMutate = false

        for (key, entry) in previousIndex {
            guard !entry.isDirectory, !entry.songIDs.isEmpty else { continue }
            guard !walkedIndex.contains(key: key) else { continue }
            let stillInLibrary = entry.songIDs.contains { songID in
                !walkedIndex.contains(key: "hierarchy-song:\(songID)")
                    && retainsExistingSongID(songID)
            }
            guard stillInLibrary else { continue }
            didMutate = true
            merged[key] = entry
            copyAncestorDirectories(
                startingFrom: entry.parentPath,
                from: previousIndex,
                into: &merged
            )
        }

        if !merged.hasDirectoryEntries, previousIndex.hasDirectoryEntries {
            previousIndex.forEachDirectoryEntry { key, directory in
                guard directory.parentPath == nil, key.hasPrefix("hierarchy-root:") else { return }
                didMutate = true
                merged[key] = directory
            }
        }
        return didMutate ? merged : walkedIndex
    }

    private static func copyAncestorDirectories(
        startingFrom initialParentPath: String?,
        from previousIndex: SourceSyncIndex,
        into merged: inout SourceSyncIndex
    ) {
        var currentParentPath = initialParentPath
        var visitedPaths: Set<String> = []
        while let parentPath = currentParentPath, !parentPath.isEmpty {
            guard visitedPaths.insert(parentPath).inserted else { break }
            guard let found = findDirectory(atPath: parentPath, in: previousIndex) else { break }
            if !merged.contains(key: found.key) {
                merged[found.key] = found.item
            }
            currentParentPath = found.item.parentPath
        }
    }

    private static func findDirectory(
        atPath path: String,
        in index: SourceSyncIndex
    ) -> (key: String, item: SourceSyncIndexedItem)? {
        let candidateKeys = [
            "hierarchy-folder:\(path)",
            "hierarchy-root:\(path)",
            path,
            "path:\(path.lowercased())",
        ]
        for key in candidateKeys {
            if let item = index[key], item.isDirectory {
                return (key, item)
            }
        }
        return nil
    }

    public static func candidateSyncState(
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        allowsAuthoritativeCatalogPrune: Bool,
        baselineCursors: [String: String],
        scanIndex: SourceSyncIndex,
        nextScanEpoch: Int64,
        supportsStatefulRefresh: Bool,
        rootIdentities: [SourceSyncRootIdentity],
        scanReconciliation: SourceSyncReconciliation?,
        heldDisappearance: SourceSyncReconciliation?,
        scanMissingStableKeys: [String: Int],
        deletionPlan: ServerCatalogDeletionConfirmationPolicy.Plan?,
        previousState: SourceSyncState?,
        retainsExistingSongID: (String) -> Bool,
        now: Date = Date()
    ) -> SourceSyncState {
        guard !allowsAuthoritativeCatalogPrune else {
            return SourceSyncState(
                sourceID: sourceID,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                cursors: baselineCursors,
                index: scanIndex,
                pendingDirectories: [],
                scanEpoch: nextScanEpoch,
                requiresDeepScan: (supportsStatefulRefresh && baselineCursors.isEmpty)
                    || heldDisappearance != nil,
                lastFullScanAt: now,
                lastSuccessfulSyncAt: now,
                identityAliases: previousState?.identityAliases ?? [:],
                rootIdentities: rootIdentities,
                reconciliation: scanReconciliation ?? heldDisappearance,
                missingStableKeys: scanMissingStableKeys,
                missingCatalogSongIDs: deletionPlan?.missingCounts ?? [:],
                deletionEvidenceRevision: deletionPlan?.evidenceRevision
            )
        }

        let mergedIndex = mergedIndexForNonPruningWalk(
            walkedIndex: scanIndex,
            previousIndex: previousState?.index,
            retainsExistingSongID: retainsExistingSongID
        )
        return SourceSyncState(
            sourceID: sourceID,
            scopeFingerprint: scopeFingerprint,
            identityScopeFingerprint: identityScopeFingerprint,
            cursors: previousState?.cursors ?? [:],
            index: mergedIndex,
            pendingDirectories: [],
            scanEpoch: nextScanEpoch,
            requiresDeepScan: true,
            lastFullScanAt: previousState?.lastFullScanAt,
            lastSuccessfulSyncAt: now,
            identityAliases: previousState?.identityAliases ?? [:],
            rootIdentities: rootIdentities.isEmpty ? (previousState?.rootIdentities ?? []) : rootIdentities,
            reconciliation: previousState?.reconciliation,
            missingStableKeys: previousState?.missingStableKeys ?? [:],
            missingCatalogSongIDs: previousState?.missingCatalogSongIDs ?? [:],
            deletionEvidenceRevision: previousState?.deletionEvidenceRevision
        )
    }

    /// 自动续扫或拓扑重建重开一份不复用半途进度的检查点(如非分页整库原子提交源、自动 `.deep` 重建)时,
    /// 保留同作用域旧检查点已累计的失败次数,让连续自动失败按指数退避递增而不是每次重置回首次退避。
    /// 用户主动在前台点击扫描时清零。
    public static func automaticRetryFailureCountToCarry(
        contextIsUserInitiated: Bool,
        resumedCheckpoint: ScanCheckpoint?,
        matchingScopeCheckpoint: ScanCheckpoint?
    ) -> Int {
        guard !contextIsUserInitiated, resumedCheckpoint == nil else { return 0 }
        return max(0, matchingScopeCheckpoint?.automaticResumeFailureCount ?? 0)
    }
}
