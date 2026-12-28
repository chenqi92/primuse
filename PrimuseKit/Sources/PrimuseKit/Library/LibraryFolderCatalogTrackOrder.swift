import Dispatch
import Foundation
import os

/// `LibraryFolderTrackOrder.sortedIDs` 在只有几列(行号、id、标题、曲号、碟号、路径)时的同一套顺序:
/// 先看名字是否给出顺序(改名的章节、按名字编号的文件),否则碟号、曲号(含文件名里的号)、标题、id。
/// 全是有声的文件夹(书架顺序)要整首歌,按节点分批取出后直接交给 `LibraryFolderTrackOrder`。
///
/// 针对数十万首归入单一节点的大音乐源(如 Navidrome 未分类桶):
/// - 仅在真正含有重命名章节(`第…`)记录上读取分组路径,避免对整源几十万首歌逐首加锁与分配路径数组;
/// - 先按 `(disc, track)` 线性分桶,桶间与大桶归并排序内部并行利用多核并高频响应 `shouldStop()` 取消。
enum LibraryFolderCatalogTrackOrder {
    private struct CancelState {
        var tripped: Bool
        let probe: () -> Bool
    }

    private final class SerializedCancelBox: @unchecked Sendable {
        private let lock: OSAllocatedUnfairLock<CancelState>

        init(_ probe: @escaping () -> Bool) {
            self.lock = OSAllocatedUnfairLock(uncheckedState: CancelState(tripped: false, probe: probe))
        }

        var isCancelled: Bool {
            lock.withLockUnchecked { state in
                if state.tripped { return true }
                if state.probe() {
                    state.tripped = true
                    return true
                }
                return false
            }
        }
    }

    private static let parallelThreshold = 1_024
    private static let parallelSliceTarget = 2_048

    static func orderedRowids(
        _ rowids: ContiguousArray<Int32>,
        sourceID: String,
        allSpokenWord: Bool,
        catalog: LibraryCatalog,
        catalogSourceIDs: Set<String>,
        isCancelled: () -> Bool = { false }
    ) throws -> ContiguousArray<Int32> {
        if allSpokenWord {
            return try shelfOrderedRowids(
                rowids,
                catalog: catalog,
                catalogSourceIDs: catalogSourceIDs,
                isCancelled: isCancelled
            )
        }
        let byRowid = try catalog.folderOrderRecords(rowids: rowids, isCancelled: isCancelled)
        return try orderedRowids(
            rowids,
            byRowid: byRowid,
            sourceID: sourceID,
            catalogSourceIDs: catalogSourceIDs,
            isCancelled: isCancelled
        )
    }

    static func orderedRowids(
        _ rowids: ContiguousArray<Int32>,
        byRowid: [Int32: LibraryCatalogFolderOrderRecord],
        sourceID: String,
        catalogSourceIDs: Set<String>,
        isCancelled: () -> Bool = { false }
    ) throws -> ContiguousArray<Int32> {
        if isCancelled() { throw CancellationError() }
        let records = rowids.compactMap { byRowid[$0] }
        let sortedRecords = try sorted(
            records,
            sourceID: sourceID,
            catalogSourceIDs: catalogSourceIDs,
            isCancelled: isCancelled
        )
        var ordered = ContiguousArray(sortedRecords.map(\.rowid))
        // 两步之间被删掉的行排在最后(取 id 时会被跳过),计数与建索引时一致。
        if ordered.count < rowids.count {
            ordered.append(contentsOf: rowids.filter { byRowid[$0] == nil })
        }
        return ordered
    }

    /// 大文件夹按曲目顺序同时输出 `(ids, rowids)`,跳过已删除行,全程不物化 `Song`。
    static func orderedIDsAndRowids(
        _ rowids: [Int32],
        sourceID: String,
        catalog: LibraryCatalog,
        catalogSourceIDs: Set<String> = SpokenWordBookSourcePaths.catalogSourceIDs,
        isCancelled: () -> Bool = { false }
    ) throws -> LibraryFolderCatalogSongOrder.Ordered {
        guard !rowids.isEmpty else { return .init(ids: [], rowids: []) }
        let byRowid = try catalog.folderOrderRecords(rowids: rowids, isCancelled: isCancelled)
        let records = rowids.compactMap { byRowid[$0] }
        let sortedRecords = try sorted(
            records,
            sourceID: sourceID,
            catalogSourceIDs: catalogSourceIDs,
            isCancelled: isCancelled
        )
        var ids: [String] = []
        var kept = ContiguousArray<Int32>()
        ids.reserveCapacity(sortedRecords.count)
        kept.reserveCapacity(sortedRecords.count)
        for record in sortedRecords {
            ids.append(record.id)
            kept.append(record.rowid)
        }
        return .init(ids: ids, rowids: kept)
    }

