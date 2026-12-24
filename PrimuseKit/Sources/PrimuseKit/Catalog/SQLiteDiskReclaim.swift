import Foundation
import GRDB

/// 曲库相关 SQLite 文件(目录、搜索索引、分页暂存)在磁盘上只增不减的收口:
/// 空闲页过多时压实,预写日志(WAL)在安静时刻截短并设上限,临时快照文件按年龄清掉。
///
/// 这里只做「判断 + 一步」,什么时候跑、让谁让路由调用方(应用层的例行整理窗口)决定。
/// 每一步失败都不动数据:`VACUUM` 与检查点是 SQLite 自己保证原子的,调用方记日志、下次再试。
public enum SQLiteDiskReclaim {
    /// 日志文件与 `journal_size_limit` 的上限:日志重启时 SQLite 把文件截回这个大小。
    public static let walLimitBytes: Int64 = 64 << 20
    /// 压实的门槛:空闲页的绝对大小,以及它占文件的份额,两者都要到。
    public static let compactMinimumFreeBytes: Int64 = 64 << 20
    public static let compactMinimumFreeShare = 0.25
    /// 压实要重写全部有效内容(WAL 里还要再放一份):剩余磁盘要有「有效内容的两倍再加这个余量」。
    public static let compactDiskMargin: Int64 = 64 << 20

    // MARK: - File sizes (stat only)

    public struct FileSizes: Sendable, Equatable {
        public let database: Int64
        public let wal: Int64
        public init(database: Int64, wal: Int64) {
            self.database = database
            self.wal = wal
        }
    }

    /// 只 stat:数据库文件与同名 `-wal` 的大小,不存在记 0。
    public static func fileSizes(atPath path: String) -> FileSizes {
        func size(_ path: String) -> Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return FileSizes(database: size(path), wal: size(path + "-wal"))
    }

