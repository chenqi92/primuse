import SwiftUI
import PrimuseKit

/// 紧凑头部只剩封面旁的一列可用。按按钮的实际宽度选择排法，避免操作行撑宽下方的整张歌单。
struct PlaylistHeaderActions: View {
    let canPlay: Bool
    let favorite: LibraryDetailFavoriteToggle
    let downloading: Bool?
    let play: () -> Void
    let shuffle: () -> Void
    let download: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                playbackButtons(showTitle: true)
                libraryButtons
            }
            HStack(spacing: 6) {
                playbackButtons(showTitle: false)
                libraryButtons
            }
            .environment(\.libraryDetailActionCompact, true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { playbackButtons(showTitle: false) }
                HStack(spacing: 6) { libraryButtons }
            }
            .environment(\.libraryDetailActionCompact, true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func playbackButtons(showTitle: Bool) -> some View {
        LibraryDetailActionButton(
            title: "play_all", systemImage: "play.fill", emphasized: true, onArtwork: false,
            fillsWidth: true, form: showTitle ? .capsule : .iconCapsule, disabled: !canPlay, action: play
        )
        .frame(minWidth: 48)
        LibraryDetailActionButton(
            title: "shuffle", systemImage: "shuffle", onArtwork: false,
            form: .circle, disabled: !canPlay, action: shuffle
        )
    }

    @ViewBuilder
    private var libraryButtons: some View {
        LibraryDetailActionButton(
            title: favorite.isLiked ? "library_favorite_unlike" : "library_favorite_like",
            systemImage: LikeSymbolStyle.current.symbol(isLiked: favorite.isLiked),
            onArtwork: false, form: .circle, disabled: false
        ) {
            PMHaptics.likeToggled(isLiked: !favorite.isLiked)
            favorite.toggle()
        }
        .accessibilityAddTraits(favorite.isLiked ? .isSelected : [])
        .accessibilityIdentifier("playlistDetail.favorite")
        if let downloading {
            LibraryDetailActionButton(
                title: downloading ? "offline_download_stop" : "offline_download",
                systemImage: downloading ? "stop.circle" : "arrow.down.circle",
                onArtwork: false, form: .circle, disabled: false, action: download
            )
            .accessibilityIdentifier("playlistDetail.download")
        }
    }
}

/// 歌单页上对整张歌单做的事(播放、排队、下载、导出、刮削)。列表一次只列前 `LibraryScale.maxMaterializedRows` 首;
/// 歌单比这还大时,播放与排队按成员 id、导出分批写文件,不默默只管前 5,000 首。下载与刮削一次只接一份歌曲数组,仍按列表这一段。
extension PlaylistDetailView {
    /// 歌单是不是比一批的上限还大。
    var exceedsMaterializationLimit: Bool {
        library.playlistMemberIDs(playlist.id).count > LibraryScale.maxMaterializedRows
    }

    /// 导出歌单文件:没超过上限时就是眼前这一列(按看到的顺序);超过时分批读全部可见成员(歌单顺序)逐批写进文件,
    /// 不把整张歌单装进数组。读不出来时导出失败并提示,不会导出一份缺了后半的文件。
    func exportedFile(of target: Playlist, format: PlaylistExporter.Format) throws -> URL {
        if format == .csv { return try exportedCSV(of: target) }
        guard exceedsMaterializationLimit else {
            return try PlaylistExporter.export(playlist: target, songs: songs, format: format, sourcesStore: sourcesStore)
        }
        let playlistID = playlist.id
        let library = library
        return try PlaylistExporter.export(playlist: target, format: format, sourcesStore: sourcesStore) { visit in
            library.forEachPlaylistSongBatch(playlistID, visit)
        }
    }

