import Foundation
import GRDB
import SQLite3

/// Subsonic 系按专辑增量同步的账本:每张专辑的指纹,与每首歌在哪张专辑(都按服务端 id 记)。
///
/// 账本跟着曲库的提交走。完整走查与增量同步都只往「待定」区写,提交进同步状态的
/// `ServerCatalogSyncMarker.albumLedgerGeneration` 指向它;下次用账本时,标记里的版本和待定区的一致就先转正,
/// 和已转正的一致就直接用,都不一致说明那次提交没落地或账本丢了,用不了(退回完整走查)。所以账本只会比曲库旧、
/// 不会比曲库新:旧了只会多重拉几张专辑,不会漏掉改动。
public final class SubsonicAlbumLedgerStore: @unchecked Sendable {
    public struct Committed: Sendable, Equatable {
        public let generation: String
        public let songCount: Int
        /// 完整走查时账本里的歌数正好等于服务端报的歌数(没选部分库、没漏行),之后可以拿服务端的数对账。
        public let countComparable: Bool
    }

    public enum Failure: Error, Equatable {
        /// 待写的增量不是基于当前转正的那一版。
        case staleBase
        /// 同一张专辑在专辑列表里出现了两次(跨页重复、忽略偏移、不同库里的同名 id)。
        case duplicateAlbum
    }

    public static let fileName = "subsonic-album-ledger.sqlite"

