import Foundation

/// Audiobookshelf 整库走查的分页规则:偏移按「条目」(一本书、一个播客节目)数,不按歌数。
///
/// 各库按 id 排序首尾相接成一条偏移轴(服务端的显示顺序会被用户调整,不能拿来续扫);库内按入库时间
/// (`sort=addedAt`,服务端排的是条目的 `createdAt`,升序)排,新加的条目落在库尾,不挪动已走过的偏移,
/// 播客新下载的单集也不改条目的顺序。一条可能展开成几千首(播客的每一集、书的每个文件各是一首),所以
/// 页宽按精简清单里报的单集数 / 文件数累加来截,而不是固定条目数。
public enum AudiobookshelfCatalogPaging {
    /// 删除一章会让目录重新归并同书剩余章节。按书连续提交，避免每批都重算整个书架。
    /// 分组键只决定顺序；真正允许移除的仍是走查确认过的完整歌曲 ID。
    public struct LegacyRemovalOrder: Sendable {
        private var rows: [(group: Int, rowid: Int32)] = []

        public init() {}

        public var count: Int { rows.count }

        public mutating func append(rowid: Int32, replacementID: String) {
            rows.append((replacementID.hashValue, rowid))
        }

        public mutating func sortByBook() throws {
            try rows.sort { lhs, rhs in
                try Task.checkCancellation()
                return lhs.group == rhs.group ? lhs.rowid < rhs.rowid : lhs.group < rhs.group
            }
        }

        /// 一批放得下的书不拆开。单本超过上限时也要分段前进。
        public func batch(startingAt start: Int, limit: Int) -> [Int32] {
            guard rows.indices.contains(start), limit > 0 else { return [] }
            var end = start + min(limit, rows.count - start)
            if end < rows.count, rows[end - 1].group == rows[end].group,
               rows[start].group != rows[end].group {
                while rows[end - 1].group == rows[end].group { end -= 1 }
            }
            return rows[start..<end].map(\.rowid)
        }
    }

    public struct Configuration: Sendable, Equatable {
        /// 一页大约走多少首:按精简清单报的单集数 / 文件数逐条累加,够了就停。单独一条超过它时一页一条。
        public var pageSongTarget: Int
        /// 精简清单一次取多少条。服务端的偏移是 `page × limit`,块号按这个算。
        public var listBlockSize: Int

        public static let standard = Configuration(pageSongTarget: 2_000, listBlockSize: 500)

        public init(pageSongTarget: Int, listBlockSize: Int) {
            self.pageSongTarget = max(1, pageSongTarget)
            self.listBlockSize = max(1, listBlockSize)
        }
    }

    /// 一页至多多少条:与走查规整后的页宽相同,`itemIDs.count <= pageSize` 的校验才过得去。
    public static let maximumItemsPerPage = 500

    /// 偏移落在哪个库的第几条,以及这个库从这里往后还剩几条。
    public struct Position: Sendable, Equatable {
        public let libraryIndex: Int
        public let localOffset: Int
        public let remainingInLibrary: Int
    }

    public static func totalItems(_ libraryItemCounts: [Int]) -> Int {
        libraryItemCounts.reduce(0) { $0 + min(max(0, $1), Int.max - $0) }
    }

    /// 偏移越过最后一个库的末尾时为 nil。空库直接跳过。
    public static func position(of offset: Int, libraryItemCounts: [Int]) -> Position? {
        guard offset >= 0 else { return nil }
        var start = 0
        for (index, rawCount) in libraryItemCounts.enumerated() {
            let count = max(0, rawCount)
            let local = offset - start
            if local < count {
                return Position(libraryIndex: index, localOffset: local, remainingInLibrary: count - local)
            }
            start += count
        }
        return nil
    }

    public static func blockIndex(forLocalOffset localOffset: Int, blockSize: Int) -> Int {
        max(0, localOffset) / max(1, blockSize)
    }

    /// 老版书库缺少 numTracks 时限制为小批，集数未知的播客仍单独展开。
    public static func expansionCount(
        rows: ArraySlice<AudiobookshelfCatalogItem>, isFirstPage: Bool, songTarget: Int, maximumItems: Int
    ) -> Int {
        let candidates = rows.prefix(maximumItems)
        if !isFirstPage, candidates.first?.mediaType == .book, candidates.first?.reportedSongCount == nil {
            return candidates.prefix(4).prefix { $0.mediaType == .book && $0.reportedSongCount == nil }.count
        }
        return itemCount(reportedSongCounts: candidates.map(\.reportedSongCount), isFirstPage: isFirstPage,
                         songTarget: songTarget, maximumItems: maximumItems)
    }

    /// 这一页取几条。从当前条目起逐条加上「这一条会展开出几首」,加到不少于 `songTarget` 就停;
    /// 至少一条,至多 `maximumItems` 条。报不出数的条目按一整页算(一条一页,最保守:播客的单集数
    /// 只在不为 0 时才随清单返回)。偏移 0 的首页固定一条:收尾时要把首页再读一遍核对,一条最省,
    /// 也只有最前面那一条被删掉时才对不上。
    public static func itemCount(
        reportedSongCounts: [Int?],
        isFirstPage: Bool,
        songTarget: Int,
        maximumItems: Int
    ) -> Int {
        let available = min(reportedSongCounts.count, max(0, maximumItems))
        guard available > 0 else { return 0 }
        if isFirstPage { return 1 }
        let target = max(1, songTarget)
        var songs = 0
        var taken = 0
        for reported in reportedSongCounts.prefix(available) {
            let weight = reported.map { max(0, $0) } ?? target
            if taken > 0, weight > target - songs { break }
            songs += weight
            taken += 1
            if songs >= target { break }
        }
        return max(1, taken)
    }

