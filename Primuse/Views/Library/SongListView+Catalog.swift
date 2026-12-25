import Foundation
import Observation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// 歌曲页(整库或一个源)平铺列表在曲库目录上的数据源(P2a)。
///
/// 按排序与范围持有一个 `LibraryListModel`(整列行号,按页物化),外加页头要的计数。换排序、
/// 换来源时新的一份取好之前照旧显示上一份,与内存路径「新快照排好之前显示旧顺序」一致。
/// 目录读失败时记下那个键(`failedKey`),隔一会儿自己放开、页面再取一次。
@MainActor
@Observable
final class SongListCatalogList {

    private var current: Entry?
    private(set) var summary: Summary?
    /// 这个键刚才在目录上没取出来,正等着再取(见 `retryLater`)。
    private(set) var failedKey: Key?
    /// 换过一份列表就加一。
    private(set) var swapRevision = 0

    @ObservationIgnored private var pending: Entry?
    /// 有几处在等 `pending` 取好。
    @ObservationIgnored private var pendingWaiters = 0
    @ObservationIgnored private var summaryBaseScope: LibrarySongScope?
    @ObservationIgnored private var summaryListScope: LibrarySongScope?
    @ObservationIgnored private var reader: LibraryCatalogReader?
    @ObservationIgnored private weak var host: LibraryCatalogHost?
    @ObservationIgnored private weak var revisions: LibraryCatalogRevisions?
    @ObservationIgnored private var summaryTask: Task<Void, Never>?
    @ObservationIgnored private var rowModels: [String: SongListRowModel] = [:]
    /// 多选进行中且行数不超过 `maxSelectionIDs` 时这份列表的歌曲 id(按显示顺序)；大库保持 nil 避免常驻整库 id 集合。
    @ObservationIgnored private(set) var selectionIDs: [String]?
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var wantsSelectionIDs = false
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var failureCount = 0
    @ObservationIgnored private let retryDelay: @Sendable (Int) -> Duration
    /// 多选用的 id 取好之后回调(页面拿它修剪已选项)。
    @ObservationIgnored var selectionIDsDidLoad: (@MainActor ([String]) -> Void)?
    /// 超出 `maxSelectionIDs` 时目录变化后触发的按需修剪回调（只查已选项，不物化整库 id）。
    @ObservationIgnored var selectionNeedsPrune: (@MainActor () -> Void)?

    init(retryDelay: @escaping @Sendable (Int) -> Duration = { LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: $0) }) {
        self.retryDelay = retryDelay
    }
}

extension SongListCatalogList {
    static let maxSelectionIDs = LibraryScale.maxMaterializedRows

    /// 没读出来不是「没有歌」:隔一会儿放开这个键,页面看到它又能用了就再取一次。
    private func retryLater(_ key: Key) {
        failedKey = key
        failureCount += 1
        retryTask?.cancel()
        retryTask = Task { [weak self, delay = retryDelay(failureCount)] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.failedKey == key else { return }
            self.failedKey = nil
        }
    }

    struct Key: Equatable, Sendable {
        let order: LibrarySongSortOrder
        /// 列表的范围(Mac 选了来源筛选时只是那一个源)。
        let scope: LibrarySongScope
        /// 整页的范围:页头的歌曲数、可播放数、总时长与来源筛选条上的计数按它算。
        let baseScope: LibrarySongScope
        /// 「播放次数」排序用的计数;别的排序为 nil。
        var playCounts: LibrarySongPlayCounts?
        #if os(macOS)
        /// Mac 按「评分」列排序时的稀疏评分表;未按评分排序时为 nil。
        var ratingSort: MacSongCatalogRatingSort? = nil
        #endif
        /// 页内查找的词;没在查找时为 nil。
        var find: LibraryFindPolicy.Query?

