import Foundation

public enum SongStreamingProvider: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case appleMusic
    case youtubeMusic
    case spotify
    case deezer
    case netease
    case qqMusic

    public var id: String { rawValue }
}

public struct AppleMusicTrackMatch: Equatable, Hashable, Sendable {
    public let url: URL
    public let trackName: String
    public let artistName: String?

    public init(url: URL, trackName: String, artistName: String?) {
        self.url = url
        self.trackName = trackName
        self.artistName = artistName
    }
}

public enum SongStreamingLinkPolicy {
    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    private static let chineseStorefronts: Set<String> = ["CN", "HK", "MO", "TW", "SG"]

    public static func searchQuery(title: String, artist: String?) -> String? {
        let cleanedTitle = collapsedWhitespace(title)
        guard !cleanedTitle.isEmpty else { return nil }

        guard let artist, !ExternalTrackMatchPolicy.artistTokens(artist).isEmpty else {
            return cleanedTitle
        }
        let cleanedArtist = collapsedWhitespace(artist)
        guard !cleanedArtist.isEmpty else { return cleanedTitle }
        return "\(cleanedTitle) \(cleanedArtist)"
    }

    public static func cacheKey(title: String, artist: String?, album: String?, duration: TimeInterval?) -> String? {
        guard let query = searchQuery(title: title, artist: artist) else { return nil }
        let normalizedQuery = ExternalTrackMatchPolicy.normalize(query)
        let normalizedAlbum = album.map(ExternalTrackMatchPolicy.normalize) ?? ""
        let roundedDuration = duration.flatMap { value -> Int? in
            guard value.isFinite, value > 0, value < 86_400 * 365 else { return nil }
            return Int(exactly: value.rounded())
        } ?? 0
        return "\(normalizedQuery)|\(normalizedAlbum)|\(roundedDuration)"
    }

