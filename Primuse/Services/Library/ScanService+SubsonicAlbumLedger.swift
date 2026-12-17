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

    /// 完整走查提交时写进标记的账本版本:这次走查从头记全了、没漂移才有。
    func subsonicAlbumLedgerWalkGeneration(sourceID: String, stageSessionID: String?, driftObserved: Bool) -> String? {
        guard !driftObserved, let stageSessionID, let ledger = subsonicAlbumLedger,
              (try? ledger.openWalkGeneration(sourceID: sourceID)) == stageSessionID else { return nil }
        return stageSessionID
    }
}
