import Foundation
import GRDB

public struct LibraryFreeformTagBucket: Equatable, Hashable, Identifiable, Sendable {
    public let value: String
    public let songCount: Int
    public var id: String { value }

    public init(value: String, songCount: Int) {
        self.value = value
        self.songCount = songCount
    }
}

public struct LibraryFreeformDimensionsSnapshot: Equatable, Sendable {
    public let languages: [LibraryFreeformTagBucket]
    public let moods: [LibraryFreeformTagBucket]
    public let decades: [LibraryFreeformTagBucket]

    public init(
        languages: [LibraryFreeformTagBucket] = [],
        moods: [LibraryFreeformTagBucket] = [],
        decades: [LibraryFreeformTagBucket] = []
    ) {
        self.languages = languages
        self.moods = moods
        self.decades = decades
    }
}

public struct LibraryFreeformRuleMatch: Equatable, Sendable {
    // crash-pattern: allow song-id-collection-property bounded up to caller limit (<= 500) matched song IDs for a freeform block
    public let songIDs: [String]
    public let totalCount: Int

    public init(songIDs: [String], totalCount: Int) {
        self.songIDs = songIDs
        self.totalCount = totalCount
    }
}

extension LibraryCatalog {
    /// `SongAuxiliaryTags` 以未压缩 UTF-8 JSON 写入 `s.extra` 二进制块内;利用 SQLite C 层 `instr(blob, subblob)` 先过滤掉不含该键的几十万行,避免把无语言/情绪标签的 `s.extra` 拷入 Swift 解码。
    private static let extraLanguageKeyMarker = Data("\"language\":".utf8)
    private static let extraMoodKeyMarker = Data("\"mood\":".utf8)

    /// 手改过的歌曲优先。两个窗口分别走手改索引和 rowid，避免每次打开编辑器遍历整个曲库。
    public func customTagSuggestions(limit: Int = 24) throws -> [String] {
        let cap = min(64, limit)
        guard cap > 0 else { return [] }
        return try reader.read { db in
            let edited = LibraryCatalogSongFlags.userEdited
            var seen = Set<String>()
            var tags: [String] = []
            for window in [
                "SELECT rowid FROM song WHERE (flags & \(edited)) != 0 LIMIT 4096",
                "SELECT rowid FROM song ORDER BY rowid DESC LIMIT 8192"
            ] {
                let rows = try Data.fetchCursor(db, sql: """
                    SELECT s.extra FROM (\(window)) AS w JOIN song s ON s.rowid = w.rowid
                    WHERE +s.kind = 0 AND +s.sourceKey IN (\(Self.enabledSourcesSQL))
                      AND instr(s.extra, ?) > 0
                    """, arguments: [Self.extraMoodKeyMarker])
                while let data = try rows.next() {
                    try Task.checkCancellation()
                    let value = Self.decodeContentMetadata(from: data)?.mood
                    for name in GenreTagValues.names(in: value)
                    where seen.insert(LibraryGenreIndexBuilder.normalizedID(for: name)).inserted {
                        tags.append(name)
                        if tags.count == cap { return tags }
                    }
                }
            }
            return tags
        }
    }

