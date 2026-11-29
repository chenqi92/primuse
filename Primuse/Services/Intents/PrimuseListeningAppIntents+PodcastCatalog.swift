import Foundation
import PrimuseKit

/// SiriKit `resolvePodcast` 的分流结果:命中播客计划、转去电台解析,或明确无匹配。
enum SiriPodcastPlayResolution: Equatable {
    case podcast(PodcastIntentPlan)
    case tryRadio
    case none
}

/// Siri 与快捷指令的播客起播计划(`podcastPlanForIntent`、`podcastPlanForInProgressEpisode`、
/// `PlayMediaIntentHandler.resolvePodcast`)在歌曲模型不在内存里时从曲库目录答(U13):
/// - 点名或选定一档本机节目:从目录取这档节目可见可播的单集(`podcastShowRowids`),按 `SpokenWordBookGrouping` 与
///   `LocalPodcastPlayback` 排出与内存路径一模一样的起播队列;
/// - 未点名的「播放播客」:先看 `SpokenWordStore` 里有没有可能排在订阅单集前面的未听完本机条目;没有就直接用订阅单集,
///   有就在一个目录读事务里查 `visiblePodcastShowPlacements`,再为胜出的本机节目拼队列;
/// - 目录此刻答不了(无目录、读失败)且请求可能涉及本机播客时,走有界 `.userAction` 占用把歌曲模型装回来算,不把答不了当成「没有播客」。
@MainActor
extension AppServices {
    /// 目录答不了时 Siri 起播占用歌曲模型的最长等待时间;测试可调短。
    nonisolated(unsafe) static var siriPodcastHoldTimeout: Duration = .seconds(8)
    /// 起播前等曲库可用与目录可读的预算。
    nonisolated(unsafe) static var siriPodcastCatalogWaitTimeout: Duration = .seconds(8)

    #if DEBUG
    /// 测试开关:模拟曲库目录此刻无法回答播客起播查询。
    nonisolated(unsafe) static var siriPodcastCatalogRefusesForTesting = false
    #endif

    private enum CatalogAnswer<Value> {
        case answered(Value)
        case unavailable
    }

    /// 起播时用的播客节目单:模型不在内存里时先问目录(不装模型);只有目录答不了、且这次请求可能落在本机节目上时才占用一次模型。
    func siriPodcastCatalogForPlayback(
        query: String? = nil,
        identifiers: [String] = [],
        suggestsShows: Bool = false
    ) async -> [SiriPodcastShow] {
        await Self.siriPodcastCatalogForPlayback(
            query: query,
            identifiers: identifiers,
            suggestsShows: suggestsShows,
            library: musicLibrary,
            podcastStore: .shared,
            progress: .shared
        )
    }

    static func siriPodcastCatalogForPlayback(
        query: String? = nil,
        identifiers: [String] = [],
        suggestsShows: Bool = false,
        library: MusicLibrary,
        podcastStore: PodcastStore = .shared,
        progress: SpokenWordStore = .shared
    ) async -> [SiriPodcastShow] {
        let subscriptions = await siriPodcastShowsWhenLoaded(store: podcastStore)
        if library.isReady {
            return siriPodcastCatalog(subscriptions: subscriptions, library: library)
        }
        func needsUnnamedLookup() -> Bool {
            let lastSubscription = latestUnfinishedSubscriptionDate(podcastStore: podcastStore, progress: progress)
            if suggestsShows, lastSubscription == nil, subscriptions.count < SiriListeningCatalog.podcastShowLimit {
                return true
            }
            return SiriPodcastShow.mayHaveNewerLibraryProgress(
                than: lastSubscription,
                positions: progress.positions,
                updatedAt: { $0.updatedAt },
                isFinished: progress.isFinished(songID:)
            )
        }
        guard SiriPodcastShow.needsLibrary(
            subscriptions: subscriptions,
            query: query,
            identifiers: identifiers,
            needsUnnamedLookup: needsUnnamedLookup()
        ) else {
            return SiriPodcastShow.catalog(subscriptions: subscriptions, libraryEpisodes: [], libraryShowCount: 0) { _ in nil }
        }
        let deadline = ContinuousClock.now + siriPodcastCatalogWaitTimeout
        _ = await library.whenUsable(timeout: siriPodcastCatalogWaitTimeout)
        await waitForReadableCatalog(library, until: deadline)
        if library.isReady {
            return siriPodcastCatalog(subscriptions: subscriptions, library: library)
        }
        #if DEBUG
        let refuses = siriPodcastCatalogRefusesForTesting
        #else
        let refuses = false
        #endif
        if !refuses, let answer = await siriPodcastCatalogOutsideTheModel(subscriptions: subscriptions, library: library) {
            return answer.shows
        }
        if let hold = await SongModelArrayRead.hold(library, reason: .userAction, timeout: siriPodcastHoldTimeout) {
            defer { hold.end() }
            plog("🎙️ Siri podcast catalog: catalog could not answer; answered under a hold")
            return siriPodcastCatalog(subscriptions: subscriptions, library: library)
        }
        return SiriPodcastShow.catalog(subscriptions: subscriptions, libraryEpisodes: [], libraryShowCount: 0) { _ in nil }
    }

