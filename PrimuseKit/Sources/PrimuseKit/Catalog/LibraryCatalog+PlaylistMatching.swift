import Foundation
import GRDB

// MARK: - 歌单占位与带走的标记在歌曲模型不在内存里时找候选(S7c)

/// 歌单里置灰的占位(删源留下的、别处导入的、别的设备推来的)与离开曲库时带走的评分、喜欢,要在曲库里重新找到对应的歌:
/// 原来那首的 id 回来了、同一个服务器上同一个条目、歌名艺人时长对得上(`ExternalTrackMatchPolicy`)。内存模型拿整库可见数组
/// 一遍筛;歌曲模型不在内存里时从目录筛出会被同一个匹配器选中的那些,交给它。
public struct LibraryPlaylistMatchQuery: Sendable {
    /// 要问「回来了没有」的歌曲 id。
    public var ids: Set<String>
    /// 音乐源 id → 要找的服务器条目 id。
    public var serverItems: [String: Set<String>]
    /// 元数据匹配要问的几种读法(歌名、艺人、时长)。
    public var subjects: [ExternalTrackMatchPolicy.Subject]

    public init(ids: Set<String> = [], serverItems: [String: Set<String>] = [:], subjects: [ExternalTrackMatchPolicy.Subject] = []) {
        self.ids = ids
        self.serverItems = serverItems
        self.subjects = subjects
    }

    public var isEmpty: Bool { ids.isEmpty && serverItems.isEmpty && subjects.isEmpty }
}

/// 一次候选读的结果:候选行(含停用源,库内顺序,去重)与这个版本里有歌的音乐源(含停用的;调用方据此知道「可见的曲库是不是空的」)。
public struct LibraryPlaylistMatchCandidates: Sendable {
    // crash-pattern: allow library-array-property 不超过 `limit`(物化上限),认完即丢
    public let songs: [Song]
    /// 至少有一首歌的音乐源 id(与源的个数同阶)。
    public let sourcesWithSongs: Set<String>
    /// 元数据候选是按存下来的标题主体键(索引)找的,不是把整库标题现算一遍;给日志与测试看走了哪条路。
    public let usedMatchKeyIndex: Bool
}

