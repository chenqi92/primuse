import SwiftUI
import PrimuseKit

/// 筛选只作用于当前艺人的「单曲与 EP」这一排，保留整排的分类、顺序和展开状态。
struct ArtistReleaseSelection<Content: View>: View {
    let section: ArtistPageSection?
    let albums: [Album]
    let library: MusicLibrary
    @ViewBuilder let content: ([Album]) -> Content
    @State private var releases = ArtistShortReleases()
    @State private var filter: ArtistShortReleases.Filter = .all

    private struct Request: Equatable {
        let revision: UInt64?
        let ids: [String]
    }

    var body: some View {
        if section == .singlesAndEPs, albums.count > 1 {
            let request = Request(revision: library.catalogHost?.revisions.everything, ids: albums.map(\.id))
            VStack(alignment: .leading, spacing: 12) {
                if releases.filters.count > 1 {
                    Picker("release_category_single_ep", selection: $filter) {
                        ForEach(releases.filters, id: \.self) { choice in
                            switch choice {
                            case .all: Text("release_category_all").tag(choice)
                            case .single: Text("rg_mode_track").tag(choice)
                            case .ep: Text(verbatim: "EP").tag(choice)
                            }
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    #if !os(tvOS)
                    .frame(maxWidth: 420)
                    #endif
                    #if os(iOS)
                    .padding(.horizontal, 20)
                    #endif
                    .accessibilityIdentifier("artist.albums.releaseFilter")
                }
                content(releases.albums(albums, showing: filter))
            }
            .task(id: request) {
                let input = albums
                let answer = try? await library.readableCatalogReader?.read { try $0.artistShortReleases(input) }
                guard !Task.isCancelled else { return }
                let resolved = answer ?? ArtistShortReleases()
                if !resolved.filters.contains(filter) { filter = .all }
                releases = resolved
            }
        } else {
            content(albums)
        }
    }
}

struct ArtistFavoriteAction: View {
    let name: String
    private var liked: Bool { LibraryFavoritesStore.shared.isLiked(artistNamed: name) }
    private var symbol: String { LikeSymbolStyle.current.symbol(isLiked: liked) }
    private func toggle() { LibraryFavoritesStore.shared.toggle(artistNamed: name) }

    var body: some View {
        Button(action: toggle) {
            Label(liked ? "library_favorite_unlike" : "library_favorite_like", systemImage: symbol)
        }
        .accessibilityIdentifier("libraryDetail.favorite")
    }

    #if os(macOS)
    var menuItem: MacHeaderMoreMenu.Item {
        .init(icon: symbol, title: liked ? String(localized: "library_favorite_unlike") : String(localized: "library_favorite_like"),
              action: toggle)
    }
    #endif
}

#if os(tvOS)
struct TVArtistSelectionsButton: View {
    let artist: TVArtist
    let openPlayer: () -> Void
    @Environment(TVStore.self) private var store
    @State private var presented = false
    @State private var played = false

    var body: some View {
        TVPillButton(title: String(localized: "artist_selection_title"), systemImage: "music.note.list") {
            presented = true
        }
        .accessibilityIdentifier("artist.selections")
        .tvFullScreenCover(isPresented: $presented, onDismiss: {
            if played { played = false; openPlayer() }
        }) {
            ArtistSelectionsView(artistID: artist.id, artistName: artist.name, library: store.library) { id in
                let ids = store.library.playlistMemberIDs(id).skippingDisliked(store.library.dislikedSongIDs)
                played = store.playResolvedQueue(songIDs: ids, shuffled: false)
                return played
            }
        }
    }
}
#elseif os(iOS)
struct ArtistSelectionActions: View {
    let count: Int
    let play: () -> Void
    let shuffle: () -> Void
    let show: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        LibraryDetailAdaptiveActionRow(adaptsAtAnyWidth: true) {
            let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
            layout { buttons(compact: false) }
        } reduced: {
            HStack(spacing: 10) { buttons(compact: true) }
        } minimal: {
            HStack(spacing: 10) { buttons(compact: true, icons: true) }
        }
    }

    @ViewBuilder
    private func buttons(compact: Bool, icons: Bool = false) -> some View {
        LibraryDetailActionButton(
            title: "play", systemImage: "play.fill", emphasized: true, fillsWidth: true,
            form: icons ? .circle : .capsule, disabled: count == 0, action: play
        )
        LibraryDetailActionButton(
            title: "shuffle", systemImage: "shuffle", fillsWidth: !compact,
            form: compact ? .circle : .capsule, disabled: count < 2, action: shuffle
        )
        LibraryDetailActionButton(
            title: "artist_selection_title", systemImage: "music.note.list", fillsWidth: true,
            form: icons ? .iconCapsule : .capsule, disabled: false, action: show
        )
        .accessibilityIdentifier("artist.selections")
    }
}
#endif

struct ArtistSelectionsView: View {
    let artistID: String
    let artistName: String
    let library: MusicLibrary
    let play: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var initialDraft: ArtistSelectionDraft?
    @State private var started = false
    @State private var playbackFailed = false
    #if os(tvOS)
    @Namespace private var overviewFocus
    #endif

