import Foundation
import PrimuseKit
#if os(iOS)
import UIKit
#endif

// MARK: - App Intents Bridge, Siri Catalog Podcasts & Startup Source Reconciliation

extension AppServices {
    /// 源清理失败后的重试间隔: 30 秒起, 每失败一次翻倍, 封顶 10 分钟。
    nonisolated static func sourceCleanupRetryDelay(failedAttempts: Int) -> Duration {
        .seconds(min(600, 30 * (1 << min(max(failedAttempts - 1, 0), 5))))
    }

    /// 把这一批没能清理的请求并回待办(与期间新来的同源请求合并, 标志取并集), 并记一次失败。
    nonisolated static func mergingFailedSourceCleanups(
        _ failed: [String: SourceCleanupRequest], into pending: [String: SourceCleanupRequest]
    ) -> [String: SourceCleanupRequest] {
        var merged = pending
        for (id, request) in failed {
            var next = merged[id] ?? SourceCleanupRequest()
            next.purgePersistentCaches = next.purgePersistentCaches || request.purgePersistentCaches
            next.removeImportedFiles = next.removeImportedFiles || request.removeImportedFiles
            next.uploadSourcesSnapshot = next.uploadSourcesSnapshot || request.uploadSourcesSnapshot
            next.failedAttempts = max(next.failedAttempts, request.failedAttempts + 1)
            merged[id] = next
        }
        return merged
    }

