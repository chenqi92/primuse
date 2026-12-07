import Foundation
import PrimuseKit

extension FileMetadataReader.Metadata {
    mutating func finishReadingArtistCredits(fileExtension: String) {
        guard contentMetadata?.artistCredits == nil, hasTechnicalProperties,
              let format = AudioFormat.from(fileExtension: fileExtension), TrackArtistCredit.taggedFormats.contains(format) else { return }
        var content = contentMetadata ?? SongContentMetadata()
        content.artistCredits = []
        contentMetadata = content
    }

    mutating func mergeLeadingTags(from extra: Self) {
        var leading = extra
        leading.fillMissing(from: self)
        contentMetadata = leading.contentMetadata
        if let names = leading.sourceArtistNames {
            sourceArtistNames = names
            artist = leading.artist
        }
        includeLyricTracks(leading.embeddedLyricFields)
    }
}

extension FileMetadataReader {
    /// M4A files keep ReplayGain in iTunes freeform items. The AVFoundation pass reads ID3.
    static func applyISOBaseMediaReplayGainFallback(
        to metadata: inout Metadata,
        data: Data,
        fileExtension: String
    ) {
        guard isoBaseMediaExtensions.contains(fileExtension.lowercased()) else { return }
        if let content = ISOBaseMediaLyricsParser.contentMetadata(in: data) {
            var inspected = content.fillingMissing(from: metadata.contentMetadata)
            inspected.artistCredits = EmbeddedTagMetadataParser.parse(head: data, fileExtension: fileExtension)?.artistCredits ?? []
            metadata.contentMetadata = inspected
        }
        guard let tags = ISOBaseMediaLyricsParser.replayGainTags(in: data) else {
            return
        }
        metadata.replayGainTrackGain = metadata.replayGainTrackGain ?? tags.trackGain
        metadata.replayGainTrackPeak = metadata.replayGainTrackPeak ?? tags.trackPeak
        metadata.replayGainAlbumGain = metadata.replayGainAlbumGain ?? tags.albumGain
        metadata.replayGainAlbumPeak = metadata.replayGainAlbumPeak ?? tags.albumPeak
    }
}
