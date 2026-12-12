import Foundation
import PrimuseKit

// MARK: - 分页服务器走查的节奏:预览攒着交、等服务器时给系统任务记进度

/// 一轮分页走查攒着没交给曲库的预览行(只在主线程上动)。走查换代、源的范围变了就整个丢掉:行都已经暂存,
/// 收尾提交会带上它们。
@MainActor
final class PagedPreviewBuffer {
    let generation: Int
    let scopeFingerprint: String
    let directories: [String]
    /// 走查开始时曲库一共多少首(决定攒多久,见 `PagedCatalogPreviewPublishPolicy`)。
    let librarySongCount: Int
    weak var library: MusicLibrary?
    weak var sourceStore: SourcesStore?
    // crash-pattern: allow library-array-property 至多两批(到 PagedCatalogPreviewPublishPolicy.maximumPendingRows 就交付,加上刚到的一页),交付即清空
    private(set) var rows: [Song] = []
    private var positions: [String: Int] = [:]
    var hasPublished = false
    var lastPublishedAt = Date()
    /// 到点了但用户正在滑列表,从这一刻起先压着。
    var scrollHoldStartedAt: Date?

    init(
        generation: Int, scopeFingerprint: String, directories: [String], librarySongCount: Int,
        library: MusicLibrary, sourceStore: SourcesStore
    ) {
        self.generation = generation
        self.scopeFingerprint = scopeFingerprint
        self.directories = directories
        self.librarySongCount = librarySongCount
        self.library = library
        self.sourceStore = sourceStore
    }

    /// 同一首在后面的页里又出现时用后来的那一份,位置不变。
    func append(_ songs: [Song]) {
        for song in songs {
            if let index = positions[song.id] {
                rows[index] = song
            } else {
                positions[song.id] = rows.count
                rows.append(song)
            }
        }
    }

    func take() -> [Song] {
        defer {
            rows = []
            positions = [:]
        }
        return rows
    }
}

extension ScanService {
    /// 一页暂存好之后交来这一页有变化的行。小曲库与每轮走查的第一批照旧当场交给曲库;大曲库上攒着,
    /// 到 `PagedCatalogPreviewPublishPolicy` 说的时候(攒满一批、或隔够了这个规模的间隔)再一次交付,
    /// 用户正在滑列表时先压一会儿。
    func publishPagedPreview(
        _ songs: [Song], sourceID: String, generation: Int, scopeFingerprint: String, directories: [String],
        sourceName: String, library: MusicLibrary, sourceStore: SourcesStore
    ) {
        let buffer: PagedPreviewBuffer
        if let current = pagedPreviewBuffers[sourceID], current.generation == generation {
            buffer = current
        } else {
            guard !songs.isEmpty else { return }
            buffer = PagedPreviewBuffer(
                generation: generation, scopeFingerprint: scopeFingerprint, directories: directories,
                librarySongCount: Self.pagedPreviewLibrarySongCount(library), library: library, sourceStore: sourceStore
            )
            pagedPreviewBuffers[sourceID] = buffer
        }
        buffer.append(songs)
        guard PagedCatalogPreviewPublishPolicy.isPublishDue(
            pendingRows: buffer.rows.count, hasPublished: buffer.hasPublished,
            sinceLastPublish: Date().timeIntervalSince(buffer.lastPublishedAt), librarySongCount: buffer.librarySongCount
        ) else { return }
        if buffer.hasPublished, holdsIntermediateCommitForScroll(
            holdingSince: &buffer.scrollHoldStartedAt, pendingCount: buffer.rows.count,
            batchSize: PagedCatalogPreviewPublishPolicy.maximumPendingRows / LibraryPublishTimingPolicy.maximumScrollHoldBatches,
            sourceName: sourceName
        ) { return }
        flushPagedPreview(sourceID: sourceID)
    }