    private var playlists: [Playlist] { library.artistSelections(for: artistName) }

    var body: some View {
        Group {
            if let draft = initialDraft {
                ArtistSelectionEditor(draft: draft, artistName: artistName, library: library) {
                    initialDraft = nil
                    if playlists.isEmpty { dismiss() }
                }
                .id(draft.id)
            } else {
                overview
            }
        }
        .artistSelectionPanel()
        .onAppear {
            guard !started else { return }
            started = true
            if playlists.isEmpty { edit(nil) }
        }
    }

    private var overview: some View {
        let selections = playlists
        return VStack(spacing: 16) {
            HStack {
                Button("close") { dismiss() }
                Spacer()
                Button { edit(nil) } label: { Label("artist_selection_new", systemImage: "plus") }
                    .accessibilityIdentifier("artist.selection.new")
            }
            .padding(.horizontal)
            HStack {
                Text("artist_selection_title").font(.title2.bold())
                Text(verbatim: artistName).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal)
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(selections) { playlist in
                        HStack(spacing: 20) {
                            Button {
                                if play(playlist.id) { dismiss() } else { playbackFailed = true }
                            } label: {
                                HStack(spacing: 14) {
                                    ArtistSelectionPlaylistArt(playlist: playlist, size: ArtistSelectionLayout.thumbnail * 1.5)
                                    VStack(alignment: .leading) {
                                        Text(verbatim: playlist.name).font(.headline).lineLimit(2)
                                        let count = library.playlistMemberIDs(playlist.id).count
                                        #if os(tvOS)
                                        Text(verbatim: PMString("ext.tv.songsCount", count))
                                        #else
                                        Text(verbatim: LibraryCountText.songs(count))
                                        #endif
                                    }
                                    Spacer()
                                    Image(systemName: "play.fill")
                                }
                                .contentShape(Rectangle())
                            }
                            .artistSelectionRowStyle()
                            .accessibilityHint(Text("play"))
                            #if os(tvOS)
                            .prefersDefaultFocus(playlist.id == selections.first?.id, in: overviewFocus)
                            #endif
                            Button { edit(playlist) } label: { Label("edit", systemImage: "pencil") }
                                .labelStyle(.iconOnly)
                                .accessibilityIdentifier("artist.selection.edit")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
                .padding()
            }
        }
        #if os(tvOS)
        .focusScope(overviewFocus)
        #endif
        .alert("status_unavailable", isPresented: $playbackFailed) { Button("ok") {} }
    }

    private func edit(_ playlist: Playlist?) {
        initialDraft = ArtistSelectionDraft(artistID: artistID, artistName: artistName, playlist: playlist, library: library)
    }
}

enum ArtistSelectionLayout {
    #if os(tvOS)
    static let thumbnail: CGFloat = 80
    #else
    static let thumbnail: CGFloat = 44
    #endif
}

extension View {
    @ViewBuilder
    func artistSelectionPanel() -> some View {
        #if os(tvOS)
        self.padding(.horizontal, 86).padding(.vertical, 28)
            .background {
                TVAmbientBackdrop(strength: 0.35)
                TVColor.bg.opacity(0.48).ignoresSafeArea()
            }
        #elseif os(macOS)
        self.padding().frame(minWidth: 540, idealWidth: 620, minHeight: 520, idealHeight: 650)
        #else
        self.padding(.top, 16)
        #endif
    }

