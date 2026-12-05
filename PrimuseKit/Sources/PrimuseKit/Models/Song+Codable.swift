import Foundation

extension Song {
    private enum CodingKeys: String, CodingKey {
        case id, title, albumID, artistID, albumTitle, artistName, sourceArtistNames, albumArtistName, sourceAlbumArtistNames
        case trackNumber, discNumber, duration, fileFormat, filePath, serverFilePath, sourceID, fileSize
        case bitRate, sampleRate, bitDepth, genre, year, lastModified, dateAdded, dateAddedSubsecond, serverPlayCount
        case coverArtFileName, artistArtworkFileName, lyricsFileName, mvPath
        case replayGainTrackGain, replayGainTrackPeak, replayGainAlbumGain, replayGainAlbumPeak
        case cueSheetPath, cueStartTime, cueEndTime, sacdTrackNumber, isoAudioTrack, revision, titlePinyin, artistPinyin, albumPinyin
        case lyricsText, userMetadataEditedAt, audioVariants, serverLibraryID, audioCodec
        case effectiveBitDepth
        case serverDateAdded, serverAlbumDateAdded, contentMetadata, serverCatalogAlbum, isExternal
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var dateAdded = try container.decode(Date.self, forKey: .dateAdded)
        if let fraction = try container.decodeIfPresent(TimeInterval.self, forKey: .dateAddedSubsecond),
           (0..<1).contains(fraction) {
            dateAdded = Date(timeIntervalSinceReferenceDate: floor(dateAdded.timeIntervalSinceReferenceDate) + fraction)
        }
        self.init(
            id: try container.decode(String.self, forKey: .id),
            title: try container.decode(String.self, forKey: .title),
            albumID: try container.decodeIfPresent(String.self, forKey: .albumID),
            artistID: try container.decodeIfPresent(String.self, forKey: .artistID),
            albumTitle: try container.decodeIfPresent(String.self, forKey: .albumTitle),
            artistName: try container.decodeIfPresent(String.self, forKey: .artistName),
            sourceArtistNames: try container.decodeIfPresent([String].self, forKey: .sourceArtistNames),
            albumArtistName: try container.decodeIfPresent(String.self, forKey: .albumArtistName),
            trackNumber: try container.decodeIfPresent(Int.self, forKey: .trackNumber),
            discNumber: try container.decodeIfPresent(Int.self, forKey: .discNumber),
            duration: try container.decode(TimeInterval.self, forKey: .duration),
            fileFormat: try container.decode(AudioFormat.self, forKey: .fileFormat),
            filePath: try container.decode(String.self, forKey: .filePath),
            sourceID: try container.decode(String.self, forKey: .sourceID),
            fileSize: try container.decode(Int64.self, forKey: .fileSize),
            bitRate: try container.decodeIfPresent(Int.self, forKey: .bitRate),
            sampleRate: try container.decodeIfPresent(Int.self, forKey: .sampleRate),
            bitDepth: try container.decodeIfPresent(Int.self, forKey: .bitDepth),
            genre: try container.decodeIfPresent(String.self, forKey: .genre),
            year: try container.decodeIfPresent(Int.self, forKey: .year),
            lastModified: try container.decodeIfPresent(Date.self, forKey: .lastModified),
            dateAdded: dateAdded,
            serverPlayCount: try container.decodeIfPresent(Int.self, forKey: .serverPlayCount),
            coverArtFileName: try container.decodeIfPresent(String.self, forKey: .coverArtFileName),
            artistArtworkFileName: try container.decodeIfPresent(String.self, forKey: .artistArtworkFileName),
            lyricsFileName: try container.decodeIfPresent(String.self, forKey: .lyricsFileName),
            mvPath: try container.decodeIfPresent(String.self, forKey: .mvPath),
            replayGainTrackGain: try container.decodeIfPresent(Double.self, forKey: .replayGainTrackGain),
            replayGainTrackPeak: try container.decodeIfPresent(Double.self, forKey: .replayGainTrackPeak),
            replayGainAlbumGain: try container.decodeIfPresent(Double.self, forKey: .replayGainAlbumGain),
            replayGainAlbumPeak: try container.decodeIfPresent(Double.self, forKey: .replayGainAlbumPeak),
            cueSheetPath: try container.decodeIfPresent(String.self, forKey: .cueSheetPath),
            cueStartTime: try container.decodeIfPresent(TimeInterval.self, forKey: .cueStartTime),
            cueEndTime: try container.decodeIfPresent(TimeInterval.self, forKey: .cueEndTime),
            sacdTrackNumber: try container.decodeIfPresent(Int.self, forKey: .sacdTrackNumber),
            isoAudioTrack: try container.decodeIfPresent(ISOAudioTrack.self, forKey: .isoAudioTrack),
            revision: try container.decodeIfPresent(String.self, forKey: .revision),
            titlePinyin: try container.decodeIfPresent(String.self, forKey: .titlePinyin),
            artistPinyin: try container.decodeIfPresent(String.self, forKey: .artistPinyin),
            albumPinyin: try container.decodeIfPresent(String.self, forKey: .albumPinyin),
            lyricsText: try container.decodeIfPresent(String.self, forKey: .lyricsText),
            userMetadataEditedAt: try container.decodeIfPresent(Date.self, forKey: .userMetadataEditedAt),
            audioVariants: try container.decodeIfPresent([AudioVariant].self, forKey: .audioVariants),
            serverLibraryID: try container.decodeIfPresent(String.self, forKey: .serverLibraryID),
            // 不认识的值（更新版本加的编码）当作不知道，别让整首歌解不出来。
            audioCodec: try? container.decodeIfPresent(AudioFormat.self, forKey: .audioCodec),
            effectiveBitDepth: try container.decodeIfPresent(Int.self, forKey: .effectiveBitDepth),
            serverDateAdded: try container.decodeIfPresent(Date.self, forKey: .serverDateAdded),
            serverAlbumDateAdded: try container.decodeIfPresent(Date.self, forKey: .serverAlbumDateAdded),
            contentMetadata: try container.decodeIfPresent(SongContentMetadata.self, forKey: .contentMetadata),
            serverCatalogAlbum: try container.decodeIfPresent(ServerCatalogAlbumReference.self, forKey: .serverCatalogAlbum),
            isExternal: try container.decodeIfPresent(Bool.self, forKey: .isExternal),
            serverFilePath: try container.decodeIfPresent(String.self, forKey: .serverFilePath),
            sourceAlbumArtistNames: try container.decodeIfPresent([String].self, forKey: .sourceAlbumArtistNames)
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(albumID, forKey: .albumID)
        try container.encodeIfPresent(artistID, forKey: .artistID)
        try container.encodeIfPresent(albumTitle, forKey: .albumTitle)
        try container.encodeIfPresent(artistName, forKey: .artistName)
        try container.encodeIfPresent(sourceArtistNames, forKey: .sourceArtistNames)
        try container.encodeIfPresent(albumArtistName, forKey: .albumArtistName)
        try container.encodeIfPresent(sourceAlbumArtistNames, forKey: .sourceAlbumArtistNames)
        try container.encodeIfPresent(trackNumber, forKey: .trackNumber)
        try container.encodeIfPresent(discNumber, forKey: .discNumber)
        try container.encode(SongFiniteNumbers.duration(appliedPlaybackRange?.songDuration ?? duration), forKey: .duration)
        try container.encode(fileFormat, forKey: .fileFormat)
        try container.encode(filePath, forKey: .filePath)
        try container.encodeIfPresent(serverFilePath, forKey: .serverFilePath)
        try container.encode(sourceID, forKey: .sourceID)
        try container.encode(fileSize, forKey: .fileSize)
        try container.encodeIfPresent(bitRate, forKey: .bitRate)
        try container.encodeIfPresent(sampleRate, forKey: .sampleRate)
        try container.encodeIfPresent(bitDepth, forKey: .bitDepth)
        try container.encodeIfPresent(genre, forKey: .genre)
        try container.encodeIfPresent(year, forKey: .year)
        try container.encodeIfPresent(lastModified, forKey: .lastModified)
        try container.encode(dateAdded, forKey: .dateAdded)
        // Legacy ISO 8601 snapshots keep whole seconds. Preserve local import order within a second.
        if serverDateAdded == nil {
            let seconds = dateAdded.timeIntervalSinceReferenceDate
            let fraction = seconds - floor(seconds)
            if fraction > 0 { try container.encode(fraction, forKey: .dateAddedSubsecond) }
        }
        try container.encodeIfPresent(serverDateAdded, forKey: .serverDateAdded)
        try container.encodeIfPresent(serverAlbumDateAdded, forKey: .serverAlbumDateAdded)
        try container.encodeIfPresent(serverCatalogAlbum, forKey: .serverCatalogAlbum)
        try container.encodeIfPresent(isExternal, forKey: .isExternal)
        try container.encodeIfPresent(serverPlayCount, forKey: .serverPlayCount)
        try container.encodeIfPresent(coverArtFileName, forKey: .coverArtFileName)
        try container.encodeIfPresent(artistArtworkFileName, forKey: .artistArtworkFileName)
        try container.encodeIfPresent(lyricsFileName, forKey: .lyricsFileName)
        try container.encodeIfPresent(contentMetadata, forKey: .contentMetadata)
        try container.encodeIfPresent(referencedMusicVideoPath, forKey: .mvPath)
        try container.encodeIfPresent(replayGainTrackGain, forKey: .replayGainTrackGain)
        try container.encodeIfPresent(replayGainTrackPeak, forKey: .replayGainTrackPeak)
        try container.encodeIfPresent(replayGainAlbumGain, forKey: .replayGainAlbumGain)
        try container.encodeIfPresent(replayGainAlbumPeak, forKey: .replayGainAlbumPeak)
        try container.encodeIfPresent(cueSheetPath, forKey: .cueSheetPath)
        try container.encodeIfPresent(cueStartTime, forKey: .cueStartTime)
        try container.encodeIfPresent(cueEndTime, forKey: .cueEndTime)
        try container.encodeIfPresent(sacdTrackNumber, forKey: .sacdTrackNumber)
        try container.encodeIfPresent(isoAudioTrack, forKey: .isoAudioTrack)
        try container.encodeIfPresent(revision, forKey: .revision)
        try container.encodeIfPresent(titlePinyin, forKey: .titlePinyin)
        try container.encodeIfPresent(artistPinyin, forKey: .artistPinyin)
        try container.encodeIfPresent(albumPinyin, forKey: .albumPinyin)
        try container.encodeIfPresent(lyricsText, forKey: .lyricsText)
        try container.encodeIfPresent(userMetadataEditedAt, forKey: .userMetadataEditedAt)
        try container.encodeIfPresent(audioVariants, forKey: .audioVariants)
        try container.encodeIfPresent(serverLibraryID, forKey: .serverLibraryID)
        try container.encodeIfPresent(audioCodec, forKey: .audioCodec)
        try container.encodeIfPresent(effectiveBitDepth, forKey: .effectiveBitDepth)
    }
}
