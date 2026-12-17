import SwiftUI
import PrimuseKit

struct SongloftPlaylistHistoryTarget: Identifiable {
    let id: String
    let playlistID: Int64
    let sourceID: String
    let fingerprint: String
}

extension PlaylistDetailView {
    var songloftHistoryTarget: SongloftPlaylistHistoryTarget? {
        guard let mirror = SongloftPlaybackContext.mirror(playlist.id),
              let source = sourcesStore.source(id: mirror.source), source.type == .songloft, !sourceManager.isSourceManuallyOffline(source),
              source.isEnabled, !source.isDeleted else { return nil }
        return SongloftPlaylistHistoryTarget(
            id: playlist.id, playlistID: mirror.playlist, sourceID: source.id,
            fingerprint: MusicSourceSecurityRevision.scopedFingerprint(for: source)
        )
    }
}

struct SongloftPlaylistHistorySheet: View {
    let target: SongloftPlaylistHistoryTarget
    let play: (Song) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(SourceManager.self) private var sourceManager
    @Environment(MusicLibrary.self) private var library
    @State private var phase = Phase.loading
    @State private var request = UUID()
    @State private var hasProgress = false
    @State private var confirmsClear = false
    @State private var clearing = false
    @State private var clearFailed = false

    private enum Phase {
        case loading
        case failed
        case loaded([SongloftPlaylistHistoryRow], playable: Set<String>)
    }

    private var currentSource: MusicSource? {
        guard let source = sourcesStore.source(id: target.sourceID),
              source.isEnabled, !source.isDeleted, !sourceManager.isSourceManuallyOffline(source),
              MusicSourceSecurityRevision.scopedFingerprint(for: source) == target.fingerprint else { return nil }
        return source
    }

    var body: some View {
        NavigationStack {
            #if os(macOS)
            VStack(spacing: 0) {
                HStack {
                    Text("stats_style_history").font(.headline)
                    Spacer()
                    Button("refresh", systemImage: "arrow.clockwise") { request = UUID() }
                    Button("done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                .padding()
                Divider()
                history
            }
            #else
            history
                .navigationTitle("stats_style_history")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("done") { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("refresh", systemImage: "arrow.clockwise") { request = UUID() }
                    }
                }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 520, minHeight: 380, idealHeight: 560)
        #endif
        .task(id: request) { await load() }
        .onChange(of: currentSource == nil) { _, unavailable in
            if unavailable { dismiss() }
        }
    }

    private var history: some View {
        VStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if hasProgress {
                Divider()
                Button("spoken_word_clear_progress", systemImage: "arrow.counterclockwise", role: .destructive) {
                    confirmsClear = true
                }
                .disabled(clearing)
                .padding()
                .confirmationDialog("spoken_word_clear_progress", isPresented: $confirmsClear, titleVisibility: .visible) {
                    Button("clear", role: .destructive) { clearProgress() }
                    Button("cancel", role: .cancel) {}
                } message: {
                    Text(verbatim: "Songloft")
                }
            }
        }
        .alert("connection_failed", isPresented: $clearFailed) {
            Button("retry") { clearProgress() }
            Button("cancel", role: .cancel) {}
        }
    }

    private func clearProgress() {
        guard !clearing, let source = currentSource,
              let provider = sourceManager.connector(for: source) as? any SongloftProgressAccess else { return }
        clearing = true
        Task {
            defer { clearing = false }
            do {
                try await provider.clearPlaylistProgress(id: target.playlistID)
                guard currentSource != nil else { return }
                hasProgress = false
                request = UUID()
            } catch { clearFailed = true }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed:
            ContentUnavailableView {
                Label("connection_failed", systemImage: "exclamationmark.triangle")
            } actions: {
                Button("retry") { request = UUID() }
            }
        case .loaded(let entries, let playable):
            if entries.isEmpty {
                ContentUnavailableView("no_recorded_playback", systemImage: "clock.arrow.circlepath")
            } else {
                List(entries) { entry in
                    let canPlay = entry.memberSongID.map(playable.contains) == true
                    Button {
                        guard currentSource != nil, let id = entry.memberSongID,
                              library.contains(songID: id, inPlaylist: target.id),
                              let song = library.unobservedVisibleSong(id: id), song.isPlayable,
                              song.sourceID == target.sourceID else { return }
                        dismiss()
                        play(song)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: entry.title).font(.body.weight(.medium)).lineLimit(2)
                                if let artist = entry.artist, !artist.isEmpty {
                                    Text(verbatim: artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Text(entry.playedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(ListeningRankText.playCount(entry.playCount))
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            if canPlay {
                                Image(systemName: "play.fill").font(.caption).foregroundStyle(.tint)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canPlay)
                }
                .listStyle(.plain)
            }
        }
    }

    private func load() async {
        guard let source = currentSource,
              let provider = sourceManager.connector(for: source) as? any SongloftPlaylistHistoryConnector else {
            phase = .failed
            return
        }
        phase = .loading
        hasProgress = false
        do {
            let rows = try await provider.playlistHistory(id: target.playlistID)
            let ids = rows.compactMap(\.memberSongID)
            let candidates = await library.sourceVisibleSongsOffTheMain(target.sourceID, ids: ids) ?? []
            let wanted = Set(candidates.lazy.filter(\.isPlayable).map(\.id))
            let members = library.rawSongIDs(forPlaylist: target.id)
            let available = await Task.detached(priority: .userInitiated) {
                wanted.intersection(members)
            }.value
            guard !Task.isCancelled, currentSource != nil else { return }
            phase = .loaded(rows, playable: available.subtracting(library.locallyRemovedMirrorSongs(in: target.id)))
            if let remote = provider as? any SongloftProgressAccess,
               let cursor = try? await remote.playlistProgress(id: target.playlistID),
               !Task.isCancelled, currentSource != nil {
                hasProgress = cursor.song != nil || cursor.completed || cursor.invalid
            }
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed
        }
    }
}
