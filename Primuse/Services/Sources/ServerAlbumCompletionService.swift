import Foundation
import PrimuseKit

/// 统一解析播放页 / 菜单「转到专辑」的目录兜底专辑（Apple Music 目录曲或服务器在线搜索曲目），
/// 并在 `AlbumDetailView` 中将只收藏了几首歌到本地的服务器专辑自动补全为服务器上的整张完整专辑。
enum CatalogAlbumNavigation {
    @MainActor
    static func fallbackCatalogAlbum(
        for song: Song,
        in library: MusicLibrary,
        sources: [MusicSource]? = nil
    ) -> Album? {
        if let apple = AppServices.shared.appleMusicLibrary.catalogAlbum(forCatalogOnlySong: song) {
            return apple
        }
        let availableSources = sources ?? AppServices.shared.sourcesStore.sources
        return ServerAlbumCompletionService.catalogAlbum(
            forCatalogOnlySong: song,
            in: library,
            sources: availableSources
        )
    }

    static func isRemoteCatalogAlbum(_ albumID: String) -> Bool {
        AppleMusicCatalogAlbumIdentity.isCatalogAlbum(albumID)
            || ServerCatalogAlbumIdentity.isServerCatalogAlbum(albumID)
    }
}

/// 专辑页里资料库外补上的那几首标明出处：Apple Music 目录补的标 Apple Music，
/// 服务器整张补全的标那个音乐源自己的名字和图标。
struct CatalogTrackOrigin: Equatable, Sendable {
    let symbolName: String
    let name: String

    static let appleMusic = CatalogTrackOrigin(symbolName: "applelogo", name: "Apple Music")

    static func of(_ song: Song, source: MusicSource?) -> CatalogTrackOrigin {
        guard song.sourceID != AppleMusicLibraryService.systemSourceID else { return .appleMusic }
        guard let source else { return CatalogTrackOrigin(symbolName: "server.rack", name: "") }
        return CatalogTrackOrigin(symbolName: source.type.iconName, name: source.name)
    }
}

