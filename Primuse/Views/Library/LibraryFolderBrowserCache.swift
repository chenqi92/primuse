import Foundation
import Observation
import PrimuseKit
import SwiftUI

/// 歌曲页「目录」版式的文件夹索引与每个文件夹的歌。原来在 SongListView.swift 里;6c 单元 4 U9b 给它加了曲库目录那条路,
/// 移到这里(原有部分逐行不变,只是方法挪进扩展、去掉 `private`)。
///
/// 歌曲模型不在内存里、曲库目录可读时,页面交来目录的读法(`setCatalog`):每个文件夹的歌在主线程外排
/// (曲目顺序,或跟着列表排序 —— `LibrarySongListFolderOrder`),页面列出的那些行按页从目录物化(`LibraryListModel`),
/// 不再在视图里逐行同步读目录,也不要内存里的整页快照。没交时(模型在内存里)一切照原来。
@MainActor
@Observable
final class LibraryFolderBrowserCache {
    @ObservationIgnored private var indexReference: LibraryFolderIndex?
    /// 索引里标成「其他」的文件夹里的歌:歌曲列表里没有它们,照内存里的列表排时接在后面,不让那个文件夹点开是空的。
    // crash-pattern: allow song-id-collection-property 标成「其他」的文件夹里的歌,没有这种文件夹时是空的
    @ObservationIgnored private var folderOnlySongIDs: Set<String> = []
    @ObservationIgnored private var orderedQueries: [OrderedQueryKey: [String]] = [:]
    private(set) var hasIndex = false
    private(set) var revision = 0
    /// false = 曲目顺序(默认): 一个文件夹通常就是一张专辑, 按碟号/曲号读;
    /// true = 跟随歌曲列表当前的排序。
    var followsListSort = false
    /// 目录版式当前使用的排序。放在共享缓存上, 深层文件夹页在根 `SongListView` 离开窗口后切换排序或升降序也能立即生效。
    var sortOrder: SongListView.SongSortOrder
    @ObservationIgnored var onSortSelectionChanged: ((SongListView.SongSortOrder, Bool) -> Void)?

    /// 目录的读法与页面的排序;nil 时照内存的做法。
    @ObservationIgnored private(set) var catalog: CatalogContext?
    /// 目录排好了一份(或换了读法)就加一:读文件夹的歌的界面跟着重画。
    private(set) var catalogRevision = 0
    @ObservationIgnored private var catalogAnswers: [CatalogSlot: CatalogAnswer] = [:]
    /// 最近用过的在后面,超过 `catalogSlotLimit` 时从前面丢。
    @ObservationIgnored private var catalogSlotOrder: [CatalogSlot] = []
    /// 每个位置最后一次被读到(或排好存下)时的 `catalogRevision`。页面最后一次重画时还在读的(开着的页面在用)不挤掉:
    /// 推入的页面比上限多时,挤掉的那一页一重画又排回来、再挤掉下一页,没完没了。
    @ObservationIgnored private var catalogSlotReadRevision: [CatalogSlot: Int] = [:]
    /// 页面最后一次读文件夹的歌时的 `catalogRevision`。
    @ObservationIgnored private var catalogPageReadRevision = 0
    /// 「播放全部」在排的那一次;连点只播最后一次。
    @ObservationIgnored private var playAllTask: Task<Void, Never>?
    @ObservationIgnored private var catalogTasks: [CatalogKey: Task<Void, Never>] = [:]
    /// 每个位置正在排(或攒着等排)的那一次。
    @ObservationIgnored private var catalogSorting: [CatalogSlot: CatalogKey] = [:]
    /// 整个文件夹按曲目顺序的 id(同原来按目录建的索引直接读出的),按键记一份,不在每次重画时再读。
    /// 跟着列表排序时排好之前也先给它(成员相同)。
    @ObservationIgnored private var catalogTrackActionIDs: [CatalogKey: [String]] = [:]
    @ObservationIgnored private var catalogRowModels: [String: SongListRowModel] = [:]

