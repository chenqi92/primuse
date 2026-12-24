import Foundation

/// 设备互传发送一侧的一个源:按专辑分的组、每组几首、能发的几首,勾一组或整个源时给出要勾的 id,一组展开时按标题排。
/// 模型在内存里时按源的歌建(`WiFiTransferLibraryIndex`),不在时从曲库目录建(`WiFiTransferCatalogIndex`),两者同一套用法。
public protocol WiFiTransferLibraryIndexing: AnyObject, Sendable {
    var sourceID: String { get }
    var albums: [WiFiTransferLibraryIndex.Album] { get }
    var albumsByID: [WiFiTransferLibraryGroupID: WiFiTransferLibraryIndex.Album] { get }
    var songCount: Int { get }
    var eligibleCount: Int { get }
    func group(forEligibleSongID id: String) -> WiFiTransferLibraryGroupID?
    func selectionCounts(in selected: Set<String>) -> [WiFiTransferLibraryGroupID: Int]
    func toggling(_ group: WiFiTransferLibraryGroupID?, in selected: Set<String>) throws -> Set<String>
    func selectingAll(in selected: Set<String>) throws -> Set<String>
    /// 一组里的歌按标题(`localizedStandardCompare`)排,同标题按 id。
    func orderedSongIDs(in group: WiFiTransferLibraryGroupID) throws -> [String]
}

/// 同 `WiFiTransferLibraryIndex`,从曲库目录建(U12):这个源的可见歌按批物化(每批至多一批导入的大小)走一遍,
/// 用同一套规则(查找词、分组、能不能发)算出组与计数,只留每首的行号、组号与能不能发(9 字节一首),不留歌。
/// 勾一组、整个源时按行号取 id(至多勾选上限那么多),一组展开时按行号取标题排。
/// 按 id 认组(勾选计数)只认见过的 id:建的时候已勾的、展开过的组里列出来的、勾过的组与源里的 —— 用户能勾到的歌只从这几处来。
public final class WiFiTransferCatalogIndex: WiFiTransferLibraryIndexing, @unchecked Sendable {
    public let sourceID: String
    public let albums: [WiFiTransferLibraryIndex.Album]
    public let albumsByID: [WiFiTransferLibraryGroupID: WiFiTransferLibraryIndex.Album]
    public let songCount: Int
    public let eligibleCount: Int
    private let catalog: LibraryCatalog
    /// 命中的歌,库内(行号)顺序;与 `groupNumbers`、`eligible` 一一对应。
    private let rowids: ContiguousArray<Int32>
    private let groupNumbers: ContiguousArray<Int32>
    private let eligible: ContiguousArray<Bool>
    private let groups: [WiFiTransferLibraryGroupID]
    private let lock = NSLock()
    private var knownGroups: [String: WiFiTransferLibraryGroupID] = [:]

    private init(
        sourceID: String, catalog: LibraryCatalog, rowids: ContiguousArray<Int32>, groupNumbers: ContiguousArray<Int32>,
        eligible: ContiguousArray<Bool>, groups: [WiFiTransferLibraryGroupID], albums: [WiFiTransferLibraryIndex.Album]
    ) {
        self.sourceID = sourceID
        self.catalog = catalog
        self.rowids = rowids
        self.groupNumbers = groupNumbers
        self.eligible = eligible
        self.groups = groups
        self.albums = albums
        albumsByID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        songCount = rowids.count
        eligibleCount = albums.reduce(0) { $0 + $1.eligibleCount }
    }

