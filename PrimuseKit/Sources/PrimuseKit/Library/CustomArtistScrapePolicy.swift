import Foundation

/// Normalized artist metadata & artwork extracted from a user-imported custom scraper config (`artist` endpoint).
public struct CustomArtistScrapeResult: Equatable, Sendable {
    public var sourceID: String
    public var sourceName: String
    public var name: String?
    public var musicBrainzID: String?
    public var portraitURL: URL?
    public var backgroundURL: URL?
    public var logoURL: URL?
    public var biography: String?
    public var entityType: ArtistEntityType?
    public var origin: String?
    public var countryCode: String?
    public var lifeSpan: ArtistLifeSpan?
    public var members: [ArtistRelation]
    public var memberOf: [ArtistRelation]
    public var links: [ArtistExternalLink]
    public var similarArtistNames: [String]

    public init(
        sourceID: String,
        sourceName: String,
        name: String? = nil,
        musicBrainzID: String? = nil,
        portraitURL: URL? = nil,
        backgroundURL: URL? = nil,
        logoURL: URL? = nil,
        biography: String? = nil,
        entityType: ArtistEntityType? = nil,
        origin: String? = nil,
        countryCode: String? = nil,
        lifeSpan: ArtistLifeSpan? = nil,
        members: [ArtistRelation] = [],
        memberOf: [ArtistRelation] = [],
        links: [ArtistExternalLink] = [],
        similarArtistNames: [String] = []
    ) {
        self.sourceID = sourceID
        self.sourceName = sourceName
        self.name = name
        self.musicBrainzID = musicBrainzID
        self.portraitURL = portraitURL
        self.backgroundURL = backgroundURL
        self.logoURL = logoURL
        self.biography = biography
        self.entityType = entityType
        self.origin = origin
        self.countryCode = countryCode
        self.lifeSpan = lifeSpan
        self.members = members
        self.memberOf = memberOf
        self.links = links
        self.similarArtistNames = similarArtistNames
    }

    public var effectivePortraitURL: URL? { portraitURL ?? backgroundURL }

    public var hasArtwork: Bool { effectivePortraitURL != nil || logoURL != nil }

    public var hasProfileData: Bool {
        musicBrainzID != nil || biography != nil || entityType != nil
            || origin != nil || countryCode != nil || (lifeSpan?.isEmpty == false)
            || !members.isEmpty || !memberOf.isEmpty || !links.isEmpty
    }

    public var isEmpty: Bool { !hasArtwork && !hasProfileData && similarArtistNames.isEmpty }
}

/// Pure parsing, artist-identity verification, asset-host validation, and record merging
/// for user-imported custom artist scrapers.
public enum CustomArtistScrapePolicy {
    public static let maximumBiographyLength = 8_000
    public static let maximumRelations = 12
    public static let maximumLinks = 6
    public static let maximumSimilarNames = 20

