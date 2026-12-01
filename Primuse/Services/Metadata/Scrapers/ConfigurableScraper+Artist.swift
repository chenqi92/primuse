import Foundation
import PrimuseKit

extension ConfigurableScraper {
    /// Fetches structured artist metadata, biography, portrait URL, and wordmark logo URL
    /// using the declarative `artist` endpoint defined in a user-imported `ScraperConfig`.
    func fetchArtist(
        name: String,
        mbid: String? = nil,
        albums: [LibraryInsightSubject.AlbumReference] = [],
        languageCode: String = "en"
    ) async throws -> CustomArtistScrapeResult? {
        guard let endpoint = config.artist,
              !Self.isPlaceholderEndpoint(endpoint.url) else { return nil }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        let validMBID = mbid.flatMap { ArtistMetadataPolicy.isValidMBID($0) ? $0.lowercased() : nil }

        let templates = Self.artistEndpointTemplates(endpoint)
        let requiresMBID = templates.contains { $0.contains("{{mbid}}") }
        if requiresMBID, validMBID == nil { return nil }

        let vars = Self.artistTemplateVariables(
            name: trimmedName,
            mbid: validMBID,
            albums: albums,
            languageCode: languageCode,
            secrets: config.secrets
        )

        // Fail closed if the manifest references a `{{secret.<key>}}` that is missing locally.
        if Self.hasUnresolvedSecretPlaceholder(in: templates, vars: vars) {
            return nil
        }

        let resolvedURLString = Self.enforceHTTPPolicy(
            Self.applyURLTemplate(endpoint.url, vars: vars),
            trustDomains: config.sslTrustDomains ?? []
        )
        guard let endpointURL = URL(string: resolvedURLString) else { return nil }

        let data: Data
        do {
            data = try await executeRequest(endpoint: endpoint, vars: vars)
        } catch ScraperError.notFound {
            return nil
        } catch let failure as HTTPResponseFailure where failure.statusCode == 404 {
            return nil
        }

        let parsed = try parse(endpoint: endpoint, data: data, externalId: validMBID)
        return CustomArtistScrapePolicy.parse(
            parsedJSON: parsed,
            sourceID: config.id,
            sourceName: config.name,
            expectedName: trimmedName,
            expectedMBID: validMBID,
            queriedByMBID: requiresMBID,
            endpointURL: endpointURL,
            allowedAssetHosts: endpoint.assetHosts ?? [],
            trustDomains: config.sslTrustDomains ?? []
        )
    }

    nonisolated static func artistTemplateVariables(
        name: String,
        mbid: String?,
        albums: [LibraryInsightSubject.AlbumReference],
        languageCode: String,
        secrets: [String: String]?
    ) -> [String: String] {
        let baseLang = languageCode.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? "en"
        var vars: [String: String] = [
            "artist": name,
            "query": name,
            "mbid": mbid ?? "",
            "album": albums.first?.title ?? "",
            "lang": languageCode,
            "langBase": baseLang,
        ]
        for (key, value) in secrets ?? [:] where !key.isEmpty {
            vars["secret.\(key)"] = value
        }
        return vars
    }

    nonisolated static func hasUnresolvedSecretPlaceholder(
        in templates: [String],
        vars: [String: String]
    ) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{(secret\.[A-Za-z0-9._-]+)\}\}"#) else {
            return false
        }
        for text in templates {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges >= 2 {
                let key = ns.substring(with: match.range(at: 1))
                let value = vars[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if value.isEmpty { return true }
            }
        }
        return false
    }

    private nonisolated static func artistEndpointTemplates(_ endpoint: EndpointConfig) -> [String] {
        var list = [endpoint.url]
        if let body = endpoint.bodyTemplate { list.append(body) }
        if let params = endpoint.params { list.append(contentsOf: params.values) }
        if let headers = endpoint.headers { list.append(contentsOf: headers.values) }
        return list
    }
}
