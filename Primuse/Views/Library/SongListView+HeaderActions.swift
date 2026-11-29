import Foundation
import PrimuseKit

/// 歌曲页页头动作(Mac「加入歌单」「刮削缺失元数据」「导出 M3U8 / JSON」)需要的批量可见歌曲解析(U13)。
///
/// - 播放类的「全部加入队列」「下一首播放」直接走 `AudioPlayerService` 的 `appendToQueue(queueIDs:)` /
///   `insertNextInQueue(queueIDs:)`,只物化一窗并把剩余 id 放进 `QueueContinuation`;
/// - 确实要拿到 `[Song]` 的动作(导出歌单文件、批量加入歌单、批量刮削)在主线程外分批读目录(每批 `<= 1,000`,
///   不超过 `LibraryScale.maxMaterializedRows`),不再在主线程逐个调 `unobservedVisibleSong(id:)`;
/// - 目录此刻答不了时走一次 `.userAction` 占用把歌曲模型装回来再取,绝不把答不了当成空列表导出。
enum SongListHeaderSongs {
    /// 单次向目录批量物化的上限(`<= 1,000`,远低于 `LibraryScale.maxMaterializedRows`)。
    static let catalogBatchSize = 1_000

    #if DEBUG
    /// 测试开关:模拟曲库目录此刻无法回答页头批量读取。
    nonisolated(unsafe) static var catalogRefusesForTesting = false
    #endif

    /// 按给定 `ids` 顺序在主线程外取出可见歌曲(含重复项,跳过不可见或当 `playableOnly` 为真时不可播的项)。
    /// 返回 nil 表示歌曲模型不在内存里、目录答不了且占用模型也超时了:调用方应当放弃本次动作,不当成空列表。
    @MainActor
    static func resolveVisibleSongs(
        ids: [String],
        playableOnly: Bool,
        in library: MusicLibrary,
        holdTimeout: Duration = SongModelArrayRead.defaultTimeout
    ) async -> [Song]? {
        guard !ids.isEmpty else { return [] }
        if library.isReady {
            return await resolveInMemory(ids: ids, playableOnly: playableOnly, library: library)
        }
        if library.launchMayPublishWithoutTheSongModel, !library.isUsable {
            _ = await library.whenUsable(timeout: holdTimeout)
        }
        if !library.isReady,
           library.songModelResidencyEnabled,
           let fromCatalog = await resolveFromCatalog(ids: ids, playableOnly: playableOnly, library: library) {
            return fromCatalog
        }
        if library.isReady {
            return await resolveInMemory(ids: ids, playableOnly: playableOnly, library: library)
        }
        guard !Task.isCancelled,
              let hold = await SongModelArrayRead.hold(library, reason: .userAction, timeout: holdTimeout) else {
            return nil
        }
        defer { hold.end() }
        plog("📚 songs header batch: catalog could not answer; resolved \(ids.count) ids under a hold")
        return await resolveInMemory(ids: ids, playableOnly: playableOnly, library: library)
    }

    @MainActor
    private static func resolveInMemory(
        ids: [String],
        playableOnly: Bool,
        library: MusicLibrary
    ) async -> [Song] {
        // crash-pattern: allow legacy-library-api 模型在内存里(或刚在占用下装回来)时在主线程外按快照批量解析显式动作
        let lookup = library.visibleSongLookup()
        return await Task.detached(priority: .userInitiated) {
            ids.compactMap { id in
                guard let song = lookup.song(id: id), !playableOnly || song.isPlayable else { return nil }
                return song
            }
        }.value
    }

    @MainActor
    private static func resolveFromCatalog(
        ids: [String],
        playableOnly: Bool,
        library: MusicLibrary
    ) async -> [Song]? {
        #if DEBUG
        if catalogRefusesForTesting { return nil }
        #endif
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return nil }
        let batchSize = catalogBatchSize
        let fetched = await Task.detached(priority: .userInitiated) {
            Result {
                try catalog.readingOneVersion { read -> [Song]? in
                    let unique = Array(Set(ids))
                    var byID: [String: Song] = [:]
                    byID.reserveCapacity(unique.count)
                    var start = 0
                    while start < unique.count {
                        guard !Task.isCancelled else { return nil }
                        let end = min(unique.count, start + batchSize)
                        let chunk = Array(unique[start..<end])
                        let resolved = try read.queueWindowSongs(ids: chunk, playableOnly: playableOnly)
                        for (id, song) in resolved where byID[id] == nil {
                            byID[id] = song
                        }
                        start = end
                    }
                    return ids.compactMap { byID[$0] }
                }.value
            }
        }.value
        switch fetched {
        case .success(let songs?):
            let disabled = library.disabledPlaybackSourceIDs
            return songs.compactMap { song in
                guard !disabled.contains(song.sourceID), !playableOnly || song.isPlayable else { return nil }
                return library.admittedOutsideTheModel(song)
            }
        case .success(nil):
            return nil
        case .failure(let error):
            plog("📚 songs header batch: catalog read failed (\(error))")
            return nil
        }
    }
}
