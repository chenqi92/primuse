import Foundation
import GRDB

/// 「自动归为环境音」编辑器里的预览:现在有多少首符合规则、其中多少首因为单曲或目录标记不会变成环境音。
public struct AmbientSoundRulePreview: Sendable, Equatable {
    public var matchingCount: Int
    public var heldCount: Int
    /// 符合规则的前几首(库内顺序),预览封面用。
    // crash-pattern: allow song-id-collection-property 至多 sampleLimit(默认 4)首,规则编辑器的预览封面
    public var sampleSongIDs: [String]

    public init(matchingCount: Int = 0, heldCount: Int = 0, sampleSongIDs: [String] = []) {
        self.matchingCount = matchingCount
        self.heldCount = heldCount
        self.sampleSongIDs = sampleSongIDs
    }

    /// 真正会归进环境音的首数。
    public var ambientCount: Int { max(0, matchingCount - heldCount) }
}

extension LibraryCatalog {
    /// 预览要看的范围:启用的源里、不是「只在镜像歌单里」的歌。
    static let ambientRulePreviewScope = LibrarySongScope(kinds: [.music, .spokenWord, .podcast, .ambient])

    /// 按 `inputs.ambientRules`(编辑器里的草稿)扫一遍目录:每批一个读事务、批间放回读连接,能下推的条件走 SQL 预筛,
    /// 逐首用分类同一个判断函数算。内存里只有计数和至多 `sampleLimit` 个 id。`isCancelled` 返回 true 时停下、返回 nil。
    public func ambientRulePreview(
        _ inputs: SpokenWordClassificationInputs,
        sampleLimit: Int = 4,
        isCancelled: () -> Bool = { false }
    ) throws -> AmbientSoundRulePreview? {
        let rules = inputs.ambientRules
        var preview = AmbientSoundRulePreview()
        guard !rules.isEmpty else { return preview }
        let prefilters = rules.sqlPrefilters
        if prefilters.contains(.contradiction) { return preview }
        var verdicts: [String: ListeningContentKind] = [:]
        var lastRowid: Int64 = 0
        while true {
            if isCancelled() { return nil }
            var rowsInBatch = 0
            var cancelled = false
            try autoreleasepool { try reader.read { db in
                var (sql, arguments) = try Self.ambientRulePreviewScope.whereClauseForRowidOrder(in: db)
                appendSmartPlaylistPrefilters(prefilters, to: &sql, arguments: &arguments)
                arguments += [lastRowid, LibraryScale.importBatchSize]
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT \(LibraryCatalogSongCodec.selectColumns.replacingOccurrences(of: "song.", with: "s."))
                        FROM song s JOIN source ON source.key = s.sourceKey
                        WHERE \(sql) AND s.rowid > ? ORDER BY s.rowid LIMIT ?
                        """,
                    arguments: arguments
                )
                while let row = try rows.next() {
                    rowsInBatch += 1
                    lastRowid = row[LibraryCatalogSongCodec.Column.rowid]
                    if rowsInBatch % 256 == 0, isCancelled() {
                        cancelled = true
                        return
                    }
                    let song = try LibraryCatalogSongCodec.decode(row)
                    guard rules.matches(song) else { continue }
                    preview.matchingCount += 1
                    if inputs.kind(of: song, genreVerdicts: &verdicts) != .ambient { preview.heldCount += 1 }
                    if preview.sampleSongIDs.count < sampleLimit { preview.sampleSongIDs.append(song.id) }
                }
            } }
            if cancelled { return nil }
            if rowsInBatch < LibraryScale.importBatchSize { return preview }
        }
    }
}
