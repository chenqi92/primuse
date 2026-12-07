import CryptoKit
import Foundation

/// 跨设备匹配同一首歌的轻量签名。
/// - 非 Apple Music 同步源（NAS、Subsonic、Navidrome、WebDAV、云盘）在各端共享同一 `sourceID` 与路径，`songID` 天然一致；
/// - Apple Music 在 Mac 与 iPhone 上可能分别暴露云端资料库 `i.*`、本机媒体库 persistent ID 或目录数字 ID，
///   此时用标准化后的 `标题 + 艺人 + 专辑`（及严格时长容差）映射到同一条同步记录并在接收端按需落盘。
public struct UserLyricsSyncSongSignature: Codable, Hashable, Sendable {
    public var songID: String
    public var sourceID: String
    public var title: String
    public var artist: String?
    public var album: String?
    public var duration: TimeInterval
    public var rawTrackID: String?

    public init(
        songID: String,
        sourceID: String = "",
        title: String = "",
        artist: String? = nil,
        album: String? = nil,
        duration: TimeInterval = 0,
        rawTrackID: String? = nil
    ) {
        self.songID = songID
        self.sourceID = sourceID
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration.isFinite && duration > 0 ? duration : 0
        self.rawTrackID = rawTrackID
    }

    public init(song: Song) {
        self.init(
            songID: song.id,
            sourceID: song.sourceID,
            title: song.title,
            artist: song.artistName,
            album: song.albumTitle,
            duration: song.duration,
            rawTrackID: song.sourceID == AppleMusicLibraryIdentity.sourceID ? song.filePath : nil
        )
    }

    public var isAppleMusic: Bool {
        sourceID == AppleMusicLibraryIdentity.sourceID
    }

    public var appleMusicAlbumMatchKey: String? {
        guard isAppleMusic else { return nil }
        let normalizedTitle = Self.normalize(title)
        guard !normalizedTitle.isEmpty else { return nil }
        let normalizedArtist = Self.normalize(artist ?? "")
        let normalizedAlbum = Self.normalize(album ?? "")
        return "am:\(normalizedTitle)\0\(normalizedArtist)\0\(normalizedAlbum)"
    }

    public var appleMusicLooseMatchKey: String? {
        guard isAppleMusic else { return nil }
        let normalizedTitle = Self.normalize(title)
        guard !normalizedTitle.isEmpty else { return nil }
        let normalizedArtist = Self.normalize(artist ?? "")
        return "am-loose:\(normalizedTitle)\0\(normalizedArtist)"
    }

    public func matchesAppleMusic(_ song: Song) -> Bool {
        guard song.sourceID == AppleMusicLibraryIdentity.sourceID else { return false }
        return matchesAppleMusic(UserLyricsSyncSongSignature(song: song))
    }

    public func matchesAppleMusic(_ candidate: UserLyricsSyncSongSignature) -> Bool {
        guard isAppleMusic, candidate.isAppleMusic else { return false }
        if songID == candidate.songID { return true }
        if let rawTrackID, !rawTrackID.isEmpty, rawTrackID == candidate.rawTrackID { return true }
        if let key = appleMusicAlbumMatchKey, key == candidate.appleMusicAlbumMatchKey {
            if duration > 0, candidate.duration > 0 {
                return abs(duration - candidate.duration) <= 5.0
            }
            return true
        }
        if let loose = appleMusicLooseMatchKey, loose == candidate.appleMusicLooseMatchKey,
           duration > 0, candidate.duration > 0 {
            return abs(duration - candidate.duration) <= 2.5
        }
        return false
    }

    fileprivate var metadataCompletenessScore: Int {
        var score = 0
        if !Self.normalize(title).isEmpty { score += 4 }
        if let artist, !Self.normalize(artist).isEmpty { score += 2 }
        if let album, !Self.normalize(album).isEmpty { score += 2 }
        if duration > 0 { score += 1 }
        if let rawTrackID, !rawTrackID.isEmpty { score += 1 }
        return score
    }