    init(
        sortOrder: SongListView.SongSortOrder = SongListView.SongSortOrder(
            libraryOrder: LibrarySongSortOrderPreference.load()
        ),
        followsListSort: Bool = false
    ) {
        self.sortOrder = sortOrder
        self.followsListSort = followsListSort
    }
}

extension LibraryFolderBrowserCache {
    enum QueryScope: Hashable {
        case visible
        case action
    }

    private struct OrderedQueryKey: Hashable {
        let folderRevision: Int
        let rowOrderRevision: Int
        let nodeID: LibraryFolderNodeID
        let scope: QueryScope
        let followsListSort: Bool
    }

    var index: LibraryFolderIndex? {
        _ = revision
        return indexReference
    }

    func publish(_ index: LibraryFolderIndex, folderOnlySongIDs: Set<String> = []) {
        indexReference = index
        self.folderOnlySongIDs = folderOnlySongIDs
        orderedQueries.removeAll(keepingCapacity: true)
        if !hasIndex { hasIndex = true }
        revision &+= 1
        // 目录那条路:索引换了(扫描、删歌、改名、换源),各文件夹按新索引重排;排好之前照旧给上一份。
        catalogTrackActionIDs.removeAll()
    }

    func node(withID id: LibraryFolderNodeID) -> LibraryFolderNode? {
        index?.node(withID: id)
    }

    func childIDs(of parent: LibraryFolderNodeID?) -> LibrarySongListFolderOrder.ChildIDs {
        .init(index: index, parent: parent, listOrder: followsListSort ? sortOrder.libraryOrder : nil)
    }

    func rootIDs(sourceID: String?) -> LibrarySongListFolderOrder.ChildIDs {
        guard let sourceID else { return childIDs(of: nil) }
        guard let source = index?.sourceNode(for: sourceID) else {
            return .init(index: nil, parent: nil, listOrder: nil)
        }
        return childIDs(of: source.id)
    }

    func setFollowsListSort(_ follows: Bool, persist: Bool = true) {
        let changed = followsListSort != follows
        if changed {
            followsListSort = follows
        }
        if persist {
            UserDefaults.standard.set(follows, forKey: LibraryFolderSongOrderPreference.followsListSortKey)
        }
        if !Self.catalogServes(followsListSort: follows, order: sortOrder.libraryOrder) {
            if catalog != nil { setCatalog(nil) }
        } else if catalog != nil, changed {
            catalogRevision &+= 1
        }
        if changed {
            onSortSelectionChanged?(sortOrder, follows)
        }
    }

    func setSortOrder(_ newOrder: SongListView.SongSortOrder, persist: Bool = true) {
        let changed = sortOrder != newOrder
        if changed {
            sortOrder = newOrder
        }
        if persist {
            LibrarySongSortOrderPreference.save(newOrder.libraryOrder)
        }
        if !Self.catalogServes(followsListSort: followsListSort, order: newOrder.libraryOrder) {
            if catalog != nil { setCatalog(nil) }
        } else if let current = catalog, current.listOrder != newOrder.libraryOrder {
            setCatalog(CatalogContext(
                host: current.host,
                listOrder: newOrder.libraryOrder,
                sortValues: current.sortValues,
                sortRevision: current.sortRevision
            ))
        }
        if changed {
            onSortSelectionChanged?(newOrder, followsListSort)
        }
    }

