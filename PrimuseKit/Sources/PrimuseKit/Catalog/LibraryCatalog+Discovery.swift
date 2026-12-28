import Foundation
import GRDB

/// 首页推荐、最近加入歌曲和专辑共用的字段。只对最终入选的条目解码整首歌。
public struct LibraryHighlightFields: Sendable, Equatable {
    public let id: String
    public let albumID: String?
    public let coverArtFileName: String?
    public let trackNumber: Int?
    public let dateAdded: Date
    public let albumDateAdded: Date
    public let isExternal: Bool
}

extension LibraryCatalogWalk.Leg {
    public static func highlights(
        _ scope: LibrarySongScope, visit: @escaping (LibraryHighlightFields) -> Void
    ) -> Self {
        Self { catalog, after, limit in
            let batch = try catalog.highlightBatch(scope, after: after, limit: limit)
            for fields in batch.fields { visit(fields) }
            return (batch.fields.count, batch.lastRowid)
        }
    }
}

extension LibraryCatalog {
    fileprivate func highlightBatch(
        _ scope: LibrarySongScope, after: Int32, limit: Int
    ) throws -> (fields: [LibraryHighlightFields], lastRowid: Int32) {
        try reader.read { db in
            let (filter, arguments) = try scope.whereClauseForRowidOrder(in: db)
            let rows = try Row.fetchCursor(db, sql: """
                SELECT s.rowid, s.id, s.albumID, s.coverArtFileName, s.trackNumber,
                       s.dateAdded, s.serverDateAdded, s.extra
                FROM song s JOIN source ON source.key = s.sourceKey
                WHERE \(filter) AND s.rowid > ? ORDER BY s.rowid LIMIT ?
                """, arguments: arguments + [Int64(after), limit])
            typealias Column = LibraryCatalogSongCodec.Column
            var strings: [Int: String] = [:]
            var doubles: [Int: UInt64] = [:]
            var fields: [LibraryHighlightFields] = []
            fields.reserveCapacity(limit)
            var last = after
            try rows.forEachReleasingTemporaries { row in
                last = try Self.rowid32(row[0])
                strings.removeAll(keepingCapacity: true)
                doubles.removeAll(keepingCapacity: true)
                var albumDate: Date?
                var external = false
                try row.withUnsafeData(atIndex: 7) { buffer in
                    guard let buffer else { return }
                    var reader = ExtraReader(Data(buffer))
                    (albumDate, external) = try LibraryCatalogSongCodec.decodeOverrides(
                        &reader, strings: &strings, doubles: &doubles
                    )
                }
                func date(_ index: Int, _ column: Int) -> Date? {
                    let seconds = doubles[column].map(Double.init(bitPattern:)) ?? (row[index] as Double?)
                    return SongFiniteNumbers.number(seconds).map(Date.init(timeIntervalSinceReferenceDate:))
                }
                let added = date(5, Column.dateAdded) ?? Date(timeIntervalSinceReferenceDate: 0)
                guard let id = strings[Column.id] ?? (row[1] as String?) else { throw LibraryCatalogError.corruptRow }
                fields.append(LibraryHighlightFields(
                    id: id, albumID: strings[Column.albumID] ?? (row[2] as String?),
                    coverArtFileName: strings[Column.coverArtFileName] ?? (row[3] as String?),
                    trackNumber: row[4], dateAdded: added,
                    albumDateAdded: albumDate ?? date(6, Column.serverDateAdded) ?? added, isExternal: external
                ))
                return true
            }
            return (fields, last)
        }
    }

    /// 推荐引擎的特征表(`DiscoveryFeatureTable`)的各列,在目录的一个版本里(`readingOneVersion`)按库内顺序把
    /// 可见音乐(`.visibleMusic`,就是内存里 `musicSongs` 的那一组、那个先后)一首首喂进去。与装着歌曲模型时按
    /// `musicSongs` 建的是同一张表:同一个 `append`、同样的歌、同样的先后。只读表要的那几列(R2,
    /// `forEachDiscoveryFields`),不解整首歌;内存里只有当前这一首和建出来的各列(每首几十字节)。
    /// 返回各列与读到的那个版本的表键;`isCancelled` 返回 true 时 nil。
    public func discoveryFeatureColumns(
        isCancelled: () -> Bool = { false }
    ) throws -> (columns: DiscoveryFeatureColumns, key: LibraryCatalogDiscoveryKey)? {
        let stamp = fileStamp()
        return try readingOneVersion { read -> (columns: DiscoveryFeatureColumns, key: LibraryCatalogDiscoveryKey)? in
            let key = try Self.discoveryKey(fileStamp: stamp, in: read.db)
            return try read.discoveryFeatureColumns(isCancelled: isCancelled).map { (columns: $0, key: key) }
        }.value
    }