    /// 快速探测当前曲库内是否存在写有 `language` 或 `mood` 辅助标签的曲目(单趟扫描最近窗口,省去双倍 I/O)。
    public func freeformHasAuxiliaryTags(probeWindow: Int = 16_000) throws -> (hasLanguage: Bool, hasMood: Bool) {
        try reader.read { db in
            let window = max(1_000, probeWindow)
            let args = StatementArguments([Self.extraLanguageKeyMarker, Self.extraMoodKeyMarker]) ?? StatementArguments()
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT
                      COALESCE(MAX(CASE WHEN instr(s.extra, ?) > 0 THEN 1 ELSE 0 END), 0),
                      COALESCE(MAX(CASE WHEN instr(s.extra, ?) > 0 THEN 1 ELSE 0 END), 0)
                    FROM song s
                    WHERE s.rowid > (SELECT COALESCE(MAX(rowid), 0) - \(window) FROM song)
                      AND +s.kind = 0 AND s.extra IS NOT NULL
                    """,
                arguments: args
            ) else {
                return (false, false)
            }
            let hasLang: Int = row[0]
            let hasMood: Int = row[1]
            return (hasLang != 0, hasMood != 0)
        }
    }

    /// 聚合当前可见音乐曲库中已有的语言、情绪与发行年代桶(在后台读库连接上运行,零整库驻留,C 层 BLOB 预筛 + 主键窗口上限防止几十万首超大库扫盘膨胀)。
    public func freeformDimensionsSnapshot(
        limitPerDimension: Int = 80,
        maxScannedExtras: Int = 40_000
    ) throws -> LibraryFreeformDimensionsSnapshot {
        try reader.read { db in
            let cap = max(1, maxScannedExtras)
            let decadeRows = try Row.fetchAll(db, sql: """
                SELECT (s.year / 10) * 10 AS decade, count(*) AS total
                FROM song s
                WHERE s.rowid > (SELECT COALESCE(MAX(rowid), 0) - \(cap * 3) FROM song)
                  AND +s.kind = 0 AND s.year BETWEEN 1900 AND 2100
                  AND +s.sourceKey IN (\(Self.enabledSourcesSQL))
                GROUP BY decade
                ORDER BY decade DESC
                """)
            let decades = decadeRows.prefix(limitPerDimension).compactMap { row -> LibraryFreeformTagBucket? in
                guard let decade: Int = row[0], let total: Int = row[1], total > 0 else { return nil }
                return LibraryFreeformTagBucket(value: String(decade), songCount: total)
            }

            var languageCounts: [String: (display: String, count: Int)] = [:]
            var moodCounts: [String: (display: String, count: Int)] = [:]
            let markerArgs = StatementArguments([Self.extraLanguageKeyMarker, Self.extraMoodKeyMarker]) ?? StatementArguments()
            let extraCursor = try Data.fetchCursor(
                db,
                sql: """
                    SELECT s.extra
                    FROM song s
                    WHERE s.rowid > (SELECT COALESCE(MAX(rowid), 0) - \(cap) FROM song)
                      AND +s.kind = 0 AND s.extra IS NOT NULL
                      AND (instr(s.extra, ?) > 0 OR instr(s.extra, ?) > 0)
                      AND +s.sourceKey IN (\(Self.enabledSourcesSQL))
                    LIMIT \(cap)
                    """,
                arguments: markerArgs
            )
            while let blob = try extraCursor.next(), !blob.isEmpty {
                if Task.isCancelled { break }
                guard let meta = Self.decodeContentMetadata(from: blob) else { continue }
                if let rawLang = meta.language {
                    for part in Self.splitAuxiliaryTagValues(rawLang) {
                        let key = part.lowercased()
                        if var entry = languageCounts[key] {
                            entry.count += 1
                            languageCounts[key] = entry
                        } else {
                            languageCounts[key] = (part, 1)
                        }
                    }
                }
                if let rawMood = meta.mood {
                    for part in MoodTagValues.browseNames(in: rawMood) {
                        let key = part.lowercased()
                        if var entry = moodCounts[key] {
                            entry.count += 1
                            moodCounts[key] = entry
                        } else {
                            moodCounts[key] = (part, 1)
                        }
                    }
                }
            }

            let languages = languageCounts.values
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.display.localizedStandardCompare($1.display) == .orderedAscending }
                .prefix(limitPerDimension)
                .map { LibraryFreeformTagBucket(value: $0.display, songCount: $0.count) }

            let moods = moodCounts.values
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.display.localizedStandardCompare($1.display) == .orderedAscending }
                .prefix(limitPerDimension)
                .map { LibraryFreeformTagBucket(value: $0.display, songCount: $0.count) }

            return LibraryFreeformDimensionsSnapshot(languages: languages, moods: moods, decades: decades)
        }
    }

    /// 面向十万至五十万首级曲库的自由规则快速求值器:
    /// 纯 SQL 列条件直接在 SQLite 内完成过滤与 top-N 排序(不解码整行 `Song` 与 `lyricsText`);
    /// 含 `language` / `mood` 条件时先用 SQLite C 层 `instr(s.extra, marker)` 定位真正写有辅助标签的行号,零无用 BLOB 排序与拷贝。
    /// 遇到需要播放历史统计或嵌套子组的复杂规则时返回 `nil`,交由 `SmartPlaylistEngine` 兜底。
    public func matchFreeformRuleGroup(
        _ group: SmartPlaylistRuleGroup,
        sortOrder: HomeFreeformSortOrder,
        limit: Int,
        includeExactTotal: Bool = true,
        knownAuxPresence: (hasLanguage: Bool, hasMood: Bool)? = nil
    ) throws -> LibraryFreeformRuleMatch? {
        guard !group.isExcluded, group.subgroups.isEmpty else { return nil }
        guard let orderSQL = Self.freeformOrderSQL(for: sortOrder) else { return nil }
        let activeRules = group.rules.filter { !$0.isIgnorableBlank }
        guard !activeRules.isEmpty else {
            return LibraryFreeformRuleMatch(songIDs: [], totalCount: 0)
        }

        var sqlClauses: [(sql: String, args: [DatabaseValueConvertible])] = []
        var auxRules: [SmartPlaylistRule] = []

        for rule in activeRules {
            guard !rule.isUnrecognized else { continue }
            if rule.field == .language || rule.field == .mood {
                guard rule.op == .contains || rule.op == .notContains || rule.op == .equals || rule.op == .notEquals else {
                    return nil
                }
                if let knownAuxPresence, rule.op == .contains || rule.op == .equals,
                   !rule.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let hasField = (rule.field == .language) ? knownAuxPresence.hasLanguage : knownAuxPresence.hasMood
                    if !hasField {
                        if group.combinator == .and {
                            return LibraryFreeformRuleMatch(songIDs: [], totalCount: 0)
                        } else {
                            continue
                        }
                    }
                }
                auxRules.append(rule)
                continue
            }
            guard let compiled = Self.compileFreeformSQLRule(rule) else { return nil }
            sqlClauses.append(compiled)
        }

        if sqlClauses.isEmpty && auxRules.isEmpty {
            return LibraryFreeformRuleMatch(songIDs: [], totalCount: 0)
        }

        let boundedLimit = min(max(1, limit), 500)
        let usesKindSortIndex = (sortOrder == .recentlyAdded || sortOrder == .title || sortOrder == .artistName)
        return try reader.read { db in
            // 全表顺序扫描必须用 +s.kind / +s.sourceKey 抑制无统计信息时的类别排序索引随机回表(40 万首省去 40 万次随机页寻道)
            let seqScope = "+s.kind = 0 AND +s.sourceKey IN (\(Self.enabledSourcesSQL))"
            // 按已建 (kind, ...) 排序索引取前 N 首时只放开 s.kind = 0,抑制 s.sourceKey 抢索引,实现逆序找够 LIMIT 即停
            let orderedScope = usesKindSortIndex
                ? "s.kind = 0 AND +s.sourceKey IN (\(Self.enabledSourcesSQL))"
                : seqScope

            func executePureSQL(_ whereExpr: String, args: [DatabaseValueConvertible]) throws -> LibraryFreeformRuleMatch {
                let stmtArgs = StatementArguments(args) ?? StatementArguments()
                if !includeExactTotal {
                    let ids = try String.fetchAll(
                        db,
                        sql: "SELECT s.id FROM song s WHERE \(orderedScope) AND \(whereExpr) ORDER BY \(orderSQL) LIMIT \(boundedLimit)",
                        arguments: stmtArgs
                    )
                    return LibraryFreeformRuleMatch(songIDs: ids, totalCount: ids.count)
                }
                let total = try Int.fetchOne(
                    db,
                    sql: "SELECT count(*) FROM song s WHERE \(seqScope) AND \(whereExpr)",
                    arguments: stmtArgs
                ) ?? 0
                guard total > 0 else { return LibraryFreeformRuleMatch(songIDs: [], totalCount: 0) }
                let ids = try String.fetchAll(
                    db,
                    sql: "SELECT s.id FROM song s WHERE \(orderedScope) AND \(whereExpr) ORDER BY \(orderSQL) LIMIT \(boundedLimit)",
                    arguments: stmtArgs
                )
                return LibraryFreeformRuleMatch(songIDs: ids, totalCount: total)
            }

            // 路径 A: 100% 原生 SQL 列条件
            if auxRules.isEmpty {
                let joiner = group.combinator == .and ? " AND " : " OR "
                let combinedSQL = "(" + sqlClauses.map(\.sql).joined(separator: joiner) + ")"
                return try executePureSQL(combinedSQL, args: sqlClauses.flatMap(\.args))
            }

            // 路径 B: 混合或纯 extra 标签(language / mood)条件
            let prefilter = Self.auxBlobPrefilter(for: auxRules, combinator: group.combinator)

            // 路径 B-Fast: 当所有正向 aux 条件都可通过 C 层 BLOB 标记精确圈定候选行号时,先顺序扫描匹配行号再合入纯 SQL 查询
            if group.combinator == .or, let prefilter {
                var auxRowIDs: [Int64] = []
                let auxArgs = StatementArguments(prefilter.args) ?? StatementArguments()
                let auxCursor = try Row.fetchCursor(
                    db,
                    sql: "SELECT s.rowid, s.extra FROM song s WHERE \(seqScope) AND s.extra IS NOT NULL AND \(prefilter.sql)",
                    arguments: auxArgs
                )
                while let row = try auxCursor.next() {
                    if Task.isCancelled { break }
                    if let blob: Data = row[1], !blob.isEmpty,
                       Self.matchesAuxRules(auxRules, combinator: .or, extraBlob: blob) {
                        auxRowIDs.append(row[0])
                    }
                }

                if auxRowIDs.isEmpty {
                    guard !sqlClauses.isEmpty else {
                        return LibraryFreeformRuleMatch(songIDs: [], totalCount: 0)
                    }
                    let sqlOR = "(" + sqlClauses.map(\.sql).joined(separator: " OR ") + ")"
                    return try executePureSQL(sqlOR, args: sqlClauses.flatMap(\.args))
                } else if auxRowIDs.count <= 900 {
                    let inClause = "s.rowid IN (" + auxRowIDs.map(String.init).joined(separator: ",") + ")"
                    if sqlClauses.isEmpty {
                        return try executePureSQL(inClause, args: [])
                    } else {
                        let combined = "(" + sqlClauses.map(\.sql).joined(separator: " OR ") + " OR " + inClause + ")"
                        return try executePureSQL(combined, args: sqlClauses.flatMap(\.args))
                    }
                }
            }

            // 路径 B-Fallback: 含否定标签规则(notContains/notEquals)或超多标签命中时的流式游标
            var matchedIDs: [String] = []
            matchedIDs.reserveCapacity(min(boundedLimit, 64))
            var total = 0

            if group.combinator == .or {
                let extraCond = prefilter.map { "(s.extra IS NOT NULL AND \($0.sql))" } ?? "1=1"
                let extraArgs = prefilter?.args ?? []
                if sqlClauses.isEmpty {
                    let cursor = try Row.fetchCursor(
                        db,
                        sql: "SELECT s.id, s.extra FROM song s WHERE \(orderedScope) AND \(extraCond) ORDER BY \(orderSQL)",
                        arguments: StatementArguments(extraArgs) ?? StatementArguments()
                    )
                    while let row = try cursor.next() {
                        if Task.isCancelled { break }
                        let blob: Data? = row[1]
                        if Self.matchesAuxRules(auxRules, combinator: .or, extraBlob: blob) {
                            total += 1
                            if matchedIDs.count < boundedLimit { matchedIDs.append(row[0]) }
                        }
                    }
                } else {
                    let sqlOR = "(" + sqlClauses.map(\.sql).joined(separator: " OR ") + ")"
                    let sqlArgs = sqlClauses.flatMap(\.args)
                    let allArgs = StatementArguments(sqlArgs + sqlArgs + extraArgs) ?? StatementArguments()
                    let cursor = try Row.fetchCursor(
                        db,
                        sql: """
                            SELECT s.id, CASE WHEN \(sqlOR) THEN 1 ELSE 0 END AS sqlHit, s.extra
                            FROM song s
                            WHERE \(orderedScope) AND (\(sqlOR) OR \(extraCond))
                            ORDER BY \(orderSQL)
                            """,
                        arguments: allArgs
                    )
                    while let row = try cursor.next() {
                        if Task.isCancelled { break }
                        let sqlHit: Int = row[1]
                        if sqlHit == 1 {
                            total += 1
                            if matchedIDs.count < boundedLimit { matchedIDs.append(row[0]) }
                        } else {
                            let blob: Data? = row[2]
                            if Self.matchesAuxRules(auxRules, combinator: .or, extraBlob: blob) {
                                total += 1
                                if matchedIDs.count < boundedLimit { matchedIDs.append(row[0]) }
                            }
                        }
                    }
                }
            } else {
                // AND 组合:所有 SQL 条件必须同时成立,且叠加 C 层 BLOB 预筛
                let extraGuard: String
                let extraArgs: [DatabaseValueConvertible]
                if let prefilter {
                    extraGuard = " AND s.extra IS NOT NULL AND \(prefilter.sql)"
                    extraArgs = prefilter.args
                } else {
                    extraGuard = ""
                    extraArgs = []
                }
                let sqlAND = sqlClauses.isEmpty
                    ? ""
                    : " AND (" + sqlClauses.map(\.sql).joined(separator: " AND ") + ")"
                let args = StatementArguments(extraArgs + sqlClauses.flatMap(\.args)) ?? StatementArguments()
                let cursor = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT s.id, s.extra FROM song s
                        WHERE \(orderedScope)\(extraGuard)\(sqlAND)
                        ORDER BY \(orderSQL)
                        """,
                    arguments: args
                )
                while let row = try cursor.next() {
                    if Task.isCancelled { break }
                    let blob: Data? = row[1]
                    if Self.matchesAuxRules(auxRules, combinator: .and, extraBlob: blob) {
                        total += 1
                        if matchedIDs.count < boundedLimit { matchedIDs.append(row[0]) }
                    }
                }
            }

