import Foundation
import Observation
import os
import PrimuseKit

// MARK: - 歌单列表与每张歌单的可见歌数:按 id 读目录的那几步也能在主线程外做(DL9)

/// 歌单列表(停用源藏起哪些歌单)与每张歌单的可见歌数都要按 id 读曲库目录(`LibraryCatalogSongLookup.sourceIDs`)。
/// 视图在主线程上问(`playlists`、`songCount(forPlaylist:)`,有缓存);后台读者用 `playlistsOffTheMain()`、
/// `songCountsOffTheMain(forPlaylists:)`:主线程上只取成员 id、停用源、缓存键这些内存里的东西,读目录在全局队列上做,
/// 回到主线程再按本机移除筛、记缓存,答案与主线程上那两个相同。
/// 真机 37 万首:退到后台后 Spotlight 在主线程上逐张歌单数可见歌数,主线程被卡 5.7 秒,随后进程被系统结束。
extension MusicLibrary {
    struct PlaylistVisibleSummary {
        let key: PlaylistVisibleSummaryKey
        let count: Int
        let firstSongID: String?
    }

    /// 一张歌单可见成员的缓存键:成员、可见索引与目录、本地节目各自的版本。
    struct PlaylistVisibleSummaryKey: Equatable, Sendable {
        let membershipRevision: UInt64
        let visibleIndexGeneration: UInt64
        let localPodcastRevision: UInt64
    }

    /// 按 id 读目录得到的、一张歌单在启用源里的成员(按成员顺序)。有本机移除的歌时连整首一起读出(与 `enabledIDs`
    /// 一一对应),留给主线程按身份筛。
    struct PlaylistMemberRead: Sendable {
        let enabledIDs: [String]
        let rows: [Song?]?
    }

    /// 一张歌单停用源藏不藏要看的:文件夹歌单绑着的源,其余看成员。
    struct DisabledSourcePlaylistCandidate: Sendable {
        let id: String
        let folderSourceID: String?
        let members: [String]
    }

    #if DEBUG
    /// 测试:设成空数组之后每次按 id 读歌单成员所在的源记一笔(哪个目录、是不是在主线程上);nil 时不记。
    nonisolated static let playlistMemberReadsOnMainForTesting = OSAllocatedUnfairLock<[(catalog: String, onMain: Bool)]?>(
        initialState: nil
    )

    nonisolated static func notePlaylistMemberRead(_ lookup: LibraryCatalogSongLookup) {
        let isMain = Thread.isMainThread, catalog = lookup.catalog.path
        playlistMemberReadsOnMainForTesting.withLock { $0?.append((catalog, isMain)) }
    }
    #endif

    var playlistVisibleSummaryKey: PlaylistVisibleSummaryKey {
        PlaylistVisibleSummaryKey(
            membershipRevision: playlistMembershipRevision,
            visibleIndexGeneration: visibleSongIndexGeneration &+ UInt64(bitPattern: catalogHost?.revisions.catalogRevision ?? 0),
            localPodcastRevision: localPodcastContentRevision
        )
    }

    /// 记着的、还对得上 `key` 的那份。
    func currentPlaylistVisibleSummary(_ playlistID: String, key: PlaylistVisibleSummaryKey) -> PlaylistVisibleSummary? {
        guard let cached = playlistVisibleSummaries[playlistID], cached.key == key else { return nil }
        return cached
    }

    /// 算出的可见成员记成这张歌单的那份;`visible` 为 nil(目录答不了)时数作 0、不记。
    func recordPlaylistVisibleSummary(
        _ playlistID: String, visible: [String]?, key: PlaylistVisibleSummaryKey
    ) -> PlaylistVisibleSummary {
        let summary = PlaylistVisibleSummary(key: key, count: visible?.count ?? 0, firstSongID: visible?.first)
        if visible != nil { playlistVisibleSummaries[playlistID] = summary }
        return summary
    }

