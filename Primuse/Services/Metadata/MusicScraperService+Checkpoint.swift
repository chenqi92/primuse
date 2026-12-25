import Foundation
import PrimuseKit

/// 批量刮削的断点。一批装得下的,id 就写在断点里,随写随落盘;比一批多的,id 单独放一个文件,断点只带它的名字和个数。
///
/// 大断点的先后固定:id 文件在主线程外写完整 → 名字记进断点 → 断点落盘 → 才删掉旧的 id 文件。清断点时反过来:先删断点,
/// 再删 id 文件。任何一刻被打断,盘上的断点要么是上一份完整的,要么指向一份已经写完的 id 文件。
extension MusicScraperService {
    struct ScrapeCheckpoint: Codable {
        /// 比一批多的轮次只在 id 文件写成之前(或写不成时)在内存里带着它，写成之后是空的，要用时按 `largeIDs` 一批一批读。
        // crash-pattern: allow song-id-collection-property batch scrape run IDs; persisted inline only up to one batch (<= 5,000)
        var songIDs: [String]
        var forceRescrape: Bool
        var nextSongIndex: Int
        var updatedCount: Int?
        var skippedCount: Int?
        var failedCount: Int?
        var artworkTargetIDs: [String]?
        var runID: UUID?
        var originPlaylistID: String?
        /// 只补歌词 / 只补封面的一轮,续跑时范围不变。旧断点没有这一项 = 全部。
        var parts: ScrapeParts?
        /// 上一个进程留下的断点在前台自动续上时的起点。下次打开还停在这里 = 续上之后
        /// 一首都没往前走进程就没了,不再在前台自动续(`BatchScrapeForegroundResumePolicy`)。
        var launchResumeIndex: Int?
        /// 按部分的计数与失败清单。旧断点没有这一项，续跑时从空的开始。
        var tally: BatchScrapeTally?
        /// 分项计数只统计了续跑部分（旧断点续上的）。
        var tallyIsPartial: Bool?
        /// 这一轮开始时定下的：歌词要不要嵌进音频文件。旧断点没有这一项。
        var embedsLyrics: Bool?
        var nextProviderRetry: Date?
        var largeIDs: ScrapeIDsFileRef?
        /// id 文件写成之后，因源不可用挪到最后的歌，按挪的先后；读 id 文件时照样挪。
        // crash-pattern: allow song-id-collection-property at most one song per provider outage in a run
        var deferredToEnd: [String]?
        /// 点名换封面的一轮:最近几张专辑(id)已经找到的那张图(`ReplacedAlbumCovers.saved`),续跑时剩下的歌接着用。
        var replacedAlbumCovers: [String: String]?

        var hasPersistedSongCounts: Bool {
            updatedCount != nil && skippedCount != nil && failedCount != nil
        }
    }

    func persistScrapeCheckpoint(
        songIDs: ScrapeIDList,
        forceRescrape: Bool,
        runID: UUID,
        originPlaylistID: String?,
        parts: ScrapeParts,
        embedsLyrics: Bool
    ) {
        var checkpoint = ScrapeCheckpoint(
            songIDs: songIDs.inMemory,
            forceRescrape: forceRescrape,
            nextSongIndex: 0,
            updatedCount: 0,
            skippedCount: 0,
            failedCount: 0,
            artworkTargetIDs: nil,
            runID: runID,
            originPlaylistID: originPlaylistID,
            parts: parts == .all ? nil : parts,
            tally: BatchScrapeTally(),
            tallyIsPartial: false,
            embedsLyrics: embedsLyrics
        )
        checkpoint.largeIDs = songIDs.pages?.ref
        idsPublicationRetryAt = 0
        scrapeCheckpoint = checkpoint
        songIDs.pages?.handOver()
        writeScrapeCheckpoint(checkpoint)
    }