        /// 列表模型的数据来源。播放次数与评分排序走稀疏分数表,不物化整库 `[Song]`。
        var content: LibrarySongListQuery.Content {
            #if os(macOS)
            if let ratingSort {
                let counts = LibrarySongPlayCounts(
                    revision: nil,
                    counts: ratingSort.sortScores,
                    historyVersion: UInt64(bitPattern: Int64(ratingSort.revision)),
                    resolution: ratingSort.order.isAscending ? 1 : 0
                )
                return .playCounts(counts, ascending: ratingSort.order.isAscending, scope)
            }
            #endif
            if order.criterion == .playCount {
                let counts = playCounts ?? LibrarySongPlayCounts(revision: nil, counts: [:])
                return .playCounts(counts, ascending: order.isAscending, scope)
            }
            return .sorted(order, scope)
        }
    }

    struct Summary: Equatable, Sendable {
        var base: LibraryRowList.Aggregates
        var list: LibraryRowList.Aggregates
        /// 只在 Mac 上取(来源筛选条)。
        var countsBySource: [String: Int]
        /// 只在 Mac 上取(页头大封面):整页范围里库内顺序第一首有封面的歌。
        var coverSong: Song?
    }

    private struct Entry {
        let key: Key
        let model: LibraryListModel<LibrarySongListQuery>
    }

    var hasCurrent: Bool { current != nil }
    var currentKey: Key? { current?.key }
    var count: Int { current?.model.count ?? 0 }
    var sections: [SongListSectionIndexEntry] { current?.model.sections ?? [] }
    /// 行号整体换过(换了排序或范围、成员变了)就变;定位、字母条据此对账。
    var rowRevision: Int {
        swapRevision &* 1_048_576 &+ Int(truncatingIfNeeded: current?.model.listGeneration ?? 0)
    }
    /// 整页范围的歌曲数;还没取到时为 nil。
    var baseCount: Int? { summary?.base.count }
    var basePlayableCount: Int { summary?.base.playableCount ?? 0 }
    var baseTotalDuration: TimeInterval { summary?.base.totalDuration ?? 0 }
    /// 眼前这份列表的可播放数。查找结果按列表模型给的汇总(范围的汇总不知道哪些匹配)。
    var listPlayableCount: Int {
        if let entry = current, entry.key.find != nil { return entry.model.aggregates?.playableCount ?? 0 }
        return summary?.list.playableCount ?? 0
    }
    var coverSong: Song? { summary?.coverSong }
    /// 占位行所在的分页补齐时加一（驱动原生表格重刷曾为空占位的行，预取命中时不抖动）。
    var loadedRevision: UInt64 {
        UInt64(truncatingIfNeeded: swapRevision) &* 1_048_576 &+ (current?.model.loadedGeneration ?? 0)
    }
    /// 眼前这份列表换过、或有新的一页物化好了就变(Mac「已下载」一列据此重问眼前那几页)。
    var materializedRevision: UInt64 {
        UInt64(truncatingIfNeeded: swapRevision) &* 1_048_576 &+ (current?.model.materializedGeneration ?? 0)
    }

    /// 物化着的那几页的歌(可见区上下各一百多行),顺序不定。
    func materializedSongs() -> [Song] {
        current?.model.materializedItems ?? []
    }

    func songCount(forSourceID sourceID: String) -> Int {
        summary?.countsBySource[sourceID] ?? 0
    }

    func isCurrentOrPending(_ key: Key) -> Bool {
        current?.key == key || pending?.key == key
    }

