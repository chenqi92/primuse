import Foundation
import PrimuseKit

/// 一场串烧最多取多少首。串烧要把每首歌整行取出来、整场留在内存里;首页的「串烧」交来的是整个曲库,
/// 几十万首全取会把主线程占住几十秒,内存也不够。五百首按默认长度能放四个小时。
enum TVMedleyBound {
    static let songs = 500

    /// 已经看过 `examined` 首、收下 `accepted` 首,还要不要接着往后看。开头一大段都放不了串烧(分轨、MV)时多看一些。
    static func stops(examined: Int, accepted: Int) -> Bool {
        accepted >= songs || examined >= (accepted > 0 ? 2_000 : 20_000)
    }
}

/// 按下才去读一批歌、读到了再开播或打开下一页的那些卡片和按钮(流派、艺人、整库、整张歌单)。读在主线程外做:以前按下时
/// 在主线程上同步读,扫描期间排在整库的活后面,画面停住,久了被系统结束。
///
/// 一次只有一份在等:再按一下(不管在哪一页)换成新的,`cancel()`(离开了那一页)就作废;等的时候又盖上来别的整页或播放页,
/// 读到了也不算数。目录暂时答不了就隔一会儿再试,几次都答不了就停下,停在原来那一页,不当成「没有歌」。
@MainActor
final class TVTapRead {
    private static weak var latest: TVTapRead?

    private let pages: TVPlayerPresentationCenter
    private let tries: Int
    private let delay: (Int) -> Duration
    private var task: Task<Void, Never>?

    /// 默认前后试 8 次,约 10 秒。
    init(
        pages: TVPlayerPresentationCenter = .shared, tries: Int = 8,
        delay: @escaping (Int) -> Duration = TVTapRead.pace
    ) {
        self.pages = pages
        self.tries = tries
        self.delay = delay
    }

    /// 四分之一秒起,逐次加倍到 2 秒。
    nonisolated static func pace(_ attempt: Int) -> Duration {
        let milliseconds: Int = 125 << min(attempt, 4)
        return .milliseconds(milliseconds)
    }

