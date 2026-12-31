import Foundation

/// Dependency-free metadata recovered from containers that AVFoundation does
/// not consistently inspect, especially when the caller only owns bounded
/// head/tail ranges from a remote file.
public struct EmbeddedTagMetadata: Equatable, Sendable {
    public var title: String?
    public var artist: String?
    public var artists: [String]?
    public var albumTitle: String?
    public var releaseType: String?
    public var albumArtist: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var releaseDateTag: Int?
    public var genre: String?
    public var lyrics: String?
    public var lyricsLanguageCode: String?
    public var translatedLyrics: String?
    public var translatedLyricsLanguageCode: String?
    public var languageTaggedLyrics: [String: String]
    public var languageTaggedTranslations: [String: String]
    /// 不止一份原文歌词时按在文件里的先后都记下（`lyrics` 是按设置挑出来的那份），见 `EmbeddedLyricsVariantPolicy`。
    public var lyricsVariants: [EmbeddedLyricsVariant]
    public var lyricFields: [EmbeddedLyricField] = []
    public var coverArtData: Data?
    public var replayGainTrackGain: Double?
    public var replayGainTrackPeak: Double?
    public var replayGainAlbumGain: Double?
    public var replayGainAlbumPeak: Double?
    public var comment: String?
    public var mood: String?
    public var language: String?
    public var composer: String?
    public var lyricist: String?
    public var bpm: Int?
    /// 专辑版本(`AlbumVersionPolicy.tagKeys`)。
    public var albumVersion: String?
    public var artistCredits: [TrackArtistCredit] = []

    public init(
        title: String? = nil, artist: String? = nil, artists: [String]? = nil,
        albumTitle: String? = nil, releaseType: String? = nil, albumArtist: String? = nil,
        trackNumber: Int? = nil, discNumber: Int? = nil, year: Int? = nil, releaseDateTag: Int? = nil, genre: String? = nil,
        lyrics: String? = nil, lyricsLanguageCode: String? = nil,
        translatedLyrics: String? = nil, translatedLyricsLanguageCode: String? = nil,
        languageTaggedLyrics: [String: String] = [:], languageTaggedTranslations: [String: String] = [:],
        lyricsVariants: [EmbeddedLyricsVariant] = [], coverArtData: Data? = nil,
        replayGainTrackGain: Double? = nil, replayGainTrackPeak: Double? = nil,
        replayGainAlbumGain: Double? = nil, replayGainAlbumPeak: Double? = nil,
        comment: String? = nil, mood: String? = nil, language: String? = nil,
        composer: String? = nil, lyricist: String? = nil, bpm: Int? = nil, albumVersion: String? = nil
    ) {
        self.title = title; self.artist = artist; self.artists = artists
        self.albumTitle = albumTitle; self.releaseType = releaseType; self.albumArtist = albumArtist
        self.trackNumber = trackNumber; self.discNumber = discNumber; self.year = year; self.genre = genre
        self.releaseDateTag = releaseDateTag
        self.lyrics = lyrics; self.lyricsLanguageCode = lyricsLanguageCode
        self.translatedLyrics = translatedLyrics; self.translatedLyricsLanguageCode = translatedLyricsLanguageCode
        self.languageTaggedLyrics = languageTaggedLyrics
        self.languageTaggedTranslations = languageTaggedTranslations
        self.lyricsVariants = lyricsVariants; self.coverArtData = coverArtData
        self.replayGainTrackGain = replayGainTrackGain; self.replayGainTrackPeak = replayGainTrackPeak
        self.replayGainAlbumGain = replayGainAlbumGain; self.replayGainAlbumPeak = replayGainAlbumPeak
        self.comment = comment; self.mood = mood; self.language = language
        self.composer = composer; self.lyricist = lyricist; self.bpm = bpm; self.albumVersion = albumVersion
    }

    public var isEmpty: Bool {
        title == nil && artist == nil && albumTitle == nil && releaseType == nil && albumArtist == nil
            && trackNumber == nil && discNumber == nil && year == nil && genre == nil
            && lyrics == nil && translatedLyrics == nil
            && languageTaggedLyrics.isEmpty && languageTaggedTranslations.isEmpty && lyricFields.isEmpty
            && coverArtData == nil && replayGainTrackGain == nil && replayGainTrackPeak == nil
            && replayGainAlbumGain == nil && replayGainAlbumPeak == nil
            && comment == nil && mood == nil && language == nil && composer == nil && lyricist == nil && bpm == nil && albumVersion == nil && artistCredits.isEmpty
    }

    mutating func fillMissing(from fallback: EmbeddedTagMetadata) {
        title = title ?? fallback.title
        artist = artist ?? fallback.artist
        artists = artists ?? fallback.artists
        albumTitle = albumTitle ?? fallback.albumTitle
        releaseType = releaseType ?? fallback.releaseType
        albumArtist = albumArtist ?? fallback.albumArtist
        trackNumber = trackNumber ?? fallback.trackNumber
        discNumber = discNumber ?? fallback.discNumber
        year = year ?? fallback.year
        if year == fallback.year { releaseDateTag = releaseDateTag ?? fallback.releaseDateTag }
        genre = genre ?? fallback.genre
        comment = comment ?? fallback.comment
        mood = mood ?? fallback.mood
        language = language ?? fallback.language
        composer = composer ?? fallback.composer
        lyricist = lyricist ?? fallback.lyricist
        bpm = bpm ?? fallback.bpm
        albumVersion = albumVersion ?? fallback.albumVersion
        for credit in fallback.artistCredits where !artistCredits.contains(credit) { artistCredits.append(credit) }
        EmbeddedLyricField.merge(fallback.lyricFields, into: &lyricFields)
        if lyrics == nil {
            lyrics = fallback.lyrics
            lyricsLanguageCode = fallback.lyricsLanguageCode
            lyricsVariants = fallback.lyricsVariants
        } else if lyrics == fallback.lyrics, lyricsLanguageCode == nil {
            lyricsLanguageCode = fallback.lyricsLanguageCode
        }
        if let chosen = EmbeddedLyricsVariantPolicy.merge(
            fallback.lyrics, languageCode: fallback.lyricsLanguageCode, variants: fallback.lyricsVariants,
            current: lyrics, currentLanguage: lyricsLanguageCode, into: &lyricsVariants, preferringIncomingOrder: false
        ) {
            lyrics = chosen.text
            lyricsLanguageCode = chosen.languageCode ?? lyricsLanguageCode
        }
        if translatedLyrics == nil {
            translatedLyrics = fallback.translatedLyrics
            translatedLyricsLanguageCode = fallback.translatedLyricsLanguageCode
        } else if translatedLyrics == fallback.translatedLyrics, translatedLyricsLanguageCode == nil {
            translatedLyricsLanguageCode = fallback.translatedLyricsLanguageCode
        }
        languageTaggedLyrics.merge(fallback.languageTaggedLyrics) { current, _ in current }
        languageTaggedTranslations.merge(fallback.languageTaggedTranslations) { current, _ in current }
        coverArtData = coverArtData ?? fallback.coverArtData
        replayGainTrackGain = replayGainTrackGain ?? fallback.replayGainTrackGain
        replayGainTrackPeak = replayGainTrackPeak ?? fallback.replayGainTrackPeak
        replayGainAlbumGain = replayGainAlbumGain ?? fallback.replayGainAlbumGain
        replayGainAlbumPeak = replayGainAlbumPeak ?? fallback.replayGainAlbumPeak
    }
}
