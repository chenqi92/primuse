import Foundation

/// 用户点的一批「重新读取文件标签」: 状态页的筛选结果、一张专辑、一个文件夹, 或者整个音乐源。
/// 按音乐源一批, 由回填服务持有, 页面只发起、显示、暂停 / 继续 / 取消 —— 离开页面、关掉弹出页
/// 都不影响它。
///
/// 这里只管账: 哪些还没读、哪些交给了调度器、读完的各算哪一类、现在处在哪个阶段。
/// 真正的读取、并发预算和后台时间由服务决定。
///
/// 歌分两种。点名的(状态页的筛选结果、一张专辑、选中的几首)整份在内存里, 总是先读。文件夹、整个源的
/// 名单可能有几十万首, 不摆在内存里: 开始时只记个数(`expect`), 眼前这一段读完了再装下一段
/// (`needsNextSegment`、`load`), 已经有结果的随即从内存里去掉, 只留计数。
public struct MetadataTagRereadQueue: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case running
        /// 用户点了暂停: 不再发起新的读取, 读完的保留, 点继续接着读剩下的。
        case paused
        /// 系统收回了执行时间(退到后台、后台时间到期): 剩下的记着,
        /// 回到前台自动接着读。用户看到的仍是「在读」, 不单独提示。
        case suspended
        case finished
        case cancelled
    }

    /// 一批一个: 被取消的旧批还在收尾时, 它迟到的结果不会记进同一个源上新起的那一批。
    public let id: UUID
    public private(set) var phase: Phase
    /// 点名的, 按先后, 去过重。
    private var named: [String]
    /// 名单里装进来的眼前这一段, 按先后, 和上面的不重复。
    private var segment: [String] = []
    /// 上面两份合起来。
    private var members: Set<String>
    /// `members` 里已经有结果的(读完、失败或跳过), 不会再读。
    private var settled: Set<String> = []
    /// `named` 里还没有结果的。
    private var unreadNamed: Set<String>
    /// 名单里还没装进来的首数。
    public private(set) var unloadedCount = 0
    /// 有了结果、已经不在内存里的首数。
    private var releasedCount = 0
    /// 交给当前这一趟调度器、还没有结果的。调度器退出时放回待读。
    private var dispatched: Set<String> = []
    /// 这一趟开始之后又有点名的排到了前面: 手上剩下的先放回去, 下一趟先读它们。
    public private(set) var isRunOutdated = false
    /// 用户暂停着的一批里又点了几首: 只读这几首, 都有了结果就接着停。平时为 nil。
    private var readsOnly: Set<String>?
    public private(set) var completed = 0
    public private(set) var failed = 0
    public private(set) var skipped = 0
    /// 完成的结果提示是否已经给过用户。页面重建时据此不重复弹。
    public private(set) var resultAnnounced = false

    public init(songIDs: [String], id: UUID = UUID()) {
        self.id = id
        var seen = Set<String>()
        named = songIDs.filter { seen.insert($0).inserted }
        members = seen
        unreadNamed = seen
        phase = named.isEmpty ? .finished : .running
    }

    /// 名单另放着的一批: 先只有个数。接着上次退出 App 时没读完的那一批, 带上那时的计数、阶段和点了名还没读的。
    public init(
        expecting count: Int, named songIDs: [String] = [], completed: Int = 0, failed: Int = 0, skipped: Int = 0,
        phase: Phase = .running, id: UUID = UUID()
    ) {
        self.init(songIDs: songIDs, id: id)
        unloadedCount = max(0, count)
        self.completed = max(0, completed)
        self.failed = max(0, failed)
        self.skipped = max(0, skipped)
        releasedCount = self.completed + self.failed + self.skipped
        self.phase = remainingCount > 0 ? phase : .finished
    }

    public var total: Int { releasedCount + named.count + segment.count + unloadedCount }
    public var processed: Int { completed + failed + skipped }
    /// 还没有结果的首数, 包括交给调度器正在读的和还没装进来的。
    public var remainingCount: Int { named.count + segment.count - settled.count + unloadedCount }
    /// 装进来的都有了结果, 名单里还有: 该装下一段了。
    public var needsNextSegment: Bool {
        phase == .running && unloadedCount > 0 && named.count + segment.count == settled.count
    }
    /// 接下来读的是点名的: 点了就读, 不守大名单的那些规矩。
    public var readsNamedSongs: Bool { !unreadNamed.isEmpty }
    /// 接下来读的是名单里的。
    public var readsListedSongs: Bool { unreadNamed.isEmpty && remainingCount > 0 }
    /// 名单里还有没读到的, 不管这时读的是哪一种。
    public var hasListedSongs: Bool { remainingCount > unreadNamed.count }
    /// 用户暂停着, 只为刚点的几首开着。
    public var staysPausedOtherwise: Bool { readsOnly != nil }
    public var isActive: Bool {
        switch phase {
        case .running, .paused, .suspended: true
        case .finished, .cancelled: false
        }
    }

    public var shouldAnnounceResult: Bool { phase == .finished && !resultAnnounced }

    public var progress: MetadataTagRereadProgress {
        var value = MetadataTagRereadProgress(total: total)
        value.completed = completed
        value.failed = failed
        value.skipped = skipped
        value.isCancelled = phase == .cancelled
        return value
    }

    /// 在内存里、还没有结果的。
    public func isUnread(_ songID: String) -> Bool {
        members.contains(songID) && !settled.contains(songID)
    }

    /// 同一个源已有一批没结束时再点一次: 去重后接到点名的那些后面, 不另起一批、也不把前一批顶掉。
    /// `ahead`(一张专辑、选中的几首): 排到最前面先读; 眼前那一段里的也挪过来, 刚读过的照样再读一遍。
    /// 返回新加入的首数。已经结束或取消的批不再接, 调用方另起一批。
    @discardableResult
    public mutating func merge(_ songIDs: [String], ahead: Bool = false) -> Int {
        guard isActive else { return 0 }
        if ahead { releaseSettled() }
        var seen = Set<String>()
        let ids = songIDs.filter { seen.insert($0).inserted && (ahead || !members.contains($0)) }
        guard !ids.isEmpty else { return 0 }
        let isReadingList = unreadNamed.isEmpty
        let countBefore = members.count
        members.formUnion(ids)
        unreadNamed.formUnion(ids)
        if ahead {
            named.removeAll { seen.contains($0) }
            segment.removeAll { seen.contains($0) }
            named.insert(contentsOf: ids, at: 0)
        } else {
            named.append(contentsOf: ids)
        }
        if !dispatched.isEmpty, ahead || isReadingList { isRunOutdated = true }
        return members.count - countBefore
    }

    /// 又接上一份另放着的名单, 先记个数。已经结束或取消的批不再接。
    @discardableResult
    public mutating func expect(_ count: Int) -> Bool {
        guard isActive, count > 0 else { return false }
        unloadedCount += count
        return true
    }

    /// 名单的下一段装进来, 有结果的从内存里去掉。`alreadyRead`(这一批里插在前面先读过的)和手上还没读的
    /// 重复的不再装一次, 总数跟着少。
    public mutating func load(_ songIDs: [String], except alreadyRead: Set<String> = []) {
        releaseSettled()
        unloadedCount = max(0, unloadedCount - songIDs.count)
        for id in songIDs where !alreadyRead.contains(id) && members.insert(id).inserted { segment.append(id) }
    }

    /// 名单里有 `count` 首读不出来了(文件没了、坏了): 没法再读, 算跳过, 不让这一批一直挂着。
    public mutating func skipUnloaded(_ count: Int = .max) {
        let unreadable = min(max(0, count), unloadedCount)
        skipped += unreadable
        releasedCount += unreadable
        unloadedCount -= unreadable
    }

    private mutating func releaseSettled() {
        let done = settled
        guard !done.isEmpty else { return }
        releasedCount += done.count
        named.removeAll { done.contains($0) }
        segment.removeAll { done.contains($0) }
        members.subtract(done)
        settled = []
    }

    /// 交给调度器的下一趟: 还没结果、也不在当前这一趟里的, 按先后, 最多 `limit` 首。点名的没读完时只给点名的,
    /// 一趟里不混着名单里的。分段读让新并进来的歌、以及要借用这个源的文件夹重读不必等整批读完。
    /// 只有在读的批才取得出来。
    public mutating func takeNextRun(limit: Int = .max) -> [String] {
        isRunOutdated = false
        guard phase == .running, limit > 0 else { return [] }
        var next: [String] = []
        for id in unreadNamed.isEmpty ? segment : named {
            guard !settled.contains(id), !dispatched.contains(id), readsOnly?.contains(id) ?? true else { continue }
            next.append(id)
            if next.count >= limit { break }
        }
        dispatched.formUnion(next)
        return next
    }

    /// 一首有了结果。暂停或取消之后才回来的读取, 已经写进资料库的照样记上 ——
    /// 「读完的保留」。不在这一批里或已经记过的忽略。
    public mutating func record(_ songID: String, outcome: MetadataTagRereadBatch.Outcome) {
        guard members.contains(songID), settled.insert(songID).inserted else { return }
        dispatched.remove(songID)
        unreadNamed.remove(songID)
        readsOnly?.remove(songID)
        switch outcome {
        case .completed: completed += 1
        case .failed: failed += 1
        case .skipped: skipped += 1
        }
    }

    /// 读好了却没用上(写进曲库之前用户恢复了它的文件标签): 退回待读, 当作点名的再读一遍。
    public mutating func reopen(_ songID: String) {
        guard isActive, completed > 0, !isUnread(songID) else { return }
        if settled.remove(songID) == nil { releasedCount -= 1 }
        named.removeAll { $0 == songID }
        segment.removeAll { $0 == songID }
        named.append(songID)
        members.insert(songID)
        unreadNamed.insert(songID)
        completed -= 1
    }

    /// 这一趟调度器退出了(读完、被暂停、被系统打断): 没来得及读的放回待读,
    /// 下一趟按原来的先后接着读。
    public mutating func returnUnfinished() {
        dispatched.removeAll()
        isRunOutdated = false
    }

    /// 用户暂停。系统打断中的批也可以被用户暂停, 之后回到前台不会自己接着读。
    @discardableResult
    public mutating func pause() -> Bool {
        guard phase == .running || phase == .suspended else { return false }
        phase = .paused
        readsOnly = nil
        returnUnfinished()
        return true
    }

    /// 系统收回执行时间。用户暂停的批保持暂停, 不会因为回到前台被自动续上。
    @discardableResult
    public mutating func suspend() -> Bool {
        guard phase == .running else { return false }
        phase = .suspended
        returnUnfinished()
        return true
    }

    /// 用户点继续, 或回到前台自动续。只为几首开着的, 用户又点了别的大名单时连剩下的一起读。
    @discardableResult
    public mutating func resume() -> Bool {
        switch phase {
        case .paused, .suspended: phase = .running
        case .running where readsOnly != nil: readsOnly = nil
        case .running, .finished, .cancelled: return false
        }
        return true
    }

    /// 暂停着的一批里又点了这几首(先 `merge`): 只读它们, 其余的接着停。没有暂停着的不用管, 返回 false。
    @discardableResult
    public mutating func resume(onlyFor songIDs: [String]) -> Bool {
        guard phase == .paused || readsOnly != nil else { return false }
        let unread = songIDs.filter { isUnread($0) }
        guard !unread.isEmpty else { return false }
        readsOnly = (readsOnly ?? []).union(unread)
        if phase == .paused { phase = .running }
        return true
    }

    /// 只为几首开着的, 它们都有了结果: 回到暂停。
    @discardableResult
    public mutating func pauseAgainIfDone() -> Bool {
        guard phase == .running, let readsOnly, readsOnly.isEmpty, remainingCount > 0 else { return false }
        return pause()
    }

    /// 用户取消: 剩下的不读了, 已经读完的保留并照常计数。
    @discardableResult
    public mutating func cancel() -> Bool {
        guard isActive else { return false }
        phase = .cancelled
        returnUnfinished()
        return true
    }

    /// 在读而且全部有了结果: 这一批结束。
    @discardableResult
    public mutating func finishIfDrained() -> Bool {
        guard phase == .running, remainingCount == 0 else { return false }
        phase = .finished
        return true
    }

    public mutating func markResultAnnounced() {
        resultAnnounced = true
    }
}
