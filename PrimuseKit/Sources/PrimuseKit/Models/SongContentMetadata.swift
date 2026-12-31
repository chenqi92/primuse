import Foundation

/// A completed file inspection can carry no tags; partial reads remain eligible for backfill.
public struct SongContentMetadata: Codable, Hashable, Sendable {
    // 存储字段的先后按内存布局排:整段内联在 Song 的少用字段盒子里,多出一截就会把盒子撑出
    // 512 字节那一档(见 SongCompactStorageTests)。内嵌音轨清单只占一个指针,排在两个字符串
    // 后面;布尔值落在 `iTunesAdvisory` 标记位后面的空隙里。
    public var releaseType: String?
    public var copyright: String?
    private var mediaTracksStorage: MediaTracksStorage?
    public var iTunesAdvisory: Int?
    public var isFileInspectionComplete: Bool
    var artistCreditsInspected = false
    /// 文件里内嵌的章节数(m4b/m4a 的章节轨或 Nero 章节表、长 MP3 的 CHAP 帧),读标签时顺手数的。
    /// nil 是还没数过;读完整个 moov 没找到章节记 0。资料库「有声书」那一行的章数按它算,
    /// 见 `SpokenWordChapterTally`。
    public var embeddedChapterCount: Int?

    public var embeddedMediaTracks: EmbeddedMediaTrackInventory? {
        get { mediaTracksStorage?.payload.embeddedMediaTracks }
        set {
            var next = mediaTracksStorage?.payload ?? SongAuxiliaryTags()
            next.embeddedMediaTracks = newValue
            mediaTracksStorage = next.isEmpty ? nil : MediaTracksStorage(next)
        }
    }
    internal var auxiliaryTags: SongAuxiliaryTags? {
        get { mediaTracksStorage?.payload }
        set { mediaTracksStorage = newValue.flatMap { $0.isEmpty ? nil : MediaTracksStorage($0) } }
    }

    private indirect enum MediaTracksStorage: Hashable, Sendable {
        case value(SongAuxiliaryTags)
        init(_ payload: SongAuxiliaryTags) { self = .value(payload) }
        var payload: SongAuxiliaryTags { switch self { case .value(let p): p } }
    }

    var snapshotValue: Self? {
        if artistCreditsInspected, !hasValues, !isFileInspectionComplete,
           embeddedChapterCount == nil, embeddedMediaTracks == nil { return nil }
        return self
    }

    private enum CodingKeys: String, CodingKey {
        case releaseType, iTunesAdvisory, copyright, isFileInspectionComplete
        case embeddedChapterCount = "chapters"
        case embeddedMediaTracks = "mediaTracks"
        case comment, mood, language, composer, lyricist, releaseDateTag, bpm, albumVersion, artistCredits
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        releaseType = try container.decodeIfPresent(String.self, forKey: .releaseType)
        copyright = try container.decodeIfPresent(String.self, forKey: .copyright)
        iTunesAdvisory = try container.decodeIfPresent(Int.self, forKey: .iTunesAdvisory)
        isFileInspectionComplete = try container.decode(Bool.self, forKey: .isFileInspectionComplete)
        embeddedChapterCount = try container.decodeIfPresent(Int.self, forKey: .embeddedChapterCount)
        let tracks = try container.decodeIfPresent(EmbeddedMediaTrackInventory.self, forKey: .embeddedMediaTracks)
        let artistCredits = try container.decodeIfPresent([TrackArtistCredit].self, forKey: .artistCredits)
        let aux = SongAuxiliaryTags(
            embeddedMediaTracks: tracks,
            comment: try container.decodeIfPresent(String.self, forKey: .comment),
            mood: try container.decodeIfPresent(String.self, forKey: .mood),
            language: try container.decodeIfPresent(String.self, forKey: .language),
            composer: try container.decodeIfPresent(String.self, forKey: .composer),
            lyricist: try container.decodeIfPresent(String.self, forKey: .lyricist),
            releaseDateTag: try container.decodeIfPresent(Int.self, forKey: .releaseDateTag),
            bpm: try container.decodeIfPresent(Int.self, forKey: .bpm),
            albumVersion: try container.decodeIfPresent(String.self, forKey: .albumVersion),
            artistCredits: artistCredits
        )
        auxiliaryTags = aux
        artistCreditsInspected = artistCredits != nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(releaseType, forKey: .releaseType)
        try container.encodeIfPresent(iTunesAdvisory, forKey: .iTunesAdvisory)
        try container.encodeIfPresent(copyright, forKey: .copyright)
        try container.encode(isFileInspectionComplete, forKey: .isFileInspectionComplete)
        try container.encodeIfPresent(embeddedChapterCount, forKey: .embeddedChapterCount)
        try container.encodeIfPresent(embeddedMediaTracks, forKey: .embeddedMediaTracks)
        try container.encodeIfPresent(comment, forKey: .comment)
        try container.encodeIfPresent(mood, forKey: .mood)
        try container.encodeIfPresent(language, forKey: .language)
        try container.encodeIfPresent(composer, forKey: .composer)
        try container.encodeIfPresent(lyricist, forKey: .lyricist)
        try container.encodeIfPresent(releaseDateTag, forKey: .releaseDateTag)
        try container.encodeIfPresent(bpm, forKey: .bpm)
        try container.encodeIfPresent(albumVersion, forKey: .albumVersion)
        try container.encodeIfPresent(auxiliaryTags?.artistCredits, forKey: .artistCredits)
    }

