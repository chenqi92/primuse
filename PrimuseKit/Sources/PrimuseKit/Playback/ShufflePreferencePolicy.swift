import Foundation

/// 随机播放怎么抽歌(#332)。不管哪一档, 一轮里每首都照样轮到一次、顺序照样随机;
/// 偏好只决定「谁更可能排在前面」, 按播放次数加权。
public enum ShufflePreference: String, CaseIterable, Codable, Sendable, Identifiable {
    /// 每首机会均等, 和没有这项设置之前一样。
    case uniform
    case frequentSongs
    case rareSongs
    case frequentArtists
    case rareArtists

    public static let defaultValue: ShufflePreference = .uniform

    public var id: String { rawValue }

    /// 按歌手累计的次数加权(而不是这首歌自己的次数)。
    public var weighsArtists: Bool {
        self == .frequentArtists || self == .rareArtists
    }
}

/// 一首歌参与加权时用到的信息。`artistKey` 是曲库给这首歌认定的歌手身份;
/// 「群星」这类占位署名、没有署名的歌为 nil, 按它自己的次数算。
public struct ShuffleCandidate: Sendable, Hashable {
    public var songID: String
    public var artistKey: String?
    /// 音乐服务器记下的播放次数, 没有记为 0。
    public var serverPlayCount: Int

    public init(songID: String, artistKey: String?, serverPlayCount: Int?) {
        self.songID = songID
        self.artistKey = artistKey
        self.serverPlayCount = max(0, serverPlayCount ?? 0)
    }
}

/// 把歌手署名换成加权用的歌手身份。同一个名字在曲库里出现成百上千次, 占位署名判一次就记下。
public struct ShuffleArtistKeyResolver: Sendable {
    private var placeholderByName: [String: Bool] = [:]

    public init() {}

    /// `artistID` 是曲库按第一位歌手算好的身份, 与艺人页、听歌排行同一套归一口径。
    public mutating func artistKey(artistName: String?, artistID: String?) -> String? {
        guard let artistID, !artistID.isEmpty,
              let artistName,
              !artistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let isPlaceholder = placeholderByName[artistName] ?? PlaceholderArtistPolicy.isPlaceholder(artistName)
        placeholderByName[artistName] = isPlaceholder
        return isPlaceholder ? nil : artistID
    }
}

/// 加权用的播放次数。一首歌的次数取本机听歌记录与音乐服务器记下的较大者:
/// 两边多半记的是同一批播放(本机播放也会上报给服务器), 相加会重复计;
/// 歌手的次数是名下各首歌这个较大者之和。
public struct ShufflePlayCounts: Sendable {
    public static let empty = ShufflePlayCounts(localCounts: [:], countedSongs: [])

    private let localCounts: [String: Int]
    private let artistTotals: [String: Int]
    private let songIndex: ShufflePlayCountIndex?
    private let artistExcess: ShufflePlayCountIndex?

    /// - Parameters:
    ///   - localCounts: 本机记录里每首歌的播放次数。
    ///   - countedSongs: 用来累计歌手次数的歌, 即本机或服务器上有过播放的那些;
    ///     同一首出现多次只算一次。
    ///   - songIndex: 上次生成的本地次数快照。存在时 localCounts 只传入快照后有新播放的歌的最新总数。
    ///   - artistExcess: 与快照对应的本机播放次数超出服务器的部分，已经按歌手汇总。
    public init(
        localCounts: [String: Int], countedSongs: [ShuffleCandidate],
        songIndex: ShufflePlayCountIndex? = nil, artistExcess: ShufflePlayCountIndex? = nil
    ) {
        self.localCounts = localCounts
        self.songIndex = songIndex
        self.artistExcess = artistExcess
        var totals: [String: Int] = [:]
        var seen = Set<String>()
        for song in countedSongs where seen.insert(song.songID).inserted {
            guard let key = song.artistKey else { continue }
            var value = song.serverPlayCount
            if let local = localCounts[song.songID], local > value {
                let included = artistExcess == nil ? 0 : (songIndex?[song.songID] ?? 0)
                value = Self.saturatingSum(value, max(0, local - max(included, value)))
            }
            totals[key] = Self.saturatingSum(totals[key] ?? 0, value)
        }
        self.artistTotals = totals
    }

    public func songPlayCount(_ candidate: ShuffleCandidate) -> Int {
        max(0, localCounts[candidate.songID] ?? songIndex?[candidate.songID] ?? 0, candidate.serverPlayCount)
    }

