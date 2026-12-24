import Foundation
import GRDB

/// 搜索页专辑、艺人的预处理文本与逐字倒排,存在搜索库(`library-search.sqlite`)里,不常驻内存。
///
/// 索引规则:
/// - 文本备忘(`texts`):同一段文本(按规范等价算同一段)只预处理一次;要拼音而备忘里没有拼音时
///   换成带拼音的那份;条数超过 `max(1024, 2 × (专辑 × 2 + 艺人))` 时只留眼前专辑、艺人用到的。
/// - 专辑行在专辑列表换了(不是同一个数组)或要拼音而上次没备拼音时整批重排,行指向备忘里当时的那份;
///   艺人行只在名单变化时重排,补拼音时直接复用搜索库里的姓名和专辑已备好的拼音。
/// - 候选:查询里每个字(专辑只看字母数字,艺人看所有非空白)都出现在该行预处理文本的字里;
///   打分、排序与内存版相同。
///
/// 存法:每个「文本 + 是否带拼音」存一份(`collectionSearchTextVersion`)连同它的字(倒排);
/// 专辑、艺人行只存行号与指向哪一份。专辑列表换了只重写行表,没变的文本不再预处理、不再写倒排。
/// 一个实例占一个 `space`,几个实例共用一个库互不干扰。
///
/// 准备分成一个个小事务(`CollectionSearchTransactionLimits`),排到哪儿记在 `RowPass` 里:搜索页每敲一个字就取消上一次搜索,
/// 几十万首的库里专辑、艺人有几十万段文本,整趟一个事务的话每敲一个字都整个回滚、从头再备一遍,写锁也一直占着。
/// 小曲库一个事务就排完,取消时照旧整个回滚、上一代原样可查;一个事务排不完的,取消时留下已经排好的,下一次接着排。
public final class LibraryCollectionSearchStore: @unchecked Sendable {
    public struct Output: Sendable {
        public let albums: [Album]
        public let artists: [Artist]

        public init(albums: [Album], artists: [Artist]) {
            self.albums = albums
            self.artists = artists
        }
    }

    private let writer: any DatabaseWriter
    private let space: String
    private var albums: [Album] = []
    private var artists: [Artist] = []
    private var albumIncludesPinyin = false
    private var pendingArtistPinyin: ClosedRange<Int>?
    /// 按行准备(`searchRows`,曲库目录来的专辑、艺人)时,行是按哪一代目录、带不带拼音排的。
    private var albumGeneration: Int64?
    private var artistGeneration: Int64?
    private var indexedAlbumCount = 0
    private var indexedArtistCount = 0
    /// 被取消的那一趟排到了哪儿;只有同一代目录、同样带不带拼音才接着排。
    private var albumPass: RowPass?
    private var artistPass: RowPass?
    /// 按数组准备时(`search`)排到一半被取消:行与手里的数组对不上,下一次不管数组换没换都重排。
    private var albumRowsAreStale = false
    private var artistRowsAreStale = false
    private let limits: CollectionSearchTransactionLimits
    /// 实例没了行也留着(`catalog(writer:)`)。
    private let keepsRows: Bool
    private var hasWrittenToDatabase = false
    public private(set) var preparationCount = 0
    public private(set) var lastAlbumCandidateCount = 0

    /// `writer` 里要先建好表(`createTables(in:)`)。
    public convenience init(writer: any DatabaseWriter, space: String = UUID().uuidString) {
        self.init(writer: writer, space: space, limits: .standard)
    }

    init(
        writer: any DatabaseWriter, space: String = UUID().uuidString, limits: CollectionSearchTransactionLimits,
        keepsRows: Bool = false
    ) {
        self.writer = writer
        self.space = space
        self.limits = limits
        self.keepsRows = keepsRows
    }

    /// 曲库目录那份固定占这个 `space`,退出后留着:搜索文字只随名字本身、预处理规则与语言变,下次启动只核对一遍行,
    /// 名字没变的不再转写、不再写倒排(八十几万首的库有二十几万段文本、三百万条倒排)。规则、系统转写或语言变了指纹就变,
    /// 旧的那份整个作废。名字取得短:每条倒排都带着它。
    static let catalogSpace = "c-" + String(LibrarySearchTextMatcher.preparationFingerprint, radix: 36)

    /// 曲库目录那份,行跨启动留着;一个搜索库同时只开一个。
    public static func catalog(writer: any DatabaseWriter) -> LibraryCollectionSearchStore {
        LibraryCollectionSearchStore(writer: writer, space: catalogSpace, limits: .standard, keepsRows: true)
    }

    /// 测试、没有搜索库时用:一个只在这个实例里的内存库。
    public static func temporary() throws -> LibraryCollectionSearchStore {
        let queue = try DatabaseQueue()
        try queue.write { db in try createTables(in: db) }
        return LibraryCollectionSearchStore(writer: queue)
    }

    deinit {
        guard hasWrittenToDatabase, !keepsRows else { return }
        let space = space
        writer.asyncWrite({ db in try Self.removeRows(space: space, in: db) }, completion: { _, _ in })
    }

    /// 各个实例的行都带着自己的 `space`(主键或唯一索引的第一列)。
    private static let spacedTables = [
        "collectionSearchAlbum", "collectionSearchArtist", "collectionSearchMemo", "collectionSearchPosting",
        "collectionSearchTextVersion",
    ]

    /// 库里现有的表:老的搜索库没有 `rowTextTable`。
    private static func existingTables(in db: Database) throws -> [String] {
        try spacedTables + (db.tableExists(rowTextTable) ? [rowTextTable] : [])
    }

    private static func removeRows(space: String, in db: Database) throws {
        for table in try existingTables(in: db) {
            try db.execute(sql: "DELETE FROM \(table) WHERE space = ?", arguments: [space])
        }
    }