    public static func searchURL(
        for provider: SongStreamingProvider,
        title: String,
        artist: String?,
        useSpotifyAppSearch: Bool = false
    ) -> URL? {
        guard let query = searchQuery(title: title, artist: artist),
              let encoded = query.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved),
              !encoded.isEmpty else {
            return nil
        }
        switch provider {
        case .appleMusic:
            return URL(string: "https://music.apple.com/search?term=\(encoded)")
        case .youtubeMusic:
            return URL(string: "https://music.youtube.com/search?q=\(encoded)")
        case .spotify:
            let path = useSpotifyAppSearch ? "search/results" : "search"
            return URL(string: "https://open.spotify.com/\(path)/\(encoded)")
        case .deezer:
            return URL(string: "https://www.deezer.com/search/\(encoded)")
        case .netease:
            return URL(string: "https://music.163.com/#/search/m/?s=\(encoded)")
        case .qqMusic:
            return URL(string: "https://y.qq.com/n/ryqq/search?w=\(encoded)")
        }
    }

    public static func storefrontCountry(
        title: String,
        artist: String?,
        preferredRegion: String? = Locale.current.region?.identifier
    ) -> String {
        let combined = "\(title) \(artist ?? "")"
        if combined.unicodeScalars.contains(where: isJapaneseKana) {
            return "JP"
        }
        if combined.unicodeScalars.contains(where: isKoreanHangul) {
            return "KR"
        }
        let region = normalizedISORegion(preferredRegion)
        if combined.unicodeScalars.contains(where: isCJKIdeograph) {
            if let region, chineseStorefronts.contains(region) {
                return region
            }
            return "TW"
        }
        return region ?? "US"
    }

    public static func appleCatalogSearchURL(
        title: String,
        artist: String?,
        preferredRegion: String? = Locale.current.region?.identifier,
        limit: Int = 15
    ) -> URL? {
        guard let query = searchQuery(title: title, artist: artist) else { return nil }
        let country = storefrontCountry(title: title, artist: artist, preferredRegion: preferredRegion)
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 50))),
            URLQueryItem(name: "country", value: country)
        ]
        return components.url
    }

    public static func sanitizedAppleMusicDirectURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw) else {
            return nil
        }
        return sanitizedAppleMusicDirectURL(url)
    }

    public static func sanitizedAppleMusicDirectURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let host = components.host?.lowercased(),
              host == "music.apple.com" || host == "itunes.apple.com" else {
            return nil
        }
        let path = components.path
        guard !path.isEmpty,
              path != "/",
              !path.lowercased().hasPrefix("/search") else {
            return nil
        }
        components.scheme = "https"
        components.host = "music.apple.com"
        components.fragment = nil
        let retainedTrackItems = (components.queryItems ?? []).filter { item in
            guard item.name == "i", let value = item.value, !value.isEmpty else { return false }
            return value.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        }
        components.queryItems = retainedTrackItems.isEmpty ? nil : [retainedTrackItems[0]]
        return components.url
    }

    public static func bestAppleMusicMatch(
        from responseData: Data,
        title: String,
        artist: String?,
        album: String? = nil,
        duration: TimeInterval? = nil
    ) -> AppleMusicTrackMatch? {
        guard let payload = try? JSONDecoder().decode(ITunesSearchPayload.self, from: responseData),
              !payload.results.isEmpty else {
            return nil
        }
        let requestedArtists = artist.map(ExternalTrackMatchPolicy.artistNames) ?? []
        let queryKey = ExternalTrackMatchPolicy.Key(
            .init(title: title, artists: requestedArtists, duration: duration)
        )
        guard queryKey.isMatchable else { return nil }
        let requestedAlbum = album.map(ExternalTrackMatchPolicy.normalize) ?? ""

        var best: RankedCandidate?
        for (index, item) in payload.results.enumerated() {
            guard let trackName = item.trackName.map(collapsedWhitespace),
                  !trackName.isEmpty,
                  let cleanURL = sanitizedAppleMusicDirectURL(item.trackViewUrl) else {
                continue
            }
            let candidateArtists = item.artistName.map(ExternalTrackMatchPolicy.artistNames) ?? []
            let candidateDuration = item.trackTimeMillis.flatMap { millis -> Double? in
                guard millis > 0 else { return nil }
                return Double(millis) / 1000.0
            }
            let candidateKey = ExternalTrackMatchPolicy.Key(
                .init(title: trackName, artists: candidateArtists, duration: candidateDuration)
            )
            let verdict = ExternalTrackMatchPolicy.verdict(queryKey, candidateKey)
            guard accepts(verdict: verdict, query: queryKey, candidate: candidateKey) else {
                continue
            }
            let albumMatches = !requestedAlbum.isEmpty
                && ExternalTrackMatchPolicy.normalize(item.collectionName ?? "") == requestedAlbum
            let durationDelta: Double = {
                guard let lhs = queryKey.duration, let rhs = candidateKey.duration else {
                    return Double.greatestFiniteMagnitude
                }
                return abs(lhs - rhs)
            }()
            let ranked = RankedCandidate(
                match: AppleMusicTrackMatch(
                    url: cleanURL,
                    trackName: trackName,
                    artistName: item.artistName.map(collapsedWhitespace)
                ),
                verdict: verdict,
                albumMatches: albumMatches,
                durationDelta: durationDelta,
                index: index
            )
            if let current = best {
                if ranked.isBetter(than: current) {
                    best = ranked
                }
            } else {
                best = ranked
            }
        }
        return best?.match
    }

    private static func accepts(
        verdict: ExternalTrackMatchPolicy.Verdict,
        query: ExternalTrackMatchPolicy.Key,
        candidate: ExternalTrackMatchPolicy.Key
    ) -> Bool {
        switch verdict {
        case .none:
            return false
        case .confident:
            return true
        case .probable:
            if !query.artistTokens.isEmpty {
                return !query.artistTokens.isDisjoint(with: candidate.artistTokens)
            }
            guard let lhs = query.duration, let rhs = candidate.duration else {
                return false
            }
            return abs(lhs - rhs) <= ExternalTrackMatchPolicy.confidentDurationTolerance
        }
    }

    private static func collapsedWhitespace(_ value: String) -> String {
        value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func normalizedISORegion(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.utf8.count == 2 else {
            return nil
        }
        let upper = raw.uppercased()
        guard upper.utf8.allSatisfy({ $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") }) else {
            return nil
        }
        return upper
    }

    private static func isJapaneseKana(_ scalar: UnicodeScalar) -> Bool {
        (0x3040...0x309F).contains(scalar.value)
            || (0x30A0...0x30FF).contains(scalar.value)
            || (0x31F0...0x31FF).contains(scalar.value)
    }

    private static func isKoreanHangul(_ scalar: UnicodeScalar) -> Bool {
        (0xAC00...0xD7AF).contains(scalar.value)
            || (0x1100...0x11FF).contains(scalar.value)
            || (0x3130...0x318F).contains(scalar.value)
    }

    private static func isCJKIdeograph(_ scalar: UnicodeScalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3400...0x4DBF).contains(scalar.value)
            || (0x20000...0x2A6DF).contains(scalar.value)
    }

    private struct ITunesSearchPayload: Decodable {
        let results: [ITunesCandidate]
    }

    private struct ITunesCandidate: Decodable {
        let trackName: String?
        let artistName: String?
        let collectionName: String?
        let trackTimeMillis: Int?
        let trackViewUrl: String?
    }

    private struct RankedCandidate {
        let match: AppleMusicTrackMatch
        let verdict: ExternalTrackMatchPolicy.Verdict
        let albumMatches: Bool
        let durationDelta: Double
        let index: Int

        func isBetter(than other: RankedCandidate) -> Bool {
            if verdict != other.verdict {
                return verdict > other.verdict
            }
            if albumMatches != other.albumMatches {
                return albumMatches && !other.albumMatches
            }
            if abs(durationDelta - other.durationDelta) > 0.001 {
                return durationDelta < other.durationDelta
            }
            return index < other.index
        }
    }
}

public struct BoundedAppleMusicLinkCache: Sendable {
    public enum CachedOutcome: Equatable, Sendable {
        case matched(AppleMusicTrackMatch)
        case notFound
    }

    private struct Entry: Sendable {
        let key: String
        var outcome: CachedOutcome
    }

    public let capacity: Int
    private var entries: [Entry] = []

    public init(capacity: Int = 32) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    public mutating func lookup(_ key: String) -> CachedOutcome? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else {
            return nil
        }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.outcome
    }

    public mutating func store(_ outcome: CachedOutcome, for key: String) {
        if let existing = entries.firstIndex(where: { $0.key == key }) {
            entries.remove(at: existing)
        } else if entries.count >= capacity {
            entries.removeFirst(entries.count - capacity + 1)
        }
        entries.append(Entry(key: key, outcome: outcome))
    }
}
