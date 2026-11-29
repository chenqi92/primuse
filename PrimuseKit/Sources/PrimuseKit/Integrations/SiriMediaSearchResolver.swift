import Foundation

public enum SiriMediaSearchKind: Sendable, Equatable {
    case song
    case album
    case artist
    case genre
    case playlist
    case radioStation
    case algorithmicRadioStation
    /// Spoken-word books in the library.
    case audiobook
    /// Subscribed podcast shows.
    case podcast
    case music
    case unsupported
}

public struct SiriMediaSearchQuery: Sendable {
    public let kind: SiriMediaSearchKind
    public let mediaName: String?
    public let artistName: String?
    public let albumName: String?
    public let genreNames: [String]

    public init(
        kind: SiriMediaSearchKind,
        mediaName: String? = nil,
        artistName: String? = nil,
        albumName: String? = nil,
        genreNames: [String] = []
    ) {
        self.kind = kind
        self.mediaName = Self.nonempty(mediaName)
        self.artistName = Self.nonempty(artistName)
        self.albumName = Self.nonempty(albumName)
        self.genreNames = genreNames.compactMap(Self.nonempty)
    }

    public var hasSearchTerm: Bool {
        mediaName != nil || artistName != nil || albumName != nil || !genreNames.isEmpty
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Stable identifiers exchanged with Siri, Spotlight, and App Intents.
///
/// Older Primuse builds donated bare IDs while Spotlight has always used a
/// namespaced form (`song:<id>`). Accept both, but reject a value carrying a
/// different known namespace so an unresolved playlist or station can never
/// silently degrade into a random song.
public enum SiriMediaIdentifier {
    private static let knownNamespaces: Set<String> = [
        "song", "album", "artist", "genre", "playlist", "radio", "station",
        "audiobook", "podcastshow",
    ]

    public static func namespaced(_ identifier: String, as namespace: String) -> String {
        "\(namespace.lowercased()):\(identifier)"
    }

    public static func namespace(from identifier: String) -> String? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = trimmed.firstIndex(of: ":") else { return nil }
        let namespace = String(trimmed[..<separator]).lowercased()
        return knownNamespaces.contains(namespace) ? namespace : nil
    }

    public static func value(
        from identifier: String,
        expectedNamespace: String
    ) -> String? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let separator = trimmed.firstIndex(of: ":") else { return trimmed }
        let namespace = trimmed[..<separator].lowercased()
        guard knownNamespaces.contains(namespace) else {
            // Provider IDs can contain a colon. Only interpret prefixes owned
            // by Primuse as namespaces; preserve every other identifier.
            return trimmed
        }

        let expected = expectedNamespace.lowercased()
        let acceptedNamespaces: Set<String> = expected == "radio"
            ? ["radio", "station"]
            : [expected]
        guard acceptedNamespaces.contains(namespace) else { return nil }

        let value = trimmed[trimmed.index(after: separator)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    public static func values(
        from identifiers: [String],
        expectedNamespace: String
    ) -> [String] {
        var seen = Set<String>()
        return identifiers.compactMap {
            guard let value = value(from: $0, expectedNamespace: expectedNamespace),
                  seen.insert(value).inserted else {
                return nil
            }
            return value
        }
    }

    /// Produces the identifier fallback order used by SiriKit handlers.
    /// Resolved media items are authoritative and preserve their queue order;
    /// `mediaSearch.mediaIdentifier` covers newer Siri/Spotlight delivery, and
    /// a container identifier is last.
    public static func prioritized(
        mediaItemIdentifiers: [String],
        searchIdentifier: String?,
        containerIdentifier: String?
    ) -> [String] {
        prioritizedGroups(
            mediaItemIdentifiers: mediaItemIdentifiers,
            searchIdentifier: searchIdentifier,
            containerIdentifier: containerIdentifier
        ).flatMap { $0 }
    }

    /// Keeps Siri's identifier tiers separate. Every resolved media item forms
    /// the authoritative first group; the search and container identifiers are
    /// fallbacks only when no item in an earlier group exists in the library.
    public static func prioritizedGroups(
        mediaItemIdentifiers: [String],
        searchIdentifier: String?,
        containerIdentifier: String?
    ) -> [[String]] {
        var seen = Set<String>()
        let groups: [[String?]] = [
            mediaItemIdentifiers.map { Optional($0) },
            [searchIdentifier],
            [containerIdentifier],
        ]
        return groups.compactMap { group in
            let values: [String] = group.compactMap { value in
                guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty,
                      seen.insert(value).inserted else {
                    return nil
                }
                return value
            }
            return values.isEmpty ? nil : values
        }
    }

    public static func prioritized(
        mediaItemIdentifier: String?,
        searchIdentifier: String?,
        containerIdentifier: String?
    ) -> [String] {
        prioritized(
            mediaItemIdentifiers: [mediaItemIdentifier].compactMap { $0 },
            searchIdentifier: searchIdentifier,
            containerIdentifier: containerIdentifier
        )
    }
}

public struct SiriNamedMediaItem: Sendable, Equatable {
    public let id: String
    public let name: String
    public let aliases: [String]

    public init(id: String, name: String, aliases: [String] = []) {
        self.id = id
        self.name = name
        self.aliases = aliases
    }
}

public struct SiriNamedMediaResolution: Sendable {
    public let selected: SiriNamedMediaItem
    public let candidates: [SiriNamedMediaItem]
    public let needsDisambiguation: Bool
    /// A single weak text match is not safe enough to start playback. Siri can
    /// still present it as a candidate, but must ask the listener to confirm.
    public let requiresConfirmation: Bool
    /// The best candidate was chosen by identifier, or its name equals or
    /// starts with what was asked for (not merely contains it or is a typo
    /// away).
    public let isStrongMatch: Bool
    /// How well the best candidate's name fits, comparable across catalogs:
    /// a station and a book that both match are settled by it.
    public let matchScore: Int
}

/// Shared deterministic matching for named containers such as playlists and
/// saved internet-radio stations. Stable identifiers are authoritative; text
/// falls back through exact, prefix, contained-token, and bounded typo matches.
public enum SiriNamedMediaResolver {
    private enum MatchQuality: Int, Comparable {
        case fuzzy = 1
        case contained = 2
        case prefix = 3
        case exact = 4

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private struct RankedItem {
        let item: SiriNamedMediaItem
        let score: Int
        let quality: MatchQuality
    }

    public static func resolve(
        query: String?,
        selectedItemIDs: [String] = [],
        namespace: String,
        items: [SiriNamedMediaItem]
    ) -> SiriNamedMediaResolution? {
        guard !items.isEmpty else { return nil }

        if !selectedItemIDs.isEmpty {
            let values = SiriMediaIdentifier.values(
                from: selectedItemIDs,
                expectedNamespace: namespace
            )
            let itemsByID = Dictionary(
                items.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            guard let selected = values.lazy.compactMap({ itemsByID[$0] }).first else {
                return nil
            }
            return SiriNamedMediaResolution(
                selected: selected,
                candidates: [selected],
                needsDisambiguation: false,
                requiresConfirmation: false,
                isStrongMatch: true,
                matchScore: 1_000
            )
        }

        guard let query = nonempty(query) else { return nil }
        let ranked = items.compactMap { item -> RankedItem? in
            let names = [item.name] + item.aliases
            let matches = names.enumerated().compactMap { index, candidate in
                match(requested: query, candidate: candidate, isAlias: index > 0)
            }
            guard let best = matches.max(by: { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                return lhs.quality < rhs.quality
            }) else {
                return nil
            }
            return RankedItem(item: item, score: best.score, quality: best.quality)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.quality != rhs.quality { return lhs.quality > rhs.quality }
            let nameOrder = lhs.item.name.localizedCaseInsensitiveCompare(rhs.item.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.item.id < rhs.item.id
        }

        guard let first = ranked.first else { return nil }
        let tied = ranked.prefix { $0.score == first.score }.map(\.item)
        let candidates = tied.count > 1
            ? Array(tied.prefix(8))
            : Array(ranked.prefix(8).map(\.item))
        return SiriNamedMediaResolution(
            selected: first.item,
            candidates: candidates,
            needsDisambiguation: tied.count > 1,
            requiresConfirmation: tied.count == 1
                && (first.quality == .contained || first.quality == .fuzzy),
            isStrongMatch: first.quality >= .prefix,
            matchScore: first.score
        )
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func match(
        requested: String,
        candidate: String,
        isAlias: Bool
    ) -> (score: Int, quality: MatchQuality)? {
        let needle = normalized(requested)
        let value = normalized(candidate)
        guard !needle.isEmpty, !value.isEmpty else { return nil }
        let aliasPenalty = isAlias ? 20 : 0
        if value == needle {
            return (1_000 - aliasPenalty, .exact)
        }
        if value.hasPrefix(needle) || needle.hasPrefix(value) {
            let lengthPenalty = min(120, abs(value.count - needle.count))
            return (850 - aliasPenalty - lengthPenalty, .prefix)
        }
        if value.contains(needle) || needle.contains(value) {
            let lengthPenalty = min(120, abs(value.count - needle.count))
            return (650 - aliasPenalty - lengthPenalty, .contained)
        }

        let maximumDistance = max(1, min(3, max(needle.count, value.count) / 4))
        guard min(needle.count, value.count) >= 3,
              abs(needle.count - value.count) <= maximumDistance,
              let distance = editDistance(
                  needle,
                  value,
                  maximumDistance: maximumDistance
              ) else {
            return nil
        }
        return (500 - aliasPenalty - distance * 40, .fuzzy)
    }

    private static func normalized(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func editDistance(
        _ lhs: String,
        _ rhs: String,
        maximumDistance: Int
    ) -> Int? {
        SiriTextMatching.boundedEditDistance(lhs, rhs, maximumDistance: maximumDistance)
    }
}

/// Bounded Levenshtein distance keeps a large library cheap while still
/// accepting ordinary voice-recognition or spelling errors. Shared by the
/// named-container resolver and the song matcher's last-resort tier.
enum SiriTextMatching {
    static func boundedEditDistance(
        _ lhs: String,
        _ rhs: String,
        maximumDistance: Int
    ) -> Int? {
        let left = Array(lhs)
        let right = Array(rhs)
        guard abs(left.count - right.count) <= maximumDistance else { return nil }

        var previous = Array(0...right.count)
        for leftIndex in left.indices {
            var current = Array(repeating: 0, count: right.count + 1)
            current[0] = leftIndex + 1
            var rowMinimum = current[0]
            for rightIndex in right.indices {
                let substitution = previous[rightIndex]
                    + (left[leftIndex] == right[rightIndex] ? 0 : 1)
                current[rightIndex + 1] = min(
                    previous[rightIndex + 1] + 1,
                    current[rightIndex] + 1,
                    substitution
                )
                rowMinimum = min(rowMinimum, current[rightIndex + 1])
            }
            if rowMinimum > maximumDistance { return nil }
            previous = current
        }
        let distance = previous[right.count]
        return distance <= maximumDistance ? distance : nil
    }
}

public struct SiriMediaSearchResolution: Sendable {
    /// Queue used if the system invokes the handler without first resolving a
    /// concrete media item. Song searches intentionally start with only the
    /// best match; album and artist searches keep the whole matching group.
    public let queue: [Song]

    /// Ranked songs that Siri can use to resolve or disambiguate a song name.
    public let candidates: [Song]

    /// True when the leading candidates are equally plausible and Siri should
    /// ask the user which one they meant instead of guessing.
    public let needsDisambiguation: Bool

    public init(queue: [Song], candidates: [Song], needsDisambiguation: Bool) {
        self.queue = queue
        self.candidates = candidates
        self.needsDisambiguation = needsDisambiguation
    }
}

/// Deterministic, platform-neutral matching for SiriKit and App Intents.
///
/// Siri supplies song, artist, and album names separately when speech
/// recognition succeeds. Ranking exact names ahead of prefix/substring matches
/// avoids picking a remix or similarly named track before the requested song.
/// Which of the song-title tiers a lookup may use.
public enum SiriSongMatchTiers: Sendable, Equatable {
    /// Exact, prefix and substring first; the relaxed tier only when they
    /// find nothing.
    case strictThenRelaxed
    case strictOnly
    case relaxedOnly
}

public enum SiriMediaSearchResolver {
    public static func resolve(
        query: SiriMediaSearchQuery,
        resolvedItemIDs: [String] = [],
        songs: [Song],
        songMatching: SiriSongMatchTiers = .strictThenRelaxed
    ) -> SiriMediaSearchResolution? {
        let playable = songs.filteredPlayable()
        guard !playable.isEmpty else { return nil }

        let kind = inferredKind(for: query)

        if !resolvedItemIDs.isEmpty {
            return identifierResolution(
                kind: kind,
                identifiers: resolvedItemIDs,
                songs: playable
            )
        }

        switch kind {
        case .album:
            return albumResolution(query: query, songs: playable)
        case .artist:
            return artistResolution(query: query, songs: playable)
        case .genre:
            return genreResolution(query: query, songs: playable)
        case .song:
            return songResolution(query: query, songs: playable, tiers: songMatching)
        case .music:
            guard !query.hasSearchTerm else {
                return songResolution(query: query, songs: playable, tiers: songMatching)
            }
            return SiriMediaSearchResolution(
                queue: playable,
                candidates: [],
                needsDisambiguation: false
            )
        case .playlist, .radioStation, .algorithmicRadioStation, .audiobook, .podcast, .unsupported:
            return nil
        }
    }

    /// A named lookup where the music has first pick: spoken-word items
    /// (audiobook chapters, a 相声 piece) answer only a name no song, album,
    /// artist or genre of the music carries. A request naming nothing never
    /// reaches them — "play music" is the music.
    public static func resolvePreferringMusic(
        query: SiriMediaSearchQuery,
        musicCandidates: [Song],
        spokenWordCandidates: [Song],
        songMatching: SiriSongMatchTiers = .strictThenRelaxed
    ) -> SiriMediaSearchResolution? {
        if let music = resolve(query: query, songs: musicCandidates, songMatching: songMatching) {
            return music
        }
        guard query.hasSearchTerm else { return nil }
        return resolve(query: query, songs: spokenWordCandidates, songMatching: songMatching)
    }

    /// 大曲库不把整库交给 `resolve`:按库内顺序流式地把歌交给 `body`(可以走好几遍),这里只留下
    /// 可能命中的那些。把结果当 `songs` 交给 `resolve`、`resolvePreferringMusic`、
    /// `SiriUntypedRequestResolver.resolve`,与交整库的结果相同(任何一档歌名匹配):
    /// - 点了 id 的:歌、专辑、艺人、流派任一对得上的;
    /// - 专辑、艺人:先走一遍,按每组第一首能放的歌打分(同 `resolve` 的分组),再走一遍取回命中的组的全部歌;
    /// - 流派:流派有分的;
    /// - 歌名:严格或宽松任一档有分的(艺人、专辑的附加条件留给 `resolve`);
    /// - 什么都没说的「播放音乐」要整库:全部能放的歌。
    ///
    /// 结果按交出的先后,只含能放的歌。
    public static func candidateSongs(
        query: SiriMediaSearchQuery,
        resolvedItemIDs: [String] = [],
        forEachSong: (_ body: (Song) throws -> Void) throws -> Void
    ) throws -> [Song] {
        var result: [Song] = []
        func collect(_ includes: @escaping (Song) -> Bool) throws {
            try forEachSong { song in
                if song.isPlayable, includes(song) { result.append(song) }
            }
        }
        if !resolvedItemIDs.isEmpty {
            let songIDs = Set(SiriMediaIdentifier.values(from: resolvedItemIDs, expectedNamespace: "song"))
            let albumIDs = Set(SiriMediaIdentifier.values(from: resolvedItemIDs, expectedNamespace: "album"))
            let artistIDs = Set(SiriMediaIdentifier.values(from: resolvedItemIDs, expectedNamespace: "artist"))
            let genres = Set(SiriMediaIdentifier.values(from: resolvedItemIDs, expectedNamespace: "genre").map(normalized))
            var genreMatches: [String: Bool] = [:]
            try collect { song in
                if songIDs.contains(song.id) { return true }
                if let albumID = song.albumID, albumIDs.contains(albumID) { return true }
                if let artistID = song.artistID, artistIDs.contains(artistID) { return true }
                guard !genres.isEmpty, let genre = song.genre else { return false }
                let memoKey = GenreSlashConvention.applies(to: song.fileFormat) ? "\u{1}" + genre : genre
                if let known = genreMatches[memoKey] { return known }
                let matches = GenreTagValues.browseNames(for: song).contains { genres.contains(normalized($0)) }
                genreMatches[memoKey] = matches
                return matches
            }
            return result
        }
        switch inferredKind(for: query) {
        case .album:
            guard let requestedAlbum = query.albumName ?? query.mediaName else { return [] }
            let matched = try matchedGroups(forEachSong: forEachSong, key: albumGroupKey) {
                albumGroupScore($0, requestedAlbum: requestedAlbum, artistName: query.artistName) != nil
            }
            guard !matched.isEmpty else { return [] }
            try collect { matched.contains(albumGroupKey($0)) }
        case .artist:
            guard let requestedArtist = query.artistName ?? query.mediaName else { return [] }
            let matched = try matchedGroups(forEachSong: forEachSong, key: artistGroupKey) {
                artistGroupScore($0, requestedArtist: requestedArtist) != nil
            }
            guard !matched.isEmpty else { return [] }
            try collect { matched.contains(artistGroupKey($0)) }
        case .genre:
            let requested = requestedGenres(for: query)
            guard !requested.isEmpty else { return [] }
            var memo: [String: Int] = [:]
            try collect { genreScore($0, requestedGenres: requested, memo: &memo) > 0 }
        case .music:
            // 推断出 `.music` 就是什么都没说(说了名字的按歌名找):整库能放的歌。
            try collect { _ in true }
        case .song:
            guard let requestedTitle = requestedSongTitle(for: query) else { return [] }
            try collect { song in
                songTitleScore(song, requestedTitle: requestedTitle, relaxed: false) > 0
                    || songTitleScore(song, requestedTitle: requestedTitle, relaxed: true) > 0
            }
        case .playlist, .radioStation, .algorithmicRadioStation, .audiobook, .podcast, .unsupported:
            return []
        }
        return result
    }

    /// 按库内顺序走一遍,每组只看第一首能放的歌(同 `Dictionary(grouping:)` 后的 `group.first`),
    /// 返回它命中的那些组。组的个数以专辑、艺人数为界。
    private static func matchedGroups(
        forEachSong: (_ body: (Song) throws -> Void) throws -> Void,
        key: @escaping (Song) -> String,
        matches: @escaping (Song) -> Bool
    ) throws -> Set<String> {
        var seen = Set<String>()
        var matched = Set<String>()
        try forEachSong { song in
            guard song.isPlayable else { return }
            let groupKey = key(song)
            guard seen.insert(groupKey).inserted else { return }
            if matches(song) { matched.insert(groupKey) }
        }
        return matched
    }

    private static func identifierResolution(
        kind: SiriMediaSearchKind,
        identifiers: [String],
        songs: [Song]
    ) -> SiriMediaSearchResolution? {
        switch kind {
        case .song, .algorithmicRadioStation:
            return selectedSongResolution(identifiers: identifiers, songs: songs)
        case .album:
            return selectedContainerResolution(
                identifiers: identifiers,
                namespace: "album",
                songs: songs,
                value: \Song.albumID,
                sort: sortedAlbumSongs
            )
        case .artist:
            return selectedContainerResolution(
                identifiers: identifiers,
                namespace: "artist",
                songs: songs,
                value: \Song.artistID,
                sort: { $0.sorted(by: artistQueueBefore) }
            )
        case .genre:
            let values = SiriMediaIdentifier.values(
                from: identifiers,
                expectedNamespace: "genre"
            )
            for value in values {
                let target = normalized(value)
                // 多个流派的歌按其中任一个算；整库的流派写法只有几十种，每种只拆一次。
                // ID3 格式的歌另按斜杠惯例拆，记忆的键带上这一位。
                var matchesByGenre: [String: Bool] = [:]
                let selected = songs.filter { song in
                    guard let genre = song.genre else { return false }
                    let memoKey = GenreSlashConvention.applies(to: song.fileFormat) ? "\u{1}" + genre : genre
                    if let known = matchesByGenre[memoKey] { return known }
                    let matches = GenreTagValues.browseNames(for: song).contains { normalized($0) == target }
                    matchesByGenre[memoKey] = matches
                    return matches
                }
                if !selected.isEmpty {
                    let queue = selected.sorted(by: stableSongBefore)
                    return SiriMediaSearchResolution(
                        queue: queue,
                        candidates: queue,
                        needsDisambiguation: false
                    )
                }
            }
            return nil
        case .music:
            var attempted = Set<String>()
            for identifier in identifiers {
                let namespace = SiriMediaIdentifier.namespace(from: identifier) ?? "song"
                guard attempted.insert(namespace).inserted else { continue }
                let selected: SiriMediaSearchResolution? = switch namespace {
                case "song":
                    selectedSongResolution(identifiers: identifiers, songs: songs)
                case "album":
                    identifierResolution(kind: .album, identifiers: identifiers, songs: songs)
                case "artist":
                    identifierResolution(kind: .artist, identifiers: identifiers, songs: songs)
                case "genre":
                    identifierResolution(kind: .genre, identifiers: identifiers, songs: songs)
                default:
                    nil
                }
                if let selected { return selected }
            }
            return nil
        case .playlist, .radioStation, .audiobook, .podcast, .unsupported:
            return nil
        }
    }

    private static func selectedSongResolution(
        identifiers: [String],
        songs: [Song]
    ) -> SiriMediaSearchResolution? {
        let values = SiriMediaIdentifier.values(
            from: identifiers,
            expectedNamespace: "song"
        )
        guard !values.isEmpty else { return nil }
        let byID = Dictionary(
            songs.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let queue = values.compactMap { byID[$0] }
        guard !queue.isEmpty else { return nil }
        return SiriMediaSearchResolution(
            queue: queue,
            candidates: queue,
            needsDisambiguation: false
        )
    }

    private static func selectedContainerResolution(
        identifiers: [String],
        namespace: String,
        songs: [Song],
        value: KeyPath<Song, String?>,
        sort: ([Song]) -> [Song]
    ) -> SiriMediaSearchResolution? {
        let values = SiriMediaIdentifier.values(
            from: identifiers,
            expectedNamespace: namespace
        )
        for identifier in values {
            let queue = sort(songs.filter { $0[keyPath: value] == identifier })
            guard !queue.isEmpty else { continue }
            return SiriMediaSearchResolution(
                queue: queue,
                candidates: queue,
                needsDisambiguation: false
            )
        }
        return nil
    }

    private static func inferredKind(for query: SiriMediaSearchQuery) -> SiriMediaSearchKind {
        switch query.kind {
        case .album, .artist, .genre, .playlist, .radioStation,
             .algorithmicRadioStation, .audiobook, .podcast, .song, .unsupported:
            return query.kind
        case .music:
            if query.albumName != nil, query.mediaName == nil { return .album }
            if query.artistName != nil, query.mediaName == nil, query.albumName == nil { return .artist }
            return query.hasSearchTerm ? .song : .music
        }
    }

    /// 一首歌的流派对请求的流派打几分。多个流派的歌按其中最好的算;整库的流派写法只有几十种,
    /// 每种只拆一次(ID3 格式的歌另按斜杠惯例拆,记忆的键带上这一位)。
    private static func genreScore(_ song: Song, requestedGenres: [String], memo: inout [String: Int]) -> Int {
        guard let genre = song.genre else { return 0 }
        let memoKey = GenreSlashConvention.applies(to: song.fileFormat) ? "\u{1}" + genre : genre
        if let known = memo[memoKey] { return known }
        let score = GenreTagValues.browseNames(for: song).flatMap { label in
            requestedGenres.map { matchScore(requested: $0, candidate: label) }
        }.max() ?? 0
        memo[memoKey] = score
        return score
    }

    /// 请求的流派:点名的流派,没有就是说出来的名字。
    private static func requestedGenres(for query: SiriMediaSearchQuery) -> [String] {
        query.genreNames.isEmpty ? [query.mediaName].compactMap { $0 } : query.genreNames
    }

    private static func genreResolution(
        query: SiriMediaSearchQuery,
        songs: [Song]
    ) -> SiriMediaSearchResolution? {
        let requestedGenres = requestedGenres(for: query)
        guard !requestedGenres.isEmpty else { return nil }

        var scoreByGenre: [String: Int] = [:]
        let ranked = songs.compactMap { song -> (song: Song, score: Int)? in
            let score = genreScore(song, requestedGenres: requestedGenres, memo: &scoreByGenre)
            return score > 0 ? (song, score) : nil
        }.sorted(by: rankedBefore)

        guard !ranked.isEmpty else { return nil }
        let queue = ranked.map(\.song)
        return SiriMediaSearchResolution(
            queue: queue,
            candidates: Array(queue.prefix(8)),
            needsDisambiguation: false
        )
    }

    private static func songResolution(
        query: SiriMediaSearchQuery,
        songs: [Song],
        tiers: SiriSongMatchTiers
    ) -> SiriMediaSearchResolution? {
        guard let requestedTitle = requestedSongTitle(for: query) else {
            return nil
        }
        // Exact/prefix/substring first, so relaxed matching can never outrank a
        // song the listener really named. Only when nothing matches at all does
        // the relaxed tier run: Siri hands over whole phrases ("play mikham")
        // and mishears a letter or two, and a flat "no matching song in your
        // library." for a song that is right there reads like a broken library.
        if tiers != .relaxedOnly, let strict = rankedSongResolution(
            requestedTitle: requestedTitle,
            query: query,
            songs: songs,
            relaxed: false
        ) {
            return strict
        }
        guard tiers != .strictOnly else { return nil }
        return rankedSongResolution(
            requestedTitle: requestedTitle,
            query: query,
            songs: songs,
            relaxed: true
        )
    }

    private static func songTitleScore(_ song: Song, requestedTitle: String, relaxed: Bool) -> Int {
        bestScore(requestedTitle, candidates: [song.title, song.titlePinyin], relaxed: relaxed)
    }

    /// 歌名查找说的那个名字(同 `songResolution`)。
    private static func requestedSongTitle(for query: SiriMediaSearchQuery) -> String? {
        query.mediaName ?? query.albumName ?? query.artistName
    }

    private static func rankedSongResolution(
        requestedTitle: String,
        query: SiriMediaSearchQuery,
        songs: [Song],
        relaxed: Bool
    ) -> SiriMediaSearchResolution? {
        let ranked = songs.compactMap { song -> (song: Song, score: Int)? in
            let titleScore = songTitleScore(song, requestedTitle: requestedTitle, relaxed: relaxed)
            guard titleScore > 0 else { return nil }

            var score = titleScore * 100
            if let artistName = query.artistName {
                let artistScore = bestScore(
                    artistName,
                    candidates: [song.artistName, song.artistPinyin],
                    relaxed: relaxed
                )
                guard artistScore > 0 else { return nil }
                score += artistScore * 10
            }
            if let albumName = query.albumName {
                let albumScore = bestScore(
                    albumName,
                    candidates: [song.albumTitle, song.albumPinyin],
                    relaxed: relaxed
                )
                guard albumScore > 0 else { return nil }
                score += albumScore
            }
            return (song, score)
        }.sorted(by: rankedBefore)

        guard let first = ranked.first else { return nil }
        let tied = ranked.prefix { $0.score == first.score }.map(\.song)
        let candidates = tied.count > 1
            ? Array(tied.prefix(8))
            : Array(ranked.prefix(8).map(\.song))
        return SiriMediaSearchResolution(
            queue: [first.song],
            candidates: candidates,
            needsDisambiguation: tied.count > 1
        )
    }

    private static func albumResolution(
        query: SiriMediaSearchQuery,
        songs: [Song]
    ) -> SiriMediaSearchResolution? {
        guard let requestedAlbum = query.albumName ?? query.mediaName else { return nil }
        let groups = Dictionary(grouping: songs, by: albumGroupKey)

        let ranked = groups.values.compactMap { group -> (songs: [Song], score: Int)? in
            guard let representative = group.first,
                  let score = albumGroupScore(representative, requestedAlbum: requestedAlbum, artistName: query.artistName)
            else { return nil }
            return (sortedAlbumSongs(group), score)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return stableSongBefore(lhs.songs[0], rhs.songs[0])
        }

        guard let best = ranked.first else { return nil }
        return SiriMediaSearchResolution(
            queue: best.songs,
            candidates: best.songs,
            needsDisambiguation: false
        )
    }

    private static func artistResolution(
        query: SiriMediaSearchQuery,
        songs: [Song]
    ) -> SiriMediaSearchResolution? {
        guard let requestedArtist = query.artistName ?? query.mediaName else { return nil }
        let groups = Dictionary(grouping: songs, by: artistGroupKey)

        let ranked = groups.values.compactMap { group -> (songs: [Song], score: Int)? in
            guard let representative = group.first,
                  let score = artistGroupScore(representative, requestedArtist: requestedArtist)
            else { return nil }
            return (group.sorted(by: artistQueueBefore), score)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return stableSongBefore(lhs.songs[0], rhs.songs[0])
        }

        guard let best = ranked.first else { return nil }
        return SiriMediaSearchResolution(
            queue: best.songs,
            candidates: best.songs,
            needsDisambiguation: false
        )
    }

    /// 专辑组按组里第一首(能放的)歌打分;不算命中时为 nil。
    private static func albumGroupScore(_ representative: Song, requestedAlbum: String, artistName: String?) -> Int? {
        let albumScore = bestScore(
            requestedAlbum,
            candidates: [representative.albumTitle, representative.albumPinyin]
        )
        guard albumScore > 0 else { return nil }
        var score = albumScore * 10
        if let artistName {
            let artistScore = bestScore(
                artistName,
                candidates: [representative.artistName, representative.artistPinyin]
            )
            guard artistScore > 0 else { return nil }
            score += artistScore
        }
        return score
    }

    /// 艺人组按组里第一首(能放的)歌打分;不算命中时为 nil。
    private static func artistGroupScore(_ representative: Song, requestedArtist: String) -> Int? {
        let score = bestScore(
            requestedArtist,
            candidates: [representative.artistName, representative.artistPinyin]
        )
        return score > 0 ? score : nil
    }

    private static func bestScore(
        _ requested: String,
        candidates: [String?],
        relaxed: Bool = false
    ) -> Int {
        candidates.compactMap { candidate in
            guard let candidate else { return nil }
            return relaxed
                ? relaxedMatchScore(requested: requested, candidate: candidate)
                : matchScore(requested: requested, candidate: candidate)
        }.max() ?? 0
    }

    /// Last-resort tier. Two things the strict tier cannot do: recognise the
    /// name inside a longer spoken phrase (it only tests "request is part of
    /// the title", never the reverse), and absorb a one- or two-character
    /// speech-recognition slip. Both stay bounded — short names and long
    /// distances score zero — so this can never reach an unrelated song.
    private static func relaxedMatchScore(requested: String, candidate: String) -> Int {
        let needle = normalized(requested)
        let value = normalized(candidate)
        guard needle.count >= 3, value.count >= 3 else { return 0 }
        if needle == value { return 3 }
        if needle.hasPrefix(value) || needle.hasSuffix(value) { return 3 }
        if needle.contains(value) { return 2 }
        let limit = max(1, min(3, max(needle.count, value.count) / 4))
        guard abs(needle.count - value.count) <= limit,
              let distance = SiriTextMatching.boundedEditDistance(
                  needle,
                  value,
                  maximumDistance: limit
              ) else {
            return 0
        }
        return max(1, 3 - distance)
    }

    private static func matchScore(requested: String, candidate: String) -> Int {
        let needle = normalized(requested)
        let value = normalized(candidate)
        guard !needle.isEmpty, !value.isEmpty else { return 0 }
        if value == needle { return 4 }
        if value.hasPrefix(needle) { return 3 }
        if value.contains(needle) { return 2 }
        return 0
    }

    private static func normalized(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        ).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func albumGroupKey(_ song: Song) -> String {
        if let albumID = song.albumID, !albumID.isEmpty { return "id:\(albumID)" }
        return "name:\(normalized(song.albumTitle ?? ""))|\(normalized(song.artistName ?? ""))"
    }

    private static func artistGroupKey(_ song: Song) -> String {
        if let artistID = song.artistID, !artistID.isEmpty { return "id:\(artistID)" }
        return "name:\(normalized(song.artistName ?? ""))"
    }

    private static func sortedAlbumSongs(_ songs: [Song]) -> [Song] {
        songs.sorted { lhs, rhs in
            let lhsDisc = lhs.discNumber ?? 0
            let rhsDisc = rhs.discNumber ?? 0
            if lhsDisc != rhsDisc { return lhsDisc < rhsDisc }
            let lhsTrack = lhs.trackNumber ?? 0
            let rhsTrack = rhs.trackNumber ?? 0
            if lhsTrack != rhsTrack { return lhsTrack < rhsTrack }
            return stableSongBefore(lhs, rhs)
        }
    }

    private static func artistQueueBefore(_ lhs: Song, _ rhs: Song) -> Bool {
        let lhsAlbum = normalized(lhs.albumTitle ?? "")
        let rhsAlbum = normalized(rhs.albumTitle ?? "")
        if lhsAlbum != rhsAlbum { return lhsAlbum < rhsAlbum }
        return sortedAlbumSongs([lhs, rhs]).first?.id == lhs.id
    }

    private static func rankedBefore(
        _ lhs: (song: Song, score: Int),
        _ rhs: (song: Song, score: Int)
    ) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        return stableSongBefore(lhs.song, rhs.song)
    }

    private static func stableSongBefore(_ lhs: Song, _ rhs: Song) -> Bool {
        let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
        if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
        let artistOrder = (lhs.artistName ?? "").localizedCaseInsensitiveCompare(rhs.artistName ?? "")
        if artistOrder != .orderedSame { return artistOrder == .orderedAscending }
        return lhs.id < rhs.id
    }
}

/// "用 Primuse 播放 <名字>" reaches the app without a media type, and the name
/// may be a song's or a saved station's. A song whose title really carries
/// the name wins; then a station whose name equals or starts with it; only
/// then the relaxed song tier, which would otherwise turn "Jazz FM" into a
/// song called "Jazz"; a station that merely resembles the name comes last
/// and still needs the listener's confirmation.
public enum SiriUntypedRequestResolver {
    public enum Target: Sendable {
        case songs(SiriMediaSearchResolution)
        case radio(SiriNamedMediaResolution)
        /// A book's title: the book, continued where it was left.
        case book(SiriNamedMediaResolution)
        /// A name only spoken-word items carry (a chapter, a 相声 piece):
        /// those items, best first, to be played as part of their book.
        case spokenWordItems(SiriMediaSearchResolution)
    }

    /// "用 Primuse 播放 <名字>" with no media type. The music answers first,
    /// a saved station or a book by its title next, and the spoken-word
    /// items last: a book's chapters carry its title too, so matching them
    /// as songs played one chapter instead of the book.
    ///
    /// Order: song title (exact, prefix, contained) → a station or book
    /// whose name equals or starts with it (the better fit; a station on a
    /// tie) → a spoken-word item's title → a song a typo away → the closest
    /// station, then book → a spoken-word item a typo away.
    public static func resolve(
        query: SiriMediaSearchQuery,
        songs: [Song],
        radioItems: [SiriNamedMediaItem],
        bookItems: [SiriNamedMediaItem] = [],
        spokenWordCandidates: [Song] = []
    ) -> Target? {
        guard let name = query.mediaName else {
            if let music = SiriMediaSearchResolver.resolve(query: query, songs: songs) {
                return .songs(music)
            }
            guard query.hasSearchTerm else { return nil }
            return SiriMediaSearchResolver.resolve(query: query, songs: spokenWordCandidates)
                .map(Target.spokenWordItems)
        }
        if let strict = SiriMediaSearchResolver.resolve(
            query: query,
            songs: songs,
            songMatching: .strictOnly
        ) {
            return .songs(strict)
        }
        let station = SiriNamedMediaResolver.resolve(
            query: name,
            namespace: "radio",
            items: radioItems
        )
        let book = SiriNamedMediaResolver.resolve(
            query: name,
            namespace: "audiobook",
            items: bookItems
        )
        switch (station, book) {
        case let (station?, book?) where station.isStrongMatch && book.isStrongMatch:
            return book.matchScore > station.matchScore ? .book(book) : .radio(station)
        case let (station?, _) where station.isStrongMatch:
            return .radio(station)
        case let (_, book?) where book.isStrongMatch:
            return .book(book)
        default:
            break
        }
        if let item = SiriMediaSearchResolver.resolve(
            query: query,
            songs: spokenWordCandidates,
            songMatching: .strictOnly
        ) {
            return .spokenWordItems(item)
        }
        if let relaxed = SiriMediaSearchResolver.resolve(
            query: query,
            songs: songs,
            songMatching: .relaxedOnly
        ) {
            return .songs(relaxed)
        }
        if let station { return .radio(station) }
        if let book { return .book(book) }
        return SiriMediaSearchResolver.resolve(
            query: query,
            songs: spokenWordCandidates,
            songMatching: .relaxedOnly
        ).map(Target.spokenWordItems)
    }
}

/// What a SiriKit request needs before it can be answered. Siri may launch the
/// app just to ask, while the music library is still loading, and stops
/// listening after about ten seconds: only requests that really look songs,
/// albums, artists, genres or playlists up should wait for the library.
public enum SiriRequestNeeds {
    /// Every identifier names a saved station. Stations chosen during
    /// resolution come back this way whatever media type the request had.
    public static func allRadio(_ identifiers: [String]) -> Bool {
        !identifiers.isEmpty && identifiers.allSatisfy { identifier in
            let namespace = SiriMediaIdentifier.namespace(from: identifier)
            return namespace == "radio" || namespace == "station"
        }
    }

    /// Whether resolution offers Siri song candidates for this request.
    public static func resolvesSongItems(_ query: SiriMediaSearchQuery) -> Bool {
        guard query.hasSearchTerm else { return false }
        switch query.kind {
        case .song:
            return true
        case .music:
            return query.mediaName != nil
        case .album, .artist, .genre, .playlist, .radioStation,
             .algorithmicRadioStation, .audiobook, .podcast, .unsupported:
            return false
        }
    }

    /// `resolveMediaItems`: requests that name nothing ("play music", "play
    /// an album") are answered without a lookup, so they do not wait; a wait
    /// here would be paid again by `handle`.
    public static func libraryForResolution(
        _ query: SiriMediaSearchQuery,
        identifiers: [String]
    ) -> Bool {
        switch query.kind {
        case .radioStation, .algorithmicRadioStation, .podcast, .unsupported:
            return false
        case .song, .music:
            if allRadio(identifiers) { return false }
            return !identifiers.isEmpty || resolvesSongItems(query)
        case .album, .artist, .genre, .playlist, .audiobook:
            return !identifiers.isEmpty || query.hasSearchTerm
        }
    }

    /// `handle`: stations and podcasts are not in the library, and a request
    /// typed as none of the known kinds can only be a station.
    public static func libraryForPlayback(
        _ query: SiriMediaSearchQuery,
        identifierGroups: [[String]]
    ) -> Bool {
        if query.kind == .radioStation || query.kind == .podcast { return false }
        if query.kind == .audiobook { return true }
        let groups = identifierGroups.filter { !$0.isEmpty }
        guard !groups.isEmpty else { return query.kind != .unsupported }
        return !groups.allSatisfy(allRadio)
    }
}
