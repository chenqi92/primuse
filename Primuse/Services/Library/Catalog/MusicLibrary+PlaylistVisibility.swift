import Foundation
import Observation
import os
import PrimuseKit

// MARK: - 歌单列表与每张歌单的可见歌数:按 id 读目录的那几步也能在主线程外做(DL9)

/// 歌单列表(停用源、「不放进资料库」的文件夹藏起哪些歌单)与每张歌单的可见歌数都要按 id 读曲库目录(`LibraryCatalogSongLookup.sourceIDs`)。
/// 视图在主线程上问(`playlists`、`songCount(forPlaylist:)`,有缓存);后台读者用 `playlistsOffTheMain()`、
/// `songCountsOffTheMain(forPlaylists:)`:主线程上只取成员 id、停用源、缓存键这些内存里的东西,读目录在全局队列上做,
/// 回到主线程再按本机移除筛、记缓存,答案与主线程上那两个相同。
/// 真机 37 万首:退到后台后 Spotlight 在主线程上逐张歌单数可见歌数,主线程被卡 5.7 秒,随后进程被系统结束。
extension MusicLibrary {
    struct PlaylistVisibleSummary {
        let key: PlaylistVisibleSummaryKey
        let playableCount: Int
        let pendingCount: Int
        var count: Int { playableCount + pendingCount }
        let firstSongID: String?
    }

    /// 一张歌单可见成员的缓存键:成员、可见索引与目录、本地节目各自的版本。
    struct PlaylistVisibleSummaryKey: Equatable, Sendable {
        let membershipRevision: UInt64
        let pendingRevision: UInt64
        let visibleIndexGeneration: UInt64
        let localPodcastRevision: UInt64
    }

