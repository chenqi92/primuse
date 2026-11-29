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
    /// 不在时(S7f)由曲库目录作答:修正的候选只在路径里没有斜杠的行里(整首歌按 id 取,修正的目标路径上已有的行
    /// 照样拦住修正),修正过的记成开始时的样子;累积表的开头那一段就是目录的开始索引。只给不交终态快照的文件走查用;
    /// 服务器目录的扫描(`SongScanningConnector`)照旧按数组。
    func walkStart(
        _ songs: [Song], catalog: ScanExistingSongsFromCatalog?, shadow: ScanExistingSongsCatalogShadow?
    ) async throws -> WalkStart {
        var repairs: Set<String> = []
        let root = try await connector.fileMutationRootPath()
        if let catalog, !(connector is any SongScanningConnector) {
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
