import Foundation
import PrimuseKit

/// 资料库入口在歌曲模型不在内存里时读的东西(6c 单元 4 U3)。模型在内存里时入口照旧读内存模型。
enum LibraryHubReleased {
    /// MV、有声书、环境音三张入口上的头三首,同 `musicVideoSongs` / `spokenWordSongs` / `ambientSongs` 的
    /// `prefix(3)`(可见的、库内顺序),以及流派入口的三首(`previewGenreSongs`)。从曲库目录读;答不了时为 nil。
    /// 在后台时先等着:放着歌的时候曲库还在变,没有人在看入口,回到前台只按那时的样子读一次。
    @MainActor
    static func tileSongs(
        library: MusicLibrary, background: AppBackgroundState = AppBackgroundFlag.flag
    ) async -> [LibrarySection: [Song]]? {
        guard await background.waitUntilCleared(),
              let reader = PlaybackCatalogAccess.reader(for: library) else { return nil }
        do {
            let ids = try await reader.read { catalog -> [String: [String]] in
                [
                    LibrarySection.musicVideos.rawValue: try catalog.firstMusicVideoIDs(limit: 3),
                    LibrarySection.spokenWord.rawValue: try catalog.firstSongIDs(LibrarySongScope(kinds: [.spokenWord]), limit: 3),
                    LibrarySection.ambient.rawValue: try catalog.firstSongIDs(LibrarySongScope(kinds: [.ambient]), limit: 3),
                ]
            }
            // 流派入口:头三个流派各自代表歌里第一首还在的(同 `previewGenreSongs`;代表歌按
            // `genreRepresentativeSongIDs`,与内存里的流派索引同一套挑法)。
            let genreCandidates = try await reader.read { catalog -> [[String]] in
                let first = try catalog.firstGenreIDs(limit: 3)
                let representatives = try catalog.genreRepresentativeSongIDs(genreIDs: Set(first))
                return first.map { representatives[$0] ?? [] }
            }
            let wanted = Set(ids.values.joined()).union(genreCandidates.joined())
            let songs = try await reader.songsChunked(ids: Array(wanted), scope: .visible)
            let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var tiles: [LibrarySection: [Song]] = [:]
            for (raw, sectionIDs) in ids {
                guard let section = LibrarySection(rawValue: raw) else { continue }
                tiles[section] = sectionIDs.compactMap { byID[$0] }
            }
            tiles[.genres] = genreCandidates.compactMap { candidates in candidates.lazy.compactMap { byID[$0] }.first }
            return tiles
        } catch {
            plog("📚 hub tile previews: catalog read failed (\(error))")
            return nil
        }
    }
}
