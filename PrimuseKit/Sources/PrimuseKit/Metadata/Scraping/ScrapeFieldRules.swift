import Foundation

public extension ScrapedMetadataMergePolicy.Candidate {
    init(_ fields: ScrapedMetadataMergePolicy.Fields) {
        self.init(title: fields.title, artist: fields.artist, albumArtist: fields.albumArtist,
                  album: fields.albumTitle, year: fields.year, releaseDateTag: fields.releaseDateTag, genres: fields.genre.map { [$0] },
                  trackNumber: fields.trackNumber, discNumber: fields.discNumber)
    }
}

public enum ScrapeField: String, CaseIterable, Codable, Sendable {
    case title, artist, album, albumArtist, year, track, disc, genre, cover, lyrics

    public static let tags = Set(allCases.filter { $0.part == .metadata })

    public var part: ScrapeParts {
        switch self {
        case .cover: .cover
        case .lyrics: .lyrics
        default: .metadata
        }
    }

    public func changed(from old: ScrapedMetadataMergePolicy.Fields, to new: ScrapedMetadataMergePolicy.Fields) -> Bool {
        switch self {
        case .title: old.title != new.title
        case .artist: old.artist != new.artist || old.sourceArtistNames != new.sourceArtistNames
        case .album: old.albumTitle != new.albumTitle
        case .albumArtist: old.albumArtist != new.albumArtist
        case .year: old.year != new.year || old.releaseDateTag != new.releaseDateTag
        case .track: old.trackNumber != new.trackNumber
        case .disc: old.discNumber != new.discNumber
        case .genre: old.genre != new.genre
        case .cover, .lyrics: false
        }
    }

    public func hasValue(in tags: ScrapedMetadataMergePolicy.Fields, hasCover: Bool, hasLyrics: Bool) -> Bool {
        func present(_ text: String?) -> Bool {
            text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        switch self {
        case .title: return present(tags.title)
        case .artist: return present(tags.artist)
        case .album: return present(tags.albumTitle)
        case .albumArtist: return present(tags.albumArtist)
        case .year: return (tags.year ?? 0) > 0
        case .track: return (tags.trackNumber ?? 0) > 0
        case .disc: return (tags.discNumber ?? 0) > 0
        case .genre: return present(tags.genre)
        case .cover: return hasCover
        case .lyrics: return hasLyrics
        }
    }
}

public enum ScrapeFieldMode: String, Codable, CaseIterable, Sendable {
    case inherit, skip, fillMissing, overwrite
}

public struct ScrapeFieldPreference: Equatable, Codable, Sendable {
    public var mode: ScrapeFieldMode
    public var preferredSource: String?

    public init(mode: ScrapeFieldMode = .inherit, preferredSource: String? = nil) {
        self.mode = mode
        self.preferredSource = preferredSource
    }
}

public struct ScrapeFieldRules: Equatable, Codable, Sendable {
    private var preferences: [String: ScrapeFieldPreference] = [:]

    public init() {}

    public subscript(_ field: ScrapeField) -> ScrapeFieldPreference {
        get { preferences[field.rawValue] ?? .init() }
        set { preferences[field.rawValue] = newValue == .init() ? nil : newValue }
    }

    public func request(parts: ScrapeParts = .all, overwriteByDefault: Bool, fillOnly: Bool = false) -> ScrapeFieldRequest {
        var request = ScrapeFieldRequest()
        for field in ScrapeField.allCases where parts.contains(field.part) {
            let mode = self[field].mode
            guard mode != .skip else { continue }
            request.fields.insert(field)
            if !fillOnly && (mode == .overwrite || (mode == .inherit && overwriteByDefault)) {
                request.overwrites.insert(field)
            }
        }
        return request
    }
}

public struct ScrapeFieldRequest: Sendable, Equatable, Codable {
    public var fields: Set<ScrapeField> = []
    public var overwrites: Set<ScrapeField> = []

    public init() {}

    public func needed(for tags: ScrapedMetadataMergePolicy.Fields, hasCover: Bool, hasLyrics: Bool,
                       titleIsPlaceholder: Bool = false) -> Self {
        var result = self
        result.fields = fields.filter { field in
            overwrites.contains(field) || (field == .title && titleIsPlaceholder)
                || !field.hasValue(in: tags, hasCover: hasCover, hasLyrics: hasLyrics)
        }
        result.overwrites.formIntersection(result.fields)
        return result
    }

