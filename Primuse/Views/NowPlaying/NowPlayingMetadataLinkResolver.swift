import Foundation
import PrimuseKit
import SwiftUI

struct NowPlayingSongLinkIdentity: Equatable, Sendable {
    let songID: String
    let albumID: String?
    let albumTitle: String?
    let albumVersion: String?
    let albumArtistName: String?
    let artistName: String?
    let sourceArtistNames: [String]?

    init?(song: Song?) {
        guard let song else { return nil }
        songID = song.id
        albumID = song.albumID
        albumTitle = song.albumTitle
        albumVersion = song.albumVersion
        albumArtistName = song.albumArtistName
        artistName = song.artistName
        sourceArtistNames = song.sourceArtistNames
    }
}

struct NowPlayingSongLinkTaskKey: Equatable, Sendable {
    let identity: NowPlayingSongLinkIdentity?
    let hasCatalogHost: Bool
    let isCatalogReadable: Bool
    let visibleAlbumsRevision: Int
    let visibleSongsRevision: Int
    let catalogAlbumsRevision: UInt64
    let catalogArtistsRevision: UInt64
    let catalogEverythingRevision: UInt64

    @MainActor
    init(song: Song?, library: MusicLibrary) {
        identity = NowPlayingSongLinkIdentity(song: song)
        let host = library.catalogHost
        let revisions = host?.revisions
        hasCatalogHost = host != nil
        isCatalogReadable = revisions?.isReadable == true
        visibleAlbumsRevision = library.visibleAlbumsRevision
        visibleSongsRevision = library.visibleSongCollectionRevision
        catalogAlbumsRevision = revisions?.albums ?? 0
        catalogArtistsRevision = revisions?.artists ?? 0
        catalogEverythingRevision = revisions?.everything ?? 0
    }
}

struct NowPlayingResolvedSongLinks: Equatable, Sendable {
    var identity: NowPlayingSongLinkIdentity?
    var artists: [Artist] = []
    var album: Album?
}

extension NowPlayingResolvedSongLinks {
    /// 这首歌查到的艺人。它的标签刚换过、新的还没查回来时先给上一次查到的：拿掉再放回来，「前往艺人」会闪一下，
    /// 开着的菜单也跟着重建两遍。换了一首就不认。
    func knownArtists(for song: Song) -> [Artist] {
        identity?.songID == song.id ? artists : []
    }

    /// 这首歌查到的专辑，同 `knownArtists(for:)`。
    func knownAlbum(for song: Song) -> Album? {
        identity?.songID == song.id ? album : nil
    }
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
    @State private var lastResolvedKey: NowPlayingSongLinkTaskKey?

    func body(content: Content) -> some View {
        let taskKey = NowPlayingSongLinkTaskKey(song: song, library: library)
        content.task(id: taskKey) {
            guard let song, let identity = taskKey.identity else {
                lastResolvedKey = taskKey
                if links != NowPlayingResolvedSongLinks() { links = NowPlayingResolvedSongLinks() }
                return
            }
            guard taskKey.hasCatalogHost else {
                lastResolvedKey = taskKey
                let next = NowPlayingResolvedSongLinks(
                    identity: identity,
                    artists: library.linkedArtists(for: song),
                    album: library.linkedAlbum(for: song)
                )
                if links != next { links = next }
                return
            }
            guard lastResolvedKey != taskKey else { return }
            guard let resolved = await library.untilTheCatalogAnswers({
                await library.linkedMetadataEntitiesWhenAvailable(for: song)
            }), !Task.isCancelled else {
                return
            }
            lastResolvedKey = taskKey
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
    /// 目录尚未就绪或正处于短暂不可读窗口时返回 `nil`,供调用方等待目录就绪后再落账,不把暂态未就绪锁死成「无专辑/无艺人」。
    func linkedMetadataEntitiesWhenAvailable(for song: Song) async -> (artists: [Artist], album: Album?)? {
        guard let reader = readableCatalogReader else {
            if catalogHost == nil {
                return (linkedArtists(for: song), linkedAlbum(for: song))
            }
            return nil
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
        } catch is LibraryCatalogReaderError {
            return nil
        } catch {
            return ([], nil)
        }
    }

    func linkedMetadataEntitiesOffMainActor(for song: Song) async -> (artists: [Artist], album: Album?) {
        await linkedMetadataEntitiesWhenAvailable(for: song) ?? ([], nil)
    }
}
