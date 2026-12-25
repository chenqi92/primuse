import Foundation
import GRDB
import os
import SQLite3

public enum LibraryCatalogError: Error, Equatable, Sendable {
    case corruptRow
    case unknownAudioFormat(String)
    /// GRDB 按 C 字符串绑定文本:含 U+0000 的歌曲或音乐源 id 存不进唯一键。
    case invalidIdentifier(String)
    case rowidOutOfRange(Int64)
    case cancelled
}

/// 曲库目录:`library-catalog.sqlite`,曲库的唯一真相。内存里只留有界的窗口。
///
/// 连接配置见 PLAN §4.1:WAL 连接池,每连接页缓存 ≤ 4 MiB,读连接 ≤ 2 个,
/// 256 MiB 映射读,大排序走临时文件。歌曲行事务 `synchronous=FULL`。
public final class LibraryCatalog: @unchecked Sendable {
    public let path: String
    let pool: DatabasePool
    /// 查询读哪里:实时目录读连接池本身;`frozenView()` 给的只读视图读那一刻的快照。
    /// 写入(含维护、离线状态表的读写)一律走 `pool`。
    let reader: any DatabaseReader
    /// 冻结视图的来源;实时目录自己为 nil。
    private let frozenFrom: LibraryCatalog?
    /// 这是 `frozenView()` 给的视图(查询看到的是冻结那一刻的目录)。
    public var isFrozenView: Bool { frozenFrom != nil }
    /// 实时目录。要长期留着句柄(维护记账等)时留它:留着冻结视图会一直拖住检查点,读到的也一直是旧的。
    public var live: LibraryCatalog { frozenFrom ?? self }
    let songListCache = LibrarySongListCache()
    struct SpokenWordTotalsMemo: Equatable {
        let revision: Int64
        let groupingGeneration: Int64
        let enabledSources: [Int64]
        let books: Int
        let chapters: Int
    }
    /// 打开以来各种整库遍历读过的行数,给日志与测试:自动任务有没有逐张歌单、逐个条目地反复走整库,看它就知道。
    let walkedRowCounts = OSAllocatedUnfairLock(initialState: LibraryCatalogWalkedRows())
    public var walkedRows: LibraryCatalogWalkedRows { walkedRowCounts.withLock { $0 } }
    let spokenWordTotalsMemo = OSAllocatedUnfairLock<SpokenWordTotalsMemo?>(initialState: nil)
    /// 换了文件夹标签之后重判到哪儿了(`LibraryCatalog+FolderTagKinds.swift`)。
    let folderTagProgress = OSAllocatedUnfairLock<FolderTagProgress?>(initialState: nil)
    private let groupingState = OSAllocatedUnfairLock(initialState: LibraryGroupingConfiguration())
    let writeWorkState = OSAllocatedUnfairLock(initialState: LibraryCatalogWriteWorkState())
    /// `bulkInsert` 跨批复用的整数引用与艺人解析结果(写事务串行,不会并发用)。
    let bulkLoadRefs = CatalogRefCache()
    let bulkLoadMemo = GroupingMaintenance.RowValueMemo()
    /// 打开时给每个连接追加的设置(只有测试给);之后另开的连接(索引验证用的那条)照样要执行。
    let connectionExtraPrepare: (@Sendable (Database) throws -> Void)?
    /// 按 id 读一行专用的只读连接,第一次用到时才打开(见 `pointRead`)。
    private let pointReaderLock = NSLock()
    private var pointReader: DatabaseQueue?
    /// 这次打开时因语言或系统版本变了而拆掉本地化排序索引的记录;没变则为 nil。给打开方写日志。
    public private(set) var localizedIndexDropAtOpen: LocalizedIndexDrop?
    /// 本进程里后台补建本地化排序索引累计花掉的毫秒数(几次让路加起来),给日志。
    let localizedRebuildSpent = OSAllocatedUnfairLock(initialState: 0.0)

    /// 分组派生当前用的 App 输入。`setGroupingConfiguration` 换掉并按需整库重建。
    public var groupingConfiguration: LibraryGroupingConfiguration {
        groupingState.withLock { $0 }
    }