    func orderedSongIDs(
        in nodeID: LibraryFolderNodeID,
        scope: QueryScope,
        listCache: SongListCache
    ) -> [String] {
        if let catalog { return catalogSongIDs(in: nodeID, scope: scope, context: catalog) }
        let rowOrderRevision = listCache.rowOrderRevision
        let key = OrderedQueryKey(
            folderRevision: revision,
            rowOrderRevision: rowOrderRevision,
            nodeID: nodeID,
            scope: scope,
            followsListSort: followsListSort
        )
        if let cached = orderedQueries[key] { return cached }
        guard let index else { return [] }
        let folderOnly = folderOnlySongIDs

        if !followsListSort {
            let ordered = LibraryFolderBrowsePolicy.trackOrderedSongIDs(
                in: nodeID,
                scope: scope == .visible ? .direct : .descendants,
                index: index,
                isVisible: listCache.isEmpty ? { _ in true } : { listCache.contains(songID: $0) || folderOnly.contains($0) }
            )
            orderedQueries[key] = ordered
            return ordered
        }

        var ordered: [String]
        switch scope {
        case .visible:
            ordered = LibraryFolderBrowsePolicy.visibleSongIDs(
                in: nodeID,
                index: index,
                orderedBy: listCache.orderedSongIDs
            )
        case .action:
            ordered = LibraryFolderBrowsePolicy.actionSongIDs(
                in: nodeID,
                index: index,
                orderedBy: listCache.orderedSongIDs
            )
        }
        if !folderOnly.isEmpty {
            ordered += LibraryFolderBrowsePolicy.trackOrderedSongIDs(
                in: nodeID, scope: scope == .visible ? .direct : .descendants, index: index,
                isVisible: { folderOnly.contains($0) && !listCache.contains(songID: $0) }
            )
        }
        orderedQueries[key] = ordered
        return ordered
    }
}

// MARK: - The catalog path (6c unit 4 U9b)

extension LibraryFolderBrowserCache {
    /// 目录的读法与页面此刻的排序。
    struct CatalogContext {
        let host: LibraryCatalogHost
        /// 页面列表的排序(跟着列表排序时用)。
        let listOrder: LibrarySongSortOrder
        /// 页面内存排序用的那份排序值(iOS 是空的;Mac 带本机播放次数、源名、文件名索引)。
        let sortValues: SongListSortValues
        /// 排序值的修订号(`SongListSortValuesVersion`);排序值变了它就变。
        let sortRevision: UUID?
    }

    /// 一个文件夹的一份答案是照什么排的。
    struct CatalogKey: Hashable {
        let folderRevision: Int
        let nodeID: LibraryFolderNodeID
        let scope: QueryScope
        /// nil = 曲目顺序。
        let listOrder: LibrarySongSortOrder?
        let sortRevision: UUID?
        /// 跟着列表排序时:这个源在目录里的令牌(这个源的行增删、内容改了就变,改到排序的列要重排)。曲目顺序只随索引变。
        let sourceToken: UInt64?

        /// 同一个位置、同一种排法;索引、目录内容可能又更新过。
        func sortsLike(_ other: CatalogKey) -> Bool {
            nodeID == other.nodeID && scope == other.scope && listOrder == other.listOrder && sortRevision == other.sortRevision
        }
    }

    /// 页面上一个位置(哪个文件夹、它自己的歌还是整棵子树)。
    struct CatalogSlot: Hashable {
        let nodeID: LibraryFolderNodeID
        let scope: QueryScope
    }

    struct CatalogAnswer {
        let key: CatalogKey
        let ids: [String]
        /// 文件夹自己的歌:按页物化的行(行号与 `ids` 一一对应)。整棵子树那一份不画行,为 nil。
        let rows: LibraryListModel<LibrarySongListQuery>?
        /// 目录内容再变时隔多久重排一次。
        let pace: CatalogResortPace
    }

    /// 同时留着几个文件夹的答案(推入的几层页面、Mac 眼前那一层,各自的歌与整棵子树)。开着的页面还在读的不算在内
    /// (`catalogSlotReadRevision`),页面更多时暂时多留几份。测试里改小。
    static var catalogSlotLimit = 12

    /// 要整首歌才能排的顺序在目录上一次至多排多少首,超过就占用模型照内存排(测试里改小)。
    static var catalogSongLimit = LibraryScale.maxMaterializedRows