            return LibraryFreeformRuleMatch(songIDs: matchedIDs, totalCount: total)
        }
    }

    /// 为正向 `language` / `mood` 规则生成 C 层 `instr(s.extra, marker) > 0` 预筛子句;若含可匹配空标签的否定规则则返回 `nil`。
    private static func auxBlobPrefilter(
        for auxRules: [SmartPlaylistRule],
        combinator: SmartPlaylistCombinator
    ) -> (sql: String, args: [DatabaseValueConvertible])? {
        func markerForPositiveRule(_ rule: SmartPlaylistRule) -> Data? {
            let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, rule.op == .contains || rule.op == .equals else { return nil }
            return rule.field == .language ? extraLanguageKeyMarker : extraMoodKeyMarker
        }

        if combinator == .or {
            var needsLang = false
            var needsMood = false
            for rule in auxRules {
                guard let marker = markerForPositiveRule(rule) else {
                    return nil
                }
                if marker == extraLanguageKeyMarker { needsLang = true } else { needsMood = true }
            }
            var parts: [String] = []
            var args: [DatabaseValueConvertible] = []
            if needsLang { parts.append("instr(s.extra, ?) > 0"); args.append(extraLanguageKeyMarker) }
            if needsMood { parts.append("instr(s.extra, ?) > 0"); args.append(extraMoodKeyMarker) }
            guard !parts.isEmpty else { return nil }
            return ("(" + parts.joined(separator: " OR ") + ")", args)
        } else {
            var needsLang = false
            var needsMood = false
            for rule in auxRules {
                if let marker = markerForPositiveRule(rule) {
                    if marker == extraLanguageKeyMarker { needsLang = true } else { needsMood = true }
                }
            }
            var parts: [String] = []
            var args: [DatabaseValueConvertible] = []
            if needsLang { parts.append("instr(s.extra, ?) > 0"); args.append(extraLanguageKeyMarker) }
            if needsMood { parts.append("instr(s.extra, ?) > 0"); args.append(extraMoodKeyMarker) }
            guard !parts.isEmpty else { return nil }
            return ("(" + parts.joined(separator: " AND ") + ")", args)
        }
    }

    /// 选择具体分类时按标签的完整分项匹配，避免把 Rock 的曲目和 Rockabilly 混在一起。
    public func freeformCategorySongIDs(
        source: HomeFreeformBlockSource, sort: HomeFreeformSortOrder, limit: Int
    ) throws -> [String] {
        try freeformCategoryIDs(source: source, sort: sort, limit: limit, albums: false)
    }

    /// 按歌曲命中顺序取不同专辑。即使同一专辑有数百首歌，也不用先物化那些歌曲。
    public func freeformCategoryAlbums(
        source: HomeFreeformBlockSource, sort: HomeFreeformSortOrder, limit: Int
    ) throws -> [Album] {
        let ids = try freeformCategoryIDs(source: source, sort: sort, limit: limit, albums: true)
        return try albums(visibleIDs: ids)
    }

    private func freeformCategoryIDs(
        source: HomeFreeformBlockSource, sort: HomeFreeformSortOrder, limit: Int, albums: Bool
    ) throws -> [String] {
        guard limit > 0, let order = Self.freeformOrderSQL(for: sort) else { return [] }
        let cap = min(limit, LibraryScale.maxMaterializedRows)
        let predicate: String
        let arguments: StatementArguments
        let tag: (field: HomeFreeformTagField, value: String)?
        switch source {
        case .genre(let id, _, _):
            predicate = """
                s.rowid IN (SELECT g.songRowid FROM songGenre g
                    JOIN genreName n ON n.ref = g.genreRef WHERE n.genreID = ?)
                """
            arguments = [id]
            tag = nil
        case .tagValue(.decade, let value, _):
            guard let year = Int(value), (1900...2100).contains(year), year % 10 == 0 else { return [] }
            predicate = "s.year BETWEEN ? AND ?"
            arguments = [year, min(2100, year + 9)]
            tag = nil
        case .tagValue(let field, let value, _):
            predicate = "s.extra IS NOT NULL AND instr(s.extra, ?) > 0"
            arguments = [field == .language ? Self.extraLanguageKeyMarker : Self.extraMoodKeyMarker]
            tag = (field, value)
        default:
            return []
        }
        return try reader.read { db in
            let scope = "s.kind = 0 AND +s.sourceKey IN (\(Self.enabledSourcesSQL)) AND \(predicate)"
            if tag == nil && !albums {
                return try String.fetchAll(db, sql: """
                    SELECT s.id FROM song s WHERE \(scope) ORDER BY \(order) LIMIT \(cap)
                    """, arguments: arguments)
            }
            let identity = albums ? "a.id" : "s.id"
            let join = albums ? "JOIN album a ON a.key = s.effectiveAlbumRef" : ""
            let metadata = tag == nil ? "" : ", s.extra"
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT \(identity)\(metadata) FROM song s \(join) WHERE \(scope) ORDER BY \(order)
                """, arguments: arguments)
            var ids: [String] = []
            var seenAlbums = Set<String>()
            while ids.count < cap, let row = try cursor.next() {
                try Task.checkCancellation()
                if let tag {
                    guard let metadata = Self.decodeContentMetadata(from: row[1]) else { continue }
                    let values = tag.field == .language
                        ? Self.splitAuxiliaryTagValues(metadata.language ?? "")
                        : MoodTagValues.browseNames(in: metadata.mood)
                    guard values.contains(where: { $0.caseInsensitiveCompare(tag.value) == .orderedSame }) else { continue }
                }
                let id: String = row[0]
                if !albums || seenAlbums.insert(id).inserted { ids.append(id) }
            }
            return ids
        }
    }

    private static func freeformOrderSQL(for sortOrder: HomeFreeformSortOrder) -> String? {
        switch sortOrder {
        case .recentlyAdded:
            return "s.dateAdded DESC, s.rowid DESC"
        case .releaseYear:
            return "s.year IS NULL, s.year DESC, s.dateAdded DESC, s.rowid DESC"
        case .title:
            return "s.titleKey ASC, s.title ASC, s.rowid ASC"
        case .artistName:
            return "s.artistName IS NULL, s.artistName COLLATE \(LibraryCatalogSchema.localizedStandardCollation) ASC, s.rowid ASC"
        case .random:
            return "RANDOM()"
        case .mostPlayed, .recentlyPlayed:
            return nil
        }
    }

    private static func compileFreeformSQLRule(
        _ rule: SmartPlaylistRule
    ) -> (sql: String, args: [DatabaseValueConvertible])? {
        let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch rule.field {
        case .genre:
            return textColumnSQL("s.genre", op: rule.op, rawValue: trimmed)
        case .title:
            return textColumnSQL("s.title", op: rule.op, rawValue: trimmed)
        case .artistName:
            return textColumnSQL("s.artistName", op: rule.op, rawValue: trimmed)
        case .albumTitle:
            return textColumnSQL("s.albumTitle", op: rule.op, rawValue: trimmed)
        case .albumArtist:
            return textColumnSQL("s.albumArtistName", op: rule.op, rawValue: trimmed)
        case .fileFormat:
            return textColumnSQL("s.fileFormat", op: rule.op, rawValue: trimmed)
        case .directory:
            guard !Self.hasNonASCIICase(trimmed), !trimmed.isEmpty else { return nil }
            let needsASCIIFolding = Self.containsASCIILetter(trimmed)
            let target = needsASCIIFolding ? trimmed.lowercased() : trimmed
            let fp = needsASCIIFolding ? "lower(s.filePath)" : "s.filePath"
            let sfp = needsASCIIFolding ? "lower(COALESCE(s.serverFilePath, ''))" : "COALESCE(s.serverFilePath, '')"
            let idir = needsASCIIFolding ? "lower(COALESCE(s.inferenceDirectory, ''))" : "COALESCE(s.inferenceDirectory, '')"
            switch rule.op {
            case .contains:
                return (
                    "(instr(\(fp), ?) > 0 OR instr(\(sfp), ?) > 0 OR instr(\(idir), ?) > 0)",
                    [target, target, target]
                )
            case .notContains:
                return (
                    "(instr(\(fp), ?) = 0 AND instr(\(sfp), ?) = 0 AND instr(\(idir), ?) = 0)",
                    [target, target, target]
                )
            default:
                return nil
            }
        case .sourceID:
            guard !trimmed.isEmpty else { return nil }
            if rule.op == .equals {
                return ("s.sourceKey = (SELECT key FROM source WHERE id = ?)", [trimmed])
            } else if rule.op == .notEquals {
                return ("s.sourceKey != COALESCE((SELECT key FROM source WHERE id = ?), -1)", [trimmed])
            }
            return nil
        case .year:
            return intColumnSQL("s.year", op: rule.op, rawValue: trimmed)
        case .sampleRate:
            return intColumnSQL("s.sampleRate", op: rule.op, rawValue: trimmed)
        case .bitRate:
            return intColumnSQL("s.bitRate", op: rule.op, rawValue: trimmed)
        default:
            return nil
        }
    }

    private static func textColumnSQL(
        _ column: String,
        op: SmartPlaylistOperator,
        rawValue: String
    ) -> (sql: String, args: [DatabaseValueConvertible])? {
        guard !hasNonASCIICase(rawValue) else { return nil }
        let needsASCIIFolding = containsASCIILetter(rawValue)
        let target = needsASCIIFolding ? rawValue.lowercased() : rawValue
        let colExpr = needsASCIIFolding ? "lower(COALESCE(\(column), ''))" : "COALESCE(\(column), '')"
        switch op {
        case .contains:
            guard !target.isEmpty else { return nil }
            return ("instr(\(colExpr), ?) > 0", [target])
        case .notContains:
            guard !target.isEmpty else { return nil }
            return ("instr(\(colExpr), ?) = 0", [target])
        case .equals:
            return ("\(colExpr) = ?", [target])
        case .notEquals:
            return ("\(colExpr) != ?", [target])
        default:
            return nil
        }
    }

    private static func intColumnSQL(
        _ column: String,
        op: SmartPlaylistOperator,
        rawValue: String
    ) -> (sql: String, args: [DatabaseValueConvertible])? {
        switch op {
        case .equals:
            guard let v = Int(rawValue) else { return nil }
            return ("\(column) = ?", [v])
        case .notEquals:
            guard let v = Int(rawValue) else { return nil }
            return ("(\(column) IS NULL OR \(column) != ?)", [v])
        case .greaterThan:
            guard let v = Int(rawValue) else { return nil }
            return ("\(column) > ?", [v])
        case .lessThan:
            guard let v = Int(rawValue) else { return nil }
            return ("\(column) < ?", [v])
        case .between:
            let parts = rawValue.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let lo = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let hi = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
            return ("\(column) BETWEEN ? AND ?", [min(lo, hi), max(lo, hi)])
        default:
            return nil
        }
    }

    private static func containsASCIILetter(_ text: String) -> Bool {
        text.utf8.contains { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) }
    }

    private static func hasNonASCIICase(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where !scalar.isASCII {
            let s = String(scalar)
            if s.lowercased() != s.uppercased() { return true }
        }
        return false
    }

    private static func decodeContentMetadata(from blob: Data) -> SongContentMetadata? {
        guard !blob.isEmpty else { return nil }
        var reader = ExtraReader(blob)
        var rare = LibraryCatalogSongCodec.RareFields()
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        guard (try? LibraryCatalogSongCodec.decodeRareFields(
            &reader, into: &rare, strings: &strings, doubles: &doubles
        )) != nil else { return nil }
        return rare.contentMetadata
    }

    private static func matchesAuxRules(
        _ rules: [SmartPlaylistRule],
        combinator: SmartPlaylistCombinator,
        extraBlob: Data?
    ) -> Bool {
        let meta = extraBlob.flatMap(decodeContentMetadata(from:))
        func eval(_ rule: SmartPlaylistRule) -> Bool {
            let values = rule.field == .language ? [meta?.language ?? ""] : MoodTagValues.browseNames(in: meta?.mood)
            let target = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            switch rule.op {
            case .contains, .notContains:
                let found = !target.isEmpty && values.contains { $0.localizedCaseInsensitiveContains(target) }
                return rule.op == .contains ? found : !found
            case .equals, .notEquals:
                let found = values.isEmpty ? target.isEmpty : values.contains { $0.caseInsensitiveCompare(target) == .orderedSame }
                return rule.op == .equals ? found : !found
            default:
                return false
            }
        }
        return combinator == .and ? rules.allSatisfy(eval) : rules.contains(where: eval)
    }

    private static func splitAuxiliaryTagValues(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == ";" || $0 == "；" || $0 == "," || $0 == "，" || $0 == "、" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