    /// 数据库所在卷此刻可用的字节数;读不出来给 nil(调用方按「不够」处理)。
    public static func availableDiskBytes(atPath path: String) -> Int64? {
        let directory = (path as NSString).deletingLastPathComponent
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory),
              let free = attributes[.systemFreeSize] as? NSNumber else { return nil }
        return free.int64Value
    }

    // MARK: - Page usage

    public struct PageUsage: Sendable, Equatable {
        public let pageSize: Int64
        public let pageCount: Int64
        public let freePages: Int64
        public var totalBytes: Int64 { pageSize * pageCount }
        public var freeBytes: Int64 { pageSize * freePages }
        public var liveBytes: Int64 { totalBytes - freeBytes }

        public init(pageSize: Int64, pageCount: Int64, freePages: Int64) {
            self.pageSize = pageSize
            self.pageCount = pageCount
            self.freePages = freePages
        }

        /// 值得压实:空闲页绝对量够大,且占文件的份额够高。
        public func worthCompacting(
            minimumFreeBytes: Int64 = SQLiteDiskReclaim.compactMinimumFreeBytes,
            minimumFreeShare: Double = SQLiteDiskReclaim.compactMinimumFreeShare
        ) -> Bool {
            guard totalBytes > 0 else { return false }
            return freeBytes >= minimumFreeBytes && Double(freeBytes) >= Double(totalBytes) * minimumFreeShare
        }
    }

    /// 三个 PRAGMA,都是 O(1)。读失败就抛:调用方不能把「读不到」当成「没有空闲页」。
    public static func pageUsage(in db: Database) throws -> PageUsage {
        PageUsage(
            pageSize: Int64(try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 4_096),
            pageCount: Int64(try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0),
            freePages: Int64(try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0)
        )
    }

    // MARK: - Write-ahead log

    public struct Checkpoint: Sendable, Equatable {
        /// 被读者或写者挡住,没能截断。
        public let blocked: Bool
        public let logFrames: Int
        public let checkpointedFrames: Int
        public var completed: Bool { !blocked && logFrames == checkpointedFrames }
    }

    /// 在写连接上设日志大小上限(逐连接的设置,所以要在做检查点的那条连接上设)。
    public static func applyJournalSizeLimit(on db: Database, bytes: Int64 = walLimitBytes) throws {
        try db.execute(sql: "PRAGMA journal_size_limit = \(bytes)")
    }

    /// 截断式检查点,返回 `PRAGMA wal_checkpoint(TRUNCATE)` 的三个数。被挡住(冻结视图、长读者)时
    /// `blocked == true`,立刻返回,等下一个时机。必须在写连接上、事务之外调用。
    ///
    /// 连接上设的忙等在这一句里不用:SQLite 等读者的时候一直攥着写锁,别的写入跟着等满整段忙等。
    /// 要等读者的调用方自己隔一会儿再来一次(`LibraryCatalog.truncateWriteAheadLogIfLarge`)。
    public static func truncateWAL(in db: Database, limitBytes: Int64 = walLimitBytes) throws -> Checkpoint {
        try applyJournalSizeLimit(on: db, bytes: limitBytes)
        let busyTimeout = try Int.fetchOne(db, sql: "PRAGMA busy_timeout") ?? 0
        defer { try? db.execute(sql: "PRAGMA busy_timeout = \(busyTimeout)") }
        try db.execute(sql: "PRAGMA busy_timeout = 0")
        guard let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") else {
            return Checkpoint(blocked: true, logFrames: 0, checkpointedFrames: 0)
        }
        let busy: Int = row[0]
        let log: Int = row[1]
        let done: Int = row[2]
        return Checkpoint(blocked: busy != 0, logFrames: max(0, log), checkpointedFrames: max(0, done))
    }

    public static func truncateWAL(on writer: some DatabaseWriter, limitBytes: Int64 = walLimitBytes) throws -> Checkpoint {
        try writer.writeWithoutTransaction { db in try truncateWAL(in: db, limitBytes: limitBytes) }
    }

    // MARK: - Compaction

    public enum CompactOutcome: Sendable, Equatable {
        /// 空闲页没到门槛,没动。
        case notNeeded(PageUsage)
        /// 剩余磁盘不够重写,没动(`available` 为 nil 表示读不出)。
        case skippedLowDisk(needed: Int64, available: Int64?)
        /// 压实了:前后各自的文件字节数(含检查点之后的结果)。
        case compacted(before: Int64, after: Int64, checkpoint: Checkpoint?)
    }

    /// 空闲页大且占比高、磁盘够用时 `VACUUM`,随后截断式检查点。`VACUUM` 重写有效内容,代价随有效内容走,
    /// WAL 模式下读者照常读。失败原样抛出:库文件没动(SQLite 自己回滚),下次再试。
    /// - Parameters:
    ///   - availableDiskBytes: 测试用的缝;不给就问系统。
    ///   - vacuum: 测试用的缝,默认真的 `VACUUM`。
    @discardableResult
    public static func compactIfWorthwhile(
        on writer: some DatabaseWriter,
        path: String,
        minimumFreeBytes: Int64 = compactMinimumFreeBytes,
        minimumFreeShare: Double = compactMinimumFreeShare,
        availableDiskBytes: (@Sendable () -> Int64?)? = nil,
        vacuum: (Database) throws -> Void = { try $0.execute(sql: "VACUUM") }
    ) throws -> CompactOutcome {
        let usage = try writer.read { db in try pageUsage(in: db) }
        guard usage.worthCompacting(minimumFreeBytes: minimumFreeBytes, minimumFreeShare: minimumFreeShare) else {
            return .notNeeded(usage)
        }
        let needed = usage.liveBytes * 2 + compactDiskMargin
        let available: Int64? = if let availableDiskBytes { availableDiskBytes() } else { Self.availableDiskBytes(atPath: path) }
        guard let available, available >= needed else {
            return .skippedLowDisk(needed: needed, available: available)
        }
        let before = fileSizes(atPath: path)
        let checkpoint: Checkpoint? = try writer.writeWithoutTransaction { db in
            try vacuum(db)
            // 压实本身成功:检查点失败不能把它算成失败。
            return try? truncateWAL(in: db)
        }
        let after = fileSizes(atPath: path)
        return .compacted(before: before.database + before.wal, after: after.database + after.wal, checkpoint: checkpoint)
    }
}

/// `.library-sync-<uuid>.json`:云端快照上传时的临时附件。进程在清理前死掉就永远留着,
/// 所以按年龄扫:名字完全对得上、普通文件、超过一天没改的才删。
public enum SnapshotStagingFileSweeper {
    public static let minimumAge: TimeInterval = 24 * 60 * 60

    static func isStagingName(_ name: String) -> Bool {
        let prefix = ".library-sync-"
        let suffix = ".json"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix),
              name.count > prefix.count + suffix.count else { return false }
        let middle = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        return middle.count == 36 && UUID(uuidString: middle) != nil
    }

    /// 返回删掉的文件名。读不了目录就抛:什么都没删。单个文件删失败只跳过。
    @discardableResult
    public static func sweep(
        in directory: URL, now: Date = Date(), minimumAge: TimeInterval = minimumAge,
        fileManager: FileManager = .default
    ) throws -> [String] {
        var removed: [String] = []
        for name in try fileManager.contentsOfDirectory(atPath: directory.path) where isStagingName(name) {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > minimumAge else { continue }
            if (try? fileManager.removeItem(at: url)) != nil { removed.append(name) }
        }
        return removed.sorted()
    }
}