    /// 断点落盘。id 文件还没写成的大断点此刻不落盘(盘上仍是上一份完整的断点,也不在主线程上编码整串 id),
    /// 只让 id 文件去写,写成之后由 `finishIDsPublication` 落盘。
    func writeScrapeCheckpoint(_ checkpoint: ScrapeCheckpoint) {
        guard !checkpoint.needsIDsFile else {
            if ProcessInfo.processInfo.systemUptime >= idsPublicationRetryAt { startIDsPublication(for: checkpoint) }
            return
        }
        guard let data = try? JSONEncoder().encode(checkpoint.persisted),
              (try? data.write(to: scrapeCheckpointURL, options: .atomic)) != nil else { return }
        // 盘上的断点已经不指向别的 id 文件了,这时才删它们;一轮只删一次。
        guard let runID = checkpoint.runID, idsFilesPrunedForRunID != runID else { return }
        idsFilesPrunedForRunID = runID
        ScrapeIDsFile.enqueueRemoval(beside: scrapeCheckpointURL, keeping: checkpoint.largeIDs?.name)
    }

    /// 等这一轮的 id 文件写成(或写不成)。写不成也照常刮,只是这一段没有落盘的断点,过一会儿再试。
    private func publishCheckpointIDsIfNeeded() async {
        guard let checkpoint = scrapeCheckpoint, checkpoint.needsIDsFile else { return }
        await startIDsPublication(for: checkpoint)?.value
    }

    /// 按 id 刮的一轮从哪里读 id。`opened`:整库与续跑的那份,文件早已写好,直接用。其余的(歌单、页面上的一列)先写成文件
    /// 再开始刮,写成了就按文件读,断点不再带着整串;写不成、写了打不开时照用内存里的那一串。
    func scrapeIDListForRun(opened: ScrapeIDPages?) async -> ScrapeIDList {
        if let opened { return .file(opened) }
        await publishCheckpointIDsIfNeeded()
        guard let checkpoint = scrapeCheckpoint else { return .memory([]) }
        guard let ref = checkpoint.largeIDs, let pages = await ScrapeIDsFile.openOffTheMain(
            ref, beside: scrapeCheckpointURL, deferredToEnd: checkpoint.deferredToEnd ?? []
        ), var current = scrapeCheckpoint, current.runID == checkpoint.runID, current.largeIDs == ref
        else { return .memory(checkpoint.songIDs) }
        current.songIDs = []
        scrapeCheckpoint = current
        return .file(pages)
    }

    /// 在主线程外写 id 文件。同一轮正在写时就是那一次。它不随刮削任务取消:刚开始就离开前台时,
    /// 写完仍要把断点落盘,回来才接得上。
    @discardableResult
    private func startIDsPublication(for checkpoint: ScrapeCheckpoint) -> Task<Void, Never>? {
        guard let runID = checkpoint.runID else { return nil }
        if let publication = idsPublication, publication.runID == runID { return publication.task }
        let ids = checkpoint.songIDs
        let url = scrapeCheckpointURL
        let task = Task { @MainActor [weak self] in
            // 还没轮到写就已经停下或换了一轮:不写了。
            guard self?.scrapeCheckpoint?.runID == runID else {
                if self?.idsPublication?.runID == runID { self?.idsPublication = nil }
                return
            }
            let written = await ScrapeIDsFile.writeOffTheMain(ids, beside: url)
            self?.finishIDsPublication(written, runID: runID)
        }
        idsPublication = ScrapeIDsPublication(runID: runID, task: task)
        return task
    }

    private func finishIDsPublication(_ written: ScrapeIDPages?, runID: UUID) {
        if idsPublication?.runID == runID { idsPublication = nil }
        guard let written else {
            plog("MusicScraperService: batch scrape ids file could not be written, the run has no durable checkpoint yet")
            idsPublicationRetryAt = ProcessInfo.processInfo.systemUptime + 60
            return
        }
        // 写的途中这一轮已经停了或换了:这份 id 没有断点指向它,`written` 放掉时文件跟着删。
        guard var checkpoint = scrapeCheckpoint, checkpoint.runID == runID, checkpoint.needsIDsFile else { return }
        checkpoint.largeIDs = written.ref
        scrapeCheckpoint = checkpoint
        written.handOver()
        writeScrapeCheckpoint(checkpoint)
    }

