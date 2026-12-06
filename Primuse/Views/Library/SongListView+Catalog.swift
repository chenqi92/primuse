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
/// 目录读失败时记下那个键,页面退回内存路径(`failedKey`)。
@MainActor
@Observable
final class SongListCatalogList {

    private var current: Entry?
    private(set) var summary: Summary?
    /// 这个键在目录上取失败了;页面对这个键走内存路径。
    private(set) var failedKey: Key?
    /// 换过一份列表就加一。
    private(set) var swapRevision = 0

    @ObservationIgnored private var pending: Entry?
    @ObservationIgnored private var summaryBaseScope: LibrarySongScope?
    @ObservationIgnored private var summaryListScope: LibrarySongScope?
    @ObservationIgnored private var reader: LibraryCatalogReader?
    @ObservationIgnored private weak var host: LibraryCatalogHost?
    @ObservationIgnored private weak var revisions: LibraryCatalogRevisions?
    @ObservationIgnored private var summaryTask: Task<Void, Never>?
    @ObservationIgnored private var rowModels: [String: SongListRowModel] = [:]
    /// 多选进行中时这份列表的歌曲 id(按显示顺序);全选、范围选择、批量操作排序用。
    @ObservationIgnored private(set) var selectionIDs: [String]?
    @ObservationIgnored private var selectionTask: Task<Void, Never>?
    @ObservationIgnored private var wantsSelectionIDs = false
    /// 多选用的 id 取好之后回调(页面拿它修剪已选项)。
    @ObservationIgnored var selectionIDsDidLoad: (@MainActor ([String]) -> Void)?

    init() {}
}

extension SongListCatalogList {
    struct Key: Equatable, Sendable {
        let order: LibrarySongSortOrder
        /// 列表的范围(Mac 选了来源筛选时只是那一个源)。
        let scope: LibrarySongScope
        /// 整页的范围:页头的歌曲数、可播放数、总时长与来源筛选条上的计数按它算。
        let baseScope: LibrarySongScope
        /// 「播放次数」排序用的计数;别的排序为 nil。
        var playCounts: LibrarySongPlayCounts?
        /// 页内查找的词;没在查找时为 nil。
        var find: LibraryFindPolicy.Query?