    /// 歌手的累计次数; 认不出歌手的歌用它自己的次数。
    public func artistPlayCount(_ candidate: ShuffleCandidate) -> Int {
        let own = songPlayCount(candidate)
        guard let key = candidate.artistKey else { return own }
        // 这首歌不在累计名单里(刚入库、刚有服务器次数)时, 歌手至少有它这几次。
        return max(Self.saturatingSum(artistTotals[key] ?? 0, artistExcess?[key] ?? 0), own)
    }

    private static func saturatingSum(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }
}

/// 按偏好加权的随机排列(Efraimidis–Spirakis): 每个元素抽一个 (0, 1) 间的随机数 u,
/// 以 u^(1/w) 为键从大到小排。任意两首里权重 a 的排在权重 b 前面的概率是 a / (a + b),
/// 所以仍然是随机、每首都在, 只是权重大的更常排在前面。
public enum WeightedShufflePolicy {
    /// 一首歌在这一档偏好下的权重, 始终是有限正数。
    /// - 歌: 次数开方后平滑压缩。25 次的权重是未听过的 3 倍，极端次数也不超过 5 倍，
    ///   避免少数歌反复排在最前，刚听过的歌仍能靠近期降权让位。少听优先取倒数。
    /// - 歌手: 名下次数相加后差距大得多, 取平方根, 免得前几位常听歌手把一整轮占满。
    public static func weight(playCount: Int, preference: ShufflePreference) -> Double {
        let plays = Double(max(0, playCount))
        switch preference {
        case .uniform: return 1
        case .frequentSongs, .rareSongs:
            let root = plays.squareRoot()
            let boost = 1 + 4 * root / (root + 5)
            return preference == .frequentSongs ? boost : 1 / boost
        case .frequentArtists: return (1 + plays).squareRoot()
        case .rareArtists: return 1 / (1 + plays).squareRoot()
        }
    }

    /// 找不到这首歌的信息时按没有播放过算。
    public static func weight(
        of candidate: ShuffleCandidate?,
        preference: ShufflePreference,
        counts: ShufflePlayCounts
    ) -> Double {
        guard preference != .uniform else { return 1 }
        guard let candidate else { return weight(playCount: 0, preference: preference) }
        let plays = preference.weighsArtists
            ? counts.artistPlayCount(candidate)
            : counts.songPlayCount(candidate)
        return weight(playCount: plays, preference: preference)
    }

    /// 按偏好排好的随机顺序。`.uniform` 就是 `shuffled(using:)`, 与原来一模一样。
    public static func shuffled<Element, G: RandomNumberGenerator>(
        _ elements: [Element],
        preference: ShufflePreference,
        counts: ShufflePlayCounts,
        candidate: (Element) -> ShuffleCandidate?,
        using generator: inout G
    ) -> [Element] {
        guard preference != .uniform else { return elements.shuffled(using: &generator) }
        return shuffled(
            elements,
            weight: { weight(of: candidate($0), preference: preference, counts: counts) },
            using: &generator
        )
    }

    public static func shuffled<Element>(
        _ elements: [Element],
        preference: ShufflePreference,
        counts: ShufflePlayCounts,
        candidate: (Element) -> ShuffleCandidate?
    ) -> [Element] {
        var generator = SystemRandomNumberGenerator()
        return shuffled(elements, preference: preference, counts: counts, candidate: candidate, using: &generator)
    }

    /// 通用的加权随机排列。权重是 0、负数或 NaN 的排在所有正权重之后, 正无穷排在最前,
    /// 同一类里仍是随机次序; 极小或极大的权重不会让键下溢、上溢成同一个值而失去随机性。
    public static func shuffled<Element, G: RandomNumberGenerator>(
        _ elements: [Element],
        weight: (Element) -> Double,
        using generator: inout G
    ) -> [Element] {
        guard elements.count > 1 else { return elements }
        var keys: [Key] = []
        keys.reserveCapacity(elements.count)
        for (index, element) in elements.enumerated() {
            let w = weight(element)
            let u = unitInterval(using: &generator)
            let tiebreak = generator.next()
            if w.isNaN || w <= 0 {
                keys.append(Key(tier: 2, value: u, tiebreak: tiebreak, index: index))
            } else if w.isInfinite {
                keys.append(Key(tier: 0, value: u, tiebreak: tiebreak, index: index))
            } else {
                // ln(u^(1/w)) = ln(u) / w, 同样的次序, 但不会因 1/w 太大而下溢成 0。
                keys.append(Key(tier: 1, value: log(u) / w, tiebreak: tiebreak, index: index))
            }
        }
        keys.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            if lhs.tiebreak != rhs.tiebreak { return lhs.tiebreak < rhs.tiebreak }
            return lhs.index < rhs.index
        }
        return keys.map { elements[$0.index] }
    }

    private struct Key {
        let tier: UInt8
        let value: Double
        let tiebreak: UInt64
        let index: Int
    }

    /// 开区间 (0, 1) 上的均匀随机数: u 取到 0 时 ln(u) 是负无穷, 和极小权重混在一起。
    private static func unitInterval<G: RandomNumberGenerator>(using generator: inout G) -> Double {
        (Double(generator.next() >> 11) + 0.5) * 0x1p-53
    }
}