    /// 头几个有可见音乐的流派 id,顺序同 `genres().prefix(limit).map(\.id)`。
    /// 资料库入口卡片只要前 3 个流派挑代表封面,按 `genreName` 逐个探存在性并在凑够 `limit` 个后即停,
    /// 不再对几十万首歌曲做整表分组与去重专辑计数。
    public func firstGenreIDs(limit: Int) throws -> [String] {
        guard limit > 0 else { return [] }
        return try reader.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT gid FROM (
                        SELECT DISTINCT genreID AS gid FROM genreName
                        ORDER BY genreID COLLATE \(DatabaseCollation.unicodeCompare.name)
                    )
                    WHERE EXISTS (
                        SELECT 1 FROM genreName n2
                        JOIN songGenre g ON g.genreRef = n2.ref
                        JOIN song s ON s.rowid = g.songRowid
                        WHERE n2.genreID = gid
                          AND +s.kind = 0 AND +s.sourceKey IN (\(Self.enabledSourcesSQL))
                    )
                    LIMIT ?
                    """,
                arguments: [limit]
            )
        }
    }
}

extension LibraryCatalogVersionRead {
    /// 同 `LibraryCatalog.discoveryFeatureColumns`,在调用方的读事务(目录的这个版本)里建;`isCancelled` 返回 true 时 nil。
    public func discoveryFeatureColumns(isCancelled: () -> Bool = { false }) throws -> DiscoveryFeatureColumns? {
        var columns = DiscoveryFeatureColumns()
        // 先数一下(走 (kind, …, sourceKey) 的覆盖索引,不读行):定长的各列一次分配到位,不在逐首追加时成倍扩容 ——
        // 50 万首时成倍扩容的余量与搬移占了建表峰值里的几十 MB(R2 `r2s2`)。
        let (whereSQL, arguments) = try LibrarySongScope.visibleMusic.whereClause(in: db)
        columns.reserveCapacity(try Int.fetchOne(db, sql: "SELECT count(*) FROM song s WHERE \(whereSQL)", arguments: arguments) ?? 0)
        var cancelled = false
        try forEachDiscoveryFields(.visibleMusic) { fields in
            if columns.count.isMultiple(of: 512), isCancelled() {
                cancelled = true
                return false
            }
            columns.append(fields)
            return true
        }
        guard !cancelled else { return nil }
        columns.finish()
        return columns
    }

    /// 一个范围的歌按库内顺序逐首给出特征表读的那几项(`DiscoveryFeatureFields`),一条语句流式读,只读这十几列。
    /// 与整首解码(`LibraryCatalogSongCodec.decode`)给的值逐项相同:列里存不下原值的(字符串含 NUL 存成 U+FFFD、
    /// 浮点数 NaN / -0.0 存成 0)原值在 `extra` 里 —— 只有这几列里出现 U+FFFD 或时长、加入时间是 0 的行才把
    /// `extra` 读出来,只取原值,别的标签跳过不解。`body` 返回 false 停下。
    func forEachDiscoveryFields(_ scope: LibrarySongScope, _ body: (DiscoveryFeatureFields) throws -> Bool) throws {
        let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
        var sourceIDs: [Int64: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT key, id FROM source") { sourceIDs[row[0]] = row[1] }
        typealias Column = LibraryCatalogSongCodec.Column
        let overrideColumns = ["title", "filePath", "coverArtFileName", "albumID", "albumTitle", "artistID", "artistName", "genre"]
        let mayHoldOverride = (["s.duration IS NULL", "s.duration = 0", "s.dateAdded IS NULL", "s.dateAdded = 0"]
            + overrideColumns.map { "instr(s.\($0), char(65533)) > 0" }).joined(separator: " OR ")
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT s.id, s.title, s.dateAdded, s.duration, s.filePath, s.coverArtFileName, s.albumID, s.albumTitle,
                       s.artistID, s.artistName, s.genre, s.sourceKey, s.year,
                       CASE WHEN s.extra IS NOT NULL AND (\(mayHoldOverride)) THEN s.extra END
                FROM song s WHERE \(whereSQL) ORDER BY s.rowid
                """,
            arguments: arguments
        )
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        try rows.forEachReleasingTemporaries { row in
            // 与整首解码的 JOIN 一样:源表里没有的源键不算这一行。
            guard let sourceID = sourceIDs[row[11]] else { return true }
            strings.removeAll(keepingCapacity: true)
            doubles.removeAll(keepingCapacity: true)
            if let blob = row.dataNoCopy(atIndex: 13) {
                var reader = ExtraReader(blob)
                try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
            }
            func text(_ index: Int, _ column: Int) -> String? { strings[column] ?? (row[index] as String?) }
            func real(_ index: Int, _ column: Int) -> Double? {
                if let bits = doubles[column] { return Double(bitPattern: bits) }
                return row[index] as Double?
            }
            guard let id = text(0, Column.id), let title = text(1, Column.title),
                  let filePath = text(4, Column.filePath) else { throw LibraryCatalogError.corruptRow }
            // 与整首解码一样经 `Song` 的规整(C3):非有限的时长记 0、加入时间记参考日期(旧版本写下的行里还有)。
            let fields = DiscoveryFeatureFields(
                id: id, title: title,
                dateAdded: SongFiniteNumbers.dateAdded(Date(timeIntervalSinceReferenceDate: real(2, Column.dateAdded) ?? 0)),
                duration: SongFiniteNumbers.duration(real(3, Column.duration) ?? 0), filePath: filePath, sourceID: sourceID,
                coverArtFileName: text(5, Column.coverArtFileName), albumID: text(6, Column.albumID),
                albumTitle: text(7, Column.albumTitle), artistID: text(8, Column.artistID),
                artistName: text(9, Column.artistName), genre: text(10, Column.genre), year: row[12] as Int?
            )
            return try body(fields)
        }
    }

    /// 一个范围的歌按库内顺序逐首给出 (id, 标题, 艺人, 能不能播):Last.fm 的结果对回曲库时扫的那一遍(R2)。只读这几列;
    /// 标题、艺人列里有 U+FFFD 的行从 `extra` 取原值(同上)。能不能播与 `Song.isPlayable` 同一个式子,时长同样先经
    /// `Song` 的规整(无穷记 0);时长存不下的 NaN、-0.0 与存下的 0 都不大于 0,路径空不空也不因 NUL 换字而变,
    /// 所以这两列不必取原值。
    public func forEachSongTitleAndArtist(
        _ scope: LibrarySongScope,
        _ body: (_ id: String, _ title: String, _ artistName: String?, _ isPlayable: Bool) throws -> Bool
    ) throws {
        let (whereSQL, arguments) = try scope.whereClauseForRowidOrder(in: db)
        typealias Column = LibraryCatalogSongCodec.Column
        let rows = try Row.fetchCursor(
            db,
            sql: """
                SELECT s.id, s.title, s.artistName, s.duration, s.filePath,
                       CASE WHEN s.extra IS NOT NULL AND (instr(s.title, char(65533)) > 0
                                OR instr(s.artistName, char(65533)) > 0) THEN s.extra END
                FROM song s JOIN source ON source.key = s.sourceKey WHERE \(whereSQL) ORDER BY s.rowid
                """,
            arguments: arguments
        )
        var strings: [Int: String] = [:]
        var doubles: [Int: UInt64] = [:]
        try rows.forEachReleasingTemporaries { row in
            strings.removeAll(keepingCapacity: true)
            if let blob = row.dataNoCopy(atIndex: 5) {
                var reader = ExtraReader(blob)
                try LibraryCatalogSongCodec.decodeOverrides(&reader, strings: &strings, doubles: &doubles)
            }
            guard let id = strings[Column.id] ?? (row[0] as String?),
                  let title = strings[Column.title] ?? (row[1] as String?),
                  let filePath = row[4] as String? else { throw LibraryCatalogError.corruptRow }
            let duration = SongFiniteNumbers.duration((row[3] as Double?) ?? 0)
            return try body(id, title, strings[Column.artistName] ?? (row[2] as String?), duration > 0 || !filePath.isEmpty)
        }
    }
}

