import Foundation
import PrimuseKit

/// 检测 library 内可能属于同首歌的多个版本 (NAS 上同时存放 mp3 + flac,
/// 或者不同目录里相同文件)。按标准化标题、艺术家和 2 秒时长桶进行元数据
/// 分组；这里不计算 AcoustID/音频内容指纹，因此结果仍需要用户复核。
///
/// 用法:
/// ```
/// let groups = DuplicateDetector.detect(in: library.songs)
/// for group in groups {
///     // group.bestSong 按质量排序的第一名 (推荐保留)
///     // group.redundantSongs 推荐删除的其他版本
/// }
/// ```
/// 纯算法, 不依赖 MainActor — 10k+ 歌的 Dictionary(grouping:) + folding
/// 在主线程跑会卡 1-3s 让 UI 冻住。改成 nonisolated 后调用方用
/// `Task.detached` 丢到后台跑, 主线程只负责 ProgressView 显示。
enum DuplicateDetector {
    /// 同一首歌不同 encoder 的时长可能相差几百毫秒，用 2 秒桶降低轻微差异
    /// 带来的漏报。桶边界仍可能产生漏报，但不会扩大单个桶的匹配跨度。
    fileprivate static let durationBucketSec: Int = 2

    static func copies(of song: Song, in songs: [Song]) -> [Song] {
        guard let key = DuplicateKey(song) else { return [] }
        return songs.filter { DuplicateKey($0) == key }
    }

    /// 同 `copies(of:in:)`,歌由 `forEachSong` 按库内顺序逐首给出(曲库目录),只留同一个键的那几首。
    static func copies(
        of song: Song,
        forEachSong: (_ body: (Song) throws -> Void) throws -> Void
    ) rethrows -> [Song] {
        guard let key = DuplicateKey(song) else { return [] }
        var copies: [Song] = []
        try forEachSong { candidate in
            if DuplicateKey(candidate) == key { copies.append(candidate) }
        }
        return copies
    }

    /// 扫描 library 找重复歌曲分组。
    /// - Parameter songs: 整个 library 的 songs
    /// - Returns: 重复分组数组 (每组 size >= 2), 按标题字母序。
    static func detect(in songs: [Song]) -> [DuplicateGroup] {
        var grouped: [DuplicateKey: [Song]] = [:]
        for song in songs {
            guard let key = DuplicateKey(song) else { continue }
            grouped[key, default: []].append(song)
        }

        return grouped
            .compactMap { (key, members) -> DuplicateGroup? in
                guard members.count > 1 else { return nil }
                let sorted = members.sorted { qualityScore(of: $0) > qualityScore(of: $1) }
                guard let displaySong = sorted.first else { return nil }
                let displayArtist = displaySong.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return DuplicateGroup(
                    id: key.groupID,
                    title: displaySong.title,
                    artist: displayArtist.isEmpty ? displaySong.albumArtistName ?? "" : displayArtist,
                    duration: displaySong.duration,
                    bestSong: displaySong,
                    songs: sorted
                )
            }
            .sorted { lhs, rhs in
                lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
    }

    /// 质量评分 — 高 = 推荐保留。维度优先级:
    /// 1. lossless > lossy (无损上 +10000)
    /// 2. bitDepth (24bit > 16bit) (×500)
    /// 3. sampleRate (96k > 44.1k) (×0.01 转 kHz)
    /// 4. bitRate (有损歌的关键, kbps)
    /// 5. fileSize 作为最后 tiebreaker (MB)
    static func qualityScore(of song: Song) -> Int {
        var score = 0
        if isLossless(song.codecFormat) { score += 10000 }
        if let bd = song.qualityBitDepth { score += bd * 500 }
        if let sr = song.sampleRate { score += sr / 1000 }
        if let br = song.bitRate { score += br }
        score += Int(song.fileSize / (1024 * 1024))
        return score
    }

    private static func isLossless(_ format: AudioFormat) -> Bool {
        format.isLossless
    }

    /// 标题 / 艺术家 normalize: 去 diacritic + 大小写 + 首尾空白, 但保留
    /// 内部空白 + 标点 (太激进 normalize 会把"Hello (Live)"和"Hello"
    /// 误归到同组, 这种其实是不同版本要保留, 不是重复)。
    fileprivate static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }
}

/// 重复分组 — 多个 Song 共享 title+artist+duration 桶。
struct DuplicateGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let duration: TimeInterval
    let bestSong: Song
    /// 按质量评分降序排列, 第一个是推荐保留的。
    // crash-pattern: allow library-array-property copies sharing one normalized title+artist+duration duplicate bucket
    let songs: [Song]

    var redundantSongs: [Song] { Array(songs.dropFirst()) }
    var count: Int { songs.count }
}

/// 文件名、字节数或专辑名相同不能证明是同一首歌；标签回填尚未提供
/// 艺术家和有效时长时，不把这些歌曲纳入可清理的重复分组。
private struct DuplicateKey: Hashable {
    let title: String
    let artist: String
    let durationBucket: Int

    init?(_ song: Song) {
        title = DuplicateDetector.normalize(song.title)
        let trackArtist = DuplicateDetector.normalize(song.artistName ?? "")
        artist = trackArtist.isEmpty ? DuplicateDetector.normalize(song.albumArtistName ?? "") : trackArtist
        guard !title.isEmpty, !artist.isEmpty, song.duration.isFinite, song.duration > 0 else { return nil }
        durationBucket = song.duration.finiteInt() / DuplicateDetector.durationBucketSec
    }

    var groupID: String {
        "\(title)|\(artist)|\(durationBucket)"
    }
}