    private static func shelfOrderedRowids(
        _ rowids: ContiguousArray<Int32>,
        catalog: LibraryCatalog,
        catalogSourceIDs: Set<String>,
        isCancelled: () -> Bool
    ) throws -> ContiguousArray<Int32> {
        var songs: [Song] = []
        var rowidByID: [String: Int32] = [:]
        songs.reserveCapacity(rowids.count)
        for chunk in LibraryCatalog.chunks(of: Array(rowids), size: LibraryScale.maxMaterializedRows) {
            if isCancelled() { throw CancellationError() }
            let byRowid = try catalog.songsByRowid(Array(chunk))
            for rowid in chunk {
                guard let song = byRowid[rowid] else { continue }
                songs.append(song)
                rowidByID[song.id] = rowid
            }
        }
        if isCancelled() { throw CancellationError() }
        let ordered = LibraryFolderTrackOrder.sorted(
            songs,
            catalogSourceIDs: catalogSourceIDs,
            spokenWordSongIDs: Set(songs.map(\.id))
        )
        var result = ContiguousArray(ordered.compactMap { rowidByID[$0.id] })
        if result.count < rowids.count {
            let placed = Set(result)
            result.append(contentsOf: rowids.filter { !placed.contains($0) })
        }
        return result
    }

    static func sorted(
        _ records: [LibraryCatalogFolderOrderRecord],
        sourceID: String,
        catalogSourceIDs: Set<String>,
        isCancelled: () -> Bool = { false }
    ) throws -> [LibraryCatalogFolderOrderRecord] {
        guard records.count > 1 else { return records }
        if isCancelled() { throw CancellationError() }

        if let paths = pathsIfNamed(records, sourceID: sourceID, catalogSourceIDs: catalogSourceIDs) {
            let orderedIndices = try mergeSortedIndices(
                Array(records.indices),
                isCancelled: isCancelled
            ) { lhs, rhs in
                isOrderedByPath(records[lhs], paths[lhs], before: records[rhs], paths[rhs])
            }
            return orderedIndices.map { records[$0] }
        }

        if records.count < parallelThreshold {
            let keys = records.map { (disc: max(1, $0.discNumber ?? 1), track: trackNumber(of: $0) ?? Int.max) }
            return records.indices.sorted { lhs, rhs in
                if keys[lhs].disc != keys[rhs].disc { return keys[lhs].disc < keys[rhs].disc }
                if keys[lhs].track != keys[rhs].track { return keys[lhs].track < keys[rhs].track }
                return isOrderedByTitleThenID(records[lhs], before: records[rhs])
            }.map { records[$0] }
        }

        return try sortedLargeByDiscTrackBuckets(records, isCancelled: isCancelled)
    }

    /// 大目录按 `(disc, track)` 线性分桶后多核并行归并排序,每千次比较响应一次取消。
    private static func sortedLargeByDiscTrackBuckets(
        _ records: [LibraryCatalogFolderOrderRecord],
        isCancelled: () -> Bool
    ) throws -> [LibraryCatalogFolderOrderRecord] {
        var buckets: [UInt64: [Int]] = [:]
        for index in records.indices {
            if index.isMultiple(of: 4_096), isCancelled() { throw CancellationError() }
            let disc = Int32(clamping: max(1, records[index].discNumber ?? 1))
            let track = Int32(clamping: trackNumber(of: records[index]) ?? Int(Int32.max))
            let key = (UInt64(UInt32(bitPattern: disc)) << 32) | UInt64(UInt32(bitPattern: track))
            buckets[key, default: []].append(index)
        }
        if isCancelled() { throw CancellationError() }

        let sortedKeys = buckets.keys.sorted()
        var bucketSlices: [[Int]] = sortedKeys.map { buckets[$0] ?? [] }
        buckets.removeAll(keepingCapacity: false)

        // 先对超大单桶(如无曲号或曲号 1 的数万首歌)内部做多核分片并行归并,再对中等桶做桶间并行。
        var smallBucketPositions: [Int] = []
        for position in bucketSlices.indices {
            let count = bucketSlices[position].count
            if count <= 1 {
                continue
            } else if count >= parallelSliceTarget * 2 {
                bucketSlices[position] = try mergeSortedIndices(
                    bucketSlices[position],
                    isCancelled: isCancelled
                ) { lhs, rhs in
                    isOrderedByTitleThenID(records[lhs], before: records[rhs])
                }
            } else {
                smallBucketPositions.append(position)
            }
        }

        if !smallBucketPositions.isEmpty {
            let inputs = smallBucketPositions.map { bucketSlices[$0] }
            let finished: [[Int]]? = withoutActuallyEscaping(isCancelled) { escapingCancel in
                let cancelBox = SerializedCancelBox(escapingCancel)
                let results = OSAllocatedUnfairLock(initialState: [[Int]](repeating: [], count: inputs.count))
                DispatchQueue.concurrentPerform(iterations: inputs.count) { slot in
                    if cancelBox.isCancelled { return }
                    var indices = inputs[slot]
                    var checks = 0
                    var aborted = false
                    indices.sort { lhs, rhs in
                        if aborted { return lhs < rhs }
                        checks &+= 1
                        if (checks & 1_023) == 0, cancelBox.isCancelled {
                            aborted = true
                            return lhs < rhs
                        }
                        return isOrderedByTitleThenID(records[lhs], before: records[rhs])
                    }
                    if !aborted {
                        let sortedIndices = indices
                        results.withLock { $0[slot] = sortedIndices }
                    }
                }
                return cancelBox.isCancelled ? nil : results.withLock { $0 }
            }
            guard let finished, !isCancelled() else { throw CancellationError() }
            for (slot, position) in smallBucketPositions.enumerated() {
                bucketSlices[position] = finished[slot]
            }
        }

        var output: [LibraryCatalogFolderOrderRecord] = []
        output.reserveCapacity(records.count)
        for slice in bucketSlices {
            for index in slice {
                output.append(records[index])
            }
        }
        return output
    }

