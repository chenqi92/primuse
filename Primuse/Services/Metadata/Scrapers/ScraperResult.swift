import Foundation
import PrimuseKit

extension ArtistReleaseDate {
    static func fromScraper(_ item: [String: Any]) -> Self? {
        for key in ["releaseDate", "year"] {
            if let raw = item[key] as? String, let value = Self(text: String(raw.prefix { $0 != "T" && $0 != " " })) {
                return value
            }
            if let number = item[key] as? NSNumber, let value = Self(tag: number.intValue) { return value }
        }
        return nil
    }
}

struct ScraperSearchItem: Sendable {
    let externalId: String
    let source: MusicScraperType
    let title: String
    var artist: String?
    var album: String?
    var year: Int?
    var releaseDateTag: Int?
    var durationMs: Int?
    var coverUrl: String?
    var trackNumber: Int?
    var genres: [String]?
    var artistAliases: [String] = []
}

struct ScraperSearchResult: Sendable {
    let items: [ScraperSearchItem]
    let source: MusicScraperType

    var isEmpty: Bool { items.isEmpty }

    static func empty(_ source: MusicScraperType) -> ScraperSearchResult {
        ScraperSearchResult(items: [], source: source)
    }
}

struct ScraperDetail: Sendable {
    let externalId: String
    let source: MusicScraperType
    let title: String
    var artist: String?
    var albumArtist: String?
    var album: String?
    var year: Int?
    var releaseDateTag: Int?
    var trackNumber: Int?
    var discNumber: Int?
    var durationMs: Int?
    var genres: [String]?
    var coverUrl: String?
    var artistAliases: [String] = []

    func hasTag(_ field: ScrapeField) -> Bool {
        switch field {
        case .title: !title.isEmpty
        case .artist: artist != nil
        case .album: album != nil
        case .albumArtist: albumArtist != nil
        case .year: year != nil
        case .track: trackNumber != nil
        case .disc: discNumber != nil
        case .genre: genres?.isEmpty == false
        case .cover, .lyrics: false
        }
    }
}

extension ScrapedMetadataMergePolicy.Candidate {
    init(_ detail: ScraperDetail) {
        self.init(
            title: detail.title,
            artist: detail.artist,
            albumArtist: detail.albumArtist,
            album: detail.album,
            year: detail.year, releaseDateTag: detail.releaseDateTag,
            genres: detail.genres,
            trackNumber: detail.trackNumber,
            discNumber: detail.discNumber
        )
    }
}

struct ScraperLyricsResult: Sendable {
    let source: MusicScraperType
    var lrcContent: String?
    var plainText: String?
    var format: LyricsFormat

    init(source: MusicScraperType, lrcContent: String? = nil, plainText: String? = nil) {
        self.source = source
        self.lrcContent = lrcContent
        self.plainText = plainText
        self.format = LyricsFormat.detect(lrcContent ?? plainText)
    }

    var hasLyrics: Bool {
        (lrcContent != nil && !lrcContent!.isEmpty) ||
        (plainText != nil && !plainText!.isEmpty)
    }
}

struct ScraperCoverResult: Sendable {
    let source: MusicScraperType
    let coverUrl: String
    var thumbnailUrl: String?
}

struct ScrapeResult: Sendable {
    var review = ScrapeReviewCatalog()
    var detail: ScraperDetail?
    var coverData: Data?
    var lyrics: [PrimuseKit.LyricLine]?
    var errors: [String]
    var unavailableSourceIDs: [ScrapeParts: Set<String>] = [:]
    var unavailableParts: ScrapeParts = []
    var retryAfter: TimeInterval = 5
}

enum ScraperIdentity {
    static func normalized(_ text: String?) -> String {
        ExternalTrackMatchPolicy.normalize(text ?? "")
    }

    static func artistMatches(_ requested: String?, _ candidate: String?, aliases: [String] = []) -> Bool {
        let wanted = Set(ExternalTrackMatchPolicy.artistTokens(requested ?? ""))
        let names = ([candidate].compactMap { $0 } + aliases).flatMap(ExternalTrackMatchPolicy.artistTokens)
        return !wanted.isEmpty && !wanted.isDisjoint(with: names)
    }

    static func titleMatches(_ requested: String, _ candidate: String) -> Bool {
        let lhs = ExternalTrackMatchPolicy.splitTitle(requested)
        let rhs = ExternalTrackMatchPolicy.splitTitle(candidate)
        return !lhs.core.isEmpty && lhs.core == rhs.core && lhs.markers == rhs.markers
    }