/// Recent playback timestamps used to suppress recently heard songs and artists
/// during shuffle weighting, breaking the "same favorites every day" loop.
public struct SmartShuffleRecency: Sendable, Equatable {
    public static let songHorizonSeconds: TimeInterval = 14 * 24 * 3600
    public static let artistHorizonSeconds: TimeInterval = 12 * 3600
    public static let empty = SmartShuffleRecency()

    public let songLastPlayedAt: [String: TimeInterval]
    public let artistLastPlayedAt: [String: TimeInterval]
    public let referenceTimestamp: TimeInterval

    public init(
        songLastPlayedAt: [String: TimeInterval] = [:],
        artistLastPlayedAt: [String: TimeInterval] = [:],
        referenceTimestamp: TimeInterval = 0
    ) {
        self.songLastPlayedAt = songLastPlayedAt
        self.artistLastPlayedAt = artistLastPlayedAt
        self.referenceTimestamp = referenceTimestamp
    }

    /// Builds a bounded recency table retaining only events within the active
    /// decay horizons relative to `referenceTimestamp`.
    public init(
        events: [(songID: String, artistKey: String?, playedAt: TimeInterval)],
        referenceTimestamp: TimeInterval
    ) {
        var songs: [String: TimeInterval] = [:]
        var artists: [String: TimeInterval] = [:]
        let songCutoff = referenceTimestamp - Self.songHorizonSeconds
        let artistCutoff = referenceTimestamp - Self.artistHorizonSeconds
        let futureSlack = referenceTimestamp + 300
        for event in events {
            guard event.playedAt.isFinite, event.playedAt <= futureSlack else { continue }
            if event.playedAt > songCutoff {
                if let existing = songs[event.songID] {
                    if event.playedAt > existing { songs[event.songID] = event.playedAt }
                } else {
                    songs[event.songID] = event.playedAt
                }
            }
            if event.playedAt > artistCutoff, let artistKey = event.artistKey, !artistKey.isEmpty {
                if let existing = artists[artistKey] {
                    if event.playedAt > existing { artists[artistKey] = event.playedAt }
                } else {
                    artists[artistKey] = event.playedAt
                }
            }
        }
        self.songLastPlayedAt = songs
        self.artistLastPlayedAt = artists
        self.referenceTimestamp = referenceTimestamp
    }

    public var isEmpty: Bool {
        songLastPlayedAt.isEmpty && artistLastPlayedAt.isEmpty
    }

    public func songMultiplier(songID: String) -> Double {
        guard let lastPlayed = songLastPlayedAt[songID] else { return 1.0 }
        let age = max(0, referenceTimestamp - lastPlayed)
        if age < 6 * 3600 { return 0.08 }
        if age < 24 * 3600 { return 0.25 }
        if age < 7 * 24 * 3600 { return 0.55 }
        if age < Self.songHorizonSeconds { return 0.80 }
        return 1.0
    }

    public func artistMultiplier(artistKey: String?) -> Double {
        guard let artistKey, !artistKey.isEmpty,
              let lastPlayed = artistLastPlayedAt[artistKey] else { return 1.0 }
        let age = max(0, referenceTimestamp - lastPlayed)
        if age < 2 * 3600 { return 0.40 }
        if age < Self.artistHorizonSeconds { return 0.70 }
        return 1.0
    }

    public func multiplier(songID: String, artistKey: String?) -> Double {
        songMultiplier(songID: songID) * artistMultiplier(artistKey: artistKey)
    }
}

