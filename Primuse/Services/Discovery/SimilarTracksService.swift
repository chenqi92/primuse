import Foundation
import PrimuseKit

/// 把 Last.fm 的 "相似歌曲" API 接到 Primuse: 拿一首 seed 歌, 调 API,
/// 在本地 library 里匹配到能播的, 返回 [Song]。
///
/// 缓存最近 50 个 seed 的结果, TTL 6 小时 — Last.fm 相似列表更新不频繁,
/// 不用每次都打网络。actor isolated, 不会撞 thread。
actor SimilarTracksService {
    struct SeedKey: Hashable {
        let artistLower: String
        let titleLower: String
    }

    struct CacheEntry {
        let candidates: [LastFmSimilarAPI.SimilarTrack]
        let fetchedAt: Date
    }

    private static let ttl: TimeInterval = 6 * 3600
    private static let cacheLimit = 50
    /// 一次就按接口上限取:歌曲电台要的比相似列表多,两边共用一份缓存。
    private static let fetchLimit = 100
    /// 相似歌曲在曲库里对上的少于这么多首时,电台再取相似艺人,用他们在曲库里的歌补。
    private static let radioArtistFallbackThreshold = 15

    private let api: LastFmSimilarAPI

    init(api: LastFmSimilarAPI = .init()) { self.api = api }

    /// 种子 → `track.getSimilar` 的结果;Last.fm 没收录这首歌时是相似艺人(歌名留空)。
    private var cache: [SeedKey: CacheEntry] = [:]
    private var lruOrder: [SeedKey] = []
    /// 艺人 → `artist.getSimilar` 的结果(歌名留空)。
    private var artistCache: [String: CacheEntry] = [:]
    private var artistLRUOrder: [String] = []

    /// 主入口: 给 seed 歌 (你正在播的, 或最近播的), 返回 library 内能播的
    /// 相似歌候选, 按 Last.fm match score 排序。Last.fm 没收录这首歌时按相似艺人给,
    /// 每位艺人一首。
    /// `includeUnmatched`=true 时会把 library 里没匹配到的也返回 (song 为 nil),
    /// UI 可以选择显示并提示 "未在你的库内"。
    func fetchSimilar(
        to seed: Song,
        limit: Int = 30,
        library: [Song],
        excluding excluded: Set<String> = [],
        includeUnmatched: Bool = false
    ) async throws -> [SimilarTracksCandidate] {
        try await fetchSimilar(
            to: seed, limit: limit, in: .songs(library), excluding: excluded, includeUnmatched: includeUnmatched
        )
    }

    /// 同上,曲库是 `SimilarTrackLibrary`(歌曲模型不在内存里时是曲库目录)。
    func fetchSimilar(
        to seed: Song,
        limit: Int = 30,
        in pool: SimilarTrackLibrary,
        excluding excluded: Set<String> = [],
        includeUnmatched: Bool = false
    ) async throws -> [SimilarTracksCandidate] {
        guard let key = Self.seedKey(for: seed) else { return [] }
        let raws = try await similarTracks(for: key)
        let items = Array(raws.prefix(max(0, limit)))
        let tracks = items.filter { !$0.title.isEmpty }
        let artists = items.filter(\.title.isEmpty).map(\.artist)
        var pass = SimilarTrackLibraryMatcher.Pass(
            tracks: tracks.map { .init(title: $0.title, artist: $0.artist) }, artists: artists
        )
        pass = try await pool.feeding(pass, excluding: excluded.union([seed.id]))
        let matched = pass.result(songsPerArtist: 1)
        let songsByID = try await pool.songs(
            withIDs: Set(matched.trackSongIDs.compactMap { $0 } + matched.artistSongIDs.joined())
        )
        var trackIDs = matched.trackSongIDs.makeIterator()
        var artistIDs = matched.artistSongIDs.makeIterator()
        let result = items.map { item in
            let songID: String? = item.title.isEmpty
                ? artistIDs.next()?.first
                : (trackIDs.next() ?? nil)
            return SimilarTracksCandidate(
                title: item.title,
                artist: item.artist,
                match: item.match,
                lastFmURL: item.lastFmURL,
                librarySong: songID.flatMap { songsByID[$0] }
            )
        }

        if includeUnmatched {
            return result
        } else {
            // 同一首歌可能被两条 Last.fm 结果(不同版本)对上,只留第一条。
            var seen = Set<String>()
            return result.filter { candidate in
                guard let id = candidate.librarySong?.id else { return false }
                return seen.insert(id).inserted
            }
        }
    }

    /// 歌曲电台用:Last.fm 认为相似的歌、相似艺人的歌,对到曲库里能播的。
    /// 相似歌曲对上的不多时才去取相似艺人,少花一次额度。
    /// - Parameter day: 相似艺人的歌按天换着挑。
    func radioCandidates(
        for seed: Song,
        in pool: SimilarTrackLibrary,
        excluding excluded: Set<String>,
        day: Int
    ) async throws -> SimilarRadioCandidates {
        guard let key = Self.seedKey(for: seed) else { return SimilarRadioCandidates() }
        let raws = try await similarTracks(for: key)
        let tracks = raws.filter { !$0.title.isEmpty }
        let poolExclusions = excluded.union([seed.id])
        var trackPass = SimilarTrackLibraryMatcher.Pass(
            tracks: tracks.map { .init(title: $0.title, artist: $0.artist) }, artists: []
        )
        trackPass = try await pool.feeding(trackPass, excluding: poolExclusions)
        let trackMatches = trackPass.result()
        var seen = Set<String>()
        let trackSongIDs = trackMatches.trackSongIDs.compactMap { $0 }.filter { seen.insert($0).inserted }
        guard trackSongIDs.count < Self.radioArtistFallbackThreshold else {
            return SimilarRadioCandidates(trackSongIDs: trackSongIDs)
        }

        // Last.fm 没收录这首歌时,缓存里本来就是相似艺人。
        var artists = raws.filter(\.title.isEmpty)
        if artists.isEmpty {
            do {
                artists = try await similarArtists(of: key.artist)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 相似歌曲已经有了,相似艺人取不到就不补。
                return SimilarRadioCandidates(trackSongIDs: trackSongIDs)
            }
        }
        try Task.checkCancellation()
        let salt = UInt64(truncatingIfNeeded: day)
        var artistPass = SimilarTrackLibraryMatcher.Pass(tracks: [], artists: artists.map(\.artist))
        artistPass = try await pool.feeding(artistPass, excluding: poolExclusions)
        let artistMatches = artistPass.result(songsPerArtist: 3, ordering: { Self.stableHash($0, salt: salt) })
        return SimilarRadioCandidates(
            trackSongIDs: trackSongIDs,
            artistSongIDs: SimilarTrackLibraryMatcher.interleaved(artistMatches.artistSongIDs)
                .filter { seen.insert($0).inserted }
        )
    }

    func invalidate() {
        cache.removeAll()
        lruOrder.removeAll()
        artistCache.removeAll()
        artistLRUOrder.removeAll()
    }

    // MARK: - Private

    private struct NormalizedSeed {
        let key: SeedKey
        let artist: String
        let title: String
    }

    private static func seedKey(for seed: Song) -> NormalizedSeed? {
        let artist = (seed.artistName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = seed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !title.isEmpty else { return nil }
        return NormalizedSeed(
            key: SeedKey(artistLower: artist.lowercased(), titleLower: title.lowercased()),
            artist: artist,
            title: title
        )
    }

    /// `track.getSimilar`,带缓存;没有结果时换成相似艺人(歌名留空)。
    /// Last.fm 没收录的歌 (error 6) 等失败照旧退回按艺人找; 限流、取消和 key 要 Pro 时不退,
    /// 免得冷却中再花一次额度。两步都成功才进缓存,失败或取消的查询不进缓存。
    private func similarTracks(for seed: NormalizedSeed) async throws -> [LastFmSimilarAPI.SimilarTrack] {
        if let cached = cache[seed.key], Date().timeIntervalSince(cached.fetchedAt) < Self.ttl {
            promote(seed.key)
            return cached.candidates
        }
        var fetched: [LastFmSimilarAPI.SimilarTrack]
        do {
            fetched = try await api.similarTracks(artist: seed.artist, track: seed.title, limit: Self.fetchLimit)
        } catch let error where Self.allowsArtistFallback(after: error) {
            fetched = []
        }
        if fetched.isEmpty {
            fetched = try await similarArtists(of: seed.artist)
        }
        try Task.checkCancellation()
        cache[seed.key] = CacheEntry(candidates: fetched, fetchedAt: Date())
        promote(seed.key)
        while lruOrder.count > Self.cacheLimit {
            cache.removeValue(forKey: lruOrder.removeFirst())
        }
        return fetched
    }

    /// `artist.getSimilar`,带缓存;歌名为空,调用方按艺人在曲库里找歌。
    private func similarArtists(of artist: String) async throws -> [LastFmSimilarAPI.SimilarTrack] {
        let key = artist.lowercased()
        if let cached = artistCache[key], Date().timeIntervalSince(cached.fetchedAt) < Self.ttl {
            artistLRUOrder.removeAll { $0 == key }
            artistLRUOrder.append(key)
            return cached.candidates
        }
        let fetched = try await api.similarArtistTracks(artist: artist, limit: 30)
        try Task.checkCancellation()
        artistCache[key] = CacheEntry(candidates: fetched, fetchedAt: Date())
        artistLRUOrder.removeAll { $0 == key }
        artistLRUOrder.append(key)
        while artistLRUOrder.count > Self.cacheLimit {
            artistCache.removeValue(forKey: artistLRUOrder.removeFirst())
        }
        return fetched
    }

    private static func allowsArtistFallback(after error: Error) -> Bool {
        let response: HTTPResponseFailure
        switch error {
        case is CancellationError:
            return false
        case let urlError as URLError:
            return urlError.code != .cancelled
        case let failure as HTTPResponseFailure:
            response = failure
        case let similarError as LastFmSimilarAPI.SimilarError:
            switch similarError {
            case .missingAPIKey, .proRequired: return false
            case .api(_, _, let failure): response = failure
            case .decode: return true
            }
        default:
            return true
        }
        return !(response.isRateLimited || response.retryAfter != nil
            || [429, 503].contains(response.statusCode))
    }

    private func promote(_ key: SeedKey) {
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
    }

    private static func stableHash(_ id: String, salt: UInt64) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037 ^ salt
        for byte in id.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return hash
    }
}

