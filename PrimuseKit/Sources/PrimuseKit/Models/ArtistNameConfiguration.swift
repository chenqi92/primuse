import Foundation

public struct ArtistNameConfiguration: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public static let storageKey = "primuse_artist_name_configuration_v1"

    public static let defaultValue = ArtistNameConfiguration(
        separators: [";", "；", "/", "、"],
        protectedNames: ["AC/DC"],
        displaySeparator: " / ",
        mergesCollaborativeAlbums: true
    )

    public var schemaVersion: Int
    public var separators: [String]
    public var protectedNames: [String]
    public var displaySeparator: String
    public var mergesCollaborativeAlbums: Bool
    public var mergesSameNamedAlbums: Bool

    public init(
        schemaVersion: Int = currentSchemaVersion,
        separators: [String],
        protectedNames: [String],
        displaySeparator: String,
        mergesCollaborativeAlbums: Bool = true,
        mergesSameNamedAlbums: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.separators = separators
        self.protectedNames = protectedNames
        self.displaySeparator = displaySeparator
        self.mergesCollaborativeAlbums = mergesCollaborativeAlbums
        self.mergesSameNamedAlbums = mergesSameNamedAlbums
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, separators, protectedNames, displaySeparator, mergesCollaborativeAlbums
        case mergesSameNamedAlbums
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        separators = try values.decode([String].self, forKey: .separators)
        protectedNames = try values.decode([String].self, forKey: .protectedNames)
        displaySeparator = try values.decode(String.self, forKey: .displaySeparator)
        mergesCollaborativeAlbums = try values.decodeIfPresent(Bool.self, forKey: .mergesCollaborativeAlbums) ?? true
        mergesSameNamedAlbums = try values.decodeIfPresent(Bool.self, forKey: .mergesSameNamedAlbums) ?? false
    }

    public var isSupported: Bool {
        schemaVersion > 0 && schemaVersion <= Self.currentSchemaVersion
    }

    public static func load(from defaults: UserDefaults) -> ArtistNameConfiguration {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(Self.self, from: data),
              decoded.isSupported else {
            return defaultValue
        }
        return decoded.normalized()
    }

    public func encodedData() throws -> Data {
        try JSONEncoder().encode(normalized())
    }

    /// 规范化是纯函数，而且解析艺人名时每首歌都要先拿一次规范化的配置（整库装载、电视
    /// 映射歌曲行都是逐首调用）。配置几乎总是同一份，记住最近几份的结果；剖析里它曾占
    /// 整库装载 15% 的时间。
    public func normalized() -> ArtistNameConfiguration {
        if let cached = Self.normalizationCache.value(for: self) { return cached }
        let value = makeNormalized()
        Self.normalizationCache.store(value, for: self)
        return value
    }

    private static let normalizationCache = NormalizationCache()

    private final class NormalizationCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(input: ArtistNameConfiguration, output: ArtistNameConfiguration)] = []

        func value(for input: ArtistNameConfiguration) -> ArtistNameConfiguration? {
            lock.lock()
            defer { lock.unlock() }
            return entries.first { $0.input == input }?.output
        }

        func store(_ output: ArtistNameConfiguration, for input: ArtistNameConfiguration) {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll { $0.input == input || $0.input == output }
            // 规范化的结果再规范化还是它自己，一并记住。
            entries.insert((input, output), at: 0)
            if input != output { entries.insert((output, output), at: 0) }
            if entries.count > 8 { entries.removeLast(entries.count - 8) }
        }
    }

    private func makeNormalized() -> ArtistNameConfiguration {
        ArtistNameConfiguration(
            schemaVersion: min(max(schemaVersion, 1), Self.currentSchemaVersion),
            separators: Self.normalizedList(
                separators,
                maximumCount: 32,
                maximumLength: 32,
                widthInsensitive: false
            ),
            protectedNames: Self.normalizedList(
                protectedNames,
                maximumCount: 256,
                maximumLength: 256,
                widthInsensitive: true
            ),
            displaySeparator: Self.normalizedDisplaySeparator(displaySeparator),
            mergesCollaborativeAlbums: mergesCollaborativeAlbums,
            mergesSameNamedAlbums: mergesSameNamedAlbums
        )
    }

    /// 按标题强制合并时规则不变，已有的分组和缓存可继续用。
    var albumGroupingVersion: Int { mergesSameNamedAlbums ? 2 : 3 }

    /// Stable input for cache invalidation. This is intentionally readable and
    /// independent of JSON key ordering so old derived indexes are never reused
    /// after an artist parsing rule changes.
    public var cacheSignature: String {
        let value = normalized()
        let rules = ([String(value.schemaVersion), value.displaySeparator]
            + value.separators
            + ["\u{1F}"]
            + value.protectedNames)
            .map { "\($0.utf8.count):\($0)" }
            .joined(separator: "|")
        // Matching semantics are part of the cache key even when saved rules have not changed.
        var signature = rules + "|separatorWidth:1|albumGrouping:\(value.albumGroupingVersion)|structuredArtists:1"
        if value.mergesCollaborativeAlbums { signature += "|mergeCollaborativeAlbums:1" }
        if value.mergesSameNamedAlbums { signature += "|mergeSameNamedAlbums:1" }
        return signature
    }

    private static func normalizedList(
        _ values: [String],
        maximumCount: Int,
        maximumLength: Int,
        widthInsensitive: Bool
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(min(values.count, maximumCount))

        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let bounded = String(trimmed.prefix(maximumLength))
            let key = comparisonKey(bounded, widthInsensitive: widthInsensitive)
            guard seen.insert(key).inserted else { continue }
            result.append(bounded)
            if result.count == maximumCount { break }
        }
        return result
    }

    private static func normalizedDisplaySeparator(_ value: String) -> String {
        guard !value.isEmpty,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return defaultValue.displaySeparator
        }
        return String(value.prefix(16))
    }

    /// Shared by every fold and anchored compare below. `Locale(identifier:)`
    /// is not free, and the parser used to build a fresh one for every
    /// character it looked at — visible as scroll jank once a song list
    /// re-evaluated a window of rows at once.
    fileprivate static let comparisonLocale = Locale(identifier: "en_US_POSIX")

    fileprivate static func comparisonKey(
        _ value: String,
        widthInsensitive: Bool = true
    ) -> String {
        var options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if widthInsensitive { options.insert(.widthInsensitive) }
        return value.precomposedStringWithCanonicalMapping.folding(
            options: options,
            locale: comparisonLocale
        )
    }
}