    /// 多核可取消归并排序,用于单个数万至数十万首歌的大桶或原文件名排序。
    static func mergeSortedIndices(
        _ indices: [Int],
        isCancelled: () -> Bool,
        areInIncreasingOrder: @Sendable (Int, Int) -> Bool
    ) throws -> [Int] {
        guard indices.count > 1 else { return indices }
        if indices.count < parallelSliceTarget {
            var copy = indices
            var checks = 0
            for i in 1..<copy.count {
                checks &+= 1
                if (checks & 511) == 0, isCancelled() { throw CancellationError() }
                let value = copy[i]
                var lo = 0
                var hi = i
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if areInIncreasingOrder(value, copy[mid]) {
                        hi = mid
                    } else {
                        lo = mid + 1
                    }
                }
                if lo < i {
                    copy.remove(at: i)
                    copy.insert(value, at: lo)
                }
            }
            return copy
        }

        let coreCount = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let sliceCount = min(coreCount * 2, max(2, (indices.count + parallelSliceTarget - 1) / parallelSliceTarget))
        let sliceSize = (indices.count + sliceCount - 1) / sliceCount
        var slices: [[Int]] = []
        slices.reserveCapacity(sliceCount)
        var start = 0
        while start < indices.count {
            let end = min(indices.count, start + sliceSize)
            slices.append(Array(indices[start..<end]))
            start = end
        }