    /// 同 `podcastPlanForIntent(showID:)`:模型不在内存里时从曲库目录取本机节目的单集,答不了才走有界占用。
    func podcastPlanForIntentAnswering(showID: String) async -> PodcastIntentPlan? {
        await Self.podcastPlanForIntentAnswering(
            showID: showID,
            library: musicLibrary,
            podcastStore: .shared,
            progress: .shared,
            settingsStore: .shared
        )
    }

    static func podcastPlanForIntentAnswering(
        showID: String,
        library: MusicLibrary,
        podcastStore: PodcastStore = .shared,
        progress: SpokenWordStore = .shared,
        settingsStore: LocalPodcastShowSettingsStore = .shared
    ) async -> PodcastIntentPlan? {
        guard let localShowID = SiriPodcastShow.libraryID(for: showID) else {
            _ = await siriPodcastShowsWhenLoaded(store: podcastStore)
            return subscriptionPodcastPlan(showID: showID, podcastStore: podcastStore, progress: progress)
        }
        if library.isReady {
            return libraryPodcastPlan(
                showID: localShowID, in: library, progress: progress, settingsStore: settingsStore
            )
        }
        let deadline = ContinuousClock.now + siriPodcastCatalogWaitTimeout
        _ = await library.whenUsable(timeout: siriPodcastCatalogWaitTimeout)
        await waitForReadableCatalog(library, until: deadline)
        if library.isReady {
            return libraryPodcastPlan(
                showID: localShowID, in: library, progress: progress, settingsStore: settingsStore
            )
        }
        switch await libraryPodcastPlanOutsideTheModel(
            showID: localShowID, from: nil, in: library, progress: progress, settingsStore: settingsStore
        ) {
        case .answered(let plan):
            return plan
        case .unavailable:
            guard let hold = await SongModelArrayRead.hold(
                library, reason: .userAction, timeout: siriPodcastHoldTimeout
            ) else { return nil }
            defer { hold.end() }
            plog("🎙️ Siri podcast show plan: catalog could not answer; answered under a hold")
            return libraryPodcastPlan(
                showID: localShowID, in: library, progress: progress, settingsStore: settingsStore
            )
        }
    }

    /// 同 `podcastPlanForInProgressEpisode()`:模型不在内存里时从曲库目录判断最近在听的单集并拼队列,答不了才走有界占用。
    func podcastPlanForInProgressEpisodeAnswering() async -> PodcastIntentPlan? {
        await Self.podcastPlanForInProgressEpisodeAnswering(
            library: musicLibrary,
            podcastStore: .shared,
            progress: .shared,
            settingsStore: .shared
        )
    }

