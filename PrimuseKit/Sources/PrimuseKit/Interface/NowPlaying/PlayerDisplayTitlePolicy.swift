import Foundation

/// 播放界面上显示的歌名。标签空着或只是占位词时,路径末段真是文件名的源拿文件名顶上;别的时候照存的歌名显示。
/// 歌名「像是读错了编码」不在这里换:修编码归扫描与补全,界面上一换成文件名,曲库型服务器、ID 寻址的网盘、
/// Apple Music 的路径只是条目 ID,会把 ID 当歌名摆出来。
public enum PlayerDisplayTitlePolicy {
    /// - Parameter sourceType: 这首歌所在音乐源的类型;Apple Music、播客、电台这类不在音乐源列表里的传 nil。
    public static func title(stored: String, filePath: String?, sourceType: MusicSourceType?) -> String {
        let value = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ServerCatalogMetadataInspectionPolicy.isPlaceholderTitle(value),
              sourceType?.itemPathsCarryFileNames == true,
              let fileTitle = MediaMetadataTextRepair.fileNameTitle(from: filePath) else { return value }
        return fileTitle
    }
}

/// 音乐播放页歌名那一块的可选样子(#732)。三项默认都关,和原来一样。
public enum PlayerTitleAreaPreferences {
    public static let centersKey = "playerTitleCentered"
    public static let enlargesKey = "playerTitleEnlarged"
    public static let showsYearAndGenreKey = "playerShowsYearAndGenre"

    public static let keys = [centersKey, enlargesKey, showsYearAndGenreKey]
}

/// 艺人下面那一行「年份 · 流派」。两样都没有标签时是空的。
public struct PlayerYearGenreLine: Equatable, Sendable {
    public let year: String?
    /// 一首歌可以属于几个流派,拆法和资料库的流派页一样,点开的就是那一页。
    public let genres: [LibraryGenre]

    public init(song: Song) {
        self.init(year: song.year, genreNames: GenreTagValues.browseNames(for: song))
    }

    public init(year: Int?, genreNames: [String]) {
        self.year = year.flatMap { $0 > 0 ? String($0) : nil }
        genres = genreNames.map { name in
            LibraryGenre(id: LibraryGenreIndexBuilder.normalizedID(for: name), name: name,
                         songCount: 0, albumCount: 0, representativeSongIDs: [])
        }
    }

    public var genreText: String? {
        genres.isEmpty ? nil : genres.map(\.name).joined(separator: ", ")
    }
}
