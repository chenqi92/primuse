import Foundation
import PrimuseKit

/// 整源缓存(音乐源卡片「全部下载」)在歌曲模型不在内存里时要下的歌(U11):曲库目录里这个源的可播歌曲的行号
/// (库内顺序,4 字节一首),歌按页从目录物化。估算、下载都一页一页走,内存里不摆整源的 `[Song]`。
/// 与模型在内存里时的 `playableSongs(forSourceID:)` 同一批、同一个先后、同样的排除(可播、源已启用)。
struct OfflineSourceCachePages: Sendable {
    let sourceID: String
    let rowids: ContiguousArray<Int32>
    let reader: LibraryCatalogReader

    /// 一页物化几首。测试里改小,好跨页。
    nonisolated(unsafe) static var pageSize = LibraryScale.maxMaterializedRows

    /// 这个源此刻的可播歌曲:已启用的源、库内顺序。
    static func scope(_ sourceID: String) -> LibrarySongScope {
        LibrarySongScope(sourceID: sourceID, playableOnly: true)
    }

    var pageCount: Int { (rowids.count + Self.pageSize - 1) / Self.pageSize }

    /// 这个源要下的那些歌的行号;目录读不了、读失败时 nil(答不出,不是一首没有)。
    @MainActor
    static func plan(sourceID: String, library: MusicLibrary) async -> OfflineSourceCachePages? {
        guard let reader = library.readableCatalogReader else { return nil }
        let songScope = Self.scope(sourceID)
        do {
            let rowids = try await reader.read { try $0.rowList(songScope).rowids }
            return OfflineSourceCachePages(sourceID: sourceID, rowids: rowids, reader: reader)
        } catch {
            plog("⬇️ Offline source cache plan from the catalog failed source=\(sourceID.prefix(8)): \(error)")
            return nil
        }
    }

    /// 第 `page` 页的歌,按行号的先后;这期间删掉的行跳过,与批量下载同样去掉不能下的(`offlineBatchCandidates`)。
    func songs(page: Int) async throws -> (rows: Int, songs: [Song]) {
        let start = page * Self.pageSize
        let end = min(rowids.count, start + Self.pageSize)
        guard start < end else { return (0, []) }
        let chunk = rowids[start..<end]
        let songs = try await reader.read { try $0.songs(rowids: chunk) }
        return (end - start, await SourceManager.offlineBatchCandidates(songs))
    }
}

extension SourceManager.OfflineSourceCacheEstimate {
    /// 一页一页估出来的并起来(各项都是按首相加的数)。
    mutating func add(_ page: Self) {
        totalCount += page.totalCount
        remainingCount += page.remainingCount
        alreadyCachedCount += page.alreadyCachedCount
        failedCount += page.failedCount
        knownBytes += page.knownBytes
        unknownCount += page.unknownCount
    }
}

extension SourceManager {
    /// 同 `offlineSourceCacheEstimate(for:)`,歌按页从曲库目录取(每页照原来的口径估,再相加);顺带给出这一轮
    /// 卡片进度的起点(`OfflineSourceCacheTally`,与 `downloadSourceForOffline(songs:)` 开头算的相同)。
    /// 目录中途读失败时 nil:不弹确认框,什么都不下。
    func offlineSourceCacheEstimate(
        for pages: OfflineSourceCachePages
    ) async -> (estimate: OfflineSourceCacheEstimate, tally: OfflineSourceCacheTally)? {
        var estimate = OfflineSourceCacheEstimate(totalCount: 0)
        var tally = OfflineSourceCacheTally(sizes: [])
        for page in 0..<pages.pageCount {
            guard !Task.isCancelled else { return nil }
            let songs: [Song]
            do {
                songs = try await pages.songs(page: page).songs
            } catch {
                plog("⬇️ Offline source cache estimate from the catalog failed source=\(pages.sourceID.prefix(8)): \(error)")
                return nil
            }
            estimate.add(await offlineSourceCacheEstimate(for: songs))
            tally.include(sizes: songs.lazy.map(\.fileSize))
        }
        return (estimate, tally)
    }

