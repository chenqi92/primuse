import Foundation
import Observation
import PrimuseKit

/// 一个列表的行(歌曲行号,或专辑/艺人的键)与分节索引。
struct LibraryListRows: Sendable, Equatable {
    var ids: ContiguousArray<Int32>
    var sections: [SongListSectionIndexEntry]
    var revision: Int64
    /// 专辑墙、艺人墙的分段(首字母或年代),与 `ids` 一一对应。
    var browseSections: [LibraryBrowseSection] = []
    /// 查找结果的汇总(歌曲页页头的可播放数);其余列表为 nil。不算进「行号换没换」。
    var aggregates: LibraryRowList.Aggregates?

    static let empty = LibraryListRows(ids: [], sections: [], revision: 0)
}

/// 歌曲页「播放次数」排序用的有界快照或后台批量读取入口。仅比较数据版本。
struct LibrarySongPlayCounts: Sendable, Equatable {
    let revision: UUID?
    let counts: [String: Int]
    var historyVersion: UInt64?
    var resolution: Int?
    var read: (@Sendable ([String]) throws -> [String: Int])?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.historyVersion == rhs.historyVersion && lhs.resolution == rhs.resolution
    }
}

extension LibrarySongPlayCounts {
    @MainActor
    init(history: PlayHistoryStore) {
        let reader = history.lifetimeStatsReader()
        self.init(revision: nil, counts: reader == nil ? history.playCountsBySongID : [:],
                  historyVersion: history.playCountsVersion, resolution: history.resolutionRevision)
        if let reader { read = { try reader($0).mapValues(\.playCount) } }
    }
}

/// 列表模型的数据来源:怎么取整列的行号、怎么按行号物化、哪些变化要重查。
protocol LibraryListQuery: Sendable {
    associatedtype Item: Sendable & Equatable
    /// `LibraryListRows.ids` 是不是歌曲的行号。专辑、艺人列表的是专辑、艺人的键,和曲库变化里给的歌曲行号不是一回事。
    var listsSongs: Bool { get }
    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows
    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Item]
    func isAffected(by change: LibraryCatalogChange) -> Bool
}

extension LibraryListQuery {
    var listsSongs: Bool { Item.self == Song.self }
}

/// 歌曲列表:排序列表、专辑、艺人、书、文件夹、任意范围。物化经全局行缓存。
struct LibrarySongListQuery: LibraryListQuery {
    enum Content: Sendable, Equatable {
        case sorted(LibrarySongSortOrder, LibrarySongScope)
        case newest(Int, LibrarySongScope)
        case scope(LibrarySongScope)
        case album(String)
        case artist(String)
        case book(String)
        case folder(sourceID: String, path: String, recursive: Bool)
        case rows(LibraryRowList)
        /// 按本机播放次数排(次数在播放记录里,不在目录里)。
        case playCounts(LibrarySongPlayCounts, ascending: Bool, LibrarySongScope)
    }

    let content: Content
    /// 页内查找:只留匹配的行(顺序不变)。
    let find: LibraryFindPolicy.Query?
    /// 「来源」排序给源排名用源名还是源 id(与页面的内存排序一致,见 `LibrarySongSourceRanking`)。
    let sourceRanking: LibrarySongSourceRanking

