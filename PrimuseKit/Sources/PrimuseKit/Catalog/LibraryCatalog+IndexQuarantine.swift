import Foundation
import GRDB

/// 系统自带的本地化比较(`NSString.localizedCompare` 一类)对个别真实字符串并不是一致的全序:`compare(a, b)` 与
/// `compare(b, a)` 可能互相矛盾(真机:韩文夹拉丁字母与括号的一条标题,对一个单独的韩文字)。按它建的索引从建好
/// 那一刻起就可能内部不一致,之后改一行、删一行时 SQLite 在索引里找不到那一行的条目,报
/// 「database disk image is malformed」;文件没坏,是索引不能用。
///
/// 这些索引只是加速排序用的:验证不过(或写入因它失败)就拆掉并「隔离」,隔离期间不再补建,
/// 依赖它的查询走同一句 ORDER BY 的整表排序,结果照样对,只是慢。隔离名单连同它对应的排序身份
/// (语言 + 系统版本,即 `collationLocale` / `collationSystem` 两个 meta)记在 `catalogMeta` 里。
/// 换了语言、升了系统大版本(打开时拆索引那一步)名单作废、索引重新有一次机会;只是小版本升级,验证不过的那几条带到新身份
/// 下继续隔离(`unfitIndexNames`):排不出一致先后是曲库里的名字与系统比较器合起来的事,小版本不改它,
/// 重建再验证一遍在八十几万首的库上要占满处理器几分钟,结果还是拆掉。
extension LibraryCatalog.MetaKey {
    /// 隔离中的索引名,逗号分隔。
    static let indexQuarantineNames = "localizedIndexes.quarantine.names"
    /// 隔离名单对应的排序身份(`LibraryCatalog.collationIdentity(in:)`);与现在的身份不同就等于没有名单。
    static let indexQuarantineIdentity = "localizedIndexes.quarantine.identity"
    /// 已经验证过本地化索引的排序身份。每建一条本地化索引就清掉;没记或身份不同就要验证一遍。
    static let indexVerifiedIdentity = "localizedIndexes.verified.identity"
    /// 验证走到了哪一行(`LibraryCatalog.saveIndexCheckCursor`):让路、被杀之后从这儿接着核对。
    static let indexVerifyCursor = "localizedIndexes.verify.cursor"
}

extension LibraryCatalog {
    /// 为什么隔离一条索引(进日志)。
    public enum LocalizedIndexQuarantineReason: String, Sendable, Equatable {
        case verification = "verification"
        case writeFailure = "write failure"
    }

    /// 一条索引被隔离的记录,给日志。`detail` 只含 SQLite 的说明(例如「row 12 missing from index album_title」),
    /// 不含标题、路径这类个人数据。
    public struct LocalizedIndexQuarantine: Sendable, Equatable {
        public let name: String
        public let reason: LocalizedIndexQuarantineReason
        public let detail: String
    }

    /// 一次验证的结果,给日志。
    public struct LocalizedIndexVerification: Sendable, Equatable {
        /// 验证了几条索引。
        public let indexCount: Int
        /// 这一次实际核对用掉的毫秒数,不含两批之间让出的;接着上次做的只算这一次的。
        public let milliseconds: Double
        /// 这次新隔离的索引名。
        public let quarantined: [String]
    }

    /// 一批核对的结果。
    struct IndexCheckBatch {
        /// 后面还有行时,这一批最后一行;nil:到头了,条目总数也核对过了。
        var lastRowid: Int64?
        /// 对不上的索引与说明(只含行号与索引名)。
        var inconsistent: [(name: String, detail: String)] = []
    }

    // MARK: - 状态

    /// 现在的排序身份:语言标识与系统版本串(打开时与建索引时的比较就用这两个 meta)。
    static func collationIdentity(in db: Database) throws -> String {
        let locale = try metaValue(MetaKey.collationLocale, in: db) ?? "-"
        let system = try metaValue(MetaKey.collationSystem, in: db) ?? "-"
        return "\(locale)\u{1}\(system)"
    }

