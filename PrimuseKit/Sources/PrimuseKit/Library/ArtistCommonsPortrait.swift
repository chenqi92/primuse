import Foundation

/// An open-licensed artist portrait from Wikimedia Commons, kept together with the attribution that must accompany it.
public struct ArtistCommonsPortrait: Codable, Hashable, Sendable {
    /// Commons page title, e.g. `File:Example portrait.jpg`.
    public var fileTitle: String
    /// Width-bounded rendition on `upload.wikimedia.org`.
    public var imageURL: URL
    /// Commons file page, the source link of the credit.
    public var descriptionURL: URL
    public var author: String
    public var licenseName: String
    public var licenseURL: URL?

    public init(
        fileTitle: String,
        imageURL: URL,
        descriptionURL: URL,
        author: String,
        licenseName: String,
        licenseURL: URL? = nil
    ) {
        self.fileTitle = fileTitle
        self.imageURL = imageURL
        self.descriptionURL = descriptionURL
        self.author = author
        self.licenseName = licenseName
        self.licenseURL = licenseURL
    }
}

/// Resolves the Wikidata image claim (P18) of an artist to a Commons portrait.
/// Only CC0, CC BY and CC BY-SA files with a named author pass. NonCommercial or NoDerivatives terms, non-free files,
/// missing or contradictory license data, unverified file titles and images outside Commons on
/// `upload.wikimedia.org` are rejected.
public enum ArtistCommonsPortraitPolicy {
    public static let thumbnailWidth = 500
    public static let maxDecodedPixelSize = 480
    public static let maxSourcePixelDimension = 4_096
    public static let maxSourcePixelCount = 4_194_304
    public static let maxEntityResponseBytes = 8 * 1_024 * 1_024
    public static let maxImageInfoResponseBytes = 256 * 1_024
    public static let maxImageBytes = 3 * 1_024 * 1_024
    static let maxAuthorLength = 200

    /// The response could not be read. Callers keep what they already had instead of clearing it.
    public struct UnreadableResponse: Error, Equatable, Sendable {
        public init() {}
    }

