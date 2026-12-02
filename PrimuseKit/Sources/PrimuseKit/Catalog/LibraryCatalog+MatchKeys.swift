import CryptoKit
import Foundation
import GRDB
import os

/// 歌单占位按「标题主体」找歌(`playlistMatchCandidates`)走存下来的 `song.matchKey` 和它的索引 `song_match`,不再把整库的标题读一遍。
///
/// 为什么要验证:`matchKey` 是写入时 `ExternalTrackMatchPolicy.normalizedCoreTitle` 的结果,这个函数的输出会随系统(ICU 的繁简转写数据、
/// Foundation 的折叠)或随 App 版本变。存着的键只有在「每一行都等于现在这个函数对原标题算出的值」时才能代替现算;否则按键查会漏行
/// (结果与整库现算不同)。所以 `catalogMeta` 里记一个 `matchKeys.verified = "<指纹>:<修订号>"`:
/// - 指纹 = 一组固定的探针标题经 `matchKey(forTitle:)` 算出的结果的哈希(函数的行为变了,指纹就变);
/// - 修订号 = 每一行的键都被确认等于「现在的函数对原标题算的值」时目录的修订号。
/// 接力:`bumpRevision` 是本版所有写路径推进修订号的唯一一处,本版的每一次写都经 `LibraryCatalogDerivedFields.make` 重算键,
/// 所以修订号推进时若记号恰好是「当前指纹:推进前的修订号」,就在同一个事务里推进成「当前指纹:新的修订号」。
/// 旧版的写不会推进记号(修订号动了、记号没动),指纹变了也对不上:这时记号失效,查询走整库现算,后台验证一遍再记上。
///
/// 一次验证(`runMatchKeyWork`)的状态,全部在 `catalogMeta`:
/// - `matchKeys.verified`:见上。没有或对不上当前的「指纹:修订号」就是还没验证。
/// - `matchKeys.pass` = "<指纹>:<修订号>:<游标>":一遍验证走到哪(行号大于游标的还没看)。修订号随 `bumpRevision` 同样接力;
///   跟当前的指纹、修订号对不上(旧版写过、系统升级)就从头来。
/// - 每批至多 500 行一个写事务:读行、现算键、键变了的才写,同一个事务里推进游标;被杀就整批回滚,下次从游标接着做。
///   走到末尾没有下一行时,同一个事务里记 `matchKeys.verified = "<指纹>:<此刻的修订号>"` 并清掉 `matchKeys.pass`。
///   验证期间本版的写按行重算键,不会被覆盖(读行与写键在同一个写事务里,中间没有别人的写)。
extension LibraryCatalog {
    enum MatchKeyMeta {
        static let verified = "matchKeys.verified"
        static let pass = "matchKeys.pass"
    }

    /// 一遍验证的进度记号。
    struct MatchKeyPass: Equatable {
        var fingerprint: String
        var revision: Int64
        var cursor: Int64

        init(fingerprint: String, revision: Int64, cursor: Int64) {
            self.fingerprint = fingerprint
            self.revision = revision
            self.cursor = cursor
        }

        init?(text: String) {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, let revision = Int64(parts[1]), let cursor = Int64(parts[2]) else { return nil }
            self.init(fingerprint: String(parts[0]), revision: revision, cursor: cursor)
        }

        var text: String { "\(fingerprint):\(revision):\(cursor)" }
    }

    /// 一遍验证做完的记录,给日志。
    public struct MatchKeyVerification: Sendable, Equatable {
        /// 这一次调用里看过的行数。
        public let rows: Int
        /// 其中键不对、被重写的行数。
        public let rewritten: Int
        public let milliseconds: Double
    }

    private enum MatchKeyStep {
        case idle, notNow
        case progress(rows: Int, rewritten: Int)
        case finished(rows: Int, rewritten: Int)
    }

    // MARK: - 指纹

    /// 测试用:换掉指纹(造出「系统升级后函数的输出变了」)。进程里共用,用完要还原,用它的测试串行跑。
    static let matchKeyFingerprintOverrideForTesting = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// 当前指纹:每个进程只算一次(探针不多,但第一次调用要加载繁简转写数据)。
    static var matchKeyFingerprint: String {
        matchKeyFingerprintOverrideForTesting.withLock { $0 } ?? computedMatchKeyFingerprint
    }