    public static func createTables(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS collectionSearchTextVersion (
                id INTEGER PRIMARY KEY,
                space TEXT NOT NULL,
                textKey TEXT NOT NULL,
                pinyin INTEGER NOT NULL,
                raw TEXT NOT NULL,
                original TEXT NOT NULL,
                latin TEXT NOT NULL,
                initials TEXT NOT NULL,
                semantic TEXT NOT NULL,
                UNIQUE (space, textKey, pinyin)
            );
            CREATE TABLE IF NOT EXISTS collectionSearchMemo (
                space TEXT NOT NULL,
                textKey TEXT NOT NULL,
                version INTEGER NOT NULL,
                PRIMARY KEY (space, textKey)
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS collectionSearchPosting (
                space TEXT NOT NULL,
                scalar INTEGER NOT NULL,
                version INTEGER NOT NULL,
                PRIMARY KEY (space, scalar, version)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS collectionSearchPosting_version ON collectionSearchPosting(version);
            CREATE TABLE IF NOT EXISTS collectionSearchAlbum (
                space TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                albumID TEXT NOT NULL,
                titleVersion INTEGER NOT NULL,
                artistVersion INTEGER NOT NULL,
                PRIMARY KEY (space, ordinal)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS collectionSearchAlbum_id ON collectionSearchAlbum(space, albumID);
            CREATE TABLE IF NOT EXISTS collectionSearchArtist (
                space TEXT NOT NULL,
                ordinal INTEGER NOT NULL,
                version INTEGER NOT NULL,
                PRIMARY KEY (space, ordinal)
            ) WITHOUT ROWID;
            """)
        try createRowTextTable(in: db)
    }

    static let rowTextTable = "collectionSearchRowText"

    /// 按行准备时(`searchRows`)每一行的 id 与原文(kind 0 专辑名,1 艺人名):同分时按原文比先后,与按数组时
    /// 比 `Album.title` / `Artist.name` 一样(备忘里的 `raw` 是规范等价写法里先来的那一种,不能拿来比)。
    /// 老的搜索库里没有这张表:按行准备时现建。
    static func createRowTextTable(in db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS \(rowTextTable) (
                space TEXT NOT NULL,
                kind INTEGER NOT NULL,
                ordinal INTEGER NOT NULL,
                rowID TEXT NOT NULL,
                text TEXT NOT NULL,
                PRIMARY KEY (space, kind, ordinal)
            ) WITHOUT ROWID;
            """)
    }

    /// 搜索库里是否有上一次运行留下的专辑、艺人预处理数据。空表时跳过启动写事务。
    public static func hasStoredRows(in db: Database) throws -> Bool {
        for table in try existingTables(in: db) {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(table) LIMIT 1)") == true {
                return true
            }
        }
        return false
    }

    /// 库里有哪几个 `space` 的行。每张表按索引跳着找下一个不同的值,不扫行。
    static func storedSpaces(in db: Database) throws -> Set<String> {
        var spaces = Set<String>()
        for table in try existingTables(in: db) {
            var last = ""
            while let next = try String.fetchOne(
                db, sql: "SELECT space FROM \(table) WHERE space > ? ORDER BY space LIMIT 1", arguments: [last]
            ) {
                spaces.insert(next)
                last = next
            }
        }
        return spaces
    }

    /// 打开搜索库时调一次:上一次运行里各个搜索页实例留下的行(每次都换新的 `space`)、指纹对不上的目录那份,都清掉;
    /// 目录现在这一份留着接着用。没有要清的不开写事务;没有要留的就整表清空,只把页挂回空闲链,不逐行删。
    public static func removeLeftoverRows(in writer: any DatabaseWriter) throws {
        let spaces = try writer.read { db in try storedSpaces(in: db) }
        let leftovers = spaces.subtracting([catalogSpace]).sorted()
        guard !leftovers.isEmpty else { return }
        try writer.write { db in
            if spaces.contains(catalogSpace) {
                for space in leftovers { try removeRows(space: space, in: db) }
            } else {
                for table in try existingTables(in: db) { try db.execute(sql: "DELETE FROM \(table)") }
            }
        }
    }

    // MARK: - Search

