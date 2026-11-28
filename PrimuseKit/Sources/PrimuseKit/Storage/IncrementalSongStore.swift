import Foundation
import GRDB

/// Device-local canonical storage for library songs.
///
/// `library-cache.json` keeps the non-song library state; transfers to iCloud
/// and Apple TV export the songs from memory. This store makes normal
/// scan/backfill persistence proportional to the changed rows. Song payloads
/// are encoded individually so adding two files to a large library does not
/// encode every existing song.
public final class IncrementalSongStore: @unchecked Sendable {
    private static let authoritativeKey = "songs-authoritative"
    private static let contentRevisionKey = "songs-content-revision"
    private static let completedMigrationVersionKey = "songs-migration-version"

    /// 变更流水(`librarySongChangeJournal`):`apply` 每改一行就在同一个事务里记一条(修订号、做了什么、哪个 id)。
    /// 曲库目录落在这个库后面时(两边不是同一个事务,进程在两次提交之间被杀)据此只补改过的行,不必
    /// 把整个库对一遍。目录记下自己镜像到的修订号之后,不超过它的记录在下一次 `apply` 时删掉。
    public enum ChangeJournal {
        static let table = "librarySongChangeJournal"
        /// 流水从哪个修订号之后是完整的:修订号比它大的每一次改动都有记录。整份替换、流水超限清空、
        /// 剪掉已镜像的记录都会把它往后推;目录镜像到的修订号比它还早时流水接不上,只能整库对账。
        static let floorKey = "songs-change-journal-floor"
        /// 记录条数的上限。超了就整张清空、把起点推到眼下(之后只能整库对账):流水不该长成整库规模。
        public static let capacity = 50_000

        enum Kind: Int {
            case rename = 0
            case delete = 1
            case upsert = 2
            /// 修订号进了、一行都没动(头一回把旧库标成作数):只占一条,流水才不缺这个修订号。
            case marker = 3
        }
    }

    private let database: DatabaseQueue
    private let encoder: JSONEncoder
    private let journalLock = NSLock()
    /// 目录已经镜像到的修订号里最新的那个,等下一次 `apply` 顺手把不超过它的流水删掉。
    private var mirroredRevisionAwaitingPrune: Int64?

    public init(path: String) throws {
        var configuration = Configuration()
        configuration.label = "Primuse incremental song store"
        configuration.journalMode = .wal
        database = try DatabaseQueue(path: path, configuration: configuration)
        // GRDB defaults WAL connections to NORMAL. Cursor commits must remain
        // durable even after a power loss, just as they were in rollback mode.
        try database.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA synchronous = FULL")
        }

        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys

