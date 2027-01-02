import Foundation
import PrimuseKit
#if os(iOS)
import UIKit
#endif

// MARK: - 用户点的重读批
//
// 「重新读取文件标签」按音乐源各一批,归服务持有,页面只看进度。点名的(状态页的筛选结果、一张专辑、选中的几首)点了就读,
// 排在最前面。一个文件夹、整个源先在主线程外把名单挑好(`MusicLibrary.tagRereadSelection`),几十万首的名单在盘上,读到哪一段
// 装哪一段;它们守着「仅在 Wi-Fi 下」,音乐源连不上时停下来等,和自动补读分着用读取位。
// 从专辑、文件夹、整个源点进来的,读好的行攒着一起写曲库,走到哪里记在盘上(`TagRereadJournal`),App 被系统结束了下次打开接着读。

extension MetadataBackfillService {
    /// 分段读: 每段交给调度器的首数有上限。大名单一段一段装, 没读完的一段记在盘上。
    private static let userTagRereadChunkSize = 48
    /// 攒到这么多行不管隔了多久都写一次。
    private static let maximumTagRereadRows = 1_000
    /// 写的时候一次合这么多行:逐行查库在主线程上,不一口气占着。
    private static let tagRereadWriteGroup = 200
    /// 停着等的时候隔这么久看一眼能不能读了。
    private static let tagRereadHoldPollInterval: Duration = .seconds(5)

    /// 页面读的是这一份。只跟着 `userTagRereadRevision` 重画,不跟着每一首。
    func userTagReread(forSource sourceID: String) -> MetadataTagRereadQueue? {
        _ = userTagRereadRevision
        return userTagRereads[sourceID]
    }

    /// 这一批不是用户暂停的:读着读着 App 没了,连着两次都没往前走,先停着等用户点继续。
    func userTagRereadStoppedByItself(forSource sourceID: String) -> Bool {
        userTagReread(forSource: sourceID)?.phase == .paused
            && tagRereadFeeds[sourceID]?.saved.keepsEndingAbruptly == true
    }

    private func updateUserTagReread(_ queue: MetadataTagRereadQueue?, forSource sourceID: String) {
        userTagRereads[sourceID] = queue
        userTagRereadRevision &+= 1
        userTagRereadPublishedAt = ProcessInfo.processInfo.systemUptime
    }