    private static let allowedExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]
    private static let forbiddenFileNameCharacters = CharacterSet(charactersIn: ":/\\|#<>[]{}")
        .union(.controlCharacters)
    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    private static let placeholderAuthors: Set<String> = [
        "unknown", "unknown author", "author unknown", "anonymous", "unknown photographer",
    ]

    // MARK: - Wikidata

    /// One entity request for both the Wikipedia sitelinks and the image claim.
    public static func entityURL(wikidataID: String) -> URL? {
        guard wikidataID.range(of: #"^Q[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        return apiURL(host: "www.wikidata.org", [
            ("action", "wbgetentities"),
            ("ids", wikidataID),
            ("props", "sitelinks|claims"),
            ("format", "json"),
        ])
    }

    /// File name of the best-ranked usable P18 value. Throws when the entity cannot be read; nil when it has no usable image.
    public static func imageFileName(fromEntity data: Data, wikidataID: String) throws -> String? {
        guard data.count <= maxEntityResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entity = (root["entities"] as? [String: Any])?[wikidataID] as? [String: Any] else {
            throw UnreadableResponse()
        }
        let statements = (entity["claims"] as? [String: Any])?["P18"] as? [[String: Any]] ?? []
        let ranked = statements.filter { $0["rank"] as? String == "preferred" }
            + statements.filter { ($0["rank"] as? String ?? "normal") == "normal" }
        for statement in ranked {
            guard let snak = statement["mainsnak"] as? [String: Any],
                  snak["snaktype"] as? String == "value",
                  let value = (snak["datavalue"] as? [String: Any])?["value"] as? String,
                  let fileName = normalizedFileName(value) else { continue }
            return fileName
        }
        return nil
    }

    // MARK: - Commons

    public static func imageInfoURL(fileName: String) -> URL? {
        guard let name = normalizedFileName(fileName) else { return nil }
        return apiURL(host: "commons.wikimedia.org", [
            ("action", "query"),
            ("format", "json"),
            ("formatversion", "2"),
            ("prop", "imageinfo"),
            ("iiprop", "url|extmetadata"),
            ("iiurlwidth", String(thumbnailWidth)),
            ("iiextmetadatafilter", "Artist|Attribution|License|LicenseShortName|LicenseUrl|NonFree"),
            ("titles", "File:" + name),
        ])
    }

    /// Throws when the response cannot be read; nil when the file is not an attributable, freely licensed Commons image.
    public static func portrait(fromImageInfo data: Data, fileName: String) throws -> ArtistCommonsPortrait? {
        guard data.count <= maxImageInfoResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pages = (root["query"] as? [String: Any])?["pages"] as? [[String: Any]] else {
            throw UnreadableResponse()
        }
        guard let name = normalizedFileName(fileName) else { return nil }
        let title = "File:" + name
        guard pages.count == 1, let page = pages.first,
              page["title"] as? String == title,
              page["missing"] == nil, page["invalid"] == nil,
              let info = (page["imageinfo"] as? [[String: Any]])?.first,
              let imageURL = (info["thumburl"] as? String).flatMap(URL.init(string:)),
              isUploadImageURL(imageURL),
              let descriptionURL = (info["descriptionurl"] as? String).flatMap(commonsPageURL),
              descriptionURL.path.replacingOccurrences(of: "_", with: " ") == "/wiki/" + title,
              let metadata = info["extmetadata"] as? [String: Any],
              let license = verifiedLicense(metadata),
              let author = attribution(metadata) else { return nil }
        return ArtistCommonsPortrait(
            fileTitle: title,
            imageURL: imageURL,
            descriptionURL: descriptionURL,
            author: author,
            licenseName: license.name,
            licenseURL: license.url
        )
    }

    /// Commons media served over HTTPS from `upload.wikimedia.org`; local files of individual wikis are excluded.
    public static func isUploadImageURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == "upload.wikimedia.org"
            && url.port == nil && url.user == nil && url.password == nil
            && url.path.hasPrefix("/wikipedia/commons/")
    }

    static func normalizedFileName(_ raw: String) -> String? {
        let name = raw.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 240,
              name.rangeOfCharacter(from: forbiddenFileNameCharacters) == nil,
              allowedExtensions.contains((name as NSString).pathExtension.lowercased()) else { return nil }
        return name
    }

    static func verifiedLicense(_ metadata: [String: Any]) -> (name: String, url: URL?)? {
        guard metadataText(metadata, "NonFree")?.lowercased() != "true",
              let code = metadataText(metadata, "License")?.lowercased(),
              let name = metadataText(metadata, "LicenseShortName") else { return nil }
        let rawURL = metadataText(metadata, "LicenseUrl")
        guard ![code, name, rawURL ?? ""].contains(where: mentionsRestrictedTerms) else { return nil }
        let url = rawURL.flatMap(creativeCommonsURL)
        guard rawURL == nil || url != nil else { return nil }

        if code == "cc0" {
            guard name.range(of: #"^CC0( 1\.0)?$"#, options: [.regularExpression, .caseInsensitive]) != nil,
                  url.map({ $0.path.hasPrefix("/publicdomain/zero/") }) ?? true else { return nil }
            return (name, url)
        }
        guard let terms = creativeCommonsTerms(code: code),
              shortName(name, matches: terms.name),
              let url, url.path.lowercased().hasPrefix("/licenses/\(terms.path)/\(terms.version)") else { return nil }
        return (name, url)
    }

    static func attribution(_ metadata: [String: Any]) -> String? {
        guard let text = metadataText(metadata, "Attribution") ?? metadataText(metadata, "Artist"),
              text.count <= maxAuthorLength,
              !placeholderAuthors.contains(text.lowercased()) else { return nil }
        return text
    }

    /// Plain text from the HTML Commons uses in extmetadata values.
    static func plainText(_ html: String?) -> String? {
        guard let html else { return nil }
        var text = html.replacingOccurrences(of: #"<br\s*/?>"#, with: " ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        text = decodeEntities(text)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Helpers

    private static func apiURL(host: String, _ items: [(String, String)]) -> URL? {
        var parts: [String] = []
        for (name, value) in items {
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) else { return nil }
            parts.append("\(name)=\(encoded)")
        }
        return URL(string: "https://\(host)/w/api.php?" + parts.joined(separator: "&"))
    }

    private static func commonsPageURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "commons.wikimedia.org",
              url.port == nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func creativeCommonsURL(_ raw: String) -> URL? {
        guard var components = URLComponents(string: raw.hasPrefix("//") ? "https:" + raw : raw),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(),
              host == "creativecommons.org" || host == "www.creativecommons.org",
              components.user == nil, components.password == nil, components.port == nil else { return nil }
        components.scheme = "https"
        return components.url
    }

    /// `cc-by[-sa]-<version>[-<jurisdiction>]`, the machine-readable license code Commons reports.
    private static func creativeCommonsTerms(code: String) -> (name: String, path: String, version: String)? {
        var parts = code.split(separator: "-").map(String.init)
        guard parts.count >= 3, parts.removeFirst() == "cc", parts.removeFirst() == "by" else { return nil }
        let shareAlike = parts.first == "sa"
        if shareAlike { parts.removeFirst() }
        guard let version = parts.first, ["1.0", "2.0", "2.5", "3.0", "4.0"].contains(version) else { return nil }
        parts.removeFirst()
        guard parts.count <= 1, parts.allSatisfy({ $0.allSatisfy(\.isLetter) }) else { return nil }
        return ("CC BY" + (shareAlike ? "-SA" : "") + " " + version, shareAlike ? "by-sa" : "by", version)
    }

    private static func shortName(_ name: String, matches expected: String) -> Bool {
        let lower = name.lowercased()
        let wanted = expected.lowercased()
        guard lower.hasPrefix(wanted) else { return false }
        let rest = lower.dropFirst(wanted.count)
        return rest.isEmpty || rest.hasPrefix(" ")
    }

    private static func mentionsRestrictedTerms(_ text: String) -> Bool {
        text.lowercased().range(of: #"(^|[^a-z])(nc|nd)([^a-z]|$)"#, options: .regularExpression) != nil
    }

    private static func metadataText(_ metadata: [String: Any], _ key: String) -> String? {
        plainText((metadata[key] as? [String: Any])?["value"] as? String)
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let tail = rest[amp...]
            if let semi = tail.firstIndex(of: ";"),
               tail.distance(from: amp, to: semi) <= 10,
               let decoded = entity(String(tail[tail.index(after: amp)..<semi])) {
                result += decoded
                rest = tail[tail.index(after: semi)...]
            } else {
                result += "&"
                rest = tail.dropFirst()
            }
        }
        return result + String(rest)
    }

    private static func entity(_ name: String) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos", "#39": return "'"
        case "nbsp": return " "
        default:
            guard name.hasPrefix("#") else { return nil }
            let digits = name.dropFirst()
            let value = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16)
                : UInt32(digits)
            return value.flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
        }
    }
}
