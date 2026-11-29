import Darwin
import Foundation
import GRDB
import Testing
@testable import PrimuseKit

/// T1 在规模夹具的目录上(10 万 / 50 万首,`PRIMUSE_SCALE_CATALOG_DIR` 指向放 `library-catalog.sqlite` 的目录;先拷一份到
/// 它旁边,量完删掉):歌曲列表每种排序、两个方向冷排一次要多久(三次取中)、首页与深处一页的物化、整份 id 列表
/// (「全部播放」交给播放器的那一份)、并列组的个数与行数、内存。没有夹具时不跑。
@Suite("Library catalog sort ties on the scale fixture", .serialized)
struct LibraryCatalogSortTieScaleTests {
    private static let fixture = ProcessInfo.processInfo.environment["PRIMUSE_SCALE_CATALOG_DIR"]

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// 另一条线程每 2 ms 记一次 footprint,取峰值。
    private final class PeakSampler: @unchecked Sendable {
        private let lock = NSLock()
        private var peak: UInt64 = 0
        private var running = true

        init() {
            peak = LibraryCatalogSortTieScaleTests.footprint()
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let value = LibraryCatalogSortTieScaleTests.footprint()
                    lock.withLock { peak = max(peak, value) }
                    usleep(2_000)
                }
            }
        }

        func stop() -> UInt64 {
            lock.withLock {
                running = false
                return peak
            }
        }
    }

    private static func milliseconds(_ body: () throws -> Void) rethrows -> Double {
        let start = ContinuousClock.now
        try body()
        return Double((ContinuousClock.now - start) / .microseconds(1)) / 1_000
    }

    private static func mib(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }

    @Test("Song list orders on the scale catalog", .enabled(if: fixture != nil))
    func orders() throws {
        let source = URL(fileURLWithPath: try #require(Self.fixture), isDirectory: true)
        let copy = source.deletingLastPathComponent().appendingPathComponent("t1-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy) }
        for name in ["library-catalog.sqlite", "library-catalog.sqlite-wal", "library-catalog.sqlite-shm"] {
            let file = source.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: file, to: copy.appendingPathComponent(name))
            }
        }
        let path = copy.appendingPathComponent("library-catalog.sqlite").path
        var openMs = 0.0
        var opened: LibraryCatalog?
        openMs = try Self.milliseconds { opened = try LibraryCatalog(path: path) }
        let catalog = try #require(opened)
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        print(String(format: "T1_SCALE fixture=%@ songs=%d music=%d open=%.0fms file=%.1fMB pendingSortIndexes=%@",
                     source.lastPathComponent, try catalog.songCount(.everything), try catalog.songCount(.visibleMusic),
                     openMs, Double(size) / 1_048_576, String(try catalog.hasPendingSortIndexes())))
        if try catalog.hasPendingSortIndexes() {
            let built = try Self.milliseconds { _ = try catalog.buildPendingSortIndexes() }
            print(String(format: "T1_SCALE buildPendingSortIndexes=%.0fms", built))
        }
        let scope = LibrarySongScope.visibleMusic
        for order in LibrarySongSortOrder.allCases {
            var times: [Double] = []
            var list = LibraryRowList.empty
            let sampler = PeakSampler()
            let before = Self.footprint()
            for _ in 0..<3 {
                catalog.songListCache.removeAll()
                times.append(try Self.milliseconds { list = try catalog.songRowList(order: order, scope: scope) })
            }
            let peak = sampler.stop()
            times.sort()
            let rows = Array(list.rowids)
            let firstPage = try Self.milliseconds { _ = try catalog.songs(rowids: rows.prefix(200)) }
            let middle = rows.count / 2
            let deepPage = try Self.milliseconds { _ = try catalog.songs(rowids: rows[middle..<min(rows.count, middle + 200)]) }
            var idCount = 0
            let ids = try Self.milliseconds { idCount = try Self.songIDs(rowids: list.rowids, scope: scope, catalog: catalog).count }
            print(String(format: "T1_SCALE order=%@ list=%.0f/%.0f/%.0fms page.first=%.1fms page.deep=%.1fms ids=%.0fms(%d) rows=%d footprint=%.1f peak=%.1fMB",
                         order.rawValue, times[0], times[1], times[2], firstPage, deepPage, ids, idCount, rows.count,
                         Self.mib(before), Self.mib(peak)))
        }
        // 并列组有多少、取 id 走了哪条路;同一进程里只扫 SQL(行号与分节列,GRDB 的行,即改动前的读法)作参照。
        for order in LibrarySongSortOrder.allCases {
            catalog.songListCache.removeAll()
            let (_, ties) = try catalog.buildSongRowList(order: order, scope: scope, includeAggregates: false, sourceRanking: .name)
            var scans: [Double] = []
            for _ in 0..<3 { scans.append(try Self.baseFormScan(order, scope: scope, catalog: catalog)) }
            scans.sort()
            print(String(format: "T1_SCALE ties order=%@ groups=%d tiedRows=%d idIndexScan=%@ baseFormScan=%.0fms",
                         order.rawValue, ties.groups, ties.tiedRows, String(ties.usedIDIndexScan), scans[1]))
        }
        // 两种取 id 的办法各自的成本(三次取中),给 `pointReadCostInScanSteps` 定数。
        for order in [LibrarySongSortOrder.artist, .formatDescending, .title, .yearDescending] {
            var line = "T1_SCALE strategy order=\(order.rawValue)"
            for strategy in [LibrarySongTieOrder.Strategy.pointReads, .idIndexScan] {
                var times: [Double] = []
                var tied = 0
                for _ in 0..<3 {
                    times.append(try Self.milliseconds {
                        tied = try catalog.buildSongRowList(
                            order: order, scope: scope, includeAggregates: false, sourceRanking: .name, tieStrategy: strategy
                        ).ties.tiedRows
                    })
                }
                times.sort()
                line += String(format: " %@=%.0fms", "\(strategy)", times[1])
                if strategy == .idIndexScan { line += " tiedRows=\(tied)" }
            }
            print(line)
        }
        let idScan = try Self.milliseconds {
            try catalog.pool.read { db in
                let cursor = try Int64.fetchCursor(db, sql: "SELECT rowid FROM song ORDER BY id")
                while try cursor.next() != nil {}
            }
        }
        print(String(format: "T1_SCALE idIndexScan.alone=%.0fms", idScan))
        for order in LibrarySongSortOrder.allCases where LibraryCatalogSongSort.indexedCriteria.contains(order.criterion) {
            let plan = LibraryCatalogSongSort.plan(for: order, sourceRank: "0")
            let detail = try catalog.pool.read { db in
                let (whereSQL, _) = try scope.whereClause(in: db)
                let select = LibraryCatalogSongSort.selectSQL(order: order, plan: plan, whereSQL: whereSQL)
                return try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(select)", arguments: try scope.whereClause(in: db).arguments)
                    .map { $0["detail"] as String }.joined(separator: " | ")
            }
            print("T1_SCALE plan order=\(order.rawValue) \(detail)")
        }
        catalog.releaseMemory()
    }

    /// 改动前 `buildSongRowList` 读 SQL 的那一步:同一句 ORDER BY,只取行号与分节列(GRDB 的行)。
    private static func baseFormScan(_ order: LibrarySongSortOrder, scope: LibrarySongScope, catalog: LibraryCatalog) throws -> Double {
        try catalog.pool.read { db in
            let (whereSQL, arguments) = try scope.whereClause(in: db)
            let plan = LibraryCatalogSongSort.plan(for: order, sourceRank: "s.sourceKey")
            let section: String
            switch plan.section {
            case .none: section = "NULL"
            case .bucket(let shift): section = "(s.sectionBucket >> \(shift)) & 31"
            case .format: section = "s.fileFormat"
            case .source: section = "s.sourceKey"
            }
            return try milliseconds {
                let cursor = try Row.fetchCursor(
                    db, sql: "SELECT s.rowid, \(section) FROM song AS s \(plan.joins) WHERE \(whereSQL) ORDER BY \(plan.orderBy)",
                    arguments: arguments
                )
                var rows = ContiguousArray<Int32>()
                while let row = try cursor.next() {
                    rows.append(Int32(truncatingIfNeeded: row[0] as Int64))
                    _ = row[1] as DatabaseValue
                }
            }
        }
    }

    /// 与 App 的 `LibraryCatalogReader.songIDs(rowids:scope:)` 同一个做法:按库内顺序流式读 (行号, id),再按行号归位。
    private static func songIDs(rowids: ContiguousArray<Int32>, scope: LibrarySongScope, catalog: LibraryCatalog) throws -> [String] {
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
}