    init(_ content: Content, find: LibraryFindPolicy.Query? = nil, sourceRanking: LibrarySongSourceRanking = .name) {
        self.content = content
        self.find = find
        self.sourceRanking = sourceRanking
    }

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        var list: LibraryRowList
        switch content {
        case .newest(let limit, let scope):
            list = try catalog.newestSongRowList(scope, limit: limit)
        case .sorted(let order, let scope):
            list = try catalog.songRowList(order: order, scope: scope, sourceRanking: sourceRanking)
        case .playCounts(let counts, let ascending, let scope):
            if let read = counts.read {
                list = try catalog.songRowList(readPlayCounts: read, ascending: ascending, scope: scope)
            } else {
                list = try catalog.songRowList(playCounts: counts.counts, ascending: ascending, scope: scope)
            }
        case .scope(let scope): list = try catalog.rowList(scope)
        case .album(let albumID): list = try catalog.albumSongRowList(albumID: albumID)
        case .artist(let artistID): list = try catalog.artistSongRowList(artistID: artistID)
        case .book(let bookID): list = try catalog.bookRowList(bookID: bookID)
        case .folder(let sourceID, let path, let recursive):
            list = try catalog.rowList(sourceID: sourceID, directory: path, recursive: recursive)
        case .rows(let rows): list = rows
        }
        if let find { list = try catalog.songRowList(list, matching: find) }
        return LibraryListRows(ids: list.rowids, sections: list.sections, revision: list.revision, aggregates: list.aggregates)
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Song] {
        let songs = try rowCache.songs(forRowids: ids, in: catalog)
        var result: [Int32: Song] = [:]
        for (rowid, song) in zip(ids, songs) where song != nil { result[rowid] = song }
        return result
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool {
        if case .rows = content { return !change.updatedRowids.isEmpty || change.changesMembership }
        if change.invalidatesEverything || change.changesMembership { return true }
        // 只改了内容:排序可能变,范围限定在源上时只看这个源。
        switch content {
        case .sorted(_, let scope), .newest(_, let scope), .scope(let scope), .playCounts(_, _, let scope):
            if let sourceID = scope.sourceID, let touched = change.touchedSourceIDs { return touched.contains(sourceID) }
            return !change.updatedRowids.isEmpty
        default:
            return !change.updatedRowids.isEmpty
        }
    }
}

/// 专辑网格:按目录的专辑顺序(标题本地化排序)。
struct LibraryAlbumListQuery: LibraryListQuery {
    var visibleOnly = true

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let keys = try catalog.albumKeys(visibleOnly: visibleOnly)
        return LibraryListRows(ids: keys.keys, sections: [], revision: keys.revision)
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Album] {
        // `albums(keys:)` 保持顺序、跳过不在的键;数目对得上就逐个对回键,否则一个个取。
        let albums = try catalog.albums(keys: ids, visibleCounts: visibleOnly)
        if albums.count == ids.count {
            return Dictionary(uniqueKeysWithValues: zip(ids, albums))
        }
        var result: [Int32: Album] = [:]
        for key in ids {
            if let album = try catalog.albums(keys: [key], visibleCounts: visibleOnly).first { result[key] = album }
        }
        return result
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool { true }
}

/// 艺人列表:按目录的艺人顺序(名字本地化排序)。
struct LibraryArtistListQuery: LibraryListQuery {
    var visibleOnly = true

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let keys = try catalog.artistKeys(visibleOnly: visibleOnly)
        return LibraryListRows(ids: keys.keys, sections: [], revision: keys.revision)
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Artist] {
        let artists = try catalog.artists(keys: ids, visibleCounts: visibleOnly)
        if artists.count == ids.count {
            return Dictionary(uniqueKeysWithValues: zip(ids, artists))
        }
        var result: [Int32: Artist] = [:]
        for key in ids {
            if let artist = try catalog.artists(keys: [key], visibleCounts: visibleOnly).first { result[key] = artist }
        }
        return result
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool { true }
}

/// 资料库列表(歌曲、专辑、艺人)在 P2 的数据源:持有整列行号(4 字节一行),按页从目录取,
/// 只把可见区上下各 `prefetchDistance` 行物化在内存里。
///
/// 用法(SwiftUI):
/// ```swift
/// List(0..<model.count, id: \.self) { index in
///     if let song = model.item(at: index) { SongRow(song) } else { SongRowPlaceholder() }
/// }
/// .onAppear { model.activate() }
/// ```
/// `item(at:)` 拿不到时返回 nil(占位行),同时排期取那一页;占位行按页号观察结果。
/// 目录有相关变化时防抖后在主线程外重查,换掉行号、保留还在的已物化行。
@MainActor
@Observable
final class LibraryListModel<Query: LibraryListQuery> {
    let query: Query
    private(set) var count = 0
    private(set) var sections: [SongListSectionIndexEntry] = []
    /// 专辑墙、艺人墙的分段(见 `LibraryListRows.browseSections`)。
    private(set) var browseSections: [LibraryBrowseSection] = []
    /// 查找结果的汇总(见 `LibraryListRows.aggregates`)。
    private(set) var aggregates: LibraryRowList.Aggregates?
    /// 第一次取行号还没回来。
    private(set) var isLoading = true
    /// 行号整体换过就加一(滚动位置、选择据此对账)。
    private(set) var listGeneration: UInt64 = 0
    /// 有新的一页物化好了就加一。行不看它:行只看自己那一页,见 `item(at:)`。
    private(set) var loadedGeneration: UInt64 = 0
    /// 已经给出去的内容可能旧了、又重新取过一遍就加一:有内容的行据此再要一次。
    private var contentGeneration: UInt64 = 0
    /// 任意分页写入 `loaded` 时加一（供按物化窗口派生的探针订阅，不触发已渲染行重绘）。
    private(set) var materializedGeneration: UInt64 = 0
    private(set) var lastError: String?

