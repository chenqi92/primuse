import Foundation
import PrimuseKit

extension ScanService {
    /// `startFolderTopologyRebuildsIfNeeded` 有没有可能要干活:启动状态还没读完(答不了),或者有启用中的、
    /// 可能要重建目录层级的音乐源(服务端曲库、UPnP、用不透明条目 ID 的网盘)。不读曲库,所以歌曲模型
    /// 不在内存里时也答得出;真要不要重建(源里有没有歌、同步状态缺不缺层级)在曲库发布之后照旧细查。
    func mayNeedFolderTopologyRebuild(sourceStore: SourcesStore) -> Bool {
        guard isStartupStateReady else { return true }
        guard folderTopologyRebuildTask == nil else { return false }
        return sourceStore.sources.contains { source in
            source.isEnabled && !source.isDeleted
                && (source.type.isServerLibrary || source.type == .upnp || source.type.usesOpaqueDirectoryIdentifiers)
        }
    }

    func startFolderTopologyRebuildsIfNeeded(
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?
    ) {
        guard isStartupStateReady else {
            let generation = deferredStartupWorkGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.whenStartupStateReady()
                guard self.deferredStartupWorkGeneration == generation else { return }
                self.startFolderTopologyRebuildsIfNeeded(
                    sourceManager: sourceManager, library: library,
                    sourceStore: sourceStore, scraperService: scraperService
                )
            }
            return
        }
        guard folderTopologyRebuildTask == nil else { return }
        guard !Self.shouldDeferAutomaticServerCatalogWork(
            context: .foregroundResume,
            resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(.foregroundResume) ?? true
        ) else { return }
        let populatedSourceIDs = Set(
            library.songCountsBySourceID().compactMap { sourceID, totalCount -> String? in
                guard totalCount > 0 else { return nil }
                let collectionOnlyCount = CollectionOnlySongStore.shared.songIDs(forSourceID: sourceID).count
                let hasCatalogSongs = totalCount > collectionOnlyCount
                    || (sourceStore.source(id: sourceID)?.songCount ?? 0) > 0
                return hasCatalogSongs ? sourceID : nil
            }
        )
        let sourceIDs = sourceStore.sources
            .filter { source in
                // 用不透明条目 ID 的网盘同样只能从同步状态恢复文件夹层级，
                // 丢了就得靠这里重走一次目录遍历。
                let usesOpaqueTopology = source.type.usesOpaqueDirectoryIdentifiers
                guard source.isEnabled,
                      !source.isDeleted,
                      source.type.isServerLibrary
                        || source.type == .upnp
                        || usesOpaqueTopology,
                      populatedSourceIDs.contains(source.id) else { return false }
                return true
            }
            .map(\.id)
        guard !sourceIDs.isEmpty else { return }