        try migrate()
        // 装载按 orderKey 顺序读整库, 增量写入要取 MAX(orderKey)。没有这条索引时
        // 前者每次启动都把所有行连同负载写进临时文件排序(几十万首要写几百 MB,
        // 磁盘紧张时直接读失败), 后者每批写入都扫全表。建不出来(比如磁盘满)
        // 也照常可用, 只是照旧慢, 下次打开再建。
        try? database.write { db in
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS librarySongRecords_on_orderKey_id
                ON librarySongRecords(orderKey, id)
                """)
        }
    }

    private func migrate() throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_incremental_songs") { db in
            try db.create(table: "librarySongRecords") { table in
                table.primaryKey("id", .text)
                table.column("sourceID", .text).notNull().indexed()
                table.column("orderKey", .integer).notNull()
                table.column("payload", .blob).notNull()
            }
            try db.create(table: "libraryStoreMetadata") { table in
                table.primaryKey("key", .text)
                table.column("value", .text).notNull()
            }
        }
        migrator.registerMigration("v2_change_journal") { db in
            try db.execute(sql: """
                CREATE TABLE \(ChangeJournal.table) (
                    sequence INTEGER PRIMARY KEY,
                    revision INTEGER NOT NULL,
                    kind INTEGER NOT NULL,
                    id TEXT NOT NULL,
                    newID TEXT
                )
                """)
            // 这之前的改动没有记录:流水从眼下的修订号起算。
            let revision = try Self.metadataValue(forKey: Self.contentRevisionKey, in: db).flatMap(Int64.init) ?? 0
            try Self.setMetadataValue(String(revision), forKey: ChangeJournal.floorKey, in: db)
        }
        try migrator.migrate(database)
    }

    /// 退到后台、内存告警时放掉这个连接的页缓存(SQLite 用到哪页重读哪页)。等手上的读写做完才放得掉,
    /// 调用方在主线程外调。
    public func releaseMemory() {
        database.releaseMemory()
    }

    /// 曲库目录已经是修订号 `revision` 的样子:不超过它的流水用不着了,下一次 `apply` 时删掉。各线程都可以调用。
    public func noteCatalogMirrored(revision: Int64) {
        journalLock.withLock {
            mirroredRevisionAwaitingPrune = max(mirroredRevisionAwaitingPrune ?? revision, revision)
        }
    }

    /// 流水里现在有多少条、从哪个修订号之后是完整的(测试与诊断)。
    public func changeJournalState() throws -> (entryCount: Int, floor: Int64) {
        try database.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT count(*) FROM \(ChangeJournal.table)") ?? 0,
                try Self.metadataValue(forKey: ChangeJournal.floorKey, in: db).flatMap(Int64.init) ?? 0
            )
        }
    }

    /// A fresh database is intentionally different from an authoritative empty
    /// library. The distinction lets the app import an existing JSON snapshot
    /// exactly once without resurrecting deleted songs on later launches.
    public func isAuthoritative() throws -> Bool {
        try startupState().isAuthoritative
    }

    /// Cheap metadata used to validate the disposable binary launch cache
    /// without decoding every song row first.
    public func startupState() throws -> IncrementalSongStoreStartupState {
        try database.read(Self.startupState(in:))
    }

    fileprivate static func startupState(in db: Database) throws -> IncrementalSongStoreStartupState {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT key, value FROM libraryStoreMetadata WHERE key IN (?, ?, ?)",
            arguments: [
                Self.authoritativeKey,
                Self.contentRevisionKey,
                Self.completedMigrationVersionKey,
            ]
        )
        let values = Dictionary(uniqueKeysWithValues: rows.compactMap { row -> (String, String)? in
            guard let key: String = row["key"], let value: String = row["value"] else {
                return nil
            }
            return (key, value)
        })
        return IncrementalSongStoreStartupState(
            isAuthoritative: values[Self.authoritativeKey] == "1",
            contentRevision: Int64(values[Self.contentRevisionKey] ?? "") ?? 0,
            completedMigrationVersion: Int(values[Self.completedMigrationVersionKey] ?? "") ?? 0
        )
    }

    public func loadSongs() throws -> [Song] {
        // 边读边解码: 先把全部负载读成 [Data] 再解码, 二十多万首时要多占近 200MB。
        // 读游标只能串行, 解码是纯 CPU 活: 每攒一小批就分到多个核上解码,
        // 同时在手的负载只有一批(几 MB)。
        try database.read { db in
            var songs: [Song] = []
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySongRecords") ?? 0
            songs.reserveCapacity(count)
            let payloads = try Data.fetchCursor(db, sql: Self.loadSongsSQL)
            var batch: [Data] = []
            batch.reserveCapacity(Self.decodeBatchSize)
            // 每批解码完就把重复的字段并成一份, 峰值不会先涨到整库各存一份。
            var interner = SongStringInterner()
            func appendDecoded(_ decoded: [Song]) {
                var decoded = decoded
                for index in decoded.indices { interner.intern(&decoded[index]) }
                songs.append(contentsOf: decoded)
            }
            while let payload = try payloads.next() {
                batch.append(payload)
                if batch.count == Self.decodeBatchSize {
                    appendDecoded(try Self.decodeSongs(batch))
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty {
                appendDecoded(try Self.decodeSongs(batch))
            }
            return songs
        }
    }

    static let loadSongsSQL = "SELECT payload FROM librarySongRecords ORDER BY orderKey ASC, id ASC"

    /// The plan SQLite picks for `loadSongs()` (tests).
    func loadSongsQueryPlan() throws -> [String] {
        try database.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + Self.loadSongsSQL).map { $0["detail"] as String }
        }
    }

    static let decodeBatchSize = 4_096
    private static let minimumSliceSize = 256

    /// 按原顺序返回; 出错时抛的是顺序上第一条坏行的错误, 与逐条解码一致。
    static func decodeSongs(_ payloads: [Data]) throws -> [Song] {
        let sliceCount = min(
            max(1, ProcessInfo.processInfo.activeProcessorCount),
            max(1, payloads.count / minimumSliceSize)
        )
        let sliceSize = (payloads.count + sliceCount - 1) / sliceCount
        let results = DecodedSlices(count: sliceCount)
        DispatchQueue.concurrentPerform(iterations: sliceCount) { slice in
            let start = slice * sliceSize
            let end = min(payloads.count, start + sliceSize)
            // JSONDecoder 是引用类型, 每片各用一个, 不跨线程共享。
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var songs: [Song] = []
            songs.reserveCapacity(max(0, end - start))
            do {
                for index in start..<max(start, end) {
                    songs.append(try decoder.decode(Song.self, from: payloads[index]))
                }
                results.store(.success(songs), at: slice)
            } catch {
                results.store(.failure(error), at: slice)
            }
        }
        var songs: [Song] = []
        songs.reserveCapacity(payloads.count)
        for result in results.take() {
            songs.append(contentsOf: try result.get())
        }
        return songs
    }

    /// 每个下标只由一个解码片写一次, `concurrentPerform` 返回后才读。
    /// 槽位是一次性分配的裸内存: 并发写同一个数组属性会触发独占访问检查。
    private final class DecodedSlices: @unchecked Sendable {
        private let count: Int
        private let slots: UnsafeMutablePointer<Result<[Song], Error>?>

        init(count: Int) {
            self.count = count
            slots = .allocate(capacity: count)
            slots.initialize(repeating: nil, count: count)
        }

        deinit {
            slots.deinitialize(count: count)
            slots.deallocate()
        }

        func store(_ result: Result<[Song], Error>, at index: Int) {
            slots[index] = result
        }

        func take() -> [Result<[Song], Error>] {
            (0..<count).map { slots[$0] ?? .success([]) }
        }
    }

    /// Seeds or replaces the canonical table in one transaction. Used only for
    /// first migration and for an explicitly downloaded external snapshot.
    @discardableResult
    public func replaceAll(with songs: [Song], snapshotImportID: String? = nil) throws -> Int64 {
        try database.write { db in
            let insert = try db.makeStatement(sql: """
                INSERT INTO librarySongRecords (id, sourceID, orderKey, payload) VALUES (?, ?, ?, ?)
                """)
            try db.execute(sql: "DELETE FROM librarySongRecords")
            for (index, song) in songs.enumerated() {
                try insert.execute(arguments: [song.id, song.sourceID, Int64(index), try encoder.encode(song)])
            }
            try Self.markAuthoritative(in: db)
            if let snapshotImportID {
                try Self.setMetadataValue(snapshotImportID, forKey: "last-snapshot-import", in: db)
            }
            let revision = try Self.bumpContentRevision(in: db)
            // 整份换过:之前的流水作废,行序也换了,目录只能重新导入。流水从这个修订号重新起算。
            try Self.resetChangeJournal(floor: revision, in: db)
            return revision
        }
    }

    #if DEBUG
    /// 测试:接下来这么多次 `apply` 直接失败(像磁盘写不进那样),看写入链与恢复怎么接上。
    public nonisolated(unsafe) static var applyFailuresForTesting = 0
    #endif

    public func lastSnapshotImportID() throws -> String? {
        try database.read { db in
            try Self.metadataValue(forKey: "last-snapshot-import", in: db)
        }
    }

    /// Applies a completed in-memory mutation atomically. Existing rows retain
    /// their stable order; genuinely new rows are appended in input order.
    @discardableResult
    /// `renaming`(旧 id → 新 id)先做:歌只是换了 id(改标签后身份变了),行留在原来的库内位置
    /// (沿用 `orderKey`)。新 id 已在库里时不改名,旧行照常按 `deletingIDs` 删。之后才删、才写。
    public func apply(upserts: [Song], deletingIDs: Set<String> = [], renaming: [String: String] = [:]) throws -> Int64 {
        guard !upserts.isEmpty || !deletingIDs.isEmpty || !renaming.isEmpty else {
            return try startupState().contentRevision
        }
        #if DEBUG
        if Self.applyFailuresForTesting > 0 { Self.applyFailuresForTesting -= 1; throw CocoaError(.fileWriteUnknown) }
        #endif
        let mirrored = journalLock.withLock { () -> Int64? in
            defer { mirroredRevisionAwaitingPrune = nil }
            return mirroredRevisionAwaitingPrune
        }
        return try database.write { db in
            var changed = false
            // 这一次真做了的改名与真写了的行(流水只记这些);要删的 id 照请求记,不在库里的那几个重放时也是空删。
            var journaledRenames: [(from: String, to: String)] = []
            var journaledUpsertIDs: [String] = []
            if !renaming.isEmpty {
                let renameDecoder = JSONDecoder()
                renameDecoder.dateDecodingStrategy = .iso8601
                for (oldID, newID) in renaming.sorted(by: { $0.key < $1.key }) where oldID != newID {
                    let taken = try Bool.fetchOne(
                        db, sql: "SELECT EXISTS (SELECT 1 FROM librarySongRecords WHERE id = ?)", arguments: [newID]
                    ) ?? false
                    guard !taken,
                          let payload = try Data.fetchOne(
                              db, sql: "SELECT payload FROM librarySongRecords WHERE id = ?", arguments: [oldID]
                          ) else { continue }
                    // 负载里也带着 id:一起改,读回来才是新 id(调用方不再 upsert 时也对)。
                    var song = try renameDecoder.decode(Song.self, from: payload)
                    song.id = newID
                    try db.execute(
                        sql: "UPDATE librarySongRecords SET id = ?, payload = ? WHERE id = ?",
                        arguments: [newID, try encoder.encode(song), oldID]
                    )
                    changed = true
                    journaledRenames.append((oldID, newID))
                }
            }
            if !deletingIDs.isEmpty {
                let ids = Array(deletingIDs)
                for chunkStart in stride(from: 0, to: ids.count, by: 500) {
                    let chunk = Array(ids[chunkStart..<min(chunkStart + 500, ids.count)])
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    try db.execute(
                        sql: "DELETE FROM librarySongRecords WHERE id IN (\(placeholders))",
                        arguments: StatementArguments(chunk)
                    )
                    changed = changed || db.changesCount > 0
                }
            }

            var nextOrderKey: Int64?
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            for song in upserts {
                let encoded = try encoder.encode(song)
                let existing = try Row.fetchOne(
                    db,
                    sql: "SELECT sourceID, orderKey, payload FROM librarySongRecords WHERE id = ?",
                    arguments: [song.id]
                )
                if let existing, existing["sourceID"] as String == song.sourceID {
                    let payload: Data = existing["payload"]
                    if payload == encoded { continue }
                    // Older rows used unordered JSON keys. Compare their
                    // persisted values without rewriting the library on upgrade.
                    if let previous = try? decoder.decode(Song.self, from: payload),
                       try encoder.encode(previous) == encoded { continue }
                }
                let orderKey: Int64
                if let existing {
                    orderKey = existing["orderKey"]
                } else {
                    if nextOrderKey == nil {
                        nextOrderKey = (try Int64.fetchOne(
                            db, sql: "SELECT MAX(orderKey) FROM librarySongRecords"
                        ) ?? -1) + 1
                    }
                    orderKey = nextOrderKey!
                    nextOrderKey = orderKey + 1
                }
                try db.execute(
                    sql: """
                        INSERT INTO librarySongRecords (id, sourceID, orderKey, payload)
                        VALUES (?, ?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET
                            sourceID = excluded.sourceID,
                            payload = excluded.payload
                    """,
                    arguments: [song.id, song.sourceID, orderKey, encoded]
                )
                changed = true
                journaledUpsertIDs.append(song.id)
            }
            if try Self.metadataValue(forKey: Self.authoritativeKey, in: db) != "1" {
                try Self.markAuthoritative(in: db)
                changed = true
            }
            guard changed else {
                // 什么都没变就不推修订号,也不记流水;等着剪的那个修订号留给下一次。
                if let mirrored { noteCatalogMirrored(revision: mirrored) }
                return try Self.metadataValue(forKey: Self.contentRevisionKey, in: db)
                    .flatMap(Int64.init) ?? 0
            }
            let revision = try Self.bumpContentRevision(in: db)
            try Self.appendToChangeJournal(
                revision: revision, renames: journaledRenames, deletingIDs: deletingIDs,
                upsertIDs: journaledUpsertIDs, prunableThrough: mirrored, in: db
            )
            return revision
        }
    }

    /// 同一个事务里:先删掉目录已经镜像过的记录,再按「改名、删除、写入」的先后(与这一次做的顺序相同)
    /// 记下这个修订号里做的事;超过上限就整张清空,流水从这个修订号重新起算。
    private static func appendToChangeJournal(
        revision: Int64,
        renames: [(from: String, to: String)],
        deletingIDs: Set<String>,
        upsertIDs: [String],
        prunableThrough mirrored: Int64?,
        in db: Database
    ) throws {
        if let mirrored {
            try db.execute(sql: "DELETE FROM \(ChangeJournal.table) WHERE revision <= ?", arguments: [mirrored])
            let floor = try metadataValue(forKey: ChangeJournal.floorKey, in: db).flatMap(Int64.init) ?? 0
            if mirrored > floor { try setMetadataValue(String(mirrored), forKey: ChangeJournal.floorKey, in: db) }
        }
        let insert = try db.cachedStatement(sql: """
            INSERT INTO \(ChangeJournal.table) (revision, kind, id, newID) VALUES (?, ?, ?, ?)
            """)
        for rename in renames {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.rename.rawValue, rename.from, rename.to])
        }
        for id in deletingIDs.sorted() {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.delete.rawValue, id, nil])
        }
        for id in upsertIDs {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.upsert.rawValue, id, nil])
        }
        if renames.isEmpty, deletingIDs.isEmpty, upsertIDs.isEmpty {
            try insert.execute(arguments: [revision, ChangeJournal.Kind.marker.rawValue, "", nil])
        }
        // 记录只从旧的那一头删,序号一直连着:最新的减最旧的就是条数。
        guard let oldest = try Int64.fetchOne(
            db.cachedStatement(sql: "SELECT min(sequence) FROM \(ChangeJournal.table)")
        ) else { return }
        if db.lastInsertedRowID - oldest + 1 > Int64(ChangeJournal.capacity) {
            try resetChangeJournal(floor: revision, in: db)
        }
    }

    private static func resetChangeJournal(floor: Int64, in db: Database) throws {
        try db.execute(sql: "DELETE FROM \(ChangeJournal.table)")
        try setMetadataValue(String(floor), forKey: ChangeJournal.floorKey, in: db)
    }

    /// Records that all rows currently in the canonical store have passed a
    /// particular launch migration. Future launches can skip an otherwise
    /// O(librarySize) inspection until the migration version is bumped.
    public func markMigrationCompleted(version: Int) throws {
        try database.write { db in
            let current = try Self.metadataValue(
                forKey: Self.completedMigrationVersionKey,
                in: db
            ).flatMap(Int.init) ?? 0
            guard version > current else { return }
            try Self.setMetadataValue(
                String(version),
                forKey: Self.completedMigrationVersionKey,
                in: db
            )
        }
    }

    public func songCount() throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySongRecords") ?? 0
        }
    }

    private static func markAuthoritative(in db: Database) throws {
        try setMetadataValue("1", forKey: authoritativeKey, in: db)
    }

    private static func bumpContentRevision(in db: Database) throws -> Int64 {
        let current = try metadataValue(forKey: contentRevisionKey, in: db)
            .flatMap(Int64.init) ?? 0
        let next = current == .max ? 1 : current + 1
        try setMetadataValue(String(next), forKey: contentRevisionKey, in: db)
        return next
    }

    private static func metadataValue(forKey key: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: "SELECT value FROM libraryStoreMetadata WHERE key = ?",
            arguments: [key]
        )
    }

    private static func setMetadataValue(_ value: String, forKey key: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO libraryStoreMetadata (key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value
                """,
            arguments: [key, value]
        )
    }
}

