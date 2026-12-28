#if !os(macOS)
import SwiftUI
import PrimuseKit

/// Displays bounded in-folder search results inside `HomeFolderDetailScrollView` (#711):
/// direct matches inside the currently open folder first, followed by a dedicated section
/// for matches found inside subfolders.
struct HomeFolderSearchResultsView: View {
    let results: LibraryFolderSearchResults
    let bottomPadding: CGFloat

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        ScrollView {
            if results.isEmpty {
                ContentUnavailableView.search
                    .padding(.top, 48)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if !results.directMatches.isEmpty {
                        sectionHeader(Text("tab_songs"), isFirst: true)
                        songCard(results.directMatches, playQueue: results.directMatches)
                    }
                    if !results.subfolderMatches.isEmpty {
                        sectionHeader(Text("folder_search_subfolders_section"), isFirst: results.directMatches.isEmpty)
                        subfolderCard(results.subfolderMatches)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, bottomPadding)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionHeader(_ title: Text, isFirst: Bool) -> some View {
        title
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 16)
            .padding(.top, isFirst ? 8 : 24)
            .padding(.bottom, 7)
            .accessibilityAddTraits(.isHeader)
    }

    private func songCard(_ songs: [Song], playQueue: [Song]) -> some View {
        let queueIDs = playQueue.map(\.id)
        return LazyVStack(spacing: 0) {
            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                SongRowView(
                    song: song,
                    isPlaying: player.currentSong?.id == song.id,
                    trackNumber: index + 1,
                    largestTrackNumber: songs.count
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture {
                    HomeDiscoveryPlayback.play(
                        ids: queueIDs,
                        startingAt: song.id,
                        startingOffset: index,
                        library: library,
                        player: player
                    )
                }
                if index < songs.count - 1 {
                    Divider().padding(.leading, 72)
                }
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func subfolderCard(_ matches: [LibraryFolderSubfolderMatch]) -> some View {
        let queueIDs = matches.map(\.song.id)
        return LazyVStack(spacing: 0) {
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, match in
                VStack(alignment: .leading, spacing: 2) {
                    SongRowView(
                        song: match.song,
                        isPlaying: player.currentSong?.id == match.song.id
                    )
                    if !match.relativeSubfolder.isEmpty {
                        Label(match.relativeSubfolder, systemImage: "folder")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.leading, 60)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture {
                    HomeDiscoveryPlayback.play(
                        ids: queueIDs,
                        startingAt: match.song.id,
                        startingOffset: index,
                        library: library,
                        player: player
                    )
                }
                if index < matches.count - 1 {
                    Divider().padding(.leading, 72)
                }
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
#endif
