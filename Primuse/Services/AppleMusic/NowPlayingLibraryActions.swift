import Foundation
import Observation
import PrimuseKit
import SwiftUI

@MainActor
@Observable
final class NowPlayingLibraryActions {
    enum Action {
        case like(Bool)
        case addToPlaylist
    }

    private(set) var pendingSong: Song?
    var playlistSong: Song?
    var failureMessage: String?
    private(set) var failureTitle = ""
    var isBusy: Bool { pendingSong != nil }

    @ObservationIgnored
    private let resolveSong: @MainActor (Song) async throws -> Song
    @ObservationIgnored
    private let likeCatalogSong: @MainActor (Song) async throws -> Void
    @ObservationIgnored
    private let setSearchFavorite: @MainActor (MusicSource, String, Bool) async throws -> Song?
    @ObservationIgnored
    private let readFavorites: @MainActor (MusicSource) async throws -> ServerFavoriteSnapshot?

    init(
        resolveSong: @escaping @MainActor (Song) async throws -> Song = {
            try await AppServices.shared.appleMusicLibrary.resolveLibraryActionSong($0)
        },
        likeCatalogSong: @escaping @MainActor (Song) async throws -> Void = {
            try await AppServices.shared.appleMusicLibrary.likeCatalogSongOnceSynced($0)
        },
        setSearchFavorite: @escaping @MainActor (MusicSource, String, Bool) async throws -> Song? = {
            try await AppServices.shared.sourceManager.setSearchFavorite(source: $0, itemID: $1, desired: $2)
        },
        readFavorites: @escaping @MainActor (MusicSource) async throws -> ServerFavoriteSnapshot? = {
            try await AppServices.shared.sourceManager.fetchServerFavorites(for: $0)
        }
    ) {
        self.resolveSong = resolveSong
        self.likeCatalogSong = likeCatalogSong
        self.setSearchFavorite = setSearchFavorite
        self.readFavorites = readFavorites
    }

    /// The intent and target belong to the tap, even if playback advances while the song is saved.
    @discardableResult
    func perform(_ action: Action, song: Song, library: MusicLibrary) async -> Bool {
        guard !isBusy else { return false }
        pendingSong = song
        failureMessage = nil
        switch action {
        case .like(let desired):
            failureTitle = String(localized: desired ? "a11y_like" : "a11y_unlike")
        case .addToPlaylist:
            failureTitle = String(localized: "add_to_playlist")
        }
        defer { pendingSong = nil }
        do {
            try Task.checkCancellation()
            if case .like(let desired) = action,
               song.sourceID == AppleMusicLibraryService.systemSourceID,
               library.song(id: await AppServices.shared.appleMusicLibrary.settledCanonicalLibrarySong(for: song).id) == nil {
                // 还不在曲库的目录歌：喜欢不等同步，Apple Music 收下就算数；还在等同步时再点一下就是取消。
                if desired {
                    try await likeCatalogSong(song)
                } else {
                    AppServices.shared.appleMusicLibrary.cancelPendingLike(for: song)
                }
                return true
            }
            if case .like(let desired) = action,
               let target = library.searchFavorites.target(for: song, library: library) {
                try await library.searchFavorites.setLiked(
                    desired, target: target, song: song, library: library, readFavorites: readFavorites, send: setSearchFavorite
                )
                return true
            }
            let resolved = try await resolveSong(song)
            try Task.checkCancellation()
            guard let saved = library.song(id: resolved.id) else {
                throw AppleMusicLibraryService.CatalogSaveError.notSynced
            }
            switch action {
            case .like(let desired):
                library.setLiked(songID: saved.id, isLiked: desired, propagatesServerMutation: true)
            case .addToPlaylist:
                playlistSong = saved
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            if !Task.isCancelled, (error as? URLError)?.code != .cancelled {
                failureMessage = SourceErrorPresentation.userFacingDescription(error)
            }
            return false
        }
    }

    /// Like state of the song on screen. An Apple Music catalog song is liked through its
    /// library row once it has one, so ask about that row rather than the projected id.
    static func isLiked(_ song: Song, library: MusicLibrary) -> Bool {
        let appleMusic = AppServices.shared.appleMusicLibrary
        let canonical = appleMusic.canonicalLibrarySong(for: song)
        return library.isLiked(songID: canonical.id) || appleMusic.hasPendingLike(for: song)
            || library.searchFavorites.isLiked(song.id, library: library)
    }

    /// The library row a like can be written to right away: the song itself, or the synced
    /// library row of an Apple Music catalog song. nil while the song still has to be saved.
    static func libraryRowID(for song: Song, library: MusicLibrary) -> String? {
        let canonical = AppServices.shared.appleMusicLibrary.canonicalLibrarySong(for: song)
        return library.song(id: canonical.id) == nil ? nil : canonical.id
    }

    static func locationSongID(for song: Song, library: MusicLibrary) -> String {
        if library.song(id: song.id) != nil { return song.id }
        guard song.sourceID == AppleMusicLibraryService.systemSourceID else { return song.id }
        return AppServices.shared.appleMusicLibrary.canonicalLibrarySong(for: song).id
    }
}

struct ShowCurrentSongInLibraryButton: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(\.openLibraryDestination) private var openLibraryDestination

    static func visibleSongID(for song: Song, library: MusicLibrary) -> String? {
        // 这个子视图在菜单快照内单独观察曲库。普通歌曲只关心入库、移除与来源显隐，
        // 避免后台给别的歌更新标签也刷新已展开的菜单。Apple Music 仍需解析目录歌对应的资料库行。
        let id = song.sourceID == AppleMusicLibraryService.systemSourceID
            ? NowPlayingLibraryActions.locationSongID(for: song, library: library) : song.id
        _ = library.catalogHost?.revisions.membership
        return library.containsVisibleSong(id: id) ? id : nil
    }

    private var shownSongID: String? {
        guard openLibraryDestination != nil, !player.isLiveRadio, !player.currentItemIsSpokenWord,
              let song = player.currentSong else { return nil }
        return Self.visibleSongID(for: song, library: library)
    }

    var body: some View {
        // 扫描进来一批新歌、这首换了标签或封面，要去的还是同一首，展开的菜单不跟着重建。
        StableMenuContent(shownSongID) { songID in
            if let songID {
                Button {
                    openLibraryDestination?(.song(songID))
                } label: {
                    Label("show_in_library", systemImage: "music.note.list")
                }
                .accessibilityIdentifier("nowPlaying.showInLibrary")
            }
        }
    }
}

extension View {
    /// 播放页、迷你条上「喜欢」「加入歌单」没做成时说明原因(Apple Music 歌加进资料库失败等)。
    func nowPlayingLibraryActionAlert(_ actions: NowPlayingLibraryActions) -> some View {
        alert(actions.failureTitle, isPresented: Binding(
            get: { actions.failureMessage != nil },
            set: { if !$0 { actions.failureMessage = nil } }
        )) {
            Button("done", role: .cancel) {}
        } message: {
            Text(verbatim: actions.failureMessage ?? "")
        }
    }
}

#if os(macOS)
@MainActor
@Observable
final class SongLibraryNavigation {
    static let shared = SongLibraryNavigation()
    var pending: SongLibraryLocationRequest?
}
#endif