    /// CSV 连同置灰的占位一起写,先后同眼前这一列;ISRC 有才写(「不喜欢」里标记时记下的快照、占位带着的)。
    /// 歌单超过一批的上限时歌按歌单先后分批写,占位接在最后。
    private func exportedCSV(of target: Playlist) throws -> URL {
        let library = library
        let isrc: (String) -> String? = { library.dislikedSongSnapshot(songID: $0)?.isrc }
        guard exceedsMaterializationLimit else {
            let rows = orderedEntries.map { entry -> PlaylistCSVExport.Row in
                switch entry {
                case .song(let song): PlaylistExporter.csvRow(for: song, isrc: isrc(song.id))
                case .pending(let pending): PlaylistExporter.csvRow(for: pending)
                }
            }
            return try PlaylistExporter.exportCSV(playlist: target, rows: rows)
        }
        let playlistID = playlist.id
        let waiting = library.pendingCloudEntries(forPlaylist: playlistID)
        let pending = library.rawSongIDs(forPlaylist: playlistID)
            .compactMap { (library.pendingEntry(id: $0) ?? waiting[$0]).map(PlaylistExporter.csvRow(for:)) }
        return try PlaylistExporter.export(
            playlist: target, format: .csv, sourcesStore: sourcesStore, csvISRC: isrc, csvTrailingRows: pending
        ) { visit in
            library.forEachPlaylistSongBatch(playlistID, visit)
        }
    }

    func appendPlaylistToQueue() {
        guard exceedsMaterializationLimit else {
            player.appendToQueue(songs.filteredPlayable())
            return
        }
        player.appendPlaylistMembers(playlist.id, in: library)
    }

    func insertPlaylistNext() {
        guard exceedsMaterializationLimit else {
            _ = player.insertNextInQueue(songs.filteredPlayable())
            return
        }
        player.insertNextPlaylistMembers(playlist.id, in: library)
    }

    /// 整个歌单播放跳过「不喜欢」的歌(`WholeCollectionDislikePolicy`);「不喜欢的歌」这张歌单本身不跳。
    private var skippedDislikes: Set<String> {
        playlist.id == MusicLibrary.dislikedSongsPlaylistID ? [] : library.dislikedSongIDs
    }

    func playAll(shuffled: Bool = false) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .playlist, id: playlist.id) else { return }
        if exceedsMaterializationLimit {
            guard player.playPlaylistMembers(playlist.id, in: library, shuffled: shuffled) else { return }
            SiriMediaInteractionDonor.donate(.playlist(id: playlist.id), shuffled: shuffled)
            return
        }
        let playable = songs.filteredPlayable().skippingDisliked(skippedDislikes)
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        guard !queue.isEmpty else { return }
        if shuffled { player.shuffleEnabled = true }
        SiriMediaInteractionDonor.donate(.playlist(id: playlist.id), shuffled: shuffled)
        Task { await player.play(queue: queue, startingAt: 0, startsAtChosenSong: shuffled, recentItem: .init(kind: .playlist, entityID: playlist.id)) }
    }

    func playSong(_ song: Song) {
        guard NavigationTransitionPlaybackGate.allowsPlayback(for: .playlist, id: playlist.id) else { return }
        if exceedsMaterializationLimit {
            let ids = library.playlistMemberIDs(playlist.id).skippingDisliked(skippedDislikes, keeping: song.id)
            guard let index = ids.firstIndex(of: song.id) else { return }
            SiriMediaInteractionDonor.donate(.playlist(id: playlist.id), shuffled: false)
            Task {
                await player.play(
                    queueIDs: ids, startingAt: index, order: .rotatedToStart, playableOnly: false,
                    recentItem: .init(kind: .playlist, entityID: playlist.id)
                )
            }
            return
        }
        let queue = songs.filteredPlayable().skippingDisliked(skippedDislikes, keeping: song.id)
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        // 从歌单里点一首也是在放这个歌单, 捐歌单而不是这一首。
        SiriMediaInteractionDonor.donate(.playlist(id: playlist.id), shuffled: false)
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true, recentItem: .init(kind: .playlist, entityID: playlist.id)) }
    }
}

extension PlaylistDetailView {
    @ViewBuilder
    var playlistAddSongsButton: some View {
        if PlaylistSongAdditionTarget.resolve(currentPlaylist, sources: sourcesStore.sources) != nil {
            #if os(macOS)
            MacControlIconButton(systemImage: "plus", help: "add_to_playlist") { showsSongPicker = true }
                .accessibilityIdentifier("playlistDetail.addSongs")
            #else
            Button { showsSongPicker = true } label: {
                Label("add_to_playlist", systemImage: "plus.circle.fill")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal)
            .accessibilityIdentifier("playlistDetail.addSongs")
            #endif
        }
    }
}
