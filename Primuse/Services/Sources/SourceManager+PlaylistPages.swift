import Foundation
import PrimuseKit

/// 「下载整张歌单」在歌单比 `LibraryScale.maxMaterializedRows` 大时要下的歌:要下的那些歌的 id(歌单顺序,与
/// `downloadForOffline(songs:)` 的 `downloadableSongs` + `offlineBatchCandidates` 同一个口径),歌按页从曲库按 id 读出来。
/// 估数、下载都一页一页走,内存里不摆整张歌单的 `[Song]`;id 不受物化上限约束。
struct OfflinePlaylistPages {
    // crash-pattern: allow song-id-collection-property 一张歌单里要下的歌的 id(只有 id,歌按页读);id 列表不受物化上限约束
    let songIDs: [String]

    /// 一页读几首。测试里改小,好跨页。
    nonisolated(unsafe) static var pageSize = LibraryScale.maxMaterializedRows
    /// 测试用:返回 true 就让这一页读失败。
    nonisolated(unsafe) static var failsReadOfPage: ((Int) -> Bool)?

    var pageCount: Int { (songIDs.count + Self.pageSize - 1) / Self.pageSize }

    /// 这张歌单此刻要下的歌的 id,一批一批筛过来、每批用完即放。读不出来(目录答不了、读的途中出错)返回 nil:
    /// 不是「没有要下的」,什么都不开始。
    @MainActor
    static func plan(playlistID: String, library: MusicLibrary, sourcesStore: SourcesStore) -> OfflinePlaylistPages? {
        var ids: [String] = []
        let finished = library.forEachPlaylistSongBatch(playlistID, batchSize: pageSize) { batch in
            ids.append(contentsOf: SourceManager.offlineBatchCandidates(sourcesStore.downloadableSongs(in: batch)).map(\.id))
            return true
        }
        return finished ? OfflinePlaylistPages(songIDs: ids) : nil
    }

    /// 第 `page` 页的歌,歌单顺序;这期间删掉的跳过(算进 `rows - songs.count`),与批量下载同样去掉不能下的。
    /// nil:这一页读不出来。
    @MainActor
    func songs(page: Int, library: MusicLibrary) -> (rows: Int, songs: [Song])? {
        let start = page * Self.pageSize
        let end = min(songIDs.count, start + Self.pageSize)
        guard start < end else { return (0, []) }
        guard Self.failsReadOfPage?(page) != true, let songs = library.songBatch(ofIDs: songIDs[start..<end]) else { return nil }
        return (end - start, SourceManager.offlineBatchCandidates(songs))
    }
}

/// `downloadForOfflineBatch(feed:)` 一首一首往外给歌单里的歌:手里至多一页,给完了才读下一页。歌单里的歌来自不同的源,
/// 所以只按每首歌自己的源判断能不能开始(同 `downloadForOfflineBatch(songs:)`),不像整源缓存那样整体停。
@MainActor
final class OfflinePlaylistPageFeed: OfflineBatchPageFeed {
    let pages: OfflinePlaylistPages
    private let library: MusicLibrary
    // crash-pattern: allow library-array-property 至多一页(`OfflinePlaylistPages.pageSize`,物化上限 5,000 首)
    private var buffer: [Song] = []
    private var position = 0
    private var nextPage = 0
    private(set) var vanished = 0
    /// 读某一页一直失败:停在这里,剩下的记作跳过;调用方据此告诉用户,不当作歌单到此为止。
    private(set) var readFailed = false

    init(pages: OfflinePlaylistPages, library: MusicLibrary) {
        self.pages = pages
        self.library = library
    }

    private var current: Song? { position < buffer.count ? buffer[position] : nil }

    func nextAdmitted(_ breaker: OfflineBatchFailureBreaker, skipped: inout Int) -> Song? {
        while let song = current {
            if breaker.admits(sourceID: song.sourceID) { return song }
            advance()
            skipped += 1
        }
        if readFailed { skipped += skipRemaining() }
        return nil
    }

    func fill(onPage: (@MainActor ([Song]) -> Void)?) async {
        while position >= buffer.count {
            guard !readFailed, nextPage < pages.pageCount, !Task.isCancelled else { return }
            guard let page = await read(page: nextPage) else {
                readFailed = true
                return
            }
            nextPage += 1
            vanished += page.rows - page.songs.count
            buffer = page.songs
            position = 0
            if !page.songs.isEmpty { onPage?(page.songs) }
        }
    }

