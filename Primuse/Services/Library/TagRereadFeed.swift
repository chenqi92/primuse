import Foundation
import PrimuseKit

/// 一次「重新读取文件标签」挑好、数好的歌。
struct TagRereadOrder: Sendable {
    let sourceID: String
    /// 从哪儿点的(整个源、哪个文件夹、哪张专辑):同一处再点一次认得出来。
    let origin: String
    let ids: ScrapeIDList

    /// 多过 `TagRereadPolicy.immediateLimit` 首的,挑的时候就写成了文件。
    var isLarge: Bool { ids.pages != nil }
}

/// 一批重读此刻为什么停着。能读的时候自己接着读,不用用户做什么。
enum TagRereadHold: Equatable {
    case waitingForWiFi
    case offlineMode
    case sourceTurnedOff
    case sourceUnreachable
    /// 曲库或逐首的账还没准备好(刚启动那一会儿)。界面照「在读」显示。
    case libraryNotReady
}

/// 一批里从专辑、文件夹、整个源点进来的那些各走到哪里。状态页交来的批没有它:那些 id 已经整份在队列里。
struct TagRereadFeed {
    struct Part {
        let id: UUID
        let origin: String
        /// 大名单在盘上的那个文件;点名的几首没有,它们整份在队列里。
        let file: ScrapeIDsFileRef?
        /// 打开了的大名单。上次退出时留下的轮到它才打开核对:五十万首的有几十 MB,不在启动时读。
        var list: ScrapeIDList?
        /// 大名单里前面这么多首已经拿到手上过。
        fileprivate(set) var position = 0
        /// 上次退出时在手上、没读到的,先读它们。
        // crash-pattern: allow song-id-collection-property at most one segment of the list
        fileprivate(set) var leftOver: [String] = []
        /// 交给队列的:点名的几首是整份,大名单是眼前这一段。
        // crash-pattern: allow song-id-collection-property at most TagRereadPolicy.immediateLimit ids, or one segment of the list
        fileprivate(set) var taken: [String] = []

        fileprivate init(order: TagRereadOrder) {
            id = UUID()
            origin = order.origin
            file = order.ids.pages?.ref
            if file == nil { taken = order.ids.inMemory } else { list = order.ids }
        }

        fileprivate init(resuming record: TagRereadRecord.Part) {
            id = record.id
            origin = record.origin
            file = record.file
            position = min(max(0, record.position), record.file?.count ?? 0)
            if file == nil { taken = record.unread } else { leftOver = record.unread }
        }

        /// 还没交给队列的首数。
        var unloaded: Int { leftOver.count + max(0, (file?.count ?? 0) - position) }

        fileprivate func record(_ queue: MetadataTagRereadQueue) -> TagRereadRecord.Part {
            TagRereadRecord.Part(
                id: id, origin: origin, unread: leftOver + taken.filter(queue.isUnread), file: file, position: position
            )
        }
    }

    /// 同 `MetadataTagRereadQueue.id`。
    let batchID: UUID
    private(set) var parts: [Part] = []
    /// 盘上的那一份。
    private(set) var saved: TagRereadRecord
    /// 大名单读着读着音乐源连不上了。
    var outage = TagRereadOutage()
    /// 试过还连不上时,等到什么时候再试。
    var retryAt: Date?
    /// 点了名先读的几首,轮到大名单里的它们时不再读。
    // crash-pattern: allow song-id-collection-property at most TagRereadPolicy.immediateLimit ids per album or selection the user tapped
    private(set) var readAhead: Set<String> = []

    init(sourceID: String, queue: MetadataTagRereadQueue) {
        batchID = queue.id
        saved = TagRereadRecord(
            id: queue.id, sourceID: sourceID, parts: [],
            completed: queue.completed, failed: queue.failed, skipped: queue.skipped
        )
    }

    /// 接着盘上的那一批。上次是读着读着没了的,先记上一笔。
    init(resuming record: TagRereadRecord) {
        batchID = record.id
        parts = record.parts.map(Part.init(resuming:))
        saved = record
        readAhead = Set(parts.flatMap { $0.file == nil ? $0.taken : [] })
        if saved.isReading { saved.abruptEnds += 1 }
        saved.isReading = false
        if saved.keepsEndingAbruptly { saved.isPaused = true }
    }

    /// 点名的、还没读到的那些(接着上次的时候用)。
    var named: [String] { parts.flatMap { $0.file == nil ? $0.taken : [] } }
    /// 大名单里还没交给队列的首数。
    var unloaded: Int { parts.reduce(0) { $0 + $1.unloaded } }

    /// 从这一处点的那些还没读完。
    func isListed(origin: String) -> Bool {
        saved.parts.contains { $0.origin == origin }
    }

    /// 点名的几首排在前面,大名单排在后面。
    mutating func add(_ order: TagRereadOrder) {
        let part = Part(order: order)
        let record = TagRereadRecord.Part(id: part.id, origin: part.origin, unread: part.taken, file: part.file)
        if part.file == nil {
            parts.insert(part, at: 0)
            saved.parts.insert(record, at: 0)
            readAhead.formUnion(part.taken)
        } else {
            parts.append(part)
            saved.parts.append(record)
        }
    }

    /// 轮到哪一份大名单了。
    var nextPart: Part? { parts.first { $0.unloaded > 0 } }

