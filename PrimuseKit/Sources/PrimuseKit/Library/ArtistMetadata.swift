import Foundation

public enum ArtistEntityType: String, Codable, Hashable, Sendable {
    case person
    case group
    case orchestra
    case choir
    case character
    case other

    public init?(musicBrainzType raw: String?) {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return nil }
        switch normalized {
        case "person": self = .person
        case "group": self = .group
        case "orchestra": self = .orchestra
        case "choir": self = .choir
        case "character": self = .character
        case "other": self = .other
        default: return nil
        }
    }
}

public struct ArtistLifeSpan: Codable, Hashable, Sendable {
    public var begin: String?
    public var end: String?
    public var ended: Bool

    public init(begin: String? = nil, end: String? = nil, ended: Bool = false) {
        self.begin = begin
        self.end = end
        self.ended = ended
    }

    public var beginYear: String? { Self.yearPrefix(begin) }
    public var endYear: String? { Self.yearPrefix(end) }
    public var isEmpty: Bool { beginYear == nil && endYear == nil }

    private static func yearPrefix(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.count >= 4 else { return nil }
        let prefix = String(trimmed.prefix(4))
        guard prefix.allSatisfy(\.isASCII), Int(prefix) != nil else { return nil }
        return prefix
    }
}

public enum ArtistRelationKind: String, Codable, Hashable, Sendable {
    case member
    case memberOf
}

public struct ArtistRelation: Codable, Hashable, Sendable, Identifiable {
    public var mbid: String
    public var name: String
    public var kind: ArtistRelationKind
    public var begin: String?
    public var end: String?
    public var ended: Bool
    public var attributes: [String]

    public var id: String { "\(kind.rawValue)|\(mbid)|\(name)" }

    public init(
        mbid: String,
        name: String,
        kind: ArtistRelationKind,
        begin: String? = nil,
        end: String? = nil,
        ended: Bool = false,
        attributes: [String] = []
    ) {
        self.mbid = mbid
        self.name = name
        self.kind = kind
        self.begin = begin
        self.end = end
        self.ended = ended
        self.attributes = attributes
    }
}

public enum ArtistExternalLinkKind: String, Codable, Hashable, Sendable {
    case officialHomepage
    case wikipedia
    case wikidata
    case musicBrainz
    case discogs
    case bandcamp
}

public struct ArtistExternalLink: Codable, Hashable, Sendable, Identifiable {
    public var kind: ArtistExternalLinkKind
    public var url: URL

    public var id: String { "\(kind.rawValue)|\(url.absoluteString)" }

    public init(kind: ArtistExternalLinkKind, url: URL) {
        self.kind = kind
        self.url = url
    }
}

public struct ArtistPortraitAttribution: Codable, Hashable, Sendable {
    public var imageURL: URL
    public var sourcePageURL: URL
    public var author: String?
    public var licenseName: String
    public var licenseURL: URL?
    public var wikidataID: String
    public var fileName: String

    public init(
        imageURL: URL,
        sourcePageURL: URL,
        author: String? = nil,
        licenseName: String,
        licenseURL: URL? = nil,
        wikidataID: String,
        fileName: String
    ) {
        self.imageURL = imageURL
        self.sourcePageURL = sourcePageURL
        self.author = author
        self.licenseName = licenseName
        self.licenseURL = licenseURL
        self.wikidataID = wikidataID
        self.fileName = fileName
    }
}

