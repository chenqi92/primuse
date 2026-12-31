import Foundation

/// 智能歌单可用的过滤字段。命名跟 Song / playEvents 表的列对齐 ──
/// engine 把字段转成 SQL 时直接用 rawValue 拼列名 (注意防注入由 enum
/// 限制取值实现)。
public enum SmartPlaylistField: String, Codable, CaseIterable, Sendable {
    case title
    case artistName
    case albumTitle
    case albumArtist
    case composer
    case genre
    case mood
    case language
    case comment
    case year
    case discNumber
    case bpm
    case fileFormat
    case directory
    case dateAdded
    case durationSec       // 来源: songs.duration
    case fileSize
    case bitRate
    case sampleRate
    case sourceID
    case playCount         // 来源: PlayHistoryStore (本地聚合)
    case lastPlayedAt      // 来源: PlayHistoryStore
    case isFavorite        // 来源: MusicLibrary 喜欢集合
    case rating            // 来源: MusicLibrary 歌曲评分 (1...5, 没打过分是 0)
    case isInPlaylist      // 来源: playlistSongs join (value 是 playlist.id)

    /// 字段是否能在 GRDB SQL 里直接 WHERE。playCount / lastPlayedAt /
    /// isFavorite / rating / isInPlaylist 不在 songs 表上, engine 会先 SQL 出候选, 再用
    /// in-memory 字典 / 集合后处理过滤。
    public var requiresPostFilter: Bool {
        switch self {
        case .playCount, .lastPlayedAt, .isFavorite, .rating, .isInPlaylist: return true
        default: return false
        }
    }

    /// 字段 storage 类型 ── 决定 SQL 类型 cast 与 UI 编辑器形态。
    public enum ValueKind: Sendable {
        case text, integer, double, date, boolean
    }

    public var valueKind: ValueKind {
        switch self {
        case .title, .artistName, .albumTitle, .albumArtist, .composer,
             .genre, .mood, .language, .comment, .fileFormat, .directory,
             .sourceID, .isInPlaylist:
            return .text
        case .year, .discNumber, .bpm, .fileSize, .bitRate, .sampleRate, .playCount, .rating:
            return .integer
        case .durationSec:
            return .double
        case .dateAdded, .lastPlayedAt:
            return .date
        case .isFavorite:
            return .boolean
        }
    }
}
