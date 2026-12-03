import Foundation

public enum SiriSongCatalog {
    /// App Shortcuts share 1,000 expanded phrases per language. Reserve the
    /// largest localized phrase count for every existing parameter first.
    public static func shortcutLimit(
        appNameCount: Int,
        settingsCount: Int,
        stationCount: Int,
        bookCount: Int,
        podcastCount: Int
    ) -> Int {
        let reserved = 5 + 6 * 3 + 8 * 4 + max(0, settingsCount)
            + max(0, stationCount) * 4 + max(0, bookCount) * 3
            + max(0, podcastCount) * 3
        return max(0, 1_000 / max(1, appNameCount) - reserved)
    }

    /// Supplement Core Spotlight's short-title results without duplicating
    /// the whole library into the much smaller App Shortcut phrase budget.
    /// Callers supply the visible music library; IDs, not titles, identify
    /// tracks, including different recordings with the same title.
    public static func shortcuts(from songs: [Song], priorityIDs: [String], limit: Int) -> [Song] {
        shortcuts(priorityIDs: priorityIDs, limit: limit) { body in
            for song in songs where !body(song) { return }
        }
    }

    /// 同 `shortcuts(from:priorityIDs:limit:)`,但歌按库内顺序流式交进来(`body` 返回 false 时停):
    /// 只留下够格的优先歌和其余够格歌里最新的 `limit` 首,不需要整库数组。
    public static func shortcuts(
        priorityIDs: [String],
        limit: Int,
        forEachSong: (_ body: (Song) -> Bool) throws -> Void
    ) rethrows -> [Song] {
        guard limit > 0 else { return [] }
        let priority = Set(priorityIDs)
        var prioritized: [String: Song] = [:]
        // 其余够格的歌,按(加入时间新的在前,同时间按 id)排好,至多 `limit` 首。
        var newest: [Song] = []
        func newer(_ lhs: Song, _ rhs: Song) -> Bool {
            lhs.dateAdded != rhs.dateAdded ? lhs.dateAdded > rhs.dateAdded : lhs.id < rhs.id
        }
        var seen = 0
        var cancelled = false
        try forEachSong { song in
            if seen.isMultiple(of: 256), Task.isCancelled {
                cancelled = true
                return false
            }
            seen += 1
            guard song.isPlayable, isShortcutEligible(song) else { return true }
            if priority.contains(song.id) {
                prioritized[song.id] = song
                return true
            }
            if newest.count == limit, let last = newest.last, !newer(song, last) { return true }
            var low = 0
            var high = newest.count
            while low < high {
                let middle = (low + high) / 2
                if newer(newest[middle], song) { low = middle + 1 } else { high = middle }
            }
            newest.insert(song, at: low)
            if newest.count > limit { newest.removeLast() }
            return true
        }
        guard !cancelled else { return [] }
        var selected: [Song] = []
        for id in priorityIDs {
            if let song = prioritized.removeValue(forKey: id) {
                selected.append(song)
                if selected.count == limit { return selected }
            }
        }
        guard !Task.isCancelled else { return [] }
        selected.append(contentsOf: newest.prefix(limit - selected.count))
        return selected
    }

    /// 能当快捷指令短语的歌:三个字以内、显示名与 id 都安全。
    private static func isShortcutEligible(_ song: Song) -> Bool {
        isShortcutEligible(title: song.title, id: song.id)
    }

    private static func isShortcutEligible(title: String, id: String) -> Bool {
        autoreleasepool {
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return !title.isEmpty && title.count <= 3
                && SiriRadioStationCatalog.safeDisplayName(title) != nil
                && SiriRadioStationCatalog.isSafeIdentifier(id)
        }
    }

    // MARK: - 曲库目录上挑

