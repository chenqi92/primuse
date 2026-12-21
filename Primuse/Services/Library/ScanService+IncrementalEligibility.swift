import Foundation
import PrimuseKit

/// 服务器曲库这一轮能不能只问「自上次以来变了什么」(Jellyfin/Emby 的变化查询、Subsonic 系的专辑账本),
/// 还是要整库分页走一遍。
enum CatalogIncrementalEligibility {
    case incremental(
        connector: any IncrementalSongCatalogConnector,
        previousState: SourceSyncState,
        marker: ServerCatalogSyncMarker
    )
    /// 这一轮整库走查。`reason` 为 nil 的是根本不走分页目录的源,不记日志。
    case completeWalk(reason: String?)
}

extension ScanService {
    /// 判断这一轮走增量还是整库走查;整库走查时记一行原因。四十多万首的库整库走一遍要一个多小时,
    /// 真机诊断里得看得出这一轮为什么没走增量(没有账本、上一轮漂移、点了完整扫描、续扫断点、目录层级缺失……)。
    func catalogIncrementalEligibility(
        source: MusicSource,
        connector: any MusicSourceConnector,
        checkpoint: ScanCheckpoint?,
        mode: SourceSyncMode,
        scopeFingerprint: String
    ) -> CatalogIncrementalEligibility {
        let eligibility = evaluateCatalogIncrementalEligibility(
            source: source, connector: connector, checkpoint: checkpoint, mode: mode, scopeFingerprint: scopeFingerprint
        )
        if case .completeWalk(let reason?) = eligibility {
            plog("🗂️ \(source.name): complete catalogue walk (\(reason))")
        }
        return eligibility
    }

    private func evaluateCatalogIncrementalEligibility(
        source: MusicSource,
        connector: any MusicSourceConnector,
        checkpoint: ScanCheckpoint?,
        mode: SourceSyncMode,
        scopeFingerprint: String
    ) -> CatalogIncrementalEligibility {
        guard source.type.usesPagedCatalogStaging else { return .completeWalk(reason: nil) }
        guard checkpoint?.permitsStatefulRefresh != false else {
            return .completeWalk(reason: "checkpoint forbids stateful refresh")
        }
        guard checkpoint?.subsonicCatalogState == nil else {
            return .completeWalk(reason: "resuming the interrupted walk")
        }
        guard let incrementalConnector = connector as? any IncrementalSongCatalogConnector else {
            return .completeWalk(reason: "no change query for this source")
        }
        guard let previousState = syncStates[source.id] else {
            return .completeWalk(reason: "no committed sync state")
        }
        guard previousState.isUsable(sourceID: source.id, scopeFingerprint: scopeFingerprint) else {
            let detail = previousState.requiresDeepScan ? "deep scan required"
                : previousState.indexBaselineLost ? "index baseline lost"
                : previousState.scopeFingerprint != scopeFingerprint ? "scope changed" : "sync state version"
            return .completeWalk(reason: "sync state unusable: \(detail)")
        }
        guard let marker = previousState.catalogSyncMarker else {
            return .completeWalk(reason: "no sync marker")
        }
        if let refusal = ServerCatalogIncrementalSyncPolicy.refusal(
            mode: mode,
            marker: marker,
            lastFullScanAt: previousState.lastFullScanAt,
            requiresDeepScan: previousState.requiresDeepScan,
            requiresAlbumLedger: source.type.isSubsonicFamily
        ) {
            return .completeWalk(reason: refusal.rawValue)
        }
        // 还有歌在等完整走查确认删除时不走增量：目录没动时这一轮不列 id，会把缺席
        // 读成「都还在」、把攒下的证词清零，Jellyfin/Emby 少了一大批就永远确认不了
        // （#155）。新提交会顺带置 `requiresDeepScan`，这里兜住旧版本写下的状态。
        guard previousState.reconciliation?.kind != .serverCatalogMassDisappearance else {
            return .completeWalk(reason: "removals awaiting a complete walk")
        }
        // 放在最后:要逐条看同步索引里的目录行,前面几项便宜的先挡掉。
        guard !SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: source.type, state: previousState) else {
            return .completeWalk(reason: "folder topology missing")
        }
        return .incremental(connector: incrementalConnector, previousState: previousState, marker: marker)
    }
}