public struct ArtistMetadataRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var artistName: String
    public var musicBrainzID: String?
    public var wikidataID: String?
    public var entityType: ArtistEntityType?
    public var origin: String?
    public var countryCode: String?
    public var lifeSpan: ArtistLifeSpan?
    public var disambiguation: String?
    public var aliases: [String]
    public var genres: [String]
    public var relations: [ArtistRelation]
    public var links: [ArtistExternalLink]
    public var portrait: ArtistPortraitAttribution?
    public var fanart: FanartTvArtistArtwork?
    public var customBiography: String?
    public var customBiographySourceName: String?
    public var updatedAt: Date

    public init(
        id: String,
        artistName: String,
        musicBrainzID: String? = nil,
        wikidataID: String? = nil,
        entityType: ArtistEntityType? = nil,
        origin: String? = nil,
        countryCode: String? = nil,
        lifeSpan: ArtistLifeSpan? = nil,
        disambiguation: String? = nil,
        aliases: [String] = [],
        genres: [String] = [],
        relations: [ArtistRelation] = [],
        links: [ArtistExternalLink] = [],
        portrait: ArtistPortraitAttribution? = nil,
        fanart: FanartTvArtistArtwork? = nil,
        customBiography: String? = nil,
        customBiographySourceName: String? = nil,
        updatedAt: Date
    ) {
        self.id = id
        self.artistName = artistName
        self.musicBrainzID = musicBrainzID
        self.wikidataID = wikidataID
        self.entityType = entityType
        self.origin = origin
        self.countryCode = countryCode
        self.lifeSpan = lifeSpan
        self.disambiguation = disambiguation
        self.aliases = aliases
        self.genres = genres
        self.relations = relations
        self.links = links
        self.portrait = portrait
        self.fanart = fanart
        self.customBiography = customBiography
        self.customBiographySourceName = customBiographySourceName
        self.updatedAt = updatedAt
    }

    public var members: [ArtistRelation] {
        relations.filter { $0.kind == .member }
    }

    public var memberOf: [ArtistRelation] {
        relations.filter { $0.kind == .memberOf }
    }

    public var hasVisibleProfile: Bool {
        entityType != nil
            || !(origin?.isEmpty ?? true)
            || !(countryCode?.isEmpty ?? true)
            || !(lifeSpan?.isEmpty ?? true)
            || !relations.isEmpty
            || !links.isEmpty
            || !genres.isEmpty
            || portrait != nil
            || !(customBiography?.isEmpty ?? true)
    }
}

public struct ArtistSearchCandidate: Equatable, Sendable {
    public let id: String
    public let name: String
    public let aliases: [String]
    public let disambiguation: String?

    public init(id: String, name: String, aliases: [String] = [], disambiguation: String? = nil) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.disambiguation = disambiguation
    }
}

public enum ArtistMetadataPolicy {
    public static let maxAliases = 6
    public static let maxGenres = 8
    public static let maxRelations = 32
    public static let maxDisambiguationAlbums = 3

    public static func artistDetailURL(mbid: String) -> URL? {
        guard isValidMBID(mbid) else { return nil }
        return URL(
            string: "https://musicbrainz.org/ws/2/artist/\(mbid)?inc=artist-rels+url-rels+tags+genres+aliases&fmt=json"
        )
    }

    public static func isValidMBID(_ id: String) -> Bool {
        id.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil
    }

