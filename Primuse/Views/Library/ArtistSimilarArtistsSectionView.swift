import SwiftUI
import PrimuseKit

/// 艺人详情页的「曲库内相似艺人」货架：通过 Last.fm 相似艺人按点查匹配用户曲库，
/// 仅在曲库中至少命中一位相似艺人时显示。
struct ArtistSimilarArtistsSectionView: View {
    let artist: Artist

    @Environment(MusicLibrary.self) private var library
    @State private var similarArtists: [Artist] = []

    private var taskID: String {
        "\(artist.id)#\(library.visibleSongCollectionRevision)#\(NetworkMonitor.shared.pathGeneration)"
    }

    var body: some View {
        Group {
            if !similarArtists.isEmpty {
                #if os(macOS)
                macShelf
                #else
                iosShelf
                #endif
            }
        }
        .task(id: taskID) {
            guard NetworkMonitor.shared.allowsAutomaticInternetRequests,
                  !NetworkMonitor.shared.isConstrained else { return }
            let candidates = await SimilarArtistsService.shared.similarArtists(for: artist.name)
            guard !Task.isCancelled else { return }
            similarArtists = SimilarArtistsService.matchingLibraryArtists(
                for: artist,
                candidates: candidates,
                in: library,
                limit: 12
            )
        }
    }

    #if os(iOS)
    private var iosShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("artist_similar_artists")
                .font(.title3.weight(.bold))
                .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(similarArtists) { item in
                        NavigationLink(value: item) {
                            VStack(spacing: 8) {
                                ArtistArtworkView(artist: item, size: 108, cornerRadius: 54)
                                    .shadow(color: .black.opacity(0.16), radius: 8, y: 4)

                                Text(verbatim: item.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(verbatim: LibraryCountText.songs(item.songCount))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 108)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
            .pmStopsAtVerticalBar()
            .contentMargins(.horizontal, 0, for: .scrollContent)
        }
        .accessibilityIdentifier("artistDetail.similarArtists")
    }
    #endif

    #if os(macOS)
    private var macShelf: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("artist_similar_artists")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(PMColor.text)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(similarArtists) { item in
                        NavigationLink(value: item) {
                            VStack(spacing: 8) {
                                ArtistArtworkView(artist: item, size: 108, cornerRadius: 54)
                                    .shadow(color: .black.opacity(0.20), radius: 8, y: 4)

                                Text(verbatim: item.name)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(PMColor.text)
                                    .lineLimit(1)

                                Text(verbatim: LibraryCountText.songs(item.songCount))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(PMColor.textFaint)
                                    .lineLimit(1)
                            }
                            .frame(width: 108)
                        }
                        .buttonStyle(.plain)
                        .pmHoverLift()
                    }
                }
            }
        }
        .accessibilityIdentifier("artistDetail.similarArtists")
    }
    #endif
}
