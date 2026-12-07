import Foundation

/// 标记「不喜欢」那一刻记下的这首歌的样子。歌后来被删、音乐源被移除时,「不喜欢」里的这一条
/// 换成置灰的占位(`PlaylistPendingEntry`)而不是悄悄消失,哪个源里再扫到同一首就按占位的老规矩
/// 点亮,点亮后仍算不喜欢;同步到服务器歌单、导出时也用得上这些字段。
///
/// 前四项一定有;ISRC、MusicBrainz 录音 ID、Apple Music 目录 ID 有才记(曲库眼下只认得出 Apple Music
/// 目录里的歌的 id,另外两项留给以后读标签、服务器自带的「不喜欢」用)。随「不喜欢」那张歌单的
/// iCloud 记录走(`PlaylistCloudSyncEnvelope.memberSnapshots`):旧版本解码时不认识这个键,照常忽略。
public struct DislikedSongSnapshot: Codable, Hashable, Sendable {
    public var title: String
    public var artists: [String]
    public var album: String?
    /// 秒;nil 表示不知道。
    public var duration: Double?
    public var isrc: String?
    public var musicBrainzRecordingID: String?
    public var appleMusicCatalogID: String?
    /// 什么时候标的。两台设备各记了一份时取晚的那份。
    public var markedAt: Date

    public init(
        title: String,
        artists: [String],
        album: String? = nil,
        duration: Double? = nil,
        isrc: String? = nil,
        musicBrainzRecordingID: String? = nil,
        appleMusicCatalogID: String? = nil,
        markedAt: Date = Date()
    ) {
        self.title = title
        self.artists = artists
        self.album = Self.cleaned(album)
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.isrc = Self.cleaned(isrc)
        self.musicBrainzRecordingID = Self.cleaned(musicBrainzRecordingID)
        self.appleMusicCatalogID = Self.cleaned(appleMusicCatalogID)
        self.markedAt = markedAt
    }

    /// 除了歌名都可以缺:以后加的字段、别的版本少写的字段都按「不知道」解码,不让整份记录读坏。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            title: try c.decode(String.self, forKey: .title),
            artists: try c.decodeIfPresent([String].self, forKey: .artists) ?? [],
            album: try c.decodeIfPresent(String.self, forKey: .album),
            duration: try c.decodeIfPresent(Double.self, forKey: .duration),
            isrc: try c.decodeIfPresent(String.self, forKey: .isrc),
            musicBrainzRecordingID: try c.decodeIfPresent(String.self, forKey: .musicBrainzRecordingID),
            appleMusicCatalogID: try c.decodeIfPresent(String.self, forKey: .appleMusicCatalogID),
            markedAt: try c.decodeIfPresent(Date.self, forKey: .markedAt) ?? Date(timeIntervalSince1970: 0)
        )
    }

    /// 歌离开曲库时换成的置灰占位。`formerSongID` 是原来那首的 id:同一首回到曲库时直接原位点亮。
    public func pendingEntry(formerSongID: String, origin: String, createdAt: Date = Date()) -> PlaylistPendingEntry {
        PlaylistPendingEntry(
            title: title,
            artists: artists,
            album: album,
            duration: duration,
            origin: origin,
            createdAt: createdAt,
            formerSongID: formerSongID,
            isrc: isrc,
            musicBrainzRecordingID: musicBrainzRecordingID,
            appleMusicCatalogID: appleMusicCatalogID
        )
    }

    /// Apple Music 来的歌:路径就是它在 Apple Music 里的 id。全是数字的是目录 id;`i.` 开头的是
    /// 个人资料库 id,换一个账号就对不上,不算。
    public static func appleMusicCatalogID(sourceID: String, filePath: String) -> String? {
        guard sourceID == AppleMusicLibraryIdentity.sourceID,
              !filePath.isEmpty, filePath.allSatisfy(\.isASCII), UInt64(filePath) != nil else { return nil }
        return filePath
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

public enum DislikedSongSnapshotPolicy {
    /// 一首一条,条数跟着「不喜欢」那张歌单走;到这个数时丢最早标记的。
    public static let maximumEntries = 20_000
    /// 歌被用户亲手删掉后留下的占位的来源标记(音乐源被移除的是 `removed-source`)。
    public static let deletedSongOrigin = "deleted-song"

    /// 两份按歌曲 id 合并:同一首取标记得晚的那份。
    public static func merging(
        _ local: [String: DislikedSongSnapshot],
        _ incoming: [String: DislikedSongSnapshot]
    ) -> [String: DislikedSongSnapshot] {
        var merged = local
        for (id, snapshot) in incoming {
            if let existing = merged[id],
               existing.markedAt.timeIntervalSinceReferenceDate >= snapshot.markedAt.timeIntervalSinceReferenceDate {
                continue
            }
            merged[id] = snapshot
        }
        return capped(merged)
    }

    /// 只留 `keeping` 里的那些(「不喜欢」此刻的成员,连同还在等着对上的同步身份)。
    public static func retained(
        _ snapshots: [String: DislikedSongSnapshot],
        keeping ids: Set<String>
    ) -> [String: DislikedSongSnapshot] {
        capped(snapshots.filter { ids.contains($0.key) })
    }

    static func capped(_ snapshots: [String: DislikedSongSnapshot]) -> [String: DislikedSongSnapshot] {
        guard snapshots.count > maximumEntries else { return snapshots }
        let kept = snapshots.sorted {
            $0.value.markedAt != $1.value.markedAt ? $0.value.markedAt > $1.value.markedAt : $0.key < $1.key
        }.prefix(maximumEntries)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}