    /// `position`:这首在整串 id 里的位置(`ScrapeSongFeed.lastPosition`)。按 id 刮的一轮都有;数组入口没有,
    /// 在断点自带的那一批 id 里找。
    func advanceScrapeCheckpoint(afterCompleting songID: String, at position: Int?) {
        guard var checkpoint = scrapeCheckpoint,
              let completedIndex = position ?? checkpoint.inlineIndex(of: songID) else { return }

        checkpoint.nextSongIndex = min(completedIndex + 1, checkpoint.songCount)
        checkpoint.updatedCount = updatedCount
        checkpoint.skippedCount = skippedCount
        checkpoint.failedCount = failedCount
        checkpoint.tally = tally
        scrapeCheckpoint = checkpoint

        // Network scraping is much slower than this write, but avoid rewriting
        // a potentially large ID list after every track. Expiration handling
        // flushes the latest in-memory index before cancelling.
        if completedIndex.isMultiple(of: 10) || completedIndex == checkpoint.songCount - 1 {
            writeScrapeCheckpoint(checkpoint)
        }
    }

    /// 整批因源不可用挂起时,把卡住的这首挪到剩余队列最后:续跑先刮别的歌,
    /// 只因为这一首的问题时不会让后面的歌一直轮不到。它不算失败,轮到时照常再刮。
    /// 大断点不重写 id 文件,也不重排整串 id,只在断点里记下挪了哪首,读的时候照样挪(`ScrapeIDPages`)。
    func deferSongUntilProviderRetry(_ songID: String, at position: Int?, retryAfter: TimeInterval) {
        guard var checkpoint = scrapeCheckpoint else { return }
        let moved: Bool
        if checkpoint.largeIDs != nil, checkpoint.songIDs.isEmpty {
            moved = position.map { $0 < checkpoint.songCount - 1 } ?? (checkpoint.deferredToEnd?.last != songID)
        } else {
            let reordered = Self.songIDsMovingDeferredSongToEnd(
                songID, in: checkpoint.songIDs, resumeIndex: checkpoint.nextSongIndex
            )
            moved = checkpoint.songIDs.last != songID && reordered.last == songID
            checkpoint.songIDs = reordered
        }
        if moved, checkpoint.largeIDs != nil || checkpoint.needsIDsFile {
            checkpoint.deferredToEnd = (checkpoint.deferredToEnd ?? []).filter { $0 != songID } + [songID]
        }
        checkpoint.nextProviderRetry = Date().addingTimeInterval(max(30, retryAfter))
        scrapeCheckpoint = checkpoint
        writeScrapeCheckpoint(checkpoint)
    }

    nonisolated static func songIDsMovingDeferredSongToEnd(
        _ songID: String, in songIDs: [String], resumeIndex: Int
    ) -> [String] {
        let resumePoint = min(max(resumeIndex, 0), songIDs.count)
        guard let index = songIDs[resumePoint...].firstIndex(of: songID),
              index < songIDs.count - 1 else { return songIDs }
        var reordered = songIDs
        reordered.remove(at: index)
        reordered.append(songID)
        return reordered
    }

    /// Commits the completed song phase even when a resumed target no longer
    /// has a pending local row. A checkpoint at songIDs.count intentionally
    /// resumes directly into derived artwork work without replaying a sentinel
    /// song and double-counting its outcome.
    func finishScrapeSongPhaseCheckpoint() {
        guard var checkpoint = scrapeCheckpoint else { return }
        checkpoint.nextSongIndex = checkpoint.songCount
        checkpoint.updatedCount = updatedCount
        checkpoint.skippedCount = skippedCount
        checkpoint.failedCount = failedCount
        checkpoint.tally = tally
        scrapeCheckpoint = checkpoint
        writeScrapeCheckpoint(checkpoint)
    }

