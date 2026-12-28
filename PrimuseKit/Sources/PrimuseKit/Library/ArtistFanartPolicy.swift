import Foundation

/// Policy, credential keys, response parsing, and precedence rules for Fanart.tv BYOK
/// and custom `"artist"` scrapers.
public enum ArtistFanartPolicy {
    /// Keychain account for user-supplied Fanart.tv project API key (zero embedded developer keys).
    public static let apiKeyAccount = "fanart.tv.apiKey.v1"
    /// Keychain account for optional user-supplied Fanart.tv personal client key.
    public static let clientKeyAccount = "fanart.tv.clientKey.v1"
    /// UserDefaults key gating iOS ArtistHeroTitleBlock transparent PNG wordmark display.
    public static let wordmarkEnabledStorageKey = "primuse.artist.heroWordmarkEnabled.v1"
    public static let defaultWordmarkEnabled = true

    public static let portraitCacheDirectoryName = "artist-fanart-v1"
    public static let wordmarkCacheDirectoryName = "artist-fanart-logo-v1"
    public static let maxResponseBytes = 2 * 1024 * 1024
    public static let maxImageBytes = 8 * 1024 * 1024
    public static let maxCachedImages = 500
    /// Well-known MusicBrainz artist MBID used only for user-initiated connection verification.
    public static let connectionTestMBID = "0383dadf-2a4e-4d10-a46a-e9e041da8eb3"