    public static func artistCandidates(fromSearch data: Data) -> [ArtistSearchCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let artists = root["artists"] as? [[String: Any]] else { return [] }
        return artists.compactMap { item in
            guard let id = item["id"] as? String, isValidMBID(id),
                  let name = item["name"] as? String, !name.isEmpty else { return nil }
            let aliases = (item["aliases"] as? [[String: Any]] ?? [])
                .compactMap { $0["name"] as? String }
                .filter { !$0.isEmpty }
            let disambiguation = (item["disambiguation"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ArtistSearchCandidate(
                id: id,
                name: name,
                aliases: aliases,
                disambiguation: disambiguation?.isEmpty == false ? disambiguation : nil
            )
        }
    }

    /// Returns exact-name candidate IDs (falling back to exact alias matches only when no primary name matches).
    public static func matchingArtistIDs(name: String, in candidates: [ArtistSearchCandidate]) -> [String] {
        let wanted = AppleMusicCatalogContinuationPolicy.artistKey(name)
        guard !wanted.isEmpty else { return [] }

        var primary: [String] = []
        var seenPrimary: Set<String> = []
        for candidate in candidates {
            if AppleMusicCatalogContinuationPolicy.artistKey(candidate.name) == wanted,
               seenPrimary.insert(candidate.id).inserted {
                primary.append(candidate.id)
            }
        }
        if !primary.isEmpty { return primary }

        var byAlias: [String] = []
        var seenAlias: Set<String> = []
        for candidate in candidates {
            if candidate.aliases.contains(where: { AppleMusicCatalogContinuationPolicy.artistKey($0) == wanted }),
               seenAlias.insert(candidate.id).inserted {
                byAlias.append(candidate.id)
            }
        }
        return byAlias
    }

    /// Picks up to `limit` distinct, non-placeholder album titles to cross-check ambiguous artist names.
    public static func representativeAlbumTitles(
        from albums: [LibraryInsightSubject.AlbumReference],
        limit: Int = maxDisambiguationAlbums
    ) -> [String] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        let cleaned = albums.compactMap { album -> String? in
            let title = album.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !TagCleanupPolicy.isPlaceholder(title) else { return nil }
            let key = AppleMusicCatalogContinuationPolicy.titleKey(title)
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return title
        }
        // Longer, more distinctive titles yield far fewer false release-group collisions than short one-word titles.
        return Array(cleaned.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }.prefix(limit))
    }

    public static func releaseGroupArtistIDs(
        fromSearch data: Data,
        matchingAlbumTitle albumTitle: String,
        artistName: String
    ) -> Set<String> {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = root["release-groups"] as? [[String: Any]] else { return [] }
        let wantedTitle = AppleMusicCatalogContinuationPolicy.titleKey(albumTitle)
        let wantedArtist = AppleMusicCatalogContinuationPolicy.artistKey(artistName)
        guard !wantedTitle.isEmpty, !wantedArtist.isEmpty else { return [] }

        var matched: Set<String> = []
        for group in groups {
            guard let title = group["title"] as? String,
                  AppleMusicCatalogContinuationPolicy.titleKey(title) == wantedTitle,
                  let credits = group["artist-credit"] as? [[String: Any]] else { continue }
            for credit in credits {
                guard let artist = credit["artist"] as? [String: Any],
                      let id = artist["id"] as? String, isValidMBID(id) else { continue }
                let creditName = (credit["name"] as? String) ?? (artist["name"] as? String) ?? ""
                let canonicalName = (artist["name"] as? String) ?? ""
                if AppleMusicCatalogContinuationPolicy.artistKey(creditName) == wantedArtist
                    || AppleMusicCatalogContinuationPolicy.artistKey(canonicalName) == wantedArtist {
                    matched.insert(id)
                }
            }
        }
        return matched
    }

    /// Selects a candidate MBID only when library albums strictly single out one candidate with no tie.
    public static func disambiguatedArtistID(
        candidateIDs: [String],
        confirmedIDsByAlbum: [Set<String>]
    ) -> String? {
        let allowed = Set(candidateIDs)
        guard allowed.count > 1 else { return candidateIDs.first }
        var scores: [String: Int] = [:]
        for confirmed in confirmedIDsByAlbum {
            for id in confirmed where allowed.contains(id) {
                scores[id, default: 0] += 1
            }
        }
        guard let bestScore = scores.values.max(), bestScore > 0 else { return nil }
        let winners = scores.filter { $0.value == bestScore }.map(\.key)
        return winners.count == 1 ? winners[0] : nil
    }

    public static func parseArtistProfile(
        fromDetail data: Data,
        recordID: String,
        fallbackName: String,
        updatedAt: Date = Date()
    ) -> ArtistMetadataRecord? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mbid = root["id"] as? String, isValidMBID(mbid) else { return nil }