    public static func parse(
        parsedJSON: Any?,
        sourceID: String,
        sourceName: String,
        expectedName: String,
        expectedMBID: String? = nil,
        queriedByMBID: Bool = false,
        endpointURL: URL,
        allowedAssetHosts: [String] = [],
        trustDomains: [String] = []
    ) -> CustomArtistScrapeResult? {
        guard let candidate = selectCandidate(
            from: parsedJSON,
            expectedName: expectedName,
            expectedMBID: expectedMBID,
            queriedByMBID: queriedByMBID
        ) else { return nil }

        let name = trimmedString(candidate["name"], maxLength: 200)
        let rawMBID = trimmedString(candidate["mbid"] ?? candidate["musicBrainzID"], maxLength: 64)
        let validMBID = rawMBID.flatMap { ArtistMetadataPolicy.isValidMBID($0) ? $0.lowercased() : nil }

        let portraitURL = authorizedAssetURL(
            firstString(in: candidate, keys: ["portraitUrl", "thumbUrl", "imageUrl", "avatarUrl"]),
            endpointURL: endpointURL,
            allowedAssetHosts: allowedAssetHosts,
            trustDomains: trustDomains
        )
        let backgroundURL = authorizedAssetURL(
            firstString(in: candidate, keys: ["backgroundUrl", "bannerUrl", "fanartUrl"]),
            endpointURL: endpointURL,
            allowedAssetHosts: allowedAssetHosts,
            trustDomains: trustDomains
        )
        let logoURL = authorizedAssetURL(
            firstString(in: candidate, keys: ["logoUrl", "wordmarkUrl"]),
            endpointURL: endpointURL,
            allowedAssetHosts: allowedAssetHosts,
            trustDomains: trustDomains
        )

        let biography = cleanedBiography(
            firstString(in: candidate, keys: ["biography", "bio", "summary"])
        )
        let entityType = parseEntityType(firstString(in: candidate, keys: ["entityType", "type"]))
        let origin = trimmedString(
            firstString(in: candidate, keys: ["origin", "area", "country"]),
            maxLength: 120
        )
        let countryCode = parseCountryCode(firstString(in: candidate, keys: ["countryCode"]))
        let beginYear = parseYear(candidate["beginYear"] ?? candidate["formedYear"] ?? candidate["bornYear"])
        let endYear = parseYear(candidate["endYear"] ?? candidate["diedYear"] ?? candidate["disbandedYear"])
        let ended = (candidate["ended"] as? Bool) ?? (endYear != nil)
        let lifeSpan: ArtistLifeSpan? = (beginYear != nil || endYear != nil)
            ? ArtistLifeSpan(begin: beginYear, end: endYear, ended: ended)
            : nil

        let members = parseRelations(candidate["members"], kind: .member)
        let memberOf = parseRelations(candidate["memberOf"], kind: .memberOf)
        let links = parseLinks(candidate)
        let similar = parseSimilarNames(candidate["similarArtists"], excluding: expectedName)

        let result = CustomArtistScrapeResult(
            sourceID: sourceID,
            sourceName: sourceName,
            name: name,
            musicBrainzID: validMBID,
            portraitURL: portraitURL,
            backgroundURL: backgroundURL,
            logoURL: logoURL,
            biography: biography,
            entityType: entityType,
            origin: origin,
            countryCode: countryCode,
            lifeSpan: lifeSpan,
            members: members,
            memberOf: memberOf,
            links: links,
            similarArtistNames: similar
        )
        return result.isEmpty ? nil : result
    }

    /// Validates that an artwork URL returned by a custom artist scraper points to the
    /// configured endpoint's host or an explicitly declared `assetHosts` entry.
    public static func authorizedAssetURL(
        _ raw: String?,
        endpointURL: URL,
        allowedAssetHosts: [String],
        trustDomains: [String]
    ) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else { return nil }

        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if scheme == "http", !matchesAnyDomain(host: host, domains: trustDomains) {
            components.scheme = "https"
            if components.port == 80 { components.port = nil }
        }
        guard let url = components.url else { return nil }
        let finalScheme = url.scheme?.lowercased() ?? ""
        guard finalScheme == "https" || (finalScheme == "http" && matchesAnyDomain(host: host, domains: trustDomains)) else {
            return nil
        }

