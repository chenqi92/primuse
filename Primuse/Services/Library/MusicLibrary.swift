import Foundation
import PrimuseKit
import CryptoKit
import GRDB
import os
#if os(iOS)
import UIKit
#endif

struct PlaylistBrowseArtworkAccumulator {
    private struct RankedCandidate {
        let song: Song
        let hasArtworkReference: Bool
        let rank: UInt64
        let identity: String
    }

    private let limit: Int
    private let seed: UInt64
    private var rankedCandidates: [RankedCandidate] = []
    private(set) var visibleCount = 0

    init(playlistID: String, limit: Int) {
        self.limit = max(0, limit)
        self.seed = Self.stableHash(playlistID)
        rankedCandidates.reserveCapacity(self.limit)
    }

    mutating func consider(_ song: Song) {
        visibleCount += 1
        guard limit > 0 else { return }
        let artworkReference = song.coverArtFileName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = [
            song.id,
            artworkReference ?? "",
            song.sourceID,
            song.filePath,
        ].joined(separator: "\u{1F}")
        let candidate = RankedCandidate(
            song: song,
            hasArtworkReference: artworkReference?.isEmpty == false,
            rank: Self.stableHash(identity, startingAt: seed),
            identity: identity
        )
        if rankedCandidates.count < limit {
            rankedCandidates.append(candidate)
            rankedCandidates.sort(by: Self.precedes)
        } else if let last = rankedCandidates.last, Self.precedes(candidate, last) {
            rankedCandidates[rankedCandidates.count - 1] = candidate
            rankedCandidates.sort(by: Self.precedes)
        }
    }

    var artworkCandidates: [Song] { rankedCandidates.map(\.song) }

    private static func precedes(_ lhs: RankedCandidate, _ rhs: RankedCandidate) -> Bool {
        if lhs.hasArtworkReference != rhs.hasArtworkReference {
            return lhs.hasArtworkReference
        }
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        return lhs.identity < rhs.identity
    }

    private static func stableHash(
        _ value: String,
        startingAt initialHash: UInt64 = 14_695_981_039_346_656_037
    ) -> UInt64 {
        var hash = initialHash
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }
}

/// Observation's Equatable fast path is counterproductive for large model
/// arrays: comparing two `[Song]` values also compares lyricsText. Publishing
/// an immutable reference keeps the same observation semantics while making
/// the pre-notification check an O(1) identity change.
/// Two arrays backed by the same buffer. Without disabled sources the visible
/// array is the library array itself; a patch then makes one copy and both
/// take it, instead of each being copied separately.
fileprivate func sharesStorage<Element>(_ lhs: [Element], _ rhs: [Element]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return lhs.withUnsafeBufferPointer { left in
        rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
    }
}

@MainActor
@Observable
final class LibrarySourceSongListState {
    @ObservationIgnored private let resolveSongs: () -> [Song]
    // crash-pattern: allow song-id-collection-property 单次替换通知里的变动歌曲 id
    @ObservationIgnored private(set) var replacedSongIDs: Set<String> = []
    private(set) var version = SongListSnapshotVersion(collectionRevision: 0, replacementToken: UUID())
    private(set) var sortInvalidationRevision: UInt64 = 0

    init(resolveSongs: @escaping () -> [Song]) {
        self.resolveSongs = resolveSongs
    }
}

extension LibrarySourceSongListState {
    var songs: [Song] {
        _ = version
        return resolveSongs()
    }

    func publish(replacedIDs: Set<String>?, invalidatesSort: Bool = false) {
        replacedSongIDs = replacedIDs ?? []
        version = SongListSnapshotVersion(
            collectionRevision: version.collectionRevision &+ (replacedIDs == nil ? 1 : 0),
            replacementToken: UUID()
        )
        if invalidatesSort { sortInvalidationRevision &+= 1 }
    }
}

private final class LibraryMemoryPressureObservation: @unchecked Sendable {
    private let token: NSObjectProtocol

    init(_ handler: @escaping @Sendable () -> Void) {
        token = NotificationCenter.default.addObserver(forName: .primuseMemoryPressure,
                                                       object: nil, queue: .main) { _ in handler() }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

@MainActor
final class CoalescedLibraryCacheWriter {
    private var pending: (@Sendable () async -> Void)?
    private(set) var task: Task<Void, Never>?

    func schedule(_ operation: @escaping @Sendable () async -> Void) {
        let displaced = pending
        pending = operation
        if let displaced {
        }
        guard task == nil else { return }
        task = Task { [weak self] in
            while let operation = self?.pending {
                self?.pending = nil
                await operation()
            }
            self?.task = nil
        }
    }

    func flush() async { await task?.value }
}

enum DeferredLibrarySnapshotWork {
    static func schedule<Snapshot: Sendable>(
        after previous: Task<Void, Never>?,
        capture: @escaping @MainActor @Sendable () -> Snapshot?,
        perform: @escaping @Sendable (Snapshot) async -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            _ = await previous?.value
            guard !Task.isCancelled, let snapshot = await capture(), !Task.isCancelled else { return }
            await perform(snapshot)
        }
    }
}

// `LibrarySearchMatchKind` 与文本匹配(`LibrarySearchTextMatcher`)在 PrimuseKit 里。

struct LibrarySearchResult: Identifiable, Sendable {
    let song: Song
    let matchKind: LibrarySearchMatchKind
    let score: Int
    let lyricSnippet: String?
    let lyricTimestamp: TimeInterval?

    var id: String { song.id }
}

private typealias LibrarySearchMatcher = LibrarySearchTextMatcher

/// 字面查找(歌词)时读过的歌词文本。只是备忘:放掉后下次照样从歌词文件读,结果不变。
/// 跨次查找留着,所以有上限:歌词正文合计超过 `maximumCharacters` 个字符、或记下的
/// 「没有歌词」超过 `maximumMissingKeys` 条时,先整份清空再记新的。
struct LibrarySearchCache: Sendable {
    private(set) var lyricsTextByKey: [String: String] = [:]
    private(set) var lyricsLinesByKey: [String: [LyricLine]] = [:]
    private(set) var missingLyricsKeys: Set<String> = []
    private var characterCount = 0

    static let maximumCharacters = 4_000_000
    static let maximumMissingKeys = 50_000

    mutating func storeText(_ text: String, for key: String) {
        makeRoom(for: text.utf16.count)
        lyricsTextByKey[key] = text
    }

    mutating func storeLines(_ lines: [LyricLine], for key: String) {
        makeRoom(for: lines.reduce(0) { $0 + $1.text.utf16.count })
        lyricsLinesByKey[key] = lines
    }

    mutating func storeMissing(_ key: String) {
        if missingLyricsKeys.count >= Self.maximumMissingKeys { missingLyricsKeys.removeAll() }
        missingLyricsKeys.insert(key)
    }

    private mutating func makeRoom(for characters: Int) {
        if characterCount + characters > Self.maximumCharacters {
            lyricsTextByKey.removeAll()
            lyricsLinesByKey.removeAll()
            characterCount = 0
        }
        characterCount += characters
    }
}

struct LibrarySearchOutput: Sendable {
    var songResults: [LibrarySearchResult]
    var albumResults: [Album]
    var cache: LibrarySearchCache
}

private func librarySearchableArtistText(_ song: Song) -> String {
    let nativeNames = song.sourceArtistNames ?? []
    return nativeNames.isEmpty
        ? (song.artistName ?? "")
        : nativeNames.joined(separator: " ")
}

enum LibrarySearchWorker {
    /// Lyrics search is intentionally held back for short queries. One- and
    /// two-character searches match too much text, and normal metadata search
    /// covers that interaction much more cheaply.
    private static let minimumLyricsQueryLength = 3

    static func compute(
        query: String,
        songs: [Song],
        albums: [Album],
        cache: LibrarySearchCache,
        sourceTypes: [String: MusicSourceType] = [:],
        includeMetadata: Bool = true,
        includeLyrics: Bool = true,
        excluding excluded: Set<String> = [],
        matchKinds: Set<LibrarySearchMatchKind> = LibrarySearchMatchKind.all,
        songLimit: Int = 120,
        albumLimit: Int = 10
    ) -> LibrarySearchOutput {
        let matcher = LibrarySearchMatcher(query: query)
        let searchesPaths = includeMetadata && matchKinds.contains(.path)
        guard matcher.isValid || (searchesPaths && !matcher.rawQuery.isEmpty) else {
            return LibrarySearchOutput(songResults: [], albumResults: [], cache: cache)
        }

        var cache = cache
        let shouldSearchLyrics = includeLyrics
            && matchKinds.contains(.lyrics)
            && matcher.normalizedLength >= minimumLyricsQueryLength

        let localLyricsFiles = shouldSearchLyrics
            ? (try? FileManager.default.contentsOfDirectory(atPath: MetadataAssetStore.shared.lyricsDirectoryURL.path)).map(Set.init)
            : nil
        func rank(_ lhs: LibrarySearchResult, _ rhs: LibrarySearchResult) -> ComparisonResult {
            if lhs.score != rhs.score { return lhs.score > rhs.score ? .orderedAscending : .orderedDescending }
            return lhs.song.title.localizedCaseInsensitiveCompare(rhs.song.title)
        }
        let limited = songLimit < songs.count
        var top = TopKBuffer<(offset: Int, hit: LibrarySearchResult)>(limit: songLimit) { lhs, rhs in
            let order = rank(lhs.hit, rhs.hit)
            return order == .orderedSame ? lhs.offset < rhs.offset : order == .orderedAscending
        }
        var all: [LibrarySearchResult] = []
        for (offset, song) in songs.enumerated() {
            guard !Task.isCancelled else { break }
            guard !excluded.contains(song.id) else { continue }
            var bestScore = 0
            var bestKind: LibrarySearchMatchKind?
            var lyricSnippet: String?
            var lyricTimestamp: TimeInterval?

            func consider(
                _ candidate: String?,
                boost: Int,
                prioritizesExactTitle: Bool = false,
                matchKindOverride: LibrarySearchMatchKind? = nil
            ) {
                guard let candidate,
                      let match = matcher.score(candidate: candidate) else { return }
                // 用户关掉的那类命中不占这首歌, 让它还能落进开着的那类。
                let kind = matchKindOverride ?? match.kind
                guard matchKinds.contains(kind) else { return }
                let exactTitle = prioritizesExactTitle
                    && candidate.localizedCaseInsensitiveCompare(matcher.rawQuery) == .orderedSame
                let score = match.score + boost + (exactTitle ? 10 : 0)
                if score > bestScore {
                    bestScore = score
                    bestKind = kind
                }
            }

            if includeMetadata, matcher.isValid {
                consider(song.title, boost: 30, prioritizesExactTitle: true)
                consider(librarySearchableArtistText(song), boost: 20)
                consider(song.albumTitle, boost: 14)
                consider(song.genre, boost: 6)
                consider(song.fileFormat.rawValue, boost: 2)
            }
            if searchesPaths, let path = SongPathPresentationPolicy.displayPath(for: song, sourceType: sourceTypes[song.sourceID]) {
                consider(path, boost: 10, matchKindOverride: .path)
            }

            if shouldSearchLyrics,
               bestScore < 90,
               hasSearchableLyricsCandidate(song, cache: cache, localFiles: localLyricsFiles),
               let searchableText = searchableLyricsText(for: song, cache: &cache),
               matcher.lyricsContainQuery(searchableText),
               let lines = searchableLyricsLines(for: song, cache: &cache),
               let match = matcher.lyricsMatch(in: lines) {
                let score = 70
                if score > bestScore {
                    bestScore = score
                    bestKind = .lyrics
                    lyricSnippet = match.snippet
                    lyricTimestamp = match.timestamp
                }
            }

            guard let bestKind else { continue }
            let hit = LibrarySearchResult(
                song: song,
                matchKind: bestKind,
                score: bestScore,
                lyricSnippet: lyricSnippet,
                lyricTimestamp: lyricTimestamp
            )
            if limited { top.insert((offset, hit)) } else { all.append(hit) }
        }

        let songResults = limited ? top.sorted().map(\.hit) : all.sorted { rank($0, $1) == .orderedAscending }

        let albumResults = includeMetadata
            ? searchAlbums(query: query, albums: albums, limit: albumLimit)
            : []

        return LibrarySearchOutput(songResults: songResults, albumResults: albumResults, cache: cache)
    }

    private static func searchAlbums(query: String, albums: [Album], limit: Int) -> [Album] {
        let matcher = LibrarySearchMatcher(query: query)
        guard matcher.isValid else { return [] }
        var ranked: [(Album, Int)] = []
        ranked.reserveCapacity(min(albums.count, limit * 2))
        for album in albums {
            guard !Task.isCancelled else { break }
            var best = 0
            if let score = matcher.score(candidate: album.title)?.score {
                best = max(best, score + 20)
            }
            if let artist = album.artistName,
               let score = matcher.score(candidate: artist)?.score {
                best = max(best, score + 10)
            }
            if best > 0 { ranked.append((album, best)) }
        }
        return Array(ranked.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.title.localizedCaseInsensitiveCompare(rhs.0.title) == .orderedAscending
        }.map(\.0).prefix(limit))
    }

    private static func hasSearchableLyricsCandidate(
        _ song: Song, cache: LibrarySearchCache, localFiles: Set<String>?
    ) -> Bool {
        if song.lyricsText?.isEmpty == false { return true }
        let key = lyricsCacheKey(for: song)
        if cache.lyricsTextByKey[key] != nil || cache.lyricsLinesByKey[key] != nil { return true }
        if cache.missingLyricsKeys.contains(key) { return false }
        // Enumerating the cache once avoids opening a nonexistent file for every
        // song while the persistent lyrics index is still catching up.
        guard let localFiles else { return true }
        guard !localFiles.isEmpty else { return false }
        if let reference = song.lyricsFileName, localFiles.contains(reference) { return true }
        return localFiles.contains(MetadataAssetStore.shared.expectedLyricsFileName(for: song.id))
    }

    private static func searchableLyricsLines(for song: Song, cache: inout LibrarySearchCache) -> [LyricLine]? {
        let cacheKey = lyricsCacheKey(for: song)
        if let cached = cache.lyricsLinesByKey[cacheKey] { return cached }
        if cache.missingLyricsKeys.contains(cacheKey) { return nil }

        guard let lines = MetadataAssetStore.shared.cachedLyricsForSearch(
            songID: song.id,
            lyricsFileName: song.lyricsFileName
        ) else {
            cache.storeMissing(cacheKey)
            return nil
        }

        let searchable = lines.flatMap { line -> [LyricLine] in
            var parts = [line]
            if let background = line.background {
                parts.append(contentsOf: background)
            }
            return parts
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        guard !searchable.isEmpty else {
            cache.storeMissing(cacheKey)
            return nil
        }
        cache.storeLines(searchable, for: cacheKey)
        return searchable
    }

    private static func searchableLyricsText(for song: Song, cache: inout LibrarySearchCache) -> String? {
        if let text = song.lyricsText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return text
        }

        let cacheKey = lyricsCacheKey(for: song)
        if let cached = cache.lyricsTextByKey[cacheKey] { return cached }
        if cache.missingLyricsKeys.contains(cacheKey) { return nil }

        guard let lines = MetadataAssetStore.shared.cachedLyricsForSearch(
            songID: song.id,
            lyricsFileName: song.lyricsFileName
        ) else {
            cache.storeMissing(cacheKey)
            return nil
        }

        let text = lines
            .flatMap { line -> [LyricLine] in
                var parts = [line]
                if let background = line.background {
                    parts.append(contentsOf: background)
                }
                return parts
            }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !text.isEmpty else {
            cache.storeMissing(cacheKey)
            return nil
        }
        cache.storeText(text, for: cacheKey)
        return text
    }

    private static func lyricsCacheKey(for song: Song) -> String {
        "\(song.id)|\(song.lyricsFileName ?? "")"
    }
}

// Character postings also admit pinyin initials and subsequences; final scoring
// preserves the existing ranking without normalizing the entire catalogue per query.
// 专辑、艺人的预处理文本与倒排存在搜索库里(`LibraryCollectionSearchStore`),不常驻内存;
// 规则与原先的内存版逐条相同。
actor LibraryCatalogSearchIndex {
    typealias Output = LibraryCollectionSearchStore.Output

    private let store: LibraryCollectionSearchStore?

    /// `database`:搜索库(`LibrarySearchIndex.shared.collectionSearchDatabase`)。不给时(测试、
    /// 搜索库打不开)用一个只属于这个实例的内存库。
    init(database: (any DatabaseWriter)? = nil) {
        if let database {
            store = LibraryCollectionSearchStore(writer: database)
        } else {
            store = try? LibraryCollectionSearchStore.temporary()
        }
    }

    var preparationCount: Int { store?.preparationCount ?? 0 }
    var lastAlbumCandidateCount: Int { store?.lastAlbumCandidateCount ?? 0 }

    func search(
        query: String, albums: [Album], artists: [Artist],
        relatedAlbums: [Album] = [], semanticArtists: Bool = false,
        includePinyin: Bool = true
    ) -> Output {
        guard let store else { return Output(albums: [], artists: []) }
        do {
            return try store.search(
                query: query, albums: albums, artists: artists, relatedAlbums: relatedAlbums,
                semanticArtists: semanticArtists, includePinyin: includePinyin,
                isCancelled: { Task.isCancelled }
            )
        } catch {
            plog("🔎 Album/artist search failed: \(error.localizedDescription)")
            return Output(albums: [], artists: [])
        }
    }
}

/// Result returned by the persistent search index. `lyricsIndexComplete` is
/// false only during the first incremental build (or immediately after songs
/// are added). SearchView uses the inexpensive, cancellable literal fallback
/// in that window so existing lyrics search never disappears.
struct LibraryIndexedSearchOutput: Sendable {
    var output: LibrarySearchOutput
    var lyricsIndexComplete: Bool
}

struct LibrarySearchSongSnapshot: Sendable {
    // crash-pattern: allow library-array-property 搜索快照兼容载体(权威目录路径传空数组)
    let songs: [Song]
    let sourceTypes: [String: MusicSourceType]
    let lookup: (@Sendable (String) -> Song?)?
    fileprivate let startupLookup: (@Sendable (Set<String>) async -> [String: Song])?

    init(_ songs: [Song], sourceTypes: [String: MusicSourceType] = [:], lookup: (@Sendable (String) -> Song?)? = nil) {
        self.songs = songs
        self.sourceTypes = sourceTypes
        self.lookup = lookup
        self.startupLookup = nil
    }

    init(sourceTypes: [String: MusicSourceType] = [:], startupLookup: @escaping @Sendable (Set<String>) async -> [String: Song]) {
        self.songs = []
        self.sourceTypes = sourceTypes
        self.lookup = nil
        self.startupLookup = startupLookup
    }

    fileprivate func matches(ids: Set<String>, excluding excluded: Set<String>) throws -> [String: Song] {
        var needed = ids.subtracting(excluded)
        guard !needed.isEmpty else { return [:] }
        var matches: [String: Song] = [:]
        if let lookup {
            for id in needed { matches[id] = lookup(id) }
        } else {
            // Custom and legacy snapshots may contain duplicate IDs. Keep their first occurrence.
            for (offset, song) in songs.enumerated() {
                if offset.isMultiple(of: 512) { try Task.checkCancellation() }
                if needed.remove(song.id) != nil { matches[song.id] = song }
                if needed.isEmpty { break }
            }
        }
        return matches
    }
}

/// 后台整理资料库时高频写的记账: 搜索索引、Spotlight、补读队列的代次与待办标记。
///
/// 它们不放在 `UserDefaults.standard` 里。键名带点号的 `@AppStorage` 只能监听
/// standard 发出的整库变更通知(不带点号的才按键走 KVO), 每写一次 standard,
/// 屏幕上每个这种 `@AppStorage` 都要排一次视图更新、抢一次 SwiftUI 的全局锁;
/// App 在后台时没有按帧合并, 每一次都是整棵视图树重算。导入刚结束、补读刚开始时
/// 退到后台, 这些记账每批写几次, 主线程就一直在重画看不见的界面。
enum LibraryMaintenanceDefaults {
    nonisolated(unsafe) static let store: UserDefaults =
        UserDefaults(suiteName: "com.welape.yuanyin.library-maintenance") ?? .standard

    /// 把旧版本写在 standard 里的这组键搬过来, 返回 `store`。各组键由各自的主人
    /// 在第一次用到时搬一次。
    static func migrating(_ keys: [String], from source: UserDefaults = .standard) -> UserDefaults {
        let destination = store
        guard destination !== source else { return destination }
        for key in keys {
            guard let value = source.object(forKey: key) else { continue }
            if destination.object(forKey: key) == nil {
                destination.set(value, forKey: key)
            }
            source.removeObject(forKey: key)
        }
        return destination
    }
}

/// Private on-device search engine for the snapshot-backed MusicLibrary.
///
/// Search-time work is deliberately limited to FTS lookups and ranking. ICU
/// Mandarin transliteration happens only when metadata/lyrics change, and the
/// resulting original text, full pinyin, compact pinyin and initials are kept
/// in a persistent SQLite database. This avoids the old behavior where every
/// keystroke transliterated thousands of lyric lines.
actor LibrarySearchIndex {
    static let shared = LibrarySearchIndex()

    private static let baseSchemaVersion = "v1_persistent_original_pinyin"
    private static let substringSchemaVersion = "v2_compact_pinyin_substring"
    private static let externalContentSchemaVersion = "v3_external_lyrics_content"
    private static let displayPathSchemaVersion = "v4_user_visible_song_path"
    private static let incrementalAllSongsSchemaVersion = "v5_incremental_all_songs"
    private static let collectionSearchSchemaVersion = "v7_collection_search_text"
    private static let catalogCursorSchemaVersion = "v8_catalog_change_cursor"
    /// 按目录流水补的歌超过这么多首就改走整库对账(两者的工作量差不多了)。
    static let catalogRecoveryLimit = 20_000
    /// 被杀后再启动时目录可能还在跟上旧库(不可读),最多等这么久(每次 0.5 s)。
    private static let catalogRecoveryWaitSteps = 60
    /// FTS5 external-content triggers touch several indexes per transaction.
    /// Larger utility batches drastically reduce WAL checkpoints/write
    /// amplification while the short inter-batch pause keeps reads responsive.
    static let metadataBatchSize = 512
    static let lyricsBatchSize = 96
    static let lyricsInventoryMinimumCount = 512
    private static let lyricQueryMinimumLength = 3
    private static let preparationPendingKey =
        "primuse.librarySearchIndex.preparationPending.v1"
    private static let preparationGenerationKey =
        "primuse.librarySearchIndex.preparationGeneration.v1"
    private static let completedPreparationGenerationKey =
        "primuse.librarySearchIndex.completedPreparationGeneration.v1"
    static let reportedPathsPreparedKey = "primuse.librarySearchIndex.reportedPathsPrepared.v1"
    nonisolated(unsafe) static let maintenanceDefaults = LibraryMaintenanceDefaults.migrating([
        preparationPendingKey,
        preparationGenerationKey,
        completedPreparationGenerationKey,
    ])

    let dbPool: DatabasePool?
    private let suppliedAssetStore: MetadataAssetStore?
    var assetStore: MetadataAssetStore { suppliedAssetStore ?? .shared }
    private let metadataBatchDidWriteForTesting: (@Sendable (Int) async -> Void)?
    private let lyricsBatchDidWriteForTesting: (@Sendable (Int) async -> Void)?
    var lastMetadataRevisionKey: String?
    private struct SearchDisplayPath {
        let filePath: String
        let sourceID: String
        let sourceType: MusicSourceType?
        let value: String?
    }
    /// 只记最近算过的一小批显示路径。短查询先用原始路径预筛
    /// (`SongPathPresentationPolicy.displayPathMayContain`), 真要算显示路径的只是少数歌;
    /// 以前整库每首都算一遍再全部留着, 几十万首的库上是九十多 MB。
    private var searchDisplayPaths: [String: SearchDisplayPath] = [:]
    private static let searchDisplayPathLimit = 4_096

    func releaseReadCaches() {
        searchDisplayPaths = [:]
        // 搜索库各连接的页缓存也放(进后台、内存告警时调;SQLite 用到哪页重读哪页)。
        dbPool?.releaseMemory()
    }

    /// 曲库目录的读接口,由持有目录的一方挂上(`attachCatalog`)。挂上后,被杀、崩溃后待做的整库对账
    /// 改为按目录变更流水只补上次跟上之后改过的歌;没挂、目录读不了或流水对不上时照旧整库对账。
    private static let catalogReaderSlot = OSAllocatedUnfairLock<LibraryCatalogReader?>(initialState: nil)

    nonisolated static func attachCatalog(_ reader: LibraryCatalogReader?) {
        catalogReaderSlot.withLock { $0 = reader }
    }

    /// 搜索页专辑、艺人索引用的库(就是这份搜索库);打不开时为 nil。
    nonisolated var collectionSearchDatabase: DatabasePool? { dbPool }
    var isPreparing = false

    private struct PendingFullPreparation {
        // crash-pattern: allow library-array-property 兼容全量构建请求的输入缓冲
        let songs: [Song]
        let generation: Int
        let sourceTypes: [String: MusicSourceType]
        /// 排进这次整库对账时丢掉了还没写的增量:那些改动目录未必已经有了,不能按目录流水补。
        var discardedDelta = false
    }

    private struct PendingLyricsRefresh {
        let fallbackText: String?
    }

    private struct PendingSearchDelta {
        // crash-pattern: allow library-array-property 搜索索引单批增量写入缓冲
        var upserts: [String: Song] = [:]
        var sourceTypes: [String: MusicSourceType] = [:]
        var mutations = IncrementalLibrarySearchMutationState()
        var lyricsRefreshes: [String: PendingLyricsRefresh] = [:]
        var firstGeneration: Int?
        var lastGeneration = 0

        var isEmpty: Bool {
            mutations.isEmpty && lyricsRefreshes.isEmpty
        }

        mutating func merge(
            upserts songs: [Song],
            deletingIDs ids: Set<String>,
            generation nextGeneration: Int
        ) {
            if firstGeneration == nil { firstGeneration = nextGeneration }
            mutations.recordUpserts(songs.map(\.id))
            mutations.recordDeletions(ids)
            for song in songs {
                upserts[song.id] = song
            }
            for id in ids {
                upserts.removeValue(forKey: id)
            }
            lastGeneration = nextGeneration
        }

        mutating func mergeLyricsRefresh(
            songID: String,
            fallbackText: String?,
            generation nextGeneration: Int
        ) {
            if firstGeneration == nil { firstGeneration = nextGeneration }
            lyricsRefreshes[songID] = PendingLyricsRefresh(fallbackText: fallbackText)
            lastGeneration = nextGeneration
        }
    }

    private var pendingFullPreparation: PendingFullPreparation?
    private var pendingSearchDelta = PendingSearchDelta()

    /// Set synchronously from the library Observation callback. Persisting the
    /// generation closes the crash window between a song mutation and the next
    /// background index pass, while still letting a clean index skip all 14K
    /// metadata/lyrics fingerprint reads on later launches.
    ///
    /// `defaults` 是可注入的偏好存储 (与 AppReviewPromptCoordinator /
    /// CarPlaySettingsStore / AudioEngine 同一写法); 不传时就是 `.standard`,
    /// 生产行为不变。
    @discardableResult
    nonisolated static func persistLibraryChangePending(
        defaults: UserDefaults = maintenanceDefaults
    ) -> Int {
        let current = defaults.integer(forKey: preparationGenerationKey)
        let generation = LibraryIndexMaintenancePolicy.nextPreparationGeneration(current: current)
        defaults.set(generation, forKey: preparationGenerationKey)
        // 已经记着待重建就不再写一遍: 每写一次偏好, 屏幕上所有 `@AppStorage`
        // 都要醒来重读, 而补读、扫描每写回一批都会走到这里。
        if defaults.object(forKey: preparationPendingKey) as? Bool != true {
            defaults.set(true, forKey: preparationPendingKey)
        }
        return generation
    }

    nonisolated static func isPreparationPending(
        defaults: UserDefaults = maintenanceDefaults
    ) -> Bool {
        !defaults.bool(forKey: reportedPathsPreparedKey)
            || (defaults.object(forKey: preparationPendingKey) as? Bool ?? true)
            || defaults.integer(forKey: completedPreparationGenerationKey)
                != defaults.integer(forKey: preparationGenerationKey)
    }

    nonisolated static var hasPendingPreparation: Bool {
        isPreparationPending()
    }

    nonisolated static func hasPendingPreparation(
        defaults: UserDefaults = maintenanceDefaults
    ) -> Bool {
        isPreparationPending(defaults: defaults)
    }

    nonisolated static func pendingPreparationGeneration(
        defaults: UserDefaults = maintenanceDefaults
    ) -> Int {
        defaults.integer(forKey: preparationGenerationKey)
    }

    nonisolated static func markPreparationCompleted(
        generation: Int,
        defaults: UserDefaults = maintenanceDefaults
    ) {
        defaults.set(generation, forKey: completedPreparationGenerationKey)
        if generation == defaults.integer(forKey: preparationGenerationKey) {
            defaults.set(false, forKey: preparationPendingKey)
        }
    }

    private nonisolated static func markIncrementalPreparationCompleted(
        firstGeneration: Int,
        lastGeneration: Int,
        defaults: UserDefaults = maintenanceDefaults
    ) {
        let completed = defaults.integer(forKey: completedPreparationGenerationKey)
        // Never mark a crash-recovery gap clean merely because a later delta
        // succeeded. A launch-time full pass remains responsible for the gap.
        guard LibraryIndexMaintenancePolicy.canCompleteIncrementally(
            completedGeneration: completed,
            firstPendingGeneration: firstGeneration
        ) else { return }
        markPreparationCompleted(generation: lastGeneration, defaults: defaults)
    }

    init(
        fileManager: FileManager = .default, storageDirectory: URL? = nil,
        assetStore: MetadataAssetStore? = nil,
        metadataBatchDidWriteForTesting: (@Sendable (Int) async -> Void)? = nil,
        lyricsBatchDidWriteForTesting: (@Sendable (Int) async -> Void)? = nil
    ) {
        self.suppliedAssetStore = assetStore
        self.metadataBatchDidWriteForTesting = metadataBatchDidWriteForTesting
        self.lyricsBatchDidWriteForTesting = lyricsBatchDidWriteForTesting
        do {
            #if os(tvOS)
            let base = fileManager.primuseDirectoryURL(for: .cachesDirectory)
            #else
            let base = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
            #endif
            let directory = storageDirectory ?? base.appendingPathComponent("Primuse", isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let pool = try DatabasePool(
                path: directory.appendingPathComponent("library-search.sqlite").path
            )
            try Self.migrate(pool)
            // 专辑、艺人文本按搜索页实例分开存,上一次运行留下的作废。
            try pool.write { db in try LibraryCollectionSearchStore.removeAll(in: db) }
            dbPool = pool
        } catch {
            dbPool = nil
            plog("🔎 Search index unavailable: \(error.localizedDescription)")
        }
    }

    private static func migrate(_ pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration(baseSchemaVersion) { db in
            try db.create(table: "metadataSearchState") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("songID", .text).notNull().unique()
                t.column("fingerprint", .text).notNull()
            }
            try db.create(virtualTable: "metadataLexicalFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("title")
                t.column("artist")
                t.column("album")
                t.column("genre")
            }
            try db.create(virtualTable: "metadataPinyinFts", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.prefixes = [1, 2, 3, 4]
                t.column("title")
                t.column("artist")
                t.column("album")
                t.column("initials")
                t.column("compact")
            }

            try db.create(table: "lyricsSearchDocuments") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("songID", .text).notNull().unique()
                t.column("signature", .text).notNull()
                t.column("originalText", .text).notNull()
                t.column("pinyinText", .text).notNull()
                t.column("compactPinyin", .text).notNull()
                t.column("initials", .text).notNull()
                t.column("timestamps", .blob).notNull()
            }
            try db.create(virtualTable: "lyricsOriginalFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("originalText")
            }
            try db.create(virtualTable: "lyricsPinyinFts", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.prefixes = [2, 3, 4]
                t.column("pinyinText")
                t.column("compactPinyin")
                t.column("initials")
            }
        }
        migrator.registerMigration(substringSchemaVersion) { db in
            // unicode61 handles word/phrase prefixes efficiently, while
            // trigram handles compact pinyin and initials at any position
            // (for example `henaihenaini` or `zjl`).
            try db.create(virtualTable: "metadataPinyinSubstringFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("compact")
                t.column("initials")
            }
            try db.create(virtualTable: "lyricsPinyinSubstringFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("compactPinyin")
                t.column("initials")
            }
            // Preserve an index created by an earlier development build.
            try db.execute(sql: """
                INSERT INTO metadataPinyinSubstringFts (rowid, compact, initials)
                SELECT rowid, compact, initials FROM metadataPinyinFts
                """)
            try db.execute(sql: """
                INSERT INTO lyricsPinyinSubstringFts (rowid, compactPinyin, initials)
                SELECT rowid, compactPinyin, initials FROM lyricsPinyinFts
                """)
        }
        migrator.registerMigration(externalContentSchemaVersion) { db in
            // Lyrics text already lives in lyricsSearchDocuments. External-
            // content FTS keeps only posting lists instead of another full
            // copy in each virtual table, and GRDB installs synchronization
            // triggers for later inserts, updates and deletes.
            for table in ["lyricsOriginalFts", "lyricsPinyinFts", "lyricsPinyinSubstringFts"] {
                for suffix in ["ai", "ad", "au"] {
                    try db.execute(sql: "DROP TRIGGER IF EXISTS \"__\(table)_\(suffix)\"")
                }
                try db.execute(sql: "DROP TABLE IF EXISTS \"\(table)\"")
            }
            try db.create(virtualTable: "lyricsOriginalFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.synchronize(withTable: "lyricsSearchDocuments")
                t.column("originalText")
            }
            try db.create(virtualTable: "lyricsPinyinFts", using: FTS5()) { t in
                t.tokenizer = .unicode61()
                t.prefixes = [2, 3, 4]
                t.synchronize(withTable: "lyricsSearchDocuments")
                t.column("pinyinText")
                t.column("compactPinyin")
                t.column("initials")
            }
            try db.create(virtualTable: "lyricsPinyinSubstringFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.synchronize(withTable: "lyricsSearchDocuments")
                t.column("compactPinyin")
                t.column("initials")
            }
            try db.create(table: "searchIndexMaintenance", ifNotExists: true) { t in
                t.column("key", .text).primaryKey()
            }
            try db.execute(
                sql: "INSERT OR IGNORE INTO searchIndexMaintenance (key) VALUES ('vacuum_v3')"
            )
        }
        migrator.registerMigration(displayPathSchemaVersion) { db in
            try db.create(virtualTable: "metadataPathFts", using: FTS5()) { t in
                t.tokenizer = FTS5TokenizerDescriptor(components: ["trigram"])
                t.column("path")
            }
            // The previous fingerprint did not include a display-safe path, so
            // every existing metadata row must be refreshed once.
            maintenanceDefaults.set(true, forKey: preparationPendingKey)
        }
        migrator.registerMigration(incrementalAllSongsSchemaVersion) { _ in
            // Older builds indexed only the currently visible source set. The
            // incremental index keeps all library rows and filters results
            // against the caller's visible snapshot, so rebuild once when the
            // policy changes.
            maintenanceDefaults.set(true, forKey: preparationPendingKey)
        }
        migrator.registerMigration("v6_server_reported_song_paths") { _ in
            maintenanceDefaults.removeObject(forKey: reportedPathsPreparedKey)
        }
        migrator.registerMigration(collectionSearchSchemaVersion) { db in
            // 搜索页专辑、艺人的预处理文本与倒排(`LibraryCollectionSearchStore`)。
            try LibraryCollectionSearchStore.createTables(in: db)
        }
        migrator.registerMigration(catalogCursorSchemaVersion) { db in
            // 索引全部跟上时目录变更流水的位置:被杀后从这里只补改过的歌,不再整库对账。
            try db.execute(sql: """
                CREATE TABLE catalogChangeCursor (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    epoch TEXT NOT NULL,
                    seq INTEGER NOT NULL
                )
                """)
        }
        try migrator.migrate(pool)
        let needsVacuum = try pool.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM searchIndexMaintenance WHERE key = 'vacuum_v3')"
            ) ?? false
        }
        if needsVacuum {
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM")
                try db.execute(sql: "DELETE FROM searchIndexMaintenance WHERE key = 'vacuum_v3'")
            }
        }
    }

    /// Runs at utility/background priority. Full reconciliation is reserved
    /// for first launch, schema migration, or crash recovery. Routine library
    /// mutations enter through `applyChanges` and touch only changed rows.
    func prepare(songs: [Song], generation: Int, sourceTypes: [String: MusicSourceType] = [:]) async {
        guard dbPool != nil, !Task.isCancelled, Self.isPreparationPending() else { return }
        pendingFullPreparation = PendingFullPreparation(
            songs: songs,
            generation: generation, sourceTypes: sourceTypes,
            discardedDelta: !pendingSearchDelta.isEmpty || pendingFullPreparation?.discardedDelta == true
        )
        // A newer full snapshot contains every earlier metadata mutation.
        pendingSearchDelta = PendingSearchDelta()
        await drainPendingWork()
    }

    /// Applies a durable, bounded search-index delta. Reentrant calls merge
    /// into one latest-value batch while the actor is writing the current one.
    func applyChanges(
        upserts: [Song],
        deletingIDs: Set<String>,
        generation: Int,
        sourceTypes: [String: MusicSourceType] = [:]
    ) async {
        guard dbPool != nil, !upserts.isEmpty || !deletingIDs.isEmpty else { return }
        pendingSearchDelta.sourceTypes = sourceTypes
        pendingSearchDelta.merge(
            upserts: upserts,
            deletingIDs: deletingIDs,
            generation: generation
        )
        await drainPendingWork()
    }

    /// Index a newly written lyric immediately. The normal background pass
    /// remains the source of truth and repairs any interrupted update later.
    func refreshLyrics(
        songID: String,
        fallbackText: String?,
        generation: Int
    ) async {
        guard dbPool != nil else { return }
        pendingSearchDelta.mergeLyricsRefresh(
            songID: songID,
            fallbackText: fallbackText,
            generation: generation
        )
        await drainPendingWork()
    }

    func drainPendingWork() async {
        guard !isPreparing else { return }
        isPreparing = true
        var didCompleteWork = false

        while !Task.isCancelled {
            if let full = pendingFullPreparation {
                pendingFullPreparation = nil
                if await recoverFromCatalogChanges(full) {
                    Self.markPreparationCompleted(generation: full.generation)
                    didCompleteWork = true
                    await recordCatalogCursorIfCaughtUp()
                    continue
                }
                guard !Task.isCancelled else { break }
                guard await synchronizeMetadata(songs: full.songs, revisionKey: nil, sourceTypes: full.sourceTypes),
                      !Task.isCancelled,
                      await synchronizeLyrics(songs: full.songs),
                      !Task.isCancelled else { break }
                Self.markPreparationCompleted(generation: full.generation)
                Self.maintenanceDefaults.set(true, forKey: Self.reportedPathsPreparedKey)
                didCompleteWork = true
                await recordCatalogCursorIfCaughtUp()
                continue
            }

            if !pendingSearchDelta.isEmpty {
                var work = pendingSearchDelta
                pendingSearchDelta = PendingSearchDelta()
                let upserts = Array(work.upserts.values)
                work.upserts = [:]
                guard await synchronizeMetadataChanges(
                    upserts: upserts,
                    deletingIDs: work.mutations.deletingIDs, sourceTypes: work.sourceTypes
                ), !Task.isCancelled,
                await synchronizeLyricsChanges(
                    upserts: upserts,
                    deletingIDs: work.mutations.deletingIDs
                ), !Task.isCancelled,
                synchronizeLyricsRefreshes(work.lyricsRefreshes),
                !Task.isCancelled else { break }
                if let firstGeneration = work.firstGeneration {
                    Self.markIncrementalPreparationCompleted(
                        firstGeneration: firstGeneration,
                        lastGeneration: work.lastGeneration
                    )
                }
                didCompleteWork = true
                await recordCatalogCursorIfCaughtUp()
                continue
            }
            break
        }

        let wasCancelled = Task.isCancelled
        if wasCancelled {
            // A lifecycle cancellation must stop the whole-library recovery
            // pass. Its durable dirty bit remains set for the next allowed
            // window, while row deltas that arrived during the pass are kept.
            pendingFullPreparation = nil
        }
        isPreparing = false
        if !pendingSearchDelta.isEmpty || (!wasCancelled && pendingFullPreparation != nil) {
            // A cancelled recovery caller must not strand deltas that arrived
            // while its actor method was suspended.
            Task.detached(priority: .utility) { await self.drainPendingWork() }
        }

        if didCompleteWork {
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .primuseLibrarySearchIndexDidChange,
                    object: nil
                )
            }
        }
    }

    // MARK: - Catalog change feed

    /// 索引此刻完全跟上(没有待做的代次)时,记下目录变更流水的末尾。
    ///
    /// 这时目录里的每一条变更都早于这一刻,对应的曲库改动已经推进过代次、也已经进了索引;目录比内存
    /// 慢一拍时,那些改动以后才进流水,补的时候多补一遍,结果不变。目录读不了时不记(留着旧位置,
    /// 以后从更早处补,也不会漏)。
    private func recordCatalogCursorIfCaughtUp() async {
        guard let pool = dbPool, !Self.isPreparationPending(),
              let reader = Self.catalogReaderSlot.withLock({ $0 }), reader.isAvailable else { return }
        guard let cursor = try? await reader.read({ try $0.changeCursor() }) else { return }
        // 读位置期间又有改动进来时不记:那次改动的代次还没处理完。
        guard !Self.isPreparationPending() else { return }
        do {
            try await pool.write { db in
                try db.execute(
                    sql: "INSERT OR REPLACE INTO catalogChangeCursor (id, epoch, seq) VALUES (1, ?, ?)",
                    arguments: [cursor.epoch, cursor.seq]
                )
            }
        } catch {
            plog("🔎 Search index catalog cursor write failed: \(error.localizedDescription)")
        }
    }

    static func storedCatalogCursor(in pool: DatabasePool) throws -> LibraryCatalogChangeCursor? {
        try pool.read { db in
            try Row.fetchOne(db, sql: "SELECT epoch, seq FROM catalogChangeCursor WHERE id = 1").map {
                LibraryCatalogChangeCursor(epoch: $0["epoch"], seq: $0["seq"])
            }
        }
    }

    /// 待做的整库对账改为按目录流水补:上次跟上之后目录里增、改、删过的歌按 id 现取(在调用方给的
    /// 整库列表里找,找不到的就是删了),走与日常增量同一套写法。改名在流水里只记新 id,旧 id 留下的行
    /// 在条数对不上时按游标清掉(与整库对账删行的那一步相同)。
    ///
    /// 只在这些都成立时用,否则返回 false、照旧整库对账:结构升级不要求重建(`reportedPathsPrepared`)、
    /// 排进来时没丢掉待写的增量、挂了目录、记过位置、目录可读(刚启动时最多等 30 s)、流水还是同一条、
    /// 要补的不超过上限。
    private func recoverFromCatalogChanges(_ full: PendingFullPreparation) async -> Bool {
        guard let pool = dbPool, !full.discardedDelta,
              Self.maintenanceDefaults.bool(forKey: Self.reportedPathsPreparedKey),
              let reader = Self.catalogReaderSlot.withLock({ $0 }),
              let cursor = try? Self.storedCatalogCursor(in: pool) else { return false }
        var waited = 0
        while !reader.isAvailable {
            guard waited < Self.catalogRecoveryWaitSteps, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(500))
            waited += 1
        }
        let limit = Self.catalogRecoveryLimit
        guard let batch = try? await reader.read({ try $0.changedSongIDs(since: cursor, limit: limit) }),
              !batch.isTruncated, !Task.isCancelled else { return false }
        let changed = Set(batch.songIDs)
        var upserts: [Song] = []
        if !changed.isEmpty {
            for (offset, song) in full.songs.enumerated() {
                if offset.isMultiple(of: 4_096), Task.isCancelled { return false }
                if changed.contains(song.id) { upserts.append(song) }
            }
        }
        let deleting = changed.subtracting(upserts.lazy.map(\.id))
        guard await synchronizeMetadataChanges(upserts: upserts, deletingIDs: deleting, sourceTypes: full.sourceTypes),
              !Task.isCancelled,
              await synchronizeLyricsChanges(upserts: upserts, deletingIDs: deleting),
              !Task.isCancelled else { return false }
        do {
            // 补完后索引里应当正好是库里的这些歌(每首一行状态)。多出来的是改名留下的旧 id,清掉;
            // 少了说明记下的位置靠不住,改走整库对账。
            func stateCount() async throws -> Int {
                try await pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM metadataSearchState") ?? 0 }
            }
            let count = try await stateCount()
            if count != full.songs.count {
                let songIDs = Set(full.songs.lazy.map(\.id))
                guard count >= songIDs.count else { return false }
                if count > songIDs.count {
                    let removed = try await Self.metadataStateIDs(notIn: songIDs, in: pool)
                    try await writeMetadataBatches(songs: [], removed: removed, existing: [:], pool: pool, sourceTypes: full.sourceTypes)
                    let staleLyrics = try await Self.lyricsStateIDs(notIn: songIDs, in: pool)
                    if !staleLyrics.isEmpty { try Self.removeLyricsDocuments(ids: staleLyrics, in: pool) }
                    guard try await stateCount() == songIDs.count else { return false }
                }
            }
        } catch {
            if !(error is CancellationError) {
                plog("🔎 Search index catalog recovery failed: \(error.localizedDescription)")
            }
            return false
        }
        plog("🔎 Search index recovered \(changed.count) changed songs from the catalog change feed")
        return !Task.isCancelled
    }

    private func synchronizeLyricsRefreshes(
        _ refreshes: [String: PendingLyricsRefresh]
    ) -> Bool {
        guard !refreshes.isEmpty else { return true }
        guard let pool = dbPool else { return false }
        let store = assetStore
        do {
            var documents: [LyricsDocument] = []
            for (songID, refresh) in refreshes {
                if Task.isCancelled { return false }
                let signature = store.cachedLyricsSearchSignature(
                    songID: songID,
                    lyricsFileName: nil
                )
                // Keep the signature namespace identical to the background
                // indexer so a notification and recovery pass cannot alternate
                // between two signatures for the same lyric.
                let resolvedSignature = signature.map { "file:\($0)" }
                    ?? "inline:\(Self.digest(refresh.fallbackText ?? ""))"
                if try Self.lyricsSignature(songID: songID, in: pool) == resolvedSignature {
                    continue
                }
                let lines = store.cachedLyricsForSearch(songID: songID, lyricsFileName: nil)
                    ?? Self.lines(fromPlainText: refresh.fallbackText)
                guard let lines, !lines.isEmpty else { continue }
                documents.append(Self.makeLyricsDocument(
                    songID: songID,
                    signature: resolvedSignature,
                    lines: lines
                ))
            }
            try Self.upsertLyricsDocuments(documents, in: pool)
            return true
        } catch {
            plog("🔎 Failed to refresh lyrics index: \(error.localizedDescription)")
            return false
        }
    }

    func search(
        query: String,
        songs: [Song],
        albums: [Album],
        metadataRevisionKey: String,
        matchKinds: Set<LibrarySearchMatchKind> = LibrarySearchMatchKind.all,
        songLimit: Int = 120,
        albumLimit: Int = 10
    ) async -> LibraryIndexedSearchOutput? {
        await search(query: query, snapshot: LibrarySearchSongSnapshot(songs), albums: albums,
                     metadataRevisionKey: metadataRevisionKey, matchKinds: matchKinds,
                     songLimit: songLimit, albumLimit: albumLimit)
    }

    /// `albumsByID`:模型不在内存里(`albums` 为空)时歌名命中带出的专辑按 id 从曲库目录取(C1);nil 时只看 `albums`。
    func search(
        query: String, snapshot: LibrarySearchSongSnapshot, albums: [Album], albumsByID: (@Sendable (Set<String>) async -> [String: Album])? = nil,
        metadataRevisionKey: String, excluding excluded: Set<String> = [],
        matchKinds: Set<LibrarySearchMatchKind> = LibrarySearchMatchKind.all,
        songLimit: Int = 120, albumLimit: Int = 10
    ) async -> LibraryIndexedSearchOutput? {
        guard let pool = dbPool else { return nil }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return LibraryIndexedSearchOutput(
                output: LibrarySearchOutput(
                    songResults: [],
                    albumResults: [],
                    cache: LibrarySearchCache()
                ),
                lyricsIndexComplete: true
            )
        }

        // Mutation paths update the persistent index directly. A query must
        // remain an FTS read even while crash recovery is pending; SearchView
        // listens for the completion notification and reruns automatically.
        if snapshot.startupLookup == nil { lastMetadataRevisionKey = metadataRevisionKey }

        do {
            var metadataIDs: [String] = []
            var seenMetadata = Set<String>()
            var pathIDs: [String] = []
            var seenPaths = Set<String>()

            let wantsAlbums = albumLimit > 0 && (!albums.isEmpty || albumsByID != nil)
            let searchesMetadata = wantsAlbums || matchKinds.contains(.metadata) || matchKinds.contains(.fuzzy)
            let shortHan = trimmed.count < 3 && Self.containsHan(trimmed)
            if searchesMetadata, trimmed.count >= 3 {
                let ids = try Self.matchingSongIDs(
                    pool: pool,
                    ftsTable: "metadataLexicalFts",
                    stateTable: "metadataSearchState",
                    pattern: Self.quotedFTS(trimmed),
                    limit: songLimit * 2
                )
                Self.appendUnique(ids, to: &metadataIDs, seen: &seenMetadata)
            } else if searchesMetadata, shortHan, snapshot.startupLookup != nil {
                // Trigrams need three characters. Use indexed syllables to find candidates,
                // then rank only rows that contain the original characters.
                if let pinyin = PinyinTransformer.pinyin(trimmed) {
                    let phrase = Self.normalizedLatinQuery(pinyin).spaced
                    if !phrase.isEmpty {
                        metadataIDs = try Self.matchingSongIDs(pool: pool, ftsTable: "metadataPinyinFts",
                            stateTable: "metadataSearchState", pattern: Self.quotedFTS(phrase), limit: songLimit * 2)
                    }
                }
            } else if searchesMetadata, shortHan {
                metadataIDs = try Self.shortMetadataIDs(
                    in: snapshot.songs, query: trimmed, excluding: excluded, limit: songLimit * 2
                )
            }

            if searchesMetadata, !Self.containsHan(trimmed) {
                let normalized = Self.normalizedLatinQuery(trimmed)
                let terms = Set([normalized.spaced, normalized.compact])
                    .filter { !$0.isEmpty }
                    .map { Self.quotedFTS($0) + "*" }
                    .sorted()
                if !terms.isEmpty {
                    let ids = try Self.matchingSongIDs(
                        pool: pool,
                        ftsTable: "metadataPinyinFts",
                        stateTable: "metadataSearchState",
                        pattern: terms.joined(separator: " OR "),
                        limit: songLimit * 2
                    )
                    Self.appendUnique(ids, to: &metadataIDs, seen: &seenMetadata)
                }
                if normalized.compact.count >= Self.lyricQueryMinimumLength {
                    let ids = try Self.matchingSongIDs(
                        pool: pool,
                        ftsTable: "metadataPinyinSubstringFts",
                        stateTable: "metadataSearchState",
                        pattern: Self.quotedFTS(normalized.compact),
                        limit: songLimit * 2
                    )
                    Self.appendUnique(ids, to: &metadataIDs, seen: &seenMetadata)
                }
            }

            let searchesPaths = matchKinds.contains(.path)
            if searchesPaths, trimmed.count >= 3 {
                let ids = try Self.matchingSongIDs(
                    pool: pool,
                    ftsTable: "metadataPathFts",
                    stateTable: "metadataSearchState",
                    pattern: Self.quotedFTS(trimmed),
                    limit: songLimit * 2
                )
                Self.appendUnique(ids, to: &pathIDs, seen: &seenPaths)
            } else if searchesPaths, songLimit > 0 {
                var ids: [String] = []
                for (offset, song) in snapshot.songs.enumerated() {
                    if offset.isMultiple(of: 512) { try Task.checkCancellation() }
                    guard !excluded.contains(song.id) else { continue }
                    if pathMatches(trimmed, song: song, sourceType: snapshot.sourceTypes[song.sourceID]) {
                        ids.append(song.id)
                        if ids.count >= songLimit * 2 { break }
                    }
                }
                Self.appendUnique(ids, to: &pathIDs, seen: &seenPaths)
            }

            var lyricHits: [LyricsHit] = []
            var seenLyrics = Set<String>()
            if matchKinds.contains(.lyrics), trimmed.count >= Self.lyricQueryMinimumLength {
                let originalIDs = try Self.matchingLyricsIDs(
                    pool: pool,
                    ftsTable: "lyricsOriginalFts",
                    pattern: Self.quotedFTS(trimmed),
                    limit: songLimit
                )
                let documents = try Self.lyricsDocuments(ids: originalIDs, pool: pool)
                for id in originalIDs where !seenLyrics.contains(id) {
                    guard let document = documents[id],
                          let match = Self.originalLyricsMatch(document, query: trimmed) else { continue }
                    seenLyrics.insert(id)
                    lyricHits.append(LyricsHit(songID: id, snippet: match.snippet, timestamp: match.timestamp))
                }

                if !Self.containsHan(trimmed) {
                    let normalized = Self.normalizedLatinQuery(trimmed)
                    var pinyinIDs: [String] = []
                    var seenPinyin = Set<String>()
                    let terms = Set([normalized.spaced, normalized.compact])
                        .filter { $0.count >= Self.lyricQueryMinimumLength }
                        .map { Self.quotedFTS($0) + "*" }
                        .sorted()
                    if !terms.isEmpty {
                        let ids = try Self.matchingLyricsIDs(
                            pool: pool,
                            ftsTable: "lyricsPinyinFts",
                            pattern: terms.joined(separator: " OR "),
                            limit: songLimit
                        )
                        Self.appendUnique(ids, to: &pinyinIDs, seen: &seenPinyin)
                    }
                    if normalized.compact.count >= Self.lyricQueryMinimumLength {
                        let ids = try Self.matchingLyricsIDs(
                            pool: pool,
                            ftsTable: "lyricsPinyinSubstringFts",
                            pattern: Self.quotedFTS(normalized.compact),
                            limit: songLimit
                        )
                        Self.appendUnique(ids, to: &pinyinIDs, seen: &seenPinyin)
                    }
                    if !pinyinIDs.isEmpty {
                        let pinyinDocuments = try Self.lyricsDocuments(ids: pinyinIDs, pool: pool)
                        for id in pinyinIDs where !seenLyrics.contains(id) {
                            guard let document = pinyinDocuments[id],
                                  let match = Self.pinyinLyricsMatch(document, query: normalized) else { continue }
                            seenLyrics.insert(id)
                            lyricHits.append(LyricsHit(songID: id, snippet: match.snippet, timestamp: match.timestamp))
                        }
                    }
                }
            }

            let matchedIDs = Set(metadataIDs).union(pathIDs).union(lyricHits.map(\.songID))
            let matches: [String: Song]
            if let startupLookup = snapshot.startupLookup {
                let candidates = matchedIDs.subtracting(excluded)
                matches = candidates.isEmpty ? [:] : await startupLookup(candidates)
                if shortHan {
                    metadataIDs = try Self.shortMetadataIDs(in: metadataIDs.compactMap { matches[$0] },
                        query: trimmed, excluding: excluded, limit: songLimit * 2)
                }
            } else {
                matches = try snapshot.matches(ids: matchedIDs, excluding: excluded)
            }
            try Task.checkCancellation()
            var ranked: [LibrarySearchResult] = []
            ranked.reserveCapacity(min(
                songLimit * 2,
                metadataIDs.count + pathIDs.count + lyricHits.count
            ))
            var resultIDs = Set<String>()
            for (offset, id) in metadataIDs.enumerated() {
                guard let song = matches[id] else { continue }
                let literal = Self.metadataContainsLiteral(song, query: trimmed)
                let kind: LibrarySearchMatchKind = literal ? .metadata : .fuzzy
                // 用户关掉的那类命中不占这首歌, 让它还能落进路径或歌词命中。
                guard matchKinds.contains(kind) else { continue }
                ranked.append(LibrarySearchResult(
                    song: song,
                    matchKind: kind,
                    score: max(100, 220 - offset),
                    lyricSnippet: nil,
                    lyricTimestamp: nil
                ))
                resultIDs.insert(id)
            }
            for (offset, id) in pathIDs.enumerated() where !resultIDs.contains(id) {
                guard let song = matches[id] else { continue }
                // A previous build may still have indexed the server's playback identifier.
                let type = snapshot.sourceTypes[song.sourceID]
                if trimmed.count >= 3, type?.isServerLibrary == true || type == .upnp {
                    guard song.serverFilePath?.localizedCaseInsensitiveContains(trimmed) == true else { continue }
                }
                ranked.append(LibrarySearchResult(
                    song: song,
                    matchKind: .path,
                    score: max(80, 130 - offset),
                    lyricSnippet: nil,
                    lyricTimestamp: nil
                ))
                resultIDs.insert(id)
            }
            for (offset, hit) in lyricHits.enumerated() where !resultIDs.contains(hit.songID) {
                guard let song = matches[hit.songID] else { continue }
                ranked.append(LibrarySearchResult(
                    song: song,
                    matchKind: .lyrics,
                    score: max(60, 95 - offset),
                    lyricSnippet: hit.snippet,
                    lyricTimestamp: hit.timestamp
                ))
                resultIDs.insert(hit.songID)
            }
            let songResults = Array(ranked.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.song.title.localizedCaseInsensitiveCompare(rhs.song.title) == .orderedAscending
            }.prefix(songLimit))

            // 只为命中的歌找它们的专辑: 每次搜索把专辑表走一遍(几万张也就几毫秒), 不再给整库
            // 专辑常驻一张字典(几十万首的库上二十来 MB)。同一个 id 仍是第一张算数。
            var candidateAlbumIDs: [String] = []
            var wantedAlbumIDs = Set<String>()
            for id in metadataIDs where wantsAlbums {
                guard let albumID = matches[id]?.albumID,
                      wantedAlbumIDs.insert(albumID).inserted else { continue }
                candidateAlbumIDs.append(albumID)
            }
            var albumByID: [String: Album] = [:]
            if !wantedAlbumIDs.isEmpty, albums.isEmpty, let albumsByID {
                albumByID = await albumsByID(wantedAlbumIDs)
            } else if !wantedAlbumIDs.isEmpty {
                for album in albums where wantedAlbumIDs.contains(album.id) && albumByID[album.id] == nil {
                    albumByID[album.id] = album
                    if albumByID.count == wantedAlbumIDs.count { break }
                }
            }
            let albumResults = Array(candidateAlbumIDs.lazy.compactMap { albumByID[$0] }.prefix(max(albumLimit, 0)))

            let lyricsComplete = !Self.isPreparationPending()
            return LibraryIndexedSearchOutput(
                output: LibrarySearchOutput(
                    songResults: songResults,
                    albumResults: albumResults,
                    cache: LibrarySearchCache()
                ),
                lyricsIndexComplete: lyricsComplete
            )
        } catch {
            plog("🔎 Indexed search failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func synchronizeMetadata(songs: [Song], revisionKey: String?, sourceTypes: [String: MusicSourceType]) async -> Bool {
        guard let pool = dbPool else { return false }
        if let revisionKey, lastMetadataRevisionKey == revisionKey { return true }

        do {
            // 整库对账不把整张状态表(id、指纹)读进一个字典:要删的按游标挑出来,
            // 要比的指纹每批只取这一批歌的(峰值与一批同阶,结果与整表比一样)。
            let songIDs = Set(songs.lazy.map(\.id))
            let removed = try await Self.metadataStateIDs(notIn: songIDs, in: pool)
            try await writeMetadataBatches(songs: songs, removed: removed, existing: nil, pool: pool, sourceTypes: sourceTypes)
            lastMetadataRevisionKey = revisionKey
            return true
        } catch is CancellationError {
            // Search requests and metadata snapshots are intentionally
            // replaceable. GRDB observes the parent task cancellation while
            // writing and rolls the transaction back; the next snapshot will
            // retry it. Do not report this normal hand-off as an index error.
            return false
        } catch {
            plog("🔎 Metadata index sync failed: \(error.localizedDescription)")
            return false
        }
    }

    func synchronizeMetadataChanges(
        upserts: [Song],
        deletingIDs: Set<String>,
        sourceTypes: [String: MusicSourceType]
    ) async -> Bool {
        guard !upserts.isEmpty || !deletingIDs.isEmpty else { return true }
        guard let pool = dbPool else { return false }

        do {
            let requestedIDs = Set(upserts.map(\.id)).union(deletingIDs)
            let existing = try await Self.metadataStates(songIDs: requestedIDs, in: pool)
            let removed = deletingIDs.compactMap { existing[$0]?.id }
            try await writeMetadataBatches(songs: upserts, removed: removed, existing: existing, pool: pool, sourceTypes: sourceTypes)
            lastMetadataRevisionKey = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            plog("🔎 Metadata index delta failed: \(error.localizedDescription)")
            return false
        }
    }

    /// `existing` 为 nil 时每批只取这一批歌的已存状态。
    func writeMetadataBatches(
        songs: [Song], removed: [Int64], existing knownStates: [String: StoredMetadataState]?, pool: DatabasePool,
        sourceTypes: [String: MusicSourceType]
    ) async throws {
        // Only the current batch owns copied Song values and Foundation temporaries.
        // Interrupted batches leave the durable pending generation for the next recovery pass.
        for start in stride(from: 0, to: removed.count, by: Self.metadataBatchSize) {
            try Task.checkCancellation()
            let startedAt = ProcessInfo.processInfo.systemUptime
            let ids = Array(removed[start..<min(start + Self.metadataBatchSize, removed.count)])
            try await pool.write { db in
                try autoreleasepool {
                    for id in ids {
                        try Task.checkCancellation()
                        try db.execute(sql: "DELETE FROM metadataLexicalFts WHERE rowid = ?", arguments: [id])
                        try db.execute(sql: "DELETE FROM metadataPinyinFts WHERE rowid = ?", arguments: [id])
                        try db.execute(sql: "DELETE FROM metadataPinyinSubstringFts WHERE rowid = ?", arguments: [id])
                        try db.execute(sql: "DELETE FROM metadataPathFts WHERE rowid = ?", arguments: [id])
                        try db.execute(sql: "DELETE FROM metadataSearchState WHERE id = ?", arguments: [id])
                    }
                }
            }
            if start + Self.metadataBatchSize < removed.count || !songs.isEmpty {
                try await Self.yieldAfterIndexBatch(startedAt: startedAt)
            }
        }
        for start in stride(from: 0, to: songs.count, by: Self.metadataBatchSize) {
            try Task.checkCancellation()
            let startedAt = ProcessInfo.processInfo.systemUptime
            let end = min(start + Self.metadataBatchSize, songs.count)
            let existing: [String: StoredMetadataState]
            if let knownStates {
                existing = knownStates
            } else {
                existing = try await Self.metadataStates(songIDs: Set(songs[start..<end].lazy.map(\.id)), in: pool)
            }
            let changes = autoreleasepool {
                songs[start..<end].compactMap { song -> (song: Song, fingerprint: String, path: String, stateID: Int64?)? in
                    let path = SongPathPresentationPolicy.displayPath(for: song, sourceType: sourceTypes[song.sourceID]) ?? ""
                    let fingerprint = Self.metadataFingerprint(song, path: path)
                    guard existing[song.id]?.fingerprint != fingerprint else { return nil }
                    return (song, fingerprint, path, existing[song.id]?.id)
                }
            }
            if !changes.isEmpty {
                try await pool.write { db in
                    try autoreleasepool {
                        for change in changes {
                            try Task.checkCancellation()
                            try Self.writeMetadataChange(
                                song: change.song, fingerprint: change.fingerprint, path: change.path,
                                stateID: change.stateID, in: db
                            )
                        }
                    }
                }
                await metadataBatchDidWriteForTesting?(changes.count)
            }
            if end < songs.count { try await Self.yieldAfterIndexBatch(startedAt: startedAt) }
        }
    }

    static func yieldAfterIndexBatch(startedAt: TimeInterval) async throws {
        let delay = SearchIndexWorkPacing.delay(
            workSeconds: ProcessInfo.processInfo.systemUptime - startedAt,
            thermalLevel: ProcessInfo.processInfo.thermalState.rawValue
        )
        try await Task.sleep(for: .seconds(delay))
    }

    private nonisolated static func writeMetadataChange(
        song: Song,
        fingerprint: String,
        path: String,
        stateID: Int64?,
        in db: Database
    ) throws {
        let document = makeMetadataDocument(song)
        let id: Int64
        if let stateID {
            id = stateID
            try db.execute(
                sql: "UPDATE metadataSearchState SET fingerprint = ? WHERE id = ?",
                arguments: [fingerprint, id]
            )
        } else {
            try db.execute(
                sql: "INSERT INTO metadataSearchState (songID, fingerprint) VALUES (?, ?)",
                arguments: [song.id, fingerprint]
            )
            id = db.lastInsertedRowID
        }
        try LibrarySearchDocumentWriter.update(
            table: "metadataLexicalFts", columns: ["title", "artist", "album", "genre"],
            values: [song.title, librarySearchableArtistText(song), song.albumTitle ?? "", song.genre ?? ""],
            rowID: id, isNew: stateID == nil, in: db
        )
        try LibrarySearchDocumentWriter.update(
            table: "metadataPinyinFts", columns: ["title", "artist", "album", "initials", "compact"],
            values: [document.title, document.artist, document.album, document.initials, document.compact],
            rowID: id, isNew: stateID == nil, in: db
        )
        try LibrarySearchDocumentWriter.update(
            table: "metadataPinyinSubstringFts", columns: ["compact", "initials"],
            values: [document.compact, document.initials],
            rowID: id, isNew: stateID == nil, in: db
        )
        try LibrarySearchDocumentWriter.update(
            table: "metadataPathFts", columns: ["path"],
            values: [path],
            rowID: id, isNew: stateID == nil, in: db
        )
    }

    private func synchronizeLyrics(songs: [Song]) async -> Bool {
        guard let pool = dbPool else { return false }
        do {
            // 与元数据对账一样:已存状态每批只取这一批的,过期的最后按游标挑。
            let visibleIDs = Set(songs.lazy.map(\.id))
            let store = assetStore
            let localFiles = songs.count >= Self.lyricsInventoryMinimumCount ? store.lyricsSearchFileNames() : nil

            for start in stride(from: 0, to: songs.count, by: Self.lyricsBatchSize) {
                let startedAt = ProcessInfo.processInfo.systemUptime
                if Task.isCancelled { return false }
                let end = min(start + Self.lyricsBatchSize, songs.count)
                // 一批的比对与写入(曲库目录那条整库对账逐页调同一段,`LibrarySearchIndex+CatalogPreparation`)。
                try await synchronizeLyricsBatch(songs[start..<end], store: store, localFiles: localFiles, pool: pool)

                if Task.isCancelled { return false }

                // Let interactive FTS reads interleave with the first build,
                // and keep one-time indexing from becoming sustained CPU load.
                if start + Self.lyricsBatchSize < songs.count {
                    try await Self.yieldAfterIndexBatch(startedAt: startedAt)
                }
            }

            guard !Task.isCancelled else { return false }
            let staleIDs = try await Self.lyricsStateIDs(notIn: visibleIDs, in: pool)
            if !staleIDs.isEmpty {
                try Self.removeLyricsDocuments(ids: staleIDs, in: pool)
            }
            return true
        } catch is CancellationError {
            // 每批取已存状态时遇到取消:与原先在批间看到取消一样,安静地退出。
            return false
        } catch {
            plog("🔎 Lyrics index sync failed: \(error.localizedDescription)")
            return false
        }
    }

    func synchronizeLyricsChanges(
        upserts: [Song],
        deletingIDs: Set<String>
    ) async -> Bool {
        guard !upserts.isEmpty || !deletingIDs.isEmpty else { return true }
        guard let pool = dbPool else { return false }
        do {
            let requestedIDs = Set(upserts.map(\.id)).union(deletingIDs)
            let existing = try await Self.lyricsStates(songIDs: requestedIDs, in: pool)
            let store = assetStore
            let localFiles = upserts.count >= Self.lyricsInventoryMinimumCount ? store.lyricsSearchFileNames() : nil
            for start in stride(from: 0, to: upserts.count, by: Self.lyricsBatchSize) {
                try Task.checkCancellation()
                let startedAt = ProcessInfo.processInfo.systemUptime
                let end = min(start + Self.lyricsBatchSize, upserts.count)
                var documents: [LyricsDocument] = []
                var removals: [Int64] = []
                for song in upserts[start..<end] {
                    let fileSignature = store.cachedLyricsSearchSignature(
                        songID: song.id, lyricsFileName: song.lyricsFileName, availableFileNames: localFiles
                    )
                    let inlineText = song.lyricsText?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let signature = fileSignature.map { "file:\($0)" }
                        ?? inlineText.flatMap { $0.isEmpty ? nil : "inline:\(Self.digest($0))" }
                    guard let signature else {
                        if let old = existing[song.id], old.id >= 0 { removals.append(old.id) }
                        continue
                    }
                    guard existing[song.id]?.signature != signature else { continue }
                    let lines = fileSignature == nil ? Self.lines(fromPlainText: inlineText)
                        : store.cachedLyricsForSearch(songID: song.id, lyricsFileName: song.lyricsFileName)
                            ?? Self.lines(fromPlainText: inlineText)
                    guard let lines, !lines.isEmpty else { continue }
                    documents.append(Self.makeLyricsDocument(songID: song.id, signature: signature, lines: lines))
                }
                if !removals.isEmpty { try Self.removeLyricsDocuments(ids: removals, in: pool) }
                if !documents.isEmpty { try Self.upsertLyricsDocuments(documents, in: pool) }
                if !removals.isEmpty || !documents.isEmpty {
                    await lyricsBatchDidWriteForTesting?(removals.count + documents.count)
                }
                if end < upserts.count || !deletingIDs.isEmpty {
                    try await Self.yieldAfterIndexBatch(startedAt: startedAt)
                }
            }
            let removed = deletingIDs.compactMap { existing[$0]?.id }.filter { $0 >= 0 }
            for start in stride(from: 0, to: removed.count, by: Self.lyricsBatchSize) {
                try Task.checkCancellation()
                let startedAt = ProcessInfo.processInfo.systemUptime
                let end = min(start + Self.lyricsBatchSize, removed.count)
                try Self.removeLyricsDocuments(ids: Array(removed[start..<end]), in: pool)
                await lyricsBatchDidWriteForTesting?(end - start)
                if end < removed.count { try await Self.yieldAfterIndexBatch(startedAt: startedAt) }
            }
            return !Task.isCancelled
        } catch is CancellationError {
            return false
        } catch {
            plog("🔎 Lyrics index delta failed: \(error.localizedDescription)")
            return false
        }
    }

    struct StoredMetadataState: Sendable {
        let id: Int64
        let fingerprint: String
    }

    struct StoredLyricsState: Sendable {
        let id: Int64
        let signature: String
    }

    private struct MetadataDocument {
        let title: String
        let artist: String
        let album: String
        let initials: String
        let compact: String
    }

    struct LyricsDocument {
        let songID: String
        let signature: String
        let originalText: String
        let pinyinText: String
        let compactPinyin: String
        let initials: String
        let timestamps: [TimeInterval]
    }

    private struct LyricsHit {
        let songID: String
        let snippet: String
        let timestamp: TimeInterval
    }

    private struct NormalizedLatinQuery {
        let spaced: String
        let compact: String
    }

    /// 已存状态里歌不在 `songIDs` 里的那些行(按游标逐行看,不建整表字典)。
    private static func metadataStateIDs(notIn songIDs: Set<String>, in pool: DatabasePool) async throws -> [Int64] {
        try await pool.read { db in
            var result: [Int64] = []
            let rows = try Row.fetchCursor(db, sql: "SELECT id, songID FROM metadataSearchState")
            while let row = try rows.next() {
                try Task.checkCancellation()
                let songID: String = row["songID"]
                if !songIDs.contains(songID) { result.append(row["id"]) }
            }
            return result
        }
    }

    private static func metadataStates(
        songIDs: Set<String>,
        in pool: DatabasePool
    ) async throws -> [String: StoredMetadataState] {
        guard !songIDs.isEmpty else { return [:] }
        return try await pool.read { db in
            var result: [String: StoredMetadataState] = [:]
            result.reserveCapacity(songIDs.count)
            let ids = Array(songIDs)
            for start in stride(from: 0, to: ids.count, by: 500) {
                try Task.checkCancellation()
                let batch = Array(ids[start..<min(start + 500, ids.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let rows = try Row.fetchAll(db,
                    sql: "SELECT id, songID, fingerprint FROM metadataSearchState WHERE songID IN (\(placeholders))",
                    arguments: StatementArguments(batch))
                for row in rows {
                    let id: Int64 = row["id"]
                    let songID: String = row["songID"]
                    let fingerprint: String = row["fingerprint"]
                    result[songID] = StoredMetadataState(id: id, fingerprint: fingerprint)
                }
            }
            return result
        }
    }

    /// 歌词文档里歌不在 `songIDs` 里的那些行。
    private static func lyricsStateIDs(notIn songIDs: Set<String>, in pool: DatabasePool) async throws -> [Int64] {
        try await pool.read { db in
            var result: [Int64] = []
            let rows = try Row.fetchCursor(db, sql: "SELECT id, songID FROM lyricsSearchDocuments")
            while let row = try rows.next() {
                try Task.checkCancellation()
                let songID: String = row["songID"]
                if !songIDs.contains(songID) { result.append(row["id"]) }
            }
            return result
        }
    }

    static func lyricsStates(
        songIDs: Set<String>,
        in pool: DatabasePool
    ) async throws -> [String: StoredLyricsState] {
        guard !songIDs.isEmpty else { return [:] }
        return try await pool.read { db in
            var result: [String: StoredLyricsState] = [:]
            result.reserveCapacity(songIDs.count)
            let ids = Array(songIDs)
            for start in stride(from: 0, to: ids.count, by: 500) {
                try Task.checkCancellation()
                let batch = Array(ids[start..<min(start + 500, ids.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let rows = try Row.fetchAll(db,
                    sql: "SELECT id, songID, signature FROM lyricsSearchDocuments WHERE songID IN (\(placeholders))",
                    arguments: StatementArguments(batch))
                for row in rows {
                    let id: Int64 = row["id"]
                    let songID: String = row["songID"]
                    let signature: String = row["signature"]
                    result[songID] = StoredLyricsState(id: id, signature: signature)
                }
            }
            return result
        }
    }

    private static func lyricsSignature(
        songID: String,
        in pool: DatabasePool
    ) throws -> String? {
        try pool.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT signature FROM lyricsSearchDocuments WHERE songID = ?",
                arguments: [songID]
            )
        }
    }

    static func upsertLyricsDocuments(_ documents: [LyricsDocument], in pool: DatabasePool) throws {
        guard !documents.isEmpty else { return }
        try pool.write { db in
            for document in documents {
                let existingID = try Int64.fetchOne(
                    db,
                    sql: "SELECT id FROM lyricsSearchDocuments WHERE songID = ?",
                    arguments: [document.songID]
                )
                let timestamps = try JSONEncoder().encode(document.timestamps)
                if let existingID {
                    try db.execute(
                        sql: """
                        UPDATE lyricsSearchDocuments
                        SET signature = ?, originalText = ?, pinyinText = ?,
                            compactPinyin = ?, initials = ?, timestamps = ?
                        WHERE id = ?
                        """,
                        arguments: [document.signature, document.originalText, document.pinyinText, document.compactPinyin, document.initials, timestamps, existingID]
                    )
                } else {
                    try db.execute(
                        sql: """
                        INSERT INTO lyricsSearchDocuments
                            (songID, signature, originalText, pinyinText, compactPinyin, initials, timestamps)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                        arguments: [document.songID, document.signature, document.originalText, document.pinyinText, document.compactPinyin, document.initials, timestamps]
                    )
                }
            }
        }
    }

    static func removeLyricsDocuments(ids: [Int64], in pool: DatabasePool) throws {
        guard !ids.isEmpty else { return }
        try pool.write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM lyricsSearchDocuments WHERE id = ?", arguments: [id])
            }
        }
    }

    private static func matchingSongIDs(
        pool: DatabasePool,
        ftsTable: String,
        stateTable: String,
        pattern: String,
        limit: Int
    ) throws -> [String] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT state.songID
                FROM \(ftsTable)
                JOIN \(stateTable) AS state ON state.id = \(ftsTable).rowid
                WHERE \(ftsTable) MATCH ?
                ORDER BY rank
                LIMIT ?
                """, arguments: [pattern, limit])
            return rows.map { row in
                let songID: String = row["songID"]
                return songID
            }
        }
    }

    private static func matchingLyricsIDs(
        pool: DatabasePool,
        ftsTable: String,
        pattern: String,
        limit: Int
    ) throws -> [String] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT documents.songID
                FROM \(ftsTable)
                JOIN lyricsSearchDocuments AS documents ON documents.id = \(ftsTable).rowid
                WHERE \(ftsTable) MATCH ?
                ORDER BY rank
                LIMIT ?
                """, arguments: [pattern, limit])
            return rows.map { row in
                let songID: String = row["songID"]
                return songID
            }
        }
    }

    private static func lyricsDocuments(
        ids: [String],
        pool: DatabasePool
    ) throws -> [String: LyricsDocument] {
        guard !ids.isEmpty else { return [:] }
        return try pool.read { db in
            var result: [String: LyricsDocument] = [:]
            result.reserveCapacity(ids.count)
            for songID in ids {
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT songID, signature, originalText, pinyinText,
                           compactPinyin, initials, timestamps
                    FROM lyricsSearchDocuments WHERE songID = ?
                    """,
                    arguments: [songID]
                ) else { continue }
                let data: Data = row["timestamps"]
                let timestamps = (try? JSONDecoder().decode([TimeInterval].self, from: data)) ?? []
                let id: String = row["songID"]
                let signature: String = row["signature"]
                let originalText: String = row["originalText"]
                let pinyinText: String = row["pinyinText"]
                let compactPinyin: String = row["compactPinyin"]
                let initials: String = row["initials"]
                result[id] = LyricsDocument(
                    songID: id,
                    signature: signature,
                    originalText: originalText,
                    pinyinText: pinyinText,
                    compactPinyin: compactPinyin,
                    initials: initials,
                    timestamps: timestamps
                )
            }
            return result
        }
    }

    private static func makeMetadataDocument(_ song: Song) -> MetadataDocument {
        let title = song.titlePinyin ?? PinyinTransformer.pinyin(song.title) ?? folded(song.title)
        let artistSource = librarySearchableArtistText(song)
        let albumSource = song.albumTitle ?? ""
        let artist = song.artistPinyin ?? PinyinTransformer.pinyin(artistSource) ?? folded(artistSource)
        let album = song.albumPinyin ?? PinyinTransformer.pinyin(albumSource) ?? folded(albumSource)
        let values = [title, artist, album]
        return MetadataDocument(
            title: title,
            artist: artist,
            album: album,
            initials: values.map(initialsFromPinyin).joined(separator: " "),
            compact: values.map(compactLatin).joined(separator: " ")
        )
    }

    static func makeLyricsDocument(
        songID: String,
        signature: String,
        lines: [LyricLine]
    ) -> LyricsDocument {
        let flattened = lines.flatMap { line -> [LyricLine] in
            var result = [line]
            if let background = line.background { result.append(contentsOf: background) }
            return result
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let originals = flattened.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let originalText = originals.joined(separator: "\n")

        // Transform the whole lyric in one ICU call. Newlines survive the
        // transform, preserving line/timestamp alignment without thousands of
        // per-line CoreFoundation invocations.
        let transformed = PinyinTransformer.pinyin(originalText) ?? folded(originalText)
        var pinyinLines = splitLines(transformed)
        if pinyinLines.count != originals.count {
            pinyinLines = originals.map { PinyinTransformer.pinyin($0) ?? folded($0) }
        }
        let compactLines = pinyinLines.map(compactLatin)
        let initialLines = pinyinLines.map(initialsFromPinyin)
        return LyricsDocument(
            songID: songID,
            signature: signature,
            originalText: originalText,
            pinyinText: pinyinLines.joined(separator: "\n"),
            compactPinyin: compactLines.joined(separator: "\n"),
            initials: initialLines.joined(separator: "\n"),
            timestamps: flattened.map(\.timestamp)
        )
    }

    private static func originalLyricsMatch(
        _ document: LyricsDocument,
        query: String
    ) -> (snippet: String, timestamp: TimeInterval)? {
        let lines = splitLines(document.originalText)
        guard let index = lines.firstIndex(where: {
            $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
        }) else { return nil }
        return snippet(document: document, lineIndex: index)
    }

    private static func pinyinLyricsMatch(
        _ document: LyricsDocument,
        query: NormalizedLatinQuery
    ) -> (snippet: String, timestamp: TimeInterval)? {
        let pinyin = splitLines(document.pinyinText)
        let compact = splitLines(document.compactPinyin)
        let initials = splitLines(document.initials)
        let count = min(pinyin.count, compact.count, initials.count)
        guard count > 0 else { return nil }
        for index in 0..<count {
            if (!query.spaced.isEmpty && pinyin[index].localizedCaseInsensitiveContains(query.spaced))
                || (!query.compact.isEmpty && compact[index].contains(query.compact))
                || (!query.compact.isEmpty && initials[index].contains(query.compact)) {
                return snippet(document: document, lineIndex: index)
            }
        }
        return nil
    }

    private static func snippet(
        document: LyricsDocument,
        lineIndex: Int
    ) -> (snippet: String, timestamp: TimeInterval)? {
        let lines = splitLines(document.originalText)
        guard lines.indices.contains(lineIndex) else { return nil }
        let lower = max(0, lineIndex - 1)
        let upper = min(lines.count - 1, lineIndex + 1)
        var snippetLines = Array(lines[lower...upper])
        if lower > 0 { snippetLines[0] = "..." + snippetLines[0] }
        if upper < lines.count - 1 { snippetLines[snippetLines.count - 1] += "..." }
        let timestamp = document.timestamps.indices.contains(lineIndex)
            ? document.timestamps[lineIndex]
            : 0
        return (snippetLines.joined(separator: "\n"), timestamp)
    }

    private static func metadataFingerprint(_ song: Song, path: String) -> String {
        digest([
            song.title,
            song.artistName ?? "",
            song.sourceArtistNames?.joined(separator: "\u{1F}") ?? "",
            song.albumTitle ?? "",
            song.genre ?? "",
            song.titlePinyin ?? "",
            song.artistPinyin ?? "",
            song.albumPinyin ?? "",
            path
        ].joined(separator: "\u{1F}"))
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedLatinQuery(_ text: String) -> NormalizedLatinQuery {
        let value = folded(text)
        let spacedScalars = value.unicodeScalars.map { scalar -> UnicodeScalar in
            CharacterSet.alphanumerics.contains(scalar) ? scalar : UnicodeScalar(32)!
        }
        let spaced = String(String.UnicodeScalarView(spacedScalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return NormalizedLatinQuery(spaced: spaced, compact: compactLatin(spaced))
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).lowercased()
    }

    private static func compactLatin(_ text: String) -> String {
        let scalars = folded(text).unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func initialsFromPinyin(_ text: String) -> String {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .compactMap(\.first)
            .map(String.init)
            .joined()
            .lowercased()
    }

    private static func splitLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    static func lines(fromPlainText text: String?) -> [LyricLine]? {
        guard let text else { return nil }
        let lines = splitLines(text)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        return lines.map { LyricLine(timestamp: 0, text: $0) }
    }

    private static func metadataContainsLiteral(_ song: Song, query: String) -> Bool {
        song.title.localizedCaseInsensitiveContains(query)
            || otherMetadataContainsLiteral(song, query: query)
    }

    private static func otherMetadataContainsLiteral(_ song: Song, query: String) -> Bool {
        librarySearchableArtistText(song).localizedCaseInsensitiveContains(query)
            || song.albumTitle?.localizedCaseInsensitiveContains(query) == true
            || song.genre?.localizedCaseInsensitiveContains(query) == true
    }

    // Trigram FTS cannot serve short Han queries. Keep looking for titles even
    // after album or artist hits have filled the candidate limit.
    private static func shortMetadataIDs(
        in songs: [Song], query: String, excluding excluded: Set<String>, limit: Int
    ) throws -> [String] {
        guard limit > 0 else { return [] }
        let locale = Locale.current
        var exactTitles: [String] = []
        var partialTitles: [String] = []
        var otherMatches: [String] = []
        var seen = excluded
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 512) { try Task.checkCancellation() }
            guard !seen.contains(song.id) else { continue }
            let title = song.title
            if let range = title.range(of: query, options: .caseInsensitive, locale: locale) {
                if range == title.startIndex..<title.endIndex {
                    exactTitles.append(song.id)
                    if exactTitles.count == limit { break }
                } else {
                    guard exactTitles.count + partialTitles.count < limit else { continue }
                    partialTitles.append(song.id)
                }
            } else {
                guard exactTitles.count + partialTitles.count + otherMatches.count < limit,
                      otherMetadataContainsLiteral(song, query: query) else { continue }
                otherMatches.append(song.id)
            }
            seen.insert(song.id)
        }
        return Array((exactTitles + partialTitles + otherMatches).prefix(limit))
    }

    private func pathMatches(_ query: String, song: Song, sourceType: MusicSourceType?) -> Bool {
        if let path = song.serverFilePath { return path.localizedCaseInsensitiveContains(query) }
        guard sourceType?.isServerLibrary != true, sourceType != .upnp,
              SongPathPresentationPolicy.displayPathMayContain(filePath: song.filePath, query: query) else { return false }
        if let cached = searchDisplayPaths[song.id],
           cached.filePath == song.filePath, cached.sourceID == song.sourceID, cached.sourceType == sourceType {
            return cached.value?.localizedCaseInsensitiveContains(query) == true
        }
        let path = SongPathPresentationPolicy.displayPath(for: song, sourceType: sourceType)
        // 记满了就不再往里放: 预筛之后还要算的多半是同一批歌, 不值得为它整库常驻。
        if searchDisplayPaths.count < Self.searchDisplayPathLimit {
            searchDisplayPaths[song.id] = SearchDisplayPath(filePath: song.filePath, sourceID: song.sourceID,
                                                           sourceType: sourceType, value: path)
        }
        return path?.localizedCaseInsensitiveContains(query) == true
    }

    private static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
                return true
            default:
                return false
            }
        }
    }

    private static func quotedFTS(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func appendUnique(_ ids: [String], to output: inout [String], seen: inout Set<String>) {
        for id in ids where !seen.contains(id) {
            seen.insert(id)
            output.append(id)
        }
    }
}

enum MusicDiscoveryReason: String, Sendable {
    case sameArtist
    case sameAlbum
    case sameGenre
    case sameEra
    case similarDuration
    case sameFolder
    case recentFavorite
    case notRecentlyPlayed
    case newToLibrary
    case libraryPick

    var localizationKey: String { "discovery_reason_\(rawValue)" }
}

struct MusicDiscoveryResult: Identifiable, Equatable, Sendable {
    let song: Song
    let score: Double
    let reasons: [MusicDiscoveryReason]

    var id: String { song.id }
    var primaryReason: MusicDiscoveryReason { reasons.first ?? .libraryPick }
}

/// 「封面流」(#191)两侧：播放队列里刚放过的几首在左、接下来要放的在右，都按离当前由近到远排。
/// 和连按「上一首」「下一首」走过的路一样（随机时按本轮的实际顺序），浏览到第几张、选中它都落在同一首上。
/// 手机与 Mac 由 `AudioPlayerService.albumFlowNeighbors(perSide:)` 给，电视由 `TVStore` 给。
struct AlbumFlowNeighbors: Equatable {
    struct Item: Equatable {
        /// 队列条目的身份：同一首歌在队列里出现两次也是两张。换歌时每张沿用自己的身份，
        /// 舞台据此把整排滑过去，而不是原地换图；浏览中的那张也靠它在队列变了之后找回来。
        let id: String
        let song: Song
        /// 在播放队列里的位置。电视选中一张时按它直接跳过去；手机与 Mac 沿播放顺序数格子，不用它。
        var queueIndex: Int? = nil

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id
                && lhs.song.id == rhs.song.id
                && lhs.song.coverArtFileName == rhs.song.coverArtFileName
        }
    }

    /// 中间这张（正在播的这一条）的身份，和两侧同一次刷新换上。
    var centerID: String?
    var before: [Item] = []
    var after: [Item] = []

    /// 舞台按偏移量取封面：-1、-2… 在左，1、2… 在右。
    func song(at offset: Int) -> Song? {
        item(at: offset)?.song
    }

    /// 偏移量上那一张的身份；0 是中间这张。
    func itemID(at offset: Int) -> String? {
        offset == 0 ? centerID : item(at: offset)?.id
    }

    /// 偏移量上那一张在播放队列里的位置（只有电视给）。
    func queueIndex(at offset: Int) -> Int? {
        item(at: offset)?.queueIndex
    }

    /// 身份为 `id` 的那一张现在在哪（0 是中间这张）；已经不在两侧了为 nil。
    func offset(ofItemID id: String) -> Int? {
        if id == centerID { return 0 }
        if let index = before.firstIndex(where: { $0.id == id }) { return -(index + 1) }
        if let index = after.firstIndex(where: { $0.id == id }) { return index + 1 }
        return nil
    }

    private func item(at offset: Int) -> Item? {
        if offset < 0, before.indices.contains(-offset - 1) { return before[-offset - 1] }
        if offset > 0, after.indices.contains(offset - 1) { return after[offset - 1] }
        return nil
    }
}

enum MusicDiscoveryEngine {
    struct RecommendationSnapshot: Sendable {
        // crash-pattern: allow library-array-property 有界推荐计算输入快照
        let songs: [Song]
        // crash-pattern: allow library-array-property 最近播放种子快照(上限 100)
        let recentSongs: [Song]
        let historyEntries: [PlayHistoryStore.Entry]
        let now: Date
        /// `MusicLibrary.musicSongsRevision` when `songs` came from the library;
        /// lets the feature index be reused until the song list changes.
        var libraryRevision: UInt64? = nil
        /// Songs the listener disliked (#193): never recommended, never a seed.
        // crash-pattern: allow song-id-collection-property 推荐排除集合(不喜欢与最近播放)
        var excludedSongIDs: Set<String> = []

        /// 做法在 `makeInput(rows:)`(歌曲模型不在内存里时种子在目录建的特征表里认)。
        func makeInput() -> RecommendationInput {
            makeInput(rows: SongDiscoveryRows(songs))
        }
    }

    struct RecommendationInput: Sendable {
        /// Candidate songs. Songs that are not playable are skipped by the
        /// engine, so the library's list can be passed without filtering.
        // crash-pattern: allow library-array-property 纯推荐评分有界输入切片
        let songs: [Song]
        let recentWeekIDs: Set<String>
        let recentMonthIDs: Set<String>
        let topArtists: Set<String>
        let seedIDs: [String]
        let now: Date
        var libraryRevision: UInt64? = nil
        /// Never recommended (#193). The feature index stays shared with the
        /// rest of the library, so these are skipped while scoring instead.
        // crash-pattern: allow song-id-collection-property 纯推荐评分排除集合
        var excludedSongIDs: Set<String> = []
    }

    @MainActor
    static func similarSongs(
        to seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 24
    ) -> [MusicDiscoveryResult] {
        if let catalogResults = similarSongsNow(to: seed, in: library, history: history, limit: limit) {
            return catalogResults
        }
        let recentIDs = Set(history.entries(in: .month).map(\.songID))
        let songs = library.catalogScopedSongs(.visibleMusic)
        let index = featureIndex(for: songs, revision: library.musicSongsRevision)
        let ranked = similarSongs(
            to: seed,
            songs: songs,
            index: index,
            recentIDs: recentIDs,
            excluding: library.dislikedSongIDs,
            limit: max(limit * 4, 60)
        )
        return mixed(seed: seed, sources: [ranked], limit: limit, limits: .similarList)
    }

    /// 几路候选按专辑、艺人限量后轮流出歌(`SongRadioMixPolicy`),不含种子。
    static func mixed(
        seed: Song,
        sources: [[MusicDiscoveryResult]],
        fallback: [MusicDiscoveryResult] = [],
        excluding excluded: Set<String> = [],
        limit: Int,
        limits: SongRadioMixPolicy.Limits
    ) -> [MusicDiscoveryResult] {
        var resultsByID: [String: MusicDiscoveryResult] = [:]
        var groups: [String: RadioGroups] = [seed.id: RadioGroups(seed)]
        for result in sources.joined() + fallback where resultsByID[result.song.id] == nil {
            resultsByID[result.song.id] = result
            groups[result.song.id] = RadioGroups(result.song)
        }
        let ids = SongRadioMixPolicy.compose(
            seedID: seed.id,
            sources: sources.map { $0.map(\.song.id) },
            fallback: fallback.map(\.song.id),
            excluding: excluded,
            limit: limit,
            limits: limits,
            album: { groups[$0]?.album },
            artist: { groups[$0]?.artist }
        )
        return ids.compactMap { resultsByID[$0] }
    }

    /// 电台限量用的专辑、艺人归属,只按名字认(`SongRadioGrouping`)。
    struct RadioGroups {
        let album: String?
        let artist: String?

        init(_ song: Song) {
            artist = SongRadioGrouping.artistKey(song.artistName)
            album = SongRadioGrouping.albumKey(
                album: song.albumTitle,
                albumArtist: song.albumArtistName,
                artist: song.artistName
            )
        }
    }

    static func similarSongs(
        to seed: Song,
        songs: [Song],
        recentIDs: Set<String>,
        limit: Int
    ) -> [MusicDiscoveryResult] {
        similarSongs(
            to: seed,
            songs: songs,
            index: featureIndex(for: songs, revision: nil),
            recentIDs: recentIDs,
            limit: limit
        )
    }

    private static func similarSongs(
        to seed: Song,
        songs: [Song],
        index: FeatureIndex?,
        recentIDs: Set<String>,
        excluding excluded: Set<String> = [],
        limit: Int
    ) -> [MusicDiscoveryResult] {
        guard let index else { return [] }
        // 打分与排名在 `similarCandidates`(目录建的特征表上走同一份)。
        return similarCandidates(to: seed, index: index, recentIDs: recentIDs, excluding: excluded, limit: limit)
            .map { $0.result(in: songs) }
    }

    /// Songs to follow a music queue that ran out (#166): the songs most like
    /// each seed — the queue's last few — interleaved, at most three per album
    /// and five per artist, skipping `excluded` (the queue and what was just
    /// played). Off the main actor on the library's own array; the feature
    /// index is reused while `revision` holds. Each seed keeps only a bounded
    /// best-of list instead of sorting the whole library.
    static func continuationSongIDs(
        seeds: [Song],
        songs: [Song],
        revision: UInt64,
        recentIDs: Set<String>,
        excluding excluded: Set<String>,
        limit: Int,
        isCancelled: () -> Bool = { false }
    ) -> [String] {
        // 续接多在后台播放时跑:有建好的就用,没有就临时建一份用完即放,不把退后台时放掉的整库
        // 特征索引再放回缓存常驻(排序结果与缓存的那份一样)。
        guard limit > 0, !seeds.isEmpty,
              let index = featureIndex(for: songs, revision: revision, storesInCache: false, isCancelled: isCancelled)
        else { return [] }
        // 打分、各种子的榜与合并在 `continuationSongIDs(seeds:index:…)`(目录建的特征表上走同一份,R2)。
        return continuationSongIDs(
            seeds: seeds, index: index, recentIDs: recentIDs, excluding: excluded, limit: limit, isCancelled: isCancelled
        )
    }

    @MainActor
    static func recommendationInput(
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        now: Date = Date()
    ) -> RecommendationInput {
        recommendationSnapshot(in: library, history: history, now: now).makeInput()
    }

    @MainActor
    static func recommendationSnapshot(
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        now: Date = Date()
    ) -> RecommendationSnapshot {
        RecommendationSnapshot(
            songs: library.catalogScopedSongs(.visibleMusic),
            recentSongs: library.recentlyPlayedSongs(limit: 12),
            historyEntries: history.musicEntries,
            now: now,
            libraryRevision: library.musicSongsRevision,
            excludedSongIDs: library.dislikedSongIDs
        )
    }

    @MainActor
    static func recommendations(
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 12,
        now: Date = Date()
    ) -> [MusicDiscoveryResult] {
        recommendations(
            from: recommendationInput(in: library, history: history, now: now),
            limit: limit
        )
    }

    private static func recommendations(
        from input: RecommendationInput,
        limit: Int,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> [MusicDiscoveryResult] {
        let songs = input.songs
        guard limit > 0, !songs.isEmpty, !isCancelled() else { return [] }
        // 种子的位置、冷启动与整表那条路都按 `MusicDiscoveryRows` 写(目录建的特征表上走同一份)。
        guard let seedPositionByID = seedPositions(of: input.seedIDs, in: SongDiscoveryRows(songs), isCancelled: isCancelled)
        else { return [] }
        guard !seedPositionByID.isEmpty else {
            return coldStartCandidates(
                in: SongDiscoveryRows(songs),
                excluding: input.excludedSongIDs,
                limit: limit,
                now: input.now,
                isCancelled: isCancelled
            ).map { $0.result(in: songs) }
        }
        let seedPositions = input.seedIDs.compactMap { seedPositionByID[$0] }
        // Radio may already own a full index. A large Home request on its own only needs one page of features.
        let cached = reusableFeatureIndex(revision: input.libraryRevision, count: songs.count)
        if songs.count > 16_384, cached == nil {
            let seedSongs = seedPositions.map { songs[$0] }
            let selected = rankedCandidates(in: SongDiscoveryRows(songs), limit: limit, personalized: input,
                                            isCancelled: isCancelled) { visit in
                for start in stride(from: 0, to: songs.count, by: 4_096) {
                    let page = songs[start..<min(start + 4_096, songs.count)]
                    guard let index = FeatureIndex.make(songs: page, isCancelled: isCancelled) else { return false }
                    let seeds = seedSongs.map { index.feature(for: $0) }
                    guard scoreRecommendations(in: index, seeds: seeds, offset: start, input: input,
                                               isCancelled: isCancelled, visit: visit) else { return false }
                }
                return !isCancelled()
            }
            return selected.map { $0.result(in: songs) }
        }
        guard !isCancelled(),
              let index = cached ?? featureIndex(for: songs, revision: input.libraryRevision, isCancelled: isCancelled),
              !isCancelled() else { return [] }
        return indexRecommendations(
            index: index, seedPositions: seedPositions, input: input, rows: SongDiscoveryRows(songs), limit: limit,
            isCancelled: isCancelled
        ).map { $0.result(in: songs) }
    }

    static func scoreRecommendations(
        in index: FeatureIndex, seeds: [Feature], offset: Int, input: RecommendationInput,
        isCancelled: () -> Bool, visit: (Candidate) -> Void
    ) -> Bool {
        let topArtistKeys = Set(input.topArtists.compactMap { index.textKeys[$0] })
        for position in index.ids.indices {
            if position.isMultiple(of: 128), isCancelled() { return false }
            guard index.playable[position] else { continue }
            let id = index.ids[position]
            guard !input.recentWeekIDs.contains(id), !input.excludedSongIDs.contains(id) else { continue }

            var best = Match(score: 0, reasons: [])
            for seed in seeds where seed.id != id {
                let match = similarity(between: seed, and: position, in: index)
                if match.score > best.score { best = match }
            }

            var score = best.score
            var reasons = best.reasons

            let artistName = index.artistName[position]
            if artistName != FeatureIndex.noKey, topArtistKeys.contains(artistName) {
                score += 18
                reasons.insert(.recentFavorite)
            }

            if !input.recentMonthIDs.contains(id) {
                score += 12
                reasons.insert(.notRecentlyPlayed)
            }

            if input.now.timeIntervalSince(index.dateAdded[position]) <= 30 * 24 * 60 * 60 {
                score += 8
                reasons.insert(.newToLibrary)
            }

            if index.hasCoverArt[position] {
                score += 3
            }

            guard score >= 16 else { continue }
            if reasons.isEmpty { reasons = ReasonSet([.libraryPick]) }
            visit(Candidate(position: offset + position, score: score, reasons: reasons))
        }
        return !isCancelled()
    }

    @MainActor
    static func dailyRecommendations(
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 12,
        now: Date = Date()
    ) -> [MusicDiscoveryResult] {
        dailyRecommendations(
            from: recommendationInput(in: library, history: history, now: now),
            limit: limit
        )
    }

    static func dailyRecommendations(
        from input: RecommendationInput,
        limit: Int = 12,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> [MusicDiscoveryResult] {
        guard limit > 0, !isCancelled() else { return [] }
        let ranked = recommendations(
            from: input,
            limit: max(limit * 3, limit),
            isCancelled: isCancelled
        )
        return dailyOrder(ranked, now: input.now, limit: limit, isCancelled: isCancelled)
    }

    @MainActor
    static func songRadio(
        from seed: Song,
        in library: MusicLibrary,
        history: PlayHistoryStore = .shared,
        limit: Int = 48,
        now: Date = Date()
    ) -> [MusicDiscoveryResult] {
        guard seed.isPlayable else { return [] }
        if let catalog = library.discoveryCatalogNow,
           let table = MusicDiscoveryCatalogTable.cachedTable(for: catalog) {
            let snapshot = catalogRecommendationSnapshot(in: library, history: history, now: now)
            let recentMonthIDs = Set(history.entries(in: .month, now: now).map(\.songID))
            if let results = try? MusicDiscoveryCatalogPass(table: table, catalog: catalog).songRadio(
                from: seed, snapshot: snapshot, recentMonthIDs: recentMonthIDs,
                excluding: library.dislikedSongIDs, limit: limit
            ) {
                return results
            }
        }
        let songs = library.catalogScopedSongs(.visibleMusic)
        let index = featureIndex(for: songs, revision: library.musicSongsRevision)
        let recentMonthIDs = Set(history.entries(in: .month, now: now).map(\.songID))
        let fallbacks = dailyRecommendations(in: library, history: history, limit: 24, now: now)
        return songRadio(
            from: seed,
            songs: songs,
            index: index,
            recentMonthIDs: recentMonthIDs,
            fallbacks: fallbacks,
            excluding: library.dislikedSongIDs,
            limit: limit,
            now: now
        )
    }

    static func songRadio(
        from seed: Song,
        songs: [Song],
        recentMonthIDs: Set<String>,
        fallbacks: [MusicDiscoveryResult],
        limit: Int,
        now: Date
    ) -> [MusicDiscoveryResult] {
        guard seed.isPlayable else { return [] }
        return songRadio(
            from: seed,
            songs: songs,
            index: featureIndex(for: songs, revision: nil),
            recentMonthIDs: recentMonthIDs,
            fallbacks: fallbacks,
            limit: limit,
            now: now
        )
    }

    /// 按和种子的相似程度排(每天一点扰动换着顺序),再按专辑、艺人限量轮流出歌,
    /// 同一位艺人尽量不连着放;相似的不够时用每日推荐补。种子总在第一首。
    /// 以前每一步挑「最像上一首」的歌,同专辑同艺人分数最高,结果就是把种子那张专辑从头放一遍。
    private static func songRadio(
        from seed: Song,
        songs: [Song],
        index: FeatureIndex?,
        recentMonthIDs: Set<String>,
        fallbacks: [MusicDiscoveryResult],
        excluding excluded: Set<String> = [],
        limit: Int,
        now: Date
    ) -> [MusicDiscoveryResult] {
        guard limit > 1, let index else {
            return [MusicDiscoveryResult(song: seed, score: .greatestFiniteMagnitude, reasons: [.libraryPick])]
        }
        // 排名与出歌在 `radioCandidates` / `radioQueue`(目录建的特征表上走同一份)。
        let ranked = radioCandidates(
            from: seed, index: index, recentMonthIDs: recentMonthIDs, excluding: excluded, limit: limit, now: now
        ).map { $0.result(in: songs) }
        return radioQueue(seed: seed, ranked: ranked, fallbacks: fallbacks, excluding: excluded, limit: limit)
    }

    // MARK: - Feature index

    /// Reasons in the order the scoring steps add them. Every step adds a
    /// reason at most once and always in this order, so a set reproduces the
    /// list exactly.
    struct ReasonSet: Equatable {
        private static let order: [MusicDiscoveryReason] = [
            .sameAlbum, .sameArtist, .sameGenre, .sameEra, .similarDuration, .sameFolder,
            .recentFavorite, .notRecentlyPlayed, .newToLibrary, .libraryPick,
        ]
        private var bits: UInt16 = 0

        init(_ reasons: [MusicDiscoveryReason]) {
            for reason in reasons { insert(reason) }
        }

        /// 打分给的理由:位的先后与 `order` 的前六个相同。
        init(similarity reasons: DiscoverySimilarityReasons) {
            bits = reasons.rawValue
        }

        var isEmpty: Bool { bits == 0 }

        mutating func insert(_ reason: MusicDiscoveryReason) {
            guard let offset = Self.order.firstIndex(of: reason) else { return }
            bits |= 1 << UInt16(offset)
        }

        var reasons: [MusicDiscoveryReason] {
            Self.order.enumerated().compactMap { offset, reason in
                bits & (1 << UInt16(offset)) != 0 ? reason : nil
            }
        }
    }

    struct Match {
        var score: Double
        var reasons: ReasonSet

        init(score: Double, reasons: [MusicDiscoveryReason]) {
            self.score = score
            self.reasons = ReasonSet(reasons)
        }
    }

    struct Candidate {
        let position: Int
        let score: Double
        let reasons: ReasonSet

        func result(in songs: [Song]) -> MusicDiscoveryResult {
            MusicDiscoveryResult(song: songs[position], score: score, reasons: reasons.reasons)
        }
    }

    /// Heapify once, then rank only the prefix needed by the diversity passes.
    /// Position preserves the stable ordering of equal scores and dates.
    struct CandidateRanking {
        private var heap: [Candidate]
        private let dates: DiscoveryDateColumn
        private let titles: DiscoveryStringColumn?
        let artistCount: Int
        let albumCount: Int

        init?(
            _ candidates: [Candidate], in index: FeatureIndex, limit: Int, orderingByTitle: Bool = false,
            isCancelled: () -> Bool
        ) {
            heap = candidates
            dates = index.dateAdded
            titles = orderingByTitle ? index.titles : nil
            var artists = Set<Int64>()
            var albums = Set<Int64>()
            for (offset, candidate) in candidates.enumerated() {
                if offset.isMultiple(of: 512), isCancelled() { return nil }
                if artists.count < limit { artists.insert(index.artistIdentity[candidate.position]) }
                if albums.count < limit { albums.insert(index.albumIdentity[candidate.position]) }
                if artists.count >= limit, albums.count >= limit { break }
            }
            artistCount = artists.count
            albumCount = albums.count
            for parent in stride(from: heap.count / 2 - 1, through: 0, by: -1) {
                if parent.isMultiple(of: 512), isCancelled() { return nil }
                siftDown(from: parent)
            }
        }

        mutating func next() -> Candidate? {
            guard let first = heap.first else { return nil }
            let last = heap.removeLast()
            if !heap.isEmpty {
                heap[0] = last
                siftDown(from: 0)
            }
            return first
        }

        private func precedes(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if let titles {
                let comparison = titles[lhs.position].localizedCompare(titles[rhs.position])
                if comparison != .orderedSame { return comparison == .orderedAscending }
            } else if dates[lhs.position] != dates[rhs.position] {
                return dates[lhs.position] > dates[rhs.position]
            }
            return lhs.position < rhs.position
        }

        private mutating func siftDown(from start: Int) {
            var parent = start
            while parent * 2 + 1 < heap.count {
                let left = parent * 2 + 1
                let right = left + 1
                let child = right < heap.count && precedes(heap[right], heap[left]) ? right : left
                guard precedes(heap[child], heap[parent]) else { return }
                heap.swapAt(parent, child)
                parent = child
            }
        }
    }

    /// The comparison features of one song, as keys into a `FeatureIndex`.
    typealias Feature = DiscoveryFeature

    /// Struct-of-arrays feature table over one song list (`DiscoveryFeatureTable`). Every text field is
    /// case/diacritic-folded once and interned to an integer key, so scoring a 200K-song library compares
    /// integers instead of copying and re-folding strings. 整库那份写成 Caches 下的只读映射文件,常驻的
    /// 只有干净页;分页打分、按调用方给的列表临时建的仍在进程里。
    typealias FeatureIndex = DiscoveryFeatureTable

    private struct CachedFeatureIndex: Sendable {
        let revision: UInt64
        let count: Int
        let index: FeatureIndex
    }

    private struct FeatureCacheState: Sendable {
        var index: CachedFeatureIndex?
        var releaseGeneration: UInt64 = 0
    }

    private static let featureIndexCache = OSAllocatedUnfairLock(initialState: FeatureCacheState())

    static func releaseFeatureIndex() {
        featureIndexCache.withLock {
            $0.releaseGeneration &+= 1
            $0.index = nil
        }
        // 歌曲模型不在内存里时从目录建的那一份同样放掉(在建的停下)。
        MusicDiscoveryCatalogTable.release()
    }

    static var hasFeatureIndex: Bool {
        featureIndexCache.withLock { $0.index != nil }
    }

    /// 退到后台放掉之前建着的那份, 回到前台在主线程外先建好: 相似歌曲、歌曲电台在主线程上取它,
    /// 冷的话要整库走一遍。
    static func prewarmFeatureIndex(
        for songs: [Song],
        revision: UInt64,
        isCancelled: () -> Bool
    ) {
        _ = featureIndex(for: songs, revision: revision, isCancelled: isCancelled)
    }

    /// 整库特征表的映射文件。文件头记着进程标记、修订号与条数,对不上就重建。
    private static let featureTableURL = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
        .appendingPathComponent("Primuse", isDirectory: true)
        .appendingPathComponent("discovery-features.bin")

    /// 缓存里的,或本进程同一修订号写过的映射文件(退后台时放掉了映射,文件还在)。都没有时返回 nil。
    private static func reusableFeatureIndex(revision: UInt64?, count: Int) -> FeatureIndex? {
        guard let revision else { return nil }
        let (cached, generation) = featureIndexCache.withLock { state -> (FeatureIndex?, UInt64) in
            let entry = state.index
            let matches = entry?.revision == revision && entry?.count == count
            return (matches ? entry?.index : nil, state.releaseGeneration)
        }
        if let cached { return cached }
        guard let mapped = FeatureIndex.openMapped(at: featureTableURL, revision: revision, count: count) else { return nil }
        storeFeatureIndex(mapped, revision: revision, count: count, generation: generation)
        return mapped
    }

    private static func storeFeatureIndex(_ index: FeatureIndex, revision: UInt64, count: Int, generation: UInt64) {
        featureIndexCache.withLock { state in
            // A request can finish using its own index after a trim, but must not put it back in the cache.
            guard state.releaseGeneration == generation,
                  state.index.map({ $0.revision <= revision }) ?? true else { return }
            state.index = CachedFeatureIndex(revision: revision, count: count, index: index)
        }
    }

    /// The feature index for `songs`, reused while the library's music list
    /// keeps the same revision. Nil only when cancelled mid-build.
    ///
    /// 带修订号的(整库)那份写成只读映射文件再映射回来,缓存里留的是映射(干净页,内存紧时系统可以
    /// 直接丢掉再从文件读回)。写不了文件时退回进程里的一份,`storesInCache` 为 false 时不放进缓存。
    private static func featureIndex(
        for songs: [Song],
        revision: UInt64?,
        storesInCache: Bool = true,
        isCancelled: () -> Bool = { false }
    ) -> FeatureIndex? {
        guard let revision else { return FeatureIndex.make(songs: songs, isCancelled: isCancelled) }
        if let reusable = reusableFeatureIndex(revision: revision, count: songs.count) { return reusable }
        let generation = featureIndexCache.withLock { $0.releaseGeneration }
        guard let columns = DiscoveryFeatureColumns(songs: songs, isCancelled: isCancelled) else { return nil }
        if let mapped = try? FeatureIndex.writeMapped(columns, to: featureTableURL, revision: revision) {
            storeFeatureIndex(mapped, revision: revision, count: songs.count, generation: generation)
            return mapped
        }
        guard let index = try? columns.makeTable() else { return nil }
        if storesInCache {
            storeFeatureIndex(index, revision: revision, count: songs.count, generation: generation)
        }
        return index
    }

    /// Scoring over interned features; identical rules and weights to the
    /// string comparison it replaces (folded, non-empty equality). 规则本身在 `DiscoveryFeatureTable`。
    static func similarity(
        between seed: Feature,
        and position: Int,
        in index: FeatureIndex
    ) -> Match {
        let similarity = index.similarity(between: seed, at: position)
        var match = Match(score: similarity.score, reasons: [])
        match.reasons = ReasonSet(similarity: similarity.reasons)
        return match
    }

    /// `diversifiedRecommendations` over index positions.
    static func diversified(
        _ rankedCandidates: [Candidate],
        limit: Int,
        in index: FeatureIndex
    ) -> [Candidate] {
        var offset = 0
        return diversified(limit: limit, in: index, nextCandidate: {
            guard offset < rankedCandidates.count else { return nil }
            defer { offset += 1 }
            return rankedCandidates[offset]
        })
    }

    static func diversified(
        limit: Int, in index: FeatureIndex,
        artistCount: Int? = nil, albumCount: Int? = nil,
        isCancelled: () -> Bool = { false },
        nextCandidate: () -> Candidate?
    ) -> [Candidate] {
        diversified(limit: limit, idAt: { index.ids[$0] },
                    groupsAt: { (index.artistIdentity[$0], index.albumIdentity[$0]) },
                    artistCount: artistCount, albumCount: albumCount,
                    isCancelled: isCancelled, nextCandidate: nextCandidate)
    }

    static func diversified<Artist: Hashable, Album: Hashable>(
        limit: Int, idAt: (Int) -> String, groupsAt: (Int) -> (Artist, Album),
        artistCount: Int? = nil, albumCount: Int? = nil, truncated: Bool = false,
        isCancelled: () -> Bool, nextCandidate: () -> Candidate?
    ) -> [Candidate] {
        guard limit > 0 else { return [] }
        // 与先整份 `uniqued` 再挑逐项相同, 只是去重只做到挑够为止: 冷启动时
        // 候选是整库, 整份去重要为百万首各建一项集合。
        var ranked: [Candidate] = []
        var rankedIDs = Set<String>()
        func rankedCandidate(at offset: Int) -> Candidate? {
            while ranked.count <= offset, !isCancelled(), let candidate = nextCandidate() {
                if rankedIDs.insert(idAt(candidate.position)).inserted { ranked.append(candidate) }
            }
            return offset < ranked.count ? ranked[offset] : nil
        }
        var output: [Candidate] = []
        var selectedIDs = Set<String>()
        var artistCounts: [Artist: Int] = [:]
        var albumCounts: [Album: Int] = [:]

        func appendPass(maxPerArtist: Int?, maxPerAlbum: Int?) -> Bool {
            var capacity = limit
            if let maxPerArtist, let artistCount { capacity = min(capacity, artistCount * maxPerArtist) }
            if let maxPerAlbum, let albumCount { capacity = min(capacity, albumCount * maxPerAlbum) }
            guard output.count < capacity else { return true }
            var offset = 0
            while output.count < capacity, !isCancelled(), let candidate = rankedCandidate(at: offset) {
                offset += 1
                let id = idAt(candidate.position)
                guard !selectedIDs.contains(id) else { continue }
                let (artistKey, albumKey) = groupsAt(candidate.position)
                if let maxPerArtist, artistCounts[artistKey, default: 0] >= maxPerArtist {
                    continue
                }
                if let maxPerAlbum, albumCounts[albumKey, default: 0] >= maxPerAlbum {
                    continue
                }
                selectedIDs.insert(id)
                artistCounts[artistKey, default: 0] += 1
                albumCounts[albumKey, default: 0] += 1
                output.append(candidate)
            }
            return !truncated || output.count == capacity
        }

        guard appendPass(maxPerArtist: 1, maxPerAlbum: 1),
              appendPass(maxPerArtist: 2, maxPerAlbum: 1),
              appendPass(maxPerArtist: 2, maxPerAlbum: 2),
              appendPass(maxPerArtist: nil, maxPerAlbum: nil) else { return [] }
        return isCancelled() ? [] : output
    }

    /// Keeps the strongest tracks first while preventing one artist or album
    /// from occupying the whole recommendation surface. The final unrestricted
    /// pass still fills small or single-artist libraries instead of returning
    /// an unnecessarily short queue.
    static func diversifiedRecommendations(
        _ rankedResults: [MusicDiscoveryResult],
        limit: Int
    ) -> [MusicDiscoveryResult] {
        guard limit > 0 else { return [] }
        let ranked = uniqued(rankedResults)
        var output: [MusicDiscoveryResult] = []
        var selectedIDs = Set<String>()
        var artistCounts: [String: Int] = [:]
        var albumCounts: [String: Int] = [:]

        func appendPass(maxPerArtist: Int?, maxPerAlbum: Int?) {
            guard output.count < limit else { return }
            for result in ranked where output.count < limit && !selectedIDs.contains(result.song.id) {
                let artistKey = artistIdentity(result.song)
                let albumKey = albumIdentity(result.song, artistKey: artistKey)
                if let maxPerArtist, artistCounts[artistKey, default: 0] >= maxPerArtist {
                    continue
                }
                if let maxPerAlbum, albumCounts[albumKey, default: 0] >= maxPerAlbum {
                    continue
                }
                selectedIDs.insert(result.song.id)
                artistCounts[artistKey, default: 0] += 1
                albumCounts[albumKey, default: 0] += 1
                output.append(result)
            }
        }

        appendPass(maxPerArtist: 1, maxPerAlbum: 1)
        appendPass(maxPerArtist: 2, maxPerAlbum: 1)
        appendPass(maxPerArtist: 2, maxPerAlbum: 2)
        appendPass(maxPerArtist: nil, maxPerAlbum: nil)
        return output
    }

    private static func uniqued(_ results: [MusicDiscoveryResult]) -> [MusicDiscoveryResult] {
        var seen = Set<String>()
        var output: [MusicDiscoveryResult] = []
        for result in results where seen.insert(result.song.id).inserted {
            output.append(result)
        }
        return output
    }

    private static func artistIdentity(_ song: Song) -> String {
        if let artistID = song.artistID, !normalized(artistID).isEmpty {
            return "id:\(normalized(artistID))"
        }
        if let artistName = song.artistName, !normalized(artistName).isEmpty {
            return "name:\(normalized(artistName))"
        }
        return "song:\(song.id)"
    }

    private static func albumIdentity(_ song: Song, artistKey: String) -> String {
        if let albumID = song.albumID, !normalized(albumID).isEmpty {
            return "id:\(normalized(albumID))"
        }
        if let albumTitle = song.albumTitle, !normalized(albumTitle).isEmpty {
            return "title:\(artistKey):\(normalized(albumTitle))"
        }
        return "song:\(song.id)"
    }

    /// 与特征表同一套折叠(`DiscoveryFeatureText`)。
    static func normalized(_ text: String) -> String {
        DiscoveryFeatureText.normalized(text)
    }

    static func stableNoise(_ id: String) -> Double {
        let sum = id.unicodeScalars.reduce(0) { ($0 &+ Int($1.value)) % 997 }
        return Double(sum) / 997.0
    }

    static func stableDailyNoise(_ id: String, now: Date) -> Double {
        stableDailyNoise(id, day: dailyNoiseDay(now))
    }

    static func dailyNoiseDay(_ now: Date) -> Int {
        Calendar.current.ordinality(of: .day, in: .era, for: now) ?? 0
    }

    static func stableDailyNoise(_ id: String, day: Int) -> Double {
        let mixed = "\(id):\(day)"
        let sum = mixed.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 997 }
        return Double(sum) / 997.0
    }
}

/// Global in-memory music library shared across the app
enum LibraryMaintenanceDisposition: Sendable, Equatable {
    case immediate
    /// Long cap (`maximumDeferredMaintenanceInterval`): hours-long backfills.
    case deferred
    /// Short cap (`incrementalScanMaintenanceInterval(lastRebuildSeconds:)`):
    /// a scan's intermediate flushes. They still coalesce, but the visible
    /// catalogue lags the scan by a few seconds — longer only on libraries
    /// whose rebuild itself takes seconds.
    case deferredIncremental
}

enum LibraryReviewKind: String, Codable, CaseIterable, Sendable {
    case song
    case album
    case playlist
    case genre
}

struct LibraryReviewSubject: Codable, Hashable, Sendable {
    let kind: LibraryReviewKind
    let entityID: String

    var storageKey: String { "\(kind.rawValue):\(entityID)" }

    static func song(_ id: String) -> Self { Self(kind: .song, entityID: id) }
    static func album(_ id: String) -> Self { Self(kind: .album, entityID: id) }
    static func playlist(_ id: String) -> Self { Self(kind: .playlist, entityID: id) }
    static func genre(_ id: String) -> Self { Self(kind: .genre, entityID: id) }
}

struct LibraryReview: Codable, Hashable, Identifiable, Sendable {
    let subject: LibraryReviewSubject
    let rating: Int?
    let comment: String
    let updatedAt: Date
    let deletedAt: Date?
    // Numeric clocks retain sub-second edits through ISO8601 snapshots.
    var ratingModifiedAt: TimeInterval? = nil
    var commentModifiedAt: TimeInterval? = nil
    var serverRatingTarget: ServerSongRatingTarget? = nil
    /// 这个评分是扫描时从服务端读回来的(别的客户端打的),不是在本机打的。
    /// 本机一改就清掉;界面据此写「来自 <服务器名>」。
    var ratingFromServer: Bool? = nil

    var id: String { subject.storageKey }
    var isDeleted: Bool { deletedAt != nil }
    var ratingVersion: TimeInterval { ratingModifiedAt ?? updatedAt.timeIntervalSince1970 }
    var commentVersion: TimeInterval { commentModifiedAt ?? updatedAt.timeIntervalSince1970 }
}

struct ServerSongRatingTarget: Codable, Hashable, Sendable {
    enum ItemKind: String, Codable, Sendable {
        case album
    }

    let sourceID: String
    let itemID: String
    let accountFingerprint: String
    /// nil 是歌曲(旧数据都是);专辑时 `itemID` 是服务端的专辑 id。
    var itemKind: ItemKind? = nil

    var isAlbum: Bool { itemKind == .album }

    static func album(serverAlbumID: String, source: MusicSource) -> Self? {
        guard ServerRatingWritebackPolicy.supportsAlbumRatings(source.type), !serverAlbumID.isEmpty else {
            return nil
        }
        return Self(
            sourceID: source.id, itemID: serverAlbumID,
            accountFingerprint: MusicSourceScopeFingerprint.make(for: source, includeSourceID: true),
            itemKind: .album
        )
    }

    /// `accountFingerprint` 是整库逐首调用时在循环外算好的那份:指纹要算一次 SHA256,
    /// 每首都算一遍在几千首的源上就是上百毫秒。
    static func make(song: Song, source: MusicSource, accountFingerprint: String? = nil) -> Self? {
        guard ServerRatingWritebackPolicy.supports(source.type), source.id == song.sourceID,
              !song.isCueTrack, !song.isStreamDescriptor,
              let itemID = ServerRatingWritebackPolicy.songID(
                fromConnectorPath: song.filePath, sourceType: source.type
              ) else { return nil }
        return Self(
            sourceID: source.id, itemID: itemID,
            accountFingerprint: accountFingerprint
                ?? MusicSourceScopeFingerprint.make(for: source, includeSourceID: true)
        )
    }
}

enum LibraryReviewPreferences {
    static let enabledKey = "primuse.library.ratingsAndComments.enabled"
    static let maximumCommentLength = 2_000

    static func normalizedRating(_ rating: Int?) -> Int? {
        rating.flatMap { (1...5).contains($0) ? $0 : nil }
    }

    static func normalizedComment(_ comment: String) -> String {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(maximumCommentLength))
    }
}

enum LibraryReviewReconciliationPolicy {
    static func winner(local: LibraryReview, remote: LibraryReview) -> LibraryReview {
        let rating: LibraryReview
        if local.ratingVersion != remote.ratingVersion {
            rating = local.ratingVersion > remote.ratingVersion ? local : remote
        } else {
            // Legacy snapshots may have lost ordering within a second. Prefer
            // an explicit clear over reviving a star from that same second.
            func key(_ review: LibraryReview) -> String {
                "\(review.rating == nil ? 1 : 0):\(review.rating ?? 0):\(review.serverRatingTarget?.accountFingerprint ?? ""):"
                    + "\(review.serverRatingTarget?.itemID ?? "")"
            }
            rating = key(local) >= key(remote) ? local : remote
        }
        let comment: LibraryReview
        if local.commentVersion != remote.commentVersion {
            comment = local.commentVersion > remote.commentVersion ? local : remote
        } else {
            let localKey = "\(local.isDeleted ? 1 : 0):\(local.comment)"
            let remoteKey = "\(remote.isDeleted ? 1 : 0):\(remote.comment)"
            comment = localKey >= remoteKey ? local : remote
        }
        let date = Date(timeIntervalSince1970: max(rating.ratingVersion, comment.commentVersion))
        var merged = LibraryReview(
            subject: local.subject, rating: rating.rating, comment: comment.comment,
            updatedAt: date,
            deletedAt: rating.rating == nil && comment.comment.isEmpty ? date : nil
        )
        merged.ratingModifiedAt = rating.ratingModifiedAt
        merged.commentModifiedAt = comment.commentModifiedAt
        // Preserve independent clocks even when one side came from an old client.
        if rating.ratingVersion != date.timeIntervalSince1970 {
            merged.ratingModifiedAt = rating.ratingVersion
        }
        if comment.commentVersion != date.timeIntervalSince1970 {
            merged.commentModifiedAt = comment.commentVersion
        }
        merged.serverRatingTarget = rating.serverRatingTarget
        merged.ratingFromServer = rating.ratingFromServer
        return merged
    }

    /// 两条评分说的是同一件事:分数、评论、删没删、两个修改时间和服务端绑定都一样。
    /// `winner` 每次都重新构造一条,`updatedAt` 之类的派生字段不必逐字相同。
    static func isEquivalent(_ lhs: LibraryReview, _ rhs: LibraryReview) -> Bool {
        lhs.subject == rhs.subject
            && lhs.rating == rhs.rating
            && lhs.comment == rhs.comment
            && lhs.isDeleted == rhs.isDeleted
            && lhs.ratingVersion == rhs.ratingVersion
            && lhs.commentVersion == rhs.commentVersion
            && lhs.serverRatingTarget == rhs.serverRatingTarget
            && lhs.ratingFromServer == rhs.ratingFromServer
    }
}

/// 库的发布状态。`.preparing` 表示可观察模型尚未装载完成:
/// 此时既不落盘, 也不直接应用突变(见 MusicLibrary 的 S1/S2 不变量)。
enum LibraryReadiness: Equatable, Sendable {
    case preparing
    case ready
}

/// 一张专辑 / 一个艺人自己的封面版本, 见 `MusicLibrary.scopedPreferredArtworkSong`。
@MainActor
@Observable
final class LibraryArtworkLookupToken {
    fileprivate(set) var revision = 0
}

@MainActor
@Observable
final class MusicLibrary {
    @ObservationIgnored private var memoryPressureObservation: LibraryMemoryPressureObservation?
    @ObservationIgnored var songMutationGeneration: UInt64 = 0
    var artistNameConfiguration: ArtistNameConfiguration
    @ObservationIgnored var albumArtistFolders: AlbumArtistFolderIndex = .empty
    private var artistDisplayNameCache: [ArtistDisplayNameCacheKey: ArtistDisplayNameCacheEntry] = [:]
    var allPlaylists: [Playlist] = [] {
        didSet { pinnedSongIDsByPlaylist = Self.pinnedSongIndex(allPlaylists) }
    }
    // crash-pattern: allow song-id-collection-property 用户手动置顶的歌单成员索引
    @ObservationIgnored private var pinnedSongIDsByPlaylist: [String: [String]] = [:]
    var artworkOverridesByOwner: [String: LibraryArtworkOverride] = [:]
    var libraryReviewsBySubject: [String: LibraryReview] = [:] {
        didSet { libraryReviewCloudKeyMap = nil }
    }
    private var libraryInsightRecordsByID: [String: LibraryInsightRecord] = [:]
    private var generatedChaptersByID: [String: SpokenChapterRecord] = [:]
    private(set) var generatedChaptersRevision = 0
    @ObservationIgnored private var didMigrateLegacyArtistIdentities = false
    var automaticArtistArtworkCatalogsBySource: [String: SourceArtistArtworkCatalog] = [:]
    @ObservationIgnored var automaticArtistArtworkCatalogRevision: UInt64 = 0
    private(set) var artworkOverrideRevision: Int = 0
    var libraryReviewRevision: Int = 0
    private(set) var libraryInsightRevision: Int = 0
    var mirrorPlaylistSuppressions: [String: MirrorPlaylistSuppression] = [:]
    // crash-pattern: allow song-id-collection-property 停用源隐藏的歌单 id 缓存(规模为歌单数)
    @ObservationIgnored var disabledSourcePlaylistCache: (
        sources: Set<String>,
        playlists: Int,
        membership: UInt64,
        songs: UInt64,
        ids: Set<String>
    )?
    private(set) var allSmartPlaylists: [SmartPlaylist] = []
    // crash-pattern: allow song-id-collection-property 用户歌单成员持久化模型
    var playlistSongIDs: [String: [String]] = [:] {
        didSet {
            playlistMembershipRevision &+= 1
            likedSongIDLookup = nil
            dislikedSongIDLookup = nil
            likedPodcastIDsOutsideTheModelMemo = nil
            refreshShuffleLinkMembers()
        }
    }
    @ObservationIgnored private(set) var playlistMembershipRevision: UInt64 = 0
    // crash-pattern: allow song-id-collection-property 我喜欢歌单成员集合缓存
    @ObservationIgnored private var likedSongIDLookup: (revision: UInt64, ids: Set<String>)?
    // crash-pattern: allow song-id-collection-property 不喜欢歌单成员集合缓存
    @ObservationIgnored private var dislikedSongIDLookup: (revision: UInt64, ids: Set<String>)?
    // crash-pattern: allow song-id-collection-property 连播相邻曲目用户标记集合
    @ObservationIgnored private var shuffleLinkMembers: (next: Set<String>, previous: Set<String>) = ([], [])
    @ObservationIgnored private var shuffleLinkGraphCache: ShuffleLinkGraph?
    // crash-pattern: allow song-id-collection-property CloudKit 歌单三方合并基准成员
    private var playlistSyncBaseSongIDs: [String: [String]] = [:]
    var playlistCollectionRevision: Int = 0
    // crash-pattern: allow song-id-collection-property 最近播放历史 id 列表(上限 100)
    var recentPlaybackSongIDs: [String] = []
    private(set) var pendingPlaylistIdentities: [String: [PendingSongIdentity]] = [:]
    private var pendingHistoryIdentities: [PendingSongIdentity] = []
    @ObservationIgnored private var pendingIdentityFlushTask: Task<Void, Never>?
    private(set) var playlistPendingEntries: [String: PlaylistPendingEntry] = [:] {
        didSet { playlistPendingRevision &+= 1 }
    }
    @ObservationIgnored private var playlistPendingRevision: UInt64 = 0
    @ObservationIgnored var playlistPendingResolutionTask: Task<Void, Never>?
    @ObservationIgnored var playlistPendingResolutionGeneration: UInt64 = 0
    @ObservationIgnored var playlistPendingCheckedState: PendingEntryCheckState?
    @ObservationIgnored var playlistPendingMatchPassCount = 0
    @ObservationIgnored let playlistEntryMatchKeyCache = PlaylistEntryMatchKeyCache()
    #if os(iOS)
    @ObservationIgnored private var allowsPendingIdentityFlush = false
    #else
    @ObservationIgnored private var allowsPendingIdentityFlush = true
    #endif
    // crash-pattern: allow song-id-collection-property 用户删除曲目墓碑身份键账本
    private(set) var deletedSongIdentities: Set<String> = [] {
        didSet { deletedSongIdentitiesRevision &+= 1 }
    }
    @ObservationIgnored private(set) var deletedSongIdentitiesRevision: UInt64 = 0
    private(set) var deletedSongIdentityDetails: [String: LibrarySongTombstoneDetail] = [:]
    // crash-pattern: allow song-id-collection-property 本机移除曲目身份键账本
    private(set) var deviceLocalExcludedSongIdentities: Set<String> = [] {
        didSet { deviceLocalExclusionRevision &+= 1 }
    }
    // crash-pattern: allow library-array-property 本机移除但保留给同步的少量曲目账本
    @ObservationIgnored private(set) var deviceLocalExcludedSongsByID: [String: Song] = [:] {
        didSet { deviceLocalExclusionRevision &+= 1 }
    }
    @ObservationIgnored private(set) var deviceLocalExclusionRevision: UInt64 = 0
    private var deviceLocalRemovalMetadataByID: [String: SongLocalRemovalMetadata] = [:]
    var sourceIdentityResolver: ((_ sourceID: String) -> String?)? {
        didSet {
            artworkSongIDResolutions.removeAll(keepingCapacity: true)
            if !deviceLocalExcludedSongsByID.isEmpty, let sourceIdentityResolver {
                var prefixes: [String: String] = [:]
                for id in locallyRemovedSourceIDs {
                    prefixes[id] = sourceIdentityResolver(id)
                }
                let keys = DeviceLocalExclusionLedger.narrowingLegacySegmentExclusions(
                    deviceLocalExcludedSongIdentities, retainedSongs: deviceLocalExcludedSongsByID,
                    sourcePrefixes: prefixes, unresolvedAccountAliasesOnly: true
                )
                if keys != deviceLocalExcludedSongIdentities {
                    deviceLocalExcludedSongIdentities = keys
                    do { try persistDeviceLocalExclusions() }
                    catch { plog("Device-local segment exclusion migration failed: \(error.localizedDescription)") }
                }
            }
        }
    }
    var deviceLocalSourceIDsProvider: (() -> Set<String>)?
    @ObservationIgnored weak var searchSources: SourcesStore?
    var deviceLocalFilePresenceProbe: ((_ candidates: [Song]) -> Set<String>)?
    var playbackQueueSongIDsProvider: (() -> Set<String>)?
    var deviceExclusionsYieldToReplacedFiles = false
    private var artworkSongIDResolutions: [String: LibraryArtworkSongResolutionCachePolicy.Entry] = [:]
    var likedStateMutationHandler: ((_ song: Song, _ previous: Bool, _ desired: Bool) -> Void)?
    private(set) var serverFavoriteErrorMessage: String?
    @ObservationIgnored var serverRatingTargetProvider: ((Song) -> ServerSongRatingTarget?)?
    @ObservationIgnored var ratingStateMutationHandler: ((LibraryReview) -> Void)?
    @ObservationIgnored var userMetadataEditHandler: (([(previous: Song, updated: Song)]) -> Void)?
    @ObservationIgnored var userMetadataEditRemapHandler: (([String: String]) -> Void)?
    @ObservationIgnored private var libraryReviewCloudKeyMap: [String: String]?
    @ObservationIgnored var collectionRenameHandler: (([CollectionRename]) -> Void)?
    private(set) var serverRatingErrorMessage: String?
    var disabledSourceIDs: Set<String> = []
    @ObservationIgnored var disabledSourceIDsRequestGeneration: UInt64 = 0
    private(set) var appleMusicLibrarySyncEnabled =
        AppleMusicLibraryPreferences.syncUserLibraryEnabled
    private(set) var appleMusicSourceInstalled = true
    @ObservationIgnored var visibleCacheGeneration: UInt64 = 0
    @ObservationIgnored var visibleLookupGeneration: UInt64 = 0
    @ObservationIgnored var musicSongsRevision: UInt64 = 0
    var spokenWordContentRevision: UInt64 = 0
    var hasSpokenWordContent = false
    var spokenWordSongCount = 0
    @ObservationIgnored var cachedSpokenWordChapterCount = 0
    // crash-pattern: allow song-id-collection-property 有声书与本地播客分类结果缓存
    @ObservationIgnored var spokenWordSongIDs: Set<String> = [] {
        didSet {
            nonMusicSongIDsCache = nil
            shuffleLinkGraphCache = nil
            spokenWordClassificationRevision &+= 1
        }
    }
    var spokenWordClassificationRevision = 0
    var ambientContentRevision: UInt64 = 0
    var hasAmbientContent = false
    // crash-pattern: allow song-id-collection-property 环境音分类结果缓存
    @ObservationIgnored var ambientSongIDs: Set<String> = [] {
        didSet {
            nonMusicSongIDsCache = nil
            shuffleLinkGraphCache = nil
        }
    }
    // crash-pattern: allow song-id-collection-property 非音乐分类并集惰性缓存
    @ObservationIgnored private var nonMusicSongIDsCache: Set<String>?
    var musicVideoContentRevision: UInt64 = 0
    var hasMusicVideoContent = false
    var localPodcastContentRevision: UInt64 = 0
    @ObservationIgnored var cachedLocalPodcastShowCount = 0
    @ObservationIgnored var cachedSpokenWordBookCount = 0
    @ObservationIgnored private var spokenWordBookRenameHistory: [String: String] = [:]
    @ObservationIgnored private var spokenWordBookRenameTask: Task<Void, Never>?
    @ObservationIgnored var spokenWordBooksRenamedHandler: ((_ books: [String: String], _ shows: [String: String]) -> Void)?
    var visibleAlbumsRevision = 0
    var releaseCategoryRevision: UInt64 = 0
    var releaseCategoryMembershipRevision: UInt64 = 0
    var albumArtistCreditsRevision: UInt64 = 0
    @ObservationIgnored var visibleSongIndexGeneration: UInt64 = 0
    @ObservationIgnored var sourceSongListStates: [String: LibrarySourceSongListState] = [:]
    var sourceIDsWithPlayableSongs: Set<String> = []
    @ObservationIgnored var songCountBySourceID: [String: Int] = [:]
    var visibleSongCollectionRevision: Int = 0
    var albumArtworkLookupRevision: Int = 0 {
        didSet { scheduleArtworkLookupTokenRefresh() }
    }
    private(set) var sourceSyncCompletionRevision: Int = 0
    private(set) var searchRevision: Int = 0
    var spotlightIndexRevision: Int = 0
    private(set) var lyricsSearchRevision: Int = 0

    private let mirrorSongExclusionsURL: URL
    // crash-pattern: allow song-id-collection-property 用户从镜像歌单本机隐藏的曲目 id
    private var mirrorSongExclusions: [String: Set<String>] = [:]
    let snapshotURL: URL
    let backupSnapshotURL: URL
    private let playlistDurabilityURL: URL
    private let carriedSongMarksURL: URL
    private let deviceLocalExclusionURL: URL
    private let playlistSyncWriterID: String

    @ObservationIgnored let catalogHost: LibraryCatalogHost?
    @ObservationIgnored var catalogStarted = false
    @ObservationIgnored var catalogAttached = false
    @ObservationIgnored var catalogAlbumArtistFoldersReceived = false
    @ObservationIgnored private var catalogSourceNames: [String: String]?
    @ObservationIgnored var catalogCollectionLookups = CatalogCollectionLookups()
    @ObservationIgnored private var catalogByIDReadFailureCount = 0
    @ObservationIgnored private(set) var catalogRequiresExternalSnapshotRetry = false
    @ObservationIgnored var unreportedExternalSnapshotFailure = false

    #if DEBUG
    @ObservationIgnored var unchangedIncomingReadDidFinishForTesting: (@MainActor () async -> Void)?
    @ObservationIgnored var catalogExportPageDidEncodeForTesting: (@Sendable (Int) -> Void)?
    @ObservationIgnored var persistedSongChangeSetsForTesting: [LibraryPersistedSongChangeSet]?
    #endif

    private let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    @ObservationIgnored var persistenceBlockedByCorruption = false
    @ObservationIgnored var startupFolderValidationSignature: String?
    @ObservationIgnored var startupFolderValidationTask: Task<Void, Never>?
    @ObservationIgnored var startupFolderValidationGeneration: UInt64 = 0

    private(set) var readiness: LibraryReadiness = .preparing
    @ObservationIgnored private var startupPresentationGate: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var startupPresentationDeadline: Task<Void, Never>?
    @ObservationIgnored private var readinessContinuations: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var boundedReadinessContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var readinessHandlers: [@MainActor () -> Void] = []

    @ObservationIgnored private var deferredMutations: [@MainActor () -> Void] = []
    @ObservationIgnored private(set) var queuedSongFieldEdits: [String: [String: Any]] = [:]
    @ObservationIgnored private(set) var unchangedIncomingRefusal: String?
    @ObservationIgnored private(set) var activeCatalogIdentityResolution: CatalogIdentityResolution?

    @ObservationIgnored var catalogFollowTask: Task<Void, Never>?
    @ObservationIgnored var catalogFollowDirty = false
    @ObservationIgnored var catalogFollowRefreshedAt: ContinuousClock.Instant?
    @ObservationIgnored var releasedChapterTitles: [String: String?] = [:]
    @ObservationIgnored var dirtyAlbumInferenceTitles: Set<String> = []
    @ObservationIgnored var albumIDReconcileTask: Task<Void, Never>?
    @ObservationIgnored var lastCatalogSpokenDigest: UInt64 = 0
    @ObservationIgnored var lastCatalogPodcastDigest: UInt64 = 0
    @ObservationIgnored var lastCatalogMusicVideoCount = 0

    @ObservationIgnored var preparingDisabledSourceIDs: Set<String>?
    @ObservationIgnored private var preparingArtistNameConfiguration: ArtistNameConfiguration?
    @ObservationIgnored private var preparingAlbumArtistFolders: AlbumArtistFolderIndex?
    @ObservationIgnored private var preparingGenreSeparatorsChanged = false
    @ObservationIgnored nonisolated(unsafe) private var notificationObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var preparingContentClassificationRefresh = false
    @ObservationIgnored var visibleContentClassification: SpokenWordClassificationInputs = .empty
    @ObservationIgnored private var deferredPortableSnapshotPersistRequested = false
    @ObservationIgnored private var deferredPlaylistDurabilityWriteRequested = false
    @ObservationIgnored private var deferredDeviceLocalExclusionWriteRequested = false
    @ObservationIgnored var sourceRemovalInProgress = false
    @ObservationIgnored private var sourceRemovalWaiters: [CheckedContinuation<Void, Never>] = []

    deinit {
        startupPresentationDeadline?.cancel()
        startupPresentationGate?.finish()
        persistTask?.cancel()
        catalogFollowTask?.cancel()
        albumIDReconcileTask?.cancel()
        pendingLyricsFlushTask?.cancel()
        pendingAssetPatchFlushTask?.cancel()
        searchIndexUpdateTask?.cancel()
        lyricsSearchInvalidationTask?.cancel()
        spokenWordBookRenameTask?.cancel()
        startupFolderValidationTask?.cancel()
        contentClassificationRefreshTask?.cancel()
        deferredLibraryMaintenanceTask?.cancel()
        remotePlaylistLedgerWriteTask?.cancel()
        catalogHost?.mirror.requestStop()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        let unbounded = readinessContinuations
        readinessContinuations = []
        let bounded = boundedReadinessContinuations
        boundedReadinessContinuations = [:]
        let snapshotWriteWaiters = externalSnapshotWriteWaiters
        externalSnapshotWriteWaiters = []
        for continuation in unbounded { continuation.resume() }
        for continuation in bounded.values { continuation.resume() }
        for continuation in snapshotWriteWaiters { continuation.resume() }
    }

    @ObservationIgnored private var contentClassificationRequestGeneration: UInt64 = 0
    @ObservationIgnored private var contentClassificationRefreshTask: Task<Void, Never>?
    @ObservationIgnored var contentClassificationPreparationForTesting: (@Sendable () async -> Void)?
    @ObservationIgnored let searchIndexDefaults: UserDefaults
    @ObservationIgnored private let lyricsSearchIndexRefresh: (
        @MainActor (_ songID: String, _ fallbackText: String?, _ generation: Int) -> Void
    )?

    init(
        fileManager: FileManager = .default,
        disabledSourceIDs: Set<String> = [],
        storageDirectory: URL? = nil,
        artistNameConfiguration: ArtistNameConfiguration? = nil,
        preferExternalSnapshot: Bool = false,
        preparedStartup: PreparedStartup? = nil,
        deferredMaintenanceAllowed: (@MainActor () -> Bool)? = nil,
        catalogSnapshotWriter: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)? = nil,
        sourceIdentityPrefixes: [String: String]? = nil,
        searchIndexDefaults: UserDefaults = LibrarySearchIndex.maintenanceDefaults,
        lyricsSearchIndexRefresh: (
            @MainActor (_ songID: String, _ fallbackText: String?, _ generation: Int) -> Void
        )? = nil,
        startsPreparing: Bool = false,
        startsUnloaded: Bool = true,
        catalogMirroring: LibraryCatalogMirroring = .automatic
    ) {
        _ = startsUnloaded
        let observedGenreSeparators = OSAllocatedUnfairLock(initialState: GenreSplitPreference.current)
        self.searchIndexDefaults = searchIndexDefaults
        self.lyricsSearchIndexRefresh = lyricsSearchIndexRefresh
        self.deferredMaintenanceAllowed = deferredMaintenanceAllowed ?? {
            #if os(iOS)
            UIApplication.shared.applicationState == .active
                && ProcessInfo.processInfo.thermalState == .nominal
            #else
            true
            #endif
        }
        self.artistNameConfiguration = preparedStartup?.storage.artistNameConfiguration ?? (
            artistNameConfiguration
                ?? ArtistNameConfiguration.load(from: .standard)
        ).normalized()
        let directory = preparedStartup?.storage.directory
            ?? storageDirectory ?? Self.defaultStorageDirectory(fileManager: fileManager)
        if preparedStartup == nil {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        mirrorSongExclusionsURL = directory.appendingPathComponent("device-mirror-playlist-exclusions.json")
        if let data = try? Data(contentsOf: mirrorSongExclusionsURL),
           let exclusions = try? JSONDecoder().decode([String: Set<String>].self, from: data) {
            mirrorSongExclusions = exclusions
        }
        snapshotURL = directory.appendingPathComponent("library-cache.json")
        backupSnapshotURL = directory.appendingPathComponent("library-cache.backup.json")
        playlistDurabilityURL = directory.appendingPathComponent("playlist-durability.json")
        carriedSongMarksURL = directory.appendingPathComponent("library-carried-song-marks.json")
        deviceLocalExclusionURL = directory.appendingPathComponent("library-device-local-excluded-songs.json")
        portableSnapshotNeedsInitialWrite = !fileManager.fileExists(atPath: snapshotURL.path)
        playlistSyncWriterID = preparedStartup?.storage.playlistSyncWriterID ?? Self.startupPlaylistWriterID()
        catalogHost = Self.makeCatalogHost(
            mode: catalogMirroring,
            directory: directory,
            defaultDirectory: Self.defaultStorageDirectory(fileManager: fileManager),
            ownerReadyAtInit: !startsPreparing
        )
        assert(
            preparedStartup == nil || preparedStartup?.storage.disabledSourceIDs == disabledSourceIDs
                || disabledSourceIDs.isEmpty,
            "prepareStartup(disabledSourceIDs:) and MusicLibrary(disabledSourceIDs:) disagree"
        )
        self.disabledSourceIDs = preparedStartup?.storage.disabledSourceIDs ?? disabledSourceIDs
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
        self.catalogSnapshotWriter = catalogSnapshotWriter
        catalogHost?.link.owner = self
        if !startsPreparing, let catalogHost {
            catalogHost.mirror.primeInteractionFlags(
                workAllowed: catalogWorkAllowed(), applyAllowed: catalogIncrementalApplyAllowed()
            )
        }

        if !startsPreparing || preparedStartup != nil {
            if preparedStartup == nil { loadDeviceLocalExclusions(sourcePrefixes: sourceIdentityPrefixes ?? [:]) }
            if preparedStartup == nil, !preferExternalSnapshot, catalogHost?.isUpgradeMigrating == true {
                loadSmallStateForUpgradeMigration()
            } else if preparedStartup == nil, !preferExternalSnapshot,
                      catalogHost?.isAuthoritativeReady == true,
                      !fileManager.fileExists(atPath: snapshotURL.path)
                      || (try? Data(contentsOf: snapshotURL, options: .mappedIfSafe)).map(Self.snapshotKeepsSongsSeparately) == true {
                completeSynchronousUnloadedInit(sourceIdentityPrefixes: sourceIdentityPrefixes)
            } else {
                loadSnapshot(
                    preferExternalSnapshot: preferExternalSnapshot,
                    preparedStartup: preparedStartup,
                    sourceIdentityPrefixes: sourceIdentityPrefixes
                )
            }
            if !preferExternalSnapshot {
                startUpgradeMigrationIfNeeded(
                    sourceIdentityPrefixes: sourceIdentityPrefixes ?? preparedStartup?.storage.sourceIdentityPrefixes
                )
            }
        }

        memoryPressureObservation = LibraryMemoryPressureObservation { [weak self] in
            Task { @MainActor [weak self] in self?.releaseRebuildableCaches() }
        }
        #if os(iOS)
        for name in [UIApplication.didBecomeActiveNotification, ProcessInfo.thermalStateDidChangeNotification] {
            notificationObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.flushDeferredLibraryMaintenance()
                    }
                }
            )
        }
        #endif

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .primuseArtistNameConfigurationDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let value = notification.object as? ArtistNameConfiguration else { return }
                Task { @MainActor [weak self, value] in
                    self?.updateArtistNameConfiguration(value)
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: nil
            ) { [weak self] _ in
                GenreSplitPreference.refresh()
                let changed = observedGenreSeparators.withLock { previous in
                    let current = GenreSplitPreference.current
                    guard previous != current else { return false }
                    previous = current
                    return true
                }
                guard changed else { return }
                Task { @MainActor [weak self] in
                    self?.genreSeparatorsDidChange()
                }
            }
        )

        notificationObservers.append(
            NotificationCenter.default.addObserver(
                forName: .primuseLyricsDidCache,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self,
                      let info = note.userInfo,
                      let songID = info["songID"] as? String else { return }
                let fallbackText = info["lyricsText"] as? String
                MainActor.assumeIsolated {
                    let generation = LibrarySearchIndex.persistLibraryChangePending(
                        defaults: self.searchIndexDefaults
                    )
                    self.enqueueLyricsSearchIndexRefresh(
                        songID: songID,
                        fallbackText: fallbackText,
                        generation: generation
                    )
                    self.scheduleLyricsSearchInvalidation()
                }
            }
        )
    }

    private var pendingLyricsText: [String: String] = [:]
    @ObservationIgnored private var pendingLyricsFlushTask: Task<Void, Never>?
    private(set) var pendingAssetPatches: [String: PendingAssetReferencePatch] = [:]
    @ObservationIgnored private var pendingAssetPatchFlushTask: Task<Void, Never>?
    @ObservationIgnored private var searchIndexUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsSearchInvalidationTask: Task<Void, Never>?
    private var deferredLyricsSearchInvalidation = false
    private(set) var isDeferringSceneTransitionPublications = false
    private var deferredPersistRequested = false
    private var deferredPersistDeadline: ContinuousClock.Instant?

    @ObservationIgnored private var externalSnapshotWriteOwners = 0
    @ObservationIgnored private var externalSnapshotWriteWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var sourceSongRemovalPreparationDelayForTesting: Duration?

    @ObservationIgnored private var artworkLookupTokens: [ArtworkLookupKey: LibraryArtworkLookupToken] = [:]
    @ObservationIgnored private var artworkLookupIdentities: [ArtworkLookupKey: String] = [:]
    @ObservationIgnored private var artworkLookupTokenRefreshScheduled = false

    // crash-pattern: allow song-id-collection-property 置顶排在前面后的歌单成员缓存(上限 32 张歌单)
    @ObservationIgnored private var pinnedFirstMemberIDs:
        [String: (membership: UInt64, podcast: UInt64, pinned: [String], ids: [String])] = [:]
    // crash-pattern: allow song-id-collection-property 我喜欢里的本地播客单集 id 备忘
    @ObservationIgnored var likedPodcastIDsOutsideTheModelMemo: (catalog: Int64, membership: UInt64, ids: Set<String>)?

    @ObservationIgnored var smartPlaylistMatchCache: [String: SmartPlaylistEngine.CacheEntry] = [:]
    @ObservationIgnored var smartPlaylistCatalogMatchCache: [String: SmartPlaylistEngine.CatalogCacheEntry] = [:]
    @ObservationIgnored var smartPlaylistCatalogMatchRefreshes: [String: SmartPlaylistEngine.CatalogMatchKey] = [:]
    var smartPlaylistCatalogMatchRevision: UInt64 = 0

    @ObservationIgnored var playlistVisibleSummaries: [String: PlaylistVisibleSummary] = [:]

    @ObservationIgnored private var carriedSongMarksStorage: [String: CarriedSongMarks]?
    private(set) var carriedSongMarksCount = 0
    @ObservationIgnored var carriedSongMarksResolutionTask: Task<Void, Never>?
    @ObservationIgnored var carriedSongMarksResolutionGeneration: UInt64 = 0
    @ObservationIgnored private(set) var carriedSongMarksRevision: UInt64 = 0
    @ObservationIgnored var carriedSongMarksCheckedState: CarriedSongMarksCheckState?

    var lastReplacedSong: Song?
    // crash-pattern: allow song-id-collection-property 最近一次单批替换变动的歌曲 id 通知集
    var lastReplacedSongIDs: Set<String> = []
    var songListSnapshotInvalidationRevision: UInt64 = 0
    var songReplacementToken = UUID() {
        didSet { scheduleArtworkLookupTokenRefresh() }
    }
    @ObservationIgnored var stableMetadataPreparationDelayForTesting: Duration?

    private var deferredLibraryMaintenancePending = false
    private(set) var deferredDerivedIndexMaintenancePending = false
    private var deferredIncrementalScanMaintenancePending = false
    @ObservationIgnored private var deferredLibraryMaintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var deferredLibraryMaintenanceDeadline: Date?
    @ObservationIgnored private let deferredMaintenanceAllowed: @MainActor () -> Bool

    @ObservationIgnored private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var persistDeadline: ContinuousClock.Instant?
    private var songStoreWriteTask: Task<Int64?, Never>?
    @ObservationIgnored private var pendingSongPersistenceBatch: PendingSongPersistenceBatch?
    @ObservationIgnored private var pendingSnapshotImportID: String?
    @ObservationIgnored private var catalogSnapshotWriter: (@Sendable (LibraryCatalog, [Song], String?) throws -> Void)?

    private var persistWriteTask: Task<Bool, Never>?
    @ObservationIgnored private let snapshotPersistenceState = SnapshotPersistenceState()
    @ObservationIgnored private var portableSnapshotMutationGeneration: UInt64 = 0
    @ObservationIgnored private var portableSnapshotPersistedGeneration: UInt64 = 0
    @ObservationIgnored private var portableSnapshotEnqueuedGeneration: UInt64?
    @ObservationIgnored var portableSnapshotNeedsInitialWrite = false

    @ObservationIgnored private var remotePlaylistLedgerWritePending = false
    @ObservationIgnored private var remotePlaylistLedgerWriteTask: Task<Void, Never>?

    @ObservationIgnored private var verifiedPlaylistCleanupInputs: PlaylistCleanupInputs?
    @ObservationIgnored private(set) var playlistCleanupFullPassCount = 0
}

extension MusicLibrary {
    private static let pendingIdentityTTL: TimeInterval = 30 * 24 * 3600
    private nonisolated static let loadedSongMigrationVersion = 10
    private static let pendingLyricsFlushDelay: TimeInterval = 0.5
    private static let pendingAssetPatchFlushDelay: TimeInterval = 0.3
    static let legacyLocalRemovalReason = SongLocalRemovalLedger.legacyReason
    static let materializedSongRowLimit = 8_192
    private static let artistDisplayNameCacheLimit = 20_000
    private static let materializedPlaylistLimit = 32
    nonisolated static let likedSongsPlaylistID = "primuse.system.liked"
    nonisolated static let dislikedSongsPlaylistID = "primuse.system.disliked"
    nonisolated static let recordPlaylistIDs: Set<String> = [
        dislikedSongsPlaylistID,
        shuffleLinkNextPlaylistID,
        shuffleLinkPreviousPlaylistID,
    ]
    nonisolated static let shuffleLinkNextPlaylistID = "primuse.system.shuffleLinkNext"
    nonisolated static let shuffleLinkPreviousPlaylistID = "primuse.system.shuffleLinkPrevious"
    private nonisolated static let carriedSongMarksWriteQueue = DispatchQueue(
        label: "com.primuse.library.carried-song-marks",
        qos: .utility
    )
    private nonisolated static let startupPlaylistWriterIDLock = NSLock()
    static let lowPriorityPortableSnapshotDelay: TimeInterval = 600
    static let mirrorPlaylistSnapshotDelay: TimeInterval = 15
    nonisolated static let portableArtworkBudgetBytes = 24 * 1024 * 1024
    nonisolated static let coverContentIdentityPrefix = "sha256:"
}

extension MusicLibrary {
    var songMutationGenerationForMaintenance: UInt64 { songMutationGeneration }

    var allArtworkOverrides: [LibraryArtworkOverride] {
        artworkOverridesByOwner.values.sorted { $0.id < $1.id }
    }
    var allLibraryReviews: [LibraryReview] {
        libraryReviewsBySubject.values.sorted { $0.id < $1.id }
    }
    var allLibraryInsightRecords: [LibraryInsightRecord] {
        libraryInsightRecordsByID.values.sorted { $0.id < $1.id }
    }

    /// 自动隐藏只影响显示；保留歌单和完整成员，重新启用源时即可恢复。
    /// 「不喜欢」「随机时连播」这几份歌单只是记录，不进歌单列表（见 `recordPlaylistIDs`）。
    var playlists: [Playlist] {
        let hidesAppleMusicMirrors = !appleMusicLibrarySyncEnabled
            || !appleMusicSourceInstalled
        let hiddenBySource = playlistIDsHiddenByDisabledSources()
        return allPlaylists.filter { playlist in
            guard !playlist.isDeleted else { return false }
            guard !Self.recordPlaylistIDs.contains(playlist.id) else { return false }
            guard !isMirrorPlaylistSuppressed(playlist.id) else { return false }
            guard !hiddenBySource.contains(playlist.id) else { return false }
            return !hidesAppleMusicMirrors
                || !AppleMusicLibraryIdentity.isMirrorPlaylist(playlist.id)
        }
    }

    private func playlistIDsHiddenByDisabledSources() -> Set<String> {
        guard !disabledSourceIDs.isEmpty else { return [] }
        let catalogGeneration = songMutationGeneration &+ UInt64(bitPattern: catalogHost?.revisions.catalogRevision ?? 0)
        if let cached = disabledSourcePlaylistCache,
           cached.sources == disabledSourceIDs,
           cached.playlists == playlistCollectionRevision,
           cached.membership == playlistMembershipRevision,
           cached.songs == catalogGeneration {
            return cached.ids
        }
        guard let lookup = lookupOutsideTheModel else { return [] }
        var ids = Set<String>()
        for playlist in allPlaylists where !playlist.isDeleted {
            if let sourceID = playlist.folderBinding?.sourceID {
                if disabledSourceIDs.contains(sourceID) { ids.insert(playlist.id) }
                continue
            }
            let members = playlistSongIDs[playlist.id] ?? []
            if members.isEmpty {
                if let sourceID = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id)?.sourceID,
                   disabledSourceIDs.contains(sourceID) {
                    ids.insert(playlist.id)
                }
                continue
            }
            guard let sources = try? lookup.sourceIDs(ids: members),
                  sources.count == members.count,
                  let firstSourceID = sources.first ?? nil,
                  disabledSourceIDs.contains(firstSourceID),
                  sources.allSatisfy({ $0 == firstSourceID }) else { continue }
            ids.insert(playlist.id)
        }
        disabledSourcePlaylistCache = (
            disabledSourceIDs,
            playlistCollectionRevision,
            playlistMembershipRevision,
            catalogGeneration,
            ids
        )
        return ids
    }

    var recentlyDeletedPlaylists: [Playlist] {
        allPlaylists
            // 「不喜欢」这类系统记录,旧版本把它当普通歌单删掉了也不在这里列出、不让彻底删除。
            .filter { $0.isDeleted && !$0.isPurged && !Self.recordPlaylistIDs.contains($0.id) }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }
    var hiddenMirrorPlaylists: [MirrorPlaylistSuppression] {
        mirrorPlaylistSuppressions.values.sorted { $0.hiddenAt > $1.hiddenAt }
    }

    func hiddenMirrorPlaylists(forSourceID sourceID: String) -> [MirrorPlaylistSuppression] {
        hiddenMirrorPlaylists.filter { $0.key.sourceID == sourceID }
    }
    var smartPlaylists: [SmartPlaylist] { allSmartPlaylists.filter { !$0.isDeleted } }
    var recentlyDeletedSmartPlaylists: [SmartPlaylist] {
        allSmartPlaylists
            .filter { $0.isDeleted }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }
    struct PendingEntryCheckState: Equatable {
        let songs: UInt64
        let visible: UInt64
        let entries: [String: PlaylistPendingEntry]
    }

    /// Persistent record of a sync entry that couldn't be resolved to a
    /// local song yet. Retained until either (a) a song matching the
    /// identity is added to the library, or (b) `firstSeenAt` exceeds
    /// `pendingIdentityTTL`.
    struct PendingSongIdentity: Codable, Sendable, Hashable {
        var identity: SongIdentity
        var firstSeenAt: Date
    }

    /// Sync retains the original catalogue even when this device hides a row.
    /// Ordinary playback and UI lookups must continue to use `song(id:)`.
    func songForSynchronization(id: String) -> Song? {
        if let song = storedSong(id: id) { return song }
        return retainedSongForSynchronization(id)
    }

    /// 本机移除后留着、没有被全局删除的那一份。
    fileprivate func retainedSongForSynchronization(_ id: String) -> Song? {
        guard let retained = deviceLocalExcludedSongsByID[id],
              !deletedSongIdentities.contains(identityKey(for: retained)) else { return nil }
        return retained
    }

    var serverRatingStorageKey: String {
        // The data container can move during an app update; its absolute path
        // must not become part of a device's pending-write identity.
        "primuse.server-ratings.v1." + Self.hashID(snapshotURL.deletingLastPathComponent().lastPathComponent)
    }

    private func identityKey(for song: Song) -> String {
        LibrarySongAdmissionPolicy.identityKey(
            prefix: sourceIdentityResolver?(song.sourceID),
            sourceID: song.sourceID,
            filePath: song.filePath
        )
    }

    /// A song is kept out of the library when the user tombstoned it globally
    /// or excluded it on this device only. Scans, incremental flushes and
    /// imported snapshots all have to honour both sets.
    private func isBlockedFromLibrary(_ song: Song) -> Bool {
        deletedSongIdentities.contains(identityKey(for: song))
            || isExcludedOnThisDevice(song)
    }

    /// 批量准入。`prefixes` 在一批的开头按源解析一次, 于是一首歌只构造一次
    /// 身份键, 也不再为每一行在源表里线性找一遍账号 ID。拦下与否的判定与
    /// `isBlockedFromLibrary(_:)` 完全一致; 多出来的只是"被哪本账拦下的",
    /// 因为全局墓碑可以在文件回到磁盘上时撤销, 而「从本机移除」不行。
    private func admissionVerdict(
        _ song: Song,
        prefixes: [String: String]
    ) -> LibrarySongAdmissionPolicy.Verdict {
        LibrarySongAdmissionPolicy.verdict(
            for: song, prefix: prefixes[song.sourceID],
            tombstones: deletedSongIdentities,
            deviceExclusions: deviceLocalExcludedSongIdentities
        )
    }

    /// Exposed for callers (and tests) that need to know whether a row was
    /// removed from this device without deleting the underlying file.
    ///
    /// Both key shapes are accepted on purpose: the ledger records
    /// `identityKey(for:)`, whose prefix is the resolved account identity when
    /// one exists, but `loadSnapshot` runs from `init` — before AppServices
    /// installs `sourceIdentityResolver` — so at load time the same song
    /// computes the raw `"<sourceID>:<filePath>"` form. Matching either one
    /// keeps an exclusion effective regardless of which side of that
    /// load-order window recorded it.
    func isExcludedOnThisDevice(_ song: Song) -> Bool {
        LibrarySongAdmissionPolicy.verdict(
            for: song, prefix: sourceIdentityResolver?(song.sourceID),
            tombstones: [], deviceExclusions: deviceLocalExcludedSongIdentities
        ) == .blockedByDeviceExclusion
    }

    /// 可见歌曲或它的查找表每换一版就变。视图拿它当缓存键, 一次重绘里不必把同一份派生
    /// 结果算好几遍; 读它同时登记对可见歌曲的观察, 和直接读 `songs(forArtist:)` 时一样。

    struct VisibleSongsVersion: Equatable {
        let generation: UInt64
        let replacementToken: UUID
    }

    var visibleSongsVersion: VisibleSongsVersion {
        _ = visibleSongCollectionRevision
        return VisibleSongsVersion(generation: visibleCacheGeneration, replacementToken: songReplacementToken)
    }

    var nonMusicSongIDs: Set<String> {
        if let cached = nonMusicSongIDsCache { return cached }
        let ids = ambientSongIDs.isEmpty ? spokenWordSongIDs : spokenWordSongIDs.union(ambientSongIDs)
        nonMusicSongIDsCache = ids
        return ids
    }

    func displayTitle(for song: Song) -> String {
        _ = spokenWordClassificationRevision
        if let title = releasedChapterTitle(song.id) { return title }
        return song.title
    }

    func currentSpokenWordBookID(for bookID: String) -> String {
        SpokenWordBookRenames.currentID(for: bookID, in: spokenWordBookRenameHistory)
    }

    /// Books (or the listener's own podcast shows) gone from a regrouping:
    /// find the ones that took over their chapters and carry over what is
    /// kept by book id (`SpokenWordBookRenames`). A book's id changes when
    /// its first tags are read — a folder of untagged files is named after
    /// the folder until the album on one chapter takes over — so a speed,
    /// archive mark, favourite or shelf place set before then would be lost.
    ///
    /// Matching walks every spoken-word item, so it runs off the main actor;
    /// one regrouping after another, so a book renamed twice in a row reaches
    /// its second id through its first.
    private func carryRenamedSpokenWordBooks(
        books: (previous: [String: String], current: [String: String])?,
        shows: (previous: [String: String], current: [String: String])?
    ) {
        let prior = spokenWordBookRenameTask
        spokenWordBookRenameTask = Task { @MainActor [weak self] in
            await prior?.value
            let renames = await Task.detached(priority: .utility) { () -> (books: [String: String], shows: [String: String]) in
                var renamedBooks: [String: String] = [:]
                var renamedShows: [String: String] = [:]
                if let books { renamedBooks = SpokenWordBookGrouping.renamedBookIDs(from: books.previous, to: books.current) }
                if let shows { renamedShows = SpokenWordBookGrouping.renamedBookIDs(from: shows.previous, to: shows.current) }
                return (renamedBooks, renamedShows)
            }.value
            guard let self, !renames.books.isEmpty || !renames.shows.isEmpty else { return }
            let all = renames.books.merging(renames.shows) { book, _ in book }
            self.spokenWordBookRenameHistory = SpokenWordBookRenames.recording(all, into: self.spokenWordBookRenameHistory)
            plog("📚 Books regrouped under new ids: books=\(renames.books.count) shows=\(renames.shows.count)")
            SpokenWordStore.shared.carryBookState(renames: all)
            LocalPodcastShowSettingsStore.shared.carryShows(renames: renames.shows)
            self.spokenWordBooksRenamedHandler?(renames.books, renames.shows)
        }
    }

    func sourceHasIncompleteDurations(_ sourceID: String) async -> Bool {
        await whenUsable()
        guard let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel else { return false }
        let exclusions = deviceLocalExcludedSongIdentities
        let prefix = sourceIdentityResolver?(sourceID)
        return await Task.detached(priority: .utility) { () -> Bool in
            func isAdmitted(_ song: Song) -> Bool {
                guard !exclusions.isEmpty else { return true }
                return LibrarySongAdmissionPolicy.verdict(
                    for: song, prefix: prefix, tombstones: [], deviceExclusions: exclusions
                ) != .blockedByDeviceExclusion
            }
            var found = false
            if lookup.pendingWrites.pendingCount == 0 {
                try? lookup.catalog.forEachSong(.source(sourceID, includesDisabled: true)) { _, song in
                    if Task.isCancelled { return false }
                    if isAdmitted(song), song.duration <= 0 {
                        found = true
                        return false
                    }
                    return true
                }
            } else {
                try? lookup.forEachSong(inSourceID: sourceID) { song in
                    guard !found, !Task.isCancelled, isAdmitted(song) else { return }
                    if song.duration <= 0 { found = true }
                }
            }
            return found
        }.value
    }

    func automaticReleaseCategories(for album: Album) -> Set<AlbumReleaseCategory> {
        _ = releaseCategoryRevision
        if let host = catalogHost, host.pendingWrites.pendingCount > 0 {
            host.flushAuthoritativeWritesSync()
        }
        if let catalog = catalogHost?.mirror.readableCatalog,
           let map = try? catalog.albumReleaseCategories(albumIDs: [album.id]),
           let categories = map[album.id] {
            return categories
        }
        return AlbumReleaseCategoryRule.titleFlags(album.title).categories
    }

    func resolvedReleaseOverrides(_ snapshot: AlbumReleaseCategoryStore.Snapshot) async -> [String: Set<AlbumReleaseCategory>]? {
        guard !snapshot.isEmpty else { return [:] }
        let songIDs = snapshot.songIDs
        var albumIDBySong: [String: String] = [:]
        if !songIDs.isEmpty, let catalog = catalogHost?.mirror.readableCatalog {
            for start in stride(from: 0, to: songIDs.count, by: LibraryScale.maxMaterializedRows) {
                let chunk = Array(songIDs[start..<min(songIDs.count, start + LibraryScale.maxMaterializedRows)])
                if let map = try? catalog.visibleAlbumIDs(forSongIDs: chunk) {
                    albumIDBySong.merge(map) { first, _ in first }
                }
            }
        }
        return snapshot.resolved(albumIDForSong: { albumIDBySong[$0] }, isCancelled: { Task.isCancelled })
    }

    struct PendingAssetReferencePatch {
        var coverRef: String? = nil
        var lyricsRef: String? = nil
        var musicVideoPath: String? = nil
        var updatesMusicVideo: Bool = false

        mutating func merge(_ other: PendingAssetReferencePatch) {
            if let coverRef = other.coverRef { self.coverRef = coverRef }
            if let lyricsRef = other.lyricsRef { self.lyricsRef = lyricsRef }
            if other.updatesMusicVideo {
                musicVideoPath = other.musicVideoPath
                updatesMusicVideo = true
            }
        }
    }

    var totalSongCount: Int {
        catalogTotalSongCount()
    }

    var visibleSongCount: Int {
        _ = visibleSongCollectionRevision
        return catalogVisibleSongCount()
    }

    var songCount: Int { visibleSongCount }

    var musicSongCount: Int {
        _ = visibleSongCollectionRevision
        if let count = LibraryCountsModel.musicSongCount(in: self) { return count }
        return catalogMusicSongCount()
    }

    var ambientSongCount: Int {
        _ = ambientContentRevision
        if let count = LibraryCountsModel.ambientSongCount(in: self) { return count }
        guard let catalog = catalogHost?.mirror.readableCatalog else { return 0 }
        return (try? catalog.songCount(LibrarySongScope(kinds: [.ambient]))) ?? 0
    }

    var musicVideoSongCount: Int {
        _ = musicVideoContentRevision
        if let count = LibraryCountsModel.musicVideoSongCount(in: self) { return count }
        guard let catalog = catalogHost?.mirror.readableCatalog else { return 0 }
        return (try? catalog.musicVideoSongCount()) ?? 0
    }

    var localPodcastSongCount: Int {
        _ = localPodcastContentRevision
        if let count = LibraryCountsModel.shared(for: self)?.readableCounts?.podcastEpisodeCount { return count }
        guard let catalog = catalogHost?.mirror.readableCatalog else { return 0 }
        return (try? catalog.songCount(LibrarySongScope(kinds: [.podcast]))) ?? 0
    }

    var spokenWordBookCount: Int {
        _ = spokenWordContentRevision
        if let host = catalogHost, host.pendingWrites.pendingCount == 0,
           let catalog = host.mirror.readableCatalog,
           ((try? catalog.songCount(.everything)) ?? .max) <= LibraryScale.maxMaterializedRows,
           let totals = try? catalog.spokenWordTotals() {
            return totals.books
        }
        return LibraryCountsModel.spokenWordBookCount(in: self) ?? cachedSpokenWordBookCount
    }

    var spokenWordChapterCount: Int {
        _ = spokenWordContentRevision
        if let host = catalogHost, host.pendingWrites.pendingCount == 0,
           let catalog = host.mirror.readableCatalog,
           ((try? catalog.songCount(.everything)) ?? .max) <= LibraryScale.maxMaterializedRows,
           let totals = try? catalog.spokenWordTotals() {
            return totals.chapters
        }
        return LibraryCountsModel.shared(for: self)?.readableCounts?.spokenWordChapterCount ?? cachedSpokenWordChapterCount
    }

    var localPodcastShowCount: Int {
        _ = localPodcastContentRevision
        if let host = catalogHost, host.pendingWrites.pendingCount == 0,
           let catalog = host.mirror.readableCatalog,
           ((try? catalog.songCount(.everything)) ?? .max) <= LibraryScale.maxMaterializedRows,
           let shows = try? catalog.podcastShowCount() {
            return shows
        }
        return cachedLocalPodcastShowCount
    }

    var albumCount: Int {
        _ = visibleAlbumsRevision
        if let count = LibraryCountsModel.visibleAlbumCount(in: self) { return count }
        return catalogAlbumCount()
    }

    var visibleAlbumCount: Int { albumCount }

    var artistCount: Int {
        _ = visibleSongCollectionRevision
        if let count = LibraryCountsModel.visibleArtistCount(in: self) { return count }
        return catalogArtistCount()
    }

    var visibleArtistCount: Int { artistCount }

    var genreCount: Int {
        _ = visibleSongCollectionRevision
        if let count = LibraryCountsModel.genreCount(in: self) { return count }
        return catalogGenres().count
    }

    var visibleGenreCount: Int { genreCount }

    var hasAnySongs: Bool { totalSongCount > 0 }

    var hasVisibleSongs: Bool { visibleSongCount > 0 }

    var isReady: Bool { readiness == .ready }

    nonisolated static func hasLargeStartupStore(in directory: URL? = nil) -> Bool {
        let url = (directory ?? defaultStorageDirectory()).appendingPathComponent("library-songs.sqlite")
        let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return (size ?? 0) >= 64 * 1024 * 1024
    }

    /// A visible scene releases the read after its initial layout. A headless consumer can ask
    /// for the catalogue immediately, and an interrupted scene cannot leave the reader parked.
    func deferStartupReadUntilPresentation(maximumDelay: Duration = .seconds(2)) -> AsyncStream<Void> {
        startPendingCatalogueRead()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        startupPresentationGate = continuation
        startupPresentationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: maximumDelay) } catch { return }
            self?.startPendingCatalogueRead()
        }
        return stream
    }

    func startPendingCatalogueRead() {
        startupPresentationGate?.finish()
        startupPresentationGate = nil
        startupPresentationDeadline?.cancel()
        startupPresentationDeadline = nil
    }

    func prepareStartupSongs(
        ids: [String], sourceIDs: Set<String>, fallbackToFirstPage: Bool = false,
        musicOnly: Bool = false
    ) async -> [Song]? {
        guard !isReady else { return nil }
        let enabledIDs = sourceIDs.subtracting(preparingDisabledSourceIDs ?? disabledSourceIDs)
        guard !enabledIDs.isEmpty else { return [] }
        if !ids.isEmpty, let rows = await prepareStartupSavedQueue(ids: ids) {
            let classification = SpokenWordStore.shared.classificationSnapshot
            let matched = ids.compactMap { id -> Song? in
                guard let song = rows[id], enabledIDs.contains(song.sourceID) else { return nil }
                if musicOnly {
                    guard song.isPlayable,
                          !classification.collectionOnlySongIDs.contains(song.id),
                          classification.kind(
                              songID: song.id, sourceID: song.sourceID, filePath: song.filePath,
                              genre: song.genre, serverLibraryID: song.serverLibraryID
                          ) == .music else { return nil }
                }
                return song
            }
            if !matched.isEmpty || !fallbackToFirstPage { return matched }
        }
        return nil
    }

    var disabledPlaybackSourceIDs: Set<String> { preparingDisabledSourceIDs ?? disabledSourceIDs }

    func prepareStartupSavedQueue(ids: [String]) async -> [String: Song]? {
        guard !isUsable else { return nil }
        let directory = snapshotURL.deletingLastPathComponent()
        let caughtUpCatalog = catalogHost?.mirror.caughtUpCatalog
        let worker = Task.detached(priority: .userInitiated) { () throws -> [Song] in
            if let caughtUpCatalog {
                return try caughtUpCatalog.songs(ids: ids).compactMap { $0 }
            }
            let catalogPath = directory.appendingPathComponent("library-catalog.sqlite").path
            if LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) != nil,
               let diskCatalog = try? LibraryCatalog(path: catalogPath) {
                return try diskCatalog.songs(ids: ids).compactMap { $0 }
            }
            return try IncrementalSongPageReader.savedQueueSongs(
                at: directory.appendingPathComponent("library-songs.sqlite").path,
                ids: ids, minimumMigration: 0
            )
        }
        let rows = await withTaskCancellationHandler { try? await worker.value } onCancel: { worker.cancel() }
        guard let rows, !Task.isCancelled, !isUsable else { return nil }
        let prefixes = Dictionary(uniqueKeysWithValues: Set(rows.map(\.sourceID)).map { ($0, sourceIdentityResolver?($0) ?? $0) })
        let snapshot = snapshotURL
        let filtered = Task.detached(priority: .userInitiated) { () throws -> [String: Song] in
            let exclusions = try Self.startupSongExclusions(directory: directory, sourcePrefixes: prefixes)
            let tombstones = Set(try Self.playbackRules(at: snapshot).deletedSongIdentities ?? [])
            var result: [String: Song] = [:]
            for song in rows where song.isPlayable {
                try Task.checkCancellation()
                if LibrarySongAdmissionPolicy.verdict(for: song, prefix: prefixes[song.sourceID],
                    tombstones: tombstones, deviceExclusions: exclusions) == .admitted { result[song.id] = song }
            }
            return result
        }
        let result = await withTaskCancellationHandler { try? await filtered.value } onCancel: { filtered.cancel() }
        return isUsable || Task.isCancelled ? nil : result
    }

    func prepareStartupContinuation(_ request: QueueContinuation, repeatsAll: Bool) async -> PreparedQueueRequest<Song>? {
        if let sources = request.musicSourceIDs {
            return await prepareStartupPlayback(shuffled: false, sourceIDs: sources, continuing: request)
        }
        var remainder = request
        var items: [Song] = []
        while items.count < QueueWindowPolicy.refillBatch {
            let ids = remainder.takeNext(maxCount: QueueWindowPolicy.refillBatch - items.count, repeatsAll: repeatsAll)
            guard !ids.isEmpty else { break }
            guard let rows = await prepareStartupSavedQueue(ids: ids) else { return nil }
            let disabled = disabledPlaybackSourceIDs
            items.append(contentsOf: ids.compactMap { rows[$0] }.filter { !disabled.contains($0.sourceID) })
        }
        return PreparedQueueRequest(items: items, selectedIndex: 0, continuation: remainder.isExhausted ? nil : remainder)
    }

    private struct StartupPlaybackRules: Decodable {
        // crash-pattern: allow song-id-collection-property 启动恢复队列时读取的小状态歌单解码字段
        let playlistSongIDs: [String: [String]]?
        let deletedSongIdentities: [String]?

        private enum CodingKeys: CodingKey { case playlistSongIDs, deletedSongIdentities }
        private enum Playlist: String, CodingKey, CaseIterable {
            case liked = "primuse.system.liked"
            case disliked = "primuse.system.disliked"
            case next = "primuse.system.shuffleLinkNext"
            case previous = "primuse.system.shuffleLinkPrevious"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            deletedSongIdentities = try fields.decodeIfPresent([String].self, forKey: .deletedSongIdentities)
            if fields.contains(.playlistSongIDs), try !fields.decodeNil(forKey: .playlistSongIDs) {
                let lists = try fields.nestedContainer(keyedBy: Playlist.self, forKey: .playlistSongIDs)
                var membership: [String: [String]] = [:]
                for key in Playlist.allCases {
                    membership[key.rawValue] = try lists.decodeIfPresent([String].self, forKey: key)
                }
                playlistSongIDs = membership
            } else {
                playlistSongIDs = nil
            }
        }
    }

    private struct StartupPlaybackRulesMirror: Decodable {
        let formatVersion: Int
        let snapshotFingerprint: SnapshotFileFingerprint?
        let snapshot: StartupPlaybackRules
    }

    private nonisolated static let startupCacheFormatVersion = 2

    private nonisolated static func playbackRules(at url: URL) throws -> Snapshot {
        let fingerprint = snapshotFingerprint(at: url)
        var snapshot = Snapshot(songs: [], playlists: [])
        let mirrorURL = url.deletingLastPathComponent().appendingPathComponent("library-startup-cache.plist")
        let rules: StartupPlaybackRules?
        if let data = try? Data(contentsOf: mirrorURL, options: .mappedIfSafe),
           let mirror = try? PropertyListDecoder().decode(StartupPlaybackRulesMirror.self, from: data),
           mirror.formatVersion == startupCacheFormatVersion, mirror.snapshotFingerprint == fingerprint {
            rules = mirror.snapshot
        } else if fingerprint != nil {
            rules = try JSONDecoder().decode(StartupPlaybackRules.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        } else {
            rules = nil
        }
        snapshot.playlistSongIDs = rules?.playlistSongIDs
        snapshot.deletedSongIdentities = rules?.deletedSongIdentities
        return try applyingSnapshotDelta(to: snapshot, at: url, fingerprint: fingerprint, playbackRulesOnly: true)
    }

    func prepareStartupPlayback(
        shuffled: Bool, startingWith firstID: String? = nil, sourceIDs: Set<String>,
        preference: ShufflePreference = .uniform, localPlayCounts: [String: Int] = [:],
        continuing: QueueContinuation? = nil
    ) async -> PreparedQueueRequest<Song>? {
        _ = (shuffled, firstID, sourceIDs, preference, localPlayCounts, continuing)
        return nil
    }

    struct PresentationCacheStamp: Codable, Equatable, Sendable {
        let songRevision: Int64
        fileprivate let databaseFileNumber: UInt64
        fileprivate let snapshot: SnapshotFileFingerprint?
        fileprivate let delta: SnapshotFileFingerprint?
        fileprivate let exclusions: SnapshotFileFingerprint?
        fileprivate let playlists: SnapshotFileFingerprint?
    }

    func presentationCacheStamp() async -> PresentationCacheStamp? {
        let snapshot = snapshotURL, exclusions = deviceLocalExclusionURL, playlists = playlistDurabilityURL
        let generation = songMutationGeneration
        if isReady, let write = songStoreWriteTask, await write.value == nil { return nil }
        let stamp = await Task.detached(priority: .userInitiated) { () -> PresentationCacheStamp? in
            let dir = snapshot.deletingLastPathComponent()
            let catalogURL = dir.appendingPathComponent("library-catalog.sqlite")
            if let catalogRev = LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogURL.path),
               let fileNumber = Self.snapshotFingerprint(at: catalogURL)?.fileNumber {
                return PresentationCacheStamp(
                    songRevision: catalogRev, databaseFileNumber: fileNumber,
                    snapshot: Self.snapshotFingerprint(at: snapshot),
                    delta: Self.snapshotFingerprint(at: SnapshotDelta.url(for: snapshot)),
                    exclusions: Self.snapshotFingerprint(at: exclusions),
                    playlists: Self.snapshotFingerprint(at: playlists)
                )
            }
            let database = dir.appendingPathComponent("library-songs.sqlite")
            guard let state = try? IncrementalSongPageReader.startupState(at: database.path), state.isAuthoritative,
                  let fileNumber = Self.snapshotFingerprint(at: database)?.fileNumber,
                  state.completedMigrationVersion >= Self.loadedSongMigrationVersion else { return nil }
            return PresentationCacheStamp(songRevision: state.contentRevision, databaseFileNumber: fileNumber,
                                         snapshot: Self.snapshotFingerprint(at: snapshot),
                                         delta: Self.snapshotFingerprint(at: SnapshotDelta.url(for: snapshot)),
                                         exclusions: Self.snapshotFingerprint(at: exclusions),
                                         playlists: Self.snapshotFingerprint(at: playlists))
        }.value
        return !Task.isCancelled && generation == songMutationGeneration ? stamp : nil
    }

    private nonisolated static func startupSongExclusions(
        directory: URL, sourcePrefixes: [String: String] = [:]
    ) throws -> Set<String> {
        let url = directory.appendingPathComponent("library-device-local-excluded-songs.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let ledger = try JSONDecoder().decode(DeviceLocalExclusionLedger.self, from: Data(contentsOf: url))
        return ledger.resolvedIdentities(sourcePrefixes: sourcePrefixes)
    }

    func waitForSourceRemoval() async {
        while sourceRemovalInProgress {
            await withCheckedContinuation { sourceRemovalWaiters.append($0) }
        }
    }

    func finishSourceRemoval() {
        sourceRemovalInProgress = false
        replayDeferredMutations()
        let waiters = sourceRemovalWaiters
        sourceRemovalWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func whenReady(caller: StaticString = #function, file: StaticString = #fileID) async {
        _ = caller
        _ = file
        startPendingCatalogueRead()
        guard readiness != .ready else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if readiness == .ready {
                continuation.resume()
            } else {
                readinessContinuations.append(continuation)
            }
        }
    }

    func whenReady(timeout: Duration, caller: StaticString = #function, file: StaticString = #fileID) async -> Bool {
        _ = (caller, file)
        guard readiness != .ready else { return true }
        if !Task.isCancelled { startPendingCatalogueRead() }
        await waitForPublish(timeout: timeout)
        return isReady
    }

    private func waitForPublish(timeout: Duration?) async {
        guard readiness != .ready else { return }
        let id = UUID()
        let timer = timeout.map { timeout in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.resumeBoundedReadinessWaiter(id: id)
            }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if readiness == .ready || Task.isCancelled {
                    continuation.resume()
                } else {
                    boundedReadinessContinuations[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeBoundedReadinessWaiter(id: id)
            }
        }
        timer?.cancel()
    }

    private func resumeBoundedReadinessWaiter(id: UUID) {
        boundedReadinessContinuations.removeValue(forKey: id)?.resume()
    }

    func onReady(_ handler: @escaping @MainActor () -> Void) {
        if readiness == .ready {
            handler()
        } else {
            readinessHandlers.append(handler)
        }
    }

    var isPreparing: Bool { readiness == .preparing }

    func deferringUntilReady(
        _ work: @escaping @MainActor () -> Void, caller: StaticString = #function
    ) -> Bool {
        _ = caller
        guard isPreparing || sourceRemovalInProgress || catalogRequiresExternalSnapshotRetry else { return false }
        if catalogRequiresExternalSnapshotRetry { unreportedExternalSnapshotFailure = false }
        deferredMutations.append(work)
        return true
    }

    func markReadyBeforeDurableWrites() {
        guard isPreparing else { return }
        readiness = .ready
    }

    func replayDeferredMutations() {
        while !deferredMutations.isEmpty {
            let pending = deferredMutations
            deferredMutations.removeAll(keepingCapacity: false)
            for work in pending { work() }
            // 还得等(整库导入失败在等重试、还在准备、在删源)时,重放的修改会把自己排回来:留给下一次重放。
            // 在这里接着转就是主线程死循环 —— 真机上启动即卡死,被系统看门狗杀掉。
            if isPreparing || sourceRemovalInProgress || catalogRequiresExternalSnapshotRetry { return }
        }
        if !queuedSongFieldEdits.isEmpty { queuedSongFieldEdits = [:] }
    }

    func reconcilePreparingConfiguration() {
        if let ids = preparingDisabledSourceIDs {
            preparingDisabledSourceIDs = nil
            updateDisabledSourceIDs(ids)
        }
        if let configuration = preparingArtistNameConfiguration {
            preparingArtistNameConfiguration = nil
            updateArtistNameConfiguration(configuration)
        }
        if let folders = preparingAlbumArtistFolders {
            preparingAlbumArtistFolders = nil
            updateAlbumArtistFolders(folders)
        }
        if preparingGenreSeparatorsChanged {
            preparingGenreSeparatorsChanged = false
            genreSeparatorsDidChange()
        }
        if preparingContentClassificationRefresh {
            preparingContentClassificationRefresh = false
            refreshContentClassification()
        }
    }

    func notifyReadinessObservers() {
        let handlers = readinessHandlers
        readinessHandlers.removeAll(keepingCapacity: false)
        for handler in handlers { handler() }
        let continuations = readinessContinuations
        readinessContinuations.removeAll(keepingCapacity: false)
        for continuation in continuations { continuation.resume() }
        let bounded = boundedReadinessContinuations
        boundedReadinessContinuations.removeAll(keepingCapacity: false)
        for continuation in bounded.values { continuation.resume() }
    }

    func flushDeferredPersistenceAfterReadiness() {
        if deferredDeviceLocalExclusionWriteRequested {
            deferredDeviceLocalExclusionWriteRequested = false
            try? persistDeviceLocalExclusions()
        }
        if deferredPlaylistDurabilityWriteRequested {
            deferredPlaylistDurabilityWriteRequested = false
            _ = persistPlaylistDurabilityLedger()
        }
        if deferredPortableSnapshotPersistRequested {
            deferredPortableSnapshotPersistRequested = false
            persistNow()
        }
    }

    static func makePreparing(
        storageDirectory: URL? = nil,
        disabledSourceIDs: Set<String> = [],
        catalogMirroring: LibraryCatalogMirroring = .automatic
    ) -> MusicLibrary {
        MusicLibrary(
            disabledSourceIDs: disabledSourceIDs,
            storageDirectory: storageDirectory,
            startsPreparing: true,
            catalogMirroring: catalogMirroring
        )
    }

    func publish(_ prepared: PreparedStartup) {
        guard isPreparing else { return }
        loadSnapshot(preparedStartup: prepared)
    }

    func refreshContentClassification() {
        if isPreparing {
            preparingContentClassificationRefresh = true
            return
        }
        if sourceRemovalInProgress {
            deferredMutations.append { [weak self] in self?.refreshContentClassification() }
            return
        }
        contentClassificationRequestGeneration &+= 1
        contentClassificationRefreshTask?.cancel()
        contentClassificationRefreshTask = nil
        let snapshot = SpokenWordStore.shared.classificationSnapshot
        guard snapshot != visibleContentClassification else { return }
        reclassifyInTheCatalogWithoutTheModel()
        invalidateSearchCaches()
    }

    func refreshContentClassificationInBackground() async {
        if isPreparing {
            preparingContentClassificationRefresh = true
            return
        }
        await waitForSourceRemoval()
        if let hook = contentClassificationPreparationForTesting {
            await hook()
        }
        refreshContentClassification()
    }

    func updateAppleMusicLibrarySyncEnabled(_ enabled: Bool) {
        guard appleMusicLibrarySyncEnabled != enabled else { return }
        appleMusicLibrarySyncEnabled = enabled
        playlistCollectionRevision &+= 1
    }

    /// 由源列表驱动:Apple Music 被添加为音乐源时为 true,被移除后为 false。
    func updateAppleMusicSourceInstalled(_ installed: Bool) {
        guard appleMusicSourceInstalled != installed else { return }
        appleMusicSourceInstalled = installed
        playlistCollectionRevision &+= 1
    }

    func sourceSyncDidComplete() {
        sourceSyncCompletionRevision &+= 1
    }

    nonisolated static func makeSongCountsBySourceID(
        _ songs: [Song]
    ) -> [String: Int] {
        LibraryGroupingReference.makeSongCountsBySourceID(songs)
    }

    private nonisolated static func makePreferredArtworkSongLookup(
        songs: [Song]
    ) -> [String: String] {
        LibraryGroupingReference.makePreferredArtworkSongLookup(songs: songs)
    }

    private nonisolated static func artworkFallbackPrecedes(
        _ lhs: Song,
        _ rhs: Song
    ) -> Bool {
        LibraryGroupingReference.artworkFallbackPrecedes(lhs, rhs)
    }

    func invalidateSearchCaches() {
        searchRevision &+= 1
    }

    private func enqueueSearchIndexChanges(
        batch: PendingSongPersistenceBatch,
        after durableWrite: Task<Int64?, Never>?
    ) {
        let previous = searchIndexUpdateTask
        let sourceTypes = searchSources?.typesByID ?? [:]
        searchIndexUpdateTask = Task.detached(priority: .utility) { [weak self] in
            _ = await previous?.value
            if let durableWrite, await durableWrite.value == nil {
                return
            }
            let changes = await MainActor.run {
                let changes = batch.seal()
                if self?.pendingSongPersistenceBatch === batch {
                    self?.pendingSongPersistenceBatch = nil
                }
                return changes
            }
            await LibrarySearchIndex.shared.applyChanges(
                upserts: changes.upserts,
                deletingIDs: changes.deletingIDs.union(changes.renaming.keys).subtracting(changes.upserts.map(\.id)),
                generation: batch.generation, sourceTypes: sourceTypes
            )
        }
    }

    func enqueueSearchIndexDeletionsOnly(_ deletingIDs: Set<String>) {
        guard !deletingIDs.isEmpty else { return }
        let generation = LibrarySearchIndex.persistLibraryChangePending(defaults: searchIndexDefaults)
        let previous = searchIndexUpdateTask
        let sourceTypes = searchSources?.typesByID ?? [:]
        searchIndexUpdateTask = Task.detached(priority: .utility) {
            _ = await previous?.value
            await LibrarySearchIndex.shared.applyChanges(
                upserts: [], deletingIDs: deletingIDs, generation: generation, sourceTypes: sourceTypes
            )
        }
    }

    func prepareSearchIndexIfNeeded(timer: BackgroundMaintenanceTimer? = nil) async {
        await whenUsable()
        if let previous = searchIndexUpdateTask {
            _ = await previous.value
        }
        if let durableWrite = songStoreWriteTask, await durableWrite.value == nil {
            return
        }
        await prepareOwedSearchIndexOutsideTheModel(timer: timer, defaults: searchIndexDefaults)
    }

    private func enqueueLyricsSearchIndexRefresh(
        songID: String,
        fallbackText: String?,
        generation: Int
    ) {
        pendingSongPersistenceBatch?.seal()
        if let lyricsSearchIndexRefresh {
            lyricsSearchIndexRefresh(songID, fallbackText, generation)
            return
        }
        let previous = searchIndexUpdateTask
        searchIndexUpdateTask = Task.detached(priority: .utility) {
            _ = await previous?.value
            await LibrarySearchIndex.shared.refreshLyrics(
                songID: songID,
                fallbackText: fallbackText,
                generation: generation
            )
        }
    }

    /// SwiftUI scene commits have a strict watchdog budget. Keep incoming
    /// lyrics-search updates buffered while iOS moves active → background;
    /// scraping and cache writes continue, but the two 11k-element observable
    /// arrays are not republished in that narrow window.
    func beginSceneTransitionQuiescence() {
        guard !isDeferringSceneTransitionPublications else { return }
        // 攒着的资源补丁在这里落地, 这样紧接着的持久化屏障能带上它们 ——
        // 逐首发布时它们本来就已经写进 songs 了。
        flushPendingAssetReferencePatches()
        isDeferringSceneTransitionPublications = true
        pendingLyricsFlushTask?.cancel()
        pendingLyricsFlushTask = nil
        if lyricsSearchInvalidationTask != nil {
            deferredLyricsSearchInvalidation = true
        }
        lyricsSearchInvalidationTask?.cancel()
        lyricsSearchInvalidationTask = nil
        let needsImmediatePersistence = persistTask != nil || deferredPersistRequested
        persistTask?.cancel()
        persistTask = nil
        persistDeadline = nil
        if needsImmediatePersistence {
            deferredPersistRequested = false
            deferredPersistDeadline = nil
            persistNow()
        }
        plog("📚 Deferring library publications during scene transition")
    }

    /// 外部要整份替换快照文件时取得写入所有权。返回时: 已武装的防抖写入被
    /// 收起(记账留到交还时补), 在途的整份写入与启动缓存写入都已经落完。
    /// 之后本类的快照写入要么推迟、要么阻塞, 直到 `endExternalSnapshotWrite`。
    func beginExternalSnapshotWrite() async {
        externalSnapshotWriteOwners += 1
        if externalSnapshotWriteOwners == 1 {
            let armed = persistTask != nil || deferredPersistRequested
            if let deadline = persistDeadline {
                deferredPersistDeadline = min(deferredPersistDeadline ?? deadline, deadline)
            }
            persistTask?.cancel()
            persistTask = nil
            persistDeadline = nil
            deferredPersistRequested = armed
        }
        // 在途的写入是真正的危险:它早于栅栏出发, 却可能晚于事务落盘。
        _ = await persistWriteTask?.value
    }

    /// 交还写入所有权: 放行被挡住的写入方, 并补上区间内攒下的那次防抖写入。
    func endExternalSnapshotWrite() {
        guard externalSnapshotWriteOwners > 0 else { return }
        externalSnapshotWriteOwners -= 1
        guard externalSnapshotWriteOwners == 0 else { return }
        let waiters = externalSnapshotWriteWaiters
        externalSnapshotWriteWaiters = []
        for waiter in waiters { waiter.resume() }
        if deferredPersistRequested {
            resumeDeferredSnapshotPersistence()
        }
    }

    var isExternalSnapshotWriteOwned: Bool { externalSnapshotWriteOwners > 0 }

    /// 正在等待栅栏交还的屏障写入方数量。回归测试用它作为真实的同步点,
    /// 不必靠 sleep 去猜"被挡住的那个调用有没有跑到等待点"。
    var blockedSnapshotWriterCount: Int { externalSnapshotWriteWaiters.count }

    /// 屏障语义的写入方在这里排队等安装结束, 而不是被丢掉: 调用方要的是
    /// "返回时已落盘", 空写成功会让它提交一个磁盘上并不存在的状态。
    private func awaitExternalSnapshotWriteRelease() async {
        guard externalSnapshotWriteOwners > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            externalSnapshotWriteWaiters.append(continuation)
        }
    }

    func endSceneTransitionQuiescence() {
        guard isDeferringSceneTransitionPublications else { return }
        isDeferringSceneTransitionPublications = false
        plog("📚 Resuming deferred library publications after scene transition")

        if !pendingLyricsText.isEmpty {
            schedulePendingLyricsTextFlush()
        }
        if deferredLyricsSearchInvalidation {
            deferredLyricsSearchInvalidation = false
            scheduleLyricsSearchInvalidation()
        }
        if deferredPersistRequested {
            resumeDeferredSnapshotPersistence()
        }
    }

    private func resumeDeferredSnapshotPersistence() {
        deferredPersistRequested = false
        let remaining = deferredPersistDeadline.map { ContinuousClock.now.duration(to: $0).components }
        deferredPersistDeadline = nil
        let delay = remaining.map { max(0, Double($0.seconds) + Double($0.attoseconds) / 1e18) } ?? 2
        persistSnapshot(after: delay, marksMutation: false)
    }

    private func scheduleLyricsSearchInvalidation() {
        if isDeferringSceneTransitionPublications {
            deferredLyricsSearchInvalidation = true
            return
        }
        guard lyricsSearchInvalidationTask == nil else { return }
        lyricsSearchInvalidationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            self.lyricsSearchRevision &+= 1
            self.lyricsSearchInvalidationTask = nil
        }
    }

    private func schedulePendingLyricsTextFlush() {
        pendingLyricsFlushTask?.cancel()
        pendingLyricsFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.pendingLyricsFlushDelay))
            guard !Task.isCancelled else { return }
            self?.flushPendingLyricsText()
        }
    }

    private func flushPendingLyricsText() {
        let pending = pendingLyricsText
        pendingLyricsText.removeAll(keepingCapacity: true)
        pendingLyricsFlushTask = nil
        guard !pending.isEmpty else { return }

        updateLyricsText(pending)
    }

    /// Update only the lyrics text used by library search. This deliberately
    /// avoids `replaceSongs`: lyrics text does not affect album/artist grouping,
    /// playlist membership, player metadata, or artwork. Running the full
    /// replace pipeline here made a single scraped word-level lyric trigger
    /// needless main-actor work immediately after the lyrics UI appeared.

    func updateLyricsText(_ lyricsTextBySongID: [String: String]) {
        guard !lyricsTextBySongID.isEmpty else { return }
        if let lookup = rowWritesWithoutTheModel,
           updateLyricsTextWithoutTheModel(lyricsTextBySongID, lookup: lookup) { return }
        for (songID, text) in lyricsTextBySongID {
            pendingLyricsText[songID] = text
        }
        if deferringUntilReady({ [weak self] in self?.flushPendingLyricsText() }) { return }
        schedulePendingLyricsTextFlush()
    }

    func installEmbeddedCover(_ data: Data, for song: Song, refreshingEmbedded: Bool = false, store: MetadataAssetStore = .shared) async -> Bool {
        let original = song.coverArtFileName
        guard (original?.isEmpty ?? true) || (refreshingEmbedded && StoredArtworkOrigin.resolve(original) == .embedded) else { return false }
        func matchingSong() -> Song? {
            guard !Task.isCancelled, let live = visibleSong(id: song.id),
                  live.sourceID == song.sourceID, live.filePath == song.filePath,
                  live.fileSize == song.fileSize, live.revision == song.revision, live.lastModified == song.lastModified,
                  live.coverArtFileName == original else { return nil }
            return live
        }
        guard matchingSong() != nil,
              let reference = await store.storeAttributedCover(data, songID: nil, origin: .embedded),
              var live = matchingSong() else { return false }
        if live.coverArtFileName != reference {
            live.coverArtFileName = reference
            replaceSong(live)
        } else {
            // 同一引用的图片可能刚从文件恢复。已经显示了图片的视图会忽略这条通知。
            NotificationCenter.default.post(name: .primuseArtworkDidCache, object: live.id)
        }
        return true
    }

    /// Update cached artwork / lyrics references without rebuilding album,
    /// artist, playlist, and history indexes. Scraped sidecar assets only
    /// change where UI loaders read media from; they don't affect grouping.
    ///
    /// 刮削一轮会对几十首歌各调一次这里。逐首发布等于每首都把 `songs` 与
    /// `visibleSongs` 整份拷贝一遍并触发一次全局发布, 所以补丁先攒进
    /// `pendingAssetPatches`, 最多 `pendingAssetPatchFlushDelay` 秒后一次性
    /// 应用: 一批只拷一次、发布一次、落盘一次。需要立刻看到结果的调用方
    /// (整行替换与持久化屏障) 会先同步 flush。
    func updateAssetReferences(songID: String, coverRef: String? = nil, lyricsRef: String? = nil) {
        if rowWritesWithoutTheModel == nil, deferringUntilReady({ [weak self] in
            self?.updateAssetReferences(songID: songID, coverRef: coverRef, lyricsRef: lyricsRef)
        }) { return }
        guard coverRef != nil || lyricsRef != nil else { return }
        enqueueAssetReferencePatch(
            songID: songID,
            patch: PendingAssetReferencePatch(coverRef: coverRef, lyricsRef: lyricsRef)
        )
    }

    /// Update the optional MV reference without rebuilding album, artist,
    /// playlist, and history indexes. `nil` is meaningful here: it clears a
    /// stale video sidecar discovered during playback or scanning.
    func updateMusicVideoReference(songID: String, mvPath: String?) {
        // S2: 与 updateAssetReferences / updateLyricsText 同批排队, 否则这条
        // 编辑会因为空库查不到行而被直接丢掉。
        if rowWritesWithoutTheModel == nil, deferringUntilReady({ [weak self] in
            self?.updateMusicVideoReference(songID: songID, mvPath: mvPath)
        }) { return }
        // 与封面/歌词引用共用同一个批次: 两者改的都是同一行的旁挂资源指针,
        // 合批后刮削期间的 MV 清理不会再多拷一遍整库数组。
        enqueueAssetReferencePatch(
            songID: songID,
            patch: PendingAssetReferencePatch(musicVideoPath: mvPath, updatesMusicVideo: true)
        )
    }

    private func enqueueAssetReferencePatch(
        songID: String,
        patch: PendingAssetReferencePatch
    ) {
        pendingAssetPatches[songID, default: PendingAssetReferencePatch()].merge(patch)
        // 故意不做"每次调用都重排": 刮削的间隔可能短于窗口, 重排会让这批
        // 补丁一直等不到落地。第一条补丁定下截止时间, 窗口内的其余补丁搭车。
        guard pendingAssetPatchFlushTask == nil else { return }
        pendingAssetPatchFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.pendingAssetPatchFlushDelay))
            guard !Task.isCancelled else { return }
            self?.flushPendingAssetReferencePatches()
        }
    }

    /// 立刻应用攒下的资源引用补丁。整行替换 (`replaceSong(s)`)、场景切换静默
    /// 与持久化屏障都要先走这里, 这样"先补丁后整行替换"的顺序与逐首发布时
    /// 完全一致, 落盘也不会漏掉窗口内的补丁。

    func flushPendingAssetReferencePatches() {
        if sourceRemovalInProgress {
            deferredMutations.append { [weak self] in self?.flushPendingAssetReferencePatches() }
            return
        }
        pendingAssetPatchFlushTask?.cancel()
        pendingAssetPatchFlushTask = nil
        guard !pendingAssetPatches.isEmpty else { return }
        let pending = pendingAssetPatches
        pendingAssetPatches.removeAll()
        if let lookup = rowWritesWithoutTheModel,
           applyAssetReferencePatchesWithoutTheModel(pending, lookup: lookup) { return }
        queueAssetReferencePatchesForTheModel(pending)
    }

    private func queueAssetReferencePatchesForTheModel(_ pending: [String: PendingAssetReferencePatch]) {
        for (songID, patch) in pending {
            var merged = pendingAssetPatches[songID] ?? PendingAssetReferencePatch()
            if let coverRef = patch.coverRef { merged.coverRef = coverRef }
            if let lyricsRef = patch.lyricsRef { merged.lyricsRef = lyricsRef }
            if patch.updatesMusicVideo {
                merged.updatesMusicVideo = true
                merged.musicVideoPath = patch.musicVideoPath
            }
            pendingAssetPatches[songID] = merged
        }
        _ = deferringUntilReady { [weak self] in self?.flushPendingAssetReferencePatches() }
    }

    func flushPendingAssetReferencePatches(overlaying incoming: [Song]) -> [Song] {
        var overlays: [String: PendingAssetReferencePatch] = [:]
        if !pendingAssetPatches.isEmpty {
            for song in incoming {
                guard let patch = pendingAssetPatches[song.id] else { continue }
                overlays[song.id] = patch
            }
        }
        flushPendingAssetReferencePatches()
        guard !overlays.isEmpty else { return incoming }
        return incoming.map { song in
            guard let patch = overlays[song.id] else { return song }
            var merged = song
            if let coverRef = patch.coverRef { merged.coverArtFileName = coverRef }
            if let lyricsRef = patch.lyricsRef { merged.lyricsFileName = lyricsRef }
            // MV 的"清空"是有意义的写入, 只有带 updatesMusicVideo 的补丁才叠。
            if patch.updatesMusicVideo { merged.mvPath = patch.musicVideoPath }
            return merged
        }
    }

    struct PreparedIncomingSongs: Sendable {
        // crash-pattern: allow library-array-property 单次扫描批次离主线程预处理的原始输入
        let original: [Song]
        // crash-pattern: allow library-array-property 单次扫描批次离主线程预处理的派生结果
        let derived: [Song]
        let artistNameConfiguration: ArtistNameConfiguration
        let automaticArtworkCatalogRevision: UInt64
    }

    func prepareIncomingSongsOffMain(_ incoming: [Song]) async -> PreparedIncomingSongs {
        let configuration = artistNameConfiguration
        let catalogs = automaticArtistArtworkCatalogsBySource
        let revision = automaticArtistArtworkCatalogRevision
        let derived = await Task.detached(priority: .utility) {
            let memo = DerivedIDMemo()
            var artworkMemo = AutomaticArtistArtworkMemo()
            var derived: [Song] = []
            derived.reserveCapacity(incoming.count)
            for var song in incoming {
                Self.fillDerivedIDs(&song, configuration: configuration, memo: memo)
                Self.applyAutomaticArtistArtwork(
                    to: &song,
                    catalogsBySource: catalogs,
                    artistNameConfiguration: configuration,
                    memo: &artworkMemo
                )
                derived.append(song)
            }
            return derived
        }.value
        return PreparedIncomingSongs(
            original: incoming,
            derived: derived,
            artistNameConfiguration: configuration,
            automaticArtworkCatalogRevision: revision
        )
    }

    /// 准备期间名字规则或自动歌手图变了、资料库还在装载, 或者要和服务端已有的行合并
    /// (合并后要按合并结果重算), 都照原路逐首算。
    func addSongs(
        _ prepared: PreparedIncomingSongs,
        affectedSourceIDs: Set<String>?,
        notifyRemovals: Bool = false,
        pruneMissingSongs: Bool = false,
        authoritativeIncomingIDs: Set<String>? = nil,
        mergeServerCatalogRows: Bool,
        indexMaintenance: LibraryMaintenanceDisposition
    ) {
        let derivationIsCurrent = !isPreparing
            && !mergeServerCatalogRows
            && prepared.artistNameConfiguration == artistNameConfiguration
            && prepared.automaticArtworkCatalogRevision == automaticArtistArtworkCatalogRevision
        addSongs(
            derivationIsCurrent ? prepared.derived : prepared.original,
            affectedSourceIDs: affectedSourceIDs,
            notifyRemovals: notifyRemovals,
            pruneMissingSongs: pruneMissingSongs,
            authoritativeIncomingIDs: authoritativeIncomingIDs,
            mergeServerCatalogRows: mergeServerCatalogRows,
            indexMaintenance: indexMaintenance,
            derivedFieldsArePrepared: derivationIsCurrent
        )
    }

    /// Add songs from a scan result and rebuild albums/artists.
    ///
    /// `notifyRemovals` 控制是否在发现"affected source 里有歌不在 incoming 里"
    /// 时发出 `primuseSongsRemoved` 通知。完整扫描结束 (completeScan) 应当
    /// 传 true (远端真的少了一首歌, listener 应当清缓存); 中间 flush 应当
    /// 传 false ── 因为中间 flush 拿到的是部分扫描结果, 还没扫到的歌会被
    /// line 164 临时移除, 下次 flush 又补回, 这种"伪移除"不应触发缓存清理。
    /// `pruneMissingSongs` 进一步控制是否真的从内存资料库移除缺失歌曲；远端请求
    /// 降级为本机部分结果时必须传 false，否则未下载的 Apple Music 歌曲及其元数据
    /// 会被误删。

    func addSongs(
        _ newSongs: [Song],
        affectedSourceIDs explicitAffectedSourceIDs: Set<String>? = nil,
        notifyRemovals: Bool = true,
        pruneMissingSongs: Bool = true,
        authoritativeIncomingIDs: Set<String>? = nil,
        mergeServerCatalogRows: Bool = false,
        indexMaintenance: LibraryMaintenanceDisposition = .immediate,
        derivedFieldsArePrepared: Bool = false
    ) {
        let batch = IncomingSongBatch(
            rows: newSongs, affectedSourceIDs: explicitAffectedSourceIDs, notifyRemovals: notifyRemovals,
            pruneMissingSongs: pruneMissingSongs, authoritativeIncomingIDs: authoritativeIncomingIDs,
            mergeServerCatalogRows: mergeServerCatalogRows, indexMaintenance: indexMaintenance,
            derivedFieldsArePrepared: derivedFieldsArePrepared
        )
        if applyingIncomingSongsWithoutTheModel(batch) { return }
        if deferringUntilReady({ [weak self] in self?.addSongs(batch) }) { return }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            _ = applyingIncomingSongsWithoutTheModel(batch)
        }
    }

    struct IncomingRowMerge {
        enum Change {
            case appended
            case contentChanged
            /// 交来的是没读到元数据的「光秃」一行而库里那一行有:留库里的元数据,只换扫描说了算的那几项。
            case keptMetadata(changed: Bool)
            case replaced(changed: Bool)
        }
        var row: Song
        var change: Change
        var serverReplacedArtwork = false
        /// 路径变了(交来的路径非空且与库里那一行不同)。
        var movesFile = false
        var presentationChanged = false

        /// 落地之后库里那一行会不会变。
        var changesTheRow: Bool {
            switch change {
            case .appended, .contentChanged: true
            case .keptMetadata(let changed), .replaced(let changed): changed
            }
        }
    }

    func mergeIncomingRow(
        _ song: Song,
        existing: Song?,
        mergeServerCatalogRows: Bool,
        derivedFieldsArePrepared: Bool,
        memo: DerivedIDMemo
    ) -> IncomingRowMerge {
        var newSong = song
        if newSong.sourceID == AppleMusicLibraryIdentity.sourceID, let existing {
            newSong = SongUserMetadataPolicy.preservingUserEdits(from: existing, in: newSong)
            newSong.lyricsFileName = existing.lyricsFileName ?? newSong.lyricsFileName
            newSong.lyricsText = existing.lyricsText ?? newSong.lyricsText
        }
        var serverReplacedArtwork = false
        if mergeServerCatalogRows, let existing {
            newSong = ServerSongCatalogMergePolicy.merged(
                existing: existing,
                incoming: newSong
            )
            serverReplacedArtwork = Self.serverReplacedArtwork(from: existing, to: newSong)
        }
        // 扫描入库仍旧走逐首口径: 整批的目录兄弟关系由随后的整库重建
        // 通过 `albumIDCorrections` 纠正。
        if let existing, Self.sharesGroupingInputs(existing, newSong) {
            newSong.albumID = existing.albumID
            newSong.artistID = existing.artistID
            if !derivedFieldsArePrepared { applyAutomaticArtistArtwork(to: &newSong) }
        } else if !derivedFieldsArePrepared {
            MusicLibrary.fillDerivedIDs(
                &newSong,
                configuration: artistNameConfiguration,
                memo: memo
            )
            applyAutomaticArtistArtwork(to: &newSong)
        }
        guard let existing else {
            return IncomingRowMerge(row: newSong, change: .appended, serverReplacedArtwork: serverReplacedArtwork)
        }
        let movesFile = !newSong.filePath.isEmpty && newSong.filePath != existing.filePath
        // Use the same replacement predicate as server-catalogue
        // merging. Format and CUE-boundary changes must invalidate
        // cached bytes and metadata just like size, mtime or revision
        // changes; otherwise the bare-row preservation path below can
        // silently restore stale technical fields.
        if ServerSongCatalogMergePolicy.contentChanged(
            existing: existing,
            incoming: newSong
        ) {
            return IncomingRowMerge(
                row: newSong, change: .contentChanged, serverReplacedArtwork: serverReplacedArtwork, movesFile: movesFile
            )
        }
        // "Bare incoming" matches `MetadataBackfillService.isBareSong` —
        // a Phase A scan that found no metadata. If the existing
        // entry has any metadata at all, prefer it.
        let incomingHasTechnicalMetadata = newSong.duration > 0 || newSong.bitRate != nil
        let incomingHasCatalogMetadata = newSong.artistID != nil
            || newSong.albumID != nil
            || newSong.year != nil
            || newSong.genre != nil
        let incomingIsBare = !incomingHasTechnicalMetadata && !incomingHasCatalogMetadata
        let existingHasTechnicalMetadata = existing.duration > 0 || existing.bitRate != nil
        let existingHasCatalogMetadata = existing.artistID != nil
            || existing.albumID != nil
            || existing.year != nil
            || existing.genre != nil
        let existingHasMetadata = existingHasTechnicalMetadata || existingHasCatalogMetadata
        if incomingIsBare && existingHasMetadata {
            var merged = existing
            // A stable provider identity can survive a remote rename
            // or move. The fresh scan is authoritative for location
            // even when its metadata payload is otherwise bare.
            if !newSong.filePath.isEmpty {
                merged.filePath = newSong.filePath
            }
            merged.fileSize = newSong.fileSize
            merged.lastModified = newSong.lastModified
            if newSong.dateAdded < merged.dateAdded {
                merged.dateAdded = newSong.dateAdded
            }
            merged.serverPlayCount = newSong.serverPlayCount
            if mergeServerCatalogRows {
                merged.serverFilePath = newSong.serverFilePath
            } else if let serverFilePath = newSong.serverFilePath {
                merged.serverFilePath = serverFilePath
            }
            if let libraryID = newSong.serverLibraryID { merged.serverLibraryID = libraryID }
            // Always refresh revision — when the connector starts
            // surfacing a fingerprint that wasn't there before
            // (e.g. user upgraded to a build that reads md5), we
            // want existing songs to pick it up so the next scan
            // can detect overwrites.
            if newSong.revision != nil { merged.revision = newSong.revision }
            // Sidecar from a fresh scan (sibling listing) wins over
            // backfill's embedded-art reference; if the scan didn't
            // find any, keep what backfill stored.
            if let cover = newSong.coverArtFileName { merged.coverArtFileName = cover }
            if let artistArtwork = newSong.artistArtworkFileName {
                merged.artistArtworkFileName = artistArtwork
            }
            if let lyrics = newSong.lyricsFileName { merged.lyricsFileName = lyrics }
            if let mvPath = newSong.referencedMusicVideoPath { merged.mvPath = mvPath }
            if let tracks = newSong.embeddedMediaTracks { merged.embeddedMediaTracks = tracks }
            return IncomingRowMerge(
                row: merged, change: .keptMetadata(changed: merged != existing),
                serverReplacedArtwork: serverReplacedArtwork, movesFile: movesFile,
                presentationChanged: Self.songPresentationChanged(from: existing, to: merged)
            )
        }
        return IncomingRowMerge(
            row: newSong, change: .replaced(changed: newSong != existing),
            serverReplacedArtwork: serverReplacedArtwork, movesFile: movesFile,
            presentationChanged: Self.songPresentationChanged(from: existing, to: newSong)
        )
    }

    // MARK: Unchanged incoming songs without the song model (AM-a)

    /// AM-a:歌曲模型不在内存里时,一整源交来的歌(Apple Music 资料库每次刷新整份交来)先与曲库目录比:
    /// 一首都不新、不改、不少时给一张「不改」的凭据。调用方落地之前核对它(`incomingSongsAreUnchanged`),
    /// 核对得上就不调 `addSongs`(它在模型不在时排队、请求装载),改调 `noteUnchangedIncomingSongs`。
    ///
    /// 「改」的口径就是 `addSongs` 的:每一首过同一个 `mergeIncomingRow`(Apple Music 行保留用户改过的字段与歌词、
    /// 分组输入没变时沿用库里的专辑 / 艺人 id、自动艺人图,内容变了、光秃的一行留库里的元数据、别的整行比),
    /// 与目录里那一行比(按本机移除表筛过,与按 id 读的答案相同);库里没有的是新行;剪枝时这个源在目录里而这次
    /// 没交来的是要删的;墓碑或本机移除挡下、而又可能被撤销或让路的,算改;剪枝要丢掉本机保留着的行的,算改。
    /// 交来的派生字段按模型在内存里时的规则取(名字规则与自动艺人图没变就用后台算好的那份)。
    ///
    /// nil:有改动,或者此刻不能这样比(模型在内存里、小状态落不了盘、目录答不了、路上的改动等不到确认、
    /// 还有排着的整行改动,或者比的途中曲库一直在变)—— 调用方照旧调 `addSongs`。每次给 nil 都记一行原因
    /// (哪一条条件、哪一行哪个字段),`unchangedIncomingRefusal` 留着最后一次的。比的途中别处的写落下来时
    /// 等它们确认后从头再比,最多三次。
    func prepareUnchangedIncomingSongs(
        _ prepared: PreparedIncomingSongs,
        affectedSourceIDs: Set<String>,
        pruneMissingSongs: Bool,
        mergeServerCatalogRows: Bool
    ) async -> UnchangedIncomingSongs? {
        // 每一次不给凭据都记一行为什么(手机上分得清是哪一条),测试读最后一次的。
        func refuse(_ why: String) -> UnchangedIncomingSongs? {
            unchangedIncomingRefusal = why
            plog("🧠 AM-a: incoming songs not judged unchanged (\(why)) sources=\(affectedSourceIDs.count) songs=\(prepared.original.count)")
            return nil
        }
        unchangedIncomingRefusal = nil
        guard !affectedSourceIDs.isEmpty else { return refuse("no source") }
        let started = ContinuousClock.now
        var attempt = 0
        while true {
            attempt += 1
            if let why = await unchangedIncomingCheckRefusalAfterSettling() { return refuse(why) }
            guard let lookup = lookupOutsideTheModel, let state = incomingSongsCheckState() else {
                return refuse(incomingSongsCheckRefusal() ?? "the catalog cannot answer")
            }
            let derivationIsCurrent = !mergeServerCatalogRows
                && prepared.artistNameConfiguration == artistNameConfiguration
                && prepared.automaticArtworkCatalogRevision == automaticArtistArtworkCatalogRevision
            let incoming = derivationIsCurrent ? prepared.derived : prepared.original
            let incomingIDs = Set(incoming.map(\.id))
            // 剪枝会丢掉这几个源里本机保留着、这次没交来的行(`discardRetainedSongs`):有就算改。
            if pruneMissingSongs {
                let dropped = deviceLocalExcludedSongsByID.values.filter {
                    affectedSourceIDs.contains($0.sourceID) && !incomingIDs.contains($0.id)
                }
                if let first = dropped.first { return refuse("pruning drops \(dropped.count) retained rows, first \(first.id)") }
            }
            // 准入:墓碑与本机移除挡下的行不入库;挡下而可能被撤销、让路的(那时会改)算改。
            var blockedIDs: Set<String> = []
            if LibrarySongAdmissionPolicy.hasAdmissionFilters(
                tombstones: deletedSongIdentities, deviceExclusions: deviceLocalExcludedSongIdentities
            ) {
                var prefixes: [String: String] = [:]
                for sourceID in Set(incoming.map(\.sourceID)) { prefixes[sourceID] = sourceIdentityResolver?(sourceID) }
                let canRevokeTombstones = deviceLocalFilePresenceProbe != nil || !deletedSongIdentityDetails.isEmpty
                for song in incoming {
                    switch admissionVerdict(song, prefixes: prefixes) {
                    case .admitted:
                        continue
                    case .blockedByTombstone:
                        if canRevokeTombstones { return refuse("a tombstoned row may be revoked: \(song.id)") }
                    case .blockedByDeviceExclusion:
                        if deviceExclusionsYieldToReplacedFiles,
                           LibrarySongAdmissionPolicy.replacedFileReleasesDeviceExclusion(
                               retained: retainedSongForExclusion(of: song), scanned: song
                           ) { return refuse("a device exclusion yields to a replaced file: \(song.id)") }
                    }
                    blockedIDs.insert(song.id)
                }
            }
            let admittedIDs = incomingIDs.subtracting(blockedIDs)
            guard let read = await Task.detached(priority: .utility, operation: {
                try? UnchangedIncomingRead(
                    ids: Array(admittedIDs), sourceIDs: pruneMissingSongs ? affectedSourceIDs : [], lookup: lookup
                )
            }).value else { return refuse("catalog not readable") }
            #if DEBUG
            if let pause = unchangedIncomingReadDidFinishForTesting { await pause() }
            #endif
            let after = incomingSongsCheckState()
            guard after == state else {
                let why = "changed during the read: " + Self.unchangedIncomingDifference(state, after) {
                    self.incomingSongsCheckRefusal()
                }
                // 别处的写(补读、封面补丁、iCloud 收到的墓碑……)正好落在读的这几十毫秒里:不放弃,等路上的写确认了
                // 从头再比一次(条件、准入、派生都按那一刻重算),最多三次。
                if attempt < 3 { continue }
                return refuse(why + " (\(attempt) attempts)")
            }
            let excludes = !deviceLocalExcludedSongIdentities.isEmpty
            func admitted(_ song: Song?) -> Song? { excludes ? admittedOutsideTheModel(song) : song }
            // 逐首过 `addSongs` 那一步;库里的那一行按落地时的先后跟着变(同一首交来两次时第二次对着第一次的结果)。
            var current: [String: Song] = [:]
            // 改了的行(只改不影响分组、不搬文件、不换内容的字段):与 `addSongs` 落地的同一个合并结果,
            // 落地时不靠模型写进旧库与目录(`applyChangedIncomingRows`)。
            var changedRows: [String: UnchangedIncomingSongs.ChangedRow] = [:]
            var changedOrder: [String] = []
            let memo = DerivedIDMemo()
            for song in incoming where !blockedIDs.contains(song.id) {
                guard let existing = current[song.id] ?? admitted(read.stored[song.id]) else { return refuse("new row \(song.id)") }
                let merge = mergeIncomingRow(
                    song, existing: existing, mergeServerCatalogRows: mergeServerCatalogRows,
                    derivedFieldsArePrepared: derivationIsCurrent, memo: memo
                )
                guard merge.changesTheRow || merge.movesFile || merge.presentationChanged || merge.serverReplacedArtwork else {
                    current[song.id] = existing
                    continue
                }
                let difference = Self.incomingRowDifference(merge, existing: existing)
                if case .contentChanged = merge.change { return refuse("row differs \(song.id): \(difference)") }
                guard !merge.movesFile, !merge.serverReplacedArtwork, Self.sharesGroupingInputs(existing, merge.row) else {
                    return refuse("row differs \(song.id): \(difference)")
                }
                guard changedRows.count < LibraryScale.maxMaterializedRows else {
                    return refuse("more than \(LibraryScale.maxMaterializedRows) rows differ")
                }
                if changedRows[song.id] == nil { changedOrder.append(song.id) }
                let previous = changedRows[song.id]?.previous ?? existing
                changedRows[song.id] = UnchangedIncomingSongs.ChangedRow(
                    previous: previous, row: merge.row, presentationChanged: merge.presentationChanged
                        || changedRows[song.id]?.presentationChanged == true,
                    difference: "\(song.id): \(difference)"
                )
                current[song.id] = merge.row
            }
            if pruneMissingSongs {
                // 这几个源里存着、这次没交来的(按本机移除表筛过之后还在的)要删。
                let missing = read.sourceSongIDs.subtracting(admittedIDs)
                if !missing.isEmpty {
                    guard excludes else { return refuse("\(missing.count) stored rows missing from the batch, first \(missing.min() ?? "")") }
                    guard let rows = storedSongsOutsideTheModel(Array(missing), lookup: lookup, observed: false) else {
                        return refuse("catalog not readable (missing rows)")
                    }
                    if let stored = rows.lazy.compactMap({ $0 }).first {
                        return refuse("stored rows missing from the batch, first \(stored.id)")
                    }
                }
            }
            let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
            let changed = changedOrder.compactMap { changedRows[$0] }
            plog("🧠 AM-a: incoming songs unchanged sources=\(affectedSourceIDs.count) songs=\(incoming.count) ms=\(elapsed)"
                 + (attempt > 1 ? " attempts=\(attempt)" : "")
                 + (changed.isEmpty ? "" : " changedRows=\(changed.count) first: " + changed.prefix(2).map(\.difference).joined(separator: " | ")))
            return UnchangedIncomingSongs(state: state, changedRows: changed)
        }
    }

    /// 紧接着落地之前(同一轮主线程里):凭据还作数吗(比的那一刻之后曲库没有一点改动,名字规则、自动艺人图、
    /// 墓碑、本机移除都没变,模型还不在内存里,小状态落得了盘)。
    func incomingSongsAreUnchanged(_ unchanged: UnchangedIncomingSongs) -> Bool {
        let now = incomingSongsCheckState()
        if now == unchanged.state { return true }
        let why = Self.unchangedIncomingDifference(unchanged.state, now) { self.incomingSongsCheckRefusal() }
        unchangedIncomingRefusal = "at commit: " + why
        plog("🧠 AM-a: unchanged incoming songs no longer hold at commit (\(why))")
        return false
    }

    /// 不靠模型比交来的歌此刻差哪一条(与 `incomingSongsCheckState` 的条件一一对应,给日志用);nil = 都齐。
    /// 只读:不经 `lookupOutsideTheModel`(目录答不了时它会排一次装载)。`ignoringCatalogWrites`:路上还没确认的
    /// 目录写、还没镜像到的整份替换不算(它们过一会儿就确认,调用方先等)。

    private func incomingSongsCheckRefusal(ignoringCatalogWrites: Bool = false) -> String? {
        guard portableSnapshotIsSongless else { return "the snapshot carries the songs" }
        guard catalogAttached else { return "the catalog is not attached" }
        guard hasAuthoritativeCatalog else { return "no song store" }
        guard !persistenceBlockedByCorruption else { return "snapshot persistence is blocked" }
        guard !isPreparing, !sourceRemovalInProgress else { return "source removal or preparation is running" }
        guard deferredMutations.isEmpty else { return "mutations are queued (\(deferredMutations.count))" }
        guard queuedSongFieldEdits.isEmpty else { return "row field edits are queued (\(queuedSongFieldEdits.count))" }
        guard pendingAssetPatches.isEmpty else { return "asset reference patches are pending (\(pendingAssetPatches.count))" }
        guard let lookup = lookupOutsideTheModel else { return "the catalog cannot answer" }
        let writes = lookup.pendingWrites
        if !ignoringCatalogWrites {
            guard writes.pendingCount == 0 else { return "catalog writes are in flight (\(writes.pendingCount))" }
            guard writes.answersLikeMemory else { return "a full replacement is not mirrored yet" }
        }
        return nil
    }

    func unchangedIncomingCheckRefusalAfterSettling() async -> String? {
        if let why = incomingSongsCheckRefusal(ignoringCatalogWrites: true) { return why }
        guard let writes = catalogHost?.pendingWrites else { return "no catalog attached" }
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            let pending = writes.pendingCount
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)) else {
                return "catalog writes not acknowledged within 2 s (\(pending) pending"
                    + (writes.answersLikeMemory ? ")" : ", a whole replacement not mirrored or following stopped)")
            }
        }
        return incomingSongsCheckRefusal()
    }

    private static func unchangedIncomingDifference(
        _ before: UnchangedIncomingSongs.State, _ after: UnchangedIncomingSongs.State?, refusal: () -> String?
    ) -> String {
        guard let after else { return refusal() ?? "the check cannot run" }
        var changed: [String] = []
        if after.pendingWrites != before.pendingWrites { changed.append("catalog following restarted") }
        if after.sequence != before.sequence { changed.append("catalog writes \(before.sequence)→\(after.sequence)") }
        if after.exclusions != before.exclusions { changed.append("device exclusions") }
        if after.tombstones != before.tombstones { changed.append("tombstones") }
        if after.artistNames != before.artistNames { changed.append("artist-name rules") }
        if after.artwork != before.artwork { changed.append("automatic artist artwork") }
        return changed.joined(separator: ", ")
    }

    /// 交来的这一首落地会怎样改库里那一行:哪一种改动、前几个不同的字段(按名字排)。
    fileprivate static func incomingRowDifference(_ merge: IncomingRowMerge, existing: Song) -> String {
        var parts: [String] = []
        switch merge.change {
        case .appended: parts.append("appended")
        case .contentChanged: parts.append("content changed")
        case .keptMetadata(let changed): if changed { parts.append("kept metadata, changed") }
        case .replaced(let changed): if changed { parts.append("replaced") }
        }
        if let fields = fieldEdits(from: existing, to: merge.row), !fields.isEmpty {
            let names = fields.keys.sorted()
            parts.append("fields " + names.prefix(4).joined(separator: ","))
            // 前两个字段前后的值(各截到 240 个字符):手机上分得清是真改了,还是同一样东西换了个写法。
            let before = encodedFields(of: existing) ?? [:]
            func value(_ any: Any?) -> String {
                guard let any, !(any is NSNull) else { return "nil" }
                let text = String(describing: any)
                return text.count > 240 ? String(text.prefix(240)) + "…" : text
            }
            for name in names.prefix(2) {
                parts.append("\(name) '\(value(before[name]))' → '\(value(fields[name]))'")
            }
        }
        if merge.movesFile { parts.append("moves the file") }
        if merge.presentationChanged { parts.append("presentation") }
        if merge.serverReplacedArtwork { parts.append("server artwork") }
        return parts.joined(separator: "; ")
    }

    /// 凭据里改了的那几行(与 `addSongs` 落地的同一个合并结果)此刻写下去:模型不在内存里时走不靠模型的行写
    /// (旧库与目录),替换令牌、搜索缓存与 `addSongs` 对这些行做的相同(分组输入没变,不用整库重建;没有新行、
    /// 没有删掉的行,歌单、最近播放与待认领身份都不受影响)。一行都没改时什么都不做。紧接着
    /// `incomingSongsAreUnchanged` 用(同一轮主线程里)。false:此刻写不了(调用方照旧 `addSongs`)。

    func applyChangedIncomingRows(of unchanged: UnchangedIncomingSongs) -> Bool {
        let changed = unchanged.changedRows
        guard !changed.isEmpty else { return true }
        guard rowWritesWithoutTheModel != nil, incomingSongsCheckState() == unchanged.state else { return false }
        var replacementIDs: Set<String> = []
        var songListSnapshotChanged = false
        for change in changed where change.presentationChanged {
            replacementIDs.insert(change.row.id)
            if change.previous.sourceID != change.row.sourceID || change.previous.isPlayable != change.row.isPlayable {
                songListSnapshotChanged = true
            }
        }
        invalidateSearchCaches()
        persistSongChanges(upserts: changed.map(\.row), withoutTheModel: true)
        if !replacementIDs.isEmpty {
            lastReplacedSongIDs = replacementIDs
            lastReplacedSong = replacementIDs.count == 1 ? changed.first { $0.row.id == replacementIDs.first }?.row : nil
            if songListSnapshotChanged { songListSnapshotInvalidationRevision &+= 1 }
            songReplacementToken = UUID()
        }
        plog("🧠 AM-a: \(changed.count) changed incoming rows written without the song model")
        return true
    }

    func noteUnchangedIncomingSongs(affectedSourceIDs: Set<String>, notifyRemovals: Bool, pruneMissingSongs: Bool) {
        let membersBefore = playlistSongIDs
        let historyBefore = recentPlaybackSongIDs
        cleanPlaylistEntries()
        cleanPlaybackHistoryEntries()
        if playlistSongIDs != membersBefore || recentPlaybackSongIDs != historyBefore { persistSnapshot() }
        if notifyRemovals && pruneMissingSongs && !affectedSourceIDs.isEmpty {
            NotificationCenter.default.post(
                name: .primuseSourceCatalogPruned,
                object: self,
                userInfo: ["sourceIDs": affectedSourceIDs]
            )
        }
    }

    private func incomingSongsCheckState() -> UnchangedIncomingSongs.State? {
        guard smallStateWritesWithoutTheModel != nil, queuedSongFieldEdits.isEmpty,
              pendingAssetPatches.isEmpty, let lookup = lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        guard writes.pendingCount == 0, writes.answersLikeMemory else { return nil }
        return UnchangedIncomingSongs.State(
            pendingWrites: ObjectIdentifier(writes), sequence: writes.lastSequence,
            exclusions: deviceLocalExclusionRevision, tombstones: deletedSongIdentitiesRevision,
            artistNames: artistNameConfiguration, artwork: automaticArtistArtworkCatalogRevision
        )
    }

    struct UnchangedIncomingSongs {
        fileprivate struct State: Equatable {
            let pendingWrites: ObjectIdentifier
            let sequence: UInt64
            let exclusions: UInt64
            let tombstones: UInt64
            let artistNames: ArtistNameConfiguration
            let artwork: UInt64
        }
        fileprivate let state: State
        /// 改了的行(合并结果与库里原来那一行):落地时不靠模型写(`applyChangedIncomingRows`)。空 = 一首都没改。
        fileprivate let changedRows: [ChangedRow]

        fileprivate struct ChangedRow {
            let previous: Song
            let row: Song
            let presentationChanged: Bool
            /// 日志用:哪一首、哪种改动、前几个字段前后的值。
            let difference: String
        }

        /// 要写的行数(0 = 原样)。
        var changedRowCount: Int { changedRows.count }
    }

    /// 在主线程外从目录读的那一份:交来的 id 在目录里存着的行,剪枝时这几个源在目录里的全部 id。
    fileprivate struct UnchangedIncomingRead: Sendable {
        // crash-pattern: allow library-array-property 一次交来的那么多行(一个源的一次刷新),比完就丢
        let stored: [String: Song]
        // crash-pattern: allow song-id-collection-property 剪枝时这几个源的 id(与 `addSongs` 剪枝那一遍同规模),比完就丢
        let sourceSongIDs: Set<String>

        init(ids: [String], sourceIDs: Set<String>, lookup: LibraryCatalogSongLookup) throws {
            var stored: [String: Song] = [:]
            for case let song? in try lookup.songs(ids: ids) { stored[song.id] = song }
            var sourceSongIDs: Set<String> = []
            for sourceID in sourceIDs { sourceSongIDs.formUnion(try lookup.catalog.songIDSet(.source(sourceID))) }
            self.stored = stored
            self.sourceSongIDs = sourceSongIDs
        }
    }

    #if os(tvOS)
    struct ScanPruningRecovery {
        let sourceID: String
        // crash-pattern: allow library-array-property 电视单源扫描剪枝回滚暂存(有界于被剪枝行)
        fileprivate let songs: [Song]
        // crash-pattern: allow song-id-collection-property 电视单源扫描剪枝回滚歌单快照
        fileprivate let memberships: [String: [String]]
        fileprivate let playlistDates: [String: Date]
        // crash-pattern: allow song-id-collection-property 电视单源扫描剪枝回滚最近播放快照
        fileprivate let recentIDs: [String]
        fileprivate let removedLocalSegments: [SongLocalRemovalEntry]
        // crash-pattern: allow song-id-collection-property 电视单源扫描剪枝后歌单快照
        fileprivate var prunedMemberships: [String: [String]]?
        var isEmpty: Bool { songs.isEmpty && removedLocalSegments.isEmpty }
    }

    func beginScanPruning(_ incoming: [Song], sourceID: String) -> ScanPruningRecovery {
        adoptScannedIDsForRetainedSongs(incoming, sourceID: sourceID)
        let incomingIDs = Set(incoming.map(\.id))
        // 走完整个源再筛:只看前 5,000 首时,排在后面的、已经不在这次扫描里的歌永远剪不掉。
        let removed = sourceStoredSongs(sourceID, notIn: incomingIDs)
        let removedLocalSegments = deviceLocalExcludedSongsByID.values.compactMap { song -> SongLocalRemovalEntry? in
            guard song.sourceID == sourceID, !incomingIDs.contains(song.id),
                  SourceFileDeletionPolicy.isFileSegment(song) else { return nil }
            let metadata = deviceLocalRemovalMetadataByID[song.id]
            return SongLocalRemovalEntry(
                song: song,
                reason: metadata?.reason ?? Self.legacyLocalRemovalReason,
                removedAt: metadata?.removedAt ?? Date(timeIntervalSince1970: 0),
                detail: metadata?.detail
            )
        }
        var recovery = ScanPruningRecovery(
            sourceID: sourceID,
            songs: removed,
            memberships: playlistSongIDs,
            playlistDates: Dictionary(allPlaylists.map { ($0.id, $0.updatedAt) }, uniquingKeysWith: { first, _ in first }),
            recentIDs: recentPlaybackSongIDs,
            removedLocalSegments: removedLocalSegments
        )
        let hasStaleRetainedRows = deviceLocalExcludedSongsByID.values.contains {
            $0.sourceID == sourceID && !incomingIDs.contains($0.id)
        }
        if removed.isEmpty, !hasStaleRetainedRows {
            let changed = incoming.filter { !matchesStoredSong($0) }
            if !changed.isEmpty {
                addSongs(changed, affectedSourceIDs: nil, notifyRemovals: false, pruneMissingSongs: false)
            }
            recovery.prunedMemberships = playlistSongIDs
            return recovery
        }
        addSongs(
            incoming,
            affectedSourceIDs: [sourceID],
            notifyRemovals: false,
            pruneMissingSongs: true
        )
        recovery.prunedMemberships = playlistSongIDs
        return recovery
    }

    private func adoptScannedIDsForRetainedSongs(_ incoming: [Song], sourceID: String) {
        let retainedHere = deviceLocalExcludedSongsByID.values.filter { $0.sourceID == sourceID }
        guard !retainedHere.isEmpty else { return }
        var scannedIDs: [String: String] = [:]
        for song in incoming where song.sourceID == sourceID {
            let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) ?? song.filePath
            scannedIDs[key] = scannedIDs[key] ?? song.id
        }
        var adopted = 0
        for retained in retainedHere {
            let key = SongLocalRemovalPolicy.segmentExclusionKey(for: retained) ?? retained.filePath
            guard let scannedID = scannedIDs[key], scannedID != retained.id,
                  deviceLocalExcludedSongsByID[scannedID] == nil else { continue }
            var updated = retained
            updated.id = scannedID
            deviceLocalExcludedSongsByID[retained.id] = nil
            deviceLocalExcludedSongsByID[scannedID] = updated
            deviceLocalRemovalMetadataByID[scannedID] = deviceLocalRemovalMetadataByID.removeValue(forKey: retained.id)
            adopted += 1
        }
        if adopted > 0 { try? persistDeviceLocalExclusions() }
    }

    func rollbackScanPruning(_ recovery: ScanPruningRecovery) {
        if deferringUntilReady({ [weak self] in self?.rollbackScanPruning(recovery) }) { return }
        if !recovery.removedLocalSegments.isEmpty {
            let existingSegmentIDs = presentSongIDsOutsideTheModel(recovery.removedLocalSegments.map(\.song.id)) ?? []
            for entry in recovery.removedLocalSegments {
                let song = entry.song
                guard !existingSegmentIDs.contains(song.id),
                      deviceLocalExcludedSongsByID[song.id] == nil,
                      !deletedSongIdentities.contains(identityKey(for: song)),
                      let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) else { continue }
                deviceLocalExcludedSongIdentities.insert(key)
                deviceLocalExcludedSongsByID[song.id] = song
                deviceLocalRemovalMetadataByID[song.id] = SongLocalRemovalMetadata(
                    reason: entry.reason, removedAt: entry.removedAt, detail: entry.detail
                )
            }
            try? persistDeviceLocalExclusions()
        }
        let removedIDs = Set(recovery.songs.map(\.id))
        let existingIDs = presentSongIDsOutsideTheModel(recovery.songs.map(\.id)) ?? []
        let restored = recovery.songs.filter { song in
            !existingIDs.contains(song.id)
                && deviceLocalExcludedSongsByID[song.id] == nil
                && !isBlockedFromLibrary(song)
        }
        if !restored.isEmpty {
            addSongs(restored, notifyRemovals: false, pruneMissingSongs: false)
        }
        let checkIDs = Array(Set(recovery.memberships.values.joined()).union(recovery.recentIDs))
        let presentAfter = presentSongIDsOutsideTheModel(checkIDs) ?? Set(restored.map(\.id))
        let playlistsByID = Dictionary(allPlaylists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (playlistID, original) in recovery.memberships {
            if let playlist = playlistsByID[playlistID] {
                guard !playlist.isDeleted,
                      playlist.updatedAt == recovery.playlistDates[playlistID] else { continue }
            }
            guard playlistSongIDs[playlistID] == recovery.prunedMemberships?[playlistID]
                ?? original.filter({ !removedIDs.contains($0) }) else { continue }
            playlistSongIDs[playlistID] = original.filter {
                presentAfter.contains($0) || playlistPendingEntries[$0] != nil
            }
        }
        playlistPendingEntries = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        if recentPlaybackSongIDs == recovery.recentIDs.filter({ !removedIDs.contains($0) }) {
            recentPlaybackSongIDs = recovery.recentIDs.filter { presentAfter.contains($0) }
        }
        playlistCollectionRevision &+= 1
        persistNow()
    }

    func finishScanPruning(_ recovery: ScanPruningRecovery) {
        if !recovery.songs.isEmpty {
            NotificationCenter.default.post(
                name: .primuseSongsRemoved,
                object: self,
                userInfo: [
                    "songs": recovery.songs,
                    "songIDs": Set(recovery.songs.map(\.id)),
                    "sourceIDs": [recovery.sourceID],
                ]
            )
        }
        NotificationCenter.default.post(
            name: .primuseSourceCatalogPruned,
            object: self,
            userInfo: ["sourceIDs": Set([recovery.sourceID])]
        )
    }
    #endif

    nonisolated static func serverReplacedArtwork(from existing: Song, to updated: Song) -> Bool {
        guard let previous = existing.coverArtFileName,
              let current = updated.coverArtFileName,
              previous != current,
              ServerSongCatalogMergePolicy.isServerArtworkReference(previous),
              ServerSongCatalogMergePolicy.isServerArtworkReference(current) else {
            return false
        }
        return !SubsonicSongIdentityCarryPolicy.isCanonicalCoverArtRekey(
            previousReference: previous,
            currentReference: current,
            canonicalID: { NavidromeCanonicalIDPolicy.canonicalID($0) }
        )
    }

    /// Compare fields consumed by song rows, Now Playing, and technical-info
    /// views without invoking Song's synthesized equality. The latter also
    /// walks the potentially large `lyricsText` payload for every track in a
    /// multi-thousand-song rescan.
    private nonisolated static func songPresentationChanged(from old: Song, to new: Song) -> Bool {
        old.title != new.title
            || old.albumID != new.albumID
            || old.artistID != new.artistID
            || old.albumTitle != new.albumTitle
            || old.artistName != new.artistName
            || old.albumArtistName != new.albumArtistName
            || old.sourceAlbumArtistNames != new.sourceAlbumArtistNames
            || old.trackNumber != new.trackNumber
            || old.discNumber != new.discNumber
            || old.duration != new.duration
            || old.fileFormat != new.fileFormat
            || old.audioCodec != new.audioCodec
            || old.filePath != new.filePath
            || old.serverFilePath != new.serverFilePath
            || old.sourceID != new.sourceID
            || old.fileSize != new.fileSize
            || old.bitRate != new.bitRate
            || old.sampleRate != new.sampleRate
            || old.bitDepth != new.bitDepth
            || old.effectiveBitDepth != new.effectiveBitDepth
            || old.genre != new.genre
            || old.year != new.year
            || old.dateAdded != new.dateAdded
            || old.serverDateAdded != new.serverDateAdded
            || old.serverAlbumDateAdded != new.serverAlbumDateAdded
            || old.serverCatalogAlbum != new.serverCatalogAlbum
            || old.isExternal != new.isExternal
            || old.lastModified != new.lastModified
            || old.coverArtFileName != new.coverArtFileName
            || old.artistArtworkFileName != new.artistArtworkFileName
            || old.lyricsFileName != new.lyricsFileName
            || old.mvPath != new.mvPath
            || old.replayGainTrackGain != new.replayGainTrackGain
            || old.replayGainTrackPeak != new.replayGainTrackPeak
            || old.replayGainAlbumGain != new.replayGainAlbumGain
            || old.replayGainAlbumPeak != new.replayGainAlbumPeak
            || old.contentMetadata != new.contentMetadata
            || old.cueSheetPath != new.cueSheetPath
            || old.cueStartTime != new.cueStartTime
            || old.cueEndTime != new.cueEndTime
            || old.revision != new.revision
    }

    @discardableResult
    func deleteSong(_ song: Song, sourceFileDeleted: Bool = false) -> Int {
        deleteSongs([song], sourceFileDeleted: sourceFileDeleted)[song.sourceID] ?? 0
    }

    @discardableResult
    func deleteSongs(
        _ songsToDelete: [Song],
        sourceFileDeleted: Bool = false
    ) -> [String: Int] {
        guard !songsToDelete.isEmpty else { return [:] }
        if let lookup = smallStateWritesWithoutTheModel,
           let counts = deleteSongsWithoutTheModel(songsToDelete, sourceFileDeleted: sourceFileDeleted, lookup: lookup) {
            return counts
        }
        if deferringUntilReady({ [weak self] in
            _ = self?.deleteSongs(songsToDelete, sourceFileDeleted: sourceFileDeleted)
        }) { return [:] }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            if let lookup = lookupOutsideTheModel,
               let counts = deleteSongsWithoutTheModel(songsToDelete, sourceFileDeleted: sourceFileDeleted, lookup: lookup) {
                return counts
            }
        }
        return [:]
    }

    private func recordTombstoneEvidence(for deletedSongs: [Song], sourceFileDeleted: Bool) {
        let now = Date()
        for song in deletedSongs {
            deletedSongIdentityDetails[identityKey(for: song)] = LibrarySongTombstoneDetail(
                deletedAt: now,
                sourceFileDeleted: sourceFileDeleted,
                fileSize: song.fileSize > 0 ? song.fileSize : nil,
                lastModified: song.lastModified,
                revision: song.revision,
                // 重新删除同一路径时证据整条换新, 旧的撤销记录不再有意义 ——
                // `deletedAt` 已经推到现在, 墓碑自然重新生效。
                revivedAt: nil
            )
        }
    }

    /// 删库记录的那一刻源文件还在磁盘上, 说明用户选的是「从资料库移除, 源文件
    /// 保留」(批量删除的 `.libraryOnly`) —— 弹窗明确承诺过"重新扫描时不会再被
    /// 加回"。这类身份同时记进设备本地排除账本, 于是扫描期的墓碑复活会跳过
    /// 它们: 它们的文件本来就一直在, "文件在磁盘上"不构成"用户又把它放回来了"。
    ///
    /// 删源文件、单首删除、重复项清理都是先确认文件删掉了才来删库记录, 所以
    /// 这三条路上探针一律答 false, 什么也不会记。不装探针(tvOS / 测试)时同样
    /// 什么都不记, 行为与历史版本一致。
    ///
    /// 只记身份、不记保留曲目记录: 恢复界面读的是保留目录, 这里不往里放东西,
    /// 所以界面和快照导出都与今天完全一样。
    private func recordExclusionsForRetainedSourceFiles(_ deletedSongs: [Song]) {
        guard let probe = deviceLocalFilePresenceProbe else { return }
        let retainedSongIDs = probe(deletedSongs)
        guard !retainedSongIDs.isEmpty else { return }
        var changed = false
        for song in deletedSongs where retainedSongIDs.contains(song.id) {
            // 两种键形态都写, 与 `removeSongsFromThisDevice` 一致: 账号解析器
            // 要到启动装载之后才装上。
            if deviceLocalExcludedSongIdentities.insert(identityKey(for: song)).inserted {
                changed = true
            }
            if deviceLocalExcludedSongIdentities.insert("\(song.sourceID):\(song.filePath)").inserted {
                changed = true
            }
        }
        guard changed else { return }
        do { try persistDeviceLocalExclusions() }
        catch { plog("Retained-file exclusion update failed: \(error.localizedDescription)") }
    }

    @discardableResult
    func removeSongsFromThisDevice(
        _ songsToRemove: [Song],
        reason: SongLocalRemovalReason = .userKeptRemoteFile,
        detailsBySongID: [String: String] = [:]
    ) throws -> [String: Int] {
        guard !songsToRemove.isEmpty else { return [:] }
        let idsToRemove = Set(songsToRemove.map(\.id))
        let affectedSourceIDs = Set(songsToRemove.map(\.sourceID))
        var remainingBySource: [String: Int]?
        let resolvedLookup: LibraryCatalogSongLookup? = smallStateWritesWithoutTheModel ?? {
            _ = catalogHost?.flushAuthoritativeWritesSync()
            return lookupOutsideTheModel
        }()
        if let resolvedLookup {
            remainingBySource = remainingSongCountsOutsideTheModel(
                in: affectedSourceIDs, afterRemoving: idsToRemove, lookup: resolvedLookup
            )
        }
        if remainingBySource == nil, deferringUntilReady({ [weak self] in
            _ = try? self?.removeSongsFromThisDevice(
                songsToRemove, reason: reason, detailsBySongID: detailsBySongID
            )
        }) { return [:] }

        let previousIdentities = deviceLocalExcludedSongIdentities
        let previousRetained = deviceLocalExcludedSongsByID
        let previousMetadata = deviceLocalRemovalMetadataByID
        let removedAt = Date()
        for song in songsToRemove {
            if let segmentKey = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                deviceLocalExcludedSongIdentities.insert(segmentKey)
            } else {
                deviceLocalExcludedSongIdentities.insert(identityKey(for: song))
                deviceLocalExcludedSongIdentities.insert("\(song.sourceID):\(song.filePath)")
            }
            deviceLocalExcludedSongsByID[song.id] = song
            deviceLocalRemovalMetadataByID[song.id] = SongLocalRemovalMetadata(
                reason: reason,
                removedAt: removedAt,
                detail: detailsBySongID[song.id]
            )
        }
        do {
            try persistDeviceLocalExclusions()
        } catch {
            deviceLocalExcludedSongIdentities = previousIdentities
            deviceLocalExcludedSongsByID = previousRetained
            deviceLocalRemovalMetadataByID = previousMetadata
            throw error
        }

        enqueueSearchIndexDeletionsOnly(idsToRemove)
        invalidateSearchCaches()
        persistSongChanges(
            deletingIDs: idsToRemove, needsPromptCompatibilitySnapshot: true, withoutTheModel: true
        )
        postSongsRemoved(songsToRemove, sourceIDs: affectedSourceIDs, songIDs: idsToRemove)
        return remainingBySource ?? [:]
    }

    typealias DeviceLocalExclusionLedger = SongLocalRemovalLedger

    private func loadDeviceLocalExclusions(sourcePrefixes: [String: String]) {
        guard let data = try? Data(contentsOf: deviceLocalExclusionURL) else { return }
        guard let ledger = try? JSONDecoder().decode(DeviceLocalExclusionLedger.self, from: data) else {
            plog("Device-local song exclusions unreadable; keeping the file untouched")
            return
        }
        let resolved = ledger.resolved()
        deviceLocalExcludedSongIdentities = ledger.resolvedIdentities(
            retainedSongs: resolved.songs, sourcePrefixes: sourcePrefixes
        )
        deviceLocalExcludedSongsByID = resolved.songs
        deviceLocalRemovalMetadataByID = resolved.metadata
    }

    func persistDeviceLocalExclusions() throws {
        // S1: 发布前不写设备本地排除账本。(歌曲模型放掉之后照常写: 账本有自己的文件, 不靠数组。)
        guard smallStateIsWritable else {
            deferredDeviceLocalExclusionWriteRequested = true
            return
        }
        let retained = deviceLocalExcludedSongsByID.values.sorted { $0.id < $1.id }
        let ledger = DeviceLocalExclusionLedger(
            identities: deviceLocalExcludedSongIdentities.sorted(),
            entries: retained.map { song in
                let metadata = deviceLocalRemovalMetadataByID[song.id]
                return SongLocalRemovalEntry(
                    song: song,
                    reason: metadata?.reason ?? Self.legacyLocalRemovalReason,
                    removedAt: metadata?.removedAt ?? Date(timeIntervalSince1970: 0),
                    detail: metadata?.detail
                )
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(ledger).write(to: deviceLocalExclusionURL, options: .atomic)
    }

    // MARK: - Device-local removals

    /// Rows this device dropped while the source copy stayed in place.
    ///
    /// Reading `deviceLocalExcludedSongIdentities` first is deliberate: it is
    /// the observed property, and it changes on every removal and restore, so
    /// a view built from this list is invalidated even though the retained
    /// catalogue itself is observation-ignored.
    func locallyRemovedEntries(forSourceID sourceID: String? = nil) -> [SongLocalRemovalEntry] {
        guard !deviceLocalExcludedSongIdentities.isEmpty else { return [] }
        let entries = deviceLocalExcludedSongsByID.values.compactMap { song -> SongLocalRemovalEntry? in
            if let sourceID, song.sourceID != sourceID { return nil }
            let metadata = deviceLocalRemovalMetadataByID[song.id]
            return SongLocalRemovalEntry(
                song: song,
                reason: metadata?.reason ?? Self.legacyLocalRemovalReason,
                removedAt: metadata?.removedAt ?? Date(timeIntervalSince1970: 0),
                detail: metadata?.detail
            )
        }
        return SongLocalRemovalPolicy.sorted(entries)
    }

    /// Cheap enough to call from a source row: the entry point only has to
    /// appear when the source actually has something to recover.
    func locallyRemovedCount(forSourceID sourceID: String) -> Int {
        guard !deviceLocalExcludedSongIdentities.isEmpty else { return 0 }
        return deviceLocalExcludedSongsByID.values.reduce(into: 0) { count, song in
            if song.sourceID == sourceID { count += 1 }
        }
    }

    /// Song ids of the retained rows for one source. A scan needs these to
    /// hold the retained catalogue to the same deletion-confirmation rule as
    /// the live library: a row the user can still recover must not lose its
    /// record because one flaky snapshot failed to list it.
    func locallyRemovedSongIDs(forSourceID sourceID: String) -> Set<String> {
        guard !deviceLocalExcludedSongIdentities.isEmpty else { return [] }
        return Set(
            deviceLocalExcludedSongsByID.values
                .lazy
                .filter { $0.sourceID == sourceID }
                .map(\.id)
        )
    }

    var locallyRemovedSourceIDs: Set<String> {
        guard !deviceLocalExcludedSongIdentities.isEmpty else { return [] }
        return Set(deviceLocalExcludedSongsByID.values.map(\.sourceID))
    }

    /// Undo `removeSongsFromThisDevice`. The retained record goes straight back
    /// into the library, so recovery does not have to wait for a scan — and a
    /// source that can no longer be reached can still be recovered from.

    @discardableResult
    func restoreSongsRemovedFromThisDevice(_ songIDs: [String]) throws -> [String: Int] {
        guard !songIDs.isEmpty else { return [:] }
        if smallStateWritesWithoutTheModel == nil, deferringUntilReady({ [weak self] in
            try? _ = self?.restoreSongsRemovedFromThisDevice(songIDs)
        }) { return [:] }
        let restored = songIDs.compactMap { deviceLocalExcludedSongsByID[$0] }
        guard !restored.isEmpty else { return [:] }

        let previousIdentities = deviceLocalExcludedSongIdentities
        let previousRetained = deviceLocalExcludedSongsByID
        let previousMetadata = deviceLocalRemovalMetadataByID
        for song in restored {
            if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                deviceLocalExcludedSongIdentities.remove(key)
            } else {
                deviceLocalExcludedSongIdentities.remove(identityKey(for: song))
                deviceLocalExcludedSongIdentities.remove("\(song.sourceID):\(song.filePath)")
            }
            deviceLocalExcludedSongsByID[song.id] = nil
            deviceLocalRemovalMetadataByID[song.id] = nil
        }
        do {
            try persistDeviceLocalExclusions()
        } catch {
            deviceLocalExcludedSongIdentities = previousIdentities
            deviceLocalExcludedSongsByID = previousRetained
            deviceLocalRemovalMetadataByID = previousMetadata
            throw error
        }

        artworkSongIDResolutions.removeAll(keepingCapacity: true)
        let affectedSourceIDs = Set(restored.map(\.sourceID))
        addSongs(
            restored,
            affectedSourceIDs: affectedSourceIDs,
            notifyRemovals: false,
            pruneMissingSongs: false
        )
        markPortableSnapshotDirty()
        var remainingCounts = Dictionary(uniqueKeysWithValues: affectedSourceIDs.map { ($0, 0) })
        if let host = catalogHost {
            host.flushAuthoritativeWritesSync()
            if let counts = try? host.mirror.caughtUpCatalog?.songCountsBySource(.everything) {
                for id in affectedSourceIDs { remainingCounts[id] = counts[id] ?? 0 }
                return remainingCounts
            }
        }
        for sourceID in affectedSourceIDs {
            remainingCounts[sourceID] = exactSongCount(forSourceID: sourceID)
        }
        return remainingCounts
    }

    func retainedSongForExclusion(of song: Song) -> Song? {
        if let retained = deviceLocalExcludedSongsByID[song.id],
           retained.sourceID == song.sourceID, retained.filePath == song.filePath {
            return retained
        }
        let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) ?? song.filePath
        return deviceLocalExcludedSongsByID.values.first {
            $0.sourceID == song.sourceID && (SongLocalRemovalPolicy.segmentExclusionKey(for: $0) ?? $0.filePath) == key
        }
    }

    /// 同一路径上换了文件, 撤掉这几首的本机排除(两种键形态和保留行一起), 落盘一次。
    func releaseDeviceLocalExclusions(_ released: [(scanned: Song, retained: Song?)]) {
        for (scanned, retained) in released {
            if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: scanned),
               deviceLocalExcludedSongIdentities.contains(key) {
                // The track owns only this key. A separate file-wide exclusion
                // may belong to another retained row at the same path.
                deviceLocalExcludedSongIdentities.remove(key)
            } else {
                deviceLocalExcludedSongIdentities.remove(identityKey(for: scanned))
                deviceLocalExcludedSongIdentities.remove("\(scanned.sourceID):\(scanned.filePath)")
            }
            if let retained {
                deviceLocalExcludedSongsByID[retained.id] = nil
                deviceLocalRemovalMetadataByID[retained.id] = nil
            }
        }
        artworkSongIDResolutions.removeAll(keepingCapacity: true)
        plog("Device-local removal released for \(released.count) replaced file(s)")
        do { try persistDeviceLocalExclusions() }
        catch { plog("Device-local exclusion release failed: \(error.localizedDescription)") }
    }

    func discardRetainedSongs(where shouldRemove: (Song) -> Bool) {
        let removed = deviceLocalExcludedSongsByID.values.filter(shouldRemove)
        guard !removed.isEmpty else { return }
        for song in removed {
            if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                deviceLocalExcludedSongIdentities.remove(key)
            }
            deviceLocalExcludedSongsByID[song.id] = nil
            deviceLocalRemovalMetadataByID[song.id] = nil
        }
        // 覆盖解析的 2b / 3b 层读的就是这份保留目录。
        artworkSongIDResolutions.removeAll(keepingCapacity: true)
        // A genuine source deletion or authoritative rescan must not export
        // stale records retained only for a previous local exclusion.
        do { try persistDeviceLocalExclusions() }
        catch { plog("Device-local retained catalogue update failed: \(error.localizedDescription)") }
        markPortableSnapshotDirty()
    }

    /// Reverse a previous `deleteSong` so the next scan can re-add the
    /// path. Caller passes the same Song object that was deleted (or
    /// any Song with the same source/path).
    func restoreDeletedSong(_ song: Song) {
        // S2: 墓碑集合在发布时整体拷回, 排队后重放才能真正撤销删除。
        if deferringSmallStateMutation({ [weak self] in self?.restoreDeletedSong(song) }) { return }
        revokeDeletedSongIdentities([identityKey(for: song)])
    }

    /// 撤销一批全局删除墓碑。单首恢复、本机源的"文件又回到磁盘上"复活、远端源
    /// 的"同一路径换了文件"复活走同一条语义, 免得几处各写一套"什么时候能重新
    /// 入库"。落盘只发一次。
    ///
    /// 光把键从集合里拿掉撑不过一次跨设备同步 —— 另一台设备尚未同步的旧快照
    /// 会在并集里把它原样带回来。所以撤销要在证据表上打 `revivedAt`, 合并时
    /// 按键做 last-writer-wins 才减得掉(见 `LibrarySongTombstoneLedgerMergePolicy`)。
    func revokeDeletedSongIdentities(_ keys: Set<String>) {
        let revoked = keys.intersection(deletedSongIdentities)
        guard !revoked.isEmpty else { return }
        deletedSongIdentities.subtract(revoked)
        let now = Date()
        for key in revoked {
            if var detail = deletedSongIdentityDetails[key] {
                detail.revivedAt = now
                deletedSongIdentityDetails[key] = detail
            } else {
                // 无证据的旧墓碑(本机源那条规则不需要证据也能放行)也要留下
                // 撤销标记, 否则别的设备的旧快照会把它并回来。删除时刻不可考,
                // 用与设备本地账本同一个纪元哨兵 —— 只要日后真的重新删除,
                // `deletedAt` 会被推到那一刻, 墓碑自然重新生效。
                //
                // 不用 `.distantPast`: 它编码成 `0001-01-01T00:00:00Z`, 而整份
                // 快照共用一个 `.iso8601` 解码器, 万一哪个平台的格式化器不认这
                // 个年份, 坏的就不只是这一条记录, 是整个 library-cache.json。
                deletedSongIdentityDetails[key] = LibrarySongTombstoneDetail(
                    deletedAt: Date(timeIntervalSince1970: 0),
                    sourceFileDeleted: true,
                    revivedAt: now
                )
            }
        }
        persistSnapshot()
    }

    func postSongsRemoved(
        _ songs: [Song],
        sourceIDs: Set<String>? = nil,
        songIDs: Set<String>? = nil
    ) {
        guard songs.isEmpty == false else { return }
        var userInfo: [String: Any] = [
            "songs": songs,
            "songIDs": songIDs ?? Set(songs.map(\.id)),
        ]
        if let sourceIDs, !sourceIDs.isEmpty {
            userInfo["sourceIDs"] = Array(sourceIDs)
        }
        NotificationCenter.default.post(
            name: .primuseSongsRemoved,
            object: self,
            userInfo: userInfo
        )
    }

    /// Remove all songs for a given source
    func removeSongsForSource(_ sourceID: String) async {
        await removeSongsForSources([sourceID])
    }

    @discardableResult
    func removeSongsForSources(_ sourceIDs: Set<String>) async -> Set<String> {
        guard !sourceIDs.isEmpty else { return [] }
        return await removeSongsForSourcesWithoutTheModel(sourceIDs) ?? []
    }

    func songs(ids: [String]) -> [Song] {
        guard !ids.isEmpty, let lookup = lookupOutsideTheModel,
              let resolved = storedSongsOutsideTheModel(ids, lookup: lookup, observed: true) else { return [] }
        return resolved.compactMap { $0 }
    }

    func containsSong(id: String) -> Bool {
        storedSong(id: id) != nil
    }

    func song(id: String) -> Song? {
        _ = visibleSongCollectionRevision
        if let lookup = lookupOutsideTheModel {
            if case .some(let visible) = visibleSongOutsideTheModel(id, lookup: lookup, observed: true),
               let visible { return visible }
            if case .some(let stored) = storedSongOutsideTheModel(id, lookup: lookup, observed: true) {
                return stored
            }
        }
        return nil
    }

    func storedSong(id: String) -> Song? {
        if let lookup = lookupOutsideTheModel,
           case .some(let stored) = storedSongOutsideTheModel(id, lookup: lookup, observed: true) {
            return stored
        }
        return nil
    }

    func matchesStoredSong(_ song: Song) -> Bool {
        if let lookup = lookupOutsideTheModel,
           case .some(let current) = storedSongOutsideTheModel(song.id, lookup: lookup, observed: false) {
            guard let current else { return false }
            var prepared = song
            if Self.sharesGroupingInputs(current, prepared) {
                prepared.albumID = current.albumID
                prepared.artistID = current.artistID
            } else {
                Self.fillDerivedIDs(&prepared, configuration: artistNameConfiguration)
            }
            applyAutomaticArtistArtwork(to: &prepared)
            return ScanExistingSongsCatalogShadow.sameAtStorePrecision(current, prepared)
        }
        return false
    }

    func visibleSong(id: String) -> Song? {
        _ = visibleSongCollectionRevision
        if let lookup = lookupOutsideTheModel,
           case .some(let song) = visibleSongOutsideTheModel(id, lookup: lookup, observed: true) {
            return song
        }
        return nil
    }

    func unobservedVisibleSong(id: String) -> Song? {
        if let lookup = lookupOutsideTheModel,
           case .some(let song) = visibleSongOutsideTheModel(id, lookup: lookup, observed: false) {
            return song
        }
        return nil
    }

    func containsVisibleSong(id: String) -> Bool {
        _ = visibleSongCollectionRevision
        return unobservedVisibleSong(id: id) != nil
    }

    func visibleArtist(id: String) -> Artist? {
        _ = visibleSongCollectionRevision
        return visibleArtistOutsideTheModel(id, onlyWhileUnloaded: false) ?? nil
    }

    func visibleAlbumArtist(id: String) -> Artist? {
        _ = visibleSongCollectionRevision
        return visibleAlbumArtistOutsideTheModel(id, onlyWhileUnloaded: false) ?? nil
    }

    func visibleAlbum(id: String) -> Album? {
        _ = visibleAlbumsRevision
        return visibleAlbumOutsideTheModel(id, onlyWhileUnloaded: false) ?? nil
    }

    func visibleAlbum(titled title: String, artistName: String) -> Album? {
        _ = visibleAlbumsRevision
        return albumNamedOutsideTheModel(title: title, artistName: artistName, onlyWhileUnloaded: false) ?? nil
    }

    func visibleArtist(named name: String) -> Artist? {
        _ = visibleSongCollectionRevision
        return artistNamedOutsideTheModel(name, onlyWhileUnloaded: false) ?? nil
    }

    private nonisolated static func album(_ album: Album, matchesTitle title: String, artistName: String) -> Bool {
        let titleMatches = album.title.trimmingCharacters(in: .whitespacesAndNewlines)
            .localizedCaseInsensitiveCompare(title) == .orderedSame
        let albumArtist = album.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artistMatches = artistName.isEmpty || albumArtist.isEmpty
            || albumArtist.localizedCaseInsensitiveCompare(artistName) == .orderedSame
        return titleMatches && artistMatches
    }

    private nonisolated static func artist(_ artist: Artist, matchesName name: String) -> Bool {
        artist.name.localizedCaseInsensitiveCompare(name) == .orderedSame
    }

    func searchSongSnapshot(musicOnly: Bool = true, startupSourceIDs: Set<String>? = nil) -> LibrarySearchSongSnapshot {
        let sourceTypes = searchSources?.typesByID ?? [:]
        if let startupSourceIDs, musicOnly {
            return LibrarySearchSongSnapshot(sourceTypes: sourceTypes, startupLookup: { [weak self] ids in
                guard let self else { return [:] }
                return await self.prepareStartupMusicMatches(ids: ids, sourceIDs: startupSourceIDs)
            })
        }
        let catalog = catalogHost?.mirror.caughtUpCatalog
        let disabled = disabledSourceIDs
        let nonMusic = musicOnly ? nonMusicSongIDs : []
        let collectionOnly = musicOnly ? visibleContentClassification.collectionOnlySongIDs : []
        let exclusions = deviceLocalExcludedSongIdentities
        var prefixes: [String: String] = [:]
        if !exclusions.isEmpty {
            for song in deviceLocalExcludedSongsByID.values where prefixes[song.sourceID] == nil {
                prefixes[song.sourceID] = sourceIdentityResolver?(song.sourceID)
            }
        }
        let resolvedPrefixes = prefixes
        return LibrarySearchSongSnapshot([], sourceTypes: sourceTypes) { id in
            guard !nonMusic.contains(id), !collectionOnly.contains(id),
                  let song = try? catalog?.song(id: id),
                  !disabled.contains(song.sourceID) else { return nil }
            if !exclusions.isEmpty {
                let verdict = LibrarySongAdmissionPolicy.verdict(
                    for: song, prefix: resolvedPrefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
                )
                if verdict == .blockedByDeviceExclusion { return nil }
            }
            return song
        }
    }

    func prepareStartupMusicMatches(ids: Set<String>, sourceIDs: Set<String>) async -> [String: Song] {
        guard !ids.isEmpty, !sourceIDs.isEmpty, !Task.isCancelled else { return [:] }
        let savedRows = await prepareStartupSavedQueue(ids: Array(ids))
        guard !Task.isCancelled else { return [:] }
        let rows: [String: Song]
        if isReady {
            rows = ids.reduce(into: [:]) { $0[$1] = visibleSong(id: $1) }
        } else {
            rows = savedRows ?? [:]
        }
        let enabled = sourceIDs.subtracting(disabledPlaybackSourceIDs)
        let classification = SpokenWordStore.shared.classificationSnapshot
        return rows.filter { id, song in
            song.isPlayable && enabled.contains(song.sourceID) && !classification.collectionOnlySongIDs.contains(id)
                && classification.kind(songID: id, sourceID: song.sourceID, filePath: song.filePath,
                                       genre: song.genre, serverLibraryID: song.serverLibraryID) == .music
        }
    }

    func refreshSourceIDsWithPlayableSongs() {
        guard let catalog = catalogHost?.mirror.readableCatalog,
              var counts = try? catalog.songCountsBySource(
                  LibrarySongScope(includesDisabledSources: false, playableOnly: true)
              ) else {
            if !sourceIDsWithPlayableSongs.isEmpty { sourceIDsWithPlayableSongs = [] }
            return
        }
        if let lookup = authoritativeCatalogLookup ?? lookupOutsideTheModel {
            let pending = lookup.pendingWrites.pendingLookups()
            if !pending.isEmpty {
                let disabled = disabledSourceIDs
                for state in pending.values {
                    if case .present(let song) = state,
                       song.isPlayable,
                       !disabled.contains(song.sourceID),
                       admittedOutsideTheModel(song) != nil {
                        counts[song.sourceID, default: 0] = max(1, counts[song.sourceID, default: 0])
                    }
                }
                if let totalBySource = try? lookup.songCountsBySource() {
                    for (sourceID, total) in totalBySource where total <= 0 {
                        counts.removeValue(forKey: sourceID)
                    }
                }
            }
        }
        let next = Set(counts.compactMap { $0.value > 0 ? $0.key : nil })
        if next != sourceIDsWithPlayableSongs {
            sourceIDsWithPlayableSongs = next
        }
    }

    func sourceSongListState(for sourceID: String) -> LibrarySourceSongListState {
        if let existing = sourceSongListStates[sourceID] { return existing }
        let state = LibrarySourceSongListState { [weak self] in
            self?.sourceVisibleSongs(sourceID) ?? []
        }
        sourceSongListStates[sourceID] = state
        return state
    }

    func visibleSongCount(forSourceID sourceID: String) -> Int {
        _ = visibleSongCollectionRevision
        guard !disabledSourceIDs.contains(sourceID) else { return 0 }
        return songCountsBySourceID()[sourceID, default: 0]
    }

    func exactSongCount(forSourceID sourceID: String) -> Int {
        if let count = songCountsBySourceID()[sourceID] { return count }
        return songCountBySourceID[sourceID, default: 0]
    }

    func songCountsBySourceID() -> [String: Int] {
        if let lookup = lookupOutsideTheModel,
           let counts = try? lookup.songCountsBySource() {
            return counts
        }
        if let catalog = catalogHost?.mirror.readableCatalog,
           let base = try? catalog.songCountsBySource(.everything) {
            return base
        }
        return songCountBySourceID
    }

    func searchResults(query: String, limit: Int = 120) -> [LibrarySearchResult] {
        LibrarySearchWorker.compute(
            query: query,
            songs: catalogScopedSongs(.visible),
            albums: [],
            cache: LibrarySearchCache(),
            sourceTypes: searchSources?.typesByID ?? [:],
            includeLyrics: false,
            songLimit: limit,
            albumLimit: 0
        ).songResults
    }

    func search(query: String) -> [Song] {
        searchResults(query: query).map(\.song)
    }

    func searchAlbums(query: String, limit: Int = 10) -> [Album] {
        LibrarySearchWorker.compute(
            query: query,
            songs: [],
            albums: catalogAlbums(),
            cache: LibrarySearchCache(),
            includeLyrics: false,
            songLimit: 0,
            albumLimit: limit
        ).albumResults
    }

    func libraryReview(for subject: LibraryReviewSubject) -> LibraryReview? {
        _ = libraryReviewRevision
        let review = storedLibraryReview(for: subject)
        return review?.isDeleted == false ? review : nil
    }

    func storedLibraryReview(for subject: LibraryReviewSubject) -> LibraryReview? {
        let exact = libraryReviewsBySubject[subject.storageKey]
        guard subject.kind == .song,
              let target = (songForSynchronization(id: subject.entityID).map { serverRatingTargetProvider?($0) }
                  ?? (serverRatingTargetProvider == nil ? nil : exact?.serverRatingTarget)) else { return exact }
        let candidates = libraryReviewsBySubject.values.filter {
            $0.serverRatingTarget == target || ($0.subject == subject && $0.serverRatingTarget == nil)
        }
        var resolved = candidates.reduce(nil as LibraryReview?) { result, next in
            result.map { LibraryReviewReconciliationPolicy.winner(local: $0, remote: next) } ?? next
        }
        // 账号或线路变化只使服务端评分失效，个人评论仍属于这首歌。
        // 保留评论的独立时钟，避免下一次读回评分时把它覆盖为空。
        if let exact, let previousTarget = exact.serverRatingTarget, previousTarget != target {
            let commentOnly = LibraryReview(
                subject: subject, rating: nil, comment: exact.comment,
                updatedAt: Date(timeIntervalSince1970: exact.commentVersion),
                deletedAt: exact.comment.isEmpty ? Date(timeIntervalSince1970: exact.commentVersion) : nil,
                ratingModifiedAt: 0, commentModifiedAt: exact.commentVersion
            )
            resolved = resolved.map {
                LibraryReviewReconciliationPolicy.winner(local: $0, remote: commentOnly)
            } ?? commentOnly
        }
        return resolved
    }

    func review(forServerRatingTarget target: ServerSongRatingTarget) -> LibraryReview? {
        libraryReviewsBySubject.values.filter { $0.serverRatingTarget == target }
            .reduce(nil as LibraryReview?) { result, next in
                result.map { LibraryReviewReconciliationPolicy.winner(local: $0, remote: next) } ?? next
            }
    }

    func bindServerRating(_ target: ServerSongRatingTarget, to subject: LibraryReviewSubject) -> LibraryReview? {
        guard var review = libraryReviewsBySubject[subject.storageKey],
              review.serverRatingTarget == nil, review.rating != nil, !review.isDeleted else { return nil }
        review.serverRatingTarget = target
        libraryReviewsBySubject[subject.storageKey] = review
        libraryReviewRevision &+= 1
        persistSnapshot(after: 0.2)
        notifyLibraryReviewsChanged([subject.storageKey])
        return review
    }

    /// 音乐源只换了线路（加外网地址、换 QuickConnect / FN Connect ID…）时，把绑在
    /// 旧线路账号指纹上的评分改绑到新值。账号指纹的算法含线路，不改绑的话这些评分
    /// 在界面上查不到（`storedLibraryReview` 只认当前算出来的目标）。
    func rebindServerRatingTargets(
        sourceID: String,
        fromAccountFingerprint previous: String,
        toAccountFingerprint current: String
    ) {
        guard previous != current else { return }
        // S2: 发布前的改动会被存储里的值整体覆盖，排队到发布后再做。
        if deferringSmallStateMutation({ [weak self] in
            self?.rebindServerRatingTargets(
                sourceID: sourceID,
                fromAccountFingerprint: previous,
                toAccountFingerprint: current
            )
        }) { return }
        var reboundKeys: [String] = []
        for (key, review) in libraryReviewsBySubject {
            guard let target = review.serverRatingTarget,
                  target.sourceID == sourceID,
                  target.accountFingerprint == previous else { continue }
            var rebound = review
            rebound.serverRatingTarget = ServerSongRatingTarget(
                sourceID: target.sourceID,
                itemID: target.itemID,
                accountFingerprint: current,
                itemKind: target.itemKind
            )
            libraryReviewsBySubject[key] = rebound
            reboundKeys.append(key)
        }
        guard !reboundKeys.isEmpty else { return }
        libraryReviewRevision &+= 1
        persistSnapshot(after: 0.2)
        notifyLibraryReviewsChanged(reboundKeys)
    }

    /// 按服务端条目建一次现有评分的表,不再每条都把全部评分过滤一遍(评分上千条时
    /// 回前台就是几百万次比较,#182)。写进一条后表作废,下一条按写过的状态重建。
    func restoreLocallyAuthoredServerRatings(_ reviews: [LibraryReview]) {
        var reviewsByTarget: [ServerSongRatingTarget: LibraryReview]?
        var restoredKeys: [String] = []
        for review in reviews {
            guard let target = review.serverRatingTarget else { continue }
            let byTarget = reviewsByTarget ?? reviewsByServerRatingTarget()
            reviewsByTarget = byTarget
            let current = byTarget[target] ?? libraryReviewsBySubject[review.subject.storageKey]
            guard current.map({ $0.ratingVersion < review.ratingVersion }) ?? true else { continue }
            let restored = current.map {
                LibraryReviewReconciliationPolicy.winner(local: review, remote: $0)
            } ?? review
            libraryReviewsBySubject[restored.subject.storageKey] = restored
            reviewsByTarget = nil
            restoredKeys.append(restored.subject.storageKey)
        }
        guard !restoredKeys.isEmpty else { return }
        libraryReviewRevision &+= 1
        persistSnapshot(after: 0.2)
        notifyLibraryReviewsChanged(restoredKeys)
    }

    /// 与逐个调用 `review(forServerRatingTarget:)` 的结果相同:同一条目的评分按同样的顺序取胜者。
    private func reviewsByServerRatingTarget() -> [ServerSongRatingTarget: LibraryReview] {
        var result: [ServerSongRatingTarget: LibraryReview] = [:]
        for review in libraryReviewsBySubject.values {
            guard let target = review.serverRatingTarget else { continue }
            result[target] = result[target].map {
                LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
            } ?? review
        }
        return result
    }

    /// 把扫描读到、别的客户端改过的服务端评分写回本机。和用户在本机改评分不同:不经
    /// `ratingStateMutationHandler`,不会被当成本机改动再上传回去。时钟取当下,别的设备上
    /// 更早的改动合并时让位给它;评论不动。
    @discardableResult
    func applyServerObservedRating(
        _ rating: Int?,
        to subject: LibraryReviewSubject,
        target: ServerSongRatingTarget,
        observedAt: Date = Date()
    ) -> LibraryReview? {
        guard readiness == .ready || appliesSmallStateWithoutTheModel else { return nil } // S7c: 模型放掉之后小状态落得了盘时照写
        let rating = LibraryReviewPreferences.normalizedRating(rating)
        let existing = storedLibraryReview(for: subject)
        let current = existing?.isDeleted == false ? existing?.rating : nil
        guard current != rating else { return existing }
        let comment = existing?.isDeleted == false ? existing?.comment ?? "" : ""
        let version = max(
            observedAt.timeIntervalSince1970,
            max(existing?.ratingVersion ?? -.infinity, existing?.commentVersion ?? -.infinity).nextUp
        )
        let shouldDelete = rating == nil && comment.isEmpty
        var review = LibraryReview(
            subject: subject,
            rating: rating,
            comment: comment,
            updatedAt: Date(timeIntervalSince1970: version),
            deletedAt: shouldDelete ? Date(timeIntervalSince1970: version) : nil
        )
        review.ratingModifiedAt = version
        review.commentModifiedAt = existing?.commentVersion ?? 0
        review.serverRatingTarget = target
        review.ratingFromServer = rating == nil ? nil : true
        libraryReviewsBySubject[subject.storageKey] = review
        libraryReviewRevision &+= 1
        persistSnapshot(after: 0.2)
        notifyLibraryReviewsChanged([subject.storageKey])
        return review
    }

    func presentServerRatingError() {
        serverRatingErrorMessage = String(localized: "server_rating_sync_failed_message")
    }

    func dismissServerRatingError() {
        serverRatingErrorMessage = nil
    }

    func updateLibraryReview(
        for subject: LibraryReviewSubject,
        rating: Int?,
        comment: String,
        updatedAt: Date = Date()
    ) {
        // S2: 评分评论在发布时被存储里的值整体覆盖, 必须排队重放。
        if deferringSmallStateMutation({ [weak self] in
            self?.updateLibraryReview(
                for: subject,
                rating: rating,
                comment: comment,
                updatedAt: updatedAt
            )
        }) { return }
        let rating = LibraryReviewPreferences.normalizedRating(rating)
        let comment = LibraryReviewPreferences.normalizedComment(comment)
        let existing = storedLibraryReview(for: subject)

        guard existing?.rating != rating || existing?.comment != comment else { return }

        let shouldDelete = rating == nil && comment.isEmpty
        if shouldDelete, existing == nil { return }

        let changedRating = existing?.rating != rating
        let version = max(
            updatedAt.timeIntervalSince1970,
            max(existing?.ratingVersion ?? -.infinity, existing?.commentVersion ?? -.infinity).nextUp
        )
        var review = LibraryReview(
            subject: subject,
            rating: shouldDelete ? nil : rating,
            comment: shouldDelete ? "" : comment,
            updatedAt: Date(timeIntervalSince1970: version),
            deletedAt: shouldDelete ? Date(timeIntervalSince1970: version) : nil
        )
        review.ratingModifiedAt = changedRating ? version : (existing?.ratingVersion ?? 0)
        review.commentModifiedAt = (existing?.comment ?? "") != comment
            ? version : (existing?.commentVersion ?? 0)
        if changedRating, subject.kind == .song,
           let song = songForSynchronization(id: subject.entityID) {
            review.serverRatingTarget = serverRatingTargetProvider == nil
                ? existing?.serverRatingTarget : serverRatingTargetProvider?(song)
        } else {
            review.serverRatingTarget = existing?.serverRatingTarget
        }
        // 本机改了评分,它就不再是服务端读回的值;只改评论时保留原来的出处。
        review.ratingFromServer = changedRating ? nil : existing?.ratingFromServer
        libraryReviewsBySubject[subject.storageKey] = review
        libraryReviewRevision &+= 1
        persistSnapshot(after: 0.2)
        notifyLibraryReviewsChanged([subject.storageKey])
        if changedRating { ratingStateMutationHandler?(review) }
    }

    // MARK: - 评分评论的 iCloud 同步

    func notifyLibraryReviewsChanged(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        NotificationCenter.default.post(
            name: .primuseLibraryReviewsDidChange,
            object: nil,
            userInfo: ["keys": keys]
        )
    }

    /// 全部评分评论的存储键,连删除留下的墓碑一起。同步通道打开时整批补传。
    var libraryReviewStorageKeysForSync: [String] {
        Array(libraryReviewsBySubject.keys)
    }

    /// 按存储键原样取一条(含墓碑),不像界面那样按服务端条目合并几条。
    func libraryReviewForSync(storageKey: String) -> LibraryReview? {
        libraryReviewsBySubject[storageKey]
    }

    /// iCloud 记录名里的键换回存储键。记录名只能是 ASCII:流派之类的键在记录名里是哈希
    /// (`CloudRecordNameEncoding`),这里按需建一张反查表;查不到或表里那条已经不在时重建一次。
    func libraryReviewStorageKey(forCloudRecordKey key: String) -> String? {
        if CloudRecordNameEncoding.isPlain(key) {
            return libraryReviewsBySubject[key] == nil ? nil : key
        }
        if let cached = libraryReviewCloudKeyMap?[key], libraryReviewsBySubject[cached] != nil {
            return cached
        }
        var map: [String: String] = [:]
        for storageKey in libraryReviewsBySubject.keys where !CloudRecordNameEncoding.isPlain(storageKey) {
            map[CloudRecordNameEncoding.recordName(for: storageKey)] = storageKey
        }
        libraryReviewCloudKeyMap = map
        return map[key]
    }

    /// 套用 iCloud 送来的一条评分评论:评分与评论各按自己的修改时间取新的(与 Apple TV
    /// 合并快照同一套规则)。不经 `ratingStateMutationHandler` —— 写回服务端由打分的那台
    /// 设备负责。返回本机是否还有比它新的内容,需要传回去。
    @discardableResult
    func applyRemoteLibraryReview(_ remote: LibraryReview) -> Bool {
        // S2: 发布前本机的评分还没装载,合并要等到重放时做;返回 false 不回推。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.applyRemoteLibraryReview(remote)
        }) { return false }
        let remote = localizedServerRatingTarget(remote)
        let key = remote.subject.storageKey
        let merged = localizedServerRatingTarget(libraryReviewsBySubject[key].map {
            LibraryReviewReconciliationPolicy.winner(local: $0, remote: remote)
        } ?? remote)
        if libraryReviewsBySubject[key].map({
            !LibraryReviewReconciliationPolicy.isEquivalent($0, merged)
        }) ?? true {
            libraryReviewsBySubject[key] = merged
            libraryReviewRevision &+= 1
            persistSnapshot()
            // 不发 `primuseLibraryReviewsDidChange`(那条会让 iCloud 再传回去);album.nfo 写回另听这一条,
            // 电视上打的分经 iCloud 到了手机、Mac,也写进专辑文件夹。
            NotificationCenter.default.post(
                name: .primuseLibraryRemoteReviewsDidApply, object: nil, userInfo: ["keys": [key]]
            )
        }
        return !LibraryReviewReconciliationPolicy.isEquivalent(merged, remote)
    }

    /// 从音乐源上的 album.nfo 读回的评分评论(`LibraryFolderMarksService`):评分与评论各按自己的
    /// 修改时间取新的,和 iCloud 合并同一套规则;有变化的照常发通知,iCloud 与别的设备跟着收到。
    func mergeFolderMarkReviews(_ reviews: [LibraryReview]) {
        // S2: 发布前本机的评分还没装载,合并要等到重放时做。
        if deferringSmallStateMutation({ [weak self] in self?.mergeFolderMarkReviews(reviews) }) { return }
        var changedKeys: [String] = []
        for review in reviews {
            let key = review.subject.storageKey
            let merged = libraryReviewsBySubject[key].map {
                LibraryReviewReconciliationPolicy.winner(local: $0, remote: review)
            } ?? review
            guard libraryReviewsBySubject[key].map({
                !LibraryReviewReconciliationPolicy.isEquivalent($0, merged)
            }) ?? true else { continue }
            libraryReviewsBySubject[key] = merged
            changedKeys.append(key)
        }
        guard !changedKeys.isEmpty else { return }
        libraryReviewRevision &+= 1
        persistSnapshot(after: 0.2)
        notifyLibraryReviewsChanged(changedKeys)
    }

    /// 别处送来的评分绑着同一个服务端条目,只是账号指纹不同(音乐源换了线路,本机或对方还
    /// 没改绑)时,换成本机现在算出的那个:界面按本机算出的条目找评分,指纹对不上就看不到;
    /// 两台设备各按自己的指纹合并,也不会为指纹来回传。
    private func localizedServerRatingTarget(_ review: LibraryReview) -> LibraryReview {
        guard let target = review.serverRatingTarget, !target.isAlbum,
              review.subject.kind == .song,
              let song = songForSynchronization(id: review.subject.entityID),
              let current = serverRatingTargetProvider?(song),
              current != target,
              current.sourceID == target.sourceID,
              current.itemID == target.itemID,
              current.itemKind == target.itemKind else { return review }
        var localized = review
        localized.serverRatingTarget = current
        return localized
    }

    /// 专辑 / 艺人简介;删掉的不返回。
    func libraryInsightRecord(id: String) -> LibraryInsightRecord? {
        guard let record = libraryInsightRecordsByID[id], !record.isDeleted else { return nil }
        return record
    }

    /// 连墓碑一起返回:新版本要排在它后面。
    func storedLibraryInsightRecord(id: String) -> LibraryInsightRecord? {
        libraryInsightRecordsByID[id]
    }

    /// 保存一份简介(删除就是保存墓碑)。比现有的旧才落盘,和同步合并用同一条规则。
    /// 每次落盘都是整库快照:批量补简介传更长的 `persistAfter`,把连着存的几十份并成一次写。
    func saveLibraryInsightRecord(_ record: LibraryInsightRecord, persistAfter delay: TimeInterval = 0.2) {
        // S2: 发布时存储里的值会整体覆盖内存,必须排队重放。
        if deferringSmallStateMutation({ [weak self] in self?.saveLibraryInsightRecord(record, persistAfter: delay) }) { return }
        if let existing = libraryInsightRecordsByID[record.id] {
            guard existing != record, LibraryInsightEditing.winner(existing, record) == record else { return }
        }
        libraryInsightRecordsByID[record.id] = record
        libraryInsightRevision &+= 1
        persistSnapshot(after: delay)
    }

    func generatedChapterRecord(id: String) -> SpokenChapterRecord? {
        generatedChaptersByID[id]
    }

    func generatedChapters(for id: String) -> [MediaChapter]? {
        guard let record = generatedChaptersByID[id], !record.isDeleted, record.isEnabled else { return nil }
        return record.chapters
    }

    func saveGeneratedChapterRecord(_ record: SpokenChapterRecord) {
        if deferringSmallStateMutation({ [weak self] in self?.saveGeneratedChapterRecord(record) }) { return }
        let merged = SpokenChapterRecord.merge(Array(generatedChaptersByID.values), [record])
        let next = Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard next != generatedChaptersByID else { return }
        generatedChaptersByID = next
        generatedChaptersRevision &+= 1
        persistSnapshot(after: 0.2)
        NotificationCenter.default.post(name: .primuseGeneratedChaptersDidChange, object: record.id)
    }

    private func unobservedSongs(forAlbum albumID: String) -> [Song] {
        if let lookup = rangeLookupOutsideTheModel,
           let songs = songsOutsideTheModel(forAlbum: albumID, lookup: lookup) {
            return songs
        }
        return albumSongs(albumID)
    }

    var materializedSongRowCount: Int { 0 }

    func finishScanIngest() {}

    func releaseRebuildableCaches() {
        artistDisplayNameCache.removeAll(keepingCapacity: false)
        smartPlaylistMatchCache.removeAll(keepingCapacity: false)
        smartPlaylistCatalogMatchCache.removeAll(keepingCapacity: false)
        playlistVisibleSummaries.removeAll(keepingCapacity: false)
        pinnedFirstMemberIDs.removeAll(keepingCapacity: false)
        catalogCollectionLookups = CatalogCollectionLookups()
        releaseCatalogMemory()
    }

    func releaseRebuildableCachesForBackground() {
        releaseRebuildableCaches()
    }

    func rewarmReleasedCaches() {}

    nonisolated static func waitForPendingArrayReleases() async {}

    nonisolated static func returnFreedMemoryToSystem() async {
        _ = await returnFreedMemoryToSystemCountingBytes()
    }

    /// 同上,返回这一次还给系统的字节数(诊断日志用)。
    @discardableResult
    nonisolated static func returnFreedMemoryToSystemCountingBytes() async -> Int {
        await Task.detached(priority: .utility) { () -> Int in
            #if canImport(Darwin)
            return Int(malloc_zone_pressure_relief(nil, 0))
            #else
            return 0
            #endif
        }.value
    }

    private enum ArtworkLookupKey: Hashable {
        case album(String)
        case artist(String)
    }

    func preferredArtworkSong(forAlbumID albumID: String) -> Song? {
        _ = albumArtworkLookupRevision
        return bestArtworkSong(in: albumSongs(albumID))
    }

    func preferredArtworkSong(forArtistID artistID: String) -> Song? {
        _ = albumArtworkLookupRevision
        return bestArtworkSong(in: artistSongs(artistID))
    }

    func scopedPreferredArtworkSong(forAlbumID albumID: String) -> Song? {
        _ = artworkLookupToken(for: .album(albumID)).revision
        return bestArtworkSong(in: unobservedSongs(forAlbum: albumID))
    }

    func scopedPreferredArtworkSong(forArtistID artistID: String) -> Song? {
        _ = artworkLookupToken(for: .artist(artistID)).revision
        let songs: [Song]
        if let lookup = rangeLookupOutsideTheModel,
           let fetched = songsOutsideTheModel(forArtist: artistID, lookup: lookup) {
            songs = fetched
        } else {
            songs = artistSongs(artistID)
        }
        return bestArtworkSong(in: songs)
    }

    private func bestArtworkSong(in songs: [Song]) -> Song? {
        var best: Song?
        for song in songs {
            if let current = best {
                if Self.artworkFallbackPrecedes(song, current) { best = song }
            } else {
                best = song
            }
        }
        return best
    }

    func scopedAlternateArtworkSong(
        forAlbumID albumID: String,
        excludingSongIDs: Set<String>,
        excludingReferences: Set<String>
    ) -> Song? {
        _ = artworkLookupToken(for: .album(albumID)).revision
        var best: Song?
        for song in unobservedSongs(forAlbum: albumID)
        where Self.isAlternateArtworkCandidate(
            song,
            excludingSongIDs: excludingSongIDs,
            excludingReferences: excludingReferences
        ) {
            if let current = best {
                if Self.artworkFallbackPrecedes(song, current) { best = song }
            } else {
                best = song
            }
        }
        return best
    }

    func scopedAlternateArtworkSong(
        forArtistID artistID: String,
        excludingSongIDs: Set<String>,
        excludingReferences: Set<String>
    ) -> Song? {
        _ = artworkLookupToken(for: .artist(artistID)).revision
        let candidates: [Song]
        if let lookup = rangeLookupOutsideTheModel,
           let fetched = songsOutsideTheModel(forArtist: artistID, lookup: lookup) {
            candidates = fetched
        } else {
            candidates = artistSongs(artistID)
        }
        var best: Song?
        for song in candidates
        where Self.isAlternateArtworkCandidate(
            song,
            excludingSongIDs: excludingSongIDs,
            excludingReferences: excludingReferences
        ) {
            if let current = best {
                if Self.artworkFallbackPrecedes(song, current) { best = song }
            } else {
                best = song
            }
        }
        return best
    }

    private nonisolated static func isAlternateArtworkCandidate(
        _ song: Song,
        excludingSongIDs: Set<String>,
        excludingReferences: Set<String>
    ) -> Bool {
        guard let reference = song.coverArtFileName, !reference.isEmpty else { return false }
        return !excludingSongIDs.contains(song.id) && !excludingReferences.contains(reference)
    }

    /// 艺人卡片用的当前艺人值, 失效范围同 `scopedPreferredArtworkSong(forArtistID:)`。

    func scopedVisibleArtist(id artistID: String) -> Artist? {
        _ = artworkLookupToken(for: .artist(artistID)).revision
        return visibleArtistOutsideTheModel(artistID, onlyWhileUnloaded: false) ?? nil
    }

    private func artworkLookupToken(for key: ArtworkLookupKey) -> LibraryArtworkLookupToken {
        if let token = artworkLookupTokens[key] { return token }
        let token = LibraryArtworkLookupToken()
        artworkLookupTokens[key] = token
        artworkLookupIdentities[key] = artworkLookupIdentity(for: key)
        return token
    }

    private func artworkLookupIdentity(for key: ArtworkLookupKey) -> String {
        func songIdentity(_ song: Song?) -> String {
            guard let song else { return "" }
            return "\(song.id)|\(song.coverArtFileName ?? "")|\(song.artistArtworkFileName ?? "")|\(song.fileSize)|\(song.lastModified?.timeIntervalSinceReferenceDate ?? 0)|\(song.revision ?? "")"
        }
        switch key {
        case .album(let albumID):
            return songIdentity(bestArtworkSong(in: unobservedSongs(forAlbum: albumID)))
        case .artist(let artistID):
            let artist = visibleArtistOutsideTheModel(artistID, onlyWhileUnloaded: false) ?? nil
            let best: Song?
            if let lookup = rangeLookupOutsideTheModel,
               let fetched = songsOutsideTheModel(forArtist: artistID, lookup: lookup) {
                best = bestArtworkSong(in: fetched)
            } else {
                best = bestArtworkSong(in: artistSongs(artistID))
            }
            return "\(artist?.thumbnailPath ?? "")|\(songIdentity(best))"
        }
    }

    private func visibleTrackSongIDs(forArtist artistID: String) -> [String]? {
        guard let host = catalogHost, host.revisions.isReadable, let catalog = host.mirror.readableCatalog else {
            return nil
        }
        _ = host.revisions.songs
        _ = host.revisions.membership
        _ = host.revisions.everything
        guard let rowids = try? catalog.artistSongRowList(artistID: artistID).rowids, !rowids.isEmpty else {
            return nil
        }
        return (try? catalog.songIDs(atRowids: Array(rowids)))?.compactMap { $0 }
    }

    private func scheduleArtworkLookupTokenRefresh() {
        guard !artworkLookupTokens.isEmpty, !artworkLookupTokenRefreshScheduled else { return }
        artworkLookupTokenRefreshScheduled = true
        Task { @MainActor [weak self] in
            self?.refreshArtworkLookupTokens()
        }
    }

    private func refreshArtworkLookupTokens() {
        artworkLookupTokenRefreshScheduled = false
        for (key, token) in artworkLookupTokens {
            let identity = artworkLookupIdentity(for: key)
            guard artworkLookupIdentities[key] != identity else { continue }
            artworkLookupIdentities[key] = identity
            token.revision &+= 1
        }
    }

    func artworkOverride(for owner: LibraryArtworkOwner) -> LibraryArtworkOverride? {
        artworkOverridesByOwner[owner.storageKey]
    }

    func artworkOverride(cloudRecordID: String) -> LibraryArtworkOverride? {
        guard let owner = LibraryArtworkOwner.fromCloudRecordID(cloudRecordID) else { return nil }
        return artworkOverride(for: owner)
    }

    func artworkOverrideResolution(
        for owner: LibraryArtworkOwner,
        eligibleSongs: [Song]
    ) -> LibraryArtworkOverrideResolution {
        let override = artworkOverride(for: owner)
        return LibraryArtworkOverridePolicy.resolve(override: override) {
            guard let identity = override?.selectedSongIdentity,
                  let resolvedSongID = resolveArtworkSongID(identity, for: owner) else {
                return nil
            }
            return (
                songID: resolvedSongID,
                isEligible: eligibleSongs.contains { $0.id == resolvedSongID }
            )
        }
    }

    struct ArtworkPresentation {
        let resolution: LibraryArtworkOverrideResolution
        let selectedSong: Song?

        var uploadedContentID: String? {
            guard case .uploaded(let contentID) = resolution else { return nil }
            return contentID
        }
    }

    /// Resolves the lightweight override state used by artwork views without
    /// materializing every song in an album or playlist. Automatic and uploaded
    /// modes never touch song membership; selected-song mode performs only an
    /// indexed lookup in the common case.
    func artworkPresentation(for owner: LibraryArtworkOwner) -> ArtworkPresentation {
        let override = artworkOverride(for: owner)
        var selectedSong: Song?
        let resolution = LibraryArtworkOverridePolicy.resolve(override: override) {
            guard let identity = override?.selectedSongIdentity,
                  let resolvedSongID = resolveArtworkSongID(identity, for: owner) else {
                return nil
            }
            guard let song = visibleSong(id: resolvedSongID) else {
                return (songID: resolvedSongID, isEligible: false)
            }

            let isEligible: Bool
            switch owner.kind {
            case .album:
                isEligible = song.albumID == owner.id
            case .artist:
                isEligible = visibleTrackSongIDs(forArtist: owner.id)?.contains(resolvedSongID) == true
            case .playlist:
                isEligible = playlistSongIDs[owner.id]?.contains(resolvedSongID) == true
            }
            if isEligible {
                selectedSong = song
            }
            return (songID: resolvedSongID, isEligible: isEligible)
        }
        return ArtworkPresentation(
            resolution: resolution,
            selectedSong: selectedSong
        )
    }

    func artworkSong(
        for owner: LibraryArtworkOwner,
        eligibleSongs: [Song]
    ) -> Song? {
        guard case .selectedSong(let songID) = artworkOverrideResolution(
            for: owner,
            eligibleSongs: eligibleSongs
        ) else { return nil }
        return eligibleSongs.first(where: { $0.id == songID })
    }

    /// Replaces one source's authoritative directory-artwork topology and
    /// reapplies it to songs whose artist metadata is already known. Bare
    /// first-scan rows are resolved later by `replaceSong(s)` after metadata

    func updateAutomaticArtistArtworkCatalog(_ catalog: SourceArtistArtworkCatalog, isCompleteListing: Bool = true) {
        if applyAutomaticArtistArtworkCatalogWithoutTheModel(catalog, isCompleteListing: isCompleteListing) {
            return
        }
        if deferringUntilReady({ [weak self] in
            self?.updateAutomaticArtistArtworkCatalog(catalog, isCompleteListing: isCompleteListing)
        }) { return }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            _ = applyAutomaticArtistArtworkCatalogWithoutTheModel(catalog, isCompleteListing: isCompleteListing)
        }
    }

    func updateAutomaticArtistArtworkCatalogOffMain(
        _ catalog: SourceArtistArtworkCatalog,
        isCompleteListing: Bool = true,
        applyFence: @MainActor () -> Bool = { true }
    ) async {
        if hasAuthoritativeCatalog,
           await updateAutomaticArtistArtworkCatalogOffMainWithoutTheModel(
               catalog, isCompleteListing: isCompleteListing, applyFence: applyFence
           ) { return }
        guard !Task.isCancelled, applyFence() else { return }
        updateAutomaticArtistArtworkCatalog(catalog, isCompleteListing: isCompleteListing)
    }

    func applyAutomaticArtistArtwork(to song: inout Song) {
        Self.applyAutomaticArtistArtwork(
            to: &song,
            catalogsBySource: automaticArtistArtworkCatalogsBySource,
            artistNameConfiguration: artistNameConfiguration
        )
    }

    nonisolated static func applyAutomaticArtistArtwork(
        to song: inout Song,
        catalogsBySource: [String: SourceArtistArtworkCatalog],
        artistNameConfiguration: ArtistNameConfiguration
    ) {
        var memo = AutomaticArtistArtworkMemo()
        applyAutomaticArtistArtwork(
            to: &song,
            catalogsBySource: catalogsBySource,
            artistNameConfiguration: artistNameConfiguration,
            memo: &memo
        )
    }

    /// 一首歌的自动歌手图只由「它所在的目录」与「它的歌手名」决定(同一趟里目录表与
    /// 歌手名规则不变), 同一组输入记下结果复用。
    struct AutomaticArtistArtworkMemo {
        fileprivate struct Key: Hashable {
            let sourceID: String
            let directory: String
            let artistName: String?
            let sourceArtistNames: [String]?
        }
        fileprivate var references: [Key: String?] = [:]
    }

    nonisolated static func applyAutomaticArtistArtwork(
        to song: inout Song,
        catalogsBySource: [String: SourceArtistArtworkCatalog],
        artistNameConfiguration: ArtistNameConfiguration,
        memo: inout AutomaticArtistArtworkMemo
    ) {
        // A media server's own artist image is authoritative automatic
        // artwork. Directory discovery only owns values carrying its marker.
        if let current = song.artistArtworkFileName,
           AutomaticArtistArtworkReference.resolve(current) == nil {
            return
        }
        guard let catalog = catalogsBySource[song.sourceID] else {
            return
        }
        // 目录表里没有这首歌时引用必然为空, 不必再拆歌手名。
        guard let directory = catalog.songParentDirectories[song.id] else {
            song.artistArtworkFileName = nil
            return
        }
        let key = AutomaticArtistArtworkMemo.Key(
            sourceID: catalog.sourceID,
            directory: directory,
            artistName: song.artistName,
            sourceArtistNames: song.sourceArtistNames
        )
        if let cached = memo.references[key] {
            song.artistArtworkFileName = cached
            return
        }
        let reference = catalog.automaticReference(
            forSongID: song.id,
            artistNames: Self.resolvedArtistNames(
                for: song,
                configuration: artistNameConfiguration
            )
        )
        memo.references[key] = .some(reference)
        song.artistArtworkFileName = reference
    }

    @discardableResult
    func setAutomaticArtwork(for owner: LibraryArtworkOwner) -> Bool {
        setArtworkOverride(
            owner: owner,
            mode: .automatic,
            selectedSongIdentity: nil,
            uploadedContentID: nil
        )
    }

    @discardableResult
    func setArtwork(for owner: LibraryArtworkOwner, to song: Song) -> Bool {
        setArtworkOverride(
            owner: owner,
            mode: .selectedSong,
            selectedSongIdentity: portableSongIdentity(for: song),
            uploadedContentID: nil
        )
    }

    @discardableResult
    func setUploadedArtwork(contentID: String, for owner: LibraryArtworkOwner) -> Bool {
        guard LibraryArtworkContentIDPolicy.isValid(contentID),
              MetadataAssetStore.shared.hasCustomArtwork(contentID: contentID) else {
            return false
        }
        return setArtworkOverride(
            owner: owner,
            mode: .uploaded,
            selectedSongIdentity: nil,
            uploadedContentID: contentID
        )
    }

    private func setArtworkOverride(
        owner: LibraryArtworkOwner,
        mode: LibraryArtworkOverrideMode,
        selectedSongIdentity: SongIdentity?,
        uploadedContentID: String?
    ) -> Bool {
        guard !owner.id.isEmpty else { return false }
        // S2: `setAutomaticArtwork` / `setArtwork` / `setUploadedArtwork` 三个入口
        // 共用这里, 排队一次即可。返回 true 表示"已接受", 与 S1 下
        // `persistPlaylistDurabilityLedger()` 返回 true 的约定一致。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.setArtworkOverride(
                owner: owner,
                mode: mode,
                selectedSongIdentity: selectedSongIdentity,
                uploadedContentID: uploadedContentID
            )
        }) { return true }
        let existing = artworkOverridesByOwner[owner.storageKey]
        if existing?.mode == mode,
           existing?.selectedSongIdentity == selectedSongIdentity,
           existing?.uploadedContentID == uploadedContentID {
            return true
        }
        let next = LibraryArtworkOverride(
            owner: owner,
            mode: mode,
            selectedSongIdentity: selectedSongIdentity,
            uploadedContentID: uploadedContentID,
            updatedAt: Date(),
            syncRevision: max(existing?.syncRevision ?? 0, 0) + 1,
            syncWriterID: playlistSyncWriterID,
            syncOperationID: UUID().uuidString
        )
        artworkOverridesByOwner[owner.storageKey] = next
        guard persistPlaylistDurabilityLedger() else {
            artworkOverridesByOwner[owner.storageKey] = existing
            return false
        }
        persistSnapshot()
        notifyArtworkOverrideChanged(next)
        return true
    }

    func portableSongIdentity(for song: Song) -> SongIdentity {
        SongIdentity(
            songID: song.id,
            title: song.title,
            artistName: song.artistName,
            duration: song.duration,
            cloudAccountID: sourceIdentityResolver?(song.sourceID),
            filePath: song.filePath
        )
    }

    /// Resolve portable identities back to this device's visible songs while
    /// preserving the stored order. This is shared by AI smart playlists and
    /// the existing cross-device playlist identity semantics.
    private func resolvedSongs(matching identities: [SongIdentity]) -> [Song] {
        guard !identities.isEmpty else { return [] }
        let resolutionIndex = makeIdentityResolutionIndex(for: identities)
        // 按 ID 查可见集, 不为几十首把整库可见歌曲建成一个集合。
        var seen = Set<String>()
        return identities.compactMap { identity in
            guard let songID = resolveIdentity(identity, using: resolutionIndex),
                  containsVisibleSong(id: songID),
                  seen.insert(songID).inserted else { return nil }
            return song(id: songID)
        }
    }

    /// Applies a remote value and returns true when the existing local value
    /// wins, allowing CloudKit's conflict path to reassert it.
    @discardableResult
    func applyRemoteArtworkOverride(_ remote: LibraryArtworkOverride) -> Bool {
        guard !remote.owner.id.isEmpty else { return false }
        // S2: 本地值要等发布后才存在, 冲突判定必须在重放时做; 返回 false
        // (= 远端值胜出) 让调用方不要立刻回推本地值。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.applyRemoteArtworkOverride(remote)
        }) { return false }
        if let local = artworkOverridesByOwner[remote.owner.storageKey],
           LibraryArtworkOverrideReconciliationPolicy.winner(
            local: local,
            remote: remote
           ) == .local {
            return true
        }
        let previous = artworkOverridesByOwner[remote.owner.storageKey]
        artworkOverridesByOwner[remote.owner.storageKey] = remote
        guard persistPlaylistDurabilityLedger() else {
            artworkOverridesByOwner[remote.owner.storageKey] = previous
            return previous != nil
        }
        persistSnapshot()
        notifyArtworkOverrideChanged(remote, origin: "remote")
        return false
    }

    func deleteArtworkOverrideFromRemote(owner: LibraryArtworkOwner) {
        // S2: 封面覆盖表在发布时整体拷回, 现在删只会删到空表。
        if deferringSmallStateMutation({ [weak self] in
            self?.deleteArtworkOverrideFromRemote(owner: owner)
        }) { return }
        guard let removed = artworkOverridesByOwner.removeValue(forKey: owner.storageKey) else { return }
        guard persistPlaylistDurabilityLedger() else {
            artworkOverridesByOwner[owner.storageKey] = removed
            return
        }
        persistSnapshot()
        artworkOverrideRevision &+= 1
    }

    /// `origin` 与源表同一套约定: "remote" 表示这次变更是在应用 CloudKit
    /// 刚送来的记录, 云同步的保存队列要忽略它, 否则两台设备会把同一份封面
    /// 覆盖来回推送。UI 观察者两种来源都照常刷新。
    private func notifyArtworkOverrideChanged(
        _ value: LibraryArtworkOverride,
        origin: String = "local"
    ) {
        artworkOverrideRevision &+= 1
        var userInfo: [AnyHashable: Any] = [
            "ids": [value.cloudRecordID],
            "ownerIDs": [value.owner.id],
            "origin": origin,
        ]
        if let contentID = value.uploadedContentID {
            userInfo["contentID"] = contentID
        }
        NotificationCenter.default.post(
            name: .primuseArtworkOverridesDidChange,
            object: nil,
            userInfo: userInfo
        )
    }

    func artistNames(for song: Song) -> [String] {
        Self.resolvedArtistNames(
            for: song,
            configuration: artistNameConfiguration
        )
    }

    func artistDisplayName(for song: Song) -> String? {
        let key = ArtistDisplayNameCacheKey(
            rawName: song.artistName,
            sourceNames: song.sourceArtistNames
        )
        if let cached = artistDisplayNameCache[key] { return cached.value }
        let value = song.displayArtistName(configuration: artistNameConfiguration)
        // 不同的原始字段远少于歌曲数 (同一艺术家成百上千首),这个上限只防极端库
        // 把内存吃满;真到了就整个清掉重来,不做 LRU。
        if artistDisplayNameCache.count >= Self.artistDisplayNameCacheLimit {
            artistDisplayNameCache.removeAll(keepingCapacity: true)
        }
        artistDisplayNameCache[key] = ArtistDisplayNameCacheEntry(value: value)
        return value
    }

    func invalidateArtistDisplayNameCache() {
        artistDisplayNameCache.removeAll(keepingCapacity: true)
    }

    private struct ArtistDisplayNameCacheKey: Hashable {
        let rawName: String?
        let sourceNames: [String]?
    }

    /// 字典值要能装下 `nil`(字段为空时显示名就是 nil),裸 `String?` 当值会让赋 nil
    /// 变成删键,下次照样重算。
    private struct ArtistDisplayNameCacheEntry {
        let value: String?
    }

    func artistIDs(for song: Song) -> [String] {
        artistNames(for: song).map { Self.hashID(ArtistIdentityPolicy.groupingKey($0)) }
    }

    func song(_ song: Song, includesArtistID artistID: String) -> Bool {
        artistIDs(for: song).contains(artistID)
    }

    func trackSongIDs(forArtistNamed name: String) -> [String] {
        guard let artist = visibleArtist(named: name) else { return [] }
        return artistSongs(artist.id).filter { song($0, includesArtistID: artist.id) }.map(\.id)
    }

    func isAlbum(_ album: Album, creditedToArtist artistID: String) -> Bool {
        _ = albumArtistCreditsRevision
        return albumIDs(creditedToArtist: artistID).contains(album.id)
    }

    func albumIDs(creditedToArtist artistID: String) -> Set<String> {
        _ = albumArtistCreditsRevision
        guard let catalog = catalogHost?.mirror.readableCatalog else { return [] }
        let name = visibleArtist(id: artistID)?.name ?? visibleAlbumArtist(id: artistID)?.name ?? ""
        if let candidates = try? catalog.artistAlbumShelfCandidates(
            artistID: artistID, displayName: name, songAlbumIDs: []
        ) {
            return candidates.creditedAlbumIDs
        }
        if let only = try? catalog.albumOnlyArtistAlbumIDs(id: artistID) {
            return Set(only)
        }
        return []
    }

    func songIDs(forGenre genreID: String) -> [String] {
        _ = visibleSongCollectionRevision
        if let ids = catalogGenreSongIDs(genreID) { return ids }
        return genreSongs(genreID).map(\.id)
    }

    func recommendationGenreGroups() -> @Sendable ([String]) -> [[String]] {
        let genres = catalogGenres()
        guard let host = catalogHost, host.revisions.isReadable, let catalog = host.mirror.readableCatalog else {
            return { _ in [] }
        }
        return { texts in
            let matches = AIPlaylistPromptHints.genreMatcher(texts)
            return genres.compactMap { genre in
                guard matches(genre.name),
                      let rowids = try? catalog.genreSongRowList(genreID: genre.id).rowids, !rowids.isEmpty,
                      let ids = try? catalog.songIDs(atRowids: Array(rowids)) else { return nil }
                return ids.compactMap { $0 }
            }
        }
    }

    func albums(forGenre genreID: String) -> [Album] {
        _ = visibleAlbumsRevision
        return genreAlbumsOutsideTheModel(genreID) ?? []
    }

    private func catalogGenreSongIDs(_ genreID: String) -> [String]? {
        guard let host = catalogHost, host.revisions.isReadable, let catalog = host.mirror.readableCatalog else { return nil }
        _ = host.revisions.songs
        _ = host.revisions.membership
        _ = host.revisions.everything
        do {
            let rowids = try catalog.genreSongRowList(genreID: genreID).rowids
            let ids = try catalog.songIDs(atRowids: Array(rowids)).compactMap { $0 }
            guard deviceLocalExcludedSongIdentities.isEmpty else {
                return ids.filter { containsVisibleSong(id: $0) }
            }
            return ids
        } catch {
            plog("📚 genre songs catalog read failed (\(error))")
            return nil
        }
    }

    func genreSeparatorsDidChange() {
        if isPreparing {
            preparingGenreSeparatorsChanged = true
            return
        }
        if sourceRemovalInProgress {
            deferredMutations.append { [weak self] in self?.genreSeparatorsDidChange() }
            return
        }
        syncCatalogInputs()
        catalogDidChangeWhileTheModelIsOut()
        invalidateSearchCaches()
    }

    func updateArtistNameConfiguration(_ value: ArtistNameConfiguration) {
        let normalized = value.normalized()
        if isPreparing {
            preparingArtistNameConfiguration = normalized
            return
        }
        if sourceRemovalInProgress {
            deferredMutations.append { [weak self] in self?.updateArtistNameConfiguration(normalized) }
            return
        }
        guard normalized != artistNameConfiguration else { return }
        if updateArtistNameConfigurationWithoutTheModel(normalized) { return }
    }

    func updateAlbumArtistFolders(_ value: AlbumArtistFolderIndex) {
        catalogAlbumArtistFoldersReceived = true
        if isPreparing {
            preparingAlbumArtistFolders = value
            return
        }
        if sourceRemovalInProgress {
            deferredMutations.append { [weak self] in self?.updateAlbumArtistFolders(value) }
            return
        }
        guard value != albumArtistFolders else { return }
        if updateAlbumArtistFoldersWithoutTheModel(value) { return }
    }

    func recentlyAddedAlbums(limit: Int = 10, includingExternalSongs: Bool = false) -> [Album] {
        _ = visibleAlbumsRevision
        guard limit > 0, let catalog = catalogHost?.mirror.readableCatalog,
              let browse = try? catalog.recentlyAddedAlbumBrowseKeys(includingExternalSongs: includingExternalSongs)
        else { return [] }
        let capped = Array(browse.keys.prefix(limit))
        guard !capped.isEmpty,
              let albums = try? catalog.albums(keys: capped, visibleCounts: true) else { return [] }
        return albums.compactMap { $0 }
    }

    func recentlyAddedPlaybackQueue(albumIDs: [String], includingExternalSongs: Bool) -> [Song] {
        let nonMusic = nonMusicSongIDs
        let disliked = dislikedSongIDs
        let grouped = albumIDs.lazy.map { albumID in
            self.albumSongs(albumID).filter { song in
                song.isPlayable
                    && !nonMusic.contains(song.id)
                    && !disliked.contains(song.id)
                    && (includingExternalSongs || song.isExternal != true)
            }
        }
        return RecentlyAddedAlbumPolicy.playbackQueue(albumSongs: grouped)
    }

    func playlist(id: String) -> Playlist? {
        allPlaylists.first { $0.id == id }
    }

    fileprivate struct PlaylistMaterializationKey: Equatable {
        let songGeneration: UInt64
        let cacheGeneration: UInt64
        let lookupGeneration: UInt64
        let membershipRevision: UInt64
        let pendingRevision: UInt64
        /// 本地播客的归类变了,「我喜欢」当歌单用的成员跟着变。
        let localPodcastRevision: UInt64
    }

    private var playlistMaterializationKey: PlaylistMaterializationKey {
        PlaylistMaterializationKey(
            songGeneration: songMutationGeneration,
            cacheGeneration: visibleCacheGeneration,
            lookupGeneration: visibleLookupGeneration,
            membershipRevision: playlistMembershipRevision,
            pendingRevision: playlistPendingRevision,
            localPodcastRevision: localPodcastContentRevision
        )
    }

    /// 当歌单用(列表、首数、播放、封面)的成员 id。「我喜欢」不算本地播客单集:
    /// 点心照旧记在这里(同步、服务端星标不变),界面上和订阅播客喜欢的单集一起列在
    /// 「喜欢的单集」(`likedLocalPodcastSongs()`),也不跟着「播放我喜欢」播。
    /// 置顶的歌排在最前面(#412):列表、播放、电视与车机都按这个顺序。成员表本身不动,
    /// 取消置顶的歌回到原位;要成员原顺序的地方(同步、重排)读 `rawSongIDs`。
    func playlistMemberIDs(_ playlistID: String) -> [String] {
        let ids = playlistUnpinnedMemberIDs(playlistID)
        let pinned = pinnedSongIDs(forPlaylist: playlistID)
        guard !pinned.isEmpty else { return ids }
        if let cached = pinnedFirstMemberIDs[playlistID],
           cached.membership == playlistMembershipRevision,
           cached.podcast == localPodcastContentRevision,
           cached.pinned == pinned {
            return cached.ids
        }
        let ordered = PlaylistPinnedSongsPolicy.pinnedFirst(ids, pinned: pinned) { $0 }
        if pinnedFirstMemberIDs.count >= Self.materializedPlaylistLimit {
            pinnedFirstMemberIDs.removeAll(keepingCapacity: true)
        }
        pinnedFirstMemberIDs[playlistID] = (playlistMembershipRevision, localPodcastContentRevision, pinned, ordered)
        return ordered
    }

    private func playlistUnpinnedMemberIDs(_ playlistID: String) -> [String] {
        let ids = playlistSongIDs[playlistID] ?? []
        if let excluded = mirrorSongExclusions[playlistID] { return ids.filter { !excluded.contains($0) } }
        guard playlistID == Self.likedSongsPlaylistID else { return ids }
        _ = localPodcastContentRevision
        guard let podcastIDs = likedPodcastIDsOutsideTheModel(), !podcastIDs.isEmpty else { return ids }
        return LikedSongsPodcastSplitPolicy.music(ids) { podcastIDs.contains($0) }
    }

    func pinnedSongIDs(forPlaylist playlistID: String) -> [String] {
        pinnedSongIDsByPlaylist[playlistID] ?? []
    }

    private static func pinnedSongIndex(_ playlists: [Playlist]) -> [String: [String]] {
        var index: [String: [String]] = [:]
        for playlist in playlists
        where !playlist.pinnedSongIDs.isEmpty && !playlist.isDeleted && playlist.allowsManualSongMembership {
            index[playlist.id] = playlist.pinnedSongIDs
        }
        return index
    }

    func likedLocalPodcastSongs() -> [Song] {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        _ = localPodcastContentRevision
        return likedLocalPodcastSongsOutsideTheModel() ?? []
    }

    func localPodcastShowID(forSongID songID: String) -> String? {
        _ = localPodcastContentRevision
        guard let catalog = catalogHost?.mirror.readableCatalog,
              let placement = (try? catalog.visiblePodcastShowPlacements(songIDs: [songID]))?[songID] else {
            return nil
        }
        return placement.showID
    }

    func localPodcastShowTitle(forSongID songID: String) -> String? {
        _ = localPodcastContentRevision
        guard let catalog = catalogHost?.mirror.readableCatalog,
              let placement = (try? catalog.visiblePodcastShowPlacements(songIDs: [songID]))?[songID] else {
            return nil
        }
        return placement.title
    }

    struct PlaylistContentVersion: Equatable {
        fileprivate let key: PlaylistMaterializationKey
    }

    var playlistContentVersion: PlaylistContentVersion {
        _ = visibleSongCollectionRevision
        _ = songReplacementToken
        _ = playlistSongIDs
        _ = playlistPendingEntries
        _ = mirrorSongExclusions
        return PlaylistContentVersion(key: playlistMaterializationKey)
    }

    func songIDs(forPlaylist playlistID: String) -> [String] {
        _ = visibleSongCollectionRevision
        return playlistMemberIDs(playlistID)
    }

    func songSummary(forPlaylist playlistID: String) -> (first: Song?, count: Int) {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        let summary = playlistVisibleSummary(playlistID)
        return (summary.firstSongID.flatMap { visibleSongWhileUnloaded($0) }, summary.count)
    }

    struct PlaylistVisibleSummary {
        let membershipRevision: UInt64
        let visibleIndexGeneration: UInt64
        let localPodcastRevision: UInt64
        let count: Int
        let firstSongID: String?
    }

    private func playlistVisibleSummary(_ playlistID: String) -> PlaylistVisibleSummary {
        _ = mirrorSongExclusions
        let currentGen = visibleSongIndexGeneration &+ UInt64(bitPattern: catalogHost?.revisions.catalogRevision ?? 0)
        if let cached = playlistVisibleSummaries[playlistID],
           cached.membershipRevision == playlistMembershipRevision,
           cached.visibleIndexGeneration == currentGen,
           cached.localPodcastRevision == localPodcastContentRevision {
            return cached
        }
        var count = 0
        var firstSongID: String?
        var answered = true
        if let visible = visibleMemberIDsOutsideTheModel(playlistMemberIDs(playlistID)) {
            count = visible.count
            firstSongID = visible.first
        } else {
            answered = false
        }
        let summary = PlaylistVisibleSummary(
            membershipRevision: playlistMembershipRevision,
            visibleIndexGeneration: currentGen,
            localPodcastRevision: localPodcastContentRevision,
            count: count,
            firstSongID: firstSongID
        )
        if answered { playlistVisibleSummaries[playlistID] = summary }
        return summary
    }

    func playlistBrowseSummary(
        forPlaylist playlistID: String,
        artworkCandidateLimit: Int
    ) -> (artworkCandidates: [Song], count: Int) {
        _ = visibleSongCollectionRevision
        var accumulator = PlaylistBrowseArtworkAccumulator(
            playlistID: playlistID,
            limit: artworkCandidateLimit
        )
        if let lookup = lookupOutsideTheModel,
           considerVisibleMembersOutsideTheModel(playlistMemberIDs(playlistID), lookup: lookup, into: &accumulator) {
            return (accumulator.artworkCandidates, accumulator.visibleCount)
        }
        return (accumulator.artworkCandidates, accumulator.visibleCount)
    }

    func songCount(forPlaylist playlistID: String) -> Int {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        return playlistVisibleSummary(playlistID).count
    }

    func recentlyPlayedSongs(limit: Int = 6) -> [Song] {
        _ = visibleSongCollectionRevision
        return recentlyPlayedSongsOutsideTheModel(limit: limit) ?? []
    }

    func contains(songID: String, inPlaylist playlistID: String) -> Bool {
        mirrorSongExclusions[playlistID]?.contains(songID) != true && playlistSongIDs[playlistID]?.contains(songID) == true
    }

    func locallyRemovedMirrorSongs(in playlistID: String) -> Set<String> {
        mirrorSongExclusions[playlistID] ?? []
    }

    func setMirrorSongs(_ ids: Set<String>, hidden: Bool, in playlistID: String) throws {
        guard ServerPlaylistIdentity.isMirrorPlaylist(playlistID), !ids.isEmpty else { return }
        var exclusions = mirrorSongExclusions
        var members = exclusions[playlistID] ?? []
        if hidden { members.formUnion(ids) } else { members.subtract(ids) }
        exclusions[playlistID] = members.isEmpty ? nil : members
        guard exclusions != mirrorSongExclusions else { return }
        try JSONEncoder().encode(exclusions).write(to: mirrorSongExclusionsURL, options: .atomic)
        mirrorSongExclusions = exclusions
        playlistMembershipRevision &+= 1
        notifyPlaylistsChanged([playlistID])
    }

    func recordPlayback(of songID: String) {
        // 启动期间先排队，等歌曲索引就绪后再记录。
        guard let access = songPresenceForSmallState(
            [songID], orDeferring: { [weak self] in self?.recordPlayback(of: songID) }
        ) else { return }
        guard librarySongIsStored(songID, access) else { return }

        recentPlaybackSongIDs.removeAll { $0 == songID }
        recentPlaybackSongIDs.insert(songID, at: 0)

        if recentPlaybackSongIDs.count > 100 {
            recentPlaybackSongIDs.removeLast(recentPlaybackSongIDs.count - 100)
        }

        // 每首歌都整库落盘会把几十 MB 的快照一天重写上百次; 最近播放不值这个价,
        // 走低优先级间隔, 由其它写入、进后台或导出顺带落盘。
        persistSnapshot(after: Self.lowPriorityPortableSnapshotDelay)
        NotificationCenter.default.post(name: .primusePlaybackHistoryDidChange, object: nil)
    }

    private func stampedPlaylist(
        _ playlist: Playlist,
        deleting: Bool = false,
        restoringDeleteOperationID: String? = nil,
        purging: Bool = false,
        now: Date = Date()
    ) -> Playlist {
        var result = playlist
        result.updatedAt = now
        result.syncRevision = max(0, playlist.syncRevision) + 1
        result.syncWriterID = playlistSyncWriterID
        result.syncOperationID = UUID().uuidString
        if deleting {
            result.isDeleted = true
            result.deletedAt = playlist.deletedAt ?? now
            result.deleteOperationID = UUID().uuidString
            result.restoredDeleteOperationID = nil
        } else if let restoringDeleteOperationID {
            result.isDeleted = false
            result.deletedAt = nil
            result.deleteOperationID = nil
            result.restoredDeleteOperationID = restoringDeleteOperationID
        }
        result.isPurged = purging
        return result
    }

    private func isMirrorPlaylistSuppressed(_ playlistID: String) -> Bool {
        guard let key = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlistID) else {
            return false
        }
        return mirrorPlaylistSuppressions[keyID(key)] != nil
    }

    private func keyID(_ key: MirrorPlaylistSuppressionKey) -> String {
        "\(key.sourceID)\u{1F}\(key.remotePlaylistID)"
    }

    func hideMirrorPlaylist(id: String) {
        // S2: 镜像隐藏表在发布时整体拷回, 且这里要找的镜像歌单此刻还不存在。
        if deferringSmallStateMutation({ [weak self] in self?.hideMirrorPlaylist(id: id) }) { return }
        guard MirrorPlaylistIdentity.isMirrorPlaylist(id),
              let key = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: id),
              let playlist = allPlaylists.first(where: { $0.id == id }) else { return }
        let suppressionID = keyID(key)
        let previous = mirrorPlaylistSuppressions[suppressionID]
        mirrorPlaylistSuppressions[suppressionID] = MirrorPlaylistSuppression(
            key: key,
            playlistID: id,
            displayName: playlist.name
        )
        guard persistPlaylistDurabilityLedger() else {
            mirrorPlaylistSuppressions[suppressionID] = previous
            plog("Mirror playlist source=\(LogRedactionPolicy.digest(key.sourceID)) playlist=\(LogRedactionPolicy.digest(key.remotePlaylistID)) action=hide result=persistence-failed")
            return
        }
        persistSnapshot()
        playlistCollectionRevision &+= 1
        plog("Mirror playlist source=\(LogRedactionPolicy.digest(key.sourceID)) playlist=\(LogRedactionPolicy.digest(key.remotePlaylistID)) action=hide result=complete")
    }

    func restoreHiddenMirrorPlaylist(_ suppression: MirrorPlaylistSuppression) {
        // S2: 同上, 取消隐藏要落在发布后的抑制表上。
        if deferringSmallStateMutation({ [weak self] in
            self?.restoreHiddenMirrorPlaylist(suppression)
        }) { return }
        let suppressionID = keyID(suppression.key)
        guard let removed = mirrorPlaylistSuppressions.removeValue(forKey: suppressionID) else { return }
        guard persistPlaylistDurabilityLedger() else {
            mirrorPlaylistSuppressions[suppressionID] = removed
            plog("Mirror playlist source=\(LogRedactionPolicy.digest(suppression.key.sourceID)) playlist=\(LogRedactionPolicy.digest(suppression.key.remotePlaylistID)) action=restore result=persistence-failed")
            return
        }
        persistSnapshot()
        playlistCollectionRevision &+= 1
        plog("Mirror playlist source=\(LogRedactionPolicy.digest(suppression.key.sourceID)) playlist=\(LogRedactionPolicy.digest(suppression.key.remotePlaylistID)) action=restore result=complete")
    }

    func createPlaylist(name: String, descriptionText: String = "") -> Playlist {
        createPlaylist(name: name, songIDs: [], descriptionText: descriptionText)
    }

    /// Create a playlist with its initial contents in one observable mutation,
    /// persistence request, and CloudKit notification. Importing 1000 tracks
    /// through `createPlaylist` + 1000 calls to `add` previously serialized the
    /// whole library snapshot and invalidated playlist views 1001 times.
    func createPlaylist(
        name: String,
        songIDs: [String],
        folderBinding: PlaylistFolderBinding? = nil,
        descriptionText: String = ""
    ) -> Playlist {
        let playlist = stampedPlaylist(Playlist(name: name, folderBinding: folderBinding,
            descriptionText: PlaylistDescriptionPolicy.normalized(descriptionText)))
        // S2: 返回值必须当场给出 (调用方拿着它继续加歌 / 跳转), 所以只把插入
        // 排队 —— 重放用的是同一个 playlist 值, id 与时间戳都不会变。成员过滤
        // 也留到重放: 空库上 `validUniqueSongIDs` 会把每一首都滤掉。
        guard let access = songPresenceForSmallState(songIDs, orDeferring: { [weak self] in
            self?.insertCreatedPlaylist(playlist, songIDs: songIDs)
        }) else { return playlist }
        insertCreatedPlaylist(playlist, songIDs: songIDs, access: access)
        return allPlaylists.first(where: { $0.id == playlist.id }) ?? playlist
    }

    /// `createPlaylist` / `createFolderPlaylist` / `ensurePlaylist` 新建分支共用的
    /// 插入尾巴, 也正是 S2 重放时执行的那一份。
    private func insertCreatedPlaylist(
        _ playlist: Playlist,
        songIDs: [String],
        pendingEntries: [PlaylistPendingEntry] = [],
        access: SmallStateSongAccess = .memory
    ) {
        stageCreatedPlaylist(playlist, songIDs: songIDs, pendingEntries: pendingEntries, access: access)
        commitPlaylistEdits([playlist.id])
    }

    /// 只改内存里的歌单集合, 排序、落盘与通知由 `commitPlaylistEdits` 统一做 ——
    /// 批量导入几十个歌单时也只做一次。
    private func stageCreatedPlaylist(
        _ playlist: Playlist,
        songIDs: [String],
        pendingEntries: [PlaylistPendingEntry],
        access: SmallStateSongAccess = .memory
    ) {
        for entry in pendingEntries { playlistPendingEntries[entry.id] = entry }
        let entries = validUniqueSongIDs(songIDs, access: access)
        allPlaylists.append(playlist)
        playlistSongIDs[playlist.id] = entries
    }

    private func commitPlaylistEdits(_ ids: [String], trigger: StaticString = #function) {
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot(trigger: trigger)
        notifyPlaylistsChanged(ids)
    }

    @discardableResult
    func createFolderPlaylist(
        name: String,
        nodeID: LibraryFolderNodeID,
        cloudAccountID: String?,
        songIDs: [String]
    ) -> Playlist {
        let binding = PlaylistFolderBinding(nodeID: nodeID, cloudAccountID: cloudAccountID)
        if let existing = allPlaylists.first(where: { !$0.isDeleted && $0.folderBinding == binding }) {
            return existing
        }
        // S2: 绑定去重必须在发布后的歌单集合上再判一次, 否则重放会插进第二份。S7c: 歌曲模型放掉之后歌单集合就在内存里, 走下面那条。
        if isPreparing, smallStateWritesWithoutTheModel == nil {
            let playlist = stampedPlaylist(Playlist(name: name, folderBinding: binding))
            _ = deferringUntilReady { [weak self] in
                guard let self,
                      !self.allPlaylists.contains(where: {
                          !$0.isDeleted && $0.folderBinding == binding
                      }) else { return }
                self.insertCreatedPlaylist(playlist, songIDs: songIDs)
            }
            return playlist
        }
        return createPlaylist(name: name, songIDs: songIDs, folderBinding: binding)
    }

    func folderPlaylistBindings(for source: MusicSource) -> [String: PlaylistFolderBinding] {
        allPlaylists.reduce(into: [:]) { result, playlist in
            guard !playlist.isDeleted, let binding = playlist.folderBinding,
                  binding.matches(source: source) else { return }
            result[playlist.id] = binding
        }
    }

    @discardableResult
    func applyFolderPlaylistMemberships(
        _ memberships: [String: [String]],
        expectedBindings: [String: PlaylistFolderBinding],
        previousMemberships: [String: [String]] = [:]
    ) -> Bool {
        // S2: 成员替换要比对发布后的歌单与歌曲, 空库上这个循环什么都匹配不到。S7c: 歌曲模型放掉之后成员在不在只走存在性读法。
        guard let access = songPresenceForSmallState(folderMembershipAskedIDs(memberships, expectedBindings), orDeferring: { [weak self] in
            _ = self?.applyFolderPlaylistMemberships(
                memberships,
                expectedBindings: expectedBindings,
                previousMemberships: previousMemberships
            )
        }) else { return false }
        var changedIDs: [String] = []
        for index in allPlaylists.indices {
            let playlist = allPlaylists[index]
            guard !playlist.isDeleted, let binding = playlist.folderBinding,
                  expectedBindings[playlist.id] == binding,
                  let incoming = memberships[playlist.id] else { continue }
            let entries = validUniqueSongIDs(incoming, access: access)
            guard playlistSongIDs[playlist.id] != entries
                    || previousMemberships[playlist.id].map({ $0 != entries }) == true
                    || pendingPlaylistIdentities[playlist.id]?.isEmpty == false else { continue }
            playlistSongIDs[playlist.id] = entries
            pendingPlaylistIdentities[playlist.id] = nil
            allPlaylists[index] = stampedPlaylist(playlist)
            changedIDs.append(playlist.id)
        }
        guard !changedIDs.isEmpty else { return false }
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged(changedIDs)
        return true
    }

    /// 用固定 ID 创建/取回 playlist ── 给"系统级"歌单 (Apple Music 资料库
    /// 镜像等) 用, 保证多端同步 + 重启后映射稳定, 不会重复创建。
    /// 镜像歌单的可见性由 suppression 独立控制；本地歌单若已删除，只能走显式恢复。
    @discardableResult
    func ensurePlaylist(id: String, name: String) -> Playlist {
        // S2: 空库上必然落到"新建"分支。排队时保留同一个 playlist 值,
        // 重放时若存储里已经有这一行, 就改走正常的改名 / 取消删除路径。
        // (歌曲模型放掉之后歌单集合就在内存里, 不排队, 走下面正常的那条路。)
        if isPreparing, smallStateWritesWithoutTheModel == nil {
            let playlist = MirrorPlaylistIdentity.isMirrorPlaylist(id)
                ? Playlist(id: id, name: name)
                : stampedPlaylist(Playlist(id: id, name: name))
            _ = deferringUntilReady { [weak self] in
                guard let self else { return }
                if self.allPlaylists.contains(where: { $0.id == id }) {
                    _ = self.ensurePlaylist(id: id, name: name)
                } else {
                    self.insertCreatedPlaylist(playlist, songIDs: [])
                }
            }
            return playlist
        }
        if let idx = allPlaylists.firstIndex(where: { $0.id == id }) {
            var p = allPlaylists[idx]
            let isMirror = MirrorPlaylistIdentity.isMirrorPlaylist(id)
            if p.isDeleted && !isMirror { return p }
            var changed = false
            if p.isDeleted { p.isDeleted = false; p.deletedAt = nil; changed = true }
            if p.name != name { p.name = name; changed = true }
            if changed {
                if isMirror {
                    p.updatedAt = Date()
                } else {
                    p = stampedPlaylist(p)
                }
                allPlaylists[idx] = p
                sortPlaylists()
                persistPlaylistDurabilityLedger()
                persistSnapshot(after: Self.snapshotDelay(forPlaylistID: id))
                notifyPlaylistsChanged([id])
            }
            return p
        }
        let playlist = MirrorPlaylistIdentity.isMirrorPlaylist(id)
            ? Playlist(id: id, name: name)
            : stampedPlaylist(Playlist(id: id, name: name))
        allPlaylists.append(playlist)
        playlistSongIDs[playlist.id] = []
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot(after: Self.snapshotDelay(forPlaylistID: playlist.id))
        notifyPlaylistsChanged([playlist.id])
        return playlist
    }

    /// 能不能改名:自己建的歌单才行。镜像歌单的名字跟着音乐服务器、Apple Music,文件夹歌单跟着文件夹名,
    /// 「我喜欢」「不喜欢」是固定的。
    nonisolated static func allowsRename(_ playlist: Playlist) -> Bool {
        !playlist.isDeleted
            && playlist.folderBinding == nil
            && !MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id)
            && playlist.id != likedSongsPlaylistID
            && !recordPlaylistIDs.contains(playlist.id)
    }

    /// 给自己建的歌单改名(Apple TV 上也能改,看板 PRIM-35)。曲目和顺序不动;照常记一次版本,
    /// 其他设备经 iCloud 同步过去。名字去掉首尾空白后为空、或不允许改名时什么也不做。
    @discardableResult
    func renamePlaylist(id: String, to rawName: String) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return false }
        // S2: 要改的是发布后的那一行。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.renamePlaylist(id: id, to: name)
        }) { return true }
        guard let index = allPlaylists.firstIndex(where: { $0.id == id }),
              Self.allowsRename(allPlaylists[index]) else { return false }
        guard allPlaylists[index].name != name else { return true }
        var playlist = allPlaylists[index]
        playlist.name = name
        allPlaylists[index] = stampedPlaylist(playlist)
        commitPlaylistEdits([id])
        return true
    }

    @discardableResult
    func updatePlaylistDescription(id: String, description: String, fromServer: Bool = false) -> Bool {
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.updatePlaylistDescription(id: id, description: description, fromServer: fromServer)
        }) { return true }
        guard let index = allPlaylists.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return false }
        let isMirror = MirrorPlaylistIdentity.isMirrorPlaylist(id)
        guard fromServer ? isMirror : Self.allowsRename(allPlaylists[index]) else { return false }
        let text = PlaylistDescriptionPolicy.normalized(description)
        guard allPlaylists[index].descriptionText != text else { return true }
        var playlist = allPlaylists[index]
        playlist.descriptionText = text
        if isMirror {
            playlist.updatedAt = Date()
            allPlaylists[index] = playlist
            persistSnapshot(after: Self.mirrorPlaylistSnapshotDelay)
            notifyPlaylistsChanged([id])
        } else {
            allPlaylists[index] = stampedPlaylist(playlist)
            commitPlaylistEdits([id])
        }
        return true
    }

    /// 整体替换普通用户歌单（例如手动重排或把当前队列另存为歌单）。镜像歌单
    /// 必须走 `replaceMirrorPlaylistSongs`，防止任一遗漏的 UI 入口改写只读镜像。
    func replacePlaylistSongs(playlistID: String, songIDs: [String]) {
        // S2: 下面的 guard 读的是发布后才存在的歌单行。
        // 歌曲模型放掉之后:「我喜欢」的整份替换要把本地播客单集分出去,哪些是问目录的类别那一列(S7c,`likedReplacementAccess`);答不了照旧等模型。
        let waitsForTheModel: @MainActor () -> Void = { [weak self] in
            self?.replacePlaylistSongs(playlistID: playlistID, songIDs: songIDs)
        }
        let access: SmallStateSongAccess
        if playlistID == Self.likedSongsPlaylistID {
            guard let found = likedReplacementAccess(songIDs, orDeferring: waitsForTheModel) else { return }
            access = found
        } else {
            guard let found = songPresenceForSmallState(songIDs, orDeferring: waitsForTheModel) else { return }
            access = found
        }
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              let playlist = allPlaylists.first(where: { $0.id == playlistID }),
              !playlist.isDeleted, playlist.allowsManualSongMembership
        else { return }
        var songIDs = songIDs
        if playlistID == Self.likedSongsPlaylistID, let isLocalPodcast = likedReplacementPodcastTest(access) {
            // 「我喜欢」页上不列本地播客单集,重排时它们不算被删掉。
            // 模型在内存里时按书架表(`localPodcastBookIDs`)判,与以前相同;放掉之后按目录的类别那一列判(S7c)。
            songIDs = LikedSongsPodcastSplitPolicy.replacement(
                songIDs,
                keeping: playlistSongIDs[playlistID] ?? []
            ) { isLocalPodcast($0) }
        }
        replacePlaylistSongsUnchecked(playlistID: playlistID, songIDs: songIDs, access: access)
    }

    /// 置顶(#412):这几首记成歌单的置顶,按它们在歌单里的先后排在原有置顶的前面。成员先后
    /// 不动 —— 任何排序下置顶的都在最上面,取消置顶就回到原位,「添加日期」也还是原来的先后。
    /// 镜像与文件夹歌单的顺序跟着来源走,不能置顶。返回置顶有没有变。
    @discardableResult
    func pinSongs(_ songIDs: [String], inPlaylist playlistID: String) -> Bool {
        // S2: 歌单行要等发布之后才在库里。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.pinSongs(songIDs, inPlaylist: playlistID)
        }) { return false }
        guard let index = editableUserPlaylistIndex(playlistID) else { return false }
        return writeUserPlaylistOrder(
            playlistSongIDs[playlistID] ?? [],
            pinned: PlaylistPinnedSongsPolicy.pinning(
                songIDs,
                pinned: allPlaylists[index].pinnedSongIDs,
                memberIDs: playlistSongIDs[playlistID] ?? []
            ),
            playlistID: playlistID
        )
    }

    /// 取消置顶:歌回到它在所选排序里的位置(成员先后从没动过)。返回置顶有没有变。
    @discardableResult
    func unpinSongs(_ songIDs: [String], inPlaylist playlistID: String) -> Bool {
        // S2: 同上。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.unpinSongs(songIDs, inPlaylist: playlistID)
        }) { return false }
        guard let index = editableUserPlaylistIndex(playlistID) else { return false }
        return writeUserPlaylistOrder(
            playlistSongIDs[playlistID] ?? [],
            pinned: PlaylistPinnedSongsPolicy.unpinning(songIDs, pinned: allPlaylists[index].pinnedSongIDs),
            playlistID: playlistID
        )
    }

    /// 重排面板「完成」。面板只列看得见的歌:排好的顺序填回它们原来占的位置,
    /// 置灰占位、停用源里的歌和「我喜欢」里的本地节目原位留着,不会因为一次重排就没了。
    /// 置顶的歌始终在最上面: 面板里只能换它们彼此的先后, 成员表只按没置顶的重排,
    /// 置顶的留在原位, 以后取消置顶还回得去。
    func reorderPlaylistSongs(playlistID: String, listedOrder songIDs: [String]) {
        // S2: 同上。
        if deferringSmallStateMutation({ [weak self] in
            self?.reorderPlaylistSongs(playlistID: playlistID, listedOrder: songIDs)
        }) { return }
        let pinned = editableUserPlaylistIndex(playlistID).map { allPlaylists[$0].pinnedSongIDs } ?? []
        writeUserPlaylistOrder(
            PlaylistMemberOrderPolicy.reordered(
                playlistSongIDs[playlistID] ?? [],
                listedOrder: PlaylistPinnedSongsPolicy.unpinnedListedOrder(songIDs, pinned: pinned)
            ),
            pinned: PlaylistPinnedSongsPolicy.reordered(pinned, listedOrder: songIDs),
            playlistID: playlistID
        )
    }

    private func editableUserPlaylistIndex(_ playlistID: String) -> Int? {
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              let index = allPlaylists.firstIndex(where: { $0.id == playlistID }),
              !allPlaylists[index].isDeleted,
              allPlaylists[index].allowsManualSongMembership else { return nil }
        return index
    }

    /// 只换先后、不增减成员的写入(成员先后与置顶)。不经 `replacePlaylistSongsUnchecked`:
    /// 那里按曲库滤一遍,置灰占位会被当成悬空 id 滤掉。
    @discardableResult
    private func writeUserPlaylistOrder(_ orderedIDs: [String], pinned: [String]? = nil, playlistID: String) -> Bool {
        guard let index = editableUserPlaylistIndex(playlistID) else { return false }
        let ordersChanged = (playlistSongIDs[playlistID] ?? []) != orderedIDs
        let pinsChanged = pinned.map { $0 != allPlaylists[index].pinnedSongIDs } ?? false
        guard ordersChanged || pinsChanged else { return false }
        var playlist = allPlaylists[index]
        if let pinned, pinsChanged { playlist.pinnedSongIDs = pinned }
        allPlaylists[index] = stampedPlaylist(playlist)
        // 只换了置顶时成员表也重新赋一次: 按成员表算的列表、首数缓存跟着作废, 读成员表的视图跟着刷新。
        playlistSongIDs[playlistID] = orderedIDs
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged([playlistID])
        return true
    }

    /// 用外部源的权威快照覆盖镜像歌单。不存在的 songID 会被静默忽略，避免
    /// 同步结果比歌曲写库稍晚时留下悬空引用。
    func replaceMirrorPlaylistSongs(
        playlistID: String,
        songIDs: [String],
        coverArtPath: String?,
        pendingEntries: [PlaylistPendingEntry] = [],
        preservingExistingSongs: Bool = false
    ) {
        // S2: 同上, 镜像歌单与它的歌曲都要等发布之后才在库里。
        // AM-a: 歌曲模型放掉之后(小状态落得了盘、前面没有排着的突变)不排队:成员在不在曲库里由目录答;
        // 与现在一模一样的一份(资料库刷新的常态)连目录都不读。带置灰占位的(要排认领)照旧排队。
        let work: @MainActor () -> Void = { [weak self] in
            self?.replaceMirrorPlaylistSongs(
                playlistID: playlistID,
                songIDs: songIDs,
                coverArtPath: coverArtPath,
                pendingEntries: pendingEntries,
                preservingExistingSongs: preservingExistingSongs
            )
        }
        let access: SmallStateSongAccess
        if pendingEntries.isEmpty, smallStateWritesWithoutTheModel != nil {
            if mirrorPlaylistReplacementChangesNothing(
                playlistID: playlistID, songIDs: songIDs, coverArtPath: coverArtPath,
                preservingExistingSongs: preservingExistingSongs
            ) { return }
            let asked = songIDs + (preservingExistingSongs ? playlistSongIDs[playlistID] ?? [] : [])
            guard let resolved = songPresenceForSmallState(asked, orDeferring: work) else { return }
            access = resolved
        } else {
            if deferringUntilReady(work) { return }
            access = .memory
        }
        guard MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              allPlaylists.contains(where: { $0.id == playlistID && !$0.isDeleted }) else { return }
        let previousPending = playlistPendingEntries
        for var entry in pendingEntries {
            if let previous = previousPending[entry.id] {
                entry.createdAt = previous.createdAt
                if entry.title.isEmpty { entry.title = previous.title }
                if entry.artists.isEmpty { entry.artists = previous.artists }
                if entry.album == nil { entry.album = previous.album }
                if entry.duration == nil { entry.duration = previous.duration }
            }
            playlistPendingEntries[entry.id] = entry
        }
        var members = songIDs
        if preservingExistingSongs {
            var seen = Set(members)
            for id in playlistSongIDs[playlistID] ?? [] where librarySongIsStored(id, access) {
                if seen.insert(id).inserted { members.append(id) }
            }
        }
        replacePlaylistSongsUnchecked(
            playlistID: playlistID,
            songIDs: members,
            mirrorCoverArtPath: coverArtPath,
            replacesCoverArtPath: true,
            allowsPendingEntries: true,
            access: access
        )
        playlistPendingEntries = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        if playlistPendingEntries != previousPending {
            persistSnapshot(after: Self.snapshotDelay(forPlaylistID: playlistID))
        }
        if !pendingEntries.isEmpty { schedulePlaylistPendingResolution() }
    }

    /// AM-a:不带占位的这一次替换落地之后什么都不会变(同 `replaceMirrorPlaylistSongs` 走到底的结果),不读目录就答得出:
    /// 交来的成员与现在逐位相同、封面相同,歌单成员的核对还作数(于是现在的每个成员不是在曲库里就是置灰占位,
    /// 筛下来还是这一份),这张歌单没有等认领的身份,也没有没人引用、会被顺手清掉的占位。答不出(false)不等于会变。
    private func mirrorPlaylistReplacementChangesNothing(
        playlistID: String, songIDs: [String], coverArtPath: String?, preservingExistingSongs: Bool
    ) -> Bool {
        guard !preservingExistingSongs, MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              let playlist = allPlaylists.first(where: { $0.id == playlistID && !$0.isDeleted }),
              playlistSongIDs[playlistID] == songIDs,
              pendingPlaylistIdentities[playlistID]?.isEmpty ?? true,
              playlistCleanupIsVerified,
              // 核对认得出本机移除后保留着的行,替换只认曲库里的:有这样的成员就不是同一份。
              deviceLocalExcludedSongsByID.isEmpty || !songIDs.contains(where: { deviceLocalExcludedSongsByID[$0] != nil })
        else { return false }
        let cover = normalizedArtworkReference(coverArtPath)
        guard playlist.coverArtPath == cover, playlist.hasDedicatedCoverArt == (cover != nil) else { return false }
        return Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs) == playlistPendingEntries
    }

    /// 服务器歌单换先后(#449): 写服务器之前先按新先后显示, 服务器确认后由回读的明细落地;
    /// 没写成时调用方再用它换回原来的先后。只换先后: 镜像眼下的成员不是 `expected`(期间同步
    /// 换过)、或两份不是同一批成员时什么都不动, 返回 false。
    @discardableResult
    func reorderMirrorPlaylistSongs(playlistID: String, from expected: [String], to orderedIDs: [String]) -> Bool {
        guard MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              let index = allPlaylists.firstIndex(where: { $0.id == playlistID && !$0.isDeleted }),
              expected != orderedIDs, playlistSongIDs[playlistID] == expected,
              ServerPlaylistReorderPolicy.isPermutation(orderedIDs, of: expected) else { return false }
        playlistSongIDs[playlistID] = orderedIDs
        allPlaylists[index].updatedAt = Date()
        sortPlaylists()
        persistSnapshot(after: Self.snapshotDelay(forPlaylistID: playlistID))
        notifyPlaylistsChanged([playlistID])
        return true
    }

    private func replacePlaylistSongsUnchecked(
        playlistID: String,
        songIDs: [String],
        mirrorCoverArtPath: String? = nil,
        replacesCoverArtPath: Bool = false,
        allowsPendingEntries: Bool = false,
        access: SmallStateSongAccess = .memory
    ) {
        guard let idx = allPlaylists.firstIndex(where: { $0.id == playlistID }) else { return }
        let kept = songIDs.filter {
            librarySongIsStored($0, access) || (allowsPendingEntries && playlistPendingEntries[$0] != nil)
        }
        let normalizedCoverArtPath = replacesCoverArtPath
            ? normalizedArtworkReference(mirrorCoverArtPath)
            : allPlaylists[idx].coverArtPath
        let hasDedicatedCoverArt = replacesCoverArtPath
            ? normalizedCoverArtPath != nil
            : allPlaylists[idx].hasDedicatedCoverArt
        guard playlistSongIDs[playlistID] != kept
                || allPlaylists[idx].coverArtPath != normalizedCoverArtPath
                || allPlaylists[idx].hasDedicatedCoverArt != hasDedicatedCoverArt else {
            return
        }
        playlistSongIDs[playlistID] = kept
        allPlaylists[idx].updatedAt = Date()
        if replacesCoverArtPath {
            allPlaylists[idx].coverArtPath = normalizedCoverArtPath
            allPlaylists[idx].hasDedicatedCoverArt = hasDedicatedCoverArt
        }
        if !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID) {
            allPlaylists[idx] = stampedPlaylist(allPlaylists[idx])
            persistPlaylistDurabilityLedger()
        }
        sortPlaylists()
        persistSnapshot(after: Self.snapshotDelay(forPlaylistID: playlistID))
        notifyPlaylistsChanged([playlistID])
    }

    /// Refresh a source-owned mirror cover without replacing its membership.
    /// Used when a remote playlist's artwork arrives even though its tracks are
    /// temporarily unresolved on this device.
    func updateMirrorPlaylistArtwork(
        playlistID: String,
        coverArtPath: String?,
        forceRefresh: Bool = false
    ) {
        // S2: 封面刷新落在发布后的镜像歌单行上。
        if deferringSmallStateMutation({ [weak self] in
            self?.updateMirrorPlaylistArtwork(
                playlistID: playlistID,
                coverArtPath: coverArtPath,
                forceRefresh: forceRefresh
            )
        }) { return }
        guard MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              let index = allPlaylists.firstIndex(where: { $0.id == playlistID }) else { return }
        let normalized = normalizedArtworkReference(coverArtPath)
        guard allPlaylists[index].coverArtPath != normalized
                || allPlaylists[index].hasDedicatedCoverArt != (normalized != nil) else {
            if forceRefresh { notifyPlaylistsChanged([playlistID]) }
            return
        }
        allPlaylists[index].coverArtPath = normalized
        allPlaylists[index].hasDedicatedCoverArt = normalized != nil
        allPlaylists[index].updatedAt = Date()
        sortPlaylists()
        persistSnapshot(after: Self.mirrorPlaylistSnapshotDelay)
        notifyPlaylistsChanged([playlistID])
    }

    private func normalizedArtworkReference(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Soft-delete: mark `isDeleted = true`, propagated to other devices as
    /// an update so the recycle bin converges.
    func deletePlaylist(id: String) {
        deletePlaylists(ids: [id])
    }

    /// Soft-delete several playlists with one snapshot write and one CloudKit
    /// change notification. Calling `deletePlaylist` in a selection loop makes
    /// a nominal batch operation perform a full persistence pass per row.
    func deletePlaylists(ids: Set<String>) {
        deletePlaylists(ids: ids, hideMirrors: false)
    }

    func removePlaylistsFromLibrary(ids: Set<String>) {
        deletePlaylists(ids: ids.subtracting([Self.likedSongsPlaylistID]), hideMirrors: true)
    }

    private func deletePlaylists(ids: Set<String>, hideMirrors: Bool) {
        // S2: 软删除要打在发布后的歌单行上 (`deletePlaylist(id:)` 也走这里)。
        if deferringSmallStateMutation({ [weak self] in self?.deletePlaylists(ids: ids, hideMirrors: hideMirrors) }) { return }
        guard !ids.isEmpty else { return }
        var changedIDs: [String] = []
        var originals: [String: Playlist] = [:]
        let originalSuppressions = mirrorPlaylistSuppressions
        changedIDs.reserveCapacity(ids.count)
        for index in allPlaylists.indices where ids.contains(allPlaylists[index].id) {
            guard !allPlaylists[index].isDeleted else { continue }
            let playlist = allPlaylists[index]
            if MirrorPlaylistIdentity.isMirrorPlaylist(playlist.id) {
                if hideMirrors, let key = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id),
                   mirrorPlaylistSuppressions[keyID(key)] == nil {
                    mirrorPlaylistSuppressions[keyID(key)] = MirrorPlaylistSuppression(
                        key: key, playlistID: playlist.id, displayName: playlist.name
                    )
                }
                continue
            }
            originals[allPlaylists[index].id] = allPlaylists[index]
            allPlaylists[index] = stampedPlaylist(allPlaylists[index], deleting: true)
            changedIDs.append(allPlaylists[index].id)
        }
        let hiddenChanged = mirrorPlaylistSuppressions != originalSuppressions
        guard !changedIDs.isEmpty || hiddenChanged else { return }
        guard persistPlaylistDurabilityLedger() else {
            mirrorPlaylistSuppressions = originalSuppressions
            for index in allPlaylists.indices {
                if let original = originals[allPlaylists[index].id] {
                    allPlaylists[index] = original
                }
            }
            return
        }
        persistSnapshot()
        if changedIDs.isEmpty {
            playlistCollectionRevision &+= 1
        } else {
            notifyPlaylistsChanged(changedIDs)
        }
    }

    /// Restore a soft-deleted playlist (e.g. from the Recently Deleted view).
    func restorePlaylist(id: String) {
        // S2: 恢复的目标行要等发布之后才存在。
        if deferringSmallStateMutation({ [weak self] in self?.restorePlaylist(id: id) }) { return }
        guard let index = allPlaylists.firstIndex(where: { $0.id == id }),
              allPlaylists[index].isDeleted,
              !allPlaylists[index].isPurged,
              let deleteOperationID = allPlaylists[index].deleteOperationID else { return }
        let original = allPlaylists[index]
        allPlaylists[index] = stampedPlaylist(
            allPlaylists[index],
            restoringDeleteOperationID: deleteOperationID
        )
        guard persistPlaylistDurabilityLedger() else {
            allPlaylists[index] = original
            return
        }
        persistSnapshot()
        notifyPlaylistsChanged([id])
    }

    /// Compact a deleted playlist without dropping its tombstone. Membership
    /// is removed, while the record remains syncable for long-offline devices.
    func permanentlyDeletePlaylist(id: String) {
        permanentlyDeletePlaylists(ids: [id])
    }

    /// Compact several deleted playlists with the same tombstone semantics as
    /// the single-item action, but only one durability and snapshot write.
    func permanentlyDeletePlaylists(ids: Set<String>) {
        // S2: 彻底删除同样要落在发布后的歌单集合上
        // (`permanentlyDeletePlaylist(id:)` / `prunePlaylists(deletedBefore:)`
        // 都汇到这里)。
        if deferringSmallStateMutation({ [weak self] in
            self?.permanentlyDeletePlaylists(ids: ids)
        }) { return }
        // 已经清除过的墓碑不再重清: 重清会推进版本、整库落盘并同步给所有设备。
        let targetIDs = Set(allPlaylists.lazy.filter {
            ids.contains($0.id) && $0.isDeleted && !$0.isPurged
        }.map(\.id))
        guard !targetIDs.isEmpty else { return }

        let originalPlaylists = allPlaylists
        let originalSongIDs = playlistSongIDs
        let originalPending = pendingPlaylistIdentities
        for index in allPlaylists.indices where targetIDs.contains(allPlaylists[index].id) {
            allPlaylists[index] = stampedPlaylist(allPlaylists[index], purging: true)
            playlistSongIDs[allPlaylists[index].id] = nil
            pendingPlaylistIdentities[allPlaylists[index].id] = nil
        }
        guard persistPlaylistDurabilityLedger() else {
            allPlaylists = originalPlaylists
            playlistSongIDs = originalSongIDs
            pendingPlaylistIdentities = originalPending
            return
        }
        persistSnapshot()
        notifyPlaylistsChanged(Array(targetIDs))
    }

    /// Sweep playlists whose `deletedAt` is older than `threshold` and remove
    /// them for good. Called on launch with a 30-day threshold.
    func prunePlaylists(deletedBefore threshold: Date) {
        // S2: 回收站清理要扫发布后的歌单集合。
        if deferringSmallStateMutation({ [weak self] in
            self?.prunePlaylists(deletedBefore: threshold)
        }) { return }
        // 清除后墓碑会留下(`isPurged`), 它的 deletedAt 永远早于阈值; 不排除它们,
        // 每次启动都会把同一批墓碑重清一遍、整库落盘再推给所有设备。
        // 「不喜欢」这类记录清除后成员全丢、墓碑也恢复不了,之后的标记一条都落不下:不随回收站清理。
        let toPrune = allPlaylists.filter {
            $0.isDeleted && !$0.isPurged && ($0.deletedAt ?? .distantFuture) < threshold
                && !Self.recordPlaylistIDs.contains($0.id)
        }
        guard !toPrune.isEmpty else { return }
        for playlist in toPrune {
            permanentlyDeletePlaylist(id: playlist.id)
        }
    }

    /// Permanently remove generated playlists that mirror an external source and
    /// are no longer part of that source's latest authoritative snapshot.
    func prunePlaylists(withIDPrefix prefix: String, keepingIDs: Set<String>) {
        prunePlaylists(withIDPrefixes: [prefix], keepingIDs: keepingIDs)
    }

    /// 删除源时一次清掉该批源产生的服务端歌单镜像。即使源里已经没有歌曲，
    /// 镜像本身也仍需删除，不能留下永远不会再同步的空歌单。
    func pruneServerPlaylistMirrors(forSourceIDs sourceIDs: Set<String>) {
        let prefixes = Set(sourceIDs.map {
            ServerPlaylistIdentity.playlistIDPrefix(sourceID: $0)
        })
        prunePlaylists(withIDPrefixes: prefixes, keepingIDs: [])
        for sourceID in sourceIDs {
            CollectionOnlySongStore.shared.replace([], forSourceID: sourceID)
        }
    }

    /// 只在服务端歌单里出现、曲库走查里没有的歌(飞牛音乐扩展这类插件塞进歌单的在线歌曲)入库。
    /// 先登记成「仅歌单」再加歌: 加歌触发的那次重建就把它们留在歌单、搜索和播放里, 不进
    /// 歌曲 / 专辑 / 艺人列表。库里已有的行不动, 扫描入库的歌不会因此变成仅歌单。
    func admitCollectionOnlySongs(
        _ incoming: [Song],
        sourceID: String,
        indexMaintenance: LibraryMaintenanceDisposition
    ) {
        // 交来的一首都没有:哪条路都什么也不做(排着也是重放一次空操作)。
        guard incoming.contains(where: { $0.sourceID == sourceID }) else { return }
        let work: @MainActor () -> Void = { [weak self] in
            self?.admitCollectionOnlySongs(incoming, sourceID: sourceID, indexMaintenance: indexMaintenance)
        }
        // AM-a: 歌曲模型放掉之后(小状态落得了盘、前面没有排着的突变)先由目录答「哪些还不在曲库里」:都在就什么都
        // 不做,不排队;有新的(要 `addSongs`)时 S7a 起由 `addSongs` 按 id 当场落地,此刻落不了才排队等模型。别的时候与以前相同:要排就先排。
        let access: SmallStateSongAccess
        if smallStateWritesWithoutTheModel != nil {
            guard let resolved = songPresenceForSmallState(incoming.map(\.id), orDeferring: work) else { return }
            access = resolved
        } else {
            if deferringUntilReady(work) { return }
            access = .memory
        }
        var admittedIDs = Set<String>()
        let fresh = incoming.filter {
            $0.sourceID == sourceID && !librarySongIsStored($0.id, access) && admittedIDs.insert($0.id).inserted
        }
        guard !fresh.isEmpty else { return }
        if access.isOutsideTheModel, !appliesIncomingSongsWithoutTheModel {
            _ = deferringUntilReady(work)
            return
        }
        let store = CollectionOnlySongStore.shared
        store.replace(store.songIDs(forSourceID: sourceID).union(admittedIDs), forSourceID: sourceID)
        addSongs(
            fresh,
            affectedSourceIDs: [sourceID],
            notifyRemovals: false,
            pruneMissingSongs: false,
            indexMaintenance: indexMaintenance
        )
    }

    func releaseUnreferencedCollectionOnlySongs(sourceID: String) {
        let work: @MainActor () -> Void = { [weak self] in self?.releaseUnreferencedCollectionOnlySongs(sourceID: sourceID) }
        if smallStateWritesWithoutTheModel == nil, deferringUntilReady(work) { return }
        let store = CollectionOnlySongStore.shared
        let tracked = store.songIDs(forSourceID: sourceID)
        guard !tracked.isEmpty else { return }
        var retained = tracked.intersection(playbackQueueSongIDsProvider?() ?? [])
        for members in playlistSongIDs.values {
            for id in members where tracked.contains(id) { retained.insert(id) }
        }
        let released = tracked.subtracting(retained)
        guard !released.isEmpty else { return }
        if releasingCollectionOnlySongsWithoutTheModel(released, retained: retained, sourceID: sourceID) { return }
        if deferringUntilReady(work) { return }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            _ = releasingCollectionOnlySongsWithoutTheModel(released, retained: retained, sourceID: sourceID)
        }
    }

    func pruneAppleMusicMirrorPlaylists() {
        // S2: 镜像歌单与隐藏表都要等发布之后才在集合里。
        if deferringSmallStateMutation({ [weak self] in
            self?.pruneAppleMusicMirrorPlaylists()
        }) { return }
        let staleIDs = AppleMusicSourcePolicy.mirrorPlaylistIDs(in: allPlaylists.map(\.id))
        let staleSuppressionIDs = mirrorPlaylistSuppressions
            .filter { $0.value.key.sourceID == AppleMusicSourcePolicy.sourceID }
            .map(\.key)
        guard !staleIDs.isEmpty || !staleSuppressionIDs.isEmpty else { return }

        allPlaylists.removeAll { staleIDs.contains($0.id) }
        for id in staleIDs {
            playlistSongIDs[id] = nil
            pendingPlaylistIdentities[id] = nil
        }
        if !staleSuppressionIDs.isEmpty {
            let previous = mirrorPlaylistSuppressions
            for id in staleSuppressionIDs {
                mirrorPlaylistSuppressions[id] = nil
            }
            if !persistPlaylistDurabilityLedger() {
                mirrorPlaylistSuppressions = previous
            }
        }
        sortPlaylists()
        persistSnapshot()
        for id in staleIDs {
            notifyPlaylistDeleted(id)
        }
    }

    private func prunePlaylists(withIDPrefixes prefixes: Set<String>, keepingIDs: Set<String>) {
        guard !prefixes.isEmpty else { return }
        // S2: `prunePlaylists(withIDPrefix:)` 与 `pruneServerPlaylistMirrors` 共用
        // 这里; 镜像歌单要等发布之后才在集合里。
        if deferringSmallStateMutation({ [weak self] in
            self?.prunePlaylists(withIDPrefixes: prefixes, keepingIDs: keepingIDs)
        }) { return }
        let staleIDs = allPlaylists
            .filter { playlist in
                !keepingIDs.contains(playlist.id)
                    && prefixes.contains(where: { playlist.id.hasPrefix($0) })
            }
            .map(\.id)
        guard !staleIDs.isEmpty else { return }

        let staleIDSet = Set(staleIDs)
        allPlaylists.removeAll { staleIDSet.contains($0.id) }
        for id in staleIDs {
            playlistSongIDs[id] = nil
            pendingPlaylistIdentities[id] = nil
        }
        sortPlaylists()
        persistSnapshot()
        for id in staleIDs {
            notifyPlaylistDeleted(id)
        }
    }

    /// 用户拖出来的歌单顺序。位次写进歌单本身(跟着 iCloud 走),所以另一台
    /// 设备也是同一个顺序;`updatedAt` 保持不动 —— 排一次序不该把每个歌单的
    /// "最近更新"时间都改掉,顺序由 `sortOrder` 说了算。
    func reorderPlaylists(_ orderedIDs: [String]) {
        // S2: 歌单集合要等发布之后才在手上。
        if deferringSmallStateMutation({ [weak self] in self?.reorderPlaylists(orderedIDs) }) { return }
        let known = Set(allPlaylists.lazy.filter { !$0.isDeleted }.map(\.id))
        let targetIDs = orderedIDs.filter { known.contains($0) }
        guard !targetIDs.isEmpty else { return }
        // 只比对这一批被重排的歌单:调用方传的是它自己列表里那一部分
        // (「我喜欢」这类不在列表里的歌单不参与), 拿全表比会永远判成"变了"。
        let targetSet = Set(targetIDs)
        guard PlaylistManualOrderPolicy.orderChanged(
            currentOrderedIDs: allPlaylists.filter { targetSet.contains($0.id) }.map(\.id),
            newOrderedIDs: targetIDs,
            currentSortOrders: Dictionary(
                allPlaylists.map { ($0.id, $0.sortOrder) },
                uniquingKeysWith: { current, _ in current }
            )
        ) else { return }

        let sortOrders = PlaylistManualOrderPolicy.sortOrders(forOrderedIDs: targetIDs)
        var changedIDs: [String] = []
        for index in allPlaylists.indices {
            guard let sortOrder = sortOrders[allPlaylists[index].id],
                  allPlaylists[index].sortOrder != sortOrder else { continue }
            allPlaylists[index].sortOrder = sortOrder
            // 只推进逻辑版本, 不动 updatedAt —— 跨设备和解看的是 syncRevision。
            allPlaylists[index].syncRevision = max(0, allPlaylists[index].syncRevision) + 1
            allPlaylists[index].syncWriterID = playlistSyncWriterID
            allPlaylists[index].syncOperationID = UUID().uuidString
            changedIDs.append(allPlaylists[index].id)
        }
        guard !changedIDs.isEmpty else { return }
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged(changedIDs)
    }

    // MARK: - Smart Playlists

    /// 创建 / 更新一份智能歌单。Caller 自己构造 SmartPlaylist (含 rules), 这里
    /// 只负责存进 allSmartPlaylists 并刷新 updatedAt + 触发同步。
    func saveSmartPlaylist(_ smart: SmartPlaylist) {
        // S2: 智能歌单集合在发布时被存储里的值整体覆盖。
        if deferringSmallStateMutation({ [weak self] in self?.saveSmartPlaylist(smart) }) { return }
        var stored = smart
        stored.updatedAt = Date()
        if let idx = allSmartPlaylists.firstIndex(where: { $0.id == smart.id }) {
            allSmartPlaylists[idx] = stored
        } else {
            allSmartPlaylists.append(stored)
        }
        sortSmartPlaylists()
        persistSnapshot()
        notifySmartPlaylistsChanged([stored.id])
    }

    /// Soft-delete: 跟 Playlist 一致, mark deleted 并保留 30 天给 CloudKit
    /// 多设备收敛时间窗。
    func deleteSmartPlaylist(id: String) {
        // S2: 目标行要等发布之后才在集合里。
        if deferringSmallStateMutation({ [weak self] in self?.deleteSmartPlaylist(id: id) }) { return }
        guard let idx = allSmartPlaylists.firstIndex(where: { $0.id == id }) else { return }
        allSmartPlaylists[idx].isDeleted = true
        allSmartPlaylists[idx].deletedAt = Date()
        allSmartPlaylists[idx].updatedAt = Date()
        persistSnapshot()
        notifySmartPlaylistsChanged([id])
    }

    func restoreSmartPlaylist(id: String) {
        // S2: 同上。
        if deferringSmallStateMutation({ [weak self] in self?.restoreSmartPlaylist(id: id) }) { return }
        guard let idx = allSmartPlaylists.firstIndex(where: { $0.id == id }) else { return }
        allSmartPlaylists[idx].isDeleted = false
        allSmartPlaylists[idx].deletedAt = nil
        allSmartPlaylists[idx].updatedAt = Date()
        persistSnapshot()
        notifySmartPlaylistsChanged([id])
    }

    func permanentlyDeleteSmartPlaylist(id: String) {
        permanentlyDeleteSmartPlaylists(ids: [id])
    }

    func permanentlyDeleteSmartPlaylists(ids: Set<String>) {
        // S2: `permanentlyDeleteSmartPlaylist(id:)` / `pruneSmartPlaylists` 都汇到这里。
        if deferringSmallStateMutation({ [weak self] in
            self?.permanentlyDeleteSmartPlaylists(ids: ids)
        }) { return }
        let targetIDs = Set(allSmartPlaylists.lazy.filter {
            ids.contains($0.id)
        }.map(\.id))
        guard !targetIDs.isEmpty else { return }
        allSmartPlaylists.removeAll { targetIDs.contains($0.id) }
        persistSnapshot()
        for id in targetIDs {
            notifySmartPlaylistDeleted(id)
        }
    }

    func pruneSmartPlaylists(deletedBefore threshold: Date) {
        // S2: 清理要扫发布后的智能歌单集合。
        if deferringSmallStateMutation({ [weak self] in
            self?.pruneSmartPlaylists(deletedBefore: threshold)
        }) { return }
        let toPrune = allSmartPlaylists.filter { $0.isDeleted && ($0.deletedAt ?? .distantFuture) < threshold }
        guard !toPrune.isEmpty else { return }
        for smart in toPrune {
            permanentlyDeleteSmartPlaylist(id: smart.id)
        }
    }

    private func sortSmartPlaylists() {
        allSmartPlaylists.sort { $0.updatedAt > $1.updatedAt }
    }

    func add(songID: String, toPlaylist playlistID: String) {
        add(songIDs: [songID], toPlaylist: playlistID)
    }

    /// Batch playlist insertion. Input order is retained, missing songs and
    /// duplicate IDs are ignored exactly as repeated calls to `add` did, but
    /// the playlist is published and persisted only once.
    func add(songIDs: [String], toPlaylist playlistID: String) {
        add(
            songIDs: songIDs,
            toPlaylist: playlistID,
            propagatesLikedMutation: true
        )
    }

    private func add(
        songIDs: [String],
        toPlaylist playlistID: String,
        propagatesLikedMutation: Bool
    ) {
        // S2: `add(songID:toPlaylist:)` / `add(songIDs:toPlaylist:)` 共用这里。
        // 歌单行与歌曲行都要等发布之后才存在; 只有通知服务端红心变更时才需要整首歌, 其余只问存在性。
        let needsRows = playlistID == Self.likedSongsPlaylistID && propagatesLikedMutation
        guard let access = (needsRows ? songAccessForSmallState : songPresenceForSmallState)(songIDs, { [weak self] in
            self?.add(
                songIDs: songIDs,
                toPlaylist: playlistID,
                propagatesLikedMutation: propagatesLikedMutation
            )
        }, #function) else { return }
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              !songIDs.isEmpty,
              let existingIndex = allPlaylists.firstIndex(where: { $0.id == playlistID }),
              !allPlaylists[existingIndex].isDeleted,
              allPlaylists[existingIndex].allowsManualSongMembership
        else { return }

        var entries = playlistSongIDs[playlistID] ?? []
        var seen = Set(entries)
        var addedIDs: [String] = []
        var changedSongs: [Song] = []
        entries.reserveCapacity(entries.count + songIDs.count)
        for songID in songIDs where librarySongIsStored(songID, access) {
            if seen.insert(songID).inserted {
                entries.append(songID)
                addedIDs.append(songID)
                if playlistID == Self.likedSongsPlaylistID,
                   propagatesLikedMutation,
                   let song = storedLibrarySong(songID, access) {
                    changedSongs.append(song)
                }
            }
        }
        guard !addedIDs.isEmpty else { return }
        playlistSongIDs[playlistID] = entries

        allPlaylists[existingIndex] = stampedPlaylist(allPlaylists[existingIndex])
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged([playlistID])
        for song in changedSongs {
            likedStateMutationHandler?(song, false, true)
        }
        if playlistID == Self.likedSongsPlaylistID, propagatesLikedMutation {
            // 喜欢与不喜欢互斥(#193): 用户自己喜欢上的(心形、批量加入、导入)不再算不喜欢。
            // 服务端写回失败时的回滚、对账也走这里(不外传),那不是用户改了主意 ——
            // 点了不喜欢、取消星标没写成功,回滚把喜欢放回来时不能顺手把不喜欢抹掉。
            remove(
                songIDs: addedIDs,
                fromPlaylist: Self.dislikedSongsPlaylistID,
                propagatesLikedMutation: false
            )
        }
    }

    private func validUniqueSongIDs(_ songIDs: [String], access: SmallStateSongAccess = .memory) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(songIDs.count)
        for songID in songIDs where librarySongIsStored(songID, access) || playlistPendingEntries[songID] != nil {
            if seen.insert(songID).inserted {
                result.append(songID)
            }
        }
        return result
    }

    /// 第一次 toggleLiked 时自动建出 Liked 歌单 ── 用户不需要去 PlaylistListView
    /// 手动创建。已存在则 ensurePlaylist 内部什么都不做。
    @discardableResult
    private func ensureLikedPlaylist() -> Playlist {
        ensurePlaylist(
            id: Self.likedSongsPlaylistID,
            name: String(localized: "playlist_liked_name")
        )
    }

    /// Likes many songs with a single publication of the liked list, for a
    /// liked list brought over from another device. Every newly liked song
    /// still reaches its server the way a tap on the heart does; without that
    /// the next server sync would take the imported likes away again.
    func likeSongs(_ songIDs: [String]) {
        // S2: 「我喜欢」歌单与歌曲行都要等发布之后才在库里。
        if deferringSmallStateMutation({ [weak self] in self?.likeSongs(songIDs) }) { return }
        guard !songIDs.isEmpty else { return }
        ensureLikedPlaylist()
        add(songIDs: songIDs, toPlaylist: Self.likedSongsPlaylistID)
    }

    func toggleLiked(songID: String) {
        // 一次点按的意思按调用方此刻看得见的状态定:界面上是没点亮的心,点下去就是「喜欢」。
        // S2: 发布之前「我喜欢」还是空的(`isLiked` 恒为 false),排队的必须是「设成这个值」。排成「发布之后
        // 再取反」的话,重放时对着真实的表取反,本来就喜欢的歌会被取消喜欢,还会同步到服务器。
        let desired = !isLiked(songID: songID)
        setLiked(songID: songID, isLiked: desired, propagatesServerMutation: true)
    }

    func isLiked(songID: String) -> Bool {
        // 读一次存储属性把 Observation 依赖登记上 (喜欢/取消喜欢时行要刷新),
        // 判定本身走按修订号缓存的 Set,不再逐个比对整张「我喜欢」曲目表。
        let membership = playlistSongIDs
        if let cached = likedSongIDLookup, cached.revision == playlistMembershipRevision {
            return cached.ids.contains(songID)
        }
        let ids = Set(membership[Self.likedSongsPlaylistID] ?? [])
        likedSongIDLookup = (playlistMembershipRevision, ids)
        return ids.contains(songID)
    }

    /// 「我喜欢」里现在的全部歌曲 id(album.nfo 写回据此比对哪些歌的红心变了)。
    func likedSongIDSnapshot() -> Set<String> {
        Set(playlistSongIDs[Self.likedSongsPlaylistID] ?? [])
    }

    func likedSongIDs(fromSourceID sourceID: String) -> [String]? {
        let liked = playlistSongIDs[Self.likedSongsPlaylistID] ?? []
        guard let lookup = lookupOutsideTheModel, !liked.isEmpty else { return liked.isEmpty ? [] : nil }
        if deviceLocalExcludedSongIdentities.isEmpty,
           let sources = try? lookup.sourceIDs(ids: liked) {
            return zip(liked, sources).compactMap { id, src in src == sourceID ? id : nil }
        }
        if let rows = rowsForWritingWithoutTheModel(liked, lookup: lookup) {
            return liked.filter { rows[$0]?.sourceID == sourceID }
        }
        return nil
    }

    func setLiked(
        songID: String,
        isLiked desired: Bool,
        propagatesServerMutation: Bool
    ) {
        // S2: 目标歌曲与「我喜欢」歌单都要等发布之后才在库里。
        guard let access = songPresenceForSmallState([songID], orDeferring: { [weak self] in
            self?.setLiked(
                songID: songID,
                isLiked: desired,
                propagatesServerMutation: propagatesServerMutation
            )
        }) else { return }
        switch access {
        case .memory: guard song(id: songID) != nil else { return }
        case .stored, .present: guard librarySongIsStored(songID, access) else { return }
        }
        let previous = isLiked(songID: songID)
        guard previous != desired else { return }

        ensureLikedPlaylist()
        if desired {
            add(
                songIDs: [songID],
                toPlaylist: Self.likedSongsPlaylistID,
                propagatesLikedMutation: propagatesServerMutation
            )
        } else {
            remove(
                songIDs: [songID],
                fromPlaylist: Self.likedSongsPlaylistID,
                propagatesLikedMutation: propagatesServerMutation
            )
        }
    }

    @discardableResult
    private func ensureRecordPlaylist(id: String, name: String) -> Playlist {
        // 旧版本把它当普通歌单列出来; 在那边删掉了的话先恢复,
        // 否则 `ensurePlaylist` 交回墓碑, 之后的标记一条也落不下。
        if allPlaylists.contains(where: { $0.id == id && $0.isDeleted }) {
            restorePlaylist(id: id)
        }
        return ensurePlaylist(id: id, name: name)
    }

    @discardableResult
    private func ensureDislikedPlaylist() -> Playlist {
        ensureRecordPlaylist(id: Self.dislikedSongsPlaylistID, name: String(localized: "playlist_disliked_name"))
    }

    /// 旧版本把「不喜欢」这类记录当成普通歌单,在那边删掉后启动时恢复回来;成员还在,只是撤掉删除。
    func restoreRecordPlaylistsIfDeleted() {
        if deferringSmallStateMutation({ [weak self] in self?.restoreRecordPlaylistsIfDeleted() }) { return }
        let deleted = allPlaylists.filter {
            Self.recordPlaylistIDs.contains($0.id) && $0.isDeleted && !$0.isPurged
        }
        for playlist in deleted { restorePlaylist(id: playlist.id) }
    }

    /// 不喜欢的歌。两台设备离线时一边喜欢、一边不喜欢, 合并后两份歌单里都有它 ——
    /// 这时按喜欢算: 宁可多挑一首, 也不悄悄藏起用户喜欢的歌。
    var dislikedSongIDs: Set<String> {
        // 读一次存储属性把 Observation 依赖登记上, 判定走按修订号缓存的 Set。
        let membership = playlistSongIDs
        if let cached = dislikedSongIDLookup, cached.revision == playlistMembershipRevision {
            return cached.ids
        }
        var ids = Set(membership[Self.dislikedSongsPlaylistID] ?? [])
        if !ids.isEmpty {
            ids.subtract(membership[Self.likedSongsPlaylistID] ?? [])
        }
        dislikedSongIDLookup = (playlistMembershipRevision, ids)
        return ids
    }

    func isDisliked(songID: String) -> Bool {
        dislikedSongIDs.contains(songID)
    }

    /// 不喜欢的歌, 最近标记的在前; 设置里那张清单用它。
    var dislikedSongs: [Song] {
        let disliked = dislikedSongIDs
        return playlistSongs(Self.dislikedSongsPlaylistID)
            .reversed()
            .filter { disliked.contains($0.id) }
    }

    func isWholeLibraryPlaybackSong(id: String) -> Bool {
        !nonMusicSongIDs.contains(id) && !visibleContentClassification.collectionOnlySongIDs.contains(id)
            && !dislikedSongIDs.contains(id)
    }

    func toggleDisliked(songID: String) {
        // 和 `toggleLiked` 一样:按此刻看得见的状态定下要设成的值,排队的是「设成这个值」。
        setDisliked(songID: songID, isDisliked: !isDisliked(songID: songID))
    }

    func setDisliked(songID: String, isDisliked desired: Bool) {
        // S2: 目标歌曲与「不喜欢」歌单都要等发布之后才在库里。
        guard let access = songPresenceForSmallState([songID], orDeferring: { [weak self] in
            self?.setDisliked(songID: songID, isDisliked: desired)
        }) else { return }
        switch access {
        case .memory: guard song(id: songID) != nil else { return }
        case .stored, .present: guard librarySongIsStored(songID, access) else { return }
        }
        if desired {
            // 不喜欢了就不再留在「我喜欢」里, 服务端的收藏也照常一并取消。
            setLiked(songID: songID, isLiked: false, propagatesServerMutation: true)
        }
        let isRecorded = (playlistSongIDs[Self.dislikedSongsPlaylistID] ?? []).contains(songID)
        guard isRecorded != desired else { return }
        if desired {
            ensureDislikedPlaylist()
            add(
                songIDs: [songID],
                toPlaylist: Self.dislikedSongsPlaylistID,
                propagatesLikedMutation: false
            )
        } else {
            remove(
                songIDs: [songID],
                fromPlaylist: Self.dislikedSongsPlaylistID,
                propagatesLikedMutation: false
            )
        }
    }

    nonisolated static func shuffleLinkPlaylistID(_ direction: ShuffleLinkDirection) -> String {
        switch direction {
        case .next: shuffleLinkNextPlaylistID
        case .previous: shuffleLinkPreviousPlaylistID
        }
    }

    private func refreshShuffleLinkMembers() {
        let next = playlistSongIDs[Self.shuffleLinkNextPlaylistID] ?? []
        let previous = playlistSongIDs[Self.shuffleLinkPreviousPlaylistID] ?? []
        guard next.count != shuffleLinkMembers.next.count
            || previous.count != shuffleLinkMembers.previous.count
            || !next.allSatisfy(shuffleLinkMembers.next.contains)
            || !previous.allSatisfy(shuffleLinkMembers.previous.contains) else { return }
        shuffleLinkMembers = (Set(next), Set(previous))
        shuffleLinkGraphCache = nil
    }

    /// 这首歌那一边开没开(界面用, 登记观察)。
    func isShuffleLinked(songID: String, direction: ShuffleLinkDirection) -> Bool {
        _ = playlistSongIDs
        switch direction {
        case .next: return shuffleLinkMembers.next.contains(songID)
        case .previous: return shuffleLinkMembers.previous.contains(songID)
        }
    }

    /// 专辑曲序里紧挨着这首的上一首 / 下一首(只算音乐); 没有专辑、在专辑两头、本身是有声内容时为 nil。
    /// 不登记观察: 每一行的歌曲菜单都会问, 扫描时可见歌曲一变不该让整张列表的菜单跟着重算。
    func shuffleLinkNeighbor(of songID: String, direction: ShuffleLinkDirection) -> Song? {
        unobservedShuffleLinkNeighbor(of: songID, direction: direction)
    }

    private func unobservedShuffleLinkNeighbor(of songID: String, direction: ShuffleLinkDirection) -> Song? {
        let nonMusic = nonMusicSongIDs
        guard !nonMusic.contains(songID),
              let lookup = lookupOutsideTheModel,
              case .some(.some(let song)) = visibleSongOutsideTheModel(songID, lookup: lookup, observed: false),
              let albumID = song.albumID,
              let fromCatalog = try? albumSongsOutsideTheModel(albumID, lookup: lookup) else {
            return nil
        }
        let album = fromCatalog.filter { !nonMusic.contains($0.id) }
        guard let position = album.firstIndex(where: { $0.id == songID }) else { return nil }
        let neighbor = direction == .next ? position + 1 : position - 1
        return album.indices.contains(neighbor) ? album[neighbor] : nil
    }

    /// 随机时 `nextSongID` 紧跟在 `songID` 后面放(界面用, 只登记两份记录的成员变化)。
    func isShuffleJoined(_ songID: String, to nextSongID: String) -> Bool {
        _ = playlistSongIDs
        return shuffleLinkGraph.isLinked(songID, to: nextSongID)
    }

    /// 随机时连着放的歌。不登记观察: 播放器在视图取值的过程中也会排下一轮随机。
    var shuffleLinkGraph: ShuffleLinkGraph {
        if let cached = shuffleLinkGraphCache { return cached }
        let members = shuffleLinkMembers
        guard !members.next.isEmpty || !members.previous.isEmpty else {
            shuffleLinkGraphCache = .empty
            return .empty
        }
        // 歌曲模型不在内存里、目录这一刻也答不了:算不出相邻的歌。先当没有,不记下来,下次再算。
        if lookupOutsideTheModel == nil { return .empty }
        var nextLinks: [String: String] = [:]
        for songID in members.next {
            if let next = unobservedShuffleLinkNeighbor(of: songID, direction: .next) {
                nextLinks[songID] = next.id
            }
        }
        var previousLinks: [String: String] = [:]
        for songID in members.previous {
            if let previous = unobservedShuffleLinkNeighbor(of: songID, direction: .previous) {
                previousLinks[songID] = previous.id
            }
        }
        let graph = ShuffleLinkGraph(nextLinks: nextLinks, previousLinks: previousLinks)
        shuffleLinkGraphCache = graph
        return graph
    }

    func setShuffleLinked(songID: String, direction: ShuffleLinkDirection, isLinked desired: Bool) {
        // S2: 目标歌曲与记录歌单都要等发布之后才在库里。
        guard let access = songPresenceForSmallState([songID], orDeferring: { [weak self] in
            self?.setShuffleLinked(songID: songID, direction: direction, isLinked: desired)
        }) else { return }
        switch access {
        case .memory: guard song(id: songID) != nil else { return }
        case .stored, .present: guard librarySongIsStored(songID, access) else { return }
        }
        let playlistID = Self.shuffleLinkPlaylistID(direction)
        let isRecorded = (playlistSongIDs[playlistID] ?? []).contains(songID)
        guard isRecorded != desired else { return }
        if desired {
            let name = direction == .next
                ? String(localized: "playlist_shuffle_link_next_name")
                : String(localized: "playlist_shuffle_link_previous_name")
            ensureRecordPlaylist(id: playlistID, name: name)
            add(songIDs: [songID], toPlaylist: playlistID, propagatesLikedMutation: false)
        } else {
            remove(songIDs: [songID], fromPlaylist: playlistID, propagatesLikedMutation: false)
        }
    }

    /// Replaces only the liked membership owned by one source. Other local or
    /// server sources retain their entries, while an authoritative empty
    /// server snapshot removes stale likes from that account. Songs that stay
    /// liked keep their place (a pinned song stays on top); only new likes
    /// join at the end.

    func replaceLikedSongs(
        fromSourceID sourceID: String,
        with authoritativeSongIDs: [String]
    ) {
        let work: @MainActor () -> Void = { [weak self] in
            self?.replaceLikedSongs(fromSourceID: sourceID, with: authoritativeSongIDs)
        }
        let asked = authoritativeSongIDs + (playlistSongIDs[Self.likedSongsPlaylistID] ?? [])
        guard let access = songAccessForSmallState(asked, orDeferring: work) else { return }
        func belongsToSource(_ id: String) -> Bool {
            if case .stored(let rows) = access { return rows[id]?.sourceID == sourceID }
            return storedSong(id: id)?.sourceID == sourceID
        }
        let authoritative = validUniqueSongIDs(authoritativeSongIDs, access: access).filter {
            belongsToSource($0)
        }
        let current = playlistSongIDs[Self.likedSongsPlaylistID] ?? []
        let next = PlaylistMemberOrderPolicy.syncingSourceMembers(
            current,
            authoritative: authoritative
        ) { belongsToSource($0) }
        guard next != current else { return }

        if allPlaylists.contains(where: { $0.id == Self.likedSongsPlaylistID }) == false {
            guard next.isEmpty == false else { return }
            ensureLikedPlaylist()
        }
        guard let playlistIndex = allPlaylists.firstIndex(where: {
            $0.id == Self.likedSongsPlaylistID && !$0.isDeleted
        }) else { return }

        playlistSongIDs[Self.likedSongsPlaylistID] = next
        allPlaylists[playlistIndex] = stampedPlaylist(allPlaylists[playlistIndex])
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged([Self.likedSongsPlaylistID])
    }

    func presentServerFavoriteError(_ message: String) {
        serverFavoriteErrorMessage = message
    }

    func dismissServerFavoriteError() {
        serverFavoriteErrorMessage = nil
    }

    func remove(songID: String, fromPlaylist playlistID: String) {
        remove(songIDs: [songID], fromPlaylist: playlistID)
    }

    /// 批量移除。逐首调用会按条数重复 sortPlaylists / persistSnapshot / 发通知,
    /// 在歌单里一次移除几十首时那是几十轮全量落盘 + 视图重建。
    func remove(songIDs: [String], fromPlaylist playlistID: String) {
        remove(
            songIDs: songIDs,
            fromPlaylist: playlistID,
            propagatesLikedMutation: true
        )
    }

    private func remove(
        songIDs: [String],
        fromPlaylist playlistID: String,
        propagatesLikedMutation: Bool
    ) {
        // S2: `remove(songID:fromPlaylist:)` / `remove(songIDs:fromPlaylist:)` 共用这里。
        // 行只在「从我喜欢里拿掉、要告诉服务端」时用得到;模型放掉之后只为这种情况读行。
        let notifiesLikedMutation = playlistID == Self.likedSongsPlaylistID && propagatesLikedMutation
        guard let access = songAccessForSmallState(notifiesLikedMutation ? songIDs : [], orDeferring: { [weak self] in
            self?.remove(
                songIDs: songIDs,
                fromPlaylist: playlistID,
                propagatesLikedMutation: propagatesLikedMutation
            )
        }) else { return }
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(playlistID),
              !songIDs.isEmpty,
              let existingIndex = allPlaylists.firstIndex(where: { $0.id == playlistID }),
              !allPlaylists[existingIndex].isDeleted,
              allPlaylists[existingIndex].allowsManualSongMembership
        else { return }

        let removalSet = Set(songIDs)
        var entries = playlistSongIDs[playlistID] ?? []
        let removedSongIDs = entries.filter { removalSet.contains($0) }
        let originalCount = entries.count
        entries.removeAll { removalSet.contains($0) }
        guard entries.count != originalCount else { return }
        playlistSongIDs[playlistID] = entries

        // 移出去的歌不再算置顶: 以后再加回来是一首新加的歌, 不该自己跳回最上面。
        allPlaylists[existingIndex].pinnedSongIDs.removeAll { removalSet.contains($0) }
        allPlaylists[existingIndex] = stampedPlaylist(allPlaylists[existingIndex])
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged([playlistID])
        if playlistID == Self.likedSongsPlaylistID, propagatesLikedMutation {
            for songID in removedSongIDs {
                guard let song = storedLibrarySong(songID, access) else { continue }
                likedStateMutationHandler?(song, true, false)
            }
        }
    }

    // MARK: - Pending (grayed-out) playlist entries

    /// 歌单里的一行: 曲库里的歌, 或者还没有的歌(置灰占位)。
    enum PlaylistEntry: Identifiable {
        case song(Song)
        case pending(PlaylistPendingEntry)

        var id: String {
            switch self {
            case .song(let song): song.id
            case .pending(let entry): entry.id
            }
        }
    }

    /// 导入时的一个成员: 已经对上的歌, 或者要置灰保留的占位。
    enum PlaylistImportMember: Sendable {
        case song(String)
        case pending(PlaylistPendingEntry)
    }

    /// 歌单的完整条目, 按歌单顺序, 包括置灰的占位。停用源里的歌与
    /// `songs(forPlaylist:)` 一样不出现。

    func entries(forPlaylist playlistID: String) -> [PlaylistEntry] {
        _ = visibleSongCollectionRevision
        _ = playlistSongIDs
        _ = playlistPendingEntries
        let memberIDs = playlistMemberIDs(playlistID)
        guard !memberIDs.isEmpty else { return [] }
        let nonPendingIDs = memberIDs.filter { !PlaylistPendingEntry.isPendingID($0) }
        var resolvedVisible: [String: Song] = [:]
        if !nonPendingIDs.isEmpty,
           let lookup = rangeLookupOutsideTheModel,
           let songs = visibleSongsOutsideTheModel(ids: nonPendingIDs, lookup: lookup) {
            for song in songs { resolvedVisible[song.id] = song }
        }
        return memberIDs.compactMap { id -> PlaylistEntry? in
            if let song = resolvedVisible[id] ?? unobservedVisibleSong(id: id) {
                return .song(song)
            }
            if let pending = playlistPendingEntries[id] {
                return .pending(pending)
            }
            return nil
        }
    }

    func pendingEntryCount(forPlaylist playlistID: String) -> Int {
        guard !playlistPendingEntries.isEmpty else { return 0 }
        return (playlistSongIDs[playlistID] ?? []).reduce(0) { count, id in
            playlistPendingEntries[id] == nil ? count : count + 1
        }
    }

    func pendingEntry(id: String) -> PlaylistPendingEntry? {
        playlistPendingEntries[id]
    }

    /// 导入别处的歌单: 对上的歌和置灰占位按原顺序一起写进新歌单。
    @discardableResult
    func createPlaylist(name: String, members: [PlaylistImportMember]) -> Playlist {
        let (songIDs, pendingEntries) = Self.flattened(members)
        let playlist = stampedPlaylist(Playlist(name: name))
        guard let access = songPresenceForSmallState(songIDs, orDeferring: { [weak self] in
            self?.insertCreatedPlaylist(playlist, songIDs: songIDs, pendingEntries: pendingEntries)
        }) else { return playlist }
        insertCreatedPlaylist(playlist, songIDs: songIDs, pendingEntries: pendingEntries, access: access)
        return allPlaylists.first(where: { $0.id == playlist.id }) ?? playlist
    }

    /// 导入时能合并进去的歌单(#174): 用户自己的歌单。镜像与文件夹歌单的内容跟着来源走,
    /// 「我喜欢」有自己的导入去向(只收对上的歌、不留占位)。
    var playlistImportMergeTargets: [Playlist] {
        playlists.filter { $0.allowsManualSongMembership && $0.id != Self.likedSongsPlaylistID }
    }

    /// 合并会怎么改这个歌单, 只算不写。规则见 `PlaylistImportMergePolicy`。
    func playlistImportMergePlan(
        _ members: [PlaylistImportMember],
        intoPlaylist playlistID: String, storedRow: ((String) -> Song?)? = nil
    ) -> PlaylistImportMergePolicy.Plan? {
        guard let playlist = allPlaylists.first(where: { $0.id == playlistID }),
              !playlist.isDeleted,
              playlist.allowsManualSongMembership,
              playlistID != Self.likedSongsPlaylistID
        else { return nil }
        let keyCache = playlistEntryMatchKeyCache
        let existing = (playlistSongIDs[playlistID] ?? []).map { id in
            if let entry = playlistPendingEntries[id] {
                return PlaylistImportMergePolicy.Member(id: id, key: ExternalTrackMatchPolicy.Key(entry.matchSubject))
            }
            return PlaylistImportMergePolicy.Member(id: id, key: (storedRow.map { $0(id) } ?? storedSong(id: id)).map { keyCache.key(for: $0) })
        }
        let incoming = members.compactMap { member -> PlaylistImportMergePolicy.Member? in
            switch member {
            case .song(let id):
                // 预览拍的是当时的曲库; 这期间被删掉的歌不再写进去。
                guard let song = storedRow.map({ $0(id) }) ?? storedSong(id: id) else { return nil }
                return PlaylistImportMergePolicy.Member(id: id, key: keyCache.key(for: song))
            case .pending(let entry):
                return PlaylistImportMergePolicy.Member(id: entry.id, key: ExternalTrackMatchPolicy.Key(entry.matchSubject))
            }
        }
        return PlaylistImportMergePolicy.plan(existing: existing, incoming: incoming)
    }

    /// 导入的歌单合并进已有歌单: 原有的歌与顺序不动, 已经有的不再加, 原来置灰的这次
    /// 对上了就原位点亮, 其余接在末尾。一次发布、一次持久化, 和手动加歌一样推给别的设备。
    func mergeImportedPlaylist(_ members: [PlaylistImportMember], intoPlaylist playlistID: String) {
        // S2: 目标歌单与歌曲行都要等发布之后才在库里。S7c: 歌曲模型放掉之后要比的那些行入口处按 id 读一次(`songAccessForSmallState`)。
        guard let access = songAccessForSmallState(importMergeAskedIDs(members, intoPlaylist: playlistID), orDeferring: { [weak self] in
            self?.mergeImportedPlaylist(members, intoPlaylist: playlistID)
        }) else { return }
        guard let plan = stageImportMerge(members, intoPlaylist: playlistID, access: access) else { return }
        if plan.resolvedPendingCount > 0 {
            playlistPendingEntries = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        }
        commitPlaylistEdits([playlistID])
    }

    /// 合并的内存部分。没有改动时返回 nil, 什么都不写。
    private func stageImportMerge(
        _ members: [PlaylistImportMember],
        intoPlaylist playlistID: String, access: SmallStateSongAccess = .memory
    ) -> PlaylistImportMergePolicy.Plan? {
        guard let index = allPlaylists.firstIndex(where: { $0.id == playlistID }),
              let plan = playlistImportMergePlan(members, intoPlaylist: playlistID, storedRow: access.storedRowLookup),
              plan.hasChanges
        else { return nil }
        if !plan.appendedPendingIDs.isEmpty {
            var pendingByID: [String: PlaylistPendingEntry] = [:]
            for case .pending(let entry) in members { pendingByID[entry.id] = entry }
            for id in plan.appendedPendingIDs {
                if let entry = pendingByID[id] { playlistPendingEntries[id] = entry }
            }
        }
        playlistSongIDs[playlistID] = plan.memberIDs
        allPlaylists[index] = stampedPlaylist(allPlaylists[index])
        plog("🎵 Merged import into playlist: +\(plan.appendedSongCount) song(s), +\(plan.appendedPendingIDs.count) pending, \(plan.resolvedPendingCount) lit up, \(plan.alreadyPresentCount) already present")
        return plan
    }

    /// 批量导入里的一份歌单要写到哪里。
    enum PlaylistImportWrite: Sendable {
        case newPlaylist(name: String, members: [PlaylistImportMember])
        case merge(members: [PlaylistImportMember], playlistID: String)
        case likedSongs(songIDs: [String])
    }

    /// 一次导入好几份歌单: 按顺序写(后一份合并时看得到前一份刚加的歌), 整批只排序、
    /// 落盘、通知一次。去「我喜欢」的几份并成一次, 照样回写服务端的收藏。
    func importPlaylists(_ writes: [PlaylistImportWrite]) {
        // S2: 目标歌单与歌曲行都要等发布之后才在库里。S7c: 新建歌单只问存在性,合并导入才读整行(`importAccessForSmallState`)。
        guard let access = importAccessForSmallState(writes, orDeferring: { [weak self] in self?.importPlaylists(writes) }) else { return }
        var changedIDs: [String] = []
        var likedSongIDs: [String] = []
        var resolvedPending = false
        for write in writes {
            switch write {
            case .newPlaylist(let name, let members):
                let (songIDs, pendingEntries) = Self.flattened(members)
                let playlist = stampedPlaylist(Playlist(name: name))
                stageCreatedPlaylist(playlist, songIDs: songIDs, pendingEntries: pendingEntries, access: access)
                changedIDs.append(playlist.id)
            case .merge(let members, let playlistID):
                guard let plan = stageImportMerge(members, intoPlaylist: playlistID, access: access) else { continue }
                if plan.resolvedPendingCount > 0 { resolvedPending = true }
                if !changedIDs.contains(playlistID) { changedIDs.append(playlistID) }
            case .likedSongs(let songIDs):
                likedSongIDs.append(contentsOf: songIDs)
            }
        }
        if resolvedPending {
            playlistPendingEntries = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        }
        if !changedIDs.isEmpty { commitPlaylistEdits(changedIDs) }
        if !likedSongIDs.isEmpty { likeSongs(likedSongIDs) }
        plog("🎵 Batch playlist import: \(writes.count) playlist(s), \(changedIDs.count) written, \(likedSongIDs.count) liked song(s)")
    }

    /// 导入成员拆成歌单里的 id 序列(占位用自己的 id 占位)和要登记的占位元数据。
    private static func flattened(
        _ members: [PlaylistImportMember]
    ) -> (songIDs: [String], pendingEntries: [PlaylistPendingEntry]) {
        var songIDs: [String] = []
        var pendingEntries: [PlaylistPendingEntry] = []
        songIDs.reserveCapacity(members.count)
        for member in members {
            switch member {
            case .song(let id):
                songIDs.append(id)
            case .pending(let entry):
                songIDs.append(entry.id)
                pendingEntries.append(entry)
            }
        }
        return (songIDs, pendingEntries)
    }

    /// 用户确认「就是这首」: 占位原位换成这首歌; 歌单里已经有这首时只摘掉占位。
    func resolvePendingEntry(_ pendingID: String, inPlaylist playlistID: String, with songID: String) {
        guard let access = songPresenceForSmallState([songID], orDeferring: { [weak self] in
            self?.resolvePendingEntry(pendingID, inPlaylist: playlistID, with: songID)
        }) else { return }
        guard librarySongIsStored(songID, access),
              let index = allPlaylists.firstIndex(where: { $0.id == playlistID }),
              !allPlaylists[index].isDeleted,
              let members = playlistSongIDs[playlistID],
              members.contains(pendingID) else { return }
        let alreadyPresent = members.contains(songID)
        var next: [String] = []
        next.reserveCapacity(members.count)
        for id in members {
            if id == pendingID {
                if !alreadyPresent { next.append(songID) }
            } else {
                next.append(id)
            }
        }
        playlistSongIDs[playlistID] = next
        playlistPendingEntries = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        // 用户亲手确认的改动要推给别的设备, 和手动加歌一样。
        allPlaylists[index] = stampedPlaylist(allPlaylists[index])
        sortPlaylists()
        persistPlaylistDurabilityLedger()
        persistSnapshot()
        notifyPlaylistsChanged([playlistID])
    }

    /// 曲库变了(扫描、回填、启用了一个源)之后, 在后台把占位和曲库重新对一遍:
    /// 把握大的原位点亮, 只够得上「可能是」的记下候选等用户确认。

    func schedulePlaylistPendingResolution(after delay: Duration = .seconds(3)) {
        guard !playlistPendingEntries.isEmpty else { return }
        _ = pendingResolutionWaitsForTheModel(after: delay)
    }

    struct PendingEntryMatchOutcome: Sendable {
        /// 占位 id → 点亮用的歌。
        var resolved: [String: String] = [:]
        /// 占位 id → 「可能是」的候选(nil 表示原来的候选已经不成立)。
        var suggestions: [String: String?] = [:]
    }

    func waitForPendingPlaylistResolution() async {
        while let task = playlistPendingResolutionTask { await task.value }
    }

    nonisolated static func matchPendingEntries(
        _ entries: [String: PlaylistPendingEntry],
        against songs: [Song],
        keyCache: PlaylistEntryMatchKeyCache?,
        isCancelled: () -> Bool = { false }
    ) -> PendingEntryMatchOutcome {
        var outcome = PendingEntryMatchOutcome()
        guard !entries.isEmpty, !songs.isEmpty, !isCancelled() else { return outcome }
        let formerIDs = Set(entries.values.compactMap(\.formerSongID))
        var returnedFormerIDs = Set<String>()
        var requestedServerIDs: [String: Set<String>] = [:]
        for entry in entries.values {
            if let source = entry.serverSourceID, let item = entry.externalID {
                requestedServerIDs[source, default: []].insert(item)
            }
        }
        var serverSongs: [String: [String: String]] = [:]
        if !formerIDs.isEmpty || !requestedServerIDs.isEmpty {
            for index in songs.indices {
                if index.isMultiple(of: 256), isCancelled() { return PendingEntryMatchOutcome() }
                let id = songs[index].id
                if formerIDs.contains(id) { returnedFormerIDs.insert(id) }
                let source = songs[index].sourceID
                if let requested = requestedServerIDs[source],
                   let item = ServerPlaylistIdentity.serverItemID(fromFilePath: songs[index].filePath),
                   requested.contains(item), serverSongs[source]?[item] == nil {
                    serverSongs[source, default: [:]][item] = id
                }
            }
        }
        var remaining: [String: PlaylistPendingEntry] = [:]
        for (id, entry) in entries {
            if let former = entry.formerSongID, returnedFormerIDs.contains(former) {
                outcome.resolved[id] = former
            } else if let source = entry.serverSourceID, let item = entry.externalID,
                      let songID = serverSongs[source]?[item] {
                outcome.resolved[id] = songID
            } else if entry.hasPlayableMetadata && !(entry.serverSourceID != nil && entry.origin == MusicSourceType.tingReader.rawValue) {
                remaining[id] = entry
            }
        }
        guard !isCancelled() else { return PendingEntryMatchOutcome() }
        guard !remaining.isEmpty else { return outcome }
        let subjects = remaining.values.flatMap { entry in
            entry.serverSourceID != nil ? [entry.matchSubject] : ExternalPlaylistTrack(
                title: entry.title, artists: entry.artists, album: entry.album, duration: entry.duration
            ).matchSubjects
        }
        let matcher = PlaylistEntryMatcher(
            songs: songs, keyCache: keyCache, matching: subjects, isCancelled: isCancelled
        )
        for (id, entry) in remaining {
            guard !isCancelled() else { return PendingEntryMatchOutcome() }
            if entry.serverSourceID != nil {
                if let song = matcher.matchServerEntry(entry) { outcome.resolved[id] = song.id }
                continue
            }
            let match = matcher.matchImportedTrack(ExternalPlaylistTrack(
                title: entry.title, artists: entry.artists, album: entry.album, duration: entry.duration
            ))
            if let best = match.best {
                outcome.resolved[id] = best.id
            } else {
                let suggestion = match.probable.first?.id
                if suggestion != entry.suggestedSongID { outcome.suggestions[id] = suggestion }
            }
        }
        return outcome
    }

    /// 点亮不改歌单的版本号、也不推给 iCloud: 别的设备用同一套规则会得出同样的
    /// 结果, 各自点亮即可; 推上去反而会在几台设备之间来回覆盖。下一次用户编辑
    /// 这个歌单时, 点亮后的成员表会随那次保存一起同步。
    func applyPendingResolutions(_ outcome: PendingEntryMatchOutcome, presentSongIDs: Set<String>? = nil) {
        var membershipChanged = false
        if !outcome.resolved.isEmpty {
            for (playlistID, members) in playlistSongIDs
            where members.contains(where: { outcome.resolved[$0] != nil }) {
                var present = Set(members.filter { !PlaylistPendingEntry.isPendingID($0) })
                var next: [String] = []
                next.reserveCapacity(members.count)
                for id in members {
                    guard let songID = outcome.resolved[id], playlistPendingEntries[id] != nil,
                          presentSongIDs.map({ $0.contains(songID) }) ?? containsSong(id: songID) else {
                        next.append(id)
                        continue
                    }
                    // 同一首已经在歌单里(手动加过, 或者两个占位对到同一首)时只摘掉占位。
                    if present.insert(songID).inserted { next.append(songID) }
                }
                if next != members {
                    playlistSongIDs[playlistID] = next
                    membershipChanged = true
                }
            }
        }
        var suggestionsChanged = false
        for (id, suggestion) in outcome.suggestions {
            guard var entry = playlistPendingEntries[id], entry.suggestedSongID != suggestion else { continue }
            entry.suggestedSongID = suggestion
            playlistPendingEntries[id] = entry
            suggestionsChanged = true
        }
        if membershipChanged {
            playlistPendingEntries = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
            plog("🎵 Lit \(outcome.resolved.count) pending playlist entr(y/ies)")
        }
        if membershipChanged || suggestionsChanged {
            playlistCollectionRevision &+= 1
            persistSnapshot()
        }
    }

    /// 歌从曲库里消失时(`songs` 已是删除后的状态、`cleanPlaylistEntries` 之前)调用。
    /// 引用了被删歌曲的手动歌单里: 别的源还有同一首就原位换过去; 没有时,
    /// `leavingPlaceholders` 为真(音乐源被移除、文件从源里消失)留下置灰占位,
    /// 以后有了再点亮; 为假(用户亲手删歌)照旧从歌单里去掉。「我喜欢」不留占位 ——
    /// 它和服务端收藏双向同步, 占位在那边没有对应物。
    func reassignPlaylistMembers(
        ofRemoved removed: [Song], leavingPlaceholders: Bool,
        preparedReplacements: [String: String]? = nil
    ) {
        guard !removed.isEmpty, !playlistSongIDs.isEmpty else { return }
        let removedByID = Dictionary(removed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var affectedPlaylistIDs: [String] = []
        var referencedRemoved: [String: Song] = [:]
        for playlist in allPlaylists where !playlist.isDeleted && playlist.allowsManualSongMembership {
            guard let members = playlistSongIDs[playlist.id] else { continue }
            var hit = false
            for id in members {
                if let song = removedByID[id] {
                    referencedRemoved[id] = song
                    hit = true
                }
            }
            if hit { affectedPlaylistIDs.append(playlist.id) }
        }
        // 常见情况(没有歌单引用被删的歌)到这里就结束, 不碰整库。
        guard !referencedRemoved.isEmpty else { return }

        let replacements = preparedReplacements ?? siblingReplacements(for: Array(referencedRemoved.values))
        var placeholders: [String: PlaylistPendingEntry] = [:]
        var changed = false
        for playlistID in affectedPlaylistIDs {
            guard let members = playlistSongIDs[playlistID] else { continue }
            let allowsPlaceholder = leavingPlaceholders && playlistID != Self.likedSongsPlaylistID
            var present = Set(members.filter { removedByID[$0] == nil && !PlaylistPendingEntry.isPendingID($0) })
            var next: [String] = []
            next.reserveCapacity(members.count)
            for id in members {
                guard let song = referencedRemoved[id] else {
                    next.append(id)
                    continue
                }
                if let sibling = replacements[id] {
                    if present.insert(sibling).inserted { next.append(sibling) }
                } else if allowsPlaceholder, !song.title.isEmpty {
                    // 同一首歌在几个歌单里共用一条占位, 点亮时一起亮。
                    let entry = placeholders[id] ?? PlaylistPendingEntry(
                        title: song.title,
                        artists: PlaylistEntryMatcher.artists(of: song),
                        album: song.albumTitle,
                        duration: song.duration > 0 ? song.duration : nil,
                        origin: "removed-source",
                        formerSongID: song.id
                    )
                    placeholders[id] = entry
                    playlistPendingEntries[entry.id] = entry
                    next.append(entry.id)
                } else {
                    // 留给紧随其后的 `cleanPlaylistEntries` 按老规矩清掉。
                    next.append(id)
                }
            }
            if next != members {
                playlistSongIDs[playlistID] = next
                changed = true
            }
        }
        if changed {
            plog("🎵 Reassigned \(replacements.count) removed playlist song(s) to other copies, \(placeholders.count) left as pending")
            persistSnapshot()
        }
    }

    /// 被删的歌 → 曲库里同一首歌的另一份(停用源除外)。只拿标题粗筛过的少数歌建索引,

    private func siblingReplacements(for removed: [Song]) -> [String: String] {
        guard let lookup = lookupOutsideTheModel else { return [:] }
        return siblingReplacementsOutsideTheModel(
            for: removed, excluding: Set(removed.map(\.id)), lookup: lookup
        ) ?? [:]
    }

    nonisolated static func siblingReplacements(
        for removed: [Song], songs: [Song], disabledSourceIDs: Set<String>
    ) -> [String: String] {
        let coarseKeys = Set(removed.map { Self.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        guard !coarseKeys.isEmpty else { return [:] }
        let removedIDs = Set(removed.map(\.id))
        let candidates = songs.filter {
            !removedIDs.contains($0.id)
                && !disabledSourceIDs.contains($0.sourceID)
                && coarseKeys.contains(Self.coarseTitleKey($0.title))
        }
        guard !candidates.isEmpty else { return [:] }
        let matcher = PlaylistEntryMatcher(songs: candidates)
        var result: [String: String] = [:]
        for song in removed {
            if let best = matcher.match(PlaylistEntryMatcher.subject(of: song)).best {
                result[song.id] = best.id
            }
        }
        return result
    }
    struct CarriedSongMarksCheckState: Equatable {
        let songs: UInt64
        let visible: UInt64
        let marks: UInt64
    }

    func loadedCarriedSongMarks() -> [String: CarriedSongMarks] {
        if let carriedSongMarksStorage { return carriedSongMarksStorage }
        var loaded: [String: CarriedSongMarks] = [:]
        if let data = try? Data(contentsOf: carriedSongMarksURL) {
            do {
                let entries = try decoder.decode([CarriedSongMarks].self, from: data)
                loaded = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            } catch {
                plog("⚠️ Carried song marks unreadable: \(error.localizedDescription)")
            }
        }
        carriedSongMarksStorage = loaded
        carriedSongMarksCount = loaded.count
        return loaded
    }

    private func storeCarriedSongMarks(_ entries: [String: CarriedSongMarks]) {
        carriedSongMarksStorage = entries
        carriedSongMarksRevision &+= 1
        if carriedSongMarksCount != entries.count { carriedSongMarksCount = entries.count }
        let sorted = entries.values.sorted { $0.id < $1.id }
        let url = carriedSongMarksURL
        // 串行队列保证后一次写盖住前一次; 几千条也只是几百 KB, 不占主线程。
        Self.carriedSongMarksWriteQueue.async {
            do {
                if sorted.isEmpty {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(sorted).write(to: url, options: .atomic)
            } catch {
                plog("⚠️ Carried song marks write failed: \(error.localizedDescription)")
            }
        }
    }

    /// 这些歌离开了曲库(或在电视上随源藏了起来), 它们的 id 多半不会再回来: 打过分、写过评论
    /// 或点过喜欢的各记一条, 等同一首歌以新 id 出现时还回去。必须在 `cleanPlaylistEntries`
    /// 之前调 —— 那之后「我喜欢」里就没有它们了; 也要在 `reassignPlaylistMembers` 之后:
    /// 已经换到另一份上的喜欢不必再记。用户亲手删歌不走这里。
    func recordCarriedMarks(of removed: [Song], origin: CarriedSongMarks.Origin) {
        guard !removed.isEmpty else { return }
        let liked = Set(playlistSongIDs[Self.likedSongsPlaylistID] ?? [])
        let hasReviews = !libraryReviewsBySubject.isEmpty
        guard hasReviews || !liked.isEmpty else { return }
        let now = Date()
        var recorded: [CarriedSongMarks] = []
        for song in removed {
            let review = hasReviews
                ? libraryReviewsBySubject[LibraryReviewSubject.song(song.id).storageKey]
                : nil
            let activeReview = review?.isDeleted == false ? review : nil
            let rating = LibraryReviewPreferences.normalizedRating(activeReview?.rating)
            let comment = activeReview?.comment ?? ""
            let isLiked = liked.contains(song.id)
            guard rating != nil || !comment.isEmpty || isLiked,
                  !song.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            recorded.append(CarriedSongMarks(
                id: song.id,
                title: song.title,
                artists: PlaylistEntryMatcher.artists(of: song),
                album: song.albumTitle,
                duration: song.duration > 0 ? song.duration : nil,
                fileSize: song.fileSize > 0 ? song.fileSize : nil,
                fileName: CarriedSongMarks.fileName(fromPath: song.filePath),
                rating: rating,
                comment: comment.isEmpty ? nil : comment,
                liked: isLiked,
                origin: origin,
                createdAt: now
            ))
        }
        guard !recorded.isEmpty else { return }
        storeCarriedSongMarks(CarriedSongMarksPolicy.merging(loadedCarriedSongMarks(), adding: recorded))
        plog("🏷️ Carrying marks of \(recorded.count) song(s) that left the library (\(origin.rawValue))")
        scheduleCarriedMarksResolution()
    }

    /// 电视上「从 Apple TV 移除」只把源藏起来, 歌还在库里。用户接着把同一个网盘当新源再加一遍,
    /// 扫出来的歌 id 全换了: 歌单里是藏起来的旧歌, 评分和「我喜欢」也挂在旧歌上。按删源的
    /// 规矩给歌单留占位、把评分和喜欢记下, 新源扫出同一首时还回去; 从回收站恢复这个源时,
    /// 占位按原来的 id 原样点亮。调之前源要已经算进 `disabledSourceIDs`, 否则歌单会被
    /// 原地换回藏起来的那一份。

    func carryMarksFromHiddenSource(_ sourceID: String) {
        if deferringUntilReady({ [weak self] in self?.carryMarksFromHiddenSource(sourceID) }) { return }
        guard let catalog = catalogHost?.mirror.caughtUpCatalog else { return }
        var hidden: [Song] = []
        try? catalog.forEachSongBatchInSource(sourceID, batchSize: 1_000) { batch in
            for song in batch where admittedOutsideTheModel(song) != nil {
                hidden.append(song)
            }
            return hidden.count < Self.boundedCollectionSongLimit
        }
        guard !hidden.isEmpty else { return }
        reassignPlaylistMembers(ofRemoved: hidden, leavingPlaceholders: true)
        recordCarriedMarks(of: hidden, origin: .hiddenSource)
        playlistCollectionRevision &+= 1
        persistSnapshot()
    }

    func scheduleCarriedMarksResolution(after delay: Duration = .seconds(3)) {
        guard !loadedCarriedSongMarks().isEmpty else { return }
        _ = carriedMarksResolutionWaitsForTheModel(after: delay)
    }

    nonisolated static func matchCarriedMarks(
        _ entries: [CarriedSongMarks],
        against songs: [Song],
        keyCache: PlaylistEntryMatchKeyCache?
    ) -> [String: String] {
        guard !entries.isEmpty, !songs.isEmpty else { return [:] }
        let wanted = Set(entries.map(\.id))
        var returned = Set<String>()
        for song in songs where wanted.contains(song.id) { returned.insert(song.id) }
        var result: [String: String] = [:]
        let unresolved = entries.filter { entry in
            guard returned.contains(entry.id) else { return true }
            result[entry.id] = entry.id
            return false
        }
        guard !unresolved.isEmpty else { return result }
        // 只给与这些记号同歌名主体的歌建索引(元数据匹配一定同歌名主体,结果不变),不为整库算匹配键。
        let matcher = PlaylistEntryMatcher(
            songs: songs, keyCache: keyCache, matching: unresolved.map(\.matchSubject)
        )
        for entry in unresolved {
            let confident = matcher.match(entry.matchSubject).confident
            guard !confident.isEmpty else { continue }
            let candidates = confident.map { song in
                CarriedSongMarksPolicy.Candidate(
                    title: song.title,
                    artists: PlaylistEntryMatcher.artists(of: song),
                    album: song.albumTitle,
                    duration: song.duration > 0 ? song.duration : nil,
                    fileSize: song.fileSize > 0 ? song.fileSize : nil,
                    fileName: CarriedSongMarks.fileName(fromPath: song.filePath)
                )
            }
            if let index = CarriedSongMarksPolicy.select(for: entry, among: candidates) {
                result[entry.id] = confident[index].id
            }
        }
        return result
    }

    /// 还回去: 目标歌自己已有的评分、评论不动, 只补空着的; 喜欢走和点红心同一条路
    /// (`likeSongs`), 服务端源的收藏也跟着写回, 否则下一次和服务端同步又会被拿掉。
    func applyCarriedMarks(_ resolutions: [String: String]) {
        guard !resolutions.isEmpty else { return }
        var entries = loadedCarriedSongMarks()
        var toLike: [String] = []
        var restoredReviews = 0
        for (entryID, targetID) in resolutions {
            guard let entry = entries[entryID], visibleSong(id: targetID) != nil else { continue }
            entries[entryID] = nil
            let subject = LibraryReviewSubject.song(targetID)
            let existing = libraryReview(for: subject)
            if let restored = CarriedSongMarksPolicy.restoredReview(
                entry: entry,
                existingRating: existing?.rating,
                existingComment: existing?.comment
            ) {
                updateLibraryReview(for: subject, rating: restored.rating, comment: restored.comment)
                restoredReviews += 1
            }
            // 这一份被用户点过「不喜欢」就不替他改主意。
            if entry.liked, !isLiked(songID: targetID), !isDisliked(songID: targetID),
               !toLike.contains(targetID) {
                toLike.append(targetID)
            }
        }
        guard entries.count != loadedCarriedSongMarks().count else { return }
        if !toLike.isEmpty { likeSongs(toLike) }
        storeCarriedSongMarks(entries)
        plog("🏷️ Restored carried marks: reviews=\(restoredReviews) liked=\(toLike.count), \(entries.count) still waiting")
    }

    /// 从备份恢复时曲库里还没有的歌: 评分和喜欢记进同一本账, 扫到了自动补上。
    func addCarriedSongMarks(_ entries: [CarriedSongMarks]) {
        if deferringSmallStateMutation({ [weak self] in self?.addCarriedSongMarks(entries) }) { return } // S7c: 只动标记的账本
        let fresh = entries.filter(\.hasMarks)
        guard !fresh.isEmpty else { return }
        storeCarriedSongMarks(CarriedSongMarksPolicy.merging(loadedCarriedSongMarks(), adding: fresh))
        scheduleCarriedMarksResolution()
    }

    /// 还在等的标记, 导出备份时一起带上。会在第一次调用时读盘, 别在视图的 body 里调。
    func carriedSongMarksList() -> [CarriedSongMarks] {
        loadedCarriedSongMarks().values.sorted { $0.id < $1.id }
    }

    /// 设置页出现时调一次, 让 `carriedSongMarksCount` 反映盘上的那份。
    func loadCarriedSongMarksIfNeeded() {
        guard !isPreparing else { return }
        _ = loadedCarriedSongMarks()
    }

    /// 设置页「清除待找回的标记」: 用户确认那些歌不会再回来了。
    func discardCarriedSongMarks() {
        if deferringSmallStateMutation({ [weak self] in self?.discardCarriedSongMarks() }) { return } // S7c: 同上
        guard !loadedCarriedSongMarks().isEmpty else { return }
        carriedSongMarksResolutionTask?.cancel()
        carriedSongMarksResolutionTask = nil
        storeCarriedSongMarks([:])
    }

    #if DEBUG
    func resolveCarriedSongMarksForTesting() async {
        let entries = Array(loadedCarriedSongMarks().values)
        guard !entries.isEmpty else { return }
        let candidates = catalogScopedSongs(.visible)
        let cache = playlistEntryMatchKeyCache
        let resolutions = await Task.detached(priority: .utility) {
            Self.matchCarriedMarks(entries, against: candidates, keyCache: cache)
        }.value
        applyCarriedMarks(resolutions)
    }

    var carriedSongMarksForTesting: [String: CarriedSongMarks] { loadedCarriedSongMarks() }

    func resolvePlaylistPendingEntriesForTesting() {
        guard !playlistPendingEntries.isEmpty else { return }
        applyPendingResolutions(Self.matchPendingEntries(
            playlistPendingEntries, against: catalogScopedSongs(.visible), keyCache: playlistEntryMatchKeyCache
        ))
    }
    #endif

    func otherCopies(of targets: [Song]) -> [String: [Song]] {
        guard !targets.isEmpty else { return [:] }
        let coarseKeys = Set(targets.map { Self.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        guard !coarseKeys.isEmpty,
              let lookup = lookupOutsideTheModel,
              let matching = try? lookup.songs(titleMatching: { coarseKeys.contains(Self.coarseTitleKey($0)) })
        else { return [:] }
        let candidates = matching.filter { isVisibleOutsideTheModel($0) && admittedOutsideTheModel($0) != nil }
        guard candidates.count > 1 else { return [:] }
        let matcher = PlaylistEntryMatcher(songs: candidates)
        var result: [String: [Song]] = [:]
        for song in targets {
            let copies = matcher.match(PlaylistEntryMatcher.subject(of: song)).confident.filter {
                $0.id != song.id && $0.sourceID != song.sourceID
            }
            if !copies.isEmpty { result[song.id] = copies }
        }
        return result
    }

    nonisolated static func coarseTitleKey(_ title: String) -> String {
        let head = title.prefix { !"([（【［".contains($0) }
        return String(head.lowercased().filter { !$0.isWhitespace })
    }

    func rawSongIDs(forPlaylist playlistID: String) -> [String] {
        playlistSongIDs[playlistID] ?? []
    }

    func storedSongsIfAnswerable(forPlaylist playlistID: String) -> [Song]? {
        guard let lookup = lookupOutsideTheModel else { return nil }
        let excluded = mirrorSongExclusions[playlistID]
        let ids = rawSongIDs(forPlaylist: playlistID).filter { excluded?.contains($0) != true }
        return storedSongsOutsideTheModel(ids, lookup: lookup, observed: false)?.compactMap { $0 }
    }

    func appleMusicFolderCollections(availableSongs: [Song]) -> [LibraryFolderVirtualCollectionDescriptor] {
        appleMusicFolderSnapshot().collections(availableSongs: availableSongs)
    }

    func appleMusicFolderSnapshot() -> AppleMusicFolderSnapshot {
        let sourceID = AppleMusicLibraryIdentity.sourceID
        let enabled = appleMusicLibrarySyncEnabled && appleMusicSourceInstalled && !disabledSourceIDs.contains(sourceID)
        let mirrors = enabled ? allPlaylists.filter {
            !$0.isDeleted && !isMirrorPlaylistSuppressed($0.id)
                && $0.id.hasPrefix(AppleMusicLibraryIdentity.userPlaylistIDPrefix)
        } : []
        return AppleMusicFolderSnapshot(
            enabled: enabled,
            includesLibrarySongs: !isMirrorPlaylistSuppressed(AppleMusicLibraryIdentity.systemPlaylistID),
            userMirrors: mirrors, playlistSongIDs: playlistSongIDs
        )
    }

    struct AppleMusicFolderSnapshot: Sendable {
        let enabled: Bool
        let includesLibrarySongs: Bool
        let userMirrors: [Playlist]
        // crash-pattern: allow song-id-collection-property Apple Music 镜像歌单成员投影输入
        let playlistSongIDs: [String: [String]]

        func collections(availableSongs: [Song]) -> [LibraryFolderVirtualCollectionDescriptor] {
            guard enabled else { return [] }
            let sourceID = AppleMusicLibraryIdentity.sourceID
            let userMirrors = userMirrors.sorted { lhs, rhs in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
            var availableIDs: [String] = []
            var availableIDSet = Set<String>()
            for index in availableSongs.indices where availableSongs[index].sourceID == sourceID {
                let id = availableSongs[index].id
                if availableIDSet.insert(id).inserted { availableIDs.append(id) }
            }

            var librarySongIDs: [String] = []
            var seenLibrarySongIDs = Set<String>()
            for songID in playlistSongIDs[AppleMusicLibraryIdentity.systemPlaylistID] ?? []
            where availableIDSet.contains(songID) && seenLibrarySongIDs.insert(songID).inserted {
                librarySongIDs.append(songID)
            }
            librarySongIDs.append(contentsOf: availableIDs.filter {
                seenLibrarySongIDs.insert($0).inserted
            })

            var collections: [LibraryFolderVirtualCollectionDescriptor] = []
            if includesLibrarySongs {
                collections.append(LibraryFolderVirtualCollectionDescriptor(
                    sourceID: sourceID,
                    identity: AppleMusicLibraryIdentity.systemPlaylistID,
                    displayName: String(localized: "library_folder_apple_music_library_songs"),
                    kind: .librarySongs,
                    songIDs: librarySongIDs
                ))
            }

            var playlistMembership = Set<String>()
            for playlist in userMirrors {
                var seenSongIDs = Set<String>()
                let memberIDs = (playlistSongIDs[playlist.id] ?? []).filter {
                    availableIDSet.contains($0) && seenSongIDs.insert($0).inserted
                }
                playlistMembership.formUnion(memberIDs)
                let trimmedName = playlist.name.trimmingCharacters(in: .whitespacesAndNewlines)
                collections.append(LibraryFolderVirtualCollectionDescriptor(
                    sourceID: sourceID,
                    identity: playlist.id,
                    displayName: trimmedName.isEmpty
                        ? String(localized: "library_folder_apple_music_unnamed_playlist")
                        : trimmedName,
                    kind: .playlist,
                    songIDs: memberIDs
                ))
            }

            if !userMirrors.isEmpty {
                let notInPlaylist = librarySongIDs.filter { !playlistMembership.contains($0) }
                if !notInPlaylist.isEmpty {
                    collections.append(LibraryFolderVirtualCollectionDescriptor(
                        sourceID: sourceID,
                        identity: AppleMusicLibraryIdentity.notInPlaylistCollectionID,
                        displayName: String(localized: "library_folder_apple_music_not_in_playlist"),
                        kind: .notInPlaylist,
                        songIDs: notInPlaylist
                    ))
                }
            }
            return collections
        }
    }

    /// Cross-device identities that have not resolved on this device yet.
    ///
    /// These must be included again when a locally-dirty playlist is saved
    /// after merging a fetched CloudKit record. Otherwise a song that exists
    /// only on the other device is kept in the local pending bucket but is
    /// silently removed from the next CloudKit payload.
    func pendingSongIdentities(forPlaylist playlistID: String) -> [SongIdentity] {
        let cutoff = Date().addingTimeInterval(-Self.pendingIdentityTTL)
        return (pendingPlaylistIdentities[playlistID] ?? [])
            .filter { $0.firstSeenAt.timeIntervalSinceReferenceDate >= cutoff.timeIntervalSinceReferenceDate }
            .map(\.identity)
    }

    /// Snapshot of recent playback song IDs — used by CloudKit sync.
    var recentPlaybackSongIDsForSync: [String] { recentPlaybackSongIDs }

    /// Wipe playback history (in response to a remote deletion).
    func clearPlaybackHistory() {
        // S2: 播放历史在发布时被存储里的值整体覆盖, 现在清只会清到空数组。
        if deferringSmallStateMutation({ [weak self] in self?.clearPlaybackHistory() }) { return }
        recentPlaybackSongIDs.removeAll()
        persistSnapshot()
    }

    /// Apply a playlist record + its song list pulled from CloudKit. Does not
    /// re-broadcast a local change notification.
    ///
    /// When `identities` is provided (records pushed from clients that
    /// understand `SongIdentity`), each entry is resolved through the 3-tier
    /// matcher: exact `songID` → `(cloudAccountID, filePath)` → fuzzy
    /// `(title, artistName?, duration ±1s)`. Entries that resolve land in
    /// the playlist; entries that don't are stashed in
    /// `pendingPlaylistIdentities` and retried on every subsequent songs
    /// mutation, so a playlist pulled before the cloud scan completes still
    /// fills in afterwards rather than dropping permanently.
    ///
    /// When `identities` is nil (legacy records from older clients), the
    /// raw `songIDs` retain their first occurrence — `songs(forPlaylist:)`
    /// filters unavailable songs at display time.
    @discardableResult
    func applyRemotePlaylist(
        _ playlist: Playlist,
        songIDs: [String],
        identities: [SongIdentity]? = nil
    ) -> Bool {
        // S2: 冲突判定要比对发布后的本地行, 身份解析也要在有歌之后再做;
        // 返回 false (= 远端值胜出) 让调用方不要立刻回推本地值。
        // CK-b: 歌曲模型放掉之后, 这一批的身份候选已经从曲库目录读好(`resolvingRemoteIdentities`)时当场做。
        if deferringRemoteMembership(identities: identities, { [weak self] in
            _ = self?.applyRemotePlaylist(playlist, songIDs: songIDs, identities: identities)
        }) { return false }
        if let index = allPlaylists.firstIndex(where: { $0.id == playlist.id }) {
            if PlaylistReconciliationPolicy.winner(
                local: allPlaylists[index],
                remote: playlist
            ) == .local {
                // 同一次写入不回推(见 `isEquivalent`); 只有本地确实更新才让调用方重申。
                return !PlaylistReconciliationPolicy.isEquivalent(
                    local: allPlaylists[index],
                    remote: playlist
                )
            }
            allPlaylists[index] = withLocalPinnedSongIDs(playlist, identities: identities)
        } else {
            allPlaylists.append(withLocalPinnedSongIDs(playlist, identities: identities))
        }

        if let identities, !identities.isEmpty {
            let (resolved, unresolved) = resolveIdentitiesPartitioned(identities, preservingUnresolvedOrder: true)
            playlistSongIDs[playlist.id] = resolved
            updatePendingPlaylistIdentities(playlistID: playlist.id, with: unresolved)
            if !unresolved.isEmpty {
                plog("PendingIdentity: playlist \(playlist.id.prefix(8)) has \(unresolved.count) waiting for this device's songs")
            }
        } else {
            var seen = Set<String>()
            playlistSongIDs[playlist.id] = songIDs.filter { seen.insert($0).inserted }
        }
        if playlist.isPurged {
            playlistSongIDs[playlist.id] = nil
            pendingPlaylistIdentities[playlist.id] = nil
        }
        // 远端这份现在就是本机与云端一致的状态: 记成下次合并的基线。
        playlistSyncBaseSongIDs[playlist.id] = playlist.isPurged ? nil : playlistSongIDs[playlist.id]

        sortPlaylists()
        scheduleRemotePlaylistDurabilityLedgerWrite()
        persistSnapshot()
        playlistCollectionRevision &+= 1
        return false
    }

    /// 本机的歌单记录保存成功: 服务器上现在就是这份曲目表, 记成下次合并的基线。
    func markPlaylistSynced(id: String, songIDs: [String]) {
        guard !MirrorPlaylistIdentity.isMirrorPlaylist(id),
              LibraryArtworkOwner.fromCloudRecordID(id) == nil,
              playlistSyncBaseSongIDs[id] != songIDs else { return }
        playlistSyncBaseSongIDs[id] = songIDs
        // 基线丢了只是退化成并集合并, 不值得为它立刻整库落盘。
        persistSnapshot(after: Self.lowPriorityPortableSnapshotDelay)
    }

    /// 别的设备记的置顶是它那边的歌曲 id(#412), 借同一份成员身份表翻成本机的成员 id。
    /// 身份对不上、还在等本机扫到的歌, 成员表里先留着对方的 id 占位, 置顶也跟着那个占位。
    /// 没有身份表(旧版本推来的记录)就原样用。
    private func withLocalPinnedSongIDs(_ playlist: Playlist, identities: [SongIdentity]?) -> Playlist {
        guard !playlist.pinnedSongIDs.isEmpty, let identities, !identities.isEmpty else { return playlist }
        let remotePinned = Set(playlist.pinnedSongIDs)
        var seen = Set<String>()
        let pinnedIdentities = identities.filter {
            remotePinned.contains($0.songID) && seen.insert($0.songID).inserted
        }
        var localIDs: [String: String] = [:]
        if !pinnedIdentities.isEmpty {
            let resolutionIndex = makeIdentityResolutionIndex(for: pinnedIdentities)
            for identity in pinnedIdentities {
                if let songID = resolveIdentity(identity, using: resolutionIndex) {
                    localIDs[identity.songID] = songID
                } else if let entry = PlaylistPendingEntry(syncIdentity: identity) {
                    localIDs[identity.songID] = entry.id
                } else {
                    localIDs[identity.songID] = identity.songID
                }
            }
        }
        var translated = playlist
        translated.pinnedSongIDs = PlaylistPinnedSongsPolicy.translated(playlist.pinnedSongIDs, localIDs: localIDs)
        return translated
    }

    /// Merge a server-side playlist update into the existing local playlist.
    /// Used by CloudKit's conflict path so server-only adds aren't lost.
    /// Server identities flow through the same resolver as `applyRemotePlaylist`;
    /// IDs that resolve are unioned with the local list, IDs that don't go
    /// to pending so the next scan can backfill them.
    @discardableResult
    func mergeRemotePlaylist(
        _ playlist: Playlist,
        baseSongIDs: [String],
        additionalIdentities: [SongIdentity]
    ) -> Bool {
        // S2: 同 `applyRemotePlaylist`; 返回 false 表示本地没有胜出。S7c: 模型不在内存里时同 CK-b, 候选还要盖住这张歌单在等的身份。
        if deferringRemoteMembership(identities: remoteMergeIdentities(playlistID: playlist.id, additionalIdentities), { [weak self] in
            _ = self?.mergeRemotePlaylist(
                playlist,
                baseSongIDs: baseSongIDs,
                additionalIdentities: additionalIdentities
            )
        }) { return false }
        let previousPlaylist = allPlaylists.first { $0.id == playlist.id }
        let previousSongIDs = playlistSongIDs[playlist.id]
        let previousPending = pendingPlaylistIdentities[playlist.id]
        var localWon = false
        var reconciled = playlist
        if let index = allPlaylists.firstIndex(where: { $0.id == playlist.id }) {
            if PlaylistReconciliationPolicy.winner(
                local: allPlaylists[index],
                remote: playlist
            ) == .local {
                localWon = true
                reconciled = allPlaylists[index]
            } else {
                // 远端版本更新: 置顶也以它为准(本机同时做的置顶在本机版本胜出时才保留)。
                reconciled = withLocalPinnedSongIDs(playlist, identities: additionalIdentities)
                allPlaylists[index] = reconciled
            }
        } else {
            reconciled = withLocalPinnedSongIDs(playlist, identities: additionalIdentities)
            allPlaylists.append(reconciled)
        }

        let (resolved, unresolved) = resolveIdentitiesPartitioned(additionalIdentities, preservingUnresolvedOrder: true)
        if !unresolved.isEmpty {
            plog("PendingIdentity: merged playlist \(playlist.id.prefix(8)) has \(unresolved.count) waiting for this device's songs")
        }
        // 扫描已完成但延迟重试尚未执行时，先把本机成员与同步基线中的旧 id 对齐。
        let waiting = previousPending?.map(\.identity) ?? []
        let waitingIndex = makeIdentityResolutionIndex(for: waiting)
        var replacements: [String: String] = [:]
        for identity in waiting {
            if let id = resolveIdentity(identity, using: waitingIndex) { replacements[identity.songID] = id }
        }
        func resolvedSlots(_ ids: [String]) -> [String] {
            ids.map { replacements[$0] ?? $0 }
        }
        // 冲突回调可能带着上传开始时的旧曲目表，期间本机新做的置顶、增删仍以当前库为准。
        let baseSongIDs = resolvedSlots(previousSongIDs ?? baseSongIDs)
        // `baseSongIDs` 是本机现在的曲目表。有上次同步的基线就做三方合并: 基线里有而
        // 一边没有的, 是那一边删掉的, 不能再从另一边并回来; 没有基线(旧快照)才退化
        // 成并集 —— 那种情况下一台删歌、另一台同时改, 被删的歌会回来。
        let orderedCandidates = localWon ? baseSongIDs + resolved : resolved + baseSongIDs
        var seen = Set<String>()
        let merged: [String]
        if let syncBase = playlistSyncBaseSongIDs[playlist.id] {
            let syncBase = resolvedSlots(syncBase)
            let removedLocally = Set(syncBase).subtracting(baseSongIDs)
            let removedRemotely = Set(syncBase).subtracting(resolved)
            merged = orderedCandidates.filter {
                !removedLocally.contains($0) && !removedRemotely.contains($0) && seen.insert($0).inserted
            }
        } else {
            merged = orderedCandidates.filter { seen.insert($0).inserted }
        }
        playlistSongIDs[reconciled.id] = merged
        updatePendingPlaylistIdentities(playlistID: reconciled.id, with: unresolved)
        if reconciled.isPurged {
            playlistSongIDs[reconciled.id] = nil
            pendingPlaylistIdentities[reconciled.id] = nil
            playlistSyncBaseSongIDs[reconciled.id] = nil
        } else if !localWon,
                  merged != resolved,
                  let index = allPlaylists.firstIndex(where: { $0.id == reconciled.id }) {
            // 合并了本机增删后不再是远端原来的曲目表，必须提升版本，避免其它设备
            // 按「同一版本」跳过合并结果，或再次拉取时把已删的成员带回来。
            allPlaylists[index].syncRevision = max(0, playlist.syncRevision) + 1
            allPlaylists[index].syncWriterID = playlistSyncWriterID
            allPlaylists[index].syncOperationID = UUID().uuidString
            reconciled = allPlaylists[index]
        }
        if !reconciled.isPurged {
            // 合并结果马上会随待传的保存推上去, 它就是下一次合并的基线。
            playlistSyncBaseSongIDs[reconciled.id] = merged
        }

        // 合并前后完全一样(典型是源类型指纹重置后本机重排、又原样拉回来的那些)
        // 就不再落盘: 每次都是整库快照, 一次全量拉取会被拖成几十次整库重写。
        if allPlaylists.first(where: { $0.id == reconciled.id }) == previousPlaylist,
           playlistSongIDs[reconciled.id] == previousSongIDs,
           pendingPlaylistIdentities[reconciled.id] == previousPending {
            return localWon
        }

        sortPlaylists()
        scheduleRemotePlaylistDurabilityLedgerWrite()
        persistSnapshot()
        playlistCollectionRevision &+= 1
        return localWon
    }

    /// Replace the local playback history with one pulled from CloudKit.
    /// Identity resolution mirrors `applyRemotePlaylist` — unresolved
    /// entries hang in `pendingHistoryIdentities` until a matching song
    /// shows up locally.
    func applyRemotePlaybackHistory(
        songIDs: [String],
        identities: [SongIdentity]? = nil
    ) {
        // S2: 播放历史在发布时整体拷回, 身份解析也需要发布后的歌曲行。CK-b: 同 `applyRemotePlaylist`。
        if deferringRemoteMembership(identities: identities, { [weak self] in
            self?.applyRemotePlaybackHistory(songIDs: songIDs, identities: identities)
        }) { return }
        let previousSongIDs = recentPlaybackSongIDs
        let previousPending = pendingHistoryIdentities
        // 远端那份排在前面(那台设备刚放过), 本机独有的最近播放接在后面。以前是
        // 整份替换: 本机刚放的一首还没轮到五分钟节流上传, 别的设备一条记录到了,
        // 它就从「最近播放」里消失, 也再没机会传出去。
        let incoming: [String]
        if let identities, !identities.isEmpty {
            let (resolved, unresolved) = resolveIdentitiesPartitioned(identities)
            incoming = resolved
            updatePendingHistoryIdentities(with: unresolved)
        } else {
            incoming = songIDs
        }
        var seen = Set<String>()
        recentPlaybackSongIDs = Array((incoming + previousSongIDs).filter { seen.insert($0).inserted }.prefix(100))
        // 拉回来的就是本机已有的那份时不必再整库落盘。
        guard recentPlaybackSongIDs != previousSongIDs
            || pendingHistoryIdentities != previousPending else { return }
        persistSnapshot()
    }

    /// Merge a server-side playback history update into the local list.
    /// Used by CloudKit's conflict path; mirrors `mergeRemotePlaylist`.
    func mergeRemotePlaybackHistory(
        baseSongIDs: [String],
        additionalIdentities: [SongIdentity]
    ) {
        // S2: 同上。S7c: 同 CK-b。
        if deferringRemoteMembership(identities: additionalIdentities, { [weak self] in
            self?.mergeRemotePlaybackHistory(
                baseSongIDs: baseSongIDs,
                additionalIdentities: additionalIdentities
            )
        }) { return }
        let previousSongIDs = recentPlaybackSongIDs
        let previousPending = pendingHistoryIdentities
        let (resolved, unresolved) = resolveIdentitiesPartitioned(additionalIdentities)
        var seen = Set<String>()
        let merged = (baseSongIDs + resolved).filter { seen.insert($0).inserted }
        recentPlaybackSongIDs = Array(merged.prefix(100))
        updatePendingHistoryIdentities(with: unresolved)
        // 合并结果与本机相同(全量重拉时的常态)就不必整库落盘。
        guard recentPlaybackSongIDs != previousSongIDs
            || pendingHistoryIdentities != previousPending else { return }
        persistSnapshot()
    }

    // MARK: - Identity resolution & pending flush

    /// Walk a batch of identities through the 3-tier resolver, splitting
    /// them into "matched a local song" and "still no match" groups.
    private func resolveIdentitiesPartitioned(
        _ identities: [SongIdentity],
        preservingUnresolvedOrder: Bool = false
    ) -> (resolved: [String], unresolved: [SongIdentity]) {
        let resolutionIndex = makeIdentityResolutionIndex(for: identities)
        var resolved: [String] = []
        var unresolved: [SongIdentity] = []
        // 不同设备的记录可能落到本机同一首歌；重复 ID 会让懒加载列表留下空白行。
        var seen = Set<String>()
        for identity in identities {
            if let songID = resolveIdentity(identity, using: resolutionIndex) {
                if seen.insert(songID).inserted { resolved.append(songID) }
            } else if let entry = PlaylistPendingEntry(syncIdentity: identity) {
                // 别的设备上置灰的条目: 原位保留成本机的占位, 由本机曲库去点亮。
                if playlistPendingEntries[entry.id] == nil { playlistPendingEntries[entry.id] = entry }
                if seen.insert(entry.id).inserted { resolved.append(entry.id) }
            } else {
                unresolved.append(identity)
                if preservingUnresolvedOrder, seen.insert(identity.songID).inserted {
                    resolved.append(identity.songID)
                }
            }
        }
        return (resolved, unresolved)
    }

    struct IdentityCloudPathKey: Hashable, Sendable {
        let accountID: String
        let filePath: String
    }

    struct IdentityResolutionIndex: Sendable {
        var songIDByCloudPath: [IdentityCloudPathKey: String]
        /// 每个被问到的标题上有哪些歌(库内顺序),第 3 级按它们比时长与艺人。
        var titleCandidates: [String: [IdentityTitleCandidate]]
        /// 本机文件源里, 每个被问到的相对路径上有哪些歌。
        var deviceLocalPathCandidates: [String: [SongIdentityDeviceLocalPathMatch.Candidate]] = [:]
        /// 曲库目录作答时(CK-b,模型不在内存里):这一批要问「在不在」的 id 里在的那些,事先一次读出来。
        /// nil:逐首问 `songForSynchronization`(模型在内存里时)。
        // crash-pattern: allow song-id-collection-property 一批 iCloud 记录的成员身份加上不超过物化上限的候选行,用完即丢
        var presentSongIDs: Set<String>?
    }

    struct IdentityTitleCandidate: Sendable {
        let songID: String
        let artistName: String?
        let duration: Double
    }

    /// Builds only the lookup buckets required by the pending identities.
    /// A metadata batch can otherwise perform one complete `songs.first` scan
    /// per pending playlist entry on the main actor.
    private struct IdentityResolutionCandidates: Sendable {
        var index: IdentityResolutionIndex
        var cloudPaths: [(sourceID: String, filePath: String, songID: String)]
    }

    private func makeIdentityResolutionIndex(for identities: [SongIdentity]) -> IdentityResolutionIndex {
        if identities.isEmpty {
            return IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:])
        }
        if let resolution = activeCatalogIdentityResolution,
           let index = catalogIdentityResolutionIndex(for: identities, using: resolution) {
            return index
        }
        let unresolved = identities.filter { songForSynchronization(id: $0.songID) == nil }
        guard !unresolved.isEmpty else {
            return catalogExactIDResolutionIndex(for: identities)
                ?? IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:])
        }
        if let host = catalogHost, host.pendingWrites.pendingCount > 0 {
            host.flushAuthoritativeWritesSync()
        }
        guard let lookup = lookupOutsideTheModel else {
            return catalogExactIDResolutionIndex(for: identities)
                ?? IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:])
        }
        let excludes = !deviceLocalExcludedSongIdentities.isEmpty
        guard let read = try? CatalogIdentityRead(unresolved, lookup: lookup, candidatesForStoredIDs: excludes) else {
            return catalogExactIDResolutionIndex(for: identities)
                ?? IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:])
        }
        let admittedRows = excludes ? read.rows.filter { admittedOutsideTheModel($0) != nil } : read.rows
        let candidates = Self.identityResolutionCandidates(
            for: unresolved,
            songs: admittedRows,
            deviceLocalSourceIDs: deviceLocalSourceIDsProvider?() ?? []
        )
        var index = finishIdentityResolutionIndex(candidates, identities: unresolved)
        index.presentSongIDs = Set(identities.map(\.songID).filter { songForSynchronization(id: $0) != nil })
        for row in admittedRows { index.presentSongIDs?.insert(row.id) }
        return index
    }

    private nonisolated static func identityResolutionCandidates(
        for identities: [SongIdentity], songs: [Song], deviceLocalSourceIDs: Set<String>,
        isCancelled: () -> Bool = { false }
    ) -> IdentityResolutionCandidates {
        let titles = Set(identities.compactMap { $0.title.isEmpty ? nil : $0.title })
        let paths = Set(identities.compactMap { $0.cloudAccountID == nil || $0.filePath.isEmpty ? nil : $0.filePath })
        let localPaths = deviceLocalSourceIDs.isEmpty ? [] : Set(
            identities.filter(SongIdentityDeviceLocalPathMatch.isEligible).map(\.filePath)
        )
        var result = IdentityResolutionCandidates(
            index: IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:]), cloudPaths: []
        )
        guard !titles.isEmpty || !paths.isEmpty || !localPaths.isEmpty else { return result }
        for index in songs.indices {
            if index.isMultiple(of: 256), isCancelled() { break }
            if !titles.isEmpty, titles.contains(songs[index].title) {
                result.index.titleCandidates[songs[index].title, default: []].append(IdentityTitleCandidate(
                    songID: songs[index].id, artistName: songs[index].artistName, duration: songs[index].duration
                ))
            }
            if !localPaths.isEmpty, localPaths.contains(songs[index].filePath),
               deviceLocalSourceIDs.contains(songs[index].sourceID) {
                result.index.deviceLocalPathCandidates[songs[index].filePath, default: []].append(
                    deviceLocalPathCandidate(songs[index])
                )
            }
            if !paths.isEmpty, paths.contains(songs[index].filePath) {
                result.cloudPaths.append((songs[index].sourceID, songs[index].filePath, songs[index].id))
            }
        }
        return result
    }

    private func finishIdentityResolutionIndex(
        _ candidates: IdentityResolutionCandidates, identities: [SongIdentity]
    ) -> IdentityResolutionIndex {
        var result = candidates.index
        let requested = Set(identities.compactMap { identity -> IdentityCloudPathKey? in
            guard let account = identity.cloudAccountID, !identity.filePath.isEmpty else { return nil }
            return IdentityCloudPathKey(accountID: account, filePath: identity.filePath)
        })
        var accounts: [String: String] = [:]
        var seen = Set<String>()
        for item in candidates.cloudPaths {
            if seen.insert(item.sourceID).inserted { accounts[item.sourceID] = sourceIdentityResolver?(item.sourceID) }
            guard let account = accounts[item.sourceID] else { continue }
            let key = IdentityCloudPathKey(accountID: account, filePath: item.filePath)
            if requested.contains(key), result.songIDByCloudPath[key] == nil { result.songIDByCloudPath[key] = item.songID }
        }
        return result
    }

    func prepareArtworkIdentityResolutions() async {
        let generation = songMutationGeneration
        let count = songCountsBySourceID().values.reduce(0, +)
        let now = Date()
        let pending = artworkOverridesByOwner.compactMap { key, override -> (String, SongIdentity)? in
            guard override.mode == .selectedSong, let identity = override.selectedSongIdentity,
                  !containsSong(id: identity.songID),
                  LibraryArtworkSongResolutionCachePolicy.decision(
                    cached: artworkSongIDResolutions[key], identity: identity,
                    generation: generation, songCount: count, now: now
                  ) == .resolve else { return nil }
            return (key, identity)
        }
        guard !pending.isEmpty else { return }
        let identities = pending.map(\.1)
        if let resolution = await prepareCatalogIdentityResolution(for: identities),
           readyToResolveRemoteIdentities(resolution) {
            resolvingRemoteIdentities(resolution) {
                let index = makeIdentityResolutionIndex(for: identities)
                for (key, identity) in pending where artworkOverridesByOwner[key]?.selectedSongIdentity == identity {
                    artworkSongIDResolutions[key] = LibraryArtworkSongResolutionCachePolicy.Entry(
                        identity: identity, songID: resolveIdentity(identity, using: index),
                        generation: generation, songCount: count, checkedAt: now
                    )
                }
            }
            return
        }
        let index = makeIdentityResolutionIndex(for: identities)
        for (key, identity) in pending where artworkOverridesByOwner[key]?.selectedSongIdentity == identity {
            artworkSongIDResolutions[key] = LibraryArtworkSongResolutionCachePolicy.Entry(
                identity: identity, songID: resolveIdentity(identity, using: index),
                generation: generation, songCount: count, checkedAt: now
            )
        }
    }

    func makeDeviceLocalPathIndex(for identities: [SongIdentity]) -> IdentityResolutionIndex {
        var index = IdentityResolutionIndex(songIDByCloudPath: [:], titleCandidates: [:])
        let requested = Set(
            identities.lazy.filter(SongIdentityDeviceLocalPathMatch.isEligible).map(\.filePath)
        )
        guard !requested.isEmpty,
              let sourceIDs = deviceLocalSourceIDsProvider?(),
              !sourceIDs.isEmpty else { return index }
        var present = Set<String>()
        for sourceID in sourceIDs {
            // 走完整个源,不是前 5,000 首:截断会让排在后面的歌看起来不在库里,
            // 等认领的歌单成员与播放记录因此认不出本机已有的歌。
            collectDeviceLocalPathCandidates(sourceID, requested: requested, into: &index, present: &present)
        }
        if let exact = catalogExactIDResolutionIndex(for: identities)?.presentSongIDs {
            present.formUnion(exact)
        }
        index.presentSongIDs = present
        return index
    }

    nonisolated static func deviceLocalPathCandidate(
        _ song: Song
    ) -> SongIdentityDeviceLocalPathMatch.Candidate {
        SongIdentityDeviceLocalPathMatch.Candidate(
            songID: song.id,
            title: song.title,
            duration: song.duration
        )
    }

    private func resolveIdentity(
        _ identity: SongIdentity,
        using resolutionIndex: IdentityResolutionIndex,
        exactIDOnly: Bool = false
    ) -> String? {
        // Tier 1: exact ID — same mount on both devices, or hash collision.
        if identitySongIsPresent(identity.songID, resolutionIndex) {
            return identity.songID
        }
        // Tier 1b: 本机文件源按相对路径 —— 源 id 每台设备不同, 歌刚导入时还没读标签,
        // 下面的模糊匹配对不上。前台只按 id 重试时也查这一级, 索引只含本机文件源。
        if let candidates = resolutionIndex.deviceLocalPathCandidates[identity.filePath],
           let songID = SongIdentityDeviceLocalPathMatch.match(identity, among: candidates),
           identitySongIsPresent(songID, resolutionIndex) {
            return songID
        }
        guard !exactIDOnly else { return nil }
        // Tier 2: cloud account + file path. `sourceIdentityResolver`
        // returns the `cloudAccountID` for OAuth-typed mounts (which is
        // SHA256(provider:accountUID) — stable across devices).
        if let acc = identity.cloudAccountID, !identity.filePath.isEmpty {
            let key = IdentityCloudPathKey(accountID: acc, filePath: identity.filePath)
            if let songID = resolutionIndex.songIDByCloudPath[key] {
                return songID
            }
        }
        if let accountID = identity.cloudAccountID, !identity.filePath.isEmpty,
           let retained = deviceLocalExcludedSongsByID.values.first(where: {
               sourceIdentityResolver?($0.sourceID) == accountID
                   && $0.filePath == identity.filePath
                   && songForSynchronization(id: $0.id) != nil
           }) {
            return retained.id
        }
        // Tier 3: fuzzy match — for NAS / FTP / SMB / WebDAV / local
        // sources where there's no cloud account anchor.
        if !identity.title.isEmpty {
            for candidate in resolutionIndex.titleCandidates[identity.title] ?? [] {
                if abs(candidate.duration - identity.duration) < 1.0,
                   (identity.artistName == nil || candidate.artistName == identity.artistName) {
                    return candidate.songID
                }
            }
        }
        if !identity.title.isEmpty,
           let retained = deviceLocalExcludedSongsByID.values.first(where: {
               $0.title == identity.title && abs($0.duration - identity.duration) < 1.0
                   && (identity.artistName == nil || $0.artistName == identity.artistName)
                   && songForSynchronization(id: $0.id) != nil
           }) {
            return retained.id
        }
        return nil
    }

    private func resolveArtworkSongID(
        _ identity: SongIdentity,
        for owner: LibraryArtworkOwner
    ) -> String? {
        if containsSong(id: identity.songID) {
            return identity.songID
        }
        let key = owner.storageKey
        let cached = artworkSongIDResolutions[key]
        let songCount = songCountsBySourceID().values.reduce(0, +)
        switch LibraryArtworkSongResolutionCachePolicy.decision(
            cached: cached,
            identity: identity,
            generation: songMutationGeneration,
            songCount: songCount,
            now: Date()
        ) {
        case .reuse:
            return cached?.songID
        case .verify(let songID):
            if let cached, artworkSong(songID, stillMatches: identity) {
                artworkSongIDResolutions[key] = cached.carried(
                    to: songMutationGeneration,
                    songCount: songCount
                )
                return songID
            }
        case .resolve:
            break
        }
        resolveArtworkSongIDsInOneScan(including: (key, identity))
        return artworkSongIDResolutions[key]?.songID
    }

    private func artworkSong(_ songID: String, stillMatches identity: SongIdentity) -> Bool {
        guard let song = songForSynchronization(id: songID) else { return false }
        return LibraryArtworkSongResolutionCachePolicy.song(
            title: song.title,
            artistName: song.artistName,
            duration: song.duration,
            filePath: song.filePath,
            cloudAccountID: { sourceIdentityResolver?(song.sourceID) },
            isDeviceLocalFile: { deviceLocalSourceIDsProvider?().contains(song.sourceID) ?? false },
            matches: identity
        )
    }

    private func resolveArtworkSongIDsInOneScan(including requested: (key: String, identity: SongIdentity)) {
        let generation = songMutationGeneration
        let songCount = songCountsBySourceID().values.reduce(0, +)
        let now = Date()
        var pending = [requested]
        for (key, override) in artworkOverridesByOwner where key != requested.key {
            guard override.mode == .selectedSong,
                  let identity = override.selectedSongIdentity,
                  !containsSong(id: identity.songID),
                  LibraryArtworkSongResolutionCachePolicy.decision(
                      cached: artworkSongIDResolutions[key],
                      identity: identity,
                      generation: generation,
                      songCount: songCount,
                      now: now
                  ) == .resolve else { continue }
            pending.append((key, identity))
        }
        let index = makeIdentityResolutionIndex(for: pending.map(\.identity))
        for item in pending {
            artworkSongIDResolutions[item.key] = LibraryArtworkSongResolutionCachePolicy.Entry(
                identity: item.identity,
                songID: resolveIdentity(item.identity, using: index),
                generation: generation,
                songCount: songCount,
                checkedAt: now
            )
        }
    }

    private func updatePendingPlaylistIdentities(playlistID: String, with unresolved: [SongIdentity]) {
        let existing = pendingPlaylistIdentities[playlistID] ?? []
        let merged = mergePendingIdentities(existing: existing, fresh: unresolved)
        if merged.isEmpty {
            pendingPlaylistIdentities[playlistID] = nil
        } else {
            pendingPlaylistIdentities[playlistID] = merged
        }
    }

    private func updatePendingHistoryIdentities(with unresolved: [SongIdentity]) {
        pendingHistoryIdentities = mergePendingIdentities(existing: pendingHistoryIdentities, fresh: unresolved)
    }

    private func mergePendingIdentities(
        existing: [PendingSongIdentity],
        fresh: [SongIdentity]
    ) -> [PendingSongIdentity] {
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.pendingIdentityTTL)
        let existingByIdentity = Dictionary(
            existing.map { ($0.identity, $0) },
            uniquingKeysWith: { lhs, rhs in lhs.firstSeenAt.timeIntervalSinceReferenceDate <= rhs.firstSeenAt.timeIntervalSinceReferenceDate ? lhs : rhs }
        )
        var result: [PendingSongIdentity] = []
        var seen = Set<SongIdentity>()
        for identity in fresh {
            guard !seen.contains(identity) else { continue }
            seen.insert(identity)
            let firstSeenAt = existingByIdentity[identity]?.firstSeenAt ?? now
            guard firstSeenAt > cutoff else { continue }
            result.append(PendingSongIdentity(identity: identity, firstSeenAt: firstSeenAt))
        }
        return result
    }

    /// Re-attempt resolution for every persisted pending identity. Called
    /// after any songs-collection mutation (scan finishes, backfill
    /// applies a batch). Identities that now resolve replace their reserved
    /// playlist slots / are promoted into history; identities that have aged
    /// past `pendingIdentityTTL` are dropped.
    func flushPendingIdentities(exactIDOnly: Bool = false) -> Bool {
        guard !pendingPlaylistIdentities.isEmpty || !pendingHistoryIdentities.isEmpty else { return false }

        var changed = false
        var resolvedCount = 0

        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.pendingIdentityTTL)
        var identitiesToResolve = pendingHistoryIdentities.map(\.identity)
        identitiesToResolve.reserveCapacity(
            identitiesToResolve.count
                + pendingPlaylistIdentities.values.reduce(0) { $0 + $1.count }
        )
        for pending in pendingPlaylistIdentities.values {
            identitiesToResolve.append(contentsOf: pending.lazy.map(\.identity))
        }
        let resolutionIndex = exactIDOnly
            ? (catalogExactIDResolutionIndex(for: identitiesToResolve) ?? makeDeviceLocalPathIndex(for: identitiesToResolve))
            : makeIdentityResolutionIndex(for: identitiesToResolve)

        // 歌曲分批扫到时仍填回同步时的位置；旧快照没有占位的条目才接在末尾。
        for (playlistID, pending) in pendingPlaylistIdentities {
            var stillPending: [PendingSongIdentity] = []
            var newlyResolved: [String] = []
            var replacements: [String: String] = [:]
            var expired = Set<String>()
            for entry in pending {
                if entry.firstSeenAt < cutoff {
                    expired.insert(entry.identity.songID)
                    continue
                }
                if let songID = resolveIdentity(entry.identity, using: resolutionIndex, exactIDOnly: exactIDOnly) {
                    newlyResolved.append(songID)
                    replacements[entry.identity.songID] = songID
                } else {
                    stillPending.append(entry)
                }
            }
            resolvedCount += newlyResolved.count
            if !replacements.isEmpty || !expired.isEmpty {
                func replacingSlots(_ ids: [String]) -> [String] {
                    var seen = Set<String>()
                    return ids.compactMap { id in
                        guard !expired.contains(id) else { return nil }
                        let resolved = replacements[id] ?? id
                        return seen.insert(resolved).inserted ? resolved : nil
                    }
                }
                let previous = playlistSongIDs[playlistID] ?? []
                let members = replacingSlots(previous + newlyResolved)
                if members != previous {
                    changed = true
                    playlistSongIDs[playlistID] = members
                }
                if let base = playlistSyncBaseSongIDs[playlistID] {
                    playlistSyncBaseSongIDs[playlistID] = replacingSlots(base)
                }
            }
            if stillPending != pending { changed = true }
            pendingPlaylistIdentities[playlistID] = stillPending.isEmpty ? nil : stillPending
        }

        // Playback history: resolved entries prepend (most-recent-first
        // is the existing convention); cap at 100.
        var stillPendingHistory: [PendingSongIdentity] = []
        var resolvedHistory: [String] = []
        for entry in pendingHistoryIdentities {
            if entry.firstSeenAt < cutoff { continue }
            if let songID = resolveIdentity(entry.identity, using: resolutionIndex, exactIDOnly: exactIDOnly) {
                resolvedHistory.append(songID)
            } else {
                stillPendingHistory.append(entry)
            }
        }
        resolvedCount += resolvedHistory.count
        if !resolvedHistory.isEmpty {
            var seen = Set(recentPlaybackSongIDs)
            let toAdd = resolvedHistory.filter { seen.insert($0).inserted }
            if !toAdd.isEmpty {
                changed = true
                recentPlaybackSongIDs.insert(contentsOf: toAdd, at: 0)
                recentPlaybackSongIDs = Array(recentPlaybackSongIDs.prefix(100))
            }
        }
        if stillPendingHistory != pendingHistoryIdentities { changed = true }
        pendingHistoryIdentities = stillPendingHistory
        if resolvedCount > 0 {
            let waiting = pendingHistoryIdentities.count
                + pendingPlaylistIdentities.values.reduce(0) { $0 + $1.count }
            plog("PendingIdentity: flush exactIDOnly=\(exactIDOnly) matched \(resolvedCount), \(waiting) still waiting")
        }
        return changed
    }

    #if DEBUG
    /// 单测直接跑一次待匹配身份的重试, 不等 8 秒的去抖。
    @discardableResult
    func flushPendingIdentitiesForTesting(exactIDOnly: Bool) -> Bool {
        flushPendingIdentities(exactIDOnly: exactIDOnly)
    }
    #endif

    func schedulePendingIdentityFlush(after delay: Duration = .seconds(8)) {
        schedulePlaylistPendingResolution()
        scheduleCarriedMarksResolution()
        guard !pendingPlaylistIdentities.isEmpty || !pendingHistoryIdentities.isEmpty else { return }
        let exactIDOnly = !allowsPendingIdentityFlush
        pendingIdentityFlushTask?.cancel()
        pendingIdentityFlushTask = Task { @MainActor [weak self, timer = BackgroundMaintenanceTimer(delay: delay)] in
            guard (try? await Task.sleep(for: timer.delay)) != nil, let self, !Task.isCancelled else { return }
            self.pendingIdentityFlushTask = nil
            if self.isDeferringSceneTransitionPublications {
                self.schedulePendingIdentityFlush(after: .seconds(10))
                return
            }
            guard self.hasPendingIdentityResolution else { return }
            await self.flushPendingIdentitiesOutsideTheModel(
                exactIDOnly: exactIDOnly && !self.allowsPendingIdentityFlush,
                timer: timer,
                identities: {
                    self.pendingHistoryIdentities.map(\.identity)
                        + self.pendingPlaylistIdentities.values.joined().map(\.identity)
                },
                flush: { if self.flushPendingIdentities(exactIDOnly: $0) { self.persistSnapshot() } },
                reschedule: { if self.allowsPendingIdentityFlush { self.schedulePendingIdentityFlush(after: $0) } }
            )
        }
    }

    func suspendPendingIdentityResolution() {
        allowsPendingIdentityFlush = false
        pendingIdentityFlushTask?.cancel()
        pendingIdentityFlushTask = nil
    }

    func resumePendingIdentityResolution() {
        allowsPendingIdentityFlush = true
        schedulePendingIdentityFlush()
    }

    /// 曲库此刻排着突变(发布之前、删源期间,或者歌曲模型放掉之后要整库数组的那些:等模型装回来按顺序做)。
    /// CloudKit 存同步游标之前看它:排着的做完、落了盘,游标才往前走。
    var hasQueuedMutations: Bool { !deferredMutations.isEmpty }

    /// 还有等认领的身份(别的设备的歌单成员、最近播放先到,本机的歌还没扫到)。后台唤醒的「有没有活」看它。
    var hasPendingIdentityResolution: Bool {
        !pendingPlaylistIdentities.isEmpty || !pendingHistoryIdentities.isEmpty
    }

    /// Convert a legacy CloudKit hard deletion into a durable tombstone. The
    /// caller re-uploads it so old offline clients cannot later recreate it.
    @discardableResult
    func deletePlaylistFromRemote(id: String) -> Bool {
        // S2: 要墓碑化的行要等发布之后才存在; 返回 false 让调用方稍后重试回推。
        if deferringSmallStateMutation({ [weak self] in
            _ = self?.deletePlaylistFromRemote(id: id)
        }) { return false }
        guard let index = allPlaylists.firstIndex(where: { $0.id == id }) else { return false }
        let original = allPlaylists[index]
        if !allPlaylists[index].isDeleted {
            allPlaylists[index] = stampedPlaylist(allPlaylists[index], deleting: true)
        }
        guard persistPlaylistDurabilityLedger() else {
            allPlaylists[index] = original
            return false
        }
        playlistCollectionRevision &+= 1
        persistSnapshot()
        return true
    }

    private func notifyPlaylistsChanged(_ ids: [String]) {
        playlistCollectionRevision &+= 1
        NotificationCenter.default.post(
            name: .primusePlaylistsDidChange,
            object: nil,
            userInfo: ["ids": ids]
        )
    }

    private func notifyPlaylistDeleted(_ id: String) {
        playlistCollectionRevision &+= 1
        NotificationCenter.default.post(
            name: .primusePlaylistDidDelete,
            object: nil,
            userInfo: ["id": id]
        )
    }

    private func notifySmartPlaylistsChanged(_ ids: [String]) {
        playlistCollectionRevision &+= 1
        NotificationCenter.default.post(
            name: .primuseSmartPlaylistsDidChange,
            object: nil,
            userInfo: ["ids": ids]
        )
    }

    private func notifySmartPlaylistDeleted(_ id: String) {
        playlistCollectionRevision &+= 1
        NotificationCenter.default.post(
            name: .primuseSmartPlaylistDidDelete,
            object: nil,
            userInfo: ["id": id]
        )
    }

    /// 删除来自远端 (CloudKit) 的智能歌单。不触发 changed notification 避免
    /// 回声同步。
    func deleteSmartPlaylistFromRemote(id: String) {
        // S2: 目标行要等发布之后才在集合里。
        if deferringSmallStateMutation({ [weak self] in
            self?.deleteSmartPlaylistFromRemote(id: id)
        }) { return }
        guard allSmartPlaylists.contains(where: { $0.id == id }) else { return }
        allSmartPlaylists.removeAll { $0.id == id }
        playlistCollectionRevision &+= 1
        persistSnapshot()
    }

    /// 应用来自远端 (CloudKit) 的智能歌单更新。比 Playlist 简单很多 ── 没有
    /// songID 解析问题, 因为 SmartPlaylist 只存规则定义不存歌曲列表。
    /// 返回 true 表示本机那份更新、远端副本被忽略, 调用方应把本机这份再推一次。
    @discardableResult
    func applyRemoteSmartPlaylist(_ smart: SmartPlaylist) -> Bool {
        // S2: 智能歌单集合在发布时整体拷回。
        if deferringSmallStateMutation({ [weak self] in _ = self?.applyRemoteSmartPlaylist(smart) }) { return false }
        if let idx = allSmartPlaylists.firstIndex(where: { $0.id == smart.id }) {
            guard allSmartPlaylists[idx] != smart else { return false }
            // 智能歌单没有逻辑版本号, 只能比修改时间。以前拉到什么就覆盖什么:
            // 通道关着期间的本机编辑、或者只是到得晚的一份旧副本, 都会把更新的
            // 那份冲掉。
            if Self.smartPlaylistClock(allSmartPlaylists[idx]) > Self.smartPlaylistClock(smart) {
                return true
            }
            allSmartPlaylists[idx] = smart
        } else {
            allSmartPlaylists.append(smart)
        }
        sortSmartPlaylists()
        playlistCollectionRevision &+= 1
        persistSnapshot()
        return false
    }

    private static func smartPlaylistClock(_ smart: SmartPlaylist) -> Date {
        max(smart.updatedAt, smart.deletedAt ?? .distantPast)
    }

    struct CollectionRename: Equatable, Sendable {
        let kind: LibraryFavoriteKind
        let fromTitle: String
        let fromArtist: String
        let toTitle: String
        let toArtist: String
    }

    /// 只有一整张专辑（一位艺人名下的全部歌）都挪到同一个新名字下才算改名；只挪走几首
    /// 是把歌移到别的专辑，喜欢不该跟过去。
    nonisolated static func collectionRenames(
        pairs: [(previous: Song, updated: Song)],
        originalSongs: [Song],
        oldAlbums: [String: Album],
        oldArtistNames: [String: String],
        configuration: ArtistNameConfiguration
    ) -> [CollectionRename] {
        struct Move {
            var count = 0
            var targets: Set<String> = []
            var sample: Song
        }
        var albumMoves: [String: Move] = [:]
        var artistMoves: [String: Move] = [:]
        for (previous, updated) in pairs {
            if let old = previous.albumID, let new = updated.albumID, old != new {
                albumMoves[old, default: Move(sample: updated)].count += 1
                albumMoves[old]?.targets.insert(new)
            }
            if let old = previous.artistID, let new = updated.artistID, old != new {
                artistMoves[old, default: Move(sample: updated)].count += 1
                artistMoves[old]?.targets.insert(new)
            }
        }
        guard !albumMoves.isEmpty || !artistMoves.isEmpty else { return [] }
        var albumTotals: [String: Int] = [:]
        var artistTotals: [String: Int] = [:]
        for song in originalSongs {
            if let albumID = song.albumID, albumMoves[albumID] != nil { albumTotals[albumID, default: 0] += 1 }
            if let artistID = song.artistID, artistMoves[artistID] != nil { artistTotals[artistID, default: 0] += 1 }
        }
        let unknownArtist = String(localized: "unknown_artist")
        var renames: [CollectionRename] = []
        for (oldID, move) in albumMoves.sorted(by: { $0.key < $1.key })
        where move.targets.count == 1 && move.count == albumTotals[oldID] {
            guard let album = oldAlbums[oldID],
                  let identity = AlbumGroupingPolicy.identity(
                    albumTitle: move.sample.albumTitle,
                    albumArtistName: move.sample.albumArtistName,
                    trackArtistName: move.sample.artistName,
                    unknownArtistName: unknownArtist
                  ) else { continue }
            renames.append(CollectionRename(
                kind: .album,
                fromTitle: album.title,
                fromArtist: album.artistName ?? "",
                toTitle: identity.albumTitle,
                toArtist: identity.artistName
            ))
        }
        for (oldID, move) in artistMoves.sorted(by: { $0.key < $1.key })
        where move.targets.count == 1 && move.count == artistTotals[oldID] {
            guard let oldName = oldArtistNames[oldID],
                  let newName = resolvedArtistNames(for: move.sample, configuration: configuration).first
            else { continue }
            renames.append(CollectionRename(
                kind: .artist, fromTitle: "", fromArtist: oldName, toTitle: "", toArtist: newName
            ))
        }
        return renames
    }

    func reportCollectionRenames(
        pairs: [(previous: Song, updated: Song)],
        originalSongs: [Song]
    ) {
        guard let collectionRenameHandler, !pairs.isEmpty else { return }
        var oldAlbums: [String: Album] = [:]
        var oldArtistNames: [String: String] = [:]
        for (previous, _) in pairs {
            if let albumID = previous.albumID, oldAlbums[albumID] == nil {
                oldAlbums[albumID] = visibleAlbum(id: albumID)
            }
            if let artistID = previous.artistID, oldArtistNames[artistID] == nil {
                oldArtistNames[artistID] = visibleArtist(id: artistID)?.name
            }
        }
        let renames = Self.collectionRenames(
            pairs: pairs,
            originalSongs: originalSongs,
            oldAlbums: oldAlbums,
            oldArtistNames: oldArtistNames,
            configuration: artistNameConfiguration
        )
        if !renames.isEmpty { collectionRenameHandler(renames) }
    }

    func replaceSong(_ updatedSong: Song, choosingCover selectedCover: String? = nil) {
        if let lookup = rowWritesWithoutTheModel,
           replaceSongsWithoutTheModel([updatedSong], choosingCover: selectedCover, entry: .single, lookup: lookup) {
            return
        }
        var staged = updatedSong
        if let selectedCover { staged.coverArtFileName = selectedCover }
        if queuingRowEdits(for: [staged], replay: { [weak self] rows in
            if let first = rows.first { self?.replaceSong(first) }
        }) { return }
        if deferringUntilReady({ [weak self] in
            self?.replaceSong(updatedSong, choosingCover: selectedCover)
        }) { return }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            if let lookup = lookupOutsideTheModel,
               replaceSongsWithoutTheModel([updatedSong], choosingCover: selectedCover, entry: .single, lookup: lookup) {
                return
            }
            _ = replaceSongsFallbackInCatalog([updatedSong], choosingCover: selectedCover, entry: .single)
        }
    }

    nonisolated static func sharesGroupingInputs(_ previous: Song, _ updated: Song) -> Bool {
        let sameIdentity = previous.id == updated.id
            && previous.sourceID == updated.sourceID
            && previous.filePath == updated.filePath
            && previous.title == updated.title
        guard sameIdentity else { return false }
        let sameNames = previous.albumTitle == updated.albumTitle
            && previous.artistName == updated.artistName
            && previous.albumArtistName == updated.albumArtistName
            && previous.sourceArtistNames == updated.sourceArtistNames
        guard sameNames else { return false }
        let sameMeta = previous.cueSheetPath == updated.cueSheetPath
            && previous.userMetadataEditedAt == updated.userMetadataEditedAt
        return sameMeta
            && previous.artistID != nil
            && (previous.albumID != nil || previous.albumTitle == nil)
    }

    func replaceSongs(
        _ updatedSongs: [Song],
        maintenance: LibraryMaintenanceDisposition = .deferred
    ) {
        guard !updatedSongs.isEmpty else { return }
        if let lookup = rowWritesWithoutTheModel,
           replaceSongsWithoutTheModel(updatedSongs, choosingCover: nil, entry: .batch(maintenance), lookup: lookup) {
            return
        }
        if queuingRowEdits(for: updatedSongs, replay: { [weak self] rows in
            self?.replaceSongs(rows, maintenance: maintenance)
        }) { return }
        if deferringUntilReady({ [weak self] in
            self?.replaceSongs(updatedSongs, maintenance: maintenance)
        }) { return }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            if let lookup = lookupOutsideTheModel,
               replaceSongsWithoutTheModel(updatedSongs, choosingCover: nil, entry: .batch(maintenance), lookup: lookup) {
                return
            }
            _ = replaceSongsFallbackInCatalog(updatedSongs, choosingCover: nil, entry: .batch(maintenance))
        }
    }

    func replaceSongsPreparedOffMain(
        _ updatedSongs: [Song],
        maintenance: LibraryMaintenanceDisposition = .deferred
    ) async {
        guard !updatedSongs.isEmpty else { return }
        let originals: [String: Song]? = lookupOutsideTheModel.flatMap { lookup in
            guard let fetched = try? lookup.songs(ids: updatedSongs.map(\.id)) else { return nil }
            var map: [String: Song] = [:]
            for (song, current) in zip(updatedSongs, fetched) {
                if let current { map[song.id] = current }
            }
            return map
        }
        if let preparationDelay = stableMetadataPreparationDelayForTesting {
            try? await Task.sleep(for: preparationDelay)
        }
        await waitForSourceRemoval()
        var rebasedSongs = flushPendingAssetReferencePatches(overlaying: updatedSongs)
        if let originals, let lookup = lookupOutsideTheModel,
           let latest = try? lookup.songs(ids: rebasedSongs.map(\.id)) {
            rebasedSongs = zip(rebasedSongs, latest).map { incoming, current in
                guard let original = originals[incoming.id], let current else { return incoming }
                var rebased = incoming
                if current.coverArtFileName != original.coverArtFileName { rebased.coverArtFileName = current.coverArtFileName }
                if current.lyricsFileName != original.lyricsFileName { rebased.lyricsFileName = current.lyricsFileName }
                if current.referencedMusicVideoPath != original.referencedMusicVideoPath { rebased.mvPath = current.referencedMusicVideoPath }
                return rebased
            }
        }
        if let lookup = rowWritesWithoutTheModel {
            await replacingSongsPreparedOffMainWithoutTheModel(rebasedSongs, maintenance: maintenance, lookup: lookup)
            return
        }
        replaceSongs(rebasedSongs, maintenance: maintenance)
    }

    func postArtworkInvalidation(songID: String, oldRef: String?, newRef: String?) {
        var userInfo: [AnyHashable: Any] = ["songID": songID]
        if let oldRef { userInfo["oldRef"] = oldRef }
        if let newRef { userInfo["newRef"] = newRef }
        NotificationCenter.default.post(
            name: .primuseArtworkDidInvalidate,
            object: songID,
            userInfo: userInfo
        )
    }

    /// 一批封面失效要随通知带的东西。补读写回走离主线程的准备, 在那里就建好。
    struct ArtworkInvalidationNotice: Sendable {
        // crash-pattern: allow song-id-collection-property 封面缓存单批失效通知曲目集
        let songIDs: [String]
        let references: [String]
        let batch: ArtworkInvalidationBatch

        init(_ changes: [(songID: String, oldRef: String?, newRef: String?)]) {
            var songIDs: [String] = []
            var references: [String] = []
            songIDs.reserveCapacity(changes.count)
            references.reserveCapacity(changes.count * 2)
            for change in changes {
                songIDs.append(change.songID)
                if let oldRef = change.oldRef { references.append(oldRef) }
                if let newRef = change.newRef { references.append(newRef) }
            }
            self.songIDs = songIDs
            self.references = references
            batch = ArtworkInvalidationBatch(songIDs: Set(songIDs), references: Set(references))
        }
    }

    func postArtworkInvalidations(_ notice: ArtworkInvalidationNotice) {
        NotificationCenter.default.post(
            name: .primuseArtworkDidInvalidate,
            object: nil,
            userInfo: [
                "songIDs": notice.songIDs,
                "tokens": notice.references,
                ArtworkInvalidationBatch.userInfoKey: notice.batch,
            ]
        )
    }

    // MARK: - Index Rebuild

    /// 后台重建 albums / artists 集合。songs 上的 albumID / artistID 在
    /// addSongs / replaceSong 同步路径里就近填好 (`fillDerivedIDs`), rebuildIndex
    /// 不再 mutate songs ── 它只 derive 集合, 可以扔到背景 executor 算, 算完
    /// hop 回 main actor 替换。
    ///
    /// 1w+ 首库 scale 时 main actor 几乎不阻塞: 之前 1000 次同步 rebuildIndex
    /// 累计 main thread 阻塞 ~10s, 现在 0s (后台 thread 算, main 只做数组替换)。
    ///
    /// generation 检查防止 stale 结果覆盖最新数据 ── 短时间多次 rebuildIndex
    /// 时只有最后一次的结果会 apply。

    func requestLibraryIndexMaintenance(
        _ disposition: LibraryMaintenanceDisposition,
        rebuildDerivedCollections: Bool = true
    ) {
        switch disposition {
        case .immediate:
            deferredLibraryMaintenanceTask?.cancel()
            deferredLibraryMaintenanceTask = nil
            deferredLibraryMaintenanceDeadline = nil
            deferredLibraryMaintenancePending = false
            deferredDerivedIndexMaintenancePending = false
            deferredIncrementalScanMaintenancePending = false
            spotlightIndexRevision &+= 1
            scheduleAlbumIDReconcileIfNeeded()
        case .deferred, .deferredIncremental:
            deferredLibraryMaintenancePending = true
            deferredDerivedIndexMaintenancePending =
                deferredDerivedIndexMaintenancePending || rebuildDerivedCollections
            let isIncrementalScanFlush = disposition == .deferredIncremental
            if isIncrementalScanFlush {
                deferredIncrementalScanMaintenancePending = true
            }
            guard LibraryIndexMaintenancePolicy.allowsDeferredMaintenance(
                isIncrementalScanFlush: isIncrementalScanFlush,
                deviceMaintenanceAllowed: deferredMaintenanceAllowed()
            ) else { return }
            let requestedInterval = isIncrementalScanFlush
                ? LibraryIndexMaintenancePolicy.incrementalScanMaintenanceInterval(lastRebuildSeconds: 0)
                : LibraryIndexMaintenancePolicy.maximumDeferredMaintenanceInterval
            let scheduled = deferredLibraryMaintenanceTask == nil
                ? nil
                : deferredLibraryMaintenanceDeadline.map { max(0, $0.timeIntervalSinceNow) }
            guard let interval = LibraryIndexMaintenancePolicy.deferredMaintenanceRearmInterval(
                secondsUntilScheduledFlush: scheduled,
                requestedInterval: requestedInterval
            ) else { return }
            deferredLibraryMaintenanceTask?.cancel()
            deferredLibraryMaintenanceDeadline = Date().addingTimeInterval(interval)
            deferredLibraryMaintenanceTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self.flushDeferredLibraryMaintenance()
            }
        }
    }

    func flushDeferredLibraryMaintenance(force: Bool = false) {
        deferredLibraryMaintenanceTask?.cancel()
        deferredLibraryMaintenanceTask = nil
        deferredLibraryMaintenanceDeadline = nil
        guard deferredLibraryMaintenancePending else { return }
        guard force || LibraryIndexMaintenancePolicy.allowsDeferredMaintenance(
            isIncrementalScanFlush: deferredIncrementalScanMaintenancePending,
            deviceMaintenanceAllowed: deferredMaintenanceAllowed()
        ) else { return }
        deferredLibraryMaintenancePending = false
        deferredIncrementalScanMaintenancePending = false
        deferredDerivedIndexMaintenancePending = false
        spotlightIndexRevision &+= 1
        scheduleAlbumIDReconcileIfNeeded()
    }

    private func scheduleAlbumIDReconcileIfNeeded() {
        guard !dirtyAlbumInferenceTitles.isEmpty, albumIDReconcileTask == nil else { return }
        albumIDReconcileTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            await self?.reconcileDirtyAlbumIDsInCatalog()
        }
    }

    private func migrateLegacyArtistIdentities(artists: [Artist]) {
        guard !didMigrateLegacyArtistIdentities else { return }
        didMigrateLegacyArtistIdentities = true
        var moved: [(legacy: LibraryArtworkOwner, current: LibraryArtworkOwner)] = []
        for artist in artists {
            let legacyID = Self.hashID(ArtistIdentityPolicy.legacyGroupingKey(artist.name))
            guard legacyID != artist.id else { continue }
            moved.append((
                LibraryArtworkOwner(kind: .artist, id: legacyID),
                LibraryArtworkOwner(kind: .artist, id: artist.id)
            ))
        }
        guard !moved.isEmpty else { return }
        for pair in moved {
            if let legacy = artworkOverridesByOwner[pair.legacy.storageKey],
               artworkOverridesByOwner[pair.current.storageKey] == nil {
                _ = setArtworkOverride(
                    owner: pair.current,
                    mode: legacy.mode,
                    selectedSongIdentity: legacy.selectedSongIdentity,
                    uploadedContentID: legacy.uploadedContentID
                )
            }
        }
        #if !os(tvOS)
        // 快捷入口只存在于 iOS / macOS 的资料库页, 固定项由它自己的存储改写。
        LibraryPinStorage.migrateArtistIdentities(
            renames: Dictionary(
                moved.map { ($0.legacy.id, $0.current.id) },
                uniquingKeysWith: { first, _ in first }
            )
        )
        #endif
    }

    func reloadFromDisk(preferExternalSnapshot: Bool = true) {
        if sourceRemovalInProgress {
            deferredMutations.append { [weak self] in self?.reloadFromDisk(preferExternalSnapshot: preferExternalSnapshot) }
            return
        }
        pendingSongPersistenceBatch?.seal()
        loadSnapshot(preferExternalSnapshot: preferExternalSnapshot)
    }

    func waitForPendingIndex() async {
        while let validation = startupFolderValidationTask {
            await validation.value
        }
        flushDeferredLibraryMaintenance(force: true)
        if let catalogHost {
            _ = await catalogHost.waitUntilAuthoritativeWritesCommitted()
            await reconcileDirtyAlbumIDsInCatalog()
            await catalogHost.mirror.waitUntilIdle()
            await refreshClassificationAndCountsFromTheCatalog()
        }
    }

    func remapSongIDs(_ replacements: [String: String]) {
        guard !replacements.isEmpty else { return }
        if remapSongIDsWithoutTheModel(replacements) { return }
        if deferringUntilReady({ [weak self] in self?.remapSongIDs(replacements) }) { return }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = catalogHost.flushAuthoritativeWritesSync()
            _ = remapSongIDsWithoutTheModel(replacements)
        }
    }

    func remapSongIDsInBackground(_ replacements: [String: String]) async -> Bool {
        guard !replacements.isEmpty else { return true }
        await whenUsable()
        await Task.detached(priority: .userInitiated) {}.value
        guard !Task.isCancelled else { return false }
        await waitForSourceRemoval()
        if remapSongIDsWithoutTheModel(replacements) { return true }
        if let catalogHost, hasAuthoritativeCatalog {
            _ = await catalogHost.waitUntilAuthoritativeWritesCommitted()
            return remapSongIDsWithoutTheModel(replacements)
        }
        return false
    }

    struct PreparedStartup: Sendable {
        fileprivate let storage: StartupStorage
    }

    struct StartupStorage: Sendable {
        let directory: URL
        let artistNameConfiguration: ArtistNameConfiguration
        var disabledSourceIDs: Set<String>
        var knownSourceIDs: Set<String>?
        let playlistSyncWriterID: String
        var sourceIdentityPrefixes: [String: String] = [:]
        var spokenWordClassification: SpokenWordClassificationInputs?

        var allPlaylists: [Playlist] = []
        var allSmartPlaylists: [SmartPlaylist] = []
        // crash-pattern: allow song-id-collection-property 启动准备阶段歌单成员快照
        var playlistSongIDs: [String: [String]] = [:]
        // crash-pattern: allow song-id-collection-property 启动准备阶段歌单同步基准快照
        var playlistSyncBaseSongIDs: [String: [String]] = [:]
        // crash-pattern: allow song-id-collection-property 启动准备阶段最近播放快照
        var recentPlaybackSongIDs: [String] = []
        // crash-pattern: allow song-id-collection-property 启动准备阶段墓碑身份键快照
        var deletedSongIdentities: Set<String> = []
        var deletedSongIdentityDetails: [String: LibrarySongTombstoneDetail] = [:]
        var pendingPlaylistIdentities: [String: [PendingSongIdentity]] = [:]
        var pendingHistoryIdentities: [PendingSongIdentity] = []
        var playlistPendingEntries: [String: PlaylistPendingEntry] = [:]
        var automaticArtistArtworkCatalogsBySource: [String: SourceArtistArtworkCatalog] = [:]
        var artworkOverridesByOwner: [String: LibraryArtworkOverride] = [:]
        var libraryReviewsBySubject: [String: LibraryReview] = [:]
        var libraryInsightRecordsByID: [String: LibraryInsightRecord] = [:]
        var generatedChaptersByID: [String: SpokenChapterRecord] = [:]
        var mirrorPlaylistSuppressions: [String: MirrorPlaylistSuppression] = [:]
        // crash-pattern: allow song-id-collection-property 启动准备阶段本机移除身份键快照
        var deviceLocalExcludedSongIdentities: Set<String> = []
        // crash-pattern: allow library-array-property 启动准备阶段本机移除保留曲目账本
        var deviceLocalExcludedSongsByID: [String: Song] = [:]
        var deviceLocalRemovalMetadataByID: [String: SongLocalRemovalMetadata] = [:]

        // crash-pattern: allow library-array-property 外部内联快照一次性导入权威目录的瞬时缓冲
        var importedSongs: [Song]?
        var externalSnapshotImportID: String?
        var persistenceBlockedByCorruption = false
        var albumArtistFolders: AlbumArtistFolderIndex?
        var shouldPersistSnapshot = false
        var didPublishSnapshot = false
        var persistenceBase: SnapshotPersistenceBase?
        var corruptSnapshotToArchive: URL?
        var shouldPersistDeviceLocalExclusions = false
        var shouldPersistPlaylistDurabilityLedger = false

        var isSmallStateOnly = false
        var isUpgradeMigrationSmallState = false
        var unloadedLaunchRefusal: String?
        var storeRevisionAtLaunch: Int64?
        var smallStateMilliseconds = 0

        var snapshotURL: URL { directory.appendingPathComponent("library-cache.json") }
        var backupSnapshotURL: URL { directory.appendingPathComponent("library-cache.backup.json") }
        var playlistDurabilityURL: URL { directory.appendingPathComponent("playlist-durability.json") }
        var deviceLocalExclusionURL: URL { directory.appendingPathComponent("library-device-local-excluded-songs.json") }

        var decoder: JSONDecoder {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .iso8601
            return d
        }

        func identityKey(for song: Song) -> String {
            LibrarySongAdmissionPolicy.identityKey(
                prefix: sourceIdentityPrefixes[song.sourceID],
                sourceID: song.sourceID,
                filePath: song.filePath
            )
        }

        func isExcludedOnThisDevice(_ song: Song) -> Bool {
            LibrarySongAdmissionPolicy.verdict(
                for: song,
                prefix: sourceIdentityPrefixes[song.sourceID],
                tombstones: [],
                deviceExclusions: deviceLocalExcludedSongIdentities
            ) == .blockedByDeviceExclusion
        }

        mutating func cleanImportedPlaylistsAndHistory(presentIDs: Set<String>) {
            for (playlistID, ids) in playlistSongIDs {
                let cleaned = ids.filter { presentIDs.contains($0) || playlistPendingEntries[$0] != nil }
                if cleaned.count != ids.count { playlistSongIDs[playlistID] = cleaned }
            }
            playlistPendingEntries = MusicLibrary.referencedPendingEntries(
                playlistPendingEntries, memberships: playlistSongIDs
            )
            recentPlaybackSongIDs.removeAll { !presentIDs.contains($0) }
        }

        mutating func loadSnapshot(preferExternalSnapshot: Bool = false) {
            let hasCompatibilitySnapshot = FileManager.default.fileExists(atPath: snapshotURL.path)
            let compatibilityFingerprint = hasCompatibilitySnapshot
                ? MusicLibrary.snapshotFingerprint(at: snapshotURL)
                : nil
            let catalogPath = directory.appendingPathComponent("library-catalog.sqlite").path
            let authoritativeCatalogRevision: Int64? = !preferExternalSnapshot
                ? LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath, includeZeroRevision: true)
                : nil

            if !hasCompatibilitySnapshot {
                persistenceBlockedByCorruption = false
                loadPlaylistDurabilityLedger()
                if authoritativeCatalogRevision != nil {
                    didPublishSnapshot = true
                }
                return
            }

            guard let data = try? Data(contentsOf: snapshotURL, options: .mappedIfSafe) else {
                persistenceBlockedByCorruption = true
                plog("⛔ Library snapshot exists but cannot be read; persistence disabled to protect it")
                return
            }

            var resolvedSnapshot: Snapshot?
            var canUsePersistenceBase = false
            if let decoded = try? decoder.decode(Snapshot.self, from: data) {
                if preferExternalSnapshot { externalSnapshotImportID = MusicLibrary.snapshotImportID(for: data) }
                resolvedSnapshot = decoded
                canUsePersistenceBase = true
                persistenceBlockedByCorruption = false
            } else {
                corruptSnapshotToArchive = snapshotURL.deletingLastPathComponent()
                    .appendingPathComponent("library-cache.corrupt-\(Int(Date().timeIntervalSince1970)).json")
                guard let backupData = try? Data(contentsOf: backupSnapshotURL, options: .mappedIfSafe),
                      let backup = try? decoder.decode(Snapshot.self, from: backupData) else {
                    persistenceBlockedByCorruption = true
                    plog("⛔ Library snapshot is corrupt and no valid backup exists; persistence disabled to prevent an empty overwrite")
                    return
                }
                resolvedSnapshot = backup
                persistenceBlockedByCorruption = false
                plog("⚠️ Library snapshot was corrupt; restored the last valid backup")
            }

            guard var snapshot = resolvedSnapshot else { return }
            // 快照里一首歌都没有、也没有「歌另存在目录里」的记号,而目录是权威的且写过歌:记号丢了。
            // 照内嵌快照走就是拿空表整库替换(曲库删空),再按「没有的歌」清歌单和播放记录 —— 以目录为准。
            if snapshot.separateSongStore != true, snapshot.songs.isEmpty,
               LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath) != nil {
                snapshot.separateSongStore = true
                plog("⚠️ Library snapshot has no songs and no catalog marker while the catalog holds the library; keeping the catalog")
            }
            let separateStoreRevision = snapshot.separateSongStore == true
                ? (authoritativeCatalogRevision ?? LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath, includeZeroRevision: true))
                : authoritativeCatalogRevision
            if canUsePersistenceBase, snapshot.separateSongStore == true, let compatibilityFingerprint {
                persistenceBase = SnapshotPersistenceBase(
                    snapshot: snapshot,
                    fingerprint: compatibilityFingerprint,
                    songStoreRevision: separateStoreRevision
                )
            }
            if !preferExternalSnapshot {
                do {
                    snapshot = try MusicLibrary.applyingSnapshotDelta(
                        to: snapshot, at: snapshotURL, fingerprint: compatibilityFingerprint
                    )
                } catch {
                    persistenceBlockedByCorruption = true
                    plog("⛔ Library snapshot delta is unreadable; keeping the base and delta untouched")
                }
            }

            if snapshot.separateSongStore == true {
                guard separateStoreRevision != nil else {
                    persistenceBlockedByCorruption = true
                    plog("⛔ Library snapshot keeps its songs in the catalog, which could not be read; persistence disabled to protect it")
                    return
                }
                didPublishSnapshot = true
                MusicLibrary.restorePortableArtworkAssets(snapshot, assetStore: .shared)
                applySnapshotSmallState(snapshot)
                return
            }

            didPublishSnapshot = true
            MusicLibrary.restorePortableArtworkAssets(snapshot, assetStore: .shared)
            var loadedSongs = snapshot.songs
            if !deviceLocalExcludedSongIdentities.isEmpty {
                let tombstones = Set(snapshot.deletedSongIdentities ?? [])
                var retainedIDBySegmentKey: [String: String] = [:]
                for retained in deviceLocalExcludedSongsByID.values {
                    if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: retained) {
                        retainedIDBySegmentKey[key] = retained.id
                    }
                }
                for var song in loadedSongs where isExcludedOnThisDevice(song)
                    && !tombstones.contains(identityKey(for: song)) {
                    if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                        song.id = retainedIDBySegmentKey[key] ?? song.id
                        retainedIDBySegmentKey[key] = song.id
                    }
                    deviceLocalExcludedSongsByID[song.id] = song
                }
                loadedSongs.removeAll { isExcludedOnThisDevice($0) }
                let discarded = deviceLocalExcludedSongsByID.values.filter { tombstones.contains(identityKey(for: $0)) }
                for song in discarded {
                    if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                        deviceLocalExcludedSongIdentities.remove(key)
                    }
                    deviceLocalExcludedSongsByID[song.id] = nil
                    deviceLocalRemovalMetadataByID[song.id] = nil
                }
                shouldPersistDeviceLocalExclusions = true
            }
            _ = MusicLibrary.migrateLoadedSongs(&loadedSongs, configuration: artistNameConfiguration)
            importedSongs = loadedSongs
            applySnapshotSmallState(snapshot)
            var presentIDs = Set(loadedSongs.map(\.id))
            for retained in deviceLocalExcludedSongsByID.values where !deletedSongIdentities.contains(identityKey(for: retained)) {
                presentIDs.insert(retained.id)
            }
            cleanImportedPlaylistsAndHistory(presentIDs: presentIDs)
            if let knownSourceIDs {
                disabledSourceIDs.formUnion(Set(loadedSongs.map(\.sourceID)).subtracting(knownSourceIDs))
            }
            shouldPersistSnapshot = true
        }

        mutating func applySnapshotSmallState(_ snapshot: Snapshot) {
            allPlaylists = snapshot.playlists
            automaticArtistArtworkCatalogsBySource = Dictionary(
                uniqueKeysWithValues: (snapshot.automaticArtistArtworkCatalogs ?? []).map {
                    ($0.sourceID, $0)
                }
            )
            artworkOverridesByOwner = Dictionary(
                (snapshot.artworkOverrides ?? []).map { ($0.owner.storageKey, $0) },
                uniquingKeysWith: { local, remote in
                    LibraryArtworkOverrideReconciliationPolicy.winner(
                        local: local,
                        remote: remote
                    ) == .local ? local : remote
                }
            )
            libraryReviewsBySubject = Dictionary(
                (snapshot.libraryReviews ?? []).map { ($0.subject.storageKey, $0) },
                uniquingKeysWith: { local, remote in
                    LibraryReviewReconciliationPolicy.winner(local: local, remote: remote)
                }
            )
            libraryInsightRecordsByID = Dictionary(
                (snapshot.libraryInsights ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { LibraryInsightEditing.winner($0, $1) }
            )
            generatedChaptersByID = Dictionary(SpokenChapterRecord.merge([], snapshot.generatedChapters ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            mirrorPlaylistSuppressions = Dictionary(
                uniqueKeysWithValues: (snapshot.mirrorPlaylistSuppressions ?? []).map { ($0.id, $0) }
            )
            loadPlaylistDurabilityLedger()
            allSmartPlaylists = snapshot.smartPlaylists ?? []
            playlistSongIDs = (snapshot.playlistSongIDs ?? [:]).mapValues { ids in
                var seen = Set<String>()
                return ids.filter { seen.insert($0).inserted }
            }
            playlistSyncBaseSongIDs = snapshot.playlistSyncBaseSongIDs ?? [:]
            recentPlaybackSongIDs = snapshot.recentPlaybackSongIDs ?? []
            // Old `deletedSongIDs` field stored mount-UUID-derived song.id
            // tombstones — useless after re-OAuth changes the source UUID.
            // Drop them silently; new identity-based tombstones replace.
            // 装载时对账一次: 证据表说已撤销的键不再进集合, 过了保留期的撤销
            // 记录和孤儿记录一并清掉。一次启动只跑一遍。
            let tombstoneLedger = MusicLibrary.reconciledTombstoneLedger(
                identities: snapshot.deletedSongIdentities == persistenceBase?.snapshot.deletedSongIdentities
                    ? (persistenceBase?.deletedIdentities ?? []) : Set(snapshot.deletedSongIdentities ?? []),
                details: snapshot.deletedSongIdentityDetails ?? [:]
            )
            deletedSongIdentities = tombstoneLedger.identities
            deletedSongIdentityDetails = tombstoneLedger.details
            pendingPlaylistIdentities = snapshot.pendingPlaylistIdentities ?? [:]
            pendingHistoryIdentities = snapshot.pendingHistoryIdentities ?? []
            playlistPendingEntries = snapshot.playlistPendingEntries ?? [:]
        }

        mutating func loadPlaylistDurabilityLedger() {
            if let data = try? Data(contentsOf: playlistDurabilityURL, options: .mappedIfSafe),
               let ledger = try? decoder.decode(PlaylistDurabilityLedger.self, from: data) {
                for durable in ledger.playlists {
                    if let index = allPlaylists.firstIndex(where: { $0.id == durable.id }) {
                        if PlaylistReconciliationPolicy.winner(
                            local: allPlaylists[index],
                            remote: durable
                        ) == .remote {
                            allPlaylists[index] = durable
                        }
                    } else {
                        allPlaylists.append(durable)
                    }
                }
                for suppression in ledger.mirrorPlaylistSuppressions {
                    mirrorPlaylistSuppressions[suppression.id] = suppression
                }
                for durable in ledger.artworkOverrides ?? [] {
                    if let current = artworkOverridesByOwner[durable.owner.storageKey],
                       LibraryArtworkOverrideReconciliationPolicy.winner(
                        local: current,
                        remote: durable
                       ) == .local {
                        continue
                    }
                    artworkOverridesByOwner[durable.owner.storageKey] = durable
                }
            }

            var migratedDurabilityState = false
            for index in allPlaylists.indices
            where allPlaylists[index].isDeleted
                && MirrorPlaylistIdentity.isMirrorPlaylist(allPlaylists[index].id) {
                let playlist = allPlaylists[index]
                if let key = MirrorPlaylistSuppressionPolicy.key(forPlaylistID: playlist.id) {
                    let suppression = MirrorPlaylistSuppression(
                        key: key,
                        playlistID: playlist.id,
                        displayName: playlist.name,
                        hiddenAt: playlist.deletedAt ?? playlist.updatedAt
                    )
                    mirrorPlaylistSuppressions[suppression.id] = suppression
                }
                allPlaylists[index].isDeleted = false
                allPlaylists[index].deletedAt = nil
                migratedDurabilityState = true
            }
            for index in allPlaylists.indices
            where allPlaylists[index].isDeleted
                && !MirrorPlaylistIdentity.isMirrorPlaylist(allPlaylists[index].id)
                && allPlaylists[index].deleteOperationID == nil {
                allPlaylists[index].syncRevision = max(1, allPlaylists[index].syncRevision)
                allPlaylists[index].syncWriterID = playlistSyncWriterID
                allPlaylists[index].syncOperationID = UUID().uuidString
                allPlaylists[index].deleteOperationID = UUID().uuidString
                migratedDurabilityState = true
            }
            if migratedDurabilityState {
                shouldPersistPlaylistDurabilityLedger = true
            }
        }

        mutating func loadDeviceLocalExclusions() {
            guard let data = try? Data(contentsOf: deviceLocalExclusionURL, options: .mappedIfSafe) else { return }
            guard let ledger = try? JSONDecoder().decode(DeviceLocalExclusionLedger.self, from: data) else {
                plog("Device-local song exclusions unreadable; keeping the file untouched")
                return
            }
            let resolved = ledger.resolved()
            deviceLocalExcludedSongIdentities = ledger.resolvedIdentities(
                retainedSongs: resolved.songs, sourcePrefixes: sourceIdentityPrefixes
            )
            deviceLocalExcludedSongsByID = resolved.songs
            deviceLocalRemovalMetadataByID = resolved.metadata
        }

        mutating func loadSmallStateOnly() {
            let startedAt = ProcessInfo.processInfo.systemUptime
            let catalogPath = directory.appendingPathComponent("library-catalog.sqlite").path
            let contentRevision = LibraryCatalog.authoritativeSongsContentRevision(atCatalogPath: catalogPath, includeZeroRevision: true)
            let migrating: Bool
            if contentRevision == nil {
                switch CatalogUpgradeLegacySource.detect(in: directory) {
                case .none: migrating = false
                default: migrating = true
                }
            } else {
                migrating = false
            }
            guard contentRevision != nil || migrating else {
                unloadedLaunchRefusal = "no song store"
                return
            }
            guard FileManager.default.fileExists(atPath: snapshotURL.path) else {
                if migrating {
                    loadPlaylistDurabilityLedger()
                    didPublishSnapshot = true
                    isSmallStateOnly = true
                    isUpgradeMigrationSmallState = true
                    return
                }
                unloadedLaunchRefusal = "no snapshot"
                return
            }
            let fingerprint = MusicLibrary.snapshotFingerprint(at: snapshotURL)
            guard let data = try? Data(contentsOf: snapshotURL, options: .mappedIfSafe) else {
                unloadedLaunchRefusal = "the snapshot cannot be read"
                return
            }
            var snapshot: Snapshot
            var base: SnapshotPersistenceBase?
            if MusicLibrary.snapshotKeepsSongsSeparately(data) {
                guard let decoded = try? decoder.decode(Snapshot.self, from: data) else {
                    unloadedLaunchRefusal = "the snapshot cannot be read"
                    return
                }
                snapshot = decoded
                if let fingerprint, let contentRevision {
                    base = SnapshotPersistenceBase(snapshot: snapshot, fingerprint: fingerprint, songStoreRevision: contentRevision)
                }
            } else if migrating {
                if let reader = try? TopLevelJSONArrayReader(data: data, key: "songs"),
                   let decoded = try? decoder.decode(Snapshot.self, from: reader.objectWithEmptyArray()) {
                    snapshot = decoded
                } else {
                    unloadedLaunchRefusal = "the snapshot cannot be read"
                    return
                }
            } else {
                unloadedLaunchRefusal = "the snapshot carries the songs"
                return
            }
            do {
                snapshot = try MusicLibrary.applyingSnapshotDelta(to: snapshot, at: snapshotURL, fingerprint: fingerprint)
            } catch {
                unloadedLaunchRefusal = "the snapshot delta cannot be read"
                return
            }
            persistenceBase = base
            storeRevisionAtLaunch = contentRevision
            persistenceBlockedByCorruption = false
            didPublishSnapshot = true
            MusicLibrary.restorePortableArtworkAssets(snapshot, assetStore: .shared)
            applySnapshotSmallState(snapshot)
            if let knownSourceIDs,
               let diskCatalog = try? LibraryCatalog(path: catalogPath) {
                defer { diskCatalog.close() }
                if let counts = try? diskCatalog.songCountsBySource(.everything) {
                    disabledSourceIDs.formUnion(Set(counts.keys).subtracting(knownSourceIDs))
                }
            }
            isSmallStateOnly = true
            isUpgradeMigrationSmallState = migrating
            smallStateMilliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        }
    }

    private func storageForReload(sourceIdentityPrefixes: [String: String]? = nil) -> StartupStorage {
        var storage = StartupStorage(
            directory: snapshotURL.deletingLastPathComponent(),
            artistNameConfiguration: artistNameConfiguration,
            disabledSourceIDs: disabledSourceIDs,
            playlistSyncWriterID: playlistSyncWriterID
        )
        var resolvedPrefixes = sourceIdentityPrefixes ?? [:]
        if let resolver = sourceIdentityResolver {
            for song in deviceLocalExcludedSongsByID.values where resolvedPrefixes[song.sourceID] == nil {
                resolvedPrefixes[song.sourceID] = resolver(song.sourceID)
            }
        }
        storage.sourceIdentityPrefixes = resolvedPrefixes
        storage.spokenWordClassification = SpokenWordStore.shared.classificationSnapshot
        storage.albumArtistFolders = catalogAlbumArtistFoldersReceived ? albumArtistFolders : nil
        storage.allPlaylists = allPlaylists
        storage.mirrorPlaylistSuppressions = mirrorPlaylistSuppressions
        storage.artworkOverridesByOwner = artworkOverridesByOwner
        storage.deviceLocalExcludedSongIdentities = deviceLocalExcludedSongIdentities
        storage.deviceLocalExcludedSongsByID = deviceLocalExcludedSongsByID
        storage.deviceLocalRemovalMetadataByID = deviceLocalRemovalMetadataByID
        storage.loadDeviceLocalExclusions()
        return storage
    }

    func reloadFromDiskInBackground(preferExternalSnapshot: Bool = true) async {
        await whenReady()
        await waitForPendingIndex()
        await waitForSourceRemoval()
        let baseline = storageForReload()
        readiness = .preparing
        let prepared = await Task.detached(priority: .userInitiated) {
            var storage = baseline
            storage.loadSnapshot(preferExternalSnapshot: preferExternalSnapshot)
            return PreparedStartup(storage: storage)
        }.value
        publish(prepared)
    }

    private func loadSnapshot(
        preferExternalSnapshot: Bool = false,
        preparedStartup: PreparedStartup? = nil,
        sourceIdentityPrefixes: [String: String]? = nil
    ) {
        var storage: StartupStorage
        if let preparedStartup {
            storage = preparedStartup.storage
            disabledSourceIDs = storage.disabledSourceIDs
            artistNameConfiguration = storage.artistNameConfiguration
            invalidateArtistDisplayNameCache()
        } else {
            storage = storageForReload(sourceIdentityPrefixes: sourceIdentityPrefixes)
            storage.loadSnapshot(preferExternalSnapshot: preferExternalSnapshot)
        }

        persistenceBlockedByCorruption = storage.persistenceBlockedByCorruption
        allPlaylists = storage.allPlaylists
        mirrorPlaylistSuppressions = storage.mirrorPlaylistSuppressions
        artworkOverridesByOwner = storage.artworkOverridesByOwner
        deviceLocalExcludedSongIdentities = storage.deviceLocalExcludedSongIdentities
        deviceLocalExcludedSongsByID = storage.deviceLocalExcludedSongsByID
        deviceLocalRemovalMetadataByID = storage.deviceLocalRemovalMetadataByID

        if storage.didPublishSnapshot {
            let liveReviews = libraryReviewsBySubject
            let liveChapters = generatedChaptersByID
            let liveInsights = libraryInsightRecordsByID
            copySmallStateFromStorage(storage)
            if isExternalSnapshotWriteOwned {
                for (key, review) in liveReviews {
                    libraryReviewsBySubject[key] = libraryReviewsBySubject[key].map {
                        LibraryReviewReconciliationPolicy.winner(local: review, remote: $0)
                    } ?? review
                }
                if libraryReviewsBySubject != storage.libraryReviewsBySubject {
                    deferredPersistRequested = true
                }
                let mergedChapters = SpokenChapterRecord.merge(
                    Array(storage.generatedChaptersByID.values),
                    Array(liveChapters.values)
                )
                generatedChaptersByID = Dictionary(mergedChapters.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                if generatedChaptersByID != storage.generatedChaptersByID {
                    deferredPersistRequested = true
                }
                for (id, record) in liveInsights {
                    libraryInsightRecordsByID[id] = libraryInsightRecordsByID[id].map {
                        LibraryInsightEditing.winner(record, $0)
                    } ?? record
                }
                if libraryInsightRecordsByID != storage.libraryInsightRecordsByID {
                    deferredPersistRequested = true
                }
            }
            songMutationGeneration &+= 1
            musicSongsRevision &+= 1
            visibleCacheGeneration &+= 1
            visibleLookupGeneration &+= 1
            visibleSongIndexGeneration &+= 1
            visibleSongCollectionRevision &+= 1
            visibleAlbumsRevision &+= 1
            albumArtworkLookupRevision &+= 1
            startupFolderValidationGeneration &+= 1
            startupFolderValidationTask?.cancel()
            startupFolderValidationTask = nil
        }

        let classification: SpokenWordClassificationInputs
        if preparingContentClassificationRefresh {
            preparingContentClassificationRefresh = false
            classification = SpokenWordStore.shared.classificationSnapshot
        } else if preparedStartup != nil, let preparedClassification = storage.spokenWordClassification {
            classification = preparedClassification
        } else {
            classification = SpokenWordStore.shared.classificationSnapshot
        }
        visibleContentClassification = classification
        if !preferExternalSnapshot, storage.importedSongs == nil, catalogHost?.isUpgradeMigrating == true {
            if storage.shouldPersistPlaylistDurabilityLedger {
                _ = persistPlaylistDurabilityLedger()
            }
            startUpgradeMigrationIfNeeded(sourceIdentityPrefixes: storage.sourceIdentityPrefixes)
            return
        }
        startCatalogIfNeeded()
        catalogHost?.ownerBecameReady()
        catalogHost?.revisions.setReadable(true)
        catalogHost?.mirror.updateInputs(catalogInputs())

        if let importedSongs = storage.importedSongs {
            storage.importedSongs = nil
            if let catalogHost {
                do {
                    try catalogHost.replaceAllAuthoritativeSongsSync(
                        importedSongs,
                        snapshotImportID: storage.externalSnapshotImportID,
                        writer: catalogSnapshotWriter
                    )
                    catalogRequiresExternalSnapshotRetry = false
                    unreportedExternalSnapshotFailure = false
                    pendingSnapshotImportID = nil
                } catch {
                    catalogRequiresExternalSnapshotRetry = true
                    unreportedExternalSnapshotFailure = true
                    pendingSnapshotImportID = storage.externalSnapshotImportID
                    plog("⚠️ Authoritative catalog snapshot import failed; JSON remains authoritative until retry: \(error.localizedDescription)")
                }
            }
        } else if storage.didPublishSnapshot, let catalogHost {
            catalogHost.reader.rowCache.removeAll()
            catalogHost.revisions.apply(.everything(revision: (try? catalogHost.mirror.caughtUpCatalog?.revision()) ?? 0))
        }
        catalogHost?.flushAuthoritativeWritesSync()

        if let catalog = catalogHost?.mirror.caughtUpCatalog {
            if let spoken = try? catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord, .podcast])),
               spokenWordSongIDs != spoken {
                spokenWordSongIDs = spoken
            }
            if let ambient = try? catalog.songIDSet(LibrarySongScope(kinds: [.ambient])),
               ambientSongIDs != ambient {
                ambientSongIDs = ambient
            }
            if let artists = try? catalog.firstArtistsByName(limit: Self.boundedCollectionSongLimit),
               !artists.isEmpty {
                migrateLegacyArtistIdentities(artists: artists)
            }
        }
        applyLaunchCountsFromTheCatalog()
        refreshSourceIDsWithPlayableSongs()
        catalogDidChangeWhileTheModelIsOut()
        PlayHistoryStore.shared.refreshClassification(library: self)

        markReadyBeforeDurableWrites()

        if let corruptSnapshotToArchive = storage.corruptSnapshotToArchive {
            try? FileManager.default.copyItem(at: snapshotURL, to: corruptSnapshotToArchive)
        }
        if storage.shouldPersistDeviceLocalExclusions {
            try? persistDeviceLocalExclusions()
        }
        if storage.shouldPersistPlaylistDurabilityLedger {
            _ = persistPlaylistDurabilityLedger()
        }
        if storage.didPublishSnapshot {
            schedulePendingIdentityFlush()
        }
        if storage.shouldPersistSnapshot, !catalogRequiresExternalSnapshotRetry {
            portableSnapshotNeedsInitialWrite = true
            markPortableSnapshotDirty()
            persistNow()
        }

        reconcilePreparingConfiguration()
        replayDeferredMutations()
        flushDeferredPersistenceAfterReadiness()
        notifyReadinessObservers()
        if storage.didPublishSnapshot, storage.externalSnapshotImportID == nil {
            Task { @MainActor [weak self] in
                _ = await self?.cleanPlaylistAndHistoryEntriesWithoutTheModel()
            }
        }
    }

    nonisolated static func prepareStartup(
        preferExternalSnapshot: Bool = false,
        disabledSourceIDs: Set<String> = [],
        knownSourceIDs: Set<String>? = nil,
        storageDirectory: URL? = nil,
        artistNameConfiguration: ArtistNameConfiguration? = nil,
        sourceIdentityPrefixes: [String: String] = [:],
        spokenWordClassification: SpokenWordClassificationInputs? = nil,
        withoutTheSongModel: Bool = true
    ) async -> PreparedStartup {
        let configuration = (artistNameConfiguration ?? ArtistNameConfiguration.load(from: .standard)).normalized()
        let writerID = startupPlaylistWriterID()
        let directory = storageDirectory ?? defaultStorageDirectory()
        return await Task.detached(priority: .userInitiated) {
            #if DEBUG
            if let raw = ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_DELAY_LIBRARY_READY"],
               let seconds = Double(raw), seconds > 0 {
                try? await Task.sleep(for: .seconds(min(seconds, 60)))
            }
            #endif
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var storage = StartupStorage(
                directory: directory,
                artistNameConfiguration: configuration,
                disabledSourceIDs: disabledSourceIDs,
                playlistSyncWriterID: writerID
            )
            storage.sourceIdentityPrefixes = sourceIdentityPrefixes
            storage.spokenWordClassification = spokenWordClassification
            storage.knownSourceIDs = knownSourceIDs
            storage.loadDeviceLocalExclusions()
            if withoutTheSongModel, !preferExternalSnapshot {
                let baseline = storage
                storage.loadSmallStateOnly()
                if storage.isSmallStateOnly { return PreparedStartup(storage: storage) }
                let refusal = storage.unloadedLaunchRefusal ?? "unknown"
                storage = baseline
                storage.unloadedLaunchRefusal = refusal
            }
            storage.loadSnapshot(preferExternalSnapshot: preferExternalSnapshot)
            return PreparedStartup(storage: storage)
        }.value
    }

    private nonisolated static func defaultStorageDirectory(fileManager: FileManager = .default) -> URL {
        #if os(tvOS)
        let base = fileManager.primuseDirectoryURL(for: .cachesDirectory)
        #else
        let base = fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
        #endif
        return base.appendingPathComponent("Primuse", isDirectory: true)
    }

    private nonisolated static func startupPlaylistWriterID() -> String {
        let key = "primuse.playlist.syncWriterID"
        startupPlaylistWriterIDLock.lock()
        defer { startupPlaylistWriterIDLock.unlock() }
        if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    private nonisolated static func migrateLoadedSongs(
        _ songs: inout [Song],
        configuration: ArtistNameConfiguration
    ) -> (
        repairedTextCount: Int,
        filledDerivedIDCount: Int,
        repairedDTSDurationCount: Int,
        changedSongs: [Song],
        inferredAlbumArtists: [String: String]?
    ) {
        var repairedTextCount = 0
        var filledDerivedIDCount = 0
        var repairedDTSDurationCount = 0
        var changedSongs: [Song] = []
        var repairedSongIDs = Set<String>()
        for index in songs.indices {
            if repairLegacyChineseMetadataText(in: &songs[index]) {
                repairedSongIDs.insert(songs[index].id)
            }
        }
        // 同一目录同名专辑的 album artist 归属只有整库口径才算得出来,
        // 装载时算一次, 逐首复用。网盘的父目录在扫描同步索引里, 装载时还
        // 拿不到; 发布后 `updateAlbumArtistFolders` 会按目录再整库重建一次。
        let inferred = inferredAlbumArtists(for: songs, folders: .empty, configuration: configuration)
        let memo = DerivedIDMemo()

        for index in songs.indices {
            var song = songs[index]
            let repairedText = repairedSongIDs.contains(song.id)
            let repairedDTSDuration = Self.repairedDTSDuration(for: song)
            var songWithExpectedDerivedIDs = song
            // 第一遍文本修复对这首没有改动 = 修复对它是恒等的，这里不必再跑。
            fillDerivedIDs(
                &songWithExpectedDerivedIDs,
                configuration: configuration,
                inferredAlbumArtist: inferred[song.id],
                memo: memo,
                textRepairIsNoOp: !repairedText
            )
            let needsDerivedIDs = song.artistID != songWithExpectedDerivedIDs.artistID
                || song.albumID != songWithExpectedDerivedIDs.albumID

            if let repairedDTSDuration {
                song.duration = repairedDTSDuration.duration
                if let inferredCueEndTime = repairedDTSDuration.inferredCueEndTime {
                    song.cueEndTime = inferredCueEndTime
                }
            }
            if needsDerivedIDs {
                song.artistID = songWithExpectedDerivedIDs.artistID
                song.albumID = songWithExpectedDerivedIDs.albumID
            }
            if repairedText || needsDerivedIDs || repairedDTSDuration != nil {
                songs[index] = song
                changedSongs.append(song)
            }
            if repairedText { repairedTextCount += 1 }
            if needsDerivedIDs { filledDerivedIDCount += 1 }
            if repairedDTSDuration != nil { repairedDTSDurationCount += 1 }
        }

        // 之后只改了 artistID / albumID / 时长，推断用到的字段（源、路径、专辑名、
        // 专辑艺人、艺人）没变：同一份结果交给装载时的派生重建，不再整库算第二遍。
        return (
            repairedTextCount,
            filledDerivedIDCount,
            repairedDTSDurationCount,
            changedSongs,
            inferred
        )
    }

    private nonisolated static func repairedDTSDuration(
        for song: Song
    ) -> (duration: TimeInterval, inferredCueEndTime: TimeInterval?)? {
        guard song.fileFormat == .dts,
              !song.duration.isFinite || song.duration <= 0 else {
            return AudioDurationPolicy.repairedStoredDTSDuration(
                stored: song.duration,
                fileSize: song.fileSize,
                bitRateKbps: song.bitRate,
                fileExtension: (song.filePath as NSString).pathExtension,
                format: song.fileFormat
            ).map { ($0, nil) }
        }

        if song.isCueTrack, let start = song.cueStartTime {
            if let end = song.cueEndTime, end.isFinite, end > start {
                return (end - start, nil)
            }
            if let containerDuration = AudioDurationPolicy.provisionalStandaloneDTSDuration(
                fileSize: song.fileSize,
                bitRateKbps: song.bitRate,
                fileExtension: (song.filePath as NSString).pathExtension
            ), containerDuration > start {
                return (containerDuration - start, containerDuration)
            }
            return nil
        }

        return AudioDurationPolicy.repairedStoredDTSDuration(
            stored: song.duration,
            fileSize: song.fileSize,
            bitRateKbps: song.bitRate,
            fileExtension: (song.filePath as NSString).pathExtension,
            format: song.fileFormat
        ).map { ($0, nil) }
    }

    nonisolated static func repairLegacyChineseMetadataText(in song: inout Song) -> Bool {
        guard song.userMetadataEditedAt == nil else { return false }
        let originalTitle = song.title
        let originalArtist = song.artistName
        let originalAlbum = song.albumTitle
        var changed = MediaMetadataTextRepair.repairFileBackedMetadata(in: &song)
        changed = repairLegacyChineseText(&song.title) || changed
        changed = repairLegacyChineseText(&song.artistName) || changed
        if var sourceArtistNames = song.sourceArtistNames {
            for index in sourceArtistNames.indices {
                changed = repairLegacyChineseText(&sourceArtistNames[index]) || changed
            }
            song.sourceArtistNames = sourceArtistNames
        }
        if var albumArtistName = song.albumArtistName,
           repairLegacyChineseText(&albumArtistName) {
            song.albumArtistName = albumArtistName
            changed = true
        }
        changed = repairLegacyChineseText(&song.albumTitle) || changed
        song.albumTitle = MediaMetadataTextRepair.repairedAlbumTitle(
            song.albumTitle, artist: song.artistName, albumArtist: song.albumArtistName
        )
        if song.albumTitle != originalAlbum {
            song.albumPinyin = nil
            changed = true
        }
        if song.title != originalTitle { song.titlePinyin = nil }
        if song.artistName != originalArtist { song.artistPinyin = nil }
        changed = repairLegacyChineseText(&song.genre) || changed
        return changed
    }

    private nonisolated static func repairLegacyChineseText(_ text: inout String) -> Bool {
        let repaired = FileMetadataReader.repairLegacyChineseMojibake(text)
        guard repaired != text else { return false }
        text = repaired
        return true
    }

    private nonisolated static func repairLegacyChineseText(_ text: inout String?) -> Bool {
        guard var value = text else { return false }
        let repaired = FileMetadataReader.repairLegacyChineseMojibake(value)
        guard repaired != value else { return false }
        value = repaired
        text = value
        return true
    }

    @MainActor
    private final class PendingSongPersistenceBatch {
        nonisolated let generation: Int
        // crash-pattern: allow library-array-property 单批待落盘改动缓冲
        private var songs: [String: Song] = [:]
        private var order: [String] = []
        // crash-pattern: allow song-id-collection-property 单批待落盘删除 id 缓冲
        private var deletingIDs: Set<String> = []
        /// 只换了 id 的歌(旧 id → 新 id):旧库与目录原地改名,库内位置不变。
        private var renaming: [String: String] = [:]
        private var sealedChanges: (upserts: [Song], deletingIDs: Set<String>, renaming: [String: String])?
        var isSealed: Bool { sealedChanges != nil }
        /// 并进来的最后一次改动在 `LibraryPendingSongWrites` 里的序号(没登记时为 nil)。
        var pendingWriteSequence: UInt64?

        init(generation: Int) { self.generation = generation }

        func merge(upserts: [Song], deletingIDs ids: Set<String>, renaming renames: [String: String] = [:]) {
            precondition(!isSealed)
            // 同一批里接连改名(a→b、b→c)合成一次(a→c)。
            for (oldID, newID) in renames where oldID != newID {
                if let origin = renaming.first(where: { $0.value == oldID })?.key {
                    renaming[origin] = newID
                } else {
                    renaming[oldID] = newID
                }
            }
            // Keep a deletion even when the same ID is added again: SQLite
            // must append that row in its new position, not retain its old one.
            deletingIDs.formUnion(ids)
            if !ids.isEmpty {
                order.removeAll { ids.contains($0) }
                for id in ids { songs.removeValue(forKey: id) }
            }
            for song in upserts {
                if songs[song.id] == nil { order.append(song.id) }
                songs[song.id] = song
            }
            // Bound a backlog while the preceding transaction is busy. There
            // is no timer: the writer seals and commits as soon as it can run.
            if songs.count + deletingIDs.count + renaming.count >= 512 { seal() }
        }

        @discardableResult
        func seal() -> (upserts: [Song], deletingIDs: Set<String>, renaming: [String: String]) {
            if let sealedChanges { return sealedChanges }
            let changes = (upserts: order.compactMap { songs[$0] }, deletingIDs: deletingIDs, renaming: renaming)
            sealedChanges = changes
            songs.removeAll()
            order.removeAll()
            deletingIDs.removeAll()
            renaming.removeAll()
            return changes
        }
    }

    nonisolated static func snapshotFingerprint(at url: URL) -> SnapshotFileFingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modifiedAt = attributes[.modificationDate] as? Date else {
            return nil
        }
        let nanoseconds = Int64((modifiedAt.timeIntervalSince1970 * 1_000_000_000).rounded())
        return SnapshotFileFingerprint(
            fileSize: size,
            modificationTimeNanoseconds: nanoseconds,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    func persistSongChanges(
        upserts: [Song] = [],
        deletingIDs: Set<String> = [],
        renaming: [String: String] = [:],
        needsPromptCompatibilitySnapshot: Bool = false,
        withoutTheModel: Bool = false
    ) {
        _ = withoutTheModel
        guard !upserts.isEmpty || !deletingIDs.isEmpty || !renaming.isEmpty else { return }
        guard !isPreparing || rowWritesWithoutTheModel != nil else {
            deferredPortableSnapshotPersistRequested = true
            return
        }
        songMutationGeneration &+= 1
        musicSongsRevision &+= 1
        let preDelta = capturePrePersistSongChangeDelta(
            upserts: upserts, deletingIDs: deletingIDs, renaming: renaming
        )
        #if DEBUG
        persistedSongChangeSetsForTesting?.append(
            LibraryPersistedSongChangeSet(upserts: upserts, deletingIDs: deletingIDs, renaming: renaming)
        )
        #endif
        let pendingWriteSequence = recordPendingCatalogWrites(
            upserts: upserts, deletingIDs: deletingIDs, renaming: renaming
        )
        if let catalogHost, hasAuthoritativeCatalog {
            catalogHost.enqueueAuthoritativeApply(
                upserts: upserts, deletingIDs: deletingIDs, renaming: renaming, throughSequence: pendingWriteSequence
            )
        }
        applyPostPersistSongChangeDelta(preDelta)
        if let batch = pendingSongPersistenceBatch, !batch.isSealed {
            batch.pendingWriteSequence = pendingWriteSequence ?? batch.pendingWriteSequence
            batch.merge(upserts: upserts, deletingIDs: deletingIDs, renaming: renaming)
            if needsPromptCompatibilitySnapshot { batch.seal() }
        } else {
            let batch = PendingSongPersistenceBatch(
                generation: LibrarySearchIndex.persistLibraryChangePending(defaults: searchIndexDefaults)
            )
            batch.pendingWriteSequence = pendingWriteSequence
            batch.merge(upserts: upserts, deletingIDs: deletingIDs, renaming: renaming)
            pendingSongPersistenceBatch = batch
            if needsPromptCompatibilitySnapshot { batch.seal() }

            if let catalogHost, hasAuthoritativeCatalog {
                let previous = songStoreWriteTask
                songStoreWriteTask = Task.detached(priority: .utility) { [weak self] () -> Int64? in
                    _ = await previous?.value
                    let seq = await MainActor.run { () -> UInt64? in
                        _ = batch.seal()
                        if self?.pendingSongPersistenceBatch === batch { self?.pendingSongPersistenceBatch = nil }
                        return batch.pendingWriteSequence
                    }
                    let ok = await catalogHost.waitUntilAuthoritativeWritesCommitted(throughSequence: seq)
                    guard ok else { return nil }
                    return (try? catalogHost.mirror.caughtUpCatalog?.songsContentRevision()) ?? 0
                }
            }
            enqueueSearchIndexChanges(batch: batch, after: songStoreWriteTask)
        }

        let delay: TimeInterval = (needsPromptCompatibilitySnapshot || !hasAuthoritativeCatalog)
            ? 2 : Self.lowPriorityPortableSnapshotDelay
        persistSnapshot(after: delay)
    }

    private func recordPendingCatalogWrites(
        upserts: [Song],
        deletingIDs: Set<String>,
        renaming: [String: String]
    ) -> UInt64? {
        guard let catalogHost, hasAuthoritativeCatalog, !persistenceBlockedByCorruption else {
            return nil
        }
        let mirror = catalogHost.mirror
        return catalogHost.pendingWrites.record(upserts: upserts, deletingIDs: deletingIDs, renaming: renaming) { id in
            (try? mirror.caughtUpCatalog?.song(id: id)) != nil
        }
    }

    static func snapshotDelay(forPlaylistID playlistID: String) -> TimeInterval {
        MirrorPlaylistIdentity.isMirrorPlaylist(playlistID) ? mirrorPlaylistSnapshotDelay : 2
    }

    func persistSnapshot(
        after delay: TimeInterval = 2,
        marksMutation: Bool = true,
        trigger: StaticString = #function
    ) {
        if marksMutation { markPortableSnapshotDirty() }
        let deadline = ContinuousClock.now + .seconds(delay)
        if isDeferringSceneTransitionPublications || externalSnapshotWriteOwners > 0 {
            deferredPersistRequested = true
            deferredPersistDeadline = min(deferredPersistDeadline ?? deadline, deadline)
            return
        }
        // 保留最早的截止时间: 一次 30s 的 backfill 合并写不能顶掉已经为
        // 点赞 / 评分 / 歌单编辑 / 删除墓碑武装好的 0.2s / 2s 落盘。
        if persistTask != nil, let armed = persistDeadline, armed <= deadline { return }
        persistTask?.cancel()
        persistDeadline = deadline
        // 记录真正武装的截止时间，便于区分哪些改动触发写盘；合并掉的调用不记。
        plog("💾 Library snapshot write armed in \(delay)s by \(trigger)")
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.persistTask = nil
            self.persistDeadline = nil
            self.persistNow()
        }
    }

    /// Persist the library snapshot. Only the value-type snapshot is built on
    /// the main actor (cheap struct copies); the expensive JSON encode + atomic
    /// disk write run off the main thread so a large library (every Song carries
    /// its full `lyricsText`) doesn't block the UI — backfill flushes used to
    /// stall the main actor for hundreds of ms every few seconds while encoding
    /// the whole library inline.
    func persistNow() {
        // S1: 发布前不落盘, 记账后在发布步骤补一次。
        guard smallStateIsWritable else {
            deferredPortableSnapshotPersistRequested = true
            return
        }
        // 整份替换进行中: 这是不等结果的写入方, 记下欠一次即可, 交还所有权
        // 时会按重载之后的内存状态补写。
        guard externalSnapshotWriteOwners == 0 else {
            deferredPersistRequested = true
            return
        }
        persistTask?.cancel()
        persistTask = nil
        persistDeadline = nil
        _ = enqueueSnapshotWrite()
    }

    /// 远端记录已经并进内存、CloudKit 游标马上要落盘: 已武装的短防抖写入现在就
    /// 写, 否则进程在这两秒里被杀, 游标越过的那批歌单曲目、智能歌单就再也拉不回
    /// 来了。只管两秒档: 最近播放那种 600 秒档丢了也只是几分钟的记录, 不值得为它
    /// 在每批远端事件后整库写一次。
    func flushArmedSnapshotWriteNow() {
        guard persistTask != nil, let deadline = persistDeadline,
              deadline <= ContinuousClock.now + .seconds(5) else { return }
        persistNow()
    }

    var hasPendingPortableSnapshotChanges: Bool {
        portableSnapshotNeedsInitialWrite
            || portableSnapshotMutationGeneration != portableSnapshotPersistedGeneration
            || portableSnapshotEnqueuedGeneration != nil
    }

    func markPortableSnapshotDirty() {
        // S1: 发布前不推进可移植快照的写入代际。(歌曲模型放掉之后小状态照常落盘, 见 `smallStateIsWritable`。)
        guard smallStateIsWritable else {
            deferredPortableSnapshotPersistRequested = true
            return
        }
        portableSnapshotMutationGeneration &+= 1
    }

    private func enqueueSnapshotWrite(materialize: Bool = false) -> Task<Bool, Never>? {
        guard smallStateIsWritable else {
            deferredPortableSnapshotPersistRequested = true
            return nil
        }
        guard !persistenceBlockedByCorruption, !catalogRequiresExternalSnapshotRetry else {
            if persistenceBlockedByCorruption {
                plog("⛔ Library persistence skipped because the on-disk snapshot is corrupt")
            }
            return nil
        }
        // 目录在、却暂时不是权威可读(出了错、停了、还在升级)时不写:这时写出去的快照没有歌、也没有「歌另存在
        // 目录里」的记号,下次启动会照着它把曲库删空(真机上的坏快照就是这样来的)。等目录能答了再写。
        if catalogHost != nil, !hasAuthoritativeCatalog {
            deferredPortableSnapshotPersistRequested = true
            return nil
        }
        let generation = portableSnapshotMutationGeneration
        let needsWrite = portableSnapshotNeedsInitialWrite
            || generation != portableSnapshotPersistedGeneration
            || (materialize && FileManager.default.fileExists(atPath: SnapshotDelta.url(for: snapshotURL).path))
        guard needsWrite else { return nil }
        if !materialize, portableSnapshotEnqueuedGeneration == generation,
           let persistWriteTask {
            return persistWriteTask
        }
        guard let retained = retainedSongsForSnapshotOutsideTheModel() else {
            deferredPortableSnapshotPersistRequested = true
            return nil
        }
        pendingSongPersistenceBatch?.seal()
        let snapshot = makeSnapshot(songs: retained, separateSongStore: hasAuthoritativeCatalog)
        let url = snapshotURL
        let backupURL = backupSnapshotURL
        let pendingSongStoreWrite = songStoreWriteTask
        let activeCatalogHost = catalogHost
        let capturedStoreRevision = pendingSongStoreWrite == nil
            ? (try? catalogHost?.mirror.caughtUpCatalog?.songsContentRevision())
            : nil
        let persistenceState = snapshotPersistenceState
        let currentDeletedIdentities = deletedSongIdentities
        let previous = persistWriteTask
        let task = Task.detached(priority: .utility) {
            let previousSucceeded = await previous?.value
            let existingFileIsKnownValid = LibrarySnapshotBackupPolicy
                .existingFileIsKnownValid(previousChainedWriteSucceeded: previousSucceeded)
            var songStoreRevision = await pendingSongStoreWrite?.value ?? capturedStoreRevision
            if songStoreRevision == nil, let activeCatalogHost {
                _ = await activeCatalogHost.waitUntilAuthoritativeWritesCommitted()
                songStoreRevision = try? activeCatalogHost.mirror.caughtUpCatalog?.songsContentRevision()
            }
            do {
                _ = try autoreleasepool {
                    try Self.writeLocalSnapshot(
                        snapshot, to: url, backupURL: backupURL, state: persistenceState,
                        deletedIdentities: currentDeletedIdentities, songStoreRevision: songStoreRevision,
                        materialize: materialize,
                        existingFileIsKnownValid: existingFileIsKnownValid
                    )
                }
            } catch {
                plog("⛔ Library snapshot persistence failed: \(error.localizedDescription)")
                return false
            }
            return true
        }
        persistWriteTask = task
        portableSnapshotEnqueuedGeneration = generation
        Task { @MainActor [weak self] in
            let succeeded = await task.value
            self?.recordPortableSnapshotWriteCompletion(
                generation: generation,
                succeeded: succeeded
            )
        }
        return task
    }

    private func recordPortableSnapshotWriteCompletion(
        generation: UInt64,
        succeeded: Bool
    ) {
        if succeeded, generation == portableSnapshotMutationGeneration {
            portableSnapshotPersistedGeneration = generation
            portableSnapshotNeedsInitialWrite = false
        }
        if portableSnapshotEnqueuedGeneration == generation {
            portableSnapshotEnqueuedGeneration = nil
        }
    }

    private func retainedSongsForSnapshotOutsideTheModel() -> [Song]? {
        let candidates = deviceLocalExcludedSongsByID.values.filter {
            !deletedSongIdentities.contains(identityKey(for: $0))
        }.sorted { $0.id < $1.id }
        guard !candidates.isEmpty else { return [] }
        guard catalogHost != nil else { return candidates }
        guard let lookup = lookupOutsideTheModel,
              let stored = storedSongsOutsideTheModel(candidates.map(\.id), lookup: lookup, observed: false) else { return nil }
        return zip(candidates, stored).compactMap { candidate, row in row == nil ? candidate : nil }
    }

    private func makeSnapshot(songs: [Song], separateSongStore: Bool) -> Snapshot {
        var snapshot = Snapshot(
            songs: songs,
            playlists: allPlaylists,
            artworkOverrides: allArtworkOverrides.isEmpty ? nil : allArtworkOverrides,
            libraryReviews: allLibraryReviews.isEmpty ? nil : allLibraryReviews,
            libraryInsights: libraryInsightRecordsByID.isEmpty ? nil : allLibraryInsightRecords,
            generatedChapters: generatedChaptersByID.isEmpty ? nil : generatedChaptersByID.values.sorted { $0.id < $1.id },
            automaticArtistArtworkCatalogs: automaticArtistArtworkCatalogsBySource
                .values
                .sorted { $0.sourceID < $1.sourceID },
            artworkAssets: nil,
            // 隐藏记录只写本机的歌单账本，整库快照可能直接传给其他设备。
            mirrorPlaylistSuppressions: nil,
            smartPlaylists: allSmartPlaylists.isEmpty ? nil : allSmartPlaylists,
            playlistSongIDs: playlistSongIDs,
            playlistSyncBaseSongIDs: playlistSyncBaseSongIDs.isEmpty ? nil : playlistSyncBaseSongIDs,
            recentPlaybackSongIDs: recentPlaybackSongIDs,
            deletedSongIdentities: Array(deletedSongIdentities),
            deletedSongIdentityDetails: deletedSongIdentityDetails.isEmpty
                ? nil
                : deletedSongIdentityDetails,
            pendingPlaylistIdentities: pendingPlaylistIdentities.isEmpty ? nil : pendingPlaylistIdentities,
            pendingHistoryIdentities: pendingHistoryIdentities.isEmpty ? nil : pendingHistoryIdentities,
            playlistPendingEntries: playlistPendingEntries.isEmpty ? nil : playlistPendingEntries
        )
        if separateSongStore { snapshot.separateSongStore = true }
        return snapshot
    }

    enum PortableSnapshotExport: Sendable {
        case snapshot(Data)
        case tooLarge(songCount: Int)
        case unavailable
    }

    func portableSnapshotIncludingSongs(byteLimit: Int) async -> PortableSnapshotExport {
        guard !persistenceBlockedByCorruption else { return .unavailable }
        return await portableSnapshotFromTheCatalog(byteLimit: byteLimit)
    }

    func spokenWordBookAssignments(sourceID: String) -> [(filePath: String, bookID: String)]? {
        guard let lookup = lookupOutsideTheModel else { return nil }
        do {
            return try lookup.catalog.spokenWordBookAssignments(sourceID: sourceID)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    func continuationCatalogOutsideTheModel() async -> LibraryCatalog? {
        guard let lookup = lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)),
                  let current = lookupOutsideTheModel else { return nil }
            return current.catalog
        }
        return lookup.catalog
    }

    var discoveryCatalogNow: LibraryCatalog? {
        guard let lookup = lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        return writes.pendingCount == 0 && writes.answersLikeMemory ? lookup.catalog : nil
    }

    var exportsWithoutTheSongModel: Bool {
        isReady && !persistenceBlockedByCorruption && !catalogRequiresExternalSnapshotRetry
            && catalogAttached && lookupOutsideTheModel != nil && !hasQueuedMutations && queuedSongFieldEdits.isEmpty
    }

    private func portableSnapshotFromTheCatalog(byteLimit: Int) async -> PortableSnapshotExport {
        let started = ContinuousClock.now
        for attempt in 1...3 {
            guard exportsWithoutTheSongModel, let lookup = lookupOutsideTheModel else { return .unavailable }
            let writes = lookup.pendingWrites
            if writes.pendingCount > 0 || !writes.answersLikeMemory {
                guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(5)) else {
                    plog("☁️ whole-library export from the catalog unavailable: catalog writes not acknowledged within 5 s")
                    return .unavailable
                }
            }
            guard exportsWithoutTheSongModel, writes.pendingCount == 0, writes.answersLikeMemory,
                  let retained = retainedSongsForSnapshotOutsideTheModel(),
                  let revisionAtStart = try? lookup.catalog.revision() else { return .unavailable }
            let head = makeSnapshot(songs: [], separateSongStore: false)
            let exclusions = deviceLocalExcludedSongIdentities
            var prefixes: [String: String] = [:]
            if !exclusions.isEmpty, let counts = try? lookup.catalog.songCountsBySource(.everything) {
                for sourceID in counts.keys { prefixes[sourceID] = sourceIdentityResolver?(sourceID) }
            }
            let catalog = lookup.catalog
            let isExcluded = Self.deviceExclusionCheck(exclusions: exclusions, prefixes: prefixes)
            #if DEBUG
            let pageHook = catalogExportPageDidEncodeForTesting
            #else
            let pageHook: (@Sendable (Int) -> Void)? = nil
            #endif
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.exportFromTheCatalog(
                    head: head, catalog: catalog, retained: retained, byteLimit: byteLimit, isExcluded: isExcluded,
                    pageHook: pageHook
                )
            }.value
            guard let outcome else { return .unavailable }
            guard outcome.revision == revisionAtStart else {
                plog("☁️ whole-library export from the catalog started over: the catalog moved from revision "
                     + "\(revisionAtStart) to \(outcome.revision) before it was read attempt=\(attempt)")
                continue
            }
            let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
            let attempts = attempt > 1 ? " attempts=\(attempt)" : ""
            switch outcome.export {
            case .snapshot(let data):
                plog("☁️ whole-library snapshot exported from the catalog bytes=\(data.count) revision=\(outcome.revision) ms=\(elapsed)\(attempts)")
            case .tooLarge(let count):
                plog("☁️ whole-library snapshot from the catalog too large songs=\(count) ms=\(elapsed)\(attempts)")
            case .unavailable: break
            }
            return outcome.export
        }
        plog("☁️ whole-library export from the catalog unavailable: the catalog kept changing (3 attempts)")
        return .unavailable
    }

    private enum CatalogExportError: Error { case rowsChanged, unexpectedHead, excludedRow }

    nonisolated static func deviceExclusionCheck(
        exclusions: Set<String>, prefixes: [String: String]
    ) -> (@Sendable (Song) -> Bool)? {
        guard !exclusions.isEmpty else { return nil }
        return { @Sendable song in
            let verdict = LibrarySongAdmissionPolicy.verdict(
                for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
            )
            return verdict == .blockedByDeviceExclusion
        }
    }

    /// 在目录的一个版本里编完(`readingOneVersion`),连同那个版本的修订号;读失败为 nil。
    private nonisolated static func exportFromTheCatalog(
        head: Snapshot, catalog: LibraryCatalog, retained: [Song], byteLimit: Int, isExcluded: (@Sendable (Song) -> Bool)?,
        pageHook: (@Sendable (Int) -> Void)?
    ) -> (export: PortableSnapshotExport, revision: Int64)? {
        // 第 0 页:读事务开始之前(测试在这里插一笔先于读事务落进目录的写)。
        pageHook?(0)
        do {
            let (export, revision) = try catalog.readingOneVersion { read in
                try encodePortableSnapshotFromTheCatalog(
                    head: head, read: read, retained: retained, byteLimit: byteLimit, isExcluded: isExcluded,
                    pageHook: pageHook
                )
            }
            return (export, revision)
        } catch {
            plog("☁️ export from the catalog failed: \(error)")
            return nil
        }
    }

    /// 同 `encodePortableSnapshot`(抽样估大小,再 `encodeSnapshotForDisk` 的「最后一个键接数组」),只是歌不在一个
    /// 数组里:按目录(同一个版本)的行号列表一页一页取。抽样的下标与装好时相同(歌的总数相同、同一个步长)。
    private nonisolated static func encodePortableSnapshotFromTheCatalog(
        head: Snapshot,
        read: LibraryCatalogVersionRead,
        retained: [Song],
        byteLimit: Int,
        isExcluded: (@Sendable (Song) -> Bool)?,
        pageHook: (@Sendable (Int) -> Void)?,
        pageSize: Int = 1_000
    ) throws -> PortableSnapshotExport {
        let rowids = try read.rowids(.everything)
        let count = rowids.count + retained.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        func rows(_ page: some Collection<Int32>) throws -> [Song] {
            let fetched = try read.songs(rowids: page)
            guard fetched.count == page.count else { throw CatalogExportError.rowsChanged }
            if let isExcluded, fetched.contains(where: isExcluded) { throw CatalogExportError.excludedRow }
            return fetched
        }
        if count > 0 {
            let step = max(1, count / 512)
            let sampled = Array(stride(from: 0, to: count, by: step))
            let catalogPositions = sampled.filter { $0 < rowids.count }
            let sampledRowids = catalogPositions.map { rowids[$0] }
            let sampledSongs = try rows(sampledRowids)
            var sampledRows: [Int32: Song] = [:]
            for (rowid, song) in zip(sampledRowids, sampledSongs) { sampledRows[rowid] = song }
            var sampledBytes = 0
            for index in sampled {
                let song = index < rowids.count ? sampledRows[rowids[index]] : retained[index - rowids.count]
                guard let song else { throw CatalogExportError.rowsChanged }
                sampledBytes += try encoder.encode(song).count + 1
            }
            let estimatedBytes = Double(sampledBytes) / Double(sampled.count) * Double(count)
            if estimatedBytes > Double(byteLimit) * 1.1 { return .tooLarge(songCount: count) }
        }
        let emptyArrayObject = try encoder.encode(head)
        let suffix = Data("\"songs\":[]}".utf8)
        guard emptyArrayObject.count > suffix.count, emptyArrayObject.suffix(suffix.count).elementsEqual(suffix),
              [UInt8(ascii: "{"), UInt8(ascii: ",")].contains(emptyArrayObject[emptyArrayObject.endIndex - suffix.count - 1])
        else { throw CatalogExportError.unexpectedHead }
        let output = LibraryCatalogExportOutput(head: Data(emptyArrayObject[..<(emptyArrayObject.endIndex - 2)]))
        var isFirst = true
        func append(_ songs: [Song]) throws -> Bool {
            guard !songs.isEmpty else { return true }
            let batch = try encoder.encode(songs)
            if !isFirst { output.append(UInt8(ascii: ",")) }
            output.append(batch[(batch.startIndex + 1)..<(batch.endIndex - 1)])
            isFirst = false
            return output.count <= byteLimit
        }
        var start = 0
        var page = 0
        while start < rowids.count {
            let end = min(start + pageSize, rowids.count)
            guard try autoreleasepool(invoking: { try append(rows(rowids[start..<end])) }) else {
                return .tooLarge(songCount: count)
            }
            page += 1
            pageHook?(page)
            start = end
        }
        var retainedStart = 0
        while retainedStart < retained.count {
            let end = min(retainedStart + pageSize, retained.count)
            guard try append(Array(retained[retainedStart..<end])) else { return .tooLarge(songCount: count) }
            retainedStart = end
        }
        output.append(contentsOf: Array("]}".utf8))
        return output.count <= byteLimit ? .snapshot(try output.finish()) : .tooLarge(songCount: count)
    }

    nonisolated static func snapshotKeepsSongsSeparately(_ data: Data) -> Bool {
        struct Marker: Decodable { let separateSongStore: Bool? }
        return (try? JSONDecoder().decode(Marker.self, from: data))?.separateSongStore == true
    }

    func persistNowAndWait(materializePortableSnapshot: Bool = true) async -> Result<Void, AppleTVTransferFailure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if !smallStateIsWritable { await whenReady() }
        await awaitExternalSnapshotWriteRelease()
        await waitForSourceRemoval()
        guard !Task.isCancelled else { return .failure(.cancelled) }
        flushPendingAssetReferencePatches()
        persistTask?.cancel()
        persistTask = nil
        persistDeadline = nil
        guard await flushIncrementalSongStore() else {
            return .failure(.snapshotPreparationFailed)
        }
        if persistenceBlockedByCorruption {
            return .failure(.snapshotPreparationFailed)
        }
        guard let task = enqueueSnapshotWrite(materialize: materializePortableSnapshot) else {
            if hasPendingPortableSnapshotChanges { return .failure(.snapshotPreparationFailed) }
            return .success(())
        }
        let generation = portableSnapshotMutationGeneration
        let succeeded = await task.value
        recordPortableSnapshotWriteCompletion(
            generation: generation,
            succeeded: succeeded
        )
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard succeeded else {
            plog("⛔ Library snapshot persistence failed before transfer")
            return .failure(.snapshotPreparationFailed)
        }
        return .success(())
    }

    func persistIncrementalNowAndWait() async -> Result<Void, AppleTVTransferFailure> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if rowWritesWithoutTheModel == nil {
            await whenReady()
        }
        await waitForSourceRemoval()
        flushPendingAssetReferencePatches()
        guard hasAuthoritativeCatalog else {
            return await persistNowAndWait()
        }
        guard await flushIncrementalSongStore() else {
            return .failure(.snapshotPreparationFailed)
        }
        return .success(())
    }

    #if DEBUG
    var deferredMutationCountForTesting: Int { deferredMutations.count }
    #endif

    func flushIncrementalSongStore() async -> Bool {
        pendingSongPersistenceBatch?.seal()
        let pendingSucceeded: Bool
        if let songStoreWriteTask { pendingSucceeded = await songStoreWriteTask.value != nil }
        else { pendingSucceeded = true }
        if catalogRequiresExternalSnapshotRetry, isReady, let catalogHost {
            if unreportedExternalSnapshotFailure && deferredMutations.isEmpty {
                unreportedExternalSnapshotFailure = false
                return false
            }
            unreportedExternalSnapshotFailure = false
            let url = snapshotURL
            let config = artistNameConfiguration
            let exclusions = deviceLocalExcludedSongIdentities
            var prefixes: [String: String] = [:]
            for song in deviceLocalExcludedSongsByID.values where prefixes[song.sourceID] == nil {
                prefixes[song.sourceID] = sourceIdentityResolver?(song.sourceID)
            }
            let importID = pendingSnapshotImportID
            let decodedSongs = await Task.detached(priority: .userInitiated) { () -> [Song]? in
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      !Self.snapshotKeepsSongsSeparately(data) else { return nil }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                guard let snapshot = try? decoder.decode(Snapshot.self, from: data) else { return nil }
                var rows = snapshot.songs
                if !exclusions.isEmpty {
                    rows.removeAll { song in
                        LibrarySongAdmissionPolicy.verdict(
                            for: song, prefix: prefixes[song.sourceID], tombstones: [], deviceExclusions: exclusions
                        ) == .blockedByDeviceExclusion
                    }
                }
                _ = Self.migrateLoadedSongs(&rows, configuration: config)
                return rows
            }.value
            guard let decodedSongs,
                  await catalogHost.replaceAllAuthoritativeSongsAndWait(
                      decodedSongs, snapshotImportID: importID, writer: catalogSnapshotWriter
                  ) else {
                return false
            }
            catalogRequiresExternalSnapshotRetry = false
            pendingSnapshotImportID = nil
            portableSnapshotNeedsInitialWrite = true
            markPortableSnapshotDirty()
            applyLaunchCountsFromTheCatalog()
            refreshSourceIDsWithPlayableSongs()
            catalogDidChangeWhileTheModelIsOut()
            replayDeferredMutations()
        }
        if let catalogHost, hasAuthoritativeCatalog {
            let ok = await catalogHost.waitUntilAuthoritativeWritesCommitted()
            return ok && pendingSucceeded && !catalogRequiresExternalSnapshotRetry
        }
        return pendingSucceeded && !catalogRequiresExternalSnapshotRetry
    }

    nonisolated static func snapshotImportID(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Encode + atomically write a snapshot. `nonisolated` so it runs off the
    /// main actor; uses a fresh encoder rather than sharing the main-actor one.
    ///
    /// `existingFileIsKnownValid` 只在这条串行写入链的前一笔刚刚把同一份字节
    /// 写进 `url` 并报告成功时为真; 那一次解码是纯粹的重复劳动 (整份快照含
    /// 内嵌歌词, 一次解码就是一遍完整的 `Song` 反序列化)。每次成功写入还会记下
    /// 文件身份, 下次(包括下一次启动)文件身份没变也视为有效。其它任何来源 ——
    /// `reloadFromDisk`、iCloud / Apple TV 快照导入、失败的写入 —— 都会换掉文件
    /// 身份, 走原来的解码校验, 它是"损坏文件不得被提升为备份"的那道保险。
    private nonisolated static func writeSnapshot(
        _ snapshot: Snapshot,
        to url: URL,
        backupURL: URL,
        existingFileIsKnownValid: Bool
    ) -> Bool {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let data: Data
        do {
            data = try encodeSnapshotForDisk(snapshot)
        } catch {
            plog("⚠️ Library snapshot encoding failed: \(error.localizedDescription)")
            return false
        }
        let encodedAt = ProcessInfo.processInfo.systemUptime
        let verifiedFingerprintURL = verifiedSnapshotFingerprintURL(for: url)
        let existingFingerprint = snapshotFingerprint(at: url)
        let existingFileMatchesLastVerifiedWrite = existingFingerprint != nil
            && existingFingerprint == loadVerifiedSnapshotFingerprint(from: verifiedFingerprintURL)
        let existingValidityKnown = LibrarySnapshotBackupPolicy.existingFileIsKnownValid(
            previousChainedWriteSucceeded: existingFileIsKnownValid ? true : nil,
            existingFileMatchesLastVerifiedWrite: existingFileMatchesLastVerifiedWrite
        )
        let existingFileIsValid: Bool?
        if LibrarySnapshotBackupPolicy.shouldValidateExistingFile(
            existingFileIsKnownValid: existingValidityKnown
        ) {
            existingFileIsValid = (try? Data(contentsOf: url))
                .map(isValidSnapshotData) ?? false
        } else {
            existingFileIsValid = nil
        }
        let shouldPreserveCurrentAsBackup = LibrarySnapshotBackupPolicy
            .shouldPreserveExistingAsBackup(
                existingFileIsKnownValid: existingValidityKnown,
                existingFileIsValid: existingFileIsValid
            )
        do {
            try AtomicBackupFileWriter.write(
                data,
                to: url,
                backupURL: backupURL,
                preserveExistingAsBackup: shouldPreserveCurrentAsBackup
            )
            saveVerifiedSnapshotFingerprint(snapshotFingerprint(at: url), to: verifiedFingerprintURL)
            let finishedAt = ProcessInfo.processInfo.systemUptime
            plog(
                "💾 Library snapshot written bytes=\(data.count) songs=\(snapshot.songs.count) "
                    + "encode=\(Int((encodedAt - startedAt) * 1000))ms "
                    + "write=\(Int((finishedAt - encodedAt) * 1000))ms "
                    + "validatedExisting=\(existingFileIsValid != nil)"
            )
            return true
        } catch {
            plog("⚠️ Library snapshot write failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 整库快照的 JSON 字节。歌曲数组按批编码再拼接, 字节与整份 `encode` 相同,
    /// 但不必为二十多万首歌一次建出整棵值树(实测多占近 1GB, 大曲库会因此被系统
    /// 按内存超限杀掉)。拼不上时(比如以后加了排在 `songs` 之后的键)退回整份编码。
    private nonisolated static func encodeSnapshotForDisk(_ snapshot: Snapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var head = snapshot
        head.songs = []
        if let data = try TrailingArrayJSONEncoding.encode(
            emptyArrayObject: encoder.encode(head),
            trailingKey: "songs",
            elements: snapshot.songs,
            encoder: encoder
        ) {
            return data
        }
        return try encoder.encode(snapshot)
    }

    /// 上一次成功写入后快照文件的身份(大小、修改时间、文件号)。磁盘上的文件还是
    /// 这个身份, 就是那次编码并原子替换的字节, 不必再整份解码一遍来证明它有效。
    private nonisolated static func verifiedSnapshotFingerprintURL(for snapshotURL: URL) -> URL {
        snapshotURL.deletingLastPathComponent()
            .appendingPathComponent("library-cache.verified-fingerprint.json")
    }

    private nonisolated static func loadVerifiedSnapshotFingerprint(from url: URL) -> SnapshotFileFingerprint? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SnapshotFileFingerprint.self, from: data)
    }

    private nonisolated static func saveVerifiedSnapshotFingerprint(
        _ fingerprint: SnapshotFileFingerprint?,
        to url: URL
    ) {
        guard let fingerprint, let data = try? JSONEncoder().encode(fingerprint) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    /// 装载时对账一次墓碑账本, 规则与跨设备合并完全一致, 只是这里没有第二份
    /// 快照可并: 证据表说已撤销的键不该还留在集合里(旧版本写回的快照可能两者
    /// 不一致), 已撤销的记录留到保留期结束再清, 仍然生效的证据跟着键走。
    nonisolated static func reconciledTombstoneLedger(
        identities: Set<String>,
        details: [String: LibrarySongTombstoneDetail],
        now: Date = Date()
    ) -> (identities: Set<String>, details: [String: LibrarySongTombstoneDetail]) {
        guard !details.isEmpty else { return (identities, [:]) }
        let merged = LibrarySongTombstoneLedgerMergePolicy.merge(
            localIdentities: Array(identities),
            localDetails: details,
            incomingIdentities: nil,
            incomingDetails: nil,
            now: now
        )
        return (Set(merged.identities), merged.details)
    }

    nonisolated static func isValidSnapshotData(_ data: Data) -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Snapshot.self, from: data)) != nil
    }

    /// 多台设备各自上传的曲库快照合并成一份给 Apple TV。`payloads` 按上传时间新的
    /// 在前: 歌曲按 id 取并集, 同一首以前面的设备为准; 封面按键取并集, 合计不超过
    /// 一份快照的封面预算; 歌单、智能歌单、最近播放、墓碑这些用户状态沿用
    /// `mergingSnapshotUserState` 的版本规则, 不看是哪台设备传的。
    ///
    /// 每台设备上传的快照各自不超过 `byteLimit`, 合起来却可能超过 (几台设备的曲库各不相同)。
    /// 加进某台较早的设备后超了上限, 就跳过这台、接着看更早的, 电视至少拿到最新那台的曲库,
    /// 而不是整份同步失败、什么都没有。
    /// `wholeCatalogSourceIDs`: 整库型服务器源, 见
    /// `LibrarySnapshotDeviceManifestPolicy.admitsOlderDeviceSong`。
    nonisolated static func mergingDeviceSnapshots(
        _ payloads: [Data],
        byteLimit: Int = .max,
        wholeCatalogSourceIDs: Set<String> = []
    ) throws -> (data: Data, skippedDeviceCount: Int) {
        guard var mergedData = payloads.first else { throw CocoaError(.fileReadCorruptFile) }
        var skippedDeviceCount = 0
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for olderData in payloads.dropFirst() {
            var merged = try decoder.decode(Snapshot.self, from: mergedData)
            let older = try decoder.decode(Snapshot.self, from: olderData)

            var songIDs = Set(merged.songs.map(\.id))
            var admitted: [String: Bool] = [:]
            if !wholeCatalogSourceIDs.isEmpty {
                let newerCounts = merged.songs.reduce(into: [String: Int]()) { $0[$1.sourceID, default: 0] += 1 }
                let olderCounts = older.songs.reduce(into: [String: Int]()) { $0[$1.sourceID, default: 0] += 1 }
                for sourceID in olderCounts.keys {
                    admitted[sourceID] = LibrarySnapshotDeviceManifestPolicy.admitsOlderDeviceSongs(
                        sourceID: sourceID,
                        newerDeviceSongCounts: newerCounts,
                        olderDeviceSongCounts: olderCounts,
                        wholeCatalogSourceIDs: wholeCatalogSourceIDs
                    )
                }
            }
            merged.songs.append(contentsOf: older.songs.filter {
                admitted[$0.sourceID, default: true] && songIDs.insert($0.id).inserted
            })

            var artworkBytes = (merged.artworkAssets ?? [:]).values.reduce(0) { $0 + $1.count }
                + (merged.cachedArtworkAssets ?? [:]).values.reduce(0) { $0 + $1.count }
            func absorb(_ incoming: [String: Data]?, into target: inout [String: Data]?) {
                guard let incoming, !incoming.isEmpty else { return }
                var current = target ?? [:]
                for (key, data) in incoming where current[key] == nil {
                    guard artworkBytes + data.count <= portableArtworkBudgetBytes else { continue }
                    current[key] = data
                    artworkBytes += data.count
                }
                target = current
            }
            absorb(older.artworkAssets, into: &merged.artworkAssets)
            absorb(older.cachedArtworkAssets, into: &merged.cachedArtworkAssets)
            if let references = older.artworkCacheReferences, !references.isEmpty {
                merged.artworkCacheReferences = (merged.artworkCacheReferences ?? [:])
                    .merging(references) { current, _ in current }
            }
            if let catalogs = older.automaticArtistArtworkCatalogs, !catalogs.isEmpty {
                var known = Set((merged.automaticArtistArtworkCatalogs ?? []).map(\.sourceID))
                merged.automaticArtistArtworkCatalogs = (merged.automaticArtistArtworkCatalogs ?? [])
                    + catalogs.filter { known.insert($0.sourceID).inserted }
            }
            if let overrides = older.artworkOverrides, !overrides.isEmpty {
                var known = Set((merged.artworkOverrides ?? []).map(\.owner.storageKey))
                merged.artworkOverrides = (merged.artworkOverrides ?? [])
                    + overrides.filter { known.insert($0.owner.storageKey).inserted }
            }

            let candidate = try mergingSnapshotUserState(
                localData: olderData,
                incomingData: try encoder.encode(merged),
                locallyRetainedSongIDs: []
            )
            guard candidate.count <= byteLimit else {
                skippedDeviceCount += 1
                continue
            }
            mergedData = candidate
        }
        return (mergedData, skippedDeviceCount)
    }

    nonisolated static func mergingSnapshotUserState(
        localData: Data,
        incomingData: Data,
        locallyRetainedSongIDs: Set<String>
    ) throws -> Data {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let local = try decoder.decode(Snapshot.self, from: localData)
        var incoming = try decoder.decode(Snapshot.self, from: incomingData)
        var membership = incoming.playlistSongIDs ?? [:]
        var pending = incoming.pendingPlaylistIdentities ?? [:]
        for playlist in local.playlists {
            if let index = incoming.playlists.firstIndex(where: { $0.id == playlist.id }) {
                if PlaylistReconciliationPolicy.winner(local: playlist, remote: incoming.playlists[index]) == .local {
                    incoming.playlists[index] = playlist
                    membership[playlist.id] = local.playlistSongIDs?[playlist.id] ?? []
                    pending[playlist.id] = local.pendingPlaylistIdentities?[playlist.id] ?? []
                } else if !incoming.playlists[index].isDeleted {
                    // Cloud snapshots omit device-local songs. A newer remote
                    // playlist must not erase its locally owned occurrences.
                    let retained = (local.playlistSongIDs?[playlist.id] ?? []).filter {
                        locallyRetainedSongIDs.contains($0)
                    }
                    var seen = Set(membership[playlist.id] ?? [])
                    membership[playlist.id, default: []].append(contentsOf: retained.filter { seen.insert($0).inserted })
                }
            } else {
                incoming.playlists.append(playlist)
                membership[playlist.id] = local.playlistSongIDs?[playlist.id] ?? []
                pending[playlist.id] = local.pendingPlaylistIdentities?[playlist.id] ?? []
            }
        }
        incoming.playlistSongIDs = membership
        incoming.pendingPlaylistIdentities = pending
        // 占位条目按 id 取并集: 成员表里引用到谁, 谁就得有元数据; 多出来的
        // 下次装载时由 `cleanPlaylistEntries` 回收。
        var pendingEntries = incoming.playlistPendingEntries ?? [:]
        for (id, entry) in local.playlistPendingEntries ?? [:] where pendingEntries[id] == nil {
            pendingEntries[id] = entry
        }
        incoming.playlistPendingEntries = pendingEntries.isEmpty ? nil : pendingEntries
        var smart = incoming.smartPlaylists ?? []
        for playlist in local.smartPlaylists ?? [] {
            if let index = smart.firstIndex(where: { $0.id == playlist.id }) {
                if playlist.updatedAt > smart[index].updatedAt { smart[index] = playlist }
            } else { smart.append(playlist) }
        }
        incoming.smartPlaylists = smart
        var recent = Set<String>()
        incoming.recentPlaybackSongIDs = Array(
            ((local.recentPlaybackSongIDs ?? []) + (incoming.recentPlaybackSongIDs ?? []))
                .filter { recent.insert($0).inserted }.prefix(100)
        )
        var identities = Set<PendingSongIdentity>()
        incoming.pendingHistoryIdentities = ((local.pendingHistoryIdentities ?? []) + (incoming.pendingHistoryIdentities ?? []))
            .filter { identities.insert($0).inserted }
        // 墓碑不能再简单取并集: 本机刚撤销的键会被另一台设备尚未同步的旧快照
        // 原样带回来, 复活撑不过一次同步。按键做 last-writer-wins, 并集之后减
        // 掉证据表判定已撤销的那些。
        let mergedTombstones = LibrarySongTombstoneLedgerMergePolicy.merge(
            localIdentities: local.deletedSongIdentities,
            localDetails: local.deletedSongIdentityDetails,
            incomingIdentities: incoming.deletedSongIdentities,
            incomingDetails: incoming.deletedSongIdentityDetails
        )
        incoming.deletedSongIdentities = mergedTombstones.identities
        incoming.deletedSongIdentityDetails = mergedTombstones.details.isEmpty
            ? nil
            : mergedTombstones.details
        var reviewsBySubject = Dictionary(
            (incoming.libraryReviews ?? []).map { ($0.subject.storageKey, $0) },
            uniquingKeysWith: { local, remote in
                LibraryReviewReconciliationPolicy.winner(local: local, remote: remote)
            }
        )
        for localReview in local.libraryReviews ?? [] {
            if let incomingReview = reviewsBySubject[localReview.subject.storageKey] {
                reviewsBySubject[localReview.subject.storageKey] =
                    LibraryReviewReconciliationPolicy.winner(
                        local: localReview,
                        remote: incomingReview
                    )
            } else {
                reviewsBySubject[localReview.subject.storageKey] = localReview
            }
        }
        incoming.libraryReviews = reviewsBySubject.values.sorted { $0.id < $1.id }
        let insights = LibraryInsightEditing.merged(
            local.libraryInsights ?? [],
            incoming.libraryInsights ?? []
        )
        incoming.libraryInsights = insights.isEmpty ? nil : insights
        let chapters = SpokenChapterRecord.merge(local.generatedChapters ?? [], incoming.generatedChapters ?? [])
        incoming.generatedChapters = chapters.isEmpty ? nil : chapters
        if incoming.songs.isEmpty, local.separateSongStore == true {
            incoming.separateSongStore = true
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(incoming)
    }

    nonisolated static func isValidSnapshot(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return isValidSnapshotData(data)
    }

    struct PortableSnapshotTransferData: Sendable {
        let data: Data
        /// Nil keeps the LAN transfer's historical all-lyrics behavior. A set
        /// limits CloudKit to songs retained after device-local filtering (DL4: names present in the lyrics directory).
        let eligibleLyricsFileNames: Set<String>?
        /// Songs left in the payload after cloud-source filtering. Callers that
        /// overwrite a shared cloud snapshot use this to refuse an automatic
        /// upload that would replace a real library with an empty one.
        let eligibleSongCount: Int
        /// Raw cover bytes embedded in `data`. A transport that must fit a
        /// size limit shrinks the next attempt's budget from this figure.
        let artworkBytes: Int
        /// True when the payload's source list still carries at least one
        /// cloud-sync-eligible source. A library assembled only from device-local
        /// imports and the Apple Music Library always filters down to zero
        /// eligible songs, so the empty-library guard must not read that as a
        /// library that was wiped.
        let hasCloudEligibleSources: Bool
    }

    struct PortableArtworkCollection: Sendable {
        /// User-uploaded covers keyed by content ID.
        var customAssets: [String: Data] = [:]
        /// Cached covers keyed by content ID.
        var cachedAssets: [String: Data] = [:]
        /// Cache file name → content ID.
        var references: [String: String] = [:]
        var rawBytes = 0
        /// 内嵌封面的内容哈希 → 歌曲 id,不受封面字节预算限制。
        // crash-pattern: allow song-id-collection-property 便携快照内嵌封面内容哈希映射载体
        var coverContentSongIDs: [String: [String]] = [:]
    }

    nonisolated static func portableArtistCacheNames(songs: [Song], assetStore: MetadataAssetStore) -> Set<String> {
        let artists = computeAlbumsAndArtists(songs: songs, configuration: ArtistNameConfiguration.load(from: .standard)).artists
        var names = Set<String>()
        for artist in artists {
            var cacheIDs = [artist.id]
            if let reference = artist.thumbnailPath, !reference.isEmpty {
                cacheIDs.append(artist.id + "\u{1F}" + reference)
            }
            for id in cacheIDs {
                names.insert("artist/" + assetStore.expectedCoverFileName(for: "artist_\(id)"))
            }
        }
        return names
    }

    nonisolated static func restorePortableArtworkAssets(
        from data: Data,
        assetStore: MetadataAssetStore
    ) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(Snapshot.self, from: data) else { return }
        restorePortableArtworkAssets(snapshot, assetStore: assetStore)
    }

    nonisolated static func restorePortableArtworkAssets(
        _ snapshot: Snapshot,
        assetStore: MetadataAssetStore
    ) {
        let hasCachedArtwork = snapshot.artworkCacheReferences != nil && snapshot.cachedArtworkAssets != nil
        let restored = restorePortableArtwork(
            customAssets: snapshot.artworkAssets ?? [:],
            cachedAssets: snapshot.cachedArtworkAssets ?? [:],
            references: snapshot.artworkCacheReferences ?? [:],
            eligibleNames: hasCachedArtwork
                ? portableArtworkEligibleNames(songs: snapshot.songs, assetStore: assetStore)
                : [],
            assetStore: assetStore
        )
        if restored.cached > 0 {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .primuseArtworkDidCache, object: nil, userInfo: ["all": true])
            }
        }
    }

    /// Cache names a portable cover may be installed under: each song's own
    /// cover plus its album and artist covers. Other references are ignored.
    nonisolated static func portableArtworkEligibleNames(
        songs: [Song],
        assetStore: MetadataAssetStore
    ) -> Set<String> {
        var eligibleNames = Set<String>()
        for song in songs {
            eligibleNames.insert(assetStore.expectedCoverFileName(for: song.id))
            if let albumID = song.albumID, !albumID.isEmpty {
                eligibleNames.insert("album/" + assetStore.expectedCoverFileName(for: "album_\(albumID)"))
            }
        }
        eligibleNames.formUnion(portableArtistCacheNames(songs: songs, assetStore: assetStore))
        return eligibleNames
    }

    /// Installs transported covers. Returns how many custom and cached covers
    /// were written; the caller decides when to announce them.
    @discardableResult
    nonisolated static func restorePortableArtwork(
        customAssets: [String: Data],
        cachedAssets: [String: Data],
        references: [String: String],
        eligibleNames: Set<String>,
        assetStore: MetadataAssetStore
    ) -> (custom: Int, cached: Int) {
        var custom = 0
        for (contentID, data) in customAssets {
            if assetStore.storeCustomArtworkSync(data, expectedContentID: contentID) != nil {
                custom += 1
            }
        }
        let byContent = Dictionary(grouping: references.filter { eligibleNames.contains($0.key) }, by: \.value)
        var cached = 0
        for (contentID, entries) in byContent {
            guard let data = cachedAssets[contentID] else { continue }
            if assetStore.installPortableCachedArtwork(data, contentID: contentID, referenceFileNames: entries.map(\.key)) {
                cached += 1
            }
        }
        return (custom, cached)
    }

    private func sortPlaylists() {
        allPlaylists.sort {
            PlaylistManualOrderPolicy.isOrderedBefore(
                .init(sortOrder: $0.sortOrder, updatedAt: $0.updatedAt),
                .init(sortOrder: $1.sortOrder, updatedAt: $1.updatedAt)
            )
        }
    }

    /// 歌单成员清理只删「库里没有这首、也不是待匹配占位」的成员, 结果只由下面这几样
    /// 决定。上次整遍核对之后它们都没变, 再核一遍也删不掉任何东西。后台补读每发布
    /// 一批、扫描每提交一批都会来这里, 几万个成员原来每次都整遍查一次。
    private struct PlaylistCleanupInputs: Equatable {
        /// 歌曲表的代次。只改内容、不增删 ID 的提交会把核对结果顺延到新代次。
        var songs: UInt64
        let membership: UInt64
        let pending: UInt64
        let exclusions: UInt64
        let deletions: UInt64
    }

    private var playlistCleanupInputs: PlaylistCleanupInputs {
        PlaylistCleanupInputs(
            songs: songMutationGeneration,
            membership: playlistMembershipRevision,
            pending: playlistPendingRevision,
            exclusions: deviceLocalExclusionRevision,
            deletions: deletedSongIdentitiesRevision
        )
    }

    var playlistCleanupIsVerified: Bool {
        verifiedPlaylistCleanupInputs == playlistCleanupInputs
    }

    /// 提交开头取一次 `playlistCleanupIsVerified`, 提交只改了歌曲内容或只加了歌
    /// (库里的 ID 一个没少) 时在清理前调用: 开头时成立的核对结果此刻依然成立。
    /// 其余输入在提交中途变了的话, 顺延后仍然对不上, 照样整遍核对。
    func carryPlaylistCleanupVerification(_ wasVerified: Bool) {
        guard wasVerified, var verified = verifiedPlaylistCleanupInputs else { return }
        verified.songs = songMutationGeneration
        verifiedPlaylistCleanupInputs = verified
    }

    func cleanPlaylistEntries() {
        guard !playlistCleanupIsVerified else { return }
        // 「这首歌还在不在曲库里」此刻答不了(歌曲模型不在内存里、目录那条路也不通,或者目录读失败)就不清:
        // 那时每个成员都查不到,清下去是把歌单清空。没清就不记成核对过,下次照常再来。
        guard let isInLibrary = librarySongPresence(among: { playlistSongIDs.values.joined() }) else { return }
        playlistCleanupFullPassCount += 1
        defer { verifiedPlaylistCleanupInputs = playlistCleanupInputs }
        for playlistID in playlistSongIDs.keys {
            let current = playlistSongIDs[playlistID] ?? []
            let waiting = Set((pendingPlaylistIdentities[playlistID] ?? []).map { $0.identity.songID })
            var seen = Set<String>()
            let kept = current.filter {
                (isInLibrary($0) || playlistPendingEntries[$0] != nil || waiting.contains($0))
                    && seen.insert($0).inserted
            }
            // 没变就别写: 每写一次都会让观察者以为成员变了。
            if kept.count != current.count { playlistSongIDs[playlistID] = kept }
        }
        let referenced = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        if referenced.count != playlistPendingEntries.count { playlistPendingEntries = referenced }
    }

    /// 只留下仍被某个歌单引用的占位条目。
    nonisolated static func referencedPendingEntries(
        _ entries: [String: PlaylistPendingEntry],
        memberships: [String: [String]]
    ) -> [String: PlaylistPendingEntry] {
        guard !entries.isEmpty else { return entries }
        var referenced: [String: PlaylistPendingEntry] = [:]
        for members in memberships.values {
            for id in members where PlaylistPendingEntry.isPendingID(id) {
                if let entry = entries[id] { referenced[id] = entry }
            }
        }
        return referenced
    }

    func cleanPlaybackHistoryEntries() {
        // 同上:答不了就不清,最近播放不能因为模型不在内存里被清空。
        guard let isInLibrary = librarySongPresence(among: { recentPlaybackSongIDs }) else { return }
        recentPlaybackSongIDs = recentPlaybackSongIDs.filter(isInLibrary)
    }

    /// 清理歌单成员、最近播放用的「这个 id 还在不在曲库里」(口径同 `songForSynchronization`)。
    /// 模型在内存里:逐个查索引,与以前一样。不在内存里:把要问的 id 一次交给目录(不是一首一查)。
    /// nil:此刻答不了(含目录是从空重建、歌还没重新扫描补齐的这段时间),调用方什么都别删。
    private func librarySongPresence<IDs: Sequence>(among ids: () -> IDs) -> ((String) -> Bool)? where IDs.Element == String {
        let asked = Array(ids())
        guard !asked.isEmpty else { return { _ in false } }
        guard catalogHost?.rebuiltAfterCorruptionAt == nil else { return nil }
        if let present = presentSongIDsOutsideTheModel(asked) { return { present.contains($0) } }
        guard let lookup = lookupOutsideTheModel,
              let stored = storedSongsOutsideTheModel(asked, lookup: lookup, observed: false) else { return nil }
        var present = Set(zip(asked, stored).compactMap { id, song in song == nil ? nil : id })
        if !deviceLocalExcludedSongsByID.isEmpty {
            for id in asked where !present.contains(id) && retainedSongForSynchronization(id) != nil {
                present.insert(id)
            }
        }
        return { present.contains($0) }
    }

    #if DEBUG
    func cleanPlaylistAndHistoryEntriesForTesting() {
        verifiedPlaylistCleanupInputs = nil
        cleanPlaylistEntries()
        cleanPlaybackHistoryEntries()
    }
    #endif

    /// CloudKit 逐条并进来的远端歌单只记账: 账本整份重写, 逐条写会让一批同步的
    /// 写入量随歌单数平方增长。`CloudKitSyncService` 在一批处理完、引擎游标落盘
    /// 之前调 `flushRemotePlaylistDurabilityLedger()`, 零散调用由短延迟兜底。
    /// 封面覆盖的远端写入要靠写盘结果决定回滚, 仍然当场写。
    private func scheduleRemotePlaylistDurabilityLedgerWrite() {
        remotePlaylistLedgerWritePending = true
        guard remotePlaylistLedgerWriteTask == nil else { return }
        remotePlaylistLedgerWriteTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.flushRemotePlaylistDurabilityLedger()
        }
    }

    /// 远端歌单还有没写进耐久账本的就立刻写。
    func flushRemotePlaylistDurabilityLedger() {
        guard remotePlaylistLedgerWritePending else { return }
        _ = persistPlaylistDurabilityLedger()
    }

    @discardableResult
    func persistPlaylistDurabilityLedger() -> Bool {
        // S1: 发布前不写歌单耐久账本。返回 true 让调用方的回滚分支
        // 不被误触发, 写入在发布步骤补做。
        guard smallStateIsWritable else {
            deferredPlaylistDurabilityWriteRequested = true
            return true
        }
        // 整份写, 远端攒着的也一并写进去; 写失败就留着待写, 下一次批末再试。
        remotePlaylistLedgerWriteTask?.cancel()
        remotePlaylistLedgerWriteTask = nil
        let ledger = PlaylistDurabilityLedger(
            playlists: allPlaylists.filter { !MirrorPlaylistIdentity.isMirrorPlaylist($0.id) },
            mirrorPlaylistSuppressions: hiddenMirrorPlaylists,
            artworkOverrides: allArtworkOverrides.isEmpty ? nil : allArtworkOverrides
        )
        do {
            let data = try encoder.encode(ledger)
            try data.write(to: playlistDurabilityURL, options: .atomic)
            remotePlaylistLedgerWritePending = false
            return true
        } catch {
            plog("⛔ Playlist durability write failed: \(error.localizedDescription)")
            return false
        }
    }

    // 整库派生的参照实现在 Kit(`LibraryGroupingReference`),目录的增量维护与差分测试
    // 都以它为准。这里只转发,补上 App 的本地化「未知艺人」。

    nonisolated static func hashID(_ input: String) -> String {
        LibraryGroupingReference.hashID(input)
    }

    nonisolated static func resolvedArtistNames(
        for song: Song,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String] {
        LibraryGroupingReference.resolvedArtistNames(
            for: song,
            configuration: configuration,
            unknownArtist: String(localized: "unknown_artist")
        )
    }

    private nonisolated static func resolvedArtistIDs(
        for song: Song,
        configuration: ArtistNameConfiguration
    ) -> [String] {
        LibraryGroupingReference.resolvedArtistIDs(
            for: song,
            configuration: configuration,
            unknownArtist: String(localized: "unknown_artist")
        )
    }

    typealias DerivedIDMemo = LibraryGroupingReference.DerivedIDMemo

    nonisolated static func fillDerivedIDs(
        _ song: inout Song,
        configuration: ArtistNameConfiguration = .defaultValue,
        inferredAlbumArtist: String? = nil,
        memo: DerivedIDMemo? = nil,
        /// 调用方已对这一行跑过同一个修复且它没有改动任何东西（修复对它是恒等的），
        /// 再跑一遍必然还是原样：跳过。
        textRepairIsNoOp: Bool = false
    ) {
        LibraryGroupingReference.fillDerivedIDs(
            &song,
            configuration: configuration,
            inferredAlbumArtist: inferredAlbumArtist,
            memo: memo,
            textRepairIsNoOp: textRepairIsNoOp,
            unknownArtist: String(localized: "unknown_artist")
        )
    }

    nonisolated static func albumArtistInferenceTrack(
        _ song: Song,
        folders: AlbumArtistFolderIndex
    ) -> AlbumArtistInferencePolicy.Track {
        LibraryGroupingReference.albumArtistInferenceTrack(song, folders: folders)
    }

    /// 整库口径: 每个源的所有歌一起判定目录权威性与同目录同名专辑的归属。
    nonisolated static func inferredAlbumArtists(
        for songs: [Song],
        folders: AlbumArtistFolderIndex,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String: String] {
        LibraryGroupingReference.inferredAlbumArtists(for: songs, folders: folders, configuration: configuration)
    }

    /// 待插入/替换的歌放进它们旁边的库行里判定(实现与注释见 `LibraryGroupingReference`)。
    nonisolated static func inferredAlbumArtists(
        for candidates: [Song],
        among library: [Song],
        folders: AlbumArtistFolderIndex,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String: String] {
        LibraryGroupingReference.inferredAlbumArtists(
            for: candidates,
            among: library,
            folders: folders,
            configuration: configuration
        )
    }

    /// 后台 derive albums / artists 集合。纯函数 ── 给定 songs 数组, 算出
    /// 派生集合, 不操作 self。
    /// `inferredAlbumArtists` 非空时必须是对同一批歌、同一份 `folders` 算出的推断。
    nonisolated static func computeAlbumsAndArtists(
        songs: [Song],
        configuration: ArtistNameConfiguration = .defaultValue,
        folders: AlbumArtistFolderIndex = .empty,
        inferredAlbumArtists: [String: String]? = nil
    ) -> (albums: [Album], artists: [Artist], albumIDCorrections: [String: String]) {
        LibraryGroupingReference.computeAlbumsAndArtists(
            songs: songs,
            configuration: configuration,
            folders: folders,
            inferredAlbumArtists: inferredAlbumArtists,
            unknownArtist: String(localized: "unknown_artist")
        )
    }

    /// Task-aware counterpart used by the incremental rebuild worker. The old
    /// worker only checked cancellation after all filtering/grouping/sorting had

    #if DEBUG
    /// The former implementation, kept for the equivalence test.
    nonisolated static func computeAlbumsAndArtistsReference(
        songs: [Song],
        configuration: ArtistNameConfiguration = .defaultValue,
        folders: AlbumArtistFolderIndex = .empty
    ) -> (albums: [Album], artists: [Artist], albumIDCorrections: [String: String]) {
        computeAlbumsAndArtistsReferenceImplementation(
            songs: songs,
            configuration: configuration,
            folders: folders,
            cancellationCheck: { false }
        )!
    }

    private nonisolated static func computeAlbumsAndArtistsReferenceImplementation(
        songs: [Song],
        configuration: ArtistNameConfiguration,
        folders: AlbumArtistFolderIndex,
        cancellationCheck: () -> Bool
    ) -> (albums: [Album], artists: [Artist], albumIDCorrections: [String: String])? {
        guard !cancellationCheck() else { return nil }
        // 整库才看得见同一目录里的兄弟文件, 所以 album artist 的补全在这里先
        // 算一次, 下面两处 identity 与逐首 albumID 的对账都用同一份结果。
        let inferredAlbumArtists = Self.inferredAlbumArtists(for: songs, folders: folders, configuration: configuration)
        guard !cancellationCheck() else { return nil }
        let unknownArtist = String(localized: "unknown_artist")
        var resolvedNamesMemo: [DerivedIDMemo.ArtistNames: [String]] = [:]
        func artistNames(for song: Song) -> [String] {
            let key = DerivedIDMemo.ArtistNames(artistName: song.artistName, sourceArtistNames: song.sourceArtistNames)
            if let cached = resolvedNamesMemo[key] { return cached }
            let names = resolvedArtistNames(for: song, configuration: configuration)
            resolvedNamesMemo[key] = names
            return names
        }
        var artistIDMemo: [String: String] = [:]
        func artistID(named name: String) -> String {
            if let cached = artistIDMemo[name] { return cached }
            let id = hashID(ArtistIdentityPolicy.groupingKey(name))
            artistIDMemo[name] = id
            return id
        }
        var albumIDMemo: [AlbumGroupingIdentity: String] = [:]
        func albumID(for identity: AlbumGroupingIdentity) -> String {
            if let cached = albumIDMemo[identity] { return cached }
            let id = hashID("\(identity.artistName):\(identity.albumTitle)")
            albumIDMemo[identity] = id
            return id
        }

        // Albums ── 只 group 有 albumTitle 的歌曲。Use explicit loops so a
        // superseded request can stop inside the 10K-row phases, not merely
        // between them.
        var albumGroups: [AlbumGroupingIdentity: [Song]] = [:]
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 64), cancellationCheck() { return nil }
            guard let identity = AlbumGroupingPolicy.identity(
                albumTitle: song.albumTitle,
                albumArtistName: inferredAlbumArtists[song.id] ?? song.albumArtistName,
                trackArtistName: song.artistName,
                unknownArtistName: unknownArtist
            ) else { continue }
            albumGroups[identity, default: []].append(song)
        }
        guard !cancellationCheck() else { return nil }
        var albums: [Album] = []
        albums.reserveCapacity(albumGroups.count)
        for (offset, entry) in albumGroups.enumerated() {
            if offset.isMultiple(of: 16), cancellationCheck() { return nil }
            let identity = entry.key
            let groupedSongs = entry.value
            var totalDuration: TimeInterval = 0
            for (songOffset, song) in groupedSongs.enumerated() {
                if songOffset.isMultiple(of: 128), cancellationCheck() { return nil }
                totalDuration += song.duration.sanitizedDuration
            }
            albums.append(Album(
                id: albumID(for: identity),
                title: identity.albumTitle,
                artistID: artistID(named: identity.artistName),
                artistName: identity.artistName,
                year: groupedSongs.lazy.compactMap(\.year).first { $0 > 0 },
                genre: groupedSongs.first?.genre,
                songCount: groupedSongs.count,
                totalDuration: totalDuration,
                sourceID: groupedSongs.first?.sourceID
            ))
        }
        albums.sort { $0.title.localizedCompare($1.title) == .orderedAscending }
        guard !cancellationCheck() else { return nil }

        // Artists ── every contributor participates while album grouping stays
        // tied to albumArtistName above. This lets a guest artist own the song
        // without incorrectly gaining the host album.
        var artistGroups: [String: [(name: String, song: Song)]] = [:]
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 64), cancellationCheck() { return nil }
            for name in artistNames(for: song) {
                artistGroups[artistID(named: name), default: []].append((name, song))
            }
        }
        guard !cancellationCheck() else { return nil }
        var artists: [Artist] = []
        artists.reserveCapacity(artistGroups.count)
        for (offset, entry) in artistGroups.enumerated() {
            if offset.isMultiple(of: 16), cancellationCheck() { return nil }
            let id = entry.key
            let entries = entry.value
            guard let name = entries.first?.name else { continue }
            var albumIDs: Set<String> = []
            var thumbnailPath: String?
            for (songOffset, artistEntry) in entries.enumerated() {
                if songOffset.isMultiple(of: 64), cancellationCheck() { return nil }
                let song = artistEntry.song
                if let identity = AlbumGroupingPolicy.identity(
                    albumTitle: song.albumTitle,
                    albumArtistName: inferredAlbumArtists[song.id] ?? song.albumArtistName,
                    trackArtistName: song.artistName,
                    unknownArtistName: unknownArtist
                ), artistID(named: identity.artistName) == id {
                    albumIDs.insert(albumID(for: identity))
                }
                if thumbnailPath == nil {
                    if let automatic = AutomaticArtistArtworkReference.resolve(
                        song.artistArtworkFileName
                    ), let artwork = automatic.entry(forArtistName: name) {
                        thumbnailPath = SourceOwnedArtworkReference.make(
                            sourceID: song.sourceID,
                            reference: artwork.reference,
                            cacheDiscriminator: artwork.cacheDiscriminator
                        )
                    } else if artistNames(for: song).first.map({ artistID(named: $0) }) == id,
                    let reference = song.artistArtworkFileName {
                        thumbnailPath = SourceOwnedArtworkReference.make(
                            sourceID: song.sourceID,
                            reference: reference
                        )
                    }
                }
            }
            artists.append(Artist(
                id: id,
                name: name,
                albumCount: albumIDs.count,
                songCount: entries.count,
                thumbnailPath: thumbnailPath
            ))
        }
        artists.sort { $0.name.localizedCompare($1.name) == .orderedAscending }
        guard !cancellationCheck() else { return nil }

        // 逐首入库时只看得见自己那一行, albumID 可能停在未合并的旧值。整库
        // 知道正确答案, 这里把差异交回给调用方去落地。
        var albumIDCorrections: [String: String] = [:]
        for (offset, song) in songs.enumerated() {
            if offset.isMultiple(of: 64), cancellationCheck() { return nil }
            guard let identity = AlbumGroupingPolicy.identity(
                albumTitle: song.albumTitle,
                albumArtistName: inferredAlbumArtists[song.id] ?? song.albumArtistName,
                trackArtistName: song.artistName,
                unknownArtistName: unknownArtist
            ) else { continue }
            let expected = albumID(for: identity)
            if song.albumID != expected {
                albumIDCorrections[song.id] = expected
            }
        }
        guard !cancellationCheck() else { return nil }

        return (albums, artists, albumIDCorrections)
    }
    #endif

    private struct SnapshotDelta: Codable, Sendable {
        let base: SnapshotFileFingerprint
        let values: [String: Data]
        let dictionaryValues: [String: Data]?
        let deletedIdentities: IdentityDelta?
        let songStoreRevision: Int64?

        struct IdentityDelta: Codable, Sendable {
            let added: [String]
            let removed: [String]
        }

        private struct DictionaryDelta<Value: Codable & Sendable>: Codable, Sendable {
            let upserts: [String: Value]
            let removals: [String]
            let isNil: Bool

            func applying(to original: [String: Value]?) -> [String: Value]? {
                guard !isNil else { return nil }
                var result = original ?? [:]
                for key in removals { result.removeValue(forKey: key) }
                for (key, value) in upserts { result[key] = value }
                return result
            }
        }

        static func url(for snapshotURL: URL) -> URL {
            snapshotURL.deletingLastPathComponent().appendingPathComponent("library-cache.delta.plist")
        }

        func applying(to baseSnapshot: Snapshot, playbackRulesOnly: Bool = false) throws -> Snapshot {
            var result = baseSnapshot
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            func apply<Value: Decodable>(_ key: String, _ path: WritableKeyPath<Snapshot, Value>) throws {
                if playbackRulesOnly && key != "playlistSongIDs" && key != "deletedSongIdentities" { return }
                if let data = values[key] {
                    result[keyPath: path] = try decoder.decode(Value.self, from: data)
                }
            }
            func applyDictionary<Value: Codable & Sendable>(_ key: String, _ path: WritableKeyPath<Snapshot, [String: Value]?>) throws {
                if playbackRulesOnly && key != "playlistSongIDs" { return }
                guard let data = dictionaryValues?[key] else { return }
                result[keyPath: path] = try decoder.decode(DictionaryDelta<Value>.self, from: data)
                    .applying(to: result[keyPath: path])
            }
            try apply("songs", \.songs)
            try apply("playlists", \.playlists)
            try apply("artworkOverrides", \.artworkOverrides)
            try apply("libraryReviews", \.libraryReviews)
            try apply("libraryInsights", \.libraryInsights)
            try apply("generatedChapters", \.generatedChapters)
            try apply("automaticArtistArtworkCatalogs", \.automaticArtistArtworkCatalogs)
            try apply("artworkAssets", \.artworkAssets)
            try apply("cachedArtworkAssets", \.cachedArtworkAssets)
            try apply("artworkCacheReferences", \.artworkCacheReferences)
            try apply("coverContentSongIDs", \.coverContentSongIDs)
            try apply("mirrorPlaylistSuppressions", \.mirrorPlaylistSuppressions)
            try apply("smartPlaylists", \.smartPlaylists)
            try apply("playlistSongIDs", \.playlistSongIDs)
            try apply("playlistSyncBaseSongIDs", \.playlistSyncBaseSongIDs)
            try apply("recentPlaybackSongIDs", \.recentPlaybackSongIDs)
            try apply("deletedSongIdentities", \.deletedSongIdentities)
            try apply("deletedSongIdentityDetails", \.deletedSongIdentityDetails)
            try apply("pendingPlaylistIdentities", \.pendingPlaylistIdentities)
            try apply("pendingHistoryIdentities", \.pendingHistoryIdentities)
            try apply("playlistPendingEntries", \.playlistPendingEntries)
            try apply("separateSongStore", \.separateSongStore)
            try applyDictionary("artworkAssets", \.artworkAssets)
            try applyDictionary("cachedArtworkAssets", \.cachedArtworkAssets)
            try applyDictionary("artworkCacheReferences", \.artworkCacheReferences)
            try applyDictionary("coverContentSongIDs", \.coverContentSongIDs)
            try applyDictionary("playlistSongIDs", \.playlistSongIDs)
            try applyDictionary("playlistSyncBaseSongIDs", \.playlistSyncBaseSongIDs)
            try applyDictionary("deletedSongIdentityDetails", \.deletedSongIdentityDetails)
            try applyDictionary("pendingPlaylistIdentities", \.pendingPlaylistIdentities)
            try applyDictionary("playlistPendingEntries", \.playlistPendingEntries)
            if let deletedIdentities {
                var identities = Set(result.deletedSongIdentities ?? [])
                identities.subtract(deletedIdentities.removed)
                identities.formUnion(deletedIdentities.added)
                result.deletedSongIdentities = Array(identities)
            }
            return result
        }

        static func difference(_ snapshot: Snapshot, from baseline: Snapshot,
                               fingerprint: SnapshotFileFingerprint,
                               deletedIdentities: Set<String>, baselineIdentities: Set<String>,
                               songStoreRevision: Int64?) throws -> SnapshotDelta {
            var values: [String: Data] = [:]
            var dictionaryValues: [String: Data] = [:]
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            func compare<Value: Encodable & Equatable>(_ key: String, _ value: Value, _ old: Value) throws {
                if value != old { values[key] = try encoder.encode(value) }
            }
            func compareDictionary<Value: Codable & Equatable & Sendable>(_ key: String, _ value: [String: Value]?, _ old: [String: Value]?) throws {
                guard value != old else { return }
                let upserts = value?.filter { old?[$0.key] != $0.value } ?? [:]
                let removals = old?.keys.filter { value?[$0] == nil } ?? []
                dictionaryValues[key] = try encoder.encode(DictionaryDelta(upserts: upserts, removals: removals, isNil: value == nil))
            }
            try compare("songs", snapshot.songs, baseline.songs)
            try compare("playlists", snapshot.playlists, baseline.playlists)
            try compare("artworkOverrides", snapshot.artworkOverrides, baseline.artworkOverrides)
            try compare("libraryReviews", snapshot.libraryReviews, baseline.libraryReviews)
            try compare("libraryInsights", snapshot.libraryInsights, baseline.libraryInsights)
            try compare("generatedChapters", snapshot.generatedChapters, baseline.generatedChapters)
            try compare("automaticArtistArtworkCatalogs", snapshot.automaticArtistArtworkCatalogs, baseline.automaticArtistArtworkCatalogs)
            try compareDictionary("artworkAssets", snapshot.artworkAssets, baseline.artworkAssets)
            try compareDictionary("cachedArtworkAssets", snapshot.cachedArtworkAssets, baseline.cachedArtworkAssets)
            try compareDictionary("artworkCacheReferences", snapshot.artworkCacheReferences, baseline.artworkCacheReferences)
            try compareDictionary("coverContentSongIDs", snapshot.coverContentSongIDs, baseline.coverContentSongIDs)
            try compare("mirrorPlaylistSuppressions", snapshot.mirrorPlaylistSuppressions, baseline.mirrorPlaylistSuppressions)
            try compare("smartPlaylists", snapshot.smartPlaylists, baseline.smartPlaylists)
            try compareDictionary("playlistSongIDs", snapshot.playlistSongIDs, baseline.playlistSongIDs)
            try compareDictionary("playlistSyncBaseSongIDs", snapshot.playlistSyncBaseSongIDs, baseline.playlistSyncBaseSongIDs)
            try compare("recentPlaybackSongIDs", snapshot.recentPlaybackSongIDs, baseline.recentPlaybackSongIDs)
            try compareDictionary("deletedSongIdentityDetails", snapshot.deletedSongIdentityDetails, baseline.deletedSongIdentityDetails)
            try compareDictionary("pendingPlaylistIdentities", snapshot.pendingPlaylistIdentities, baseline.pendingPlaylistIdentities)
            try compare("pendingHistoryIdentities", snapshot.pendingHistoryIdentities, baseline.pendingHistoryIdentities)
            try compareDictionary("playlistPendingEntries", snapshot.playlistPendingEntries, baseline.playlistPendingEntries)
            try compare("separateSongStore", snapshot.separateSongStore, baseline.separateSongStore)
            let identityDelta = deletedIdentities == baselineIdentities ? nil : IdentityDelta(
                added: Array(deletedIdentities.subtracting(baselineIdentities)),
                removed: Array(baselineIdentities.subtracting(deletedIdentities))
            )
            return SnapshotDelta(base: fingerprint, values: values,
                                 dictionaryValues: dictionaryValues.isEmpty ? nil : dictionaryValues,
                                 deletedIdentities: identityDelta, songStoreRevision: songStoreRevision)
        }
    }

    struct SnapshotPersistenceBase: Sendable {
        let snapshot: Snapshot
        let fingerprint: SnapshotFileFingerprint
        let deletedIdentities: Set<String>
        let songStoreRevision: Int64?

        init(snapshot: Snapshot, fingerprint: SnapshotFileFingerprint, deletedIdentities: Set<String>? = nil,
             songStoreRevision: Int64? = nil) {
            self.snapshot = snapshot
            self.fingerprint = fingerprint
            self.deletedIdentities = deletedIdentities ?? Set(snapshot.deletedSongIdentities ?? [])
            self.songStoreRevision = songStoreRevision
        }
    }

    private final class SnapshotPersistenceState: Sendable {
        let base = OSAllocatedUnfairLock<SnapshotPersistenceBase?>(initialState: nil)
    }

    /// 小状态相对完整快照保存；基线原子替换后，旧增量的文件身份自动失效。
    private nonisolated static func writeLocalSnapshot(
        _ snapshot: Snapshot, to url: URL, backupURL: URL, state: SnapshotPersistenceState,
        deletedIdentities: Set<String>, songStoreRevision: Int64?, materialize: Bool, existingFileIsKnownValid: Bool
    ) throws -> Bool {
        let fingerprint = snapshotFingerprint(at: url)
        let baseline = state.base.withLock { $0 }
        let deltaURL = SnapshotDelta.url(for: url)
        if !materialize, snapshot.separateSongStore == true,
           let baseline, baseline.fingerprint == fingerprint {
            let delta = try SnapshotDelta.difference(snapshot, from: baseline.snapshot,
                                                     fingerprint: baseline.fingerprint,
                                                     deletedIdentities: deletedIdentities,
                                                     baselineIdentities: baseline.deletedIdentities,
                                                     songStoreRevision: songStoreRevision)
            if delta.values.isEmpty && (delta.dictionaryValues?.isEmpty ?? true) && delta.deletedIdentities == nil
                && songStoreRevision == baseline.songStoreRevision {
                if FileManager.default.fileExists(atPath: deltaURL.path) {
                    try FileManager.default.removeItem(at: deltaURL)
                }
                return false
            }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(delta)
            let limit = max(32_768, min(2_097_152, baseline.fingerprint.fileSize / 4))
            if data.count <= limit {
                try data.write(to: deltaURL, options: .atomic)
                plog("💾 Library snapshot delta written bytes=\(data.count) fields=\(delta.values.count + (delta.dictionaryValues?.count ?? 0))")
                return false
            }
        }
        guard writeSnapshot(snapshot, to: url, backupURL: backupURL,
                            existingFileIsKnownValid: existingFileIsKnownValid),
              let fingerprint = snapshotFingerprint(at: url) else {
            throw CocoaError(.fileWriteUnknown)
        }
        state.base.withLock {
            $0 = snapshot.separateSongStore == true
                ? SnapshotPersistenceBase(snapshot: snapshot, fingerprint: fingerprint, deletedIdentities: deletedIdentities,
                                          songStoreRevision: songStoreRevision) : nil
        }
        // 即便清理失败，旧增量也不会应用到新基线。
        try? FileManager.default.removeItem(at: deltaURL)
        return true
    }

    nonisolated static func applyingSnapshotDelta(
        to snapshot: Snapshot, at url: URL, fingerprint: SnapshotFileFingerprint?, playbackRulesOnly: Bool = false
    ) throws -> Snapshot {
        let deltaURL = SnapshotDelta.url(for: url)
        guard FileManager.default.fileExists(atPath: deltaURL.path) else { return snapshot }
        let delta = try PropertyListDecoder().decode(SnapshotDelta.self, from: Data(contentsOf: deltaURL, options: .mappedIfSafe))
        guard delta.base == fingerprint else { return snapshot }
        return try delta.applying(to: snapshot, playbackRulesOnly: playbackRulesOnly)
    }

    /// 外部合并必须读到增量状态；正常传输仍由内存导出包含歌曲的快照。
    nonisolated static func persistedSnapshotData(at url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        guard FileManager.default.fileExists(atPath: SnapshotDelta.url(for: url).path) else { return data }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(Snapshot.self, from: data)
        let merged = try applyingSnapshotDelta(to: snapshot, at: url, fingerprint: snapshotFingerprint(at: url))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(merged)
    }

    nonisolated static func snapshotDeltaIdentity(for url: URL) -> String? {
        guard let value = snapshotFingerprint(at: SnapshotDelta.url(for: url)) else { return nil }
        return "\(value.fileSize):\(value.modificationTimeNanoseconds):\(value.fileNumber ?? 0)"
    }

    struct SnapshotFileFingerprint: Codable, Equatable, Sendable {
        let fileSize: Int64
        let modificationTimeNanoseconds: Int64
        let fileNumber: UInt64?
    }

    /// Disposable binary mirror used only for local launch. The portable JSON
    /// remains the interchange and recovery format. A matching JSON identity
    /// makes the non-song snapshot reusable; songs always come from the
    /// authoritative SQLite store, and a matching derived signature makes the
    /// cached album/artist arrays reusable.
    ///
    /// 格式 1 还带着整库歌曲: 每次落盘都要把二十多万首歌编进 plist(瞬时多占
    /// 三百多 MB、多写近 100MB), SQLite 修订号一变又整份解码后丢掉。格式 2
    /// 写入时总是清空 `snapshot.songs`。

    struct Snapshot: Codable, Sendable {
        // crash-pattern: allow library-array-property 快照 JSON 编解码载体(日常落盘为空数组)
        var songs: [Song]
        var playlists: [Playlist]
        var artworkOverrides: [LibraryArtworkOverride]? = nil
        var libraryReviews: [LibraryReview]? = nil
        /// 专辑 / 艺人简介。旧版本读不到这个键,合并时按 id 取新的那份。
        var libraryInsights: [LibraryInsightRecord]? = nil
        var generatedChapters: [SpokenChapterRecord]? = nil
        var automaticArtistArtworkCatalogs: [SourceArtistArtworkCatalog]? = nil
        /// Transport-only copies used by the Apple TV/LAN library snapshot.
        /// Normal local persistence always writes nil; images remain canonical
        /// in MetadataAssetStore's durable custom directory.
        var artworkAssets: [String: Data]? = nil
        var cachedArtworkAssets: [String: Data]? = nil
        var artworkCacheReferences: [String: String]? = nil
        /// Transport-only: 内嵌封面的内容哈希 → 用这张封面的歌曲 id。别的 iPhone /
        /// iPad / Mac 导入这台设备读好的标签时靠它把封面指到本机已有的同一份内容上,
        /// 同一张封面只需读一首。本机落盘恒为 nil。
        // crash-pattern: allow song-id-collection-property 便携快照封面内容哈希映射 JSON 字段
        var coverContentSongIDs: [String: [String]]? = nil
        var mirrorPlaylistSuppressions: [MirrorPlaylistSuppression]?
        /// 智能歌单。Optional 让旧 snapshot decode 不报错。
        var smartPlaylists: [SmartPlaylist]?
        // crash-pattern: allow song-id-collection-property 快照歌单成员 JSON 字段
        var playlistSongIDs: [String: [String]]?
        /// 三方合并基线, 见 `MusicLibrary.playlistSyncBaseSongIDs`。Optional: 旧快照没有。
        // crash-pattern: allow song-id-collection-property 快照歌单三方合并基准 JSON 字段
        var playlistSyncBaseSongIDs: [String: [String]]? = nil
        // crash-pattern: allow song-id-collection-property 快照最近播放 JSON 字段
        var recentPlaybackSongIDs: [String]?
        /// Account-or-source-prefixed identity keys ("<id>:<filePath>").
        /// Persisted via Array because Set isn't Codable-stable across
        /// SDK revs. Optional so old snapshots decode without it.
        var deletedSongIdentities: [String]?
        /// 每条墓碑的证据, 见 `MusicLibrary.deletedSongIdentityDetails`。
        /// Optional: 旧快照没有这张表, 解码照常; 旧版本的 App 写回快照时会把
        /// 它整个丢掉, 那些键退化成「无证据的旧墓碑」, 永不因扫描撤销 ——
        /// 安全退化, 不会把已删的歌放回来。
        var deletedSongIdentityDetails: [String: LibrarySongTombstoneDetail]? = nil
        /// CloudKit-pulled playlist entries waiting for a local song to
        /// match. Optional so old snapshots decode cleanly with no entries.
        var pendingPlaylistIdentities: [String: [PendingSongIdentity]]?
        var pendingHistoryIdentities: [PendingSongIdentity]?
        /// 歌单里置灰的占位条目。Optional: 旧快照没有; 旧版本写回时会丢掉它,
        /// 占位 id 随后被当成失效成员清掉 —— 退化成以前「没对上就不导入」的样子。
        var playlistPendingEntries: [String: PlaylistPendingEntry]? = nil
        /// True when `songs` was left out because the incremental song store
        /// holds them (a library far past what the iCloud / Apple TV transfer
        /// accepts). Such a snapshot is never handed to another device, and a
        /// load that cannot read the store will not persist over it. Sorts
        /// before `songs`, which the trailing-array encoder needs last.
        var separateSongStore: Bool? = nil
    }

    private struct PlaylistDurabilityLedger: Codable, Sendable {
        var playlists: [Playlist]
        var mirrorPlaylistSuppressions: [MirrorPlaylistSuppression]
        var artworkOverrides: [LibraryArtworkOverride]? = nil
    }
}

extension Notification.Name {
    static let primuseMemoryPressure = Notification.Name("primuse.memoryPressure")
    /// Posted by MetadataAssetStore after lyrics are cached for a songID.
    /// userInfo: ["songID": String, "lyricsText": String]. MusicLibrary 监听
    /// 后, 把对应 song 的 lyricsText 字段更新写库 + 翻 FTS5 索引, 让歌词
    /// 全文搜索覆盖新写入的歌 (不止 backfill 跑过的老歌)。
    static let primuseLyricsDidCache = Notification.Name("primuse.lyricsDidCache")
    /// Posted once a background persistent search-index pass completes. An
    /// open search page reruns only its local query so newly indexed pinyin
    /// lyrics appear without issuing another Apple Music network request.
    static let primuseLibrarySearchIndexDidChange = Notification.Name("primuse.librarySearchIndexDidChange")
    /// 请求全屏打开 NowPlayingView。SearchView 点歌词命中结果时会触发, 让
    /// 用户立刻看到歌词上下文 + auto-seek 到命中行。
    static let primuseRequestShowNowPlaying = Notification.Name("primuse.requestShowNowPlaying")
    /// Apple Music 即将开始 / 接管系统侧播放。AudioPlayerService 收到要停掉
    /// 自家 player + 清 currentSong, 让 mini player 切换到 AppleMusicAccessory,
    /// audio session 让给 ApplicationMusicPlayer。
    static let primuseAppleMusicWillPlay = Notification.Name("primuse.appleMusicWillPlay")
    static let primusePlaylistsDidChange = Notification.Name("primuse.playlistsDidChange")
    /// 本机的评分或评论变了(含扫描读回的服务端评分、改绑服务端条目)。userInfo["keys"] 是
    /// `LibraryReviewSubject.storageKey`,iCloud 同步据此上传;套用 iCloud 送来的评分时不发。
    static let primuseLibraryReviewsDidChange = Notification.Name("primuse.libraryReviewsDidChange")
    /// iCloud 送来的评分评论合进了曲库(userInfo `keys`)。和上一条分开:iCloud 不该为它再传回去。
    static let primuseLibraryRemoteReviewsDidApply = Notification.Name("primuse.libraryRemoteReviewsDidApply")
    static let primuseArtworkOverridesDidChange = Notification.Name("primuse.artworkOverridesDidChange")
    static let primusePlaylistDidDelete = Notification.Name("primuse.playlistDidDelete")
    static let primuseSmartPlaylistsDidChange = Notification.Name("primuse.smartPlaylistsDidChange")
    static let primuseSmartPlaylistDidDelete = Notification.Name("primuse.smartPlaylistDidDelete")
    static let primusePlaybackHistoryDidChange = Notification.Name("primuse.playbackHistoryDidChange")
    static let primuseSourcesDidChange = Notification.Name("primuse.sourcesDidChange")
    static let primuseSourceDidDelete = Notification.Name("primuse.sourceDidDelete")
    static let primuseScraperConfigDidChange = Notification.Name("primuse.scraperConfigDidChange")
    static let primuseScraperConfigDidDelete = Notification.Name("primuse.scraperConfigDidDelete")
    /// Posted from `MusicLibrary.addSongs` when a re-scan finds an existing
    /// path with different size/mtime — i.e. the user replaced the file
    /// remotely. `userInfo["songs"]` is the `[Song]` of fresh bare songs;
    /// listeners (SourceManager, MetadataBackfillService) drop stale audio
    /// caches and clear failed-backfill marks for these IDs.
    static let primuseSongContentChanged = Notification.Name("primuse.songContentChanged")
    /// Posted when a stable Song ID moves to another provider path. Parallel
    /// `previousSongs` and `songs` arrays let cache owners migrate path-keyed
    /// files without touching Song-ID-keyed user metadata.
    static let primuseSongLocationChanged = Notification.Name("primuse.songLocationChanged")
    /// Posted when lyrics for a song are replaced by a user action such as
    /// manual scraping. Current playback surfaces (MacNowPlayingView,
    /// MacMiniPlayerView, DesktopLyricsView) reload their in-memory lyrics
    /// when their current song matches `note.object as? String`.
    static let primuseLyricsDidChange = Notification.Name("primuse.lyricsDidChange")
    /// Posted when artwork memory cache entries are invalidated. Visible
    /// `CachedArtworkView`s whose song/ref matches reload even when the
    /// deterministic cover file name did not change after scraping.
    static let primuseArtworkDidInvalidate = Notification.Name("primuse.artworkDidInvalidate")
    /// Posted after artwork data is persisted under a song ID. Matching
    /// placeholders and the active player retry their artwork lookup, while
    /// cover-driven theme extraction refreshes from the same cache entry.
    static let primuseArtworkDidCache = Notification.Name("primuse.artworkDidCache")
    /// Posted when the artwork content pool evicts cover bytes for capacity.
    /// `userInfo["refs"]` is the `Set<String>` of cover reference file names
    /// whose bytes are gone. Listeners must clear the matching
    /// `Song.coverArtFileName` so the backfill queue can read the cover again —
    /// a reference left pointing at deleted bytes reads as "this song already
    /// has a cover" and is never repaired.
    static let primuseArtworkContentEvicted = Notification.Name("primuse.artworkContentEvicted")
    /// Posted when songs leave the library because the user deleted them or a
    /// complete re-scan no longer sees their source files. `userInfo["songs"]`
    /// is the removed `[Song]`; listeners drop audio/artwork/lyrics caches.
    static let primuseSongsRemoved = Notification.Name("primuse.songsRemoved")
    /// Posted when an authoritative full scan completes pruning for one or more sources.
    /// `userInfo["sourceIDs"]` is the `Set<String>` of pruned source IDs.
    static let primuseSourceCatalogPruned = Notification.Name("primuse.sourceCatalogPruned")
    /// Posted in addition to `primuseSourcesDidChange` when a source is
    /// soft-deleted locally. CloudKitSyncService persists a tombstone payload
    /// so a reset cursor or fresh device cannot interpret absence as restore.
    static let primuseSourceDidSoftDelete = Notification.Name("primuse.sourceDidSoftDelete")
    /// Posted after CloudKit confirms a MusicSource tombstone payload save.
    /// AppServices uses it to retire the corresponding durable cleanup step.
    static let primuseSourceTombstoneDidSync = Notification.Name("primuse.sourceTombstoneDidSync")
    /// CloudAccount upsert (insert / edit / soft-delete bumping
    /// modifiedAt). Mirror of `primuseSourcesDidChange` for the new
    /// account record type.
    static let primuseCloudAccountsDidChange = Notification.Name("primuse.cloudAccountsDidChange")
    /// CloudAccount soft-delete (push real `deleteRecord` to CloudKit so
    /// the upstream record clears). Mirror of `primuseSourceDidSoftDelete`.
    static let primuseCloudAccountDidSoftDelete = Notification.Name("primuse.cloudAccountDidSoftDelete")
    /// CloudAccount permanent delete (post-30-day prune).
    static let primuseCloudAccountDidDelete = Notification.Name("primuse.cloudAccountDidDelete")
}

/// 一次批量封面失效涉及的歌与新旧封面引用, 发布方只建一次集合随通知带上。
/// 补读一次写回几千首: 屏上每个封面要是各自把整批令牌过一遍, 一次发布就在主线程上
/// 卡几百毫秒; 拿自己那两三个标识来查就是常数时间。
final class ArtworkInvalidationBatch: Sendable {
    static let userInfoKey = "batch"

    // crash-pattern: allow song-id-collection-property 封面批量失效通知载荷
    let songIDs: Set<String>
    let references: Set<String>

    init(songIDs: Set<String>, references: Set<String>) {
        self.songIDs = songIDs
        self.references = references
    }

    static func from(_ note: Notification) -> ArtworkInvalidationBatch? {
        note.userInfo?[userInfoKey] as? ArtworkInvalidationBatch
    }

    /// 歌曲 ID 或封面引用, 两种都认。
    func contains(_ token: String) -> Bool {
        songIDs.contains(token) || references.contains(token)
    }
}

extension MusicLibrary {
    func artistHasAppleMusicSongs(_ artistID: String) -> Bool {
        artistSongs(artistID).contains { $0.sourceID == AppleMusicLibraryIdentity.sourceID }
    }

    func hasAppleMusicSongs(for subject: LibraryInsightSubject) -> Bool {
        if subject.kind == .album {
            return catalogAlbums().contains { album in
                album.title == subject.albumTitle
                    && (album.artistName ?? "") == subject.artistName
                    && albumSongs(album.id).contains { $0.sourceID == AppleMusicLibraryIdentity.sourceID }
            }
        }
        return catalogArtists().contains { $0.name == subject.artistName && artistHasAppleMusicSongs($0.id) }
    }
}

extension MusicLibrary {
    struct FolderMarksApplyResult {
        var matchedSongs = 0
        /// 合并后在曲库里真的变了的评分键。
        var changedReviewKeys: Set<String> = []
        // crash-pattern: allow song-id-collection-property 单个专辑文件夹标记新点亮的红心曲目 id
        var likedSongIDs: [String] = []
    }

    /// 一个源的歌按专辑分组,算出各专辑的文件夹。没有专辑标签的歌和流地址算作别的专辑,
    /// 和写简介时(`LibraryInsightWriteback`)的判断一致。不碰曲库状态,调用方拿快照放后台线程算。
    nonisolated static func folderMarkLayout(of songs: [Song], sourceID: String) -> FolderMarkLayout {
        var groups: [String: [Song]] = [:]
        var others: [String] = []
        for song in songs where song.sourceID == sourceID && !song.filePath.isEmpty {
            if let albumID = song.albumID, !song.isStreamDescriptor {
                groups[albumID, default: []].append(song)
            } else {
                others.append(song.filePath)
            }
        }
        let folders = LibraryInsightFolderPolicy.albumFolders(
            tracksByAlbum: groups.mapValues { $0.map(\.filePath) },
            otherTrackPaths: others
        )
        return FolderMarkLayout(groups: groups, folders: folders)
    }

    /// 要写的改动落在哪些专辑文件夹上:`wanted` 是由歌曲改动查出来的(源 → 专辑),
    /// `albumIDs` 是专辑本身的评分评论(可能跨几个源)。同一个文件夹只出一项。
    nonisolated static func folderMarkTargets(
        songs: [Song],
        wanted: [String: Set<String>],
        albumIDs: Set<String>,
        sourceIDs: Set<String>
    ) -> [FolderMarkTarget] {
        var wanted = wanted
        if !albumIDs.isEmpty {
            for song in songs {
                if let albumID = song.albumID, albumIDs.contains(albumID) {
                    wanted[song.sourceID, default: []].insert(albumID)
                }
            }
        }
        wanted = wanted.filter { sourceIDs.contains($0.key) }
        guard !wanted.isEmpty else { return [] }
        let songsBySource = Dictionary(grouping: songs.lazy.filter { wanted[$0.sourceID] != nil }, by: \.sourceID)
        var targets: [FolderMarkTarget] = []
        for (sourceID, albums) in wanted.sorted(by: { $0.key < $1.key }) {
            let layout = folderMarkLayout(of: songsBySource[sourceID] ?? [], sourceID: sourceID)
            for albumID in albums.sorted() {
                guard let folder = layout.folders[albumID], let albumSongs = layout.groups[albumID] else { continue }
                targets.append(FolderMarkTarget(sourceID: sourceID, albumID: albumID, folder: folder, songs: albumSongs))
            }
        }
        return targets
    }

    /// 把一个专辑文件夹的标记合进曲库:评分评论按各自的修改时间取新的,红心只加不减。
    @discardableResult
    func applyFolderMarks(
        _ marks: LibraryFolderMarks,
        songs: [Song],
        folder: String,
        albumID: String
    ) -> FolderMarksApplyResult {
        var result = FolderMarksApplyResult()
        var reviews: [LibraryReview] = []
        for song in songs {
            guard let file = LibraryFolderMarksPolicy.relativePath(of: song.filePath, inFolder: folder),
                  let track = marks.track(
                    for: LibraryFolderMarks.Key(file: file, cueTrack: Self.folderMarkCueTrack(of: song)),
                    duration: song.duration
                  ) else { continue }
            result.matchedSongs += 1
            let subject = LibraryReviewSubject.song(song.id)
            if let review = Self.folderMarkReview(from: track.mark, subject: subject,
                                                  local: storedLibraryReview(for: subject)) {
                reviews.append(review)
            }
            if track.mark.liked == true, !isLiked(songID: song.id) { result.likedSongIDs.append(song.id) }
        }
        if let album = marks.album {
            let subject = LibraryReviewSubject.album(albumID)
            if let review = Self.folderMarkReview(from: album, subject: subject, local: storedLibraryReview(for: subject)) {
                reviews.append(review)
            }
        }
        if !reviews.isEmpty {
            let before = Dictionary(
                reviews.map { ($0.subject.storageKey, storedLibraryReview(for: $0.subject)) },
                uniquingKeysWith: { first, _ in first }
            )
            mergeFolderMarkReviews(reviews)
            for review in reviews
            where storedLibraryReview(for: review.subject) != before[review.subject.storageKey] ?? nil {
                result.changedReviewKeys.insert(review.subject.storageKey)
            }
        }
        if !result.likedSongIDs.isEmpty { likeSongs(result.likedSongIDs) }
        return result
    }

    nonisolated static func folderMarkCueTrack(of song: Song) -> Int? {
        guard song.cueSheetPath != nil else { return nil }
        return song.sacdTrackNumber ?? song.trackNumber
    }

    nonisolated static func folderMark(from review: LibraryReview?) -> LibraryFolderMarks.Mark {
        guard let review else { return LibraryFolderMarks.Mark() }
        return LibraryFolderMarks.Mark(
            rating: review.isDeleted ? nil : review.rating,
            ratingModifiedAt: Date(timeIntervalSince1970: review.ratingVersion),
            comment: review.isDeleted ? "" : review.comment,
            commentModifiedAt: Date(timeIntervalSince1970: review.commentVersion)
        )
    }

    /// 文件里的一项变成曲库的评分评论。没有时间的值算最旧(只补本机空着的);文件里只有清空记录、
    /// 本机也没有这一条时不必建删除记录。
    nonisolated static func folderMarkReview(
        from mark: LibraryFolderMarks.Mark,
        subject: LibraryReviewSubject,
        local: LibraryReview?
    ) -> LibraryReview? {
        let rating = LibraryReviewPreferences.normalizedRating(mark.rating)
        let comment = LibraryReviewPreferences.normalizedComment(mark.comment ?? "")
        let hasValue = rating != nil || !comment.isEmpty
        guard hasValue || local != nil else { return nil }
        guard hasValue || mark.ratingModifiedAt != nil || mark.commentModifiedAt != nil else { return nil }
        let ratingVersion = mark.ratingModifiedAt?.timeIntervalSince1970 ?? 0
        let commentVersion = mark.commentModifiedAt?.timeIntervalSince1970 ?? 0
        let latest = Date(timeIntervalSince1970: max(ratingVersion, commentVersion))
        return LibraryReview(
            subject: subject,
            rating: rating,
            comment: comment,
            updatedAt: latest,
            deletedAt: hasValue ? nil : latest,
            ratingModifiedAt: ratingVersion,
            commentModifiedAt: commentVersion
        )
    }

    /// 一组歌的 id 签名(FNV-1a):扫描后只重读歌曲 id 变了的专辑文件夹。
    nonisolated static func folderMarksSignature(of songs: [Song]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for id in songs.map(\.id).sorted() {
            for byte in id.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash ^= 0x1f
        }
        return String(hash, radix: 16)
    }
}

/// 一个源里各专辑的歌与专辑文件夹(`MusicLibrary.folderMarkLayout`)。
struct FolderMarkLayout: Sendable {
    // crash-pattern: allow library-array-property 单源文件夹标记导出分组缓冲
    var groups: [String: [Song]] = [:]
    var folders: [String: String] = [:]
}

/// 一个要写 album.nfo 的专辑文件夹。
struct FolderMarkTarget: Sendable {
    let sourceID: String
    let albumID: String
    let folder: String
    // crash-pattern: allow library-array-property 单个专辑文件夹内的曲目列表
    let songs: [Song]
}

extension LibraryGroupingReference.DerivedIDMemo {
    /// App 里的「未知艺人」是本地化文本。
    convenience init() {
        self.init(unknownArtist: String(localized: "unknown_artist"))
    }
}

// MARK: - By-id reads while the song model is not loaded

/// 模型不在内存里时按 id 取过的专辑、艺人(含「没有」)。目录每变一次(主线程上的修订号)整份作废;
/// 各至多 `limit` 项,满了就清空重来。
struct CatalogCollectionLookups {
    static let limit = 512
    private var albumRevision: UInt64?
    private var artistRevision: UInt64?
    private var albums: [String: Album?] = [:]
    private var artists: [String: Artist?] = [:]
    /// 按名字找的(`visibleAlbum(titled:artistName:)`、`visibleArtist(named:)`),键见调用方。
    private var albumsByName: [String: Album?] = [:]
    private var artistsByName: [String: Artist?] = [:]
    /// 「专辑艺术家」按 id(随专辑与艺人两边变)。
    private var albumArtists: [String: Artist?] = [:]

    private mutating func syncAlbums(_ revision: UInt64) {
        guard albumRevision != revision else { return }
        albumRevision = revision
        albums.removeAll(keepingCapacity: true)
        albumsByName.removeAll(keepingCapacity: true)
        albumArtists.removeAll(keepingCapacity: true)
    }

    private mutating func syncArtists(_ revision: UInt64) {
        guard artistRevision != revision else { return }
        artistRevision = revision
        artists.removeAll(keepingCapacity: true)
        artistsByName.removeAll(keepingCapacity: true)
        albumArtists.removeAll(keepingCapacity: true)
    }

    mutating func albumArtist(_ id: String, albumRevision: UInt64, artistRevision: UInt64) -> Artist?? {
        syncAlbums(albumRevision)
        syncArtists(artistRevision)
        return albumArtists[id]
    }

    mutating func remember(albumArtist: Artist?, id: String) {
        if albumArtists.count >= Self.limit { albumArtists.removeAll(keepingCapacity: true) }
        albumArtists[id] = .some(albumArtist)
    }

    /// 外层 nil:没记过。
    mutating func album(_ id: String, revision: UInt64) -> Album?? {
        syncAlbums(revision)
        return albums[id]
    }

    mutating func remember(album: Album?, id: String) {
        if albums.count >= Self.limit { albums.removeAll(keepingCapacity: true) }
        albums[id] = .some(album)
    }

    mutating func album(named key: String, revision: UInt64) -> Album?? {
        syncAlbums(revision)
        return albumsByName[key]
    }

    mutating func remember(album: Album?, named key: String) {
        if albumsByName.count >= Self.limit { albumsByName.removeAll(keepingCapacity: true) }
        albumsByName[key] = .some(album)
    }

    mutating func artist(_ id: String, revision: UInt64) -> Artist?? {
        syncArtists(revision)
        return artists[id]
    }

    mutating func remember(artist: Artist?, id: String) {
        if artists.count >= Self.limit { artists.removeAll(keepingCapacity: true) }
        artists[id] = .some(artist)
    }

    mutating func artist(named name: String, revision: UInt64) -> Artist?? {
        syncArtists(revision)
        return artistsByName[name]
    }

    mutating func remember(artist: Artist?, named name: String) {
        if artistsByName.count >= Self.limit { artistsByName.removeAll(keepingCapacity: true) }
        artistsByName[name] = .some(artist)
    }
}

#if DEBUG
/// 测试:交给 `persistSongChanges` 的一次改动。
struct LibraryPersistedSongChangeSet {
    // crash-pattern: allow library-array-property 只编进 DEBUG、只有测试打开记录时才有;一次突变交来的那几行
    var upserts: [Song]
    // crash-pattern: allow song-id-collection-property 测试记录的单次持久化删除 id 集
    var deletingIDs: Set<String>
    var renaming: [String: String]
}

#endif

extension MusicLibrary {
    static let answersByIDBeforeFirstPublish = false

    var mayAnswerOutsideTheModel: Bool {
        if catalogAttached || isReady { return true }
        return Self.answersByIDBeforeFirstPublish
    }

    var canAnswerSongLookups: Bool {
        lookupOutsideTheModel != nil
    }

    func songsForSynchronization(ids: [String]) -> [Song?]? {
        guard let lookup = lookupOutsideTheModel,
              let stored = storedSongsOutsideTheModel(ids, lookup: lookup, observed: false) else { return nil }
        guard !deviceLocalExcludedSongsByID.isEmpty else { return stored }
        return zip(ids, stored).map { id, song in song ?? retainedSongForSynchronization(id) }
    }

    var rowWritesWithoutTheModel: LibraryCatalogSongLookup? {
        guard isReady, catalogAttached, hasAuthoritativeCatalog,
              !persistenceBlockedByCorruption, !sourceRemovalInProgress, deferredMutations.isEmpty else { return nil }
        return lookupOutsideTheModel
    }

    fileprivate var portableSnapshotIsSongless: Bool {
        hasAuthoritativeCatalog && !catalogRequiresExternalSnapshotRetry
    }

    fileprivate var smallStateIsWritable: Bool {
        !isPreparing && !catalogRequiresExternalSnapshotRetry
    }

    var smallStateWritesWithoutTheModel: LibraryCatalogSongLookup? {
        guard portableSnapshotIsSongless else { return nil }
        return rowWritesWithoutTheModel
    }

    fileprivate func deferringSmallStateMutation(
        _ work: @escaping @MainActor () -> Void, caller: StaticString = #function
    ) -> Bool {
        if smallStateWritesWithoutTheModel != nil { return false }
        return deferringUntilReady(work, caller: caller)
    }

    var appliesSmallStateWithoutTheModel: Bool {
        smallStateWritesWithoutTheModel != nil
    }

    fileprivate func deferringRemoteMembership(
        identities: [SongIdentity]?, _ work: @escaping @MainActor () -> Void, caller: StaticString = #function
    ) -> Bool {
        guard isPreparing || sourceRemovalInProgress else { return false }
        if smallStateWritesWithoutTheModel != nil {
            let identities = identities ?? []
            if identities.isEmpty { return false }
            if let resolution = activeCatalogIdentityResolution,
               catalogIdentityResolution(resolution, covers: identities) {
                return false
            }
        }
        return deferringUntilReady(work, caller: caller)
    }

    func prepareCatalogIdentityResolution(for identities: [SongIdentity]) async -> CatalogIdentityResolution? {
        guard !identities.isEmpty, smallStateWritesWithoutTheModel != nil,
              queuedSongFieldEdits.isEmpty, let lookup = lookupOutsideTheModel else { return nil }
        let writes = lookup.pendingWrites
        if writes.pendingCount > 0 {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2)),
                  smallStateWritesWithoutTheModel != nil, queuedSongFieldEdits.isEmpty
            else { return nil }
        }
        let sequence = writes.lastSequence
        guard writes.pendingCount == 0, writes.answersLikeMemory, let readToken = serverSyncReadToken() else { return nil }
        let exclusionRevision = deviceLocalExclusionRevision
        let excludesSongsOnThisDevice = !deviceLocalExcludedSongIdentities.isEmpty
        let started = ContinuousClock.now
        guard let read = await Task.detached(priority: .utility, operation: {
            try? CatalogIdentityRead(identities, lookup: lookup, candidatesForStoredIDs: excludesSongsOnThisDevice)
        }).value else {
            return nil
        }
        guard writes.lastSequence == sequence, writes.pendingCount == 0, writes.answersLikeMemory, serverSyncReadToken() == readToken,
              deviceLocalExclusionRevision == exclusionRevision, queuedSongFieldEdits.isEmpty,
              smallStateWritesWithoutTheModel != nil else { return nil }
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        plog(
            "☁️ CK-b: identities from the catalog identities=\(identities.count) stored=\(read.stored.count) "
                + "candidates=\(read.rows.count) ms=\(elapsed)"
        )
        return CatalogIdentityResolution(
            pendingWrites: ObjectIdentifier(writes), sequence: sequence, exclusionRevision: exclusionRevision,
            identityIDs: Set(identities.map(\.songID)), read: read, readToken: readToken
        )
    }

    func readyToResolveRemoteIdentities(_ resolution: CatalogIdentityResolution) -> Bool {
        guard catalogIdentityResolutionIsCurrent(resolution) else { return false }
        let excludes = !deviceLocalExcludedSongIdentities.isEmpty
        func admits(_ song: Song) -> Bool { !excludes || admittedOutsideTheModel(song) != nil }
        var present = Set<String>()
        for id in resolution.identityIDs {
            if let song = resolution.read.stored[id], admits(song) {
                present.insert(id)
            } else if retainedSongForSynchronization(id) != nil {
                present.insert(id)
            }
        }
        let rows = resolution.read.rows.filter { admits($0) }
        present.formUnion(rows.map(\.id))
        resolution.rows = rows
        resolution.askedIDs = resolution.identityIDs.union(rows.map(\.id))
        resolution.presentIDs = present
        return true
    }

    /// 落地这一批记录时装上事先读好的候选(nil 时什么都不装),做完卸下。
    func resolvingRemoteIdentities(_ resolution: CatalogIdentityResolution?, _ work: () -> Void) {
        let previous = activeCatalogIdentityResolution
        activeCatalogIdentityResolution = resolution
        defer { activeCatalogIdentityResolution = previous }
        work()
    }

    private func catalogIdentityResolutionIsCurrent(_ resolution: CatalogIdentityResolution) -> Bool {
        guard smallStateWritesWithoutTheModel != nil, queuedSongFieldEdits.isEmpty,
              deviceLocalExclusionRevision == resolution.exclusionRevision,
              let writes = lookupOutsideTheModel?.pendingWrites else { return false }
        return ObjectIdentifier(writes) == resolution.pendingWrites && writes.answersLikeMemory
            && writes.pendingCount == 0 && writes.lastSequence == resolution.sequence && serverSyncReadToken() == resolution.readToken
    }

    /// 这些身份由这份候选答得了:候选还作数、它们的 id 都问过、按 id 认不出的那些要的标题与路径都读过候选。
    func catalogIdentityResolution(_ resolution: CatalogIdentityResolution, covers identities: [SongIdentity]) -> Bool {
        guard !resolution.askedIDs.isEmpty, catalogIdentityResolutionIsCurrent(resolution) else { return false }
        return identities.allSatisfy { identity in
            guard resolution.askedIDs.contains(identity.songID) else { return false }
            guard !resolution.presentIDs.contains(identity.songID) else { return true }
            return (identity.title.isEmpty || resolution.titles.contains(identity.title))
                && (identity.filePath.isEmpty || resolution.paths.contains(identity.filePath))
        }
    }

    /// 由候选建的身份索引,与 `makeIdentityResolutionIndex` 拿整库数组建的相同(候选里有数组那一遍会收的每一行,
    /// 先后相同);nil:这份候选答不了这些身份。
    private func catalogIdentityResolutionIndex(
        for identities: [SongIdentity], using resolution: CatalogIdentityResolution
    ) -> IdentityResolutionIndex? {
        guard catalogIdentityResolution(resolution, covers: identities) else { return nil }
        let unresolved = identities.filter { !resolution.presentIDs.contains($0.songID) }
        let candidates = Self.identityResolutionCandidates(
            for: unresolved, songs: resolution.rows, deviceLocalSourceIDs: deviceLocalSourceIDsProvider?() ?? []
        )
        var index = finishIdentityResolutionIndex(candidates, identities: unresolved)
        index.presentSongIDs = resolution.presentIDs
        return index
    }

    private func identitySongIsPresent(_ id: String, _ index: IdentityResolutionIndex) -> Bool {
        if let present = index.presentSongIDs { return present.contains(id) }
        return songForSynchronization(id: id) != nil
    }

    #if DEBUG
    /// 测试:播放记录里等着本机的歌出现的那些身份。
    var pendingHistoryIdentitiesForTesting: [SongIdentity] { pendingHistoryIdentities.map(\.identity) }
    #endif

    /// 一批 iCloud 记录认成员身份要的候选(`prepareCatalogIdentityResolution`)。只在主线程上用。
    final class CatalogIdentityResolution {
        fileprivate let pendingWrites: ObjectIdentifier, readToken: ServerSyncReadToken
        fileprivate let sequence: UInt64
        fileprivate let exclusionRevision: UInt64
        // crash-pattern: allow song-id-collection-property 单批远端身份对账的输入 id 集
        fileprivate let identityIDs: Set<String>
        fileprivate let read: CatalogIdentityRead
        /// 按此刻的本机移除表筛过的候选行(`readyToResolveRemoteIdentities` 定下)。
        // crash-pattern: allow library-array-property 不超过物化上限(`identityCandidates` 的 limit),落地完就丢
        fileprivate(set) var rows: [Song] = []
        fileprivate var askedIDs: Set<String> = []
        fileprivate(set) var presentIDs: Set<String> = []

        fileprivate init(
            pendingWrites: ObjectIdentifier, sequence: UInt64, exclusionRevision: UInt64,
            identityIDs: Set<String>, read: CatalogIdentityRead, readToken: ServerSyncReadToken
        ) {
            self.pendingWrites = pendingWrites; self.readToken = readToken
            self.sequence = sequence
            self.exclusionRevision = exclusionRevision
            self.identityIDs = identityIDs
            self.read = read
        }

        fileprivate var titles: Set<String> { read.titles }
        fileprivate var paths: Set<String> { read.paths }

        /// 读出来的候选行数(测试与日志用)。
        var candidateCount: Int { read.rows.count }
    }

    /// 在主线程外从目录读的那一份:身份上的 id 在目录里的那几行,按 id 认不出的身份要的候选。
    fileprivate struct CatalogIdentityRead: Sendable {
        /// 身份上的 id 在目录里存着的那一行(还没按本机移除表筛)。
        // crash-pattern: allow library-array-property 一批 iCloud 记录的成员那么多行,落地完就丢
        let stored: [String: Song]
        let titles: Set<String>
        let paths: Set<String>
        /// 标题或路径对得上的歌(含停用源),库内顺序。
        // crash-pattern: allow library-array-property 不超过物化上限(`identityCandidates` 的 limit)
        let rows: [Song]

        /// `candidatesForStoredIDs`:目录里在的那几首也读候选(本机移除过歌时,它们可能被判成不在)。
        /// 候选多到取不全时抛 `unavailable`。
        init(_ identities: [SongIdentity], lookup: LibraryCatalogSongLookup, candidatesForStoredIDs: Bool) throws {
            let ids = Array(Set(identities.map(\.songID)))
            var stored: [String: Song] = [:]
            for case let song? in try lookup.songs(ids: ids) { stored[song.id] = song }
            // 比数组那条路要的宽一些(那边只拿带云账号的路径、本机文件源的路径),多出来的候选落地时按同一套规则筛掉。
            let unresolved = identities.filter { candidatesForStoredIDs || stored[$0.songID] == nil }
            let titles = Set(unresolved.compactMap { $0.title.isEmpty ? nil : $0.title })
            let paths = Set(unresolved.compactMap { $0.filePath.isEmpty ? nil : $0.filePath })
            guard let rows = try lookup.identityCandidates(titles: titles, paths: paths) else {
                throw LibraryCatalogReaderError.unavailable
            }
            self.stored = stored
            self.titles = titles
            self.paths = paths
            self.rows = rows
        }
    }

    enum SmallStateSongAccess {
        case memory
        // crash-pattern: allow library-array-property 小状态突变单批按 id 取出的行
        case stored([String: Song])
        // crash-pattern: allow song-id-collection-property 小状态突变单批存在性集合与合并行
        // crash-pattern: allow library-array-property 小状态批量合并所需的少量曲目行
        case present(Set<String>, rows: [String: Song] = [:])
    }

    func songAccessForSmallState(
        _ ids: [String], orDeferring work: @escaping @MainActor () -> Void, caller: StaticString = #function
    ) -> SmallStateSongAccess? {
        if let lookup = smallStateWritesWithoutTheModel, let rows = rowsForWritingWithoutTheModel(ids, lookup: lookup) {
            return .stored(rows)
        }
        if deferringUntilReady(work, caller: caller) { return nil }
        return .memory
    }

    func librarySongIsStored(_ id: String, _ access: SmallStateSongAccess) -> Bool {
        switch access {
        case .memory: return storedSong(id: id) != nil
        case .stored(let rows): return rows[id] != nil
        case .present(let ids, let rows): return ids.contains(id) || rows[id] != nil
        }
    }

    fileprivate func storedLibrarySong(_ id: String, _ access: SmallStateSongAccess) -> Song? {
        switch access {
        case .memory: return storedSong(id: id)
        case .stored(let rows), .present(_, let rows): return rows[id]
        }
    }

    private func deleteSongsWithoutTheModel(
        _ songsToDelete: [Song], sourceFileDeleted: Bool, lookup: LibraryCatalogSongLookup
    ) -> [String: Int]? {
        let idsToDelete = Set(songsToDelete.map(\.id))
        let affectedSourceIDs = Set(songsToDelete.map(\.sourceID))
        // 要读的先都读出来,读不出就什么都不动。
        let referenced = removedSongsReferencedByManualPlaylists(songsToDelete)
        var replacements: [String: String] = [:]
        if !referenced.isEmpty {
            guard let found = siblingReplacementsOutsideTheModel(
                for: referenced, excluding: idsToDelete, lookup: lookup
            ) else { return nil }
            replacements = found
        }
        guard let remainingCounts = remainingSongCountsOutsideTheModel(
            in: affectedSourceIDs, afterRemoving: idsToDelete, lookup: lookup
        ) else { return nil }

        discardRetainedSongs { idsToDelete.contains($0.id) }
        for song in songsToDelete {
            noteDirtyAlbumInferenceTitle(song.albumTitle)
            deletedSongIdentities.insert(identityKey(for: song))
        }
        recordTombstoneEvidence(for: songsToDelete, sourceFileDeleted: sourceFileDeleted)
        recordExclusionsForRetainedSourceFiles(songsToDelete)
        // 数组那条路是先改数组、最后才交改动;这里没有数组,先交改动,后面按 id 的读才认得出这些行没了。
        persistSongChanges(deletingIDs: idsToDelete, needsPromptCompatibilitySnapshot: true, withoutTheModel: true)
        reassignPlaylistMembers(ofRemoved: songsToDelete, leavingPlaceholders: false, preparedReplacements: replacements)
        dropRemovedSongsFromPlaylistsAndHistory(idsToDelete)
        cleanPlaylistEntries()
        cleanPlaybackHistoryEntries()
        postSongsRemoved(songsToDelete, songIDs: idsToDelete)
        return remainingCounts
    }

    /// 这几个源各自还剩多少首(含停用源,同数组那条路数 `songs`),`removedIDs` 当作已经删掉。nil:此刻读不出来。
    private func remainingSongCountsOutsideTheModel(
        in sourceIDs: Set<String>, afterRemoving removedIDs: Set<String>, lookup: LibraryCatalogSongLookup
    ) -> [String: Int]? {
        do {
            let counts = try lookup.songCountsBySource(treatingAsRemoved: removedIDs)
            return Dictionary(uniqueKeysWithValues: sourceIDs.map { ($0, max(0, counts[$0] ?? 0)) })
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 被删的歌里,还被某个手动歌单引用着的那些(同 `reassignPlaylistMembers` 开头那一遍;只看小状态)。
    func removedSongsReferencedByManualPlaylists(_ removed: [Song]) -> [Song] {
        guard !removed.isEmpty, !playlistSongIDs.isEmpty else { return [] }
        let removedByID = Dictionary(removed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var referenced: [String: Song] = [:]
        for playlist in allPlaylists where !playlist.isDeleted && playlist.allowsManualSongMembership {
            guard let members = playlistSongIDs[playlist.id] else { continue }
            for id in members {
                if let song = removedByID[id] { referenced[id] = song }
            }
        }
        return Array(referenced.values)
    }

    /// `siblingReplacements(for:)` 在歌曲模型不在内存里时的做法:候选(标题粗筛对得上、不在停用的源里、不是这次
    /// 要删的)从目录按标题一列筛出来,与拿整库数组筛的相同,再交给同一个匹配器。
    /// nil:此刻读不出来,或者候选多到取不全(匹配不能拿不全的候选做)。
    private func siblingReplacementsOutsideTheModel(
        for removed: [Song], excluding removedIDs: Set<String>, lookup: LibraryCatalogSongLookup
    ) -> [String: String]? {
        let coarseKeys = Set(removed.map { Self.coarseTitleKey($0.title) }.filter { !$0.isEmpty })
        guard !coarseKeys.isEmpty else { return [:] }
        let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
        do {
            guard let matching = try lookup.songs(titleMatching: { coarseKeys.contains(Self.coarseTitleKey($0)) }) else {
                return siblingReplacementsFromFlushedCatalog(for: removed, excluding: removedIDs, lookup: lookup)
            }
            let candidates = matching.filter {
                !removedIDs.contains($0.id) && !disabled.contains($0.sourceID) && admittedOutsideTheModel($0) != nil
            }
            guard !candidates.isEmpty else { return [:] }
            let matcher = PlaylistEntryMatcher(songs: candidates)
            var result: [String: String] = [:]
            for song in removed {
                if let best = matcher.match(PlaylistEntryMatcher.subject(of: song)).best {
                    result[song.id] = best.id
                }
            }
            return result
        } catch {
            if let fallback = siblingReplacementsFromFlushedCatalog(for: removed, excluding: removedIDs, lookup: lookup) {
                return fallback
            }
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 歌单成员、最近播放里去掉刚删的那些 id(置灰占位、等身份认领的成员不动)。模型在内存里时这一步由
    /// `cleanPlaylistEntries` / `cleanPlaybackHistoryEntries` 整遍核对来做;这里已经知道删的是哪些,不必把每个
    /// 成员都拿去问目录。
    func dropRemovedSongsFromPlaylistsAndHistory(_ removedIDs: Set<String>) {
        for playlistID in playlistSongIDs.keys {
            let current = playlistSongIDs[playlistID] ?? []
            guard current.contains(where: removedIDs.contains) else { continue }
            let waiting = Set((pendingPlaylistIdentities[playlistID] ?? []).map { $0.identity.songID })
            let kept = current.filter {
                !removedIDs.contains($0) || playlistPendingEntries[$0] != nil || waiting.contains($0)
            }
            if kept.count != current.count { playlistSongIDs[playlistID] = kept }
        }
        let referenced = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        if referenced.count != playlistPendingEntries.count { playlistPendingEntries = referenced }
        if recentPlaybackSongIDs.contains(where: removedIDs.contains) {
            recentPlaybackSongIDs = recentPlaybackSongIDs.filter { !removedIDs.contains($0) }
        }
    }

    /// 「从本机移除」的账本对着曲库核一遍 —— 装载时对整份歌曲做的那一遍(`loadSnapshot` 里的排除过滤)在歌曲模型
    /// 不装的时候没有人做。目录里还留着、而账本说本机不要的行(另一台设备的快照带回来的;上一次进程记了账、
    /// 行还没删完就没了)从旧库删掉,目录跟着删,列表从此看不到它;没有墓碑的记进保留目录,有墓碑的保留行丢掉,
    /// 与装载那一遍相同。不发 `.primuseSongsRemoved`(装载那一遍也不发)。
    ///
    /// 候选只从账本出发找,不扫整库:保留的行按 id、按「源 + 路径」;账本里「源:路径」形态的身份按路径。
    /// 只对得上分段键的 CUE 分轨行(没有保留行、也不是那条路径上库内顺序的第一首)这里找不到,要等装模型。
    ///
    /// 返回从曲库删掉的行数;nil:此刻做不了(模型在内存里、目录这条路不通、读失败)。
    @discardableResult
    func reconcileDeviceLocalExclusionsWithoutTheModel() -> Int? {
        guard let lookup = smallStateWritesWithoutTheModel else { return nil }
        guard !deviceLocalExcludedSongIdentities.isEmpty else { return 0 }
        do {
            var candidateIDs = Set(deviceLocalExcludedSongsByID.keys)
            for retained in deviceLocalExcludedSongsByID.values {
                if let id = try lookup.catalog.songID(sourceID: retained.sourceID, filePath: retained.filePath) {
                    candidateIDs.insert(id)
                }
            }
            let sourceIDs = Array(try lookup.catalog.songCountsBySource(.everything).keys)
            for identity in deviceLocalExcludedSongIdentities {
                for sourceID in sourceIDs where identity.hasPrefix(sourceID + ":") {
                    let filePath = String(identity.dropFirst(sourceID.count + 1))
                    if let id = try lookup.catalog.songID(sourceID: sourceID, filePath: filePath) {
                        candidateIDs.insert(id)
                    }
                }
            }
            let stored = try lookup.songs(ids: Array(candidateIDs)).compactMap { $0 }
            let excluded = stored.filter { isExcludedOnThisDevice($0) }
            guard !excluded.isEmpty else { return 0 }
            // 以下同装载那一遍。
            var retainedIDBySegmentKey: [String: String] = [:]
            for retained in deviceLocalExcludedSongsByID.values {
                if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: retained) {
                    retainedIDBySegmentKey[key] = retained.id
                }
            }
            for var song in excluded where !deletedSongIdentities.contains(identityKey(for: song)) {
                if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                    song.id = retainedIDBySegmentKey[key] ?? song.id
                    retainedIDBySegmentKey[key] = song.id
                }
                deviceLocalExcludedSongsByID[song.id] = song
            }
            let discarded = deviceLocalExcludedSongsByID.values.filter {
                deletedSongIdentities.contains(identityKey(for: $0))
            }
            for song in discarded {
                if let key = SongLocalRemovalPolicy.segmentExclusionKey(for: song) {
                    deviceLocalExcludedSongIdentities.remove(key)
                }
                deviceLocalExcludedSongsByID[song.id] = nil
                deviceLocalRemovalMetadataByID[song.id] = nil
            }
            do { try persistDeviceLocalExclusions() }
            catch { plog("Device-local exclusion reconciliation could not be saved: \(error.localizedDescription)") }
            persistSongChanges(
                deletingIDs: Set(excluded.map(\.id)), needsPromptCompatibilitySnapshot: true, withoutTheModel: true
            )
            plog("ℹ️ Removed \(excluded.count) song(s) excluded on this device without loading the library")
            return excluded.count
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 歌单成员与最近播放的清理,给歌曲模型没装的启动用:装载里那一遍(`StartupStorage.cleanPlaylistEntries`)拿装好的
    /// 歌曲数组滤,没装模型就没有数组可对。这里把要问的 id 交给目录查在不在(`existingSongIDs`:只查行号,在主线程外),
    /// 回到主线程叠上读之前就在路上的改动;本机移除后留着的那一份照旧算在(口径同 `songForSynchronization`),置灰占位、
    /// 等身份认领的成员不动。读的这段时间里小状态或者曲库的行变过,这一次作废、什么都不动。
    ///
    /// 先做 `reconcileDeviceLocalExclusionsWithoutTheModel()` 再做这一步:目录里还留着的本机排除的行在这里算「在」。
    ///
    /// 返回清掉的成员数与最近播放条数;nil:没做(模型在内存里、目录这条路不通、读失败、期间状态变了)。
    func cleanPlaylistAndHistoryEntriesWithoutTheModel() async -> (members: Int, history: Int)? {
        guard let lookup = smallStateWritesWithoutTheModel, let host = catalogHost, host.rebuiltAfterCorruptionAt == nil else { return nil }
        let asked = Array(Set(playlistSongIDs.values.joined()).union(recentPlaybackSongIDs))
        guard !asked.isEmpty else { return (0, 0) }
        let inputs = playlistCleanupInputs
        let history = recentPlaybackSongIDs
        let pending = lookup.pendingWrites.pendingLookups()
        let sequence = lookup.pendingWrites.lastSequence
        let existing: Set<String>
        do {
            existing = try await host.reader.existingSongIDs(asked)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
        // 读的这段时间里没有新的改动登记进来:读之前在路上的那些(这期间可能已经提交)照登记的算,其余照目录的算。
        guard smallStateWritesWithoutTheModel != nil, inputs == playlistCleanupInputs,
              history == recentPlaybackSongIDs, sequence == host.pendingWrites.lastSequence else { return nil }
        func isInLibrary(_ id: String) -> Bool {
            let stored: Bool
            switch pending[id] {
            case .present?, .renamed?: stored = true
            case .deleted?: stored = false
            case .unknown?, nil: stored = existing.contains(id)
            }
            if stored { return true }
            guard let retained = deviceLocalExcludedSongsByID[id] else { return false }
            return !deletedSongIdentities.contains(identityKey(for: retained))
        }
        var removedMembers = 0
        for playlistID in playlistSongIDs.keys {
            let current = playlistSongIDs[playlistID] ?? []
            let waiting = Set((pendingPlaylistIdentities[playlistID] ?? []).map { $0.identity.songID })
            var seen = Set<String>()
            let kept = current.filter {
                (isInLibrary($0) || playlistPendingEntries[$0] != nil || waiting.contains($0))
                    && seen.insert($0).inserted
            }
            if kept.count != current.count {
                removedMembers += current.count - kept.count
                playlistSongIDs[playlistID] = kept
            }
        }
        let referenced = Self.referencedPendingEntries(playlistPendingEntries, memberships: playlistSongIDs)
        if referenced.count != playlistPendingEntries.count { playlistPendingEntries = referenced }
        let keptHistory = recentPlaybackSongIDs.filter(isInLibrary)
        let removedHistory = recentPlaybackSongIDs.count - keptHistory.count
        if removedHistory > 0 { recentPlaybackSongIDs = keptHistory }
        if removedMembers > 0 || removedHistory > 0 { persistSnapshot() }
        return (removedMembers, removedHistory)
    }

    #if DEBUG
    /// 测试:当作小状态又改过一次,让下一次落盘把同一份状态再写一遍(拿两条路写出来的文件逐字节比)。
    func markPortableSnapshotDirtyForTesting() {
        portableSnapshotMutationGeneration &+= 1
    }
    #endif

    /// 曲库里存着的行(待写登记 + 目录),不叠发布之前排队的整行替换:直接写旧库的那条路拿它当「改之前」。
    /// nil:此刻读不出来(目录读失败)。
    func rowsForWritingWithoutTheModel(_ ids: [String], lookup: LibraryCatalogSongLookup) -> [String: Song]? {
        #if DEBUG
        if !ids.isEmpty { Self.smallStateRowReadsForTesting?.append(ids.count) }
        #endif
        do {
            var rows: [String: Song] = [:]
            for (id, row) in zip(ids, try lookup.songs(ids: ids)) {
                if let row = admittedOutsideTheModel(row) { rows[id] = row }
            }
            return rows
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// `updateLyricsText` 在模型不在内存里时的做法:改动与数组那条路相同(同样的行、同样的先后)。
    /// 不做的:按源物化的缓存补丁(`patchSourceAssetReferences`,数组不在就没有这份缓存)。
    /// 返回 false(什么都没动):此刻读不出行,调用方照旧排队。
    fileprivate func updateLyricsTextWithoutTheModel(
        _ lyricsTextBySongID: [String: String], lookup: LibraryCatalogSongLookup
    ) -> Bool {
        let ids = Array(lyricsTextBySongID.keys)
        guard let rows = rowsForWritingWithoutTheModel(ids, lookup: lookup) else { return false }
        var changed: [Song] = []
        for (songID, text) in lyricsTextBySongID {
            guard var row = rows[songID], row.lyricsText != text else { continue }
            row.lyricsText = text
            changed.append(row)
        }
        guard !changed.isEmpty else { return true }
        plog("📚 updateLyricsText (model not loaded): requested=\(lyricsTextBySongID.count) applied=\(changed.count)")
        invalidateSearchCaches()
        persistSongChanges(upserts: changed, withoutTheModel: true)
        return true
    }

    /// `applyAssetReferencePatches` 在模型不在内存里时的做法。逐首的封面失效通知、替换令牌与数组那条路相同。
    /// 不做的(都要专辑那一层在内存里):封面回退的提升(`promotePreferredArtworkSongIfNeeded`)、
    /// 首选封面的修订号(`bumpArtworkLookupRevisionIfPreferred`)、按源物化缓存的补丁。那一层重新装载时按行重建。
    /// 返回 false(什么都没动):此刻读不出行。
    private func applyAssetReferencePatchesWithoutTheModel(
        _ patches: [String: PendingAssetReferencePatch], lookup: LibraryCatalogSongLookup
    ) -> Bool {
        guard let rows = rowsForWritingWithoutTheModel(Array(patches.keys), lookup: lookup) else { return false }
        var updatedSongs: [Song] = []
        var artworkChanges: [(songID: String, oldRef: String?, newRef: String?)] = []
        for (songID, patch) in patches {
            guard var updatedSong = rows[songID] else { continue }
            let oldCoverRef = updatedSong.coverArtFileName
            var changed = false
            if let coverRef = patch.coverRef, updatedSong.coverArtFileName != coverRef {
                updatedSong.coverArtFileName = coverRef
                changed = true
            }
            if let lyricsRef = patch.lyricsRef, updatedSong.lyricsFileName != lyricsRef {
                updatedSong.lyricsFileName = lyricsRef
                changed = true
            }
            if patch.updatesMusicVideo, updatedSong.mvPath != patch.musicVideoPath {
                updatedSong.mvPath = patch.musicVideoPath
                changed = true
            }
            guard changed else { continue }
            updatedSongs.append(updatedSong)
            if oldCoverRef != updatedSong.coverArtFileName {
                artworkChanges.append((songID: songID, oldRef: oldCoverRef, newRef: updatedSong.coverArtFileName))
            }
        }
        guard !updatedSongs.isEmpty else { return true }
        lastReplacedSong = updatedSongs.count == 1 ? updatedSongs.first : nil
        lastReplacedSongIDs = Set(updatedSongs.map(\.id))
        songReplacementToken = UUID()
        for change in artworkChanges {
            postArtworkInvalidation(songID: change.songID, oldRef: change.oldRef, newRef: change.newRef)
        }
        persistSongChanges(upserts: updatedSongs, withoutTheModel: true)
        return true
    }

    /// `replaceSong` / `replaceSongs` / `replaceSongsPreparedOffMain` 在模型不在内存里时的做法。这里管「分组输入没变」的替换(播放开始纠正时长、
    /// 技术信息刷新、补读的时长与码率):专辑/艺人 id 沿用存着的那一行,自动艺人图照常套,改动与数组那条路相同。
    ///
    /// 有一行的分组输入(或推断要看的年份、碟号、曲号、服务器专辑)变了:整批交给 `replacingRegroupedSongsWithoutTheModel`(S7b)。返回 false(什么都没动):
    /// 那边答不了,或者这些 id 上还有发布之前排队的字段改动,或者此刻读不出行。调用方照旧排队。
    ///
    /// 不做的(都要数组或专辑那一层):就地发布、首选封面修订号、派生集合的维护请求、待认领身份的重试
    /// (`schedulePendingIdentityFlush`);歌单与最近播放的清理不需要做(id 一个没动)。
    func replaceSongsWithoutTheModel(
        _ updatedSongs: [Song], choosingCover selectedCover: String?, entry: RowReplacementEntry, lookup: LibraryCatalogSongLookup
    ) -> Bool {
        let playlistCleanupWasVerified = playlistCleanupIsVerified
        let ids = updatedSongs.map(\.id)
        guard !ids.contains(where: { queuedSongFieldEdits[$0] != nil }),
              let before = rowsForWritingWithoutTheModel(ids, lookup: lookup) else { return false }
        for updated in updatedSongs {
            guard let previous = before[updated.id] else { continue }
            var candidate = updated
            if let selectedCover { candidate.coverArtFileName = selectedCover }
            guard Self.sharesGroupingInputs(previous, candidate), !Self.changesInferenceInputs(previous, candidate) else { return replacingRegroupedSongsWithoutTheModel(updatedSongs, choosingCover: selectedCover, entry: entry, lookup: lookup) }
        }
        // 与数组那条路同一个约定:窗口内的资源补丁先落地,再把补丁写过的字段叠回这一批整行。
        let updatedSongs = flushPendingAssetReferencePatches(overlaying: updatedSongs)
        // 补丁落地时读不出行会把它们排进队列,这之后再读不出行也一样:这一批跟着排队(调用方照旧排队,
        // 排的是「相对存着的那一行改了哪些字段」,补丁写的字段不在其中,重放时不会被盖回去)。
        guard rowWritesWithoutTheModel != nil,
              var current = rowsForWritingWithoutTheModel(ids, lookup: lookup) else { return false }
        var appliedIDs: Set<String> = []
        var lastApplied: Song?
        var artworkChanges: [(songID: String, oldRef: String?, newRef: String?)] = []
        var songListSnapshotChanged = false
        for updated in updatedSongs {
            guard let previousSong = current[updated.id] else { continue }
            let oldCoverRef = previousSong.coverArtFileName
            var s = updated
            if let selectedCover { s.coverArtFileName = selectedCover }
            s.albumID = previousSong.albumID
            s.artistID = previousSong.artistID
            applyAutomaticArtistArtwork(to: &s)
            if previousSong.sourceID != s.sourceID || previousSong.isPlayable != s.isPlayable {
                songListSnapshotChanged = true
            }
            current[s.id] = s
            lastApplied = s
            appliedIDs.insert(s.id)
            if oldCoverRef != s.coverArtFileName {
                artworkChanges.append((s.id, oldCoverRef, s.coverArtFileName))
            }
        }
        guard let lastApplied else { return true }
        lastReplacedSong = lastApplied
        lastReplacedSongIDs = appliedIDs
        if songListSnapshotChanged { songListSnapshotInvalidationRevision &+= 1 }
        songReplacementToken = UUID()
        if entry.isBatch {
            if !artworkChanges.isEmpty { postArtworkInvalidations(ArtworkInvalidationNotice(artworkChanges)) }
        } else if let change = artworkChanges.first {
            postArtworkInvalidation(songID: change.songID, oldRef: change.oldRef, newRef: change.newRef)
        }
        invalidateSearchCaches()
        persistSongChanges(upserts: appliedIDs.compactMap { current[$0] }, withoutTheModel: true)
        carryPlaylistCleanupVerification(playlistCleanupWasVerified)
        if !entry.isPreparedOffMain {
            cleanPlaylistEntries()
            cleanPlaybackHistoryEntries()
        }
        return true
    }

    // MARK: Row replacements queued before the model is loaded

    /// 模型还没装好、而按 id 读已经从目录答得出时,排队的整行替换不记整行,记「相对调用方此刻读到的那一行
    /// 改了哪些字段」;重放时对着那一刻曲库里的行把这些字段改上去。调用方是先读一行、改一个字段、再整行交回来的
    /// (时长纠正、封面、音轨清单、标签重读……):整行原样重放会把排在它前面的改动、装载时才做的迁移一起盖回去。
    /// 这期间按 id 再读,目录给的行上叠着已经排队的字段(`withQueuedFieldEdits`),调用方读得到自己刚交的改动。
    ///
    /// 返回 true:已经排队。false:这条路此刻不答(调用方手上的行不是从曲库读的),照旧整行排队。
    fileprivate func queuingRowEdits(for rows: [Song], replay: @escaping @MainActor ([Song]) -> Void) -> Bool {
        guard isPreparing || sourceRemovalInProgress, let lookup = lookupOutsideTheModel else { return false }
        var queued: [(row: Song, edits: [String: Any]?)] = []
        queued.reserveCapacity(rows.count)
        for row in rows {
            guard case .some(.some(let base)) = storedSongOutsideTheModel(row.id, lookup: lookup, observed: false),
                  let edits = Self.fieldEdits(from: base, to: row) else {
                // 曲库里读不到可比的那一行:这一首照旧整行。
                queued.append((row, nil))
                continue
            }
            queued.append((row, edits))
            if !edits.isEmpty { queuedSongFieldEdits[row.id, default: [:]].merge(edits) { _, new in new } }
        }
        let entries = queued
        deferredMutations.append { [weak self] in
            guard let self else { return }
            let merged = entries.compactMap { entry -> Song? in
                guard let edits = entry.edits else { return entry.row }
                // 重放的这一刻再读:行已经不在了就不写(整行替换对不在库里的行本来也不做事)。
                guard let current = self.storedSong(id: entry.row.id) else { return nil }
                return Self.applying(edits, to: current) ?? entry.row
            }
            if !merged.isEmpty { replay(merged) }
        }
        return true
    }

    func withQueuedFieldEdits(_ song: Song?) -> Song? {
        guard !queuedSongFieldEdits.isEmpty, let song, let edits = queuedSongFieldEdits[song.id] else { return song }
        return Self.applying(edits, to: song) ?? song
    }

    /// `Song` 按存盘的编码拆成「字段名 → 值」(曲库里的行不带播放区间,这一来一回不丢东西)。
    private static func encodedFields(of song: Song) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(song) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// `updated` 相对 `base` 改了哪些字段:改成的值;清掉的字段记 `NSNull`。
    private static func fieldEdits(from base: Song, to updated: Song) -> [String: Any]? {
        guard let before = encodedFields(of: base), let after = encodedFields(of: updated) else { return nil }
        var edits: [String: Any] = [:]
        for (key, value) in after {
            if let previous = before[key] as? NSObject, previous.isEqual(value) { continue }
            edits[key] = value
        }
        for key in before.keys where after[key] == nil { edits[key] = NSNull() }
        return edits
    }

    private static func applying(_ edits: [String: Any], to song: Song) -> Song? {
        guard !edits.isEmpty else { return song }
        guard var fields = encodedFields(of: song) else { return nil }
        for (key, value) in edits {
            if value is NSNull { fields[key] = nil } else { fields[key] = value }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fields) else { return nil }
        return try? JSONDecoder().decode(Song.self, from: data)
    }

    /// 模型不在内存里而目录答得出它的样子(已经跟上旧库、在跟写、没有等着跟上的整份替换)时,按 id 读的那条路;
    /// 否则 nil,调用方照今天的答法。先看索引(不登记观察,模型在的时候一步答完),再看许不许、目录答不答得了,

    var lookupOutsideTheModel: LibraryCatalogSongLookup? {
        guard mayAnswerOutsideTheModel else { return nil }
        return catalogHost?.songLookup()
    }

    var rangeLookupOutsideTheModel: LibraryCatalogSongLookup? {
        guard let lookup = lookupOutsideTheModel,
              lookup.pendingWrites.answersLikeMemory else { return nil }
        return lookup
    }

    func isVisibleOutsideTheModel(_ song: Song) -> Bool {
        let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
        return !disabled.contains(song.sourceID)
    }

    func admittedOutsideTheModel(_ song: Song?) -> Song? {
        guard let song else { return nil }
        if !deviceLocalExcludedSongIdentities.isEmpty, isExcludedOnThisDevice(song) { return nil }
        return song
    }

    func observeCatalogSongs() {
        _ = catalogHost?.revisions.songs
    }

    func noteCatalogByIDReadFailure(_ error: Error) {
        catalogByIDReadFailureCount += 1
        if catalogByIDReadFailureCount <= 20 {
            plog("📚 by-id catalog read failed (#\(catalogByIDReadFailureCount)): \(error)")
        }
    }

    fileprivate func storedSongOutsideTheModel(_ id: String, lookup: LibraryCatalogSongLookup, observed: Bool) -> Song?? {
        if observed { observeCatalogSongs() }
        do {
            return .some(withQueuedFieldEdits(admittedOutsideTheModel(try lookup.song(id: id))))
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 可见的那一行(不含停用的源),同 `visibleSong(id:)`。
    fileprivate func visibleSongOutsideTheModel(_ id: String, lookup: LibraryCatalogSongLookup, observed: Bool) -> Song?? {
        guard let stored = storedSongOutsideTheModel(id, lookup: lookup, observed: observed) else { return nil }
        guard let song = stored, isVisibleOutsideTheModel(song) else { return .some(nil) }
        return .some(song)
    }

    /// 一批 id 各自存着的那一行,与输入一一对应;目录那一边一次查回来。条数由调用方给的 id 决定
    /// (一张歌单的全部成员,与内存里逐首取出的那一份同样大)。
    fileprivate func storedSongsOutsideTheModel(
        _ ids: [String], lookup: LibraryCatalogSongLookup, observed: Bool
    ) -> [Song?]? {
        if observed { observeCatalogSongs() }
        do {
            let songs = try lookup.songs(ids: ids)
            guard !deviceLocalExcludedSongIdentities.isEmpty || !queuedSongFieldEdits.isEmpty else { return songs }
            return songs.map { withQueuedFieldEdits(admittedOutsideTheModel($0)) }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 这些 id 里可见的歌,按给的顺序(歌单成员)。
    func visibleSongsOutsideTheModel(ids: [String], lookup: LibraryCatalogSongLookup) -> [Song]? {
        guard let stored = storedSongsOutsideTheModel(ids, lookup: lookup, observed: true) else { return nil }
        return stored.compactMap { song in song.flatMap { isVisibleOutsideTheModel($0) ? $0 : nil } }
    }

    /// 目录给的一组行号(目录已经按它的可见口径筛过、排好序),至多 `LibraryScale.maxMaterializedRows` 行:
    /// 逐行换成此刻的样子(待写登记里有更新的就用那一份),去掉已经删掉的、改动后不再属于这一组的、
    /// 停用源里的与本机移除的。组里新增的成员要等目录提交那一批才出现(同目录上的各个列表)。
    func currentSongs(
        atRowids rowids: ContiguousArray<Int32>,
        lookup: LibraryCatalogSongLookup,
        pendingSnapshot: [String: LibrarySongOverlay.Lookup]? = nil,
        stillBelongs: (Song) -> Bool
    ) throws -> (songs: [Song], replacedAny: Bool) {
        let pending = pendingSnapshot ?? lookup.pendingWrites.pendingLookups()
        let page = rowids.prefix(LibraryScale.maxMaterializedRows)
        // 几千行的一组不经行缓存:它会把列表正在用的行都挤出去。
        let rows: [Song]
        if page.count <= lookup.rowCache.capacity / 4 {
            rows = try lookup.rowCache.songs(forRowids: page, in: lookup.catalog).compactMap { $0 }
        } else {
            rows = try lookup.catalog.songs(rowids: page)
        }
        var songs: [Song] = []
        songs.reserveCapacity(rows.count)
        var replacedAny = false
        for row in rows {
            var song = row
            if let entry = pending[row.id] {
                switch entry {
                case .unknown, .renamed:
                    break
                case .deleted:
                    continue
                case .present(let newer):
                    guard stillBelongs(newer) else { continue }
                    song = newer
                    replacedAny = true
                }
            }
            guard isVisibleOutsideTheModel(song), admittedOutsideTheModel(song) != nil else { continue }
            // 等模型的整行替换已经排了字段改动的行:叠上,与按 id 读到的同一行一致。它还算不算这一组照目录
            // 提交的那一份(排队的替换要等模型才重新分组);内容变了,调用方按同一规则再排一次。
            if queuedSongFieldEdits[song.id] != nil, let edited = withQueuedFieldEdits(song) {
                song = edited
                replacedAny = true
            }
            songs.append(song)
        }
        return (songs, replacedAny)
    }

    /// 一张专辑的可见歌曲,按碟号、曲号、标题;同 `songs(forAlbum:)`。nil:目录这条路此刻答不了。
    func songsOutsideTheModel(forAlbum albumID: String, lookup: LibraryCatalogSongLookup) -> [Song]? {
        observeCatalogSongs()
        do {
            return try albumSongsOutsideTheModel(albumID, lookup: lookup)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    private func albumSongsOutsideTheModel(_ albumID: String, lookup: LibraryCatalogSongLookup) throws -> [Song] {
        let pendingSnapshot = lookup.pendingWrites.pendingLookups()
        let rowids = try lookup.catalog.albumSongRowList(albumID: albumID).rowids
        let current = try currentSongs(
            atRowids: rowids,
            lookup: lookup,
            pendingSnapshot: pendingSnapshot
        ) { $0.albumID == albumID }
        // 目录按它提交的那一份排的序;有行换成了更新的内容(曲号、标题可能变了)就按同一规则再排一次。
        return current.replacedAny ? AlbumTrackOrder.sorted(current.songs) : current.songs
    }

    /// 一位艺人署名的可见歌曲,库内顺序;只当过专辑艺人的人取名下各张专辑的歌。同 `songs(forArtist:)`。
    func songsOutsideTheModel(forArtist artistID: String, lookup: LibraryCatalogSongLookup) -> [Song]? {
        observeCatalogSongs()
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let rowids = try lookup.catalog.artistSongRowList(artistID: artistID).rowids
            if !rowids.isEmpty {
                return try currentSongs(
                    atRowids: rowids,
                    lookup: lookup,
                    pendingSnapshot: pendingSnapshot
                ) { self.song($0, includesArtistID: artistID) }.songs
            }
            // 只当过专辑艺人的人(「群星」)取名下各张专辑的歌。名下专辑表属于专辑、艺人那一层:它在内存里时按它
            // 逐张取;不在时(放掉了、从没装过)问目录 —— 同一条署名规则、专辑墙的先后(`albumOnlyArtistAlbumIDs`)。
            let albumIDs = try lookup.catalog.albumOnlyArtistAlbumIDs(id: artistID)
            var songs: [Song] = []
            for albumID in albumIDs where songs.count < LibraryScale.maxMaterializedRows {
                songs.append(contentsOf: try albumSongsOutsideTheModel(albumID, lookup: lookup))
            }
            return Array(songs.prefix(LibraryScale.maxMaterializedRows))
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 一个流派的可见音乐,库内顺序。同 `songs(forGenre:)`,只是至多 `LibraryScale.maxMaterializedRows` 首。
    func songsOutsideTheModel(forGenre genreID: String, lookup: LibraryCatalogSongLookup) -> [Song]? {
        observeCatalogSongs()
        do {
            let pendingSnapshot = lookup.pendingWrites.pendingLookups()
            let rowids = try lookup.catalog.genreSongRowList(genreID: genreID).rowids
            return try currentSongs(
                atRowids: rowids,
                lookup: lookup,
                pendingSnapshot: pendingSnapshot
            ) { _ in true }.songs
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 可见专辑里的这一张,从目录读(专辑是目录跟着歌曲派生的,没有待写登记:答案是目录上一次提交时的样子)。
    /// 外层 nil:目录这条路此刻答不了(`onlyWhileUnloaded` 时还包括模型其实在内存里)。
    fileprivate func visibleAlbumOutsideTheModel(_ id: String, onlyWhileUnloaded: Bool) -> Album?? {
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        _ = onlyWhileUnloaded
        _ = host.revisions.isReadable
        if let cached = catalogCollectionLookups.album(id, revision: catalogCollectionAlbumRevision(host)) { return .some(cached) }
        do {
            let album = try catalog.visibleAlbum(id: id)
            catalogCollectionLookups.remember(album: album, id: id)
            return .some(album)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 可见艺人里的这一位,同上。
    fileprivate func visibleArtistOutsideTheModel(_ id: String, onlyWhileUnloaded: Bool) -> Artist?? {
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        _ = onlyWhileUnloaded
        _ = host.revisions.isReadable
        if let cached = catalogCollectionLookups.artist(id, revision: catalogCollectionArtistRevision(host)) { return .some(cached) }
        do {
            let artist = try catalog.visibleArtist(id: id)
            catalogCollectionLookups.remember(artist: artist, id: id)
            return .some(artist)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    fileprivate func albumNamedOutsideTheModel(
        title: String, artistName: String, onlyWhileUnloaded: Bool = true
    ) -> Album?? {
        _ = onlyWhileUnloaded
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        _ = host.revisions.isReadable
        let key = title + "\u{1F}" + artistName
        if let cached = catalogCollectionLookups.album(named: key, revision: catalogCollectionAlbumRevision(host)) { return .some(cached) }
        do {
            let album = try catalog.visibleAlbumCandidates(titled: title)
                .first { Self.album($0, matchesTitle: title, artistName: artistName) }
            catalogCollectionLookups.remember(album: album, named: key)
            return .some(album)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    fileprivate func visibleAlbumArtistOutsideTheModel(_ id: String, onlyWhileUnloaded: Bool = true) -> Artist?? {
        _ = onlyWhileUnloaded
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        _ = host.revisions.isReadable
        if let cached = catalogCollectionLookups.albumArtist(
            id, albumRevision: catalogCollectionAlbumRevision(host), artistRevision: catalogCollectionArtistRevision(host)
        ) { return .some(cached) }
        do {
            let artist = try catalog.visibleAlbumArtist(id: id)
            catalogCollectionLookups.remember(albumArtist: artist, id: id)
            return .some(artist)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    fileprivate func artistNamedOutsideTheModel(_ name: String, onlyWhileUnloaded: Bool = true) -> Artist?? {
        _ = onlyWhileUnloaded
        guard let host = catalogHost, host.pendingWrites.answersLikeMemory,
              let catalog = host.mirror.caughtUpCatalog else { return nil }
        _ = host.revisions.isReadable
        if let cached = catalogCollectionLookups.artist(named: name, revision: catalogCollectionArtistRevision(host)) { return .some(cached) }
        do {
            let artist = try catalog.visibleArtistCandidates(named: name).first { Self.artist($0, matchesName: name) }
            catalogCollectionLookups.remember(artist: artist, named: name)
            return .some(artist)
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    /// 播放记录里不算音乐的那几类(有声、播客、环境音)以外的,同 `nonMusicSongIDs` 的补集。目录这条路按它看类别:
    /// 不装模型启动时内存里没有有声、环境音的 id 表。
    nonisolated static let recentlyPlayedKinds: Set<LibraryCatalogContentKind> = [.music, .collectionOnly]

    /// 模型不在内存里时的最近播放(`recentlyPlayedSongs(limit:)`):按播放记录的先后分批按 id 从目录取,
    /// 去掉不是音乐的,凑够 `limit` 首为止。nil:模型在内存里,或者目录此刻答不了。
    fileprivate func recentlyPlayedSongsOutsideTheModel(limit: Int) -> [Song]? {
        guard limit > 0, let lookup = lookupOutsideTheModel else { return nil }
        let ids = recentPlaybackSongIDs
        let chunkSize = max(limit * 2, 32)
        var result: [Song] = []
        var start = 0
        do {
            while result.count < limit, start < ids.count {
                let chunk = Array(ids[start..<min(ids.count, start + chunkSize)])
                start += chunk.count
                let music = Set(try lookup.catalog.songs(
                    ids: chunk, scope: LibrarySongScope(kinds: Self.recentlyPlayedKinds)
                ).map(\.id))
                let candidates = chunk.filter { music.contains($0) }
                guard !candidates.isEmpty else { continue }
                guard let songs = visibleSongsOutsideTheModel(ids: candidates, lookup: lookup) else { return nil }
                result.append(contentsOf: songs.prefix(limit - result.count))
            }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
        return result
    }

    /// 书架上这首归哪本书(或哪个本地播客节目),只看内存里的两张表。模型放掉时它们是空的:给 nil、不记数组读,
    /// 调用方接着问目录(`AudioPlayerService.spokenWordBookID(for:)`)。

    func shelfBookIDInMemory(forSongID songID: String) -> String? {
        _ = songID
        return nil
    }
}

extension MusicLibrary: LibraryCatalogOwner {
    fileprivate static func makeCatalogHost(
        mode: LibraryCatalogMirroring,
        directory: URL,
        defaultDirectory: URL,
        ownerReadyAtInit: Bool = true
    ) -> LibraryCatalogHost? {
        _ = defaultDirectory
        let startDelay: Duration
        switch mode {
        case .disabled:
            startDelay = .zero
        case .enabled(let delay):
            startDelay = delay
        case .automatic:
            startDelay = .zero
        }
        return LibraryCatalogHost(
            directory: directory, startDelay: startDelay, ownerReadyAtInit: ownerReadyAtInit, log: { plog($0) }
        )
    }

    func catalogWorkAllowed() -> Bool {
        catalogIncrementalApplyAllowed() && deferredMaintenanceAllowed()
    }

    func catalogIncrementalApplyAllowed() -> Bool {
        #if os(iOS) || os(macOS)
        let now = Date()
        return LibraryPublishTimingPolicy.isSettled(UserScrollActivityMonitor.shared.activity(now: now), now: now)
        #else
        return true
        #endif
    }

    func catalogReadabilityDidChange(_ readable: Bool) {
        _ = readable
    }

    func startCatalogBeforePublish(spokenWordClassification: SpokenWordClassificationInputs) {
        guard let catalogHost, !catalogStarted, isPreparing else { return }
        guard !catalogHost.isUpgradeMigrating, catalogHost.isAuthoritativeReady else { return }
        catalogStarted = true
        catalogHost.mirror.updateInputs(LibraryCatalogMirrorInputs(
            grouping: catalogGroupingInputs(classification: spokenWordClassification),
            disabledSourceIDs: disabledSourceIDs,
            sourceNames: catalogSourceNames
        ))
        catalogHost.mirror.start()
    }

    func startCatalogIfNeeded() {
        guard let catalogHost, !catalogAttached, hasAuthoritativeCatalog,
              !persistenceBlockedByCorruption else { return }
        catalogAttached = true
        syncCatalogInputs()
        if catalogAlbumArtistFoldersReceived { catalogHost.mirror.updateFolderParents(albumArtistFolders) }
        catalogStarted = true
        catalogHost.ownerBecameReady()
        catalogHost.mirror.start()
        LibrarySearchIndex.attachCatalog(catalogHost.reader)
        catalogHost.revisions.addListener { [weak self] change in
            guard let self else { return false }
            self.catalogDidChangeWhileTheModelIsOut(change)
            return true
        }
    }

    func releaseCatalogMemory() {
        catalogHost?.mirror.releaseMemory()
    }

    func releaseDatabaseMemoryAndWait() async {
        await catalogHost?.mirror.releaseMemoryAndWait()
    }

    func catalogInputs() -> LibraryCatalogMirrorInputs {
        LibraryCatalogMirrorInputs(
            grouping: catalogGroupingInputs(classification: visibleContentClassification),
            disabledSourceIDs: disabledSourceIDs,
            sourceNames: catalogSourceNames
        )
    }

    func catalogGroupingInputs(classification: SpokenWordClassificationInputs) -> LibraryGroupingConfiguration {
        LibraryGroupingConfiguration(
            artistNames: artistNameConfiguration,
            unknownArtist: String(localized: "unknown_artist"),
            classification: classification,
            genreSeparators: GenreSplitPreference.current
        )
    }

    func syncCatalogInputs() {
        guard let catalogHost, !isPreparing else { return }
        catalogHost.mirror.updateInputs(catalogInputs())
    }

    func updateCatalogSourceNames(_ names: [String: String]) {
        guard catalogHost != nil, catalogSourceNames != names else { return }
        catalogSourceNames = names
        syncCatalogInputs()
    }

    func updateCatalogFileNameIndexes(_ indexes: [String: SourceSyncIndex?]) {
        catalogHost?.mirror.updateFileNameIndexes(indexes)
    }

    func waitForCatalogMirror() async {
        flushPendingAssetReferencePatches()
        guard let catalogHost else { return }
        if catalogHost.isUpgradeMigrating {
            await catalogHost.mirror.waitUntilIdle()
        }
        startCatalogIfNeeded()
        _ = await songStoreWriteTask?.value
        _ = await catalogHost.waitUntilAuthoritativeWritesCommitted()
        await catalogHost.mirror.waitUntilIdle()
        await refreshClassificationAndCountsFromTheCatalog()
    }

    func catalogReaderCaughtUp(timeout: Duration = .seconds(3)) async -> LibraryCatalogReader? {
        guard let host = catalogHost else { return nil }
        let writes = host.pendingWrites
        if writes.pendingCount > 0 || !writes.answersLikeMemory {
            guard await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: timeout) else { return nil }
        }
        return host.revisions.isReadable ? host.reader : nil
    }

    func stopCatalogMirror() async {
        await catalogHost?.mirror.stop()
    }
}

extension MusicLibrary {
    var isUsable: Bool { isReady }

    func whenUsable() async {
        await whenReady()
    }

    func whenUsable(timeout: Duration) async -> Bool {
        await whenReady(timeout: timeout)
    }

    func onUsable(_ handler: @escaping @MainActor () -> Void) {
        onReady(handler)
    }

    nonisolated static func symbolNames(_ addresses: [UInt]) -> [String] {
        addresses.map { address in
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0,
                  let name = info.dli_sname else { return String(format: "0x%lx", address) }
            return String(String(cString: name).prefix(96))
        }
    }

    /// 进程此刻的 phys_footprint(与诊断模式记的是同一个数),诊断日志用。
    /// 同 `residencyFootprint()`,给要比大小的(后台放掉之后醒着等空页还完的那一段)。读不出时 nil。
    nonisolated static func residencyFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    nonisolated static func residencyFootprint() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "?" }
        return String(format: "%.1fMiB", Double(info.phys_footprint) / 1_048_576)
    }

    /// malloc 各区合计:在用的与从系统拿着的(相差的是空着没还的块)。放掉前后各记一次,看空页是不是留在堆里。
    nonisolated static func mallocZoneUsage() -> String {
        #if canImport(Darwin)
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return String(format: "mallocInUse=%.1fMiB mallocAllocated=%.1fMiB",
                      Double(statistics.size_in_use) / 1_048_576, Double(statistics.size_allocated) / 1_048_576)
        #else
        return "mallocInUse=? mallocAllocated=?"
        #endif
    }

    // MARK: 放掉

    static var unloadedLaunchCatalogWait: Duration = .milliseconds(500)

    func publishStartup(_ prepared: PreparedStartup, fullLoad: @escaping @Sendable () async -> PreparedStartup) async {
        guard prepared.storage.isSmallStateOnly else {
            publish(prepared)
            return
        }
        let initialClassification = prepared.storage.spokenWordClassification ?? SpokenWordStore.shared.classificationSnapshot
        if prepared.storage.isUpgradeMigrationSmallState || catalogHost?.isUpgradeMigrating == true {
            let storage = prepared.storage
            disabledSourceIDs = storage.disabledSourceIDs
            artistNameConfiguration = storage.artistNameConfiguration
            invalidateArtistDisplayNameCache()
            visibleContentClassification = initialClassification
            persistenceBlockedByCorruption = storage.persistenceBlockedByCorruption
            copySmallStateFromStorage(storage)
            if storage.shouldPersistPlaylistDurabilityLedger { _ = persistPlaylistDurabilityLedger() }
            startUpgradeMigrationIfNeeded(sourceIdentityPrefixes: storage.sourceIdentityPrefixes)
            if catalogHost?.isUpgradeMigrating != true { await finishCatalogLaunch(cleaningUpPlaylists: true) }
            return
        }
        var refusal: String?
        if let host = catalogHost, host.isAuthoritativeReady {
            if !catalogStarted {
                catalogStarted = true
                host.mirror.updateInputs(LibraryCatalogMirrorInputs(
                    grouping: catalogGroupingInputs(classification: initialClassification),
                    disabledSourceIDs: prepared.storage.disabledSourceIDs,
                    sourceNames: nil
                ))
                host.mirror.start()
            }
        } else {
            refusal = "no catalog"
        }
        guard isPreparing else { return }
        if refusal != nil {
            publish(await fullLoad())
            return
        }
        let classification = await Self.launchClassificationSets(catalogHost?.mirror.caughtUpCatalog)
        guard isPreparing else { return }
        let storage = prepared.storage
        disabledSourceIDs = storage.disabledSourceIDs
        artistNameConfiguration = storage.artistNameConfiguration
        invalidateArtistDisplayNameCache()
        visibleContentClassification = prepared.storage.spokenWordClassification ?? SpokenWordStore.shared.classificationSnapshot
        persistenceBlockedByCorruption = storage.persistenceBlockedByCorruption
        copySmallStateFromStorage(storage)
        startCatalogIfNeeded()
        catalogHost?.mirror.updateInputs(catalogInputs())
        applyLaunchCountsFromTheCatalog()
        refreshSourceIDsWithPlayableSongs()
        catalogDidChangeWhileTheModelIsOut()
        if let classification {
            if spokenWordSongIDs != classification.spokenWord { spokenWordSongIDs = classification.spokenWord }
            if ambientSongIDs != classification.ambient { ambientSongIDs = classification.ambient }
        }
        if storage.shouldPersistPlaylistDurabilityLedger { _ = persistPlaylistDurabilityLedger() }
        await finishCatalogLaunch(cleaningUpPlaylists: true)
    }

    nonisolated static func launchClassificationSets(
        _ catalog: LibraryCatalog?
    ) async -> (spokenWord: Set<String>, ambient: Set<String>)? {
        guard let catalog else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> (spokenWord: Set<String>, ambient: Set<String>)? in
            do {
                return (
                    try catalog.songIDSet(LibrarySongScope(kinds: [.spokenWord, .podcast])),
                    try catalog.songIDSet(LibrarySongScope(kinds: [.ambient]))
                )
            } catch {
                return nil
            }
        }.value
    }

    func finishCatalogLaunch(cleaningUpPlaylists: Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while isPreparing, catalogHost?.revisions.isReadable != true,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard isPreparing else { return }
        refreshSourceIDsWithPlayableSongs()
        markReadyBeforeDurableWrites()
        reconcileDeviceLocalExclusionsWithoutTheModel()
        schedulePendingIdentityFlush()
        reconcilePreparingConfiguration()
        replayDeferredMutations()
        flushDeferredPersistenceAfterReadiness()
        notifyReadinessObservers()
        if cleaningUpPlaylists {
            _ = await cleanPlaylistAndHistoryEntriesWithoutTheModel()
        }
    }

    private func releasedChapterTitle(_ songID: String) -> String? {
        observeCatalogSongs()
        if let cached = releasedChapterTitles[songID] { return cached }
        guard let catalog = catalogHost?.mirror.readableCatalog else { return nil }
        let placement = try? catalog.bookPlacement(songID: songID)
        let title = placement?.kind == .spokenWord ? placement?.displayTitle : nil
        if releasedChapterTitles.count > 4_096 { releasedChapterTitles.removeAll(keepingCapacity: true) }
        releasedChapterTitles[songID] = .some(title)
        return title
    }

    #if DEBUG
    func waitForCatalogFollowForTesting() async {
        await waitForCatalogMirror()
        while let task = catalogFollowTask { await task.value }
        await refreshClassificationAndCountsFromTheCatalog()
    }

    var automaticArtistArtworkCatalogsForTesting: [String: SourceArtistArtworkCatalog] {
        automaticArtistArtworkCatalogsBySource
    }
    #endif

    fileprivate func visibleMemberIDsOutsideTheModel(_ ids: [String]) -> [String]? {
        guard !ids.isEmpty else { return [] }
        guard let lookup = lookupOutsideTheModel else { return nil }
        let disabled = preparingDisabledSourceIDs ?? disabledSourceIDs
        do {
            let sources = try lookup.sourceIDs(ids: ids)
            let inEnabledSources = zip(ids, sources).compactMap { id, source -> String? in
                guard let source, !disabled.contains(source) else { return nil }
                return id
            }
            guard !deviceLocalExcludedSongIdentities.isEmpty, !inEnabledSources.isEmpty else { return inEnabledSources }
            guard let rows = storedSongsOutsideTheModel(inEnabledSources, lookup: lookup, observed: false) else { return nil }
            return zip(inEnabledSources, rows).compactMap { id, row in row == nil ? nil : id }
        } catch {
            noteCatalogByIDReadFailure(error)
            return nil
        }
    }

    fileprivate func visibleSongWhileUnloaded(_ id: String) -> Song? {
        guard let lookup = lookupOutsideTheModel,
              case .some(let song) = visibleSongOutsideTheModel(id, lookup: lookup, observed: false) else { return nil }
        return song
    }

    func favoriteItemMatches(
        sourceID: String,
        sourceType: MusicSourceType,
        wanting requested: Set<String>
    ) -> [String: String] {
        guard !requested.isEmpty, let catalog = catalogHost?.mirror.readableCatalog else { return [:] }
        var matches: [String: String] = [:]
        try? catalog.forEachSongPathAndCueFlag(.source(sourceID)) { id, filePath, _ in
            guard let itemID = ServerFavoriteWritebackPolicy.songID(
                fromConnectorPath: filePath, sourceType: sourceType
            ), requested.contains(itemID), matches[itemID] == nil else { return true }
            if !deviceLocalExcludedSongIdentities.isEmpty, storedSong(id: id) == nil { return true }
            matches[itemID] = id
            return matches.count < requested.count
        }
        return matches
    }

    func makeEmptyStartupStorageForSmallState() -> StartupStorage {
        var storage = StartupStorage(
            directory: snapshotURL.deletingLastPathComponent(),
            artistNameConfiguration: artistNameConfiguration,
            disabledSourceIDs: disabledSourceIDs,
            playlistSyncWriterID: playlistSyncWriterID
        )
        storage.allPlaylists = allPlaylists
        storage.mirrorPlaylistSuppressions = mirrorPlaylistSuppressions
        storage.artworkOverridesByOwner = artworkOverridesByOwner
        storage.deviceLocalExcludedSongIdentities = deviceLocalExcludedSongIdentities
        storage.deviceLocalExcludedSongsByID = deviceLocalExcludedSongsByID
        storage.deviceLocalRemovalMetadataByID = deviceLocalRemovalMetadataByID
        return storage
    }

    func copySmallStateFromStorage(_ storage: StartupStorage) {
        allPlaylists = storage.allPlaylists
        mirrorPlaylistSuppressions = storage.mirrorPlaylistSuppressions
        artworkOverridesByOwner = storage.artworkOverridesByOwner
        deviceLocalExcludedSongIdentities = storage.deviceLocalExcludedSongIdentities
        deviceLocalExcludedSongsByID = storage.deviceLocalExcludedSongsByID
        deviceLocalRemovalMetadataByID = storage.deviceLocalRemovalMetadataByID
        let base = storage.persistenceBase
        snapshotPersistenceState.base.withLock { $0 = base }
        allSmartPlaylists = storage.allSmartPlaylists
        playlistSongIDs = storage.playlistSongIDs
        playlistSyncBaseSongIDs = storage.playlistSyncBaseSongIDs
        recentPlaybackSongIDs = storage.recentPlaybackSongIDs
        deletedSongIdentities = storage.deletedSongIdentities
        deletedSongIdentityDetails = storage.deletedSongIdentityDetails
        pendingPlaylistIdentities = storage.pendingPlaylistIdentities
        pendingHistoryIdentities = storage.pendingHistoryIdentities
        playlistPendingEntries = storage.playlistPendingEntries
        automaticArtistArtworkCatalogsBySource = storage.automaticArtistArtworkCatalogsBySource
        libraryReviewsBySubject = storage.libraryReviewsBySubject
        generatedChaptersByID = storage.generatedChaptersByID
        generatedChaptersRevision &+= 1
        NotificationCenter.default.post(name: .primuseGeneratedChaptersDidChange, object: nil)
        libraryInsightRecordsByID = storage.libraryInsightRecordsByID
        playlistCollectionRevision &+= 1
        artworkOverrideRevision &+= 1
        libraryReviewRevision &+= 1
        libraryInsightRevision &+= 1
    }

    func takePreparingArtistNameConfiguration() -> ArtistNameConfiguration? {
        defer { preparingArtistNameConfiguration = nil }
        return preparingArtistNameConfiguration
    }

    func takePreparingAlbumArtistFolders() -> AlbumArtistFolderIndex? {
        defer { preparingAlbumArtistFolders = nil }
        return preparingAlbumArtistFolders
    }
}

extension MusicLibrary.Snapshot {
    mutating func removeAllSongsKeepingSmallState() { songs = [] }
}