    /// 歌没能从目录里删掉(目录暂时不可用)时调用: 清缓存、删导入文件这类不可逆的收尾一概不做,
    /// 请求留在待办里, 退避之后再来一遍。
    func retrySourceCleanupLater(_ failed: [String: SourceCleanupRequest]) {
        pendingSourceCleanup = Self.mergingFailedSourceCleanups(failed, into: pendingSourceCleanup)
        let attempts = pendingSourceCleanup.values.map(\.failedAttempts).max() ?? 1
        plog("source cleanup deferred: catalog could not remove songs for \(failed.count) source(s), attempt \(attempts)")
        sourceCleanupTask?.cancel()
        sourceCleanupTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.sourceCleanupRetryDelay(failedAttempts: attempts))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.flushPendingSourceCleanup()
        }
    }

    /// 取出此刻还该做的清理。等着重试的这段时间里,用户可能已经把源恢复了、歌也扫回来了:那一份不能再做,否则
    /// 刚回来的歌又被删掉,扫描状态也清空。永久删除后这一行已经不在,照常清理。
    func takePendingSourceCleanups() -> [String: SourceCleanupRequest] {
        defer { pendingSourceCleanup.removeAll(keepingCapacity: true) }
        return Self.cleanupsStillWanted(pendingSourceCleanup) { sourcesStore.source(id: $0)?.isDeleted == false }
    }

    /// 从「最近删除」恢复一个源。它的歌删除时已经离开资料库,恢复后接着扫一遍,歌单和「我喜欢」才亮得回来。
    func restoreSource(id: String) {
        sourcesStore.restore(id: id)
        cloudSync.sendRestoredSource(id: id)
        scanRestoredSources([id])
    }

    /// 清理收尾:换掉旧连接;歌删到一半时恢复的源,重新扫一遍。恢复时已经开扫的那一轮,看见的可能还是没删完的旧歌,
    /// 会当成没有变化跳过去,扫完就少了歌:停掉它,从头走。
    func finishSourceCleanup(_ sourceIDs: Set<String>) async {
        for id in sourceIDs where sourcesStore.source(id: id)?.isDeleted == false { scanService.cancelScan(for: id) }
        for id in sourceIDs { await sourceManager.removeConnector(for: id) }
        scanRestoredSources(sourceIDs, mode: .deep)
    }

    /// Apple Music 自己会重新同步;「复制到 Primuse」的文件删除时已经清掉,没有可扫的。
    func scanRestoredSources(_ sourceIDs: Set<String>, mode: SourceSyncMode = .automatic) {
        for source in sourcesStore.sources where sourceIDs.contains(source.id) && source.isEnabled
            && source.type != .appleMusic && !LocalImportService.isManagedSource(source) {
            scanService.scanSource(source, mode: mode, sourceManager: sourceManager, library: musicLibrary,
                                   sourceStore: sourcesStore, scraperService: scraperService)
        }
    }

    nonisolated static func cleanupsStillWanted(
        _ pending: [String: SourceCleanupRequest], isActive: (String) -> Bool
    ) -> [String: SourceCleanupRequest] {
        pending.filter { !isActive($0.key) }
    }

    /// 别的设备删掉了这台设备正在用的源:歌会跟着从资料库移除,说明是怎么回事,并给出恢复。
    func explainSourceRemovedElsewhere(_ removed: MusicSource) {
        guard sourcesStore.shouldExplainRemovalElsewhere(removed) else { return }
        plog("☁️ source removed on another device id=\(removed.id.prefix(8)) type=\(removed.type.rawValue) songs=\(removed.songCount)")
        NoticeCenter.shared.post(NoticeDrafts.sourceRemovedElsewhere(
            sourceID: removed.id, sourceName: removed.name, songCount: removed.songCount
        ))
    }

    func wireIntentBridge() {
        let bridge = PrimuseIntentBridge.shared
        let player = self.playerService
        let library = self.musicLibrary

        bridge.togglePlayPause = { player.togglePlayPause() }
        bridge.setPlaying = { desired in
            if desired != player.isPlaybackActive { player.togglePlayPause() }
        }
        #if os(iOS)
        player.connectAppVolumeControls(to: bridge)
        #endif
        bridge.next = { source in await player.next(caller: "AppIntent.\(source)") }
        bridge.previous = { source in await player.previous(caller: "AppIntent.\(source)") }
        bridge.skipBackward = {
            player.skipSpokenWordBackward()
            player.updatePlaybackState()
        }
        bridge.skipForward = {
            player.skipSpokenWordForward()
            player.updatePlaybackState()
        }
        bridge.resumeSpokenWordBook = { [self] bookID in
            await awaitLibraryForIntent()
            guard let start = await spokenWordBookStartAnswering(bookID: bookID) else { return false }
            await player.play(queue: start.songs, startingAt: start.index, startsAtChosenSong: true)
            return true
        }
        func togglePlaybackOfCurrent(_ isCurrent: Bool) -> Bool {
            guard isCurrent, !player.isLiveRadio else { return false }
            if player.isPlaybackActive {
                player.pause()
            } else if !player.isPlaying, !player.isLoading {
                player.resume()
            }
            return true
        }
        bridge.togglePlaybackIfCurrentItem = { id in
            togglePlaybackOfCurrent(player.currentSong?.id == id)
        }
        bridge.togglePlaybackIfCurrentBook = { bookID in
            guard player.currentBookID == library.currentSpokenWordBookID(for: bookID), !player.isLiveRadio else {
                return false
            }
            if !player.isPlaybackActive, !player.isPlaying, !player.isLoading {
                player.resumeCurrentSpokenWordBook()
                return true
            }
            return togglePlaybackOfCurrent(true)
        }
        bridge.restorePlaybackSession = { [self] in
            await awaitPlaybackSessionRestore()
        }
        bridge.hasLoadedPlayback = { player.currentSong != nil }
        bridge.playIfStopped = {
            guard player.currentSong != nil, !player.isPlaying, !player.isLoading else { return }
            player.resume()
        }
        bridge.resumePlayback = { [self] in
            guard await awaitPlaybackSessionRestore() else { return false }
            player.resume()
            return true
        }

        bridge.playSong = { [self] title, artist in
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .missingTitle
            }
            let libraryIsUsable = await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(
                kind: .song,
                mediaName: title,
                artistName: artist
            )
            let musicCandidates = await SiriLibrarySongs.candidates(for: query, in: .music, library: library)
            let spokenWordCandidates = await Self.spokenWordSongsForIntent(query, library: library)
            var found = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicCandidates: musicCandidates,
                spokenWordCandidates: spokenWordCandidates
            )
            if found == nil {
                found = SiriMediaSearchResolver.resolvePreferringMusic(
                    query: query,
                    musicCandidates: await Self.ambientSongsForIntent(query, library: library),
                    spokenWordCandidates: []
                )
            }
            guard let match = found, let song = match.queue.first else {
                guard libraryIsUsable else { return .libraryNotReady }
                guard await Self.libraryHasVisibleSongsForIntent(library) else { return .libraryEmpty }
                return .notFound
            }
            if let book = await siriSpokenWordStartAnswering(forFound: [song], namesItem: true) {
                guard await startSpokenWordBookForIntentAnswering(book.book, from: book.itemID) else { return .notFound }
                return .playing(description: AppServices.intentBookPlayingMessage(book.book))
            }
            guard startIntentQueue([song]) != nil else { return .notFound }
            if let artist = library.artistDisplayName(for: song), !artist.isEmpty {
                return .playing(description: String(
                    format: String(localized: "intent_playing_song_by_format"),
                    song.title,
                    artist
                ))
            }
            return .playing(description: String(
                format: String(localized: "intent_playing_song_format"),
                song.title
            ))
        }

        bridge.playAlbum = { [self] title, artist in
            await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(kind: .album, mediaName: title, artistName: artist)
            guard let result = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicCandidates: await SiriLibrarySongs.candidates(for: query, in: .music, library: library),
                spokenWordCandidates: await Self.spokenWordSongsForIntent(query, library: library)
            ) else {
                return nil
            }
            if let book = await siriSpokenWordStartAnswering(forFound: result.queue, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book) ? AppServices.intentBookPlayingMessage(book.book) : nil
            }
            guard let first = startIntentQueue(result.queue) else {
                return nil
            }
            return String(
                format: String(localized: "intent_playing_album_format"),
                first.albumTitle ?? title
            )
        }

        bridge.playRecentAlbum = { [self] albumKey in
            guard let entry = RecentAlbumsStore.load().first(where: { $0.id == albumKey }) else { return false }
            if entry.listeningSpace == .podcast, let episodeID = entry.songID {
                return await bridge.playPodcastEpisode(episodeID)
            }
            await awaitLibraryForIntent()
            let songs = recentAlbumSongs(for: entry)
            guard !songs.isEmpty else { return false }
            if let book = await siriSpokenWordStartAnswering(forFound: songs, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book)
            }
            return startIntentQueue(songs) != nil
        }

        bridge.playArtist = { [self] name, shuffled in
            await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(kind: .artist, mediaName: name)
            guard let result = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicCandidates: await SiriLibrarySongs.candidates(for: query, in: .music, library: library),
                spokenWordCandidates: await Self.spokenWordSongsForIntent(query, library: library)
            ) else {
                return nil
            }
            if let book = await siriSpokenWordStartAnswering(forFound: result.queue, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book) ? AppServices.intentBookPlayingMessage(book.book) : nil
            }
            guard let first = startIntentQueue(result.queue, shuffled: shuffled) else {
                return nil
            }
            return String(
                format: String(localized: "intent_playing_artist_format"),
                first.artistName ?? name
            )
        }

        bridge.playGenre = { [self] name in
            await awaitLibraryForIntent()
            let query = SiriMediaSearchQuery(kind: .genre, genreNames: [name])
            guard let result = SiriMediaSearchResolver.resolvePreferringMusic(
                query: query,
                musicCandidates: await SiriLibrarySongs.candidates(for: query, in: .music, library: library),
                spokenWordCandidates: await Self.spokenWordSongsForIntent(query, library: library)
            ) else {
                return nil
            }
            if let book = await siriSpokenWordStartAnswering(forFound: result.queue, namesItem: false) {
                return await startSpokenWordBookForIntentAnswering(book.book) ? AppServices.intentBookPlayingMessage(book.book) : nil
            }
            guard startIntentQueue(result.queue) != nil else {
                return nil
            }
            return String(
                format: String(localized: "intent_playing_genre_format"),
                name
            )
        }

        bridge.playPlaylist = { [self] name, shuffled in
            await awaitLibraryForIntent()
            let items = library.playlists.map {
                SiriNamedMediaItem(id: $0.id, name: $0.name)
            } + library.smartPlaylists.map {
                SiriNamedMediaItem(id: $0.id, name: $0.name)
            }
            guard let resolved = SiriNamedMediaResolver.resolve(
                query: name,
                namespace: "playlist",
                items: items
            ) else {
                return nil
            }

            // 按成员 id 排队,不取整张歌单的歌曲行。
            guard let ids = await library.playbackMemberIDs(
                ofPlaylistOrSmart: resolved.selected.id, shuffled: shuffled
            ) else { return nil }
            playerService.startIntentQueue(ids: ids, shuffled: shuffled, from: .playlist(resolved.selected.id))
            return String(
                format: String(localized: "intent_playing_playlist_format"),
                resolved.selected.name
            )
        }

        bridge.playRadio = { [self] name in
            let stations = siriRadioStations
            guard let resolved = SiriNamedMediaResolver.resolve(
                query: name,
                namespace: "radio",
                items: siriRadioItems
            ), !resolved.needsDisambiguation,
               !resolved.requiresConfirmation,
               let station = stations.first(where: { $0.id == resolved.selected.id }) else {
                return nil
            }
            switch await startRadioForIntent(station) {
            case .playing(let name), .connecting(let name):
                return String(
                    format: String(localized: "intent_playing_radio_format"),
                    name
                )
            case .needsApp, .notFound, .sourceDisabled, .unavailable:
                return nil
            }
        }

        bridge.playRadioStation = { [self] identifier in
            guard let stationID = SiriMediaIdentifier.value(
                from: identifier,
                expectedNamespace: "radio"
            ), SiriRadioStationCatalog.isSafeIdentifier(stationID),
               let station = radioStationsStore.station(id: stationID) else {
                return .notFound
            }
            let activeSources = sourcesStore.sources.filter { !$0.isDeleted }
            let activeSourceIDs = Set(activeSources.map(\.id))
            let enabledSourceIDs = Set(activeSources.lazy.filter(\.isEnabled).map(\.id))
            switch SiriRadioStationCatalog.playbackAvailability(
                for: station,
                activeSourceIDs: activeSourceIDs,
                enabledSourceIDs: enabledSourceIDs
            ) {
            case .notFound:
                return .notFound
            case .sourceDisabled:
                return .sourceDisabled
            case .unavailable:
                return .unavailable
            case .available:
                break
            }
            guard SiriRadioStationCatalog.safeDisplayName(station.name) != nil else {
                return .unavailable
            }
            return await startRadioForIntent(station)
        }

        bridge.stopRadioStationIfPlaying = { id in
            guard player.isLiveRadio, player.currentRadioStation?.id == id,
                  player.isPlaybackActive else { return false }
            player.pause()
            return true
        }

        bridge.playPodcastEpisode = { [self] id in
            if PodcastIdentity.isEpisodeID(id) {
                _ = await siriPodcastShowsWhenLoaded()
                guard let plan = podcastPlanForEpisodeIntent(id: id) else { return false }
                switch await startPodcastForIntent(plan) {
                case .started, .stillStarting: return true
                case .needsApp, .failed: return false
                }
            }
            _ = await awaitLibraryForIntent()
            guard let song = library.visibleSong(id: id) else { return false }
            return startIntentQueue([song]) != nil
        }

        bridge.playSongRadio = { [self] in
            guard let seed = siriMusicSeedSong else { return nil }
            await awaitLibraryForIntent()
            guard let radio = await SongRadioBuilder.intentQueue(from: seed, in: library) else { return nil }
            Task { @MainActor [playerService] in await radio.play(on: playerService) }
            return String(
                format: String(localized: "intent_playing_similar_format"),
                seed.title
            )
        }

        bridge.shuffleLibrary = { [self] in
            await awaitLibraryForIntent()
            let request = CatalogLibraryQueueRequest(
                order: .shuffled, kinds: [.music], excludedIDs: library.dislikedSongIDs
            )
            _ = await playerService.queueLibraryFromCatalog(request, caller: "AppIntent") {
                playerService.shuffleEnabled = true
            }
        }

        bridge.setRepeatMode = { player.repeatBehavior = RepeatBehavior(repeatMode: $0, eachTrackStop: nil) }
        bridge.setPlaybackSpeed = { [self] requested in
            guard playbackSettingsStore.outputMode == .effects else { return nil }
            if player.currentBookID != nil {
                player.setSpokenWordRateForCurrentBook(Float(requested))
                return Double(player.currentSpokenWordRate)
            }
            let effective = min(max(requested, 0.5), 2.0)
            // 和播放页的速度键改同一份:这首歌打开了「只用于这首歌」时是它自己的。
            player.speedPitch.playbackRate = Float(effective)
            player.applyPlaybackRate()
            return effective
        }

        bridge.scrapeCurrentSong = { [self] in
            await scrapeCurrentSongFromIntent()
        }

        bridge.setLiked = { desired in
            guard let song = player.currentSong else { return }
            guard let songID = NowPlayingLibraryActions.libraryRowID(for: song, library: library) else {
                guard desired, song.sourceID == AppleMusicLibraryService.systemSourceID else { return }
                Task { @MainActor in
                    guard await NowPlayingLibraryActions().perform(.like(true), song: song, library: library) else { return }
                    player.republishNowPlayingSurfaces()
                }
                return
            }
            guard !library.isUsable || library.isLiked(songID: songID) != desired else { return }
            library.setLiked(songID: songID, isLiked: desired, propagatesServerMutation: true)
            player.republishNowPlayingSurfaces()
        }
        startMCPServerIfEnabled()
    }

    @discardableResult
    private func awaitLibraryForIntent() async -> Bool {
        await musicLibrary.whenUsable(timeout: .seconds(8))
    }

    @discardableResult
    func awaitPlaybackSessionRestore(timeout: Duration? = .seconds(8)) async -> Bool {
        let player = playerService
        if player.currentSong != nil { return true }
        #if os(iOS)
        guard !LaunchDiagnostics.isSafeModeActive else { return false }
        #endif
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        if player.playbackSessionRestoreLifecycle.phase == .pending {
            let sources = Set(sourcesStore.sources.filter(\.isEnabled).map(\.id))
            let stations = radioStationsStore.allStations
            Task {
                await player.restorePlaybackSessionIfAvailable(startupSourceIDs: sources, radioStations: stations)
            }
        }
        while player.playbackSessionRestoreLifecycle.phase == .pending || player.playbackSessionRestoreLifecycle.phase == .restoring,
              !Task.isCancelled,
              deadline.map({ ContinuousClock.now < $0 }) ?? true {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return player.currentSong != nil
    }

    @discardableResult
    private func startIntentQueue(_ songs: [Song], shuffled: Bool = false) -> Song? {
        let queue = songs.filteredPlayable()
        guard let first = queue.first else { return nil }
        if shuffled {
            // 只交 id: 打乱和截窗在主线程外做, 歌再多也不整份物化。跳过「不喜欢」的, 同艺人页的随机播放。
            let ids = queue.map(\.id).skippingDisliked(musicLibrary.dislikedSongIDs)
            playerService.startIntentQueue(ids: ids, shuffled: true)
            return first
        }
        playerService.shuffleEnabled = false
        Task { @MainActor [playerService] in
            await playerService.play(queue: queue, startingAt: 0, caller: "AppIntent")
        }
        return first
    }

    func startRadioForIntent(_ station: RadioStation) async -> PrimuseRadioIntentOutcome {
        let name = SiriRadioStationCatalog.safeDisplayName(station.name) ?? station.name
        let player = playerService
        let stations = siriRadioStations
        return await IntentResponseDeadline.race(within: Self.intentRadioStartBudget) {
            await player.play(station: station, within: stations)
                ? .playing(name: name)
                : .unavailable
        } onTimeout: {
            SSLTrustStore.shared.isAwaitingTransportDecision
                ? .needsApp(name: name)
                : .connecting(name: name)
        }
    }

    private static let intentRadioStartBudget: Duration = .seconds(4)

    private func scrapeCurrentSongFromIntent() async -> String? {
        if playerService.isLiveRadio {
            return String(localized: "intent_scrape_live_radio_unsupported")
        }
        guard let displayedSong = playerService.currentSong else { return nil }
        guard SingleSongScrapeGatePolicy.decision(
            for: .appIntent,
            enabledSourceCount: ScraperSettings.load().gateSourceCount(
                for: SingleSongScrapeEntryPoint.appIntent.requestedParts
            )
        ) == .proceed else {
            return String(localized: "intent_scrape_no_source")
        }

        if displayedSong.sourceID == AppleMusicLibraryIdentity.sourceID {
            let song = await appleMusicLibrary.settledCanonicalLibrarySong(for: displayedSong)
            if song.id != displayedSong.id {
                _ = await MetadataAssetStore.shared.preserveLyricsAlias(
                    fromSongID: displayedSong.id,
                    toSongID: song.id
                )
                if playerService.currentSong?.id == displayedSong.id {
                    playerService.adoptCanonicalAppleMusicSong(
                        song,
                        replacing: displayedSong.id
                    )
                }
            }
            let startResult = scraperService.startOnlineLyricsOnlyScrape(
                song: song,
                in: musicLibrary
            )
            let runID: UUID
            switch startResult {
            case .started(let id), .joined(let id):
                runID = id
            case .busy:
                return String(localized: "intent_scrape_busy")
            case .noScraperSource:
                return String(localized: "intent_scrape_no_source")
            }
            Task { @MainActor [scraperService, playerService] in
                do {
                    let updated = try await scraperService.awaitSingleScrape(runID: runID).song
                    if playerService.currentSong?.id == updated.id {
                        playerService.syncSongMetadata(updated)
                        playerService.forceRefreshNowPlayingArtwork()
                    }
                    plog("🎙️ AppIntent lyrics scrape completed song=\(updated.id.prefix(12))")
                } catch {
                    plog("⚠️ AppIntent lyrics scrape failed: \(error.localizedDescription)")
                }
            }
            return String(
                format: String(localized: "intent_scrape_started_lyrics_format"),
                song.title
            )
        }

        switch scraperService.scrapeMissingMetadata(
            songs: [displayedSong],
            in: musicLibrary,
            askToEmbedLyrics: false
        ) {
        case .started:
            plog("🎙️ AppIntent scrape started song=\(displayedSong.id.prefix(12))")
            return String(
                format: String(localized: "intent_scrape_started_metadata_format"),
                displayedSong.title
            )
        case .busy:
            return String(localized: "intent_scrape_busy")
        case .deferred:
            return String(localized: "intent_scrape_deferred")
        case .empty:
            return String(
                format: String(localized: "intent_scrape_nothing_missing_format"),
                displayedSong.title
            )
        case .noScraperSource:
            return String(localized: "intent_scrape_no_source")
        case .awaitingConfirmation, .readFailed:
            return String(localized: "intent_scrape_deferred")
        }
    }

    func siriCatalogPodcastShows() async -> [SiriPodcastShow]? {
        if let answer = await Self.siriPodcastCatalogOutsideTheModel(
            subscriptions: PodcastStore.shared.shows, limit: 50, library: musicLibrary
        ) {
            siriCatalogPodcastShowsWhileLoaded = answer.shows
            siriLibraryPodcastShowCountWhileLoaded = answer.libraryShowCount
            return answer.shows
        }
        return siriCatalogPodcastShowsWhileLoaded
    }

    var siriLibraryPodcastShowCount: Int {
        if let count = LibraryCountsModel.shared(for: musicLibrary)?.readableCounts?.podcastShowCount {
            siriLibraryPodcastShowCountWhileLoaded = count
            return count
        }
        return siriLibraryPodcastShowCountWhileLoaded ?? 0
    }

    static func sourceHasIncompleteDurations(_ sourceID: String, library: MusicLibrary) async -> Bool? {
        guard let reader = await library.catalogReaderCaughtUp() else { return nil }
        do {
            return try await reader.read { try $0.hasSongsWithoutDuration(sourceID: sourceID) }
        } catch {
            plog("📥 LocalImport: catalog duration check failed (\(error))")
            return nil
        }
    }

    static func startupReconciliation(
        library: MusicLibrary,
        sources: [MusicSource]
    ) async -> StartupLibraryReconciliation? {
        await catalogStartupReconciliation(library: library, sources: sources)
    }

    static func catalogStartupReconciliation(
        library: MusicLibrary,
        sources: [MusicSource]
    ) async -> StartupLibraryReconciliation? {
        guard let reader = await library.catalogReaderCaughtUp() else { return nil }
        do {
            return reconciliation(counts: try await reader.songCountsBySource(.everything), sources: sources)
        } catch {
            plog("📚 startup reconciliation: catalog count failed (\(error))")
            return nil
        }
    }

    private static func reconciliation(counts: [String: Int], sources: [MusicSource]) -> StartupLibraryReconciliation {
        let knownSourceIDs = Set(sources.map(\.id))
        let deletedSourceIDs = Set(sources.lazy.filter(\.isDeleted).map(\.id))
        let staleSourceIDs = deletedSourceIDs.union(Set(counts.keys).subtracting(knownSourceIDs))
        return StartupLibraryReconciliation(
            sourceSongCounts: counts,
            staleSourceIDsWithSongs: Set(staleSourceIDs.filter { (counts[$0] ?? 0) > 0 })
        )
    }
}

