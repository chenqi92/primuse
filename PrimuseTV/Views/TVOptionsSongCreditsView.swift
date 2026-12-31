#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVOptionsSongMetadataLines: View {
    let song: Song
    let artistNameConfiguration: ArtistNameConfiguration

    struct Row: Identifiable, Equatable {
        let id: String
        let label: String
        let value: String

        var formattedLine: String { label + " · " + value }
    }

    static func rows(
        for song: Song,
        artistNameConfiguration: ArtistNameConfiguration
    ) -> [Row] {
        var result: [Row] = []
        if let albumArtist = song.displayAlbumArtistName(configuration: artistNameConfiguration) {
            result.append(Row(
                id: "albumArtist",
                label: String(localized: "album_metadata_album_artist"),
                value: albumArtist
            ))
        }
        if let lyricist = song.displayLyricist {
            result.append(Row(
                id: "lyricist",
                label: String(localized: "song_info_lyricist"),
                value: lyricist
            ))
        }
        if let composer = song.displayComposer {
            result.append(Row(
                id: "composer",
                label: String(localized: "tag_editor_composer"),
                value: composer
            ))
        }
        return result
    }

    var body: some View {
        ForEach(Self.rows(for: song, artistNameConfiguration: artistNameConfiguration)) { row in
            Text(verbatim: row.formattedLine)
                .tvFont(.meta)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(2)
                .padding(.top, 4)
                .accessibilityIdentifier("tvOptions.songInfo.\(row.id)")
        }
    }
}
#endif