    /// 命中宿主有界首屏热槽时当场同步挂回列表与页头摘要,省去切回时的空态等待与重复查询。
    func adoptWarmOrIsCurrentOrPending(_ key: Key, host: LibraryCatalogHost) -> Bool {
        if isCurrentOrPending(key) { return true }
        guard host.revisions.isReadable,
              let slot = host.warmPool.songSlot(for: key),
              !slot.model.isLoading,
              slot.model.lastError == nil else {
            return false
        }
        attach(host)
        cancelPending()
        if let prev = current, prev.model !== slot.model { prev.model.deactivate() }
        slot.model.resumeFromPark()
        current = Entry(key: slot.key, model: slot.model)
        summary = slot.summary
        summaryBaseScope = slot.summaryBaseScope
        summaryListScope = slot.summaryListScope
        if failedKey != nil { failedKey = nil }
        swapRevision &+= 1
        rowModels.removeAll()
        if wantsSelectionIDs { reloadSelectionIDs() }
        let currentToken = Self.summaryToken(for: host.revisions)
        if slot.summary == nil || slot.summaryToken != currentToken {
            summaryTask?.cancel()
            summaryTask = Task { [weak self] in
                await self?.loadSummary(for: key)
            }
        }
        return true
    }

    private static func summaryToken(for revisions: LibraryCatalogRevisions) -> UInt64 {
        revisions.everything &* 1_099_511_627_776 &+ revisions.membership &* 1_048_576 &+ revisions.songs
    }

    /// 第 `index` 行的歌;那一页还没取到时为 nil(占位行),同时排期取那一页。
    func song(at index: Int) -> Song? {
        current?.model.item(at: index)
    }

    func cachedSong(at index: Int) -> Song? {
        current?.model.cachedItem(at: index)
    }

    /// 主动按当前可见行区间预取前后几页，不在主线程渲染路径上等缺页再触发。
    func prefetch(visibleRange: Range<Int>) {
        current?.model.prefetch(visibleRange: visibleRange)
    }

    /// 行用的模型。内容变了(目录重新物化出不同的值)就换一个新的,行跟着重画。
    func rowModel(for song: Song) -> SongListRowModel {
        if let model = rowModels[song.id], model.song == song { return model }
        let model = SongListRowModel(song: song)
        if rowModels.count >= 600 { rowModels.removeAll(keepingCapacity: true) }
        rowModels[song.id] = model
        return model
    }

