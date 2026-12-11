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

/// 「歌曲电台」: 音乐源原生推荐（Subsonic/Navidrome `getSimilarSongs2`、Jellyfin/Emby `InstantMix`）、
/// Last.fm 相似歌曲、本地按标签算的相似歌、Last.fm 相似艺人四路轮流，按专辑和艺人限量 (`SongRadioMixPolicy`)。
/// 任一外部源不可用或超时时自动降级到本地相似度；离线模式下只保留本地可播放曲目。
@MainActor
enum SongRadioBuilder {
    /// 等 Last.fm / 服务端推荐最多这么久; 过了就先用已有结果起播。
    static let lastFmWait: Duration = .seconds(5)
    static let serverWait: Duration = .seconds(4)

    static func queue(
        from seed: Song, in library: MusicLibrary, limit: Int = 48,
        fallbackHold: MusicDiscoveryEngine.FallbackReason = .userAction
    ) async -> [Song] {
        guard seed.isPlayable, limit > 0 else { return [] }
        let sourceManager = AppServices.shared.sourceManager
        let seedOffline = sourceManager.isSourceManuallyOffline(seed.sourceID)
        let globalOffline = sourceManager.isGlobalOfflineMode

        // 并行发起音乐源原生电台接口与 Last.fm 查询，本地相似度同时在主线程算(装着歌曲模型时);
        // 模型不在内存里时在曲库目录建的特征表上、主线程外算,目录答不了才占用模型(`songRadioAnswer`)。
        let serverFetch = seedOffline ? nil : serverSimilarFetch(for: seed, in: library, limit: limit)
        let lastFmFetchTask = globalOffline ? nil : lastFmFetch(for: seed, in: library)
        let local = await MusicDiscoveryEngine.songRadioAnswer(
            from: seed, in: library, limit: limit, fallback: .hold(fallbackHold)
        ) ?? []

        let serverSongs = await serverFetch?.value ?? []
        let fetchedLastFm = await lastFmFetchTask?.value ?? nil
        guard !Task.isCancelled else {
            serverFetch?.cancel()
            lastFmFetchTask?.cancel()
            return []
        }

        func toResults(_ songs: [Song]) -> [MusicDiscoveryResult] {
            songs.filter(\.isPlayable).map { MusicDiscoveryResult(song: $0, score: 0, reasons: []) }
        }
        func results(_ ids: [String]) -> [MusicDiscoveryResult] {
            ids.compactMap { library.song(id: $0) }
                .filter(\.isPlayable)
                .map { MusicDiscoveryResult(song: $0, score: 0, reasons: []) }
        }

        let rawQueue: [Song]
        if serverSongs.isEmpty && (fetchedLastFm == nil || fetchedLastFm?.isEmpty == true) {
            rawQueue = local.map(\.song)
        } else {
            var channels: [[MusicDiscoveryResult]] = []
            if !serverSongs.isEmpty {
                channels.append(toResults(serverSongs))
            }
            if let lastFm = fetchedLastFm, !lastFm.trackSongIDs.isEmpty {
                channels.append(results(lastFm.trackSongIDs))
            }
            channels.append(Array(local.dropFirst()))
            if let lastFm = fetchedLastFm, !lastFm.artistSongIDs.isEmpty {
                channels.append(results(lastFm.artistSongIDs))
            }
            let mixed = MusicDiscoveryEngine.mixed(
                seed: seed,
                sources: channels,
                excluding: library.dislikedSongIDs,
                limit: limit - 1,
                limits: .radio
            )
            rawQueue = [seed] + mixed.map(\.song)
        }

        guard sourceManager.hasActiveManualOfflineMode else { return rawQueue }
        return rawQueue.enumerated().compactMap { index, song in
            if index == 0 { return song }
            guard !sourceManager.isSourceManuallyOffline(song.sourceID)
                    || sourceManager.hasUsableCachedAudioForPlayback(song) else {
                return nil
            }
            return song
        }
    }

    private static func serverSimilarFetch(
        for seed: Song,
        in library: MusicLibrary,
        limit: Int
    ) -> Task<[Song], Never> {
        let wait = serverWait
        let fetchTask = Task { @MainActor in
            await AppServices.shared.sourceManager.fetchServerSimilarSongs(
                for: seed,
                in: library,
                limit: limit
            )
        }
        return Task { @MainActor in
            let result = await withTaskGroup(of: [Song]?.self) { group in
                group.addTask { await fetchTask.value }
                group.addTask {
                    try? await Task.sleep(for: wait)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if result == nil {
                fetchTask.cancel()
            }
            return result ?? []
        }
    }

    private static func lastFmFetch(
        for seed: Song,
        in library: MusicLibrary
    ) -> Task<SimilarRadioCandidates?, Never>? {
        guard !LastFmCredentialsStore.effectiveAPIKey().isEmpty else { return nil }
        let service = AppServices.shared.similarTracks
        // 歌曲模型不在内存里时对回曲库目录(流式扫,不读整库数组);目录也答不了时这一路不给。
        let songs = SimilarTrackLibrary.loaded(library)
        let excluded = library.dislikedSongIDs
        let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
        let wait = lastFmWait
        return Task.detached(priority: .userInitiated) {
            await withTaskGroup(of: SimilarRadioCandidates?.self) { group in
                group.addTask {
                    let pool: SimilarTrackLibrary?
                    if let songs { pool = songs } else {
                        pool = await library.continuationCatalogOutsideTheModel().map(SimilarTrackLibrary.catalog)
                    }
                    guard let pool else { return nil }
                    return try? await service.radioCandidates(for: seed, in: pool, excluding: excluded, day: day)
                }
                group.addTask {
                    try? await Task.sleep(for: wait)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }
    }
}
