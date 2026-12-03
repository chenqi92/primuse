#if os(tvOS)
import Foundation
import Observation
import PrimuseKit

/// 首页「最近添加」那一排的专辑 id。
///
/// 排法要对 `song` 表做一次全表游标扫描(`recentlyAddedAlbumBrowseKeys`)。以前缓存一失效,首页的下一个 body
/// 就在主线程上同步扫。现在:本次运行里第一次(还没有任何答案)照旧同步读,之后目录变了先显示上一次的
/// 答案,新答案由首页的 `.task` 在主线程外读好、按目录修订令牌记下,再让首页重画。读失败保持上一次的答案。
@MainActor
@Observable
final class TVRecentlyAddedAlbums {
    /// 新答案落地加一(首页读它来重画)。
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var answer: Answer?

    init() {}
}

extension TVRecentlyAddedAlbums {
    static let shared = TVRecentlyAddedAlbums()

    struct Answer {
        let host: ObjectIdentifier
        let includesExternal: Bool
        let token: UInt64
        // crash-pattern: allow library-array-property 最近添加的专辑缓存,至多 `limit`(12)张
        let albums: [Album]

        var ids: [String] { albums.map(\.id) }
    }

    /// 限数(与 `TVStore.recentlyAddedAlbums(includingExternalSongs:)` 同样的 12)。
    static let limit = 12

    /// 目录令牌:目录可读时用 `revisions.songs`(见 `TVCatalogBrowseListsKey`),否则 nil(只能同步读)。
    static func token(of library: MusicLibrary) -> UInt64? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return host.revisions.songs
    }

    func albums(library: MusicLibrary, includingExternalSongs: Bool) -> [Album] {
        _ = revision
        guard let host = library.catalogHost, let token = Self.token(of: library) else {
            return synchronousAlbums(library, includingExternalSongs)
        }
        let hostID = ObjectIdentifier(host)
        if let answer, answer.host == hostID, answer.includesExternal == includingExternalSongs {
            return answer.albums
        }
        let albums = synchronousAlbums(library, includingExternalSongs)
        answer = Answer(host: hostID, includesExternal: includingExternalSongs, token: token, albums: albums)
        return albums
    }

    func ids(library: MusicLibrary, includingExternalSongs: Bool) -> [String] {
        albums(library: library, includingExternalSongs: includingExternalSongs).map(\.id)
    }

    private func synchronousAlbums(_ library: MusicLibrary, _ includingExternalSongs: Bool) -> [Album] {
        library.recentlyAddedAlbums(limit: Self.limit, includingExternalSongs: includingExternalSongs)
    }

    /// 答案对不上当前令牌时在主线程外重读(同 `MusicLibrary.recentlyAddedAlbums` 的两步)。被取消或读失败时不动。
    func refresh(library: MusicLibrary, includingExternalSongs: Bool) async {
        guard let host = library.catalogHost, let token = Self.token(of: library) else { return }
        let hostID = ObjectIdentifier(host)
        if let answer, answer.host == hostID, answer.includesExternal == includingExternalSongs, answer.token == token {
            return
        }
        #if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
        #endif
        let limit = Self.limit
        let albums: [Album]
        do {
            albums = try await host.reader.read { catalog -> [Album] in
                let browse = try catalog.recentlyAddedAlbumBrowseKeys(includingExternalSongs: includingExternalSongs)
                let capped = Array(browse.keys.prefix(limit))
                guard !capped.isEmpty else { return [] }
                return try catalog.albums(keys: capped, visibleCounts: true).compactMap { $0 }
            }
        } catch {
            plog("TV recently added albums load failed, keeping the last answer (\(error))")
            return
        }
        guard !Task.isCancelled, Self.token(of: library) == token else { return }
        answer = Answer(host: hostID, includesExternal: includingExternalSongs, token: token, albums: albums)
        revision &+= 1
        #if DEBUG
        plog("TV tv.recentlyAdded.load albums=\(albums.count) ms=\(Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000))")
        #endif
    }
}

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
            let historyEntries = PlayHistoryStore.shared.musicEntries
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
    /// 首页「最近添加」的专辑(直接映射缓存好的 `Album`,不在每次重画时逐张查库)。
    func recentlyAddedAlbumsForHome(includingExternalSongs: Bool) -> [TVAlbum] {
        _ = libraryContentRevision
        _ = albumArtworkPaletteRevision
        let albums = TVRecentlyAddedAlbums.shared.albums(library: library, includingExternalSongs: includingExternalSongs)
        let mapper = albumMapper
        return albums.map(mapper.map)
    }

    func recommendationCandidates(limit: Int = 12) async -> [Song] {
        await TVRecommendationCandidatesCache.shared.candidates(for: self, limit: limit)
    }
}
#endif
