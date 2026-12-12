import Foundation

/// 分页目录的一页。走查按 `nextOffset` 往下翻(短页不算走完),只有 `nextOffset == nil` 的那页才是末页。
struct PagedSongCatalogPage: Sendable {
    let songs: [ConnectorScannedSong]
    /// Includes non-audio rows that occupy the server's offset window, so
    /// duplicate/moving-page detection remains aligned with `nextOffset`.
    let itemIDs: [String]
    let nextOffset: Int?
    /// 这一页不能当删除的依据:有条目的详情没取回来,或者这个库在走查途中变了。走查见到就记成漂移,
    /// 这一轮只增改不删(随检查点保存,中途重启也记得)。
    var withholdsRemovals = false
}
