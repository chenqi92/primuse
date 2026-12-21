import Foundation
import PrimuseKit

struct SongCatalogChanges: Sendable {
    var upserts: [ConnectorScannedSong]
    // crash-pattern: allow song-id-collection-property transient single-pass server catalogue ID set returned during incremental sync
    var authoritativeSongIDs: Set<String>?
    var hierarchyItems: [SourceSyncIndexedItem]
    var marker: ServerCatalogSyncMarker
    /// 服务端逐个确认没了的歌(本机曲库的歌曲 id)。只有没列全 id 的源(Subsonic 系按专辑增量)用它:
    /// 其余本机认得的歌都算还在,确认没了的才进删除对账。
    // crash-pattern: allow song-id-collection-property 一轮增量里服务端确认删掉的歌,受重拉专辑数上限约束,用完即丢
    var verifiedDeletedSongIDs: Set<String>? = nil
    var upgradedIndex: SourceSyncIndex? = nil

    /// 删除对账要的「服务端此刻还有的歌」:列全了 id 就用列出来的;只确认了个别删除时,本机认得的其余歌都算还在。
    func songIDsStillOnServer(knownSongIDs: Set<String>) -> Set<String> {
        if let authoritativeSongIDs { return authoritativeSongIDs }
        guard let verifiedDeletedSongIDs, !verifiedDeletedSongIDs.isEmpty else { return knownSongIDs }
        return knownSongIDs.subtracting(verifiedDeletedSongIDs)
    }
}

/// A catalogue that can describe what changed since a previous pass instead of re-transferring every row.
protocol IncrementalSongCatalogConnector: ResumablePagedSongCatalogConnector {
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], index: SourceSyncIndex, progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownSongs: [Song], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges
}

extension IncrementalSongCatalogConnector {
    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], index: SourceSyncIndex, progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        try await songCatalogChanges(since: marker, knownEntries: knownEntries, progress: progress)
    }

    func songCatalogChanges(since marker: ServerCatalogSyncMarker, knownEntries: [(id: String, filePath: String)], progress: SongCatalogChangeProgress?) async throws -> SongCatalogChanges {
        try await songCatalogChanges(since: marker, knownSongs: knownEntries.map { Song(id: $0.id, title: "", fileFormat: .mp3, filePath: $0.filePath, sourceID: sourceID) }, progress: progress)
    }
}

/// Reports how far a change pass has got, in rows compared against the
/// catalogue. Finding a deletion means reading the complete id listing, which
/// on a large library is a minute of requests the card would otherwise spend
/// on a motionless label.
typealias SongCatalogChangeProgress = @Sendable (_ checkedCount: Int, _ totalCount: Int) -> Void

/// 完整走查开始前给出整库专辑指纹的连接器(Subsonic 系),走查同时记下每首歌在哪张专辑,
/// 之后的扫描就能按专辑增量(`SubsonicAlbumLedgerStore`)。
protocol AlbumLedgerSignatureProviding: MusicSourceConnector {
    /// 每页写入待定账本，只有完整读到最后一页才返回专辑数。
    func recordAlbumListing(ledger: SubsonicAlbumLedgerStore, generation: String, committed: String?,
                            serverCount: Int?, onPage: AlbumLedgerPageHandler?) async throws -> Int?
}

typealias AlbumLedgerPageHandler = @MainActor @Sendable () -> Void

/// 完整走查开始前已经拿到整库专辑补全信息的连接器，可在分页预览阶段直接套用补全，避免收尾提交把整库重写第二遍。
protocol PreviewCatalogEnrichmentProviding: ServerCatalogEnrichingConnector {
    func readyCatalogEnrichment(scanID: UUID) async -> ServerCatalogEnrichment?
}