    /// 让 `key` 那一份成为当前显示的列表:第一次取行号(与页头计数)好了才换上。
    /// 返回 false 表示被别的键取代、任务取消或目录读失败(此时记下 `failedKey`)。
    func prepare(key: Key, host: LibraryCatalogHost) async -> Bool {
        attach(host)
        if current?.key == key { return true }
        // 还没轮到就被取代的那一次不去读:紧跟着的那一次会读。
        guard !Task.isCancelled else { return false }
        if pending?.key != key {
            #if os(macOS)
            // Mac 的查找框每敲一个字就变(iOS 那边页面已经等停手才换词):停一小会儿再扫目录。
            if key.find != nil {
                do {
                    try await Task.sleep(for: .milliseconds(150))
                } catch {
                    return false
                }
                if current?.key == key { return true }
            }
            #endif
            cancelPending()
            let model = host.songList(key.content, find: key.find, sourceRanking: SongListCatalogPolicy.sourceRanking)
            model.activate()
            pending = Entry(key: key, model: model)
        }
        guard let waited = pending?.model else { return false }
        pendingWaiters += 1
        while let entry = pending, entry.key == key, entry.model.isLoading {
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                // 等的人走了:没有别人在等的那一份不留着,不然回来时当成「正在取」,谁也不去换上它。
                if pending?.model === waited {
                    pendingWaiters -= 1
                    if pendingWaiters == 0 { cancelPending() }
                }
                return false
            }
        }
        if pending?.model === waited { pendingWaiters -= 1 }
        guard let entry = pending, entry.key == key else { return current?.key == key }
        if let error = entry.model.lastError {
            plog("📚 catalog song list failed order=\(key.order.rawValue): \(error)")
            cancelPending()
            retryLater(key)
            return false
        }
        if summaryBaseScope != key.baseScope || summaryListScope != key.scope {
            await loadSummary(for: key)
            guard let stillPending = pending, stillPending.key == key else { return current?.key == key }
        }
        if let prev = current, prev.model !== entry.model { prev.model.deactivate() }
        current = entry
        pending = nil
        pendingWaiters = 0
        failureCount = 0
        if failedKey != nil { failedKey = nil }
        swapRevision &+= 1
        rowModels.removeAll()
        host.warmPool.storeSongSlot(.init(
            key: key,
            model: entry.model,
            summary: summary,
            summaryBaseScope: summaryBaseScope,
            summaryListScope: summaryListScope,
            summaryToken: Self.summaryToken(for: host.revisions)
        ))
        if wantsSelectionIDs { reloadSelectionIDs() }
        return true
    }

    /// 页面离开目录路径:正在取的那一份不要了。眼前那一份留着(回来时同一个键直接显示)。
    func cancelPending() {
        pending?.model.deactivate()
        pending = nil
        pendingWaiters = 0
    }

    /// 目录不可读了:全部放掉。
    func reset() {
        cancelPending()
        current?.model.deactivate()
        current = nil
        summary = nil
        summaryBaseScope = nil
        summaryListScope = nil
        failedKey = nil
        retryTask?.cancel()
        summaryTask?.cancel()
        selectionTask?.cancel()
        selectionIDs = nil
        rowModels.removeAll()
        swapRevision &+= 1
    }

    /// 眼前这份列表的歌曲 id(按显示顺序)。大曲库在主线程外查询行号并解析 id，不在 `@MainActor` 逐行遍历整库。
    func orderedSongIDs() async -> [String]? {
        guard let entry = current, let reader else { return nil }
        let model = entry.model
        let count = model.count
        guard count > 0 else { return [] }
        if count <= Self.maxSelectionIDs {
            return await boundedSelectionSongIDs(limit: count)
        }
        let query = model.query
        let scope = entry.key.scope
        do {
            let ids = try await reader.read { catalog -> [String] in
                let rowids = try query.fetchRows(catalog).ids
                guard !rowids.isEmpty else { return [] }
                let order = rowids.indices.sorted { rowids[$0] < rowids[$1] }
                var result = [String?](repeating: nil, count: rowids.count)
                var cursor = 0
                try catalog.forEachSongIdentity(scope) { rowid, id, _ in
                    while cursor < order.count, rowids[order[cursor]] < rowid { cursor += 1 }
                    while cursor < order.count, rowids[order[cursor]] == rowid {
                        result[order[cursor]] = id
                        cursor += 1
                    }
                    return cursor < order.count
                }
                return result.compactMap { $0 }
            }
            guard current?.key == entry.key else { return nil }
            return ids
        } catch {
            plog("📚 catalog song list ids failed: \(error)")
            return nil
        }
    }

    /// 刮削眼前这份列表缺的元数据:只交行号,多少首都不拼成整串 id。没有列表可交时提示读取失败。
    @discardableResult
    func scrapeMissingMetadata(
        with service: MusicScraperService, in library: MusicLibrary
    ) -> MusicScraperService.BatchScrapeStartResult {
        guard let rows = rowsForScraping() else {
            LibraryReadFailureNotice.show()
            return .readFailed
        }
        return service.scrapeMissingMetadata(displayedRows: rows, in: library)
    }

    /// 眼前这一份交给批量刮削的样子。认定的是此刻这个列表模型:之后页面换了排序或筛选,交出去的不跟着变。
    func rowsForScraping() -> ScrapeDisplayedRows? {
        guard let entry = current else { return nil }
        let model = entry.model
        return ScrapeDisplayedRows(scope: entry.key.scope, count: model.count) {
            await Self.displayedRowids(of: model)
        }
    }

    /// 整列行号,按显示的先后。一段一段取,段与段之间让出主线程;途中这份列表重查过(行号换了)就从头取新的那一份,
    /// 不把两份拼在一起。取消时为 nil。
    static func displayedRowids(
        of model: LibraryListModel<LibrarySongListQuery>,
        pause: @MainActor () async -> Void = { await Task.yield() }
    ) async -> ContiguousArray<Int32>? {
        let segment = MusicLibrary.scrapeBatchSize
        var rowids = ContiguousArray<Int32>()
        rowids.reserveCapacity(model.count)
        var generation = model.listGeneration
        var index = 0
        while index < model.count {
            let end = min(model.count, index + segment)
            for position in index..<end {
                if let rowid = model.rowid(at: position) { rowids.append(rowid) }
            }
            index = end
            guard index < model.count else { break }
            await pause()
            if Task.isCancelled { return nil }
            if model.listGeneration != generation {
                generation = model.listGeneration
                rowids.removeAll(keepingCapacity: true)
                index = 0
            }
        }
        return rowids
    }

    /// 多选「全选」与小列表预载用的有界 id 列表（至多 `maxSelectionIDs` 首），避免在 `@MainActor` 构造整库级 id 数组。
    func boundedSelectionSongIDs(limit: Int = maxSelectionIDs) async -> [String]? {
        guard let entry = current, let reader else { return nil }
        let model = entry.model
        let cap = min(model.count, max(0, min(limit, Self.maxSelectionIDs)))
        guard cap > 0 else { return [] }
        var rowids = ContiguousArray<Int32>()
        rowids.reserveCapacity(cap)
        for index in 0..<cap {
            if let rowid = model.rowid(at: index) { rowids.append(rowid) }
        }
        do {
            let ids = try await reader.songIDs(rowids: rowids, scope: entry.key.scope)
            guard current?.key == entry.key else { return nil }
            return ids
        } catch {
            plog("📚 catalog bounded selection ids failed: \(error)")
            return nil
        }
    }

    /// 按需核验已选歌曲 id 是否仍在当前目录列表内（复杂度仅与已选数量成正比，不构建整库 id 集合）。
    func existingSongIDs(among candidates: Set<String>) async -> Set<String>? {
        guard let entry = current, let reader else { return nil }
        guard !candidates.isEmpty else { return [] }
        let scope = entry.key.scope
        let find = entry.key.find
        let batch = Array(candidates)
        do {
            let kept = try await reader.read { catalog -> Set<String> in
                guard let find else {
                    return try catalog.songIDs(batch, inScope: scope)
                }
                var matched = Set<String>()
                var start = 0
                while start < batch.count {
                    let end = min(batch.count, start + LibraryScale.maxMaterializedRows)
                    let songs = try catalog.songs(ids: Array(batch[start..<end]), scope: scope)
                    for song in songs where LibraryFindPolicy.matches(find, song: song) {
                        matched.insert(song.id)
                    }
                    start = end
                }
                return matched
            }
            guard current?.key == entry.key else { return nil }
            return kept
        } catch {
            plog("📚 catalog selection membership check failed: \(error)")
            return nil
        }
    }

    /// 按行号区间解析歌曲 id（不触发中间未加载分页的物化，支持跨页 Shift 区间多选，单次区间上限 `maxSelectionIDs`）。
    func orderedSongIDs(in range: ClosedRange<Int>) async -> [String]? {
        guard let entry = current, let reader else { return nil }
        let model = entry.model
        guard model.count > 0 else { return [] }
        let lower = max(0, min(range.lowerBound, model.count - 1))
        let clampedUpper = max(lower, min(range.upperBound, model.count - 1))
        let upper = min(clampedUpper, lower + Self.maxSelectionIDs - 1)
        var rowids = ContiguousArray<Int32>()
        rowids.reserveCapacity(upper - lower + 1)
        for index in lower...upper {
            if let rowid = model.rowid(at: index) { rowids.append(rowid) }
        }
        do {
            let ids = try await reader.songIDs(rowids: rowids, scope: entry.key.scope)
            guard current?.key == entry.key else { return nil }
            return ids
        } catch {
            plog("📚 catalog song list range ids failed: \(error)")
            return nil
        }
    }

    /// 某首歌在眼前这份列表里的位置(定位用)。
    func position(of songID: String) async -> Int? {
        guard let entry = current, let reader else { return nil }
        let resolved = try? await reader.rowids(forIDs: [songID])
        guard let rowid = resolved?.first ?? nil, current?.key == entry.key else { return nil }
        let model = entry.model
        for index in 0..<model.count where model.rowid(at: index) == rowid {
            return index
        }
        return nil
    }

    /// 多选开始 / 结束。开始时按显示顺序取一次 id,列表换了再取。
    func setWantsSelectionIDs(_ wants: Bool) {
        wantsSelectionIDs = wants
        if wants {
            reloadSelectionIDs()
        } else {
            selectionTask?.cancel()
            selectionTask = nil
            selectionIDs = nil
        }
    }

    // MARK: - Private

    private func reloadSelectionIDs() {
        selectionTask?.cancel()
        guard let entry = current else { return }
        if entry.model.count > Self.maxSelectionIDs {
            selectionIDs = nil
            selectionNeedsPrune?()
            return
        }
        selectionTask = Task { [weak self] in
            guard let self else { return }
            let ids = await self.boundedSelectionSongIDs()
            guard !Task.isCancelled, self.wantsSelectionIDs, let ids else { return }
            self.selectionIDs = ids
            self.selectionIDsDidLoad?(ids)
        }
    }

    private func attach(_ host: LibraryCatalogHost) {
        self.host = host
        if reader == nil { reader = host.reader }
        guard revisions !== host.revisions else { return }
        revisions = host.revisions
        host.revisions.addListener { [weak self] _ in
            guard let self else { return false }
            self.catalogDidChange()
            return true
        }
    }

    /// 目录变了:列表模型自己重查行号;这里防抖后重取页头计数,多选中的 id 也跟着换。
    private func catalogDidChange() {
        summaryTask?.cancel()
        summaryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let key = self.current?.key else { return }
            await self.loadSummary(for: key)
            if self.wantsSelectionIDs { self.reloadSelectionIDs() }
        }
    }

    private func loadSummary(for key: Key) async {
        guard let reader else { return }
        #if os(macOS)
        let detailed = true
        #else
        let detailed = false
        #endif
        do {
            let next = try await reader.read { catalog -> Summary in
                let base = try catalog.aggregates(key.baseScope)
                let list: LibraryRowList.Aggregates
                if key.scope == key.baseScope {
                    list = base
                } else {
                    list = try catalog.aggregates(key.scope)
                }
                var countsBySource: [String: Int] = [:]
                var cover: Song?
                if detailed {
                    countsBySource = try catalog.songCountsBySource(key.baseScope)
                    cover = try catalog.firstSongWithCover(in: key.baseScope)
                }
                return Summary(base: base, list: list, countsBySource: countsBySource, coverSong: cover)
            }
            summaryBaseScope = key.baseScope
            summaryListScope = key.scope
            if summary != next { summary = next }
            if let host {
                host.warmPool.updateSongSummary(
                    for: key,
                    summary: next,
                    token: Self.summaryToken(for: host.revisions)
                )
            }
        } catch {
            plog("📚 catalog song list summary failed: \(error)")
        }
    }
}