        folderTopologyRebuildGeneration += 1
        let generation = folderTopologyRebuildGeneration
        folderTopologyRebuildTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.folderTopologyRebuildGeneration == generation {
                    self.folderTopologyRebuildTask = nil
                }
            }
            for sourceID in sourceIDs {
                guard !Self.shouldDeferAutomaticServerCatalogWork(
                    context: .foregroundResume,
                    resourcesAllowWork: self.automaticServerCatalogWorkAllowedHandler?(.foregroundResume) ?? true
                ) else { return }
                guard !Task.isCancelled,
                      let source = sourceStore.source(id: sourceID),
                      source.isEnabled,
                      !source.isDeleted,
                      !self.sceneHistory.needsPerson.contains(sourceID),
                      !self.hasActiveOrQueuedScan(for: sourceID) else { continue }
                let sourceScope = MusicSourceScopeFingerprint.make(for: source)
                let launchMode: SourceSyncMode
                if let checkpoint = self.checkpoints[sourceID] {
                    // 已有检查点由自动续扫退避与用户暂停规则统一把关:
                    // 不绕过失败退避窗口,也不用 `.deep` 覆盖已暂存的分页进度或已累计的退避次数。
                    guard !source.type.usesOpaqueDirectoryIdentifiers,
                          checkpoint.canAutomaticallyResume(at: Date()) else { continue }
                    launchMode = .automatic
                } else {
                    guard self.completedEmptyTopologyRebuildScopes[sourceID] != sourceScope else { continue }
                    let state = self.syncStates[sourceID]
                    let worker = Task.detached(priority: .utility) {
                        SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: source.type, state: state)
                    }
                    let needsRebuild = await withTaskCancellationHandler {
                        await worker.value
                    } onCancel: { worker.cancel() }
                    guard needsRebuild,
                          self.syncStates[sourceID]?.scanEpoch == state?.scanEpoch,
                          self.syncStates[sourceID]?.lastSuccessfulSyncAt == state?.lastSuccessfulSyncAt,
                          self.syncStates[sourceID]?.index.count == state?.index.count else { continue }
                    // 这条重建是整库走查(`.deep`),大曲库上要很久:真机诊断里要看得出是它在启动后自己开的扫描。
                    plog("🗂️ \(source.name): folder topology missing (state=\(state == nil ? "none" : "rootless")); rebuilding with a complete walk")
                    launchMode = .deep
                }
                guard !Task.isCancelled,
                      !self.hasActiveOrQueuedScan(for: sourceID),
                      let current = sourceStore.source(id: sourceID), current.isEnabled, !current.isDeleted,
                      MusicSourceScopeFingerprint.make(for: current) == sourceScope,
                      !Self.shouldDeferAutomaticServerCatalogWork(
                        context: .foregroundResume,
                        resourcesAllowWork: self.automaticServerCatalogWorkAllowedHandler?(.foregroundResume) ?? true
                      ) else { continue }
                if let checkpoint = self.checkpoints[sourceID], !checkpoint.canAutomaticallyResume(at: Date()) {
                    continue
                }
                guard self.scanSource(
                    source,
                    mode: launchMode,
                    snapshotExecutionContext: .foregroundResume,
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService
                ) else { continue }
                if let scanTask = self.activeTasks[sourceID] {
                    await scanTask.value
                }
                if launchMode == .deep,
                   self.checkpoints[sourceID] == nil,
                   self.scanStates[sourceID]?.failureMessage == nil,
                   let finishedSource = sourceStore.source(id: sourceID),
                   MusicSourceScopeFingerprint.make(for: finishedSource) == sourceScope {
                    let postState = self.syncStates[sourceID]
                    let stillNeedsRebuild = await Task.detached(priority: .utility) {
                        SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: finishedSource.type, state: postState)
                    }.value
                    if stillNeedsRebuild {
                        self.completedEmptyTopologyRebuildScopes[sourceID] = sourceScope
                    } else {
                        self.completedEmptyTopologyRebuildScopes.removeValue(forKey: sourceID)
                    }
                }
            }
        }
    }

    func pauseFolderTopologyRebuildScheduling() {
        folderTopologyRebuildGeneration += 1
        folderTopologyRebuildTask?.cancel()
        folderTopologyRebuildTask = nil
    }

    nonisolated static func offMainNonPruningCandidateSyncState(
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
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
        startIndex: ScanStartIndex,
        now: Date
    ) async -> SourceSyncState {
        await Task.detached(priority: .utility) {
            ConnectorCatalogSyncStatePolicy.candidateSyncState(
                sourceID: sourceID,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                allowsAuthoritativeCatalogPrune: false,
                baselineCursors: baselineCursors,
                scanIndex: scanIndex,
                nextScanEpoch: nextScanEpoch,
                supportsStatefulRefresh: supportsStatefulRefresh,
                rootIdentities: rootIdentities,
                scanReconciliation: scanReconciliation,
                heldDisappearance: heldDisappearance,
                scanMissingStableKeys: scanMissingStableKeys,
                deletionPlan: deletionPlan,
                previousState: previousState,
                retainsExistingSongID: { id in
                    startIndex.position(of: id).map(startIndex.isLibraryRow(at:)) == true
                },
                now: now
            )
        }.value
    }
}