    public func search(
        query: String, albums nextAlbums: [Album], artists nextArtists: [Artist],
        relatedAlbums: [Album] = [], semanticArtists: Bool = false,
        includePinyin: Bool = true,
        isCancelled: () -> Bool = { false }
    ) throws -> Output {
        let matcher = LibrarySearchTextMatcher(query: query)
        guard !matcher.rawQuery.isEmpty, !isCancelled(),
              try prepare(albums: nextAlbums, artists: nextArtists,
                          includesPinyin: includePinyin && matcher.requiresPinyinCandidates, isCancelled: isCancelled)
        else { return Output(albums: [], artists: []) }

        let space = space
        let albumScalars = Self.scalars(matcher.normalizedQuery, alphanumericOnly: true)
        let semanticQuery = ListeningSpaceSearchPolicy.normalized(query)
        let artistScalars = Self.scalars(semanticQuery, alphanumericOnly: false)
        let matchesArtist = Self.artistMatcher(raw: matcher.rawQuery, folded: semanticQuery, semantic: semanticArtists)
        typealias Prepared = LibrarySearchTextMatcher.PreparedText
        typealias AlbumRow = (ordinal: Int, title: Prepared, artist: Prepared)
        let (albumRows, relatedIDs, artistRows) = try writer.read { db -> ([AlbumRow], Set<String>, [Int]) in
            var albumRows: [AlbumRow] = []
            if !albumScalars.isEmpty {
                var sql = """
                    SELECT a.ordinal, t.raw, t.original, t.latin, t.initials, t.semantic, t.pinyin,
                           r.raw, r.original, r.latin, r.initials, r.semantic, r.pinyin
                    FROM collectionSearchAlbum a
                    JOIN collectionSearchTextVersion t ON t.id = a.titleVersion
                    JOIN collectionSearchTextVersion r ON r.id = a.artistVersion
                    WHERE a.space = ?
                    """
                var arguments: StatementArguments = [space]
                for scalar in albumScalars {
                    sql += """
                         AND EXISTS (SELECT 1 FROM collectionSearchPosting p
                            WHERE p.space = ? AND p.scalar = ? AND p.version IN (a.titleVersion, a.artistVersion))
                        """
                    arguments += [space, Int64(scalar.value)]
                }
                sql += " ORDER BY a.ordinal"
                let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
                while let row = try rows.next() {
                    albumRows.append((ordinal: row[0], title: Self.prepared(row, from: 1), artist: Self.prepared(row, from: 7)))
                }
            }
            var related = Set<String>()
            for album in relatedAlbums where !related.contains(album.id) {
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM collectionSearchAlbum WHERE space = ? AND albumID = ?)
                    """, arguments: [space, album.id]) == true {
                    related.insert(album.id)
                }
            }
            var artistRows: [Int] = []
            if !artistScalars.isEmpty {
                var sql = """
                    SELECT a.ordinal, t.raw, t.original, t.latin, t.initials, t.semantic, t.pinyin
                    FROM collectionSearchArtist a JOIN collectionSearchTextVersion t ON t.id = a.version
                    WHERE a.space = ?
                    """
                var arguments: StatementArguments = [space]
                for scalar in artistScalars {
                    sql += """
                         AND EXISTS (SELECT 1 FROM collectionSearchPosting p
                            WHERE p.space = ? AND p.scalar = ? AND p.version = a.version)
                        """
                    arguments += [space, Int64(scalar.value)]
                }
                sql += " ORDER BY a.ordinal"
                let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
                while let row = try rows.next() {
                    if matchesArtist(Self.prepared(row, from: 1)) { artistRows.append(row[0]) }
                }
            }
            return (albumRows, related, artistRows)
        }

        lastAlbumCandidateCount = albumRows.count
        var ranked: [(Album, Int)] = []
        for row in albumRows {
            guard !isCancelled() else { return Output(albums: [], artists: []) }
            let titleScore = matcher.score(prepared: row.title).map { $0 + 20 } ?? 0
            let artistScore = matcher.score(prepared: row.artist).map { $0 + 10 } ?? 0
            let score = max(titleScore, artistScore)
            if score > 0 { ranked.append((albums[row.ordinal], score)) }
        }
        var matchedAlbums = ranked.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            return $0.0.title.localizedCaseInsensitiveCompare($1.0.title) == .orderedAscending
        }.map(\.0)
        var seen = Set(matchedAlbums.map(\.id))
        matchedAlbums += relatedAlbums.filter { relatedIDs.contains($0.id) && seen.insert($0.id).inserted }
        let matchedArtists = artistRows.map { artists[$0] }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Output(albums: matchedAlbums, artists: matchedArtists)
    }

    /// 连写也能搜到分词的署名。只忽略空白，保留乐队名里的标点，不影响艺人分组。
    private static func artistMatcher(
        raw: String, folded: String, semantic: Bool
    ) -> (LibrarySearchTextMatcher.PreparedText) -> Bool {
        let words = folded.split(separator: " ")
        let compact = raw.filter { !$0.isWhitespace }
        let pinyin = folded.filter { !$0.isWhitespace }
        return { text in
            if semantic {
                if text.semantic.contains(folded) || (words.count > 1 && words.allSatisfy({ text.semantic.contains($0) })) {
                    return true
                }
            } else if text.raw.localizedCaseInsensitiveContains(raw) {
                return true
            }
            // 仅匹配转写过的中文署名，避免把英文名的首字母、去标点形式也当成拼音。
            if text.latin != text.original, !pinyin.isEmpty,
               text.latin.contains(pinyin) || text.initials.contains(pinyin) {
                return true
            }
            guard compact != raw || text.raw.contains(where: \.isWhitespace) else { return false }
            return text.raw.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(compact)
        }
    }

    private static func scalars(_ query: String, alphanumericOnly: Bool) -> [Unicode.Scalar] {
        let characters = Set(query.unicodeScalars.filter {
            alphanumericOnly ? CharacterSet.alphanumerics.contains($0) : !CharacterSet.whitespacesAndNewlines.contains($0)
        })
        return characters.sorted { $0.value < $1.value }
    }

    private static func prepared(_ row: Row, from start: Int) -> LibrarySearchTextMatcher.PreparedText {
        LibrarySearchTextMatcher.PreparedText(
            raw: row[start], original: row[start + 1], latin: row[start + 2], initials: row[start + 3],
            semantic: row[start + 4], includesPinyin: (row[start + 5] as Int) != 0
        )
    }

    // MARK: - Preparation

    /// 两个数组共用同一块存储(与原先的 `sharesStorage` 相同)。
    private static func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    /// 备忘的键:规范等价的写法算同一段(与字典按 `String` 相等一致)。
    static func textKey(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
    }

    private func prepare(
        albums nextAlbums: [Album], artists nextArtists: [Artist], includesPinyin: Bool, isCancelled: () -> Bool
    ) throws -> Bool {
        let updateAlbums = albumRowsAreStale || !Self.sharesStorage(albums, nextAlbums)
            || (includesPinyin && !albumIncludesPinyin)
        let updateArtists = artistRowsAreStale || !Self.sharesStorage(artists, nextArtists)
        let chunk = LibraryScale.maxMaterializedRows
        return try updateIndexes(
            updateAlbums: updateAlbums, updateArtists: updateArtists, generation: nil,
            albumRows: { index in
                nextAlbums.dropFirst(index * chunk).prefix(chunk).map {
                    CollectionRow(id: $0.id, text: $0.displayTitle, secondary: $0.artistName ?? "")
                }
            },
            artistRows: { index in
                nextArtists.dropFirst(index * chunk).prefix(chunk).map { CollectionRow(id: $0.id, text: $0.name) }
            },
            includesPinyin: includesPinyin, isCancelled: isCancelled,
            onAlbumsReady: { albums = nextAlbums }, onArtistsReady: { artists = nextArtists }
        )
    }

    /// 备忘只留眼前专辑、艺人用到的文本;没人指向的版本连同倒排一起删掉。
    private static func trim(space: String, in db: Database) throws {
        try db.execute(sql: """
            DELETE FROM collectionSearchMemo WHERE space = ?1 AND textKey NOT IN (
                SELECT v.textKey FROM collectionSearchAlbum a JOIN collectionSearchTextVersion v
                    ON v.id IN (a.titleVersion, a.artistVersion) WHERE a.space = ?1
                UNION
                SELECT v.textKey FROM collectionSearchArtist a JOIN collectionSearchTextVersion v
                    ON v.id = a.version WHERE a.space = ?1)
            """, arguments: [space])
        try db.execute(sql: """
            DELETE FROM collectionSearchTextVersion WHERE space = ?1
              AND id NOT IN (SELECT version FROM collectionSearchMemo WHERE space = ?1)
              AND id NOT IN (SELECT titleVersion FROM collectionSearchAlbum WHERE space = ?1)
              AND id NOT IN (SELECT artistVersion FROM collectionSearchAlbum WHERE space = ?1)
              AND id NOT IN (SELECT version FROM collectionSearchArtist WHERE space = ?1)
            """, arguments: [space])
        try db.execute(sql: """
            DELETE FROM collectionSearchPosting WHERE space = ?1
              AND version NOT IN (SELECT id FROM collectionSearchTextVersion WHERE space = ?1)
            """, arguments: [space])
    }

    // MARK: - Rows (albums and artists from the library catalog)

    /// 专辑、艺人一行:id 与参与预处理的文本(专辑名、专辑艺人;艺人名)。
    public struct CollectionRow: Sendable {
        public let id: String
        public let text: String
        /// 专辑的专辑艺人(没有时空串);艺人行不用。
        public let secondary: String

        public init(id: String, text: String, secondary: String = "") {
            self.id = id
            self.text = text
            self.secondary = secondary
        }
    }

    /// `searchRows` 的结果:专辑、艺人的 id,先后与 `search` 给的那份相同。`relatedAlbumIDs` 里排上的那几张
    /// 在 `relatedAlbumIDs` 里列出(调用方手里有那几张专辑本身)。
    public struct RowsOutput: Sendable, Equatable {
        public let albumIDs: [String]
        public let artistIDs: [String]
    }

    /// 同 `search(query:albums:artists:...)`,只是专辑、艺人不从内存里的数组来、也不留数组(6c 单元 4 U7):
    /// `albumRows` / `artistRows` 按块给出可见专辑(专辑墙的先后)与可见艺人(艺人列表的先后),块号从 0 起,
    /// 空块表示完了(被取消之后同一代接着排时从停下的那一块要起,前面的块不再要);`generation` 变了(曲库目录变了)或要拼音而上次没备拼音时重排,规则与按数组时逐条相同。
    /// 打分、同分时的先后(专辑名本地化比较,再按专辑墙的先后;艺人名标准比较,再按艺人列表的先后)也相同。
    /// 一个实例只用这一种准备法。
    public func searchRows(
        query: String,
        generation: Int64,
        includeAlbums: Bool = true,
        includeArtists: Bool = true,
        albumRows: (Int) throws -> [CollectionRow],
        artistRows: (Int) throws -> [CollectionRow],
        relatedAlbumIDs: [String] = [],
        semanticArtists: Bool = false,
        includePinyin: Bool = true,
        isCancelled: () -> Bool = { false }
    ) throws -> RowsOutput {
        let empty = RowsOutput(albumIDs: [], artistIDs: [])
        let matcher = LibrarySearchTextMatcher(query: query)
        guard !matcher.rawQuery.isEmpty, !isCancelled(), includeAlbums || includeArtists else { return empty }
        // 关掉一个结果分区只跳过它，真正的空目录仍用空批次清掉旧行。
        let pinyin = includePinyin && matcher.requiresPinyinCandidates
        let updateAlbums = includeAlbums && (albumGeneration != generation || (pinyin && !albumIncludesPinyin))
        let updateArtists = includeArtists && artistGeneration != generation
        guard try updateIndexes(
            updateAlbums: updateAlbums, updateArtists: updateArtists, generation: generation,
            albumRows: albumRows, artistRows: artistRows, includesPinyin: pinyin,
            includeArtists: includeArtists, isCancelled: isCancelled,
            onAlbumsReady: { albumGeneration = generation }, onArtistsReady: { artistGeneration = generation }
        ) else { return empty }

        let space = space
        let albumScalars = Self.scalars(matcher.normalizedQuery, alphanumericOnly: true)
        let semanticQuery = ListeningSpaceSearchPolicy.normalized(query)
        let artistScalars = Self.scalars(semanticQuery, alphanumericOnly: false)
        let matchesArtist = Self.artistMatcher(raw: matcher.rawQuery, folded: semanticQuery, semantic: semanticArtists)
        typealias Prepared = LibrarySearchTextMatcher.PreparedText
        let rowText = Self.rowTextTable
        let (albumRows, relatedIDs, artistRows) = try writer.read { db
            -> ([(id: String, name: String, title: Prepared, artist: Prepared)], Set<String>,
                [(id: String, name: String)]) in
            var albums: [(id: String, name: String, title: Prepared, artist: Prepared)] = []
            if includeAlbums, !albumScalars.isEmpty {
                var sql = """
                    SELECT a.albumID, o.text, t.raw, t.original, t.latin, t.initials, t.semantic, t.pinyin,
                           r.raw, r.original, r.latin, r.initials, r.semantic, r.pinyin
                    FROM collectionSearchAlbum a
                    JOIN \(rowText) o ON o.space = a.space AND o.kind = 0 AND o.ordinal = a.ordinal
                    JOIN collectionSearchTextVersion t ON t.id = a.titleVersion
                    JOIN collectionSearchTextVersion r ON r.id = a.artistVersion
                    WHERE a.space = ?
                    """
                var arguments: StatementArguments = [space]
                for scalar in albumScalars {
                    sql += """
                         AND EXISTS (SELECT 1 FROM collectionSearchPosting p
                            WHERE p.space = ? AND p.scalar = ? AND p.version IN (a.titleVersion, a.artistVersion))
                        """
                    arguments += [space, Int64(scalar.value)]
                }
                sql += " ORDER BY a.ordinal"
                let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
                while let row = try rows.next() {
                    albums.append((id: row[0], name: row[1], title: Self.prepared(row, from: 2),
                                   artist: Self.prepared(row, from: 8)))
                }
            }
            var related = Set<String>()
            for id in relatedAlbumIDs where includeAlbums && !related.contains(id) {
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM collectionSearchAlbum WHERE space = ? AND albumID = ?)
                    """, arguments: [space, id]) == true {
                    related.insert(id)
                }
            }
            var artists: [(id: String, name: String)] = []
            if includeArtists, !artistScalars.isEmpty {
                var sql = """
                    SELECT o.rowID, o.text, t.raw, t.original, t.latin, t.initials, t.semantic, t.pinyin
                    FROM collectionSearchArtist a
                    JOIN \(rowText) o ON o.space = a.space AND o.kind = 1 AND o.ordinal = a.ordinal
                    JOIN collectionSearchTextVersion t ON t.id = a.version
                    WHERE a.space = ?
                    """
                var arguments: StatementArguments = [space]
                for scalar in artistScalars {
                    sql += """
                         AND EXISTS (SELECT 1 FROM collectionSearchPosting p
                            WHERE p.space = ? AND p.scalar = ? AND p.version = a.version)
                        """
                    arguments += [space, Int64(scalar.value)]
                }
                sql += " ORDER BY a.ordinal"
                let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
                while let row = try rows.next() {
                    if matchesArtist(Self.prepared(row, from: 2)) { artists.append((id: row[0], name: row[1])) }
                }
            }
            return (albums, related, artists)
        }

        lastAlbumCandidateCount = albumRows.count
        var ranked: [(id: String, title: String, score: Int)] = []
        for row in albumRows {
            guard !isCancelled() else { return empty }
            let titleScore = matcher.score(prepared: row.title).map { $0 + 20 } ?? 0
            let artistScore = matcher.score(prepared: row.artist).map { $0 + 10 } ?? 0
            let score = max(titleScore, artistScore)
            if score > 0 { ranked.append((row.id, row.name, score)) }
        }
        var albumIDs = ranked.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }.map(\.id)
        var seen = Set(albumIDs)
        albumIDs += relatedAlbumIDs.filter { relatedIDs.contains($0) && seen.insert($0).inserted }
        let artistIDs = artistRows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.id)
        return RowsOutput(albumIDs: albumIDs, artistIDs: artistIDs)
    }

    /// 把专辑、艺人的行排成眼前这一代,再补欠着的拼音。返回 false:被取消(或读取时被取消),还没排完。
    /// `generation`:按行准备时的那一代目录,被取消之后同一代接着排;按数组时 nil,总是从头排。
    private func updateIndexes(
        updateAlbums: Bool, updateArtists: Bool, generation: Int64?,
        albumRows: (Int) throws -> [CollectionRow],
        artistRows: (Int) throws -> [CollectionRow],
        includesPinyin: Bool,
        includeArtists: Bool = true,
        isCancelled: () -> Bool,
        onAlbumsReady: () -> Void,
        onArtistsReady: () -> Void
    ) throws -> Bool {
        let fresh = RowPass(generation: generation, includesPinyin: includesPinyin)
        let expandsArtists = includeArtists && includesPinyin && !updateArtists
        var progress = PreparationProgress(
            albums: updateAlbums ? fresh.resuming(albumPass) : nil,
            artists: updateArtists ? fresh.resuming(artistPass) : nil,
            artistPinyin: expandsArtists ? pendingArtistPinyin : nil
        )
        guard !progress.isFinished else { return true }
        hasWrittenToDatabase = true
        /// 这一趟已经有一部分落了库(这次提交的,或者上次取消时留下的):再被取消就不必整个回滚了。
        var hasCommitted = (progress.albums?.ordinal ?? 0) > 0 || (progress.artists?.ordinal ?? 0) > 0
        var albumChunk: LoadedChunk?
        var artistChunk: LoadedChunk?
        while !progress.isFinished {
            guard !isCancelled() else { return false }
            var next = progress
            var wasCancelled = false
            do {
                try writer.write { db in
                    if generation != nil, albumGeneration == nil, artistGeneration == nil {
                        try Self.createRowTextTable(in: db)
                    }
                    let cacheSize = try CollectionSearchTextWriter.enlargePageCache(in: db)
                    defer { CollectionSearchTextWriter.restorePageCache(cacheSize, in: db) }
                    var memo = CollectionSearchTextWriter(
                        db: db, space: space, storesRowText: generation != nil,
                        limits: hasCommitted ? limits.afterFirstCommit : limits
                    )
                    if next.albums != nil {
                        try memo.advance(&next.albums, chunk: &albumChunk, load: albumRows, albums: true, isCancelled: isCancelled)
                    }
                    if next.albums == nil, !memo.isStopped, next.artists != nil {
                        try memo.advance(&next.artists, chunk: &artistChunk, load: artistRows, albums: false, isCancelled: isCancelled)
                    }
                    if next.albums == nil, next.artists == nil, !memo.isStopped, let range = next.artistPinyin {
                        next.artistPinyin = try memo.expandArtists(in: range, isCancelled: isCancelled)
                    }
                    try memo.flushPostings()
                    wasCancelled = memo.wasCancelled || isCancelled()
                    // 两组行和备忘在同一事务内切换:一个事务就能排完的,取消或读取失败时仍可查询上一代。
                    if wasCancelled, !hasCommitted { throw CancellationError() }
                    if next.isFinished, updateAlbums || updateArtists {
                        let memoCount = try Int.fetchOne(
                            db, sql: "SELECT count(*) FROM collectionSearchMemo WHERE space = ?", arguments: [space]
                        ) ?? 0
                        let albumCount = memo.finishedAlbums?.ordinal ?? indexedAlbumCount
                        let artistCount = memo.finishedArtists?.ordinal ?? indexedArtistCount
                        if memoCount > max(1_024, 2 * (albumCount * 2 + artistCount)) {
                            try Self.trim(space: space, in: db)
                        }
                    }
                    next.finishedAlbums = memo.finishedAlbums
                    next.finishedArtists = memo.finishedArtists
                }
            } catch is CancellationError { return false }
            adopt(next, onAlbumsReady: onAlbumsReady, onArtistsReady: onArtistsReady)
            if expandsArtists { pendingArtistPinyin = next.artistPinyin }
            progress = next
            hasCommitted = true
            if wasCancelled { return progress.isFinished }
        }
        return true
    }

    /// 一个事务提交之后,内存里的记账跟上库里的行。
    private func adopt(_ progress: PreparationProgress, onAlbumsReady: () -> Void, onArtistsReady: () -> Void) {
        if let done = progress.finishedAlbums {
            albumPass = nil
            albumRowsAreStale = false
            indexedAlbumCount = done.ordinal
            // 按行准备时,这一代的每一段文本都已经带着拼音(以前备过),要拼音的那一步不必再整个排一遍。
            albumIncludesPinyin = done.includesPinyin || (done.generation != nil && !done.lacksPinyin)
            preparationCount += 1
            onAlbumsReady()
        } else if let pass = progress.albums, pass.ordinal > 0 {
            albumPass = pass
            // 同一代只是补拼音:行都还是这一代的,只看字面的查询照样能答。换代的排到一半,哪一代都不是了。
            if pass.generation == nil || albumGeneration != pass.generation {
                albumGeneration = nil
                albumRowsAreStale = true
            }
        }
        if let done = progress.finishedArtists {
            artistPass = nil
            artistRowsAreStale = false
            indexedArtistCount = done.ordinal
            pendingArtistPinyin = done.pendingPinyin
            preparationCount += 1
            onArtistsReady()
        } else if let pass = progress.artists, pass.ordinal > 0 {
            artistPass = pass
            artistGeneration = nil
            artistRowsAreStale = true
        }
    }
}

