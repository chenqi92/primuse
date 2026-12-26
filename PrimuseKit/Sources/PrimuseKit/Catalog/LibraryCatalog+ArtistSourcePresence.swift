import Foundation
import GRDB

// MARK: - 一位艺人名下有没有某个源上的歌(只答有没有,不列歌)

/// `songsInSource`:名下的歌里有没有在那个源(启用中)上的;`hasSongs`:名下有没有任何在启用源上的歌
/// (没有时这位是只当过专辑艺人的人,调用方得按署名的专辑另算)。
public struct LibraryArtistSourcePresence: Sendable, Equatable {
    public let hasSongs: Bool
    public let songsInSource: Bool
}

extension LibraryCatalog {
    /// 这位艺人(按 `artistSongRowList(artistID:)` 同一口径:曲目艺人查找表里的行、启用的源)名下有没有在 `sourceID`
    /// 上的歌。原来的问法是把名下的歌整份列出来、逐首解码再看源 —— 封面视图在主线程上为每位艺人问一次,大艺人几千首,
    /// 还排在连接池后面(真机 d12)。这里两个 EXISTS:按查找表的艺人索引找,碰到第一首就停。
    /// 读的是分组派生的查找表,走 `pointReadOfGrouping`(平时是按 id 读专用的连接,冻结视图时读冻结的那一刻)。
    public func artistSourcePresence(artistID: String, sourceID: String) throws -> LibraryArtistSourcePresence {
        try pointReadOfGrouping { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM songArtistLookup l JOIN song s ON s.rowid = l.songRowid
                               WHERE l.artistRef = (SELECT ref FROM artistRef WHERE id = ?1)
                                 AND \(Self.collectedSongTerm) AND s.sourceKey IN (\(Self.enabledSourcesSQL))),
                       EXISTS (SELECT 1 FROM songArtistLookup l JOIN song s ON s.rowid = l.songRowid
                               WHERE l.artistRef = (SELECT ref FROM artistRef WHERE id = ?1)
                                 AND \(Self.collectedSongTerm)
                                 AND s.sourceKey = (SELECT key FROM source WHERE id = ?2 AND enabled = 1))
                """, arguments: [artistID, sourceID])
            let hasSongs: Bool = row?[0] ?? false
            let songsInSource: Bool = row?[1] ?? false
            return LibraryArtistSourcePresence(hasSongs: hasSongs, songsInSource: songsInSource)
        }
    }
}
