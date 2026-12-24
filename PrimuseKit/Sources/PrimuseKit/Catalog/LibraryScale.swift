import Foundation
import GRDB
import SQLite3
import os

/// 曲库规模的硬上限。目录里的整范围结果只能是行号列表(`LibraryRowList`)或流式遍历;
/// 物化成 `Song` 的接口都受 `maxMaterializedRows` 约束。
public enum LibraryScale {
    /// 一次调用最多物化这么多首。超出时 DEBUG 断言, Release 每个调用点记一次日志,
    /// 结果截到这个数。
    public static let maxMaterializedRows = 5_000
    /// 行缓存(`LibraryRowCache`)默认容量。
    public static let rowCacheCapacity = 6_000
    /// 每批导入、每批派生维护处理的行数。
    public static let importBatchSize = 2_000
    /// 读连接数上限(§4.1)。
    public static let maximumReaderCount = 4
    /// 每个连接的页缓存上限(KiB, 写成负数给 `PRAGMA cache_size`)。
    public static let connectionCacheKiB = 12_288
    /// 按 id 读一行专用的那个连接的页缓存上限(KiB):只走主键与 id 索引,用不着多少页。
    public static let pointReaderCacheKiB = 6_144
    /// 映射读的上限:干净的映射页不计入 footprint。
    public static let mmapSize = 512 * 1_024 * 1_024
    /// 一条语句流式读很多行时,每这么多行放掉一次自动释放对象。
    static let rowsPerAutoreleasePool = 1_000
}

/// 整库一批一批读整首歌的那几个流式遍历(`forEachSong` 等),两批之间插一句;建一条索引也是整库走一遍,途中同样插一句。
public enum LibraryCatalogWalks {
    /// App 启动时装一次,没装就什么都不做。在走的那个线程上同步调,可以在里面歇一会儿(此刻读事务已经放掉;建索引时在写事务里,不能碰曲库):
    /// 不管哪个任务起的遍历,退到后台都在这一处让出处理器。
    /// 建索引的那一种占着唯一的写连接:装的人要在有线程停着等它、主线程不应声时马上返回(`LibraryPasses.paceCatalogWalksInBackground`)。
    public static let betweenBatches = OSAllocatedUnfairLock<Pause?>(initialState: nil)

    /// 闭包包在结构体里存。直接当锁的状态,每 `withLock` 一次(只读也算)就多套一层转换,调用时一层层展开:
    /// 问上几千次之后,后台线程的栈就撑爆了。
    public struct Pause: Sendable {
        let run: @Sendable () -> Void

        public init(_ run: @escaping @Sendable () -> Void) { self.run = run }
    }

    static func pauseBetweenBatches() { betweenBatches.withLock { $0 }?.run() }

    /// 建一条索引。它是一条语句,几十万首的曲库上要连着跑几十秒,中间没有「两批之间」:
    /// 每执行一万条虚拟机指令(约一千行)问一次要不要歇,退到后台时照样让出处理器。歇着时写事务还开着,已经排好的不白做。
    static func createIndex(_ sql: String, in db: Database) throws {
        sqlite3_progress_handler(db.sqliteConnection, 10_000, { _ in
            // crash-pattern: allow wait-inside-transaction 一条语句拆不开;装的回调只在退到后台时歇,回到前台、有线程等着曲库时要马上返回
            LibraryCatalogWalks.pauseBetweenBatches()
            return 0
        }, nil)
        defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
        try db.execute(sql: sql)
    }
}

/// `LibraryCatalog` 打开以来按批走过的行数,分开计:整首歌都解出来的、只读标题的、只读 id 与路径的、
/// 整首歌连同逐首的账按范围走的,以及只读点名那几行的。
public struct LibraryCatalogWalkedRows: Equatable, Sendable {
    public var songs = 0
    public var titles = 0
    public var identities = 0
    public var maintained = 0
    public var inspected = 0
}

extension Cursor {
    /// 逐行交给 `body`(返回 false 停下),每 `LibraryScale.rowsPerAutoreleasePool` 行放掉一次自动释放对象。
    ///
    /// 整库遍历在后台任务的一次同步调用里走完。`body` 里的大小写折叠、路径拆分、文本比较会留下自动释放对象,
    /// 中途不放就一直攒到整趟结束:每首几百字节,几十万首就是几百 MB,几趟同时跑还会叠起来。
    /// 范围可能是整库的流式读都走这里,不要直接写 `while let row = try rows.next()`
    /// (`scripts/check-crash-patterns.py` 的 `unpooled-catalog-stream` 会拦)。
    func forEachReleasingTemporaries(_ body: (Element) throws -> Bool) throws {
        var more = true
        while more {
            more = try autoreleasepool { () throws -> Bool in
                for _ in 0..<LibraryScale.rowsPerAutoreleasePool {
                    guard let element = try next() else { return false }
                    guard try body(element) else { return false }
                }
                return true
            }
        }
    }
}

/// 运行时守卫:物化超过上限时 DEBUG 断言, Release 每个调用点只记一次日志。
public enum LibraryScaleGuard {
    private static let logger = Logger(subsystem: "com.primuse.library", category: "LibraryScale")
    private static let state = OSAllocatedUnfairLock(initialState: State())

    private struct State: Sendable {
        var reportedCallSites: Set<String> = []
        var handler: (@Sendable (String) -> Void)?
    }

    /// 测试用:替换 DEBUG 断言,改为收集消息。传 nil 恢复默认。
    static func setViolationHandlerForTesting(_ handler: (@Sendable (String) -> Void)?) {
        state.withLock { $0.handler = handler }
    }

    /// 检查一次物化请求。返回允许物化的行数(超限时截到上限)。
    @discardableResult
    public static func admitMaterialization(
        count: Int,
        limit: Int = LibraryScale.maxMaterializedRows,
        file: StaticString = #fileID,
        line: UInt = #line
    ) -> Int {
        let cap = min(max(0, limit), LibraryScale.maxMaterializedRows)
        guard count > cap else { return count }
        let callSite = "\(file):\(line)"
        let message = "materialization of \(count) rows exceeds \(cap) at \(callSite)"
        let (handler, firstReport) = state.withLock { state in
            (state.handler, state.reportedCallSites.insert(callSite).inserted)
        }
        if let handler {
            handler(message)
        } else {
            #if DEBUG
            assertionFailure(message)
            #endif
            if firstReport {
                logger.error("🧠 \(message, privacy: .public)")
            }
        }
        return cap
    }
}