    /// 同 `downloadSourceForOffline(sourceID:sourceName:songs:)`(登记、替换上一轮、系统后台任务、卡片计数、收尾),
    /// 歌按页从曲库目录取(`downloadForOfflineBatch(pages:)`)。`tally`:估算时算好的这一轮起点。
    func downloadSourceForOffline(
        sourceID: String,
        sourceName: String? = nil,
        pages: OfflineSourceCachePages,
        tally: OfflineSourceCacheTally
    ) async -> OfflineDownloadBatchResult {
        let runID = UUID()
        beginOfflineSourceCacheRun(sourceID: sourceID, runID: runID)
        let backgroundRun = OfflineBatchBackgroundRun(
            title: sourceName.map {
                String(format: String(localized: "offline_batch_task_source_title_format"), $0)
            } ?? String(localized: "offline_batch_task_title"),
            totalCount: tally.totalCount
        )
        offlineSourceCacheTallies[sourceID] = tally
        offlineSourceCacheSongSizes[sourceID] = [:]
        offlineSourceCacheTallyRunIDs[sourceID] = runID
        let previousRun = offlineSourceCacheBatches.value(forKey: sourceID)
        if previousRun != nil {
            plog("🔁 Offline source cache restarted, draining previous batch source=\(sourceID.prefix(8))")
        }
        let batch = Task { @MainActor in
            if let previousRun {
                previousRun.cancelRun()
                _ = await previousRun.task.value
            }
            // 正在下的那几首的零头按资料库记的大小折算:只留这一页和上一页的大小(并发的几首可能还在上一页)。
            let window = OfflineSourceCachePageSizes()
            // 两个回调只在这次 `downloadForOfflineBatch` 调用里跑，外层任务本来就强持有 `self`，照它强持有，不另写弱引用。
            return await self.downloadForOfflineBatch(pages: pages) { songs in
                guard self.offlineSourceCacheTallyRunIDs[sourceID] == runID else { return }
                self.offlineSourceCacheSongSizes[sourceID] = window.sizes(entering: songs)
            } onSongFinished: { song, completed in
                backgroundRun.recordSongFinished()
                guard self.offlineSourceCacheTallyRunIDs[sourceID] == runID else { return }
                self.offlineSourceCacheTallies[sourceID]?.record(size: song.fileSize, completed: completed)
            }
        }
        offlineSourceCacheBatches.register(
            key: sourceID,
            value: OfflineSourceCacheBatchRun(task: batch),
            id: runID
        )
        backgroundRun.begin { [weak self] in
            guard let self, self.offlineSourceCacheTallyRunIDs[sourceID] == runID else { return }
            self.cancelSourceOfflineCache(sourceID: sourceID)
        }
        defer {
            offlineSourceCacheBatches.finish(key: sourceID, runID: runID)
            endOfflineSourceCacheRun(sourceID: sourceID, runID: runID)
            if offlineSourceCacheTallyRunIDs[sourceID] == runID {
                offlineSourceCacheTallyRunIDs[sourceID] = nil
                offlineSourceCacheTallies[sourceID] = nil
                offlineSourceCacheSongSizes[sourceID] = nil
            }
        }
        var result = await withTaskCancellationHandler {
            await batch.value
        } onCancel: {
            batch.cancel()
        }
        if offlineSourceCacheTallyRunIDs[sourceID] == runID,
           offlineSourceCacheTallies[sourceID]?.wasCancelled == true {
            result.wasCancelled = true
        }
        backgroundRun.end(success: result.succeeded)
        return result
    }

    /// 同 `downloadForOfflineBatch(songs:)`(并发、熔断、断网等网、计数一字不差),歌按页从曲库目录取:当前这一页
    /// 取完才读下一页,内存里至多一页。整源缓存的歌都在同一个源里:这个源停了(熔断、断网、空间不够),
    /// 剩下的(还没读的页也算)一并记作跳过 —— 与原来逐首数到底的数目相同,不为数它们去读目录。
    /// 计划之后被删掉、变得不能下的行不算在要下的里(原来点下去那一刻就没有它们)。读某一页失败时等一会儿再试,
    /// 还是读不了就停在那里,剩下的记作跳过。
    func downloadForOfflineBatch(
        pages: OfflineSourceCachePages,
        compactsAfterPin: Bool = true,
        onPage: (@MainActor ([Song]) -> Void)? = nil,
        onSongFinished: (@MainActor (Song, Bool) -> Void)? = nil
    ) async -> OfflineDownloadBatchResult {
        await downloadForOfflineBatch(
            feed: OfflineSourceCachePageFeed(pages: pages), plannedCount: pages.rowids.count, pageCount: pages.pageCount,
            compactsAfterPin: compactsAfterPin, onPage: onPage, onSongFinished: onSongFinished
        )
    }