/// Implicit metadata and listening signals applied on top of weighted
/// `ShufflePreference` modes without requiring extra settings or I/O.
public struct SmartShuffleSignals: Sendable {
    public static let oversizedAlbumThreshold = 12
    public static let albumDampeningExponent = 0.35
    public static let likedBoostMultiplier = 1.35
    public static let empty = SmartShuffleSignals()

    public var recency: SmartShuffleRecency
    public var oversizedAlbumTrackCounts: [String: Int]
    private let isLikedLookup: (@Sendable (String) -> Bool)?

    public init(
        recency: SmartShuffleRecency = .empty,
        isLiked: (@Sendable (String) -> Bool)? = nil,
        oversizedAlbumTrackCounts: [String: Int] = [:]
    ) {
        self.recency = recency
        self.isLikedLookup = isLiked
        self.oversizedAlbumTrackCounts = oversizedAlbumTrackCounts
    }

    public var hasAnySignals: Bool {
        !recency.isEmpty || isLikedLookup != nil || !oversizedAlbumTrackCounts.isEmpty
    }

    public func isLiked(_ songID: String) -> Bool {
        isLikedLookup?(songID) ?? false
    }

    /// Sub-linear dampening for large compilations, box sets, and OSTs so a
    /// 100-track release does not dominate a mixed-library shuffle.
    public static func albumSizeMultiplier(trackCount: Int) -> Double {
        guard trackCount > oversizedAlbumThreshold else { return 1.0 }
        return pow(Double(oversizedAlbumThreshold) / Double(trackCount), albumDampeningExponent)
    }

    public func multiplier(
        songID: String,
        artistKey: String?,
        albumID: String?,
        preference: ShufflePreference
    ) -> Double {
        guard preference != .uniform else { return 1.0 }
        var factor = recency.multiplier(songID: songID, artistKey: artistKey)
        if let albumID, !albumID.isEmpty, let trackCount = oversizedAlbumTrackCounts[albumID] {
            factor *= Self.albumSizeMultiplier(trackCount: trackCount)
        }
        if preference != .rareSongs && preference != .rareArtists && isLiked(songID) {
            factor *= Self.likedBoostMultiplier
        }
        return factor.isFinite && factor > 0 ? factor : 1.0
    }
}

/// Zero-I/O metadata projection of a track used for anti-clumping, session skip
/// steering, and smooth transition scoring.
public struct SmartShuffleTrackDescriptor: Sendable, Hashable {
    public var songID: String
    public var artistKey: String?
    public var albumKey: String?
    public var genreKey: String?
    public var year: Int?
    /// Already-stored ReplayGain track gain in dB; nil when untagged. Never triggers audio analysis.
    public var loudnessDB: Double?

    public init(
        songID: String,
        artistKey: String? = nil,
        albumKey: String? = nil,
        genreKey: String? = nil,
        year: Int? = nil,
        loudnessDB: Double? = nil
    ) {
        self.songID = songID
        self.artistKey = artistKey
        self.albumKey = albumKey
        self.genreKey = genreKey
        self.year = year
        self.loudnessDB = loudnessDB
    }

    public static func make(
        from song: Song,
        resolver: inout ShuffleArtistKeyResolver
    ) -> SmartShuffleTrackDescriptor {
        let resolvedArtist = resolver.artistKey(artistName: song.artistName, artistID: song.artistID)
            ?? fallbackArtistKey(artistName: song.artistName)
        let resolvedAlbum = normalizedAlbumKey(albumID: song.albumID, albumTitle: song.albumTitle)
        let resolvedGenre = normalizedGenreKey(song.genre)
        let resolvedYear = song.year.flatMap { (1900...2100).contains($0) ? $0 : nil }
        let resolvedLoudness = song.replayGainTrackGain.flatMap {
            $0.isFinite && (-40.0...40.0).contains($0) ? $0 : nil
        }
        return SmartShuffleTrackDescriptor(
            songID: song.id,
            artistKey: resolvedArtist,
            albumKey: resolvedAlbum,
            genreKey: resolvedGenre,
            year: resolvedYear,
            loudnessDB: resolvedLoudness
        )
    }

    private static let placeholderGenres: Set<String> = [
        "unknown", "other", "none", "misc", "music",
    ]