    /// `selected`:此刻已勾的 id(至多勾选上限),这个源里能发的那几首记下它们的组。
    public static func build(
        sourceID: String, sourceType: MusicSourceType, query: String, selected: Set<String>,
        catalog: LibraryCatalog, isCancelled: () -> Bool = { false }
    ) throws -> WiFiTransferCatalogIndex {
        let scope = LibrarySongScope(sourceID: sourceID)
        var rowids = ContiguousArray<Int32>()
        var groupNumbers = ContiguousArray<Int32>()
        var eligible = ContiguousArray<Bool>()
        var groups: [WiFiTransferLibraryGroupID] = []
        var numbers: [WiFiTransferLibraryGroupID: Int32] = [:]
        var counts: [Int] = []
        var eligibleCounts: [Int] = []
        try catalog.forEachSong(scope) { rowid, song in
            guard song.sourceID == sourceID, WiFiTransferLibraryGrouping.matches(song, query: query) else {
                return !isCancelled()
            }
            let group = WiFiTransferLibraryGroupID(song: song)
            let number: Int32
            if let existing = numbers[group] {
                number = existing
            } else {
                number = Int32(groups.count)
                numbers[group] = number
                groups.append(group)
                counts.append(0)
                eligibleCounts.append(0)
            }
            let canSend = WiFiTransferFilePreparation.unavailableReason(song: song, sourceType: sourceType) == nil
            rowids.append(rowid)
            groupNumbers.append(number)
            eligible.append(canSend)
            counts[Int(number)] += 1
            if canSend { eligibleCounts[Int(number)] += 1 }
            return !isCancelled()
        }
        if isCancelled() { throw CancellationError() }
        // 同 `WiFiTransferLibraryIndex.build` 的先后:专辑名(`localizedStandardCompare`),同名按艺人名。
        let albums = groups.indices
            .map { WiFiTransferLibraryIndex.Album(id: groups[$0], count: counts[$0], eligibleCount: eligibleCounts[$0]) }
            .sorted {
                let order = ($0.id.album?.albumTitle ?? "").localizedStandardCompare($1.id.album?.albumTitle ?? "")
                return order == .orderedSame
                    ? ($0.id.album?.artistName ?? "") < ($1.id.album?.artistName ?? "") : order == .orderedAscending
            }
        let index = WiFiTransferCatalogIndex(
            sourceID: sourceID, catalog: catalog, rowids: rowids, groupNumbers: groupNumbers,
            eligible: eligible, groups: groups, albums: albums
        )
        if !selected.isEmpty {
            let ids = Array(selected)
            let found = try catalog.rowids(forIDs: ids, inScope: scope)
            var known: [String: WiFiTransferLibraryGroupID] = [:]
            for (id, rowid) in zip(ids, found) {
                guard let rowid, let position = index.position(of: rowid), eligible[position] else { continue }
                known[id] = groups[Int(groupNumbers[position])]
            }
            index.remember(known)
        }
        return index
    }

    public func group(forEligibleSongID id: String) -> WiFiTransferLibraryGroupID? {
        lock.lock()
        defer { lock.unlock() }
        return knownGroups[id]
    }

    public func selectionCounts(in selected: Set<String>) -> [WiFiTransferLibraryGroupID: Int] {
        lock.lock()
        defer { lock.unlock() }
        var counts: [WiFiTransferLibraryGroupID: Int] = [:]
        for id in selected {
            if let group = knownGroups[id] { counts[group, default: 0] += 1 }
        }
        return counts
    }

    public func toggling(_ group: WiFiTransferLibraryGroupID?, in selected: Set<String>) throws -> Set<String> {
        let count = group.map { albumsByID[$0]?.eligibleCount ?? 0 } ?? eligibleCount
        guard count <= WiFiTransferLibraryGrouping.selectionLimit else { throw WiFiTransferError.tooLarge }
        // 上面按计数先拦下太大的组,不为它们取 id。
        let number = group.flatMap { target in groups.firstIndex(of: target).map(Int32.init) }
        if group != nil, number == nil { return try WiFiTransferLibraryGrouping.toggling([], in: selected) }
        var positions: [Int] = []
        for position in rowids.indices where eligible[position] && (number == nil || groupNumbers[position] == number) {
            positions.append(position)
        }
        let ids = try catalog.songIDs(atRowids: positions.map { rowids[$0] })
        var ordered: [String] = []
        var known: [String: WiFiTransferLibraryGroupID] = [:]
        for (position, id) in zip(positions, ids) {
            guard let id else { continue }
            ordered.append(id)
            known[id] = groups[Int(groupNumbers[position])]
        }
        remember(known)
        return try WiFiTransferLibraryGrouping.toggling(ordered, in: selected)
    }

    public func selectingAll(in selected: Set<String>) throws -> Set<String> {
        let next = try selected.union(toggling(nil, in: []))
        guard next.count <= WiFiTransferLibraryGrouping.selectionLimit else { throw WiFiTransferError.tooLarge }
        return next
    }

    public func orderedSongIDs(in group: WiFiTransferLibraryGroupID) throws -> [String] {
        try Task.checkCancellation()
        guard let number = groups.firstIndex(of: group).map(Int32.init) else { return [] }
        var members: [Int32] = []
        var sendable = Set<Int32>()
        for position in rowids.indices where groupNumbers[position] == number {
            members.append(rowids[position])
            if eligible[position] { sendable.insert(rowids[position]) }
        }
        let rows = try catalog.songTitles(rowids: members)
        try Task.checkCancellation()
        let ordered = rows.sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        try Task.checkCancellation()
        var known: [String: WiFiTransferLibraryGroupID] = [:]
        for row in ordered where sendable.contains(row.rowid) { known[row.id] = group }
        remember(known)
        return ordered.map(\.id)
    }

    private func position(of rowid: Int32) -> Int? {
        var low = 0, high = rowids.count
        while low < high {
            let middle = (low + high) / 2
            if rowids[middle] < rowid { low = middle + 1 } else { high = middle }
        }
        return low < rowids.count && rowids[low] == rowid ? low : nil
    }

    private func remember(_ known: [String: WiFiTransferLibraryGroupID]) {
        guard !known.isEmpty else { return }
        lock.lock()
        knownGroups.merge(known) { _, new in new }
        lock.unlock()
    }
}