public enum ArtistNameParser {
    /// Returns the distinct contributors represented by a track artist field.
    /// A native array with multiple entries is authoritative: symbols inside
    /// those names are never reinterpreted as text separators. A single native
    /// value may still contain a legacy joined tag, so it follows the same text
    /// parsing path as `rawName`.
    public static func names(
        rawName: String?,
        sourceNames: [String]? = nil,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String] {
        names(
            rawName: rawName,
            sourceNames: sourceNames,
            normalizedConfiguration: configuration.normalized()
        )
    }

    /// `normalizedConfiguration` must already be the output of
    /// `ArtistNameConfiguration.normalized()`: normalizing folds every
    /// separator and protected name, so callers that need the configuration
    /// twice (names + display separator) normalize once and pass it here.
    private static func names(
        rawName: String?,
        sourceNames: [String]?,
        normalizedConfiguration configuration: ArtistNameConfiguration
    ) -> [String] {
        let nativeNames = distinctNormalizedNames(sourceNames ?? [])
        if nativeNames.count > 1 {
            return nativeNames
        }

        let candidate = normalizedName(rawName) ?? nativeNames.first
        guard let candidate else { return [] }

        guard !configuration.separators.isEmpty else { return [candidate] }

        // Fast path for the common single-artist field: when no separator
        // occurs anywhere in the candidate, the character walk below can never
        // split it and returns `[candidate]` unchanged. One unanchored search
        // per separator replaces one anchored search per character per
        // separator (and per protected name).
        guard containsAnySeparator(candidate, separators: configuration.separators) else {
            return [candidate]
        }

        let separators = configuration.separators.sorted(by: longestFirst)
        let protectedNames = configuration.protectedNames.sorted(by: longestFirst)
        var result: [String] = []
        var current = ""
        var index = candidate.startIndex

        while index < candidate.endIndex {
            if let range = firstMatch(
                in: candidate,
                at: index,
                candidates: protectedNames,
                widthInsensitive: true
            ) {
                current += candidate[range]
                index = range.upperBound
                continue
            }

            if let range = firstMatch(
                in: candidate,
                at: index,
                candidates: separators,
                widthInsensitive: true
            ) {
                appendDistinct(current, to: &result)
                current.removeAll(keepingCapacity: true)
                index = range.upperBound
                continue
            }

            let next = candidate.index(after: index)
            current += candidate[index..<next]
            index = next
        }

        appendDistinct(current, to: &result)
        return result.isEmpty ? [candidate] : result
    }