    private static func fallbackArtistKey(artistName: String?) -> String? {
        guard let trimmed = artistName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !PlaceholderArtistPolicy.isPlaceholder(trimmed) else { return nil }
        return "name:" + trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func normalizedAlbumKey(albumID: String?, albumTitle: String?) -> String? {
        if let albumID = albumID?.trimmingCharacters(in: .whitespacesAndNewlines), !albumID.isEmpty {
            return "id:" + albumID
        }
        if let title = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return "title:" + title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        return nil
    }

    private static func normalizedGenreKey(_ genre: String?) -> String? {
        guard let primary = GenreTagValues.primary(in: genre)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !primary.isEmpty,
              !PlaceholderArtistPolicy.isPlaceholder(primary) else { return nil }
        let folded = primary.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return placeholderGenres.contains(folded) ? nil : folded
    }
}

/// Ephemeral in-session early-skip signals used to gently steer the remaining
/// shuffle queue away from artists, albums, or repeated genres the listener
/// just skipped. Never persisted across queue sessions.
public struct SmartShuffleSessionFeedback: Sendable, Equatable {
    public struct SkipSignal: Sendable, Hashable {
        public let artistKey: String?
        public let albumKey: String?
        public let genreKey: String?

        public init(artistKey: String?, albumKey: String?, genreKey: String?) {
            self.artistKey = artistKey
            self.albumKey = albumKey
            self.genreKey = genreKey
        }
    }

    public static let maxEntries = 32
    public static let earlySkipMaxSeconds: Double = 20
    public static let earlySkipMaxProgress: Double = 0.35
    public static let minimumDurationForSkipRatio: Double = 15
    public static let empty = SmartShuffleSessionFeedback()

    public private(set) var signals: [SkipSignal] = []

    public init(signals: [SkipSignal] = []) {
        if signals.count > Self.maxEntries {
            self.signals = Array(signals.suffix(Self.maxEntries))
        } else {
            self.signals = signals
        }
    }

    public var isEmpty: Bool { signals.isEmpty }

    /// Classifies a manual forward skip as an early rejection signal.
    /// Very short tracks (< 15s, such as interludes/skits) are ignored.
    public static func isEarlySkip(listenedSeconds: Double, duration: Double) -> Bool {
        guard listenedSeconds.isFinite, listenedSeconds >= 0 else { return false }
        if duration.isFinite, duration > 0 {
            guard duration >= minimumDurationForSkipRatio else { return false }
            return listenedSeconds < earlySkipMaxSeconds
                && (listenedSeconds / duration) < earlySkipMaxProgress
        }
        return listenedSeconds < earlySkipMaxSeconds
    }

    public mutating func recordEarlySkip(_ descriptor: SmartShuffleTrackDescriptor) {
        guard descriptor.artistKey != nil || descriptor.albumKey != nil || descriptor.genreKey != nil else { return }
        signals.append(SkipSignal(
            artistKey: descriptor.artistKey,
            albumKey: descriptor.albumKey,
            genreKey: descriptor.genreKey
        ))
        if signals.count > Self.maxEntries {
            signals.removeFirst(signals.count - Self.maxEntries)
        }
    }

    public func penalty(for descriptor: SmartShuffleTrackDescriptor) -> Double {
        guard !signals.isEmpty else { return 0 }
        var artistSkips = 0
        var albumSkips = 0
        var genreSkips = 0
        for signal in signals {
            if let key = descriptor.artistKey, signal.artistKey == key { artistSkips += 1 }
            if let key = descriptor.albumKey, signal.albumKey == key { albumSkips += 1 }
            if let key = descriptor.genreKey, signal.genreKey == key { genreSkips += 1 }
        }
        var total = 0.0
        if artistSkips > 0 { total -= 4.5 * Double(min(artistSkips, 3)) }
        if albumSkips > 0 { total -= 4.0 * Double(min(albumSkips, 3)) }
        if genreSkips >= 2 { total -= 2.0 * Double(min(genreSkips - 1, 3)) }
        return total
    }
}

/// Deterministic post-shuffle window arrangement combining artist/album
/// anti-clumping, in-session early-skip steering, and zero-I/O metadata flow
/// continuity while keeping `ShuffleLinkGraph` chains intact.
public enum SmartShufflePolicy {
    public static let defaultLookahead = 24
    /// Maximum upcoming window arranged in one pass, matching `QueueWindowPolicy.windowLimit`
    /// and staying well below `LibraryScale.maxMaterializedRows` (5,000).
    public static let defaultMaxArrangedCount = 1_000
    public static let historySeedWindow = 8
    private static let artistHistoryWindow = 6
    private static let albumHistoryWindow = historySeedWindow