    @ObservationIgnored private let reader: LibraryCatalogReader
    @ObservationIgnored private weak var revisions: LibraryCatalogRevisions?
    @ObservationIgnored private var listenerID: UUID?
    @ObservationIgnored private var rows = LibraryListRows.empty
    @ObservationIgnored private var loaded: [Int32: Query.Item] = [:]
    @ObservationIgnored private var requestedPages: Set<Int> = []
    @ObservationIgnored private var missedPages: Set<Int> = []
    /// 有行还画着占位(或手上的内容旧了)的那几页:读完只叫醒这些。取消、放掉以后占位行还挂着,所以记到真的读完为止。
    @ObservationIgnored private var waitingPages: Set<Int> = []
    /// 读完了、等着的行还没来取的那几页,放掉时先留着(见 `finishPage`)。
    @ObservationIgnored private var landedPages: Set<Int> = []
    /// 曲库改过已经给出去的行,几页还在重新取。
    @ObservationIgnored private var refreshesContent = false
    /// 有人看着第一行(见 `leadingItem`):第一页不随窗口放掉。
    @ObservationIgnored private var keepsFirstPage = false
    @ObservationIgnored private var lastLeadingItem: Query.Item?
    @ObservationIgnored private var focusIndex = 0
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var reloadGeneration: UInt64 = 0
    @ObservationIgnored private var pageTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var keptRowsTask: Task<Void, Never>?
    /// 手上的几页是曲库变之前取的,还没重新取过(见 `refreshKeptRows`)。
    @ObservationIgnored private var keptRowsAreStale = false
    /// 连着几次没读出整列行号;读出来就归零。
    @ObservationIgnored private var failedReloads = 0
    let pageSize: Int
    let prefetchDistance: Int
    let debounce: Duration
    /// 目录答不了时隔多久再读一次(参数是已经失败过几次)。
    let retryDelay: @Sendable (Int) -> Duration

    init(
        query: Query,
        reader: LibraryCatalogReader,
        revisions: LibraryCatalogRevisions?,
        pageSize: Int = 200,
        prefetchDistance: Int = 150,
        debounce: Duration = .milliseconds(250),
        retryDelay: @escaping @Sendable (Int) -> Duration = { LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: $0) }
    ) {
        self.query = query
        self.reader = reader
        self.revisions = revisions
        self.pageSize = max(1, pageSize)
        self.prefetchDistance = max(0, prefetchDistance)
        self.debounce = debounce
        self.retryDelay = retryDelay
    }
}

extension LibraryListModel {
    /// 开始跟踪目录变化并取第一次行号。重复调用无效。
    /// `initialReload` 为 false:调用方已经 `reload()` 过,只开始跟踪变化;那一次没读出来的话隔一会儿再读。
    func activate(initialReload: Bool = true) {
        guard listenerID == nil else { return }
        listenerID = revisions?.addListener { [weak self] change in
            guard let self else { return false }
            self.catalogDidChange(change)
            return true
        }
        if initialReload {
            scheduleReload(after: .zero)
        } else if lastError != nil {
            scheduleReload(after: retryDelay(max(1, failedReloads)))
        }
    }

    func deactivate() {
        if let listenerID { revisions?.removeListener(listenerID) }
        listenerID = nil
        reloadTask?.cancel()
        reloadTask = nil
        if keptRowsTask != nil { keptRowsAreStale = true }
        keptRowsTask?.cancel()
        keptRowsTask = nil
    }

    var rowsRevision: Int64 { rows.revision }

    /// 眼下列着的整列行号。
    var rowids: ContiguousArray<Int32> {
        _ = listGeneration
        return rows.ids
    }

