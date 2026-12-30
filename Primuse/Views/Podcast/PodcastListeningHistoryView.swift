import PrimuseKit
import SwiftUI

struct PodcastListeningHistoryView: View {
    let navigation: PodcastNavigationModel

    var body: some View {
        PodcastHistoryContent(navigation: navigation, history: PodcastStore.shared.listeningHistory())
    }
}

private struct PodcastHistoryContent: View {
    let navigation: PodcastNavigationModel
    let history: [PodcastListeningHistoryEntry]

    @State private var query = ""
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []

    private var store: PodcastStore { PodcastStore.shared }
    private var tint: Color { ListeningSpace.podcast.tint }

    var body: some View {
        let filter = PodcastHistoryFilter(query)
        let entries = filter.isActive ? history.filter {
            filter.matches(title: $0.episode.title, subtitle: $0.episode.subtitle, showTitle: $0.showTitle)
        } : history
        Group {
            if history.isEmpty {
                emptyState
            } else {
                historyList(entries)
                    #if os(iOS)
                    .scrollDismissesKeyboard(.immediately)
                    .searchable(text: $query, prompt: Text("podcast_search_episodes_prompt"))
                    #endif
            }
        }
        #if os(iOS)
        .navigationTitle("podcast_listening_history")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { iosToolbar(entries: entries) }
        #endif
        .onChange(of: entries.map(\.id)) { _, validIDs in
            selectedIDs = PodcastHistoryFilter.visibleSelection(selectedIDs, in: validIDs)
            if validIDs.isEmpty { isSelecting = false }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            macHeader(entries: [])
            #endif
            ContentUnavailableView {
                Label("podcast_listening_history", systemImage: "clock.arrow.circlepath")
            } description: {
                Text("podcast_listening_history_empty")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func historyList(_ entries: [PodcastListeningHistoryEntry]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                #if os(macOS)
                macHeader(entries: entries)
                MacLibraryFindField(text: $query, prompt: "podcast_search_episodes_prompt",
                                    width: nil, accessibilityIdentifier: "podcast.history.search")
                    .padding(.bottom, 12)
                #endif
                if entries.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                ForEach(entries) { entry in
                    row(entry)
                    Divider()
                        .padding(.leading, isSelecting ? 96 : 64)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, isSelecting ? 88 : 24)
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                selectionFooter(entries: entries)
            }
        }
    }

    #if os(macOS)
    private func macHeader(entries: [PodcastListeningHistoryEntry]) -> some View {
        HStack(spacing: 12) {
            PodcastInlineBackButton()
            Text("podcast_listening_history")
                .font(.title2.weight(.bold))
                .foregroundStyle(PMColor.text)
            Spacer(minLength: 8)
            if !entries.isEmpty {
                if isSelecting {
                    Button(
                        allSelected(in: entries) ? "batch_deselect_all" : "batch_select_all"
                    ) {
                        toggleSelectAll(in: entries)
                    }
                    .buttonStyle(.bordered)
                    Button("done") {
                        endSelecting()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tint)
                } else {
                    Button("batch_select") {
                        isSelecting = true
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(.vertical, 12)
    }
    #endif

    #if os(iOS)
    @ToolbarContentBuilder
    private func iosToolbar(entries: [PodcastListeningHistoryEntry]) -> some ToolbarContent {
        if !entries.isEmpty {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allSelected(in: entries) ? "batch_deselect_all" : "batch_select_all") {
                        toggleSelectAll(in: entries)
                    }
                    .tint(tint)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("done") { endSelecting() }
                        .fontWeight(.semibold)
                        .tint(tint)
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("batch_select") { isSelecting = true }
                        .tint(tint)
                }
            }
        }
    }
    #endif

    private func row(_ entry: PodcastListeningHistoryEntry) -> some View {
        let isSelected = selectedIDs.contains(entry.id)
        return HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? tint : .secondary)
                    .frame(width: 24)
            }

            Button {
                if isSelecting {
                    toggleSelection(entry.id)
                } else {
                    navigation.open(episodeID: entry.episode.id)
                }
            } label: {
                HStack(spacing: 12) {
                    PodcastArtwork(episode: entry.episode, show: entry.show, size: 52, cornerRadius: 10)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: entry.episode.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 6) {
                            if !entry.showTitle.isEmpty {
                                Text(verbatim: entry.showTitle)
                                    .lineLimit(1)
                            }
                            Text(verbatim: "·")
                            Text(verbatim: entry.lastListenedAt.formatted(date: .abbreviated, time: .shortened))
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        statusCaption(for: entry)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isSelecting {
                Button {
                    markUnplayed([entry.episode])
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(tint)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("podcast_mark_unplayed"))
                .accessibilityLabel(Text("podcast_mark_unplayed"))
                .accessibilityIdentifier("podcast.history.markUnplayed.\(entry.id)")
            }
        }
        .padding(.vertical, 10)
        .contextMenu {
            Button {
                markUnplayed([entry.episode])
            } label: {
                Label("podcast_mark_unplayed", systemImage: "arrow.uturn.backward.circle")
            }
            if let show = entry.show {
                Button {
                    navigation.open(showID: show.id)
                } label: {
                    Label(show.title, systemImage: "waveform")
                }
            }
        }
    }

    @ViewBuilder
    private func statusCaption(for entry: PodcastListeningHistoryEntry) -> some View {
        if entry.isFinished {
            Label("podcast_played", systemImage: "checkmark.circle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        } else if entry.duration > 0 {
            let remaining = max(0, entry.duration - entry.position)
            HStack(spacing: 6) {
                ProgressView(value: entry.fractionComplete)
                    .tint(tint)
                    .frame(width: 48)
                Text(verbatim: PodcastFormat.remaining(remaining))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func selectionFooter(entries: [PodcastListeningHistoryEntry]) -> some View {
        let selectedEpisodes = entries.filter { selectedIDs.contains($0.id) }.map(\.episode)
        return HStack {
            Button {
                markUnplayed(selectedEpisodes)
                endSelecting()
            } label: {
                Text(
                    verbatim: String(
                        format: String(localized: "podcast_mark_selected_unplayed %lld"),
                        selectedEpisodes.count
                    )
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
            .disabled(selectedEpisodes.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func allSelected(in entries: [PodcastListeningHistoryEntry]) -> Bool {
        !entries.isEmpty && entries.allSatisfy { selectedIDs.contains($0.id) }
    }

    private func toggleSelectAll(in entries: [PodcastListeningHistoryEntry]) {
        if allSelected(in: entries) {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(entries.map(\.id))
        }
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func endSelecting() {
        isSelecting = false
        selectedIDs.removeAll()
    }

    private func markUnplayed(_ episodes: [PodcastEpisode]) {
        guard !episodes.isEmpty else { return }
        PMHaptics.playbackModeToggled()
        store.markEpisodesUnplayed(episodes)
    }
}