    static func podcastPlanForInProgressEpisodeAnswering(
        library: MusicLibrary,
        podcastStore: PodcastStore = .shared,
        progress: SpokenWordStore = .shared,
        settingsStore: LocalPodcastShowSettingsStore = .shared
    ) async -> PodcastIntentPlan? {
        _ = await siriPodcastShowsWhenLoaded(store: podcastStore)
        if library.isReady {
            return podcastPlanForInProgressEpisode(
                in: library, podcastStore: podcastStore, progress: progress, settingsStore: settingsStore
            )
        }
        // 按 `PodcastResumeItem.recent` 同一套先后排未听完的进度记录:排在第一个订阅单集前面的本机条目才可能胜出。
        let ordered = progress.positions
            .filter { !progress.isFinished(songID: $0.key) }
            .sorted {
                if $0.value.updatedAt != $1.value.updatedAt { return $0.value.updatedAt > $1.value.updatedAt }
                let lhsIsFeed = PodcastIdentity.isEpisodeID($0.key)
                if lhsIsFeed != PodcastIdentity.isEpisodeID($1.key) { return lhsIsFeed }
                return $0.key < $1.key
            }

        var winningSubscription: (episode: PodcastEpisode, show: PodcastShow)?
        var candidateLocalIDs: [String] = []
        for (id, _) in ordered {
            if PodcastIdentity.isEpisodeID(id) {
                if let found = podcastStore.episode(id: id),
                   !episodeState(found.episode, podcastStore: podcastStore, progress: progress).isFinished {
                    winningSubscription = found
                    break
                }
            } else {
                candidateLocalIDs.append(id)
            }
        }
        let subscriptionFallback = { () -> PodcastIntentPlan? in
            guard let winningSubscription else { return nil }
            return Self.podcastPlan(
                episode: winningSubscription.episode,
                in: podcastStore.episodes(forShowID: winningSubscription.show.id),
                showTitle: winningSubscription.show.title,
                podcastStore: podcastStore,
                progress: progress
            )
        }
        guard !candidateLocalIDs.isEmpty else {
            return subscriptionFallback()
        }

        let deadline = ContinuousClock.now + siriPodcastCatalogWaitTimeout
        _ = await library.whenUsable(timeout: siriPodcastCatalogWaitTimeout)
        await waitForReadableCatalog(library, until: deadline)
        if library.isReady {
            return podcastPlanForInProgressEpisode(
                in: library, podcastStore: podcastStore, progress: progress, settingsStore: settingsStore
            )
        }
        switch await inProgressLibraryPodcastPlanOutsideTheModel(
            candidateIDs: candidateLocalIDs, in: library, progress: progress, settingsStore: settingsStore
        ) {
        case .answered(let localPlan?):
            return localPlan
        case .answered(nil):
            return subscriptionFallback()
        case .unavailable:
            if let hold = await SongModelArrayRead.hold(
                library, reason: .userAction, timeout: siriPodcastHoldTimeout
            ) {
                defer { hold.end() }
                plog("🎙️ Siri in-progress podcast: catalog could not answer; answered under a hold")
                return podcastPlanForInProgressEpisode(
                    in: library, podcastStore: podcastStore, progress: progress, settingsStore: settingsStore
                )
            }
            return subscriptionFallback()
        }
    }

    /// SiriKit `INPlayMedia` 的播客分流(`resolvePodcast`):无名字续播在听的那一集,有名字或 id 按节目单匹配,否则转电台强匹配。
    func resolveSiriPodcastForPlay(
        query: String?,
        identifiers: [String],
        radioItems: [SiriNamedMediaItem]
    ) async -> SiriPodcastPlayResolution {
        await Self.resolveSiriPodcastForPlay(
            query: query,
            identifiers: identifiers,
            library: musicLibrary,
            podcastStore: .shared,
            progress: .shared,
            settingsStore: .shared,
            radioItems: radioItems
        )
    }

    static func resolveSiriPodcastForPlay(
        query: String?,
        identifiers: [String],
        library: MusicLibrary,
        podcastStore: PodcastStore = .shared,
        progress: SpokenWordStore = .shared,
        settingsStore: LocalPodcastShowSettingsStore = .shared,
        radioItems: [SiriNamedMediaItem]
    ) async -> SiriPodcastPlayResolution {
        if identifiers.isEmpty, query == nil {
            guard let plan = await podcastPlanForInProgressEpisodeAnswering(
                library: library, podcastStore: podcastStore, progress: progress, settingsStore: settingsStore
            ) else { return .none }
            return .podcast(plan)
        }
        if !SiriRequestNeeds.allRadio(identifiers) {
            let shows = await siriPodcastCatalogForPlayback(
                query: query, identifiers: identifiers, suggestsShows: false,
                library: library, podcastStore: podcastStore, progress: progress
            )
            if let resolved = SiriNamedMediaResolver.resolve(
                query: query,
                selectedItemIDs: identifiers,
                namespace: "podcastshow",
                items: SiriPodcastShow.namedItems(shows, query: query, identifiers: identifiers)
            ) {
                guard let plan = await podcastPlanForIntentAnswering(
                    showID: resolved.selected.id, library: library, podcastStore: podcastStore,
                    progress: progress, settingsStore: settingsStore
                ) else { return .none }
                return .podcast(plan)
            }
        }
        if identifiers.isEmpty,
           SiriNamedMediaResolver.resolve(query: query, namespace: "radio", items: radioItems)?
               .isStrongMatch != true {
            return .none
        }
        return .tryRadio
    }

    // MARK: - Catalog & In-Memory Helpers

    private static func episodeState(
        _ episode: PodcastEpisode,
        podcastStore: PodcastStore,
        progress: SpokenWordStore
    ) -> PodcastEpisodeState {
        let markedPlayed = podcastStore.show(id: episode.showID)?.isMarkedPlayed(episode) ?? false
        let finished = progress.isFinished(songID: episode.id) || markedPlayed
        return PodcastEpisodeState(
            position: finished ? nil : progress.position(forSongID: episode.id)?.position,
            isFinished: finished,
            isDownloaded: PodcastDownloadStore.shared.isDownloaded(episode.id)
        )
    }