    @ViewBuilder
    func artistSelectionRowStyle() -> some View {
        #if os(tvOS)
        self
        #else
        self.buttonStyle(.plain)
        #endif
    }
}

private struct ArtistSelectionEditor: View {
    // 退场时父视图已清空初值，输入框仍可能读取草稿。
    @State var draft: ArtistSelectionDraft
    let artistName: String
    let library: MusicLibrary
    let finish: () -> Void
    @State private var ordering = false
    @State private var choosingArt = false
    @State private var discarding = false
    @State private var saving = false
    @State private var failed = false
    @State private var search = ""
    #if os(tvOS)
    @Namespace private var editorFocus
    #endif

    var body: some View {
        layout
            .disabled(saving)
            .overlay { if saving { ProgressView() } }
            .alert("artist_selection_save_failed", isPresented: $failed) { Button("ok") {} }
            .confirmationDialog("lyrics_sources_discard_title", isPresented: $discarding, titleVisibility: .visible) {
                Button("lyrics_sources_discard", role: .destructive, action: finish)
                Button("cancel", role: .cancel) {}
            }
            #if os(tvOS)
            .onExitCommand(perform: cancel)
            .tvFullScreenCover(isPresented: $choosingArt) { artwork }
            #else
            .interactiveDismissDisabled(draft.isModified)
            .sheet(isPresented: $choosingArt) { artwork }
            #endif
    }

    private var coverButton: some View {
        Button { choosingArt = true } label: {
            ArtistSelectionCoverPreview(draft: draft, library: library)
        }
        .artistSelectionRowStyle()
        .accessibilityLabel(Text("artwork_edit"))
        .accessibilityIdentifier("artist.selection.art")
    }

    private var titleField: some View {
        TextField("artist_selection_name", text: $draft.name)
            .accessibilityIdentifier("artist.selection.name")
    }

    private var layout: some View {
        #if os(tvOS)
        HStack(alignment: .top, spacing: 60) {
            VStack(alignment: .leading, spacing: 24) {
                Text("artist_selection_title").tvFont(.pageTitle).lineLimit(1).minimumScaleFactor(0.75)
                Text(verbatim: artistName).tvFont(.body).foregroundStyle(TVColor.textMuted).lineLimit(1)
                coverButton
                TVTextFieldBox { titleField.submitLabel(.done) }
                    .background(TVColor.surface, in: .rect(cornerRadius: 14))
                    .prefersDefaultFocus(true, in: editorFocus)
                tabs
                TVButtonFlow {
                    TVPillButton(title: String(localized: "save"), systemImage: "checkmark", style: .solid, action: save)
                        .disabled(!draft.canSave || !draft.isModified)
                        .accessibilityIdentifier("artist.selection.save")
                    TVPillButton(title: String(localized: "cancel"), systemImage: "xmark", action: cancel)
                        .accessibilityIdentifier("artist.selection.cancel")
                }
                Spacer(minLength: 0)
            }
            .frame(width: 540, alignment: .leading)
            .focusSection()
            VStack { tracks }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusSection()
        }
        .focusScope(editorFocus)
        #else
        VStack(spacing: 14) {
            HStack {
                Button("cancel", action: cancel)
                    .accessibilityIdentifier("artist.selection.cancel")
                Spacer()
                Text("artist_selection_title").font(.headline).lineLimit(1)
                Spacer()
                Button("save", action: save)
                    .fontWeight(.semibold)
                    .disabled(!draft.canSave || !draft.isModified)
                    .accessibilityIdentifier("artist.selection.save")
            }
            .padding(.horizontal)
            HStack(spacing: 16) {
                coverButton
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: artistName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    titleField.textFieldStyle(.roundedBorder)
                }
            }
            .padding(.horizontal)
            tabs.padding(.horizontal)
            tracks
        }
        #endif
    }