extension LibraryCatalogVersionRead {
    /// 在同一个读事务里筛出 `query` 要的候选,按库内顺序去重,含停用源(调用方按自己的停用集合与本机移除再筛):
    /// - id 在 `ids` 里的;
    /// - `serverItems` 那几个源上路径认成要找的条目的(每一行都给,先后同库内顺序 —— 调用方取每个条目的第一行);
    /// - 元数据匹配会选中的:标题主体(`coreTitle`)与某个读法相同的行先按标题一列筛出来,逐行解出整首歌,按匹配器同一个规则
    ///   (`ExternalTrackMatchPolicy.Key` 与 `verdict`,与 `ExternalTrackMatchIndex` 建索引、查索引时比的完全一样)与同一标题主体的
    ///   读法逐个比,够得上「可能是」的才留。只留命中的行:标题主体相同的歌可以有几万首(「Intro」「第 1 首」),命中的只有几首;
    ///   不命中的行对匹配器的任何一个结果都没有影响(它只在命中里挑,命中之间的先后不变)。
    /// 列里 NUL 换成了 U+FFFD,带 U+FFFD 的行先算进来,解出原文后再比一次。命中超过 `limit` 时为 nil:候选不全,不能拿来认。
    /// 存下来的键可信时(`LibraryCatalog.matchKeysAreCurrent`,同一个读事务里判)按 `song.matchKey` 的索引找标题主体相同的行,
    /// 不可信(还没验证、系统或版本变了、旧版写过、导入中索引拆着)走上面的整库现算;两条路给出同样的行、同样的先后、同样的 nil。
    ///
    /// `coreTitleIsStoredKeyFunction`:`coreTitle` 就是写键用的 `normalizedCoreTitle` 时为 true;传了别的函数就必须传 false(只能现算)。
    ///
    /// `serverItemID`:路径 → 服务器条目 id(`ServerPlaylistIdentity.serverItemID(fromFilePath:)`);
    /// `coreTitle`:标题 → 归一后的标题主体(`ExternalTrackMatchPolicy.normalizedCoreTitle`,内存那一遍选候选用的同一个函数)。
    public func playlistMatchCandidates(
        _ query: LibraryPlaylistMatchQuery,
        serverItemID: (String) -> String?,
        coreTitle: (String) -> String,
        limit: Int = LibraryScale.maxMaterializedRows,
        coreTitleIsStoredKeyFunction: Bool = true
    ) throws -> LibraryPlaylistMatchCandidates? {
        var rowids = Set<Int32>()
        func admit(_ rowid: Int32) -> Bool {
            rowids.insert(rowid)
            return rowids.count <= limit
        }
        if !query.ids.isEmpty {
            for chunk in LibraryCatalog.chunks(of: Array(query.ids)) {
                let cursor = try Int64.fetchCursor(
                    db, sql: "SELECT rowid FROM song WHERE id IN (\(LibraryCatalog.placeholders(chunk.count)))",
                    arguments: StatementArguments(Array(chunk))
                )
                while let rowid = try cursor.next() {
                    guard admit(try LibraryCatalog.rowid32(rowid)) else { return nil }
                }
            }
        }
        for (sourceID, items) in query.serverItems where !items.isEmpty {
            let term = try LibraryCatalog.sourceKeyTerm(sourceID, in: db)
            let cursor = try Row.fetchCursor(db, sql: "SELECT s.rowid, s.filePath FROM song s WHERE \(term) ORDER BY s.rowid")
            while let row = try cursor.next() {
                let path: String = row[1]
                guard Self.mayHoldReplacedNUL(path) || serverItemID(path).map(items.contains) == true else { continue }
                guard admit(try LibraryCatalog.rowid32(row[0])) else { return nil }
            }
        }
        let keys = query.subjects.map { ExternalTrackMatchPolicy.Key($0) }.filter(\.isMatchable)
        let keysByCore = Dictionary(grouping: keys, by: \.coreTitle)
        let cores = Set(query.subjects.map { coreTitle($0.title) }).subtracting([""])
        var metadataHits = Set<Int32>()
        var usedMatchKeyIndex = false
        if !keys.isEmpty, !cores.isEmpty {
            // 一批候选行号:解出整首歌,按匹配器同一个规则比,够得上「可能是」的才留。超过 `limit` 返回 false。
            func examine(_ chunk: ArraySlice<Int32>) throws -> Bool {
                let songs = try LibraryCatalog.songsByRowid(Array(chunk), in: db)
                for rowid in chunk {
                    guard let song = songs[rowid], cores.contains(coreTitle(song.title)) else { continue }
                    let key = ExternalTrackMatchPolicy.Key(.init(
                        title: song.title, artists: ExternalTrackMatchPolicy.artists(of: song), duration: song.duration
                    ))
                    guard key.isMatchable, let asked = keysByCore[key.coreTitle], asked.contains(where: {
                        let verdict = ExternalTrackMatchPolicy.verdict($0, key)
                        return verdict >= .probable && verdict != .none
                    }) else { continue }
                    metadataHits.insert(rowid)
                    guard admit(rowid) else { return false }
                }
                return true
            }
            if coreTitleIsStoredKeyFunction, try LibraryCatalog.matchKeysAreCurrent(in: db) {
                usedMatchKeyIndex = true
                // 按键找:行号流式交出来,攒满一批就解出来比,内存里不留整个标题主体的行(「Intro」可以有几万首)。
                var buffer: [Int32] = []
                let completed = try eachRowid(withMatchKeyOfAny: cores) { rowid in
                    buffer.append(rowid)
                    guard buffer.count >= 512 else { return true }
                    defer { buffer.removeAll(keepingCapacity: true) }
                    return try examine(buffer[...])
                }
                guard completed, try examine(buffer[...]) else { return nil }
            } else {
                var titleRowids: [Int32] = []
                let cursor = try Row.fetchCursor(db, sql: "SELECT s.rowid, s.title FROM song s ORDER BY s.rowid")
                // 每千行放掉一次自动释放对象:每个标题都要过 ICU 的转写与折叠,整库一遍不放就一直攒到这一遍结束。
                var more = true
                while more {
                    more = try autoreleasepool {
                        for _ in 0..<1_000 {
                            guard let row = try cursor.next() else { return false }
                            let title: String = row[1]
                            guard Self.mayHoldReplacedNUL(title) || cores.contains(coreTitle(title)) else { continue }
                            titleRowids.append(try LibraryCatalog.rowid32(row[0]))
                        }
                        return true
                    }
                }
                for chunk in LibraryCatalog.chunks(of: titleRowids, size: 512) {
                    guard try examine(chunk) else { return nil }
                }
            }
        }
        let ordered = rowids.sorted()
        let byRowid = try LibraryCatalog.songsByRowid(ordered, in: db)
        // 按 id、按条目收进来的行解出原文再比一次(路径、id 里的 NUL);元数据命中的已经比过。
        var songs: [Song] = []
        songs.reserveCapacity(ordered.count)
        for rowid in ordered {
            guard let song = byRowid[rowid] else { continue }
            let byItem = query.serverItems[song.sourceID].map { items in serverItemID(song.filePath).map(items.contains) == true } ?? false
            if query.ids.contains(song.id) || byItem || metadataHits.contains(rowid) { songs.append(song) }
        }
        return LibraryPlaylistMatchCandidates(
            songs: songs, sourcesWithSongs: try sourceIDsWithSongs(), usedMatchKeyIndex: usedMatchKeyIndex
        )
    }