    func updateArtworkCheckpoint(forceWrite: Bool = false) {
        guard var checkpoint = scrapeCheckpoint else { return }
        checkpoint.artworkTargetIDs = artworkTargetIDs
        checkpoint.tally = tally
        scrapeCheckpoint = checkpoint

        // Keep in-memory results exact for lifecycle cancellation, and only flush
        // periodically during normal artwork work to avoid avoidable disk churn.
        if forceWrite
            || artworkProcessedCount.isMultiple(of: 10)
            || artworkProcessedCount == artworkTotalCount {
            writeScrapeCheckpoint(checkpoint)
        }
    }

    func clearScrapeCheckpoint() {
        scrapeCheckpoint = nil
        idsPublicationRetryAt = 0
        idsFilesPrunedForRunID = nil
        try? FileManager.default.removeItem(at: scrapeCheckpointURL)
        // 断点没删掉时它还指着 id 文件,文件也留着。
        guard !FileManager.default.fileExists(atPath: scrapeCheckpointURL.path) else { return }
        ScrapeIDsFile.enqueueRemoval(beside: scrapeCheckpointURL, keeping: nil)
    }
}

extension MusicScraperService.ScrapeCheckpoint {
    /// 这一轮一共几首。大断点平常只带名字和个数,id 在文件里。
    var songCount: Int { largeIDs?.count ?? songIDs.count }

    /// 续跑从哪一位起。旧断点没有计数时从头来。
    var resumeIndex: Int { hasPersistedSongCounts ? min(max(nextSongIndex, 0), songCount) : 0 }

    /// id 比一批多,还没写成 id 文件。
    var needsIDsFile: Bool { largeIDs == nil && songIDs.count > VisibleSongIDPager.batchSize }

    /// 落盘的样子:大断点不带 id(它们在 id 文件里)。封面阶段的目标比一批多时也不带,续跑时重新算
    /// (补缺失时已经有封面的不会再算进来)。
    var persisted: Self {
        var copy = self
        if largeIDs != nil { copy.songIDs = [] }
        if let targets = artworkTargetIDs, targets.count > VisibleSongIDPager.batchSize { copy.artworkTargetIDs = nil }
        return copy
    }

    /// 歌按断点里的先后做完:先从续跑位置往后找,找不到再看前面。
    func inlineIndex(of songID: String) -> Int? {
        let resumePoint = min(max(nextSongIndex, 0), songIDs.count)
        return songIDs[resumePoint...].firstIndex(of: songID) ?? songIDs[..<resumePoint].firstIndex(of: songID)
    }
}

/// 正在写的那一次 id 文件(`MusicScraperService.publishCheckpointIDsIfNeeded`)。
struct ScrapeIDsPublication {
    let runID: UUID
    let task: Task<Void, Never>
}

/// 大断点(id 比一批多)旁边的 id 文件:断点本身每做 10 首写一次,不带这串 id,只带它的名字和个数,
/// 对不上就不续。id 文件整轮只写一次(名字不重复),轮结束或取消时与断点一起删。
struct ScrapeIDsFileRef: Codable, Equatable, Sendable {
    var name: String
    var count: Int
}

/// 一轮按 id 刮的范围:装得进一批的、还没写成文件的在内存里;其余的在 id 文件里,用到哪一批读哪一批。
enum ScrapeIDList: Sendable {
    case memory([String])
    case file(ScrapeIDPages)

    var count: Int {
        switch self {
        case .memory(let ids): ids.count
        case .file(let pages): pages.ref.count
        }
    }

    var pages: ScrapeIDPages? {
        if case .file(let pages) = self { return pages }
        return nil
    }

    /// 在文件里的不在这里:空的。
    var inMemory: [String] {
        if case .memory(let ids) = self { return ids }
        return []
    }

    /// 其中一段,调用方保证至多一批。nil:文件读不出来,不是「没有」。
    func ids(in range: Range<Int>) async -> [String]? {
        switch self {
        case .memory(let ids): return Array(ids[range])
        case .file(let pages): return await pages.ids(in: range)
        }
    }
}