// MARK: - Preparation in small transactions

/// 专辑、艺人文本准备的一个写事务至多走多少:到了就提交,让搜索库的别的写入插进来,日志也能回收。
///
/// 第一个事务小:它提交之前被取消要整个回滚,敲一个字的工夫里得能落下一截。之后被取消时已经走过的照样提交,就放大
/// `growth` 倍:每个事务都要把倒排、备忘这几棵树上碰过的页各写一遍(日志里一遍,回收时再一遍),事务切得越碎,同一页写得越多
/// (按这几张表模拟:6 万段文本一千段一个事务共写 1.6 GB,第一个事务之后一万段一个、页缓存放大、倒排排好序再写是 0.2 GB)。
struct CollectionSearchTransactionLimits {
    /// 排这么多行(没变的行只查不写)。
    var rows = 5_000
    /// 新预处理、新写倒排这么多段文本:一段要写十几条倒排,是贵的那一半。
    var newTexts = 1_000
    var growth = 1

    static let standard = CollectionSearchTransactionLimits(growth: 10)

    var afterFirstCommit: CollectionSearchTransactionLimits {
        CollectionSearchTransactionLimits(rows: rows * growth, newTexts: newTexts * growth)
    }
}

extension LibraryCollectionSearchStore {
    /// 一种行(专辑或艺人)排到了哪儿。
    struct RowPass: Equatable {
        /// 按行准备时是哪一代目录;按数组时 nil。
        let generation: Int64?
        let includesPinyin: Bool
        /// 下一行在第几块、这一块的第几行。
        var chunk = 0
        var offset = 0
        /// 下一行的行号,也就是已经排了几行。
        var ordinal = 0
        /// 排过的专辑行里有没带拼音的文本。
        var lacksPinyin = false
        /// 排过的艺人里还没备拼音的中文名在哪一段。
        var pendingPinyin: ClosedRange<Int>?