    /// 整个文件夹(连同子文件夹)按眼前排法的先后,给「播放全部」。跟着列表排序而目录在排时,点下去才排这一份、等它排好:
    /// 页面重画时不为每一层页面各排一份整棵子树(源的根就是这个源的全部歌),那会占着读连接,眼前这层换了排序迟迟换不上。
    /// 排不出时(要整首歌而太大、读失败、排法又变了)照 `orderedSongIDs` 给的那一份;不在目录那条路上时照原来。
    func orderedActionSongIDs(in nodeID: LibraryFolderNodeID, listCache: SongListCache) async -> [String] {
        if let context = catalog, let index = indexReference {
            let slot = CatalogSlot(nodeID: nodeID, scope: .action)
            let key = catalogKey(for: slot, context: context)
            if key.listOrder != nil, catalogAnswers[slot]?.key != key {
                scheduleCatalogAnswer(key, index: index, context: context, replacing: catalogAnswers[slot]?.key)
                await catalogTasks[key]?.value
            }
        }
        return orderedSongIDs(in: nodeID, scope: .action, listCache: listCache)
    }

    /// 「播放全部」:按眼前的排法取整个文件夹的先后再播(`orderedActionSongIDs`)。
    func playAll(in nodeID: LibraryFolderNodeID, listCache: SongListCache, library: MusicLibrary, player: AudioPlayerService) {
        playAllTask?.cancel()
        playAllTask = Task { [weak self] in
            guard let ids = await self?.orderedActionSongIDs(in: nodeID, listCache: listCache), !Task.isCancelled,
                  let first = ids.lazy.compactMap({ library.unobservedVisibleSong(id: $0) }).first else { return }
            SiriMediaInteractionDonor.donate(song: first)
            await player.play(queueIDs: ids)
        }
    }

    /// 这个位置有没有照眼前这种排法排好的答案(排好之前给的是上一份或曲目顺序的那份)。
    func hasCatalogAnswer(in nodeID: LibraryFolderNodeID, scope: QueryScope) -> Bool {
        _ = catalogRevision
        guard let catalog else { return false }
        let slot = CatalogSlot(nodeID: nodeID, scope: scope)
        let key = catalogKey(for: slot, context: catalog)
        return (scope == .action && key.listOrder == nil) || catalogAnswers[slot]?.key == key
    }

    /// 跟着列表排序时目录排不出、仍要占用模型的排序:Mac 的「已下载」要页面在整库数组上探测出的已下载集合
    /// (`downloadedSongIDs`)。iOS 的内存排序不带排序值(全是空的),「已下载」在目录上一样排得出。
    static func catalogServes(followsListSort: Bool, order: LibrarySongSortOrder) -> Bool {
        #if os(macOS)
        return !followsListSort || order.criterion != .downloaded
        #else
        return true
        #endif
    }

    /// 页面在模型在不在、目录可不可读、排序、排序值变了时交来;nil = 照内存的做法。
    func setCatalog(_ context: CatalogContext?) {
        catalog = context
        if context == nil {
            for task in catalogTasks.values { task.cancel() }
            catalogTasks.removeAll()
            catalogSorting.removeAll()
            catalogTrackActionIDs.removeAll()
            for answer in catalogAnswers.values { answer.rows?.deactivate() }
            catalogAnswers.removeAll()
            catalogSlotOrder.removeAll()
            catalogSlotReadRevision.removeAll()
            catalogRowModels.removeAll()
        }
        catalogRevision &+= 1
    }