/// id 文件里的 id,按位置一段一段读。手里只有每一千个 id 一个的字节位置和被挪到最后的那几首;
/// 位置按「文件里没被挪的在前、挪走的按先后接在最后」算,和断点里记的位置是同一套。
struct ScrapeIDPages: Sendable {
    let ref: ScrapeIDsFileRef
    fileprivate let url: URL
    fileprivate let marks: ContiguousArray<UInt64>
    // crash-pattern: allow song-id-collection-property at most one song per provider outage in a run
    fileprivate var deferredIDs: [String] = []
    /// `deferredIDs` 在文件里的位置,从小到大。
    fileprivate var deferredPositions: [Int] = []
    /// 刚写好、还没有断点认领的文件由它管着;从断点打开的没有。
    fileprivate var lease: ScrapeIDsFileLease?

    /// 断点已经指向这个文件:以后由断点决定它的去留。
    func handOver() { lease?.handOver() }

    func ids(in range: Range<Int>) async -> [String]? {
        do {
            return try await MusicLibrary.scrapeRead { _ in try read(range) }
        } catch {
            plog("MusicScraperService: batch scrape ids file could not be read at \(range.lowerBound)/\(ref.count): \(error)")
            return nil
        }
    }

    private func read(_ range: Range<Int>) throws -> [String] {
        guard range.lowerBound >= 0, range.upperBound <= ref.count else { throw ScrapeIDsFileError.malformed }
        let staying = ref.count - deferredIDs.count
        let inPlace = min(range.lowerBound, staying)..<min(range.upperBound, staying)
        var ids: [String] = []
        ids.reserveCapacity(range.count)
        if !inPlace.isEmpty {
            // 前面每挪走一首,文件里的位置就往后错一位。
            var start = inPlace.lowerBound
            var skipped = deferredPositions[...]
            while let next = skipped.first, next <= start {
                start += 1
                skipped.removeFirst()
            }
            let mark = start / ScrapeIDsFile.markStride
            guard mark < marks.count else { throw ScrapeIDsFileError.malformed }
            var scanner = try ScrapeIDsScanner(url, at: marks[mark])
            var position = mark * ScrapeIDsFile.markStride
            while ids.count < inPlace.count {
                guard let id = try scanner.next()?.id else { throw ScrapeIDsFileError.malformed }
                if position >= start {
                    if skipped.first == position { skipped.removeFirst() } else { ids.append(id) }
                }
                position += 1
            }
        }
        if range.upperBound > staying {
            ids += deferredIDs[(max(range.lowerBound, staying) - staying)..<(range.upperBound - staying)]
        }
        return ids
    }
}

enum ScrapeIDsFileError: Error {
    /// 建不了、写不进去或没能落到盘上。
    case cannotWrite((any Error)?)
    /// 不完整、个数对不上或不是 id 文件。
    case malformed
}