    mutating func setList(_ list: ScrapeIDList?, ofPart id: UUID) {
        guard let index = parts.firstIndex(where: { $0.id == id }) else { return }
        parts[index].list = list
    }

    /// 这一段交给队列了,大名单走到第 `position` 首。
    mutating func take(_ songIDs: [String], ofPart id: UUID, upTo position: Int) {
        guard let index = parts.firstIndex(where: { $0.id == id }) else { return }
        parts[index].leftOver = []
        parts[index].taken = songIDs
        parts[index].position = min(max(0, position), parts[index].file?.count ?? 0)
    }

    /// 点名的几首(一张专辑)都有了结果、还没写进曲库:用户等着看,不攒。
    func hasUnwrittenNamedPart(_ queue: MetadataTagRereadQueue) -> Bool {
        parts.contains { $0.file == nil && !$0.taken.contains(where: queue.isUnread) }
    }

    /// 还没读到的那些,连手上这一段里的。
    func pendingParts(_ queue: MetadataTagRereadQueue) -> [Part] {
        parts.compactMap { part in
            var pending = part
            pending.leftOver += part.taken.filter(queue.isUnread)
            return pending.unloaded > 0 ? pending : nil
        }
    }

    // MARK: 连不上

    var waitsForSource: Bool { outage.shouldWait || (retryAt?.timeIntervalSinceNow ?? 0) > 0 }

    /// 又一次停下来等。读过点名的几首再回来、上次还没等完的,接着等。
    mutating func beginWaitingForSource() {
        if outage.shouldWait { retryAt = Date().addingTimeInterval(outage.beginWait()) }
    }

    /// 读到了一首:音乐源是通的,不用再等。
    mutating func noteReached(_ songID: String) {
        outage.noteReached(songID)
        retryAt = nil
    }

    // MARK: 记盘

    /// 要读一首了:先记上「正读着」。已经记着时为 nil。
    mutating func noteReading() -> TagRereadRecord? {
        guard !saved.isReading else { return nil }
        saved.isReading = true
        return saved
    }

    /// 此刻走到哪里:有了结果的都不在里面。和要写的那几行在同一拍取,写完了才算数。
    func reached(_ queue: MetadataTagRereadQueue) -> TagRereadRecord {
        var record = saved
        record.parts = parts.map { $0.record(queue) }
        (record.completed, record.failed, record.skipped) = (queue.completed, queue.failed, queue.skipped)
        return record
    }

    /// `reached` 里有了结果的都写进曲库了,照它记盘。`stops`:这一刻不再往下读(暂停、停下来等、退到后台)。
    /// 返回要写的那一份;和盘上一样时为 nil。读完了的名单放掉。
    mutating func noteWritten(_ reached: TagRereadRecord, stops: Bool) -> TagRereadRecord? {
        var next = saved
        next.parts = saved.parts.compactMap { part in
            // 写的那一会儿里又点进来的不在 `reached` 里,留着。
            guard let seen = reached.parts.first(where: { $0.id == part.id }) else { return part }
            return seen.remaining > 0 ? seen : nil
        }
        (next.completed, next.failed, next.skipped) = (reached.completed, reached.failed, reached.skipped)
        if reached.processed > saved.processed || (stops && saved.isReading) { next.abruptEnds = 0 }
        if stops { next.isReading = false }
        guard next != saved else { return nil }
        saved = next
        let kept = Set(next.parts.map(\.id))
        parts.removeAll { !kept.contains($0.id) }
        return saved
    }

    /// 用户点了暂停或继续。返回要写的那一份。
    mutating func setPaused(_ isPaused: Bool) -> TagRereadRecord? {
        guard saved.isPaused != isPaused else { return nil }
        saved.isPaused = isPaused
        return saved
    }
}

/// 读好、还没写进曲库的行。
struct TagRereadRows {
    // crash-pattern: allow library-array-property at most maximumTagRereadRows plus one segment of rows waiting for a grouped write
    private(set) var waiting: [Song] = []
    /// 正在写的那一次手上的。
    // crash-pattern: allow library-array-property the rows taken by the one write in progress
    private(set) var writing: [Song] = []
    /// 上面两份的 id。曲库里它们还是没读过的样子,自动补读不去选。
    // crash-pattern: allow song-id-collection-property ids of the bounded rows above
    private(set) var songIDs: Set<String> = []
    /// 单独一个任务:暂停、取消掉的是读,读好的照样写完。
    var writer: Task<Void, Never>?
    var writtenAt = Date()

    init() {}
}

extension TagRereadRows {
    /// 同一首又读了一遍的,只留后读的那一行。
    mutating func hold(_ song: Song) {
        if !songIDs.insert(song.id).inserted, let index = waiting.lastIndex(where: { $0.id == song.id }) {
            waiting[index] = song
        } else {
            waiting.append(song)
        }
    }

    /// 攒着的都拿去写。
    mutating func startWriting() -> [Song] {
        writing = waiting
        waiting = []
        return writing
    }

    mutating func finishWriting() {
        writing = []
        writer = nil
        songIDs = Set(waiting.map(\.id))
        writtenAt = Date()
    }

    /// 退出 App 前当场写:没写完的那一次手上的也算。
    mutating func takeAll() -> [Song] {
        defer { self = TagRereadRows() }
        return writing + waiting
    }
}