    public init(
        iTunesAdvisory: Int? = nil,
        copyright: String? = nil,
        isFileInspectionComplete: Bool = false,
        releaseType: String? = nil,
        embeddedChapterCount: Int? = nil,
        embeddedMediaTracks: EmbeddedMediaTrackInventory? = nil,
        comment: String? = nil,
        mood: String? = nil,
        language: String? = nil,
        composer: String? = nil,
        lyricist: String? = nil,
        releaseDateTag: Int? = nil,
        bpm: Int? = nil,
        albumVersion: String? = nil,
        artistCredits: [TrackArtistCredit]? = nil
    ) {
        self.releaseType = releaseType
        self.isFileInspectionComplete = isFileInspectionComplete
        self.iTunesAdvisory = iTunesAdvisory
        let text = copyright?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.copyright = text?.isEmpty == false ? text : nil
        self.embeddedChapterCount = embeddedChapterCount.map { max(0, $0) }
        self.artistCreditsInspected = artistCredits != nil
        self.auxiliaryTags = SongAuxiliaryTags(
            embeddedMediaTracks: embeddedMediaTracks, comment: comment, mood: mood,
            language: language, composer: composer, lyricist: lyricist, releaseDateTag: releaseDateTag, bpm: bpm, albumVersion: albumVersion, artistCredits: artistCredits
        )
    }

    public var isExplicit: Bool { iTunesAdvisory == 1 || iTunesAdvisory == 4 }
    public var hasValues: Bool {
        iTunesAdvisory != nil || copyright != nil || releaseType != nil || auxiliaryTags?.hasTagValues == true
    }

    /// Keep the track's own editable fields, including deliberate deletions, while accepting album and technical data.
    static func preservingTrackTags(from previous: Self?, in incoming: Self?) -> Self? {
        let prior = previous?.auxiliaryTags
        var tags = incoming?.auxiliaryTags ?? SongAuxiliaryTags()
        tags.comment = prior?.comment
        tags.mood = prior?.mood
        tags.language = prior?.language
        tags.composer = prior?.composer
        tags.lyricist = tags.lyricist ?? prior?.lyricist
        tags.bpm = prior?.bpm
        tags.releaseDateTag = prior?.releaseDateTag
        var result = incoming ?? Self()
        result.auxiliaryTags = tags
        return result == Self() ? nil : result
    }
}

public extension SongContentMetadata {
    var releaseDateTag: Int? {
        get { auxiliaryTags?.releaseDateTag }
        set {
            guard newValue != releaseDateTag else { return }
            var tags = auxiliaryTags ?? SongAuxiliaryTags()
            tags.releaseDateTag = newValue
            auxiliaryTags = tags
        }
    }
}

public extension Song {
    var releaseDateTag: Int? {
        get {
            guard let tag = contentMetadata?.releaseDateTag, ArtistReleaseDate(tag: tag)?.year == year else { return nil }
            return tag
        }
        set {
            let date = ArtistReleaseDate(tag: newValue)
            let tag = date?.year == year ? date?.detailTag : nil
            guard contentMetadata?.releaseDateTag != tag else { return }
            var metadata = contentMetadata ?? SongContentMetadata()
            metadata.releaseDateTag = tag
            contentMetadata = metadata == SongContentMetadata() ? nil : metadata
        }
    }

    var releaseDateText: String? { ArtistReleaseDate.text(year: year, detailTag: releaseDateTag) }
}
