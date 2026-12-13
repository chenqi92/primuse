#if os(tvOS)
import Foundation
import PrimuseKit

@MainActor
final class TVRecommendationCandidatesCache {
    static let shared = TVRecommendationCandidatesCache()

    struct Key: Equatable {
        let storeID: ObjectIdentifier
        let contentRevision: Int
        let historyRevision: Int
        let limit: Int
        let dayOrdinal: Int
    }

    private var cachedKey: Key?
    // crash-pattern: allow library-array-property 首页推荐候选缓存,上界 `limit`(默认 12 首)
    private var cachedSongs: [Song] = []
    private var worker: Task<[Song], Never>?
    private var workerGeneration = 0

    func clear() {
        cachedKey = nil
        cachedSongs = []
    }

    func candidates(for store: TVStore, limit: Int) async -> [Song] {
        let cappedLimit = max(0, min(limit, 48))
        guard cappedLimit > 0 else { return [] }
        let now = Date()
        let dayOrdinal = Int(Calendar.current.startOfDay(for: now).timeIntervalSinceReferenceDate / 86_400)
        let key = Key(
            storeID: ObjectIdentifier(store),
            contentRevision: store.recommendationRevision,
            historyRevision: store.playHistoryRevision,
            limit: cappedLimit,
            dayOrdinal: dayOrdinal
        )
        if cachedKey == key, !cachedSongs.isEmpty {
            return cachedSongs
        }

        workerGeneration &+= 1
        let generation = workerGeneration
        let previousWorker = worker
        worker = nil
        previousWorker?.cancel()
        if let previousWorker {
            _ = await previousWorker.value
        }
        guard !Task.isCancelled, generation == workerGeneration else {
            return []
        }

        let library = store.library
        let preparedAt = ProcessInfo.processInfo.systemUptime
        let input: MusicDiscoveryEngine.RecommendationInput
        if let host = library.catalogHost, host.revisions.isReadable {
            let recentSongs = library.recentlyPlayedSongs(limit: 12)
            // 播放记录逐条判定音乐要按 id 查歌,放到主线程外做(冷启动首页挑候选时几千条记录在主线程上要卡一阵)。
            let historyEntries = await PlayHistoryStore.shared.musicEntriesOffTheMain()
            let libraryRevision = library.musicSongsRevision
            let excludedSongIDs = library.dislikedSongIDs
            let pendingSnapshot = host.pendingWrites.pendingLookups()
            let maxRows = LibraryScale.maxMaterializedRows
            if let songs = try? await host.reader.read({ dbCatalog -> [Song] in
                let list = try dbCatalog.rowList(.visibleMusic)
                let slice = ContiguousArray(list.rowids.prefix(maxRows))
                let rows = try dbCatalog.songs(rowids: slice)
                return rows.compactMap { row in
                    switch pendingSnapshot[row.id] ?? .unknown {
                    case .deleted: return nil
                    case .present(let updated): return updated
                    case .unknown, .renamed: return row
                    }
                }
            }) {
                input = MusicDiscoveryEngine.RecommendationSnapshot(
                    songs: songs,
                    recentSongs: recentSongs,
                    historyEntries: historyEntries,
                    now: now,
                    libraryRevision: libraryRevision,
                    excludedSongIDs: excludedSongIDs
                ).makeInput()
            } else {
                input = MusicDiscoveryEngine.recommendationInput(in: library, now: now)
            }
        } else {
            input = MusicDiscoveryEngine.recommendationInput(in: library, now: now)
        }
        plog("TV recommendation input ms=\(Int((ProcessInfo.processInfo.systemUptime - preparedAt) * 1000))")
        guard !Task.isCancelled, generation == workerGeneration else {
            return []
        }

        let task = Task.detached(priority: .utility) {
            MusicDiscoveryEngine.dailyRecommendations(
                from: input,
                limit: cappedLimit,
                isCancelled: { Task.isCancelled }
            ).map(\.song)
        }
        worker = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if generation == workerGeneration {
            worker = nil
        }
        guard !Task.isCancelled, generation == workerGeneration else {
            return []
        }
        let nonMusicIDs = library.nonMusicSongIDs
        let filtered = nonMusicIDs.isEmpty ? result : result.filter { !nonMusicIDs.contains($0.id) }
        if store.recommendationRevision == key.contentRevision,
           store.playHistoryRevision == key.historyRevision {
            cachedKey = key
            cachedSongs = filtered
        }
        return filtered
    }
}

extension TVStore {
    /// 首页「最近添加」的专辑:主线程外读好的那一份(`TVHomeAlbumRow`,连同卡片借封面的那首),body 里不扫歌曲表、
    /// 不逐张查库。第一份到之前没有专辑(这一排先只有打头的播放卡片)。
    func recentlyAddedAlbumsForHome(includingExternalSongs: Bool) -> [TVAlbum] {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        let albums = homeLibrarySummaryCache.recentlyAddedRow.albums(
            library: library, includingExternalSongs: includingExternalSongs
        )
        let mapper = albumMapper
        return albums.map(mapper.map)
    }

    func recommendationCandidates(limit: Int = 12) async -> [Song] {
        await TVRecommendationCandidatesCache.shared.candidates(for: self, limit: limit)
    }
}
#endif