    /// 又读完一首。内网音乐源一秒读得了几十首,页面半秒看一次就够。
    private func noteUserTagRereadProgress() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - userTagRereadPublishedAt >= 0.5 else { return }
        userTagRereadPublishedAt = now
        userTagRereadRevision &+= 1
    }

    // MARK: Starting

    /// 状态页「重新读取筛选结果」。这个源已有一批没结束就并进去(去重), 暂停着的顺带接着读;
    /// 否则另起一批。返回新加入的首数。
    @discardableResult
    func enqueueUserTagReread(songIDs: [String], sourceID: String) -> Int {
        if var queue = userTagRereads[sourceID], queue.isActive {
            // 正在读大名单的先读这几首。大名单是用户暂停着的,只读这几首,读完接着停。
            let hasList = queue.hasListedSongs
            let added = queue.merge(songIDs, ahead: hasList)
            var resumed = false
            if hasList {
                resumed = queue.resume(onlyFor: songIDs)
            } else if queue.phase != .suspended {
                resumed = queue.resume()
            }
            goOnIfJustLaunched(&queue)
            updateUserTagReread(queue, forSource: sourceID)
            if !hasList, resumed { saveTagRereadPause(false, sourceID: sourceID) }
            plog("Tag reread batch merged source=\(sourceID.prefix(8)) added=\(added) total=\(queue.total) processed=\(queue.processed) resumed=\(resumed)")
            restartWaitingTagRereadRunner(sourceID: sourceID)
            return added
        }
        let queue = MetadataTagRereadQueue(songIDs: songIDs)
        guard queue.isActive else { return 0 }
        dropTagRereadFeed(sourceID: sourceID)
        updateUserTagReread(queue, forSource: sourceID)
        plog("Tag reread batch started source=\(sourceID.prefix(8)) total=\(queue.total)")
        launchUserTagRereadRunner(sourceID: sourceID)
        return queue.total
    }

    /// 一张专辑、一个文件夹或整个源。这个源已有一批没结束就接进去: 几首的先读, 这一批是用户暂停着的就只读这几首、
    /// 读完接着停; 大批的排在后面, 暂停着的顺带接着读。否则另起一批。同一处点的还没读完就不再加, 返回 false。
    @discardableResult
    func enqueueTagReread(_ order: TagRereadOrder) -> Bool {
        let sourceID = order.sourceID
        guard order.ids.count > 0, !isTagRereadListed(origin: order.origin, sourceID: sourceID) else { return false }
        var queue: MetadataTagRereadQueue
        var feed: TagRereadFeed
        if let running = userTagRereads[sourceID], running.isActive {
            queue = running
            feed = tagRereadFeeds[sourceID] ?? TagRereadFeed(sourceID: sourceID, queue: queue)
            if order.isLarge {
                queue.expect(order.ids.count)
                queue.resume()
            } else {
                queue.merge(order.ids.inMemory, ahead: true)
                queue.resume(onlyFor: order.ids.inMemory)
                goOnIfJustLaunched(&queue)
            }
        } else {
            dropTagRereadFeed(sourceID: sourceID)
            queue = order.isLarge
                ? MetadataTagRereadQueue(expecting: order.ids.count)
                : MetadataTagRereadQueue(songIDs: order.ids.inMemory)
            feed = TagRereadFeed(sourceID: sourceID, queue: queue)
        }
        feed.add(order)
        // 只为这几首开着的, 盘上仍记成暂停着: 这时 App 没了, 下次打开不自己往下读。
        _ = feed.setPaused(queue.staysPausedOtherwise)
        tagRereadJournal.save(feed.saved)
        tagRereadFeeds[sourceID] = feed
        updateUserTagReread(queue, forSource: sourceID)
        plog("Tag reread batch takes \(order.ids.count) songs source=\(sourceID.prefix(8)) total=\(queue.total) processed=\(queue.processed)")
        restartWaitingTagRereadRunner(sourceID: sourceID)
        return true
    }

    /// 刚打开 App 那一会儿, 上次没读完的一批要等启动忙完才接着读(`restoreTagRereads`)。用户这时点了什么, 就不等了。
    private func goOnIfJustLaunched(_ queue: inout MetadataTagRereadQueue) {
        if queue.phase == .suspended, foregroundIsActive() { queue.resume() }
    }

    /// 从这一处点的那些歌还在读。
    func isTagRereadListed(origin: String, sourceID: String) -> Bool {
        userTagRereads[sourceID]?.isActive == true && tagRereadFeeds[sourceID]?.isListed(origin: origin) == true
    }

    /// 正在读的那一批里还没读到的:挑新的一大批时跳过它们,同一首不读两遍。
    func pendingTagRereadParts(sourceID: String) -> [TagRereadFeed.Part] {
        guard let queue = userTagRereads[sourceID], queue.isActive, let feed = tagRereadFeeds[sourceID] else { return [] }
        return feed.pendingParts(queue)
    }

    // MARK: Pausing and cancelling

    func pauseUserTagReread(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.pause() else { return }
        updateUserTagReread(queue, forSource: sourceID)
        saveTagRereadPause(true, sourceID: sourceID)
        userTagRereadTasks[sourceID]?.cancel()
        plog("Tag reread batch paused source=\(sourceID.prefix(8)) processed=\(queue.processed)/\(queue.total)")
    }

    func resumeUserTagReread(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.resume() else { return }
        updateUserTagReread(queue, forSource: sourceID)
        saveTagRereadPause(false, sourceID: sourceID)
        plog("Tag reread batch resumed source=\(sourceID.prefix(8)) remaining=\(queue.remainingCount)")
        launchUserTagRereadRunner(sourceID: sourceID)
    }

    func cancelUserTagReread(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.cancel() else { return }
        updateUserTagReread(queue, forSource: sourceID)
        dropTagRereadFeed(sourceID: sourceID)
        userTagRereadTasks[sourceID]?.cancel()
        plog("Tag reread batch cancelled source=\(sourceID.prefix(8)) processed=\(queue.processed)/\(queue.total)")
    }

    /// 音乐源删掉了:没读完的不读了,也不留着等它回来。
    func dropUserTagRereads(forSourceIDs sourceIDs: Set<String>) {
        for sourceID in sourceIDs {
            tagRereadJournal.remove(sourceID: sourceID)
            guard userTagRereads[sourceID] != nil else { continue }
            cancelUserTagReread(sourceID: sourceID)
            tagRereadRows[sourceID] = nil
            updateUserTagReread(nil, forSource: sourceID)
        }
    }

    /// 完成提示已经给过: 页面重建或再次打开时不再弹。
    func markUserTagRereadResultAnnounced(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.shouldAnnounceResult else { return }
        queue.markResultAnnounced()
        updateUserTagReread(queue, forSource: sourceID)
    }

    /// 收起已经结束或取消的那一批的结果卡片。
    func dismissUserTagReread(sourceID: String) {
        guard let queue = userTagRereads[sourceID], !queue.isActive else { return }
        updateUserTagReread(nil, forSource: sourceID)
    }

    private func saveTagRereadPause(_ isPaused: Bool, sourceID: String) {
        guard let record = tagRereadFeeds[sourceID]?.setPaused(isPaused) else { return }
        tagRereadJournal.save(record)
    }

    /// 这一批结束、取消了:名单和盘上那一份都不要了。
    private func dropTagRereadFeed(sourceID: String) {
        guard tagRereadFeeds.removeValue(forKey: sourceID) != nil else { return }
        tagRereadJournal.remove(sourceID: sourceID)
        removeUnusedTagRereadLists()
    }

    private func removeUnusedTagRereadLists() {
        // 上次留下的还没认领完:哪些名单还有用说不准。
        guard hasRestoredTagRereads else { return }
        let names = tagRereadFeeds.values.flatMap { $0.saved.parts.compactMap(\.file?.name) }
        ScrapeIDsFile.enqueueRemoval(beside: tagRereadJournal.listAnchor, keepingAll: Set(names))
    }

    // MARK: Running

    private func launchUserTagRereadRunner(sourceID: String) {
        guard userTagRereads[sourceID]?.phase == .running else { return }
        // 这一趟还在读: 新并进来的歌由它接着读。
        if let current = userTagRereadTasks[sourceID], !current.isCancelled { return }
        // 被暂停 / 取消的那一趟可能还在等在读的几首收尾; 新的一趟等它退出再取剩下的,
        // 同一首不会被两趟同时读。
        let previous = userTagRereadTasks[sourceID]
        let generation = (userTagRereadGenerations[sourceID] ?? 0) &+ 1
        userTagRereadGenerations[sourceID] = generation
        userTagRereadTasks[sourceID] = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.runUserTagReread(sourceID: sourceID, generation: generation)
        }
    }

    /// 停着等 Wi-Fi、等音乐源的那一趟隔几秒才看一眼: 又点了别的就换一趟, 点名的几首不跟着它等。
    private func restartWaitingTagRereadRunner(sourceID: String) {
        if tagRereadHolds[sourceID] != nil { userTagRereadTasks[sourceID]?.cancel() }
        launchUserTagRereadRunner(sourceID: sourceID)
    }

    private func runUserTagReread(sourceID: String, generation: Int) async {
        await readUserTagRereads(sourceID: sourceID)
        // 暂停、取消、系统打断: 读好的先写进曲库, 再放开这个源。
        await writeTagRereadRows(sourceID: sourceID, isFinal: true)
        if userTagRereadHolderSourceIDs.contains(sourceID) { releaseUserTagRereadSource(sourceID) }
        endTagRereadBackgroundTimeIfDrained()
        guard userTagRereadGenerations[sourceID] == generation else { return }
        userTagRereadTasks[sourceID] = nil
        // 收尾那一会儿里又点了新的一批。
        launchUserTagRereadRunner(sourceID: sourceID)
    }

    private func readUserTagRereads(sourceID: String) async {
        while !Task.isCancelled {
            guard var queue = userTagRereads[sourceID], queue.phase == .running else { return }
            let batchID = queue.id
            if queue.remainingCount == 0 {
                guard await finishUserTagReread(sourceID: sourceID, batchID: batchID) else { continue }
                return
            }
            if tagRereadFeeds[sourceID]?.hasUnwrittenNamedPart(queue) == true {
                await writeTagRereadRows(sourceID: sourceID, isFinal: true)
                continue
            }
            if queue.pauseAgainIfDone() {
                updateUserTagReread(queue, forSource: sourceID)
                plog("Tag reread batch pauses again source=\(sourceID.prefix(8)) processed=\(queue.processed)/\(queue.total)")
                return
            }
            if let hold = currentTagRereadHold(sourceID: sourceID) {
                await waitOutTagRereadHold(hold, sourceID: sourceID)
                continue
            }
            if queue.needsNextSegment {
                await loadNextTagRereadSegment(sourceID: sourceID, batchID: batchID)
                continue
            }
            guard let scheduler = await occupySourceForUserTagReread(sourceID) else { return }
            guard var next = userTagRereads[sourceID], next.id == batchID, next.phase == .running else { continue }
            let songIDs = next.takeNextRun(limit: Self.userTagRereadChunkSize)
            guard !songIDs.isEmpty else {
                userTagRereads[sourceID]?.returnUnfinished()
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            updateUserTagReread(next, forSource: sourceID)
            // 点名的读完、轮到大名单时(或者反过来), 自动补读分到的读取位跟着变。
            maintenance.setGroupsWrites(hasLargeTagRereadRunning)
            wakeReaders()
            await prefetchForTagReread(songIDs, sourceID: sourceID)
            let pass = await runTagRereadPass(
                songIDs: songIDs,
                sourceID: sourceID,
                scheduler: scheduler
            ) { [weak self] songID in
                guard let self else { return .skipped }
                return await self.readForUserTagReread(
                    songID: songID,
                    sourceID: sourceID,
                    batchID: batchID
                )
            } progress: { [weak self] _ in
                self?.endTagRereadBackgroundTimeIfDrained()
            }
            if userTagRereads[sourceID]?.id == batchID {
                userTagRereads[sourceID]?.returnUnfinished()
            }
            if pass.isCancelled { return }
            if (tagRereadYieldRequests[sourceID] ?? 0) > 0 {
                plog("Tag reread batch yielding source=\(sourceID.prefix(8)) to another reread")
                await writeTagRereadRows(sourceID: sourceID, isFinal: true)
                releaseUserTagRereadSource(sourceID)
            }
        }
    }

    /// 占住这个源再读。段与段之间不放, 有人请它让路时才放。文件夹扫描里的重读或「恢复文件标签」正占着、
    /// 或刚请这一批让过路: 等它们读完再接着读, 不在同一个源上叠两批。返回 nil: 这一趟被取消了。
    private func occupySourceForUserTagReread(
        _ sourceID: String
    ) async -> MetadataReadScheduler<String, MetadataTagRereadBatch.Outcome>? {
        if userTagRereadHolderSourceIDs.contains(sourceID) { return batchSchedulers[sourceID] }
        while !Task.isCancelled,
              batchRereadingSourceIDs.contains(sourceID)
                || (tagRereadYieldRequests[sourceID] ?? 0) > 0 {
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard !Task.isCancelled, batchRereadingSourceIDs.insert(sourceID).inserted else { return nil }
        userTagRereadHolderSourceIDs.insert(sourceID)
        return beginRegisteredTagReread(sourceID: sourceID)
    }

    private func releaseUserTagRereadSource(_ sourceID: String) {
        endRegisteredTagReread(sourceID: sourceID)
        userTagRereadHolderSourceIDs.remove(sourceID)
        batchRereadingSourceIDs.remove(sourceID)
        maintenance.setGroupsWrites(hasLargeTagRereadRunning)
        library.flushDeferredLibraryMaintenance()
        Task { [weak self] in await self?.refreshStatusSnapshotOffMain() }
    }

    /// 都有了结果:读好的写进曲库、放开这个源,再算这一批结束。返回 false:写的那一会儿里又有歌要读了。
    private func finishUserTagReread(sourceID: String, batchID: UUID) async -> Bool {
        await writeTagRereadRows(sourceID: sourceID, isFinal: true)
        if userTagRereadHolderSourceIDs.contains(sourceID) { releaseUserTagRereadSource(sourceID) }
        guard var queue = userTagRereads[sourceID], queue.id == batchID, queue.phase == .running else { return true }
        guard queue.finishIfDrained() else { return false }
        updateUserTagReread(queue, forSource: sourceID)
        let hadFeed = tagRereadFeeds[sourceID] != nil
        dropTagRereadFeed(sourceID: sourceID)
        announceUserTagRereadFinished(queue)
        if hadFeed { tagRereadFinishedHandler?(sourceID, queue) }
        return true
    }

    private func announceUserTagRereadFinished(_ queue: MetadataTagRereadQueue) {
        plog("Tag reread batch finished total=\(queue.total) completed=\(queue.completed) failed=\(queue.failed) skipped=\(queue.skipped)")
        // 页面不在前台时这一批也会读完; App 不在前台就照整源读取的做法发一条完成通知,
        // 回到页面时页面自己再给一次结果提示。
        NoticeCenter.shared.post(NoticeDrafts.tagRereadFinished(
            completed: queue.completed, failed: queue.failed, skipped: queue.skipped, processed: queue.processed
        ))
    }

    /// 百度网盘这类每首要先换下载地址的:手上这一段一次换好,不让每一首各问一次(同自动补读,见 `prefetchMetadata`)。
    private func prefetchForTagReread(_ songIDs: [String], sourceID: String) async {
        guard songIDs.count > 1, let lookup = library.lookupOutsideTheModel,
              let rows = library.storedSongsOutsideTheModel(songIDs, lookup: lookup, observed: false) else { return }
        let songs = rows.compactMap { $0 }
        guard let first = songs.first, let connector = try? await sourceManager.auxiliaryConnector(for: first),
              !Task.isCancelled else { return }
        await connector.prefetchMetadata(paths: songs.map(\.filePath))
    }

    /// 结果当场记进这一批, 不等调度器回调: 暂停或取消时已经写进资料库的那一首也算读完。
    /// 被暂停 / 取消 / 后台到期打断的读取不算失败, 留在待读里, 接着读时再读。
    private func readForUserTagReread(
        songID: String,
        sourceID: String,
        batchID: UUID
    ) async -> MetadataTagRereadBatch.Outcome {
        let isListed = userTagRereads[sourceID]?.readsListedSongs == true
        // 又点了别的几首, 或者别的重读等着用这个源: 手上这一段剩下的先放回待读。
        let givesWay = { [self] in
            userTagRereads[sourceID]?.isRunOutdated == true || (tagRereadYieldRequests[sourceID] ?? 0) > 0
        }
        // 几个小时的重读不和刚点的歌抢同一个音乐源: 等它出了声再读。
        if isListed { await yieldWhilePlaybackLoads(from: sourceID, unless: givesWay) }
        // 没了 Wi-Fi、开了离线、音乐源连不上: 剩下的也不去试。
        guard !Task.isCancelled, !givesWay(), currentTagRereadHold(sourceID: sourceID) == nil else { return .skipped }
        if let record = tagRereadFeeds[sourceID]?.noteReading() { tagRereadJournal.save(record) }
        let isGrouped = tagRereadFeeds[sourceID]?.batchID == batchID
        let result = await rereadTags(
            songID: songID, expectedSourceID: sourceID, writesWithBatch: isGrouped, takesEmbeddedCover: true
        )
        let outcome: MetadataTagRereadBatch.Outcome
        switch result {
        case .completed:
            outcome = .completed
            tagRereadFeeds[sourceID]?.noteReached(songID)
        case .failed:
            if Task.isCancelled { return .failed }
            // 点名的几首读不到就说读不到, 同单首的「重新读取」。
            if isListed {
                switch MetadataBackfillDiagnostics(store: maintenance)[songID]?.state {
                case .sourceUnavailable:
                    guard tagRereadFeeds[sourceID]?.outage.noteUnreachable(songID) == true else { return .failed }
                case .retryPending:
                    tagRereadFeeds[sourceID]?.outage.noteStumble()
                default:
                    tagRereadFeeds[sourceID]?.noteReached(songID)
                }
            }
            outcome = .failed
        case .alreadyReading, .unsupported:
            outcome = .skipped
        }
        if userTagRereads[sourceID]?.id == batchID {
            userTagRereads[sourceID]?.record(songID, outcome: outcome)
            noteUserTagRereadProgress()
        }
        return outcome
    }

    /// 装下一段。装之前手上那一段都有了结果; 到了该写的时候把读好的写进曲库, 记下走到这里。
    private func loadNextTagRereadSegment(sourceID: String, batchID: UUID) async {
        await writeTagRereadRows(sourceID: sourceID, isFinal: false)
        guard !Task.isCancelled, userTagRereads[sourceID]?.id == batchID else { return }
        guard let part = tagRereadFeeds[sourceID]?.nextPart else {
            plog("Tag reread: nothing left to load, the rest is skipped source=\(sourceID.prefix(8))")
            userTagRereads[sourceID]?.skipUnloaded()
            return
        }
        var position = part.position
        var songIDs: [String]? = part.leftOver
        if part.leftOver.isEmpty, let file = part.file {
            position = min(file.count, part.position + Self.userTagRereadChunkSize)
            var list = part.list
            if list == nil {
                let opened = await ScrapeIDsFile.openOffTheMain(file, beside: tagRereadJournal.listAnchor)
                list = opened.map { ScrapeIDList.file($0) }
                guard !Task.isCancelled else { return }
                tagRereadFeeds[sourceID]?.setList(list, ofPart: part.id)
            }
            songIDs = await list?.ids(in: part.position..<position)
        }
        guard !Task.isCancelled, var queue = userTagRereads[sourceID],
              queue.id == batchID, queue.phase == .running else { return }
        guard let songIDs else {
            plog("Tag reread: a list of \(part.file?.count ?? 0) songs could not be read, the rest is skipped source=\(sourceID.prefix(8))")
            tagRereadFeeds[sourceID]?.take([], ofPart: part.id, upTo: .max)
            queue.skipUnloaded(part.unloaded)
            updateUserTagReread(queue, forSource: sourceID)
            return
        }
        tagRereadFeeds[sourceID]?.take(songIDs, ofPart: part.id, upTo: position)
        queue.load(songIDs, except: tagRereadFeeds[sourceID]?.readAhead ?? [])
        userTagRereads[sourceID] = queue
    }

    // MARK: Reading slots

    /// 这个源上用户点的那一批此刻读的是大名单, 不是点名的几首。
    private func isReadingTagRereadList(_ sourceID: String) -> Bool {
        userTagRereadHolderSourceIDs.contains(sourceID) && userTagRereads[sourceID]?.readsListedSongs == true
    }

    private var hasLargeTagRereadRunning: Bool {
        userTagRereadHolderSourceIDs.contains { isReadingTagRereadList($0) }
    }

    /// 占着读取位的都是读大名单的重读: 它们要读几个小时, 自动补读跟着分到一份, 见 `TagRereadSlotShare`。
    /// 点名的几首、「恢复文件标签」和文件夹扫描里的重读一会儿就完, 读取位全给它们。
    var sharesReadingSlotsWithTagRereads: Bool {
        !batchSchedulers.isEmpty && batchSchedulers.keys.allSatisfy { isReadingTagRereadList($0) }
    }

    /// 两边合起来能用几个读取位。各自的预算看各自的音乐源, 取宽的那一个; 谁也不超过自己的。
    var sharedReadingSlots: Int {
        userTagRereadHolderSourceIDs.reduce(automaticReadingBudget.workerCount) {
            max($0, tagRereadBudget(sourceID: $1).workerCount)
        }
    }

    func tagRereadLimits(sourceID: String) -> MetadataBackfillExecutionLimits {
        let budget = tagRereadBudget(sourceID: sourceID)
        #if os(iOS)
        if UIApplication.shared.applicationState != .active {
            return MetadataBackfillExecutionLimits(
                workerCount: 0, snapshotLimit: budget.snapshotLimit,
                interRequestDelay: budget.interRequestDelay, flushInterval: budget.flushInterval
            )
        }
        #endif
        let automatic = automaticReadsInFlight
        let others = batchSchedulers.filter { $0.key != sourceID }.values.reduce(0) { $0 + $1.inFlightCount }
        var workerCount = budget.workerCount - automatic - others
        if isReadingTagRereadList(sourceID) {
            if !sharesReadingSlotsWithTagRereads {
                // 别的源上有点名的几首、「恢复文件标签」: 至少给它们留一个。
                workerCount = budget.workerCount - automatic - max(1, others)
            } else if isReadingAutomatically, executionLimits.workerCount > 0 {
                workerCount = min(budget.workerCount, tagRereadSlots.rereadWorkers(
                    slots: sharedReadingSlots, automaticInFlight: automatic, othersInFlight: others
                ))
            }
        }
        return budget.withWorkerCount(max(0, workerCount))
    }

    // MARK: Waiting

    /// 这一批此刻能不能读。点名的几首不守 Wi-Fi、不等音乐源, 同单首的「重新读取」: 点了就读, 读不到就说读不到。
    func currentTagRereadHold(sourceID: String) -> TagRereadHold? {
        guard let feed = tagRereadFeeds[sourceID] else { return nil }
        guard library.isUsable, maintenance.isReady else { return .libraryNotReady }
        guard manuallyReadableSourceIDs().contains(sourceID) else { return .sourceTurnedOff }
        guard userTagRereads[sourceID]?.readsListedSongs == true else { return nil }
        if sourceManager.isSourceManuallyOffline(sourceID) { return .offlineMode }
        // 本机文件夹不用网络,除非它放在 iCloud 这类云盘里:读标签会把文件取下来。
        if tagRereadNetworkIsBlocked?() ?? shouldBlockForCellular(),
           !networkGateExemptSourceIDs().contains(sourceID)
            || sourceManager.cloudBackedLocalSourceIDs.contains(sourceID) { return .waitingForWiFi }
        return feed.waitsForSource ? .sourceUnreachable : nil
    }

    /// 停着等的时候不占这个源: 自动补读照常读, 文件夹扫描也用得上它。
    private func waitOutTagRereadHold(_ hold: TagRereadHold, sourceID: String) async {
        await writeTagRereadRows(sourceID: sourceID, isFinal: true)
        if userTagRereadHolderSourceIDs.contains(sourceID) { releaseUserTagRereadSource(sourceID) }
        plog("Tag reread batch waits (\(hold)) source=\(sourceID.prefix(8))")
        let network = NetworkMonitor.shared.pathGeneration
        if hold == .sourceUnreachable { tagRereadFeeds[sourceID]?.beginWaitingForSource() }
        while !Task.isCancelled, userTagRereads[sourceID]?.phase == .running {
            // 换了网络: 不等满, 马上再试。
            if NetworkMonitor.shared.pathGeneration != network { tagRereadFeeds[sourceID]?.retryAt = nil }
            let current = currentTagRereadHold(sourceID: sourceID)
            if tagRereadHolds[sourceID] != current { tagRereadHolds[sourceID] = current }
            guard let current else { return }
            let pause: Duration = current == .libraryNotReady ? .milliseconds(500) : Self.tagRereadHoldPollInterval
            try? await Task.sleep(for: pause)
        }
        if tagRereadHolds[sourceID] != nil { tagRereadHolds[sourceID] = nil }
    }

    // MARK: Writing

    /// 重读读好的行攒着一起写: 一首写一次的话, 几万首就是几万次写盘, 每次还带着列表刷新。
    func holdTagRereadRow(_ song: Song) {
        tagRereadRows[song.sourceID, default: TagRereadRows()].hold(song)
    }

    /// 读好还没写进曲库的那些。曲库里它们还是没读过的样子, 自动补读选批、开读时都要避开。
    var unwrittenTagRereadSongIDs: Set<String> {
        tagRereadRows.values.reduce(into: []) { $0.formUnion($1.songIDs) }
    }

    /// 写进曲库, 再把走到哪里记在盘上。`isFinal` 为假时照自动补读的节奏: 没到点、列表正在滑就先攒着。
    private func writeTagRereadRows(sourceID: String, isFinal: Bool) async {
        // 别处(退到后台收尾)可能也在写: 都写完了才轮到这一次。
        while let writer = tagRereadRows[sourceID]?.writer { await finishTagRereadWriter(writer, sourceID: sourceID) }
        if !isFinal, let rows = tagRereadRows[sourceID], !rows.waiting.isEmpty,
           !isTagRereadWriteDue(rows, sourceID: sourceID) { return }
        // 到这一刻有了结果的, 读好的行都在手上, 两样在同一拍取: 行写完了, 才照它记盘。
        let reached = userTagRereads[sourceID].flatMap { tagRereadFeeds[sourceID]?.reached($0) }
        guard let songs = tagRereadRows[sourceID]?.startWriting(), !songs.isEmpty else {
            return noteTagRereadsWritten(reached, sourceID: sourceID, stops: isFinal)
        }
        // 单独一个任务: 暂停、取消掉的是读, 读好的照样写完。
        let writer = Task { [weak self] in
            guard let self else { return }
            await self.storeTagRereadRows(songs, sourceID: sourceID)
            self.noteTagRereadsWritten(reached, sourceID: sourceID, stops: isFinal)
        }
        tagRereadRows[sourceID]?.writer = writer
        await finishTagRereadWriter(writer, sourceID: sourceID)
        // 剩余数跟着写过的行走, 读的这边不等它数完。放开这个源时另外会数。
        if !isFinal { Task { [weak self] in _ = await self?.refreshRemainingCountsOffMain() } }
    }

    private func finishTagRereadWriter(_ writer: Task<Void, Never>, sourceID: String) async {
        await writer.value
        if tagRereadRows[sourceID]?.writer == writer { tagRereadRows[sourceID]?.finishWriting() }
    }

    private func noteTagRereadsWritten(_ reached: TagRereadRecord?, sourceID: String, stops: Bool) {
        guard let reached, tagRereadFeeds[sourceID]?.batchID == reached.id,
              let record = tagRereadFeeds[sourceID]?.noteWritten(reached, stops: stops) else { return }
        if record.parts.isEmpty {
            tagRereadJournal.remove(sourceID: sourceID)
        } else {
            tagRereadJournal.save(record)
        }
        removeUnusedTagRereadLists()
    }

    private func storeTagRereadRows(_ songs: [Song], sourceID: String) async {
        libraryPublishDepth += 1
        libraryPublishGeneration &+= 1
        defer {
            libraryPublishDepth -= 1
            libraryPublishGeneration &+= 1
        }
        var ids = Set<String>()
        var written = 0
        for start in stride(from: 0, to: songs.count, by: Self.tagRereadWriteGroup) {
            let resolved = resolvedTagRereadRows(songs[start..<min(songs.count, start + Self.tagRereadWriteGroup)])
            let changed = resolved.filter { library.storedSong(id: $0.id) != $0 }
            if !changed.isEmpty { await library.replaceSongsPreparedOffMain(changed, maintenance: .deferred) }
            ids.formUnion(resolved.map(\.id))
            written += changed.count
        }
        guard !ids.isEmpty else { return }
        tagReadsPublishedHandler?(ids)
        tagReadsConcludedHandler?(ids)
        plog("Tag reread: wrote \(written) of \(ids.count) rows source=\(sourceID.prefix(8))")
    }

    /// 攒着的那一会儿里用户可能改了标签、换了封面: 照此刻库里的那一行再合一次, 改过的留着。这一会儿里恢复了文件标签的,
    /// 读好的那一行还带着他撤掉的改动: 不写, 退回去重新读一遍。
    private func resolvedTagRereadRows(_ songs: ArraySlice<Song>) -> [Song] {
        let readable = backfillableSourceIDs()
        return songs.compactMap { row in
            if let resolved = backfillResultForApply(row, backfillableSourceIDs: readable) { return resolved }
            if row.userMetadataEditedAt != nil, let live = library.storedSong(id: row.id), live.userMetadataEditedAt == nil {
                userTagRereads[row.sourceID]?.reopen(row.id)
            }
            return nil
        }
    }

    private func isTagRereadWriteDue(_ rows: TagRereadRows, sourceID: String) -> Bool {
        if rows.waiting.count >= Self.maximumTagRereadRows { return true }
        let now = Date()
        let limits = tagRereadBudget(sourceID: sourceID)
        guard LibraryPublishTimingPolicy.isBackfillPublishDue(
            pendingCount: rows.waiting.count,
            batchSize: limits.flushBatchSize,
            flushInterval: limits.flushInterval,
            sinceLastPublish: now.timeIntervalSince(rows.writtenAt),
            librarySongCount: publishSpacingSongCount()
        ) else { return false }
        return LibraryPublishTimingPolicy.isSettled(UserScrollActivityMonitor.shared.activity(now: now), now: now)
    }

    // MARK: Leaving and coming back

    /// 上次退出时没读完的,接着读。`delay`:让启动先忙完,刚打开那一会儿不去连音乐源。
    func restoreTagRereads(after delay: Duration = .zero) async {
        let records = await tagRereadJournal.load()
        for record in records where userTagRereads[record.sourceID]?.isActive != true {
            guard record.remaining > 0 else {
                tagRereadJournal.remove(sourceID: record.sourceID)
                continue
            }
            let feed = TagRereadFeed(resuming: record)
            tagRereadFeeds[record.sourceID] = feed
            tagRereadJournal.save(feed.saved)
            updateUserTagReread(MetadataTagRereadQueue(
                expecting: feed.unloaded, named: feed.named,
                completed: record.completed, failed: record.failed, skipped: record.skipped,
                phase: feed.saved.isPaused ? .paused : .suspended, id: record.id
            ), forSource: record.sourceID)
            plog("Tag reread batch restored source=\(record.sourceID.prefix(8)) remaining=\(record.remaining) paused=\(feed.saved.isPaused) abruptEnds=\(feed.saved.abruptEnds)")
        }
        hasRestoredTagRereads = true
        removeUnusedTagRereadLists()
        guard !records.isEmpty else { return }
        try? await Task.sleep(for: delay)
        if foregroundIsActive() { resumeUserTagRereadsInForeground() }
    }

    func applyUserTagRereadScenePhase(_ phase: ScenePhaseKind) {
        switch phase {
        case .inactive:
            // 非前台时批的预算是 0, 在读的照常读完, 不用另做什么。
            break
        case .background:
            suspendWaitingTagRereads()
            saveTagRereadsWhenLeaving()
            beginTagRereadBackgroundTimeIfNeeded()
        case .active:
            resumeUserTagRereadsInForeground()
        }
    }

    /// 回到前台: 被系统打断的批接着读, 停在 0 预算上的那一趟重新放行。
    private func resumeUserTagRereadsInForeground() {
        endTagRereadBackgroundTimeIfDrained()
        for sourceID in Array(userTagRereads.keys) {
            guard var queue = userTagRereads[sourceID], queue.phase == .suspended,
                  queue.resume() else { continue }
            updateUserTagReread(queue, forSource: sourceID)
            plog("Tag reread batch resumed in foreground source=\(sourceID.prefix(8)) remaining=\(queue.remainingCount)")
            launchUserTagRereadRunner(sourceID: sourceID)
        }
        for scheduler in batchSchedulers.values { scheduler.configurationChanged() }
    }

    /// 停着等的那几批(没有 Wi-Fi、连不上)退到后台就不再隔几秒看一眼: 放着歌时 App 在后台一直醒着。
    private func suspendWaitingTagRereads() {
        #if os(iOS)
        for sourceID in Array(tagRereadHolds.keys) {
            guard var queue = userTagRereads[sourceID], queue.suspend() else { continue }
            updateUserTagReread(queue, forSource: sourceID)
            userTagRereadTasks[sourceID]?.cancel()
        }
        #endif
    }

    /// 退到后台: 读好的马上写、走到哪一首马上记, 不等还在读的几首。系统随时可能收走执行时间、结束 App,
    /// 每次只打开一小会儿的, 下次也接得上。
    private func saveTagRereadsWhenLeaving() {
        for sourceID in Array(tagRereadFeeds.keys) {
            Task { [weak self] in
                await self?.writeTagRereadRows(sourceID: sourceID, isFinal: true)
                self?.endTagRereadBackgroundTimeIfDrained()
            }
        }
    }

    /// Mac 退出 App 没有「退到后台」那一步, 之后也没有机会再写: 读好的行当场写进曲库, 走到哪一首跟着记下。
    func saveTagRereadsBeforeExit() {
        guard !tagRereadFeeds.isEmpty else { return }
        for sourceID in Array(tagRereadRows.keys) {
            let songs = tagRereadRows[sourceID]?.takeAll() ?? []
            library.replaceSongs(resolvedTagRereadRows(songs[...]))
        }
        library.commitQueuedCatalogWritesBeforeExit()
        for sourceID in Array(tagRereadFeeds.keys) {
            let reached = userTagRereads[sourceID].flatMap { tagRereadFeeds[sourceID]?.reached($0) }
            noteTagRereadsWritten(reached, sourceID: sourceID, stops: true)
        }
        tagRereadJournal.finishBeforeExit()
    }

    private var userTagRereadInFlightCount: Int {
        userTagRereads.keys.reduce(0) { $0 + (batchSchedulers[$1]?.inFlightCount ?? 0) }
    }

    /// 退到后台时手上还有在读的、或读好没写的: 申请一段后台时间收尾。不再发起新的读取 —— 批的预算
    /// 在非前台时是 0。到期还没读完就停在这里, 剩下的记着, 回到前台接着读。
    private func beginTagRereadBackgroundTimeIfNeeded() {
        #if os(iOS)
        guard tagRereadBackgroundTaskID == .invalid,
              UIApplication.shared.applicationState != .active else { return }
        let inFlight = userTagRereadInFlightCount
        guard inFlight > 0 || tagRereadRows.values.contains(where: { !$0.songIDs.isEmpty }) else { return }
        let generation = UUID()
        tagRereadBackgroundGeneration = generation
        tagRereadBackgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "primuse.tag-reread"
        ) { [weak self] in
            // 到期回调在主线程上; 返回之前必须把断言交还。
            MainActor.assumeIsolated {
                guard let self, self.tagRereadBackgroundGeneration == generation else { return }
                if UIApplication.shared.applicationState != .active {
                    self.suspendUserTagRereadsForBackground()
                }
                self.endTagRereadBackgroundTimeIfHeld()
            }
        }
        plog("Tag reread: beginBackgroundTask id=\(tagRereadBackgroundTaskID.rawValue) inFlight=\(inFlight)")
        #endif
    }

    /// 后台时间到期: 在读的取消, 剩下的(连同被取消的)记着等回到前台。
    private func suspendUserTagRereadsForBackground() {
        for sourceID in Array(userTagRereads.keys) {
            guard var queue = userTagRereads[sourceID], queue.suspend() else { continue }
            updateUserTagReread(queue, forSource: sourceID)
            userTagRereadTasks[sourceID]?.cancel()
            plog("Tag reread batch suspended (background time expired) source=\(sourceID.prefix(8)) remaining=\(queue.remainingCount)")
        }
    }

    /// 在读的都读完、读好的也都写进曲库了, 才把后台时间交还。
    private func endTagRereadBackgroundTimeIfDrained() {
        #if os(iOS)
        guard tagRereadBackgroundTaskID != .invalid else { return }
        if UIApplication.shared.applicationState != .active {
            guard userTagRereadInFlightCount == 0 else { return }
            let unwritten = tagRereadRows.filter { !$0.value.waiting.isEmpty && $0.value.writer == nil }.map(\.key)
            for sourceID in unwritten {
                Task { [weak self] in
                    await self?.writeTagRereadRows(sourceID: sourceID, isFinal: true)
                    self?.endTagRereadBackgroundTimeIfDrained()
                }
            }
            guard unwritten.isEmpty, !tagRereadRows.values.contains(where: { $0.writer != nil }) else { return }
        }
        endTagRereadBackgroundTimeIfHeld()
        #endif
    }

    private func endTagRereadBackgroundTimeIfHeld() {
        #if os(iOS)
        guard tagRereadBackgroundTaskID != .invalid else { return }
        let id = tagRereadBackgroundTaskID
        tagRereadBackgroundGeneration = nil
        tagRereadBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
        plog("Tag reread: endBackgroundTask id=\(id.rawValue)")
        #endif
    }
}