    /// 隔离中的本地化索引名。名单是按别的身份记的就当没有。
    static func quarantinedIndexNames(in db: Database) throws -> Set<String> {
        guard let raw = try metaValue(MetaKey.indexQuarantineNames, in: db), !raw.isEmpty else { return [] }
        let identity = try collationIdentity(in: db)
        guard try metaValue(MetaKey.indexQuarantineIdentity, in: db) == identity else { return [] }
        return Set(raw.split(separator: ",").map(String.init))
    }

    /// 身份变了:名单与「已验证」记号都作废。在打开时拆索引的那个事务里做。
    static func clearIndexQuarantine(in db: Database) throws {
        try removeMeta(MetaKey.indexQuarantineNames, in: db)
        try removeMeta(MetaKey.indexQuarantineIdentity, in: db)
        try forgetIndexVerification(in: db)
        try removeRequalification(in: db)
    }

    /// 建了新的本地化索引:「已验证」记号与走到一半的进度都不作数,从头核对。与建索引同一个事务。
    static func forgetIndexVerification(in db: Database) throws {
        try removeMeta(MetaKey.indexVerifiedIdentity, in: db)
        try removeMeta(MetaKey.indexVerifyCursor, in: db)
    }

    /// 语言没变、系统大版本也没变时,已经判定不可用的索引:隔离中、又不在等重验的(验证不过的,或者重验的次数用完了)。
    /// 写入失败时一并拆掉、还没轮到重验的不算,它们在新身份下照常补建。在换掉身份之前调用。
    static func unfitIndexNames(
        afterChangingTo locale: String, systemVersion: String, in db: Database
    ) throws -> [String] {
        guard try metaValue(MetaKey.collationLocale, in: db) == locale,
              let previous = try metaValue(MetaKey.collationSystem, in: db).flatMap(majorVersion),
              previous == majorVersion(systemVersion) else { return [] }
        let waiting = try requalificationState(in: db)
        return try quarantinedIndexNames(in: db).filter { !waiting.names.contains($0) && waiting.current != $0 }.sorted()
    }

    /// 系统版本串里的头一段数字(「Version 27.3.1 (Build …)」的 27);串的其余部分随语言变,不看。
    static func majorVersion(_ systemVersion: String) -> String? {
        let digits = systemVersion.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : String(digits)
    }

    /// 拆掉这些索引并记进隔离名单(在调用方的写事务里)。返回这次新加进名单的名字。
    /// 只认登记过的本地化索引。拆索引不调用比较器,只把页挂回空闲链,所以在不一致的索引上也一样安全。
    @discardableResult
    static func quarantineIndexes(_ names: [String], in db: Database) throws -> [String] {
        var active = try quarantinedIndexNames(in: db)
        var added: [String] = []
        for name in names where LibraryCatalogSchema.localizedIndexNames.contains(name) {
            try db.execute(sql: "DROP INDEX IF EXISTS \(name)")
            if active.insert(name).inserted { added.append(name) }
        }
        try setMeta(MetaKey.indexQuarantineNames, active.sorted().joined(separator: ","), in: db)
        try setMeta(MetaKey.indexQuarantineIdentity, try collationIdentity(in: db), in: db)
        // 隔离的不算待建:没有别的缺口了就把待建记号清掉,后台不会为它们空转。
        try notePendingSortIndexes(in: db)
        return added
    }

    /// 现在隔离中的本地化索引名(给界面之外的诊断与测试)。
    public func quarantinedLocalizedIndexNames() throws -> Set<String> {
        try pool.read { db in try Self.quarantinedIndexNames(in: db) }
    }

    /// 本地化索引在这个排序身份下还没验证过,要在后台验证一遍(现有目录第一次、每次补建了索引之后)。
    /// 导入还在跑、索引还留着没建(批量写入中)时不验证。
    public func needsLocalizedIndexVerification() throws -> Bool {
        try pool.read { db in try Self.verificationIdentityIfNeeded(in: db) != nil }
    }

