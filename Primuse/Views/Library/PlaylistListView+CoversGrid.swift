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

    /// 歌单「封面」网格视图（#700 / #730）：手机竖屏固定 3 列、宽屏自适应扩展，完整支持分组折叠与隐藏过滤。
    func playlistCoversGrid(_ sections: PageSections) -> some View {
        let horizontalPadding: CGFloat = 16
        let spacing: CGFloat = 12
        return GeometryReader { geometry in
            let layout = PlaylistListDisplayMode.coversGridLayout(
                availableWidth: Double(geometry.size.width),
                horizontalPadding: Double(horizontalPadding),
                spacing: Double(spacing)
            )
            let columns = Array(
                repeating: GridItem(.flexible(), spacing: spacing, alignment: .top),
                count: layout.columns
            )
            let artworkSize = CGFloat(layout.cellWidth)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if let disliked = listedDislikedPlaylist {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                            dislikedPlaylistCoverCell(disliked, artworkSize: artworkSize)
                        }
                    }

                    ForEach(sections.groups) { section in
                        VStack(alignment: .leading, spacing: 12) {
                            groupHeader(section, in: sections.groups, leadingPadding: 14, verticalPadding: 10)
                                #if os(iOS)
                                .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 12))
                                #else
                                .background(PMColor.card.opacity(0.72), in: .rect(cornerRadius: 12))
                                #endif

                            if visibleExpandedGroupID == section.id {
                                if section.count == 0 {
                                    Text("no_playlists")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 14)
                                        .padding(.bottom, 4)
                                } else {
                                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                                        ForEach(section.playlists) { @Sendable playlist in
                                            LazyItemCell { playlistCoverCell(playlist, artworkSize: artworkSize) }
                                        }
                                        ForEach(section.smartPlaylists) { @Sendable smart in
                                            LazyItemCell { smartPlaylistCoverCell(smart, artworkSize: artworkSize) }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if !sections.ungroupedAISmartPlaylists.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            coversGridSectionTitle("ai_smart_playlists_section")
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                                ForEach(sections.ungroupedAISmartPlaylists) { @Sendable smart in
                                    LazyItemCell { smartPlaylistCoverCell(smart, artworkSize: artworkSize) }
                                }
                            }
                        }
                    }

                    if !sections.ungroupedRuleSmartPlaylists.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            coversGridSectionTitle("rule_smart_playlists_section")
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                                ForEach(sections.ungroupedRuleSmartPlaylists) { @Sendable smart in
                                    LazyItemCell { smartPlaylistCoverCell(smart, artworkSize: artworkSize) }
                                }
                            }
                        }
                    }

                    if !sections.ungroupedPlaylists.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            if let title = ungroupedSectionTitle {
                                coversGridSectionTitle(title)
                            }
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                                ForEach(sections.ungroupedPlaylists) { @Sendable playlist in
                                    LazyItemCell { playlistCoverCell(playlist, artworkSize: artworkSize) }
                                }
                            }
                        }
                    }

                    hiddenPlaylistsGridRow
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 12)
            }
        }
    }

    private func coversGridSectionTitle(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
    }

    private func playlistCoverCell(_ playlist: Playlist, artworkSize: CGFloat) -> some View {
        NavigationLink(value: playlist) {
            VStack(alignment: .leading, spacing: 6) {
                PlaylistArtworkView(playlist: playlist, size: artworkSize, cornerRadius: 10)
                    .mediaZoomSource(.playlist, id: playlist.id, shape: .roundedRect(10))
                Text(playlist.name)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu { iosPlaylistContextMenu(for: playlist) }
    }

    private func dislikedPlaylistCoverCell(_ disliked: Playlist, artworkSize: CGFloat) -> some View {
        NavigationLink(value: disliked) {
            VStack(alignment: .leading, spacing: 6) {
                PlaylistArtworkView(playlist: disliked, size: artworkSize, cornerRadius: 10)
                    .mediaZoomSource(.playlist, id: disliked.id, shape: .roundedRect(10))
                Text(disliked.name)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            copyToServerButton(for: disliked)
            DislikedPlaylistHideButton()
        }
    }

    private func smartPlaylistCoverCell(_ smart: SmartPlaylist, artworkSize: CGFloat) -> some View {
        let isAI = smart.effectiveKind == .ai
        return NavigationLink(value: smart) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(
                            colors: isAI
                                ? [.pink.opacity(0.78), .orange.opacity(0.72)]
                                : [.purple.opacity(0.7), .blue.opacity(0.7)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ))
                    Image(systemName: isAI ? "sparkles" : "slider.horizontal.3")
                        .font(.system(size: max(22, artworkSize * 0.28), weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: artworkSize, height: artworkSize)
                .mediaZoomSource(.smartPlaylist, id: smart.id, shape: .roundedRect(10))

                Text(smart.name)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .contextMenu { smartPlaylistContextMenu(smart) }
    }
}