        init(generation: Int64?, includesPinyin: Bool) {
            self.generation = generation
            self.includesPinyin = includesPinyin
        }

        /// 上次停下的那一趟与这一趟是同一代目录、同样带不带拼音,就从那儿接着;不是就从头排。
        func resuming(_ stopped: RowPass?) -> RowPass {
            guard let stopped, generation != nil, stopped.generation == generation,
                  stopped.includesPinyin == includesPinyin else { return self }
            return stopped
        }
    }

    /// 要来的一块行:一个事务没排完的那一块,下一个事务不必再问目录要一遍。
    struct LoadedChunk {
        let index: Int
        let rows: [CollectionRow]
    }

    /// 一趟准备还剩什么。
    struct PreparationProgress {
        var albums: RowPass?
        var artists: RowPass?
        /// 行不用重排,只给这一段里的中文艺人名补拼音。
        var artistPinyin: ClosedRange<Int>?
        /// 最近这个事务里排完的。
        var finishedAlbums: RowPass?
        var finishedArtists: RowPass?

        init(albums: RowPass?, artists: RowPass?, artistPinyin: ClosedRange<Int>?) {
            self.albums = albums
            self.artists = artists
            self.artistPinyin = artistPinyin
        }

        var isFinished: Bool { albums == nil && artists == nil && artistPinyin == nil }
    }
}