/// 歌曲页在目录上能给出与内存路径一模一样结果的排序。
enum SongListCatalogPolicy {
    /// - 播放次数:页面把本机的计数交给目录(`LibrarySongPlayCounts`),目录按 (次数, id) 排。
    /// - 来源:与内存排序同一种排名(`sourceRanking`)。
    /// - 已下载:目录的离线状态表补全以后才给(`SongListView.catalogSupports`),这里不算。
    static func supports(_ order: LibrarySongSortOrder) -> Bool {
        switch order.criterion {
        case .title, .fileName, .artist, .album, .genre, .dateAdded, .sourceDate, .format, .duration,
                .playCount, .serverPlayCount, .source, .year, .bitRate, .bitDepth:
            return true
        case .downloaded:
            return false
        }
    }

    /// 这次取列表算不算用户换的排序。换排序时列表的键跟着变,同一轮更新里紧接着会再来取一次、不带「用户换的」:
    /// 排的还是用户正在等的那个顺序(`sortingBy`),就仍算那一次,进度提示不收掉。
    static func isUserSort(
        requested: Bool, order: LibrarySongSortOrder, sortingBy waiting: LibrarySongSortOrder?
    ) -> Bool {
        requested || waiting == order
    }

    /// 「来源」排序的排名:Mac 的内存排序带着源名,按源名;iOS 的内存排序值是空的(`songListSortValues`),
    /// 比的是源 id,目录也按源 id,存下来的来源排序在 iOS 上两条路给出同一份列表。
    static var sourceRanking: LibrarySongSourceRanking {
        #if os(macOS)
        .name
        #else
        .id
        #endif
    }
}

