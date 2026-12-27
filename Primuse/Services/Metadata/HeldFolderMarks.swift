import Foundation
import PrimuseKit

/// 评分、红心写进 album.nfo 时眼下写不进去、先放着的改动，按共享文件夹分（`TagWritebackFolderKey`）：
/// 开着「只读模式」的源、拒绝写入的文件夹、要重新登录的源。不定时重试，又能写了再写，不丢。
struct HeldFolderMarks {
    private struct Marks {
        let sourceID: String
        // crash-pattern: allow song-id-collection-property edited songs whose folder refuses writes, kept until it takes them
        var songIDs: Set<String> = []
        var albumIDs: Set<String> = []
    }

    private var marks: [String: Marks] = [:]
    /// 拒绝写入（只读、没有写权限）的共享文件夹和时刻。
    private var refusedAt: [String: Date] = [:]

    var songIDs: Set<String> { marks.values.reduce(into: []) { $0.formUnion($1.songIDs) } }
    var albumIDs: Set<String> { marks.values.reduce(into: []) { $0.formUnion($1.albumIDs) } }
    var count: Int { marks.values.reduce(0) { $0 + $1.songIDs.count + $1.albumIDs.count } }

    mutating func hold(songIDs: some Sequence<String>, albumID: String?, folder key: String, sourceID: String) {
        marks[key, default: Marks(sourceID: sourceID)].songIDs.formUnion(songIDs)
        if let albumID { marks[key]?.albumIDs.insert(albumID) }
    }

    /// 放着的改动里，现在又能写的拿出来：源没开着「只读模式」，文件夹一天内没拒绝过。
    mutating func release(readOnly isReadOnly: (_ sourceID: String) -> Bool) -> (songIDs: Set<String>, albumIDs: Set<String>) {
        var released = (songIDs: Set<String>(), albumIDs: Set<String>())
        for (key, held) in marks where !isRefused(key) && !isReadOnly(held.sourceID) {
            released.songIDs.formUnion(held.songIDs)
            released.albumIDs.formUnion(held.albumIDs)
            marks[key] = nil
        }
        return released
    }

    mutating func removeAll() { marks = [:] }

    /// 一天内拒绝过写入，先不再试。
    func isRefused(_ folder: String, now: Date = Date()) -> Bool {
        guard let date = refusedAt[folder] else { return false }
        return (0..<PendingTagWritebackSchedule.refusedInterval).contains(now.timeIntervalSince(date))
    }

    mutating func noteRefusal(_ folder: String, at date: Date = Date()) { refusedAt[folder] = date }

    /// 源的设置改过：以前的拒绝不作数。
    mutating func forgetRefusals(sourceIDs: Set<String>) {
        refusedAt = refusedAt.filter { key, _ in !sourceIDs.contains { key.hasPrefix($0 + "\u{1F}") } }
    }
}
