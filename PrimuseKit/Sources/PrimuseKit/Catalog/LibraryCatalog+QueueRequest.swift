import Foundation
import GRDB

/// 按 id 给的播放请求(`play(queueIDs:)`:歌曲页、文件夹、搜索结果、快捷操作……)在歌曲模型不在内存里时要问目录的
/// 那几件事(P1)。与装着模型时问 `VisibleSongLookup` 的答案逐项相同:
/// - 哪些 id 不排进队列:不在可见曲库(已启用的源)里,或者要能放而放不了;
/// - 加权随机(#332)时每首的权重:与 `WeightedShufflePolicy.weight(of:preference:counts:)` 对整首歌算的相同;
/// - 服务器记下播放次数的可见歌(累计歌手次数用)。
///
/// 只读 id、标志位和权重要的那三列,不解整首歌;字符串列里存不下原值的(含 NUL,列里是 U+FFFD)从 `extra` 取原值,
/// 同 `forEachDiscoveryFields`。请求可以是整个曲库(几十万个 id):按段问(每段一条按 id 的 `IN`),
/// 内存里只有这一段和答案。
public struct LibraryQueueRequestAnswers: Sendable, Equatable {
    /// 不排进队列的 id。请求一般就是可见曲库里的一张列表,这里通常没有几个。
    public var excludedIDs: Set<String> = []
    /// 加权随机时权重与默认权重(`WeightedShufflePolicy.weight(of: nil, …)`)不同的歌;没要权重时为空。
    public var weights: [String: Double] = [:]

    public init(excludedIDs: Set<String> = [], weights: [String: Double] = [:]) {
        self.excludedIDs = excludedIDs
        self.weights = weights
    }
}

/// 加权随机要的输入:偏好、那一刻的播放次数与隐式质量信号。
public struct LibraryQueueRequestWeighting: Sendable {
    public var preference: ShufflePreference
    public var counts: ShufflePlayCounts
    public var smartSignals: SmartShuffleSignals

    public init(
        preference: ShufflePreference,
        counts: ShufflePlayCounts,
        smartSignals: SmartShuffleSignals = .empty
    ) {
        self.preference = preference
        self.counts = counts
        self.smartSignals = smartSignals
    }

    /// 找不到的歌、没播放过的歌的权重。
    public var defaultWeight: Double {
        WeightedShufflePolicy.weight(of: nil, preference: preference, counts: counts)
    }
}

extension LibraryCatalogVersionRead {
    /// 一张请求里不排进队列的 id,要权重时顺带给出权重(见 `LibraryQueueRequestAnswers`)。`isCancelled` 每段问一次,
    /// 返回 true 时 nil。
    public func queueRequestAnswers(
        _ ids: [String],
        playableOnly: Bool,
        weighting: LibraryQueueRequestWeighting?,
        isCancelled: () -> Bool = { false }
    ) throws -> LibraryQueueRequestAnswers? {
        var answers = LibraryQueueRequestAnswers()
        guard !ids.isEmpty else { return answers }
        typealias Column = LibraryCatalogSongCodec.Column
        let (scopeSQL, scopeArguments) = try LibrarySongScope.visible.whereClause(in: db, filterOnly: true)
        let needsSmart = weighting?.smartSignals.hasAnySignals == true
        let weightColumns: String
        if weighting == nil {
            weightColumns = ""
        } else if needsSmart {
            weightColumns = """
                , s.artistName, s.artistID, s.serverPlayCount, s.albumID,
                CASE WHEN s.extra IS NOT NULL AND (instr(s.artistName, char(65533)) > 0
                         OR instr(s.artistID, char(65533)) > 0
                         OR instr(s.albumID, char(65533)) > 0) THEN s.extra END
                """
        } else {
            weightColumns = """
                , s.artistName, s.artistID, s.serverPlayCount,
                CASE WHEN s.extra IS NOT NULL AND (instr(s.artistName, char(65533)) > 0
                         OR instr(s.artistID, char(65533)) > 0) THEN s.extra END
                """
        }
        let extraIndex = needsSmart ? 6 : 5
        func sql(_ count: Int) -> String {
            // 与整首解码一样 JOIN 源表:源表里没有的源键不算这一行。
            """
            SELECT s.id, s.flags\(weightColumns) FROM song s JOIN source ON source.key = s.sourceKey
            WHERE s.id IN (\(LibraryCatalog.placeholders(count))) AND \(scopeSQL)
            """
        }
        let full = try db.makeStatement(sql: sql(Self.queueRequestChunk))
        var resolver = ShuffleArtistKeyResolver()
        let fallback = weighting?.defaultWeight
        var admitted = Set<String>()
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        var start = 0
        while start < ids.count {
            if isCancelled() { return nil }
            let end = min(ids.count, start + Self.queueRequestChunk)
            let chunk = ids[start..<end]
            var arguments = StatementArguments(Array(chunk))
            arguments += scopeArguments
            let statement = chunk.count == Self.queueRequestChunk ? full : try db.makeStatement(sql: sql(chunk.count))
            let rows = try Row.fetchCursor(statement, arguments: arguments)
            admitted.removeAll(keepingCapacity: true)
            while let row = try rows.next() {
                let id: String = row[0]
                let flags: Int = row[1]
                if playableOnly, flags & LibraryCatalogSongFlags.playable == 0 { continue }
                admitted.insert(id)
                guard let weighting, let fallback, answers.weights[id] == nil else { continue }
                strings.removeAll(keepingCapacity: true)
                if let blob = row.dataNoCopy(atIndex: extraIndex) {
                    var reader = ExtraReader(blob)
                    try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
                }
                let candidate = ShuffleCandidate(
                    songID: id,
                    artistKey: resolver.artistKey(
                        artistName: strings[Column.artistName] ?? (row[2] as String?),
                        artistID: strings[Column.artistID] ?? (row[3] as String?)
                    ),
                    serverPlayCount: row[4] as Int?
                )
                let baseWeight = WeightedShufflePolicy.weight(
                    of: candidate, preference: weighting.preference, counts: weighting.counts
                )
                let weight: Double
                if needsSmart {
                    let albumID = strings[Column.albumID] ?? (row[5] as String?)
                    let factor = weighting.smartSignals.multiplier(
                        songID: id,
                        artistKey: candidate.artistKey,
                        albumID: albumID,
                        preference: weighting.preference
                    )
                    weight = baseWeight * factor
                } else {
                    weight = baseWeight
                }
                if weight != fallback { answers.weights[id] = weight }
            }
            for id in chunk where !admitted.contains(id) {
                answers.excludedIDs.insert(id)
            }
            start = end
        }
        return answers
    }