    /// 整个文件夹(连同子文件夹)有哪些歌,给只看成员的地方:多选时文件夹行的勾选与计数、文件夹行长按的「全选」
    /// 「专辑元数据」(那张表自己按专辑、碟号、曲号排)。目录那条路上给曲目顺序的那份(成员与跟着排序的相同),
    /// 不为每一行文件夹在后台排一遍;不在目录那条路上时照原来(`orderedSongIDs(in:scope: .action)`)。
    func memberSongIDs(in nodeID: LibraryFolderNodeID, listCache: SongListCache) -> [String] {
        _ = catalogRevision
        guard catalog != nil, let index = indexReference else {
            return orderedSongIDs(in: nodeID, scope: .action, listCache: listCache)
        }
        return trackActionIDs(in: nodeID, index: index)
    }

    /// 文件夹的歌此刻从目录排(页面交了目录的读法)。
    var servesFromCatalog: Bool {
        _ = catalogRevision
        return catalog != nil
    }

    /// 目录那条路上这个文件夹自己的歌还没有第一份答案(页面先转圈,不画成空文件夹)。
    func isCatalogPending(_ nodeID: LibraryFolderNodeID) -> Bool {
        _ = catalogRevision
        guard catalog != nil else { return false }
        return catalogAnswers[CatalogSlot(nodeID: nodeID, scope: .visible)] == nil
    }

    func catalogRows(in nodeID: LibraryFolderNodeID) -> LibraryListModel<LibrarySongListQuery>? {
        _ = catalogRevision
        return catalogAnswers[CatalogSlot(nodeID: nodeID, scope: .visible)]?.rows
    }

    func prefetchLocation(in nodeID: LibraryFolderNodeID, songID: String) {
        guard let answer = catalogAnswers[CatalogSlot(nodeID: nodeID, scope: .visible)],
              let position = answer.ids.firstIndex(of: songID) else { return }
        answer.rows?.prefetch(visibleRange: position..<(position + 1))
    }

    /// 内容变了（目录重新物化出不同的值）才换一个新的行模型。
    func catalogRowModel(in nodeID: LibraryFolderNodeID, at position: Int, id: String) -> SongListRowModel? {
        guard let song = catalogRows(in: nodeID)?.item(at: position), song.id == id else { return nil }
        if let model = catalogRowModels[id], model.song == song { return model }
        let model = SongListRowModel(song: song)
        if catalogRowModels.count >= 600 { catalogRowModels.removeAll(keepingCapacity: true) }
        catalogRowModels[id] = model
        return model
    }

    func prefetch(in nodeID: LibraryFolderNodeID, visibleRange: Range<Int>) {
        catalogAnswers[CatalogSlot(nodeID: nodeID, scope: .visible)]?.rows?.prefetch(visibleRange: visibleRange)
    }

    private func catalogSongIDs(in nodeID: LibraryFolderNodeID, scope: QueryScope, context: CatalogContext) -> [String] {
        _ = catalogRevision
        guard let index = indexReference else { return [] }
        let slot = CatalogSlot(nodeID: nodeID, scope: scope)
        let key = catalogKey(for: slot, context: context)
        if scope == .action, key.listOrder == nil { return trackActionIDs(in: nodeID, index: index) }
        catalogPageReadRevision = catalogRevision
        touch(slot)
        let current = catalogAnswers[slot]
        if current?.key == key, let current {
            cancelOtherTasks(for: slot, keeping: key)
            return current.ids
        }
        scheduleCatalogAnswer(key, index: index, context: context, replacing: current?.key)
        // 排好之前:同一个位置的上一份照旧给(换排序、索引、目录内容时不闪空);第一次打开时文件夹自己的歌先空着(页面转圈),
        // 整个文件夹那一份先给曲目顺序的 id(成员相同:全选、修剪多选用的是成员)。
        if let current { return current.ids }
        return scope == .action ? trackActionIDs(in: nodeID, index: index) : []
    }

