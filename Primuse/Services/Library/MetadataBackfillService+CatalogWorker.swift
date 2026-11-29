import Foundation
import PrimuseKit

// MARK: - 补读的工作线程在歌曲模型不在内存里时照常跑(S7f)

/// 补读的工作线程原来只在歌曲模型在内存里时起(`start()` 等 `isReady`,工作线程占着 `.backfill`),选批、对账都走整库数组。
/// 歌曲模型不在内存里(真放掉之后、这次启动没装)而曲库目录答得了时(账在目录里、目录可读、按 id 的写不靠模型落得了),
/// 现在照常起、不占模型:
/// - 选批从目录按库内顺序流式读(连同记账行,`forEachSongMaintenance`),同样三遍(音乐 / 有声 / 只补技术信息)、同样的
///   准入与优先级,接着上一批的位置往下选(游标是行号;这台设备移除了的行跳过,同整库数组)—— 选出来的行、先后与模型在
///   内存里时相同;
/// - 剩余计数本来就能从目录流式数(`computeRemainingCounts` 的目录那一支),输入里不再带整库数组;算没算过按「按 id 写到
///   第几笔」认(模型在内存里时照旧按歌曲代数);
/// - 一批的结果照旧交 `replaceSongsPreparedOffMain`,放掉时它按 id 落地(S7b);发布间隔按目录里的歌数算;
/// - 整源熔断要暂停的那几首从目录按源流式算。
/// 目录答不了时照原来那样等模型(`library.onReady`),选批读失败就这一轮收工、不当成「没有要读的」(剩余计数不动)。
/// 模型在内存里时以上每一处都走原来的代码。
extension MetadataBackfillService {
    /// 曲库目录与按 id 写这一条路此刻通不通(不管歌曲模型现在在不在内存里):曲库可用,账在目录里且接上了,目录可读,
    /// 放掉之后按 id 的写落得了(模型在内存里时看 `songLookup` 与待写登记,不在时看 `rowWritesWithoutTheModel`)。
    var catalogCanAnswerForBackfill: Bool {
        library.isUsable && maintenance.usesCatalog && maintenance.isReady
            && library.catalogHost?.revisions.isReadable == true
            && library.catalogHost?.mirror.readableCatalog != nil
            && (library.isReady
                ? (library.catalogHost?.songLookup() != nil && library.catalogHost?.pendingWrites.answersLikeMemory == true)
                : library.rowWritesWithoutTheModel != nil)
    }

    /// 目录这条路此刻能不能代替整库数组:模型不在内存里,且目录这条路通。
    var answersFromTheCatalog: Bool { !library.isReady && catalogCanAnswerForBackfill }

    /// S7g:补读需不需要占住歌曲模型(`.backfill` / `.backgroundDrain`)。常驻开关开着、且放掉后目录照样能接着跑时,
    /// 不占模型 —— 这样进后台时刚装过的整库模型也能当场放掉,剩下的补读自动切到目录按 id 跑完;目录答不了或常驻没开时照旧占。
    var needsSongModelHoldForBackfill: Bool {
        !answersFromTheCatalog && !(library.songModelResidencyEnabled && catalogCanAnswerForBackfill)
    }

    /// 补读的工作线程占用的歌曲模型(见 `start()` 起的那个任务)。模型不在内存里,或者常驻开关开着且放掉后目录能接着跑时不占(S7g)。
    func holdSongModelIfLoaded() async -> MusicLibrary.SongModelHold? {
        guard library.isReady, needsSongModelHoldForBackfill else { return nil }
        return await library.holdSongModel(.backfill)
    }

    /// 补读此刻答得了「库里有哪些歌」:模型在内存里,或者目录这条路通(`answersFromTheCatalog`)。
    var libraryAnswersForBackfill: Bool { library.isReady || answersFromTheCatalog }

    /// 剩余计数缓存认的「歌改过没有」:模型在内存里时同 `songMutationGenerationForMaintenance`;不在时按 id 的写不动那个代数,
    /// 改按待写登记的序号(每一笔按 id 的写都往上走),高位置一与前者分开。
    var libraryRowsGeneration: UInt64 {
        let generation = library.songMutationGenerationForMaintenance
        guard !library.isReady, let writes = library.catalogHost?.pendingWrites else { return generation }
        return (1 << 63) | (generation << 32) | (writes.lastSequence & 0xFFFF_FFFF)
    }

    // MARK: Batch selection

    /// 从目录选批要的那几样(在主线程上取,带到主线程外用)。
    struct CatalogBatchSelection: Sendable {
        let catalog: LibraryCatalog
        /// 还在路上、目录镜像还没落下的按 id 改动:刚发布完上一批就紧接着选下一批时,时长等字段按最新一版算。
        let pending: [String: LibrarySongOverlay.Lookup]
        /// 这台设备移除了的行目录里可能还在(别的设备的快照带来的),整库数组里没有:选批时跳过。
        let admits: @Sendable (Song) -> Bool
    }