/// id 文件的写、查、删。内容是 `{"ids":["…","…"]}`,一个一个写、一个一个读,从不把整串编成一块。
/// 写歌单和页面那一列、删旧文件都排在同一条队列上:先后与主线程上发起的先后相同。
enum ScrapeIDsFile {
    /// 测试用:写成过几次 id 文件。
    nonisolated(unsafe) static var writeCount = 0
    /// 测试用:返回 true 就让这一次写失败。
    nonisolated(unsafe) static var failsWrite: (@Sendable () -> Bool)?
    /// 每隔几个 id 记一个字节位置:一百万个 id 一千个位置,读一批至多多扫这么多个。
    static let markStride = 1_000
    fileprivate static let header = Array(#"{"ids":["#.utf8)
    fileprivate static let chunkSize = 64 * 1_024
    private static let prefix = "scrape-ids-"
    private static let queue = DispatchQueue(label: "primuse.scrape-ids-file", qos: .utility)
    private static let lock = NSLock()
    /// 写好了(或正在写)、还没有断点指向的文件名:清旧文件时跳过。
    nonisolated(unsafe) private static var claimedNames = Set<String>()

    /// 每次写都用新名字:盘上的断点还指着的那一份从不改写。
    static func newRef(count: Int) -> ScrapeIDsFileRef {
        ScrapeIDsFileRef(name: prefix + UUID().uuidString + ".json", count: count)
    }

    static func writeOffTheMain(_ ids: [String], beside checkpointURL: URL) async -> ScrapeIDPages? {
        await onQueue { try? write(ids, name: newRef(count: ids.count).name, beside: checkpointURL) }
    }

    /// 写成 `ref` 那个名字,之后由调用方管。
    @discardableResult
    static func write(_ ids: [String], ref: ScrapeIDsFileRef, beside checkpointURL: URL) -> Bool {
        guard let pages = try? write(ids, name: ref.name, beside: checkpointURL) else { return false }
        pages.handOver()
        return true
    }

    private static func write(_ ids: [String], name: String, beside checkpointURL: URL) throws -> ScrapeIDPages? {
        let writer = ScrapeIDsWriter(beside: checkpointURL, inlineLimit: 0, name: name)
        for id in ids { try writer.append(id) }
        return try writer.finish().pages
    }

    /// 从头到尾核一遍(格式、个数、挪过的每一首都在)再交出去。nil:文件缺了、不完整或对不上。
    /// `deferredToEnd`:写成文件之后被挪到最后的歌,按挪的先后;写的时候已经挪过的再挪一次,结果不变。
    static func openOffTheMain(
        _ ref: ScrapeIDsFileRef, beside checkpointURL: URL, deferredToEnd: [String] = []
    ) async -> ScrapeIDPages? {
        do {
            return try await MusicLibrary.scrapeRead { isCancelled in
                try verifiedPages(ref, beside: checkpointURL, deferredToEnd: deferredToEnd, isCancelled: isCancelled)
            }
        } catch is CancellationError {
            return nil
        } catch {
            plog("MusicScraperService: batch scrape ids file could not be opened count=\(ref.count): \(error)")
            return nil
        }
    }

    private static func verifiedPages(
        _ ref: ScrapeIDsFileRef, beside checkpointURL: URL, deferredToEnd: [String], isCancelled: () -> Bool
    ) throws -> ScrapeIDPages {
        let fileURL = url(of: ref.name, beside: checkpointURL)
        var scanner = try ScrapeIDsScanner(fileURL)
        var marks = ContiguousArray<UInt64>()
        var unseen = Set(deferredToEnd)
        var deferredPositions: [Int] = []
        var count = 0
        while let (id, offset) = try scanner.next() {
            if count.isMultiple(of: markStride) {
                if isCancelled() { throw CancellationError() }
                marks.append(offset)
            }
            if !unseen.isEmpty, unseen.remove(id) != nil { deferredPositions.append(count) }
            count += 1
        }
        guard count == ref.count, deferredPositions.count == deferredToEnd.count else { throw ScrapeIDsFileError.malformed }
        return ScrapeIDPages(
            ref: ref, url: fileURL, marks: marks, deferredIDs: deferredToEnd, deferredPositions: deferredPositions
        )
    }

    /// 删掉旁边所有的 id 文件,只留 `name` 和还没有断点认领的。
    static func enqueueRemoval(beside checkpointURL: URL, keeping name: String?) {
        enqueueRemoval(beside: checkpointURL, keepingAll: Set([name].compactMap { $0 }))
    }

    /// 同上,旁边同时有几份在用的(几个音乐源各一批重读标签)。
    static func enqueueRemoval(beside checkpointURL: URL, keepingAll names: Set<String>) {
        queue.async { removeAll(beside: checkpointURL, keeping: names) }
    }

    /// 已经排上的写、删都做完。
    static func waitUntilIdle() async {
        await onQueue { () -> Void in }
    }

    fileprivate static func url(of name: String, beside checkpointURL: URL) -> URL {
        checkpointURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    fileprivate static func claim(_ name: String) {
        lock.withLock { _ = claimedNames.insert(name) }
    }

    /// 排在队列上:此前已经排上的清理仍要跳过它。
    fileprivate static func handOver(_ name: String) {
        queue.async { lock.withLock { _ = claimedNames.remove(name) } }
    }

    /// 没有断点认领过的,文件跟着删;认领过的不动。
    fileprivate static func abandon(_ name: String, beside checkpointURL: URL) {
        queue.async {
            guard lock.withLock({ claimedNames.remove(name) != nil }) else { return }
            try? FileManager.default.removeItem(at: url(of: name, beside: checkpointURL))
        }
    }

    fileprivate static func noteWritten() {
        lock.withLock { writeCount += 1 }
    }

    private static func onQueue<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    private static func removeAll(beside checkpointURL: URL, keeping names: Set<String>) {
        let directory = checkpointURL.deletingLastPathComponent()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in files where file.hasPrefix(prefix) && !names.contains(file) {
            guard !lock.withLock({ claimedNames.contains(file) }) else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }
}

/// 一份 id 文件从开始写到有断点指向它之前归它管:清旧文件时跳过。没人认领就放掉(没写完、准备途中停下、没能开始、
/// 确认框里点了取消、被新的请求换掉)时,文件跟着删。
final class ScrapeIDsFileLease: Sendable {
    private let name: String
    private let checkpointURL: URL

    init(name: String, beside checkpointURL: URL) {
        self.name = name
        self.checkpointURL = checkpointURL
        ScrapeIDsFile.claim(name)
    }

    func handOver() { ScrapeIDsFile.handOver(name) }

    deinit { ScrapeIDsFile.abandon(name, beside: checkpointURL) }
}

/// 把一串 id 一个一个交进来。至多 `inlineLimit` 个时只留在内存里,不建文件;超过了才开始写,之后手里只有一小段字节
/// 和每一千个 id 一个的位置。同一时刻只有一处在用。
final class ScrapeIDsWriter: @unchecked Sendable {
    private let checkpointURL: URL
    private let inlineLimit: Int
    private let name: String
    /// 还没超过 `inlineLimit` 时的那些。
    private var inline: [String] = []
    private var lease: ScrapeIDsFileLease?
    private var handle: FileHandle?
    private var buffer: [UInt8] = []
    private var flushedBytes: UInt64 = 0
    private var marks = ContiguousArray<UInt64>()
    private var written = 0

    init(beside checkpointURL: URL, inlineLimit: Int, name: String = ScrapeIDsFile.newRef(count: 0).name) {
        self.checkpointURL = checkpointURL
        self.inlineLimit = inlineLimit
        self.name = name
    }

    func append(_ id: String) throws {
        guard handle == nil else { return try encode(id) }
        inline.append(id)
        guard inline.count > inlineLimit else { return }
        try createFile()
        for id in inline { try encode(id) }
        inline = []
    }

    /// 写到盘上才算写成。
    func finish() throws -> ScrapeIDList {
        guard let handle else { return .memory(inline) }
        buffer.append(contentsOf: "]}".utf8)
        try flush()
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            throw ScrapeIDsFileError.cannotWrite(error)
        }
        ScrapeIDsFile.noteWritten()
        return .file(ScrapeIDPages(
            ref: ScrapeIDsFileRef(name: name, count: written),
            url: ScrapeIDsFile.url(of: name, beside: checkpointURL), marks: marks, lease: lease
        ))
    }

    private func createFile() throws {
        let url = ScrapeIDsFile.url(of: name, beside: checkpointURL)
        lease = ScrapeIDsFileLease(name: name, beside: checkpointURL)
        guard ScrapeIDsFile.failsWrite?() != true, FileManager.default.createFile(atPath: url.path, contents: nil)
        else { throw ScrapeIDsFileError.cannotWrite(nil) }
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            throw ScrapeIDsFileError.cannotWrite(error)
        }
        buffer = ScrapeIDsFile.header
    }

    private func encode(_ id: String) throws {
        if written > 0 { buffer.append(JSONByte.comma) }
        if written.isMultiple(of: ScrapeIDsFile.markStride) { marks.append(flushedBytes + UInt64(buffer.count)) }
        buffer.append(JSONByte.quote)
        for byte in id.utf8 {
            switch byte {
            case JSONByte.quote, JSONByte.backslash:
                buffer.append(JSONByte.backslash)
                buffer.append(byte)
            case 0..<0x20:
                buffer.append(contentsOf: String(format: "\\u%04x", UInt32(byte)).utf8)
            default:
                buffer.append(byte)
            }
        }
        buffer.append(JSONByte.quote)
        written += 1
        if buffer.count >= ScrapeIDsFile.chunkSize { try flush() }
    }

    private func flush() throws {
        do {
            try handle?.write(contentsOf: buffer)
        } catch {
            throw ScrapeIDsFileError.cannotWrite(error)
        }
        flushedBytes += UInt64(buffer.count)
        buffer.removeAll(keepingCapacity: true)
    }
}

/// 从 id 文件里一个一个往外读,手里只有一小段字节。不是完整的 id 文件就抛错,不当成「到此为止」。
private struct ScrapeIDsScanner {
    private let handle: FileHandle
    private var bytes: [UInt8] = []
    private var cursor = 0
    /// `bytes` 的头一个字节在文件里的位置。
    private var bytesStart: UInt64 = 0
    private var isFinished = false