extension LibraryCatalogSongCodec {
    /// `decodeRareFields` 里只取列原值的那一部分:各标签同样读过去,只有字符串原值、浮点数原始位记下来,别的
    /// (JSON、拼音、回放增益……)只跳过,不解。标签不认得时同样报行损坏。
    @discardableResult
    static func decodeOverrides(
        _ reader: inout ExtraReader, strings: inout [Int: String], doubles: inout [Int: UInt64]
    ) throws -> (albumDate: Date?, isExternal: Bool) {
        var albumDate: Date?
        var external = false
        guard try reader.byte() == ExtraWriter.version else { throw LibraryCatalogError.corruptRow }
        while !reader.isAtEnd {
            let tag = try reader.byte()
            switch tag {
            case Tag.stringOverride..<(Tag.stringOverride + 0x20):
                strings[Int(tag - Tag.stringOverride)] = try reader.string()
            case Tag.doubleOverride..<(Tag.doubleOverride + 0x20):
                doubles[Int(tag - Tag.doubleOverride)] = try reader.bits()
            case Tag.sourceArtistNames, Tag.sourceAlbumArtistNames, Tag.audioVariants:
                let count = try reader.varint()
                var skipped: UInt64 = 0
                while skipped < count {
                    try reader.skip(Int(clamping: try reader.varint()))
                    skipped += 1
                }
            case Tag.mvPath, Tag.cueSheetPath, Tag.titlePinyin, Tag.artistPinyin, Tag.albumPinyin, Tag.serverLibraryID,
                 Tag.isoAudioTrack, Tag.contentMetadata, Tag.serverCatalogAlbum:
                try reader.skip(Int(clamping: try reader.varint()))
            case Tag.serverAlbumDateAdded:
                albumDate = SongFiniteNumbers.date(Date(timeIntervalSinceReferenceDate: Double(bitPattern: try reader.bits())))
            case Tag.isExternal:
                external = try reader.int() != 0
            case Tag.cueStartTime, Tag.cueEndTime, Tag.userMetadataEditedAt,
                 Tag.replayGainTrackGain, Tag.replayGainTrackPeak, Tag.replayGainAlbumGain, Tag.replayGainAlbumPeak:
                try reader.skip(8)
            case Tag.sacdTrackNumber:
                _ = try reader.varint()
            default:
                throw LibraryCatalogError.corruptRow
            }
        }
        return (albumDate, external)
    }