    public static func isWordmarkEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: wordmarkEnabledStorageKey) as? Bool ?? defaultWordmarkEnabled
    }

    public static func endpointURL(mbid: String) -> URL? {
        let trimmed = mbid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ArtistMetadataPolicy.isValidMBID(trimmed) else { return nil }
        return URL(string: "https://webservice.fanart.tv/v3/music/\(trimmed)")
    }

    public static func isAllowedAssetURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased(),
              url.user == nil, url.password == nil else {
            return false
        }
        return host == "assets.fanart.tv" || host.hasSuffix(".fanart.tv")
    }

    public static func parseAssets(
        from data: Data,
        preferredLanguage: String = "en"
    ) -> FanartArtistAssets? {
        guard data.count <= maxResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parseAssets(fromObject: root, preferredLanguage: preferredLanguage)
    }

    public static func parseAssets(
        fromObject root: [String: Any],
        preferredLanguage: String = "en"
    ) -> FanartArtistAssets? {
        let name = (root["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mbid = (root["mbid_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let langBase = preferredLanguage.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map { String($0).lowercased() } ?? "en"

        let portraitURL = bestAssetURL(from: root["artistthumb"], preferredLanguage: langBase, preferLanguage: false)
        let wordmarkURL = bestAssetURL(from: root["hdmusiclogo"], preferredLanguage: langBase, preferLanguage: true)
            ?? bestAssetURL(from: root["musiclogo"], preferredLanguage: langBase, preferLanguage: true)

        guard portraitURL != nil || wordmarkURL != nil else { return nil }
        return FanartArtistAssets(
            artistName: name?.isEmpty == false ? name : nil,
            musicBrainzID: mbid?.isEmpty == false ? mbid : nil,
            portraitURL: portraitURL,
            wordmarkURL: wordmarkURL
        )
    }

    private static func bestAssetURL(
        from raw: Any?,
        preferredLanguage: String,
        preferLanguage: Bool
    ) -> URL? {
        guard let list = raw as? [[String: Any]], !list.isEmpty else { return nil }
        let ranked = list.prefix(200).compactMap { entry -> (url: URL, langRank: Int, likes: Int)? in
            guard let rawURL = entry["url"] as? String,
                  let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  isAllowedAssetURL(url) else {
                return nil
            }
            let likes: Int
            if let intVal = entry["likes"] as? Int {
                likes = intVal
            } else if let strVal = entry["likes"] as? String, let parsed = Int(strVal) {
                likes = parsed
            } else {
                likes = 0
            }
            let entryLang = (entry["lang"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let langRank: Int
            if !preferLanguage {
                langRank = 0
            } else if entryLang == preferredLanguage {
                langRank = 3
            } else if entryLang == "en" {
                langRank = 2
            } else if entryLang.isEmpty || entryLang == "00" {
                langRank = 1
            } else {
                langRank = 0
            }
            return (url, langRank, likes)
        }
        return ranked.max { lhs, rhs in
            if lhs.langRank != rhs.langRank { return lhs.langRank < rhs.langRank }
            return lhs.likes < rhs.likes
        }?.url
    }

    /// Validates that raw bytes are a PNG file (preserving alpha without JPEG recompression).
    public static func isPNGData(_ data: Data) -> Bool {
        let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= magic.count else { return false }
        return data.prefix(magic.count).elementsEqual(magic)
    }
}

public struct FanartArtistAssets: Codable, Equatable, Sendable {
    public let artistName: String?
    public let musicBrainzID: String?
    public let portraitURL: URL?
    public let wordmarkURL: URL?

    public init(
        artistName: String? = nil,
        musicBrainzID: String? = nil,
        portraitURL: URL? = nil,
        wordmarkURL: URL? = nil
    ) {
        self.artistName = artistName
        self.musicBrainzID = musicBrainzID
        self.portraitURL = portraitURL
        self.wordmarkURL = wordmarkURL
    }
}

/// Normalized result returned by a custom `"artist"` scraper endpoint.
public struct ArtistCustomScrapeResult: Codable, Equatable, Sendable {
    public var sourceID: String?
    public var artistName: String?
    public var musicBrainzID: String?
    public var biography: String?
    public var origin: String?
    public var countryCode: String?
    public var entityType: ArtistEntityType?
    public var lifeSpan: ArtistLifeSpan?
    public var portraitURL: URL?
    public var wordmarkURL: URL?
    public var aliases: [String]

    public init(
        sourceID: String? = nil,
        artistName: String? = nil,
        musicBrainzID: String? = nil,
        biography: String? = nil,
        origin: String? = nil,
        countryCode: String? = nil,
        entityType: ArtistEntityType? = nil,
        lifeSpan: ArtistLifeSpan? = nil,
        portraitURL: URL? = nil,
        wordmarkURL: URL? = nil,
        aliases: [String] = []
    ) {
        self.sourceID = sourceID
        self.artistName = artistName
        self.musicBrainzID = musicBrainzID
        self.biography = biography
        self.origin = origin
        self.countryCode = countryCode
        self.entityType = entityType
        self.lifeSpan = lifeSpan
        self.portraitURL = portraitURL
        self.wordmarkURL = wordmarkURL
        self.aliases = aliases
    }

    public var isEmpty: Bool {
        biography == nil && origin == nil && countryCode == nil && entityType == nil
            && lifeSpan == nil && portraitURL == nil && wordmarkURL == nil && aliases.isEmpty
    }

    /// Merges complementary fields across priority-ordered scraper results.
    public static func merge(_ orderedResults: [ArtistCustomScrapeResult]) -> ArtistCustomScrapeResult? {
        let nonEmpty = orderedResults.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return nil }
        var merged = ArtistCustomScrapeResult()
        var aliasSet = Set<String>()
        for item in nonEmpty {
            if merged.sourceID == nil { merged.sourceID = item.sourceID }
            if merged.artistName == nil { merged.artistName = item.artistName }
            if merged.musicBrainzID == nil { merged.musicBrainzID = item.musicBrainzID }
            if merged.biography == nil { merged.biography = item.biography }
            if merged.origin == nil { merged.origin = item.origin }
            if merged.countryCode == nil { merged.countryCode = item.countryCode }
            if merged.entityType == nil { merged.entityType = item.entityType }
            if merged.lifeSpan == nil { merged.lifeSpan = item.lifeSpan }
            if merged.portraitURL == nil { merged.portraitURL = item.portraitURL }
            if merged.wordmarkURL == nil { merged.wordmarkURL = item.wordmarkURL }
            for alias in item.aliases {
                let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, aliasSet.insert(trimmed.lowercased()).inserted {
                    merged.aliases.append(trimmed)
                }
            }
        }
        return merged.isEmpty ? nil : merged
    }

    /// Confirms that a candidate item in a custom artist array matches the requested artist.
    public static func matchesArtist(
        candidateName: String?,
        candidateMBID: String?,
        expectedName: String,
        expectedMBID: String?
    ) -> Bool {
        if let expectedMBID, !expectedMBID.isEmpty,
           let candidateMBID, !candidateMBID.isEmpty {
            return expectedMBID.caseInsensitiveCompare(candidateMBID) == .orderedSame
        }
        guard let candidateName, !candidateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return normalize(candidateName) == normalize(expectedName)
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }
}

/// Resolution precedence for artist portraits. Wikimedia Commons CC attribution
/// is displayed only when `.wikimediaCommons` is the active portrait source.
public enum ArtistPortraitSource: Int, Comparable, Sendable {
    case userOverride = 0
    case sourceOwned = 1
    case appleMusic = 2
    case customScraper = 3
    case fanartTV = 4
    case wikimediaCommons = 5
    case borrowedSongCover = 6

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static func activeSource(available: [Self]) -> Self? {
        available.min()
    }

    public static func showsWikimediaAttribution(available: [Self]) -> Bool {
        activeSource(available: available) == .wikimediaCommons
    }
}
