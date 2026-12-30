import PrimuseKit
import SwiftUI

/// 歌单页「添加歌曲」:逐首挑,或者点开歌单、专辑、艺人整组挑。几处勾的攒在一起,最后一次写进去。
struct PlaylistSongAdditionSheet: View {
    private enum Segment: Hashable {
        case songs, playlists, albums, artists
    }

    private enum Notice {
        case localFailure
        case serverFailure(String)
        case partial(PlaylistSongAdditionDraft.ServerOutcome)
    }

    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(SourceManager.self) private var sourceManager: SourceManager?
    @Environment(\.dismiss) private var dismiss
    let playlistID: String
    @State private var draft = PlaylistSongAdditionDraft()
    @State private var segment = Segment.songs
    @State private var openGroup: PlaylistSongPickerGroup?
    @State private var search = ""
    @State private var loadedMembership: Membership?
    @State private var requestedSave: Membership?
    @State private var notice: Notice?

    private var playlist: Playlist? { library.playlist(id: playlistID) }
    private var target: PlaylistSongAdditionTarget? {
        PlaylistSongAdditionTarget.resolve(playlist, sources: sourcesStore?.sources ?? [])
    }
    private var scope: LibrarySongScope { target?.scope ?? .visibleMusic }

    private struct Membership: Equatable {
        let playlistID: String
        let destination: PlaylistSongAdditionTarget
        let version: MusicLibrary.PlaylistContentVersion
    }

    private var membership: Membership? {
        guard let target else { return nil }
        return Membership(playlistID: playlistID, destination: target, version: library.playlistContentVersion)
    }

    private var ready: Bool { loadedMembership != nil && loadedMembership == membership }
    private var saving: Bool { requestedSave != nil }

