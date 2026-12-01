import Foundation
import GRDB

/// 系统自带的本地化比较(`NSString.localizedCompare` 一类)对个别真实字符串并不是一致的全序:`compare(a, b)` 与
/// `compare(b, a)` 可能互相矛盾(真机:韩文夹拉丁字母与括号的一条标题,对一个单独的韩文字)。按它建的索引从建好
/// 那一刻起就可能内部不一致,之后改一行、删一行时 SQLite 在索引里找不到那一行的条目,报
/// 「database disk image is malformed」;文件没坏,是索引不能用。
///
/// 这些索引只是加速排序用的:验证不过(或写入因它失败)就拆掉并「隔离」,隔离期间不再补建,
/// 依赖它的查询走同一句 ORDER BY 的整表排序,结果照样对,只是慢。隔离名单连同它对应的排序身份
/// (语言 + 系统版本,即 `collationLocale` / `collationSystem` 两个 meta)记在 `catalogMeta` 里;
/// 身份变了(打开时拆索引那一步)名单作废、索引重新有一次机会。
extension LibraryCatalog.MetaKey {
    /// 隔离中的索引名,逗号分隔。
    static let indexQuarantineNames = "localizedIndexes.quarantine.names"
    /// 隔离名单对应的排序身份(`LibraryCatalog.collationIdentity(in:)`);与现在的身份不同就等于没有名单。
    static let indexQuarantineIdentity = "localizedIndexes.quarantine.identity"
    /// 已经验证过本地化索引的排序身份。每建一条本地化索引就清掉;没记或身份不同就要验证一遍。
    static let indexVerifiedIdentity = "localizedIndexes.verified.identity"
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
        public let milliseconds: Double
        /// 这次新隔离的索引名。
        public let quarantined: [String]
        /// `integrity_check` 报了、但对不到本地化索引上的条数(不处理,只记)。
        public let otherFindings: Int
    }

    /// 一条要验证的本地化索引(重验也用,见 `LibraryCatalog+IndexRequalification.swift`)。
    struct IndexVerificationTarget: Sendable {
        let name: String
        let table: String
        let rootPage: Int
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
        try removeMeta(MetaKey.indexVerifiedIdentity, in: db)
        try removeRequalification(in: db)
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

    /// 验证本地化索引内部是否一致;不需要(这个身份下已验证过)返回 nil。验证不过的拆掉并隔离。
    ///
    /// 做法:对有本地化索引的每张表(歌曲、专辑、艺人)跑一遍 `PRAGMA integrity_check(表名)`,在另开的一条只读连接上
    /// (`integrityCheckMessages`,不占连接池里的读连接)。它看的是 WAL 快照,不挡写入;一遍同时检查这张表的所有索引,所以每张表只扫一次(整个 483 MB 的
    /// 目录在 Mac 上共 16–25 s,几乎都是歌曲表;只验一条索引省不了多少,而且「行缺失」要逐行回查才发现,
    /// 比较行数的便宜办法发现不了先后错乱)。它不能中途打断,所以只在表与表之间看 `isCancelled`:让路了就
    /// 返回 nil,不记「已验证」,下一轮空闲再来。报告里点名某条本地化索引(「… missing from index X」
    /// 「wrong # of entries in index X」)或指向它的根页(「Tree N page …」)的算它验证不过;对不到本地化索引上的
    /// 发现只计数(`otherFindings`),不当成索引问题处理。
    @discardableResult
    public func verifyLocalizedIndexesIfNeeded(
        isCancelled: () -> Bool = { false },
        onQuarantined: (LocalizedIndexQuarantine) -> Void = { _ in }
    ) throws -> LocalizedIndexVerification? {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let plan = try pool.read { db -> (identity: String, targets: [IndexVerificationTarget])? in
            guard let identity = try Self.verificationIdentityIfNeeded(in: db) else { return nil }
            let quarantined = try Self.quarantinedIndexNames(in: db)
            let rows = try Row.fetchAll(
                db, sql: "SELECT name, tbl_name, rootpage FROM sqlite_master WHERE type = 'index'"
            )
            let targets = rows.compactMap { row -> IndexVerificationTarget? in
                let name: String = row["name"]
                guard LibraryCatalogSchema.localizedIndexNames.contains(name), !quarantined.contains(name) else { return nil }
                return IndexVerificationTarget(name: name, table: row["tbl_name"], rootPage: row["rootpage"])
            }
            return (identity, targets)
        }
        guard let plan else { return nil }

        var failures: [String: String] = [:]
        var otherFindings = 0
        for table in Set(plan.targets.map(\.table)).sorted() {
            if isCancelled() { return nil }
            let messages = try integrityCheckMessages(table: table)
            let result = Self.attribute(messages, to: plan.targets.filter { $0.table == table })
            failures.merge(result.failed) { first, _ in first }
            otherFindings += result.other
        }

        let added = try pool.write { db -> [String] in
            // 身份在验证期间变了(同一进程里不会发生,保险):结果作废,不记「已验证」。
            guard try Self.collationIdentity(in: db) == plan.identity else { return [] }
            let added = try Self.quarantineIndexes(failures.keys.sorted(), in: db)
            // 验证隔离的是已知不可用:不进重验名单,正在重验的也作罢。
            try Self.forgetRequalification(of: failures.keys.sorted(), in: db)
            try Self.setMeta(MetaKey.indexVerifiedIdentity, plan.identity, in: db)
            return added
        }
        for name in added {
            onQuarantined(LocalizedIndexQuarantine(name: name, reason: .verification, detail: failures[name] ?? "-"))
        }
        return LocalizedIndexVerification(
            indexCount: plan.targets.count,
            milliseconds: (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000,
            quarantined: added,
            otherFindings: otherFindings
        )
    }

    /// 对一张表跑 `PRAGMA integrity_check`,在**自己另开的一条只读连接**上,跑完就关。
    ///
    /// 不用连接池里的读连接:池里一共只有 `LibraryScale.maximumReaderCount`(2)条,这一遍在几十万首的库上要几十秒
    /// (真机 37 万首:三张表共 45 s)。占着其中一条的这段时间里,别的读全挤在剩下那一条后面,主线程上的读也在内 ——
    /// 真机启动后的那一分钟里主线程的等待栈就停在连接池的信号量上。另开的连接读的同样是 WAL 快照,不挡写入;
    /// 页缓存与池里的连接一样大,用完随连接一起还掉。测试给的连接设置(换掉比较器)在这条连接上照样执行,
    /// 不然它会按系统自带的比较去验,验不出不一致。
    func integrityCheckMessages(table: String) throws -> [String] {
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
        let connection = try DatabaseQueue(path: base.path, configuration: configuration)
        defer { try? connection.close() }
        return try connection.read { db in
            try String.fetchAll(db, sql: "PRAGMA integrity_check(\"\(table)\")")
        }
    }

    /// 把一张表的 `integrity_check` 报告分到各条本地化索引上。一行报告里没有「索引名」与「根页」时对不上。
    static func attribute(
        _ messages: [String], to targets: [IndexVerificationTarget]
    ) -> (failed: [String: String], other: Int) {
        var failed: [String: String] = [:]
        var other = 0
        for message in messages where message != "ok" {
            var matched = false
            for target in targets where mentions(message, index: target.name) || message.contains("Tree \(target.rootPage) page") {
                matched = true
                if failed[target.name] == nil { failed[target.name] = String(message.prefix(160)) }
            }
            if !matched { other += 1 }
        }
        return (failed, other)
    }

    /// 报告里有没有 `index <名字>`(名字后面不能还是标识符字符,免得 `x` 对上 `x_y`)。
    private static func mentions(_ message: String, index name: String) -> Bool {
        var searchRange = message.startIndex..<message.endIndex
        while let found = message.range(of: "index \(name)", range: searchRange) {
            guard found.upperBound < message.endIndex else { return true }
            let next = message[found.upperBound]
            if !(next.isLetter || next.isNumber || next == "_") { return true }
            searchRange = found.upperBound..<message.endIndex
        }
        return false
    }

    // MARK: - 写入失败后的自愈

    /// 一次目录写入因 `SQLITE_CORRUPT` 失败后:把所有本地化排序索引拆掉并隔离,调用方随后把同一笔写入重试一次。
    /// 返回 true:是索引损坏的错误、而且这次真的动了索引,值得重试;false:不是这类错误,或者本地化索引早就
    /// 都隔离了(再失败说明是文件真的坏了,不重试)。
    ///
    /// 为什么一律全隔离、不先验证找出元凶:错误里没有索引名;验证要扫表十几秒,而这条路可能在主线程的同步冲洗上。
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