    /// `offset`:从某个 id 的开头接着读(`ScrapeIDPages.marks`);不给就从文件头读起。
    init(_ url: URL, at offset: UInt64? = nil) throws {
        handle = try FileHandle(forReadingFrom: url)
        if let offset {
            try handle.seek(toOffset: offset)
            bytesStart = offset
        } else {
            for expected in ScrapeIDsFile.header {
                guard try take() == expected else { throw ScrapeIDsFileError.malformed }
            }
        }
    }

    /// 下一个 id 和它在文件里的位置;完整地读到结尾时为 nil。
    mutating func next() throws -> (id: String, offset: UInt64)? {
        guard !isFinished else { return nil }
        guard try fill(), bytes[cursor] == JSONByte.quote else { throw ScrapeIDsFileError.malformed }
        let offset = bytesStart + UInt64(cursor)
        cursor += 1
        var raw: [UInt8] = []
        var hasEscapes = false
        while true {
            guard try fill() else { throw ScrapeIDsFileError.malformed }
            let start = cursor
            while cursor < bytes.count, bytes[cursor] != JSONByte.quote, bytes[cursor] != JSONByte.backslash { cursor += 1 }
            raw.append(contentsOf: bytes[start..<cursor])
            guard cursor < bytes.count else { continue }
            let byte = bytes[cursor]
            cursor += 1
            if byte == JSONByte.quote { break }
            hasEscapes = true
            guard let escaped = try take() else { throw ScrapeIDsFileError.malformed }
            raw.append(byte)
            raw.append(escaped)
        }
        switch try take() {
        case JSONByte.comma:
            break
        case JSONByte.closeBracket:
            guard try take() == JSONByte.closeBrace, try !fill() else { throw ScrapeIDsFileError.malformed }
            isFinished = true
        default:
            throw ScrapeIDsFileError.malformed
        }
        return (try Self.text(raw, hasEscapes: hasEscapes), offset)
    }