    func replaceGroupingConfiguration(_ configuration: LibraryGroupingConfiguration) {
        groupingState.withLock { $0 = configuration }
    }

    enum MetaKey {
        static let schemaVersion = "schemaVersion"
        static let collationLocale = "collationLocale"
        static let collationSystem = "collationSystem"
        static let revision = "revision"
        static let generation = "generation"
        static let sortIndexesDeferred = "sortIndexesDeferred"
        /// 迁移后留到后台补建的排序索引还没建完(`buildPendingSortIndexes`)。
        static let sortIndexesPending = "sortIndexesPending"
        static let importState = "import.state"
        static let importCursorOrderKey = "import.cursor.orderKey"
        static let importCursorID = "import.cursor.id"
        static let importStoreRevision = "import.storeRevision"
        static let importedCount = "import.count"
        static let groupingFingerprint = "grouping.fingerprint"
        static let groupingRebuildPhase = "grouping.rebuild.phase"
        static let groupingRebuildCursor = "grouping.rebuild.cursor"
        static let groupingGeneration = "grouping.generation"
        static let frozenAt = "frozenView.at"
        /// 专辑的发行类别算齐了没有(`ReleaseCategoryState`)。
        static let releaseCategories = "releaseCategories"
        static let songsContentRevision = "songs.contentRevision"
        static let authoritative = "catalog.authoritative"
        static let migratedInSession = "catalog.migratedInSession"
        static let legacyFilesCleaned = "catalog.legacyFilesCleaned"
        /// 升级迁移完成(目录标为歌曲真相)的时刻,Unix 秒:退休的旧文件过了保留期才清。
        static let migratedAt = "catalog.migratedAt"
        /// 升级迁移完成时与旧库对不上的地方(有值:旧文件一直留着,不清)。
        static let upgradeDiscrepancy = "catalog.upgradeDiscrepancy"
        /// 目录文件损坏、当时又没有旧库可以导回来而从空目录重新开始的时刻,Unix 秒。歌要靠重新扫描补回来,
        /// 这期间「目录里没有这首歌」不能当成歌不在了(歌单成员、播放记录不照它清)。
        static let rebuiltAfterCorruptionAt = "catalog.rebuiltAfterCorruptionAt"
        /// 从空重新开始之后已经完整扫描并提交过一遍的源(JSON 数组),与上面那个记号一起清。
        static let refilledSourceIDs = "catalog.refilledSourceIDs"
    }

    /// 专辑的发行类别(`album.releaseTitleFlags` + `albumSourceStat.releaseFlags`)此刻的状态。新写的专辑行
    /// (增量维护、整库重建)总是带着算好的值;只有从 v3 升上来时已经在的那些要补。
    enum ReleaseCategoryState: Equatable {
        /// 每张专辑都算好了:读它的界面可以只问目录。
        case complete
        /// 还在补:专辑键大于 `after` 的还没补(按键从小到大补,中断后从这里接着)。
        case backfill(after: Int64)

        init?(metaValue: String?) {
            guard let metaValue else { return nil }
            if metaValue == "complete" { self = .complete; return }
            guard metaValue.hasPrefix("backfill:"), let key = Int64(metaValue.dropFirst(9)) else { return nil }
            self = .backfill(after: key)
        }

        var metaValue: String {
            switch self {
            case .complete: "complete"
            case .backfill(let key): "backfill:\(key)"
            }
        }
    }

    /// 打开(不存在就新建)目录。打开只做迁移检查与 meta 读取,与曲库大小无关;
    /// 系统语言或系统版本与建索引时不同时拆掉本地化排序索引、记成待建(后台补建,打开不等它)。
    public convenience init(
        path: String, locale: Locale = .current,
        systemVersion: String = ProcessInfo.processInfo.operatingSystemVersionString
    ) throws {
        try self.init(path: path, locale: locale, systemVersion: systemVersion, extraPrepare: nil)
    }