    var body: some View {
        layout
            .interactiveDismissDisabled(saving)
            .alert(noticeTitle, isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } }), presenting: notice) { notice in
                Button("ok") {
                    if case .partial(let outcome) = notice, outcome.added > 0 { dismiss() }
                }
            } message: { notice in
                switch notice {
                case .localFailure: EmptyView()
                case .serverFailure(let reason): Text(verbatim: reason)
                case .partial(let outcome):
                    Text(verbatim: String(
                        format: String(localized: "server_playlist_append_partial_message %lld %lld"), outcome.added, outcome.skipped
                    ))
                }
            }
            .onChange(of: target, initial: true) { _, target in
                if target == nil { dismiss() }
            }
            .task(id: membership) {
                guard !Task.isCancelled else { return }
                loadedMembership = nil
                guard let request = membership else { return }
                let members = library.rawSongIDs(forPlaylist: playlistID)
                // 在这台设备上移出服务器歌单的几首还在服务器上,允许再挑回来。
                let hidden = library.locallyRemovedMirrorSongs(in: playlistID)
                let existing = await Task.detached(priority: .userInitiated) { Set(members).subtracting(hidden) }.value
                guard !Task.isCancelled, request == membership else { return }
                draft.updateExisting(existing)
                loadedMembership = request
            }
            .task(id: requestedSave) {
                if let requestedSave { await save(requestedSave) }
            }
    }

    private var noticeTitle: Text {
        switch notice {
        case .serverFailure?: Text("server_playlist_append_failed_title")
        case .partial?: Text("server_playlist_append_partial_title")
        case .localFailure?, nil: Text("status_unavailable")
        }
    }

    /// 正在往服务器写时也能取消:还没发出去的不再发,已经写进去的照样回到歌单里(`ServerPlaylistAppendService`)。
    private func cancel() {
        requestedSave = nil
        dismiss()
    }

    private func save(_ request: Membership) async {
        guard !Task.isCancelled, request == requestedSave else { return }
        guard request == loadedMembership, request == membership, !draft.ids.isEmpty else {
            requestedSave = nil
            return
        }
        do {
            guard case .server(let sourceID) = request.destination else {
                try await draft.append(to: playlistID, in: library)
                dismiss()
                return
            }
            guard let sourcesStore, let sourceManager else { throw LibraryCatalogReaderError.unavailable }
            let outcome = try await draft.append(
                toServerPlaylist: playlistID, sourceID: sourceID, in: library,
                sourcesStore: sourcesStore, sourceManager: sourceManager
            )
            guard outcome.skipped > 0, !Task.isCancelled else { return dismiss() }
            requestedSave = nil
            notice = .partial(outcome)
        } catch {
            // 不管为什么停下都要放开面板,不然这一页再也点不动。自己取消的不用再说。
            let cancelled = Task.isCancelled
            let isServer = request.destination.sourceID != nil
            requestedSave = nil
            guard !cancelled else { return }
            notice = isServer ? .serverFailure(SourceErrorPresentation.userFacingDescription(error)) : .localFailure
        }
    }

    // MARK: - 挑歌

    private var picker: some View {
        VStack(spacing: 8) {
            segments.padding(.horizontal)
            if let sourceID = target?.sourceID, let source = sourcesStore?.source(id: sourceID) {
                Text(verbatim: String(format: String(localized: "playlist_add_songs_server_scope_format"), source.name))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }
            switch segment {
            case .songs:
                ArtistSelectionSongBrowser(
                    library: library, artistID: nil, search: $search, libraryScope: scope,
                    selected: { draft.isSelected($0) }, alreadyIncluded: { draft.existing.contains($0) }
                ) { draft.toggle($0) }
                .disabled(!ready)
            case .playlists:
                PlaylistSongPickerPlaylistList(library: library, targetID: playlistID, sourceID: target?.sourceID) { openGroup = $0 }
            case .albums:
                catalogList(.albums).id(Segment.albums)
            case .artists:
                catalogList(.artists).id(Segment.artists)
            }
        }
    }

    /// 专辑和艺人是同一种视图,各给一个身份:换段时不沿用另一段还没换下去的列表。
    private func catalogList(_ kind: FavoriteCandidateCatalogQuery.Kind) -> some View {
        PlaylistSongPickerCatalogList(
            library: library, kind: kind, sourceID: target?.sourceID, isCovered: openGroup != nil
        ) { openGroup = $0 }
    }

    private func page(_ group: PlaylistSongPickerGroup) -> some View {
        PlaylistSongPickerGroupPage(library: library, group: group, scope: scope, draft: $draft, ready: ready)
    }

    private var segments: some View {
        #if os(macOS)
        MacSheetSegmentedControl(
            selection: $segment,
            segments: [
                .init(value: .songs, title: String(localized: "tab_songs")),
                .init(value: .playlists, title: String(localized: "tab_playlists")),
                .init(value: .albums, title: String(localized: "tab_albums")),
                .init(value: .artists, title: String(localized: "tab_artists")),
            ],
            fillsWidth: true
        )
        .accessibilityIdentifier("playlistDetail.addSongs.segments")
        #else
        // 窄屏加上法语、德语这类长词,四段排不下就换成菜单,不把字截成省略号。
        ViewThatFits(in: .horizontal) {
            segmentPicker.pickerStyle(.segmented)
            segmentPicker.pickerStyle(.menu)
        }
        .accessibilityIdentifier("playlistDetail.addSongs.segments")
        #endif
    }

    #if !os(macOS)
    private var segmentPicker: some View {
        Picker("add_to_playlist", selection: $segment) {
            Text("tab_songs").tag(Segment.songs)
            Text("tab_playlists").tag(Segment.playlists)
            Text("tab_albums").tag(Segment.albums)
            Text("tab_artists").tag(Segment.artists)
        }
        .labelsHidden()
    }
    #endif

    // MARK: - 外框

    private var confirm: some View {
        Button {
            guard !saving, ready, !draft.ids.isEmpty else { return }
            requestedSave = loadedMembership
        } label: {
            if saving { ProgressView().controlSize(.small) }
            else if draft.ids.isEmpty { Text("add") }
            else { Text(verbatim: String(format: String(localized: "ai_playlist_add_count_format"), draft.ids.count)) }
        }
        .disabled(saving || draft.ids.isEmpty || !ready)
        .accessibilityIdentifier("playlistDetail.addSongs.confirm")
    }

    #if os(macOS)
    private var back: (() -> Void)? {
        openGroup == nil ? nil : { openGroup = nil }
    }

    private var layout: some View {
        VStack(spacing: 0) {
            MacSheetHeader(openGroup.map { Text(verbatim: $0.title) } ?? Text("add_to_playlist"),
                           subtitle: Text(verbatim: playlist?.name ?? ""),
                           systemImage: "music.note.list", onBack: back, onClose: cancel)
            // 点开一组时列表留在下面:返回还在刚才滚到的位置。
            ZStack {
                picker
                    .disabled(openGroup != nil)
                    .opacity(openGroup == nil ? 1 : 0)
                    .accessibilityHidden(openGroup != nil)
                if let openGroup { page(openGroup).id(openGroup) }
            }
            .disabled(saving)
            .padding(.top, 12)
            MacSheetFooter {
                Button("cancel", action: cancel).keyboardShortcut(.cancelAction)
                    .buttonStyle(MacSheetButtonStyle())
                confirm.keyboardShortcut(.defaultAction).buttonStyle(MacSheetButtonStyle(kind: .primary))
            }
        }
        .frame(minWidth: 500, idealWidth: 560, minHeight: 460, idealHeight: 620)
        .background(PMColor.bg)
        .tint(PMColor.brand)
    }
    #elseif os(iOS)
    private var layout: some View {
        NavigationStack {
            picker
                .disabled(saving)
                .padding(.top, 8)
                .navigationTitle(playlist?.name ?? String(localized: "add_to_playlist"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("cancel", action: cancel) }
                    ToolbarItem(placement: .confirmationAction) { confirm }
                }
                .navigationDestination(item: $openGroup) { group in
                    page(group)
                        .disabled(saving)
                        .padding(.top, 8)
                        .navigationTitle(group.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            // 存的时候面板不能下拉收起,这一页也要停得下来;平时用系统的返回键。
                            if saving {
                                ToolbarItem(placement: .cancellationAction) { Button("cancel", action: cancel) }
                            }
                            ToolbarItem(placement: .confirmationAction) { confirm }
                        }
                }
        }
    }
    #endif
}