    static func matchTier(_ item: ScraperSearchItem, title: String, artist: String?) -> Int {
        let requested = filenameTitle(title, matching: item.artist, aliases: item.artistAliases) ?? title
        let clean = requested.replacingOccurrences(of: #"^\d+[.\s]+"#, with: "", options: .regularExpression)
        guard titleMatches(clean, item.title) else { return 4 }
        guard !normalized(artist).isEmpty else { return 0 }
        if artistMatches(artist, item.artist, aliases: item.artistAliases) { return 0 }
        return normalized(item.artist).isEmpty ? 1 : 3
    }

    static func albumTier(_ requested: String?, _ candidate: String?) -> Int {
        let wanted = normalized(requested)
        guard !wanted.isEmpty else { return 0 }
        let actual = normalized(candidate)
        if actual == wanted { return 0 }
        return actual.isEmpty ? 1 : 2
    }

    static func containsHan(_ value: String) -> Bool {
        value.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
    }

    /// A filename prefix can supply a second spelling, but it must be confirmed
    /// by a returned artist identity before it is removed from the title.
    static func filenameTitle(_ title: String, matching artist: String?, aliases: [String] = []) -> String? {
        guard let split = MediaMetadataTextRepair.fileNameIdentity(fromBaseName: title),
              artistMatches(split.artist, artist, aliases: aliases) else { return nil }
        return split.title
    }
}

struct ScraperAlbum: Identifiable, Sendable {
    let externalID: String
    let source: MusicScraperType
    let title: String
    var artist: String?
    var year: Int?
    var releaseDateTag: Int?
    var trackCount: Int?
    var edition: String?

    var id: String { source.rawValue + ":" + externalID }
}

/// Suggestions stay inside the selected release and never assign one track to two files.
enum AlbumMetadataMatching {
    static func assignments(songs: [Song], tracks: [ScraperDetail]) -> [String: String] {
        var options: [String: [String]] = [:]
        for song in songs {
            let title = normalizedTitle(song.title)
            let durationCompatible = tracks.filter { track in
                if song.duration > 0, let milliseconds = track.durationMs, milliseconds > 0,
                   abs(song.duration - Double(milliseconds) / 1000) > 8 { return false }
                return true
            }
            let candidates = durationCompatible.filter { track in
                if let disc = song.discNumber, disc > 0,
                   let remoteDisc = track.discNumber, remoteDisc != disc { return false }
                return true
            }
            let titled = candidates.filter { !title.isEmpty && normalizedTitle($0.title) == title }
            let numbered = candidates.filter { track in
                guard let number = song.trackNumber ?? fileTrackNumber(song.filePath), number > 0 else { return false }
                return track.trackNumber == number
            }
            // A known title conflicting with track order needs an explicit choice.
            if !titled.isEmpty {
                let exact = titled.filter { candidate in numbered.contains { $0.externalId == candidate.externalId } }
                options[song.id] = (exact.isEmpty ? titled : exact).map(\.externalId)
            } else if !title.isEmpty {
                // Previously separate singles often carry disc 1 even when the album places them on disc 2+.
                let crossDiscTitled = durationCompatible.filter { normalizedTitle($0.title) == title }
                if crossDiscTitled.count == 1 {
                    options[song.id] = [crossDiscTitled[0].externalId]
                }
            } else if isNumberOnlyTitle(song.title) {
                options[song.id] = numbered.map(\.externalId)
            }
            if options[song.id] == nil, isNumberOnlyTitle(song.title) {
                options[song.id] = numbered.map(\.externalId)
            }
        }
        let unique = options.compactMapValues { $0.count == 1 ? $0.first : nil }
        let uses = Dictionary(grouping: unique.keys, by: { unique[$0]! })
        return unique.filter { uses[$0.value]?.count == 1 }
    }

    static func proposals(song: Song, track: ScraperDetail, album: ScraperAlbum? = nil) -> [TagCleanupProposal] {
        let resolvedAlbum = nonEmpty(track.album) ?? nonEmpty(album?.title)
        let resolvedAlbumArtist = nonEmpty(track.albumArtist) ?? nonEmpty(album?.artist)
        let resolvedYear = track.year ?? album?.year
        let values: [(TagCleanupField, String?, String?)] = [
            (.title, song.title, track.title),
            (.artist, song.artistName, track.artist),
            (.albumArtist, song.albumArtistName, resolvedAlbumArtist),
            (.album, song.albumTitle, resolvedAlbum),
            (.year, song.year.map(String.init), resolvedYear.map(String.init)),
            (.genre, song.genre, track.genres?.joined(separator: "; ")),
            (.trackNumber, song.trackNumber.map(String.init), track.trackNumber.map(String.init)),
            (.discNumber, song.discNumber.map(String.init), track.discNumber.map(String.init)),
        ]
        return values.compactMap { field, old, proposed in
            guard let proposed, !proposed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  proposed != old else { return nil }
            return TagCleanupProposal(songID: song.id, field: field, oldValue: old,
                                      newValue: proposed, reason: .unifiedSpelling)
        }
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func normalizedTitle(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*\d{1,3}[\s._-]+"#, with: "", options: .regularExpression)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    private static func isNumberOnlyTitle(_ title: String) -> Bool {
        title.range(of: #"(?i)^\s*(track\s*)?\d{1,3}(\.[a-z0-9]{2,4})?\s*$"#, options: .regularExpression) != nil
    }

    private static func fileTrackNumber(_ path: String) -> Int? {
        let stem = (path as NSString).lastPathComponent
        let digits = stem.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        return Int(digits)
    }
}