    /// 整个文件夹按曲目顺序:就是索引里的先后,同原来按目录建的索引那样读出 id(播放全部、全选、修剪多选、批量操作)。
    /// 按索引的修订号与节点记一份,不在每次重画时再读。
    private func trackActionIDs(in nodeID: LibraryFolderNodeID, index: LibraryFolderIndex) -> [String] {
        let trackKey = CatalogKey(folderRevision: revision, nodeID: nodeID, scope: .action, listOrder: nil,
                                  sortRevision: nil, sourceToken: nil)
        if let cached = catalogTrackActionIDs[trackKey] { return cached }
        let ids = index.songIDs(in: nodeID, scope: .descendants)
        catalogTrackActionIDs[trackKey] = ids
        return ids
    }

    private func catalogKey(for slot: CatalogSlot, context: CatalogContext) -> CatalogKey {
        let listOrder = followsListSort ? context.listOrder : nil
        return CatalogKey(
            folderRevision: revision,
            nodeID: slot.nodeID,
            scope: slot.scope,
            listOrder: listOrder,
            sortRevision: listOrder == nil ? nil : context.sortRevision,
            sourceToken: listOrder == nil ? nil : context.host.revisions.token(forSourceID: slot.nodeID.sourceID)
        )
    }

    private func touch(_ slot: CatalogSlot) {
        catalogSlotReadRevision[slot] = catalogRevision
        if catalogSlotOrder.last == slot { return }
        let trimsUnanswered = catalogSlotOrder.count > 64
        catalogSlotOrder.removeAll { $0 == slot || (trimsUnanswered && catalogAnswers[$0] == nil) }
        catalogSlotOrder.append(slot)
        if trimsUnanswered {
            catalogSlotReadRevision = catalogSlotReadRevision.filter { catalogSlotOrder.contains($0.key) }
        }
    }

