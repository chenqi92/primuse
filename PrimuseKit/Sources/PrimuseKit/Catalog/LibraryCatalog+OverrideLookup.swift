import Foundation
import GRDB

/// 源或目录重设内容类型时,找出这个源下带有单曲手动归类(`SpokenWordStore.overrides`)的曲目位置,
/// 只读 `id`、`filePath` 与 `extra` 里的 `serverLibraryID`,不物化整首 `Song`。
public struct LibrarySongOverrideLocation: Sendable, Equatable {
    public let id: String
    public let filePath: String
    public let serverLibraryID: String?

    public init(id: String, filePath: String, serverLibraryID: String? = nil) {
        self.id = id
        self.filePath = filePath
        self.serverLibraryID = serverLibraryID
    }
}

extension LibraryCatalog {
    /// 返回 `sourceID` 下 `id` 落在 `candidateIDs` 中的曲目位置(库内顺序;源已停用或目录被标为排除的行也照常返回)。
    /// `candidateIDs` 为空时直接返回空数组,不访问数据库。
    public func songOverrideLocations(
        sourceID: String,
        among candidateIDs: Set<String>
    ) throws -> [LibrarySongOverrideLocation] {
        guard !candidateIDs.isEmpty else { return [] }
        return try reader.read { db in
            guard let sourceKey = try Int64.fetchOne(
                db,
                sql: "SELECT key FROM source WHERE id = ?",
                arguments: [sourceID]
            ) else {
                return []
            }
            typealias Column = LibraryCatalogSongCodec.Column
            let rows = try Row.fetchCursor(
                db,
                sql: "SELECT id, filePath, extra FROM song WHERE sourceKey = ? ORDER BY rowid",
                arguments: [sourceKey]
            )
            var result: [LibrarySongOverrideLocation] = []
            var strings: [Int: String] = [:]
            var doubles: [Int: UInt64] = [:]
            try rows.forEachReleasingTemporaries { row in
                let rawID = (row[0] as String?) ?? ""
                let hasReplacementChar = rawID.contains("\u{FFFD}")
                guard candidateIDs.contains(rawID) || hasReplacementChar else { return true }

                strings.removeAll(keepingCapacity: true)
                doubles.removeAll(keepingCapacity: true)
                var rare = LibraryCatalogSongCodec.RareFields()
                if let blob = row.dataNoCopy(atIndex: 2) {
                    var extraReader = ExtraReader(blob)
                    try LibraryCatalogSongCodec.decodeRareFields(
                        &extraReader,
                        into: &rare,
                        strings: &strings,
                        doubles: &doubles
                    )
                }
                let resolvedID = strings[Column.id] ?? rawID
                guard candidateIDs.contains(resolvedID) else { return true }
                guard let filePath = strings[Column.filePath] ?? (row[1] as String?) else {
                    throw LibraryCatalogError.corruptRow
                }
                result.append(
                    LibrarySongOverrideLocation(
                        id: resolvedID,
                        filePath: filePath,
                        serverLibraryID: rare.serverLibraryID
                    )
                )
                return true
            }
            return result
        }
    }
}