        let endpointHost = endpointURL.host?.lowercased()
        let isEndpointHost = endpointHost != nil && host == endpointHost
        let isAllowedAssetHost = allowedAssetHosts.contains { matchesHostRule(host: host, rule: $0) }
        guard isEndpointHost || isAllowedAssetHost else { return nil }
        return url
    }

    public static func merging(
        base: ArtistMetadataRecord?,
        custom: CustomArtistScrapeResult,
        recordID: String,
        artistName: String,
        now: Date = Date()
    ) -> ArtistMetadataRecord {
        var record = base ?? ArtistMetadataRecord(
            id: recordID,
            artistName: artistName,
            updatedAt: now
        )
        if record.musicBrainzID == nil, let mbid = custom.musicBrainzID {
            record.musicBrainzID = mbid
        }
        if record.entityType == nil, let entityType = custom.entityType {
            record.entityType = entityType
        }
        if record.origin == nil, let origin = custom.origin {
            record.origin = origin
        }
        if record.countryCode == nil, let code = custom.countryCode {
            record.countryCode = code
        }
        if record.lifeSpan?.isEmpty != false, let lifeSpan = custom.lifeSpan, !lifeSpan.isEmpty {
            record.lifeSpan = lifeSpan
        }
        if record.members.isEmpty, !custom.members.isEmpty {
            record.relations.append(contentsOf: custom.members)
        }
        if record.memberOf.isEmpty, !custom.memberOf.isEmpty {
            record.relations.append(contentsOf: custom.memberOf)
        }
        if !custom.links.isEmpty {
            var existingKinds = Set(record.links.map(\.kind))
            var mergedLinks = record.links
            for link in custom.links where mergedLinks.count < maximumLinks && existingKinds.insert(link.kind).inserted {
                mergedLinks.append(link)
            }
            record.links = mergedLinks
        }
        if let bio = custom.biography, !bio.isEmpty {
            record.customBiography = bio
            record.customBiographySourceName = custom.sourceName
        }
        record.updatedAt = now
        return record
    }

    public static func normalizedArtistName(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - Candidate Selection & Parsing Helpers

    private static func selectCandidate(
        from parsedJSON: Any?,
        expectedName: String,
        expectedMBID: String?,
        queriedByMBID: Bool
    ) -> [String: Any]? {
        let normalizedExpected = normalizedArtistName(expectedName)
        let normalizedMBID = expectedMBID.flatMap { ArtistMetadataPolicy.isValidMBID($0) ? $0.lowercased() : nil }

        if let dict = parsedJSON as? [String: Any] {
            return matchesSingleCandidate(
                dict,
                normalizedExpected: normalizedExpected,
                normalizedMBID: normalizedMBID,
                queriedByMBID: queriedByMBID
            ) ? dict : nil
        }

        guard let list = parsedJSON as? [[String: Any]], !list.isEmpty else { return nil }
        if let normalizedMBID,
           let mbidMatch = list.first(where: { candidateMBID($0) == normalizedMBID }) {
            return mbidMatch
        }
        if !normalizedExpected.isEmpty,
           let nameMatch = list.first(where: { candidateMatchesName($0, normalizedExpected: normalizedExpected) }) {
            return nameMatch
        }
        return nil
    }

    private static func matchesSingleCandidate(
        _ dict: [String: Any],
        normalizedExpected: String,
        normalizedMBID: String?,
        queriedByMBID: Bool
    ) -> Bool {
        if let returnedMBID = candidateMBID(dict), let normalizedMBID {
            return returnedMBID == normalizedMBID
        }
        if queriedByMBID {
            return true
        }
        guard let rawName = trimmedString(dict["name"], maxLength: 200), !rawName.isEmpty else {
            return true
        }
        guard !normalizedExpected.isEmpty else { return true }
        return candidateMatchesName(dict, normalizedExpected: normalizedExpected)
    }

    private static func candidateMBID(_ dict: [String: Any]) -> String? {
        guard let raw = trimmedString(dict["mbid"] ?? dict["musicBrainzID"], maxLength: 64),
              ArtistMetadataPolicy.isValidMBID(raw) else { return nil }
        return raw.lowercased()
    }

    private static func candidateMatchesName(_ dict: [String: Any], normalizedExpected: String) -> Bool {
        if let name = trimmedString(dict["name"], maxLength: 200),
           normalizedArtistName(name) == normalizedExpected {
            return true
        }
        if let aliases = dict["aliases"] as? [String] {
            return aliases.contains { normalizedArtistName($0) == normalizedExpected }
        }
        return false
    }

    private static func matchesHostRule(host: String, rule: String) -> Bool {
        let normalizedRule = rule.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedRule.isEmpty, normalizedRule != "*", normalizedRule != "*." else { return false }
        if normalizedRule.hasPrefix("*.") {
            let suffix = String(normalizedRule.dropFirst(2))
            guard !suffix.isEmpty, !suffix.contains("*") else { return false }
            return host == suffix || host.hasSuffix("." + suffix)
        }
        guard !normalizedRule.contains("*") else { return false }
        return host == normalizedRule
    }

    private static func matchesAnyDomain(host: String, domains: [String]) -> Bool {
        domains.contains { domain in
            let normalized = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { return false }
            return host == normalized || host.hasSuffix("." + normalized)
        }
    }

    private static func firstString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let text = trimmedString(dict[key], maxLength: maximumBiographyLength + 100) {
                return text
            }
        }
        return nil
    }

    private static func trimmedString(_ value: Any?, maxLength: Int) -> String? {
        let raw: String
        if let text = value as? String {
            raw = text
        } else if let number = value as? NSNumber {
            raw = number.stringValue
        } else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > maxLength ? String(trimmed.prefix(maxLength)) : trimmed
    }

    private static func cleanedBiography(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        return stripped.count > maximumBiographyLength
            ? String(stripped.prefix(maximumBiographyLength))
            : stripped
    }

    private static func parseEntityType(_ raw: String?) -> ArtistEntityType? {
        guard let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !lower.isEmpty else {
            return nil
        }
        switch lower {
        case "person", "solo", "male", "female", "artist": return .person
        case "group", "band", "duo", "trio": return .group
        case "orchestra": return .orchestra
        case "choir": return .choir
        case "character": return .character
        default: return nil
        }
    }

    private static func parseCountryCode(_ raw: String?) -> String? {
        guard let code = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              code.count == 2,
              code.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else {
            return nil
        }
        return code
    }

    private static func parseYear(_ value: Any?) -> String? {
        guard let text = trimmedString(value, maxLength: 32) else { return nil }
        let prefix = String(text.prefix(4))
        guard prefix.count == 4, let year = Int(prefix), (1000...2999).contains(year) else { return nil }
        return prefix
    }

    private static func parseRelations(_ raw: Any?, kind: ArtistRelationKind) -> [ArtistRelation] {
        var result: [ArtistRelation] = []
        var seen = Set<String>()
        if let names = raw as? [String] {
            for item in names {
                guard let name = trimmedString(item, maxLength: 120),
                      seen.insert(normalizedArtistName(name)).inserted else { continue }
                result.append(ArtistRelation(mbid: "", name: name, kind: kind))
                if result.count >= maximumRelations { break }
            }
            return result
        }
        guard let objects = raw as? [[String: Any]] else { return [] }
        for item in objects {
            guard let name = trimmedString(item["name"], maxLength: 120),
                  seen.insert(normalizedArtistName(name)).inserted else { continue }
            let mbid = trimmedString(item["mbid"], maxLength: 64)
                .flatMap { ArtistMetadataPolicy.isValidMBID($0) ? $0.lowercased() : nil } ?? ""
            let role = trimmedString(item["role"], maxLength: 80)
            let attrs = (item["attributes"] as? [String])?.compactMap { trimmedString($0, maxLength: 60) }
                ?? (role.map { [$0] } ?? [])
            let ended = item["ended"] as? Bool ?? false
            result.append(ArtistRelation(mbid: mbid, name: name, kind: kind, ended: ended, attributes: attrs))
            if result.count >= maximumRelations { break }
        }
        return result
    }

    private static func parseLinks(_ dict: [String: Any]) -> [ArtistExternalLink] {
        var links: [ArtistExternalLink] = []
        var seen = Set<ArtistExternalLinkKind>()

        func append(_ kind: ArtistExternalLinkKind, rawURL: String?) {
            guard links.count < maximumLinks,
                  !seen.contains(kind),
                  let rawURL,
                  let normalized = normalizedLinkString(rawURL),
                  let url = ArtistMetadataPolicy.validatedExternalURL(normalized) else { return }
            seen.insert(kind)
            links.append(ArtistExternalLink(kind: kind, url: url))
        }

        append(.officialHomepage, rawURL: firstString(in: dict, keys: ["websiteUrl", "officialWebsite"]))
        append(.wikipedia, rawURL: firstString(in: dict, keys: ["wikipediaUrl"]))
        append(.bandcamp, rawURL: firstString(in: dict, keys: ["bandcampUrl"]))
        append(.discogs, rawURL: firstString(in: dict, keys: ["discogsUrl"]))
        append(.wikidata, rawURL: firstString(in: dict, keys: ["wikidataUrl"]))

        if let items = dict["links"] as? [[String: Any]] {
            for item in items {
                guard let kindRaw = trimmedString(item["kind"], maxLength: 40),
                      let kind = ArtistExternalLinkKind(rawValue: kindRaw) else { continue }
                append(kind, rawURL: trimmedString(item["url"], maxLength: 1024))
            }
        }
        return links
    }

    private static func normalizedLinkString(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") { return trimmed }
        if trimmed.contains("."), !trimmed.contains(" "), !trimmed.contains("://") {
            return "https://" + trimmed
        }
        return nil
    }

    private static func parseSimilarNames(_ raw: Any?, excluding artistName: String) -> [String] {
        guard let list = raw as? [String] else { return [] }
        let excluded = normalizedArtistName(artistName)
        var seen: Set<String> = [excluded]
        var names: [String] = []
        for item in list {
            guard let name = trimmedString(item, maxLength: 120) else { continue }
            let key = normalizedArtistName(name)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            names.append(name)
            if names.count >= maximumSimilarNames { break }
        }
        return names
    }
}
