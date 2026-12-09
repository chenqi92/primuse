import Foundation
import PrimuseKit
import SwiftUI

struct NowPlayingSongLinkIdentity: Equatable, Sendable {
    let songID: String
    let albumID: String?
    let albumTitle: String?
    let albumArtistName: String?
    let artistName: String?
    let sourceArtistNames: [String]?

    init?(song: Song?) {
        guard let song else { return nil }
        songID = song.id
        albumID = song.albumID
        albumTitle = song.albumTitle
        albumArtistName = song.albumArtistName
        artistName = song.artistName
        sourceArtistNames = song.sourceArtistNames
    }
}

struct NowPlayingResolvedSongLinks: Equatable, Sendable {
    var identity: NowPlayingSongLinkIdentity?
    var artists: [Artist] = []
    var album: Album?
}

extension View {
    func nowPlayingResolvedSongLinks(
        _ links: Binding<NowPlayingResolvedSongLinks>,
        song: Song?,
        in library: MusicLibrary
    ) -> some View {
        modifier(NowPlayingResolvedSongLinksModifier(links: links, song: song, library: library))
    }
}

private struct NowPlayingResolvedSongLinksModifier: ViewModifier {
    @Binding var links: NowPlayingResolvedSongLinks
    let song: Song?
    let library: MusicLibrary

    func body(content: Content) -> some View {
        let identity = NowPlayingSongLinkIdentity(song: song)
        content.task(id: identity) {
            guard library.catalogHost != nil else { return }
            guard let song, let identity else {
                if links.identity != nil { links = NowPlayingResolvedSongLinks() }
                return
            }
            guard links.identity != identity else { return }
            let resolved = await library.linkedMetadataEntitiesOffMainActor(for: song)
            guard !Task.isCancelled else { return }
            let next = NowPlayingResolvedSongLinks(
                identity: identity,
                artists: resolved.artists,
                album: resolved.album
            )
            if links != next { links = next }
        }
    }
}

extension MusicLibrary {
    /// Resolve a playing song back to the library entities used by the detail
    /// screens. Older scans may not have persisted artistID/albumID, so retain a
    /// normalized-name fallback instead of silently hiding links.
    /// 播放页、迷你条的「前往艺人」都走这里。
    func linkedArtists(for song: Song) -> [Artist] {
        func byID(_ name: String) -> Artist? {
            visibleArtist(id: MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey(name)))
        }
        var artists: [Artist] = []
        for name in artistNames(for: song) {
            if let artist = byID(name) ?? visibleArtist(named: name) {
                artists.append(artist)
            } else {
                artists += ArtistLinkResolutionPolicy.fallbackPieces(of: name).compactMap(byID)
            }
        }
        var seen = Set<String>()
        return artists.filter { seen.insert($0.id).inserted }
    }

    /// 播放页、迷你条的「前往专辑」都走这里。
    func linkedAlbum(for song: Song) -> Album? {
        if let albumID = song.albumID,
           let album = visibleAlbum(id: albumID) {
            return album
        }
        let albumTitle = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !albumTitle.isEmpty else { return nil }
        let artistName = (song.albumArtistName ?? artistNames(for: song).first)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return visibleAlbum(titled: albumTitle, artistName: artistName)
    }

    /// 在主线程外通过 `LibraryCatalogReader` 解析播放曲目关联的艺人与专辑,避免 `NowPlayingView.body`
    /// 在后台入库/分组锁竞争期间在 `@MainActor` 同步查 SQLite(`PM-R0AFH5` diagnostic-04..07)。
    func linkedMetadataEntitiesOffMainActor(for song: Song) async -> (artists: [Artist], album: Album?) {
        guard let reader = readableCatalogReader else {
            if catalogHost == nil {
                return (linkedArtists(for: song), linkedAlbum(for: song))
            }
            return ([], nil)
        }
        let names = artistNames(for: song)
        let albumID = song.albumID
        let albumTitle = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let albumArtist = (song.albumArtistName ?? names.first)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            return try await reader.read { catalog in
                func byID(_ name: String) throws -> Artist? {
                    try catalog.visibleArtist(id: MusicLibrary.hashID(ArtistIdentityPolicy.groupingKey(name)))
                }
                var resolvedArtists: [Artist] = []
                for name in names {
                    if let hit = try byID(name) {
                        resolvedArtists.append(hit)
                    } else if let hit = try catalog.visibleArtistCandidates(named: name).first(where: {
                        $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                    }) {
                        resolvedArtists.append(hit)
                    } else {
                        for piece in ArtistLinkResolutionPolicy.fallbackPieces(of: name) {
                            if let hit = try byID(piece) {
                                resolvedArtists.append(hit)
                            }
                        }
                    }
                }
                var seen = Set<String>()
                let uniqueArtists = resolvedArtists.filter { seen.insert($0.id).inserted }

                var resolvedAlbum: Album?
                if let albumID {
                    resolvedAlbum = try catalog.visibleAlbum(id: albumID)
                }
                if resolvedAlbum == nil, !albumTitle.isEmpty {
                    resolvedAlbum = try catalog.visibleAlbumCandidates(titled: albumTitle).first { candidate in
                        let titleMatches = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
                            .localizedCaseInsensitiveCompare(albumTitle) == .orderedSame
                        let candidateArtist = candidate.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let artistMatches = albumArtist.isEmpty || candidateArtist.isEmpty
                            || candidateArtist.localizedCaseInsensitiveCompare(albumArtist) == .orderedSame
                        return titleMatches && artistMatches
                    }
                }
                return (uniqueArtists, resolvedAlbum)
            }
        } catch {
            return ([], nil)
        }
    }
}
