import Foundation
import GRDB

// MARK: - 分组输入变了的整行替换在歌曲模型不在内存里时要读的(S7b)

/// 一行的专辑艺人推断只与同一个去空白专辑标题的行有关(有文件夹的源按源、目录、标题,没有文件夹的按源、标题,打开合并
/// 开关时跨源按标题),目录权威按整个源算。歌曲模型不在内存里时,标题、专辑、艺人这些分组输入变了的整行替换从这里读它
/// 要的那几行:交来的 id 的行、这几个标题的全部行(跨源,库内顺序)、这些行的源有没有目录权威、改名判断要的「以某位艺人
/// 为第一署名的歌数」—— 调用方把它们放在 `readingOneVersion` 的同一个读事务里读,别处中途提交的写看不见。
public struct LibraryCatalogRegroupRow: Sendable {
    public let rowid: Int64
    public let song: Song
    /// 推断用的目录,与分组维护同一个表示(有父文件夹表的源是父文件夹,其余是文件夹键);源里认不出目录时为 nil。
    /// 只在同一个源里比相等,换了表示不影响推断。
    public let directory: String?

    /// 同一行换上新值(位置与目录不变):整行替换落地之前算推断与纠正用。
    public init(rowid: Int64, song: Song, directory: String?) {
        self.rowid = rowid
        self.song = song
        self.directory = directory
    }
}

/// 一行在目录里的位置(不解整首歌):行号、源、路径、第一署名、推断用的目录。路上的写要核对「目录里这一行还在同一个
/// 源、同一个路径」时用 —— 只读几列,几百条路上的写也不用逐行解码。
public struct LibraryCatalogRegroupPosition: Sendable {
    public let rowid: Int64
    public let sourceID: String
    /// 列里存的路径文本(含 NUL 的路径列里换成了 U+FFFD,与原文对不上时只会被当成「换了文件」,宁可不答)。
    public let filePath: String
    public let artistID: String?
    public let directory: String?
}

extension LibraryCatalogVersionRead {
    /// 这些 id 的行(含停用源),id → 行;这个版本里没有的不在结果里。一次最多 `LibraryScale.maxMaterializedRows` 个。
    public func regroupRows(
        ids: [String], file: StaticString = #fileID, line: UInt = #line
    ) throws -> [String: LibraryCatalogRegroupRow] {
        let admitted = LibraryScaleGuard.admitMaterialization(count: ids.count, file: file, line: line)
        var rows: [String: LibraryCatalogRegroupRow] = [:]
        for chunk in LibraryCatalog.chunks(of: Array(Set(ids.prefix(admitted)))) {
            for row in try fetchRegroupRows(where: "song.id IN (\(LibraryCatalog.placeholders(chunk.count)))",
                                            arguments: StatementArguments(Array(chunk))) {
                rows[row.song.id] = row
            }
        }
        return rows
    }

