import SwiftUI
import PrimuseKit

struct AddToPlaylistSheet: View {
    let song: Song
    @Environment(MusicLibrary.self) private var library
    // 可选: 这张表也会从独立宿主(外接屏、菜单栏)里弹出, 那边未必注入了这两个。
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(\.dismiss) private var dismiss
    @AppStorage(RecentPlaylistTargetsPolicy.storageKey) private var recentTargetsRaw = "[]"
    @State private var showNewPlaylist = false
    @State private var query = ""
    @State private var newPlaylistName = ""
    @State private var appendingPlaylistID: String?
    @State private var appendErrorMessage: String?

    private func matchingPlaylists(_ playlists: [Playlist]) -> [Playlist] {
        guard let filter = LibraryFindPolicy.query(query) else { return playlists }
        return playlists.filter { LibraryFindPolicy.matches(filter, fields: [$0.name]) }
    }

    private var editablePlaylists: [Playlist] {
        library.playlists.filter { isEditablePlaylist($0.id) }
    }

    /// 这首歌所在服务器上的歌单。
    private var serverPlaylists: [Playlist] {
        guard let sourcesStore, sourceManager != nil else { return [] }
        return ServerPlaylistAppendService.targets(for: [song], library: library, sourcesStore: sourcesStore)
    }

    private var recentPlaylists: [Playlist] {
        guard LibraryFindPolicy.query(query) == nil else { return [] }
        let allTargets = editablePlaylists + serverPlaylists
        let ids = RecentPlaylistTargetsPolicy.decode(recentTargetsRaw)
        return RecentPlaylistTargetsPolicy.recentPlaylists(from: allTargets, recentIDs: ids, id: \.id)
    }

    private var serverSectionTitle: String {
        sourcesStore.flatMap { ServerPlaylistAppendService.source(for: [song], sourcesStore: $0)?.name }
            ?? String(localized: "playlist_kind_server_mirror")
    }

    private var appendErrorBinding: Binding<Bool> {
        Binding(
            get: { appendErrorMessage != nil },
            set: { if !$0 { appendErrorMessage = nil } }
        )
    }

    private var supportsServerRemoval: Bool {
        sourcesStore?.source(id: song.sourceID).map { ServerPlaylistWritebackPolicy.supportsRemoving($0.type) } == true
    }

    private func recordRecentTarget(_ playlistID: String) {
        let updated = RecentPlaylistTargetsPolicy.record(
            playlistID: playlistID,
            into: RecentPlaylistTargetsPolicy.decode(recentTargetsRaw)
        )
        recentTargetsRaw = RecentPlaylistTargetsPolicy.encode(updated)
    }

    private func togglePlaylist(_ playlist: Playlist) {
        guard isEditablePlaylist(playlist.id) else {
            toggleServerPlaylist(playlist)
            return
        }
        let isAdded = library.contains(songID: song.id, inPlaylist: playlist.id)
        if isAdded {
            library.remove(songID: song.id, fromPlaylist: playlist.id)
        } else {
            library.add(songID: song.id, toPlaylist: playlist.id)
            recordRecentTarget(playlist.id)
        }
    }