    /// `fields` has already been narrowed against the current row. An album artist is
    /// independent of the track artist, including when one of those two fields is skipped.
    public func merging(_ original: ScrapedMetadataMergePolicy.Fields,
                        candidate: ScrapedMetadataMergePolicy.Candidate) -> ScrapedMetadataMergePolicy.Fields {
        let proposed = ScrapedMetadataMergePolicy.merged(original, with: candidate, overwrite: true)
        var result = original
        if fields.contains(.title) { result.title = proposed.title }
        if fields.contains(.artist) {
            result.artist = proposed.artist
            result.sourceArtistNames = proposed.sourceArtistNames
        }
        if fields.contains(.album) { result.albumTitle = proposed.albumTitle }
        if fields.contains(.albumArtist), candidate.albumArtist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            result.albumArtist = proposed.albumArtist
        }
        if fields.contains(.year), (candidate.year ?? 0) > 0 {
            result.year = proposed.year
            result.releaseDateTag = proposed.releaseDateTag
        }
        if fields.contains(.track), (candidate.trackNumber ?? 0) > 0 { result.trackNumber = proposed.trackNumber }
        if fields.contains(.disc), (candidate.discNumber ?? 0) > 0 { result.discNumber = proposed.discNumber }
        if fields.contains(.genre) { result.genre = proposed.genre }
        return result
    }
}

/// Pure routing, stage-timing, and UTF-8 response preview policies for metadata scraping.
public enum ScraperStageRoutingPolicy {
    private static let lyricsOnlyDomainSuffixes: [String] = [
        "lrclib.net",
        "amll.dev",
        "lrc.cx",
    ]