    /// 离开页面休眠:停掉监听与在途分页请求,已物化项修剪到仅保留首屏前 `maxItems` 条,不占额外内存。
    func parkKeepingFirstPage(maxItems: Int = 256) {
        deactivate()
        resetPageRequests()
        focusIndex = 0
        let keepLimit = max(0, min(maxItems, rows.ids.count))
        if loaded.count > keepLimit {
            let keepIDs = Set(rows.ids.prefix(keepLimit))
            loaded = loaded.filter { keepIDs.contains($0.key) }
        }
        missedPages.removeAll()
        landedPages.removeAll()
    }

    /// 从休眠槽恢复:目录修订号未变时只挂回监听、不重查 SQLite;变过则在后台静默对账。
    func resumeFromPark() {
        let unchanged = !isLoading
            && lastError == nil
            && revisions?.isReadable == true
            && revisions?.catalogRevision == rows.revision
        if !unchanged || keptRowsAreStale, listenerID == nil { refreshKeptRows() }
        activate(initialReload: !unchanged)
        // 离开时没读出来的那几页已经退回「没要过」,这里重新取;要过的不会重复取。
        prefetch(around: focusIndex)
    }

    /// 第 `index` 行的行号(歌曲)或键(专辑、艺人)。
    func rowid(at index: Int) -> Int32? {
        _ = listGeneration
        return rows.ids.indices.contains(index) ? rows.ids[index] : nil
    }

    /// Reads an already-materialized item without subscribing to its page
    /// or scheduling page loads (used for right-click menus and viewport visibility checks).
    func cachedItem(at index: Int) -> Query.Item? {
        guard rows.ids.indices.contains(index) else { return nil }
        return loaded[rows.ids[index]]
    }

    /// 第 `index` 行的内容;还没取到时返回 nil(占位),并排期取那一页。
    func item(at index: Int) -> Query.Item? {
        _ = listGeneration
        guard rows.ids.indices.contains(index) else { return nil }
        let page = index / pageSize
        if let item = loaded[rows.ids[index]] {
            // 只看自己那一页:以前任何一页读完所有的行都重来一遍,滚走了的行把窗口拉回去、挤掉屏幕上刚读好的几页,
            // 屏幕上的再要一遍又挤掉它,每帧重读两三百首停不下来,看着就是一直在加载。
            _ = contentGeneration
            access(keyPath: \.[loadingPage: page])
            landedPages.remove(page)
            if abs(index - focusIndex) > pageSize / 2 { prefetch(around: index) }
            return item
        }
        prefetch(around: index)
        waitingPages.insert(page)
        if self[loadingPage: page] { missedPages.insert(page) }
        return nil
    }

    /// 第一行的内容,给「第一页到了没有」「还没点选时显示谁」用。不挪物化窗口:拿 `item(at: 0)` 当这个用的话,每画一行
    /// 窗口就被拉回开头,滚到几百行以后屏幕上的几页刚读好又被放掉,一直重读、一直空白(#638)。问过之后第一页就一直留着;
    /// 曲库变了、新的还没读到时先给原来那一位,不退回「没有」。
    var leadingItem: Query.Item? {
        _ = listGeneration
        _ = contentGeneration
        access(keyPath: \.[loadingPage: 0])
        guard let first = rows.ids.first else {
            lastLeadingItem = nil
            return nil
        }
        if let item = loaded[first] {
            lastLeadingItem = item
            landedPages.remove(0)
        } else {
            waitingPages.insert(0)
        }
        if !keepsFirstPage {
            keepsFirstPage = true
            if !requestedPages.contains(0) { loadPage(0) }
        }
        return lastLeadingItem
    }

    // 跳转时旧视口可能取消新页的请求，随后新视口只做预取，已挂载的占位行不会再调用 item。
    // 订阅跟着页号保留到读完，取消和重新排期都不触发重绘。
    private subscript(loadingPage page: Int) -> Bool {
        access(keyPath: \.[loadingPage: page])
        return pageTasks[page] != nil
    }

    /// 在 item(at:) 返回 nil 后区分尚在加载的页和读完后仍不存在的行。
    func isLoadingItem(at index: Int) -> Bool {
        _ = listGeneration
        guard rows.ids.indices.contains(index), self[loadingPage: index / pageSize], cachedItem(at: index) == nil else { return false }
        waitingPages.insert(index / pageSize)
        return true
    }

