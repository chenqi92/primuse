import Foundation

/// 「下载整个文件夹」在歌曲模型不在内存里时要下的歌(U12):整棵子树的行号(文件夹索引的先后),按页物化,
/// 用同一套规则挑能下载的(`FolderOfflineDownloadRequest`:这个源里的、`OfflineDownloadActionPolicy.allowsDownload`、
/// 同一首只要第一次),只留挑中的行号(4 字节一首)。歌由下载那一轮按页再取,内存里不摆整个文件夹的 `[Song]`。
/// 挑中的个数就是确认框里的那个数。
public enum FolderOfflineDownloadPlan {
    /// 挑中的歌的行号,先后同 `FolderOfflineDownloadRequest(nodeID:index:…)` 给的歌。一页至多 `pageSize` 首。
    /// 读目录出错、取消时抛出(答不了,不是「没有能下载的」)。
    public static func rowids(
        nodeID: LibraryFolderNodeID,
        index: LibraryFolderIndex,
        source: MusicSource?,
        cloudBackedLocalSourceIDs: Set<String> = [],
        catalog: LibraryCatalog,
        pageSize: Int = LibraryScale.maxMaterializedRows,
        isCancelled: () -> Bool = { false }
    ) throws -> ContiguousArray<Int32> {
        let subtree = try LibraryFolderCatalogSongOrder.rowids(
            in: nodeID, scope: .descendants, index: index, catalog: catalog, isCancelled: isCancelled
        )
        // 目录版分区里一行一个 id,不会重复;内存版分区(Apple Music 虚拟集合)同一首可能在几个集合里,按行号去重
        // (行号与 id 一一对应,同按 id 去重)。
        var seen: Set<Int32>? = index.isCatalogBacked(sourceID: nodeID.sourceID) ? nil : []
        var planned = ContiguousArray<Int32>()
        let size = max(1, min(pageSize, LibraryScale.maxMaterializedRows))
        var start = 0
        while start < subtree.count {
            if isCancelled() { throw CancellationError() }
            let end = min(subtree.count, start + size)
            let chunk = subtree[start..<end]
            let songs = try catalog.songsByRowid(Array(chunk))
            for rowid in chunk {
                guard let song = songs[rowid] else { continue }
                if seen != nil, seen?.insert(rowid).inserted == false { continue }
                guard song.sourceID == nodeID.sourceID,
                      OfflineDownloadActionPolicy.allowsDownload(
                        for: song, source: source, cloudBackedLocalSourceIDs: cloudBackedLocalSourceIDs
                      ) else { continue }
                planned.append(rowid)
            }
            start = end
        }
        return planned
    }
}
