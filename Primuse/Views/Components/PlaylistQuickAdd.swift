import SwiftUI
import PrimuseKit

/// 右键「添加到歌单」直接展开的那几个歌单(同 Spotify):本地能手动加歌的歌单按歌单页的排序列前
/// `localLimit` 个,多出来的去「其他歌单…」那张表里挑;这批歌都来自同一台支持追加的服务器时,
/// 再列它上面的歌单。「我喜欢」不在里面,菜单里另有「喜欢」。
@MainActor
struct PlaylistQuickAddTargets {
    static let localLimit = 25

    let local: [Playlist]
    let hasMoreLocal: Bool
    let server: [Playlist]
    /// 服务器歌单那一组的标题(服务器名)。
    let serverTitle: String?

    static func make(
        songs: [Song],
        library: MusicLibrary,
        sourcesStore: SourcesStore?,
        sourceManager: SourceManager?,
        order: PlaylistListOrder = .resolved(UserDefaults.standard.string(forKey: PlaylistListOrder.storageKey) ?? "")
    ) -> Self {
        let editable = library.playlists.filter {
            $0.allowsManualSongMembership && !$0.isDeleted && $0.id != MusicLibrary.likedSongsPlaylistID
        }
        let sorted = order.sorted(editable) { library.songCount(forPlaylist: $0) }
        var server: [Playlist] = []
        var serverTitle: String?
        if let sourcesStore, sourceManager != nil, !songs.isEmpty {
            server = ServerPlaylistAppendService.targets(for: songs, library: library, sourcesStore: sourcesStore)
            serverTitle = ServerPlaylistAppendService.source(for: songs, sourcesStore: sourcesStore)?.name
        }
        return Self(
            local: Array(sorted.prefix(localLimit)),
            hasMoreLocal: sorted.count > localLimit,
            server: server,
            serverTitle: serverTitle
        )
    }
}

/// 多选时直接加进某个歌单:页面登记批量动作时一并给(`SongBatchCommandHandler.quickAdd`)。
@MainActor
struct SongBatchQuickAdd {
    let library: MusicLibrary
    let add: @MainActor (Playlist) -> Void
}

/// 从菜单、拖放直接加进歌单,加完在底部说一句。
@MainActor
enum PlaylistQuickAdd {
    static let toastKey = "playlistQuickAdd"

    /// 加进本地歌单(含「我喜欢」);已经在里面的歌不重复加。
    static func add(songIDs: [String], to playlist: Playlist, library: MusicLibrary) {
        guard !songIDs.isEmpty else { return }
        library.add(songIDs: songIDs, toPlaylist: playlist.id)
        announceAdded(to: playlist.name)
    }

    /// 新建一个歌单并把这些歌加进去。名字是空白时不建。
    @discardableResult
    static func createPlaylist(named name: String, adding songIDs: [String], library: MusicLibrary) -> Playlist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let playlist = library.createPlaylist(name: trimmed)
        if !songIDs.isEmpty { library.add(songIDs: songIDs, toPlaylist: playlist.id) }
        announceAdded(to: playlist.name)
        return playlist
    }

    /// 服务器上的歌单:等服务器确认才算加上;对不上的、失败的也说一句。
    static func addToServer(
        _ songs: [Song],
        playlist: Playlist,
        library: MusicLibrary,
        sourcesStore: SourcesStore,
        sourceManager: SourceManager
    ) {
        guard !songs.isEmpty else { return }
        Task { @MainActor in
            do {
                let skipped = try await ServerPlaylistAppendService.append(
                    songs,
                    toMirrorPlaylist: playlist.id,
                    library: library,
                    sourcesStore: sourcesStore,
                    sourceManager: sourceManager
                )
                if skipped == 0 {
                    announceAdded(to: playlist.name)
                } else {
                    PMToastPresenter.shared.show(PMToastItem(
                        key: toastKey,
                        message: String(
                            format: String(localized: "server_playlist_append_partial_message %lld %lld"),
                            songs.count - skipped, skipped
                        ),
                        systemImage: "exclamationmark.circle"
                    ))
                }
            } catch is CancellationError {
            } catch {
                PMToastPresenter.shared.show(PMToastItem(
                    key: toastKey,
                    message: String(
                        format: String(localized: "playlist_quick_add_failed_format"),
                        playlist.name, error.localizedDescription
                    ),
                    systemImage: "exclamationmark.triangle.fill",
                    tone: .error
                ))
            }
        }
    }

    static func announceAdded(to playlistName: String) {
        PMToastPresenter.shared.show(PMToastItem(
            key: toastKey,
            message: String(format: String(localized: "playlist_quick_added_format"), playlistName),
            systemImage: "text.badge.checkmark"
        ))
    }
}