        /// 列表模型的数据来源。播放次数排序总按页面给的计数排(没给就是都没播过:id 的先后,与内存排序一致),
        /// 不走目录里没人写的 `songStat`。
        var content: LibrarySongListQuery.Content {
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
            pending?.model.deactivate()
            let model = host.songList(key.content, find: key.find, sourceRanking: SongListCatalogPolicy.sourceRanking)
            model.activate()
            pending = Entry(key: key, model: model)
        }
        while let entry = pending, entry.key == key, entry.model.isLoading {
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                return false
            }
        }
        guard let entry = pending, entry.key == key else { return current?.key == key }
        if let error = entry.model.lastError {
            plog("📚 catalog song list failed order=\(key.order.rawValue): \(error)")
            entry.model.deactivate()
            pending = nil
            failedKey = key
            return false
        }
        if summaryBaseScope != key.baseScope || summaryListScope != key.scope {
            await loadSummary(for: key)
            guard let stillPending = pending, stillPending.key == key else { return current?.key == key }
        }
        if let prev = current, prev.model !== entry.model { prev.model.deactivate() }
        current = entry
        pending = nil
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
        summaryTask?.cancel()
        selectionTask?.cancel()
        selectionIDs = nil
        rowModels.removeAll()
        swapRevision &+= 1
    }

    /// 眼前这份列表的歌曲 id(按显示顺序)。只在播放、多选这些动作里取,不进 body。
    func orderedSongIDs() async -> [String]? {
        guard let entry = current, let reader else { return nil }
        let model = entry.model
        var rowids = ContiguousArray<Int32>()
        rowids.reserveCapacity(model.count)
        for index in 0..<model.count {
            if let rowid = model.rowid(at: index) { rowids.append(rowid) }
        }
        do {
            return try await reader.songIDs(rowids: rowids, scope: entry.key.scope)
        } catch {
            plog("📚 catalog song list ids failed: \(error)")
            return nil
        }
    }

    /// 按行号区间解析歌曲 id（不触发中间未加载分页的物化，支持跨页 Shift 区间多选）。
    func orderedSongIDs(in range: ClosedRange<Int>) async -> [String]? {
        guard let entry = current, let reader else { return nil }
        let model = entry.model
        guard model.count > 0 else { return [] }
        let lower = max(0, min(range.lowerBound, model.count - 1))
        let upper = max(lower, min(range.upperBound, model.count - 1))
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
        guard current != nil else { return }
        selectionTask = Task { [weak self] in
            guard let self else { return }
            let ids = await self.orderedSongIDs()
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
                    try catalog.forEachSong(key.baseScope) { _, song in
                        if song.coverArtFileName?.isEmpty == false {
                            cover = song
                            return false
                        }
                        return true
                    }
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

/// Mac 目录列表「已下载」一列什么时候重问:列表换了或物化了新的一页、离线状态变了。
struct CatalogDownloadedColumnProbe: Equatable {
    let needed: Bool
    let rows: UInt64
    let offline: Int
}

#if os(macOS)
private struct MacSongVerticalDockModifier: ViewModifier {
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

struct MacSongNativeLocateRequest: Equatable {
    let requestID: UUID?
    let songID: String
    let rowIndex: Int
}

private struct MacSongHeroCollapseModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel

    func body(content: Content) -> some View {
        content.offset(y: -chromeModel.clampedVerticalOffset)
    }
}

private struct MacSongTableTopInsetModifier: ViewModifier {
    let chromeModel: MacSongScrollChromeModel

    func body(content: Content) -> some View {
        content.padding(.top, max(0, chromeModel.heroHeight - chromeModel.clampedVerticalOffset) + chromeModel.stickyBarHeight)
    }
}

/// Hosts the scrollable hero header, responsive docked toolbar, and native AppKit
/// NSTableView (with cell reuse pool, preparedContentRect pre-preparation, and
/// native pinned NSTableHeaderView + column resize/reorder).
struct MacSongNativeTableSurface<HeroChrome: View, StickyChrome: View, EmptyState: View>: View {
    let config: MacSongNativeTableConfig
    let chromeModel: MacSongScrollChromeModel
    @ViewBuilder let heroChrome: HeroChrome
    @ViewBuilder let stickyChrome: StickyChrome
    @ViewBuilder let emptyState: EmptyState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .topLeading) {
                Group {
                    if config.rowCount == 0 {
                        ScrollView(.vertical) {
                            emptyState
                                .frame(width: max(0, width), alignment: .center)
                                .padding(.bottom, 112)
                        }
                        .onAppear {
                            if chromeModel.clampedVerticalOffset != 0 {
                                chromeModel.clampedVerticalOffset = 0
                            }
                        }
                    } else {
                        MacSongNativeTableView(config: config, reduceMotion: reduceMotion)
                    }
                }
                .modifier(MacSongTableTopInsetModifier(chromeModel: chromeModel))

                heroChrome
                    .frame(width: max(0, width), alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        guard abs(chromeModel.heroHeight - height) > 0.5 else { return }
                        chromeModel.heroHeight = height
                    }
                    .overlay { MacSongStickyWheelForwarder(chromeModel: chromeModel) }
                    .modifier(MacSongHeroCollapseModifier(chromeModel: chromeModel))

                stickyChrome
                    .frame(width: max(0, width), alignment: .leading)
                    .background(PMColor.bg)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        guard abs(chromeModel.stickyBarHeight - height) > 0.5 else { return }
                        chromeModel.stickyBarHeight = height
                    }
                    .overlay { MacSongStickyWheelForwarder(chromeModel: chromeModel) }
                    .modifier(MacSongVerticalDockModifier(chromeModel: chromeModel))
            }
            .clipped()
        }
    }
}