    @ViewBuilder private var tracks: some View {
        if ordering {
            orderedSongs
        } else {
            ArtistSelectionSongBrowser(library: library, artistID: draft.artistID, search: $search,
                                       selected: { draft.ids.contains($0) }) {
                draft.toggle($0.id)
            }
        }
    }

    private var artwork: some View {
        ArtistSelectionCoverPicker(library: library) {
            draft.cover = $0
            choosingArt = false
        }
    }

    private var tabs: some View {
        let selected = String(format: String(localized: "batch_selected_count_format"), draft.ids.count)
        #if os(tvOS)
        return TVButtonFlow {
            TVPillButton(title: String(localized: "artist_selection_tracks"), systemImage: "music.note",
                         style: ordering ? .glass : .solid, isSelected: !ordering) { ordering = false }
            TVPillButton(title: selected, systemImage: "arrow.up.arrow.down",
                         style: ordering ? .solid : .glass, isSelected: ordering) { ordering = true }
        }
        #else
        return Picker("artist_selection_tracks", selection: $ordering) {
            Text("artist_selection_tracks").tag(false)
            Text("\(Image(systemName: "arrow.up.arrow.down")) \(selected)").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #endif
    }

    @ViewBuilder
    private var orderedSongs: some View {
        if draft.ids.isEmpty {
            Spacer()
            Text("no_songs").foregroundStyle(.secondary)
            Spacer()
        } else {
            #if os(tvOS)
            ScrollView {
                LazyVStack(spacing: 24) {
                    ForEach(draft.ids, id: \.self) { id in
                        HStack(spacing: 26) {
                            member(id)
                            Button { draft.move(id, by: -1) } label: { Label("home_edit_move_up", systemImage: "arrow.up") }
                                .disabled(draft.ids.first == id)
                            Button { draft.move(id, by: 1) } label: { Label("home_edit_move_down", systemImage: "arrow.down") }
                                .disabled(draft.ids.last == id)
                            removeButton(id)
                        }
                        .labelStyle(.iconOnly)
                    }
                }
                .padding()
            }
            #else
            List {
                ForEach(draft.ids, id: \.self) { id in
                    HStack {
                        member(id)
                        #if os(macOS)
                        removeButton(id).labelStyle(.iconOnly)
                        #endif
                    }
                }
                .onMove { draft.ids.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { draft.ids.remove(atOffsets: $0) }
            }
            .listStyle(.plain)
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            #endif
        }
    }

    @ViewBuilder
    private func member(_ id: String) -> some View {
        if let song = library.song(id: id) {
            ArtistSelectionSongLabel(song: song)
        } else {
            Text("status_unavailable").foregroundStyle(.secondary)
            Spacer()
        }
    }

    private func removeButton(_ id: String) -> some View {
        Button { draft.toggle(id) } label: { Label("remove", systemImage: "minus.circle") }
    }

    private func cancel() {
        guard !saving else { return }
        if draft.isModified { discarding = true } else { finish() }
    }

    private func save() {
        guard !saving, draft.canSave else { return }
        saving = true
        let snapshot = draft
        Task {
            do {
                try await library.saveArtistSelection(snapshot)
                finish()
            } catch {
                saving = false
                failed = true
            }
        }
    }
}

/// 列表眼下列着的整列行号,连同它是按哪个查找词列出来的。
struct ArtistSelectionListedRows: Equatable, Sendable {
    let search: String
    let rowids: ContiguousArray<Int32>
}

struct ArtistSelectionSongBrowser: View {
    let library: MusicLibrary
    let artistID: String?
    @Binding var search: String
    var libraryScope: LibrarySongScope = .visible
    /// 只列这一组里的歌(见 `ArtistSelectionQuery.group`)。
    var group: LibrarySongPickerGroup? = nil
    var selected: ((String) -> Bool)? = nil
    var alreadyIncluded: ((String) -> Bool)? = nil
    /// 每次换了列着的行就告诉一次:换了查找、换了组、曲库变过重查。
    var onRows: ((ArtistSelectionListedRows) -> Void)? = nil
    let pick: (Song) -> Void
    @State private var list: LibraryListModel<ArtistSelectionQuery>?

    private struct Request: Equatable {
        let search: String
        let group: LibrarySongPickerGroup?
    }

    var body: some View {
        VStack(spacing: 8) {
            TextField("search_songs_prompt", text: $search)
                #if os(tvOS)
                .background(TVColor.surface, in: .rect(cornerRadius: 14))
                #else
                .textFieldStyle(.roundedBorder)
                #endif
                .padding(.horizontal)
            if let list, !list.isLoading {
                if list.lastError != nil, list.count == 0 {
                    Spacer()
                    Button("retry") { Task { await list.reload() } }
                    Spacer()
                } else if list.count == 0 {
                    Spacer()
                    Text("no_results").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(0..<list.count, id: \.self) { index in
                                ArtistSelectionSongRow(list: list, index: index, selected: selected,
                                                       alreadyIncluded: alreadyIncluded, pick: pick)
                            }
                        }
                        .padding()
                    }
                    .id(ObjectIdentifier(list))
                }
            } else {
                Spacer()
                ProgressView()
                Spacer()
            }
        }
        .task(id: Request(search: search, group: group)) {
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled,
                  let reader = await library.untilTheCatalogAnswers({ library.readableCatalogReader }) else { return }
            let next = LibraryListModel(
                query: ArtistSelectionQuery(artistID: artistID, search: search, libraryScope: libraryScope, group: group),
                reader: reader, revisions: library.catalogHost?.revisions, pageSize: 64, prefetchDistance: 64
            )
            await next.reload()
            guard !Task.isCancelled else { return }
            list?.deactivate()
            list = next
            next.activate(initialReload: false)
            report(next)
        }
        // 换一次查找就换一个列表,每个列表的代数都从头数起,只盯代数会漏掉换列表那一下:那一下在上面当场告诉,
        // 这里只管同一个列表后来重查过的。
        .onChange(of: list?.listGeneration) {
            if let list { report(list) }
        }
        .onDisappear { list?.deactivate() }
    }