    /// 列里的文本把 NUL 换成了 U+FFFD:带 U+FFFD 的行先算进来,解出原文后再比。
    fileprivate static func mayHoldReplacedNUL(_ text: String) -> Bool {
        text.utf8.contains(0xEF) && text.unicodeScalars.contains("\u{FFFD}")
    }
}

/// 按标题主体找歌的一次结果。
public struct LibraryTitleLookup: Sendable {
    // crash-pattern: allow library-array-property 只有标题主体被问到的那几首,认完即丢
    public let songs: [Song]
    /// 按存下来的标题主体键(索引)找的,不是把范围里的标题逐个现算一遍。
    public let usedMatchKeyIndex: Bool
    /// 现算时读过多少个标题;走索引时为 0。
    public let titlesRead: Int
}

extension LibraryCatalog {
    /// 范围里标题主体(`ExternalTrackMatchPolicy.normalizedCoreTitle`)在 `cores` 里的歌,整首,库内顺序。
    /// 存下来的键可信时按索引找,只解出命中的行;不可信时(还没验证、系统或版本变了、旧版写过、导入中索引拆着)按标题一列筛一遍,
    /// 也只解出命中的行。每同步一次歌单就要问一遍,不能每次都把整库的歌逐首解出来。
    /// 筛的那一遍一页一个短的读事务,两页之间退到后台时歇着。结果以命中数为界;取消时 nil。
    public func songs(
        matchingCoreTitles cores: Set<String>, scope: LibrarySongScope, isCancelled: () -> Bool = { false }
    ) throws -> LibraryTitleLookup? {
        let cores = cores.subtracting([""])
        guard !cores.isEmpty else { return LibraryTitleLookup(songs: [], usedMatchKeyIndex: false, titlesRead: 0) }
        var usesIndex = false
        let indexed = try reader.read { db -> [Song]? in
            usesIndex = try Self.matchKeysAreCurrent(in: db)
            guard usesIndex else { return nil }
            var rowids: [Int32] = []
            _ = try LibraryCatalogVersionRead(db: db).eachRowid(withMatchKeyOfAny: cores) { rowid in
                rowids.append(rowid)
                return true
            }
            return try Self.songs(atRowids: rowids.sorted(), matchingCoreTitles: cores, scope: scope, isCancelled: isCancelled, in: db)
        }
        if usesIndex { return indexed.map { LibraryTitleLookup(songs: $0, usedMatchKeyIndex: true, titlesRead: 0) } }
        var rowids: [Int32] = []
        var titlesRead = 0
        try forEachRowInPages("s.title", scope) { rowid, row in
            let title: String = row[1]
            titlesRead += 1
            if LibraryCatalogVersionRead.mayHoldReplacedNUL(title)
                || cores.contains(ExternalTrackMatchPolicy.normalizedCoreTitle(title)) { rowids.append(rowid) }
            return !titlesRead.isMultiple(of: 500) || !isCancelled()
        }
        walkedRowCounts.withLock { [titlesRead] in $0.titles += titlesRead }
        guard !isCancelled() else { return nil }
        let found = try reader.read { db -> [Song]? in
            try Self.songs(atRowids: rowids, matchingCoreTitles: cores, scope: scope, isCancelled: isCancelled, in: db)
        }
        return found.map { LibraryTitleLookup(songs: $0, usedMatchKeyIndex: false, titlesRead: titlesRead) }
    }