    private static func text(_ raw: [UInt8], hasEscapes: Bool) throws -> String {
        if hasEscapes {
            let quoted = Data("[\"".utf8) + Data(raw) + Data("\"]".utf8)
            guard let id = try JSONDecoder().decode([String].self, from: quoted).first else { throw ScrapeIDsFileError.malformed }
            return id
        }
        guard let id = String(bytes: raw, encoding: .utf8) else { throw ScrapeIDsFileError.malformed }
        return id
    }

    private mutating func take() throws -> UInt8? {
        guard try fill() else { return nil }
        defer { cursor += 1 }
        return bytes[cursor]
    }

    /// 手里的字节用完了就读下一段;文件到头时为 false。
    private mutating func fill() throws -> Bool {
        guard cursor == bytes.count else { return true }
        bytesStart += UInt64(bytes.count)
        cursor = 0
        bytes = try autoreleasepool { [UInt8](try handle.read(upToCount: ScrapeIDsFile.chunkSize) ?? Data()) }
        return !bytes.isEmpty
    }
}

private enum JSONByte {
    static let quote = UInt8(ascii: "\"")
    static let backslash = UInt8(ascii: "\\")
    static let comma = UInt8(ascii: ",")
    static let closeBracket = UInt8(ascii: "]")
    static let closeBrace = UInt8(ascii: "}")
}