    public static func arrange<Element>(
        _ elements: [Element],
        preservingLeadingCount: Int = 0,
        linkGraph: ShuffleLinkGraph = .empty,
        previousContext: SmartShuffleTrackDescriptor? = nil,
        feedback: SmartShuffleSessionFeedback = .empty,
        lookahead: Int = defaultLookahead,
        maxArrangedCount: Int = defaultMaxArrangedCount,
        descriptor: (Element) -> SmartShuffleTrackDescriptor?
    ) -> [Element] {
        let clampedFrozen = max(0, min(preservingLeadingCount, elements.count))
        guard maxArrangedCount > 1, elements.count - clampedFrozen > 1 else { return elements }

        var cachedDescriptors: [Int: SmartShuffleTrackDescriptor?] = [:]
        func descriptorAt(_ index: Int) -> SmartShuffleTrackDescriptor? {
            if let hit = cachedDescriptors[index] { return hit }
            let computed = descriptor(elements[index])
            cachedDescriptors[index] = computed
            return computed
        }

        var effectiveFrozen = clampedFrozen
        if !linkGraph.isEmpty, effectiveFrozen > 0 {
            while effectiveFrozen < elements.count,
                  let prevID = descriptorAt(effectiveFrozen - 1)?.songID,
                  let nextID = descriptorAt(effectiveFrozen)?.songID,
                  linkGraph.isLinked(prevID, to: nextID) {
                effectiveFrozen += 1
            }
        }
        guard elements.count - effectiveFrozen > 1 else { return elements }

        var arrangeEnd = min(elements.count, effectiveFrozen + maxArrangedCount)
        if !linkGraph.isEmpty, arrangeEnd < elements.count, arrangeEnd > effectiveFrozen {
            while arrangeEnd < elements.count,
                  let prevID = descriptorAt(arrangeEnd - 1)?.songID,
                  let nextID = descriptorAt(arrangeEnd)?.songID,
                  linkGraph.isLinked(prevID, to: nextID) {
                arrangeEnd += 1
            }
        }
        guard arrangeEnd - effectiveFrozen > 1 else { return elements }

        let windowBase = max(0, effectiveFrozen - albumHistoryWindow)
        let windowCount = arrangeEnd - windowBase
        var descriptors: [SmartShuffleTrackDescriptor?] = []
        descriptors.reserveCapacity(windowCount)
        for idx in windowBase..<arrangeEnd {
            descriptors.append(descriptorAt(idx))
        }

        var interner = KeyInterner()
        let interned = descriptors.map { $0.map { interner.intern($0) } }
        let localFrozen = effectiveFrozen - windowBase
        let blocks = buildBlocks(
            from: localFrozen,
            count: windowCount,
            descriptors: descriptors,
            interned: interned,
            linkGraph: linkGraph
        )
        guard blocks.count > 1 else { return elements }

        var state = ArrangementState(
            artistCapacity: interner.artistCount + 1,
            albumCapacity: interner.albumCount + 1
        )
        if let previousContext {
            state.record(interner.intern(previousContext))
        }
        for localIdx in 0..<localFrozen {
            state.record(interned[localIdx])
        }
        for localIdx in localFrozen..<windowCount {
            state.addRemaining(interned[localIdx])
        }

        let feedbackPenalties: [Double]
        if feedback.isEmpty {
            feedbackPenalties = []
        } else {
            feedbackPenalties = blocks.map { block in
                guard let head = descriptors[block.start] else { return 0 }
                return feedback.penalty(for: head)
            }
        }

        let blockCount = blocks.count
        var prevLink = [Int](repeating: -1, count: blockCount)
        var nextLink = [Int](repeating: -1, count: blockCount)
        for idx in 0..<blockCount {
            prevLink[idx] = idx - 1
            nextLink[idx] = idx + 1 < blockCount ? idx + 1 : -1
        }
        var listHead = 0
        let maxProbe = max(1, lookahead)

        var result: [Element] = []
        result.reserveCapacity(elements.count)
        if effectiveFrozen > 0 {
            result.append(contentsOf: elements[..<effectiveFrozen])
        }

        for _ in 0..<blockCount {
            var bestNode = listHead
            var bestScore = -Double.infinity
            var cursor = listHead
            var offset = 0
            while cursor != -1 && offset < maxProbe {
                let candidate = blocks[cursor].head
                let skipPenalty = feedbackPenalties.isEmpty ? 0 : feedbackPenalties[cursor]
                let score = scoreCandidate(
                    candidate,
                    offset: offset,
                    skipPenalty: skipPenalty,
                    state: state
                )
                if score > bestScore {
                    bestScore = score
                    bestNode = cursor
                }
                cursor = nextLink[cursor]
                offset += 1
            }

            let prevNode = prevLink[bestNode]
            let nextNode = nextLink[bestNode]
            if prevNode != -1 {
                nextLink[prevNode] = nextNode
            } else {
                listHead = nextNode
            }
            if nextNode != -1 {
                prevLink[nextNode] = prevNode
            }

            let chosen = blocks[bestNode]
            let end = chosen.start + chosen.count
            for localIdx in chosen.start..<end {
                result.append(elements[windowBase + localIdx])
                state.consumeRemaining(interned[localIdx])
                state.record(interned[localIdx])
            }
        }

        if arrangeEnd < elements.count {
            result.append(contentsOf: elements[arrangeEnd...])
        }

        return result
    }