    /// 后台还有没做完的索引维护:补建、验证或重验(写入失败自愈后隔离的索引再得一次机会)。
    /// 空闲维护按它决定要不要再来一轮。
    public func hasPendingIndexMaintenance() throws -> Bool {
        try hasPendingSortIndexes() || needsLocalizedIndexVerification() || hasPendingIndexRequalification()
    }

    /// 目录里一行都还没有(刚新建):本地化索引都是空的,没有可验证的,记成当前身份下已验证。
    /// 不这样记的话每一份新目录都「还欠一次验证」;验证要等到可以做后台维护的时候,等不到(App 在后台、设备发热)
    /// 镜像就每隔一会儿回来问一次。之后整库导入补建索引时这个记号照常被清掉,真有数据的索引照常验证。
    /// 已经有行的目录(这一步之前建的)不记,留给后台验证一遍。
    static func markLocalizedIndexesVerifiedIfEmpty(in db: Database) throws {
        let hasRows = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM song) OR EXISTS (SELECT 1 FROM album) OR EXISTS (SELECT 1 FROM artist)
            """) ?? true
        guard !hasRows else { return }
        try setMeta(MetaKey.indexVerifiedIdentity, try collationIdentity(in: db), in: db)
    }

    private static func verificationIdentityIfNeeded(in db: Database) throws -> String? {
        guard try metaValue(MetaKey.importState, in: db) != "running",
              try metaValue(MetaKey.sortIndexesDeferred, in: db) != "1" else { return nil }
        let identity = try collationIdentity(in: db)
        return try metaValue(MetaKey.indexVerifiedIdentity, in: db) == identity ? nil : identity
    }

    // MARK: - 验证

    /// 验证本地化索引内部是否一致;不需要(这个身份下已验证过)返回 nil,中途让路也返回 nil。验证不过的拆掉并隔离。
    ///
    /// 做法见 `checkLocalizedIndexes`:一批一批按行号核对,走到哪记到哪。`isCancelled` 每批之间问一次,让路了就把位置
    /// 存下,下一轮从那儿接着,不从头来;`pace` 在每批之后调用,参数是这一批用掉的秒数,由调用方决定让出多久。
    /// 对不上的那一条当场拆掉并隔离,不等整遍走完,剩下的行也不再为它核对。
    @discardableResult
    public func verifyLocalizedIndexesIfNeeded(
        batchRows: Int = LibraryScale.importBatchSize,
        isCancelled: () -> Bool = { false },
        pace: (TimeInterval) -> Void = { _ in },
        onQuarantined: (LocalizedIndexQuarantine) -> Void = { _ in }
    ) throws -> LocalizedIndexVerification? {
        let plan = try pool.read { db -> (identity: String, names: Set<String>)? in
            guard let identity = try Self.verificationIdentityIfNeeded(in: db) else { return nil }
            let quarantined = try Self.quarantinedIndexNames(in: db)
            return (identity, try Self.presentLocalizedIndexNames(in: db).subtracting(quarantined))
        }
        guard let plan else { return nil }

        var quarantined: [String] = []
        let worked = try checkLocalizedIndexes(
            plan.names, cursorKey: MetaKey.indexVerifyCursor, batchRows: batchRows, isCancelled: isCancelled, pace: pace,
            onInconsistent: { name, detail in
                let added = try pool.write { db -> [String] in
                    // 身份在验证期间变了(同一进程里不会发生,保险):结果作废。
                    guard try Self.collationIdentity(in: db) == plan.identity else { return [] }
                    // 验证隔离的是已知不可用:不进重验名单,正在重验的也作罢。
                    try Self.forgetRequalification(of: [name], in: db)
                    return try Self.quarantineIndexes([name], in: db)
                }
                guard !added.isEmpty else { return }
                quarantined.append(name)
                onQuarantined(LocalizedIndexQuarantine(name: name, reason: .verification, detail: detail))
            }
        )
        guard let worked else { return nil }
        let isComplete = try pool.write { db -> Bool in
            // 位置没了:走完之后到这里又建了本地化索引(见 `checkLocalizedIndexes`)。
            let wasReset = try !plan.names.isEmpty && Self.metaValue(MetaKey.indexVerifyCursor, in: db) == nil
            try Self.removeMeta(MetaKey.indexVerifyCursor, in: db)
            // 期间又建了本地化索引(同名的拆了重建也算),或者身份变了:不记「已验证」,下一轮再来。
            guard !wasReset, try Self.collationIdentity(in: db) == plan.identity,
                  try Self.presentLocalizedIndexNames(in: db).isSubset(of: plan.names) else { return false }
            try Self.setMeta(MetaKey.indexVerifiedIdentity, plan.identity, in: db)
            return true
        }
        guard isComplete else { return nil }
        return LocalizedIndexVerification(
            indexCount: plan.names.count, milliseconds: worked * 1_000, quarantined: quarantined
        )
    }

    // MARK: - 逐行核对

    /// 每走这么多批把位置存一次(让路时也存):被杀最多重做这几批,也不必每批都提交一个写事务。
    static let indexCheckBatchesPerSave = 10

    /// 核对这些本地化索引:歌曲表里的每一行,按索引自己的比较去找,都要找得到自己的条目;走完再比条目总数。
    /// 返回实际核对用掉的秒数;nil:中途让路了,位置存在 `cursorKey` 下,同一个身份、同样这几条索引再调用时从那儿接着
    /// (期间又建了索引的也是 nil,见下)。
    ///
    /// 与 `PRAGMA integrity_check` 判「row N missing from index X」是同一个找法,结论一样。不用它,因为它一口气核对整张表的
    /// 二十来条索引,不能中途打断也不能接着做:八十几万首的库上为了一条、三条本地化索引占满处理器三分多钟,设备热了也停不下来,
    /// 被杀了从头再来;那几分钟里读快照一直不放,日志文件也回收不了。这里一批是一个短的读事务。
    ///
    /// 核对过的行之后再改,索引由 SQLite 逐行跟着维护,与验证过的目录之后再写入一样,不必回头再看。
    /// 期间拆了重建的索引是另一回事:前面的行没有在新的那条里核对过。所以一开始就把位置记下来,建索引的事务会清掉它
    /// (`forgetIndexVerification`),存位置时看到它没了就返回 nil,下次从头来。
    /// 读在另开的一条只读连接上(`openIndexCheckConnection`),不占连接池里的读连接。
    func checkLocalizedIndexes(
        _ names: Set<String>, cursorKey: String, batchRows: Int,
        isCancelled: () -> Bool, pace: (TimeInterval) -> Void,
        onInconsistent: (_ name: String, _ detail: String) throws -> Void
    ) throws -> TimeInterval? {
        var remaining = LibraryCatalogSchema.localizedIndexBuildOrder.filter { names.contains($0) }
        guard !remaining.isEmpty else { return 0 }
        let connection = try openIndexCheckConnection()
        defer { try? connection.close() }
        let covered = remaining
        var position = try pool.write { db -> Int64 in
            let stored = try Self.indexCheckCursor(cursorKey, covering: names, in: db)
            if try Self.metaValue(cursorKey, in: db) == nil {
                try Self.setIndexCheckCursor(stored, covering: covered, key: cursorKey, in: db)
            }
            return stored
        }
        var unsavedBatches = 0
        var worked: TimeInterval = 0
        while !remaining.isEmpty {
            if isCancelled() {
                if unsavedBatches > 0 { _ = try saveIndexCheckCursor(position, covering: remaining, key: cursorKey) }
                return nil
            }
            let startedAt = ProcessInfo.processInfo.systemUptime
            let batch = try connection.read { db -> IndexCheckBatch in
                // 期间被写入失败的自愈拆掉了的:不在了,不核对。
                let present = try Self.presentLocalizedIndexNames(in: db)
                remaining.removeAll { !present.contains($0) }
                return try Self.checkIndexEntries(of: remaining, after: position, limit: max(1, batchRows), in: db)
            }
            for finding in batch.inconsistent {
                remaining.removeAll { $0 == finding.name }
                try onInconsistent(finding.name, finding.detail)
            }
            let seconds = ProcessInfo.processInfo.systemUptime - startedAt
            worked += seconds
            guard let last = batch.lastRowid else { break }
            position = last
            unsavedBatches += 1
            if unsavedBatches >= Self.indexCheckBatchesPerSave {
                guard try saveIndexCheckCursor(position, covering: remaining, key: cursorKey) else { return nil }
                unsavedBatches = 0
            }
            pace(seconds)
        }
        return worked
    }

    /// `rowid` 之后的一批行在每条索引里找自己的条目;不满一批就是到头了,接着比条目总数。
    /// 在一个读事务里做,看到的是同一份数据。
    static func checkIndexEntries(
        of names: [String], after rowid: Int64, limit: Int, in db: Database
    ) throws -> IndexCheckBatch {
        var batch = IndexCheckBatch()
        guard !names.isEmpty else { return batch }
        guard let bounds = try Row.fetchOne(db.cachedStatement(sql: """
            SELECT max(id), count(*) FROM (SELECT rowid AS id FROM song NOT INDEXED WHERE rowid > ? ORDER BY rowid LIMIT ?)
            """), arguments: [rowid, limit]) else { return batch }
        let last: Int64? = bounds[0]
        let rowCount: Int = bounds[1]
        if let last, let row = try Row.fetchOne(
            db.cachedStatement(sql: indexEntryCheckSQL(names)), arguments: [rowid, last]
        ) {
            for (index, name) in names.enumerated() {
                let missing: Int64? = row[index]
                guard let missing else { continue }
                batch.inconsistent.append((name, "row \(missing) missing from index \(name)"))
            }
        }
        guard rowCount < limit else {
            batch.lastRowid = last
            return batch
        }
        // 多出来的条目(表达式索引删旧条目找不到时不报错,旧的就留下了):每条索引扫一遍数条目,几十万首不到一秒。
        let songs = try Int.fetchOne(db, sql: "SELECT count(id) FROM song") ?? 0
        for name in names where !batch.inconsistent.contains(where: { $0.name == name }) {
            let entries = try Int.fetchOne(db, sql: "SELECT count(kind) FROM song INDEXED BY \(name)") ?? 0
            if entries != songs { batch.inconsistent.append((name, "wrong # of entries in index \(name)")) }
        }
        return batch
    }

    /// 每条索引一列:这一批里第一个找不到自己条目的行号(都找得到就是 NULL)。
    /// 里层的条件与索引的列逐字相同(连 COLLATE),SQLite 才会按整个键去找;`INDEXED BY` 保证找的是这一条。
    static func indexEntryCheckSQL(_ names: [String]) -> String {
        var values: [String] = []
        var checks: [String] = []
        for (index, name) in names.enumerated() {
            let columns = keyColumns(ofLocalizedIndex: name)
            var conditions: [String] = []
            for (position, column) in columns.enumerated() {
                values.append("\(column) AS k\(index)_\(position)")
                conditions.append("\(column) = r.k\(index)_\(position)")
            }
            conditions.append("rowid = r.id")
            checks.append("""
                min(CASE WHEN (SELECT count(*) FROM song INDEXED BY \(name)
                    WHERE \(conditions.joined(separator: " AND "))) = 0 THEN r.id END)
                """)
        }
        return """
            SELECT \(checks.joined(separator: ", "))
            FROM (SELECT rowid AS id, \(values.joined(separator: ", ")) FROM song NOT INDEXED WHERE rowid > ? AND rowid <= ?) AS r
            """
    }

    /// 一条登记过的本地化索引在 `rowid` 之前的各列,照定义原样取出(带 COLLATE),定义改了这里跟着变。
    static func keyColumns(ofLocalizedIndex name: String) -> [String] {
        guard let sql = LibraryCatalogSchema.localizedIndexes.first(where: { $0.name == name })?.sql,
              let open = sql.firstIndex(of: "("), let close = sql.lastIndex(of: ")") else { return [] }
        var columns: [String] = []
        var current = ""
        var depth = 0
        for character in sql[sql.index(after: open)..<close] {
            if character == ",", depth == 0 {
                columns.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
                continue
            }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            current.append(character)
        }
        columns.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return Array(columns.prefix(while: { $0 != "rowid" }))
    }

    /// 核对走到了哪一行。返回 false:开始时记下的位置被清掉了,期间建过索引,走过的不作数,也不再存。
    func saveIndexCheckCursor(_ rowid: Int64, covering names: [String], key: String) throws -> Bool {
        try pool.write { db -> Bool in
            guard try Self.metaValue(key, in: db) != nil else { return false }
            try Self.setIndexCheckCursor(rowid, covering: names, key: key, in: db)
            return true
        }
    }

    /// 核对的位置连同它对应的索引与排序身份:「行号 ␂ 索引名 ␂ 身份」。
    static func setIndexCheckCursor(_ rowid: Int64, covering names: [String], key: String, in db: Database) throws {
        let identity = try collationIdentity(in: db)
        try setMeta(key, "\(rowid)\u{2}\(names.joined(separator: ","))\u{2}\(identity)", in: db)
    }

    /// 上次停下的位置;换了身份,或者这次要核对的索引那时没有全在核对,就从头(0)。
    static func indexCheckCursor(_ key: String, covering names: Set<String>, in db: Database) throws -> Int64 {
        guard let raw = try metaValue(key, in: db) else { return 0 }
        let identity = try collationIdentity(in: db)
        let parts = raw.split(separator: "\u{2}", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let rowid = Int64(parts[0]), parts[2] == identity,
              names.isSubset(of: parts[1].split(separator: ",").map(String.init)) else { return 0 }
        return rowid
    }

    /// 核对索引用的只读连接,自己另开一条,用完就关。
    ///
    /// 不用连接池里的读连接:池里一共只有 `LibraryScale.maximumReaderCount`(2)条,核对一遍要走很久,
    /// 占着其中一条,别的读全挤在剩下那一条后面,主线程上的读也在内 ——
    /// 真机启动后的那一分钟里主线程的等待栈就停在连接池的信号量上。另开的连接读的同样是 WAL 快照,不挡写入;
    /// 页缓存与池里的连接一样大,用完随连接一起还掉。测试给的连接设置(换掉比较器)在这条连接上照样执行,
    /// 不然它会按系统自带的比较去验,验不出不一致。
    func openIndexCheckConnection() throws -> DatabaseQueue {
        let base = live
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        configuration.label = "Primuse library catalog index check"
        configuration.prepareDatabase { db in
            try db.execute(sql: """
                PRAGMA cache_size = -\(LibraryScale.connectionCacheKiB);
                PRAGMA temp_store = FILE;
                PRAGMA mmap_size = \(LibraryScale.mmapSize);
                """)
            Self.traceSlowStatements(on: db, connection: "index-check")
        }
        if let extraPrepare = base.connectionExtraPrepare { configuration.prepareDatabase(extraPrepare) }
        return try DatabaseQueue(path: base.path, configuration: configuration)
    }

    /// 测试:对一张表跑 SQLite 自己的 `PRAGMA integrity_check`,拿来对照逐行核对的结论。
    /// App 里不跑它:整张表的所有索引一口气查完,大曲库上几分钟停不下来(见 `checkLocalizedIndexes`)。
    func integrityCheckMessages(table: String) throws -> [String] {
        let connection = try openIndexCheckConnection()
        defer { try? connection.close() }
        return try connection.read { db in
            try String.fetchAll(db, sql: "PRAGMA integrity_check(\"\(table)\")")
        }
    }

    // MARK: - 写入失败后的自愈

    /// 一次目录写入因 `SQLITE_CORRUPT` 失败后:把所有本地化排序索引拆掉并隔离,调用方随后把同一笔写入重试一次。
    /// 返回 true:是索引损坏的错误、而且这次真的动了索引,值得重试;false:不是这类错误,或者本地化索引早就
    /// 都隔离了(再失败说明是文件真的坏了,不重试)。
    ///
    /// 为什么一律全隔离、不先验证找出元凶:错误里没有索引名;验证要逐行核对几十秒,而这条路可能在主线程的同步冲洗上。
    /// 代价是没问题的那几条也暂时不用(整表排序、结果按修订号缓存),直到后台把它们一条一条验证后补回来
    /// (`requalifyLocalizedIndexesIfNeeded`);验证不过的留在名单里,直到系统或语言变了、名单作废为止。
    /// 有一条「已建、未验证」的索引时嫌疑在它身上:只拆它,其余不动;同一笔写入因此可能自愈两次。
    /// 拆索引在自己的一个事务里,不调用比较器;被杀就回滚,下次写入照样失败、照样自愈。
    /// 失败的写入本身随事务回滚,什么也没写进去。
    @discardableResult
    public func healLocalizedIndexesAfterCorruptWrite(
        _ error: Error, onQuarantined: (LocalizedIndexQuarantine) -> Void = { _ in }
    ) throws -> Bool {
        guard LibraryCatalogWriteFailure.isIndexCorruption(error) else { return false }
        let detail = (error as? DatabaseError)?.message ?? "-"
        let (added, droppedLegacyTitle) = try pool.write { db -> (added: [String], droppedLegacyTitle: Bool) in
            var requalification = try Self.requalificationState(in: db)
            if let suspect = requalification.current {
                requalification.current = nil
                if try Self.presentLocalizedIndexNames(in: db).contains(suspect) {
                    // 有一条「已建、未验证」的索引:嫌疑在它身上,只拆它(定论,不再重验),别的原样留着。
                    // 真正的元凶若是另一条,重试还会失败,下一次自愈没有嫌疑了,再全部拆掉(镜像允许同一笔写入两次)。
                    requalification.names.remove(suspect)
                    try Self.saveRequalificationState(requalification, in: db)
                    return (try Self.quarantineIndexes([suspect], in: db), false)
                }
                // 记号还在、索引已不在:只清记号,按没有嫌疑处理。
                try Self.saveRequalificationState(requalification, in: db)
            }
            let added = try Self.quarantineIndexes(LibraryCatalogSchema.localizedIndexes.map(\.name), in: db)
            // 旧版的标题索引不在登记表里,但失败的写入可能就是它造成的(它还没被二进制键索引换掉):也拆,不进隔离名单。
            // 专辑墙、艺人列表的旧索引(切换之前还在的 `album_title`、`artist_name`)也一样。
            let droppedTitle = try Self.dropLegacyTitleIndex(in: db)
            let droppedNames = try Self.dropLegacyNameIndexes(in: db)
            let droppedLegacyTitle = droppedTitle || droppedNames > 0
            // 没有剩下的本地化索引可验证了。
            try Self.forgetIndexVerification(in: db)
            try Self.setMeta(MetaKey.indexVerifiedIdentity, try Self.collationIdentity(in: db), in: db)
            // 这次新隔离的(不含早就隔离的,尤其不含验证隔离的)再得一次机会,在后台一条一条验证。
            try Self.offerForRequalification(added, in: db)
            return (added, droppedLegacyTitle)
        }
        for name in added {
            onQuarantined(LocalizedIndexQuarantine(name: name, reason: .writeFailure, detail: detail))
        }
        return !added.isEmpty || droppedLegacyTitle
    }
}