    /// 让 `index` 上下各 `prefetchDistance` 行物化;窗口外的已物化行丢掉。
    func prefetch(around index: Int) {
        guard !rows.ids.isEmpty else { return }
        focusIndex = min(max(0, index), rows.ids.count - 1)
        let lower = max(0, focusIndex - prefetchDistance)
        let upper = min(rows.ids.count - 1, focusIndex + prefetchDistance)
        let pages = (lower / pageSize)...(upper / pageSize)
        // 这里不知道哪些行在屏幕上:有占位行等着的那几页接着读完,读完了还没人来取的先留着。
        trimLoaded(around: pages, sparing: missedPages.filter { pageTasks[$0] != nil }.union(landedPages))
        requestPages(pages)
    }

    /// Drives prefetch directly from the active visible range without marking
    /// ahead pages as missed, so background page loads do not invalidate
    /// already-rendered rows unless a caller actually hit a placeholder.
    func prefetch(visibleRange: Range<Int>) {
        guard !rows.ids.isEmpty, !visibleRange.isEmpty else { return }
        let clampedLower = min(max(0, visibleRange.lowerBound), rows.ids.count - 1)
        let clampedUpper = min(max(clampedLower, visibleRange.upperBound - 1), rows.ids.count - 1)
        focusIndex = (clampedLower + clampedUpper) / 2
        let lower = max(0, clampedLower - prefetchDistance)
        let upper = min(rows.ids.count - 1, clampedUpper + prefetchDistance)
        let pages = (lower / pageSize)...(upper / pageSize)
        // 快速跳页时，已返回的行数可能还没达到修剪阈值，但先前的读请求已经过时。
        cancelPages(except: keptPages(around: pages))
        trimLoaded(around: pages)
        requestPages(pages)
    }

    private func requestPages(_ pages: ClosedRange<Int>) {
        for page in pages where !requestedPages.contains(page) { loadPage(page) }
        if keepsFirstPage, !requestedPages.contains(0) { loadPage(0) }
    }

    /// 立即重查(下拉刷新、测试)。
    func reload() async {
        reloadTask?.cancel()
        reloadGeneration &+= 1
        await performReload(generation: reloadGeneration)
    }

    /// 等第 `index` 行所在的页物化(测试用)。
    func waitForItem(at index: Int) async -> Query.Item? {
        if let item = item(at: index) { return item }
        let page = index / pageSize
        await pageTasks[page]?.value
        landedPages.remove(page)
        return rows.ids.indices.contains(index) ? loaded[rows.ids[index]] : nil
    }

    /// 物化着的行数(窗口之外的都放掉了)。
    var materializedCount: Int { loaded.count }

    /// 物化着的那几页的内容(可见区上下各 `prefetchDistance` 行),顺序不定。
    var materializedItems: [Query.Item] { Array(loaded.values) }

    // MARK: - Private

    private func catalogDidChange(_ change: LibraryCatalogChange) {
        // 内容变了的行:物化的旧值作废(行缓存已经同步失效)。专辑、艺人列表看不出是哪几项变了:手上的先照样摆着,重查时一起
        // 重新取。以前拿歌曲行号去删专辑,碰巧同号的那几张掉回占位,真变了的歌曲数、年份倒一直是旧的。
        let dropsRows = query.listsSongs && !(change.updatedRowids.isEmpty && change.deletedRowids.isEmpty)
        if dropsRows || change.invalidatesEverything {
            let interrupted = waitingPages.intersection(pageTasks.keys)
            if change.invalidatesEverything {
                loaded.removeAll()
                missedPages.formUnion(requestedPages)
                waitingPages.formUnion(requestedPages)
                refreshesContent = true
            } else {
                var invalidatedLoaded = false
                for rowid in change.updatedRowids {
                    if loaded.removeValue(forKey: rowid) != nil { invalidatedLoaded = true }
                }
                for rowid in change.deletedRowids {
                    if loaded.removeValue(forKey: rowid) != nil { invalidatedLoaded = true }
                }
                if invalidatedLoaded {
                    missedPages.formUnion(requestedPages)
                    waitingPages.formUnion(requestedPages)
                    refreshesContent = true
                }
            }
            resetPageRequests()
            if !change.invalidatesEverything {
                // 打断的几页和变过的行马上接着取:整列重查要攒一会儿,扫描时还一再往后推,等它的话屏幕上的占位一直空着。
                interrupted.forEach(loadPage)
                prefetch(around: focusIndex)
            }
            if keptRowsTask != nil { refreshKeptRows() }
        }
        guard query.isAffected(by: change) else {
            if requestedPages.isEmpty { prefetch(around: focusIndex) }
            return
        }
        if !query.listsSongs { keptRowsAreStale = true }
        scheduleReload(after: debounce)
    }

