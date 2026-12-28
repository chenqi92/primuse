import SwiftUI
import PrimuseKit

/// Lightweight bounded cache of aggregate playlist durations so scrolling never repeats SQL sums.
@MainActor
private final class PlaylistDurationCache {
    static let shared = PlaylistDurationCache()

    private struct Entry {
        let key: String
        let duration: Double
    }

    private var entries: [String: Entry] = [:]

    func duration(for playlistID: String, versionKey: String) -> Double? {
        guard let entry = entries[playlistID], entry.key == versionKey else { return nil }
        return entry.duration
    }

    func store(_ duration: Double, for playlistID: String, versionKey: String) {
        if entries.count >= 500 { entries.removeAll(keepingCapacity: true) }
        entries[playlistID] = Entry(key: versionKey, duration: duration)
    }
}

/// Renders `"N 首歌曲 · 42m"` using chunked SQL aggregate duration off the main thread.
private struct PlaylistSummarySubtitle: View {
    let playlistID: String
    let songCount: Int

    @Environment(MusicLibrary.self) private var library
    @State private var duration: Double?

    private var versionKey: String {
        "\(library.playlistContentVersion)#\(library.visibleSongCollectionRevision)#\(songCount)"
    }

    private var resolvedDuration: Double? {
        duration ?? PlaylistDurationCache.shared.duration(for: playlistID, versionKey: versionKey)
    }

    var body: some View {
        let durationText = resolvedDuration.flatMap(PlaylistListDisplayMode.formattedTotalDuration)
        HStack(spacing: 4) {
            Text(String(
                format: String(localized: "carplay_playlist_song_count_format"),
                songCount
            ))
            if let durationText {
                Text("·")
                Text(verbatim: durationText)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .task(id: "\(playlistID)#\(versionKey)") {
            let key = versionKey
            if let cached = PlaylistDurationCache.shared.duration(for: playlistID, versionKey: key) {
                duration = cached
                return
            }
            let memberIDs = library.playlistSongIDs[playlistID] ?? []
            guard !memberIDs.isEmpty else {
                PlaylistDurationCache.shared.store(0, for: playlistID, versionKey: key)
                duration = 0
                return
            }
            guard let reader = library.readableCatalogReader else { return }
            let computed = (try? await reader.read { try $0.totalDuration(songIDs: memberIDs) }) ?? 0
            guard !Task.isCancelled else { return }
            PlaylistDurationCache.shared.store(computed, for: playlistID, versionKey: key)
            duration = computed
        }
    }
}

extension PlaylistListView {
    /// 歌单列表行：增大封面至 54pt 并用总时长替代更新日期（基于曲库聚合，不物化曲目数组）。
    func playlistRow(_ playlist: Playlist, usesZoomSource: Bool = false) -> some View {
        let summary = library.songSummary(forPlaylist: playlist.id)
        return HStack(spacing: 12) {
            PlaylistArtworkView(playlist: playlist, size: 54, cornerRadius: 10)
                .if(usesZoomSource) { $0.mediaZoomSource(.playlist, id: playlist.id, shape: .roundedRect(10)) }

            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name).font(.body)
                PlaylistSummarySubtitle(playlistID: playlist.id, songCount: summary.count)
            }
            Spacer(minLength: 0)
        }
    }

    /// 歌单「封面」网格视图（#700）。
    func playlistCoversGrid(_ playlists: [Playlist]) -> some View {
        let columns = [GridItem(.adaptive(minimum: 150, maximum: 210), spacing: 14)]
        return ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(playlists) { playlist in
                    let summary = library.songSummary(forPlaylist: playlist.id)
                    NavigationLink(value: playlist) {
                        VStack(alignment: .leading, spacing: 6) {
                            PlaylistArtworkView(playlist: playlist, size: 168, cornerRadius: 12)
                                .frame(maxWidth: .infinity)
                                .aspectRatio(1, contentMode: .fit)
                                .mediaZoomSource(.playlist, id: playlist.id, shape: .roundedRect(12))
                            Text(playlist.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            PlaylistSummarySubtitle(playlistID: playlist.id, songCount: summary.count)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}