    /// 这些成员里可见的(停用源里的、本机移除的不算),按成员顺序;nil:目录此刻答不了。
    func visibleMemberIDsOutsideTheModel(_ ids: [String]) -> [String]? {
        guard !ids.isEmpty else { return [] }
        guard let lookup = lookupOutsideTheModel else { return nil }
        do {
            return visibleMemberIDs(from: try Self.readPlaylistMembers(
                ids, lookup: lookup, disabled: preparingDisabledSourceIDs ?? disabledSourceIDs,
                readsRows: !deviceLocalExcludedSongIdentities.isEmpty
            ))
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 读目录(哪个线程都行):这些 id 各在哪个源,去掉不在曲库里的与停用源里的;`readsRows` 时把留下的整首读出来。
    nonisolated static func readPlaylistMembers(
        _ ids: [String], lookup: LibraryCatalogSongLookup, disabled: Set<String>, readsRows: Bool
    ) throws -> PlaylistMemberRead {
        #if DEBUG
        notePlaylistMemberRead(lookup)
        #endif
        let sources = try lookup.sourceIDs(ids: ids)
        let enabled = zip(ids, sources).compactMap { id, source -> String? in
            guard let source, !disabled.contains(source) else { return nil }
            return id
        }
        guard readsRows, !enabled.isEmpty else { return PlaylistMemberRead(enabledIDs: enabled, rows: nil) }
        return PlaylistMemberRead(enabledIDs: enabled, rows: try lookup.songs(ids: enabled))
    }

    /// 读出的整首按本机移除筛(同 `storedSongsOutsideTheModel` 里的 `admittedOutsideTheModel`)。
    func visibleMemberIDs(from read: PlaylistMemberRead) -> [String] {
        guard let rows = read.rows else { return read.enabledIDs }
        return zip(read.enabledIDs, rows).compactMap { id, row in admittedOutsideTheModel(row) == nil ? nil : id }
    }

    /// 记着的、还对得上的可见首数(同 `songCount(forPlaylist:)`);没记着时为 nil,不读目录。
    func knownSongCount(forPlaylist playlistID: String) -> Int? {
        currentPlaylistVisibleSummary(playlistID, key: playlistVisibleSummaryKey)?.count
    }

    /// 这些歌单各有几首可见的歌,同 `songCount(forPlaylist:)`(目录答不了的数作 0、不记缓存)。缓存对得上的当场答,
    /// 其余的按 id 读目录在全局队列上做。nil:任务被取消(没数完的不当成 0 交出去)。
    func songCountsOffTheMain(forPlaylists playlistIDs: [String]) async -> [String: Int]? {
        let key = playlistVisibleSummaryKey
        var counts: [String: Int] = [:]
        var asked: [(id: String, members: [String])] = []
        var seen = Set<String>()
        for id in playlistIDs where seen.insert(id).inserted {
            if let cached = currentPlaylistVisibleSummary(id, key: key) {
                counts[id] = cached.count
                continue
            }
            guard let members = await playlistMemberIDsOffTheMain(id) else { return nil }
            if members.isEmpty {
                counts[id] = recordPlaylistVisibleSummary(id, visible: [], key: key).count
            } else {
                asked.append((id, members))
            }
        }
        guard !asked.isEmpty else { return counts }
        guard let lookup = lookupOutsideTheModel else {
            for entry in asked { counts[entry.id] = 0 }
            return counts
        }
        let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
        let readsRows = !deviceLocalExcludedSongIdentities.isEmpty
        let toRead = asked
        let reads = await Self.readCatalogOffTheMain { isCancelled -> [Result<PlaylistMemberRead, Error>]? in
            var reads: [Result<PlaylistMemberRead, Error>] = []
            for entry in toRead {
                if isCancelled() { return nil }
                reads.append(Result {
                    try Self.readPlaylistMembers(entry.members, lookup: lookup, disabled: disabled, readsRows: readsRows)
                })
            }
            return reads
        }
        guard let reads, !Task.isCancelled else { return nil }
        for (entry, read) in zip(asked, reads) {
            switch read {
            case .success(let members):
                counts[entry.id] = recordPlaylistVisibleSummary(entry.id, visible: visibleMemberIDs(from: members), key: key).count
            case .failure(let error):
                noteCatalogByIDReadFailure(error)
                counts[entry.id] = 0
            }
        }
        return counts
    }

    // MARK: 停用源藏起的歌单

    /// 自动隐藏只影响显示；保留歌单和完整成员，重新启用源时即可恢复。
    /// 「不喜欢」「随机时连播」这几份歌单只是记录，不进歌单列表（见 `recordPlaylistIDs`）。
    /// 后台读者用 `playlistsOffTheMain()`。
    var playlists: [Playlist] {
        listedPlaylists(hidingBySource: playlistIDsHiddenByDisabledSources())
    }

    /// `playlists` 的筛法;停用源藏起的那些由调用方给。歌单、藏起的镜像与这几个条件都没变时给上一次筛好的
    /// (`PlaylistListingMemo`):资料库首页一次重画要问十几遍。每次都读一遍这几个属性,观察登记照旧。
    func listedPlaylists(hidingBySource hiddenBySource: Set<String>) -> [Playlist] {
        let filter = PlaylistListingFilter(
            hiddenBySource: hiddenBySource,
            hidesAppleMusicMirrors: !appleMusicLibrarySyncEnabled || !appleMusicSourceInstalled,
            excludedIDs: Self.recordPlaylistIDs
        )
        return playlistListingMemo.listed(allPlaylists, suppressions: mirrorPlaylistSuppressions, filter: filter)
    }

    /// 同 `playlists`,停用源藏起哪些歌单要读目录时在全局队列上读。nil:任务被取消。
    func playlistsOffTheMain() async -> [Playlist]? {
        guard !disabledSourceIDs.isEmpty else { return listedPlaylists(hidingBySource: []) }
        if let cached = cachedPlaylistIDsHiddenByDisabledSources() { return listedPlaylists(hidingBySource: cached) }
        guard let lookup = lookupOutsideTheModel else { return listedPlaylists(hidingBySource: []) }
        let disabled = disabledSourceIDs
        let cacheKey = disabledSourcePlaylistCacheKey
        let candidates = disabledSourcePlaylistCandidates()
        let hidden = await Self.readCatalogOffTheMain { isCancelled in
            Self.playlistIDsHidden(byDisabledSources: disabled, among: candidates, lookup: lookup, isCancelled: isCancelled)
        }
        guard let hidden, !Task.isCancelled else { return nil }
        disabledSourcePlaylistCache = (disabled, cacheKey.playlists, cacheKey.membership, cacheKey.songs, hidden)
        return listedPlaylists(hidingBySource: hidden)
    }

    func playlistIDsHiddenByDisabledSources() -> Set<String> {
        guard !disabledSourceIDs.isEmpty else { return [] }
        if let cached = cachedPlaylistIDsHiddenByDisabledSources() { return cached }
        guard let lookup = lookupOutsideTheModel else { return [] }
        let cacheKey = disabledSourcePlaylistCacheKey
        let ids = Self.playlistIDsHidden(
            byDisabledSources: disabledSourceIDs, among: disabledSourcePlaylistCandidates(), lookup: lookup
        ) ?? []
        disabledSourcePlaylistCache = (disabledSourceIDs, cacheKey.playlists, cacheKey.membership, cacheKey.songs, ids)
        return ids
    }

    private var disabledSourcePlaylistCacheKey: (playlists: Int, membership: UInt64, songs: UInt64) {
        (playlistCollectionRevision, playlistMembershipRevision,
         songMutationGeneration &+ UInt64(bitPattern: catalogHost?.revisions.catalogRevision ?? 0))
    }

    private func cachedPlaylistIDsHiddenByDisabledSources() -> Set<String>? {
        let key = disabledSourcePlaylistCacheKey
        guard let cached = disabledSourcePlaylistCache,
              cached.sources == disabledSourceIDs,
              cached.playlists == key.playlists,
              cached.membership == key.membership,
              cached.songs == key.songs else { return nil }
        return cached.ids
    }

    private func disabledSourcePlaylistCandidates() -> [DisabledSourcePlaylistCandidate] {
        allPlaylists.filter { !$0.isDeleted }.map { playlist in
            DisabledSourcePlaylistCandidate(
                id: playlist.id, folderSourceID: playlist.folderBinding?.sourceID, members: playlistSongIDs[playlist.id] ?? []
            )
        }
    }

    /// 文件夹歌单绑着停用的源、空的服务器歌单镜像来自停用的源、成员全在同一个停用的源里:这几种藏起来(读目录,哪个线程
    /// 都行;一张读不出来的照常显示)。nil:`isCancelled` 说停。
    nonisolated static func playlistIDsHidden(
        byDisabledSources disabled: Set<String>, among candidates: [DisabledSourcePlaylistCandidate],
        lookup: LibraryCatalogSongLookup, isCancelled: () -> Bool = { false }
    ) -> Set<String>? {
        var ids = Set<String>()
        for playlist in candidates {
            if isCancelled() { return nil }
            if let sourceID = playlist.folderSourceID {
                if disabled.contains(sourceID) { ids.insert(playlist.id) }
                continue
            }
            if playlist.members.isEmpty {
                if let sourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID,
                   disabled.contains(sourceID) {
                    ids.insert(playlist.id)
                }
                continue
            }
            #if DEBUG
            notePlaylistMemberRead(lookup)
            #endif
            guard let sources = try? lookup.sourceIDs(ids: playlist.members),
                  sources.count == playlist.members.count,
                  let firstSourceID = sources.first ?? nil,
                  disabled.contains(firstSourceID),
                  sources.allSatisfy({ $0 == firstSourceID }) else { continue }
            ids.insert(playlist.id)
        }
        return ids
    }

    /// 在全局队列上做一段同步的目录读(不占着协作线程池等连接);任务被取消时 `isCancelled` 变真,读的一方按张查看。
    private nonisolated static func readCatalogOffTheMain<T: Sendable>(
        _ body: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) -> T
    ) async -> T {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: body { cancelled.withLock { $0 } })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

/// 界面只用歌单列表和首数的缓存。缺的在下一轮合并读取，停用源或扫描后不让绘制等目录连接。
@MainActor
@Observable
final class PlaylistDisplay {
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var requestingList = false
    @ObservationIgnored private var pendingCounts: Set<String> = []
    @ObservationIgnored private var readingCounts = false
}

extension PlaylistDisplay {
    func requestList(in library: MusicLibrary) {
        guard !requestingList else { return }
        requestingList = true
        Task { [weak library] in
            defer { requestingList = false }
            guard let library, await library.playlistsOffTheMain() != nil else { return }
            revision &+= 1
        }
    }

    func requestCount(_ id: String, in library: MusicLibrary) {
        pendingCounts.insert(id)
        guard !readingCounts else { return }
        readingCounts = true
        Task { [weak library] in
            defer { readingCounts = false }
            while let library, !pendingCounts.isEmpty {
                let ids = Array(pendingCounts)
                pendingCounts.removeAll()
                let key = library.playlistVisibleSummaryKey
                _ = await library.songCountsOffTheMain(forPlaylists: ids)
                if key != library.playlistVisibleSummaryKey || ids.contains(where: { library.knownSongCount(forPlaylist: $0) != nil }) {
                    revision &+= 1
                }
            }
        }
    }
}

extension MusicLibrary {
    var playlistsForDisplay: [Playlist] {
        guard !disabledSourceIDs.isEmpty else { return listedPlaylists(hidingBySource: []) }
        if let hidden = cachedPlaylistIDsHiddenByDisabledSources() { return listedPlaylists(hidingBySource: hidden) }
        _ = playlistDisplay.revision
        _ = catalogHost?.revisions.isReadable
        if lookupOutsideTheModel != nil { playlistDisplay.requestList(in: self) }
        return listedPlaylists(hidingBySource: disabledSourcePlaylistCache?.ids ?? [])
    }

    func playlistCountForDisplay(_ id: String) -> Int {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        if let count = knownSongCount(forPlaylist: id) { return count }
        _ = playlistDisplay.revision
        _ = catalogHost?.revisions.isReadable
        if lookupOutsideTheModel != nil { playlistDisplay.requestCount(id, in: self) }
        return playlistVisibleSummaries[id]?.count ?? 0
    }
}