    private func report(_ list: LibraryListModel<ArtistSelectionQuery>) {
        guard let onRows, !list.isLoading else { return }
        onRows(ArtistSelectionListedRows(search: list.query.search, rowids: list.rowids))
    }
}

private struct ArtistSelectionSongRow: View {
    let list: LibraryListModel<ArtistSelectionQuery>
    let index: Int
    let selected: ((String) -> Bool)?
    let alreadyIncluded: ((String) -> Bool)?
    let pick: (Song) -> Void

    var body: some View {
        if let song = list.item(at: index) {
            let included = alreadyIncluded?(song.id) == true
            let checked = included || selected?(song.id) == true
            Button { pick(song) } label: {
                HStack {
                    ArtistSelectionSongLabel(song: song)
                    if selected != nil {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .foregroundStyle(checked ? Color.accentColor : .secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .artistSelectionRowStyle()
            .disabled(included)
            .accessibilityAddTraits(checked ? .isSelected : [])
        } else {
            ProgressView().frame(height: ArtistSelectionLayout.thumbnail)
        }
    }
}

private struct ArtistSelectionSongLabel: View {
    let song: Song

    var body: some View {
        HStack(spacing: 12) {
            ArtistSelectionSongArt(song: song, size: ArtistSelectionLayout.thumbnail)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: song.title).font(.body.weight(.medium)).lineLimit(1)
                Text(verbatim: [song.artistName, song.albumTitle].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
    }
}
