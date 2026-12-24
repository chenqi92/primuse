import Foundation
import PrimuseKit

/// 一次性 backfill: 把已缓存到本地的 .lrc / Primuse JSON 歌词解析成纯文本,
/// 写入 Song.lyricsText, 让 FTS5 的 songsFts 表能对歌词内容做全文搜索。
///
/// 触发: 启动后 PrimuseApp 调 `startIfNeeded()`。完成后 UserDefaults
/// 写标记位, 后续启动直接跳过。新歌歌词在 LyricsLoader / 刮削写入时
/// 会顺手填 lyricsText (后续小改, 让新歌也进索引)。
///
/// 设计权衡:
/// - 不读远端 NAS / 云盘 .lrc, 只读 MetadataAssetStore 本地 JSON 缓存,
///   避免 backfill 触发大量网络 IO。
/// - 磁盘读取 / 解码全部在后台线程 (Task.detached) 上跑, 只在攒够一批
///   后跳回 MainActor 调 MusicLibrary.updateLyricsText, 避免大库启动时
///   主线程被未命中扫描独占而卡 UI; 写入走 updateLyricsText, 避免为搜索
///   文本重建专辑/歌手索引。
/// - 一页一页走, 走到哪一行隔一会儿记一次、停下时再记一次; 在后台时两页之间歇着走。
/// - 失败的歌 (没缓存 / 解码失败) 不留任何痕迹, 下次启动如果 migration
///   key 被升版可以重跑。
@MainActor
@Observable
final class LyricsTextBackfillService {
    private let library: MusicLibrary
    private let defaults: UserDefaults
    /// 记走到哪一行的地方。整理途中反复写的不能写进 standard,见 `LibraryMaintenanceDefaults`。
    private let ledger: UserDefaults
    /// 一次从目录读多少行、挑出候选再解码。
    private let pageRows: Int
    /// 走到哪一行隔这么久记一次。大曲库有几百页,不用每页都写。
    private let cursorInterval: Duration
    private(set) var isRunning: Bool = false
    private(set) var processedCount: Int = 0
    private(set) var indexedCount: Int = 0

    private var worker: Task<Void, Never>?

    init(
        library: MusicLibrary, defaults: UserDefaults = .standard, ledger: UserDefaults = LibraryMaintenanceDefaults.store,
        pageRows: Int = LibraryScale.importBatchSize, cursorInterval: Duration = .seconds(20)
    ) {
        self.library = library
        self.defaults = defaults
        self.ledger = ledger
        self.pageRows = pageRows
        self.cursorInterval = cursorInterval
    }
}

extension LyricsTextBackfillService {
    /// 升版号触发重跑。当前 v1 = 首次全量。
    private static let migrationKey = "primuse.lyricsTextBackfill.v1_initial"
    /// 走到哪一行了(行号与那一行的歌曲 id)。每次退到后台都会起一趟、回来就停:大曲库一次走不完,下一趟从这里接着走。
    private static let cursorKey = "primuse.lyricsTextBackfill.v1_cursor"
    private static let batchSize = 50
    /// 解码分块仍然是 50 首 (一次后台 IO 的粒度), 但发布要攒够这么多首才
    /// 回主线程: `updateLyricsText` 每次都会整份拷 songs / visibleSongs,
    /// 每 50 首发一次等于整个迁移过程里每几百毫秒卡一下主线程。
    private static let publishBatchSize = 500

    /// 已经跑过就直接 noop。可在 app launch 调用, 廉价。
    func startIfNeeded() {
        guard !defaults.bool(forKey: Self.migrationKey),
              !isRunning,
              worker == nil else { return }
        // Stage 2b: 库还在准备时 `library.songs` 是空的, `run()` 会把"没有候选"
        // 当成迁移完成并永久写下标记位 —— 真正该解析的歌词从此再也不会进
        // FTS 索引。守卫放在入口, 后台 settle 与 macOS 的延后任务一起覆盖。
        // 等的是「可用」: 候选从曲库目录挑, 写回按 id 写, 都不要歌曲模型在内存里。
        guard library.isUsable else {
            library.onUsable { [weak self] in
                self?.startIfNeeded()
            }
            return
        }
        isRunning = true
        processedCount = 0
        indexedCount = 0
        worker = Task { @MainActor [weak self] in
            await self?.run()
        }
    }

    func stop() {
        worker?.cancel()
        worker = nil
        isRunning = false
    }