    /// 按 id 批量读取歌手标识字段, 供后台计算近 12 小时艺人冷却(不物化整首 `Song`)。
    public func shuffleArtistMetadata(
        forIDs ids: [String]
    ) throws -> [String: (artistName: String?, artistID: String?, serverPlayCount: Int)] {
        guard !ids.isEmpty else { return [:] }
        typealias Column = LibraryCatalogSongCodec.Column
        let (scopeSQL, scopeArguments) = try LibrarySongScope.visible.whereClause(in: db, filterOnly: true)
        let admitted = Array(Set(ids).prefix(LibraryScale.maxMaterializedRows))
        var result: [String: (artistName: String?, artistID: String?, serverPlayCount: Int)] = [:]
        result.reserveCapacity(admitted.count)
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        for chunk in LibraryCatalog.chunks(of: admitted, size: Self.queueRequestChunk) {
            let sql = """
                SELECT s.id, s.artistName, s.artistID, s.serverPlayCount,
                    CASE WHEN s.extra IS NOT NULL AND (instr(s.artistName, char(65533)) > 0
                             OR instr(s.artistID, char(65533)) > 0) THEN s.extra END
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE s.id IN (\(LibraryCatalog.placeholders(chunk.count))) AND \(scopeSQL)
                """
            var arguments = StatementArguments(Array(chunk))
            arguments += scopeArguments
            let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
            while let row = try rows.next() {
                let id: String = row[0]
                strings.removeAll(keepingCapacity: true)
                if let blob = row.dataNoCopy(atIndex: 4) {
                    var reader = ExtraReader(blob)
                    try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
                }
                let artistName = strings[Column.artistName] ?? (row[1] as String?)
                let artistID = strings[Column.artistID] ?? (row[2] as String?)
                result[id] = (artistName, artistID, max(0, (row[3] as Int?) ?? 0))
            }
        }
        return result
    }

    /// 曲目数超过阈值的专辑(大型 OST、精选集、套装), 给随机抽歌做专辑规模衰减。
    public func oversizedAlbumTrackCounts(
        threshold: Int = SmartShuffleSignals.oversizedAlbumThreshold
    ) throws -> [String: Int] {
        let rows = try Row.fetchCursor(
            db,
            sql: "SELECT id, songCount FROM album WHERE songCount > ?",
            arguments: [threshold]
        )
        var counts: [String: Int] = [:]
        while let row = try rows.next() {
            let id: String = row[0]
            let songCount: Int = row[1]
            if !id.isEmpty, songCount > threshold {
                counts[id] = songCount
            }
        }
        return counts
    }