    /// 和扫描的断点、分页暂存放在同一个目录(Application Support/Primuse)。
    public static let shared: SubsonicAlbumLedgerStore? = {
        let directory = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try SubsonicAlbumLedgerStore(path: directory.appendingPathComponent(fileName).path)
        } catch {
            return nil
        }
    }()

    /// 一份正在读的专辑列表。只记读到过哪些专辑的 64 位指纹:十万张约 2–4 MB,读完、作废或换成下一份时放掉。
    /// 进程没了它也没了,列表从头读(完整走查的列表本来就是这样)。
    private struct OpenListing {
        let generation: String
        /// 增量比对的是哪一版账本;完整走查记列表时为 nil。
        let base: String?
        var seen: Set<Int> = []
    }

    private let database: DatabaseQueue
    private let listingsLock = NSLock()
    private var openListings: [String: OpenListing] = [:]
    private static let walkKind = "walk"
    private static let listingKind = "listing"
    private static let deltaKind = "delta"
    private static let chunkSize = 500

    public init(path: String) throws {
        var configuration = Configuration()
        configuration.label = "Primuse Subsonic album ledger"
        database = try DatabaseQueue(path: path, configuration: configuration)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_subsonic_album_ledger") { db in
            try db.execute(sql: """
                CREATE TABLE ledgerSources (
                    sourceID TEXT PRIMARY KEY, generation TEXT NOT NULL, songCount INTEGER NOT NULL,
                    countComparable INTEGER NOT NULL, updatedAt DOUBLE NOT NULL
                );
                CREATE TABLE ledgerAlbums (
                    sourceID TEXT NOT NULL, albumID TEXT NOT NULL, signature TEXT NOT NULL,
                    PRIMARY KEY (sourceID, albumID)
                ) WITHOUT ROWID;
                CREATE TABLE ledgerSongs (
                    sourceID TEXT NOT NULL, songID TEXT NOT NULL, albumID TEXT NOT NULL,
                    PRIMARY KEY (sourceID, songID)
                ) WITHOUT ROWID;
                CREATE INDEX ledgerSongs_album ON ledgerSongs (sourceID, albumID);
                CREATE TABLE ledgerPendingHeads (
                    sourceID TEXT PRIMARY KEY, generation TEXT NOT NULL, kind TEXT NOT NULL, baseGeneration TEXT,
                    valid INTEGER NOT NULL, serverItemCount INTEGER, songCount INTEGER, createdAt DOUBLE NOT NULL
                );
                CREATE TABLE ledgerPendingAlbums (
                    sourceID TEXT NOT NULL, albumID TEXT NOT NULL, signature TEXT,
                    PRIMARY KEY (sourceID, albumID)
                ) WITHOUT ROWID;
                -- 走查按页追加,不建随机键索引;转正时由正式表的主键去重。
                CREATE TABLE ledgerPendingSongs (sourceID TEXT NOT NULL, songID TEXT NOT NULL, albumID TEXT);
                CREATE INDEX ledgerPendingSongs_source ON ledgerPendingSongs (sourceID);
                """)
        }
        migrator.registerMigration("v2_paged_album_metadata") { db in
            try db.execute(sql: "ALTER TABLE ledgerPendingAlbums ADD COLUMN metadata BLOB")
        }
        migrator.registerMigration("v3_appended_listing_pages") { db in
            // 专辑 id 是随机串:一页两千张直接插进按 id 排的表,几乎每张都落在不同的页上,十万张专辑要写 1 GB。
            // 先按读到的顺序追加在这里,读完再按 id 顺序一次写进待定区。
            try db.execute(sql: """
                CREATE TABLE ledgerListedAlbums (
                    sourceID TEXT NOT NULL, albumID TEXT NOT NULL, signature TEXT NOT NULL, metadata BLOB
                );
                DROP INDEX ledgerPendingSongs_source;
                """)
        }
        try migrator.migrate(database)
    }

    // MARK: - 完整走查

    /// 一次新的完整走查开始了(新的暂存会话)。先把同步状态已经认了的待定账本转正,再换成这次走查的待定区。
    /// - Parameters:
    ///   - signatures: 走查开始前读到的整库专辑指纹;nil 表示没读到,这次走查留不下账本。
    ///   - serverItemCount: 服务端此刻报的歌曲数,转正时用来判断「两边的数能不能比」。
    public func beginWalk(
        sourceID: String,
        generation: String,
        committedGeneration: String?,
        serverItemCount: Int?,
        signatures: [String: String]?
    ) throws {
        try begin(sourceID: sourceID, generation: generation, committedGeneration: committedGeneration,
                  serverItemCount: serverItemCount, signatures: signatures, kind: Self.walkKind)
    }

    /// 分页未收齐前不能用作歌曲走查的基线。中断或换线路后只丢弃未提交的页。
    public func beginListing(sourceID: String, generation: String, committedGeneration: String?, serverItemCount: Int?) throws {
        try begin(sourceID: sourceID, generation: generation, committedGeneration: committedGeneration,
                  serverItemCount: serverItemCount, signatures: nil, kind: Self.listingKind)
        setOpenListing(OpenListing(generation: generation, base: nil), sourceID: sourceID)
    }

    /// 增量比对:把服务端此刻的专辑列表一页页和 `base` 这一版账本比。全程只读,列表一行都不落盘;
    /// 服务端常常重扫而专辑没变,以前每一轮都把整份列表写一遍再删掉。
    public func beginComparison(sourceID: String, generation: String, base: String) throws {
        guard try committed(sourceID: sourceID, generation: base) != nil else { throw Failure.staleBase }
        setOpenListing(OpenListing(generation: generation, base: base), sourceID: sourceID)
    }

    /// 被打断的比对还能不能接着比:这一份还开着,基于的那一版账本也没换过。
    public func canResumeComparison(sourceID: String, generation: String, base: String) -> Bool {
        guard let open = openListing(sourceID: sourceID), open.generation == generation, open.base == base else { return false }
        return ((try? database.read { try Self.committedHead($0, sourceID: sourceID) }) ?? nil)?.generation == base
    }

    private func begin(sourceID: String, generation: String, committedGeneration: String?, serverItemCount: Int?,
                       signatures: [String: String]?, kind: String) throws {
        try database.write { db in
            if let committedGeneration {
                _ = try Self.promote(db, sourceID: sourceID, generation: committedGeneration)
            }
            try Self.clearPending(db, sourceID: sourceID)
            try db.execute(
                sql: """
                    INSERT INTO ledgerPendingHeads
                    (sourceID, generation, kind, baseGeneration, valid, serverItemCount, songCount, createdAt)
                    VALUES (?, ?, ?, NULL, ?, ?, NULL, ?)
                    """,
                arguments: [sourceID, generation, kind, signatures != nil, serverItemCount,
                            Date().timeIntervalSince1970]
            )
            for (albumID, signature) in signatures ?? [:] {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO ledgerPendingAlbums (sourceID, albumID, signature) VALUES (?, ?, ?)",
                    arguments: [sourceID, albumID, signature]
                )
            }
        }
    }

    private static func checkListing(_ db: Database, sourceID: String, generation: String) throws {
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM ledgerPendingHeads WHERE sourceID = ? AND generation = ? AND kind = ?)
            """, arguments: [sourceID, generation, listingKind]) == true else { throw Failure.staleBase }
    }

    private static func checkComparison(_ db: Database, sourceID: String, base: String) throws {
        guard try committedHead(db, sourceID: sourceID)?.generation == base else { throw Failure.staleBase }
    }

    private func openListing(sourceID: String) -> OpenListing? {
        listingsLock.withLock { openListings[sourceID] }
    }

    private func setOpenListing(_ listing: OpenListing?, sourceID: String) {
        listingsLock.withLock { openListings[sourceID] = listing }
    }

    /// 这一页写完(或比完)才记;中途换成了别的一份就不再记。
    private func noteListed(_ prints: [Int], sourceID: String, generation: String) {
        listingsLock.withLock {
            guard openListings[sourceID]?.generation == generation else { return }
            openListings[sourceID]?.seen.formUnion(prints)
        }
    }

    private static func fingerprint(_ id: String) -> Int {
        var id = id
        var hasher = Hasher()
        id.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        return hasher.finalize()
    }

    /// 读到过的专辑里有没有这一页的。同时拦住跨页重复、忽略偏移和不同库的同名 ID。
    private func newPrints(_ ids: some Collection<String>, sourceID: String, generation: String) throws -> (prints: [Int], base: String?) {
        let prints = ids.map(Self.fingerprint)
        return try listingsLock.withLock {
            guard let open = openListings[sourceID], open.generation == generation else { throw Failure.staleBase }
            guard !prints.contains(where: open.seen.contains) else { throw Failure.duplicateAlbum }
            return (prints, open.base)
        }
    }

    /// 完整走查读到的一页专辑:一页一个事务,按读到的顺序追加。内存缓存以外的补全信息同页落盘。
    public func appendListing(
        sourceID: String, generation: String, signatures: [String: String],
        metadata: [String: ServerCatalogAlbumMetadata] = [:]
    ) throws {
        let (prints, base) = try newPrints(signatures.keys, sourceID: sourceID, generation: generation)
        guard base == nil else { throw Failure.staleBase }
        try database.write { db in
            try Self.checkListing(db, sourceID: sourceID, generation: generation)
            let insert = try db.cachedStatement(sql: """
                INSERT INTO ledgerListedAlbums (sourceID, albumID, signature, metadata) VALUES (?, ?, ?, ?)
                """)
            let encoder = JSONEncoder()
            for (id, signature) in signatures {
                let detail = try metadata[id].map { try encoder.encode($0) }
                try insert.execute(arguments: [sourceID, id, signature, detail])
            }
        }
        noteListed(prints, sourceID: sourceID, generation: generation)
    }

    /// 增量比对的一页:返回本页里指纹和账本不同(或账本里没有)的专辑,不写盘。
    public func compareListing(sourceID: String, generation: String, signatures: [String: String]) throws -> Set<String> {
        let (prints, base) = try newPrints(signatures.keys, sourceID: sourceID, generation: generation)
        guard let base else { throw Failure.staleBase }
        let changed = try database.read { db in
            try Self.checkComparison(db, sourceID: sourceID, base: base)
            let compare = try db.cachedStatement(sql: "SELECT signature FROM ledgerAlbums WHERE sourceID = ? AND albumID = ?")
            var changed = Set<String>()
            for (id, signature) in signatures
            where try String.fetchOne(compare, arguments: [sourceID, id]) != signature { changed.insert(id) }
            return changed
        }
        noteListed(prints, sourceID: sourceID, generation: generation)
        return changed
    }

    public func finishListing(sourceID: String, generation: String) throws {
        try database.write { db in
            try Self.checkListing(db, sourceID: sourceID, generation: generation)
            try db.execute(sql: """
                INSERT INTO ledgerPendingAlbums (sourceID, albumID, signature, metadata)
                SELECT sourceID, albumID, signature, metadata FROM ledgerListedAlbums WHERE sourceID = ? ORDER BY albumID
                """, arguments: [sourceID])
            try db.execute(sql: "DELETE FROM ledgerListedAlbums WHERE sourceID = ?", arguments: [sourceID])
            try db.execute(sql: "UPDATE ledgerPendingHeads SET kind = ?, valid = 1 WHERE sourceID = ?",
                           arguments: [Self.walkKind, sourceID])
        }
        setOpenListing(nil, sourceID: sourceID)
    }

    public func walkMetadata(sourceID: String, generation: String, albumIDs: Set<String>) throws -> [String: ServerCatalogAlbumMetadata] {
        try database.read { db in
            guard try Self.pendingWalkIsOpen(db, sourceID: sourceID, generation: generation) else { return [:] }
            let query = try db.cachedStatement(sql: "SELECT metadata FROM ledgerPendingAlbums WHERE sourceID = ? AND albumID = ?")
            var result: [String: ServerCatalogAlbumMetadata] = [:]
            let decoder = JSONDecoder()
            for id in albumIDs {
                if let data = try Data.fetchOne(query, arguments: [sourceID, id]) {
                    result[id] = try decoder.decode(ServerCatalogAlbumMetadata.self, from: data)
                }
            }
            return result
        }
    }

    /// 仅在所有专辑页都比完后查旧账本里消失的专辑。多读一条便可判断是否超出逐张确认的预算。
    public func vanishedAlbums(sourceID: String, generation: String, limit: Int) throws -> [String] {
        guard let open = openListing(sourceID: sourceID), open.generation == generation, let base = open.base else {
            throw Failure.staleBase
        }
        return try database.read { db in
            try Self.checkComparison(db, sourceID: sourceID, base: base)
            var vanished: [String] = []
            let ids = try String.fetchCursor(
                db, sql: "SELECT albumID FROM ledgerAlbums WHERE sourceID = ? ORDER BY albumID", arguments: [sourceID]
            )
            while vanished.count < limit, let id = try ids.next() {
                if !open.seen.contains(Self.fingerprint(id)) { vanished.append(id) }
            }
            return vanished
        }
    }

    /// 这次走查暂存进来的一页歌(服务端 id 与所在专辑)。缺专辑 id 的歌认不了专辑,这次走查就留不下账本。
    public func recordWalk(sourceID: String, generation: String, members: [(songID: String, albumID: String?)]) throws {
        guard !members.isEmpty else { return }
        try database.write { db in
            guard try Self.pendingWalkIsOpen(db, sourceID: sourceID, generation: generation) else { return }
            guard members.allSatisfy({ !($0.albumID ?? "").isEmpty && !$0.songID.isEmpty }) else {
                try db.execute(
                    sql: "UPDATE ledgerPendingHeads SET valid = 0 WHERE sourceID = ?", arguments: [sourceID]
                )
                return
            }
            for member in members {
                try db.execute(
                    sql: "INSERT INTO ledgerPendingSongs (sourceID, songID, albumID) VALUES (?, ?, ?)",
                    arguments: [sourceID, member.songID, member.albumID]
                )
            }
        }
    }

    /// 这次走查留不下账本了(读页出错、走查漂移……)。
    public func invalidateWalk(sourceID: String, generation: String) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE ledgerPendingHeads SET valid = 0 WHERE sourceID = ? AND generation = ?",
                arguments: [sourceID, generation]
            )
        }
    }

    /// 走查途中服务端重扫过(`lastScan` 变了)时,这一版账本还能不能转正:走查开始时服务端报的歌数、
    /// 账本记下的(去重后的)歌数,都等于 `itemCount`。对上了,转正后 `countComparable` 为真,之后每一轮增量
    /// 都拿服务端的歌数对账,走查期间漏记或多记的歌会让数对不上、退回完整走查。
    public func walkCountsAgree(sourceID: String, generation: String, itemCount: Int) throws -> Bool {
        try database.read { db in
            guard try Self.pendingWalkIsOpen(db, sourceID: sourceID, generation: generation),
                  let serverItemCount = try Int.fetchOne(
                      db,
                      sql: "SELECT serverItemCount FROM ledgerPendingHeads WHERE sourceID = ? AND generation = ?",
                      arguments: [sourceID, generation]
                  ),
                  serverItemCount == itemCount else { return false }
            // 不用 COUNT(DISTINCT):几十万个随机 id 会让 SQLite 在临时文件里建一棵树。
            var songs = Set<Int>(minimumCapacity: itemCount)
            let ids = try String.fetchCursor(
                db, sql: "SELECT songID FROM ledgerPendingSongs WHERE sourceID = ? AND albumID IS NOT NULL", arguments: [sourceID]
            )
            while let id = try ids.next() { songs.insert(Self.fingerprint(id)) }
            return songs.count == itemCount
        }
    }

    /// 正在记的、还能用的走查账本版本;完整走查提交时写进同步状态。
    public func openWalkGeneration(sourceID: String) throws -> String? {
        try database.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT generation FROM ledgerPendingHeads WHERE sourceID = ? AND kind = ? AND valid = 1",
                arguments: [sourceID, Self.walkKind]
            )
        }
    }

    // MARK: - 增量

    /// 同步状态记着的那一版账本;待定区正好是它就先转正。nil 表示用不了。
    public func committed(sourceID: String, generation: String) throws -> Committed? {
        try database.write { db in
            if let head = try Self.committedHead(db, sourceID: sourceID), head.generation == generation {
                return head
            }
            guard try Self.promote(db, sourceID: sourceID, generation: generation) else { return nil }
            return try Self.committedHead(db, sourceID: sourceID)
        }
    }

    /// 转正的那一版里每张专辑的指纹。
    public func signatures(sourceID: String) throws -> [String: String] {
        try database.read { db in
            var result: [String: String] = [:]
            let rows = try Row.fetchCursor(
                db, sql: "SELECT albumID, signature FROM ledgerAlbums WHERE sourceID = ?", arguments: [sourceID]
            )
            while let row = try rows.next() {
                result[row["albumID"]] = row["signature"]
            }
            return result
        }
    }

    /// 这些专辑在转正那一版里的成员:歌曲 id → 专辑 id。
    public func members(sourceID: String, albumIDs: some Collection<String>) throws -> [String: String] {
        try lookup(sourceID: sourceID, keys: Array(albumIDs), column: "albumID")
    }

    /// 这些歌在转正那一版里在哪张专辑(账本里没有的不返回)。
    public func albumIDs(sourceID: String, songIDs: some Collection<String>) throws -> [String: String] {
        try lookup(sourceID: sourceID, keys: Array(songIDs), column: "songID")
    }

    /// 一轮增量要写进账本的改动,放进待定区,等同步状态提交后下次转正。
    /// - Parameters:
    ///   - albumUpdates: 专辑 id → 新指纹;值为 nil 的从账本里拿掉。
    ///   - memberUpdates: 歌曲 id → 新的所在专辑;值为 nil 的从账本里拿掉。
    public func stageDelta(
        sourceID: String,
        baseGeneration: String,
        generation: String,
        albumUpdates: [String: String?],
        memberUpdates: [String: String?],
        songCount: Int
    ) throws {
        try database.write { db in
            guard try Self.committedHead(db, sourceID: sourceID)?.generation == baseGeneration else {
                throw Failure.staleBase
            }
            try Self.clearPending(db, sourceID: sourceID)
            try db.execute(
                sql: """
                    INSERT INTO ledgerPendingHeads
                    (sourceID, generation, kind, baseGeneration, valid, serverItemCount, songCount, createdAt)
                    VALUES (?, ?, ?, ?, 1, NULL, ?, ?)
                    """,
                arguments: [sourceID, generation, Self.deltaKind, baseGeneration, songCount,
                            Date().timeIntervalSince1970]
            )
            for (albumID, signature) in albumUpdates {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO ledgerPendingAlbums (sourceID, albumID, signature) VALUES (?, ?, ?)",
                    arguments: [sourceID, albumID, signature]
                )
            }
            for (songID, albumID) in memberUpdates {
                try db.execute(
                    sql: "INSERT INTO ledgerPendingSongs (sourceID, songID, albumID) VALUES (?, ?, ?)",
                    arguments: [sourceID, songID, albumID]
                )
            }
        }
        // 这一轮比完了:读到过哪些专辑不用再留。
        setOpenListing(nil, sourceID: sourceID)
    }

    /// 源删掉了、或者账本不再可信时整源清掉。
    public func discard(sourceID: String) throws {
        setOpenListing(nil, sourceID: sourceID)
        try database.write { db in
            try Self.clearPending(db, sourceID: sourceID)
            for table in ["ledgerSources", "ledgerAlbums", "ledgerSongs"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE sourceID = ?", arguments: [sourceID])
            }
        }
    }

    // MARK: - 内部

    /// 到现在往库文件写了多少页(不含回滚日志和排序的临时文件)。测试拿它守写入量:只算这条连接,不受别的用例影响。
    func databasePagesWritten() throws -> Int {
        try database.read { db in
            var current: Int32 = 0, highest: Int32 = 0
            guard sqlite3_db_status(db.sqliteConnection, SQLITE_DBSTATUS_CACHE_WRITE, &current, &highest, 0) == SQLITE_OK else {
                throw DatabaseError(message: "cache statistics unavailable")
            }
            return Int(current)
        }
    }

    private func lookup(sourceID: String, keys: [String], column: String) throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        return try database.read { db in
            var result: [String: String] = [:]
            var start = 0
            while start < keys.count {
                let chunk = Array(keys[start..<min(keys.count, start + Self.chunkSize)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let rows = try Row.fetchCursor(
                    db,
                    sql: "SELECT songID, albumID FROM ledgerSongs WHERE sourceID = ? AND \(column) IN (\(marks))",
                    arguments: StatementArguments([sourceID] + chunk)
                )
                while let row = try rows.next() {
                    result[row["songID"]] = row["albumID"]
                }
                start += Self.chunkSize
            }
            return result
        }
    }

    private static func committedHead(_ db: Database, sourceID: String) throws -> Committed? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT generation, songCount, countComparable FROM ledgerSources WHERE sourceID = ?",
            arguments: [sourceID]
        ) else { return nil }
        return Committed(generation: row["generation"], songCount: row["songCount"], countComparable: row["countComparable"])
    }

    private static func pendingWalkIsOpen(_ db: Database, sourceID: String, generation: String) throws -> Bool {
        try Bool.fetchOne(
            db,
            sql: "SELECT valid FROM ledgerPendingHeads WHERE sourceID = ? AND generation = ? AND kind = ?",
            arguments: [sourceID, generation, walkKind]
        ) ?? false
    }

    private static func clearPending(_ db: Database, sourceID: String) throws {
        for table in ["ledgerPendingHeads", "ledgerPendingAlbums", "ledgerPendingSongs", "ledgerListedAlbums"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE sourceID = ?", arguments: [sourceID])
        }
    }

    /// 待定区是 `generation` 这一版就转正。走查版整源替换;增量版只能叠在它基于的那一版上。
    private static func promote(_ db: Database, sourceID: String, generation: String) throws -> Bool {
        guard let head = try Row.fetchOne(
            db,
            sql: """
                SELECT kind, baseGeneration, valid, serverItemCount, songCount FROM ledgerPendingHeads
                WHERE sourceID = ? AND generation = ?
                """,
            arguments: [sourceID, generation]
        ) else { return false }
        guard head["valid"] as Bool else { return false }
        let kind: String = head["kind"]
        let countComparable: Bool
        if kind == walkKind {
            try replaceAlbums(db, sourceID: sourceID)
            try replaceSongs(db, sourceID: sourceID)
            let songCount = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM ledgerSongs WHERE sourceID = ?", arguments: [sourceID]
            ) ?? 0
            let serverItemCount: Int? = head["serverItemCount"]
            countComparable = serverItemCount == songCount
        } else {
            guard let committed = try committedHead(db, sourceID: sourceID),
                  committed.generation == head["baseGeneration"] as String? else { return false }
            countComparable = committed.countComparable
            try db.execute(
                sql: """
                    DELETE FROM ledgerAlbums WHERE sourceID = ? AND albumID IN (
                        SELECT albumID FROM ledgerPendingAlbums WHERE sourceID = ? AND signature IS NULL
                    )
                    """,
                arguments: [sourceID, sourceID]
            )
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO ledgerAlbums (sourceID, albumID, signature)
                    SELECT sourceID, albumID, signature FROM ledgerPendingAlbums
                    WHERE sourceID = ? AND signature IS NOT NULL
                    """,
                arguments: [sourceID]
            )
            try db.execute(
                sql: """
                    DELETE FROM ledgerSongs WHERE sourceID = ? AND songID IN (
                        SELECT songID FROM ledgerPendingSongs WHERE sourceID = ? AND albumID IS NULL
                    )
                    """,
                arguments: [sourceID, sourceID]
            )
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO ledgerSongs (sourceID, songID, albumID)
                    SELECT sourceID, songID, albumID FROM ledgerPendingSongs
                    WHERE sourceID = ? AND albumID IS NOT NULL ORDER BY rowid
                    """,
                arguments: [sourceID]
            )
        }
        let songCount = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM ledgerSongs WHERE sourceID = ?", arguments: [sourceID]
        ) ?? 0
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO ledgerSources (sourceID, generation, songCount, countComparable, updatedAt)
                VALUES (?, ?, ?, ?, ?)
                """,
            arguments: [sourceID, generation, songCount, countComparable, Date().timeIntervalSince1970]
        )
        try clearPending(db, sourceID: sourceID)
        return true
    }

    /// 走查版的专辑指纹换进正式表:只动不同的行。两张表都按专辑 id 排,逐行对照、按顺序写。
    private static func replaceAlbums(_ db: Database, sourceID: String) throws {
        try db.execute(
            sql: """
                DELETE FROM ledgerAlbums WHERE sourceID = ? AND NOT EXISTS (
                    SELECT 1 FROM ledgerPendingAlbums p WHERE p.sourceID = ledgerAlbums.sourceID
                    AND p.albumID = ledgerAlbums.albumID AND p.signature IS NOT NULL
                )
                """,
            arguments: [sourceID]
        )
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO ledgerAlbums (sourceID, albumID, signature)
                SELECT p.sourceID, p.albumID, p.signature FROM ledgerPendingAlbums p
                WHERE p.sourceID = ? AND p.signature IS NOT NULL AND NOT EXISTS (
                    SELECT 1 FROM ledgerAlbums a WHERE a.sourceID = p.sourceID
                    AND a.albumID = p.albumID AND a.signature = p.signature
                )
                ORDER BY p.albumID
                """,
            arguments: [sourceID]
        )
    }

    /// 走查版的歌曲归属换进正式表。多数完整走查里几乎没有歌换专辑:先和正式表逐行比,变得不多就只写变了的;
    /// 第一次建账本、或者变得太多时按 id 顺序整批换。歌曲 id 是随机串,照读到的顺序插,三十多万首要写 2 GB。
    private static func replaceSongs(_ db: Database, sourceID: String) throws {
        if let changes = try songChanges(db, sourceID: sourceID) {
            let remove = try db.cachedStatement(sql: "DELETE FROM ledgerSongs WHERE sourceID = ? AND songID = ?")
            for songID in changes.removed.sorted() { try remove.execute(arguments: [sourceID, songID]) }
            let insert = try db.cachedStatement(
                sql: "INSERT OR REPLACE INTO ledgerSongs (sourceID, songID, albumID) VALUES (?, ?, ?)"
            )
            for (songID, albumID) in changes.updated.sorted(by: { $0.key < $1.key }) {
                try insert.execute(arguments: [sourceID, songID, albumID])
            }
            return
        }
        // 按专辑查的索引最后整个重建:它的顺序和歌曲 id 无关,边插边维护又是随机写。
        try db.execute(sql: "DROP INDEX IF EXISTS ledgerSongs_album")
        try db.execute(sql: "DELETE FROM ledgerSongs WHERE sourceID = ?", arguments: [sourceID])
        // 漂移重读过的同一首歌以最后读到的为准。
        try db.execute(
            sql: """
                INSERT OR REPLACE INTO ledgerSongs (sourceID, songID, albumID)
                SELECT sourceID, songID, albumID FROM ledgerPendingSongs
                WHERE sourceID = ? AND albumID IS NOT NULL ORDER BY songID, rowid
                """,
            arguments: [sourceID]
        )
        try db.execute(sql: "CREATE INDEX ledgerSongs_album ON ledgerSongs (sourceID, albumID)")
    }

    private struct SongChanges {
        var updated: [String: String] = [:]
        // crash-pattern: allow song-id-collection-property 至多 songChangeLimit 首(再多就整批换),一次转正里用完即丢
        var removed: [String] = []
    }

    /// 逐行改一首约写几十 KB,整批换约写一两百 MB;变化超过这么多就整批换。
    private static func songChangeLimit(recorded: Int) -> Int { max(500, recorded / 100) }

    /// 走查记下的和正式表差在哪;还没有正式账本、或者差得太多时为 nil。
    private static func songChanges(_ db: Database, sourceID: String) throws -> SongChanges? {
        guard let recorded = try committedHead(db, sourceID: sourceID)?.songCount, recorded > 0 else { return nil }
        let limit = songChangeLimit(recorded: recorded)
        var changes = SongChanges()
        var walked = Set<Int>(minimumCapacity: recorded)
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT p.songID, p.albumID, s.albumID FROM ledgerPendingSongs p
                LEFT JOIN ledgerSongs s ON s.sourceID = p.sourceID AND s.songID = p.songID
                WHERE p.sourceID = ? AND p.albumID IS NOT NULL ORDER BY p.rowid
                """,
            arguments: [sourceID]
        )
        while let row = try rows.next() {
            let songID: String = row[0], albumID: String = row[1], previous: String? = row[2]
            walked.insert(fingerprint(songID))
            if previous == albumID {
                // 同一首重读过:后读到的又和账本一致了。
                if !changes.updated.isEmpty { changes.updated[songID] = nil }
            } else {
                changes.updated[songID] = albumID
                guard changes.updated.count <= limit else { return nil }
            }
        }
        let known = try String.fetchCursor(
            db, sql: "SELECT songID FROM ledgerSongs WHERE sourceID = ?", arguments: [sourceID]
        )
        while let songID = try known.next() {
            if walked.contains(fingerprint(songID)) { continue }
            changes.removed.append(songID)
            guard changes.updated.count + changes.removed.count <= limit else { return nil }
        }
        return changes
    }
}
