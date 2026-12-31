import Foundation
import PrimuseKit

extension SubsonicChild {
    var recordingArtistCredits: [TrackArtistCredit] {
        let linked = artists?.compactMap {
            TrackArtistCredit(sourceArtistID: $0.id, name: SubsonicSource.cleaned($0.name, unknown: "[Unknown Artist]"))
        } ?? []
        if !linked.isEmpty { return linked }
        let name = SubsonicSource.cleaned(artist, unknown: "[Unknown Artist]")
        return TrackArtistCredit(sourceArtistID: artistId, name: name).map { [$0] } ?? []
    }

    func contentMetadata(
        releaseType: String?,
        albumVersion: String?,
        artistCredits: [TrackArtistCredit]
    ) -> SongContentMetadata? {
        let credits = songwritingCredits
        let authors = credits.composer == nil && credits.lyricist == nil ? nil
            : SongContentMetadata(composer: credits.composer, lyricist: credits.lyricist)
        return SongContentMetadata.filling(
            releaseType: releaseType, albumVersion: albumVersion,
            artistCredits: artistCredits.isEmpty ? nil : artistCredits, into: authors
        )
    }
}

extension SubsonicSource {
    static func distinctArtistNames(from artists: [SubsonicArtistID3]?) -> [String] {
        artists?.compactMap {
            cleaned($0.name, unknown: "[Unknown Artist]")
        }.reduce(into: [String]()) { result, name in
            guard !result.contains(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            }) else { return }
            result.append(name)
        } ?? []
    }
}