    /// 整库书籍级走查一页取几本书/节目:首页固定一条以便末尾重读首条校验快照，后续页直接按块长取满，不展开单集。
    public static func bookPageItemCount(
        availableCount: Int,
        isFirstPage: Bool,
        maximumItems: Int = maximumItemsPerPage
    ) -> Int {
        let available = min(max(0, availableCount), max(0, maximumItems))
        guard available > 0 else { return 0 }
        return isFirstPage ? 1 : available
    }

    /// 取了 `itemCount` 条之后的下一页偏移;走到最后一个库的末尾为 nil。
    public static func nextOffset(after offset: Int, itemCount: Int, totalItems: Int) -> Int? {
        let (next, overflow) = offset.addingReportingOverflow(max(0, itemCount))
        return overflow || next >= totalItems ? nil : next
    }

    /// 一个库在修订号里的样子:条目数和最新入库的那一条。
    public struct LibraryMarker: Sendable, Equatable {
        public let id: String
        public let itemCount: Int
        public let newestItemID: String?
        public let newestAddedAt: Date?

        public init(id: String, itemCount: Int, newestItemID: String?, newestAddedAt: Date?) {
            self.id = id
            self.itemCount = itemCount
            self.newestItemID = newestItemID
            self.newestAddedAt = newestAddedAt
        }
    }

    /// 目录修订号只看条目这一层:播客自动下载新集、按保留规则删旧集都不改它,走查不会因此一直
    /// 「漂移」、永远删不掉东西;增删书或节目会改条目数或最新的那一条,那一轮只增改不删。
    /// `abs-catalog-v2` 表示按书籍/节目代表行入库(作废旧版按单集展开暂存的半途断点)。
    public static func revision(_ libraries: [LibraryMarker]) -> String {
        let parts = libraries.sorted { $0.id < $1.id }.map { library -> String in
            let stamp = library.newestAddedAt.flatMap { Int64(exactly: ($0.timeIntervalSince1970 * 1_000).rounded()) }
                .map(String.init) ?? "-"
            return "\(library.id)=\(library.itemCount)@\(library.newestItemID ?? "-"):\(stamp)"
        }
        return (["abs-catalog-v2"] + parts).joined(separator: "|")
    }

    /// 走查预计出多少首:各库 `/stats` 的 `numAudioTracks` 之和。播客库是单集行数,书库是全部音频文件
    /// (含被排除不出歌的那些,所以略大)。任何一个库拿不到就不给总数:拿条目数去凑,书库会少报几百倍,
    /// 进度条会长时间贴满。
    public static func expectedSongCount(audioTrackCounts: [Int?]) -> Int? {
        var total = 0
        for count in audioTrackCounts {
            guard let count, count >= 0, count <= Int.max - total else { return nil }
            total += count
        }
        return total
    }
}

/// 播放、章节、进度换算、文字稿要用的条目(连同全部单集 / 文件)只留最近用过的几个。
///
/// 以前整库走查把每个条目都留在连接器里:几十万集的播客库就是整份单集清单连同节目简介常驻内存,断开连接
/// 也不清,多条线路还各存一份。现在走查不往里放,读者没命中就向服务端取一次(本来就有这条兜底)。
public struct AudiobookshelfRecentItems: Sendable {
    public static let defaultMaximumItems = 24
    /// 留着的条目里文件 / 单集合计的上限:一个几千集的节目就占掉一大块。
    public static let defaultMaximumTracks = 20_000

    public let maximumItems: Int
    public let maximumTracks: Int
    private var items: [String: AudiobookshelfCatalogItem] = [:]
    /// 最久没用的在前。
    private var order: [String] = []
    private var trackCount = 0

    public init(maximumItems: Int = Self.defaultMaximumItems, maximumTracks: Int = Self.defaultMaximumTracks) {
        self.maximumItems = max(1, maximumItems)
        self.maximumTracks = max(1, maximumTracks)
    }

    public var count: Int { items.count }
    public var retainedTrackCount: Int { trackCount }

    /// 取出并记成刚用过。
    public mutating func item(for id: String) -> AudiobookshelfCatalogItem? {
        guard let item = items[id] else { return nil }
        touch(id)
        return item
    }

    public mutating func insert(_ item: AudiobookshelfCatalogItem) {
        remove(id: item.id)
        let weight = Self.weight(of: item)
        items[item.id] = item
        order.append(item.id)
        trackCount += weight
        // 刚放进来的那一条总留着,哪怕它自己就超过了文件数上限。
        while order.count > 1, order.count > maximumItems || trackCount > maximumTracks {
            remove(id: order[0])
        }
    }

    public mutating func remove(id: String) {
        guard let removed = items.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        trackCount -= Self.weight(of: removed)
    }

    public mutating func removeAll() {
        items.removeAll()
        order.removeAll()
        trackCount = 0
    }

    static func weight(of item: AudiobookshelfCatalogItem) -> Int {
        max(1, item.audioFiles.count + item.episodes.count)
    }

    private mutating func touch(_ id: String) {
        guard let index = order.firstIndex(of: id), index != order.count - 1 else { return }
        order.remove(at: index)
        order.append(id)
    }
}
