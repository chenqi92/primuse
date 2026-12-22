import SwiftUI
import PrimuseKit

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
        if PlaylistSongAdditionDraft.allows(currentPlaylist) {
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

struct PlaylistSongAdditionDraft {
    // crash-pattern: allow song-id-collection-property 当前目标歌单已有的成员，退出选歌界面即释放
    private(set) var existing: Set<String> = []
    // crash-pattern: allow song-id-collection-property 本次跨页勾选的顺序
    private(set) var ids: [String] = []
    private var sourceByID: [String: String] = [:]

    static func allows(_ playlist: Playlist?) -> Bool {
        guard let playlist, !playlist.isDeleted, !playlist.isPurged,
              playlist.allowsManualSongMembership, playlist.artistSelectionKey == nil else { return false }
        return playlist.id != MusicLibrary.likedSongsPlaylistID && !MusicLibrary.recordPlaylistIDs.contains(playlist.id)
    }

    mutating func updateExisting(_ members: Set<String>) {
        existing = members
        ids.removeAll { members.contains($0) }
        sourceByID = sourceByID.filter { !members.contains($0.key) }
    }

    func isSelected(_ id: String) -> Bool { sourceByID[id] != nil }

    mutating func toggle(_ song: Song) {
        guard !existing.contains(song.id) else { return }
        if sourceByID.removeValue(forKey: song.id) == nil {
            sourceByID[song.id] = song.sourceID
            ids.append(song.id)
        } else {
            ids.removeAll { $0 == song.id }
        }
    }

    /// 只复核这次勾选的 id。分页、搜索和同步都不能让没有出现在当前页的成员被移除。
    @MainActor
    func append(to playlistID: String, in library: MusicLibrary) async throws {
        guard !ids.isEmpty, Self.allows(library.playlist(id: playlistID)),
              let reader = library.readableCatalogReader else { throw LibraryCatalogReaderError.unavailable }
        let asked = ids
        let valid = try await reader.read { try $0.songIDs(asked, inScope: .visibleMusic) }
        try Task.checkCancellation()
        guard Self.allows(library.playlist(id: playlistID)) else { throw LibraryCatalogReaderError.unavailable }
        let disabled = library.disabledSourceIDs
        let additions = asked.filter { id in
            guard valid.contains(id), let source = sourceByID[id] else { return false }
            return !disabled.contains(source)
        }
        guard !additions.isEmpty else { throw LibraryCatalogReaderError.unavailable }
        library.add(songIDs: additions, toPlaylist: playlistID)
    }
}

struct PlaylistSongAdditionSheet: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    let playlistID: String
    @State private var draft = PlaylistSongAdditionDraft()
    @State private var search = ""
    @State private var ready = false
    @State private var saving = false
    @State private var failed = false

    private var target: Playlist? { library.playlist(id: playlistID) }

    var body: some View {
        layout
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .alert("status_unavailable", isPresented: $failed) { Button("ok") {} }
            .onChange(of: PlaylistSongAdditionDraft.allows(target), initial: true) { _, allowed in
                if !allowed { dismiss() }
            }
            .task(id: library.playlistContentVersion) {
                let members = library.rawSongIDs(forPlaylist: playlistID)
                let existing = await Task.detached(priority: .userInitiated) { Set(members) }.value
                guard !Task.isCancelled else { return }
                draft.updateExisting(existing)
                ready = true
            }
            .task(id: saving) {
                guard saving else { return }
                do {
                    try await draft.append(to: playlistID, in: library)
                    dismiss()
                } catch is CancellationError {
                } catch {
                    saving = false
                    failed = true
                }
            }
    }

    private var browser: some View {
        ArtistSelectionSongBrowser(
            library: library, artistID: nil, search: $search, libraryScope: .visibleMusic,
            selected: { draft.isSelected($0) }, alreadyIncluded: { draft.existing.contains($0) }
        ) { draft.toggle($0) }
        .disabled(!ready)
    }

    private var confirm: some View {
        Button {
            saving = true
        } label: {
            if saving { ProgressView().controlSize(.small) }
            else if draft.ids.isEmpty { Text("add") }
            else { Text(verbatim: String(format: String(localized: "ai_playlist_add_count_format"), draft.ids.count)) }
        }
        .disabled(draft.ids.isEmpty || !ready)
        .accessibilityIdentifier("playlistDetail.addSongs.confirm")
    }

    private var layout: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            MacSheetHeader(Text("add_to_playlist"), subtitle: Text(verbatim: target?.name ?? ""),
                           systemImage: "music.note.list", onClose: { dismiss() })
            browser.padding(.top, 12)
            MacSheetFooter {
                Button("cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .buttonStyle(MacSheetButtonStyle())
                confirm.keyboardShortcut(.defaultAction).buttonStyle(MacSheetButtonStyle(kind: .primary))
            }
        }
        .frame(minWidth: 500, idealWidth: 560, minHeight: 460, idealHeight: 620)
        .background(PMColor.bg)
        .tint(PMColor.brand)
        #else
        NavigationStack {
            browser
                .padding(.top, 8)
                .navigationTitle(target?.name ?? String(localized: "add_to_playlist"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { confirm }
                }
        }
        #endif
    }
}