    /// 可见曲库里服务器记下了播放次数(大于 0)的歌,按库内顺序,给加权随机累计歌手的次数
    /// (装着模型时是对 `visibleSongs` 逐首看 `serverPlayCount`)。只读四列。
    public func serverCountedShuffleCandidates() throws -> [ShuffleCandidate] {
        typealias Column = LibraryCatalogSongCodec.Column
        let (scopeSQL, arguments) = try LibrarySongScope.visible.whereClause(in: db)
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT s.id, s.artistName, s.artistID, s.serverPlayCount,
                       CASE WHEN s.extra IS NOT NULL AND (instr(s.id, char(65533)) > 0
                                OR instr(s.artistName, char(65533)) > 0
                                OR instr(s.artistID, char(65533)) > 0) THEN s.extra END
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE s.serverPlayCount > 0 AND \(scopeSQL) ORDER BY +s.rowid
                """,
            arguments: arguments
        )
        var resolver = ShuffleArtistKeyResolver()
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        var result: [ShuffleCandidate] = []
        while let row = try rows.next() {
            strings.removeAll(keepingCapacity: true)
            if let blob = row.dataNoCopy(atIndex: 4) {
                var reader = ExtraReader(blob)
                try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
            }
            guard let id = strings[Column.id] ?? (row[0] as String?) else { throw LibraryCatalogError.corruptRow }
            result.append(ShuffleCandidate(
                songID: id,
                artistKey: resolver.artistKey(
                    artistName: strings[Column.artistName] ?? (row[1] as String?),
                    artistID: strings[Column.artistID] ?? (row[2] as String?)
                ),
                serverPlayCount: row[3] as Int?
            ))
        }
        return result
    }

    /// 按 id 取可见曲库里的整首歌(装进播放器的那一窗,至多 `QueueWindowPolicy.windowLimit` 首)。
    /// 不在的不在结果里。一次最多 `LibraryScale.maxMaterializedRows` 个。
    public func queueWindowSongs(
        ids: [String],
        playableOnly: Bool = false,
        file: StaticString = #fileID,
        line: UInt = #line
    ) throws -> [String: Song] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count, file: file, line: line)
        let requested = Array(ids.prefix(admitted))
        guard !requested.isEmpty else { return [:] }
        return try LibraryCatalog.songsByID(
            requested, scope: LibrarySongScope(includesDisabledSources: false, playableOnly: playableOnly), in: db
        )
    }

    /// 每段问的 id 数(同 `LibraryCatalog.chunks` 的默认段长:老版本 SQLite 一条语句至多 999 个参数)。
    static let queueRequestChunk = 900
}

/// Bounded queue window computed from `LibraryRowList` around a chosen visible music song.
public struct LibraryCatalogQueueAroundWindow: Sendable, Equatable {
    // crash-pattern: allow song-id-collection-property bounded by QueueWindowPolicy.windowLimit (1,000)
    public let songIDs: [String]
    public let selectedIndex: Int

    public init(songIDs: [String], selectedIndex: Int) {
        self.songIDs = songIDs
        self.selectedIndex = selectedIndex
    }
}

extension LibraryCatalog {
    /// Builds a bounded visible-music queue window (at most `limit`, clamped to `QueueWindowPolicy.windowLimit`)
    /// around `songID` using compact `Int32` rowids instead of materializing a whole-library `[String]` array.
    public func boundedQueueWindowAround(
        songID: String,
        shuffled: Bool,
        limit: Int = QueueWindowPolicy.windowLimit
    ) throws -> LibraryCatalogQueueAroundWindow? {
        let cap = max(1, min(limit, QueueWindowPolicy.windowLimit))
        guard let targetRowid = try songRowid(id: songID) else { return nil }
        var rowids = try rowList(.visibleMusic).rowids
        guard let selectedPos = rowids.firstIndex(of: targetRowid) else { return nil }
        if !shuffled {
            let range: Range<Int>
            if rowids.count > cap {
                let lead = min(QueueWindowPolicy.leadingHistory, max(0, cap - 1))
                let lower = max(0, min(selectedPos - lead, rowids.count - cap))
                range = lower..<(lower + cap)
            } else {
                range = 0..<rowids.count
            }
            let slice = Array(rowids[range])
            let resolved = try songIDs(atRowids: slice).compactMap { $0 }
            guard let resolvedIndex = resolved.firstIndex(of: songID) else { return nil }
            return LibraryCatalogQueueAroundWindow(songIDs: resolved, selectedIndex: resolvedIndex)
        }
        // Partial Fisher-Yates shuffle on compact Int32 rowids: place targetRowid at index 0,
        // then sample at most `cap - 1` distinct remaining rowids in O(cap) swaps.
        rowids.swapAt(0, selectedPos)
        let sampleCount = min(rowids.count, cap)
        if sampleCount > 1 {
            var rng = SystemRandomNumberGenerator()
            for index in 1..<sampleCount {
                let pick = Int.random(in: index..<rowids.count, using: &rng)
                if pick != index { rowids.swapAt(index, pick) }
            }
        }
        let sampled = Array(rowids[0..<sampleCount])
        var resolved = try songIDs(atRowids: sampled).compactMap { $0 }
        guard let targetIdx = resolved.firstIndex(of: songID) else { return nil }
        if targetIdx != 0 {
            resolved.remove(at: targetIdx)
            resolved.insert(songID, at: 0)
        }
        return LibraryCatalogQueueAroundWindow(songIDs: resolved, selectedIndex: 0)
    }
}
