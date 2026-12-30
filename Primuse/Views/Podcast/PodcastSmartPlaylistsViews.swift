import PrimuseKit
import SwiftUI

struct PodcastSmartPlaylistsSection: View {
    let navigation: PodcastNavigationModel

    @Environment(AudioPlayerService.self) private var player
    @State private var editingPlaylist: PodcastSmartPlaylist?
    @State private var pendingInsecureHost: String?
    @State private var pendingPlayEpisodes: [PodcastEpisode] = []

    private var playlistStore: PodcastSmartPlaylistStore { PodcastSmartPlaylistStore.shared }
    private var podcastStore: PodcastStore { PodcastStore.shared }
    private var tint: Color { ListeningSpace.podcast.tint }

    var body: some View {
        let playlists = playlistStore.playlists
        if !podcastStore.shows.isEmpty, !playlists.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("podcast_smart_playlists_title")
                        .font(.title3.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        navigation.showsNewSmartPlaylist = true
                    } label: {
                        Label("podcast_smart_playlist_new", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(tint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("podcast.smartPlaylists.add")
                }
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(playlists) { playlist in
                            PodcastSmartPlaylistCard(
                                playlist: playlist,
                                summary: playlistStore.summary(for: playlist.id),
                                tint: tint,
                                onOpen: { navigation.pushedSmartPlaylistID = playlist.id },
                                onPlay: { playAll(playlistID: playlist.id) },
                                onEdit: { editingPlaylist = playlist },
                                onDelete: { playlistStore.delete(id: playlist.id) }
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .onAppear {
                playlistStore.refreshSummariesIfNeeded()
            }
            .sheet(item: $editingPlaylist) { playlist in
                PodcastSmartPlaylistEditorSheet(existing: playlist)
            }
            .podcastInsecureHTTPAlert(host: $pendingInsecureHost, onCancel: { pendingPlayEpisodes = [] }) {
                if let first = pendingPlayEpisodes.first {
                    let rest = Array(pendingPlayEpisodes.dropFirst().prefix(50))
                    PodcastPlaybackLauncher.play(first, continuing: rest, player: player) { _ in }
                }
                pendingPlayEpisodes = []
            }
        }
    }

    private func playAll(playlistID: String) {
        let episodes = playlistStore.resolvedEpisodes(for: playlistID)
        guard let first = episodes.first else { return }
        let rest = Array(episodes.dropFirst().prefix(50))
        PodcastPlaybackLauncher.play(first, continuing: rest, player: player) { host in
            pendingPlayEpisodes = episodes
            pendingInsecureHost = host
        }
    }
}

private struct PodcastSmartPlaylistCard: View {
    let playlist: PodcastSmartPlaylist
    let summary: PodcastSmartPlaylistSummary
    let tint: Color
    let onOpen: () -> Void
    let onPlay: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: playlist.symbol)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(tint)
                        .frame(width: 36, height: 36)
                        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(verbatim: cardSubtitle)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(minWidth: 96, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onPlay) {
                Image(systemName: "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(summary.isEmpty ? Color.secondary.opacity(0.35) : tint, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(summary.isEmpty)
            .accessibilityLabel(Text("play_all"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.14), lineWidth: 0.5)
        }
        .contextMenu {
            Button(action: onPlay) {
                Label("play_all", systemImage: "play.fill")
            }
            .disabled(summary.isEmpty)
            Button(action: onEdit) {
                Label("podcast_smart_playlist_edit", systemImage: "pencil")
            }
            Button(role: .destructive, action: onDelete) {
                Label("delete", systemImage: "trash")
            }
        }
    }

    private var cardSubtitle: String {
        let countText = String(format: String(localized: "podcast_smart_episode_count_format"), summary.episodeCount)
        guard let formatted = PodcastFormat.duration(summary.remainingSeconds) else { return countText }
        return "\(countText) · \(formatted)"
    }
}

struct PodcastSmartPlaylistDetailView: View {
    let playlistID: String

    @Environment(AudioPlayerService.self) private var player
    @State private var showsEditor = false
    @State private var pushedEpisodeID: String?
    @State private var pushedShowID: String?
    @State private var pendingInsecureHost: String?
    @State private var pendingPlayEpisodes: [PodcastEpisode] = []

    private var playlistStore: PodcastSmartPlaylistStore { PodcastSmartPlaylistStore.shared }
    private var podcastStore: PodcastStore { PodcastStore.shared }
    private var tint: Color { ListeningSpace.podcast.tint }

    var body: some View {
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                macNavigationBar
                pageBody
            }
            #else
            pageBody
            #endif
        }
        .onAppear {
            playlistStore.refreshSummariesIfNeeded()
        }
        .podcastPushedPageChrome()
        .navigationDestination(item: $pushedEpisodeID) { PodcastEpisodeDetailView(episodeID: $0) }
        .navigationDestination(item: $pushedShowID) { PodcastShowDetailView(source: .show($0)) }
        .podcastInsecureHTTPAlert(host: $pendingInsecureHost, onCancel: { pendingPlayEpisodes = [] }) {
            if let first = pendingPlayEpisodes.first {
                let rest = Array(pendingPlayEpisodes.dropFirst().prefix(50))
                PodcastPlaybackLauncher.play(first, continuing: rest, player: player) { _ in }
            }
            pendingPlayEpisodes = []
        }
    }