// MARK: - 恢复文件标签时的封面

extension MetadataBackfillService {
    /// 「恢复文件标签」之前先放开单曲刮削、手动挑的封面：这种封面撤了「用户编辑」标记也一直留着，文件里自己那张
    /// 就永远换不回来，刮错的封面也去不掉（#746）。只放开能按文件重读的歌，交回放开的那几张。
    func releaseChosenCovers(songIDs: [String]) -> [String: String] {
        var released: [String: String] = [:]
        var rows: [Song] = []
        for songID in songIDs {
            guard var song = library.storedSong(id: songID), let cover = song.coverArtFileName,
                  StoredArtworkOrigin.resolve(cover) == .selected, canRereadTags(for: song) else { continue }
            released[songID] = cover
            song.coverArtFileName = nil
            rows.append(song)
        }
        if !rows.isEmpty { library.replaceSongs(rows) }
        return released
    }

    /// 读完了：文件里没有封面、或者没读成的，放回刚才那张，和别的字段一样「文件里没有就留着现在的」。
    /// 文件里有、要等露面再读的不放回去。
    func returnReleasedCovers(_ released: [String: String]) {
        var rows: [Song] = []
        for (songID, cover) in released {
            guard var song = library.storedSong(id: songID), song.coverArtFileName?.isEmpty != false,
                  deferredArtworkState(for: song) != .awaitingDisplay else { continue }
            song.coverArtFileName = cover
            rows.append(song)
        }
        if !rows.isEmpty { library.replaceSongs(rows) }
        if !released.isEmpty { plog("🔁 restore file tags: chosen covers released=\(released.count) kept=\(rows.count)") }
    }
}