@MainActor
struct MacSongNativeTableConfig {
    let rowCount: Int
    let rowRevision: Int
    let loadedGeneration: UInt64
    let visualRevision: Int
    let isCompact: Bool
    let rowHeight: CGFloat
    let showsRowNumbers: Bool
    let ordinalWidth: CGFloat
    let showsHeader: Bool
    let columns: [MacSongsColumn]
    let columnWidths: [MacSongsColumn: CGFloat]
    let sortOrder: LibrarySongSortOrder?
    let currentSongID: String?
    let locatedSongID: String?
    let selectionIsActive: Bool
    let selectionRevision: UInt64
    let locale: Locale
    let playCountsBySongID: [String: Int]
    let isSongDownloaded: @MainActor (String) -> Bool
    let sourceLookup: [String: (name: String, color: NSColor)]
    let resetKey: String
    let locateRequest: MacSongNativeLocateRequest?
    let chromeModel: MacSongScrollChromeModel
    let tableLayout: MacSongTableLayout
    let library: MusicLibrary
    let sourceManager: SourceManager
    let selection: SongSelectionModel
    let songAt: @MainActor (Int) -> Song?
    let cachedSongAt: @MainActor (Int) -> Song?
    let orderedSongIDs: @MainActor () -> [String]
    let resolveAllSongIDs: @MainActor (@escaping @MainActor ([String]) -> Void) -> Void
    let resolveRangeSongIDs: @MainActor (ClosedRange<Int>, @escaping @MainActor ([String]) -> Void) -> Void
    let onPrefetchRange: @MainActor (Range<Int>) -> Void
    let onPlay: @MainActor (Song) -> Void
    let onSort: @MainActor (LibrarySongSortCriterion) -> Void
    var enablesMetadataLinks: Bool = false
    var onOpenArtist: (@MainActor (Song) -> Void)? = nil
    var onOpenAlbum: (@MainActor (Song) -> Void)? = nil
    let buildContextMenu: @MainActor (Song) -> NSMenu
    let onScrollInteractionChanged: @MainActor (Bool) -> Void
    let onLocateRevealed: @MainActor (String, UUID?) -> Void
}

@MainActor
final class MacSongNativeScrollView: NSScrollView {
    weak var chromeModel: MacSongScrollChromeModel?

    var topRestingOriginY: CGFloat {
        let headerHeight = (documentView as? NSTableView)?.headerView?.frame.height ?? 0
        return -(headerHeight + contentInsets.top)
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.5 {
            (documentView as? MacSongNativeTableNSView)?.clearHoverForScroll()
        }
        if let chromeModel, chromeModel.heroHeight > 0.5,
           abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
           event.scrollingDeltaY != 0 {
            let deltaY = event.hasPreciseScrollingDeltas
                ? event.scrollingDeltaY
                : event.scrollingDeltaY * 12
            let currentCollapse = chromeModel.clampedVerticalOffset
            let maxCollapse = chromeModel.heroHeight
            let atTop = contentView.bounds.minY <= topRestingOriginY + 0.5

            if deltaY < 0, currentCollapse < maxCollapse - 0.5 {
                let next = min(maxCollapse, currentCollapse - deltaY)
                applyHeroCollapse(next, on: chromeModel)
                if next < maxCollapse - 0.5 { return }
            } else if deltaY > 0, atTop, currentCollapse > 0.5 {
                let next = max(0, currentCollapse - deltaY)
                applyHeroCollapse(next, on: chromeModel)
                if next > 0.5 { return }
            }
        }
        super.scrollWheel(with: event)
    }

    private func applyHeroCollapse(_ value: CGFloat, on model: MacSongScrollChromeModel) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            model.clampedVerticalOffset = value
        }
    }
}