/// Last.fm 的结果对回曲库时扫的那一份曲库:装着歌曲模型时是 `musicSongs`(与原来相同,在这个 actor 里扫);不在
/// 内存里时是曲库目录 —— 在目录的一个版本里按库内顺序流式扫可见音乐(`.visibleMusic`,就是 `musicSongs` 的那一组、
/// 那个先后),主线程与这个 actor 之外,内存里只有对得上的歌;对上的歌再按 id 从目录取。两边对出的歌与先后相同。
enum SimilarTrackLibrary: Sendable {
    case songs([Song])
    case catalog(LibraryCatalog)

    @MainActor
    static func loaded(_ library: MusicLibrary) -> SimilarTrackLibrary? {
        if let catalog = library.authoritativeCatalogLookup?.catalog
            ?? library.lookupOutsideTheModel?.catalog
            ?? library.catalogHost?.mirror.caughtUpCatalog {
            return .catalog(catalog)
        }
        return nil
    }

    /// 此刻对回去的曲库:从曲库目录流式扫可见音乐(`.visibleMusic`)。
    @MainActor
    static func answering(
        _ library: MusicLibrary, fallback: MusicDiscoveryEngine.ReleasedFallback
    ) async -> SimilarTrackLibrary? {
        _ = fallback
        if let catalog = await MusicDiscoveryEngine.settledDiscoveryCatalog(library) {
            return .catalog(catalog)
        }
        return loaded(library)
    }

