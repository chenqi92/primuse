import PrimuseKit

extension MetadataService.SongMetadata {
    mutating func mergeLeadingTags(from extra: FileMetadataReader.Metadata) {
        contentMetadata = extra.contentMetadata?.fillingMissing(from: contentMetadata) ?? contentMetadata
        hasEmbeddedDescriptiveMetadata = hasEmbeddedDescriptiveMetadata || extra.hasDescriptiveMetadata
        if let names = extra.sourceArtistNames {
            sourceArtistNames = names
            embeddedArtist = extra.artist
            artist = extra.artist
        }
        mergeEmbeddedFields(extra.embeddedLyricFields, prepend: true)
    }

    func refreshTrackMetadata(in song: inout Song) {
        song.contentMetadata = .mergingTrackMetadata(for: song, incoming: contentMetadata)
        if artist == song.artistName, let sourceArtistNames { song.sourceArtistNames = sourceArtistNames }
    }
}