    private struct InternedDescriptor {
        let artist: Int32
        let album: Int32
        let genre: Int32
        let year: Int?
        let loudnessDB: Double?
    }

    private struct KeyInterner {
        private var artistIDs: [String: Int32] = [:]
        private var albumIDs: [String: Int32] = [:]
        private var genreIDs: [String: Int32] = [:]

        var artistCount: Int { artistIDs.count }
        var albumCount: Int { albumIDs.count }

        mutating func intern(_ descriptor: SmartShuffleTrackDescriptor) -> InternedDescriptor {
            InternedDescriptor(
                artist: intern(descriptor.artistKey, into: &artistIDs),
                album: intern(descriptor.albumKey, into: &albumIDs),
                genre: intern(descriptor.genreKey, into: &genreIDs),
                year: descriptor.year,
                loudnessDB: descriptor.loudnessDB
            )
        }

        private func intern(_ value: String?, into table: inout [String: Int32]) -> Int32 {
            guard let value, !value.isEmpty else { return 0 }
            if let existing = table[value] { return existing }
            let next = Int32(table.count + 1)
            table[value] = next
            return next
        }
    }

    private struct Block {
        let start: Int
        let count: Int
        let head: InternedDescriptor?
    }

    private struct ArrangementState {
        var recentArtists: [Int32] = []
        var recentAlbums: [Int32] = []
        var lastDescriptor: InternedDescriptor?
        var consecutiveGenre: Int32 = 0
        var consecutiveGenreCount = 0
        var remainingTracks = 0
        var artistRemaining: [Int]
        var albumRemaining: [Int]

        init(artistCapacity: Int, albumCapacity: Int) {
            self.artistRemaining = [Int](repeating: 0, count: max(1, artistCapacity))
            self.albumRemaining = [Int](repeating: 0, count: max(1, albumCapacity))
        }

        mutating func addRemaining(_ descriptor: InternedDescriptor?) {
            remainingTracks += 1
            guard let descriptor else { return }
            let a = Int(descriptor.artist)
            if a > 0 && a < artistRemaining.count { artistRemaining[a] += 1 }
            let al = Int(descriptor.album)
            if al > 0 && al < albumRemaining.count { albumRemaining[al] += 1 }
        }

        mutating func consumeRemaining(_ descriptor: InternedDescriptor?) {
            if remainingTracks > 0 { remainingTracks -= 1 }
            guard let descriptor else { return }
            let a = Int(descriptor.artist)
            if a > 0 && a < artistRemaining.count && artistRemaining[a] > 0 { artistRemaining[a] -= 1 }
            let al = Int(descriptor.album)
            if al > 0 && al < albumRemaining.count && albumRemaining[al] > 0 { albumRemaining[al] -= 1 }
        }

        func artistRemainingShare(_ artist: Int32) -> Double {
            let a = Int(artist)
            guard a > 0, a < artistRemaining.count, remainingTracks > 0 else { return 0 }
            return Double(artistRemaining[a]) / Double(remainingTracks)
        }

        func albumRemainingShare(_ album: Int32) -> Double {
            let al = Int(album)
            guard al > 0, al < albumRemaining.count, remainingTracks > 0 else { return 0 }
            return Double(albumRemaining[al]) / Double(remainingTracks)
        }