    fileprivate static func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

/// 用户对单曲歌词正文所做的明确修改（保存自定义/刮削歌词、清空歌词，或解除清空）。
public struct UserLyricsDocumentState: Codable, Equatable, Sendable {
    public static let maximumCompressedBytes = 256 * 1024

    public enum Kind: String, Codable, Sendable {
        case saved
        case cleared
        case lifted
    }

    public var kind: Kind
    public var compressedLines: Data?
    public var fingerprint: String?
    public var savedSourceFingerprint: String?
    public var updatedAt: TimeInterval

    public init(
        kind: Kind,
        compressedLines: Data? = nil,
        fingerprint: String? = nil,
        savedSourceFingerprint: String? = nil,
        updatedAt: TimeInterval
    ) {
        self.kind = kind
        self.compressedLines = compressedLines
        self.fingerprint = fingerprint
        self.savedSourceFingerprint = savedSourceFingerprint
        self.updatedAt = updatedAt
    }

    public static func saved(
        lines: [LyricLine],
        savedSourceFingerprint: String? = nil,
        updatedAt: TimeInterval
    ) -> Self? {
        guard !lines.isEmpty,
              let raw = try? JSONEncoder().encode(lines),
              let compressed = try? (raw as NSData).compressed(using: .zlib) as Data,
              compressed.count <= maximumCompressedBytes else {
            return nil
        }
        let fp = LyricsDocumentFingerprint(lines: lines).rawValue
        return Self(
            kind: .saved,
            compressedLines: compressed,
            fingerprint: fp,
            savedSourceFingerprint: savedSourceFingerprint,
            updatedAt: updatedAt
        )
    }

    public static func cleared(updatedAt: TimeInterval) -> Self {
        Self(kind: .cleared, updatedAt: updatedAt)
    }

    public static func lifted(updatedAt: TimeInterval) -> Self {
        Self(kind: .lifted, updatedAt: updatedAt)
    }

    public func decodedLines() -> [LyricLine]? {
        guard kind == .saved,
              let compressedLines,
              let raw = try? (compressedLines as NSData).decompressed(using: .zlib) as Data,
              let lines = try? JSONDecoder().decode([LyricLine].self, from: raw),
              !lines.isEmpty else {
            return nil
        }
        return lines
    }

    fileprivate var tieBreakKey: String {
        "\(kind.rawValue)|\(fingerprint ?? "")|\(savedSourceFingerprint ?? "")|\(compressedLines?.count ?? 0)"
    }
}

/// 用户在「歌词时间」面板为单曲调好的时间轴偏移（0 表示归零）。
public struct UserLyricsOffsetState: Codable, Equatable, Sendable {
    public var delay: TimeInterval
    public var updatedAt: TimeInterval

    public init(delay: TimeInterval, updatedAt: TimeInterval) {
        self.delay = SpokenWordTranscriptOffsetPolicy.normalized(delay)
        self.updatedAt = updatedAt
    }
}

/// 一首歌的跨设备用户歌词同步记录（复用 CloudKit `LibraryReview` 的 `payload`/`updatedAt` 通道）。
public struct UserLyricsSyncRecord: Codable, Equatable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1
    public static let prefix = "__user_lyrics_v1__:"

    public var schemaVersion: Int
    public var id: String
    public var signature: UserLyricsSyncSongSignature
    public var document: UserLyricsDocumentState?
    public var offset: UserLyricsOffsetState?

    public init(
        id: String? = nil,
        signature: UserLyricsSyncSongSignature,
        document: UserLyricsDocumentState? = nil,
        offset: UserLyricsOffsetState? = nil,
        schemaVersion: Int = Self.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.id = id ?? UserLyricsSyncPolicy.recordID(for: signature)
        self.signature = signature
        self.document = document
        self.offset = offset
    }

    public var latestUpdatedAt: TimeInterval {
        max(document?.updatedAt ?? 0, offset?.updatedAt ?? 0)
    }

