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

/// 一次候选读的结果:候选行(含停用源,库内顺序,去重)与这个版本里每个源各有几首(调用方据此知道「可见的曲库是不是空的」)。
public struct LibraryPlaylistMatchCandidates: Sendable {
    // crash-pattern: allow library-array-property 不超过 `limit`(物化上限),认完即丢
    public let songs: [Song]
    public let songCountsBySource: [String: Int]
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
    ///
    /// `serverItemID`:路径 → 服务器条目 id(`ServerPlaylistIdentity.serverItemID(fromFilePath:)`);
    /// `coreTitle`:标题 → 归一后的标题主体(`ExternalTrackMatchPolicy.normalizedCoreTitle`,内存那一遍选候选用的同一个函数)。
    public func playlistMatchCandidates(
        _ query: LibraryPlaylistMatchQuery,
        serverItemID: (String) -> String?,
        coreTitle: (String) -> String,
        limit: Int = LibraryScale.maxMaterializedRows
    ) throws -> LibraryPlaylistMatchCandidates? {
        func mayHoldReplacedNUL(_ text: String) -> Bool {
            text.utf8.contains(0xEF) && text.unicodeScalars.contains("\u{FFFD}")
        }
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
                guard mayHoldReplacedNUL(path) || serverItemID(path).map(items.contains) == true else { continue }
                guard admit(try LibraryCatalog.rowid32(row[0])) else { return nil }
            }
        }
        let keys = query.subjects.map { ExternalTrackMatchPolicy.Key($0) }.filter(\.isMatchable)
        let keysByCore = Dictionary(grouping: keys, by: \.coreTitle)
        let cores = Set(query.subjects.map { coreTitle($0.title) }).subtracting([""])
        var metadataHits = Set<Int32>()
        if !keys.isEmpty, !cores.isEmpty {
            var titleRowids: [Int32] = []
            let cursor = try Row.fetchCursor(db, sql: "SELECT s.rowid, s.title FROM song s ORDER BY s.rowid")
            while let row = try cursor.next() {
                let title: String = row[1]
                guard mayHoldReplacedNUL(title) || cores.contains(coreTitle(title)) else { continue }
                titleRowids.append(try LibraryCatalog.rowid32(row[0]))
            }
            for chunk in LibraryCatalog.chunks(of: titleRowids, size: 512) {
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
                    guard admit(rowid) else { return nil }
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
        var counts: [String: Int] = [:]
        let rows = try Row.fetchCursor(
            db, sql: "SELECT source.id, COUNT(*) FROM song s JOIN source ON source.key = s.sourceKey GROUP BY s.sourceKey"
        )
        while let row = try rows.next() { counts[row[0]] = row[1] }
        return LibraryPlaylistMatchCandidates(songs: songs, songCountsBySource: counts)
    }
}