    /// 模型不在内存里而目录答得了时给目录那一份;模型在内存里时 nil(照旧按整库数组选)。
    func catalogBatchSelection() -> CatalogBatchSelection? {
        guard answersFromTheCatalog, let catalog = library.catalogHost?.mirror.readableCatalog else { return nil }
        let pending = library.catalogHost?.pendingWrites.pendingLookups() ?? [:]
        let exclusions = library.deviceLocalExcludedSongIdentities
        let prefixes: [String: String] = exclusions.isEmpty ? [:] : Dictionary(
            backfillableSourceIDs().map { ($0, library.sourceIdentityResolver?($0)) }.compactMap { id, prefix in prefix.map { (id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return CatalogBatchSelection(catalog: catalog, pending: pending) { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    /// 选批:`catalog` 为 nil 时就是原来的 `selectBatch(_:cursor:)`;给了时从目录选(读失败时这一批是空的,记一行日志)。
    nonisolated static func selectBatch(
        _ input: BatchSelectionInput, cursor: inout BatchSelectionCursor, catalog: CatalogBatchSelection?
    ) -> [Song] {
        guard let catalog else { return selectBatch(input, cursor: &cursor) }
        do {
            return try selectBatchFromCatalog(input, from: catalog, cursor: &cursor)
        } catch {
            plog("⚠️ Backfill: selecting a batch from the catalog failed; this round stops: \(error)")
            cursor = BatchSelectionCursor()
            return []
        }
    }

    /// 同 `selectBatch(_:cursor:)`,歌从目录按库内顺序流式来:三遍按优先级,每一遍从游标(行号)往下;源集合、停用源、
    /// 目录里的歌数变了,从数组切到目录,或者游标停的那一行不在了、换了歌,都从头选(同整库数组那一版按数组位置认游标)。
    nonisolated static func selectBatchFromCatalog(
        _ input: BatchSelectionInput, from selection: CatalogBatchSelection, cursor: inout BatchSelectionCursor
    ) throws -> [Song] {
        guard let store = input.maintenance else { throw LibraryCatalogReaderError.unavailable }
        let catalog = selection.catalog
        let total = try catalog.songCount(.everything)
        var restarts = !cursor.usesCatalog
            || cursor.scopedSourceID != input.scopedSourceID || cursor.allowedSourceIDs != input.allowedSourceIDs
            || cursor.sourceIDs != input.sourceIDs || cursor.disabledSourceIDs != input.disabledSourceIDs
            || cursor.songCount != total
        if !restarts, cursor.offset > 0 {
            let row = try catalog.songs(rowids: [Int32(clamping: cursor.offset)]).first
            restarts = row?.id != cursor.previousSongID
        }
        if restarts { cursor = BatchSelectionCursor() }
        cursor.usesCatalog = true
        cursor.scopedSourceID = input.scopedSourceID
        cursor.allowedSourceIDs = input.allowedSourceIDs
        cursor.sourceIDs = input.sourceIDs
        cursor.disabledSourceIDs = input.disabledSourceIDs
        cursor.songCount = total
        var picked: [Song] = []
        let limit = max(1, input.limit)
        var visited = 0
        while cursor.priority < 3 {
            var reachedLimit = false
            var cancelled = false
            try catalog.forEachSongMaintenance(.everything, afterRowid: Int32(clamping: cursor.offset)) { rowid, song, stored in
                visited += 1
                if visited % 512 == 0, Task.isCancelled {
                    cancelled = true
                    return false
                }
                cursor.offset = Int(rowid)
                cursor.previousSongID = song.id
                let currentSong: Song
                switch selection.pending[song.id] {
                case .deleted?: return true
                case .present(let updated)?: currentSong = updated
                default: currentSong = song
                }
                guard input.admits(currentSong), selection.admits(currentSong),
                      selectionPriority(currentSong, input: input, row: store.overlaid(stored, for: currentSong.id)) == cursor.priority
                else { return true }
                picked.append(currentSong)
                if picked.count == limit {
                    reachedLimit = true
                    return false
                }
                return true
            }
            if cancelled || reachedLimit { return picked }
            cursor.priority += 1
            cursor.offset = 0
            cursor.previousSongID = nil
        }
        return picked
    }

    // MARK: Remaining counts

    /// 剩余计数从目录流式数时带的那一份:叠上还在路上的按 id 改动(收尾发布后紧接着对账时,时长等字段按刚落地的新值算)。
    struct CatalogRemainingCountsSource: Sendable {
        let catalog: LibraryCatalog
        let pending: [String: LibrarySongOverlay.Lookup]
        let admits: @Sendable (Song) -> Bool
    }

    func catalogRemainingCountsSource() -> CatalogRemainingCountsSource? {
        guard maintenance.usesCatalog, maintenance.isReady,
              let host = library.catalogHost, host.revisions.isReadable,
              host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.readableCatalog else { return nil }
        let pending = host.pendingWrites.pendingLookups()
        if pending.values.contains(where: { if case .renamed = $0 { return true } else { return false } }) {
            return nil
        }
        let exclusions = library.deviceLocalExcludedSongIdentities
        let prefixes: [String: String] = exclusions.isEmpty ? [:] : Dictionary(
            backfillableSourceIDs().map { ($0, library.sourceIdentityResolver?($0)) }.compactMap { id, prefix in prefix.map { (id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return CatalogRemainingCountsSource(catalog: catalog, pending: pending) { song in
            exclusions.isEmpty || LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            ) != .blockedByDeviceExclusion
        }
    }

    nonisolated static func streamRemainingCounts(
        from source: CatalogRemainingCountsSource,
        sourceIDs: Set<String>,
        maintenance: MetadataBackfillMaintenanceStore,
        visit: (Song, LibraryCatalogMaintenanceRow) -> Bool
    ) throws {
        // 没有跨源在途改动且只问一个源(状态页)时按源查;否则整库按库内顺序。
        let scope: LibrarySongScope = sourceIDs.count == 1 && source.pending.isEmpty
            ? .source(sourceIDs.first!)
            : .everything
        var seenPending = Set<String>()
        var stopped = false
        try source.catalog.forEachSongMaintenance(scope) { _, song, row in
            let current: Song
            switch source.pending[song.id] {
            case .deleted?:
                seenPending.insert(song.id)
                return true
            case .present(let updated)?:
                seenPending.insert(song.id)
                current = updated
            default:
                current = song
            }
            guard sourceIDs.contains(current.sourceID), source.admits(current) else { return true }
            let keepGoing = visit(current, maintenance.overlaid(row, for: current.id))
            if !keepGoing { stopped = true }
            return keepGoing
        }
        guard !stopped, !source.pending.isEmpty else { return }
        for id in source.pending.keys.sorted() where !seenPending.contains(id) {
            guard case .present(let added)? = source.pending[id],
                  sourceIDs.contains(added.sourceID), source.admits(added) else { continue }
            if !visit(added, maintenance.row(id)) { return }
        }
    }

    // MARK: Publishing

    /// 发布间隔按曲库的规模拉开(`LibraryPublishTimingPolicy`):模型不在内存里时按目录里每个源的数(路上的写算在内),
    /// 半分钟问一次目录(模型在内存里时调用方照旧数整库数组)。
    func publishSpacingSongCount() -> Int {
        let key = ObjectIdentifier(self)
        let now = Date()
        if let cached = PublishSpacingCounts.shared.values[key], now.timeIntervalSince(cached.at) < 30 { return cached.count }
        let count = (try? library.lookupOutsideTheModel?.songCountsBySource())?.values.reduce(0, +) ?? 0
        PublishSpacingCounts.shared.values[key] = (count, now)
        return count
    }

    @MainActor private final class PublishSpacingCounts {
        static let shared = PublishSpacingCounts()
        var values: [ObjectIdentifier: (count: Int, at: Date)] = [:]
    }

    // MARK: Source breaker

    /// 同 `unresolvedSongIDs(inSource:)`,歌从目录按源流式来(连同记账行,叠上还没落库的记账改动);这台设备移除了的跳过。
    /// 模型在内存里、目录答不了、读失败时 nil(调用方照原来那样算)。
    func unresolvedSongIDsFromCatalog(inSource sourceID: String) async -> (ids: Set<String>, allParked: Bool)? {
        guard let selection = catalogBatchSelection() else { return nil }
        let reasons = makeRowWorkReasons()
        let store = maintenance
        return await Task.detached(priority: .utility) { () -> (ids: Set<String>, allParked: Bool)? in
            var ids = Set<String>()
            var allParked = true
            var seenPending = Set<String>()
            do {
                try selection.catalog.forEachSongMaintenance(.source(sourceID)) { _, song, stored in
                    let current: Song
                    switch selection.pending[song.id] {
                    case .deleted?:
                        seenPending.insert(song.id)
                        return true
                    case .present(let updated)?:
                        seenPending.insert(song.id)
                        current = updated
                    default:
                        current = song
                    }
                    guard current.sourceID == sourceID, selection.admits(current) else { return true }
                    let row = store.overlaid(stored, for: current.id)
                    guard !row.flags.contains(.failed), !row.flags.contains(.sourceIssue),
                          !reasons(current, row).isEmpty else { return true }
                    ids.insert(current.id)
                    if !row.flags.contains(.sessionNetworkParked) { allParked = false }
                    return true
                }
                for (id, state) in selection.pending where !seenPending.contains(id) {
                    guard case .present(let added) = state, added.sourceID == sourceID, selection.admits(added) else { continue }
                    let row = store.row(id)
                    guard !row.flags.contains(.failed), !row.flags.contains(.sourceIssue),
                          !reasons(added, row).isEmpty else { continue }
                    ids.insert(id)
                    if !row.flags.contains(.sessionNetworkParked) { allParked = false }
                }
            } catch {
                return nil
            }
            return (ids, allParked)
        }.value
    }
}
