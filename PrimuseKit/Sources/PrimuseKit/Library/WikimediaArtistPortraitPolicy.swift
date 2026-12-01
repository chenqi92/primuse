import Foundation

/// Fetches legally cleared artist portraits from Wikidata (`P18`) and Wikimedia Commons,
/// preserving photographer attribution and license metadata for CC BY / CC BY-SA compliance.
public enum WikimediaArtistPortraitPolicy {
    public static let defaultThumbnailWidth = 1024
    public static let maximumImageBytes = 8 * 1024 * 1024

    public static func entitySitelinksAndClaimsURL(wikidataID: String) -> URL? {
        guard wikidataID.range(of: #"^Q[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        var components = URLComponents(string: "https://www.wikidata.org/w/api.php")
        components?.queryItems = [
            URLQueryItem(name: "action", value: "wbgetentities"),
            URLQueryItem(name: "ids", value: wikidataID),
            URLQueryItem(name: "props", value: "sitelinks|claims"),
            URLQueryItem(name: "format", value: "json"),
        ]
        return components?.url
    }

    /// Extracts the preferred (or highest-ranked non-deprecated) Wikimedia Commons file name from Wikidata `P18`.
    public static func imageFileName(fromWikidataEntity data: Data, wikidataID: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entity = (root["entities"] as? [String: Any])?[wikidataID] as? [String: Any],
              let claims = entity["claims"] as? [String: Any],
              let p18 = claims["P18"] as? [[String: Any]] else { return nil }

        let ranked = p18.compactMap { claim -> (rank: Int, name: String)? in
            let rankString = (claim["rank"] as? String)?.lowercased() ?? "normal"
            guard rankString != "deprecated" else { return nil }
            guard let mainsnak = claim["mainsnak"] as? [String: Any],
                  (mainsnak["snaktype"] as? String) == "value",
                  let datavalue = mainsnak["datavalue"] as? [String: Any],
                  let rawName = datavalue["value"] as? String else { return nil }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, isCandidatePortraitFileName(name) else { return nil }
            return (rankString == "preferred" ? 2 : 1, name)
        }
        return ranked.max(by: { $0.rank < $1.rank })?.name
    }

    public static func isCandidatePortraitFileName(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        // Reject vector graphics/logos/audio/video/documents; P18 portraits should be photographs.
        let allowed = [".jpg", ".jpeg", ".png", ".webp", ".tif", ".tiff"]
        return allowed.contains { lower.hasSuffix($0) }
    }

    public static func imageInfoURL(fileName: String, width: Int = defaultThumbnailWidth) -> URL? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isCandidatePortraitFileName(trimmed) else { return nil }
        let normalizedTitle = trimmed.hasPrefix("File:") ? trimmed : "File:\(trimmed)"
        var components = URLComponents(string: "https://commons.wikimedia.org/w/api.php")
        components?.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "prop", value: "imageinfo"),
            URLQueryItem(name: "iiprop", value: "url|extmetadata|mime|size"),
            URLQueryItem(name: "iiurlwidth", value: String(max(256, min(width, 2048)))),
            URLQueryItem(name: "titles", value: normalizedTitle),
            URLQueryItem(name: "format", value: "json"),
        ]
        return components?.url
    }

    public static func portraitAttribution(
        fromImageInfo data: Data,
        wikidataID: String,
        fileName: String
    ) -> ArtistPortraitAttribution? {
        guard wikidataID.range(of: #"^Q[0-9]+$"#, options: .regularExpression) != nil,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let query = root["query"] as? [String: Any],
              let pages = query["pages"] as? [String: Any] else { return nil }

        for page in pages.values {
            guard let dict = page as? [String: Any],
                  dict["missing"] == nil,
                  let infos = dict["imageinfo"] as? [[String: Any]],
                  let info = infos.first else { continue }

            let ext = info["extmetadata"] as? [String: Any]
            let licenseName = metadataString(ext, key: "LicenseShortName")
            let licenseURL = metadataString(ext, key: "LicenseUrl").flatMap(validatedHTTPURL)
            let copyrightFlag = metadataString(ext, key: "Copyrighted")?.lowercased()
            let nonFreeFlag = metadataString(ext, key: "NonFree")?.lowercased()

            guard nonFreeFlag != "true",
                  let licenseName,
                  isPermittedLicense(shortName: licenseName, url: licenseURL, copyrighted: copyrightFlag) else {
                continue
            }

            let thumbURL = (info["thumburl"] as? String).flatMap(URL.init(string:))
            let originalURL = (info["url"] as? String).flatMap(URL.init(string:))
            let mime = (info["mime"] as? String)?.lowercased() ?? ""
            let size = info["size"] as? Int ?? 0

            let imageURL: URL?
            if let thumbURL, isWikimediaUploadURL(thumbURL) {
                imageURL = thumbURL
            } else if let originalURL,
                      isWikimediaUploadURL(originalURL),
                      ["image/jpeg", "image/png", "image/webp"].contains(mime),
                      size <= maximumImageBytes {
                imageURL = originalURL
            } else {
                imageURL = nil
            }
            guard let imageURL else { continue }

            let descriptionURL = (info["descriptionurl"] as? String)
                .flatMap(URL.init(string:))
                .flatMap { isCommonsPageURL($0) ? $0 : nil }
                ?? fallbackCommonsPageURL(fileName: fileName)
            guard let sourcePageURL = descriptionURL else { continue }

            let rawAuthor = metadataString(ext, key: "Artist") ?? metadataString(ext, key: "Credit")
            let author = cleanedAuthor(rawAuthor)

            return ArtistPortraitAttribution(
                imageURL: imageURL,
                sourcePageURL: sourcePageURL,
                author: author,
                licenseName: licenseName,
                licenseURL: licenseURL,
                wikidataID: wikidataID,
                fileName: fileName
            )
        }
        return nil
    }

    public static func isPermittedLicense(shortName: String, url: URL?, copyrighted: String? = nil) -> Bool {
        let lower = shortName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let forbidden = ["non-free", "fair use", "all rights reserved", "copyrighted", "restricted"]
        if forbidden.contains(where: { lower.contains($0) }) { return false }
        if lower == "public domain" || lower.hasPrefix("pd") || lower.hasPrefix("cc0") || lower == "cc-zero" {
            return true
        }
        if lower.hasPrefix("cc by") || lower.hasPrefix("cc-by") {
            // Reject non-commercial or no-derivatives variants so commercial app display + thumbnail cropping remain compliant.
            if lower.contains("-nc") || lower.contains(" nc") || lower.contains("-nd") || lower.contains(" nd") {
                return false
            }
            return true
        }
        if lower.hasPrefix("gfdl") || lower == "fal" || lower.hasPrefix("free art") {
            return true
        }
        if copyrighted == "false" { return true }
        if let urlString = url?.absoluteString.lowercased() {
            if urlString.contains("creativecommons.org/publicdomain/") { return true }
            if urlString.contains("creativecommons.org/licenses/by"),
               !urlString.contains("-nc"), !urlString.contains("-nd") { return true }
        }
        return false
    }

    public static func isWikimediaUploadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              url.fragment == nil,
              let host = url.host?.lowercased(),
              host == "upload.wikimedia.org" else { return false }
        return true
    }

    public static func isCommonsPageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              host == "commons.wikimedia.org" else { return false }
        return true
    }

    private static func fallbackCommonsPageURL(fileName: String) -> URL? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        let normalized = fileName.replacingOccurrences(of: " ", with: "_")
        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://commons.wikimedia.org/wiki/File:\(encoded)")
    }

    private static func metadataString(_ ext: [String: Any]?, key: String) -> String? {
        guard let entry = ext?[key] as? [String: Any],
              let value = entry["value"] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func validatedHTTPURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func cleanedAuthor(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let plain = LibraryInsightNFO.plainText(fromMarkup: raw)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !plain.isEmpty else { return nil }
        if plain.count <= 80 { return plain }
        return String(plain.prefix(79)) + "…"
    }
}
