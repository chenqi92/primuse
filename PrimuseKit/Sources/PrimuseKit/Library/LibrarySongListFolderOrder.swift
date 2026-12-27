import Foundation

/// 歌曲页「目录」版式里一个文件夹的歌,在曲库目录上排(6c 单元 4 U9b)。歌曲模型不在内存里时用,与模型在内存里时
/// 页面给的逐首相同:
/// - 曲目顺序(`listOrder` 为 nil):文件夹索引里的先后(`LibraryFolderIndex.songIDs(in:scope:)`),行号换成 id。
/// - 跟着列表排序:内存里是整页列表(`SongListSnapshotBuilder` 排好的)里属于这个文件夹的那些
///   (`LibraryFolderIndex.orderedSongIDs(in:scope:orderedBy:)`),也就是同一个比较器只对这个文件夹的歌排出的先后
///   (比较器是全序:最后按 id)。这里把同一批歌交给同一个比较器(`SongListSnapshot.sortedSongs(_:order:sortValues:)`,
///   排序值由页面给,与它的内存排序同一份),每首歌在比较器读到的列上与内存里相同:
///   - 标题、文件名、播放次数、来源、已下载只读 id、标题、路径、所在源:按文件夹列取(`folderOrderRecords`,
///     建索引时排一个目录用的同一条查询),不物化整首歌;
///   - 其余排序要整首歌:`songLimit` 首以内按行号分段物化;超过时不物化,让目录排好行号再挑(`orderedByCatalog`)。
/// - 目录读失败时抛出(调用方当「答不了」,不当成空文件夹);`isCancelled` 为真时抛 `CancellationError`。
///
/// 边界同 `LibraryFolderCatalogSongOrder`:标题或路径含 NUL 的歌,列里存的是替换过的串,按文件夹列排的顺序比的是它。
public enum LibrarySongListFolderOrder {
    /// 每段取多少行。与物化上限相同:一段一个读事务。
    static let chunkSize = LibraryScale.maxMaterializedRows