    /// 在主线程外排这个文件夹(`LibrarySongListFolderOrder`);自己的歌另外建按页物化的行。排好换上、旧的那份放掉。
    /// 同一个位置只是目录内容变了(扫描、补全一秒能写好几次):先攒一攒再排(`CatalogResortPace`);排出来与眼前相同就只换键。
    private func scheduleCatalogAnswer(
        _ key: CatalogKey, index: LibraryFolderIndex, context: CatalogContext, replacing previous: CatalogKey?
    ) {
        guard catalogTasks[key] == nil else { return }
        let slot = CatalogSlot(nodeID: key.nodeID, scope: key.scope)
        // 正在排的那一次排出来还能用就让它排完,换上之后再按最新的补一次。目录每变一次就取消重来的话,扫描期间
        // 大文件夹总也排不完:第一次打开一直转圈,后面的一直在白排。
        if let running = catalogSorting[slot], catalogTasks[running] != nil, isUsable(running, for: key) { return }
        cancelOtherTasks(for: slot, keeping: key)
        let resorts = previous.map { $0.folderRevision == key.folderRevision && $0.sortsLike(key) } ?? false
        let lastPace = key.scope == .visible ? catalogAnswers[slot]?.pace : nil
        let wait: Duration? = resorts ? (lastPace?.wait() ?? CatalogResortPace.minimum) : nil
        let sortValues = context.sortValues
        let counts = key.listOrder?.criterion == .playCount ? LibrarySongPlayCounts(history: .shared) : nil
        let host = context.host
        let songLimit = Self.catalogSongLimit
        catalogSorting[slot] = key
        catalogTasks[key] = Task { @MainActor [weak self] in
            if let wait {
                do { try await Task.sleep(for: wait) } catch { return }
            }
            guard let key = self?.latestKey(for: key) else { return }
            defer { self?.finishSorting(key) }
            let started = CatalogRetry.cpuTime()
            let folderScope: LibraryFolderSongScope = key.scope == .visible ? .direct : .descendants
            // 没读出来时隔一会儿再读(「答不了」不当成空文件夹,也不记住这次失败);换了排法或索引时这一次被取消。
            let read = await CatalogRetry.untilAnswered { () -> LibraryFolderCatalogSongOrder.Ordered?? in
                guard self != nil else { return .some(nil) }
                do {
                    let ordered = try await host.reader.readCancellable { catalog, cancellation in
                        try LibrarySongListFolderOrder.ordered(
                            in: key.nodeID, scope: folderScope, index: index, listOrder: key.listOrder,
                            sortValues: sortValues, catalog: catalog, songLimit: songLimit,
                            readPlayCounts: counts.map { snapshot in
                                { ids in try snapshot.read?(ids) ?? snapshot.counts }
                            },
                            isCancelled: { cancellation.isCancelled }
                        )
                    }
                    return .some(ordered)
                } catch {
                    if !(error is CancellationError) { plog("⚠️ Songs page folder order from the catalog failed: \(error)") }
                    return nil
                }
            }
            guard let self, !Task.isCancelled else { return }
            guard let answer = read ?? nil else {
                // 照这份索引排不出来;排的时候索引、目录又变过的话,页面重画时照新的再排。
                if let context = self.catalog, self.catalogKey(for: slot, context: context) != key { self.catalogRevision &+= 1 }
                return
            }
            let pace = CatalogResortPace(cost: CatalogRetry.cpuTime() - started)
            guard let liveContext = self.catalog, self.isUsable(key, for: self.catalogKey(for: slot, context: liveContext)) else {
                self.catalogTasks[key] = nil
                return
            }
            if let current = self.catalogAnswers[slot], current.ids == answer.ids {
                // 与眼前的相同(同样的歌、同样的先后,行号也就相同):只换键,行照旧。
                self.catalogTasks[key] = nil
                self.store(CatalogAnswer(key: key, ids: current.ids, rows: current.rows, pace: pace), in: slot, keepingRows: true)
                return
            }
            var rows: LibraryListModel<LibrarySongListQuery>?
            if key.scope == .visible {
                let list = LibraryListModel(
                    query: LibrarySongListQuery(.rows(LibraryRowList(rowids: answer.rowids, revision: 0))),
                    reader: host.reader, revisions: host.revisions, pageSize: 100, prefetchDistance: 100
                )
                await list.reload()
                guard !Task.isCancelled else { return }
                list.activate(initialReload: false)
                rows = list
            }
            self.catalogTasks[key] = nil
            guard let finalContext = self.catalog, self.isUsable(key, for: self.catalogKey(for: slot, context: finalContext)) else {
                rows?.deactivate()
                return
            }
            self.store(CatalogAnswer(key: key, ids: answer.ids, rows: rows, pace: pace), in: slot, keepingRows: false)
        }
    }

    /// 照 `sorted` 排出来的给不给得了现在要的 `wanted`:只是目录内容又变过的先用上(页面重画时再补);还什么都没有时,
    /// 照上一份索引排的也先用上。整棵子树那份只给「播放全部」等动作,要的就是最新的,不将就。
    private func isUsable(_ sorted: CatalogKey, for wanted: CatalogKey) -> Bool {
        if sorted == wanted { return true }
        guard wanted.scope == .visible, sorted.sortsLike(wanted) else { return false }
        return sorted.folderRevision == wanted.folderRevision
            || catalogAnswers[CatalogSlot(nodeID: wanted.nodeID, scope: wanted.scope)] == nil
    }

    /// 攒着等的这一会儿目录又变过:按此刻的键排,免得排好马上又要再排一次。
    private func latestKey(for key: CatalogKey) -> CatalogKey {
        guard key.scope == .visible, let context = catalog, let task = catalogTasks[key] else { return key }
        let slot = CatalogSlot(nodeID: key.nodeID, scope: key.scope)
        let live = catalogKey(for: slot, context: context)
        guard live != key, live.sortsLike(key), live.folderRevision == key.folderRevision, catalogTasks[live] == nil else { return key }
        catalogTasks[key] = nil
        catalogTasks[live] = task
        catalogSorting[slot] = live
        return live
    }