    public static func isLyricsOnlyEndpointHost(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return false }
        return lyricsOnlyDomainSuffixes.contains { domain in
            host == domain || host.hasSuffix("." + domain)
        }
    }

    /// True when a custom scraper configuration can only serve lyrics (either by
    /// declared capabilities or because all remote endpoints target lyrics-only services).
    public static func isLyricsOnlyCustomConfig(
        capabilities: [String],
        endpointURLs: [String]
    ) -> Bool {
        let normalizedCaps = Set(
            capabilities.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let declaresMetadataOrCover = normalizedCaps.contains("metadata") || normalizedCaps.contains("cover")
        if !declaresMetadataOrCover {
            return true
        }
        let hosts = endpointURLs.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return URLComponents(string: trimmed)?.host
        }
        return !hosts.isEmpty && hosts.allSatisfy(isLyricsOnlyEndpointHost)
    }

    /// Whether a scraper source should participate at all for the current `needs` flags.
    public static func shouldIncludeSource(
        needsMetadata: Bool,
        needsCover: Bool,
        needsLyrics: Bool,
        usesDirectLyricsLookup: Bool,
        isLyricsOnlyCustom: Bool
    ) -> Bool {
        guard needsMetadata || needsCover || needsLyrics else { return false }
        if !needsLyrics && (usesDirectLyricsLookup || isLyricsOnlyCustom) {
            return false
        }
        return true
    }

    /// Checks whether a custom scraper's configured rules can populate at least one requested tag field.
    public static func canProduceAnyMetadataField(
        _ requestedFields: Set<ScrapeField>,
        searchRule: ScraperJSONRule?,
        detailRule: ScraperJSONRule?,
        hasLiveDetailEndpoint: Bool
    ) -> Bool {
        guard !requestedFields.isEmpty else { return false }
        var producible = producibleSearchFields(for: searchRule)
        if hasLiveDetailEndpoint {
            producible.formUnion(producibleDetailFields(for: detailRule))
        } else if let detailRule {
            switch detailRule.format {
            case .hashCatalogDetail, .quotedCatalogDetail, .groupedCatalogDetail:
                producible.formUnion([.title, .artist, .album])
            default:
                break
            }
        }
        return !producible.isDisjoint(with: requestedFields)
    }

    private static func producibleSearchFields(for rule: ScraperJSONRule?) -> Set<ScrapeField> {
        guard let rule else {
            return [.title, .artist, .album, .year, .track, .genre]
        }
        switch rule.format {
        case .albumCatalogSearch:
            return [.title, .artist, .album, .year, .genre]
        case .envelopeCatalogSearch:
            return [.title, .artist, .album, .year, .track, .genre]
        case .hashCatalogSearch, .quotedCatalogSearch, .groupedCatalogSearch:
            return [.title, .artist, .album]
        case .json:
            guard let fields = rule.fields else {
                return [.title, .artist, .album, .year, .track, .genre]
            }
            return mappedFields(from: fields.keys, allowsDetailOnlyFields: false)
        default:
            return []
        }
    }

    private static func producibleDetailFields(for rule: ScraperJSONRule?) -> Set<ScrapeField> {
        guard let rule else { return ScrapeField.tags }
        switch rule.format {
        case .albumCatalogDetail:
            return [.title, .artist, .album, .year, .genre]
        case .envelopeCatalogDetail:
            return [.title, .artist, .album, .year, .track, .genre]
        case .hashCatalogDetail, .quotedCatalogDetail, .groupedCatalogDetail:
            return [.title, .artist, .album]
        case .json:
            guard let fields = rule.fields else { return ScrapeField.tags }
            return mappedFields(from: fields.keys, allowsDetailOnlyFields: true)
        default:
            return []
        }
    }

    private static func mappedFields<S: Sequence>(
        from keys: S,
        allowsDetailOnlyFields: Bool
    ) -> Set<ScrapeField> where S.Element == String {
        var result: Set<ScrapeField> = []
        for key in keys {
            switch key {
            case "title": result.insert(.title)
            case "artist": result.insert(.artist)
            case "album": result.insert(.album)
            case "year": result.insert(.year)
            case "trackNumber": result.insert(.track)
            case "genres": result.insert(.genre)
            case "albumArtist" where allowsDetailOnlyFields: result.insert(.albumArtist)
            case "discNumber" where allowsDetailOnlyFields: result.insert(.disc)
            default: break
            }
        }
        return result
    }

    /// Decodes a bounded prefix of `data` without splitting multi-byte UTF-8 sequences
    /// and truncates strictly on Swift `Character` boundaries.
    public static func responsePreview(_ data: Data, maxCharacters: Int = 200) -> String {
        guard !data.isEmpty, maxCharacters > 0 else { return "" }
        let byteCap = max(64, maxCharacters * 4 + 16)
        let boundedSlice: Data
        let hitByteCap: Bool
        if data.count > byteCap {
            boundedSlice = trimIncompleteUTF8Tail(Data(data.prefix(byteCap)))
            hitByteCap = true
        } else {
            boundedSlice = trimIncompleteUTF8Tail(data)
            hitByteCap = boundedSlice.count < data.count
        }
        guard !boundedSlice.isEmpty else { return "<binary \(data.count)B>" }
        guard let decoded = String(data: boundedSlice, encoding: .utf8) else {
            return "<non-utf8 \(data.count)B>"
        }
        if decoded.count > maxCharacters {
            return String(decoded.prefix(maxCharacters)) + "…"
        }
        return hitByteCap ? decoded + "…" : decoded
    }

    private static func trimIncompleteUTF8Tail(_ bytes: Data) -> Data {
        guard !bytes.isEmpty else { return bytes }
        let array = [UInt8](bytes)
        var index = array.count - 1
        var continuationCount = 0
        while index >= 0, (array[index] & 0b1100_0000) == 0b1000_0000, continuationCount < 3 {
            continuationCount += 1
            index -= 1
        }
        guard index >= 0 else { return bytes }
        let lead = array[index]
        let expectedLength: Int
        switch lead {
        case 0x00...0x7F: expectedLength = 1
        case 0xC2...0xDF: expectedLength = 2
        case 0xE0...0xEF: expectedLength = 3
        case 0xF0...0xF4: expectedLength = 4
        default: return bytes
        }
        let actualLength = array.count - index
        if actualLength < expectedLength {
            return Data(array.prefix(index))
        }
        return bytes
    }

    public static func stageTimingSummary(
        metadataMs: Int,
        coverMs: Int,
        lyricsMs: Int,
        totalMs: Int,
        skippedLyricsOnlyCount: Int = 0
    ) -> String {
        var parts = [
            "total=\(totalMs)ms",
            "metadata=\(metadataMs)ms",
            "cover=\(coverMs)ms",
            "lyrics=\(lyricsMs)ms",
        ]
        if skippedLyricsOnlyCount > 0 {
            parts.append("skippedLyricsOnly=\(skippedLyricsOnlyCount)")
        }
        return parts.joined(separator: " ")
    }
}
