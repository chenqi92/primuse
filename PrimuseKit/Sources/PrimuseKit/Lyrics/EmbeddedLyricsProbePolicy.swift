import Foundation

/// 播放时源里没有歌词文件、本机也没存着这首歌的内嵌歌词副本时，当场读一次音频文件里的
/// 歌词标签（和歌词来源页同一条有界读取），读到就用，确认没有就记一笔。
///
/// 自动加载以前只回放读标签时存下的副本，从不读文件；副本缺了就直接「无歌词」，
/// 歌词来源页却每次现读文件，所以来源页能列出内嵌歌词、播放页说没有。副本会缺的情形：
/// - 早先读过标签的歌不会因为解析器变强而重读（文件尾的 ID3、超出开头窗口的 FLAC
///   注释块、SYLT、Matroska / ISO 歌词轨等是后来才认的）；
/// - 「清除封面与歌词」把副本连同歌词缓存一起删了，歌上的读标签状态却还在；
/// - 电视的歌词目录在 Caches，系统空间紧时会清掉。
///
/// 「没有」的记录按文件身份和读取器版本作废：文件变了、解析器又认了新格式就再读一次；
/// 没有修改时间的源上改标签不一定改大小，所以记录最多信 `missLifetime`。
public enum EmbeddedLyricsProbePolicy {
    /// 读歌词标签的解析器认的格式变多时加一，旧的「没有」记录随之作废。
    public static let readerRevision = 1
    /// 一条「没有」记录最多信这么久，之后放这首歌时再读一次。
    public static let missLifetime: TimeInterval = 30 * 24 * 60 * 60
    /// 记录放在歌词目录下的子目录里：写记录不改歌词目录本身的修改时间
    /// （同步快照拿它判断歌词有没有变），「清除封面与歌词」会把整个子目录一起删掉。
    public static let recordDirectoryName = "embedded-probe"

    /// 和歌词来源页列内嵌歌词的条件一致：CUE 分轨（整轨里的歌词是整张专辑的）、
    /// 流描述行、Apple Music、播客单集不读；服务器曲库只认服务端给的歌词，也不读。
    public static func readsFile(for song: Song, sourceType: MusicSourceType?) -> Bool {
        guard !song.isCueTrack, !song.isStreamDescriptor,
              song.sourceID != AppleMusicLibraryIdentity.sourceID,
              !PodcastPlaybackSong.isEpisode(song),
              let sourceType else { return false }
        return sourceType == .local || sourceType.supportsEmbeddedMetadataBackfill
    }

    /// 记录里认的文件身份：读取器版本、源、路径、大小、修改时间（毫秒）、服务端版本号。
    public static func fileIdentity(of song: Song) -> String {
        let modified = song.lastModified.flatMap { integer(($0.timeIntervalSince1970 * 1000).rounded()) } ?? "-"
        return ["v\(readerRevision)", song.sourceID, song.filePath, String(song.fileSize), modified, song.revision ?? "-"]
            .joined(separator: "\u{1F}")
    }

    /// `cacheFileName` 是这首歌的歌词缓存文件名（`<散列>.json`），记录沿用同一个散列。
    public static func recordURL(in lyricsDirectory: URL, cacheFileName: String) -> URL {
        let stem = (cacheFileName as NSString).deletingPathExtension
        return lyricsDirectory.appendingPathComponent(recordDirectoryName, isDirectory: true)
            .appendingPathComponent(stem + ".miss", isDirectory: false)
    }

    /// 第一行是记下的时间（1970 年起的秒数），第二行是文件身份。
    public static func recordContents(for song: Song, at date: Date) -> Data {
        Data(((integer(date.timeIntervalSince1970.rounded(.down)) ?? "0") + "\n" + fileIdentity(of: song)).utf8)
    }

    /// 服务端给的修改时间可能离谱，转整数前先确认放得下。
    private static func integer(_ value: Double) -> String? {
        value.isFinite && abs(value) < 9e18 ? String(Int64(value)) : nil
    }

    public static func recordCovers(_ data: Data, song: Song, now: Date) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        guard let newline = text.firstIndex(of: "\n"),
              let seconds = Int64(text[..<newline]) else { return false }
        let age = now.timeIntervalSince1970 - TimeInterval(seconds)
        return age >= 0 && age < missLifetime
            && text[text.index(after: newline)...] == fileIdentity(of: song)
    }

    // 以下三个碰磁盘，调用方放在主线程以外。

    public static func hasRecordedMiss(at url: URL, for song: Song, now: Date = Date()) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return recordCovers(data, song: song, now: now)
    }

    public static func recordMiss(at url: URL, for song: Song, now: Date = Date()) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? recordContents(for: song, at: now).write(to: url, options: .atomic)
    }

    public static func forgetMiss(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