        let name = cleanedText(root["name"] as? String) ?? fallbackName
        let entityType = ArtistEntityType(musicBrainzType: root["type"] as? String)
        let countryCode = normalizedCountryCode(root["country"] as? String)
        let origin = resolvedOrigin(
            beginArea: (root["begin-area"] as? [String: Any])?["name"] as? String,
            area: (root["area"] as? [String: Any])?["name"] as? String
        )
        let lifeSpan = parsedLifeSpan(root["life-span"] as? [String: Any])
        let disambiguation = cleanedText(root["disambiguation"] as? String)
        let aliases = parsedAliases(root["aliases"] as? [[String: Any]], primaryName: name)
        let genres = parsedGenres(
            genres: root["genres"] as? [[String: Any]],
            tags: root["tags"] as? [[String: Any]]
        )
        let wikidataID = WikipediaInsightPolicy.wikidataID(fromRelations: data)
        let rawRelations = root["relations"] as? [[String: Any]] ?? []
        let relations = parsedArtistRelations(rawRelations)
        let links = parsedLinks(rawRelations, mbid: mbid, wikidataID: wikidataID)

        return ArtistMetadataRecord(
            id: recordID,
            artistName: name,
            musicBrainzID: mbid,
            wikidataID: wikidataID,
            entityType: entityType,
            origin: origin,
            countryCode: countryCode,
            lifeSpan: lifeSpan,
            disambiguation: disambiguation,
            aliases: aliases,
            genres: genres,
            relations: relations,
            links: links,
            portrait: nil,
            updatedAt: updatedAt
        )
    }

    private static func cleanedText(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func normalizedCountryCode(_ value: String?) -> String? {
        guard let code = cleanedText(value)?.uppercased(),
              code.count == 2,
              code.unicodeScalars.allSatisfy({ (65...90).contains($0.value) }) else { return nil }
        return code
    }

    private static func resolvedOrigin(beginArea rawBegin: String?, area rawArea: String?) -> String? {
        let begin = cleanedText(rawBegin)
        let area = cleanedText(rawArea)
        switch (begin, area) {
        case let (b?, a?) where b.caseInsensitiveCompare(a) != .orderedSame:
            return "\(b), \(a)"
        case let (b?, _):
            return b
        case let (nil, a?):
            return a
        case (nil, nil):
            return nil
        }
    }

    private static func parsedLifeSpan(_ dict: [String: Any]?) -> ArtistLifeSpan? {
        guard let dict else { return nil }
        let span = ArtistLifeSpan(
            begin: cleanedText(dict["begin"] as? String),
            end: cleanedText(dict["end"] as? String),
            ended: (dict["ended"] as? Bool) == true
        )
        return span.isEmpty ? nil : span
    }

    private static func parsedAliases(_ raw: [[String: Any]]?, primaryName: String) -> [String] {
        guard let raw else { return [] }
        let primaryKey = AppleMusicCatalogContinuationPolicy.artistKey(primaryName)
        var seen: Set<String> = [primaryKey]
        let sorted = raw.sorted { lhs, rhs in
            let lPrimary = (lhs["primary"] as? Bool) == true
            let rPrimary = (rhs["primary"] as? Bool) == true
            if lPrimary != rPrimary { return lPrimary }
            return (lhs["name"] as? String ?? "") < (rhs["name"] as? String ?? "")
        }
        var result: [String] = []
        for item in sorted {
            guard (item["ended"] as? Bool) != true,
                  let name = cleanedText(item["name"] as? String) else { continue }
            let key = AppleMusicCatalogContinuationPolicy.artistKey(name)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(name)
            if result.count == maxAliases { break }
        }
        return result
    }

    private static func parsedGenres(genres rawGenres: [[String: Any]]?, tags rawTags: [[String: Any]]?) -> [String] {
        let entries = ((rawGenres ?? []).isEmpty ? (rawTags ?? []) : (rawGenres ?? []))
            .compactMap { item -> (name: String, count: Int)? in
                guard let name = cleanedText(item["name"] as? String),
                      name.count <= LibraryInsightAIExchange.maximumTagLength else { return nil }
                let count = item["count"] as? Int ?? 0
                guard count >= 0 else { return nil }
                return (name, count)
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name < rhs.name
            }

        var seen: Set<String> = []
        var result: [String] = []
        for entry in entries {
            let key = SongDiscoveryMatching.key(entry.name)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(entry.name)
            if result.count == maxGenres { break }
        }
        return result
    }

    private static func parsedArtistRelations(_ rawRelations: [[String: Any]]) -> [ArtistRelation] {
        struct Key: Hashable {
            let kind: ArtistRelationKind
            let mbid: String
        }
        var order: [Key] = []
        var byKey: [Key: ArtistRelation] = [:]

        for relation in rawRelations {
            guard (relation["type"] as? String) == "member of band",
                  let direction = relation["direction"] as? String,
                  let artist = relation["artist"] as? [String: Any],
                  let mbid = artist["id"] as? String, isValidMBID(mbid),
                  let name = cleanedText(artist["name"] as? String) else { continue }

            let kind: ArtistRelationKind
            switch direction {
            case "backward": kind = .member
            case "forward": kind = .memberOf
            default: continue
            }

            let begin = cleanedText(relation["begin"] as? String)
            let end = cleanedText(relation["end"] as? String)
            let ended = (relation["ended"] as? Bool) == true
            let attrs = (relation["attributes"] as? [String] ?? [])
                .compactMap(cleanedText)
                .filter { $0.lowercased() != "original" && $0.lowercased() != "minor" }

            let key = Key(kind: kind, mbid: mbid)
            if var existing = byKey[key] {
                var mergedAttrs = existing.attributes
                var seen = Set(mergedAttrs.map { $0.lowercased() })
                for attr in attrs where seen.insert(attr.lowercased()).inserted {
                    mergedAttrs.append(attr)
                }
                existing.attributes = Array(mergedAttrs.prefix(4))
                if !ended { existing.ended = false; existing.end = nil }
                if existing.begin == nil { existing.begin = begin }
                byKey[key] = existing
            } else {
                order.append(key)
                byKey[key] = ArtistRelation(
                    mbid: mbid,
                    name: name,
                    kind: kind,
                    begin: begin,
                    end: end,
                    ended: ended,
                    attributes: Array(attrs.prefix(4))
                )
            }
        }

        // Current members first, then past members, preserving MusicBrainz order within each group.
        let ordered = order.compactMap { byKey[$0] }
        let sorted = ordered.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .member }
            if lhs.ended != rhs.ended { return !lhs.ended }
            return false
        }
        return Array(sorted.prefix(maxRelations))
    }

    private static func parsedLinks(
        _ rawRelations: [[String: Any]],
        mbid: String,
        wikidataID: String?
    ) -> [ArtistExternalLink] {
        var links: [ArtistExternalLink] = []
        var seenKinds: Set<ArtistExternalLinkKind> = []

        func append(_ kind: ArtistExternalLinkKind, url: URL?) {
            guard let url, seenKinds.insert(kind).inserted else { return }
            links.append(ArtistExternalLink(kind: kind, url: url))
        }

        for relation in rawRelations where (relation["ended"] as? Bool) != true {
            guard let type = relation["type"] as? String,
                  let resource = (relation["url"] as? [String: Any])?["resource"] as? String,
                  let url = validatedExternalURL(resource) else { continue }
            switch type {
            case "official homepage":
                append(.officialHomepage, url: url)
            case "bandcamp":
                if isAllowedHost(url, suffix: "bandcamp.com") {
                    append(.bandcamp, url: url)
                }
            case "discogs":
                if isAllowedHost(url, suffix: "discogs.com") {
                    append(.discogs, url: url)
                }
            default:
                continue
            }
        }

        if let wikidataID, wikidataID.range(of: #"^Q[0-9]+$"#, options: .regularExpression) != nil {
            append(.wikidata, url: URL(string: "https://www.wikidata.org/wiki/\(wikidataID)"))
        }
        append(.musicBrainz, url: URL(string: "https://musicbrainz.org/artist/\(mbid)"))
        return links
    }

    public static func validatedExternalURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func isAllowedHost(_ url: URL, suffix: String) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == suffix || host.hasSuffix("." + suffix)
    }
}