    /// `downloadForOfflineBatch(pages:)` 的本体,按页给歌的那一边(整源的行号页、歌单的 id 页)由 `feed` 决定:
    /// 并发、熔断、断网等网、计数都在这里,两种页面走同一份。
    func downloadForOfflineBatch(
        feed: some OfflineBatchPageFeed,
        plannedCount: Int,
        pageCount: Int,
        compactsAfterPin: Bool = true,
        onPage: (@MainActor ([Song]) -> Void)? = nil,
        onSongFinished: (@MainActor (Song, Bool) -> Void)? = nil
    ) async -> OfflineDownloadBatchResult {
        var completedCount = 0
        var failedCount = 0
        var inProgressCount = 0
        var skippedCount = 0
        var byteCount: Int64 = 0
        var failureCounts: [OfflineBatchFailureCategory: Int] = [:]
        var breaker = OfflineBatchFailureBreaker()
        let maxConcurrent = min(Self.offlineBatchConcurrency, max(plannedCount, 1))

        plog("⬇️ Offline batch start songs=\(plannedCount) concurrency=\(maxConcurrent) pages=\(pageCount)")

        await withTaskGroup(of: OfflineDownloadSongResult.self) { group in
            // 同原来的 `nextAdmittedSong` / `enqueueNext`,写在这里而不是局部函数里:局部函数不跟着主线程,
            // 碰不了这一页(`feed` 在主线程上)。下一页由每次挑歌之前的 `feed.fill` 读好。
            await feed.fill(onPage: onPage)
            if feed.nextAdmitted(breaker, skipped: &skippedCount) != nil, await waitForReachableNetwork() == false,
               !Task.isCancelled {
                breaker.stopAll(.networkUnavailable)
            }
            for _ in 0..<maxConcurrent {
                await feed.fill(onPage: onPage)
                guard let song = feed.nextAdmitted(breaker, skipped: &skippedCount) else { break }
                feed.advance()
                group.addTask {
                    await self.downloadOfflineBatchSong(song, compactsAfterPin: compactsAfterPin)
                }
            }

            while let result = await group.next() {
                let snapshot = result.snapshot
                let sourceID = result.song.sourceID
                switch snapshot.state {
                case .cached, .pinned:
                    completedCount += 1
                    byteCount += snapshot.byteCount ?? result.fallbackByteCount
                    breaker.recordSuccess(sourceID: sourceID)
                    onSongFinished?(result.song, true)
                case .failed, .notCached:
                    failedCount += 1
                    let category = result.failureCategory ?? .other
                    failureCounts[category, default: 0] += 1
                    if let failureCategory = result.failureCategory {
                        let wasAdmitted = breaker.admits(sourceID: sourceID)
                        breaker.recordFailure(sourceID: sourceID, category: failureCategory)
                        if wasAdmitted, !breaker.admits(sourceID: sourceID) {
                            plog("⛔️ Offline batch stopped source=\(sourceID.prefix(8)) after '\(result.song.title)' category=\(failureCategory.rawValue)")
                        }
                    }
                    onSongFinished?(result.song, false)
                case .downloading:
                    inProgressCount += 1
                }

                guard !Task.isCancelled else {
                    group.cancelAll()
                    continue
                }
                await feed.fill(onPage: onPage)
                if feed.nextAdmitted(breaker, skipped: &skippedCount) != nil, await waitForReachableNetwork() == false,
                   !Task.isCancelled {
                    breaker.stopAll(.networkUnavailable)
                }
                if let song = feed.nextAdmitted(breaker, skipped: &skippedCount) {
                    feed.advance()
                    group.addTask {
                        await self.downloadOfflineBatchSong(song, compactsAfterPin: compactsAfterPin)
                    }
                }
            }
        }
        let requestedCount = plannedCount - feed.vanished
        let stopReason = Task.isCancelled ? nil : breaker.primaryStopReason
        plog("⬇️ Offline batch done requested=\(requestedCount) completed=\(completedCount) failed=\(failedCount) inProgress=\(inProgressCount) skipped=\(skippedCount) stop=\(stopReason?.rawValue ?? "none") bytes=\(byteCount / 1024 / 1024)MB pages=\(pageCount)")

        var result = OfflineDownloadBatchResult(
            requestedCount: requestedCount,
            completedCount: completedCount,
            failedCount: failedCount,
            inProgressCount: inProgressCount,
            byteCount: byteCount
        )
        result.stopReason = stopReason
        result.skippedCount = skippedCount
        result.failureCounts = failureCounts
        return result
    }
}