    /// 这些 id 的位置(含停用源),id → 位置;这个版本里没有的不在结果里。只读几列,不解码整首歌,结果以输入为界。
    public func regroupPositions(ids: some Collection<String>) throws -> [String: LibraryCatalogRegroupPosition] {
        var positions: [String: LibraryCatalogRegroupPosition] = [:]
        for chunk in LibraryCatalog.chunks(of: Array(Set(ids))) {
            let cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT song.id, song.rowid, source.id, song.filePath, song.artistID, song.folderKey, song.inferenceDirectory,
                           source.usesFolderParents
                    FROM song JOIN source ON source.key = song.sourceKey
                    WHERE song.id IN (\(LibraryCatalog.placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(Array(chunk))
            )
            while let row = try cursor.next() {
                let id: String = row[0]
                let filePath: String = row[3]
                let inferenceDirectory: String? = row[6]
                let usesFolderParents: Int = row[7]
                positions[id] = LibraryCatalogRegroupPosition(
                    rowid: row[1], sourceID: row[2], filePath: filePath, artistID: row[4],
                    directory: usesFolderParents != 0 ? inferenceDirectory : AlbumArtistInferencePolicy.directory(ofPath: filePath)
                )
            }
        }
        return positions
    }

    /// 去空白专辑标题是这几个之一的全部行(跨源、含停用源),按库内顺序。行数超过 `limit` 时为 nil:范围不全,
    /// 不能拿来推断(「答不全」不是「没有」)。标题按哈希列走索引,取回后再比原文。
    public func regroupRows(albumTitles: Set<String>, limit: Int = LibraryScale.maxMaterializedRows) throws -> [LibraryCatalogRegroupRow]? {
        let wanted = Set(albumTitles.compactMap(LibraryCatalogDerivedFields.trimmedAlbumTitle))
        guard !wanted.isEmpty else { return [] }
        let hashes = Set(wanted.map(LibraryCatalogDerivedFields.stableHash)).sorted()
        var count = 0
        for chunk in LibraryCatalog.chunks(of: hashes) {
            count += try Int.fetchOne(
                db, sql: "SELECT count(*) FROM song WHERE titleHash IN (\(LibraryCatalog.placeholders(chunk.count)))",
                arguments: StatementArguments(Array(chunk))
            ) ?? 0
        }
        guard count <= limit else { return nil }
        var rows: [LibraryCatalogRegroupRow] = []
        for chunk in LibraryCatalog.chunks(of: hashes) {
            for row in try fetchRegroupRows(
                where: "song.titleHash IN (\(LibraryCatalog.placeholders(chunk.count)))",
                arguments: StatementArguments(Array(chunk))
            ) where LibraryCatalogDerivedFields.trimmedAlbumTitle(row.song.albumTitle).map(wanted.contains) == true {
                rows.append(row)
            }
        }
        return rows.sorted { $0.rowid < $1.rowid }
    }

    /// 这几个源里有目录权威的(目录维护的同一列:源里至少有两个不同目录)。
    public func directoryAuthoritativeSourceIDs(among sourceIDs: Set<String>) throws -> Set<String> {
        var authoritative = Set<String>()
        for chunk in LibraryCatalog.chunks(of: Array(sourceIDs).sorted()) {
            let cursor = try String.fetchCursor(
                db, sql: """
                    SELECT id FROM source WHERE hasDirectoryAuthority != 0
                    AND id IN (\(LibraryCatalog.placeholders(chunk.count)))
                    """,
                arguments: StatementArguments(Array(chunk))
            )
            while let id = try cursor.next() { authoritative.insert(id) }
        }
        return authoritative
    }

    /// 以这些艺人为第一署名的歌数(艺人 id → 歌数,含停用源;没有的为 0)。第一署名就是歌曲行上的 `artistID`
    /// (同一个解析:第一个艺人名的分组键的哈希),按艺人走索引数,不扫整张歌曲表。
    public func primaryArtistSongCounts(artistIDs: Set<String>) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        let statement = try db.cachedStatement(sql: """
            SELECT count(*) FROM songArtist sa JOIN artistRef r ON r.ref = sa.artistRef WHERE r.id = ? AND sa.ordinal = 0
            """)
        for id in artistIDs { counts[id] = try Int.fetchOne(statement, arguments: [id]) ?? 0 }
        return counts
    }

    private func fetchRegroupRows(where condition: String, arguments: StatementArguments) throws -> [LibraryCatalogRegroupRow] {
        let extra = LibraryCatalogSongCodec.Column.extra
        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT \(LibraryCatalogSongCodec.selectColumns), song.folderKey, song.inferenceDirectory, source.usesFolderParents
                \(LibraryCatalogSongCodec.selectFrom) WHERE \(condition)
                """,
            arguments: arguments
        )
        var rows: [LibraryCatalogRegroupRow] = []
        while let row = try cursor.next() {
            let usesFolderParents: Int = row[extra + 3]
            let inferenceDirectory: String? = row[extra + 2]
            let song = try LibraryCatalogSongCodec.decode(row)
            let directory: String? = usesFolderParents != 0
                ? inferenceDirectory
                : AlbumArtistInferencePolicy.directory(ofPath: song.filePath)
            rows.append(LibraryCatalogRegroupRow(
                rowid: row[LibraryCatalogSongCodec.Column.rowid], song: song,
                directory: directory
            ))
        }
        return rows
    }
}