    private static let computedMatchKeyFingerprint: String = {
        var hasher = SHA256()
        for probe in matchKeyProbeTitles {
            hasher.update(data: Data(LibraryCatalogDerivedFields.matchKey(forTitle: probe).utf8))
            hasher.update(data: Data([0x1F]))
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    /// 探针:`normalizedCoreTitle` 做的每一件事都要碰到(繁简、全角半角、半角片假名、谚文的组合与分解、变音符与大小写、连字、
    /// 每一种括号、版本与附注的后缀、首尾空白、空串、NUL)。都是合成的,不来自任何人的曲库。
    static let matchKeyProbeTitles: [String] = [
        "", " ", "  Syn Title  ", "Syn Title", "SYN TITLE", "syn title", "Syn_Title", "Syn-Title", "Syn.Title!", "a\tb", "a\u{3000}b",
        "Syn Title (Live)", "Syn Title - Live", "Syn Title [Remix]", "Syn Title \u{3010}Demo\u{3011}", "Syn Title \u{FF08}Acoustic\u{FF09}",
        "Syn Title \u{FF3B}Cover\u{FF3D}", "Syn Title \u{3014}Inst\u{3015}", "Syn Title \u{300C}Live\u{300D}",
        "Syn Title \u{300E}Demo\u{300F}", "Syn Title <Remix>", "Syn Title \u{300A}Cover\u{300B}", "Syn Title (",
        "Syn Title )", "((Nested) Syn) Title", "Syn Title (Live) (Remix)",
        "Syn Title (feat. Syn Artist)", "Syn Title - Remastered 2011", "Syn Title - Instrumental", "Syn Title \u{2013} Live",
        "Syn Title \u{2014} Demo", "Syn Title\u{FF0D}Live", "Syn Title (Official MV)", " - Live", "-",
        "Caf\u{E9}", "Cafe\u{301}", "\u{C9}COLE", "Na\u{EF}ve", "Stra\u{DF}e", "\u{1E9E}", "\u{FB01}ne", "\u{FB02}ow", "\u{FB03}",
        "\u{FF21}\u{FF22}\u{FF23} \u{FF11}\u{FF12}\u{FF13}", "\u{FF71}\u{FF72}\u{FF73}\u{FF76}\u{FF9E}",
        "\u{30AC}\u{30AE}", "\u{304C}\u{304E}", "\u{30AB}\u{3099}",
        "\u{D55C}\u{AE00}", "\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}", "\u{B098}\u{B77C}",
        "\u{570B}\u{8A9E}", "\u{56FD}\u{8BED}", "\u{8B80}\u{66F8}", "\u{8BFB}\u{4E66}", "\u{5922}\u{60F3}\u{66F2}\u{FF08}\u{73FE}\u{5834}\u{FF09}",
        "\u{73B0}\u{573A}\u{7248}", "\u{41F}\u{440}\u{438}\u{432}\u{435}\u{442}", "\u{3A3}\u{3C3}\u{3C2}",
        "1 2 3", "Hello, World!", "\u{201C}Quote\u{201D}", "\u{200B}zero\u{200B}width", "Emoji \u{1F3B5} Syn",
        "A\0B", "\0", "\u{FFFD}",
    ]

    // MARK: - 接力

    /// `bumpRevision` 在同一个事务里调:记号恰好停在推进前的修订号上就一起推进。没有记号时只读两个键,不算指纹。
    static func advanceMatchKeyChain(previous: Int64, next: Int64, in db: Database) throws {
        let verified = try metaValue(MatchKeyMeta.verified, in: db)
        let passText = try metaValue(MatchKeyMeta.pass, in: db)
        guard verified != nil || passText != nil else { return }
        let fingerprint = matchKeyFingerprint
        if verified == "\(fingerprint):\(previous)" {
            try setMeta(MatchKeyMeta.verified, "\(fingerprint):\(next)", in: db)
        }
        if let passText, var pass = MatchKeyPass(text: passText), pass.fingerprint == fingerprint, pass.revision == previous {
            pass.revision = next
            try setMeta(MatchKeyMeta.pass, pass.text, in: db)
        }
    }

    /// 新建的空目录:没有行,键当然都对,记成已验证(之后每次写由接力推进)。已经有行的不记,留给后台验证。
    static func markMatchKeysVerifiedIfEmpty(in db: Database) throws {
        let hasRows = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM song)") ?? true
        guard !hasRows else { return }
        try setMeta(MatchKeyMeta.verified, "\(matchKeyFingerprint):\(try revision(in: db))", in: db)
    }

    /// 此刻在这个读事务里,存着的键能不能代替现算:记号等于「当前指纹:此刻的修订号」,索引在(批量导入期间索引是拆掉的)。
    static func matchKeysAreCurrent(in db: Database) throws -> Bool {
        guard let verified = try metaValue(MatchKeyMeta.verified, in: db),
              verified == "\(matchKeyFingerprint):\(try revision(in: db))" else { return false }
        return try indexExists("song_match", in: db)
    }

    // MARK: - 后台验证

    /// 还有没做完的验证(并入 `hasPendingSortIndexes`,空闲维护按它决定要不要再来一轮)。
    func hasPendingMatchKeyWork() throws -> Bool {
        try pool.read { db in try Self.matchKeyWorkCursor(in: db) != nil }
    }

    /// 要做的话从哪个游标开始;不用做(已验证、导入或整库重建还在跑)为 nil。
    private static func matchKeyWorkCursor(in db: Database) throws -> Int64? {
        guard try nameKeyMayRun(in: db) else { return nil }
        let fingerprint = matchKeyFingerprint
        let revision = try revision(in: db)
        if try metaValue(MatchKeyMeta.verified, in: db) == "\(fingerprint):\(revision)" { return nil }
        if let text = try metaValue(MatchKeyMeta.pass, in: db), let pass = MatchKeyPass(text: text),
           pass.fingerprint == fingerprint, pass.revision == revision {
            return pass.cursor
        }
        return 0
    }

    /// 验证、重写不对的键,每批 `batchSize` 行一个写事务,批与批之间问 `isCancelled`。全做完返回 true(导入或整库重建还在跑时没有事可做,
    /// 也返回 true:它们收尾后空闲维护会再来问);让路了返回 false,下一轮接着做。`onVerified` 在最后一批提交后调用,给日志。
    @discardableResult
    func runMatchKeyWork(
        batchSize: Int = 500,
        isCancelled: () -> Bool = { false },
        onVerified: (MatchKeyVerification) throws -> Void = { _ in }
    ) throws -> Bool {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var rows = 0
        var rewritten = 0
        // 先在读连接上看有没有事:没有就不开写事务(空闲维护每一轮都会来问)。
        while try pool.read({ db in try Self.matchKeyWorkCursor(in: db) != nil }) {
            if isCancelled() { return false }
            // 每批放掉这一批的自动释放对象:标题主体要过 ICU 的转写与折叠,一遍要走完整个曲库(真机 d11:这一遍的
            // 87 秒里内存升到 814 MB,做完就落了 231 MB)。
            let step = try autoreleasepool { try pool.write({ db in try Self.matchKeyStep(batchSize: batchSize, in: db) }) }
            switch step {
            case .notNow: return false
            case .idle: break
            case .progress(let seen, let changed):
                rows += seen
                rewritten += changed
            case .finished(let seen, let changed):
                rows += seen
                rewritten += changed
                try onVerified(MatchKeyVerification(
                    rows: rows, rewritten: rewritten, milliseconds: (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
                ))
            }
        }
        return true
    }

    private static func matchKeyStep(batchSize: Int, in db: Database) throws -> MatchKeyStep {
        guard try nameKeyMayRun(in: db) else { return .notNow }
        guard let cursor = try matchKeyWorkCursor(in: db) else { return .idle }
        let fingerprint = matchKeyFingerprint
        let revision = try revision(in: db)
        let rows = try Row.fetchAll(db, sql: """
            SELECT rowid, title, matchKey FROM song WHERE rowid > ? ORDER BY rowid LIMIT ?
            """, arguments: [cursor, batchSize])
        guard let last = rows.last else {
            try setMeta(MatchKeyMeta.verified, "\(fingerprint):\(revision)", in: db)
            try removeMeta(MatchKeyMeta.pass, in: db)
            return .finished(rows: 0, rewritten: 0)
        }
        // 列里 NUL 换成了 U+FFFD:带 U+FFFD 的行解出原文(编解码器按 `extra` 把 NUL 放回去)再算,与写入时用的原标题一致。
        var replaced: [Int32] = []
        for row in rows {
            let title: String = row[1]
            if title.utf8.contains(0xEF), title.unicodeScalars.contains("\u{FFFD}") { replaced.append(try rowid32(row[0])) }
        }
        let decoded = try songsByRowid(replaced, in: db)
        let update = try db.cachedStatement(sql: "UPDATE song SET matchKey = ? WHERE rowid = ?")
        var rewritten = 0
        for row in rows {
            let rowid: Int64 = row[0]
            var title: String = row[1]
            let narrowed = try rowid32(rowid)
            if let song = decoded[narrowed] { title = song.title }
            let expected = LibraryCatalogDerivedFields.matchKey(forTitle: title)
            // 按字节比:`String ==` 把规范等价的两种写法当成相同,索引按字节比。
            if let stored: String = row[2], stored.utf8.elementsEqual(expected.utf8) { continue }
            try update.execute(arguments: [expected, rowid])
            rewritten += 1
        }
        try setMeta(
            MatchKeyMeta.pass, MatchKeyPass(fingerprint: fingerprint, revision: revision, cursor: last[0]).text, in: db
        )
        return .progress(rows: rows.count, rewritten: rewritten)
    }
}

extension LibraryCatalogDerivedFields {
    /// 列 `matchKey` 的值:标题主体(`normalizedCoreTitle`)取规范组合形式(NFC)再按列的口径换掉 NUL。取 NFC 是因为 Swift 的
    /// `String ==` 按规范等价比,而索引按字节比:规范化之后「字节相同」与「规范等价」是一回事,按键查不会比现算少找到行。
    static func matchKey(forTitle title: String) -> String {
        columnText(canonicalMatchKey(ExternalTrackMatchPolicy.normalizedCoreTitle(title)))
    }

    /// 一个标题主体在列里的样子(按键查时绑定的值)。
    static func matchKey(forCore core: String) -> String {
        columnText(canonicalMatchKey(core))
    }

    private static func canonicalMatchKey(_ core: String) -> String {
        core.utf8.allSatisfy { $0 < 0x80 } ? core : core.precomposedStringWithCanonicalMapping
    }
}

extension LibraryCatalogVersionRead {
    /// 按存下来的键找行:键等于某个标题主体的行的行号,每个交给 `body`(流式,不攒起来);`body` 返回 false 停下并返回 false。
    /// 调用前要确认键可信(`LibraryCatalog.matchKeysAreCurrent`)。
    ///
    /// 找到的是「键(NFC、NUL 换成 U+FFFD)与某个被问的主体按同样方式算出的值相同」的行。现算那一遍留下的是
    /// 「原标题的主体与被问的主体(Swift 规范等价)相同」的行:原标题的主体与被问的主体规范等价 ⇒ 两者的 NFC 字节相同 ⇒ 经 `columnText`
    /// 之后仍相同 ⇒ 存着的键等于绑定的值,所以不会漏。反过来多找到的只有一种:主体里的 NUL 在列里是 U+FFFD,与被问的主体里真有的 U+FFFD 撞上;
    /// 调用方解出原文(编解码器按 `extra` 放回 NUL)再按现算同样的规则比一次,多出来的行在那里被筛掉。
    func eachRowid(withMatchKeyOfAny cores: Set<String>, _ body: (Int32) throws -> Bool) throws -> Bool {
        let values = Array(Set(cores.map(LibraryCatalogDerivedFields.matchKey(forCore:)))).sorted()
        for chunk in LibraryCatalog.chunks(of: values) {
            let cursor = try Int64.fetchCursor(
                db, sql: "SELECT rowid FROM song WHERE matchKey IN (\(LibraryCatalog.placeholders(chunk.count)))",
                arguments: StatementArguments(Array(chunk))
            )
            while let rowid = try cursor.next() {
                guard try body(try LibraryCatalog.rowid32(rowid)) else { return false }
            }
        }
        return true
    }

    /// 有歌的音乐源(含停用的):每个源一次索引探测,与源的个数同阶(原来是对整张歌曲表的一次分组计数)。
    func sourceIDsWithSongs() throws -> Set<String> {
        try Set(String.fetchAll(
            db, sql: "SELECT source.id FROM source WHERE EXISTS (SELECT 1 FROM song s WHERE s.sourceKey = source.key)"
        ))
    }
}
