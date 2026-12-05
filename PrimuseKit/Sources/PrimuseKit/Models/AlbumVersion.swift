import Foundation

/// 专辑版本(#35):同名、同专辑艺人的普通版与豪华版、CD 版与黑胶版,曲目或曲序不一样,靠它分成不同的专辑。
///
/// 来源:文件标签(`tagKeys`,各格式不分大小写)与 OpenSubsonic 专辑的 `version`。只有版本非空时才并进专辑的
/// 分组身份;没有版本的专辑,分组键与专辑 id 和没有这个字段时逐字节相同,已有曲库升级后不会重新分组。
public enum AlbumVersionPolicy {
    /// 标签里认作专辑版本的字段名(去掉 ID3 的 `TXXX:`、MP4 的 `----:com.apple.iTunes:` 前缀之后,不分大小写)。
    /// 与 Navidrome `resources/mappings.yaml` 的 `albumversion` 一项相同。通用的 `VERSION` 不算:它常是单曲的
    /// 版本(例如 Remastered),当成专辑版本会把一张专辑拆散。
    public static let tagKeys = ["ALBUMVERSION", "MUSICBRAINZ_ALBUMCOMMENT", "MUSICBRAINZ ALBUM COMMENT"]

    /// 标签值里的专辑版本:按 `tagKeys` 的先后取第一个非空的值。`values` 的键已转成大写(不分大小写)。
    public static func value(inUppercasedTags values: [String: [String]]) -> String? {
        for key in tagKeys {
            for value in values[key] ?? [] {
                if let version = normalized(value) { return version }
            }
        }
        return nil
    }

    /// 存储与显示的写法:去掉 NUL 与首尾空白,空的当没有。
    public static func normalized(_ value: String?) -> String? {
        guard var value else { return nil }
        if value.utf8.contains(0) { value = value.replacingOccurrences(of: "\0", with: "") }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 分组比较用的键:规范化之后不分大小写(「Deluxe」与「deluxe 」是同一个版本)。
    public static func groupingKey(_ value: String?) -> String? {
        normalized(value)?.lowercased()
    }

    /// 分组身份显示用的专辑名(带版本)。
    public static func displayTitle(_ identity: AlbumGroupingIdentity) -> String {
        displayTitle(identity.albumTitle, version: identity.albumVersion)
    }

    /// 专辑名带上版本:中文界面「藕断丝连（豪华版）」,其他语言「Title (Deluxe)」(本地化表
    /// `album_title_with_version`)。标题末尾已经写着这个版本(「Title (Deluxe)」)时不再重复。
    /// 各个界面显示专辑名都走这里,不在视图里拼字符串。
    public static func displayTitle(_ title: String, version: String?) -> String {
        guard let version = normalized(version), !endsWithVersion(title, version) else { return title }
        return PMString("album_title_with_version", title, version)
    }

    static func endsWithVersion(_ title: String, _ version: String) -> Bool {
        let closers = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ")]）】」』>》"))
        let trimmed = title.trimmingCharacters(in: closers)
        return trimmed.range(of: version, options: [.caseInsensitive, .backwards, .anchored]) != nil
    }

    /// 专辑 id 哈希的输入。没有版本时就是原来的「专辑艺人:标题」。
    static func albumIDHashInput(artistName: String, albumTitle: String, versionKey: String?) -> String {
        guard let versionKey else { return "\(artistName):\(albumTitle)" }
        return "\(artistName):\(albumTitle)\u{1}\(versionKey)"
    }
}

extension AlbumGroupingIdentity {
    /// 这张专辑的 id。曲库目录、整库参照实现与 App 入库都用这一个算法,同一张专辑在各处的键一致。
    public var albumID: String {
        LibraryGroupingReference.hashID(AlbumVersionPolicy.albumIDHashInput(
            artistName: artistName, albumTitle: albumTitle, versionKey: albumVersionKey
        ))
    }
}

extension SongContentMetadata {
    /// 专辑版本,与别的少用标签放在同一个盒子里(见 `SongAuxiliaryTags.albumVersion`)。
    public var albumVersion: String? {
        get { auxiliaryTags?.albumVersion }
        set {
            var next = auxiliaryTags ?? SongAuxiliaryTags()
            next.albumVersion = AlbumVersionPolicy.normalized(newValue)
            auxiliaryTags = next
        }
    }

    /// 读到的版本补进内容信息(已有的不换),给按字段合并几路读取结果的地方用。
    public static func filling(albumVersion: String?, into content: Self?) -> Self? {
        guard let version = AlbumVersionPolicy.normalized(albumVersion), content?.albumVersion == nil else { return content }
        var next = content ?? Self()
        next.albumVersion = version
        return next
    }

    /// 同上,连同发行类型一起补(都是专辑级、读文件标签的几路各自读到的)。
    public static func filling(
        releaseType: String?, albumVersion: String?, artistCredits: [TrackArtistCredit]? = nil, into content: Self?
    ) -> Self? {
        var result = content
        if let artistCredits {
            var next = result ?? Self()
            var credits = next.artistCredits ?? []
            for credit in artistCredits where !credits.contains(credit) { credits.append(credit) }
            next.artistCredits = credits
            result = next
        }
        if let releaseType {
            var next = result ?? Self()
            next.releaseType = next.releaseType ?? releaseType
            result = next
        }
        return filling(albumVersion: albumVersion, into: result)
    }
}

extension Song {
    /// 专辑版本(见 `AlbumVersionPolicy`);nil 是没有,或者这首歌还没按新版本重读过标签。
    public var albumVersion: String? {
        get { contentMetadata?.albumVersion }
        set {
            let cleaned = AlbumVersionPolicy.normalized(newValue)
            guard cleaned != contentMetadata?.albumVersion else { return }
            var content = contentMetadata ?? SongContentMetadata()
            content.albumVersion = cleaned
            contentMetadata = content
        }
    }

    /// 显示用的专辑名(带版本);没有专辑名时为 nil。
    public var albumDisplayTitle: String? {
        albumTitle.map { AlbumVersionPolicy.displayTitle($0, version: albumVersion) }
    }
}

extension Album {
    /// 显示用的专辑名(带版本)。排序、按名字比对仍用 `title`。
    public var displayTitle: String { AlbumVersionPolicy.displayTitle(title, version: version) }
}
