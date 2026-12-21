import Foundation
import PrimuseKit

/// Subsonic 系完整走查顺带记专辑账本(`SubsonicAlbumLedgerStore`),之后的扫描按专辑增量(见
/// `SubsonicSource+AlbumIncrementalSync.swift`)。账本只在走查开始前读一遍整库专辑指纹、每暂存一页记下这一页的歌
/// 在哪张专辑;提交时同步状态的标记指向这次走查的账本版本,下一次扫描再转正。
extension ScanService {
    /// 测试换成自己的账本(与测试里 `SubsonicSource` 用的同一个)。
    static var subsonicAlbumLedgerForTesting: SubsonicAlbumLedgerStore?

    var subsonicAlbumLedger: SubsonicAlbumLedgerStore? {
        Self.subsonicAlbumLedgerForTesting ?? SubsonicAlbumLedgerStore.shared
    }

    /// 上次提交留下了专辑账本:这个源之后的扫描能按专辑增量。
    func hasSubsonicAlbumLedger(for sourceID: String) -> Bool {
        syncStates[sourceID]?.catalogSyncMarker?.albumLedgerGeneration != nil
    }

    /// 新的暂存会话从第一页开始，专辑列表完整落盘后才允许记录歌曲。
    func beginSubsonicAlbumLedgerWalk(
        source: MusicSource,
        connector: any ResumablePagedSongCatalogConnector,
        generation: Int,
        stageSessionID: String,
        revision: String?
    ) async {
        guard source.type.isSubsonicFamily, let ledger = subsonicAlbumLedger else { return }
        let sourceID = source.id
        guard let provider = connector as? any AlbumLedgerSignatureProviding,
              isCurrentScan(sourceID, generation: generation), !Task.isCancelled else { return }
        do {
            let count = try await provider.recordAlbumListing(
                ledger: ledger, generation: stageSessionID, committed: syncStates[sourceID]?.catalogSyncMarker?.albumLedgerGeneration,
                serverCount: SubsonicAlbumLedgerPlanner.itemCount(fromRevision: revision)
            ) { [weak self] in
                self?.notePagedWorkProgress(sourceID: sourceID, generation: generation)
            }
            if count == nil { plog("Subsonic album ledger: incomplete album listing source=\(sourceID.prefix(8))") }
        } catch {
            if !OperationCancellationPolicy.isCancellation(error) {
                plog("Subsonic album ledger: album listing failed source=\(sourceID.prefix(8)): \(error.localizedDescription)")
            }
        }
    }

    /// 刚暂存的一页:每首歌(服务端 id)在哪张专辑。
    func recordSubsonicAlbumLedgerPage(source: MusicSource, stageSessionID: String, songs: [ConnectorScannedSong]) async {
        guard source.type.isSubsonicFamily, !songs.isEmpty, let ledger = subsonicAlbumLedger else { return }
        let members = songs.map { scanned in
            (songID: SubsonicSongIdentityCarryPolicy.serverSongID(fromPath: scanned.song.filePath) ?? "",
             albumID: scanned.song.serverCatalogAlbum?.id)
        }
        let sourceID = source.id
        do {
            try await Task.detached(priority: .utility) {
                try ledger.recordWalk(sourceID: sourceID, generation: stageSessionID, members: members)
            }.value
        } catch {
            plog("⚠️ Subsonic album ledger: page not recorded source=\(sourceID.prefix(8)): \(error.localizedDescription)")
            try? ledger.invalidateWalk(sourceID: sourceID, generation: stageSessionID)
        }
    }

    /// 完整走查提交时写进标记的账本版本:这次走查从头记全了、没漂移(或漂移了但数对得上,见
    /// `subsonicAlbumLedgerSurvivesDrift`)才有。
    func subsonicAlbumLedgerWalkGeneration(sourceID: String, stageSessionID: String?, driftObserved: Bool) -> String? {
        guard !driftObserved, let stageSessionID, let ledger = subsonicAlbumLedger,
              (try? ledger.openWalkGeneration(sourceID: sourceID)) == stageSessionID else { return nil }
        return stageSessionID
    }

    /// 走查收尾时服务端报的歌数(修订号 `lastScan|count` 里的那个),与这一轮开走时报的、暂存的条目数三者相同才返回。
    nonisolated static func driftVerifiedItemCount(finalRevision: String?, expected: Int, staged: Int) -> Int? {
        guard let final = SubsonicAlbumLedgerPlanner.itemCount(fromRevision: finalRevision),
              final > 0, final == expected, final == staged else { return nil }
        return final
    }

    /// 走查途中服务端重扫过(`lastScan` 变了,算漂移)时,这一次的专辑账本还能不能留下:走查前后服务端报的歌数没变、
    /// 暂存的条目正好这么多、账本记下的歌也这么多(`SubsonicAlbumLedgerStore.walkCountsAgree`)。
    ///
    /// 留下的账本转正后照样拿服务端的歌数对账:期间改过的专辑指纹不同、下一轮逐张重拉,漏记或多记的歌让数对不上、
    /// 退回完整走查。删除仍然只认没漂移的走查。不这样的话,四十多万首、要走一个多小时的库几乎每一轮都会碰上
    /// 服务端定时重扫,账本永远留不下,每一轮都是整库走查。
    func subsonicAlbumLedgerSurvivesDrift(
        source: MusicSource, driftObserved: Bool, stageSessionID: String, verifiedItemCount: Int?
    ) async -> Bool {
        guard driftObserved, source.type.isSubsonicFamily, let verifiedItemCount,
              let ledger = subsonicAlbumLedger else { return false }
        let sourceID = source.id
        let agrees = await Task.detached(priority: .utility) {
            (try? ledger.walkCountsAgree(sourceID: sourceID, generation: stageSessionID, itemCount: verifiedItemCount)) ?? false
        }.value
        if agrees {
            plog("↻ \(source.name): catalogue moved during the walk but \(verifiedItemCount) song(s) match before and after; keeping the album ledger")
        }
        return agrees
    }
}
