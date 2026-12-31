import Foundation
import PrimuseKit

/// 分页走查这一轮的布局:按 id 排好的库、各库的条目数,以及最近读过的精简清单块(至多两块)。
/// 只活在这个连接器实例上;换了线路(新实例)重建一份。自动刷新的探针不碰它,免得换掉正在走的偏移轴。
struct AudiobookshelfCatalogLayout: Sendable {
    let libraries: [AudiobookshelfLibrary]
    var itemCounts: [Int]
    let revision: String
    var uncheckedUnreadIDs: Set<String> = []
    private var blocks: [AudiobookshelfCatalogBlockKey: [AudiobookshelfCatalogItem]] = [:]
    private var blockOrder: [AudiobookshelfCatalogBlockKey] = []

    init(libraries: [AudiobookshelfLibrary], itemCounts: [Int], revision: String) {
        self.libraries = libraries
        self.itemCounts = itemCounts
        self.revision = revision
    }

    func block(_ key: AudiobookshelfCatalogBlockKey) -> [AudiobookshelfCatalogItem]? { blocks[key] }

    mutating func forgetAllBlocks() {
        blocks.removeAll()
        blockOrder.removeAll()
    }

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

/// 偏移与入库均按「书 / 播客节目」计算：扫描阶段不展开单集，本地只维护每本书一条代表行。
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

    /// 预计扫描总条数即各库的书籍与播客节目总数，不再请求数万级的单集音频总数。
    func expectedSongCatalogCount() async throws -> Int? {
        guard let layout = try? await currentCatalogLayout() else { return nil }
        return AudiobookshelfCatalogPaging.totalItems(layout.itemCounts)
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
            // 原书追加音轨不会改变库的条目数和最新入库项，不能沿用上一轮的清单与已展开详情。
            layout.forgetAllBlocks()
            recentItems.removeAll()
            progressReader = AudiobookshelfProgressReader()
            layout.uncheckedUnreadIDs = Set(unreadBooks.books.map(\.id))
        }
        let widest = min(pageSize, catalogPaging.listBlockSize)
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
            if offset == 0 && !libraryMoved { unreadBooks.replace(with: []) }
            return PagedSongCatalogPage(songs: [], itemIDs: [], nextOffset: nil, withholdsRemovals: libraryMoved)
        }
        let libraryIndex = placed.position.libraryIndex
        let library = layout.libraries[libraryIndex]
        let remaining = max(0, layout.itemCounts[libraryIndex] - placed.position.localOffset)
        guard !placed.rows.isEmpty, remaining > 0 else {
            throw PagedSongCatalogError.snapshotChangedDuringPagination
        }
        let take = AudiobookshelfCatalogPaging.bookPageItemCount(
            availableCount: min(placed.rows.count, remaining),
            isFirstPage: offset == 0,
            maximumItems: min(remaining, widest)
        )
        let window = placed.rows.prefix(take)
        var seen = Set<String>()
        let chosen = window.filter { seen.insert($0.id).inserted }
        if chosen.count != window.count { libraryMoved = true }
        var songs: [ConnectorScannedSong] = []
        songs.reserveCapacity(chosen.count)
        let previous = unreadBooks.books
        var unread = previous
        for row in chosen {
            layout.uncheckedUnreadIDs.remove(row.id)
            let signature = row.catalogSignature(in: library)
            let known = unread.firstIndex { $0.id == row.id }
            if let skipped = row.unreadBook(signature: signature, previous: known.map { unread[$0] }) {
                if let known {
                    unread[known] = skipped
                } else if unread.count < AudiobookshelfUnreadBooks.maximumCount {
                    unread.append(skipped)
                } else {
                    // 记不下所有跳过的书时，这轮没有足够证据剪枝。
                    libraryMoved = true
                }
                continue
            }
            if let known { unread.remove(at: known) }
            songs.append(contentsOf: scannedSongs(for: row, in: library, signature: signature))
        }
        let nextOffset = AudiobookshelfCatalogPaging.nextOffset(
            after: offset, itemCount: window.count, totalItems: AudiobookshelfCatalogPaging.totalItems(layout.itemCounts)
        )
        if nextOffset == nil && !libraryMoved {
            unread.removeAll { layout.uncheckedUnreadIDs.contains($0.id) }
        }
        catalogLayout = layout
        if unread != previous { unreadBooks.replace(with: unread) }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog("📚 abs book page lib=\(library.id.prefix(8)) start=\(placed.position.localOffset) items=\(chosen.count) entries=\(songs.count) moved=\(libraryMoved) next=\(nextOffset.map(String.init) ?? "end") ms=\(elapsed)")
        return PagedSongCatalogPage(
            songs: songs,
            itemIDs: window.map(\.id),
            nextOffset: nextOffset,
            withholdsRemovals: libraryMoved
        )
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