    @ViewBuilder
    private var pageBody: some View {
        if let playlist = playlistStore.playlist(id: playlistID) {
            let summary = playlistStore.summary(for: playlistID)
            let entries = playlistStore.resolvedEntries(for: playlistID)
            List {
                Section {
                    header(playlist, entries: entries, summary: summary)
                        .listRowSeparator(.hidden)
                }
                if entries.isEmpty {
                    Text("podcast_no_matching_episodes")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 30)
                        .listRowSeparator(.hidden)
                }
                ForEach(EnumeratedRows(entries), id: \.element.id) { index, entry in
                    let continuing = Array(entries.dropFirst(index + 1).prefix(50).map(\.episode))
                    PodcastEpisodeRow(
                        episode: entry.episode,
                        show: entry.show,
                        showsArtwork: true,
                        continuing: continuing
                    ) {
                        pushedEpisodeID = entry.episode.id
                    }
                    .podcastEpisodeContextMenu(entry.episode, continuing: continuing, openShow: { pushedShowID = $0 })
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        Button {
                            podcastStore.setPlayed(!entry.isFinished, episode: entry.episode)
                        } label: {
                            Label(
                                entry.isFinished ? "podcast_mark_unplayed" : "podcast_mark_played",
                                systemImage: entry.isFinished ? "circle" : "checkmark.circle"
                            )
                        }
                        .tint(tint)
                    }
                }
            }
            .listStyle(.plain)
            #if os(iOS)
            .navigationTitle(playlist.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("edit") { showsEditor = true }
                        .tint(tint)
                }
            }
            #endif
            .sheet(isPresented: $showsEditor) {
                PodcastSmartPlaylistEditorSheet(existing: playlist)
            }
        } else {
            ContentUnavailableView("podcast_smart_playlist_deleted", systemImage: "list.bullet.rectangle")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    #if os(macOS)
    private var macNavigationBar: some View {
        HStack {
            PodcastInlineBackButton()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
    #endif

    private func header(
        _ playlist: PodcastSmartPlaylist,
        entries: [PodcastSmartPlaylistResolvedEntry],
        summary: PodcastSmartPlaylistSummary
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: playlist.symbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 52, height: 52)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(playlist.name)
                        .font(.title3.weight(.bold))
                    Text(verbatim: ruleSummary(playlist, count: summary.episodeCount, remaining: summary.remainingSeconds))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Button {
                    let episodes = entries.map(\.episode)
                    guard let first = episodes.first else { return }
                    let rest = Array(episodes.dropFirst().prefix(50))
                    PodcastPlaybackLauncher.play(first, continuing: rest, player: player) { host in
                        pendingPlayEpisodes = episodes
                        pendingInsecureHost = host
                    }
                } label: {
                    Label("play_all", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(tint)
                .disabled(entries.isEmpty)

                #if os(macOS)
                Button {
                    showsEditor = true
                } label: {
                    Label("edit", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                #endif
            }
        }
        .padding(.vertical, 6)
    }

    private func ruleSummary(_ playlist: PodcastSmartPlaylist, count: Int, remaining: TimeInterval) -> String {
        var parts = [String(format: String(localized: "podcast_smart_episode_count_format"), count)]
        if let formatted = PodcastFormat.duration(remaining) {
            parts.append(formatted)
        }
        if let maxMinutes = playlist.maxDurationMinutes {
            parts.append(String(format: String(localized: "podcast_smart_duration_limit_format"), maxMinutes))
        }
        if !playlist.priorityShowIDs.isEmpty {
            parts.append(String(format: String(localized: "podcast_smart_priority_count_format"), playlist.priorityShowIDs.count))
        }
        return parts.joined(separator: " · ")
    }
}

struct PodcastSmartPlaylistEditorSheet: View {
    var existing: PodcastSmartPlaylist?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var symbol: String
    @State private var filter: PodcastEpisodeFilter
    @State private var sort: PodcastSmartPlaylist.SortOrder
    @State private var maxDurationMinutes: Int?
    @State private var showScopeMode: PodcastSmartPlaylist.ShowScopeMode
    @State private var selectedShowIDs: Set<String>
    @State private var showQuery = ""
    @State private var priorityShowIDs: [String]

    private var podcastStore: PodcastStore { PodcastStore.shared }
    private var tint: Color { ListeningSpace.podcast.tint }

    init(existing: PodcastSmartPlaylist? = nil) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _symbol = State(initialValue: existing?.symbol ?? "list.bullet.rectangle")
        _filter = State(initialValue: existing?.filter ?? .unplayed)
        _sort = State(initialValue: existing?.sort ?? .newestFirst)
        _maxDurationMinutes = State(initialValue: existing?.maxDurationMinutes)
        _showScopeMode = State(initialValue: existing?.showScopeMode ?? .all)
        _selectedShowIDs = State(initialValue: Set(existing?.selectedShowIDs ?? []))
        _priorityShowIDs = State(initialValue: existing?.priorityShowIDs ?? [])
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveDraft() {
        let draft = PodcastSmartPlaylist(
            id: existing?.id ?? UUID().uuidString,
            name: name,
            symbol: symbol,
            showScopeMode: showScopeMode,
            selectedShowIDs: Array(selectedShowIDs).sorted(),
            priorityShowIDs: priorityShowIDs,
            filter: filter,
            sort: sort,
            maxDurationMinutes: maxDurationMinutes,
            sortOrderIndex: existing?.sortOrderIndex ?? 0
        )
        PodcastSmartPlaylistStore.shared.save(draft)
        dismiss()
    }

    var body: some View {
        let shows = podcastStore.shows
        let showsByID = Dictionary(shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        NavigationStack {
            VStack(spacing: 0) {
                #if os(macOS)
                HStack {
                    Button("cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Text(existing == nil ? "podcast_smart_playlist_new" : "podcast_smart_playlist_edit")
                        .font(.headline)
                    Spacer()
                    Button("save") { saveDraft() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                        .tint(tint)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                Divider()
                #endif
                Form {
                    Section {
                        TextField("smart_playlist_name", text: $name)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(PodcastSmartPlaylist.symbolChoices, id: \.self) { choice in
                                    let active = symbol == choice
                                    Button {
                                        symbol = choice
                                    } label: {
                                        Image(systemName: choice)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(active ? .white : tint)
                                            .frame(width: 34, height: 34)
                                            .background(active ? tint : tint.opacity(0.12), in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    Section("podcast_smart_rules_section") {
                        Picker("podcast_filter", selection: $filter) {
                            Text("podcast_filter_unplayed").tag(PodcastEpisodeFilter.unplayed)
                            Text("podcast_filter_in_progress").tag(PodcastEpisodeFilter.inProgress)
                            Text("podcast_filter_downloaded").tag(PodcastEpisodeFilter.downloaded)
                            Text("podcast_filter_all").tag(PodcastEpisodeFilter.all)
                        }
                        Picker("podcast_smart_sort_title", selection: $sort) {
                            Text("podcast_order_newest").tag(PodcastSmartPlaylist.SortOrder.newestFirst)
                            Text("podcast_order_oldest").tag(PodcastSmartPlaylist.SortOrder.oldestFirst)
                            Text("podcast_sort_shortest").tag(PodcastSmartPlaylist.SortOrder.shortestFirst)
                            Text("podcast_sort_longest").tag(PodcastSmartPlaylist.SortOrder.longestFirst)
                        }
                        Picker("podcast_smart_duration_limit", selection: $maxDurationMinutes) {
                            Text("podcast_smart_duration_any").tag(Optional<Int>.none)
                            ForEach([15, 30, 45, 60], id: \.self) { minutes in
                                Text(String(format: String(localized: "podcast_smart_duration_limit_format"), minutes))
                                    .tag(Optional(minutes))
                            }
                        }
                    }

                    Section("podcast_smart_shows_section") {
                        Picker("podcast_smart_shows_scope", selection: $showScopeMode) {
                            Text("podcast_smart_shows_all").tag(PodcastSmartPlaylist.ShowScopeMode.all)
                            Text("podcast_smart_shows_include").tag(PodcastSmartPlaylist.ShowScopeMode.include)
                            Text("podcast_smart_shows_exclude").tag(PodcastSmartPlaylist.ShowScopeMode.exclude)
                        }
                        .onChange(of: showScopeMode) { _, _ in showQuery = "" }
                        if showScopeMode != .all && !shows.isEmpty {
                            HStack {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                                TextField("podcast_search_prompt", text: $showQuery)
                                    .textFieldStyle(.plain)
                                    .autocorrectionDisabled()
                                if !showQuery.isEmpty {
                                    Button { showQuery = "" } label: {
                                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text("a11y_clear_search"))
                                }
                            }
                            let search = PodcastHistoryFilter(showQuery)
                            let matches = search.isActive ? shows.filter {
                                search.matches(title: $0.title, subtitle: $0.author, showTitle: "")
                            } : shows
                            if matches.isEmpty { Text("no_results").foregroundStyle(.secondary) }
                            ForEach(matches) { show in
                                let included = selectedShowIDs.contains(show.id)
                                Button {
                                    if included { selectedShowIDs.remove(show.id) } else { selectedShowIDs.insert(show.id) }
                                } label: {
                                    HStack {
                                        Text(show.title).foregroundStyle(.primary).lineLimit(1)
                                        Spacer()
                                        if included {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(tint)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(included ? .isSelected : [])
                            }
                        }
                    }

                    if !shows.isEmpty {
                        Section {
                            ForEach(priorityShowIDs, id: \.self) { showID in
                                if let show = showsByID[showID] {
                                    HStack(spacing: 8) {
                                        Image(systemName: "arrow.up.to.line")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(tint)
                                        Text(show.title).lineLimit(1)
                                        Spacer()
                                        let idx = priorityShowIDs.firstIndex(of: showID) ?? 0
                                        Button {
                                            guard idx > 0 else { return }
                                            priorityShowIDs.swapAt(idx, idx - 1)
                                        } label: {
                                            Image(systemName: "chevron.up")
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(idx == 0)
                                        Button {
                                            priorityShowIDs.removeAll { $0 == showID }
                                        } label: {
                                            Image(systemName: "minus.circle.fill")
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            let prioritySet = Set(priorityShowIDs)
                            let available = shows.filter { !prioritySet.contains($0.id) }
                            if !available.isEmpty {
                                Menu {
                                    ForEach(available) { show in
                                        Button(show.title) {
                                            priorityShowIDs.append(show.id)
                                        }
                                    }
                                } label: {
                                    Label("podcast_smart_add_priority_show", systemImage: "plus.circle")
                                        .foregroundStyle(tint)
                                }
                            }
                        } header: {
                            Text("podcast_smart_priority_shows")
                        } footer: {
                            Text("podcast_smart_priority_shows_footer")
                        }
                    }

                    if let existing {
                        Section {
                            Button("delete", role: .destructive) {
                                PodcastSmartPlaylistStore.shared.delete(id: existing.id)
                                dismiss()
                            }
                        }
                    }
                }
                #if os(macOS)
                .formStyle(.grouped)
                #endif
            }
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 500, minHeight: 500, idealHeight: 560)
            #endif
            #if os(iOS)
            .navigationTitle(Text(existing == nil ? "podcast_smart_playlist_new" : "podcast_smart_playlist_edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("save") { saveDraft() }
                        .disabled(!canSave)
                        .tint(tint)
                }
            }
            #endif
        }
    }
}

struct PodcastAddMenu: View {
    let navigation: PodcastNavigationModel

    private var availability: PodcastAvailabilityService { PodcastAvailabilityService.shared }

    var body: some View {
        Menu {
            Button { navigation.showsDiscover = true } label: {
                Label("podcast_discover", systemImage: "magnifyingglass")
            }
            if !PodcastStore.shared.shows.isEmpty {
                Button { navigation.showsNewSmartPlaylist = true } label: {
                    Label("podcast_smart_playlist_new", systemImage: "sparkles.rectangle.stack")
                }
            }
            if availability.allowsCustomFeeds {
                Button {
                    navigation.showsAddFeed = true
                } label: {
                    Label("podcast_add_by_url", systemImage: "link")
                }
                Button {
                    navigation.showsOPMLImporter = true
                } label: {
                    Label("podcast_import_opml", systemImage: "square.and.arrow.down")
                }
            }
        } label: {
            Label("podcast_add", systemImage: "plus")
        }
        .accessibilityIdentifier("podcast.add")
    }
}

extension View {
    func podcastSmartPlaylistNavigation(_ navigation: PodcastNavigationModel) -> some View {
        modifier(PodcastSmartPlaylistNavigationModifier(navigation: navigation))
    }
}

private struct PodcastSmartPlaylistNavigationModifier: ViewModifier {
    @Bindable var navigation: PodcastNavigationModel

    func body(content: Content) -> some View {
        content
            .navigationDestination(item: $navigation.pushedSmartPlaylistID) { playlistID in
                PodcastSmartPlaylistDetailView(playlistID: playlistID)
            }
            .sheet(isPresented: $navigation.showsNewSmartPlaylist) {
                PodcastSmartPlaylistEditorSheet()
            }
    }
}
