import Foundation
import GRDB

// MARK: - 按行问「这张专辑、这位艺人有没有可见的音乐」

extension LibraryCatalog {
    /// 按 id、按名字只挑几行专辑时「有可见音乐」的条件:拿这一行的键去 `albumSourceStat` 的主键里找(主键以
    /// `albumKey` 打头),每个启用的源查一下就答完。
    ///
    /// 不写成 `key IN (SELECT albumKey FROM albumSourceStat …)`:那种写法每执行一次都把整张统计表扫一遍、
    /// 建一份临时表(真机 8.8 万行,取一张专辑几十毫秒)。界面按专辑取封面主人、车机和快捷操作认专辑都在主线程上
    /// 一张一张地取,大曲库扫描期间主线程忙的采样里约六成就在这。整表遍历(专辑墙、艺人列表)仍用那种写法:
    /// 每一行都要看,建一次临时表比逐行查主键省。
    static func visibleAlbumProbe(_ albumKey: String) -> String {
        "EXISTS (SELECT 1 FROM albumSourceStat st WHERE st.albumKey = \(albumKey) AND st.kind = 0"
            + " AND st.sourceKey IN (\(enabledSourcesSQL)))"
    }

    /// 艺人的同一个条件(`artistSourceStat` 的主键以 `artistRef` 打头)。
    static func visibleArtistProbe(_ artistKey: String) -> String {
        "EXISTS (SELECT 1 FROM artistSourceStat st WHERE st.artistRef = \(artistKey) AND st.kind = 0"
            + " AND st.sourceKey IN (\(enabledSourcesSQL)))"
    }

    /// 收藏按折叠后的专辑名和署名认，不能只取一个专辑 id（同名多版本都要保留）。
    /// 署名的分组规则与收藏相同，先按 artistRef 缩小范围，再对候选核实收藏键。
    public func favoriteAlbumKeys(_ favorites: [LibraryFavorite], unknownArtistName: String) throws -> LibraryCatalogKeyList {
        let order = Dictionary(favorites.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        var owners = Set(favorites.map { ArtistIdentityPolicy.groupingKey($0.artistName) })
        if owners.contains("") { owners.insert(ArtistIdentityPolicy.groupingKey(unknownArtistName)) }
        let ids = owners.map(LibraryGroupingReference.hashID)
        return try reader.read { db in
            let revision = try Self.revision(in: db)
            let filter = try Self.visibleSplitsLibrary(in: db) ? " AND \(Self.visibleAlbumProbe("album.key"))" : ""
            var matches: [(key: Int32, offset: Int)] = []
            for chunk in Self.chunks(of: ids) {
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT key, title, artistName FROM album
                    WHERE artistRef IN (SELECT ref FROM artistRef WHERE id IN (\(Self.placeholders(chunk.count))))\(filter)
                    ORDER BY \(Self.albumWallOrder(db))
                    """, arguments: StatementArguments(chunk))
                try rows.forEachReleasingTemporaries { row in
                    let id = LibraryFavoriteKey.id(kind: .album, albumTitle: row[1], artistName: row[2],
                                                   unknownArtistName: unknownArtistName)
                    if let offset = order[id] { matches.append((try Self.rowid32(row[0]), offset)) }
                    return true
                }
            }
            matches.sort { $0.offset < $1.offset }
            return LibraryCatalogKeyList(keys: ContiguousArray(matches.lazy.map(\.key)), revision: revision)
        }
    }
}
