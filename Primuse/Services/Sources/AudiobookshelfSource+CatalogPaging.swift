import Foundation
import PrimuseKit

/// 分页走查这一轮的布局:按 id 排好的库、各库的条目数,以及最近读过的精简清单块(至多两块)。
/// 只活在这个连接器实例上;换了线路(新实例)重建一份。自动刷新的探针不碰它,免得换掉正在走的偏移轴。
struct AudiobookshelfCatalogLayout: Sendable {
    let libraries: [AudiobookshelfLibrary]
    var itemCounts: [Int]
    let revision: String
    /// 连着很多页一本都读不出来就停下(见 `AudiobookshelfUnreadRun`)。
    var unreadRun = AudiobookshelfUnreadRun()
    private var blocks: [AudiobookshelfCatalogBlockKey: [AudiobookshelfCatalogItem]] = [:]
    private var blockOrder: [AudiobookshelfCatalogBlockKey] = []

    init(libraries: [AudiobookshelfLibrary], itemCounts: [Int], revision: String) {
        self.libraries = libraries
        self.itemCounts = itemCounts
        self.revision = revision
    }

    func block(_ key: AudiobookshelfCatalogBlockKey) -> [AudiobookshelfCatalogItem]? { blocks[key] }

    mutating func remember(_ rows: [AudiobookshelfCatalogItem], for key: AudiobookshelfCatalogBlockKey) {
        blocks[key] = rows
        blockOrder.removeAll { $0 == key }
        blockOrder.append(key)
        while blockOrder.count > 2 { blocks[blockOrder.removeFirst()] = nil }
    }

    /// 这个库在服务端变了:按旧条目数记下的块都作废。
    mutating func forgetBlocks(ofLibrary libraryID: String) {
        for key in blockOrder where key.libraryID == libraryID { blocks[key] = nil }
        blockOrder.removeAll { $0.libraryID == libraryID }
    }
}

struct AudiobookshelfCatalogBlockKey: Hashable, Sendable {
    let libraryID: String
    let index: Int
}

/// 偏移按书和节目数计算，页宽按文件数、集数和服务端的批量读取能力限制。
extension AudiobookshelfSource: ResumablePagedSongCatalogConnector {
    func verificationItemIDs(from path: String, pageSize: Int) async throws -> [String] {
        try await connect()
        let layout = try await currentCatalogLayout()
        guard let first = layout.itemCounts.firstIndex(where: { $0 > 0 }) else { return [] }
        let block = try await client.libraryItemBlock(libraryID: layout.libraries[first].id, blockIndex: 0, blockSize: 1)
        guard block.total == layout.itemCounts[first] else { throw PagedSongCatalogError.snapshotChangedDuringPagination }
        return block.rows.map(\.id)
    }

    func stableSongCatalogRevision() async throws -> String? {
        try await connect()
        return try await rebuildCatalogLayout().revision
    }

    func preferredSongCatalogPageSize() async throws -> Int {
        AudiobookshelfCatalogPaging.maximumItemsPerPage
    }

    /// 各库 `/stats` 的音频数之和;任何一个库拿不到就是 nil(开放计数)。不往外抛:走查拿它只是为了显示进度。
    func expectedSongCatalogCount() async throws -> Int? {
        guard let layout = try? await currentCatalogLayout() else { return nil }
        if let cached = catalogTrackTotal, cached.revision == layout.revision { return cached.total }
        let counts = try await libraryValues(layout.libraries) { [client] library in
            await client.libraryAudioTrackCount(libraryID: library.id)
        }
        let total = AudiobookshelfCatalogPaging.expectedSongCount(audioTrackCounts: counts)
        catalogTrackTotal = (layout.revision, total)
        return total
    }

    func songCatalogPage(from path: String, offset: Int) async throws -> PagedSongCatalogPage {
        try await songCatalogPage(from: path, offset: offset, pageSize: AudiobookshelfCatalogPaging.maximumItemsPerPage)
    }