    func advance() {
        position += 1
    }

    /// 剩下还没开始的(这一页里的,加上还没读的页的歌),全部记作跳过。
    private func skipRemaining() -> Int {
        var skipped = max(0, buffer.count - position)
        position = buffer.count
        if nextPage < pages.pageCount {
            skipped += pages.songIDs.count - nextPage * OfflinePlaylistPages.pageSize
            nextPage = pages.pageCount
        }
        return skipped
    }

    /// 读一页失败后等一会儿再试(次数与间隔同整源缓存的页),还是读不了才放弃。
    private func read(page: Int) async -> (rows: Int, songs: [Song])? {
        for attempt in 0...OfflineSourceCachePageFeed.pageRetries {
            if let result = pages.songs(page: page, library: library) { return result }
            plog("⬇️ Offline playlist page \(page) read failed (attempt \(attempt + 1))")
            guard attempt < OfflineSourceCachePageFeed.pageRetries,
                  (try? await Task.sleep(for: OfflineSourceCachePageFeed.pageRetryDelay)) != nil else { break }
        }
        return nil
    }
}

extension SourceManager {
    /// 同 `downloadForOffline(songs:ownerID:)`(按发起的页面登记一轮、同一页已有一轮在跑时不另开、系统后台任务、
    /// 「还剩几首」、停止、收尾),歌按页从曲库按 id 取:歌单比物化上限大时用,内存里至多一页。
    /// 读某一页读不出来时这一轮停在那里(剩下的记作跳过),并提示用户读取失败。
    func downloadForOffline(playlistPages pages: OfflinePlaylistPages, library: MusicLibrary, ownerID: String) {
        let key = ownerID
        guard offlineBatchRuns.value(forKey: key) == nil else { return }
        let totalCount = pages.songIDs.count
        let backgroundRun = OfflineBatchBackgroundRun(
            title: String(localized: "offline_batch_task_title"),
            totalCount: totalCount
        )
        let runID = UUID()
        let batch = Task { [weak self] in
            guard let self else {
                backgroundRun.end(success: false)
                return
            }
            let feed = OfflinePlaylistPageFeed(pages: pages, library: library)
            let result = await self.downloadForOfflineBatch(
                feed: feed, plannedCount: totalCount, pageCount: pages.pageCount,
                onSongFinished: { [weak self] _, _ in
                    backgroundRun.recordSongFinished()
                    self?.recordOfflineBatchSongFinished(key: key, runID: runID)
                }
            )
            if feed.readFailed { MusicLibrary.reportWholeCollectionReadFailure("offline playlist download page read") }
            backgroundRun.end(success: result.succeeded && !feed.readFailed)
            self.finishOfflineBatchRun(key: key, runID: runID)
        }
        offlineBatchRuns.register(key: key, value: batch, id: runID)
        offlineBatchRemainingCounts[key] = totalCount
        publishOfflineBatchState()
        backgroundRun.begin { batch.cancel() }
    }
}

extension SourceManager {
    /// 「下载整张歌单」的入口:歌单装得进一页(至多 `LibraryScale.maxMaterializedRows` 首)时与原来一字不差
    /// (按页面上看到的那一列 `displayedSongs` 下);比这大时按页从曲库按 id 取(歌单顺序),下完整张而不止前一页。
    /// 读不出来(目录答不了、读的途中出错)什么都不开始并提示读取失败,不当成「没有要下的」。
    func downloadPlaylistForOffline(
        playlistID: String,
        displayedSongs: [Song],
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        ownerID: String
    ) {
        let cap = OfflinePlaylistPages.pageSize
        guard displayedSongs.count >= cap, library.playlistMemberIDs(playlistID).count > cap else {
            downloadForOffline(songs: sourcesStore.downloadableSongs(in: displayedSongs), ownerID: ownerID)
            return
        }
        guard offlineBatchRuns.value(forKey: ownerID) == nil else { return }
        guard let pages = OfflinePlaylistPages.plan(playlistID: playlistID, library: library, sourcesStore: sourcesStore) else {
            MusicLibrary.reportWholeCollectionReadFailure("offline playlist download plan")
            return
        }
        downloadForOffline(playlistPages: pages, library: library, ownerID: ownerID)
    }
}