enum ServerAlbumCompletionService {
    @MainActor
    static func catalogAlbum(
        forCatalogOnlySong song: Song,
        in library: MusicLibrary,
        sources: [MusicSource]
    ) -> Album? {
        guard song.sourceID != AppleMusicLibraryService.systemSourceID else { return nil }
        let title = (song.albumTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty,
              let serverAlbumID = ServerCatalogAlbumIdentity.serverAlbumID(for: song),
              let source = sources.first(where: {
                  $0.id == song.sourceID && $0.isEnabled && !$0.isDeleted
              }),
              ServerCatalogAlbumIdentity.supportsRemoteAlbumCompletion(source.type) else {
            return nil
        }
        // 已入库的歌由 `library.linkedAlbum(for:)` 先命中，进入 `AlbumDetailView` 后走 `completeLibraryAlbum` 补齐。
        guard library.linkedAlbum(for: song) == nil else { return nil }
        return Album(
            id: ServerCatalogAlbumIdentity.albumID(sourceID: source.id, serverAlbumID: serverAlbumID),
            title: title,
            artistName: song.albumArtistName ?? song.artistName,
            year: song.year,
            genre: song.genre,
            coverArtPath: song.coverArtFileName,
            sourceID: source.id
        )
    }

    static func catalogAlbum(for hit: ServerSearchAlbumHit) -> Album {
        Album(
            id: ServerCatalogAlbumIdentity.albumID(sourceID: hit.sourceID, serverAlbumID: hit.albumID),
            title: hit.title,
            artistName: hit.artistName,
            year: hit.year,
            coverArtPath: hit.coverArtReference,
            songCount: hit.songCount ?? 0,
            sourceID: hit.sourceID
        )
    }

    @MainActor
    static func loadAlbumCompletion(
        album: Album,
        librarySongs: [Song],
        currentPlayingSong: Song?,
        library: MusicLibrary,
        sources: [MusicSource],
        sourceManager: SourceManager
    ) async -> (completion: AppleMusicAlbumCompletion?, finishedCatalogLoad: Bool) {
        if AppleMusicCatalogAlbumIdentity.isCatalogAlbum(album.id) {
            let completion = await AppServices.shared.appleMusicLibrary.catalogAlbumSongs(for: album)
            return (completion, true)
        }
        if let parsed = ServerCatalogAlbumIdentity.parse(album.id) {
            let completion = await fetchRemoteCatalogAlbum(
                sourceID: parsed.sourceID,
                serverAlbumID: parsed.serverAlbumID,
                library: library,
                sources: sources,
                sourceManager: sourceManager
            )
            return (completion, true)
        }
        guard !librarySongs.isEmpty else { return (nil, false) }
        if librarySongs.allSatisfy({ $0.sourceID == AppleMusicLibraryService.systemSourceID }) {
            let completion = await AppServices.shared.appleMusicLibrary.completeAlbum(
                librarySongs,
                title: album.title,
                artist: album.artistName
            )
            return (completion, false)
        }
        let completion = await completeLibraryServerAlbum(
            album: album,
            librarySongs: librarySongs,
            currentPlayingSong: currentPlayingSong,
            library: library,
            sources: sources,
            sourceManager: sourceManager
        )
        return (completion, false)
    }

    @MainActor
    private static func fetchRemoteCatalogAlbum(
        sourceID: String,
        serverAlbumID: String,
        library: MusicLibrary,
        sources: [MusicSource],
        sourceManager: SourceManager
    ) async -> AppleMusicAlbumCompletion? {
        guard !sourceManager.isSourceManuallyOffline(sourceID),
              let source = sources.first(where: { $0.id == sourceID && $0.isEnabled && !$0.isDeleted }),
              ServerCatalogAlbumIdentity.supportsRemoteAlbumCompletion(source.type) else {
            return nil
        }
        let resolved = await sourceManager.connectorForDirectoryBrowsing(fallback: source)
        guard let connector = resolved.connector as? any ServerAlbumSearchingConnector,
              let remote = try? await connector.fetchServerAlbumSongs(albumID: serverAlbumID),
              !remote.songs.isEmpty,
              !Task.isCancelled else {
            return nil
        }

        var seen = Set<String>()
        var catalogOnly = Set<String>()
        var songs: [Song] = []
        songs.reserveCapacity(remote.songs.count)

        for track in remote.songs {
            if let local = library.visibleSong(id: track.id) {
                if seen.insert(local.id).inserted { songs.append(local) }
            } else if seen.insert(track.id).inserted {
                catalogOnly.insert(track.id)
                songs.append(track)
            }
        }
        guard !songs.isEmpty else { return nil }
        if let store = library.searchSources, !catalogOnly.isEmpty {
            library.searchFavorites.register(
                songs.lazy.filter { catalogOnly.contains($0.id) }, sources: store, likedOnServer: remote.likedOnServer
            )
        }
        return AppleMusicAlbumCompletion(songs: songs, catalogOnlySongIDs: catalogOnly)
    }

    @MainActor
    private static func completeLibraryServerAlbum(
        album: Album,
        librarySongs: [Song],
        currentPlayingSong: Song?,
        library: MusicLibrary,
        sources: [MusicSource],
        sourceManager: SourceManager
    ) async -> AppleMusicAlbumCompletion? {
        guard let firstSourceID = librarySongs.first?.sourceID,
              !firstSourceID.isEmpty,
              librarySongs.allSatisfy({ $0.sourceID == firstSourceID }),
              !sourceManager.isSourceManuallyOffline(firstSourceID),
              let source = sources.first(where: { $0.id == firstSourceID && $0.isEnabled && !$0.isDeleted }),
              ServerCatalogAlbumIdentity.supportsRemoteAlbumCompletion(source.type) else {
            return nil
        }
        let resolved = await sourceManager.connectorForDirectoryBrowsing(fallback: source)
        guard let connector = resolved.connector as? any ServerAlbumSearchingConnector else {
            return nil
        }

        var candidateAlbumID = librarySongs.lazy.compactMap(ServerCatalogAlbumIdentity.serverAlbumID(for:)).first
        if candidateAlbumID == nil,
           let current = currentPlayingSong,
           current.sourceID == firstSourceID,
           let currentTitle = current.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           currentTitle.caseInsensitiveCompare(album.title) == .orderedSame {
            candidateAlbumID = ServerCatalogAlbumIdentity.serverAlbumID(for: current)
        }
        guard let serverAlbumID = candidateAlbumID,
              let serverAlbum = try? await connector.fetchServerAlbumSongs(albumID: serverAlbumID),
              !serverAlbum.songs.isEmpty,
              !Task.isCancelled else {
            return nil
        }
        let remoteTracks = serverAlbum.songs

        var localByID: [String: Song] = [:]
        var localByPathKey: [String: Song] = [:]
        for song in librarySongs {
            localByID[song.id] = song
            localByPathKey[ServerSearchResultDeduplicator.sourcePathKey(sourceID: song.sourceID, filePath: song.filePath)] = song
        }

        var seen = Set<String>()
        var catalogOnly = Set<String>()
        var merged: [Song] = []
        merged.reserveCapacity(max(remoteTracks.count, librarySongs.count))

        for remote in remoteTracks {
            let pathKey = ServerSearchResultDeduplicator.sourcePathKey(sourceID: remote.sourceID, filePath: remote.filePath)
            if let local = localByID[remote.id] ?? localByPathKey[pathKey] ?? library.visibleSong(id: remote.id) {
                if seen.insert(local.id).inserted {
                    merged.append(local)
                }
            } else if seen.insert(remote.id).inserted {
                catalogOnly.insert(remote.id)
                merged.append(remote)
            }
        }

        guard !catalogOnly.isEmpty || merged.count > librarySongs.count else { return nil }
        if let store = library.searchSources, !catalogOnly.isEmpty {
            library.searchFavorites.register(
                merged.lazy.filter { catalogOnly.contains($0.id) }, sources: store, likedOnServer: serverAlbum.likedOnServer
            )
        }

        for remainingLocal in librarySongs where seen.insert(remainingLocal.id).inserted {
            merged.append(remainingLocal)
        }

        plog("💿 Server album completed '\(album.title)' local=\(librarySongs.count) server=\(remoteTracks.count) added=\(catalogOnly.count)")
        return AppleMusicAlbumCompletion(songs: merged, catalogOnlySongIDs: catalogOnly)
    }
}