    /// `read` 给 nil 是目录此刻答不了;`answered` 只在读到了、并且这一下还算数时调用一次。
    func start<Value>(_ read: @escaping @MainActor () async -> Value?, then answered: @escaping @MainActor (Value) -> Void) {
        Self.latest?.cancel()
        Self.latest = self
        let pages = pages, before = pages.layers, tries = tries, delay = delay
        task = Task {
            for attempt in 1...tries {
                let value = await read()
                guard !Task.isCancelled, !pages.isCovered(since: before) else { return }
                if let value { return answered(value) }
                guard attempt < tries else { return }
                try? await Task.sleep(for: delay(attempt))
                guard !Task.isCancelled else { return }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

extension TVTapRead {
    /// 全部播放 / 随机播放整个可见曲库(库多为散曲、没有真正专辑,所以播放范围用整库)。
    func playAll(in store: TVStore, shuffled: Bool, started: @escaping () -> Void) {
        start { await store.wholeLibraryPlaybackIDs() } then: { ids in
            if store.playResolvedQueue(songIDs: ids, shuffled: shuffled, alreadyVisible: true) { started() }
        }
    }

    /// 直接放一张歌单,沿用当前的随机开关。
    func play(_ playlist: TVPlaylist, in store: TVStore, started: @escaping () -> Void) {
        start { await store.playlistPlaybackIDs(playlist) } then: { ids in
            if store.playResolvedQueue(songIDs: ids, shuffled: store.shuffleEnabled, playlistID: playlist.id,
                                       alreadyVisible: true) { started() }
        }
    }

    /// 放页面手里的一份歌(可以是一个几万首的流派):开播前按此刻的曲库筛一遍。
    func play(_ songIDs: [String], in store: TVStore, shuffled: Bool, startingAt songID: String? = nil,
              started: @escaping () -> Void) {
        start { await store.library.visibleIDsOffTheMain(songIDs) } then: { ids in
            if store.playResolvedQueue(songIDs: ids, shuffled: shuffled, startingAt: songID, alreadyVisible: true) { started() }
        }
    }
}

extension TVStore {
    /// 整张专辑播放跳过标了「不喜欢」的歌,和 iPhone、Mac 同一条规则(`WholeCollectionDislikePolicy`):
    /// 点的那一首照放,整张都是不喜欢的照常放。
    func albumPlaybackSongIDs(_ albumID: String, keeping chosenID: String? = nil) -> [String] {
        songIDs(forAlbum: albumID).skippingDisliked(library.dislikedSongIDs, keeping: chosenID)
    }

    /// 整库播放是替人挑歌,不含不喜欢的歌(#193)。nil:目录此刻答不了。
    func wholeLibraryPlaybackIDs() async -> [String]? {
        guard let ids = await library.visibleMusicIDsOffTheMain() else { return nil }
        let disliked = library.dislikedSongIDs
        return disliked.isEmpty ? ids : ids.filter { !disliked.contains($0) }
    }

    /// 整张歌单此刻放得了的歌,歌单里的先后(智能歌单照匹配的先后)。nil:目录此刻答不了。
    func playlistPlaybackIDs(_ playlist: TVPlaylist) async -> [String]? {
        guard let listed = await playlistDetailIDs(playlist) else { return nil }
        // 匹配出来的、按星级分的两种没有逐首核对过;自己的歌单读的时候已经核对了。
        let matched = playlist.kind == .smart || playlist.kind == .rated
        guard let ids = await matched ? library.visibleIDsOffTheMain(listed) : listed else { return nil }
        return ids.skippingDisliked(playlist.id == MusicLibrary.dislikedSongsPlaylistID ? [] : library.dislikedSongIDs)
    }
}

extension MusicLibrary {
    /// 一个流派的全部可见音乐,只要 id,库内顺序,不截断。nil:目录此刻答不了,或者任务取消了,不是「这个流派是空的」。
    func genreSongIDsOffTheMain(_ genreID: String) async -> [String]? {
        await visibleIDsOffTheMain { catalog, cancellation in
            let rowids = Array(try catalog.genreSongRowList(genreID: genreID).rowids)
            var ids: [String] = []
            for start in stride(from: 0, to: rowids.count, by: LibraryScale.maxMaterializedRows) {
                try cancellation.check()
                let page = Array(rowids[start..<min(rowids.count, start + LibraryScale.maxMaterializedRows)])
                ids += try catalog.songIDs(atRowids: page).compactMap { $0 }
            }
            return ids
        }
    }

    /// 整个曲库的可见音乐,只要 id,库内顺序,不截断。nil 的意思同上。
    func visibleMusicIDsOffTheMain() async -> [String]? {
        await visibleIDsOffTheMain { catalog, cancellation in
            var ids: [String] = []
            try catalog.forEachSongIdentity(.visibleMusic) { _, id, _ in
                ids.append(id)
                return !cancellation.isCancelled
            }
            try cancellation.check()
            return ids
        }
    }

    private func visibleIDsOffTheMain(
        reading read: @escaping @Sendable (LibraryCatalog, LibraryCatalogScanCancellation) throws -> [String]
    ) async -> [String]? {
        guard catalogHost != nil else { return [] }
        guard let reader = readableCatalogReader else { return nil }
        do {
            let ids = try await reader.readCancellable(read)
            return await visibleIDsOffTheMain(ids)
        } catch {
            if !(error is CancellationError) { noteCatalogByIDReadFailure(error) }
            return nil
        }
    }

    /// `ids` 里此刻还看得见的,先后不变、重复的也留着:停用的源、标成「不放进资料库」的、删掉的(包括还没写进目录的)、
    /// 本机移除过的都不给。一段一段在主线程外读,只问每首在哪个源里,不取整首歌。nil 的意思同上。
    func visibleIDsOffTheMain(_ ids: [String]) async -> [String]? {
        var visible: [String] = []
        for start in stride(from: 0, to: ids.count, by: LibraryScale.maxMaterializedRows) {
            let page = Array(ids[start..<min(ids.count, start + LibraryScale.maxMaterializedRows)])
            guard !Task.isCancelled, let lookup = authoritativeCatalogLookup ?? rangeLookupOutsideTheModel,
                  let reader = readableCatalogReader else { return nil }
            // 本机移除按整首歌的身份记,只有 id 认不出来,这时才读整首歌。
            guard deviceLocalExcludedSongIdentities.isEmpty else {
                guard let songs = await visibleSongsOffTheMain(ids: page) else { return nil }
                visible += songs.map(\.id)
                continue
            }
            let pending = lookup.pendingWrites.pendingLookups()
            do {
                let (sources, hidden) = try await reader.readCancellable { catalog, _ -> ([String: String], Set<String>) in
                    (try catalog.sourceIDs(forIDs: page), try catalog.excludedSongIDs(among: page))
                }
                let visibility = songVisibility
                visible += page.filter { id in
                    switch pending[id] ?? .unknown {
                    case .unknown: sources[id].map { !visibility.disabledSourceIDs.contains($0) && !hidden.contains(id) } ?? false
                    case .present(let song): visibility.shows(song)
                    case .deleted: false
                    case .renamed: unobservedVisibleSong(id: id) != nil
                    }
                }
            } catch {
                if !(error is CancellationError) { noteCatalogByIDReadFailure(error) }
                return nil
            }
        }
        return Task.isCancelled ? nil : visible
    }
}