/// 按页给歌的那一边:`downloadForOfflineBatch(feed:)` 只通过它取歌(手里至多一页),不关心页是行号页还是 id 页。
@MainActor
protocol OfflineBatchPageFeed: AnyObject {
    /// 读过的页里计划了、却没取到的行。
    var vanished: Int { get }
    /// 手里这一页给完了就读下一页(读到有歌的一页为止);没有了、读不了、取消了就不读。
    func fill(onPage: (@MainActor ([Song]) -> Void)?) async
    /// 停在下一首能开始的歌上(不越过它);没有了或这一轮停了返回 nil。
    func nextAdmitted(_ breaker: OfflineBatchFailureBreaker, skipped: inout Int) -> Song?
    func advance()
}

/// `downloadForOfflineBatch(pages:)` 一首一首往外给歌:手里至多一页;这一页给完了才读下一页(`fill`)。
@MainActor
final class OfflineSourceCachePageFeed: OfflineBatchPageFeed {
    let pages: OfflineSourceCachePages
    // crash-pattern: allow library-array-property 至多一页(`OfflineSourceCachePages.pageSize`,物化上限 5,000 首)
    private var buffer: [Song] = []
    private var position = 0
    private var nextPage = 0
    /// 读过的页里计划了、却没取到的行(这期间删掉了、变得不能下了)。
    private(set) var vanished = 0
    /// 读某一页一直失败:停在这里。
    private(set) var readFailed = false
    /// 读一页失败后再试几次、每次隔多久。测试里改短。
    nonisolated(unsafe) static var pageRetries = 3
    nonisolated(unsafe) static var pageRetryDelay: Duration = .seconds(1)

    init(pages: OfflineSourceCachePages) {
        self.pages = pages
    }

    /// 手里这一页的下一首(不取走);这一页给完了是 nil,先 `fill`。
    var current: Song? { position < buffer.count ? buffer[position] : nil }

    /// 停在下一首能开始的歌上(不越过它,同 `downloadForOfflineBatch(songs:)` 的 `nextAdmittedSong`);这个源停了
    /// 就把剩下的(还没读的页也算)都记作跳过。只看手里这一页。
    func nextAdmitted(_ breaker: OfflineBatchFailureBreaker, skipped: inout Int) -> Song? {
        guard breaker.admits(sourceID: pages.sourceID) else {
            skipped += skipRemaining()
            return nil
        }
        while let song = current {
            if breaker.admits(sourceID: song.sourceID) { return song }
            advance()
            skipped += 1
        }
        if readFailed { skipped += skipRemaining() }
        return nil
    }

    /// 手里这一页给完了就读下一页(读到有歌的一页为止);没有了、读不了、取消了就不读。
    func fill(onPage: (@MainActor ([Song]) -> Void)?) async {
        while position >= buffer.count {
            guard !readFailed, nextPage < pages.pageCount, !Task.isCancelled else { return }
            guard let page = await Self.read(pages, page: nextPage) else {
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

    /// 下一首(必要时先读下一页);没有了时 nil。
    func next(onPage: (@MainActor ([Song]) -> Void)? = nil) async -> Song? {
        await fill(onPage: onPage)
        guard let song = current else { return nil }
        advance()
        return song
    }

    func advance() {
        position += 1
    }

    /// 剩下还没开始的(这一页里的,加上还没读的页的行数),全部记作跳过。
    func skipRemaining() -> Int {
        var skipped = max(0, buffer.count - position)
        position = buffer.count
        if nextPage < pages.pageCount {
            skipped += pages.rowids.count - nextPage * OfflineSourceCachePages.pageSize
            nextPage = pages.pageCount
        }
        return skipped
    }

    private nonisolated static func read(_ pages: OfflineSourceCachePages, page: Int) async -> (rows: Int, songs: [Song])? {
        for attempt in 0...pageRetries {
            do {
                return try await pages.songs(page: page)
            } catch {
                plog("⬇️ Offline source cache page \(page) from the catalog failed (attempt \(attempt + 1)): \(error)")
                guard attempt < pageRetries, (try? await Task.sleep(for: pageRetryDelay)) != nil else { break }
            }
        }
        return nil
    }
}

/// 整源缓存在跑时「正在下的那几首」要的大小:这一页和上一页的(并发的几首可能还在上一页)。
@MainActor
final class OfflineSourceCachePageSizes {
    private var previous: [String: Int64] = [:]

    func sizes(entering songs: [Song]) -> [String: Int64] {
        let current = Dictionary(songs.map { ($0.id, max($0.fileSize, 0)) }, uniquingKeysWith: { first, _ in first })
        defer { previous = current }
        return previous.merging(current) { _, new in new }
    }
}