    func songCatalogPage(from path: String, offset: Int, pageSize: Int) async throws -> PagedSongCatalogPage {
        guard offset >= 0, pageSize > 0 else { throw PagedSongCatalogError.snapshotChangedDuringPagination }
        try Task.checkCancellation()
        try await connect()
        let started = ContinuousClock.now
        var layout = try await currentCatalogLayout()
        if offset == 0 {
            progressReader = AudiobookshelfProgressReader()
            unreadBooks.replace(with: [])
        }
        let widest = min(pageSize, await client.catalogExpansionPageLimit)
        // 库的条目数与布局对不上(服务端正在入库或删书):更新布局再定一次位,这一页记成「这一轮不删」。
        // 不抛「目录变了」:服务端连续入库时每页都会对不上,连续几次换修订没存下一页,走查就会把暂存作废从头来。
        var libraryMoved = false
        var placed: (position: AudiobookshelfCatalogPaging.Position, rows: [AudiobookshelfCatalogItem])?
        for attempt in 0..<2 {
            guard let position = AudiobookshelfCatalogPaging.position(of: offset, libraryItemCounts: layout.itemCounts) else { break }
            let fetched = try await catalogRows(from: position, maximumItems: widest, layout: &layout)
            if fetched.countChanged {
                libraryMoved = true
                let moved = AudiobookshelfCatalogPaging.position(of: offset, libraryItemCounts: layout.itemCounts)
                if attempt == 0, moved != position { continue }
            }
            placed = (position, fetched.rows)
            break
        }
        catalogLayout = layout
        guard let placed else {
            return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil, withholdsRemovals: libraryMoved)
        }
        let libraryIndex = placed.position.libraryIndex
        let library = layout.libraries[libraryIndex]
        let remaining = max(0, layout.itemCounts[libraryIndex] - placed.position.localOffset)
        guard !placed.rows.isEmpty, remaining > 0 else {
            // 布局说这里还有条目,服务端却列不出来(刚删掉):回到循环顶重定布局,保留已暂存的页。
            throw PagedSongCatalogError.snapshotChangedDuringPagination
        }
        let take = AudiobookshelfCatalogPaging.expansionCount(
            rows: placed.rows[...],
            isFirstPage: offset == 0,
            songTarget: catalogPaging.pageSongTarget,
            maximumItems: min(remaining, widest)
        )
        // 偏移和暂存校验都按服务端的原始行数算。只对本页要展开的条目去重，避免把下一页的书提前读进来。
        let window = placed.rows.prefix(take)
        var seen = Set<String>()
        let chosen = window.filter { seen.insert($0.id).inserted }
        if chosen.count != window.count { libraryMoved = true }
        let expansion = try await client.expandedCatalogItems(for: chosen)
        try catalogLayout?.unreadRun.note(expansion)
        noteUnread(expansion, among: chosen)
        var songs: [ConnectorScannedSong] = []
        for row in chosen {
            guard let item = row.needsExpandedFetch ? expansion.items[row.id] : row else { continue }
            if let count = row.reportedSongCount, item.reportedSongCount != count {
                libraryMoved = true
            }
            songs.append(contentsOf: scannedSongs(for: item, in: library, signature: row.catalogSignature(in: library)))
        }
        let nextOffset = AudiobookshelfCatalogPaging.nextOffset(
            after: offset, itemCount: window.count, totalItems: AudiobookshelfCatalogPaging.totalItems(layout.itemCounts)
        )
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("📚 abs page lib=\(library.id.prefix(8)) start=\(placed.position.localOffset) items=\(chosen.count) songs=\(songs.count) unread=\(expansion.missingCount) moved=\(libraryMoved) next=\(nextOffset.map(String.init) ?? "end") ms=\(elapsed)")
        return PagedSongCatalogPage(
            songs: songs,
            itemIDs: window.map(\.id),
            nextOffset: nextOffset,
            withholdsRemovals: libraryMoved || expansion.missingCount > 0
        )
    }

    /// 服务端给不出来的书:记下来,扫描完告诉用户是哪几本。日志只写条目 id 的开头和错误种类。
    private func noteUnread(_ expansion: AudiobookshelfExpansion, among rows: [AudiobookshelfCatalogItem]) {
        guard !expansion.unreadIDs.isEmpty else { return }
        let unread = Set(expansion.unreadIDs)
        let books = rows.filter { unread.contains($0.id) }
            .map { AudiobookshelfUnreadBooks.Book(id: $0.id, title: $0.title) }
        unreadBooks.add(books)
        let items = books.prefix(8).map { String($0.id.prefix(8)) }.joined(separator: ",")
        plog("⚠️ abs skipped \(books.count) unreadable item(s) reason=\(expansion.unreadReason) items=\(items)")
    }

    // MARK: - Layout

    /// 并发探测各书库，按原顺序拼接偏移轴，网络返回顺序不改变续扫位置。
    private func libraryValues<T: Sendable>(
        _ libraries: [AudiobookshelfLibrary], fetch: @escaping @Sendable (AudiobookshelfLibrary) async throws -> T
    ) async throws -> [T] {
        try await withThrowingTaskGroup(of: (Int, T).self) { group in
            var pending = libraries.enumerated().makeIterator()
            for _ in 0..<3 {
                guard let (i, lib) = pending.next() else { break }
                group.addTask { (i, try await fetch(lib)) }
            }
            var results: [(Int, T)] = []
            for try await result in group {
                try Task.checkCancellation()
                results.append(result)
                if let (i, lib) = pending.next() { group.addTask { (i, try await fetch(lib)) } }
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func currentCatalogLayout() async throws -> AudiobookshelfCatalogLayout {
        if let catalogLayout { return catalogLayout }
        return try await rebuildCatalogLayout()
    }

    /// 每个库一个请求:条目数与最新入库的那一条。修订号只看这一层(播客新下载的单集不改它)。
    private func rebuildCatalogLayout() async throws -> AudiobookshelfCatalogLayout {
        let libraries = try await scannedLibraries().sorted { $0.id < $1.id }
        let markers = try await libraryValues(libraries) { [client] library in
            let probe = try await client.libraryProbe(libraryID: library.id)
            // 不报总数的老版本没法按偏移续扫:退回整库走查。
            guard let total = probe.total, total >= 0 else { throw PagedSongCatalogError.unavailable }
            return AudiobookshelfCatalogPaging.LibraryMarker(
                id: library.id, itemCount: total, newestItemID: probe.newestItemID, newestAddedAt: probe.newestAddedAt
            )
        }
        let layout = AudiobookshelfCatalogLayout(
            libraries: libraries,
            itemCounts: markers.map(\.itemCount),
            revision: AudiobookshelfCatalogPaging.revision(markers)
        )
        if catalogLayout?.revision != layout.revision {
            let summary = markers.map { "\($0.id.prefix(8))=\($0.itemCount)" }.joined(separator: " ")
            plog("📚 abs catalogue layout: \(summary.isEmpty ? "no libraries" : summary)")
        }
        catalogLayout = layout
        observedLibraries = libraries.map(\.descriptor)
        return layout
    }

    /// 从 `position` 起这个库里的精简行,至多 `maximumItems` 条(至多跨进下一块)。块响应报的总数与布局不同时
    /// 改掉布局里的数、丢掉这个库的旧块,`countChanged` 为真;行照样按服务端此刻的样子给出。
    private func catalogRows(
        from position: AudiobookshelfCatalogPaging.Position,
        maximumItems: Int,
        layout: inout AudiobookshelfCatalogLayout
    ) async throws -> (rows: [AudiobookshelfCatalogItem], countChanged: Bool) {
        let library = layout.libraries[position.libraryIndex]
        let blockSize = catalogPaging.listBlockSize
        var blockIndex = AudiobookshelfCatalogPaging.blockIndex(forLocalOffset: position.localOffset, blockSize: blockSize)
        var skip = position.localOffset - blockIndex * blockSize
        var rows: [AudiobookshelfCatalogItem] = []
        var countChanged = false
        while rows.count < maximumItems {
            let key = AudiobookshelfCatalogBlockKey(libraryID: library.id, index: blockIndex)
            let blockRows: [AudiobookshelfCatalogItem]
            if let cached = layout.block(key) {
                blockRows = cached
            } else {
                let block = try await client.libraryItemBlock(libraryID: library.id, blockIndex: blockIndex, blockSize: blockSize)
                guard let total = block.total, total >= 0 else { throw PagedSongCatalogError.unavailable }
                if total != layout.itemCounts[position.libraryIndex] {
                    plog("↻ abs library \(library.id.prefix(8)): \(layout.itemCounts[position.libraryIndex]) → \(total) item(s) during the walk")
                    layout.itemCounts[position.libraryIndex] = total
                    layout.forgetBlocks(ofLibrary: library.id)
                    countChanged = true
                }
                layout.remember(block.rows, for: key)
                blockRows = block.rows
            }
            rows += blockRows.dropFirst(skip).prefix(maximumItems - rows.count)
            skip = 0
            blockIndex += 1
            guard blockRows.count >= blockSize,
                  blockIndex * blockSize < layout.itemCounts[position.libraryIndex] else { break }
        }
        return (Array(rows.prefix(maximumItems)), countChanged)
    }
}