    private static func latestUnfinishedSubscriptionDate(
        podcastStore: PodcastStore,
        progress: SpokenWordStore
    ) -> Date? {
        progress.positions
            .filter { PodcastIdentity.isEpisodeID($0.key) }
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .first { id, _ in
                guard let found = podcastStore.episode(id: id) else { return false }
                return !episodeState(found.episode, podcastStore: podcastStore, progress: progress).isFinished
            }?.value.updatedAt
    }

    static func subscriptionPodcastPlan(
        showID: String,
        podcastStore: PodcastStore,
        progress: SpokenWordStore = .shared
    ) -> PodcastIntentPlan? {
        guard let show = podcastStore.show(id: showID) else { return nil }
        let episodes = podcastStore.episodes(forShowID: showID)
        guard let target = PodcastEpisodeListPolicy.resumeTarget(
            in: episodes,
            isSerial: show.isSerial,
            state: { episodeState($0, podcastStore: podcastStore, progress: progress) }
        ) else { return nil }
        return podcastPlan(
            episode: target, in: episodes, showTitle: show.title, podcastStore: podcastStore, progress: progress
        )
    }

    static func podcastPlan(
        episode: PodcastEpisode,
        in episodes: [PodcastEpisode],
        showTitle: String,
        podcastStore: PodcastStore,
        progress: SpokenWordStore = .shared
    ) -> PodcastIntentPlan {
        let continuing = Array(PodcastEpisodeListPolicy.continuation(
            from: episode.id,
            in: episodes,
            state: { episodeState($0, podcastStore: podcastStore, progress: progress) }
        ).dropFirst())
        return PodcastIntentPlan(
            playback: .subscription(episode, continuing: continuing),
            episodeTitle: episode.title,
            showTitle: showTitle
        )
    }

    static func libraryPodcastPlan(
        showID: String,
        from episodeID: String? = nil,
        in library: MusicLibrary,
        progress: SpokenWordStore = .shared,
        settingsStore: LocalPodcastShowSettingsStore = .shared
    ) -> PodcastIntentPlan? {
        // crash-pattern: allow legacy-library-api 模型在内存里(或刚在占用下装回来)时才走这里
        let songs = library.localPodcastSongs.filter { $0.isPlayable && library.localPodcastBookIDs[$0.id] == showID }
        return makeLibraryPodcastPlan(
            showID: showID, from: episodeID, songs: songs, progress: progress, settingsStore: settingsStore
        )
    }

    static func podcastPlanForInProgressEpisode(
        in library: MusicLibrary,
        podcastStore: PodcastStore = .shared,
        progress: SpokenWordStore = .shared,
        settingsStore: LocalPodcastShowSettingsStore = .shared
    ) -> PodcastIntentPlan? {
        let recent = PodcastResumeItem.recent(in: library, limit: 1, progress: progress) { id in
            guard let found = podcastStore.episode(id: id),
                  !episodeState(found.episode, podcastStore: podcastStore, progress: progress).isFinished else {
                return nil
            }
            return found
        }
        guard let item = recent.first else { return nil }
        switch item.source {
        case .library(let song, let showID, _):
            return libraryPodcastPlan(
                showID: showID, from: song.id, in: library, progress: progress, settingsStore: settingsStore
            )
        case .subscription(let episode, let show):
            return podcastPlan(
                episode: episode,
                in: podcastStore.episodes(forShowID: show.id),
                showTitle: show.title,
                podcastStore: podcastStore,
                progress: progress
            )
        }
    }

    private static func makeLibraryPodcastPlan(
        showID: String,
        from episodeID: String?,
        songs: [Song],
        progress: SpokenWordStore,
        settingsStore: LocalPodcastShowSettingsStore
    ) -> PodcastIntentPlan? {
        guard !songs.isEmpty else { return nil }
        let items = songs.map { SpokenWordBookSupport.item(for: $0, store: progress) }
        let books = SpokenWordBookGrouping.books(from: items)
        guard let book = books.first(where: { $0.id == showID }) ?? books.first else { return nil }
        let settings = settingsStore.settings(for: showID)
        let queue = LocalPodcastPlayback.queue(for: book, songs: songs, from: episodeID, settings: settings)
        guard let first = queue.first else { return nil }
        return PodcastIntentPlan(playback: .library(queue), episodeTitle: first.title, showTitle: book.title)
    }