    private func finishSorting(_ key: CatalogKey) {
        let slot = CatalogSlot(nodeID: key.nodeID, scope: key.scope)
        if catalogSorting[slot] == key { catalogSorting[slot] = nil }
    }

    private func cancelOtherTasks(for slot: CatalogSlot, keeping key: CatalogKey?) {
        for (other, task) in catalogTasks where other.nodeID == slot.nodeID && other.scope == slot.scope && other != key {
            task.cancel()
            catalogTasks[other] = nil
        }
    }

    private func store(_ answer: CatalogAnswer, in slot: CatalogSlot, keepingRows: Bool) {
        if !keepingRows, let old = catalogAnswers[slot]?.rows, old !== answer.rows { old.deactivate() }
        catalogAnswers[slot] = answer
        touch(slot)
        // 自己的歌留最近的几份;整棵子树那份(只在跟着列表排序时、点「播放全部」等动作时排,源的根就是这个源的全部 id)
        // 留四份。只在同一种里丢;页面最后一次重画时还在读的不丢(开着的页面在用,丢了一重画又排回来),
        // 上限因此可以暂时超出,超出的只有开着的页面那么多。
        let limit = slot.scope == .visible ? Self.catalogSlotLimit : Self.catalogSlotLimit / 3
        while catalogSlotOrder.filter({ $0.scope == slot.scope && catalogAnswers[$0] != nil }).count > limit,
              let evicted = catalogSlotOrder.first(where: {
                  $0.scope == slot.scope && catalogAnswers[$0] != nil
                      && (catalogSlotReadRevision[$0] ?? .min) < catalogPageReadRevision
              }) {
            catalogSlotOrder.removeAll { $0 == evicted }
            catalogSlotReadRevision[evicted] = nil
            catalogAnswers.removeValue(forKey: evicted)?.rows?.deactivate()
        }
        catalogRevision &+= 1
    }
}

/// 文件夹详情页工具栏里的排序子菜单。只持有稳定的 `folderCache` 引用, 不跨工具栏传闭包 `Binding`,
/// 也不依赖已离开窗口的根 `SongListView` 刷新。
struct LibraryFolderSortSubmenu: View {
    let folderCache: LibraryFolderBrowserCache

    var body: some View {
        Menu {
            Section {
                Picker("sort_by", selection: criterionBinding) {
                    Text("sort_track_order")
                        .tag(LibrarySongSortCriterion?.none)
                    ForEach(LibrarySongSortCriterion.menuCases, id: \.self) { criterion in
                        Text(verbatim: criterion.label)
                            .tag(Optional(criterion))
                    }
                }
                .pickerStyle(.inline)
            }

            if folderCache.followsListSort {
                Section {
                    Picker("smart_sort_direction", selection: ascendingBinding) {
                        Label("smart_sort_ascending", systemImage: "arrow.up")
                            .tag(true)
                        Label("smart_sort_descending", systemImage: "arrow.down")
                            .tag(false)
                    }
                    .pickerStyle(.inline)
                }
            }
        } label: {
            Label("sort_by", systemImage: "arrow.up.arrow.down")
        }
    }

    private var criterionBinding: Binding<LibrarySongSortCriterion?> {
        Binding(
            get: { folderCache.followsListSort ? folderCache.sortOrder.criterion : nil },
            set: { newCriterion in
                guard let newCriterion else {
                    folderCache.setFollowsListSort(false)
                    return
                }
                folderCache.setFollowsListSort(true)
                guard newCriterion != folderCache.sortOrder.criterion else { return }
                folderCache.setSortOrder(folderCache.sortOrder.selecting(newCriterion))
            }
        )
    }

    private var ascendingBinding: Binding<Bool> {
        Binding(
            get: { folderCache.sortOrder.isAscending },
            set: { newValue in
                guard newValue != folderCache.sortOrder.isAscending else { return }
                folderCache.setSortOrder(folderCache.sortOrder.selecting(folderCache.sortOrder.criterion))
            }
        )
    }
}