/// 目录列表里定位查行号的身份:哪首、对哪一版行号。
struct SongListCatalogLocateKey: Equatable {
    let songID: String?
    let rowRevision: Int
}

struct SongListCatalogLocatedRow: Equatable {
    let key: SongListCatalogLocateKey
    let position: Int
}

/// 多选开始 / 结束时让目录列表取 / 放这份列表的有界 id，并按当前是否走目录路径绑定全选异步解析。
struct SongListCatalogSelectionObserver: View {
    let selection: SongSelectionModel
    let catalogList: SongListCatalogList
    let isCatalogActive: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: selection.isActive, initial: true) { _, isActive in
                catalogList.setWantsSelectionIDs(isActive)
            }
            .onChange(of: isCatalogActive, initial: true) { _, active in
                updateSelectAllResolver(active: active)
            }
    }

    private func updateSelectAllResolver(active: Bool) {
        if active {
            let catalog = catalogList
            selection.selectAllResolver = { done in
                Task { @MainActor in
                    guard catalog.hasCurrent else { return }
                    let ids = await catalog.boundedSelectionSongIDs()
                    LibraryReadFailureNotice.deliver(ids, done)
                }
            }
        } else {
            selection.selectAllResolver = nil
        }
    }
}

extension SongListCatalogList {
    func bindSelectionPruning(to selection: SongSelectionModel) {
        selectionIDsDidLoad = { [weak selection] ids in
            guard let selection, selection.isActive, !selection.isEmpty else { return }
            selection.prune(to: Set(ids))
        }
        selectionNeedsPrune = { [weak self, weak selection] in
            guard let self, let selection, selection.isActive, !selection.isEmpty else { return }
            let snapshot = selection.selectedIDs
            Task { @MainActor in
                guard let kept = await self.existingSongIDs(among: snapshot) else { return }
                selection.prune(to: kept)
            }
        }
    }
}