@MainActor
final class MacSongNativeTableNSView: NSTableView {
    var onPreparedRange: (@MainActor (Range<Int>) -> Void)?
    var onBuildMenuForRow: (@MainActor (Int) -> NSMenu?)?
    var onClickRow: (@MainActor (Int, NSEvent.ModifierFlags, Int) -> Void)?
    var onKeyNavigateRow: (@MainActor (_ previousRow: Int?, _ nextRow: Int, _ modifiers: NSEvent.ModifierFlags) -> Void)?
    var onKeyActivateRow: (@MainActor (_ row: Int, _ isSpace: Bool) -> Void)?
    var isSelectionActive: (@MainActor () -> Bool)?
    var onSelectAllRows: (@MainActor () -> Void)?
    var onCancelSelection: (@MainActor () -> Void)?
    var onHoverRowChanged: (@MainActor (Int?) -> Void)?
    var isLiveScrolling = false {
        didSet {
            if isLiveScrolling { clearHoverForScroll() }
        }
    }

    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hoveredRow: Int?
    var focusedRow: Int?

    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(selectAll(_:)) {
            return numberOfRows > 0
        }
        return super.validateUserInterfaceItem(item)
    }

    override func selectAll(_ sender: Any?) {
        guard numberOfRows > 0 else { return }
        onSelectAllRows?()
    }

    override func cancelOperation(_ sender: Any?) {
        onCancelSelection?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
           event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a",
           numberOfRows > 0 {
            onSelectAllRows?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func clearHoverForScroll() {
        guard hoveredRow != nil else { return }
        hoveredRow = nil
        onHoverRowChanged?(nil)
    }

    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        let nsRange = rows(in: rect)
        if nsRange.location != NSNotFound, nsRange.length > 0 {
            onPreparedRange?(nsRange.location..<(nsRange.location + nsRange.length))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !isLiveScrolling else { return }
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        let next = row >= 0 ? row : nil
        if next != hoveredRow {
            hoveredRow = next
            onHoverRowChanged?(next)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if hoveredRow != nil {
            hoveredRow = nil
            onHoverRowChanged?(nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let contextMenu = self.menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            }
            return
        }
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let clicked = self.row(at: point)
        guard clicked >= 0 else {
            super.mouseDown(with: event)
            return
        }
        focusedRow = clicked
        onClickRow?(clicked, event.modifierFlags, event.clickCount)
    }

    private func revealRowEnsuringUnobscured(_ row: Int) {
        scrollRowToVisible(row)
        guard let sv = enclosingScrollView else { return }
        let rowRect = rect(ofRow: row)
        let headerHeight = headerView?.frame.height ?? 0
        let clipBounds = sv.contentView.bounds
        let visibleTop = clipBounds.minY + headerHeight + sv.contentInsets.top
        let visibleBottom = clipBounds.maxY - sv.contentInsets.bottom
        var nextY: CGFloat?
        if rowRect.minY < visibleTop {
            nextY = rowRect.minY - headerHeight - sv.contentInsets.top
        } else if visibleBottom > visibleTop, rowRect.maxY > visibleBottom {
            nextY = rowRect.maxY + sv.contentInsets.bottom - clipBounds.height
        }
        if let nextY {
            let minOriginY = -(headerHeight + sv.contentInsets.top)
            sv.contentView.setBoundsOrigin(NSPoint(x: clipBounds.minX, y: max(minOriginY, nextY)))
            sv.reflectScrolledClipView(sv.contentView)
        }
    }

    override func keyDown(with event: NSEvent) {
        let count = numberOfRows
        guard count > 0 else { super.keyDown(with: event); return }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            onSelectAllRows?()
            return
        }
        switch event.keyCode {
        case 125: // Down arrow
            let previous = focusedRow
            let next = min(count - 1, (previous ?? -1) + 1)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 126: // Up arrow
            let previous = focusedRow
            let next = max(0, (previous ?? 1) - 1)
            focusedRow = next
            revealRowEnsuringUnobscured(next)
            onKeyNavigateRow?(previous, next, event.modifierFlags)
        case 53: // Escape
            onCancelSelection?()
        case 49: // Space
            if let focusedRow, (0..<count).contains(focusedRow) {
                onKeyActivateRow?(focusedRow, true)
            }
        case 36, 76: // Return / Enter
            if let focusedRow, (0..<count).contains(focusedRow) {
                onKeyActivateRow?(focusedRow, false)
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let clicked = self.row(at: point)
        guard clicked >= 0 else { return nil }
        return onBuildMenuForRow?(clicked)
    }
}
#endif