    public static func ordered(
        in nodeID: LibraryFolderNodeID,
        scope: LibraryFolderSongScope,
        index: LibraryFolderIndex,
        listOrder: LibrarySongSortOrder?,
        sortValues: SongListSortValues = .empty,
        catalog: LibraryCatalog,
        songLimit: Int = LibraryScale.maxMaterializedRows,
        readPlayCounts: (([String]) throws -> [String: Int])? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> LibraryFolderCatalogSongOrder.Ordered? {
        let rowids = try self.rowids(in: nodeID, scope: scope, index: index, catalog: catalog, isCancelled: isCancelled)
        guard let listOrder else {
            let mapped = try catalog.existingSongIDsAndRowids(rowids: rowids, isCancelled: isCancelled)
            return LibraryFolderCatalogSongOrder.Ordered(ids: mapped.ids, rowids: mapped.rowids)
        }
        if listOrder.criterion == .playCount, let readPlayCounts {
            let ordered = try catalog.songRowList(
                readPlayCounts: readPlayCounts, ascending: listOrder.isAscending, scope: .everything,
                folderRows: rowids, isCancelled: isCancelled
            ).rowids
            return try withIDs(ordered, catalog: catalog, isCancelled: isCancelled)
        }
        if rowids.count > songLimit {
            return try orderedPastLimit(
                rowids,
                sourceID: nodeID.sourceID,
                order: listOrder,
                sortValues: sortValues,
                catalog: catalog,
                isCancelled: isCancelled
            )
        }
        let entries: [(rowid: Int32, song: Song)]
        if readsFolderColumnsOnly(listOrder) {
            entries = try folderColumnSongs(rowids, sourceID: nodeID.sourceID, catalog: catalog, isCancelled: isCancelled)
        } else {
            entries = try wholeSongs(rowids, catalog: catalog, isCancelled: isCancelled)
        }
        if isCancelled() { throw CancellationError() }
        let rowidByID = Dictionary(entries.map { ($0.song.id, $0.rowid) }, uniquingKeysWith: { first, _ in first })
        let sorted = SongListSnapshot.sortedSongs(entries.map(\.song), order: listOrder, sortValues: sortValues)
        var ids: [String] = []
        var orderedRowids = ContiguousArray<Int32>()
        ids.reserveCapacity(sorted.count)
        orderedRowids.reserveCapacity(sorted.count)
        for song in sorted {
            guard let rowid = rowidByID[song.id] else { continue }
            ids.append(song.id)
            orderedRowids.append(rowid)
        }
        return LibraryFolderCatalogSongOrder.Ordered(ids: ids, rowids: orderedRowids)
    }

    private static func orderedPastLimit(
        _ rowids: [Int32],
        sourceID: String,
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues,
        catalog: LibraryCatalog,
        isCancelled: () -> Bool
    ) throws -> LibraryFolderCatalogSongOrder.Ordered {
        switch order.criterion {
        case .downloaded where !sortValues.downloadedSongIDs.isEmpty:
            let mapped = try catalog.existingSongIDsAndRowids(rowids: rowids, isCancelled: isCancelled)
            let downloaded = sortValues.downloadedSongIDs
            let ascending = order.isAscending
            let frozenIDs = mapped.ids
            let sortedIndices = try LibraryFolderCatalogTrackOrder.mergeSortedIndices(
                Array(frozenIDs.indices),
                isCancelled: isCancelled
            ) { lhs, rhs in
                let leftID = frozenIDs[lhs]
                let rightID = frozenIDs[rhs]
                let leftHas = downloaded.contains(leftID)
                let rightHas = downloaded.contains(rightID)
                if leftHas != rightHas {
                    return ascending ? !leftHas : leftHas
                }
                return ascending ? leftID < rightID : rightID < leftID
            }
            return reindexed(mapped, by: sortedIndices)
        case .playCount where !sortValues.playCountsBySongID.isEmpty:
            let mapped = try catalog.existingSongIDsAndRowids(rowids: rowids, isCancelled: isCancelled)
            let counts = sortValues.playCountsBySongID
            let ascending = order.isAscending
            let frozenIDs = mapped.ids
            let sortedIndices = try LibraryFolderCatalogTrackOrder.mergeSortedIndices(
                Array(frozenIDs.indices),
                isCancelled: isCancelled
            ) { lhs, rhs in
                let leftID = frozenIDs[lhs]
                let rightID = frozenIDs[rhs]
                let leftCount = counts[leftID, default: 0]
                let rightCount = counts[rightID, default: 0]
                if leftCount != rightCount {
                    return ascending ? leftCount < rightCount : leftCount > rightCount
                }
                return ascending ? leftID < rightID : rightID < leftID
            }
            return reindexed(mapped, by: sortedIndices)
        case .fileName where sortValues.fileNameIndexesBySourceID[sourceID] != nil:
            let recordsByRowid = try catalog.folderOrderRecords(rowids: rowids, isCancelled: isCancelled)
            let syncIndex = sortValues.fileNameIndexesBySourceID[sourceID] ?? [:]
            var displayByIDPath: [String: [String: String]] = [:]
            if !syncIndex.isEmpty {
                for entry in syncIndex.values where !entry.isDirectory {
                    guard let name = entry.displayName, !name.isEmpty else { continue }
                    for id in entry.songIDs {
                        displayByIDPath[id, default: [:]][entry.path] = name
                    }
                }
            }
            struct FileEntry: Sendable {
                let rowid: Int32
                let id: String
                let name: String
            }
            var entries: [FileEntry] = []
            entries.reserveCapacity(recordsByRowid.count)
            for rowid in rowids {
                guard let record = recordsByRowid[rowid] else { continue }
                let resolved = displayByIDPath[record.id]?[record.filePath] ?? record.title
                entries.append(FileEntry(rowid: rowid, id: record.id, name: resolved))
            }
            let frozenEntries = entries
            let ascending = order.isAscending
            let sortedIndices = try LibraryFolderCatalogTrackOrder.mergeSortedIndices(
                Array(frozenEntries.indices),
                isCancelled: isCancelled
            ) { lhs, rhs in
                let left = frozenEntries[lhs]
                let right = frozenEntries[rhs]
                if left.name != right.name {
                    let cmp = left.name.localizedStandardCompare(right.name)
                    if cmp != .orderedSame {
                        return cmp == (ascending ? .orderedAscending : .orderedDescending)
                    }
                }
                return ascending ? left.id < right.id : right.id < left.id
            }
            var ids: [String] = []
            var orderedRowids = ContiguousArray<Int32>()
            ids.reserveCapacity(sortedIndices.count)
            orderedRowids.reserveCapacity(sortedIndices.count)
            for idx in sortedIndices {
                ids.append(frozenEntries[idx].id)
                orderedRowids.append(frozenEntries[idx].rowid)
            }
            return .init(ids: ids, rowids: orderedRowids)
        default:
            return try orderedByCatalog(
                rowids, sourceID: sourceID, order: order, catalog: catalog, isCancelled: isCancelled
            )
        }
    }

    private static func reindexed(
        _ mapped: (ids: [String], rowids: ContiguousArray<Int32>),
        by sortedIndices: [Int]
    ) -> LibraryFolderCatalogSongOrder.Ordered {
        var ids: [String] = []
        var orderedRowids = ContiguousArray<Int32>()
        ids.reserveCapacity(sortedIndices.count)
        orderedRowids.reserveCapacity(sortedIndices.count)
        for idx in sortedIndices {
            ids.append(mapped.ids[idx])
            orderedRowids.append(mapped.rowids[idx])
        }
        return .init(ids: ids, rowids: orderedRowids)
    }

    /// 文件夹里的歌多到不能整首物化时:让目录按同一套比较器把这个源排成行号(每行 4 字节),挑出属于这个文件夹的。
    /// 比较器是全序(最后按 id),整个源排好再挑,与只排这个文件夹的先后相同(`LibraryCatalogSortParityTests`)。
    static func orderedByCatalog(
        _ rowids: [Int32], sourceID: String, order: LibrarySongSortOrder, catalog: LibraryCatalog, isCancelled: () -> Bool
    ) throws -> LibraryFolderCatalogSongOrder.Ordered {
        var wanted = RowidBits(maximum: Int(rowids.max() ?? 0))
        for rowid in rowids { wanted.insert(rowid) }
        if isCancelled() { throw CancellationError() }
        var ordered = ContiguousArray<Int32>()
        ordered.reserveCapacity(rowids.count)
        for rowid in try catalog.songRowList(order: order, scope: .source(sourceID)).rowids where wanted.contains(rowid) {
            ordered.append(rowid)
        }
        return try withIDs(ordered, catalog: catalog, isCancelled: isCancelled)
    }

    /// 排好的行号配上 id;两步之间删掉的行跳过。
    private static func withIDs(
        _ ordered: ContiguousArray<Int32>, catalog: LibraryCatalog, isCancelled: () -> Bool
    ) throws -> LibraryFolderCatalogSongOrder.Ordered {
        let mapped = try catalog.existingSongIDsAndRowids(rowids: ordered, isCancelled: isCancelled)
        return .init(ids: mapped.ids, rowids: mapped.rowids)
    }

    /// 比较器只读到 id、标题、路径、所在源的排序(见 `SongListSnapshotBuilder.isOrderedBefore` 与 `fileNameKeys`;
    /// 播放次数、已下载按 id 查页面给的排序值,来源按所在源查源名)。
    static func readsFolderColumnsOnly(_ order: LibrarySongSortOrder) -> Bool {
        switch order.criterion {
        case .title, .fileName, .playCount, .source, .downloaded:
            return true
        case .artist, .album, .genre, .dateAdded, .sourceDate, .format, .duration, .serverPlayCount, .year, .bitRate, .bitDepth:
            return false
        }
    }

    /// 节点(或连同子树)的歌的行号,先后与 `index.songIDs(in:scope:)` 相同。目录版分区直接给行号;
    /// 内存版分区(Apple Music 虚拟集合)存的是 id,按 id 换行号(目录里没有的跳过,同内存里查不到)。
    static func rowids(
        in nodeID: LibraryFolderNodeID,
        scope: LibraryFolderSongScope,
        index: LibraryFolderIndex,
        catalog: LibraryCatalog,
        isCancelled: () -> Bool
    ) throws -> [Int32] {
        if let rowids = index.rowids(in: nodeID, scope: scope) { return Array(rowids) }
        let ids = index.songIDs(in: nodeID, scope: scope)
        var result: [Int32] = []
        result.reserveCapacity(ids.count)
        var start = 0
        while start < ids.count {
            if isCancelled() { throw CancellationError() }
            let end = min(ids.count, start + chunkSize)
            result.append(contentsOf: try catalog.rowids(forIDs: Array(ids[start..<end])).compactMap { $0 })
            start = end
        }
        return result
    }

    /// 只带文件夹列(id、标题、曲号、碟号、路径)与所在源的歌,先后同 `rowids`;两步之间删掉的行跳过。
    private static func folderColumnSongs(
        _ rowids: [Int32], sourceID: String, catalog: LibraryCatalog, isCancelled: () -> Bool
    ) throws -> [(rowid: Int32, song: Song)] {
        var result: [(rowid: Int32, song: Song)] = []
        result.reserveCapacity(rowids.count)
        var start = 0
        while start < rowids.count {
            if isCancelled() { throw CancellationError() }
            let end = min(rowids.count, start + chunkSize)
            let chunk = rowids[start..<end]
            let records = try catalog.folderOrderRecords(rowids: chunk)
            for rowid in chunk {
                guard let record = records[rowid] else { continue }
                result.append((rowid, Song(
                    id: record.id, title: record.title, trackNumber: record.trackNumber, discNumber: record.discNumber,
                    fileFormat: .mp3, filePath: record.filePath, sourceID: sourceID, dateAdded: .distantPast
                )))
            }
            start = end
        }
        return result
    }

    /// 整首歌,先后同 `rowids`,每段至多物化上限那么多。
    private static func wholeSongs(
        _ rowids: [Int32], catalog: LibraryCatalog, isCancelled: () -> Bool
    ) throws -> [(rowid: Int32, song: Song)] {
        var result: [(rowid: Int32, song: Song)] = []
        result.reserveCapacity(rowids.count)
        var start = 0
        while start < rowids.count {
            if isCancelled() { throw CancellationError() }
            let end = min(rowids.count, start + chunkSize)
            let chunk = Array(rowids[start..<end])
            let byRowid = try catalog.songsByRowid(chunk)
            for rowid in chunk {
                if let song = byRowid[rowid] { result.append((rowid, song)) }
            }
            start = end
        }
        return result
    }
}

public extension LibrarySongListFolderOrder {
    /// 歌曲页「目录」版式里一层的子文件夹。文件夹没有艺人、时长这些值,只有名字:跟着列表排序、按标题或文件名
    /// 降序时,同一类(普通文件夹、歌单、「未分类」「其他」……)里的先后整段倒过来;别的情况照索引给的先后
    /// (同一类里按名字正序、数字按数值比)。升序、曲目顺序时一点不动。
    static func childNodes(_ nodes: [LibraryFolderNode], listOrder: LibrarySongSortOrder?) -> [LibraryFolderNode] {
        guard reversesNames(listOrder), nodes.count > 1 else { return nodes }
        var result = nodes
        var start = 0
        while start < result.count {
            let rank = LibraryFolderIndexBuilder.nodeSortRank(result[start].kind)
            var end = start + 1
            while end < result.count, LibraryFolderIndexBuilder.nodeSortRank(result[end].kind) == rank { end += 1 }
            result[start..<end].reverse()
            start = end
        }
        return result
    }