public struct IncrementalSongStoreStartupState: Equatable, Sendable {
    public let isAuthoritative: Bool
    public let contentRevision: Int64
    public let completedMigrationVersion: Int

    public init(
        isAuthoritative: Bool,
        contentRevision: Int64,
        completedMigrationVersion: Int
    ) {
        self.isAuthoritative = isAuthoritative
        self.contentRevision = contentRevision
        self.completedMigrationVersion = completedMigrationVersion
    }
}

public enum IncrementalSongPageError: Error, Equatable {
    case unavailable
    case invalidRange
    case snapshotChanged
}

public struct IncrementalSongPreviewCursor: Equatable, Sendable {
    fileprivate let revision: Int64
    fileprivate let sources: Set<String>
    fileprivate let orderKey: Int64
    fileprivate let id: String
}

public struct IncrementalSongPreviewPage: Sendable {
    public let songs: [Song]
    public let next: IncrementalSongPreviewCursor?
}

/// An independent read-only connection lets browsing proceed while launch
/// preparation streams the canonical store on its own connection.
public final class IncrementalSongPageReader: @unchecked Sendable {
    public static let pageSize = 200
    public let count: Int
    public let revision: Int64
    public let completedMigrationVersion: Int
    private let database: DatabaseQueue
    private let predicate: String
    private let arguments: StatementArguments
    private let allowedSources: Set<String>?