    private func scheduleReload(after delay: Duration) {
        reloadTask?.cancel()
        reloadGeneration &+= 1
        let generation = reloadGeneration
        reloadTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.performReload(generation: generation)
        }
    }

    private func performReload(generation: UInt64) async {
        let query = query
        do {
            let next = try await reader.read { try query.fetchRows($0) }
            // 第一次的结果总是先用上:扫描期间目录一直在变,每次都等「最新的一次」就永远停在加载占位上;
            // 后面排着的那次重查会补成最新的。
            guard generation == reloadGeneration || isLoading else { return }
            apply(next)
            failedReloads = 0
            lastError = nil
        } catch {
            guard generation == reloadGeneration else { return }
            lastError = String(describing: error)
            isLoading = false
            // 没读出来不是答案:页面还开着就过一会儿再读,不等下一次目录变化(曲库不动时那次变化不会来)。
            failedReloads += 1
            if listenerID != nil { scheduleReload(after: retryDelay(failedReloads)) }
        }
    }

    private func apply(_ next: LibraryListRows) {
        var sameAggregates = next
        sameAggregates.aggregates = rows.aggregates
        let changed = sameAggregates != rows
        rows = next
        if aggregates != next.aggregates { aggregates = next.aggregates }
        if changed {
            let present = Set(next.ids)
            loaded = loaded.filter { present.contains($0.key) }
            resetPageRequests()
            missedPages.removeAll()
            waitingPages.removeAll()
            landedPages.removeAll()
            count = next.ids.count
            sections = next.sections
            browseSections = next.browseSections
            listGeneration &+= 1
        }
        isLoading = false
        prefetch(around: focusIndex)
        if keptRowsAreStale { refreshKeptRows() }
    }

    /// 停着的时候收不到曲库变化,专辑、艺人列表收到了也不知道是哪几项变了:手上的行(至多几页)重新取一遍换上,改过标题、
    /// 封面、歌曲数的不再显示旧的,也不退回占位。
    private func refreshKeptRows() {
        keptRowsAreStale = false
        keptRowsTask?.cancel()
        keptRowsTask = nil
        let ids = Array(loaded.keys)
        guard !ids.isEmpty else { return }
        let query = query
        let cache = reader.rowCache
        let retryDelay = retryDelay
        keptRowsTask = Task { [weak self, reader] in
            var failures = 0
            while true {
                let items = try? await reader.readCancellable { catalog, cancellation in
                    try cancellation.check()
                    return try query.materialize(ids, catalog: catalog, rowCache: cache)
                }
                guard !Task.isCancelled else { return }
                if let items {
                    self?.replaceKeptRows(items)
                    return
                }
                // 没读出来就一直是旧标题:行号没变的话谁也不会再来换。隔一会儿再读,离开时(`deactivate`)停。
                failures += 1
                guard self != nil else { return }
                try? await Task.sleep(for: retryDelay(failures))
                guard !Task.isCancelled else { return }
            }
        }
    }

    private func replaceKeptRows(_ items: [Int32: Query.Item]) {
        keptRowsTask = nil
        var changed = false
        for (rowid, item) in items {
            guard let current = loaded[rowid], current != item else { continue }
            loaded[rowid] = item
            changed = true
        }
        guard changed else { return }
        contentGeneration &+= 1
        loadedGeneration &+= 1
    }

    private func resetPageRequests() {
        for task in pageTasks.values { task.cancel() }
        pageTasks.removeAll()
        requestedPages.removeAll()
    }

    /// 窗口挪动后留下的几页:窗口里的与紧挨着的,加上 `awaited`;有人看着第一行时第一页也留下(见 `leadingItem`)。
    private func keptPages(around pages: ClosedRange<Int>, sparing awaited: Set<Int> = []) -> Set<Int> {
        let kept = awaited.union(max(0, pages.lowerBound - 1)...(pages.upperBound + 1))
        return keepsFirstPage ? kept.union([0]) : kept
    }

    private func cancelPages(except kept: Set<Int>) {
        for (page, task) in pageTasks where !kept.contains(page) {
            task.cancel()
            pageTasks[page] = nil
            requestedPages.remove(page)
            missedPages.remove(page)
        }
    }

    private func loadPage(_ page: Int) {
        requestedPages.insert(page)
        let start = page * pageSize
        let end = min(rows.ids.count, start + pageSize)
        guard start < end else { return }
        let ids = Array(rows.ids[start..<end]).filter { loaded[$0] == nil }
        guard !ids.isEmpty else { return }
        let listGeneration = self.listGeneration
        let query = query
        let cache = reader.rowCache
        let retryDelay = retryDelay
        pageTasks[page] = Task { [weak self, reader] in
            var failures = 0
            while true {
                let items = try? await reader.readCancellable { catalog, cancellation in
                    try cancellation.check()
                    return try query.materialize(ids, catalog: catalog, rowCache: cache)
                }
                // 同一页可能在离开后又被请求过，旧任务不能移除新任务或发布旧结果。
                guard !Task.isCancelled else { return }
                if let items {
                    self?.finishPage(page, items: items, listGeneration: listGeneration)
                    return
                }
                // 没读出来:占位行还在屏幕上,不会自己再来要这一页。隔一会儿再读,页面走了就停。
                failures += 1
                guard self?.keepsReading(page) == true else { return }
                try? await Task.sleep(for: retryDelay(failures))
                guard !Task.isCancelled, self?.keepsReading(page) == true else { return }
            }
        }
    }

    /// 没读出来的那一页还要不要接着读:页面走开了(没在跟踪变化)就不读,退回「没要过」,回来时重新取。
    /// 不通知占位行 —— 它们一重画又会来要这一页。
    private func keepsReading(_ page: Int) -> Bool {
        guard listenerID == nil else { return true }
        pageTasks[page] = nil
        requestedPages.remove(page)
        return false
    }

    private func finishPage(_ page: Int, items: [Int32: Query.Item], listGeneration: UInt64) {
        guard listGeneration == self.listGeneration else {
            pageTasks[page] = nil
            requestedPages.remove(page)
            return
        }
        for (rowid, item) in items { loaded[rowid] = item }
        if waitingPages.remove(page) != nil {
            // 几页先后读完,头一个来取的行把窗口拉过去,别的几页的行还没轮到就被放掉,又变回占位、再读一遍:先留着。
            // 行已经拆掉的话没人来取,过一会儿照样能放掉。
            landedPages.insert(page)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.landedPages.remove(page)
            }
            withMutation(keyPath: \.[loadingPage: page]) { pageTasks[page] = nil }
        } else {
            // 没有行在等(窗口挪过来多读的,或放掉之后重读的):已经有内容的行不用重画。滚走了还没拆掉的行一重画就把窗口
            // 拉到自己那里、又去读它旁边几页,读完再叫醒别的行,停不下来,屏幕上那几页反而一直空着(#638)。
            pageTasks[page] = nil
        }
        if !items.isEmpty {
            materializedGeneration &+= 1
        }
        if missedPages.remove(page) != nil {
            loadedGeneration &+= 1
        }
        // 自己那一页没有重新取的行(在窗口外)也要换成新的:等这一批都到了再叫,免得先退回占位。
        if refreshesContent, pageTasks.isEmpty {
            refreshesContent = false
            contentGeneration &+= 1
        }
    }

    private func trimLoaded(around pages: ClosedRange<Int>, sparing awaited: Set<Int> = []) {
        guard loaded.count > (pages.count + (keepsFirstPage ? 3 : 2)) * pageSize else { return }
        let kept = keptPages(around: pages, sparing: awaited)
        cancelPages(except: kept)
        let ids = Set(kept.flatMap { rows.ids.dropFirst($0 * pageSize).prefix(pageSize) })
        loaded = loaded.filter { ids.contains($0.key) }
        requestedPages.formIntersection(kept)
        missedPages.formIntersection(kept)
    }
}