#if os(iOS)
/// 在系统允许的后台时间内排完目录、播放会话、听书进度和电台记录。
@MainActor
private final class SceneWriteBackgroundAssertion {
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var expired = false

    func begin() {
        let started = UIApplication.shared.beginBackgroundTask(withName: "primuse.scene-writes") { [self] in
            MainActor.assumeIsolated { self.expire() }
        }
        // 到期回调在 begin 返回之前就来过: 这条断言当场放掉。
        if expired {
            if started != .invalid { UIApplication.shared.endBackgroundTask(started) }
            return
        }
        identifier = started
    }

    func expire() {
        expired = true
        end()
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

extension AppServices {
    /// inactive 也发生在回前台的途中。只在真正进后台时保护已入队的写入，
    /// 包括恢复中没生成新快照、但前一次保存还在写文件的情况。
    func holdBackgroundTimeUntilSceneWritesCommit() {
        let assertion = SceneWriteBackgroundAssertion()
        assertion.begin()
        let library = musicLibrary
        let session = playerService.playbackSessionPersistence
        let playback = Task.detached(priority: .utility) { session.drain() }
        let spoken = SpokenWordStore.shared
        let radio = RadioTitleHistoryStore.sharedIfLoaded?.localWrites
        let stations = radioStationsStore.stationWrites
        let played = radioStationsStore.playedWrites
        Task { @MainActor in
            defer { assertion.end() }
            async let progress: Void = spoken.finishSceneWrites()
            async let titles: Void? = radio?.finishPendingWrites()
            async let radioList: Void = stations.finishPendingWrites()
            async let playTimes: Void = played.finishPendingWrites()
            let committed = await library.commitQueuedCatalogWrites()
            if !committed { plog("catalog writes not fully committed before leaving the foreground") }
            if let failure = await playback.value.failureDescription {
                plog("Playback session persist failed: \(failure)")
            }
            _ = await (progress, titles, radioList, playTimes)
        }
    }
}
#endif