    public static func displayName(
        rawName: String?,
        sourceNames: [String]? = nil,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> String? {
        let configuration = configuration.normalized()
        let names = names(
            rawName: rawName,
            sourceNames: sourceNames,
            normalizedConfiguration: configuration
        )
        guard !names.isEmpty else { return normalizedName(rawName) }
        return names.joined(separator: configuration.displaySeparator)
    }

    public static func contains(
        artistName: String,
        rawName: String?,
        sourceNames: [String]? = nil,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> Bool {
        let target = ArtistNameConfiguration.comparisonKey(artistName)
        return names(
            rawName: rawName,
            sourceNames: sourceNames,
            configuration: configuration
        ).contains { ArtistNameConfiguration.comparisonKey($0) == target }
    }

    private static func distinctNormalizedNames(_ values: [String]) -> [String] {
        var result: [String] = []
        for value in values {
            appendDistinct(value, to: &result)
        }
        return result
    }

    private static func appendDistinct(_ value: String, to result: inout [String]) {
        guard let normalized = normalizedName(value) else { return }
        let key = ArtistNameConfiguration.comparisonKey(normalized)
        guard !result.contains(where: {
            ArtistNameConfiguration.comparisonKey($0) == key
        }) else { return }
        result.append(normalized)
    }

    private static func normalizedName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.precomposedStringWithCanonicalMapping
    }

    private static func longestFirst(_ lhs: String, _ rhs: String) -> Bool {
        if lhs.count != rhs.count { return lhs.count > rhs.count }
        return lhs < rhs
    }

    /// Same compare options as the separator branch of `firstMatch`, minus
    /// `.anchored`, so a miss here guarantees the anchored walk misses too.
    private static func containsAnySeparator(_ value: String, separators: [String]) -> Bool {
        separators.contains { separator in
            value.range(
                of: separator,
                options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                locale: ArtistNameConfiguration.comparisonLocale
            ) != nil
        }
    }

    private static func firstMatch(
        in value: String,
        at index: String.Index,
        candidates: [String],
        widthInsensitive: Bool
    ) -> Range<String.Index>? {
        let searchRange = index..<value.endIndex
        var options: String.CompareOptions = [.anchored, .caseInsensitive, .diacriticInsensitive]
        if widthInsensitive { options.insert(.widthInsensitive) }
        for candidate in candidates {
            guard let range = value.range(
                of: candidate,
                options: options,
                range: searchRange,
                locale: ArtistNameConfiguration.comparisonLocale
            ), range.lowerBound == index else { continue }
            return range
        }
        return nil
    }
}

public extension Song {
    /// Early catalogs sometimes stored joined text as the sole fallback for a missing display artist.
    private var legacyJoinedArtist: String? {
        guard artistName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
              contentMetadata?.artistCredits == nil, let names = sourceArtistNames, names.count == 1 else { return nil }
        return names.first
    }

    func effectiveArtistNames(
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String] {
        if let legacyJoinedArtist { return ArtistNameParser.names(rawName: legacyJoinedArtist, configuration: configuration) }
        return ArtistNameParser.names(
            rawName: artistName,
            sourceNames: sourceArtistNames,
            configuration: configuration
        )
    }

    func displayArtistName(
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> String? {
        if let legacyJoinedArtist { return ArtistNameParser.displayName(rawName: legacyJoinedArtist, configuration: configuration) }
        if contentMetadata?.artistCredits?.contains(where: { $0.sourceArtistID != nil }) == true,
           let raw = artistName, !raw.isEmpty, let names = sourceArtistNames, raw != names.joined(separator: "; ") {
            return raw
        }
        return ArtistNameParser.displayName(
            rawName: artistName,
            sourceNames: sourceArtistNames,
            configuration: configuration
        )
    }

    func displayAlbumArtistName(
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> String? {
        ArtistNameParser.displayName(
            rawName: albumArtistName,
            sourceNames: sourceAlbumArtistNames,
            configuration: configuration
        )
    }
}

public extension Notification.Name {
    static let primuseArtistNameConfigurationDidChange = Notification.Name(
        "primuse.artistNameConfigurationDidChange"
    )
}