    /// 这些行里在范围内、标题原文的主体确实在 `cores` 里的,整首,先后同 `rowids`。
    private static func songs(
        atRowids rowids: [Int32], matchingCoreTitles cores: Set<String>, scope: LibrarySongScope,
        isCancelled: () -> Bool, in db: Database
    ) throws -> [Song]? {
        // 按键找到的行还没过范围;范围只作过滤,不让它挑索引。
        let (filterSQL, filterArguments) = try scope.whereClause(in: db, filterOnly: true)
        var songs: [Song] = []
        for chunk in chunks(of: rowids, size: 500) {
            guard !isCancelled() else { return nil }
            let inScope = Set(try Int64.fetchAll(
                db, sql: "SELECT s.rowid FROM song s WHERE s.rowid IN (\(placeholders(chunk.count))) AND \(filterSQL)",
                arguments: StatementArguments(chunk.map(Int64.init)) + filterArguments
            ))
            let admitted = chunk.filter { inScope.contains(Int64($0)) }
            let decoded = try songsByRowid(admitted, in: db)
            for rowid in admitted {
                guard let song = decoded[rowid],
                      cores.contains(ExternalTrackMatchPolicy.normalizedCoreTitle(song.title)) else { continue }
                songs.append(song)
            }
        }
        return songs
    }

    /// 与 `forEachSongIdentity` 同样的行、同样的先后,但一页一个短的读事务,两页之间什么都不占,退到后台时在那里歇着。
    /// 自动同步走整个源的一遍用它:几十万行一口气走完,在后台会被系统算进「一分钟八成处理器」。
    public func forEachSongIdentityInPages(
        _ scope: LibrarySongScope, _ body: (_ rowid: Int32, _ id: String, _ filePath: String) throws -> Bool
    ) throws {
        var visited = 0
        defer { walkedRowCounts.withLock { [visited] in $0.identities += visited } }
        try forEachRowInPages("s.id, s.filePath", scope) { rowid, row in
            visited += 1
            return try body(rowid, row[1], row[2])
        }
    }

    /// `columns` 从 `row[1]` 起,`row[0]` 是行号。
    func forEachRowInPages(
        _ columns: String, _ scope: LibrarySongScope, _ body: (_ rowid: Int32, _ row: Row) throws -> Bool
    ) throws {
        let pageSize = LibraryScale.importBatchSize
        var last: Int32 = 0
        while true {
            var seen = 0
            var wantsMore = true
            try reader.read { db in
                var (sql, arguments) = try scope.whereClauseForRowidOrder(in: db)
                arguments += [Int64(last), pageSize]
                sql = "SELECT s.rowid, \(columns) FROM song s WHERE \(sql) AND s.rowid > ? ORDER BY s.rowid LIMIT ?"
                try Row.fetchCursor(db, sql: sql, arguments: arguments).forEachReleasingTemporaries { row in
                    last = try Self.rowid32(row[0])
                    seen += 1
                    wantsMore = try body(last, row)
                    return wantsMore
                }
            }
            guard wantsMore, seen == pageSize else { return }
            LibraryCatalogWalks.pauseBetweenBatches()
        }
    }
}