    private static func settledPodcastCatalog(in library: MusicLibrary) async -> LibraryCatalog? {
        #if DEBUG
        if siriPodcastCatalogRefusesForTesting { return nil }
        #endif
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        let writes = host.pendingWrites
        if writes.pendingCount > 0 {
            _ = await writes.waitUntilAcknowledged(through: writes.lastSequence, timeout: .seconds(2))
        }
        guard host.revisions.isReadable else { return nil }
        return host.songLookup()?.catalog ?? host.mirror.readableCatalog
    }

    nonisolated private static func materializeShowSongs(
        showID: String,
        in read: LibraryCatalogVersionRead
    ) throws -> [Song] {
        let rowids = try read.podcastShowRowids(showID: showID, playableOnly: true)
        guard !rowids.isEmpty else { return [] }
        var songs: [Song] = []
        songs.reserveCapacity(rowids.count)
        var start = rowids.startIndex
        while start < rowids.endIndex {
            let end = rowids.index(
                start, offsetBy: LibraryScale.maxMaterializedRows, limitedBy: rowids.endIndex
            ) ?? rowids.endIndex
            songs.append(contentsOf: try read.songs(rowids: rowids[start..<end]))
            start = end
        }
        return songs
    }

    private static func libraryPodcastPlanOutsideTheModel(
        showID: String,
        from episodeID: String?,
        in library: MusicLibrary,
        progress: SpokenWordStore,
        settingsStore: LocalPodcastShowSettingsStore
    ) async -> CatalogAnswer<PodcastIntentPlan?> {
        guard let catalog = await settledPodcastCatalog(in: library) else { return .unavailable }
        let fetched = await Task.detached(priority: .userInitiated) {
            Result { try catalog.readingOneVersion { try Self.materializeShowSongs(showID: showID, in: $0) }.value }
        }.value
        let rawSongs: [Song]
        switch fetched {
        case .success(let songs):
            rawSongs = songs
        case .failure(let error):
            plog("🎙️ Siri podcast show plan: catalog read failed (\(error))")
            return .unavailable
        }
        let disabled = library.disabledPlaybackSourceIDs
        let songs = rawSongs.compactMap { song -> Song? in
            guard !disabled.contains(song.sourceID), song.isPlayable else { return nil }
            return library.admittedOutsideTheModel(song)
        }
        return .answered(makeLibraryPodcastPlan(
            showID: showID, from: episodeID, songs: songs, progress: progress, settingsStore: settingsStore
        ))
    }

    private static func inProgressLibraryPodcastPlanOutsideTheModel(
        candidateIDs: [String],
        in library: MusicLibrary,
        progress: SpokenWordStore,
        settingsStore: LocalPodcastShowSettingsStore
    ) async -> CatalogAnswer<PodcastIntentPlan?> {
        guard let catalog = await settledPodcastCatalog(in: library) else { return .unavailable }
        let archivedIDs = progress.archivedBookIDs
        let fetched = await Task.detached(priority: .userInitiated) {
            Result {
                try catalog.readingOneVersion { read -> [(episodeID: String, showID: String, songs: [Song])] in
                    let placements = try read.visiblePodcastShowPlacements(songIDs: candidateIDs, playableOnly: true)
                    var showSongsCache: [String: [Song]] = [:]
                    var candidates: [(String, String, [Song])] = []
                    for id in candidateIDs {
                        guard let placement = placements[id], !archivedIDs.contains(placement.showID) else { continue }
                        let songs: [Song]
                        if let cached = showSongsCache[placement.showID] {
                            songs = cached
                        } else {
                            let loaded = try Self.materializeShowSongs(showID: placement.showID, in: read)
                            showSongsCache[placement.showID] = loaded
                            songs = loaded
                        }
                        candidates.append((id, placement.showID, songs))
                    }
                    return candidates
                }.value
            }
        }.value
        let resolvedCandidates: [(episodeID: String, showID: String, songs: [Song])]
        switch fetched {
        case .success(let list):
            resolvedCandidates = list
        case .failure(let error):
            plog("🎙️ Siri in-progress podcast: catalog read failed (\(error))")
            return .unavailable
        }
        let disabled = library.disabledPlaybackSourceIDs
        for candidate in resolvedCandidates {
            let admitted = candidate.songs.compactMap { song -> Song? in
                guard !disabled.contains(song.sourceID), song.isPlayable else { return nil }
                return library.admittedOutsideTheModel(song)
            }
            guard admitted.contains(where: { $0.id == candidate.episodeID }) else { continue }
            return .answered(makeLibraryPodcastPlan(
                showID: candidate.showID,
                from: candidate.episodeID,
                songs: admitted,
                progress: progress,
                settingsStore: settingsStore
            ))
        }
        return .answered(nil)
    }
}
