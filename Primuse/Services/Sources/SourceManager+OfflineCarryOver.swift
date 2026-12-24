import Foundation
import PrimuseKit

/// 一首歌换了位置前后的两行。重扫后按新路径重新入库的，两行的 id 不同。
typealias SongFileMove = (previous: Song, current: Song)

extension SourceManager {
    /// 换了扫描目录，整源重扫把旧路径上的歌移除、把同一批文件按新路径重新入库。
    /// 已经下载的那份没有变，跟着搬到新路径名下；收藏和歌单由曲库按歌曲身份带过去，这里只管文件。
    func carryOfflineFiles(ofRemoved songs: [Song]) {
        guard !songs.isEmpty, catalogReaderProvider() != nil else { return }
        enqueuePathKeyedCacheReconciliation { await $0.offlineCarryOverMoves(ofRemoved: songs) }
    }

    private func offlineCarryOverMoves(ofRemoved songs: [Song]) async -> [SongFileMove] {
        let held = await AudioCacheManager.shared.pinnedRelativePaths()
        guard !held.isEmpty, let reader = catalogReaderProvider() else { return [] }
        let downloaded = songs.filter { held.contains(audioCacheRelativePath(for: $0)) }
        guard !downloaded.isEmpty else { return [] }
        // 移除通知发出时，同一批新行可能还排在目录的写入队列里。
        await catalogCatchUp()
        var moves: [SongFileMove] = []
        for (sourceID, removed) in Dictionary(grouping: downloaded, by: \.sourceID) {
            guard let present = try? await reader.songsNamedLike(removed, sourceID: sourceID) else { continue }
            let destinations = OfflineFileCarryOverPolicy.destinations(
                removed: removed.map { .init($0) }, present: present.map { .init($0) }
            )
            let presentByPath = Dictionary(present.map { ($0.filePath, $0) }, uniquingKeysWith: { first, _ in first })
            var movedPaths = Set<String>()
            for song in removed where movedPaths.insert(song.filePath).inserted {
                guard let path = destinations[song.filePath], let current = presentByPath[path] else { continue }
                moves.append((song, current))
            }
            plog("📥 offline files after a rescan: downloaded=\(removed.count) carried=\(movedPaths.count { destinations[$0] != nil })")
        }
        return moves
    }
}

private extension LibraryCatalogReader {
    /// 同一个源里与这些歌同文件名、同大小，又不在它们原来位置上的歌。先只比路径，命中了才取整行。
    func songsNamedLike(_ removed: [Song], sourceID: String) async throws -> [Song] {
        let names = Set(removed.map { ($0.filePath as NSString).lastPathComponent })
        let sizes = Set(removed.map(\.fileSize)), gone = Set(removed.map(\.filePath))
        return try await read { catalog in
            var rowids: [Int32] = []
            try catalog.forEachSongIdentity(.source(sourceID)) { rowid, _, path in
                guard let slash = path.lastIndex(of: "/") else { return true }
                if names.contains(String(path[path.index(after: slash)...])), !gone.contains(path) { rowids.append(rowid) }
                return true
            }
            var result: [Song] = []
            for start in stride(from: 0, to: rowids.count, by: LibraryScale.maxMaterializedRows) {
                let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
                result += try catalog.songs(rowids: Array(rowids[start..<end])).filter { sizes.contains($0.fileSize) }
            }
            return result
        }
    }
}
