import Foundation

/// 封面墙上的一张封面：一张专辑（没有专辑的单曲按自己算一张）。
public struct PlaylistWallCover: Hashable, Sendable, Identifiable {
    /// 专辑 id；没有专辑时是 `song:` 加歌曲 id。同一张专辑只出现一次。
    public let id: String
    public let songID: String
    public let albumID: String
    public let coverReference: String?
    public let artist: String
    public let album: String

    public init(song: Song) {
        let albumID = song.albumID ?? ""
        id = albumID.isEmpty ? "song:" + song.id : albumID
        songID = song.id
        self.albumID = albumID
        coverReference = song.coverArtFileName
        artist = song.albumArtistName ?? song.artistName ?? ""
        album = song.albumTitle ?? ""
    }
}

/// 歌单页、歌单详情背后那面斜着的封面墙：取哪些封面、拼成几列、每一格放哪一张。
public enum PlaylistCoverWallPolicy {
    /// 一面墙至多用这么多张不同的封面（每张都要解一次图）。
    public static let coverLimit = 40
    /// 取封面时至多看歌单前面这么多首：大歌单不为一面墙读完整张。
    public static let scanLimit = 1_500
    /// 每张封面在墙上至多出现几次；不够铺满的格子画取色块，不硬凑重复的图。
    public static let maximumRepeats = 2

    /// 按歌单里的先后取不同专辑的封面，至多 `limit` 张。
    public static func covers(from songs: some Sequence<Song>, limit: Int = coverLimit) -> [PlaylistWallCover] {
        var seen = Set<String>()
        var result: [PlaylistWallCover] = []
        for song in songs {
            let cover = PlaylistWallCover(song: song)
            guard seen.insert(cover.id).inserted else { continue }
            result.append(cover)
            if result.count >= limit { break }
        }
        return result
    }

    /// 把上次听到那首的封面挪到最前面（墙上亮着的那一格放它）；原来不在里面就补进来，仍不超过上限。
    public static func promoting(_ cover: PlaylistWallCover?, in covers: [PlaylistWallCover],
                                 limit: Int = coverLimit) -> [PlaylistWallCover] {
        guard let cover else { return covers }
        return Array(([cover] + covers.filter { $0.id != cover.id }).prefix(max(1, limit)))
    }

    public enum Layout: Equatable, Sendable {
        /// 封面太少，拼不成墙：铺一张大图。
        case single
        /// 斜着的墙，一行这么多格。
        case wall(columns: Int)
    }

    /// 不到 4 张拼不成墙；不到 12 张少拼几列、格子大一些，重复的就不显眼。
    public static func layout(coverCount: Int, columns: Int) -> Layout {
        if coverCount < 4 { return .single }
        if coverCount < 12 { return .wall(columns: max(3, columns - 2)) }
        return .wall(columns: max(3, columns))
    }

    /// 每一格放第几张封面（nil 是取色块）。同一张至多 `maximumRepeats` 次，不和左边、上边那格相同；
    /// `highlight` 那一格固定放第 0 张（上次听到那首的专辑），它在别处不再出现。
    public static func tiles(count: Int, columns: Int, covers: Int, highlight: Int? = nil) -> [Int?] {
        guard count > 0 else { return [] }
        guard covers > 0 else { return Array(repeating: nil, count: count) }
        let columns = max(1, columns)
        var uses = Array(repeating: 0, count: covers)
        var result: [Int?] = Array(repeating: nil, count: count)
        if let highlight, result.indices.contains(highlight) {
            result[highlight] = 0
            uses[0] = maximumRepeats
        }
        for index in 0..<count where index != highlight {
            let preferred = (index * 3 + index / columns) % covers
            // 先试排到的那张，用满了就往后找还没用满、又不和左边、上边相同的；找不到就留给取色块。
            let candidates = (0..<covers).map { (preferred + $0) % covers }
            let left = index % columns > 0 ? result[index - 1] : nil
            let above = index >= columns ? result[index - columns] : nil
            if let pick = candidates.first(where: { uses[$0] < maximumRepeats && $0 != left && $0 != above }) {
                result[index] = pick
                uses[pick] += 1
            }
        }
        return result
    }
}
