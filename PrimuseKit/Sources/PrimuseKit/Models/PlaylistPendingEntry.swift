import Foundation

/// 歌单里一首「曲库里还没有」的歌：界面上置灰，曲库里出现能对上的歌时原位点亮。
///
/// 它在歌单成员数组里占一个位置，位置上放的是 `id`（带 `pending:` 前缀），
/// 所以顺序天然保留；读成员的地方只认曲库里真有的 `Song.id`，这些占位会被自然跳过。
/// 元数据另存在 `MusicLibrary` 的占位表里，跨设备时编码成只有元数据的 `SongIdentity`。
public struct PlaylistPendingEntry: Codable, Hashable, Sendable, Identifiable {
    public static let idPrefix = "pending:"

    public var id: String
    public var title: String
    public var artists: [String]
    public var album: String?
    /// 秒；nil 表示不知道（文本清单导入通常没有时长）。
    public var duration: Double?
    /// 来自哪里：`ExternalPlaylistPlatform.rawValue`，或者 `removed-source`（音乐源被移除后
    /// 留下的空位）、`text`、`file`。只用于展示与诊断。
    public var origin: String?
    /// 在来源平台上的歌曲 id，便于以后精确对照；可空。
    public var externalID: String?
    /// 服务端镜像的曲目 ID 仅在这个音乐源内有效，不能跨服务器直接对照。
    public var serverSourceID: String?
    public var createdAt: Date
    /// 规则只够得上「可能是」时记下的候选，界面上给用户一键确认。不会自动写入。
    public var suggestedSongID: String?
    /// 音乐源被移除、文件从源里消失时留下的占位：原来那首的 `Song.id`。同一个 id 回到曲库
    /// （从回收站恢复源、改回原来的连接参数）时直接原位点亮，不必再按元数据对。
    public var formerSongID: String?
    /// 「不喜欢」里的歌离开曲库时从标记那一刻的快照带过来的标识(`DislikedSongSnapshot`),有才有。
    /// 旧版本不认识这几个键,解码时照常忽略;它写回时会丢掉它们,占位本身不受影响。
    public var isrc: String?
    public var musicBrainzRecordingID: String?
    public var appleMusicCatalogID: String?

    public init(
        id: String = PlaylistPendingEntry.makeID(),
        title: String,
        artists: [String],
        album: String? = nil,
        duration: Double? = nil,
        origin: String? = nil,
        externalID: String? = nil,
        serverSourceID: String? = nil,
        createdAt: Date = Date(),
        suggestedSongID: String? = nil,
        formerSongID: String? = nil,
        isrc: String? = nil,
        musicBrainzRecordingID: String? = nil,
        appleMusicCatalogID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artists = artists
        self.album = album
        self.duration = duration
        self.origin = origin
        self.externalID = externalID
        self.serverSourceID = serverSourceID
        self.createdAt = createdAt
        self.suggestedSongID = suggestedSongID
        self.formerSongID = formerSongID
        self.isrc = isrc
        self.musicBrainzRecordingID = musicBrainzRecordingID
        self.appleMusicCatalogID = appleMusicCatalogID
    }

    public static func makeID() -> String {
        idPrefix + UUID().uuidString.lowercased()
    }

    public static func isPendingID(_ id: String) -> Bool {
        id.hasPrefix(idPrefix)
    }

    public var artistLine: String {
        artists.joined(separator: " / ")
    }

    public var matchSubject: ExternalTrackMatchPolicy.Subject {
        .init(title: title, artists: artists, duration: duration)
    }

    public var hasPlayableMetadata: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public enum ImportKey: Hashable, Sendable {
        case external(String, String)
        case song(String)
        case metadata(String, [String], String?, Double?)
    }

    public var importKey: ImportKey {
        if let origin, let externalID, !externalID.isEmpty { return .external(origin, externalID) }
        if let formerSongID, !formerSongID.isEmpty { return .song(formerSongID) }
        return .metadata(title, artists, album, duration)
    }

    // MARK: - Cross-device

    /// 跨设备同步时的形态：songID 保留占位 id，文件路径为空，其余是元数据。
    /// 旧版本收到它时按普通「暂时解析不到的身份」处理，不会出错。
    public var syncIdentity: SongIdentity {
        SongIdentity(
            songID: id,
            title: title,
            artistName: artists.isEmpty ? nil : artistLine,
            duration: duration ?? 0,
            cloudAccountID: nil,
            filePath: "",
            pendingOrigin: origin, pendingExternalID: externalID, pendingAlbum: album,
            pendingFormerSongID: formerSongID
        )
    }

    /// 从同步来的身份还原；不是占位身份时返回 nil。
    public init?(syncIdentity identity: SongIdentity, receivedAt: Date = Date()) {
        guard Self.isPendingID(identity.songID), identity.filePath.isEmpty else { return nil }
        self.init(
            id: identity.songID,
            title: identity.title,
            artists: identity.artistName?.components(separatedBy: " / ") ?? [],
            album: identity.pendingAlbum,
            duration: identity.duration > 0 ? identity.duration : nil,
            origin: identity.pendingOrigin ?? "sync",
            externalID: identity.pendingExternalID,
            createdAt: receivedAt,
            formerSongID: identity.pendingFormerSongID
        )
    }
}