    /// 能播、不在 `excluded` 里的歌按曲库的先后喂给 `pass`。没有可对的艺人时不扫。
    func feeding(
        _ pass: SimilarTrackLibraryMatcher.Pass, excluding excluded: Set<String>
    ) async throws -> SimilarTrackLibraryMatcher.Pass {
        guard pass.wantsSongs else { return pass }
        switch self {
        case .songs(let songs):
            var pass = pass
            for song in songs where song.isPlayable && !excluded.contains(song.id) {
                pass.add(.init(id: song.id, title: song.title, artist: song.artistName))
            }
            return pass
        case .catalog(let catalog):
            let worker = Task.detached(priority: .userInitiated) { () throws -> SimilarTrackLibraryMatcher.Pass in
                var pass = pass
                var seen = 0
                // 只读 id、标题、艺人与判断能不能播的两列(R2),不解整首歌:50 万首从 7 秒多降到建电台等得起的时长。
                _ = try catalog.readingOneVersion { read in
                    try read.forEachSongTitleAndArtist(.visibleMusic) { id, title, artist, isPlayable in
                        seen += 1
                        if seen.isMultiple(of: 4_096), Task.isCancelled { throw CancellationError() }
                        guard isPlayable, !excluded.contains(id) else { return true }
                        pass.add(.init(id: id, title: title, artist: artist))
                        return true
                    }
                }
                return pass
            }
            return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        }
    }