    private static func reversesNames(_ order: LibrarySongSortOrder?) -> Bool {
        guard let order, !order.isAscending else { return false }
        return order.criterion == .title || order.criterion == .fileName
    }

    /// 索引已按种类分段。降序只记录各段的边界,取行时在同一段内反向读,不复制整层节点。
    struct ChildIDs: RandomAccessCollection, Sendable {
        private let ids: [LibraryFolderNodeID]
        private let reversedGroups: [Range<Int>]

        public init(index: LibraryFolderIndex?, parent: LibraryFolderNodeID?, listOrder: LibrarySongSortOrder?) {
            let children: [LibraryFolderNodeID]
            if let parent {
                children = index?.childIDs(of: parent) ?? []
            } else {
                children = index?.sourceNodeIDs ?? []
            }
            ids = children
            guard LibrarySongListFolderOrder.reversesNames(listOrder), children.count > 1 else {
                reversedGroups = []
                return
            }
            var groups: [Range<Int>] = []
            var start = 0
            while start < children.count {
                let rank = LibraryFolderIndexBuilder.nodeSortRank(children[start].kind)
                var lower = start + 1
                var upper = children.count
                while lower < upper {
                    let middle = lower + (upper - lower) / 2
                    if LibraryFolderIndexBuilder.nodeSortRank(children[middle].kind) == rank {
                        lower = middle + 1
                    } else {
                        upper = middle
                    }
                }
                groups.append(start..<lower)
                start = lower
            }
            reversedGroups = groups
        }