    public var isEmpty: Bool {
        document == nil && offset == nil
    }
}

public enum UserLyricsSyncPolicy {
    public static func recordID(for signature: UserLyricsSyncSongSignature) -> String {
        if let amKey = signature.appleMusicAlbumMatchKey {
            return UserLyricsSyncRecord.prefix + sha256Hex(amKey)
        }
        return recordID(forSongID: signature.songID)
    }

    public static func recordID(forSongID songID: String) -> String {
        UserLyricsSyncRecord.prefix + sha256Hex("song:" + songID)
    }

    public static func isValidRecordID(_ id: String) -> Bool {
        guard id.hasPrefix(UserLyricsSyncRecord.prefix) else { return false }
        let suffix = id.dropFirst(UserLyricsSyncRecord.prefix.count)
        return suffix.count == 64 && suffix.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
    }

    /// 保证本机新改动的时间戳严格大于已有记录，设备时钟微偏也不会被自己的旧记录吞掉。
    public static func nextClock(after existing: UserLyricsSyncRecord?, now: Date = Date()) -> TimeInterval {
        var clock = now.timeIntervalSince1970
        if let latest = existing?.latestUpdatedAt, latest > 0 {
            clock = max(clock, latest.nextUp)
        }
        return clock
    }

    /// 独立合并「歌词正文状态」与「歌词时间偏移」，满足交换律、结合律与幂等性。
    public static func merged(_ lhs: UserLyricsSyncRecord, _ rhs: UserLyricsSyncRecord) -> UserLyricsSyncRecord {
        let winnerDocument: UserLyricsDocumentState?
        switch (lhs.document, rhs.document) {
        case let (left?, right?):
            winnerDocument = preferredDocument(left, right)
        case let (left?, nil):
            winnerDocument = left
        case let (nil, right?):
            winnerDocument = right
        case (nil, nil):
            winnerDocument = nil
        }

        let winnerOffset: UserLyricsOffsetState?
        switch (lhs.offset, rhs.offset) {
        case let (left?, right?):
            if left.updatedAt != right.updatedAt {
                winnerOffset = left.updatedAt > right.updatedAt ? left : right
            } else {
                winnerOffset = left.delay >= right.delay ? left : right
            }
        case let (left?, nil):
            winnerOffset = left
        case let (nil, right?):
            winnerOffset = right
        case (nil, nil):
            winnerOffset = nil
        }

        let winnerSignature: UserLyricsSyncSongSignature
        if lhs.signature.metadataCompletenessScore != rhs.signature.metadataCompletenessScore {
            winnerSignature = lhs.signature.metadataCompletenessScore > rhs.signature.metadataCompletenessScore
                ? lhs.signature : rhs.signature
        } else if lhs.latestUpdatedAt != rhs.latestUpdatedAt {
            winnerSignature = lhs.latestUpdatedAt > rhs.latestUpdatedAt ? lhs.signature : rhs.signature
        } else {
            winnerSignature = lhs.signature.songID >= rhs.signature.songID ? lhs.signature : rhs.signature
        }

        return UserLyricsSyncRecord(
            id: lhs.id,
            signature: winnerSignature,
            document: winnerDocument,
            offset: winnerOffset,
            schemaVersion: max(lhs.schemaVersion, rhs.schemaVersion)
        )
    }

    private static func preferredDocument(
        _ lhs: UserLyricsDocumentState,
        _ rhs: UserLyricsDocumentState
    ) -> UserLyricsDocumentState {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt ? lhs : rhs
        }
        if lhs.kind == .saved, rhs.kind == .saved, lhs.fingerprint == rhs.fingerprint {
            if lhs.savedSourceFingerprint != nil, rhs.savedSourceFingerprint == nil { return lhs }
            if rhs.savedSourceFingerprint != nil, lhs.savedSourceFingerprint == nil { return rhs }
        }
        return lhs.tieBreakKey >= rhs.tieBreakKey ? lhs : rhs
    }

    private static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