    /// 对上的歌按 id 取:内存里是第一份同 id 的歌,目录里是可见音乐里的那一首。
    func songs(withIDs ids: Set<String>) async throws -> [String: Song] {
        guard !ids.isEmpty else { return [:] }
        switch self {
        case .songs(let songs):
            var result: [String: Song] = [:]
            for song in songs where ids.contains(song.id) && result[song.id] == nil {
                result[song.id] = song
                if result.count == ids.count { break }
            }
            return result
        case .catalog(let catalog):
            let wanted = Array(ids)
            return try await Task.detached(priority: .userInitiated) {
                var result: [String: Song] = [:]
                for song in try catalog.songs(ids: wanted, scope: .visibleMusic) { result[song.id] = song }
                return result
            }.value
        }
    }
}

/// 歌曲电台从 Last.fm 拿到、并在曲库里对上的歌。
struct SimilarRadioCandidates: Sendable {
    /// Last.fm 相似歌曲,从最像到最不像。
    // crash-pattern: allow song-id-collection-property bounded Last.fm similar track matches (<= ~100 song IDs)
    var trackSongIDs: [String] = []
    /// Last.fm 相似艺人在曲库里的歌,各艺人轮流。
    // crash-pattern: allow song-id-collection-property bounded Last.fm similar artist track matches (<= ~100 song IDs)
    var artistSongIDs: [String] = []

    var isEmpty: Bool { trackSongIDs.isEmpty && artistSongIDs.isEmpty }
}

struct SimilarTracksCandidate: Identifiable, Sendable {
    let title: String
    let artist: String
    /// 0~1 Last.fm match score。
    let match: Double
    let lastFmURL: URL?
    /// 本地 library 命中的歌。nil 表示库里没找到 (只展示不可播)。
    let librarySong: Song?

    var id: String { librarySong?.id ?? "\(artist)|\(title)" }
    var isPlayable: Bool { librarySong != nil }
}

struct SongRadioQueue: Sendable {
    // crash-pattern: allow library-array-property 起始歌曲和最多 48 首电台推荐
    let songs: [Song]
    let context: SongRadioContext
    /// 服务器还没答复、先用别的推荐开始时才有：等它答复后照它的推荐重新排的那一台，没等到是 nil。
    /// 不再有人拿着它，还在等的请求就断开。
    var late: (@MainActor @Sendable () async -> SongRadioQueue?)?
}

/// 一次「从这首歌开始电台」的结果。
enum SongRadioAnswer: Sendable {
    case ready(SongRadioQueue)
    case nothingSimilar
    /// 只剩服务器可等，它一直没有答复。
    case serverDidNotAnswer
    case cancelled
}

@MainActor
enum SongRadioBuilder {
    /// 起始歌曲之外最多几首，也是请服务器给的首数。
    static let limit = 48

    /// 服务器头一次替一首歌找相似歌曲可能要半分钟，它有它的时限（`SlowAnswerPolicy.similarSongs`），这里不掐断：
    /// 自动、服务器优先先等几秒，没答复就用别的推荐开始，答复到了由播放器换进来（`SongRadioQueue.late`）；
    /// 只剩服务器可等时（仅服务器，或者别的一首也没有）等到它有结果，`whileOnlyServerIsLeft` 让界面说明在等什么。
    static func answer(
        from seed: Song, in library: MusicLibrary,
        fallbackHold: MusicDiscoveryEngine.FallbackReason = .userAction,
        manager: SourceManager = AppServices.shared.sourceManager, defaults: UserDefaults = .standard,
        waits: SongRadioWaits = .listener,
        whileOnlyServerIsLeft: @MainActor () -> Void = {}
    ) async -> SongRadioAnswer {
        let assembly = SongRadioAssembly(
            seed: seed, source: .preference(in: defaults),
            usesLastFm: SongRadioSource.lastFmEnabled(in: defaults) && !manager.isGlobalOfflineMode,
            library: library, manager: manager, fallbackHold: fallbackHold,
            request: await manager.requestServerSimilarSongs(for: seed, limit: limit)
        )
        var radio = await assembly.queue(waitingForServer: waits.standIn)
        if !Task.isCancelled, assembly.server == .pending {
            if radio != nil {
                radio?.late = { await assembly.queueOnceServerAnswers() }
            } else {
                whileOnlyServerIsLeft()
                radio = await assembly.queue(waitingForServer: waits.total.map { max(0, $0 - waits.standIn) })
            }
        }
        if Task.isCancelled || (radio == nil && assembly.server == .pending) {
            assembly.stopWaiting(leavesRequestRunning: waits.leavesRequestRunning)
        }
        if Task.isCancelled { return .cancelled }
        if let radio { return .ready(radio) }
        return assembly.server == .answered ? .nothingSimilar : .serverDidNotAnswer
    }