        mutating func record(_ descriptor: InternedDescriptor?) {
            lastDescriptor = descriptor
            guard let descriptor else {
                consecutiveGenre = 0
                consecutiveGenreCount = 0
                return
            }
            if descriptor.artist != 0 {
                recentArtists.append(descriptor.artist)
                if recentArtists.count > artistHistoryWindow {
                    recentArtists.removeFirst(recentArtists.count - artistHistoryWindow)
                }
            }
            if descriptor.album != 0 {
                recentAlbums.append(descriptor.album)
                if recentAlbums.count > albumHistoryWindow {
                    recentAlbums.removeFirst(recentAlbums.count - albumHistoryWindow)
                }
            }
            if descriptor.genre != 0 {
                if descriptor.genre == consecutiveGenre {
                    consecutiveGenreCount += 1
                } else {
                    consecutiveGenre = descriptor.genre
                    consecutiveGenreCount = 1
                }
            } else {
                consecutiveGenre = 0
                consecutiveGenreCount = 0
            }
        }

        func artistDistance(_ artist: Int32) -> Int? {
            guard artist != 0 else { return nil }
            for step in 0..<recentArtists.count {
                if recentArtists[recentArtists.count - 1 - step] == artist {
                    return step + 1
                }
            }
            return nil
        }

        func albumDistance(_ album: Int32) -> Int? {
            guard album != 0 else { return nil }
            for step in 0..<recentAlbums.count {
                if recentAlbums[recentAlbums.count - 1 - step] == album {
                    return step + 1
                }
            }
            return nil
        }
    }

    private static func buildBlocks(
        from start: Int,
        count: Int,
        descriptors: [SmartShuffleTrackDescriptor?],
        interned: [InternedDescriptor?],
        linkGraph: ShuffleLinkGraph
    ) -> [Block] {
        var blocks: [Block] = []
        blocks.reserveCapacity(count - start)
        if linkGraph.isEmpty {
            for idx in start..<count {
                blocks.append(Block(start: idx, count: 1, head: interned[idx]))
            }
            return blocks
        }
        var idx = start
        while idx < count {
            var end = idx + 1
            while end < count,
                  let prevID = descriptors[end - 1]?.songID,
                  let nextID = descriptors[end]?.songID,
                  linkGraph.isLinked(prevID, to: nextID) {
                end += 1
            }
            blocks.append(Block(start: idx, count: end - idx, head: interned[idx]))
            idx = end
        }
        return blocks
    }

    private static func scoreCandidate(
        _ candidate: InternedDescriptor?,
        offset: Int,
        skipPenalty: Double,
        state: ArrangementState
    ) -> Double {
        var score = -Double(offset) * 0.12 + skipPenalty
        guard let candidate else { return score }

        let artistDist = state.artistDistance(candidate.artist)
        if let artistDist {
            switch artistDist {
            case 1: score -= 12.0
            case 2: score -= 6.0
            case 3: score -= 3.5
            default: score -= 1.5
            }
        }

        let albumDist = state.albumDistance(candidate.album)
        if let albumDist {
            switch albumDist {
            case 1: score -= 10.0
            case 2, 3, 4: score -= 5.0
            default: score -= 2.0
            }
        }

        // Proportional remaining-share urgency prevents a high-share artist or album
        // from being starved early and dumped in a consecutive block at the tail.
        if skipPenalty == 0 {
            if artistDist == nil || artistDist! >= 2 {
                let share = state.artistRemainingShare(candidate.artist)
                if share > 0.15 {
                    score += min(10.0, (share - 0.15) * 24.0)
                }
                if share >= 0.45 {
                    score += 6.0
                }
            }
            if albumDist == nil || albumDist! >= 2 {
                let share = state.albumRemainingShare(candidate.album)
                if share > 0.20 {
                    score += min(6.0, (share - 0.20) * 14.0)
                }
            }
        }

        let allowsFlow = (artistDist == nil || artistDist! > 2)
            && (albumDist == nil || albumDist! > 2)
        if allowsFlow, let previous = state.lastDescriptor {
            if candidate.genre != 0, previous.genre != 0, candidate.genre == previous.genre {
                if state.consecutiveGenreCount < 3 {
                    score += 0.85
                } else if state.consecutiveGenreCount >= 4 {
                    score -= 0.60
                }
            }
            if let year = candidate.year, let prevYear = previous.year {
                let gap = abs(year - prevYear)
                if gap <= 5 {
                    score += 0.35
                } else if gap <= 12 {
                    score += 0.15
                } else if gap >= 30 {
                    score -= 0.20
                }
            }
            if let loudness = candidate.loudnessDB, let prevLoudness = previous.loudnessDB {
                let diff = abs(loudness - prevLoudness)
                if diff <= 3.0 {
                    score += 0.35
                } else if diff >= 9.0 {
                    score -= 0.30
                }
            }
        }

        return score
    }
}