        public var startIndex: Int { ids.startIndex }
        public var endIndex: Int { ids.endIndex }
        public subscript(position: Int) -> LibraryFolderNodeID {
            guard let group = reversedGroups.first(where: { $0.contains(position) }) else { return ids[position] }
            return ids[group.upperBound - 1 - (position - group.lowerBound)]
        }
    }
}

/// How the 「目录」 pages (home folders and the folder manager) list a folder's
/// songs: track order by default — disc, track, then the number a file name
/// starts with — or one of the song list's sorts.
public enum HomeFolderSongOrder: Hashable, Sendable {
    case trackOrder
    case originalName(ascending: Bool)
    case sorted(LibrarySongSortOrder)
    case titleLanguageFirst(FolderTitleLanguagePriority, ascending: Bool)

    public var isOriginalName: Bool {
        if case .originalName = self { return true }
        return false
    }

    public func selectingOriginalName() -> HomeFolderSongOrder {
        isOriginalName ? self : .originalName(ascending: true)
    }

    public var titleLanguagePriority: FolderTitleLanguagePriority? {
        guard case .titleLanguageFirst(let priority, _) = self else { return nil }
        return priority
    }

    public var isAscending: Bool {
        if case .originalName(let ascending) = self { return ascending }
        if case .titleLanguageFirst(_, let ascending) = self { return ascending }
        return listOrder?.isAscending ?? true
    }