        let frozenSlices = slices
        let initialRuns: [[Int]]? = withoutActuallyEscaping(isCancelled) { escapingCancel in
            let cancelBox = SerializedCancelBox(escapingCancel)
            let sortedSlices = OSAllocatedUnfairLock(initialState: [[Int]](repeating: [], count: frozenSlices.count))
            DispatchQueue.concurrentPerform(iterations: frozenSlices.count) { slot in
                if cancelBox.isCancelled { return }
                var part = frozenSlices[slot]
                var checks = 0
                var aborted = false
                part.sort { lhs, rhs in
                    if aborted { return lhs < rhs }
                    checks &+= 1
                    if (checks & 1_023) == 0, cancelBox.isCancelled {
                        aborted = true
                        return lhs < rhs
                    }
                    return areInIncreasingOrder(lhs, rhs)
                }
                if !aborted {
                    let sortedPart = part
                    sortedSlices.withLock { $0[slot] = sortedPart }
                }
            }
            return cancelBox.isCancelled ? nil : sortedSlices.withLock { $0 }
        }
        guard var runs = initialRuns, !isCancelled() else { throw CancellationError() }
        while runs.count > 1 {
            if isCancelled() { throw CancellationError() }
            var nextRuns: [[Int]] = []
            nextRuns.reserveCapacity((runs.count + 1) / 2)
            var index = 0
            while index < runs.count {
                if index + 1 < runs.count {
                    nextRuns.append(try mergeTwoSortedRuns(
                        runs[index],
                        runs[index + 1],
                        isCancelled: isCancelled,
                        areInIncreasingOrder: areInIncreasingOrder
                    ))
                } else {
                    nextRuns.append(runs[index])
                }
                index += 2
            }
            runs = nextRuns
        }
        return runs.first ?? []
    }

    private static func mergeTwoSortedRuns(
        _ left: [Int],
        _ right: [Int],
        isCancelled: () -> Bool,
        areInIncreasingOrder: (Int, Int) -> Bool
    ) throws -> [Int] {
        var merged: [Int] = []
        merged.reserveCapacity(left.count + right.count)
        var i = 0
        var j = 0
        var steps = 0
        while i < left.count, j < right.count {
            steps &+= 1
            if (steps & 2_047) == 0, isCancelled() { throw CancellationError() }
            if areInIncreasingOrder(right[j], left[i]) {
                merged.append(right[j])
                j += 1
            } else {
                merged.append(left[i])
                i += 1
            }
        }
        if i < left.count { merged.append(contentsOf: left[i...]) }
        if j < right.count { merged.append(contentsOf: right[j...]) }
        return merged
    }

    @inline(__always)
    private static func isOrderedByTitleThenID(
        _ lhs: LibraryCatalogFolderOrderRecord,
        before rhs: LibraryCatalogFolderOrderRecord
    ) -> Bool {
        if lhs.title == rhs.title {
            return lhs.id < rhs.id
        }
        let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        return lhs.id < rhs.id
    }

    /// 与 `AlbumTrackOrder.trackNumber(for:)` 相同。
    private static func trackNumber(of record: LibraryCatalogFolderOrderRecord) -> Int? {
        if let number = record.trackNumber, number > 0 { return number }
        return AlbumTrackOrder.fileNameTrackNumber(record.filePath)
    }

    private struct TrackPlace: Hashable {
        let disc: Int
        let track: Int
    }

    /// 与 `LibraryFolderTrackOrder.pathsIfNamed` 相同；单夹超过物化上限的大桶（如数十万首单源未分类桶）跳过单本有声书章节重命名推断，直接走分桶曲目序。
    private static func pathsIfNamed(
        _ records: [LibraryCatalogFolderOrderRecord],
        sourceID: String,
        catalogSourceIDs: Set<String>
    ) -> [String?]? {
        guard records.count > 1, records.count <= LibraryScale.maxMaterializedRows else { return nil }
        if let paths = pathsIfRenamed(records, sourceID: sourceID) { return paths.map(Optional.some) }
        let namesFolders = !catalogSourceIDs.contains(sourceID)
        func path(of record: LibraryCatalogFolderOrderRecord) -> String? {
            guard namesFolders else { return nil }
            return SpokenWordBookSourcePaths.groupingPath(sourceID: sourceID, filePath: record.filePath)
        }
        let numbered = SpokenWordBookGrouping.chaptersGoByName(
            records,
            place: { record in record.trackNumber.map { TrackPlace(disc: record.discNumber ?? 1, track: $0) } },
            name: { record in path(of: record).map(SpokenWordBookGrouping.fileStem) ?? record.title }
        )
        return numbered ? records.map(path(of:)) : nil
    }

    /// 与 `LibraryFolderTrackOrder.pathsIfRenamed` 相同,但只对标题含「第」的行探测章节重命名,确认命中后才分配全夹路径数组。
    private static func pathsIfRenamed(_ records: [LibraryCatalogFolderOrderRecord], sourceID: String) -> [String]? {
        guard records.count > 1 else { return nil }
        var agrees = false
        var renamed = false
        for record in records where record.title.contains("\u{7B2C}") {
            let path = SpokenWordBookSourcePaths.groupingPath(sourceID: sourceID, filePath: record.filePath)
            let reading = SpokenWordBookGroupingRules.chapterReading(title: record.title, path: path)
            if reading.agrees { agrees = true }
            if reading.renamed != nil { renamed = true }
            if agrees && renamed { break }
        }
        guard agrees && renamed else { return nil }
        return records.map { SpokenWordBookSourcePaths.groupingPath(sourceID: sourceID, filePath: $0.filePath) }
    }

    private static func isOrderedByPath(
        _ lhs: LibraryCatalogFolderOrderRecord, _ lhsPath: String?,
        before rhs: LibraryCatalogFolderOrderRecord, _ rhsPath: String?
    ) -> Bool {
        if let lhsPath, let rhsPath, lhsPath != rhsPath {
            let byPath = lhsPath.localizedStandardCompare(rhsPath)
            if byPath != .orderedSame { return byPath == .orderedAscending }
        }
        if lhs.title != rhs.title {
            let byTitle = lhs.title.localizedStandardCompare(rhs.title)
            if byTitle != .orderedSame { return byTitle == .orderedAscending }
        }
        return lhs.id < rhs.id
    }
}
