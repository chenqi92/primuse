import Foundation
import PrimuseKit

// MARK: - 走查开头的「这个源扫描开始时已有的歌」

extension ConnectorScanner {
    /// 走查开头定下的几样:已有的歌(旧根目录修正过)、经它问的 `existing`、与它共用开头那一份的累积表、修正过的 id。
    struct WalkStart {
        // crash-pattern: allow library-array-property 一轮走查里的局部值,就是调用方交来的这个源的歌(目录作答时为空),走查结束即放掉
        let songs: [Song]
        let existing: ScanExistingSongs
        let accumulator: ScanSongAccumulator
        let pendingRootRepairs: Set<String>
    }

    #if DEBUG
    /// 测试:新行的入库时刻(几个库先后扫同一棵树时要一样)。nil 时就是此刻。
    nonisolated(unsafe) static var dateAddedForNewRowsForTesting: Date?
    #endif

    /// 走查新建的行的入库时刻:此刻(测试可以定下一个固定的时刻)。
    nonisolated static func dateAddedForNewRow() -> Date {
        #if DEBUG
        if let date = dateAddedForNewRowsForTesting { return date }
        #endif
        return Date()
    }

    /// 歌曲模型在内存里时(`catalog` 为 nil)照原来的做法:交来的歌先做旧根目录修正,再建按 id 问的表与累积表。
    /// 不在时(S7f/S7g)由曲库目录作答:文件走查与不向连接器传整库数组的服务器走查共用开始索引与累积表;
    /// 要向连接器直接传已有歌曲数组的(`ExistingSongAwareScanningConnector`)照旧按数组。
    func walkStart(
        _ songs: [Song], catalog: ScanExistingSongsFromCatalog?, shadow: ScanExistingSongsCatalogShadow?
    ) async throws -> WalkStart {
        var repairs: Set<String> = []
        let root = try await connector.fileMutationRootPath()
        if let catalog {
            _ = SourceFileMovePlan.repairingLegacyRootMoves(in: catalog.rootRepairInput(root: root), root: root) {
                repairs.insert($0.id)
                catalog.overrideStartState($0)
            }
            let existing = ScanExistingSongs(catalog: catalog)
            return WalkStart(
                songs: [], existing: existing, accumulator: ScanSongAccumulator(catalog: existing), pendingRootRepairs: repairs
            )
        }
        let repaired = SourceFileMovePlan.repairingLegacyRootMoves(in: songs, root: root) {
            repairs.insert($0.id)
            shadow?.overrideStartState($0)
        }
        let existing = ScanExistingSongs(
            repaired, sourceID: sourceID, matchesOriginalPaths: !(connector is any SongScanningConnector), shadow: shadow
        )
        return WalkStart(songs: repaired, existing: existing, accumulator: ScanSongAccumulator(repaired), pendingRootRepairs: repairs)
    }
}

// MARK: - 服务器又列出一首库里已有的歌

extension ConnectorScanner {
    /// 这首歌的音频换过没有。有声书服务器的章节有自己的认法：书改过名字、换过封面都不算（`ServerChapterFilePolicy`）。
    func serverFileReplaced(existing: Song, incoming: Song) -> Bool {
        ServerChapterFilePolicy.isReplaced(existing: existing, incoming: incoming)
            ?? songContentChanged(existing: existing, incoming: incoming)
    }

    /// 音频没换的那一行按这次列出来的更新。章节用服务器目录共用的合并：名字、封面、先后跟着服务器，版本留原来的 ——
    /// 离线副本按版本认文件，版本一换，保持离线的章节就要重新下载。
    func refreshedServerRow(existing: Song, incoming: Song) -> Song {
        ServerChapterFilePolicy.applies(to: incoming)
            ? ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
            : refreshServerMetadata(existing: existing, incoming: incoming)
    }
}

struct SongScanListing: Sendable {
    let songs: AsyncThrowingStream<ConnectorScannedSong, Error>
    var pictures = LocalArtistPictures()
}

extension ConnectorScanner {
    func songListing(
        _ source: any SongScanningConnector, from directory: String, existingSongs: [Song],
        existingCatalog: ScanExistingSongsFromCatalog?, scanStartedAt: Date
    ) async throws -> SongScanListing {
        if let local = source as? LocalFileSource {
            if let existingCatalog {
                return try await local.scanListing(from: directory, existingCatalog: existingCatalog, scanStartedAt: scanStartedAt)
            }
            return try await local.scanListing(from: directory, existingSongs: existingSongs, scanStartedAt: scanStartedAt)
        }
        if let aware = source as? any ExistingSongAwareScanningConnector {
            if let existingCatalog {
                return try await SongScanListing(songs: aware.scanSongs(from: directory, existingCatalog: existingCatalog, scanStartedAt: scanStartedAt))
            }
            return try await SongScanListing(songs: aware.scanSongs(from: directory, existingSongs: existingSongs, scanStartedAt: scanStartedAt))
        }
        return try await SongScanListing(songs: source.scanSongs(from: directory))
    }
}