    static func queue(
        from seed: Song, in library: MusicLibrary,
        fallbackHold: MusicDiscoveryEngine.FallbackReason = .userAction,
        manager: SourceManager = AppServices.shared.sourceManager, defaults: UserDefaults = .standard,
        waits: SongRadioWaits = .listener
    ) async -> SongRadioQueue? {
        guard case .ready(let radio) = await answer(
            from: seed, in: library, fallbackHold: fallbackHold, manager: manager, defaults: defaults, waits: waits
        ) else { return nil }
        return radio
    }

    /// Siri 只给几秒。没等到服务器时请求照样走完，再问一次就有；先开始了的，服务器的推荐到了照样换进来。
    static func intentQueue(from seed: Song, in library: MusicLibrary) async -> SongRadioQueue? {
        try? await SourceManager.withTimeout(seconds: 6) {
            await queue(from: seed, in: library, fallbackHold: .siri, waits: .siri)
        }
    }

    /// 服务器优先时，先在可用歌曲里去重、计数。补位只排剩余位置，不能重排服务器的推荐。
    static func build(
        from seed: Song, source: SongRadioSource, limit: Int, usesLastFm: Bool,
        server: @MainActor @Sendable () async -> [Song],
        lastFm: @MainActor @Sendable () async -> SimilarRadioCandidates,
        local: @MainActor @Sendable () async -> [Song],
        lookup: (String) -> Song?,
        eligible: (Song) -> Bool
    ) async -> SongRadioQueue? {
        guard seed.isPlayable, limit > 0, !Task.isCancelled else { return nil }
        let count = min(limit, 48) - (source == .automatic ? 1 : 0)
        guard count > 0 else { return nil }
        var tail: [Song] = []
        var origins: [String: SongRadioOrigin] = [:]
        var seen = Set([seed.id])

        func usable(_ song: Song) -> Bool {
            !song.id.isEmpty && song.isPlayable && !seen.contains(song.id) && eligible(song)
        }
        func append(_ songs: [Song], from origin: SongRadioOrigin) {
            for song in songs where usable(song) {
                seen.insert(song.id)
                tail.append(song)
                origins[song.id] = origin
                if tail.count == count { break }
            }
        }
        func result() -> SongRadioQueue? {
            guard !Task.isCancelled, !tail.isEmpty else { return nil }
            return SongRadioQueue(songs: [seed] + tail, context: .init(source: source, origins: origins, run: UUID()))
        }

        async let serverSongs = server()
        if source != .automatic {
            append(await serverSongs, from: .server)
            if source == .serverOnly || tail.count == count || Task.isCancelled { return result() }
        }

        async let lastFmAnswer = usesLastFm ? lastFm() : SimilarRadioCandidates()
        let localSongs = await local()
        let matches = await lastFmAnswer
        let automaticServer = source == .automatic ? await serverSongs : []
        guard !Task.isCancelled else { return nil }
        if automaticServer.isEmpty && matches.isEmpty {
            append(localSongs, from: .local)
            return result()
        }

        let channels: [(SongRadioOrigin, [Song])] = [
            (.server, automaticServer),
            (.lastFm, matches.trackSongIDs.compactMap(lookup)),
            (.local, localSongs),
            (.lastFm, matches.artistSongIDs.compactMap(lookup))
        ]
        let candidates = channels.map { _, songs in
            songs.filter(usable).map { MusicDiscoveryResult(song: $0, score: 0, reasons: []) }
        }
        var proposed: [String: SongRadioOrigin] = [:]
        let mixed = MusicDiscoveryEngine.mixed(
            seed: seed, sources: candidates, limit: count - tail.count, limits: .radio,
            onCandidate: { id, channel in proposed[id] = channels[channel].0 }
        )
        for item in mixed {
            tail.append(item.song)
            origins[item.song.id] = proposed[item.song.id]
        }
        return result()
    }