/// Mac 目录列表「已下载」一列什么时候重问:列表换了或物化了新的一页、离线状态变了。
struct CatalogDownloadedColumnProbe: Equatable {
    let needed: Bool
    let rows: UInt64
    let offline: Int
}

#if os(macOS)
struct MacSongVerticalDockModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel

    func body(content: Content) -> some View {
        content.offset(y: max(0, chromeModel.heroHeight - chromeModel.clampedVerticalOffset))
    }
}

private struct MacSongHorizontalOffsetModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel
    let multiplier: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: chromeModel.horizontalOffset * multiplier)
    }
}

struct MacSongScrollViewAnchor: NSViewRepresentable {
    let chromeModel: MacSongScrollChromeModel
    let allowsHorizontal: Bool

    func makeNSView(context: Context) -> AnchorNSView {
        let view = AnchorNSView()
        view.chromeModel = chromeModel
        view.allowsHorizontal = allowsHorizontal
        return view
    }

    func updateNSView(_ nsView: AnchorNSView, context: Context) {
        nsView.chromeModel = chromeModel
        nsView.allowsHorizontal = allowsHorizontal
        nsView.bindEnclosingScrollView()
    }

    final class AnchorNSView: NSView {
        weak var chromeModel: MacSongScrollChromeModel?
        var allowsHorizontal = false
        private weak var observedClipView: NSClipView?
        nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?