    private func toggleServerPlaylist(_ playlist: Playlist) {
        guard appendingPlaylistID == nil,
              let sourcesStore, let sourceManager else { return }
        let removing = library.contains(songID: song.id, inPlaylist: playlist.id)
        guard !removing || supportsServerRemoval else { return }
        appendingPlaylistID = playlist.id
        Task { @MainActor in
            defer { appendingPlaylistID = nil }
            do {
                if removing {
                    if try await ServerPlaylistRemovalService.remove([song], from: playlist.id, library: library,
                                                                      sourcesStore: sourcesStore, sourceManager: sourceManager) {
                        appendErrorMessage = String(localized: "server_playlist_removed_locally")
                    }
                    return
                }
                try await ServerPlaylistAppendService.append(
                    [song],
                    toMirrorPlaylist: playlist.id,
                    library: library,
                    sourcesStore: sourcesStore,
                    sourceManager: sourceManager
                )
                recordRecentTarget(playlist.id)
            } catch is CancellationError {
            } catch {
                appendErrorMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var emptyTargets: some View {
        if LibraryFindPolicy.query(query) != nil {
            ContentUnavailableView.search(text: query)
        } else {
            ContentUnavailableView {
                Label(String(localized: "no_playlists"), systemImage: "music.note.list")
            }
        }
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    #if !os(macOS)
    /// 自己的歌单和这首歌所在服务器上的歌单排在一起,顺序和歌单页一样;服务器上的在副标题里写明来源(#722)。
    private var iosTargets: (playlists: [Playlist], serverIDs: Set<String>) {
        let serverIDs = Set(serverPlaylists.map(\.id))
        let all = library.playlists.filter { serverIDs.contains($0.id) || isEditablePlaylist($0.id) }
        return (matchingPlaylists(all), serverIDs)
    }

    private var iosBody: some View {
        let targets = iosTargets
        return NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        CachedArtworkView(
                            coverRef: song.coverArtFileName,
                            songID: song.id,
                            size: 36,
                            cornerRadius: 6,
                            sourceID: song.sourceID,
                            filePath: song.filePath,
                            fileFormat: song.fileFormat
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: song.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(verbatim: library.artistDisplayName(for: song) ?? String(localized: "unknown_artist"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Button {
                            showNewPlaylist = true
                        } label: {
                            Label("new_playlist_short", systemImage: "plus")
                                .font(.subheadline.weight(.medium))
                                .labelStyle(.titleAndIcon)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(String(localized: "new_playlist")))
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                }

                if !recentPlaylists.isEmpty {
                    Section(String(localized: "playlist_recent_targets_section")) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(recentPlaylists) { playlist in
                                    recentPlaylistCard(playlist)
                                }
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 2)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                    }
                }

                Section {
                    if targets.playlists.isEmpty {
                        emptyTargets
                    } else {
                        ForEach(targets.playlists) { playlist in
                            if targets.serverIDs.contains(playlist.id) {
                                serverPlaylistRow(playlist: playlist)
                            } else {
                                playlistRow(playlist: playlist)
                            }
                        }
                    }
                } footer: {
                    if !targets.serverIDs.isEmpty, !supportsServerRemoval { Text("server_playlist_append_footer") }
                }
            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, 4, for: .scrollContent)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: Text("search_query"))
            .navigationTitle(String(localized: "add_to_playlist"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "done")) { dismiss() }
                }
            }
            .alert(String(localized: "new_playlist"), isPresented: $showNewPlaylist) {
                TextField(String(localized: "playlist_name"), text: $newPlaylistName)
                Button(String(localized: "cancel"), role: .cancel) { newPlaylistName = "" }
                Button(String(localized: "create")) {
                    let trimmed = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    let pl = library.createPlaylist(name: trimmed)
                    library.add(songID: song.id, toPlaylist: pl.id)
                    recordRecentTarget(pl.id)
                    newPlaylistName = ""
                }
            }
            .alert(String(localized: "playlist_kind_server_mirror"), isPresented: appendErrorBinding) {
                Button(String(localized: "ok"), role: .cancel) {}
            } message: {
                Text(verbatim: appendErrorMessage ?? "")
            }
        }
    }

    private func recentPlaylistCard(_ playlist: Playlist) -> some View {
        let isAdded = library.contains(songID: song.id, inPlaylist: playlist.id)
        let isServer = !isEditablePlaylist(playlist.id)
        let disabled = isServer && ((isAdded && !supportsServerRemoval) || appendingPlaylistID != nil)
        return Button {
            togglePlaylist(playlist)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                ZStack(alignment: .bottomTrailing) {
                    PlaylistArtworkView(playlist: playlist, size: 60, cornerRadius: 8)
                    if appendingPlaylistID == playlist.id {
                        ProgressView()
                            .controlSize(.mini)
                            .padding(4)
                            .background(.ultraThinMaterial, in: Circle())
                            .padding(3)
                    } else if isAdded {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white, Color.accentColor)
                            .padding(3)
                    }
                }
                Text(verbatim: playlist.name)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(width: 60, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        let editablePlaylists = matchingPlaylists(self.editablePlaylists)
        let serverPlaylists = matchingPlaylists(self.serverPlaylists)
        return VStack(spacing: 0) {
            MacSheetHeader(
                Text("add_to_playlist"),
                subtitle: Text(verbatim: "\(song.title) · \(library.artistDisplayName(for: song) ?? String(localized: "unknown_artist"))"),
                systemImage: "text.badge.plus",
                onClose: { dismiss() }
            )

            Button {
                showNewPlaylist = true
            } label: {
                Label(String(localized: "new_playlist"), systemImage: "plus")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(PMColor.brand)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(PMColor.glassBtn, in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            MacSheetSearchField(text: $query, prompt: Text("search_query"))
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            if !recentPlaylists.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("playlist_recent_targets_section")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PMColor.textFaint)
                        .padding(.horizontal, 14)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(recentPlaylists) { playlist in
                                macRecentPlaylistCard(playlist)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                }
                .padding(.bottom, 10)
            }

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 2) {
                    if editablePlaylists.isEmpty && serverPlaylists.isEmpty {
                        emptyTargets.padding(.vertical, 48)
                    } else {
                        ForEach(editablePlaylists) { playlist in
                            macPlaylistRow(playlist)
                        }
                        if !serverPlaylists.isEmpty {
                            Text(verbatim: serverSectionTitle)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(PMColor.textFaint)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.top, editablePlaylists.isEmpty ? 0 : 10)
                                .padding(.bottom, 2)
                            ForEach(serverPlaylists) { playlist in
                                macPlaylistRow(playlist)
                                    .disabled(appendingPlaylistID != nil || (!supportsServerRemoval && library.contains(songID: song.id, inPlaylist: playlist.id)))
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            HStack(spacing: 10) {
                Spacer()
                Button(String(localized: "cancel")) { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .padding(.horizontal, 14)
                    .frame(height: 26)
                Button(String(localized: "done")) { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 26)
                    .background(PMColor.brand, in: .rect(cornerRadius: 5))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(width: 380, height: 500)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(PMColor.bg.opacity(0.86))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        .alert(String(localized: "new_playlist"), isPresented: $showNewPlaylist) {
            TextField(String(localized: "playlist_name"), text: $newPlaylistName)
            Button(String(localized: "cancel"), role: .cancel) { newPlaylistName = "" }
            Button(String(localized: "create")) {
                let trimmed = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let pl = library.createPlaylist(name: trimmed)
                library.add(songID: song.id, toPlaylist: pl.id)
                recordRecentTarget(pl.id)
                newPlaylistName = ""
            }
        }
        .alert(String(localized: "playlist_kind_server_mirror"), isPresented: appendErrorBinding) {
            Button(String(localized: "ok"), role: .cancel) {}
        } message: {
            Text(verbatim: appendErrorMessage ?? "")
        }
    }

    private func macRecentPlaylistCard(_ playlist: Playlist) -> some View {
        let isAdded = library.contains(songID: song.id, inPlaylist: playlist.id)
        let isServer = !isEditablePlaylist(playlist.id)
        let disabled = isServer && ((isAdded && !supportsServerRemoval) || appendingPlaylistID != nil)
        return Button {
            togglePlaylist(playlist)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    PlaylistArtworkView(playlist: playlist, size: 54, cornerRadius: 7)
                    if isAdded {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white, PMColor.brand)
                            .padding(2)
                    }
                }
                Text(verbatim: playlist.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(1)
                    .frame(width: 54, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func macPlaylistRow(_ playlist: Playlist) -> some View {
        let isAdded = library.contains(songID: song.id, inPlaylist: playlist.id)
        let count = library.songCount(forPlaylist: playlist.id)

        return Button {
            togglePlaylist(playlist)
        } label: {
            HStack(spacing: 10) {
                PlaylistArtworkView(playlist: playlist, size: 32, cornerRadius: 4)

                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(PMColor.text)
                        .lineLimit(1)
                    Text("\(count) \(String(localized: "songs_count"))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(PMColor.textFaint)
                }

                Spacer()

                if appendingPlaylistID == playlist.id {
                    ProgressView().controlSize(.small)
                } else if isAdded {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PMColor.brand)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .pmRowBackground(selected: isAdded, cornerRadius: 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    #endif

    @ViewBuilder
    private func playlistRow(playlist: Playlist) -> some View {
        let isAdded = library.contains(songID: song.id, inPlaylist: playlist.id)
        Button {
            togglePlaylist(playlist)
        } label: {
            HStack {
                PlaylistArtworkView(playlist: playlist, size: 40, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name).font(.body)
                    let count = library.songCount(forPlaylist: playlist.id)
                    Text("\(count) \(String(localized: "songs_count"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: isAdded ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isAdded ? Color.accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func serverPlaylistRow(playlist: Playlist) -> some View {
        let isAdded = library.contains(songID: song.id, inPlaylist: playlist.id)
        Button {
            toggleServerPlaylist(playlist)
        } label: {
            HStack {
                PlaylistArtworkView(playlist: playlist, size: 40, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name).font(.body)
                    Text("\(library.songCount(forPlaylist: playlist.id)) \(String(localized: "songs_count")) · \(serverSectionTitle)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if appendingPlaylistID == playlist.id {
                    ProgressView()
                } else {
                    Image(systemName: isAdded ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundStyle(isAdded ? Color.accentColor : .secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled((isAdded && !supportsServerRemoval) || appendingPlaylistID != nil)
    }

    private func isEditablePlaylist(_ playlistID: String) -> Bool {
        library.playlist(id: playlistID)?.allowsManualSongMembership == true
            && playlistID != MusicLibrary.likedSongsPlaylistID
    }
}