    /// `extraPrepare`:只给测试用,在每个连接上排在 GRDB 自带设置之后执行(例如换掉本地化比较,造出内部不一致的索引)。
    init(
        path: String, locale: Locale, systemVersion: String,
        extraPrepare: (@Sendable (Database) throws -> Void)?
    ) throws {
        self.path = path
        connectionExtraPrepare = extraPrepare
        var configuration = Configuration()
        configuration.label = "Primuse library catalog"
        configuration.busyMode = .timeout(5)
        configuration.maximumReaderCount = LibraryScale.maximumReaderCount
        configuration.prepareDatabase { db in
            try db.execute(sql: """
                PRAGMA cache_size = -\(LibraryScale.connectionCacheKiB);
                PRAGMA temp_store = FILE;
                PRAGMA mmap_size = \(LibraryScale.mmapSize);
                PRAGMA threads = \(LibraryCatalogSchema.sorterThreads);
                PRAGMA journal_size_limit = \(SQLiteDiskReclaim.walLimitBytes);
                """)
            Self.traceSlowStatements(on: db, connection: "pool")
        }
        if let extraPrepare { configuration.prepareDatabase(extraPrepare) }
        pool = try DatabasePool(path: path, configuration: configuration)
        reader = pool
        frozenFrom = nil
        try pool.writeWithoutTransaction { db in
            // 打开多半在主线程上:上次留下几百 MB 日志时,这里随便提交一笔小改动就会顺手把整个日志写回库文件。
            // 打开期间先不做,交给打开之后的第一笔写入(在目录自己的工作队列上)。
            try db.execute(sql: "PRAGMA synchronous = FULL; PRAGMA wal_autocheckpoint = 0")
        }
        var migrator = DatabaseMigrator()
        LibraryCatalogSchema.registerMigrations(in: &migrator)
        try migrator.migrate(pool)
        localizedIndexDropAtOpen = try pool.write { db -> LocalizedIndexDrop? in
            if try Self.metaValue(MetaKey.schemaVersion, in: db) == nil {
                try Self.setMeta(MetaKey.schemaVersion, String(LibraryCatalogSchema.schemaVersion), in: db)
                // 新建的空目录按默认输入算是已分好组;此后每次 `apply` 增量维护。
                try Self.setMeta(MetaKey.groupingFingerprint, LibraryGroupingConfiguration().fingerprint, in: db)
            }
            let identifier = locale.identifier
            let stored = try Self.metaValue(MetaKey.collationLocale, in: db)
            let storedSystem = try Self.metaValue(MetaKey.collationSystem, in: db)
            var dropped: LocalizedIndexDrop?
            if stored == nil {
                try Self.setMeta(MetaKey.collationLocale, identifier, in: db)
                try Self.setMeta(MetaKey.collationSystem, systemVersion, in: db)
                // 新建的空目录没有可验证的:直接记成这个身份下已验证,不必为它排一次后台验证。
                try Self.markLocalizedIndexesVerifiedIfEmpty(in: db)
                try Self.markMatchKeysVerifiedIfEmpty(in: db)
            } else if stored != identifier || storedSystem != systemVersion {
                // GRDB 的本地化比较跟随当前语言,也跟随系统自带的排序数据:换了语言、升级了系统(或者这份目录是
                // 还没记系统版本的旧版建的),索引里的先后都要重排。不重排,之后往这些索引里增删行会报
                // "database disk image is malformed"(真机:27.2 上建的目录到 27.3 上整库导入失败)。
                // 这里只拆不建:`REINDEX` 在 18 万首的库上要在主线程上占 9 秒多、写 500 MB(打开目录的是启动路径),
                // 而拆索引不调用比较器,只把页挂回空闲链。拆掉之后「没有一条索引是按旧排序建的」立刻成立,新的身份与「待建」记号和
                // 拆索引在同一个事务里提交:被杀就整个回滚,下次打开再来一遍;提交了,下次打开不再拆,
                // 缺的索引由后台一条一条补(`buildPendingSortIndexes`,每条一个事务,补到哪算到哪)。
                // 没补齐之前依赖这些索引的查询照样给出正确的先后,只是整表排序(见 `sortIndexIsAvailable`)。
                let startedAt = ProcessInfo.processInfo.systemUptime
                // 只是小版本升级:已经判定「这个曲库里的名字排不出一致先后」的索引带到新身份下,不重建。
                let unfit = try Self.unfitIndexNames(
                    afterChangingTo: identifier, systemVersion: systemVersion, in: db
                )
                let count = try Self.dropLocalizedIndexes(in: db)
                // 其余的隔离与「已验证」记号都是按旧身份记的:新身份下这些索引重新有一次机会(补建之后再验证一遍)。
                try Self.clearIndexQuarantine(in: db)
                try Self.setMeta(MetaKey.sortIndexesPending, "1", in: db)
                try Self.setMeta(MetaKey.collationLocale, identifier, in: db)
                try Self.setMeta(MetaKey.collationSystem, systemVersion, in: db)
                if !unfit.isEmpty { try Self.quarantineIndexes(unfit, in: db) }
                dropped = LocalizedIndexDrop(
                    droppedCount: count,
                    keptOut: unfit,
                    previous: "\(stored ?? "-") / \(storedSystem ?? "-")",
                    current: "\(identifier) / \(systemVersion)",
                    milliseconds: (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
                )
            }
            if try Self.metaValue(MetaKey.sortIndexesDeferred, in: db) == "1",
               try Self.metaValue(MetaKey.importState, in: db) != "running" {
                // 打开要快:建索引慢的那几条排序索引不在这里建,记成待建,由后台补。本地化的索引一条也不在这里建
                // (标题那条也一样:`includingLocalizedIndexes: false`),缺的由 `notePendingSortIndexes` 记成待建。
                try LibraryCatalogSchema.createDeferredIndexes(
                    db, includingBackgroundSortIndexes: false, includingLocalizedIndexes: false
                )
                try Self.setMeta(MetaKey.sortIndexesDeferred, "0", in: db)
                try Self.notePendingSortIndexes(in: db)
            }
            // 标题排序的二进制键索引:缺的记成待建(后台补建),旧的 `song_sort_title` 在新的已经在时拆掉。
            try Self.dropLegacyTitleIndexIfSuperseded(in: db)
            try Self.noteKeyedTitleIndexPendingIfMissing(in: db)
            // 专辑墙、艺人列表的键列:缺的补上(几乎不花时间),空表当场切换,有数据的留给后台补键。
            try Self.ensureNameSortKeys(in: db)
            // 专辑版本列:同样在迁移器之外补(见 `LibraryCatalogSchema.ensureAlbumVersionColumn`)。
            try LibraryCatalogSchema.ensureAlbumVersionColumn(in: db)
            // 逐首的账改了的流水:同样在迁移器之外。
            try Self.ensureInspectionFeed(in: db)
            return dropped
        }
        try pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_autocheckpoint = 1000") }
    }

    private init(frozenFrom base: LibraryCatalog, snapshot: DatabaseSnapshotPool) {
        path = base.path
        connectionExtraPrepare = base.connectionExtraPrepare
        pool = base.pool
        reader = snapshot
        frozenFrom = base
        replaceGroupingConfiguration(base.groupingConfiguration)
    }

    /// 此刻目录的只读视图:查询一直看到冻结那一刻的样子,哪怕实时目录随后在整库重建分组、对账。
    /// 写仍落到实时目录。视图持有一个 WAL 快照,检查点越不过它,用完就放掉(不再引用即可)。
    public func frozenView() throws -> LibraryCatalog {
        // SQLite 只在 WAL 里已经写过事务时才取得到快照(刚打开的目录 WAL 是空的):先记一笔不动内容的 meta。
        try pool.write { db in
            try Self.setMeta(MetaKey.frozenAt, String(Date().timeIntervalSince1970), in: db)
        }
        return LibraryCatalog(frozenFrom: self, snapshot: try pool.makeSnapshotPool())
    }

    /// 上次的整库分组重建没做完(各表此刻是新旧混着的):这时冻结出来的视图不一致,不能给读者。
    public var groupingRebuildInProgress: Bool {
        get throws { try pool.read { db in try Self.metaValue(MetaKey.groupingRebuildPhase, in: db) != nil } }
    }

    /// 前后台切换、内存告警时调用:放掉各连接的页缓存。
    public func releaseMemory() {
        songListCache.removeAll()
        spokenWordTotalsMemo.withLock { $0 = nil }
        pool.releaseMemory()
        live.pointReaderLock.withLock { live.pointReader }?.releaseMemory()
    }

    /// 关闭底层数据库连接池与按 id 专用读连接,供目录停止或临时读取结束时立即释放文件句柄。
    public func close() {
        songListCache.removeAll()
        spokenWordTotalsMemo.withLock { $0 = nil }
        let point = live.pointReaderLock.withLock { () -> DatabaseQueue? in
            let current = live.pointReader
            live.pointReader = nil
            return current
        }
        try? point?.close()
        try? reader.close()
        if !isFrozenView {
            try? pool.close()
        }
    }

    /// 在按 id 读专用的那个连接上读实时目录。主线程上按 id 读一首不排在连接池后面:池里的读连接
    /// (`maximumReaderCount` 个)都被整库排序、遍历占着时,排队要等上一整趟查询。
    /// 只给读歌曲行本身(`song` 与 `source` 两张表)的查询用:冻结视图存在期间这里读到的仍是实时目录,
    /// 歌曲行照样对(那之后的改动都在待写登记里),分组派生的各表可能正重建到一半,不能经这里读。
    func pointRead<T>(_ body: (Database) throws -> T) throws -> T {
        let base = live
        let queue = try base.pointReaderLock.withLock { () throws -> DatabaseQueue in
            if let existing = base.pointReader { return existing }
            var configuration = Configuration()
            configuration.readonly = true
            configuration.busyMode = .timeout(5)
            configuration.label = "Primuse library catalog by-id reads"
            configuration.prepareDatabase { db in
                try db.execute(sql: """
                    PRAGMA cache_size = -\(LibraryScale.pointReaderCacheKiB);
                    PRAGMA mmap_size = \(LibraryScale.mmapSize);
                    """)
                Self.traceSlowStatements(on: db, connection: "by-id")
            }
            let opened = try DatabaseQueue(path: base.path, configuration: configuration)
            base.pointReader = opened
            return opened
        }
        return try queue.read(body)
    }

    /// 按 id 取一张专辑、一位艺人这类只碰几行的读:平时也走那个专用的连接;这是冻结视图时读冻结那一刻的
    /// 各表(实时目录的分组表可能正重建到一半),经它自己的读连接。
    func pointReadOfGrouping<T>(_ body: (Database) throws -> T) throws -> T {
        if isFrozenView { return try reader.read(body) }
        return try pointRead(body)
    }

    /// 歌曲内容修订号:每次 `apply` 有改动就递增。
    public func revision() throws -> Int64 {
        try reader.read { db in try Self.revision(in: db) }
    }

    public func collationLocaleIdentifier() throws -> String? {
        try reader.read { db in try Self.metaValue(MetaKey.collationLocale, in: db) }
    }

    /// 建(或上次重排)本地化排序索引时的系统版本;没记过的旧目录是 nil。
    public func collationSystemVersion() throws -> String? {
        try reader.read { db in try Self.metaValue(MetaKey.collationSystem, in: db) }
    }

    /// 打开时因语言或系统版本变了拆掉本地化排序索引的记录,给日志(不含个人数据:语言标识与系统版本串)。
    public struct LocalizedIndexDrop: Sendable, Equatable {
        /// 真正拆掉的索引条数(导入中途被杀的库里它们本来就不在,可以是 0)。
        public let droppedCount: Int
        /// 早就判定在这个曲库里不可用、升级之后也不重建的索引名。
        public let keptOut: [String]
        /// 旧的语言标识 / 系统版本。
        public let previous: String
        /// 新的语言标识 / 系统版本。
        public let current: String
        /// 拆索引那个事务花的毫秒数。
        public let milliseconds: Double
    }

    /// 把所有用本地化排序规则的索引拆掉(`LibraryCatalogSchema.localizedIndexes`),返回真正拆掉的条数。
    /// 在调用方的写事务里做。登记之外还有索引定义里带这些规则的(以后有人加了索引忘记登记),退回去对
    /// 那几个规则做 `REINDEX`:不能留下一条按旧排序建的索引。
    static func dropLocalizedIndexes(in db: Database) throws -> Int {
        let existing = try Set(String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'"))
        var dropped = 0
        for index in LibraryCatalogSchema.localizedIndexes where existing.contains(index.name) {
            try db.execute(sql: "DROP INDEX IF EXISTS \(index.name)")
            dropped += 1
        }
        // 旧版的标题索引已不在登记表里,但旧版建的目录里还有它:同样按旧排序建的,一并拆。
        if try dropLegacyTitleIndex(in: db) { dropped += 1 }
        // 专辑墙、艺人列表的旧索引(`album_title`、`artist_name`)同理:不再补建,切换之后墙走键的索引。
        dropped += try dropLegacyNameIndexes(in: db)
        let definitions = try String.fetchAll(
            db, sql: "SELECT sql FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL"
        )
        for collation in LibraryCatalogSchema.systemDependentCollations {
            guard definitions.contains(where: { $0.contains(collation) }) else { continue }
            try db.execute(sql: "REINDEX \(collation)")
        }
        return dropped
    }

    /// 这个连接池现在的 SQLite 页缓存占用(字节),给诊断日志与规模测试。
    public func sqliteMemoryUsed() -> Int64 {
        Int64(sqlite3_memory_used())
    }

    // MARK: - Meta

    static func metaValue(_ key: String, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM catalogMeta WHERE key = ?", arguments: [key])
    }

    static func setMeta(_ key: String, _ value: String, in db: Database) throws {
        try db.execute(
            sql: "INSERT INTO catalogMeta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [key, value]
        )
    }

    static func removeMeta(_ key: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM catalogMeta WHERE key = ?", arguments: [key])
    }

    static func revision(in db: Database) throws -> Int64 {
        try metaValue(MetaKey.revision, in: db).flatMap(Int64.init) ?? 0
    }

    /// `discoveryRelevant`:这次写动没动推荐特征表读的东西(R2,`LibraryCatalog+DiscoveryRevision`)。拿不准的一律 true。
    /// `albumCreditRelevant`:动没动专辑艺术家判定读的东西(`albumCreditVerdictStamp`),同样拿不准的一律 true。
    @discardableResult
    static func bumpRevision(
        in db: Database, discoveryRelevant: Bool = true, albumCreditRelevant: Bool = true
    ) throws -> Int64 {
        let previous = try revision(in: db)
        let next = previous &+ 1
        try setMeta(MetaKey.revision, String(next), in: db)
        // 标题主体的键随修订号接力(见 `LibraryCatalog+MatchKeys.swift`):旧版的写不做这一步,记号就对不上。
        try advanceMatchKeyChain(previous: previous, next: next, in: db)
        try noteInputRevision(MetaKey.discoveryRevision, previous: previous, next: next, relevant: discoveryRelevant, in: db)
        try noteInputRevision(MetaKey.albumCreditRevision, previous: previous, next: next, relevant: albumCreditRelevant, in: db)
        return next
    }

    static func songsContentRevision(in db: Database) throws -> Int64 {
        try metaValue(MetaKey.songsContentRevision, in: db).flatMap(Int64.init) ?? 0
    }

    @discardableResult
    static func bumpSongsContentRevision(in db: Database) throws -> Int64 {
        let next = (try songsContentRevision(in: db)) &+ 1
        try setMeta(MetaKey.songsContentRevision, String(next), in: db)
        return next
    }

    @discardableResult
    static func seedSongsContentRevision(_ minimum: Int64, in db: Database) throws -> Int64 {
        let current = try songsContentRevision(in: db)
        let next = max(current, minimum)
        if next > current {
            try setMeta(MetaKey.songsContentRevision, String(next), in: db)
        }
        return next
    }

    static func rowid32(_ value: Int64) throws -> Int32 {
        guard let rowid = Int32(exactly: value) else { throw LibraryCatalogError.rowidOutOfRange(value) }
        return rowid
    }
}
