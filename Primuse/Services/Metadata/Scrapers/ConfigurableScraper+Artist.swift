import Foundation
import PrimuseKit

extension ConfigurableScraper {
    /// Evaluates template placeholders including `{{secret.<key>}}` and fails closed when any
    /// referenced secret or `{{mbid}}` placeholder is missing/empty.
    nonisolated static func resolveArtistTemplate(
        _ template: String,
        vars: [String: String],
        secrets: [String: String]?,
        urlEncode: Bool
    ) -> String? {
        let pattern = #"\{\{([A-Za-z0-9_.]+)\}\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return template }
        let nsTemplate = template as NSString
        let matches = regex.matches(in: template, range: NSRange(location: 0, length: nsTemplate.length))
        var resolvedVars = vars
        for match in matches {
            let token = nsTemplate.substring(with: match.range(at: 1))
            if token.hasPrefix("secret.") {
                let key = String(token.dropFirst("secret.".count))
                guard let secretValue = secrets?[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !secretValue.isEmpty else {
                    return nil
                }
                resolvedVars[token] = secretValue
            } else if token == "mbid" {
                guard let mbidValue = vars["mbid"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !mbidValue.isEmpty else {
                    return nil
                }
            }
        }
        if urlEncode {
            return applyURLTemplate(template, vars: resolvedVars)
        }
        return applyTemplate(template, vars: resolvedVars)
    }

    /// Validates that a returned artwork URL either matches the endpoint origin or the endpoint's
    /// declared `assetHosts` allowlist (supports exact host and `*.example.com` wildcard).
    nonisolated static func isAllowedArtistAssetURL(
        _ url: URL,
        endpoint: EndpointConfig,
        trustDomains: [String]
    ) -> Bool {
        guard MotionArtworkServiceResolver.isSafeRemoteURL(url),
              let host = url.host?.lowercased() else {
            return false
        }
        if let expectedOrigin = ScraperNetworkScope.origin(template: endpoint.url, trustDomains: trustDomains),
           ScraperNetworkScope.origin(url) == expectedOrigin {
            return true
        }
        for allowed in endpoint.assetHosts ?? [] {
            let normalized = allowed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.hasPrefix("*.") {
                let suffix = String(normalized.dropFirst(1))
                if host.hasSuffix(suffix), host.count > suffix.count { return true }
            } else if !normalized.isEmpty, host == normalized {
                return true
            }
        }
        return false
    }

    func fetchArtistMetadata(
        artistName: String,
        mbid: String?,
        album: String?,
        languageCode: String
    ) async -> ArtistCustomScrapeResult? {
        guard config.supportsArtist, let endpoint = config.artist else { return nil }
        let trimmedName = artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        do {
            try endpoint.validateRules()
        } catch {
            return nil
        }

        let langBase = languageCode.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? languageCode
        let vars: [String: String] = [
            "artist": trimmedName,
            "query": trimmedName,
            "mbid": mbid ?? "",
            "album": album ?? "",
            "lang": languageCode,
            "langBase": langBase,
        ]

        guard let expandedURL = Self.resolveArtistTemplate(
            endpoint.url, vars: vars, secrets: config.secrets, urlEncode: true
        ) else {
            return nil
        }
        let safeURLString = Self.enforceHTTPPolicy(expandedURL, trustDomains: config.sslTrustDomains ?? [])
        guard var components = URLComponents(string: safeURLString) else { return nil }

        if let params = endpoint.params, !params.isEmpty {
            var items = components.queryItems ?? []
            for (key, rawValue) in params.sorted(by: { $0.key < $1.key }) {
                guard let resolved = Self.resolveArtistTemplate(
                    rawValue, vars: vars, secrets: config.secrets, urlEncode: false
                ) else {
                    return nil
                }
                items.append(URLQueryItem(name: key, value: resolved))
            }
            components.queryItems = items
        }

        guard let requestURL = components.url, MotionArtworkServiceResolver.isSafeRemoteURL(requestURL) else {
            return nil
        }
        var request = URLRequest(url: requestURL)
        request.httpMethod = endpoint.method.uppercased() == "POST" ? "POST" : "GET"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        for (header, rawValue) in (config.headers ?? [:]).merging(endpoint.headers ?? [:]) { _, rhs in rhs } {
            guard let resolved = Self.resolveArtistTemplate(
                rawValue, vars: vars, secrets: config.secrets, urlEncode: false
            ) else {
                return nil
            }
            request.setValue(resolved, forHTTPHeaderField: header)
        }
        if request.httpMethod == "POST", let bodyTemplate = endpoint.bodyTemplate {
            guard let resolvedBody = Self.resolveArtistTemplate(
                bodyTemplate, vars: vars, secrets: config.secrets, urlEncode: false
            ) else {
                return nil
            }
            request.httpBody = Data(resolvedBody.utf8)
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 12
        sessionConfig.httpCookieStorage = nil
        sessionConfig.httpShouldSetCookies = false
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count <= ArtistFanartPolicy.maxResponseBytes else {
            return nil
        }
        if let validation = config.responseValidation, validation.firstFailure(in: data) != nil {
            return nil
        }

        guard let parsed = try? (endpoint.rule ?? .init()).parse(data) else { return nil }
        return Self.parseArtistResult(
            from: parsed,
            sourceID: config.id,
            expectedName: trimmedName,
            expectedMBID: mbid,
            endpoint: endpoint,
            trustDomains: config.sslTrustDomains ?? []
        )
    }

    nonisolated static func parseArtistResult(
        from parsed: Any?,
        sourceID: String,
        expectedName: String,
        expectedMBID: String?,
        endpoint: EndpointConfig,
        trustDomains: [String]
    ) -> ArtistCustomScrapeResult? {
        let candidate: [String: Any]?
        if let dict = parsed as? [String: Any] {
            candidate = dict
        } else if let list = parsed as? [[String: Any]] {
            candidate = list.first { item in
                let candidateName = stringField(item, keys: ["name", "artist", "artistName"])
                let candidateMBID = stringField(item, keys: ["mbid", "mbid_id", "musicBrainzID"])
                return ArtistCustomScrapeResult.matchesArtist(
                    candidateName: candidateName,
                    candidateMBID: candidateMBID,
                    expectedName: expectedName,
                    expectedMBID: expectedMBID
                )
            }
        } else {
            candidate = nil
        }
        guard let item = candidate else { return nil }

        let portraitURL = validatedURL(
            stringField(item, keys: ["portraitURL", "portrait", "image", "avatar", "thumb"]),
            endpoint: endpoint,
            trustDomains: trustDomains
        )
        let wordmarkURL = validatedURL(
            stringField(item, keys: ["wordmarkURL", "wordmark", "logo", "hdmusiclogo", "musiclogo"]),
            endpoint: endpoint,
            trustDomains: trustDomains
        )
        let aliases: [String]
        if let list = item["aliases"] as? [String] {
            aliases = list
        } else if let csv = stringField(item, keys: ["aliases"]) {
            aliases = csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            aliases = []
        }

        let begin = stringField(item, keys: ["begin", "formed", "born"])
        let end = stringField(item, keys: ["end", "disbanded", "died"])
        let lifeSpan = (begin != nil || end != nil) ? ArtistLifeSpan(begin: begin, end: end, ended: end != nil) : nil

        let result = ArtistCustomScrapeResult(
            sourceID: sourceID,
            artistName: stringField(item, keys: ["name", "artist", "artistName"]),
            musicBrainzID: stringField(item, keys: ["mbid", "mbid_id", "musicBrainzID"]),
            biography: stringField(item, keys: ["biography", "bio", "summary", "description"]),
            origin: stringField(item, keys: ["origin", "area", "hometown", "location"]),
            countryCode: stringField(item, keys: ["country", "countryCode"]),
            entityType: ArtistEntityType(musicBrainzType: stringField(item, keys: ["type", "entityType"])),
            lifeSpan: lifeSpan,
            portraitURL: portraitURL,
            wordmarkURL: wordmarkURL,
            aliases: aliases
        )
        return result.isEmpty ? nil : result
    }

    private nonisolated static func stringField(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private nonisolated static func validatedURL(
        _ raw: String?,
        endpoint: EndpointConfig,
        trustDomains: [String]
    ) -> URL? {
        guard let raw, let url = URL(string: raw),
              isAllowedArtistAssetURL(url, endpoint: endpoint, trustDomains: trustDomains) else {
            return nil
        }
        return url
    }
}

/// Executes all enabled custom `"artist"` scrapers in user Scraping Settings priority order.
enum CustomArtistScraperRunner {
    static func enabledArtistScrapers() -> [ScraperConfig] {
        let settings = ScraperSettings.load()
        return settings.enabledSources.compactMap { source -> ScraperConfig? in
            guard case .custom(let id) = source.type,
                  let config = ScraperConfigStore.shared.config(for: id),
                  config.supportsArtist else {
                return nil
            }
            return config
        }
    }

    static func fetchMerged(
        artistName: String,
        mbid: String?,
        album: String?,
        languageCode: String
    ) async -> ArtistCustomScrapeResult? {
        let configs = enabledArtistScrapers()
        guard !configs.isEmpty else { return nil }
        var results: [ArtistCustomScrapeResult] = []
        for config in configs {
            if Task.isCancelled { break }
            let scraper = ConfigurableScraper(config: config)
            if let item = await scraper.fetchArtistMetadata(
                artistName: artistName,
                mbid: mbid,
                album: album,
                languageCode: languageCode
            ) {
                results.append(item)
            }
        }
        return ArtistCustomScrapeResult.merge(results)
    }
}
