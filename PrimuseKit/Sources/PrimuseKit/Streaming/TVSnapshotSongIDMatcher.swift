import CryptoKit
import Foundation

/// 手机快照里的一首歌,在电视上用哪个 id。
///
/// 同一个文件,两边算出来的 id 不一定一样:飞牛、道理鱼、Songloft、Audiobookshelf、Audio Station、Ting Reader
/// 和本地文件,手机存整串 SHA-256(64 位),电视只取前 32 位;网盘(百度除外)手机按路径算,电视按网盘给的文件 id 算。
/// 装快照时先认出来,同一首歌就不会先按手机的 id 插一遍、再整批删掉。
///
/// 用法:每个收下的来行 `note` 一次,再把本机扫到的歌逐首 `match`,最后读 `replacements`。
public struct TVSnapshotSongIDMatcher: Sendable {
    /// 手机存整串、电视存前 32 位的源。别的源只有「源 id 加路径」的整串才缩短。
    private static let shortenedServerTypes: Set<MusicSourceType> = [
        .fnMusic, .daoliyu, .songloft, .audiobookshelf, .synologyAudioStation, .tingReader,
    ]

    /// 文件身份的摘要,路径再长也只占 16 字节;只在一次安装里比较。
    private struct FileKey: Hashable, Sendable {
        let high: UInt64
        let low: UInt64

        init(_ song: Song) {
            let words = SHA256.hash(data: Data(TVSnapshotSongIDMatcher.fileIdentity(of: song).utf8)).withUnsafeBytes {
                ($0.loadUnaligned(fromByteOffset: 0, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
            high = words.0
            low = words.1
        }
    }

    private let sourceTypes: [String: MusicSourceType]
    private let ownSourceIDs: Set<String>
    private var awaitingFile: [FileKey: [String]] = [:]
    /// 手机的 id → 电视的 id,只含两边不同的。
    public private(set) var replacements: [String: String] = [:]

    /// `ownSourceIDs`:电视自己扫过的源,只有这些源才按文件去认。
    public init(sourceTypes: [String: MusicSourceType], ownSourceIDs: Set<String>) {
        self.sourceTypes = sourceTypes
        self.ownSourceIDs = ownSourceIDs
    }

    /// 还有来行按 id 认不出,要拿本机扫到的歌逐首 `match`。
    public var awaitsFiles: Bool { !awaitingFile.isEmpty }

    /// 收下快照里的一行。本机已有同 id 的不用换。
    public mutating func note(_ song: Song, isOwn: (String) -> Bool) {
        guard !isOwn(song.id) else { return }
        if let short = Self.shortenedID(
            song.id, sourceID: song.sourceID, filePath: song.filePath, sourceType: sourceTypes[song.sourceID]
        ) {
            replacements[song.id] = short
            if isOwn(short) { return }
        }
        guard ownSourceIDs.contains(song.sourceID) else { return }
        awaitingFile[FileKey(song), default: []].append(song.id)
    }

    /// 本机扫到的一首。同一个文件在本机有两行时认先来的那行。
    public mutating func match(own song: Song) {
        guard !awaitingFile.isEmpty, let ids = awaitingFile.removeValue(forKey: FileKey(song)) else { return }
        for id in ids { replacements[id] = song.id }
    }

    /// 整串 id 在电视上的写法;不归电视缩短的(或本来就短的)给 nil。
    public static func shortenedID(
        _ id: String, sourceID: String, filePath: String, sourceType: MusicSourceType?
    ) -> String? {
        guard id.utf8.count == 64 else { return nil }
        let short = TVScanPipelinePolicy.canonicalSongID(id)
        guard short != id else { return nil }
        if let sourceType, shortenedServerTypes.contains(sourceType) { return short }
        // 摘要的前一半就是电视的 id,后一半也得对上才算这个路径的整串。
        let digest = SHA256.hash(data: Data("\(sourceID):\(filePath)".utf8))
        let hex = Array("0123456789abcdef".utf8)
        let spelled = String(decoding: digest.flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }, as: UTF8.self)
        return id == spelled ? short : nil
    }

    /// 同一个源里的同一个文件;整轨 CUE 的各分轨按起点区分,光盘映像里的各条音轨(起点都是 0)按盘内位置区分。
    /// 开头的斜杠不算:S3 在手机上存对象键(没有斜杠),在电视上存浏览路径。
    public static func fileIdentity(of song: Song) -> String {
        [song.sourceID, relative(song.filePath), relative(song.cueSheetPath ?? ""),
         song.cueStartTime.map { String($0) } ?? "", song.isoAudioTrack?.key ?? ""].joined(separator: "\u{0}")
    }

    private static func relative(_ path: String) -> String { String(path.drop { $0 == "/" }) }
}