/// 一个写事务里排行、备文本:文本备忘与倒排(原先的 `prepared(_:includesPinyin:)`,返回指向的版本)。
struct CollectionSearchTextWriter {
    typealias RowPass = LibraryCollectionSearchStore.RowPass
    typealias CollectionRow = LibraryCollectionSearchStore.CollectionRow

    let db: Database
    let space: String
    let storesRowText: Bool
    private var rowBudget: Int
    private var textBudget: Int
    private(set) var wasCancelled = false
    private(set) var finishedAlbums: RowPass?
    private(set) var finishedArtists: RowPass?
    /// 这个事务里新文本的倒排,还没写进库(`flushPostings`)。
    private var pendingPostings: [Posting] = []

    private struct Posting {
        let scalar: UInt32
        let version: Int64
    }

    /// 倒排攒到这么多条就先写一次(一条 16 字节,约 3 MB)。
    private static let maximumPendingPostings = 200_000

    init(db: Database, space: String, storesRowText: Bool, limits: CollectionSearchTransactionLimits) {
        self.db = db
        self.space = space
        self.storesRowText = storesRowText
        rowBudget = max(1, limits.rows)
        textBudget = max(1, limits.newTexts)
    }

    /// 准备期间写连接的页缓存开到与曲库目录的连接一样大(SQLite 默认只有 2 MB),返回原来的大小。文本备忘、专辑 id 这几个索引
    /// 按名字、按 id 插,落点是散的:缓存放不下,同一页一个事务里要写出去好几遍。
    static func enlargePageCache(in db: Database) throws -> Int {
        let current = try Int.fetchOne(db, sql: "PRAGMA cache_size") ?? -2_000
        try db.execute(sql: "PRAGMA cache_size = -\(LibraryScale.connectionCacheKiB)")
        return current
    }