    /// 只从 `extra` 里取 `contentMetadata.embeddedChapterCount`,跳过其余所有字段与 JSON,零字典/字符串分配。
    static func decodeEmbeddedChapterCount(_ reader: inout ExtraReader) throws -> Int? {
        guard try reader.byte() == ExtraWriter.version else { throw LibraryCatalogError.corruptRow }
        var embeddedCount: Int?
        while !reader.isAtEnd {
            let tag = try reader.byte()
            switch tag {
            case Tag.contentMetadata:
                let length = Int(clamping: try reader.varint())
                let endOffset = reader.currentOffset + length
                guard length > 0, endOffset >= reader.currentOffset else { throw LibraryCatalogError.corruptRow }
                let presence = try reader.byte()
                if presence & 16 != 0 {
                    if presence & 1 != 0 { try reader.skip(Int(clamping: try reader.varint())) }
                    if presence & 2 != 0 { try reader.skip(Int(clamping: try reader.varint())) }
                    if presence & 4 != 0 { _ = try reader.varint() }
                    embeddedCount = Int(unzigzag(try reader.varint()))
                }
                try reader.skipTo(endOffset)
            case Tag.stringOverride..<(Tag.stringOverride + 0x20),
                 Tag.mvPath, Tag.cueSheetPath, Tag.titlePinyin, Tag.artistPinyin, Tag.albumPinyin,
                 Tag.serverLibraryID, Tag.isoAudioTrack, Tag.serverCatalogAlbum:
                try reader.skip(Int(clamping: try reader.varint()))
            case Tag.doubleOverride..<(Tag.doubleOverride + 0x20),
                 Tag.cueStartTime, Tag.cueEndTime, Tag.userMetadataEditedAt, Tag.serverAlbumDateAdded,
                 Tag.replayGainTrackGain, Tag.replayGainTrackPeak, Tag.replayGainAlbumGain, Tag.replayGainAlbumPeak:
                try reader.skip(8)
            case Tag.sourceArtistNames, Tag.sourceAlbumArtistNames, Tag.audioVariants:
                let count = try reader.varint()
                var skipped: UInt64 = 0
                while skipped < count {
                    try reader.skip(Int(clamping: try reader.varint()))
                    skipped += 1
                }
            case Tag.sacdTrackNumber, Tag.isExternal:
                _ = try reader.varint()
            default:
                throw LibraryCatalogError.corruptRow
            }
        }
        return embeddedCount
    }
}
