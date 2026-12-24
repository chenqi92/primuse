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

/// 流派详情页的内容(`MusicLibrary.genreContentsOffTheMain`)。
struct GenreContents: Sendable {
    /// 全部可见歌曲,库内顺序,不截断。
    var songIDs: [String] = [] // crash-pattern: allow song-id-collection-property 正打开的那一个流派的歌,只存 id,离开页面就放掉
    /// 这些歌所在的专辑:新的年份在前,同年按标题。
    var albums: [Album] = []
    /// 头图封面墙用的,由页面挑好。
    var wallSongs: [Song] = [] // crash-pattern: allow library-array-property 每张专辑取一首,至多 24 首(CoverWallLayoutPolicy.pool)
}

extension MusicLibrary {
    /// 流派详情页的歌(只读 id)与专辑,一次在主线程外读完:视图 body 里不能同步读(理由同 `albumSongsOffTheMain`)。
    /// nil:目录此刻答不了、没读出来,或者任务取消了(不是「这个流派是空的」);没开目录时是空的。
    func genreContentsOffTheMain(_ genreID: String) async -> GenreContents? {
        guard catalogHost != nil else { return GenreContents() }
        guard let reader = readableCatalogReader else { return nil }
        let page = LibraryScale.maxMaterializedRows
        do {
            var contents = try await reader.readCancellable { catalog, cancellation in
                var read = GenreContents()
                var seen = Set<String>()
                var albumIDs: [String] = []
                let rowids = Array(try catalog.genreSongRowList(genreID: genreID).rowids)
                for start in stride(from: 0, to: rowids.count, by: page) {
                    try cancellation.check()
                    let slice = Array(rowids[start..<min(rowids.count, start + page)])
                    read.songIDs += try catalog.songIDs(atRowids: slice).compactMap { $0 }
                    for raw in try catalog.albumIDs(atRowids: slice) {
                        guard let albumID = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !albumID.isEmpty, seen.insert(albumID).inserted else { continue }
                        albumIDs.append(albumID)
                    }
                }
                for start in stride(from: 0, to: albumIDs.count, by: page) {
                    try cancellation.check()
                    read.albums += try catalog.albums(visibleIDs: albumIDs[start..<min(albumIDs.count, start + page)])
                }
                read.albums.sort { lhs, rhs in
                    let lhsYear = lhs.year ?? Int.min
                    let rhsYear = rhs.year ?? Int.min
                    if lhsYear != rhsYear { return lhsYear > rhsYear }
                    return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
                }
                return read
            }
            guard !deviceLocalExcludedSongIdentities.isEmpty else { return contents }
            // 本机移除的歌目录里可能还有,要按整首歌的身份筛:一段一段读,只留下 id。
            var visible: [String] = []
            for start in stride(from: 0, to: contents.songIDs.count, by: page) {
                let slice = Array(contents.songIDs[start..<min(contents.songIDs.count, start + page)])
                guard !Task.isCancelled, let songs = await visibleSongsOffTheMain(ids: slice) else { return nil }
                visible += songs.map(\.id)
            }
            contents.songIDs = visible
            return contents
        } catch {
            if !(error is CancellationError) { noteCatalogByIDReadFailure(error) }
            return nil
        }
    }
}