    /// 还回去:超出的页在提交、不再是脏页的那一刻放掉。
    static func restorePageCache(_ size: Int, in db: Database) {
        try? db.execute(sql: "PRAGMA cache_size = \(size)")
    }

    /// 把攒着的倒排按主键的先后写进去,事务结束前、要读或删倒排之前调。一段文本的字散在整棵树上,一段一段地写,
    /// 每一段都要碰十几页;排好序,碰到的每一页在这个事务里只写一遍。
    mutating func flushPostings() throws {
        guard !pendingPostings.isEmpty else { return }
        pendingPostings.sort { ($0.scalar, $0.version) < ($1.scalar, $1.version) }
        let insert = try db.cachedStatement(sql: """
            INSERT OR IGNORE INTO collectionSearchPosting (space, scalar, version) VALUES (?, ?, ?)
            """)
        for posting in pendingPostings {
            try insert.execute(arguments: [space, Int64(posting.scalar), posting.version])
        }
        pendingPostings.removeAll(keepingCapacity: true)
    }

    /// 这个事务该收尾了:走够了,或者被取消了。
    var isStopped: Bool { wasCancelled || rowBudget <= 0 || textBudget <= 0 }

    /// 从 `pass` 停下的地方往后排,走够或被取消就停在那儿;排完了 `pass` 变成 nil,记在 `finishedAlbums` / `finishedArtists` 里。
    mutating func advance(
        _ pass: inout RowPass?, chunk: inout LibraryCollectionSearchStore.LoadedChunk?,
        load: (Int) throws -> [CollectionRow], albums: Bool, isCancelled: () -> Bool
    ) throws {
        guard var current = pass else { return }
        let kind = albums ? 0 : 1
        let table = albums ? "collectionSearchAlbum" : "collectionSearchArtist"
        let textTable = LibraryCollectionSearchStore.rowTextTable
        let upsert = try db.makeStatement(sql: albums ? """
            INSERT INTO collectionSearchAlbum (space, ordinal, albumID, titleVersion, artistVersion)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(space, ordinal) DO UPDATE SET albumID = excluded.albumID,
                titleVersion = excluded.titleVersion, artistVersion = excluded.artistVersion
            WHERE albumID != excluded.albumID OR titleVersion != excluded.titleVersion
                OR artistVersion != excluded.artistVersion
            """ : """
            INSERT INTO collectionSearchArtist (space, ordinal, version) VALUES (?, ?, ?)
            ON CONFLICT(space, ordinal) DO UPDATE SET version = excluded.version
            WHERE version != excluded.version
            """)
        let upsertText = storesRowText ? try db.makeStatement(sql: """
            INSERT INTO \(textTable) (space, kind, ordinal, rowID, text) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(space, kind, ordinal) DO UPDATE SET rowID = excluded.rowID, text = excluded.text
            WHERE rowID != excluded.rowID OR text != excluded.text
            """) : nil
        while true {
            if stopsNow(isCancelled) {
                pass = current
                return
            }
            if chunk?.index != current.chunk {
                chunk = LibraryCollectionSearchStore.LoadedChunk(index: current.chunk, rows: try load(current.chunk))
            }
            guard let rows = chunk?.rows, !rows.isEmpty else { break }
            while current.offset < rows.count {
                if stopsNow(isCancelled) {
                    pass = current
                    return
                }
                let row = rows[current.offset]
                try autoreleasepool {
                    let hanArtist = !albums && LibrarySearchTextMatcher.containsHan(row.text)
                    let text = try prepared(row.text, includesPinyin: current.includesPinyin && (albums || hanArtist))
                    if albums {
                        let artist = try prepared(row.secondary, includesPinyin: current.includesPinyin)
                        if !text.pinyin || !artist.pinyin { current.lacksPinyin = true }
                        try upsert.execute(arguments: [space, current.ordinal, row.id, text.version, artist.version])
                    } else {
                        if hanArtist, !text.pinyin {
                            current.pendingPinyin = (current.pendingPinyin?.lowerBound ?? current.ordinal)...current.ordinal
                        }
                        try upsert.execute(arguments: [space, current.ordinal, text.version])
                    }
                    try upsertText?.execute(arguments: [space, kind, current.ordinal, row.id, row.text])
                }
                current.offset += 1
                current.ordinal += 1
                rowBudget -= 1
            }
            current.chunk += 1
            current.offset = 0
        }
        try db.execute(sql: "DELETE FROM \(table) WHERE space = ? AND ordinal >= ?", arguments: [space, current.ordinal])
        if storesRowText {
            try db.execute(sql: "DELETE FROM \(textTable) WHERE space = ? AND kind = ? AND ordinal >= ?",
                           arguments: [space, kind, current.ordinal])
        }
        pass = nil
        if albums { finishedAlbums = current } else { finishedArtists = current }
    }