    private static func connection(at path: String) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.label = "Primuse song pages"
        return try DatabaseQueue(path: path, configuration: configuration)
    }

    public static func startupState(at path: String) throws -> IncrementalSongStoreStartupState {
        try connection(at: path).read(IncrementalSongStore.startupState(in:))
    }

    public static func savedQueueSongs(at path: String, ids: [String], minimumMigration: Int) throws -> [Song] {
        try connection(at: path).read { db in
            let state = try IncrementalSongStore.startupState(in: db)
            guard state.isAuthoritative, state.completedMigrationVersion >= minimumMigration else {
                throw IncrementalSongPageError.unavailable
            }
            return try songs(ids: ids, sources: nil, in: db)
        }
    }

    /// Plan against identifiers first. Only candidates for the live window need song payloads.
    public static func playbackWindow(
        at path: String, sources: Set<String>, minimumMigration: Int, shuffled: Bool,
        startingWith firstID: String? = nil, excluding excludedIDs: Set<String>,
        preference: ShufflePreference = .uniform, localPlayCounts: [String: Int] = [:],
        linkedNext: Set<String> = [], linkedPrevious: Set<String> = [],
        continuing: QueueContinuation? = nil,
        isVisible: (Song) -> Bool, isMusic: (Song) -> Bool
    ) throws -> PreparedQueueRequest<Song>? {
        guard !sources.isEmpty else { return PreparedQueueRequest(items: [], selectedIndex: 0, continuation: nil) }
        return try connection(at: path).read { db in
            try Task.checkCancellation()
            let state = try IncrementalSongStore.startupState(in: db)
            guard state.isAuthoritative, state.completedMigrationVersion >= minimumMigration else {
                throw IncrementalSongPageError.unavailable
            }
            func readWindow(_ request: QueueContinuation, limit: Int) throws -> PreparedQueueRequest<Song> {
                var remainder = request
                var items: [Song] = []
                while items.count < limit {
                    try Task.checkCancellation()
                    var next = remainder
                    let ids = next.takeNext(maxCount: max(pageSize, limit - items.count), repeatsAll: false)
                    guard !ids.isEmpty else { break }
                    let selected = ids.filter { $0 == firstID || !excludedIDs.contains($0) }
                    let candidates = try songs(ids: selected, sources: sources, in: db)
                        .filter { $0.isPlayable && isVisible($0) && isMusic($0) }
                    let room = limit - items.count
                    if candidates.count <= room {
                        items.append(contentsOf: candidates)
                        remainder = next
                    } else {
                        let eligible = Set(candidates.map(\.id))
                        var kept = 0
                        for (offset, id) in ids.enumerated() where eligible.contains(id) {
                            kept += 1
                            if kept == room {
                                _ = remainder.takeNext(maxCount: offset + 1, repeatsAll: false)
                                break
                            }
                        }
                        items.append(contentsOf: candidates.prefix(room))
                    }
                }
                return PreparedQueueRequest(items: items, selectedIndex: 0, continuation: remainder.isExhausted ? nil : remainder)
            }
            if let continuing { return try readWindow(continuing, limit: QueueWindowPolicy.refillBatch) }
            // Often all sources are enabled. In that case the ordering index covers the entire query.
            let storedSources = try Set(String.fetchAll(db, sql: "SELECT DISTINCT sourceID FROM librarySongRecords"))
            let restrictSources = !storedSources.isSubset(of: sources)
            let placeholders = sources.map { _ in "?" }.joined(separator: ",")
            let predicate = restrictSources ? " WHERE sourceID IN (\(placeholders))" : ""
            let sql = "SELECT id FROM librarySongRecords" + predicate + (shuffled ? "" : " ORDER BY orderKey, id")
            let cursor = try String.fetchCursor(db, sql: sql, arguments: restrictSources ? StatementArguments(sources.sorted()) : [])
            var ids: [String] = []
            while let id = try cursor.next() {
                if ids.count.isMultiple(of: 1024) { try Task.checkCancellation() }
                if !excludedIDs.contains(id), id != firstID { ids.append(id) }
            }
            var links = ShuffleLinkGraph.empty
            var candidates: [String: ShuffleCandidate] = [:]
            var counts = ShufflePlayCounts.empty
            if shuffled, preference != .uniform || !linkedNext.isEmpty || !linkedPrevious.isEmpty {
                (links, candidates, counts) = try shuffleFacts(
                    in: db, sources: sources, predicate: predicate, arguments: restrictSources ? StatementArguments(sources.sorted()) : [],
                    preference: preference, localPlayCounts: localPlayCounts, linkedNext: linkedNext, linkedPrevious: linkedPrevious,
                    isVisible: isVisible, isMusic: isMusic
                )
            }
            func shuffle(_ values: [String]) -> [String] {
                guard preference != .uniform else { return values.shuffled() }
                return WeightedShufflePolicy.shuffled(values, preference: preference, counts: counts) { id in
                    candidates[id] ?? ShuffleCandidate(songID: id, artistKey: nil, serverPlayCount: nil)
                }
            }
            if shuffled && links.isEmpty {
                if preference == .uniform { ids.shuffle() } else { ids = shuffle(ids) }
            }
            if let firstID { ids.insert(firstID, at: 0) }
            if !links.isEmpty {
                ids = ShuffleLinkPolicy.shuffled(ids, graph: links, id: { $0 }, leading: firstID, shuffle: shuffle)
            }
            let request = QueueContinuation(requestedIDs: ids, window: 0..<0, musicSourceIDs: sources)
            return try readWindow(request, limit: pageSize)
        }
    }

    private static func shuffleFacts(
        in db: Database, sources: Set<String>, predicate: String, arguments: StatementArguments,
        preference: ShufflePreference, localPlayCounts: [String: Int],
        linkedNext: Set<String>, linkedPrevious: Set<String>,
        isVisible: (Song) -> Bool, isMusic: (Song) -> Bool
    ) throws -> (ShuffleLinkGraph, [String: ShuffleCandidate], ShufflePlayCounts) {
        let marked = linkedNext.union(linkedPrevious)
        let linkedAlbums = Set(try songs(ids: Array(marked), sources: sources, in: db).compactMap(\.albumID))
        guard !linkedAlbums.isEmpty || preference != .uniform else { return (.empty, [:], .empty) }
        // Ask SQLite only for the fields this shuffle setting needs. Full payloads are resolved
        // only for the marked albums and for counted tracks used in an artist's total.
        func field(_ key: String, needed: Bool) -> String {
            needed ? "json_extract(CAST(payload AS TEXT), '$.\(key)') AS \(key)" : "NULL AS \(key)"
        }
        let fields = [
            field("albumID", needed: !linkedAlbums.isEmpty),
            field("serverPlayCount", needed: preference != .uniform),
            field("artistID", needed: preference.weighsArtists),
            field("artistName", needed: preference.weighsArtists)
        ]
        let rows = try Row.fetchCursor(db, sql: "SELECT id, " + fields.joined(separator: ",") + " FROM librarySongRecords" + predicate,
                                       arguments: arguments)
        var albumTracks: [String: [String]] = [:]
        var candidates: [String: ShuffleCandidate] = [:]
        var countedIDs: [String] = []
        var resolver = ShuffleArtistKeyResolver()
        var index = 0
        while let row = try rows.next() {
            if index.isMultiple(of: 1024) { try Task.checkCancellation() }
            index += 1
            let id: String = row["id"]
            if let album: String = row["albumID"], linkedAlbums.contains(album) { albumTracks[album, default: []].append(id) }
            let plays: Int? = row["serverPlayCount"]
            if preference.weighsArtists || (plays ?? 0) > 0 {
                let key = resolver.artistKey(artistName: row["artistName"], artistID: row["artistID"])
                candidates[id] = ShuffleCandidate(songID: id, artistKey: key, serverPlayCount: plays)
                if preference.weighsArtists, (plays ?? 0) > 0 || localPlayCounts[id] != nil { countedIDs.append(id) }
            }
        }
        var counted: [ShuffleCandidate] = []
        for start in stride(from: 0, to: countedIDs.count, by: 400) {
            let batch = countedIDs[start..<min(start + 400, countedIDs.count)]
            for song in try songs(ids: Array(batch), sources: sources, in: db) where isVisible(song) {
                if let candidate = candidates[song.id] { counted.append(candidate) }
            }
        }
        var next: [String: String] = [:], previous: [String: String] = [:]
        for ids in albumTracks.values {
            let album = try songs(ids: ids, sources: sources, in: db).filter { isVisible($0) && isMusic($0) }
            let sorted = AlbumTrackOrder.sorted(album)
            for (left, right) in zip(sorted, sorted.dropFirst()) where left.isPlayable && right.isPlayable {
                if linkedNext.contains(left.id) { next[left.id] = right.id }
                if linkedPrevious.contains(right.id) { previous[right.id] = left.id }
            }
        }
        return (ShuffleLinkGraph(nextLinks: next, previousLinks: previous), candidates,
                ShufflePlayCounts(localCounts: localPlayCounts, countedSongs: counted))
    }

    public init(path: String, sourceIDs: Set<String>? = nil) throws {
        database = try Self.connection(at: path)
        allowedSources = sourceIDs
        let ids = sourceIDs?.sorted() ?? []
        let sourceFilter = ids.isEmpty ? "0" : "sourceID IN (\(ids.map { _ in "?" }.joined(separator: ",")))"
        let scopedArguments = StatementArguments(ids)
        let state = try database.read { db -> (Int, Int, Int64, Int) in
            guard try String.fetchOne(db, sql: "SELECT value FROM libraryStoreMetadata WHERE key = 'songs-authoritative'") == "1" else {
                throw IncrementalSongPageError.unavailable
            }
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM librarySongRecords") ?? 0
            let visible = sourceIDs == nil ? total : try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM librarySongRecords WHERE " + sourceFilter,
                arguments: scopedArguments
            ) ?? 0
            let revision = try Self.contentRevision(db)
            let migration = try Int.fetchOne(db, sql: "SELECT CAST(value AS INTEGER) FROM libraryStoreMetadata WHERE key = 'songs-migration-version'") ?? 0
            return (total, visible, revision, migration)
        }
        // With all sources enabled, omit the redundant source predicate so
        // SQLite can skip a deep offset using only the ordering index.
        if state.0 != state.1 {
            predicate = " WHERE likely(\(sourceFilter))"
            arguments = scopedArguments
        } else {
            predicate = ""
            arguments = []
        }
        count = state.1
        revision = state.2
        completedMigrationVersion = state.3
    }

    public func page(at index: Int) throws -> [Song] {
        guard index >= 0, index <= Int.max / Self.pageSize else { throw IncrementalSongPageError.invalidRange }
        try Task.checkCancellation()
        let songs = try database.read { db -> [Song] in
            guard try Self.contentRevision(db) == revision else { throw IncrementalSongPageError.snapshotChanged }
            // Skip rows through the ordering index; only this page's payloads
            // are read and decoded, including when jumping deep into a library.
            let payloads = try Data.fetchAll(
                db,
                sql: Self.pageSQL(predicate: predicate),
                arguments: arguments + [Self.pageSize, index * Self.pageSize]
            )
            var songs = try IncrementalSongStore.decodeSongs(payloads)
            var interner = SongStringInterner()
            for index in songs.indices { interner.intern(&songs[index]) }
            return songs
        }
        try Task.checkCancellation()
        return songs
    }

    /// Queue and home-page restoration need only their saved IDs, independent
    /// of the size and ordering of the rest of the catalogue.
    public func songs(ids: [String]) throws -> [Song] {
        try Task.checkCancellation()
        return try database.read { db in
            guard try Self.contentRevision(db) == revision else { throw IncrementalSongPageError.snapshotChanged }
            return try Self.songs(ids: ids, sources: allowedSources, in: db)
        }
    }

    private static func songs(ids: [String], sources: Set<String>?, in db: Database) throws -> [Song] {
        let unique = Array(Set(ids))
        var byID: [String: Song] = [:]
        for start in stride(from: 0, to: unique.count, by: 400) {
            try Task.checkCancellation()
            let batch = unique[start..<min(start + 400, unique.count)]
            let placeholders = batch.map { _ in "?" }.joined(separator: ",")
            let rows = try Row.fetchCursor(db, sql: "SELECT sourceID, payload FROM librarySongRecords WHERE id IN (\(placeholders))",
                                           arguments: StatementArguments(batch))
            var payloads: [Data] = []
            while let row = try rows.next() {
                if sources?.contains(row["sourceID"]) != false { payloads.append(row["payload"]) }
            }
            for song in try IncrementalSongStore.decodeSongs(payloads) { byID[song.id] = song }
        }
        return ids.compactMap { byID[$0] }
    }

    /// A launch projection needs no total count. Seek from the last examined row so filtered
    /// tracks, equal order keys and nonconsecutive pages cannot drop or repeat a song.
    public static func preview(
        at path: String, sources: Set<String>, minimumMigration: Int, ids: [String],
        browseIfMissing: Bool, after cursor: IncrementalSongPreviewCursor? = nil,
        including: (Song) -> Bool
    ) throws -> IncrementalSongPreviewPage {
        try Task.checkCancellation()
        return try connection(at: path).read { db in
            let state = try IncrementalSongStore.startupState(in: db)
            guard state.isAuthoritative, state.completedMigrationVersion >= minimumMigration else {
                throw IncrementalSongPageError.unavailable
            }
            if let cursor, cursor.revision != state.contentRevision || cursor.sources != sources {
                throw IncrementalSongPageError.snapshotChanged
            }
            guard !sources.isEmpty else { return .init(songs: [], next: nil) }
            let selected = try songs(ids: ids, sources: sources, in: db).filter(including)
            guard selected.isEmpty, browseIfMissing else { return .init(songs: selected, next: nil) }

            let sourceIDs = sources.sorted()
            let placeholders = sourceIDs.map { _ in "?" }.joined(separator: ",")
            let sourceFilter = "sourceID IN (\(placeholders))"
            var arguments = StatementArguments(sourceIDs)
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM librarySongRecords WHERE " + sourceFilter + ")",
                                    arguments: arguments) == true else { return .init(songs: [], next: nil) }
            // Most launches include all sources. SQLite can use the ordering index as soon as it exists.
            var predicate = "WHERE likely(\(sourceFilter))"
            if let cursor {
                predicate += " AND (orderKey, id) > (?, ?)"
                arguments += [cursor.orderKey, cursor.id]
            }
            arguments += [pageSize * 8 + 1]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT orderKey, id, payload FROM librarySongRecords
                \(predicate) ORDER BY orderKey, id LIMIT ?
                """, arguments: arguments)
            var result: [Song] = []
            var next: IncrementalSongPreviewCursor?
            var examined = 0
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            while let row = try rows.next() {
                if examined == pageSize * 8 || result.count == pageSize { return .init(songs: result, next: next) }
                if examined.isMultiple(of: 32) { try Task.checkCancellation() }
                examined += 1
                next = .init(revision: state.contentRevision, sources: sources, orderKey: row["orderKey"], id: row["id"])
                let song = try decoder.decode(Song.self, from: row["payload"])
                if including(song) { result.append(song) }
            }
            return .init(songs: result, next: nil)
        }
    }

    private static func contentRevision(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT CAST(value AS INTEGER) FROM libraryStoreMetadata WHERE key = 'songs-content-revision'") ?? 0
    }

    private static func pageSQL(predicate: String) -> String {
        "SELECT payload FROM librarySongRecords"
            + predicate + " ORDER BY orderKey ASC, id ASC LIMIT ? OFFSET ?"
    }

    func queryPlan() throws -> [String] {
        try database.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + Self.pageSQL(predicate: predicate),
                             arguments: arguments + [Self.pageSize, 0]).map { $0["detail"] as String }
        }
    }
}

/// Retains only the visible page and its two neighbors, even after browsing
/// the entire library. A new reader/revision starts with a new window.
public struct SongPageWindow: Sendable {
    private var pages: [Int: [Song]] = [:]
    public private(set) var centerPage = 0
    public var cachedSongCount: Int { pages.values.reduce(0) { $0 + $1.count } }

    public init() {}

    public mutating func move(toRow row: Int) {
        centerPage = max(0, row) / IncrementalSongPageReader.pageSize
        pages = pages.filter { abs($0.key - centerPage) <= 1 }
    }

    public func missingPages(totalCount: Int) -> [Int] {
        guard totalCount > 0 else { return [] }
        let last = (totalCount - 1) / IncrementalSongPageReader.pageSize
        return [centerPage, centerPage + 1, centerPage - 1].filter {
            $0 >= 0 && $0 <= last && pages[$0] == nil
        }
    }

    public mutating func insert(_ songs: [Song], at page: Int) {
        guard page >= 0, abs(page - centerPage) <= 1 else { return }
        pages[page] = Array(songs.prefix(IncrementalSongPageReader.pageSize))
    }

    public func song(at row: Int) -> Song? {
        guard row >= 0, let page = pages[row / IncrementalSongPageReader.pageSize] else { return nil }
        let index = row % IncrementalSongPageReader.pageSize
        return page.indices.contains(index) ? page[index] : nil
    }
}

/// Songs of one album or artist repeat the same strings: album and artist
/// IDs and names, the source ID, genre, artwork file names, pinyin. Decoded
/// one row at a time, every song carries its own heap copy of each. Sharing
/// one instance per distinct value keeps the values identical and roughly
/// halves a large library's resident size (400K synthetic songs with 30K
/// albums: about 830MB down to 450MB).
public struct SongStringInterner {
    private var strings: [String: String] = [:]
    private var stringLists: [[String]: [String]] = [:]
    /// Album- and library-level rare fields (server catalogue album, album
    /// date, library id, pinyin…) live in the song's immutable rare box;
    /// songs with equal values share one box instead of their strings.
    private var rareFields = SongRareFieldPool()

    public init() {}

    public mutating func intern(_ song: inout Song) {
        share(&song.sourceID)
        share(&song.albumID)
        share(&song.artistID)
        share(&song.albumTitle)
        share(&song.artistName)
        share(&song.albumArtistName)
        share(&song.genre)
        share(&song.coverArtFileName)
        share(&song.artistArtworkFileName)
        share(&song.lyricsFileName)
        share(&song.revision)
        song.shareRareFields(in: &rareFields)
        if let names = song.sourceArtistNames {
            if let shared = stringLists[names] {
                song.sourceArtistNames = shared
            } else {
                stringLists[names] = names
            }
        }
    }

    private mutating func share(_ value: inout String) {
        // Up to 15 UTF-8 bytes live inside the String itself: nothing to share.
        guard value.utf8.count > 15 else { return }
        if let shared = strings[value] {
            value = shared
        } else {
            strings[value] = value
        }
    }

    private mutating func share(_ value: inout String?) {
        guard var string = value else { return }
        share(&string)
        value = string
    }
}

/// Updates one FTS document only when its indexed values change.
public enum LibrarySearchDocumentWriter {
    // Table and column names come only from the caller's fixed search schema.
    public static func update(
        table: String,
        columns: [String],
        values: [String],
        rowID: Int64,
        isNew: Bool,
        in db: Database
    ) throws {
        if !isNew {
            let row = try Row.fetchOne(
                db, sql: "SELECT \(columns.joined(separator: ", ")) FROM \(table) WHERE rowid = ?",
                arguments: [rowID]
            )
            if let row, values.enumerated().allSatisfy({ (row[$0.offset] as String?) == $0.element }) {
                return
            }
            try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowID])
        }
        let placeholders = Array(repeating: "?", count: values.count + 1).joined(separator: ", ")
        try db.execute(
            sql: "INSERT INTO \(table) (rowid, \(columns.joined(separator: ", "))) VALUES (\(placeholders))",
            arguments: StatementArguments([rowID]) + StatementArguments(values)
        )
    }
}