    fileprivate static func lastFmFetch(for seed: Song, in library: MusicLibrary) async -> SimilarRadioCandidates {
        guard !LastFmCredentialsStore.effectiveAPIKey().isEmpty else { return .init() }
        let service = AppServices.shared.similarTracks
        let songs = SimilarTrackLibrary.loaded(library)
        let excluded = library.dislikedSongIDs
        let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
        return (try? await SourceManager.withTimeout(seconds: 5) {
            let pool: SimilarTrackLibrary?
            if let songs { pool = songs } else {
                pool = await library.continuationCatalogOutsideTheModel().map(SimilarTrackLibrary.catalog)
            }
            guard let pool else { return SimilarRadioCandidates() }
            return try await service.radioCandidates(for: seed, in: pool, excluding: excluded, day: day)
        }) ?? .init()
    }
}

/// 给一首歌排电台：服务器、Last.fm、曲库三路各问一次，说过的先记着。
/// 服务器的答案晚到时照它再排一次，另外两路不重新问。
@MainActor
private final class SongRadioAssembly {
    enum ServerState { case answered, pending, silent }

    private let seed: Song
    private let source: SongRadioSource
    private let usesLastFm: Bool
    private let library: MusicLibrary
    private let manager: SourceManager
    private let fallbackHold: MusicDiscoveryEngine.FallbackReason
    private let request: ServerSimilarSongsRequest?
    private(set) var server = ServerState.answered
    private var lastFm: SimilarRadioCandidates?
    // crash-pattern: allow library-array-property 本地算出的至多 48 首推荐
    private var local: [Song]?

    init(
        seed: Song, source: SongRadioSource, usesLastFm: Bool, library: MusicLibrary, manager: SourceManager,
        fallbackHold: MusicDiscoveryEngine.FallbackReason, request: ServerSimilarSongsRequest?
    ) {
        self.seed = seed
        self.source = source
        self.usesLastFm = usesLastFm
        self.library = library
        self.manager = manager
        self.fallbackHold = fallbackHold
        self.request = request
    }

    /// `seconds` 内没等到服务器就先不算它；nil 是等到它有结果。
    func queue(waitingForServer seconds: TimeInterval?) async -> SongRadioQueue? {
        await compose { [self] in await serverSongs(within: seconds) }
    }

    func queueOnceServerAnswers() async -> SongRadioQueue? {
        let songs = await serverSongs(within: nil)
        if Task.isCancelled { stopWaiting(leavesRequestRunning: false) }
        guard !songs.isEmpty, !Task.isCancelled else { return nil }
        return await compose { songs }
    }

    func stopWaiting(leavesRequestRunning: Bool) {
        if leavesRequestRunning { request?.leaveRunning() } else { request?.cancel() }
    }

    private func compose(_ server: @escaping @MainActor @Sendable () async -> [Song]) async -> SongRadioQueue? {
        await SongRadioBuilder.build(
            from: seed, source: source, limit: SongRadioBuilder.limit, usesLastFm: usesLastFm,
            server: server,
            lastFm: { [self] in await lastFmSongs() },
            local: { [self] in await localSongs() },
            lookup: { library.song(id: $0) },
            eligible: { song in
                !library.isDisliked(songID: song.id) && (!manager.isSourceManuallyOffline(song.sourceID)
                    || manager.hasUsableCachedAudioForPlayback(song))
            }
        )
    }

    private func serverSongs(within seconds: TimeInterval?) async -> [Song] {
        guard let request else { return [] }
        switch await request.answer(in: library, within: seconds, takesUnindexed: source == .serverOnly) {
        case .songs(let songs):
            server = .answered
            return songs
        case .pending:
            server = .pending
        case .noAnswer:
            server = .silent
        }
        return []
    }

    private func lastFmSongs() async -> SimilarRadioCandidates {
        if let lastFm { return lastFm }
        let found = await SongRadioBuilder.lastFmFetch(for: seed, in: library)
        lastFm = found
        return found
    }

    private func localSongs() async -> [Song] {
        if let local { return local }
        // 本地算法返回的第一首是起始歌曲。自动模式沿用原来的队列总长。
        let answer = await MusicDiscoveryEngine.songRadioAnswer(
            from: seed, in: library, limit: source == .automatic ? SongRadioBuilder.limit : SongRadioBuilder.limit + 1,
            fallback: .hold(fallbackHold)
        )
        let songs = (answer ?? []).dropFirst().map(\.song)
        local = songs
        return songs
    }
}