    private mutating func stopsNow(_ isCancelled: () -> Bool) -> Bool {
        if isStopped { return true }
        guard isCancelled() else { return false }
        wasCancelled = true
        return true
    }

    /// 字面结果已发布，按行号分批补齐尚未转写的姓名，不再向曲库加载艺人页。返回还没补完的那一段(nil:补完了)。
    mutating func expandArtists(in range: ClosedRange<Int>, isCancelled: () -> Bool) throws -> ClosedRange<Int>? {
        let page = try db.makeStatement(sql: """
            SELECT a.ordinal, t.raw FROM collectionSearchArtist a
            JOIN collectionSearchTextVersion t ON t.id = a.version
            WHERE a.space = ? AND a.ordinal BETWEEN ? AND ? AND t.pinyin = 0
            ORDER BY a.ordinal LIMIT ?
            """)
        let update = try db.makeStatement(sql: """
            UPDATE collectionSearchArtist SET version = ? WHERE space = ? AND ordinal = ?
            """)
        var next = range.lowerBound
        while next <= range.upperBound {
            if stopsNow(isCancelled) { return next...range.upperBound }
            let rows = try Row.fetchAll(page, arguments: [space, next, range.upperBound, LibraryScale.importBatchSize])
            guard !rows.isEmpty else { return nil }
            for row in rows {
                if stopsNow(isCancelled) { return next...range.upperBound }
                let ordinal: Int = row[0]
                let name: String = row[1]
                next = ordinal + 1
                rowBudget -= 1
                guard LibrarySearchTextMatcher.containsHan(name) else { continue }
                try autoreleasepool {
                    let version = try prepared(name, includesPinyin: true).version
                    try update.execute(arguments: [version, space, ordinal])
                }
            }
        }
        return nil
    }

    private mutating func prepared(_ text: String, includesPinyin: Bool) throws -> (version: Int64, pinyin: Bool) {
        let key = LibraryCollectionSearchStore.textKey(text)
        if let row = try Row.fetchOne(db.cachedStatement(sql: """
            SELECT m.version, v.pinyin FROM collectionSearchMemo m JOIN collectionSearchTextVersion v ON v.id = m.version
            WHERE m.space = ? AND m.textKey = ?
            """), arguments: [space, key]) {
            let version: Int64 = row[0]
            let pinyin: Int = row[1]
            if pinyin != 0 || !includesPinyin { return (version, pinyin != 0) }
        }
        textBudget -= 1
        let value = LibrarySearchTextMatcher.PreparedText(text, includesPinyin: includesPinyin)
        let version = try store(value, key: key)
        try db.execute(sql: """
            INSERT INTO collectionSearchMemo (space, textKey, version) VALUES (?, ?, ?)
            ON CONFLICT(space, textKey) DO UPDATE SET version = excluded.version
            """, arguments: [space, key, version])
        return (version, includesPinyin)
    }

    /// 一份预处理文本(文本 + 是否带拼音)写一次;同一份已经在(之前预处理过、后来被备忘换掉)时
    /// 换成这次的内容,倒排跟着换。
    private mutating func store(_ value: LibrarySearchTextMatcher.PreparedText, key: String) throws -> Int64 {
        let pinyin = value.includesPinyin ? 1 : 0
        if let existing = try Int64.fetchOne(db, sql: """
            SELECT id FROM collectionSearchTextVersion WHERE space = ? AND textKey = ? AND pinyin = ?
            """, arguments: [space, key, pinyin]) {
            // 被行指着的旧版本内容不能改(艺人行留着当时那份):只有没人指向时才原地换。
            let referenced = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM collectionSearchArtist WHERE space = ?1 AND version = ?2)
                    OR EXISTS (SELECT 1 FROM collectionSearchAlbum WHERE space = ?1 AND (titleVersion = ?2 OR artistVersion = ?2))
                """, arguments: [space, existing]) ?? false
            if referenced, try Self.matches(existing, value, in: db) { return existing }
            if referenced {
                // 同一键同一拼音状态、内容不同(规范等价的另一种写法):另存一份,不动旧的。
                try db.execute(sql: """
                    UPDATE collectionSearchTextVersion SET textKey = textKey || char(1) || id WHERE id = ?
                    """, arguments: [existing])
            } else {
                try flushPostings()
                try db.execute(sql: "DELETE FROM collectionSearchPosting WHERE space = ? AND version = ?", arguments: [space, existing])
                try db.execute(sql: "DELETE FROM collectionSearchTextVersion WHERE id = ?", arguments: [existing])
            }
        }
        try db.execute(sql: """
            INSERT INTO collectionSearchTextVersion (space, textKey, pinyin, raw, original, latin, initials, semantic)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [space, key, pinyin, value.raw, value.original, value.latin, value.initials, value.semantic])
        let version = db.lastInsertedRowID
        for scalar in value.characters {
            pendingPostings.append(Posting(scalar: scalar.value, version: version))
        }
        if pendingPostings.count >= Self.maximumPendingPostings { try flushPostings() }
        return version
    }

    private static func matches(_ version: Int64, _ value: LibrarySearchTextMatcher.PreparedText, in db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT raw, original, latin, initials, semantic FROM collectionSearchTextVersion WHERE id = ?
            """, arguments: [version]) else { return false }
        return row[0] == value.raw && row[1] == value.original && row[2] == value.latin
            && row[3] == value.initials && row[4] == value.semantic
    }
}