    public func selectingTitleLanguage(_ priority: FolderTitleLanguagePriority) -> HomeFolderSongOrder {
        titleLanguagePriority == priority ? self : .titleLanguageFirst(priority, ascending: true)
    }

    /// The sorts a folder offers. They read only the song itself; play counts,
    /// download state and source names are not at hand where folders are
    /// listed, and a sort by them would quietly come out as title order.
    public static let criteria: [LibrarySongSortCriterion] = [
        .title, .artist, .album, .genre, .dateAdded, .sourceDate, .format,
    ]

    /// Stored form: empty for track order, otherwise a stable sort identifier.
    public var storageValue: String {
        switch self {
        case .trackOrder: return ""
        case .originalName(let ascending): return ascending ? "originalName" : "originalNameDescending"
        case .sorted(let order): return order.rawValue
        case .titleLanguageFirst(let priority, let ascending):
            return priority.rawValue + (ascending ? "" : "Descending")
        }
    }

    public init(storageValue: String) {
        if storageValue == "originalName" || storageValue == "originalNameDescending" {
            self = .originalName(ascending: storageValue == "originalName")
            return
        }
        for priority in FolderTitleLanguagePriority.allCases {
            if storageValue == priority.rawValue || storageValue == priority.rawValue + "Descending" {
                self = .titleLanguageFirst(priority, ascending: storageValue == priority.rawValue)
                return
            }
        }
        guard let order = LibrarySongSortOrder(rawValue: storageValue),
              Self.criteria.contains(order.criterion) else {
            self = .trackOrder
            return
        }
        self = .sorted(order)
    }

    /// The shared song-list sort, when using one of its criteria.
    public var listOrder: LibrarySongSortOrder? {
        guard case .sorted(let order) = self else { return nil }
        return order
    }

    public var criterion: LibrarySongSortCriterion? { listOrder?.criterion }
    public var sortsFolderNames: Bool { isOriginalName || titleLanguagePriority != nil || criterion == .title }

    /// Picking a criterion starts from its natural direction; picking the
    /// current one again leaves the order as it is.
    public func selecting(_ criterion: LibrarySongSortCriterion?) -> HomeFolderSongOrder {
        guard let criterion else { return .trackOrder }
        if case .sorted(let order) = self, order.criterion == criterion { return self }
        return .sorted(LibrarySongSortOrder.defaultOrder(for: criterion))
    }

    /// Track order reads from the first track and has no direction.
    public func withAscending(_ ascending: Bool) -> HomeFolderSongOrder {
        if isOriginalName { return .originalName(ascending: ascending) }
        if case .titleLanguageFirst(let priority, _) = self {
            return .titleLanguageFirst(priority, ascending: ascending)
        }
        guard case .sorted(let order) = self, order.isAscending != ascending else { return self }
        return .sorted(order.reversed)
    }
}

public enum FolderTitleLanguagePriority: String, CaseIterable, Hashable, Sendable {
    case englishFirst = "titleEnglishFirst"
    case chineseFirst = "titleChineseFirst"

    /// Classify the first non-whitespace character; mixed titles follow their opening script.
    /// Keep language priority fixed when reversing the alphabetical order within each group.
    func group(for title: String) -> Int {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = title.unicodeScalars.first else { return 2 }
        let character = String(first)
        if character.range(of: #"^\p{Latin}$"#, options: .regularExpression) != nil {
            return self == .englishFirst ? 0 : 1
        }
        if character.range(of: #"^\p{Han}$"#, options: .regularExpression) != nil {
            return self == .chineseFirst ? 0 : 1
        }
        return 2
    }
}

public enum HomeFolderSongOrderPreference {
    public static let storageKey = "home.folderSongOrder.v1"

    public static func load(from defaults: UserDefaults = .standard) -> HomeFolderSongOrder {
        HomeFolderSongOrder(storageValue: defaults.string(forKey: storageKey) ?? "")
    }
}
