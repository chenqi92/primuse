import Foundation

public struct FanartTvArtistArtwork: Codable, Hashable, Sendable {
    public var mbid: String
    public var thumbURL: URL?
    public var backgroundURL: URL?
    public var logoURL: URL?

    public init(
        mbid: String,
        thumbURL: URL? = nil,
        backgroundURL: URL? = nil,
        logoURL: URL? = nil
    ) {
        self.mbid = mbid
        self.thumbURL = thumbURL
        self.backgroundURL = backgroundURL
        self.logoURL = logoURL
    }

    public var isEmpty: Bool {
        thumbURL == nil && backgroundURL == nil && logoURL == nil
    }
}

public struct FanartTvCredentials: Equatable, Sendable {
    public var apiKey: String
    public var clientKey: String?

    public init(apiKey: String, clientKey: String? = nil) {
        self.apiKey = apiKey
        self.clientKey = clientKey
    }

    public var isConfigured: Bool { !apiKey.isEmpty }
}

/// Pure parsing, ranking, URL validation, and credential formatting rules for Fanart.tv v3 Music API.
public enum FanartTvPolicy {
    public static let maximumImageBytes = 12 * 1024 * 1024
    public static let apiKeyKeychainAccount = "primuse.fanarttv.apiKey.v1"
    public static let clientKeyKeychainAccount = "primuse.fanarttv.clientKey.v1"
    public static let enabledDefaultsKey = "primuse.fanarttv.enabled.v1"
    public static let showWordmarkLogoDefaultsKey = "primuse.fanarttv.showLogo.v1"
    /// Stable MusicBrainz artist ID (The Beatles) used when testing a user-supplied API key.
    public static let connectionTestMBID = "b10bbbfc-cf9e-42e0-be17-e2c3e1d2600d"

    public static func artistEndpointURL(mbid: String) -> URL? {
        guard ArtistMetadataPolicy.isValidMBID(mbid) else { return nil }
        return URL(string: "https://webservice.fanart.tv/v3/music/\(mbid)")
    }

    public static func validatedAPIKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 16, trimmed.count <= 128 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    public static func maskedKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return String(repeating: "•", count: max(4, trimmed.count)) }
        return "\(trimmed.prefix(4))••••\(trimmed.suffix(4))"
    }

    public static func isAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              url.fragment == nil,
              let host = url.host?.lowercased(),
              host == "assets.fanart.tv" || host == "fanart.tv" || host.hasSuffix(".fanart.tv") else {
            return false
        }
        return true
    }

    /// Normalizes legacy `http://assets.fanart.tv/...` links returned by Fanart.tv v3 to HTTPS.
    public static func normalizedAssetURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return nil }
        components.scheme = "https"
        if components.port == 80 || components.port == 443 { components.port = nil }
        guard let url = components.url, isAssetURL(url) else { return nil }
        return url
    }

    public static func parseArtistArtwork(
        from data: Data,
        expectedMBID: String,
        preferredLanguage: String = "en"
    ) -> FanartTvArtistArtwork? {
        guard ArtistMetadataPolicy.isValidMBID(expectedMBID),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let thumb = bestURL(in: root["artistthumb"] as? [[String: Any]], preferredLanguage: preferredLanguage)
        let background = bestURL(in: root["artistbackground"] as? [[String: Any]], preferredLanguage: preferredLanguage)
        let hdLogo = bestURL(in: root["hdmusiclogo"] as? [[String: Any]], preferredLanguage: preferredLanguage)
        let sdLogo = bestURL(in: root["musiclogo"] as? [[String: Any]], preferredLanguage: preferredLanguage)

        let result = FanartTvArtistArtwork(
            mbid: expectedMBID,
            thumbURL: thumb ?? background,
            backgroundURL: background,
            logoURL: hdLogo ?? sdLogo
        )
        return result.isEmpty ? nil : result
    }

    private static func bestURL(in items: [[String: Any]]?, preferredLanguage: String) -> URL? {
        guard let items, !items.isEmpty else { return nil }
        let baseLang = preferredLanguage.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? "en"

        var best: (url: URL, likes: Int, langScore: Int, index: Int)?
        for (index, item) in items.enumerated() {
            guard let url = normalizedAssetURL(item["url"] as? String) else { continue }
            let likes: Int = switch item["likes"] {
            case let value as Int: value
            case let text as String: Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            default: 0
            }
            let lang = (item["lang"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let langScore: Int
            if lang == baseLang {
                langScore = 3
            } else if lang.isEmpty || lang == "00" {
                langScore = 2
            } else if lang == "en" {
                langScore = 1
            } else {
                langScore = 0
            }
            if let current = best {
                let better: Bool
                if likes != current.likes {
                    better = likes > current.likes
                } else if langScore != current.langScore {
                    better = langScore > current.langScore
                } else {
                    better = index < current.index
                }
                if better { best = (url, likes, langScore, index) }
            } else {
                best = (url, likes, langScore, index)
            }
        }
        return best?.url
    }
}