// MARK: - 整份读的一页

/// 一页的内容什么时候重读:曲库目录提交过(每次提交、变回可读都推进 `songs`)、可见歌曲或专辑换过一版、本机移除过歌。
struct CatalogPageKey: Equatable {
    /// 读的是哪一个(流派、音乐源的 id)。
    let subject: String
    let songs: MusicLibrary.VisibleSongsVersion
    let albums: Int
    let exclusions: UInt64
    /// 没开目录时 nil。
    let catalog: UInt64?

    /// 这一刻的键:在 body 里取,目录与可见歌曲的变化都会让页面重新取键。
    @MainActor
    init(_ subject: String, library: MusicLibrary) {
        self.subject = subject
        songs = library.visibleSongsVersion
        albums = library.visibleAlbumsRevision
        exclusions = library.deviceLocalExclusionRevision
        catalog = library.catalogHost?.revisions.songs
    }
}

/// 一页的内容整份从曲库目录读(流派详情页的歌与专辑、电视上收到的歌),读在主线程外:没读到之前页面放占位,读到了就
/// 一直摆着,目录变了读到新的再换上。视图 body 里只取 `value(for:)`,不同步读目录(PM-D1J4W9、PM-NTWKF2)。
///
/// 视图这样接:`let key = page.taskKey(CatalogPageKey(id, library: library))`,`.task(id: key) { await page.load(key, …) }`。
@MainActor
@Observable
final class CatalogPageContent<Value> {
    /// `value` 是按哪个键读的;nil:还没读到。
    private(set) var loadedKey: CatalogPageKey?
    private var value: Value?
    /// 正在读(或已经有一份、正攒着等下一次读)的那个键,见 `taskKey`。
    private var reading: CatalogPageKey?
    @ObservationIgnored private var pace: CatalogResortPace?
    @ObservationIgnored private var runs = 0
    @ObservationIgnored private let retryDelay: (Int, Duration) -> Duration

