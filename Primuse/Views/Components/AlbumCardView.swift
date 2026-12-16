import SwiftUI
import PrimuseKit

struct AlbumCardView: View {
    let album: Album
    var size: CGFloat? = nil
    var showsSongCount = false
    var isIntelligentRecommendation = false
    var subtitle: String? = nil
    var usesCoverZoomSource = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AlbumArtworkView(album: album, size: size, cornerRadius: 10)
                .aspectRatio(1, contentMode: .fit)
                .searchRecommendationOverlay(isRecommended: isIntelligentRecommendation)
                .if(usesCoverZoomSource) {
                    $0.mediaZoomSource(.album, id: album.id, shape: .roundedRect(10))
                }

            VStack(alignment: .leading, spacing: 2) {
                Text(album.displayTitle)
                    .font(.caption)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Text(verbatim: subtitle ?? album.artistName ?? String(localized: "unknown_artist"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if showsSongCount {
                    Text(LibraryCountText.songs(album.songCount))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