        deinit {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
        }

        override func viewWillMove(toSuperview newSuperview: NSView?) {
            super.viewWillMove(toSuperview: newSuperview)
            if newSuperview == nil { stopObserving() }
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            bindEnclosingScrollView()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            bindEnclosingScrollView()
        }

        func bindEnclosingScrollView() {
            var cursor = superview
            while let current = cursor {
                if let scrollView = current as? NSScrollView {
                    chromeModel?.scrollView = scrollView
                    observeClipView(scrollView.contentView)
                    return
                }
                cursor = current.superview
            }
        }

        private func observeClipView(_ clipView: NSClipView) {
            guard observedClipView !== clipView else { return }
            stopObserving()
            observedClipView = clipView
            clipView.postsBoundsChangedNotifications = true
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.chromeModel?.syncFromScrollView(allowsHorizontal: self.allowsHorizontal)
                }
            }
            chromeModel?.syncFromScrollView(allowsHorizontal: allowsHorizontal)
        }

        private func stopObserving() {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            observedClipView = nil
        }
    }
}

struct MacSongStickyWheelForwarder: NSViewRepresentable {
    let chromeModel: MacSongScrollChromeModel

    func makeNSView(context: Context) -> WheelForwardingNSView {
        let view = WheelForwardingNSView()
        view.chromeModel = chromeModel
        return view
    }

    func updateNSView(_ nsView: WheelForwardingNSView, context: Context) {
        nsView.chromeModel = chromeModel
    }

    final class WheelForwardingNSView: NSView {
        weak var chromeModel: MacSongScrollChromeModel?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard NSApp.currentEvent?.type == .scrollWheel else { return nil }
            return super.hitTest(point)
        }

        override func scrollWheel(with event: NSEvent) {
            if let scrollView = chromeModel?.scrollView {
                scrollView.scrollWheel(with: event)
            } else {
                super.scrollWheel(with: event)
            }
        }
    }
}

struct MacSongHorizontalPinnedHero<Content: View>: View {
    let chromeModel: MacSongScrollChromeModel
    let viewportWidth: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: max(0, viewportWidth), alignment: .leading)
            .modifier(MacSongHorizontalOffsetModifier(chromeModel: chromeModel, multiplier: 1))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard abs(chromeModel.heroHeight - height) > 0.5 else { return }
                chromeModel.heroHeight = height
            }
    }
}

struct MacSongStickySpacer: View {
    let chromeModel: MacSongScrollChromeModel
    let viewportWidth: CGFloat

    var body: some View {
        Color.clear
            .frame(height: chromeModel.stickyBarHeight)
            .frame(minWidth: viewportWidth, alignment: .leading)
            .accessibilityHidden(true)
    }
}

struct MacSongStickyHeaderOverlay<StickyChrome: View, TableHeader: View>: View {
    let chromeModel: MacSongScrollChromeModel
    let viewportWidth: CGFloat
    let allowsHorizontalScrolling: Bool
    @ViewBuilder let stickyChrome: StickyChrome
    @ViewBuilder let tableHeader: TableHeader

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            stickyChrome
                .frame(width: max(0, viewportWidth), alignment: .leading)

            tableHeader
                .modifier(MacSongHorizontalOffsetModifier(
                    chromeModel: chromeModel,
                    multiplier: allowsHorizontalScrolling ? -1 : 0
                ))
                .frame(width: max(0, viewportWidth), alignment: .leading)
                .clipped()
        }
        .background(PMColor.bg)
        .overlay { MacSongStickyWheelForwarder(chromeModel: chromeModel) }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            guard abs(chromeModel.stickyBarHeight - height) > 0.5 else { return }
            chromeModel.stickyBarHeight = height
        }
        .modifier(MacSongVerticalDockModifier(chromeModel: chromeModel))
    }
}

#endif