    private func run() async {
        defer {
            // 被 `stop()` 停下的已经清过了,这时可能又起了新的一趟。
            if !Task.isCancelled {
                isRunning = false
                worker = nil
            }
        }
        guard let host = library.catalogHost else { return }
        var row = await Self.resumeRow(ledger.string(forKey: Self.cursorKey), in: host.mirror.readableCatalog)
        // 取消时先把已经解码好的这一批发布出去: 每次进后台都丢弃等于白读几百个
        // 歌词文件。没发布的歌 (lyricsText 仍是 nil) 在记下的那一行之后, 下一趟会重新入选。
        var pending: [String: String] = [:]
        // indexedCount 只在这一批真的交给 updateLyricsText 时推进, 否则被取消
        // 的那几批会让进度虚报成"已入索引"。
        func publishPending() {
            guard !pending.isEmpty else { return }
            indexedCount += pending.count
            library.updateLyricsText(pending)
            pending.removeAll(keepingCapacity: true)
        }
        // 前面的都交出去了、还没记下的那一行。
        var reached: String?
        var recordedAt = ContinuousClock.now
        /// 前面的写进目录了才记。
        func recordReached() async -> Bool {
            guard let cursor = reached else { return true }
            guard await host.waitUntilWritten(through: host.pendingWrites.lastSequence) else { return false }
            ledger.set(cursor, forKey: Self.cursorKey)
            reached = nil
            recordedAt = .now
            return true
        }
        while !Task.isCancelled {
            // 写标记位是一次性的、不可逆的: 目录此刻答不了时不当成「没有候选」。
            guard library.isUsable, let catalog = host.mirror.readableCatalog,
                  let page = await Self.page(after: row, limit: pageRows, in: catalog) else { break }
            for start in stride(from: 0, to: page.candidates.count, by: Self.batchSize) where !Task.isCancelled {
                let chunk = Array(page.candidates[start..<min(start + Self.batchSize, page.candidates.count)])
                let decoded = await Self.decodeChunk(chunk)
                pending.merge(decoded) { _, latest in latest }
                processedCount += chunk.count
            }
            guard !Task.isCancelled else { break }
            let isLast = page.cursor == nil
            if isLast || pending.count >= Self.publishBatchSize { publishPending() }
            if isLast {
                guard await host.waitUntilWritten(through: host.pendingWrites.lastSequence) else { break }
                ledger.removeObject(forKey: Self.cursorKey)
                defaults.set(true, forKey: Self.migrationKey)
                return
            }
            if pending.isEmpty {
                reached = page.cursor
                if recordedAt.duration(to: .now) >= cursorInterval, await !recordReached() { break }
            }
            row = page.lastRow
            await LibraryPasses.restInBackground()
        }
        publishPending()
        // 回到前台、这一趟停下时记一次,下一趟从这里接着走。停下时这个任务已经取消,等写进目录要另起一个任务等。
        guard let cursor = reached else { return }
        let sequence = host.pendingWrites.lastSequence
        Task { [ledger] in
            guard await host.waitUntilWritten(through: sequence) else { return }
            ledger.set(cursor, forKey: Self.cursorKey)
        }
    }

    private struct Page: Sendable {
        let candidates: [Candidate]
        let lastRow: Int32
        /// 下一趟从这一行之后接着走;nil 是走完了。
        let cursor: String?
    }

    /// 在主线程外读一页(整库含停用源,库内顺序),挑出有歌词文件引用、还没有歌词全文的。读失败时 nil。
    private nonisolated static func page(after row: Int32, limit: Int, in catalog: LibraryCatalog) async -> Page? {
        await Task.detached(priority: .utility) { () -> Page? in
            do {
                let rows = try catalog.songPage(.everything, after: row, limit: limit)
                let candidates = rows.compactMap { _, song -> Candidate? in
                    guard song.lyricsText == nil, song.lyricsFileName?.isEmpty == false else { return nil }
                    return Candidate(id: song.id, lyricsFileName: song.lyricsFileName)
                }
                let last = rows.count < limit ? nil : rows.last
                return Page(
                    candidates: candidates, lastRow: last?.rowid ?? row, cursor: last.map { "\($0.rowid):\($0.song.id)" }
                )
            } catch {
                plog("📚 lyrics backfill catalog scan failed: \(error)")
                return nil
            }
        }.value
    }

    /// 记下的那一行还是那首歌时从它之后接着走;目录重建过、那一行换了歌就从头。
    private nonisolated static func resumeRow(_ cursor: String?, in catalog: LibraryCatalog?) async -> Int32 {
        guard let catalog, let parts = cursor?.split(separator: ":", maxSplits: 1), parts.count == 2,
              let row = Int32(parts[0]) else { return 0 }
        let id = String(parts[1])
        return await Task.detached(priority: .utility) {
            (try? catalog.songs(rowids: [row]))?.first?.id == id ? row : 0
        }.value
    }

    /// 后台读取 / 解码一组候选歌词缓存, 返回 songID → 纯文本 (跳过未命中 /
    /// 空文本)。nonisolated + detached, 不碰主线程。
    private static func decodeChunk(_ chunk: [Candidate]) async -> [String: String] {
        await Task.detached(priority: .utility) { () -> [String: String] in
            let store = MetadataAssetStore.shared
            var batch: [String: String] = [:]
            batch.reserveCapacity(chunk.count)
            for candidate in chunk {
                guard let lines = store.cachedLyricsForSearch(
                    songID: candidate.id,
                    lyricsFileName: candidate.lyricsFileName
                ) else { continue }
                let text = lines
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                guard !text.isEmpty else { continue }
                batch[candidate.id] = text
            }
            return batch
        }.value
    }

    private struct Candidate: Sendable {
        let id: String
        let lyricsFileName: String?
    }
}
