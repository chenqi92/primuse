import Foundation
import PrimuseKit

extension MusicLibrary {
    /// 目录里的可见流派列表与每个流派的代表歌曲(同步版 `catalogGenres()` 与异步版 `loadCatalogGenres()` 共用)。
    /// `strict`:读失败时抛出(异步版据此保留上一次的好结果);否则同旧写法,失败当作没有。
    nonisolated static func catalogGenreList(in catalog: LibraryCatalog, strict: Bool) throws -> [LibraryGenre] {
        let genres: [LibraryGenre]
        let representatives: [String: [String]]
        if strict {
            genres = try catalog.genres()
            representatives = try catalog.genreRepresentativeSongIDs()
        } else {
            guard let read = try? catalog.genres() else { return [] }
            genres = read
            representatives = (try? catalog.genreRepresentativeSongIDs()) ?? [:]
        }
        return genres.map { genre in
            LibraryGenre(
                id: genre.id,
                name: genre.name,
                songCount: genre.songCount,
                albumCount: genre.albumCount,
                representativeSongIDs: representatives[genre.id] ?? []
            )
        }
    }

    /// 在主线程外读流派(两条整库聚合查询)。目录此刻不可读或查询失败时抛出,不返回空表。
    func loadCatalogGenres() async throws -> [LibraryGenre] {
        guard let host = catalogHost, host.mirror.caughtUpCatalog != nil else {
            throw LibraryCatalogReaderError.unavailable
        }
        return try await host.reader.read { catalog in
            try Self.catalogGenreList(in: catalog, strict: true)
        }
    }
}
