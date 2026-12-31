import Foundation
import PrimuseKit

actor ScraperManager {
    private var scraperCache: [String: any MusicScraper] = [:]
    private let scraperFactory: @Sendable (ScraperSourceConfig) -> any MusicScraper
    private let imageDownloader: @Sendable (String, ScraperSourceConfig) async throws -> Data?
    /// 下载失败过的封面地址与到期时刻。同一张图常是整张专辑共用的,一首超时之后,
    /// 同专辑的其他歌和这一首的重试都不必再等它。
    private var failedCoverURLs: [String: ContinuousClock.Instant] = [:]
    private static let failedCoverRetention: Duration = .seconds(30 * 60)

    init(
        scraperFactory: @escaping @Sendable (ScraperSourceConfig) -> any MusicScraper = {
            MusicScraperFactory.create(for: $0)
        },
        imageDownloader: @escaping @Sendable (String, ScraperSourceConfig) async throws -> Data? = {
            if OpenSubsonicScraper.isManagedCoverURL($0) {
                return try await OpenSubsonicScraper.downloadCoverResource(from: $0)
            }
            return try await ConfigurableScraper.downloadResource(from: $0, sourceConfig: $1)
        }
    ) {
        self.scraperFactory = scraperFactory
        self.imageDownloader = imageDownloader
    }

    private struct FailureState {
        var consecutiveFailures: Int
        var circuitOpenUntil: ContinuousClock.Instant?
    }
    private var failureStates: [String: FailureState] = [:]
    private static let circuitFailureThreshold = 3
    private static let circuitCooldown: Duration = .seconds(120)

    struct ScrapeNeeds: Sendable {
        var metadata: Bool = true
        var cover: Bool = true
        var lyrics: Bool = true
        var metadataFields = ScrapeField.tags
    }

    private struct RankedMetadataDetail {
        let detail: ScraperDetail
        let albumTier: Int
        let rank: ScrapeCandidateRank
        let sourceOrder: Int
        let searchOrder: Int
    }

    struct PendingMetadataCandidate {
        let config: ScraperSourceConfig
        let item: ScraperSearchItem
        let requestedAlbum: String?
        var albumTier: Int { ScraperIdentity.albumTier(requestedAlbum, item.album) }
        let rank: ScrapeCandidateRank
        let sourceOrder: Int
        let searchOrder: Int
    }

    /// The request executor owns the deadline shared with manual/background callers.
    func isBackingOff(_ config: ScraperSourceConfig) async -> Bool {
        await getScraper(for: config).isCoolingDown()
    }

    func isCircuitOpen(_ config: ScraperSourceConfig) -> Bool {
        guard let until = failureStates[config.id]?.circuitOpenUntil else { return false }
        if ContinuousClock.now >= until {
            failureStates[config.id] = nil
            return false
        }
        return true
    }

    func registerSuccess(_ config: ScraperSourceConfig) {
        failureStates[config.id] = nil
    }

    private func registerFailure(_ error: Error, config: ScraperSourceConfig) {
        if isCancellation(error) || error is ScrapeSourceTimeout { return }
        if let scraperError = error as? ScraperError {
            switch scraperError {
            case .notFound, .rateLimited, .noEnabledSource, .busy:
                return
            case .networkError, .parseError:
                break
            }
        }
        var state = failureStates[config.id] ?? FailureState(consecutiveFailures: 0, circuitOpenUntil: nil)
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= Self.circuitFailureThreshold {
            state.circuitOpenUntil = ContinuousClock.now + Self.circuitCooldown
            plog("Scrape source unavailable [\(config.type.displayName)], circuit open for \(Self.circuitCooldown)")
        }
        failureStates[config.id] = state
    }

    func isCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return true }
        if case ScraperError.networkError(let message) = error,
           message.localizedCaseInsensitiveContains("cancel") {
            return true
        }
        return false
    }

    func handleFailure(_ error: Error, config: ScraperSourceConfig) {
        registerFailure(error, config: config)
    }

    private func recordUnavailable(_ config: ScraperSourceConfig, part: ScrapeParts,
                                   error: Error? = nil, result: inout ScrapeResult) async {
        if let error {
            if isCancellation(error) { return }
            if case ScraperError.notFound = error { return }
        }
        result.unavailableSourceIDs[part, default: []].insert(config.id)
        result.unavailableParts.formUnion(part)
        var delay = await getScraper(for: config).cooldownRemaining()
        if let until = failureStates[config.id]?.circuitOpenUntil {
            let remaining = ContinuousClock.now.duration(to: until).components
            delay = max(delay, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        }
        if let error, case ScraperError.rateLimited(let seconds) = error { delay = max(delay, Double(seconds ?? 5)) }
        if let failure = error as? HTTPResponseFailure { delay = max(delay, failure.retryAfter ?? 5) }
        result.retryAfter = max(result.retryAfter, delay)
    }

    /// 源是通的(这一首的搜索刚成功),只是其中一个资源没拿到:某张封面、某个候选的详情或歌词。
    /// 这只算这一首这一项没刮到,不标「源不可用」。批量刮削遇到源不可用会把这首整首重做三次,
    /// 再把整批挂起,续跑又从这首开始,一张下不来的图就能让后面的歌全都停住。
    /// 限流、服务端要求冷却、或这个源因连续失败熔断时,才按源不可用处理。
    private func recordResourceFailure(_ error: Error, config: ScraperSourceConfig, part: ScrapeParts,
                                       result: inout ScrapeResult) async {
        handleFailure(error, config: config)
        let sourceLevel: Bool
        if Self.isRateLimit(error) || error is ScrapeSourceTimeout || isCircuitOpen(config) {
            sourceLevel = true
        } else {
            sourceLevel = await isBackingOff(config)
        }
        if sourceLevel {
            await recordUnavailable(config, part: part, error: error, result: &result)
        }
    }

    private static func isRateLimit(_ error: Error) -> Bool {
        if case ScraperError.rateLimited = error { return true }
        if let failure = error as? HTTPResponseFailure { return failure.statusCode == 429 || failure.isRateLimited }
        return false
    }

    private nonisolated static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    private func isLyricsOnlySource(_ config: ScraperSourceConfig) -> Bool {
        if config.type.usesDirectLyricsLookup || getScraper(for: config) is any DirectLyricsLookup { return true }
        if case .custom(let id) = config.type, let custom = ScraperConfigStore.shared.config(for: id) {
            let urls = [custom.search, custom.detail, custom.cover, custom.lyrics]
                .compactMap { $0 }.filter { $0.method.uppercased() != "LOCAL" }.map(\.url)
            return ScraperStageRoutingPolicy.isLyricsOnlyCustomConfig(capabilities: custom.capabilities, endpointURLs: urls)
        }
        return !config.type.supportsMetadata && !config.type.supportsCover
    }

    private nonisolated static func canCustomSourceSatisfyMetadata(_ config: ScraperSourceConfig, fields: Set<ScrapeField>) -> Bool {
        guard case .custom(let id) = config.type, let custom = ScraperConfigStore.shared.config(for: id) else { return true }
        let hasLiveDetail = custom.detail.map { $0.method.uppercased() != "LOCAL" && !ConfigurableScraper.isPlaceholderEndpoint($0.url) } ?? false
        return ScraperStageRoutingPolicy.canProduceAnyMetadataField(
            fields, searchRule: custom.search?.rule, detailRule: custom.detail?.rule, hasLiveDetailEndpoint: hasLiveDetail
        )
    }

    func scrapeMetadata(
        title: String,
        artist: String?,
        album: String?,
        duration: TimeInterval?,
        needs: ScrapeNeeds,
        settings: ScraperSettings,
        requiresWordTiming: Bool = false,
        collectingReview: Bool = false,
        searchLimit: Int = 15,
        lyricsProgress: (@Sendable (String, Int, Int) async -> Void)? = nil,
        requests: ScrapeRequestMemo? = nil, reviewProgress: ScrapeReviewProgress? = nil
    ) async -> ScrapeResult {
        var result = ScrapeResult(errors: [])
        let ownsRequests = requests == nil
        let requests = requests ?? (collectingReview ? ScrapeRequestMemo.interactive() : ScrapeRequestMemo())
        defer { if ownsRequests { requests.cancelAll() } }
        let wantsMetadata = needs.metadata && !needs.metadataFields.isEmpty
        guard wantsMetadata || needs.cover || needs.lyrics else { return result }
        let scrapeStarted = ContinuousClock.now
        var metadataMs = 0, coverMs = 0, lyricsMs = 0
        var reviewDetails: [RankedMetadataDetail] = []
        var reviewItems: [String: [ScraperSearchItem]] = [:]
        let allEnabled = settings.enabledSources
        let enabledSources = needs.lyrics ? allEnabled : allEnabled.filter { !isLyricsOnlySource($0) }
        let enabledSourceIDs = Set(enabledSources.map(\.id))
        let skippedLyricsOnlyCount = allEnabled.count - enabledSources.count

        var (cleanedTitle, effectiveArtist) = Self.searchTitleArtist(title, artist: artist)
        guard !cleanedTitle.isEmpty else {
            plog("🔍 Scrape skipped: empty cleaned title")
            return result
        }
        if collectingReview {
            let lookup = Self.searchTitleArtist(title, artist: artist, preservingVersionMarkers: true)
            result.review.session = ScrapeReviewSession(manager: self, settings: settings,
                                                        title: lookup.title, artist: lookup.artist)
        }
        func stageLookup() -> ScrapeLookup {
            ScrapeLookup(title: title, cleanedTitle: cleanedTitle, artist: effectiveArtist, album: album, duration: duration,
                         searchLimit: searchLimit, collectingReview: collectingReview, detailTitle: result.detail?.title)
        }
        let lyricsSources = settings.orderedSources(for: .lyrics).filter { $0.type.supportsLyrics }
        // 结果页的歌词段先按原来的歌名问起来，和元数据段同时跑；元数据改了歌名就按新的再问一回。
        if collectingReview && needs.lyrics && wantsMetadata { await prefetchLyrics(lyricsSources, from: nil, stageLookup(), requests) }

        if wantsMetadata {
            let stageStart = ContinuousClock.now
            var matches: [RankedMetadataDetail] = []
            var additionalCandidates: [PendingMetadataCandidate] = []
            let metadataSources = enabledSources.enumerated().filter {
                $0.element.type.supportsMetadata
                    && (collectingReview || Self.canCustomSourceSatisfyMetadata($0.element, fields: needs.metadataFields))
            }
            let availableTypes = Set(metadataSources.map { $0.element.type.rawValue })
            let preferredTypes = Set(needs.metadataFields.compactMap { settings.fieldRules[$0].preferredSource })
                .intersection(availableTypes)
            var visitedTypes: Set<String> = []
            var complete = false

            func collect(_ match: RankedMetadataDetail) {
                matches.append(match)
                let merged = Self.aggregate(matches, album: album, rules: settings.fieldRules)
                result.detail = merged
                let strongIdentity = matches.contains {
                    $0.detail.source == merged.source && $0.detail.externalId == merged.externalId
                        && $0.rank.titleMatchLevel == 2
                        && ($0.rank.durationTier == .unavailable || ($0.rank.durationDeltaMs ?? Int.max) < 5_000)
                }
                complete = strongIdentity && preferredTypes.isSubset(of: visitedTypes)
                    && ScraperIdentity.albumTier(album, merged.album) == 0
                    && needs.metadataFields.allSatisfy { merged.hasTag($0) }
            }

            metadataSourceLoop: for (sourceOrder, config) in metadataSources {
                guard !Task.isCancelled else { return result }
                let scope = requests.scope(.metadata, config, title: cleanedTitle, artist: effectiveArtist)
                defer { scope.log() }
                await prefetchMetadata(metadataSources.map { $0.element }, from: config, stageLookup(), requests)
                visitedTypes.insert(config.type.rawValue)
                if await isBackingOff(config) || isCircuitOpen(config) {
                    plog("🔍 Skipping \(config.type.displayName) metadata — temporarily unavailable")
                    await recordUnavailable(config, part: .metadata, result: &result)
                    continue
                }
                do {
                    plog("🔍 Scraping metadata from \(config.type.displayName) for '\(cleanedTitle)'")
                    let searchResult = try await requests.search(getScraper(for: config), scope, query: cleanedTitle,
                                                                 artist: effectiveArtist, album: nil, limit: searchLimit)
                    plog("🔍 \(config.type.displayName) returned \(searchResult.items.count) results")
                    // Reject unsafe automatic identities before truncating the
                    // ranked set. Duration-first presentation must not let a
                    // same-length wrong artist consume the limited detail slots.
                    let safeItems = searchResult.items.filter {
                        Self.isConfidentAutoMatch(
                            $0,
                            title: cleanedTitle,
                            artist: effectiveArtist,
                            durationMs: durationMs(duration),
                            writtenTitle: title
                        )
                    }
                    let rankedItems = Self.topMatches(
                        in: safeItems,
                        title: cleanedTitle,
                        artist: effectiveArtist,
                        durationMs: durationMs(duration),
                        maxCount: Self.autoMetadataCandidatesPerSource, album: album, writtenTitle: title
                    )
                    if collectingReview {
                        // 结果页把这个源搜回来的每一条都列出来，只排序不过门槛：搜索词和资料库里的
                        // 歌名、歌手对不上时用户照样能挑。「推荐」那一项仍只从过了门槛的详情里出。
                        let listed = Self.topMatches(
                            in: searchResult.items, title: cleanedTitle, artist: effectiveArtist,
                            durationMs: durationMs(duration), maxCount: searchLimit, album: album, writtenTitle: title
                        )
                        reviewItems[config.id] = listed
                        plog("🔍 [\(config.type.displayName)] review lists \(listed.count) candidates, \(safeItems.count) pass the automatic identity check")
                    }
                    let confidentCandidates = rankedItems.enumerated().map { searchOrder, item in
                        PendingMetadataCandidate(
                            config: config,
                            item: item,
                            requestedAlbum: album,
                            rank: Self.candidateRank(
                                item,
                                title: cleanedTitle,
                                artist: effectiveArtist,
                                durationMs: durationMs(duration)
                            ),
                            sourceOrder: sourceOrder,
                            searchOrder: searchOrder
                        )
                    }
                    guard let primaryCandidate = confidentCandidates.first else {
                        registerSuccess(config)
                        continue
                    }
                    additionalCandidates.append(contentsOf: confidentCandidates.dropFirst())

                    do {
                        if let rankedDetail = try await fetchMetadataDetail(
                            primaryCandidate,
                            title: cleanedTitle,
                            artist: effectiveArtist,
                            durationMs: durationMs(duration),
                            writtenTitle: title, requests: requests, scope: scope
                        ) {
                            collect(rankedDetail)
                            if complete && !collectingReview {
                                break metadataSourceLoop
                            }
                        }
                    } catch {
                        if isCancellation(error) { return result }
                        plog("🔍 \(config.type.displayName) detail FAILED: \(error.localizedDescription)")
                        await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                        await recordResourceFailure(error, config: config, part: .metadata, result: &result)
                        result.errors.append("[\(config.type.displayName)] metadata detail: \(error.localizedDescription)")
                    }
                } catch {
                    if isCancellation(error) { return result }
                    plog("🔍 \(config.type.displayName) FAILED: \(error.localizedDescription)")
                    await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                    handleFailure(error, config: config)
                    await recordUnavailable(config, part: .metadata, error: error, result: &result)
                    result.errors.append("[\(config.type.displayName)] metadata: \(error.localizedDescription)")
                }
            }

            // Search rows from configurable providers often expose only identity
            // fields; their second or third detail can be much richer than the
            // server's first row. Try a small globally ranked fallback set only
            // when every provider's primary detail is still insufficient.
            if !complete || collectingReview {
                let fallbackCandidates = Array(additionalCandidates.sorted(by: Self.isPreferred).prefix(Self.autoMetadataExtraDetailFetchLimit))
                for (index, candidate) in fallbackCandidates.enumerated() {
                    let scope = requests.scope(.extraDetails, candidate.config, title: cleanedTitle, artist: effectiveArtist)
                    defer { scope.log() }
                    await prefetchExtraDetails(fallbackCandidates, from: index, stageLookup(), requests)
                    if await isBackingOff(candidate.config) || isCircuitOpen(candidate.config) { continue }
                    do {
                        if let rankedDetail = try await fetchMetadataDetail(
                            candidate,
                            title: cleanedTitle,
                            artist: effectiveArtist,
                            durationMs: durationMs(duration),
                            writtenTitle: title, requests: requests, scope: scope
                        ) {
                            collect(rankedDetail)
                            if complete && !collectingReview { break }
                        }
                    } catch {
                        if isCancellation(error) { return result }
                        plog("🔍 \(candidate.config.type.displayName) fallback detail FAILED: \(error.localizedDescription)")
                        await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                        await recordResourceFailure(error, config: candidate.config, part: .metadata, result: &result)
                        result.errors.append("[\(candidate.config.type.displayName)] metadata detail: \(error.localizedDescription)")
                    }
                }
            }
            if collectingReview {
                reviewDetails = matches.sorted { Self.isPreferred($0, over: $1) }
                for field in needs.metadataFields {
                    for config in settings.orderedSources(for: field) {
                        for match in reviewDetails where match.detail.source == config.type {
                            let candidate = ScrapeReviewCandidate(config: config, item: Self.searchItem(from: match.detail), hasDetail: true)
                            result.review.addText(field.text(in: match.detail.reviewTags), field: field, source: config.displayName,
                                                  context: ScrapeReviewContext(match.detail), candidate: candidate)
                        }
                        for item in reviewItems[config.id] ?? [] {
                            let tags = Self.mergedDetail(nil, searchItem: item).reviewTags
                            let fetched = reviewDetails.contains {
                                $0.detail.source == config.type && $0.detail.externalId == item.externalId
                            }
                            let candidate = ScrapeReviewCandidate(config: config, item: item, hasDetail: fetched)
                            result.review.addText(field.text(in: tags), field: field, source: config.displayName,
                                                  context: ScrapeReviewContext(item), candidate: candidate)
                        }
                    }
                    if let best = result.detail { result.review.recommended[field] = field.text(in: best.reviewTags) }
                }
                await reviewProgress?(result.review)
            }
            if let detail = result.detail, detail.source.isBuiltIn {
                cleanedTitle = Self.cleanTitle(detail.title)
                effectiveArtist = detail.artist ?? effectiveArtist
            }
            metadataMs = Self.elapsedMs(since: stageStart)
        }

        // Scrape cover from first successful source
        if needs.cover {
            let stageStart = ContinuousClock.now
            let coverAlbum = result.detail?.album ?? album
            let coverSources = settings.orderedSources(for: .cover).filter { enabledSourceIDs.contains($0.id) && $0.type.supportsCover }
            for config in coverSources {
                let scope = requests.scope(.cover, config, title: cleanedTitle, artist: effectiveArtist)
                defer { scope.log() }
                if collectingReview {
                    await prefetchReviewCovers(coverSources, from: config, details: reviewDetails.map(\.detail), listed: reviewItems,
                                               album: coverAlbum, stageLookup(), requests)
                }
                if await isBackingOff(config) || isCircuitOpen(config) {
                    await recordUnavailable(config, part: .cover, result: &result)
                    continue
                }
                do {
                    let scraper = getScraper(for: config)

                    if collectingReview {
                        let details = reviewDetails.filter { $0.detail.source == config.type }.map { Self.searchItem(from: $0.detail) }
                        let items: [ScraperSearchItem]
                        if let searched = reviewItems[config.id] {
                            items = details + searched
                        } else {
                            items = try await requests.search(scraper, scope, query: cleanedTitle, artist: effectiveArtist,
                                                              album: nil, limit: searchLimit).items
                            registerSuccess(config)
                        }
                        try await collectReviewCovers(from: items, detailedIDs: Set(details.map(\.externalId)), lookup: stageLookup(),
                                                      album: coverAlbum, scope: scope, requests: requests, result: &result)
                        await reviewProgress?(result.review)
                        continue
                    }
                    if let detail = result.detail, detail.source == config.type, let url = detail.coverUrl,
                       let data = try await downloadCoverResource(url: url, config: config, result: &result) {
                        registerSuccess(config)
                        result.coverData = data
                        break
                    }
                    let items = try await requests.search(scraper, scope, query: cleanedTitle, artist: effectiveArtist,
                                                          album: nil, limit: searchLimit).items
                    registerSuccess(config)
                    guard let best = Self.bestMatch(in: items.filter { ScraperIdentity.albumTier(coverAlbum, $0.album) != 2 },
                        title: cleanedTitle, artist: effectiveArtist, durationMs: durationMs(duration), writtenTitle: title, album: coverAlbum) else { continue }
                    let covers = try await requests.coverArt(scraper, scope, id: best.externalId)
                    registerSuccess(config)
                    if let url = covers.first?.coverUrl ?? best.coverUrl,
                       let data = try await downloadCoverResource(url: url, config: config, result: &result) {
                        result.coverData = data
                        break
                    }
                } catch {
                    if isCancellation(error) { return result }
                    await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                    handleFailure(error, config: config)
                    await recordUnavailable(config, part: .cover, error: error, result: &result)
                    result.errors.append("[\(config.type.displayName)] cover: \(error.localizedDescription)")
                }
            }
            coverMs = Self.elapsedMs(since: stageStart)
        }

        if needs.lyrics {
            let stageStart = ContinuousClock.now
            plog("🎤 Lyrics tier: needs.lyrics=true, enabled sources w/ supportsLyrics: \(enabledSources.filter { $0.type.supportsLyrics }.map { $0.type.displayName })")
            var pick = OnlineLyricsTimingPick<[LyricLine]>()
            var preferredLyricsFound = false
            for (index, config) in lyricsSources.enumerated() {
                guard !Task.isCancelled else { return result }
                let stillChoosing = !preferredLyricsFound && (requiresWordTiming ? pick.level != .word : pick.wantsNextSource)
                guard stillChoosing || collectingReview else { break }
                let scope = requests.scope(.lyrics, config, title: cleanedTitle, artist: effectiveArtist,
                                           variant: stageLookup().lyricsVariant)
                defer { scope.log() }
                await prefetchLyrics(lyricsSources, from: config, stageLookup(), requests)
                if await isBackingOff(config) || isCircuitOpen(config) {
                    plog("🎤 Skipping \(config.type.displayName) lyrics — temporarily unavailable")
                    await recordUnavailable(config, part: .lyrics, result: &result)
                    continue
                }
                await lyricsProgress?(config.displayName, index, lyricsSources.count)
                var sourceLyrics: [LyricLine]?
                do {
                    let scraper = getScraper(for: config)

                    if config.type.usesDirectLyricsLookup {
                        // LRCLIB、歌词 API 服务、AMLL 不走搜索候选，按歌名和歌手直接取：
                        // LRCLIB 没有歌手时内部改走按标题搜索；歌词 API 按地址顺序找到即停；
                        // AMLL 自己搜、自己核对歌手与时长。
                        guard let directScraper = scraper as? any DirectLyricsLookup else {
                            throw ScraperError.parseError("\(config.type.displayName) scraper cache type mismatch")
                        }
                        let lyricsIdentity = stageLookup().directLyricsIdentity(for: config.type)
                        let fetchedLyrics = try await requests.directLyrics(
                            directScraper, scope, title: lyricsIdentity.title, artist: lyricsIdentity.artist,
                            album: album, duration: duration
                        )
                        registerSuccess(config)
                        if let lyricsResult = fetchedLyrics, lyricsResult.hasLyrics {
                            sourceLyrics = parseLyrics(lyricsResult)
                            if collectingReview, let sourceLyrics {
                                addReviewLyrics(sourceLyrics, from: lyricsResult, sourceName: config.displayName, to: &result.review)
                            }
                        }
                    } else {
                        // Standard search → getLyrics flow
                        // 选 top-3 候选依次 try, 优先返字级歌词的; 都没字级才
                        // 用第一个行级 fallback。这样同源内 score 相同的几个
                        // 候选(常见: title+duration 都接近)能挑到带逐字的版本。
                        let searchResult = try await requests.search(scraper, scope, query: cleanedTitle,
                                                                     artist: effectiveArtist, album: nil, limit: searchLimit)
                        registerSuccess(config)
                        // 结果页同样只排序不过门槛（过了门槛的排在前面），但自动挑中的那份只认过了门槛的。
                        let (candidates, confidentIDs) = Self.lyricsCandidates(in: searchResult.items, stageLookup())
                        plog("🎤 [\(config.type.displayName)] lyrics search: \(searchResult.items.count) items, \(confidentIDs.count) title-compatible → top \(candidates.count) candidates: \(candidates.map { "\($0.title)/\($0.artist ?? "?")" })")
                        var lineLevelFallback: [LyricLine]?
                        var triedCount = 0
                        var hasLyricsCount = 0
                        for candidate in candidates {
                            triedCount += 1
                            do {
                                let fetchedLyrics = try await requests.lyrics(scraper, scope, id: candidate.externalId)
                                registerSuccess(config)
                                guard let lyricsResult = fetchedLyrics,
                                      lyricsResult.hasLyrics else { continue }
                                hasLyricsCount += 1
                                guard let parsed = parseLyrics(lyricsResult), !parsed.isEmpty else { continue }
                                if collectingReview {
                                    addReviewLyrics(parsed, from: lyricsResult, sourceName: config.displayName,
                                                    context: ScrapeReviewContext(candidate), to: &result.review)
                                }
                                guard confidentIDs.contains(candidate.externalId) else { continue }
                                if parsed.contains(where: { $0.isWordLevel }) {
                                    plog("🎤 [\(config.type.displayName)] picked WORD-level lyrics from '\(candidate.title)' (\(parsed.count) lines)")
                                    if sourceLyrics == nil { sourceLyrics = parsed }
                                    if !collectingReview { break }
                                } else if lineLevelFallback == nil {
                                    lineLevelFallback = parsed
                                }
                            } catch {
                                if isCancellation(error) { return result }
                                plog("🎤 [\(config.type.displayName)] getLyrics failed for '\(candidate.title)': \(error.localizedDescription)")
                                await recordResourceFailure(error, config: config, part: .lyrics, result: &result)
                                if await isBackingOff(config) || isCircuitOpen(config) { break }
                            }
                        }
                        if sourceLyrics == nil, let fb = lineLevelFallback {
                            plog("🎤 [\(config.type.displayName)] picked LINE-level fallback (\(fb.count) lines)")
                            sourceLyrics = fb
                        }
                        if sourceLyrics == nil {
                            plog("🎤 [\(config.type.displayName)] NO lyrics found: tried=\(triedCount) hasLyrics=\(hasLyricsCount) — moving to next source")
                        }
                    }
                } catch {
                    if isCancellation(error) { return result }
                    plog("🎤 [\(config.type.displayName)] lyrics tier ERROR: \(error.localizedDescription)")
                    await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                    handleFailure(error, config: config)
                    await recordUnavailable(config, part: .lyrics, error: error, result: &result)
                    result.errors.append("[\(config.type.displayName)] lyrics: \(error.localizedDescription)")
                }
                // `result.lyrics` 跟着选中的那份走，后面的源被取消时提前返回也带着它。
                if stillChoosing, pick.record(sourceLyrics) {
                    result.lyrics = requiresWordTiming && pick.level != .word ? nil : pick.lyrics
                    if !requiresWordTiming, sourceLyrics?.isEmpty == false,
                       settings.fieldRules[.lyrics].preferredSource == config.type.rawValue {
                        preferredLyricsFound = true
                        if !collectingReview { break }
                    }
                    let level = pick.level.map { "\($0)" } ?? "-"
                    plog("Lyrics [\(config.type.displayName)] picked \(level)-timed lyrics for '\(cleanedTitle)'\(pick.extraSourcesAsked > 0 ? " over the earlier source" : "")")
                }
                if pick.lyrics != nil, pick.wantsNextSource {
                    plog("🎤 Lyrics are not word-timed yet — the next lyrics source may be asked (\(pick.extraSourcesAsked)/\(OnlineLyricsTimingPick<[LyricLine]>.extraSourceLimit) extra)")
                }
                if collectingReview, let lines = result.lyrics { result.review.recommended[.lyrics] = LyricsDocumentFingerprint(lines: lines).rawValue }
                await reviewProgress?(result.review)
            }
            if result.lyrics == nil, let level = pick.level {
                plog("Lyrics for '\(cleanedTitle)': only \(level)-timed lyrics found, not used because word timing is required")
            } else if result.lyrics == nil {
                plog("Lyrics for '\(cleanedTitle)': no source returned lyrics")
            }
            lyricsMs = Self.elapsedMs(since: stageStart)
        } else {
            plog("🎤 Lyrics tier: needs.lyrics=false, skipped (skippedLyricsOnly=\(skippedLyricsOnlyCount))")
        }

        for (part, unavailableIDs) in result.unavailableSourceIDs {
            let answered = enabledSources.contains { source in
                guard !unavailableIDs.contains(source.id) else { return false }
                switch part {
                case .metadata: return source.type.supportsMetadata
                case .cover: return source.type.supportsCover
                case .lyrics: return source.type.supportsLyrics
                default: return false
                }
            }
            if answered { result.unavailableParts.remove(part) }
        }
        if let detail = result.detail, needs.metadataFields.contains(where: detail.hasTag) {
            result.unavailableParts.remove(.metadata)
        }
        if result.coverData != nil { result.unavailableParts.remove(.cover) }
        if result.lyrics != nil { result.unavailableParts.remove(.lyrics) }
        let timing = ScraperStageRoutingPolicy.stageTimingSummary(
            metadataMs: metadataMs, coverMs: coverMs, lyricsMs: lyricsMs,
            totalMs: Self.elapsedMs(since: scrapeStarted), skippedLyricsOnlyCount: skippedLyricsOnlyCount
        )
        plog("⏱️ Scrape finished for '\(cleanedTitle)' \(timing) sourcesAtOnce=\(requests.width)")
        return result
    }

    /// `partial` 收到边搜边出的结果（每份都是到那时为止的全部，最后返回的才是搜完的整份）。
    func review(for song: Song, query: String, settings: ScraperSettings, parts: ScrapeParts, searchLimit: Int = 20,
                partial: ScrapeReviewProgress? = nil) async -> ScrapeReviewCatalog {
        let seed = Self.searchTitleArtist(song.title, artist: song.artistName, preservingVersionMarkers: true)
        let identity = Self.lyricsLookupIdentity(query: query, title: seed.title, artist: seed.artist)
        let sameRecording = ScraperIdentity.titleMatches(seed.title, identity.title)
            && (identity.artist == nil || seed.artist == nil || ScraperIdentity.artistMatches(seed.artist, identity.artist))
        let fields = settings.reviewFields(for: song, parts: parts).fields
        let tags = fields.intersection(ScrapeField.tags)
        let songDuration: TimeInterval? = song.duration > 0 ? song.duration : nil
        // LRCLIB、AMLL、歌词 API 每个来源列多条歌词候选，和下面的搜索同时跑，同样的请求两边共用。
        // 歌词要对得上的是这首歌的音频，时长总按它算；专辑只在搜的还是这首歌时才带。
        let requests = ScrapeRequestMemo.interactive()
        defer { requests.cancelAll() }
        async let manualLyrics: [ManualLyricsCandidate] = fields.contains(.lyrics)
            ? await manualLyricsCandidates(title: identity.title, artist: identity.artist, album: sameRecording ? song.albumTitle : nil,
                                           duration: songDuration, settings: settings, requests: requests)
            : []
        var result = await scrapeMetadata(title: identity.title, artist: identity.artist, album: sameRecording ? song.albumTitle : nil,
            duration: sameRecording ? songDuration : nil,
            needs: .init(metadata: !tags.isEmpty, cover: fields.contains(.cover), lyrics: fields.contains(.lyrics), metadataFields: tags),
            settings: settings, collectingReview: true, searchLimit: min(100, max(1, searchLimit)), requests: requests,
            reviewProgress: partial)
        let lyricsCandidates = await manualLyrics
        let lyricsBefore = result.review.options[.lyrics]?.count ?? 0
        for candidate in lyricsCandidates where !Task.isCancelled {
            result.review.addLyrics(candidate.lyrics, source: candidate.config.displayName, context: ScrapeReviewContext(candidate.item))
        }
        let lyricsAdded = (result.review.options[.lyrics]?.count ?? 0) - lyricsBefore
        plog("🔍 Review search: identity artist=\(identity.artist == nil ? "none" : "set") sameRecording=\(sameRecording) fields=\(fields.count) manualLyrics=\(lyricsCandidates.count) added=\(lyricsAdded)")
        return result.review
    }

    /// 结果页里选中了一条只拿到搜索行字段的候选：补拉这一条的详情，把详情里的字段和封面作为
    /// 这条候选的选项返回，由界面并进已有的结果里。不过身份门槛，用户已经点名要这一条。
    func reviewDetail(for candidate: ScrapeReviewCandidate, fields: Set<ScrapeField>) async -> ScrapeReviewCatalog {
        var catalog = ScrapeReviewCatalog()
        let config = candidate.config
        guard !candidate.hasDetail else { return catalog }
        if await isBackingOff(config) || isCircuitOpen(config) {
            plog("🔍 [\(config.type.displayName)] review detail skipped — source cooling down")
            return catalog
        }
        let scraper = getScraper(for: config)
        let detail: ScraperDetail
        do {
            let fetched = try await scraper.getDetail(externalId: candidate.item.externalId)
            registerSuccess(config)
            detail = Self.mergedDetail(fetched, searchItem: candidate.item)
        } catch {
            if !isCancellation(error) {
                plog("🔍 [\(config.type.displayName)] review detail FAILED: \(error.localizedDescription)")
                await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                handleFailure(error, config: config)
            }
            return catalog
        }
        let context = ScrapeReviewContext(detail)
        var origin = candidate
        origin.hasDetail = true
        let tags = detail.reviewTags
        for field in ScrapeField.reviewOrder where fields.contains(field) && ScrapeField.tags.contains(field) {
            catalog.addText(field.text(in: tags), field: field, source: config.displayName, context: context, candidate: origin)
        }
        var coverURLs: [String] = []
        if fields.contains(.cover), config.type.supportsCover, !Task.isCancelled {
            do {
                coverURLs = try await scraper.getCoverArt(externalId: candidate.item.externalId).map(\.coverUrl)
                registerSuccess(config)
            } catch {
                if !isCancellation(error) {
                    plog("🔍 [\(config.type.displayName)] review detail artwork FAILED: \(error.localizedDescription)")
                    handleFailure(error, config: config)
                }
            }
            if let url = detail.coverUrl { coverURLs.append(url) }
            for url in coverURLs where !url.isEmpty {
                catalog.addCover(url, config: config, context: context, candidate: origin)
            }
        }
        let added = catalog.options.values.reduce(0) { $0 + $1.count }
        plog("🔍 [\(config.type.displayName)] review detail fetched on demand: \(added) options, covers=\(coverURLs.count)")
        return catalog
    }

    /// 结果页里把标题或歌手改选成别的候选的值：按所选的歌名、歌手补找一次歌词（各歌词源自动找到的那份，
    /// 加上 LRCLIB、AMLL、歌词 API 的多条候选），由界面并进歌词选项，不清掉已有的。
    func reviewLyrics(title: String, artist: String?, album: String?, duration: TimeInterval?,
                      settings: ScraperSettings) async -> ScrapeReviewCatalog {
        let identity = Self.searchTitleArtist(title, artist: artist, preservingVersionMarkers: true)
        guard !identity.title.isEmpty else { return ScrapeReviewCatalog() }
        let requests = ScrapeRequestMemo.interactive()
        defer { requests.cancelAll() }
        async let manual: [ManualLyricsCandidate] = await manualLyricsCandidates(
            title: identity.title, artist: identity.artist, album: album, duration: duration, settings: settings, requests: requests
        )
        let result = await scrapeMetadata(title: identity.title, artist: identity.artist, album: album, duration: duration,
                                          needs: .init(metadata: false, cover: false, lyrics: true),
                                          settings: settings, collectingReview: true, requests: requests)
        var catalog = ScrapeReviewCatalog()
        catalog.options[.lyrics] = result.review.options[.lyrics]
        let candidates = await manual
        for candidate in candidates where !Task.isCancelled {
            catalog.addLyrics(candidate.lyrics, source: candidate.config.displayName, context: ScrapeReviewContext(candidate.item))
        }
        plog("🎤 Review lyrics for the chosen identity: artist=\(identity.artist == nil ? "none" : "set") options=\(catalog.options[.lyrics]?.count ?? 0) manual=\(candidates.count)")
        return catalog
    }

    /// 结果页比较「按什么找的歌词」用：同一个歌名、歌手（大小写、全半角不算，版本说明算）只找一次。
    static func reviewLookupKey(title: String, artist: String?) -> String {
        ScraperIdentity.normalized(cleanTitle(title, preservingVersionMarkers: true)) + "|" + ScraperIdentity.normalized(artist)
    }

    /// Fetch enough search rows to let local identity and completeness ranking
    /// recover richer matches that providers place below promoted first rows.
    private static let autoMetadataCandidatesPerSource = 3
    private static let autoMetadataExtraDetailFetchLimit = 4

    private nonisolated func durationMs(_ d: TimeInterval?) -> Int? {
        guard let d, d > 0 else { return nil }
        return Int(d * 1000)
    }

    /// 多维度评分挑最佳候选（时长接近度 + 标题匹配 + 歌手命中），候选须通过置信门槛。
    static func bestMatch(
        in items: [ScraperSearchItem], title: String, artist: String?,
        durationMs targetMs: Int?, writtenTitle: String? = nil, album: String? = nil
    ) -> ScraperSearchItem? {
        let safeItems = items.filter {
            isConfidentAutoMatch($0, title: title, artist: artist, durationMs: targetMs, writtenTitle: writtenTitle)
        }
        return topMatches(
            in: safeItems, title: title, artist: artist, durationMs: targetMs,
            maxCount: 1, album: album, writtenTitle: writtenTitle
        ).first
    }

    /// `writtenTitle` 是去括号前的原歌名：只剩歌名可比时，括号里的版本说明也要对上。
    static func isConfidentAutoMatch(
        _ item: ScraperSearchItem, title: String, artist: String?,
        durationMs targetMs: Int?, writtenTitle: String? = nil
    ) -> Bool {
        let identityTitle = ScraperIdentity.filenameTitle(title, matching: item.artist, aliases: item.artistAliases) ?? title
        let written = ScraperIdentity.filenameTitle(writtenTitle ?? title, matching: item.artist, aliases: item.artistAliases)
            ?? writtenTitle ?? title
        guard ExternalTrackMatchPolicy.splitTitle(written).markers == ExternalTrackMatchPolicy.splitTitle(item.title).markers else {
            return false
        }
        let requestedTitle = normalizeComparableText(identityTitle)
        let candidateTitle = normalizeComparableText(item.title)
        guard !requestedTitle.isEmpty, candidateTitle == requestedTitle else { return false }

        let requestedArtist = ScraperIdentity.normalized(artist)
        let candidateArtist = ScraperIdentity.normalized(item.artist)
        let artistMatches = ScraperIdentity.artistMatches(artist, item.artist, aliases: item.artistAliases)
        let durationMatches = if let targetMs, targetMs > 0, let candidateMs = item.durationMs {
            abs(candidateMs - targetMs) < 2_000
        } else { false }
        let durationClearlyConflicts = if let targetMs, targetMs > 0, let candidateMs = item.durationMs, candidateMs > 0 {
            abs(candidateMs - targetMs) > max(10_000, min(30_000, targetMs / 10))
        } else { false }

        if !requestedArtist.isEmpty {
            return !candidateArtist.isEmpty ? (artistMatches && !durationClearlyConflicts) : durationMatches
        }
        if let targetMs, targetMs > 0 {
            return candidateTitle == requestedTitle && durationMatches
        }
        guard candidateTitle == requestedTitle else { return false }
        guard let writtenTitle else { return true }
        return writtenComparableText(item.title) == writtenComparableText(writtenTitle)
    }

    /// Rank candidates with the same policy used by manual scraping. Provider
    /// order is only the final deterministic tie-breaker.
    static func topMatches(
        in items: [ScraperSearchItem],
        title: String,
        artist: String?,
        durationMs targetMs: Int?,
        maxCount: Int,
        album: String? = nil,
        writtenTitle: String? = nil
    ) -> [ScraperSearchItem] {
        guard !items.isEmpty, maxCount > 0 else { return [] }
        let ranked = items.enumerated().map { index, item in
            (
                item: item,
                rank: candidateRank(item, title: title, artist: artist, durationMs: targetMs),
                identity: ScraperIdentity.matchTier(item, title: writtenTitle ?? title, artist: artist),
                album: ScraperIdentity.albumTier(album, item.album),
                index: index
            )
        }
        return ranked.sorted { lhs, rhs in
            if lhs.identity != rhs.identity { return lhs.identity < rhs.identity }
            if lhs.album != rhs.album { return lhs.album < rhs.album }
            if ScrapeCandidateRankingPolicy.isPreferred(lhs.rank, over: rhs.rank) {
                return true
            }
            if ScrapeCandidateRankingPolicy.isPreferred(rhs.rank, over: lhs.rank) {
                return false
            }
            return lhs.index < rhs.index
        }.prefix(maxCount).map(\.item)
    }

    private static func candidateRank(
        _ item: ScraperSearchItem,
        title: String,
        artist: String?,
        durationMs: Int?
    ) -> ScrapeCandidateRank {
        let title = ScraperIdentity.filenameTitle(title, matching: item.artist, aliases: item.artistAliases) ?? title
        return ScrapeCandidateRankingPolicy.rank(
            requestedTitle: normalizeComparableText(title),
            requestedArtist: normalizeComparableText(artist),
            targetDurationMs: durationMs,
            candidateTitle: normalizeComparableText(item.title),
            candidateArtist: ScraperIdentity.artistMatches(artist, item.artist, aliases: item.artistAliases)
                ? normalizeComparableText(artist) : normalizeComparableText(item.artist),
            candidateDurationMs: item.durationMs,
            candidateAlbum: item.album,
            candidateYear: item.year,
            candidateHasArtwork: preferredText(item.coverUrl, fallback: nil) != nil,
            candidateTrackNumber: item.trackNumber,
            candidateGenreCount: meaningfulGenres(item.genres)?.count ?? 0
        )
    }

    private func fetchMetadataDetail(
        _ candidate: PendingMetadataCandidate,
        title: String,
        artist: String?,
        durationMs: Int?,
        writtenTitle: String?, requests: ScrapeRequestMemo, scope: ScrapeSourceScope
    ) async throws -> RankedMetadataDetail? {
        guard await !isBackingOff(candidate.config), !isCircuitOpen(candidate.config) else {
            return nil
        }
        let fetchedDetail = try await requests.detail(getScraper(for: candidate.config), scope, id: candidate.item.externalId)
        registerSuccess(candidate.config)
        let detail = Self.mergedDetail(fetchedDetail, searchItem: candidate.item)
        let detailItem = Self.searchItem(from: detail)
        guard Self.isConfidentAutoMatch(
            detailItem,
            title: title,
            artist: artist,
            durationMs: durationMs,
            writtenTitle: writtenTitle
        ) else { return nil }

        return RankedMetadataDetail(
            detail: detail,
            albumTier: ScraperIdentity.albumTier(candidate.requestedAlbum, detail.album),
            rank: Self.candidateRank(
                detailItem,
                title: title,
                artist: artist,
                durationMs: durationMs
            ),
            sourceOrder: candidate.sourceOrder,
            searchOrder: candidate.searchOrder
        )
    }

    private static func aggregate(_ matches: [RankedMetadataDetail], album: String?,
                                  rules: ScrapeFieldRules) -> ScraperDetail {
        // Each detail already passed the query's identity check. Also compare donors against
        // one recording: a title-only search can independently match two different singers.
        let ranked = matches.sorted { isPreferred($0, over: $1) }
        let anchor = ranked[0].detail
        let compatible = ranked.filter { match in
            let donor = match.detail
            if donor.source == anchor.source && donor.externalId == anchor.externalId { return true }
            guard ScraperIdentity.titleMatches(anchor.title, donor.title) else { return false }
            let bothArtists = anchor.artist?.isEmpty == false && donor.artist?.isEmpty == false
            let sameArtist = ScraperIdentity.artistMatches(anchor.artist, donor.artist, aliases: donor.artistAliases)
                || ScraperIdentity.artistMatches(donor.artist, anchor.artist, aliases: anchor.artistAliases)
            if bothArtists && !sameArtist { return false }
            if let lhs = anchor.durationMs, let rhs = donor.durationMs {
                return abs(lhs - rhs) < 2_000
            }
            return sameArtist
        }
        let albumRule = rules[.album]
        let preferredAlbum = compatible.first {
            albumRule.mode != .skip && $0.detail.source.rawValue == albumRule.preferredSource && $0.detail.album != nil
        }?.detail.album
        let release = preferredText(album, fallback: preferredAlbum) ?? anchor.album
            ?? compatible.lazy.compactMap { $0.detail.album }.first
        // Prefer the source order within a recording. The best-ranked candidate in each
        // source stays first. A release-specific tag must belong to the chosen release.
        let ordered = compatible.sorted {
            if $0.sourceOrder != $1.sourceOrder { return $0.sourceOrder < $1.sourceOrder }
            return isPreferred($0, over: $1)
        }
        func value<T>(_ field: ScrapeField, _ read: (ScraperDetail) -> T?) -> T? {
            let preferred = rules[field].preferredSource
            var fallback: T?
            for match in ordered {
                let detail = match.detail
                switch field {
                case .album, .albumArtist, .year, .disc, .track:
                    if let release, ScraperIdentity.albumTier(release, detail.album) != 0 {
                        // With no evidence of the requested release, a different pressing's
                        // date, track and disc numbers cannot be inferred from the recording.
                        continue
                    }
                default: break
                }
                guard let candidate = read(detail) else { continue }
                if preferred == nil || preferred == detail.source.rawValue { return candidate }
                if fallback == nil { fallback = candidate }
            }
            return fallback
        }
        let dated = value(.year) { $0.year == nil ? nil : $0 }
        return ScraperDetail(
            externalId: anchor.externalId, source: anchor.source, title: value(.title, { $0.title }) ?? anchor.title,
            artist: value(.artist, { $0.artist }),
            albumArtist: value(.albumArtist, { $0.albumArtist }), album: value(.album, { $0.album }),
            year: dated?.year, releaseDateTag: dated?.releaseDateTag, trackNumber: value(.track, { $0.trackNumber }),
            discNumber: value(.disc, { $0.discNumber }), durationMs: anchor.durationMs,
            genres: value(.genre, { $0.genres }),
            coverUrl: ScraperIdentity.albumTier(release, anchor.album) == 2 ? nil : anchor.coverUrl,
            artistAliases: anchor.artistAliases
        )
    }

    private static func isPreferred(
        _ lhs: PendingMetadataCandidate,
        _ rhs: PendingMetadataCandidate
    ) -> Bool {
        if lhs.albumTier != rhs.albumTier { return lhs.albumTier < rhs.albumTier }
        // Give every provider's second result a chance before spending the
        // fallback budget on third rows from an earlier provider.
        if lhs.searchOrder != rhs.searchOrder {
            return lhs.searchOrder < rhs.searchOrder
        }
        if ScrapeCandidateRankingPolicy.isPreferred(lhs.rank, over: rhs.rank) {
            return true
        }
        if ScrapeCandidateRankingPolicy.isPreferred(rhs.rank, over: lhs.rank) {
            return false
        }
        return lhs.sourceOrder < rhs.sourceOrder
    }

    private static func isPreferred(
        _ lhs: RankedMetadataDetail,
        over rhs: RankedMetadataDetail
    ) -> Bool {
        if lhs.albumTier != rhs.albumTier { return lhs.albumTier < rhs.albumTier }
        if ScrapeCandidateRankingPolicy.isPreferred(lhs.rank, over: rhs.rank) {
            return true
        }
        if ScrapeCandidateRankingPolicy.isPreferred(rhs.rank, over: lhs.rank) {
            return false
        }
        if lhs.sourceOrder != rhs.sourceOrder {
            return lhs.sourceOrder < rhs.sourceOrder
        }
        return lhs.searchOrder < rhs.searchOrder
    }

    private static func mergedDetail(
        _ detail: ScraperDetail?,
        searchItem: ScraperSearchItem
    ) -> ScraperDetail {
        ScraperDetail(
            externalId: preferredText(detail?.externalId, fallback: searchItem.externalId) ?? searchItem.externalId,
            source: detail?.source ?? searchItem.source,
            title: preferredText(detail?.title, fallback: searchItem.title) ?? searchItem.title,
            artist: preferredText(detail?.artist, fallback: searchItem.artist),
            albumArtist: preferredText(detail?.albumArtist, fallback: nil),
            album: preferredText(detail?.album, fallback: searchItem.album),
            year: preferredPositiveInt(detail?.year, fallback: searchItem.year), releaseDateTag: detail?.year == nil ? searchItem.releaseDateTag : detail?.releaseDateTag,
            trackNumber: preferredPositiveInt(detail?.trackNumber, fallback: searchItem.trackNumber),
            discNumber: preferredPositiveInt(detail?.discNumber, fallback: nil),
            durationMs: preferredPositiveInt(detail?.durationMs, fallback: searchItem.durationMs),
            genres: meaningfulGenres(detail?.genres) ?? meaningfulGenres(searchItem.genres),
            coverUrl: preferredText(detail?.coverUrl, fallback: searchItem.coverUrl),
            artistAliases: Array(Set((detail?.artistAliases ?? []) + searchItem.artistAliases))
        )
    }

    static func searchItem(from detail: ScraperDetail) -> ScraperSearchItem {
        ScraperSearchItem(
            externalId: detail.externalId,
            source: detail.source,
            title: detail.title,
            artist: detail.artist,
            album: detail.album,
            year: detail.year, releaseDateTag: detail.releaseDateTag,
            durationMs: detail.durationMs,
            coverUrl: detail.coverUrl,
            trackNumber: detail.trackNumber,
            genres: detail.genres, artistAliases: detail.artistAliases
        )
    }

    private static func preferredText(_ value: String?, fallback: String?) -> String? {
        if let value {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let fallback {
            let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static func preferredPositiveInt(_ value: Int?, fallback: Int?) -> Int? {
        if let value, value > 0 { return value }
        if let fallback, fallback > 0 { return fallback }
        return nil
    }

    private static func meaningfulGenres(_ genres: [String]?) -> [String]? {
        let cleaned = genres?.compactMap { genre -> String? in
            let trimmed = genre.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let cleaned, !cleaned.isEmpty else { return nil }
        return cleaned
    }

    // MARK: - Helpers

    func getScraper(for config: ScraperSourceConfig) -> any MusicScraper {
        let key = cacheKey(for: config)
        if let cached = scraperCache[key] {
            return cached
        }
        let scraper = scraperFactory(config)
        scraperCache[key] = scraper
        return scraper
    }

    /// Cache key for a scraper instance. `config.id` is stable across edits, but
    /// `ConfigurableScraper` bakes Cookie/headers in at init — updating a failed
    /// Cookie or editing a custom config leaves the id unchanged, so keying on id
    /// alone would keep serving the stale instance until restart. Fold in every
    /// input that影响 scraper 构造(cookie / extraConfig / 自定义配置的 modifiedAt)
    /// so changing any of them yields a fresh instance automatically.
    private func cacheKey(for config: ScraperSourceConfig) -> String {
        // Cookie 在钥匙串里，每次都取当前值：设置页改了 Cookie 不会动 config 行。
        var parts: [String] = [config.id, ScraperSourceCookieStore.cookie(for: config) ?? ""]
        if let extra = config.extraConfig, !extra.isEmpty {
            parts.append(extra.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&"))
        }
        if case .custom(let configId) = config.type,
           let modifiedAt = ScraperConfigStore.shared.config(for: configId)?.modifiedAt {
            parts.append(String(modifiedAt.timeIntervalSince1970))
        }
        if config.type == .lyricsServer {
            // 地址列表在构造时烘进实例；改了地址/凭据/顺序就要换新实例。
            parts.append(LyricsAPIServerSettings.load().fingerprint)
        }
        if config.type == .openSubsonic {
            parts.append(OpenSubsonicScraperSettings.load().fingerprint)
            parts.append(OpenSubsonicScraperTargetResolver.sourcesModificationStamp())
        }
        return parts.joined(separator: "|")
    }

    /// Invalidate cached scrapers (e.g., when settings change)
    func invalidateCache() {
        scraperCache.removeAll()
    }

    private func downloadImage(url: String, sourceConfig: ScraperSourceConfig) async throws -> Data? {
        try await imageDownloader(url, sourceConfig)
    }

    private func collectReviewCovers(from items: [ScraperSearchItem], detailedIDs: Set<String>, lookup: ScrapeLookup,
                                    album: String?, scope: ScrapeSourceScope, requests: ScrapeRequestMemo,
                                    result: inout ScrapeResult) async throws {
        // 封面候选同样全列出来，只排序；只有过了身份门槛、又是同一张专辑的才下载原图、当推荐。
        let (ranked, best) = Self.reviewCoverRanking(items, lookup, album: album)
        let config = scope.source
        var seenURLs: Set<String> = []
        for item in ranked {
            try Task.checkCancellation()
            let sameRelease = Self.isRecommendableCover(item, lookup, album: album)
            let origin = ScrapeReviewCandidate(config: config, item: item, hasDetail: detailedIDs.contains(item.externalId))
            var urls: [String] = []
            if item.externalId == best?.externalId {
                do {
                    urls = try await requests.coverArt(getScraper(for: config), scope, id: item.externalId).map(\.coverUrl)
                    registerSuccess(config)
                } catch {
                    if isCancellation(error) { throw error }
                    await recordResourceFailure(error, config: config, part: .cover, result: &result)
                }
            }
            // A search thumbnail and the full artwork for the same release are one choice.
            let originals = urls.filter { !$0.isEmpty }
            for url in originals where seenURLs.insert(url).inserted {
                try await addReviewCover(url, sameRelease: sameRelease, origin: origin, result: &result)
            }
            if originals.isEmpty || (sameRelease && result.coverData == nil),
               let url = item.coverUrl, !url.isEmpty, seenURLs.insert(url).inserted {
                try await addReviewCover(url, sameRelease: sameRelease, origin: origin, result: &result)
            }
        }
    }

    private func addReviewCover(_ url: String, sameRelease: Bool, origin: ScrapeReviewCandidate,
                                result: inout ScrapeResult) async throws {
        let config = origin.config
        let context = ScrapeReviewContext(origin.item)
        if sameRelease, result.coverData == nil {
            guard let data = try await downloadCoverResource(url: url, config: config, result: &result) else { return }
            result.coverData = data
            result.review.addCover(url, config: config, data: data, context: context, candidate: origin)
        } else {
            result.review.addCover(url, config: config, context: context, candidate: origin)
        }
    }

    /// 刮削时下载一张封面。下不来(超时、服务器出错)只算这一首在这个源没有封面,
    /// 见 `recordResourceFailure`;这个地址半小时内不再请求。取消照常抛出。
    private func downloadCoverResource(url: String, config: ScraperSourceConfig,
                                       result: inout ScrapeResult) async throws -> Data? {
        let now = ContinuousClock.now
        failedCoverURLs = failedCoverURLs.filter { $0.value > now }
        guard failedCoverURLs[url] == nil else { return nil }
        do {
            return try await downloadCover(url: url, sourceConfig: config)
        } catch {
            if isCancellation(error) { throw error }
            failedCoverURLs[url] = now + Self.failedCoverRetention
            plog("🔍 \(config.type.displayName) cover download failed; this song continues without it: \(error.localizedDescription)")
            await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
            await recordResourceFailure(error, config: config, part: .cover, result: &result)
            result.errors.append("[\(config.type.displayName)] cover: \(error.localizedDescription)")
            return nil
        }
    }

    /// 只收完整的封面图。下载了半截的图封面库存不进去(`MetadataAssetStore.cacheCover`
    /// 会拒收), 当成刮到了封面的话后面的源就不再试, 这首歌就一直没有封面。
    private func downloadCover(url: String, sourceConfig: ScraperSourceConfig) async throws -> Data? {
        guard let data = try await downloadImage(url: url, sourceConfig: sourceConfig) else { return nil }
        guard ArtworkImageCompatibility.isCompleteImage(data) else {
            plog(
                "🔍 \(sourceConfig.type.displayName) cover rejected: incomplete image "
                    + ArtworkImageCompatibility.diagnosticSummary(data)
            )
            return nil
        }
        return data
    }

    /// 在线歌词源取回的歌词都从这里解析,顺手记下是哪个源(#357):自动取、手动挑候选都一样。
    private func addReviewLyrics(_ lines: [LyricLine], from result: ScraperLyricsResult, sourceName: String,
                                 context: ScrapeReviewContext? = nil, to review: inout ScrapeReviewCatalog) {
        review.addLyrics(lines, source: sourceName, raw: result.lrcContent ?? result.plainText, context: context)
        if let text = result.plainText, let timed = result.lrcContent, !timed.isEmpty, text != timed,
           let plain = parseLyrics(.init(source: result.source, plainText: text)) {
            review.addLyrics(plain, source: sourceName, raw: text, context: context)
        }
    }

    func parseLyrics(_ result: ScraperLyricsResult) -> [LyricLine]? {
        let parsed: [LyricLine]?
        if let lrc = result.lrcContent, !lrc.isEmpty {
            let text = TextEncodingRepair.repairedLyricsDocument(lrc) ?? lrc
            parsed = usableOnlineLyrics(LyricsParser.parse(text), source: result.source)
        } else if let plain = result.plainText,
                  !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let text = TextEncodingRepair.repairedLyricsDocument(plain) ?? plain
            parsed = usableOnlineLyrics(LyricsParser.parseText(text), source: result.source)
        } else {
            parsed = nil
        }
        return parsed.map {
            LyricsDocumentSource.online(
                identifier: result.source.rawValue,
                name: result.source.displayName
            ).stamped($0)
        }
    }

    /// 歌词源给的也可能是别人按 UTF-8 解坏了的 GBK / Big5 歌词(自建歌词服务读本地 `.lrc`、
    /// 社区上传的歌词)。坏行少就去掉坏行, 坏得多就当这个候选没有歌词, 换下一个。
    private func usableOnlineLyrics(_ parsed: [LyricLine], source: MusicScraperType) -> [LyricLine]? {
        guard !parsed.isEmpty else { return nil }
        guard let usable = LossyDecodedLyricsRepair.usableDocument(parsed) else {
            plog("🎤 [\(source.displayName)] lyrics rejected: lossily decoded upstream")
            return nil
        }
        return usable
    }

    /// 从云盘无标签歌曲的结构化文件名中拆出干净标题和歌手；已有可信 artist
    /// 时只在分隔符一侧与它一致时拆分，避免把正常歌名误当成「歌手 - 标题」。
    static func searchTitleArtist(
        _ title: String, artist: String?, preservingVersionMarkers: Bool = false
    ) -> (title: String, artist: String?) {
        let cleanedArtist = normalizeComparableText(artist)
        let cleaned = cleanTitle(title, preservingVersionMarkers: preservingVersionMarkers)
        if let split = MediaMetadataTextRepair.fileNameIdentity(fromBaseName: cleaned) {
            let left = cleanTitle(split.artist, preservingVersionMarkers: preservingVersionMarkers)
            let right = cleanTitle(split.title, preservingVersionMarkers: preservingVersionMarkers)
            guard !left.isEmpty, !right.isEmpty else { return (cleaned, artist) }
            if preservingVersionMarkers {
                let recording = ExternalTrackMatchPolicy.splitTitle(cleaned)
                // 「歌名 - Live」是版本后缀，不能在缺失歌手时拆出一个假歌手。
                if !recording.markers.isEmpty,
                   recording.core == ExternalTrackMatchPolicy.splitTitle(left).core {
                    return (cleaned, artist)
                }
            }

            if !cleanedArtist.isEmpty {
                if normalizeComparableText(left) == cleanedArtist {
                    return (right, artist)
                }
                if normalizeComparableText(right) == cleanedArtist {
                    return (left, artist)
                }
                return (cleaned, artist)
            }

            // 约定「歌手 - 标题」或「歌手 _ 标题 _ 日期」:左歌手、右标题。
            // 曲号（含「03-01」这类碟号-曲号）左段不是歌手，仍可去掉但不能制造一个假歌手。
            return (right, MediaMetadataTextRepair.isTrackNumberLabel(left) ? nil : left)
        }
        return (cleaned, artist)
    }

    static func shouldAppendArtist(to query: String, artist: String?) -> Bool {
        let cleanedArtist = normalizeComparableText(artist)
        guard !cleanedArtist.isEmpty else { return false }
        return !normalizeComparableText(query).contains(cleanedArtist)
    }

    /// Remove search noise, retaining version annotations when matching lyrics by recording.
    static func cleanTitle(_ title: String, preservingVersionMarkers: Bool = false) -> String {
        var result = title
        for pattern in ["\\([^)]*\\)", "（[^）]*）", "\\[[^\\]]*\\]", "【[^】]*】"] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
                guard let range = Range(match.range, in: result) else { continue }
                if preservingVersionMarkers,
                   !ExternalTrackMatchPolicy.splitTitle(String(result[range])).markers.isEmpty { continue }
                result.removeSubrange(range)
            }
        }
        result = result.replacingOccurrences(of: "^\\d+[.\\s]+", with: "", options: .regularExpression)
        result = result.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 照写的样子比歌名:只去掉开头的轨号、大小写、全半角与空白分隔,括号和里面的字照留。
    private static func writtenComparableText(_ text: String) -> String {
        text.replacingOccurrences(of: "^\\d+[.\\s]+", with: "", options: .regularExpression)
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: .current)
            .replacingOccurrences(of: "[\\s·•・_\\-–—]+", with: "", options: .regularExpression)
    }

    static func normalizeComparableText(_ text: String?) -> String {
        guard let text else { return "" }
        return ScraperIdentity.normalized(cleanTitle(text))
    }
}