    /// 攒着的预览现在就交付:走查走完、出错停下、被暂停(切到后台、系统收回后台时间、用户停止)时。
    /// 扫描已经换代,或者源停用、删掉、换了范围,就丢掉不交 —— 行都在暂存里,收尾提交时照样落地。
    /// - Parameter keepsBuffer: 走查还要接着跑(到点交付、走完翻页)时留着这一轮的缓冲;停下时传 false。
    func flushPagedPreview(sourceID: String, keepsBuffer: Bool = true) {
        guard let buffer = pagedPreviewBuffers.removeValue(forKey: sourceID) else { return }
        let rows = buffer.take()
        guard !rows.isEmpty, let library = buffer.library, let sourceStore = buffer.sourceStore,
              (try? checkScanCommitFence(
                sourceID: sourceID, generation: buffer.generation, expectedScopeFingerprint: buffer.scopeFingerprint,
                expectedScopeDirectories: buffer.directories, sourceStore: sourceStore
              )) != nil else { return }
        #if DEBUG
        Self.pagedPreviewPublishesForTesting?(rows.map(\.id))
        #endif
        library.addSongs(
            rows, affectedSourceIDs: Set([sourceID]), notifyRemovals: false, pruneMissingSongs: false,
            // 分页提交同样是中间结果, 终态快照才做对账。
            mergeServerCatalogRows: true, indexMaintenance: .deferredIncremental
        )
        let acceptedCount = library.scanSongCount(forSourceID: sourceID) ?? library.songCountsBySourceID()[sourceID] ?? 0
        rememberCoalescingSourceStore(sourceStore)
        sourceStore.updateLocalCoalesced(sourceID) { $0.songCount = acceptedCount }
        buffer.hasPublished = true
        buffer.lastPublishedAt = Date()
        buffer.scrollHoldStartedAt = nil
        // 走查还在接着跑:同一轮的缓冲留着,下一批照这一刻重新计时。
        if keepsBuffer, isCurrentScan(sourceID, generation: buffer.generation) { pagedPreviewBuffers[sourceID] = buffer }
    }

    /// 进后台时各源攒着的预览都交掉(走查照常接着攒)。
    func flushPagedPreviewsBeforeSuspension() {
        for sourceID in Array(pagedPreviewBuffers.keys) { flushPagedPreview(sourceID: sourceID) }
    }

    private static var continuedProcessingHeartbeatInterval: Duration {
        #if DEBUG
        if let testing = continuedProcessingHeartbeatIntervalForTesting { return testing }
        #endif
        return .seconds(ScanContinuedProcessingPolicy.inFlightHeartbeatInterval)
    }

    private static func pagedPreviewLibrarySongCount(_ library: MusicLibrary) -> Int {
        #if DEBUG
        if let count = pagedPreviewLibrarySongCountForTesting { return count }
        #endif
        return library.totalSongCount
    }

    #if DEBUG
    /// 测试:按这个曲库规模决定预览攒多久(不用真造几万首)。
    static var pagedPreviewLibrarySongCountForTesting: Int?
    /// 测试:系统任务「还在干活」的间隔。
    static var continuedProcessingHeartbeatIntervalForTesting: Duration?
    /// 测试:每次把攒着的预览交给曲库时,按先后记下这一批的歌曲 id。
    static var pagedPreviewPublishesForTesting: (([String]) -> Void)?
    #endif

    /// 要等服务器的这一步(取一页目录、列整库专辑)或读整个源起步索引的这一步还在跑时,每隔
    /// `ScanContinuedProcessingPolicy.inFlightHeartbeatInterval` 给这个源的系统后台任务记一格「还在干活」,
    /// 至多记 `maximumInFlightHeartbeat` 秒。几十万首的服务器翻到后面一页要等几十秒,以前等这一页就被判成停滞,
    /// 切到后台扫描随之停下;服务器一直不答时这一步自己超时报错,任务照常停下。
    func withContinuedProcessingHeartbeat<T>(
        sourceID: String, _ operation: () async throws -> T
    ) async rethrows -> T {
        #if os(iOS)
        let interval = Self.continuedProcessingHeartbeatInterval
        let heartbeat = Task { @MainActor [weak self] in
            let started = ContinuousClock.now
            while true {
                guard (try? await Task.sleep(for: interval)) != nil, !Task.isCancelled else { return }
                let elapsed = ContinuousClock.now - started
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                guard ScanContinuedProcessingPolicy.continuesInFlightHeartbeat(elapsed: seconds) else { return }
                self?.continuedScanSessions[sourceID]?.noteInFlightWork()
            }
        }
        defer { heartbeat.cancel() }
        #endif
        return try await operation()
    }
}