    /// 同 `shortcuts(priorityIDs:limit:forEachSong:)` 拿可见音乐整库流式挑,但在目录的一个版本上只看要看的行:
    /// - 优先的歌按 id 找(唯一索引);
    /// - 其余的按加入时间从新到旧只读几列(`forEachSongHeaderNewestFirst`),够格的凑够 `limit` 首、再往后加入时间更早时就停;
    /// - 只有挑中的那几首解码整首,另外只有几列答不了的行(路径为空要看时长,id 或标题里有列里的 NUL)取出整首再判断。
    /// 挑出的与整库流式挑的相同(加入时间是 NaN 的歌除外:那种值没有先后,原来的挑法本身就看遇到的顺序)。
    /// 原来是把可见音乐逐首解码,真机 80 万首一轮 CPU 几十秒。被取消时返回空。
    public static func shortcuts(in read: LibraryCatalogVersionRead, priorityIDs: [String], limit: Int) throws -> [Song] {
        try catalogShortcuts(in: read, priorityIDs: priorityIDs, limit: limit).songs
    }

    /// 测试看:挑出的歌、解码了几首整首、按加入时间读了几行。
    struct CatalogSelection {
        // crash-pattern: allow library-array-property 至多 limit 首(快捷指令短语的预算,几十到几百)
        let songs: [Song]
        let decodedRows: Int
        let examinedRows: Int
    }

    static func catalogShortcuts(in read: LibraryCatalogVersionRead, priorityIDs: [String], limit: Int) throws -> CatalogSelection {
        guard limit > 0 else { return CatalogSelection(songs: [], decodedRows: 0, examinedRows: 0) }
        let scope = LibrarySongScope.visibleMusic
        let priority = Set(priorityIDs)
        var decoded: [Int32: Song] = [:]
        func mayHoldReplacedNUL(_ text: String) -> Bool {
            text.utf8.contains(0xEF) && text.unicodeScalars.contains("\u{FFFD}")
        }
        /// 够不够格,和这首歌的 id(原文)。几列答得了就不解码。
        func examine(_ header: LibraryCatalogSongHeader) throws -> (eligible: Bool, id: String) {
            if header.hasFilePath, !mayHoldReplacedNUL(header.id), !mayHoldReplacedNUL(header.title) {
                return (isShortcutEligible(title: header.title, id: header.id), header.id)
            }
            guard let song = try read.songs(rowids: [header.rowid]).first else { return (false, header.id) }
            decoded[header.rowid] = song
            return (song.isPlayable && isShortcutEligible(song), song.id)
        }
        var prioritized: [String: Int32] = [:]
        for header in try read.songHeaders(ids: priority, in: scope) {
            let (eligible, id) = try examine(header)
            if eligible, priority.contains(id) { prioritized[id] = header.rowid }
        }
        // 其余够格的歌,按加入时间从新到旧读到的顺序;凑够 `limit` 首后只再收加入时间相同的(先后要按 id 排)。
        var newest: [(rowid: Int32, id: String, dateAdded: Double)] = []
        var cutoff: Double?
        var examined = 0
        var cancelled = false
        try read.forEachSongHeaderNewestFirst(scope) { header in
            if examined.isMultiple(of: 256), Task.isCancelled {
                cancelled = true
                return false
            }
            examined += 1
            if let cutoff, header.dateAdded < cutoff { return false }
            let (eligible, id) = try examine(header)
            guard eligible, !priority.contains(id) else { return true }
            newest.append((header.rowid, id, header.dateAdded))
            if newest.count == limit { cutoff = header.dateAdded }
            return true
        }
        guard !cancelled else { return CatalogSelection(songs: [], decodedRows: decoded.count, examinedRows: examined) }
        var chosen: [Int32] = []
        for id in priorityIDs where chosen.count < limit {
            if let rowid = prioritized.removeValue(forKey: id) { chosen.append(rowid) }
        }
        if chosen.count < limit {
            guard !Task.isCancelled else { return CatalogSelection(songs: [], decodedRows: decoded.count, examinedRows: examined) }
            newest.sort { $0.dateAdded != $1.dateAdded ? $0.dateAdded > $1.dateAdded : $0.id < $1.id }
            chosen += newest.prefix(limit - chosen.count).map(\.rowid)
        }
        let missing = chosen.filter { decoded[$0] == nil }
        for (rowid, song) in try read.songsByRowid(missing) { decoded[rowid] = song }
        let songs = chosen.compactMap { decoded[$0] }
        return CatalogSelection(songs: songs, decodedRows: decoded.count, examinedRows: examined)
    }
}