    /// 按 id 读目录得到的、一张歌单在启用源里、没标成「不放进资料库」的成员(按成员顺序)。有本机移除的歌时连整首一起读出
    /// (与 `enabledIDs` 一一对应),留给主线程按身份筛。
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
            pendingRevision: playlistPendingRevision,
            visibleIndexGeneration: visibleSongIndexGeneration &+ UInt64(bitPattern: catalogHost?.revisions.catalogRevision ?? 0),
            localPodcastRevision: localPodcastContentRevision
        )
    }

    /// 记着的、还对得上 `key` 的那份。
    func currentPlaylistVisibleSummary(_ playlistID: String, key: PlaylistVisibleSummaryKey) -> PlaylistVisibleSummary? {
        guard let cached = playlistVisibleSummaries[playlistID], cached.key == key else { return nil }
        return cached
    }

    /// 目录答不了时仍能数出已知的占位，不缓存不完整的结果。
    func recordPlaylistVisibleSummary(
        _ playlistID: String, visible: [String]?, key: PlaylistVisibleSummaryKey
    ) -> PlaylistVisibleSummary {
        let summary = PlaylistVisibleSummary(
            key: key, playableCount: visible?.count ?? 0,
            pendingCount: pendingMemberCount(playlistID, visible: visible), firstSongID: visible?.first
        )
        if visible != nil { playlistVisibleSummaries[playlistID] = summary }
        return summary
    }

    /// 这些成员里可见的(停用源里的、「不放进资料库」的、本机移除的不算),按成员顺序;nil:目录此刻答不了。
    func visibleMemberIDsOutsideTheModel(_ ids: [String]) -> [String]? {
        guard !ids.isEmpty else { return [] }
        guard let lookup = lookupOutsideTheModel else { return nil }
        do {
            return visibleMemberIDs(from: try Self.readPlaylistMembers(
                ids, lookup: lookup, visibility: songVisibility, readsRows: !deviceLocalExcludedSongIdentities.isEmpty
            ))
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 多歌单合并只需候选行的身份。先分批滤掉不可见项，最后只为显示的卡片读取歌曲。
    func visiblePlaylistPrefix(_ ids: [String], limit: Int) async -> [String]? {
        let cap = min(limit, 500)
        guard cap > 0, !ids.isEmpty else { return [] }
        guard let lookup = lookupOutsideTheModel else {
            return await visibleSongsOffTheMain(ids: ids, limit: cap)?.map(\.id)
        }
        let visibility = songVisibility
        let readsRows = !deviceLocalExcludedSongIdentities.isEmpty
        var seen = Set<String>()
        var prefix: [String] = []
        var start = 0
        while start < ids.count && prefix.count < cap {
            guard !Task.isCancelled else { return nil }
            let end = min(start + max(64, cap - prefix.count), ids.count)
            let page = Array(ids[start..<end])
            let read = await Self.readCatalogOffTheMain { _ in
                Result { try Self.readPlaylistMembers(page, lookup: lookup, visibility: visibility, readsRows: readsRows) }
            }
            guard !Task.isCancelled else { return nil }
            do {
                for id in visibleMemberIDs(from: try read.get()) where seen.insert(id).inserted {
                    prefix.append(id)
                    if prefix.count == cap { break }
                }
            } catch {
                noteCatalogByIDReadFailure(error)
                return nil
            }
            start = end
        }
        return prefix
    }

    /// 读目录(哪个线程都行):这些 id 各在哪个源,去掉不在曲库里的、停用源里的与标成「不放进资料库」的(按目录里的类别认,
    /// 不为它解整首歌);`readsRows` 时把留下的整首读出来。
    nonisolated static func readPlaylistMembers(
        _ ids: [String], lookup: LibraryCatalogSongLookup, visibility: LibrarySongVisibility, readsRows: Bool
    ) throws -> PlaylistMemberRead {
        #if DEBUG
        notePlaylistMemberRead(lookup)
        #endif
        let sources = try lookup.sourceIDs(ids: ids)
        var enabled = zip(ids, sources).compactMap { id, source -> String? in
            guard let source, !visibility.disabledSourceIDs.contains(source) else { return nil }
            return id
        }
        if visibility.exclusions != nil {
            let hidden = try lookup.catalog.excludedSongIDs(among: enabled)
            if !hidden.isEmpty { enabled.removeAll { hidden.contains($0) } }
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

    /// 各歌单的可见歌曲加占位数，同 `songCount(forPlaylist:)`。缓存对得上的当场答，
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
            for entry in asked { counts[entry.id] = pendingMemberCount(entry.id, visible: nil) }
            return counts
        }
        let visibility = songVisibility
        let readsRows = !deviceLocalExcludedSongIdentities.isEmpty
        let toRead = asked
        let reads = await Self.readCatalogOffTheMain { isCancelled -> [Result<PlaylistMemberRead, Error>]? in
            var reads: [Result<PlaylistMemberRead, Error>] = []
            for entry in toRead {
                if isCancelled() { return nil }
                reads.append(Result {
                    try Self.readPlaylistMembers(entry.members, lookup: lookup, visibility: visibility, readsRows: readsRows)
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
                counts[entry.id] = pendingMemberCount(entry.id, visible: nil)
            }
        }
        return counts
    }

    // MARK: 停用源、「不放进资料库」的文件夹藏起的歌单

    /// 自动隐藏只影响显示；保留歌单和完整成员，重新启用源、把文件夹放回资料库时即可恢复。
    /// 「不喜欢」「随机时连播」这几份歌单只是记录，不进歌单列表（见 `recordPlaylistIDs`）。
    /// 后台读者用 `playlistsOffTheMain()`。
    var playlists: [Playlist] {
        listedPlaylists(hidingBySource: playlistIDsHiddenByDisabledSources())
    }

    /// `playlists` 的筛法;停用源、「不放进资料库」的文件夹藏起的那些由调用方给。歌单、藏起的镜像与这几个条件都没变时给上一次筛好的
    /// (`PlaylistListingMemo`):资料库首页一次重画要问十几遍。每次都读一遍这几个属性,观察登记照旧。
    func listedPlaylists(hidingBySource hiddenBySource: Set<String>) -> [Playlist] {
        let filter = PlaylistListingFilter(
            hiddenBySource: hiddenBySource,
            hidesAppleMusicMirrors: !appleMusicLibrarySyncEnabled || !appleMusicSourceInstalled,
            excludedIDs: Self.recordPlaylistIDs
        )
        return playlistListingMemo.listed(allPlaylists, suppressions: mirrorPlaylistSuppressions, filter: filter)
    }

    /// 此刻有没有歌单可能整张藏起来:有停用的源,或有标成「不放进资料库」的文件夹。
    var hidesSomePlaylists: Bool { !disabledSourceIDs.isEmpty || shownExclusions != nil }

    /// 同 `playlists`,藏起哪些歌单要读目录时在全局队列上读。nil:任务被取消。
    func playlistsOffTheMain() async -> [Playlist]? {
        guard hidesSomePlaylists else { return listedPlaylists(hidingBySource: []) }
        if let cached = cachedPlaylistIDsHiddenByDisabledSources() { return listedPlaylists(hidingBySource: cached) }
        guard let lookup = lookupOutsideTheModel else { return listedPlaylists(hidingBySource: []) }
        let disabled = disabledSourceIDs
        let hidesExcluded = shownExclusions != nil
        let cacheKey = disabledSourcePlaylistCacheKey
        let candidates = disabledSourcePlaylistCandidates()
        let hidden = await Self.readCatalogOffTheMain { isCancelled in
            Self.playlistIDsHidden(
                byDisabledSources: disabled, hidesExcluded: hidesExcluded, among: candidates, lookup: lookup, isCancelled: isCancelled
            )
        }
        guard let hidden, !Task.isCancelled else { return nil }
        disabledSourcePlaylistCache = (disabled, cacheKey.playlists, cacheKey.membership, cacheKey.songs, hidden)
        return listedPlaylists(hidingBySource: hidden)
    }

    func playlistIDsHiddenByDisabledSources() -> Set<String> {
        guard hidesSomePlaylists else { return [] }
        if let cached = cachedPlaylistIDsHiddenByDisabledSources() { return cached }
        guard let lookup = lookupOutsideTheModel else { return [] }
        let cacheKey = disabledSourcePlaylistCacheKey
        let ids = Self.playlistIDsHidden(
            byDisabledSources: disabledSourceIDs, hidesExcluded: shownExclusions != nil,
            among: disabledSourcePlaylistCandidates(), lookup: lookup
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

    /// 文件夹歌单绑着停用的源、空的服务器歌单镜像来自停用的源、成员全在同一个停用的源里、成员全标成了「不放进资料库」
    /// (`hidesExcluded`):这几种藏起来(读目录,哪个线程都行;一张读不出来的照常显示)。nil:`isCancelled` 说停。
    nonisolated static func playlistIDsHidden(
        byDisabledSources disabled: Set<String>, hidesExcluded: Bool, among candidates: [DisabledSourcePlaylistCandidate],
        lookup: LibraryCatalogSongLookup, isCancelled: () -> Bool = { false }
    ) -> Set<String>? {
        var ids = Set<String>()
        // 各歌单的头一首先一句问完:头一首看得见,整张就不会因为文件夹藏起来。绝大多数歌单到这里就有答案,主线程上不用一张张去读。
        let hiddenFirstMembers = hidesExcluded
            ? (try? lookup.catalog.excludedSongIDs(among: candidates.compactMap(\.members.first))) ?? [] : []
        func isAllExcluded(_ members: [String]) -> Bool {
            guard let first = members.first, hiddenFirstMembers.contains(first) else { return false }
            return (try? lookup.catalog.areAllExcluded(members)) == true
        }
        for playlist in candidates {
            if isCancelled() { return nil }
            if let sourceID = playlist.folderSourceID {
                if disabled.contains(sourceID) || isAllExcluded(playlist.members) { ids.insert(playlist.id) }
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
            if isAllExcluded(playlist.members) {
                ids.insert(playlist.id)
                continue
            }
            guard !disabled.isEmpty, let sources = try? lookup.sourceIDs(ids: playlist.members),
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
        guard hidesSomePlaylists else { return listedPlaylists(hidingBySource: []) }
        if let hidden = cachedPlaylistIDsHiddenByDisabledSources() { return listedPlaylists(hidingBySource: hidden) }
        _ = playlistDisplay.revision
        _ = catalogHost?.revisions.isReadable
        if lookupOutsideTheModel != nil { playlistDisplay.requestList(in: self) }
        return listedPlaylists(hidingBySource: disabledSourcePlaylistCache?.ids ?? [])
    }

    func playlistCountForDisplay(_ id: String) -> Int {
        playlistCountIfReadyForDisplay(id) ?? playlistVisibleSummaries[id]?.count ?? 0
    }

    func playlistCountIfReadyForDisplay(_ id: String) -> Int? {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        if let count = knownSongCount(forPlaylist: id) { return count }
        _ = playlistDisplay.revision
        _ = catalogHost?.revisions.isReadable
        if lookupOutsideTheModel != nil { playlistDisplay.requestCount(id, in: self) }
        return nil
    }

    /// 歌单顺序下的全部展示行，跳过停用源和「不放进资料库」的文件夹，保留未匹配的曲目。
    func entries(forPlaylist playlistID: String) -> [PlaylistEntry] {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        let waiting = pendingCloudEntries(forPlaylist: playlistID)
        let memberIDs = playlistMemberIDs(playlistID)
        guard !memberIDs.isEmpty else { return [] }
        if let lookup = rangeLookupOutsideTheModel,
           let rows = storedSongsOutsideTheModel(memberIDs, lookup: lookup, observed: true) {
            let visibility = songVisibility
            return zip(memberIDs, rows).compactMap { id, song -> PlaylistEntry? in
                if let song { return visibility.shows(song) ? .song(song) : nil }
                return (playlistPendingEntries[id] ?? waiting[id]).map(PlaylistEntry.pending)
            }
        }
        return memberIDs.compactMap { id -> PlaylistEntry? in
            if let song = unobservedVisibleSong(id: id) { return .song(song) }
            return (playlistPendingEntries[id] ?? waiting[id]).map(PlaylistEntry.pending)
        }
    }

    /// 普通 iCloud 成员继续用原身份同步，保留云账号、路径和三方合并基线。
    func pendingCloudEntries(forPlaylist id: String) -> [String: PlaylistPendingEntry] {
        var entries: [String: PlaylistPendingEntry] = [:]
        for item in pendingPlaylistIdentities[id] ?? [] {
            let identity = item.identity
            entries[identity.songID] = PlaylistPendingEntry(
                id: identity.songID, title: identity.title, artists: identity.artistName.map { [$0] } ?? [],
                duration: identity.duration > 0 ? identity.duration : nil, origin: "sync", createdAt: item.firstSeenAt
            )
        }
        return entries
    }

    func legacyMissingMembers(_ ids: [String], in playlistID: String) -> [SongIdentity] {
        let previous = Dictionary(waitingSongIdentities(forPlaylist: playlistID).map { ($0.songID, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let present = presentSongIDsOutsideTheModel(ids)
        return ids.compactMap { id in
            guard playlistPendingEntries[id] == nil, !(present?.contains(id) ?? (songForSynchronization(id: id) != nil)) else { return nil }
            return previous[id] ?? SongIdentity(songID: id, title: "", artistName: nil, duration: 0, cloudAccountID: nil, filePath: "")
        }
    }

    func removeWaitingMembers(_ ids: Set<String>, from playlistID: String) {
        guard let waiting = pendingPlaylistIdentities[playlistID] else { return }
        let kept = waiting.filter { !ids.contains($0.identity.songID) }
        if kept.count != waiting.count { pendingPlaylistIdentities[playlistID] = kept.isEmpty ? nil : kept }
    }

    func pendingEntryCount(forPlaylist id: String) -> Int {
        if let summary = currentPlaylistVisibleSummary(id, key: playlistVisibleSummaryKey) { return summary.pendingCount }
        return pendingMemberCount(id, visible: nil)
    }

    private func pendingMemberCount(_ id: String, visible: [String]?) -> Int {
        let waiting = pendingPlaylistIdentities[id] ?? []
        guard !playlistPendingEntries.isEmpty || !waiting.isEmpty else { return 0 }
        var pendingIDs = Set(waiting.map { $0.identity.songID })
        if !pendingIDs.isEmpty {
            // 同 ID 的歌可能已入库，但后台的身份重试还没运行。
            if let visible { pendingIDs.subtract(visible) }
            else if let present = presentSongIDsOutsideTheModel(Array(pendingIDs)) { pendingIDs.subtract(present) }
        }
        let excluded = locallyRemovedMirrorSongs(in: id)
        return (playlistSongIDs[id] ?? []).reduce(into: 0) { count, member in
            if (playlistPendingEntries[member] != nil || pendingIDs.contains(member)), !excluded.contains(member) { count += 1 }
        }
    }

    struct MirrorPlaylistBatchItem {
        let localID: String
        let name: String
        let description: String?
        let coverArtPath: String?
        let memberIDs: [String]
        let pendingEntries: [PlaylistPendingEntry]
        let metadataOnlyRetainingMembers: Bool
        let preservingExistingSongs: Bool
    }

    private static func mergedPendingEntry(
        _ incoming: PlaylistPendingEntry,
        with previous: PlaylistPendingEntry?
    ) -> PlaylistPendingEntry {
        guard let previous else { return incoming }
        var entry = incoming
        entry.createdAt = previous.createdAt
        if entry.title.isEmpty { entry.title = previous.title }
        if entry.artists.isEmpty { entry.artists = previous.artists }
        if entry.album == nil { entry.album = previous.album }
        if entry.duration == nil { entry.duration = previous.duration }
        return entry
    }

    /// 整轮服务端歌单同步收尾(`ServerPlaylistMirror.apply`)的一批落地：只在主线程外或单次批量查完目录后，
    /// 对 `allPlaylists` 做一次拷改并排序、一次 `didSet`、一次落盘防抖、一次变化广播，避免 N 张歌单的
    /// N 次线性扫描、N 次 SQLite IN 查询和 N 次 `@Observable` / 通知重算引起主线程掉帧。
    @discardableResult
    func applyMirrorPlaylistBatch(
        _ items: [MirrorPlaylistBatchItem],
        pruneWithPrefix prunePrefix: String?,
        keepingIDs: Set<String>
    ) -> Bool {
        let replay: @MainActor () -> Void = { [weak self] in
            _ = self?.applyMirrorPlaylistBatch(items, pruneWithPrefix: prunePrefix, keepingIDs: keepingIDs)
        }
        if isPreparing && smallStateWritesWithoutTheModel == nil {
            if deferringUntilReady(replay) { return false }
        }
        guard !items.isEmpty || prunePrefix != nil else { return false }

        let now = Date()
        var indexByID: [String: Int] = Dictionary(minimumCapacity: allPlaylists.count + items.count)
        for (idx, playlist) in allPlaylists.enumerated() { indexByID[playlist.id] = idx }

        let previousPending = playlistPendingEntries
        let canFastMatchUnchanged = smallStateWritesWithoutTheModel != nil || isReady

        // 1. 预先判定哪些条目真正需要查「歌是否在曲库里」或改写元数据；整批无任何变化时直接 O(N) 短路返回。
        var unchangedReplacement = Array(repeating: false, count: items.count)
        var allItemsCompletelyUnchanged = true
        var batchAskedIDs: [String] = []
        var seenAskedIDs = Set<String>()
        var hasMemoryPendingItem = false
        for (idx, item) in items.enumerated() {
            guard MirrorPlaylistIdentity.isMirrorPlaylist(item.localID) else { continue }
            let existingPlaylist = indexByID[item.localID].map { allPlaylists[$0] }
            let normCover = normalizedArtworkReference(item.coverArtPath)
            let normDesc = item.description.map(PlaylistDescriptionPolicy.normalized)
            let metadataUnchanged: Bool = if let existingPlaylist, !existingPlaylist.isDeleted {
                existingPlaylist.name == item.name
                    && (normDesc == nil || existingPlaylist.descriptionText == normDesc)
                    && existingPlaylist.coverArtPath == normCover
                    && existingPlaylist.hasDedicatedCoverArt == (normCover != nil)
            } else {
                false
            }

            if item.metadataOnlyRetainingMembers {
                if !metadataUnchanged { allItemsCompletelyUnchanged = false }
                continue
            }

            let pendingUnchanged = item.pendingEntries.allSatisfy { incoming in
                guard let prev = previousPending[incoming.id] else { return false }
                return Self.mergedPendingEntry(incoming, with: prev) == prev
            }
            if canFastMatchUnchanged,
               !item.preservingExistingSongs,
               let existingPlaylist,
               !existingPlaylist.isDeleted,
               playlistSongIDs[item.localID] == item.memberIDs,
               pendingPlaylistIdentities[item.localID]?.isEmpty ?? true,
               playlistCleanupIsVerified,
               deviceLocalExcludedSongsByID.isEmpty || !item.memberIDs.contains(where: { deviceLocalExcludedSongsByID[$0] != nil }),
               pendingUnchanged,
               existingPlaylist.coverArtPath == normCover,
               existingPlaylist.hasDedicatedCoverArt == (normCover != nil) {
                unchangedReplacement[idx] = true
                if !metadataUnchanged { allItemsCompletelyUnchanged = false }
                continue
            }

            allItemsCompletelyUnchanged = false
            if !item.pendingEntries.isEmpty {
                hasMemoryPendingItem = true
                continue
            }
            for id in item.memberIDs where seenAskedIDs.insert(id).inserted { batchAskedIDs.append(id) }
            if item.preservingExistingSongs {
                for id in playlistSongIDs[item.localID] ?? [] where seenAskedIDs.insert(id).inserted {
                    batchAskedIDs.append(id)
                }
            }
        }

        let hasStaleToPrune = prunePrefix.map { pfx in
            allPlaylists.contains { !keepingIDs.contains($0.id) && $0.id.hasPrefix(pfx) }
        } ?? false
        if allItemsCompletelyUnchanged, !hasStaleToPrune {
            return false
        }

        let smallStateAccess: SmallStateSongAccess?
        if smallStateWritesWithoutTheModel != nil {
            if batchAskedIDs.isEmpty {
                smallStateAccess = .present([])
            } else {
                guard let resolved = songPresenceForSmallState(batchAskedIDs, orDeferring: replay) else { return false }
                smallStateAccess = resolved
            }
        } else if batchAskedIDs.isEmpty && !hasMemoryPendingItem {
            smallStateAccess = .memory
        } else {
            if deferringUntilReady(replay) { return false }
            smallStateAccess = .memory
        }

        let pendingAccess: SmallStateSongAccess?
        if hasMemoryPendingItem {
            if let smallStateAccess, !smallStateAccess.isOutsideTheModel {
                pendingAccess = smallStateAccess
            } else if !deferringUntilReady({ [weak self] in
                guard let self else { return }
                for item in items where !item.metadataOnlyRetainingMembers && !item.pendingEntries.isEmpty {
                    self.replaceMirrorPlaylistSongs(
                        playlistID: item.localID,
                        songIDs: item.memberIDs,
                        coverArtPath: item.coverArtPath,
                        pendingEntries: item.pendingEntries,
                        preservingExistingSongs: item.preservingExistingSongs
                    )
                }
            }) {
                pendingAccess = .memory
            } else {
                pendingAccess = nil
            }
        } else {
            pendingAccess = smallStateAccess
        }

        // 2. 在局部拷贝上完成建表、改名、简介、封面与成员替换，只写回 `allPlaylists` 一次。
        var updatedPlaylists = allPlaylists
        var playlistsMutated = false
        var needsSort = false
        var needsDurabilityLedger = false
        var minSnapshotDelay: TimeInterval?
        var changedIDs: [String] = []
        var changedIDSet = Set<String>()
        var updatedPending = previousPending
        var hasNewPendingEntries = false
        var didTouchMembershipsOrPending = false

        func markChanged(_ id: String, snapshotDelay: TimeInterval) {
            if changedIDSet.insert(id).inserted { changedIDs.append(id) }
            if let current = minSnapshotDelay {
                if snapshotDelay < current { minSnapshotDelay = snapshotDelay }
            } else {
                minSnapshotDelay = snapshotDelay
            }
        }

        for (idx, item) in items.enumerated() {
            let id = item.localID
            guard MirrorPlaylistIdentity.isMirrorPlaylist(id) else { continue }
            let resolvedPlaylistIdx: Int
            if let existingIdx = indexByID[id] {
                var p = updatedPlaylists[existingIdx]
                var ensuredChanged = false
                if p.isDeleted { p.isDeleted = false; p.deletedAt = nil; ensuredChanged = true }
                if p.name != item.name { p.name = item.name; ensuredChanged = true }
                if ensuredChanged {
                    p.updatedAt = now
                    updatedPlaylists[existingIdx] = p
                    playlistsMutated = true
                    needsSort = true
                    needsDurabilityLedger = true
                    markChanged(id, snapshotDelay: Self.snapshotDelay(forPlaylistID: id))
                }
                resolvedPlaylistIdx = existingIdx
            } else {
                var created = Playlist(id: id, name: item.name)
                created.updatedAt = now
                let newIdx = updatedPlaylists.count
                updatedPlaylists.append(created)
                indexByID[id] = newIdx
                playlistSongIDs[id] = []
                playlistsMutated = true
                needsSort = true
                needsDurabilityLedger = true
                markChanged(id, snapshotDelay: Self.snapshotDelay(forPlaylistID: id))
                resolvedPlaylistIdx = newIdx
            }

            if let desc = item.description {
                let text = PlaylistDescriptionPolicy.normalized(desc)
                if updatedPlaylists[resolvedPlaylistIdx].descriptionText != text {
                    updatedPlaylists[resolvedPlaylistIdx].descriptionText = text
                    updatedPlaylists[resolvedPlaylistIdx].updatedAt = now
                    playlistsMutated = true
                    markChanged(id, snapshotDelay: Self.mirrorPlaylistSnapshotDelay)
                }
            }

            if item.metadataOnlyRetainingMembers {
                let norm = normalizedArtworkReference(item.coverArtPath)
                let existing = updatedPlaylists[resolvedPlaylistIdx]
                if existing.coverArtPath != norm || existing.hasDedicatedCoverArt != (norm != nil) {
                    updatedPlaylists[resolvedPlaylistIdx].coverArtPath = norm
                    updatedPlaylists[resolvedPlaylistIdx].hasDedicatedCoverArt = (norm != nil)
                    updatedPlaylists[resolvedPlaylistIdx].updatedAt = now
                    playlistsMutated = true
                    needsSort = true
                    markChanged(id, snapshotDelay: Self.mirrorPlaylistSnapshotDelay)
                }
                continue
            }

            if unchangedReplacement[idx] { continue }

            let activeAccess: SmallStateSongAccess?
            if item.pendingEntries.isEmpty {
                activeAccess = smallStateAccess
            } else {
                activeAccess = pendingAccess
            }
            guard let access = activeAccess else { continue }
            guard !updatedPlaylists[resolvedPlaylistIdx].isDeleted else { continue }
            if !item.pendingEntries.isEmpty { hasNewPendingEntries = true }

            if !item.pendingEntries.isEmpty {
                for entry in item.pendingEntries {
                    updatedPending[entry.id] = Self.mergedPendingEntry(entry, with: previousPending[entry.id])
                }
            }

            var members = item.memberIDs
            if item.preservingExistingSongs {
                var seen = Set(members)
                for songID in playlistSongIDs[id] ?? [] where librarySongIsStored(songID, access) {
                    if seen.insert(songID).inserted { members.append(songID) }
                }
            }
            let kept = members.filter { librarySongIsStored($0, access) || updatedPending[$0] != nil }
            let norm = normalizedArtworkReference(item.coverArtPath)
            let hasDedicated = norm != nil
            let existing = updatedPlaylists[resolvedPlaylistIdx]
            if playlistSongIDs[id] != kept || existing.coverArtPath != norm || existing.hasDedicatedCoverArt != hasDedicated {
                playlistSongIDs[id] = kept
                updatedPlaylists[resolvedPlaylistIdx].coverArtPath = norm
                updatedPlaylists[resolvedPlaylistIdx].hasDedicatedCoverArt = hasDedicated
                updatedPlaylists[resolvedPlaylistIdx].updatedAt = now
                playlistsMutated = true
                needsSort = true
                didTouchMembershipsOrPending = true
                markChanged(id, snapshotDelay: Self.snapshotDelay(forPlaylistID: id))
            }
        }

        // 3. 同一批内清理已不存在的服务端镜像。
        var deletedIDs: [String] = []
        if let prunePrefix {
            deletedIDs = updatedPlaylists.filter { !keepingIDs.contains($0.id) && $0.id.hasPrefix(prunePrefix) }.map(\.id)
            if !deletedIDs.isEmpty {
                let staleSet = Set(deletedIDs)
                updatedPlaylists.removeAll { staleSet.contains($0.id) }
                for id in deletedIDs {
                    playlistSongIDs[id] = nil
                    pendingPlaylistIdentities[id] = nil
                }
                playlistsMutated = true
                needsSort = true
                didTouchMembershipsOrPending = true
                minSnapshotDelay = min(minSnapshotDelay ?? 2, 2)
            }
        }

        var pendingEntriesChanged = updatedPending != previousPending
        if hasNewPendingEntries || didTouchMembershipsOrPending {
            let referenced = Self.referencedPendingEntries(updatedPending, memberships: playlistSongIDs)
            if referenced != updatedPending { updatedPending = referenced }
            pendingEntriesChanged = updatedPending != previousPending
        }
        if pendingEntriesChanged {
            playlistPendingEntries = updatedPending
            if minSnapshotDelay == nil { minSnapshotDelay = Self.mirrorPlaylistSnapshotDelay }
        }

        if playlistsMutated {
            if needsSort {
                updatedPlaylists.sort {
                    PlaylistManualOrderPolicy.isOrderedBefore(
                        .init(sortOrder: $0.sortOrder, updatedAt: $0.updatedAt),
                        .init(sortOrder: $1.sortOrder, updatedAt: $1.updatedAt)
                    )
                }
            }
            allPlaylists = updatedPlaylists
        }
        if needsDurabilityLedger { persistPlaylistDurabilityLedger() }
        if let delay = minSnapshotDelay { persistSnapshot(after: delay) }
        if !changedIDs.isEmpty { notifyPlaylistsChanged(changedIDs) }
        for id in deletedIDs { notifyPlaylistDeleted(id) }
        if hasNewPendingEntries { schedulePlaylistPendingResolution() }
        return playlistsMutated || pendingEntriesChanged || !deletedIDs.isEmpty
    }
}