    init(
        retryDelay: @escaping (Int, Duration) -> Duration = { LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: $0, lastCost: $1) }
    ) {
        self.retryDelay = retryDelay
    }
}

extension CatalogPageContent {
    /// 读到的内容。nil:还没读到(页面放占位,不说「没有」);读到的空才是真的没有。
    func value(for subject: String) -> Value? { loadedKey?.subject == subject ? value : nil }

    /// `.task(id:)` 用的键。正在读的时候目录又变过的不换键,读完再按最新的补一次:每变一次就取消重来的话,扫描期间
    /// 大流派总也读不完,第一次打开一直转圈。没读出来、隔一会儿再读的那一段不算正在读,目录一变就马上重来。
    func taskKey(_ latest: CatalogPageKey) -> CatalogPageKey {
        guard let reading, reading.subject == latest.subject else { return latest }
        return reading
    }

    /// 读到为止;页面走了(任务取消)就停,回来时接着读。已经是这一版的不再读。`latest`:真正开始读的那一刻的键。
    func load(_ key: CatalogPageKey, latest: () -> CatalogPageKey, read: () async -> Value?) async {
        guard loadedKey != key else { return }
        runs &+= 1
        let run = runs
        defer { stopReading(run) }
        if loadedKey?.subject == key.subject {
            // 已经有一份,只是目录又变了:攒一攒再读(扫描时一秒能写好几次)。
            reading = key
            do { try await Task.sleep(for: pace?.wait() ?? CatalogResortPace.minimum) } catch { return }
        }
        let started = CatalogRetry.cpuTime()
        var readKey = key
        let answer = await CatalogRetry.untilAnswered(delay: retryDelay) { () -> Value? in
            if run == runs { reading = key }
            readKey = latest()
            let answer = await read()
            if answer == nil { stopReading(run) }
            return answer
        }
        guard let answer else { return }
        pace = CatalogResortPace(cost: CatalogRetry.cpuTime() - started)
        value = answer
        loadedKey = readKey
    }

    /// 上一次(页面走了、取消了的)收尾时不动后来那一次的键。
    private func stopReading(_ run: Int) {
        if run == runs, reading != nil { reading = nil }
    }
}