// MARK: - 服务端条目 → 歌

/// 一个源里「服务端条目 id → 行号」的对照。整个源只走一遍;一轮同步里几十张歌单逐张落地,都问这一份,不再每张走一遍。
/// 每首 8 个字节(条目 id 的散列与行号各半),不留 id 和路径的文本:散列会撞,查到的行要读出路径再认一次。
public struct LibraryServerItemRows: Sendable {
    private let packed: [UInt64]

    init(packed: [UInt64]) { self.packed = packed.sorted() }

    public var count: Int { packed.count }

    static func pack(item: String, rowid: Int32) -> UInt64 {
        UInt64(hash(item)) << 32 | UInt64(UInt32(bitPattern: rowid))
    }

    /// 可能是这些条目的行,升序去重。
    func candidateRowids(for items: Set<String>) -> [Int32] {
        var rowids = Set<Int32>()
        for item in items {
            let hash = UInt64(Self.hash(item))
            var low = 0
            var high = packed.count
            while low < high {
                let middle = (low + high) / 2
                if packed[middle] >> 32 < hash { low = middle + 1 } else { high = middle }
            }
            while low < packed.count, packed[low] >> 32 == hash {
                rowids.insert(Int32(bitPattern: UInt32(truncatingIfNeeded: packed[low])))
                low += 1
            }
        }
        return rowids.sorted()
    }

    /// 只在本进程里用,不落盘。
    private static func hash(_ item: String) -> UInt32 {
        var hasher = Hasher()
        hasher.combine(item)
        return UInt32(truncatingIfNeeded: hasher.finalize())
    }
}

extension LibraryCatalog {
    /// 整源走一遍建对照。取消时 nil。
    public func serverItemRows(sourceID: String, isCancelled: () -> Bool = { false }) throws -> LibraryServerItemRows? {
        var packed: [UInt64] = []
        try forEachSongIdentityInPages(.source(sourceID)) { rowid, _, filePath in
            if let item = ServerPlaylistIdentity.serverItemID(fromFilePath: filePath) {
                packed.append(LibraryServerItemRows.pack(item: item, rowid: rowid))
            }
            return !packed.count.isMultiple(of: 1_000) || !isCancelled()
        }
        return isCancelled() ? nil : LibraryServerItemRows(packed: packed)
    }

    /// 这些条目在这个源里对上的歌(条目 id → 库内第一首的 id),与走一遍整源得到的相同。只读候选那几行。
    public func songIDs(
        forServerItems items: Set<String>, in rows: LibraryServerItemRows, sourceID: String
    ) throws -> [String: String] {
        let candidates = rows.candidateRowids(for: items)
        guard !candidates.isEmpty else { return [:] }
        return try reader.read { db in
            let term = try Self.sourceKeyTerm(sourceID, in: db)
            var found: [String: String] = [:]
            // 先后跨段也要按行号:段本来就是升序切的,段内再排一次。
            for chunk in Self.chunks(of: candidates) {
                let matches = try Row.fetchCursor(db, sql: """
                    SELECT s.rowid, s.id, s.filePath FROM song s
                    WHERE s.rowid IN (\(Self.placeholders(chunk.count))) AND \(term) ORDER BY s.rowid
                    """, arguments: StatementArguments(chunk.map(Int64.init)))
                while let row = try matches.next() {
                    guard let item = ServerPlaylistIdentity.serverItemID(fromFilePath: row[2]),
                          items.contains(item), found[item] == nil else { continue }
                    found[item] = row[1]
                }
            }
            return found
        }
    }
}
