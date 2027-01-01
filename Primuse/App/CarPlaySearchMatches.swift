#if os(iOS)
@preconcurrency import CarPlay
import Foundation
import Observation
import PrimuseKit
import UIKit

/// 车机键盘搜索和最近搜索共用的匹配结果(至多 100 首)。搜的是全部可见的歌(有声、环境音也在,`musicOnly: false`)。
///
/// 模型在内存里时与以前相同:持久搜索索引给 id,内存里的快照换成歌,索引不可用时逐首搜。不在时(C2)快照从曲库目录取
/// (`LibrarySearchCatalogSnapshot`,范围 `.visible`):同一套「只给扫描会挑中的歌、其余按 id 回查」,命中与名次
/// 与在内存里相同,不读整库数组。目录读不了、读失败时没有结果(搜索页说「没有结果」;与手机上搜索答不出时一样,
/// 见 P3-design 20o)。
@MainActor
enum CarPlaySearchMatches {
    nonisolated static let songLimit = 100

    static func songs(
        matching normalized: String, in library: MusicLibrary, index: LibrarySearchIndex = .shared
    ) async -> [Song] {
        let metadataRevisionKey = "\(library.visibleSongCollectionRevision):\(library.searchRevision)"
        guard let reader = library.readableCatalogReader else { return [] }
        let snapshot: LibrarySearchSongSnapshot
        do {
            snapshot = try await LibrarySearchCatalogSnapshot.make(
                reader: reader, query: normalized, matchKinds: LibrarySearchMatchKind.all, wantsAlbums: false,
                songLimit: songLimit, sourceTypes: library.searchSources?.typesByID ?? [:], scope: .visible
            )
        } catch {
            plog("🚗 CarPlay search from the catalog failed: \(error)")
            return []
        }
        guard !Task.isCancelled else { return [] }
        if let indexed = await index.search(
            query: normalized,
            snapshot: snapshot,
            albums: [],
            metadataRevisionKey: metadataRevisionKey,
            songLimit: songLimit,
            albumLimit: 0
        ) {
            return indexed.output.songResults.map(\.song)
        }
        guard !Task.isCancelled, !snapshot.songs.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            LibrarySearchWorker.compute(
                query: normalized,
                songs: snapshot.songs,
                albums: [],
                cache: LibrarySearchCache(),
                sourceTypes: snapshot.sourceTypes,
                includeMetadata: true,
                includeLyrics: false,
                songLimit: songLimit,
                albumLimit: 0
            ).songResults.map(\.song)
        }.value
    }
}

/// 车机键盘搜索问 Navidrome 与 Subsonic 服务器的那一半。开关、停用与离线的来源、每台限量、去掉已在资料库里的、喜欢的登记都走手机搜索页的
/// `ServerSongSearchService`,搜到的歌只在内存里,不写资料库。这里只管两件事:车机只问这两种来源;等多久。
/// 车机的搜索页每次输入只收一次结果,不能像手机那样先摆本地的、再慢慢补上服务器的,所以要等,而且只等一小会儿。
@MainActor
final class CarPlayServerSearch {
    /// 已经有本地结果时,最多让它们等这么久(含 `ServerSearchAvailabilityPolicy.debounce`)。
    static let waitBesideLocalMatches: Duration = .milliseconds(1_500)
    /// 本地一首都没有时多等一会儿。
    static let waitWithoutLocalMatches: Duration = .seconds(5)
    /// 服务器没答上来之后,这段时间里有本地结果的搜索不再等它:车开出家里的网络,每敲一个字都白等。
    static let pauseAfterNoAnswer: Duration = .seconds(30)

    private let clock = ContinuousClock()
    private var pausedUntil: ContinuousClock.Instant?

    static func sources(in sources: [MusicSource]) -> [MusicSource] {
        sources.filter { $0.type == .navidrome || $0.type == .subsonic }
    }

    /// `start` 用给它的服务发起这一次搜索。等到搜完、到时间或者取消为止;到时间时先回来的那几台的结果照给。
    func hits(
        besideLocalMatches: Bool, isOffline: Bool, wait: Duration? = nil,
        service: ServerSongSearchService = ServerSongSearchService(), start: (ServerSongSearchService) -> Void
    ) async -> [ServerSearchHit] {
        guard !isOffline else { return [] }
        if besideLocalMatches, let pausedUntil, clock.now < pausedUntil { return [] }
        defer { service.clear() }
        start(service)
        await Self.settle(
            service, within: wait ?? (besideLocalMatches ? Self.waitBesideLocalMatches : Self.waitWithoutLocalMatches)
        )
        guard !Task.isCancelled else { return [] }
        let isAnswered = service.hasCompletedQuery
            && (service.failedSourceCount == 0 || service.failedSourceCount < service.searchedSourceCount)
        pausedUntil = isAnswered || !service.hits.isEmpty ? nil : clock.now + Self.pauseAfterNoAnswer
        return service.hits
    }

    private static func settle(_ service: ServerSongSearchService, within wait: Duration) async {
        let (wake, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        withObservationTracking { _ = service.isSearching } onChange: { signal.finish() }
        guard service.isSearching else { return }
        let timer = Task {
            try? await Task.sleep(for: wait)
            signal.finish()
        }
        defer { timer.cancel() }
        for await _ in wake {}
    }
}

enum CarPlaySearchPresentationPolicy {
    static func shouldUseKeyboardSearch(
        supportsAudioSearchTemplate: Bool,
        limitedUserInterfaces: CPLimitableUserInterface
    ) -> Bool {
        supportsAudioSearchTemplate && !limitedUserInterfaces.contains(.keyboard)
    }
}

enum CarPlayKeyboardSearchItemPayload: Sendable, Equatable {
    case song(snapshotID: UUID, index: Int, songID: String)
    case recentQuery(String)
}

@MainActor
private final class CarPlayOnceHandler<Value> {
    private var handler: ((Value) -> Void)?

    init(_ handler: @escaping (Value) -> Void) {
        self.handler = handler
    }

    func invoke(_ value: Value) {
        guard let handler else { return }
        self.handler = nil
        handler(value)
    }
}

@MainActor
final class CarPlayKeyboardSearchCoordinator: NSObject {
    private enum DisplayedSnapshot {
        case empty
        case recentQueries([String])
        /// 前 `localCount` 首是资料库里的,后面是服务器搜到、不在资料库里的。
        case entries(snapshotID: UUID, entries: [Song], localCount: Int)
    }

    @MainActor private final class Session {
        let generation: Int
        weak var template: CPSearchTemplate?
        var searchTask: Task<Void, Never>?
        var pendingCompletion: CarPlayOnceHandler<[CPListItem]>?
        var displayedSnapshot: DisplayedSnapshot = .empty

        init(generation: Int, template: CPSearchTemplate) {
            self.generation = generation
            self.template = template
        }
    }

    static let recentQueryLimit = 12

    private let isConnected: @MainActor (Int) -> Bool
    private let recentQueries: @MainActor () -> [String]
    private let searchEntries: @MainActor (String) async -> [Song]
    private let allowsServerResults: @MainActor () -> Bool
    private let searchServer: @MainActor (_ query: String, _ besideLocalMatches: Bool) async -> [ServerSearchHit]
    private let makeEntryItem: @MainActor (Song, Int, CarPlayKeyboardSearchItemPayload) -> CPListItem
    private let makeServerItem: @MainActor (ServerSearchHit, Int, CarPlayKeyboardSearchItemPayload) -> CPListItem
    private let makeRecentQueryItem: @MainActor (String, CarPlayKeyboardSearchItemPayload) -> CPListItem
    private let maximumItemCount: @MainActor () -> Int
    private let debounceDuration: Duration
    private let onSelectEntry: @MainActor ([Song], Int) -> Void
    private let onSelectServerEntry: @MainActor ([Song], Int) -> Void
    private let onSelectRecentQuery: @MainActor (String) -> Void

    private var sessions: [ObjectIdentifier: Session] = [:]

    init(
        isConnected: @escaping @MainActor (Int) -> Bool,
        recentQueries: @escaping @MainActor () -> [String],
        searchEntries: @escaping @MainActor (String) async -> [Song],
        allowsServerResults: @escaping @MainActor () -> Bool = { false },
        searchServer: @escaping @MainActor (_ query: String, _ besideLocalMatches: Bool) async -> [ServerSearchHit] = { _, _ in [] },
        makeEntryItem: @escaping @MainActor (Song, Int, CarPlayKeyboardSearchItemPayload) -> CPListItem = CarPlayKeyboardSearchCoordinator.defaultEntryItem,
        makeServerItem: @escaping @MainActor (ServerSearchHit, Int, CarPlayKeyboardSearchItemPayload) -> CPListItem = CarPlayKeyboardSearchCoordinator.defaultServerItem,
        makeRecentQueryItem: @escaping @MainActor (String, CarPlayKeyboardSearchItemPayload) -> CPListItem = CarPlayKeyboardSearchCoordinator.defaultRecentQueryItem,
        maximumItemCount: @escaping @MainActor () -> Int = { min(CarPlaySearchMatches.songLimit, CPListTemplate.maximumItemCount) },
        debounceDuration: Duration = .milliseconds(120),
        onSelectEntry: @escaping @MainActor ([Song], Int) -> Void,
        onSelectServerEntry: @escaping @MainActor ([Song], Int) -> Void = { _, _ in },
        onSelectRecentQuery: @escaping @MainActor (String) -> Void
    ) {
        self.isConnected = isConnected
        self.recentQueries = recentQueries
        self.searchEntries = searchEntries
        self.allowsServerResults = allowsServerResults
        self.searchServer = searchServer
        self.makeEntryItem = makeEntryItem
        self.makeServerItem = makeServerItem
        self.makeRecentQueryItem = makeRecentQueryItem
        self.maximumItemCount = maximumItemCount
        self.debounceDuration = debounceDuration
        self.onSelectEntry = onSelectEntry
        self.onSelectServerEntry = onSelectServerEntry
        self.onSelectRecentQuery = onSelectRecentQuery
        super.init()
    }

    var activeSessionCount: Int { sessions.count }

    static func normalizedRecentQueries(_ raw: [String], limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(raw.count, limit))
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            guard !trimmed.isEmpty, seen.insert(key).inserted else { continue }
            result.append(trimmed)
            if result.count >= limit { break }
        }
        return result
    }

    static func defaultEntryItem(
        _ entry: Song,
        index _: Int,
        payload: CarPlayKeyboardSearchItemPayload
    ) -> CPListItem {
        let item = CPListItem(
            text: entry.title,
            detailText: entry.artistName ?? entry.albumTitle,
            image: CarPlayTemplateImages.placeholder("music.note")
        )
        item.userInfo = payload
        return item
    }

    static func defaultServerItem(
        _ hit: ServerSearchHit,
        index: Int,
        payload: CarPlayKeyboardSearchItemPayload
    ) -> CPListItem {
        let item = defaultEntryItem(hit.song, index: index, payload: payload)
        item.setDetailText(serverDetail(for: hit))
        return item
    }

    /// 与手机搜索页那一行相同,末尾写着来自哪台服务器。
    static func serverDetail(for hit: ServerSearchHit) -> String {
        [hit.song.artistName, hit.song.albumTitle, hit.sourceName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    static func defaultRecentQueryItem(
        _ query: String,
        payload: CarPlayKeyboardSearchItemPayload
    ) -> CPListItem {
        let item = CPListItem(
            text: query,
            detailText: nil,
            image: CarPlayTemplateImages.placeholder("magnifyingglass", artwork: false)
        )
        item.userInfo = payload
        return item
    }

    func makeSearchTemplate(generation: Int) -> CPSearchTemplate {
        let template = CPSearchTemplate()
        register(template, generation: generation)
        return template
    }

    func register(_ template: CPSearchTemplate, generation: Int) {
        pruneReleasedSessions()
        let id = ObjectIdentifier(template)
        if let existing = sessions.removeValue(forKey: id) {
            cancelAndFlush(existing)
        }
        template.delegate = self
        sessions[id] = Session(generation: generation, template: template)
    }

    func unregister(_ template: CPTemplate) {
        let id = ObjectIdentifier(template)
        guard let session = sessions.removeValue(forKey: id) else { return }
        cancelAndFlush(session)
        if let search = template as? CPSearchTemplate, search.delegate === self {
            search.delegate = nil
        }
    }

    func invalidateAll() {
        let activeSessions = Array(sessions.values)
        sessions.removeAll()
        for session in activeSessions {
            cancelAndFlush(session)
            if let search = session.template, search.delegate === self {
                search.delegate = nil
            }
        }
    }

    private func pruneReleasedSessions() {
        let staleIDs = sessions.compactMap { id, session in
            session.template == nil ? id : nil
        }
        for id in staleIDs {
            if let session = sessions.removeValue(forKey: id) {
                cancelAndFlush(session)
            }
        }
    }

    /// 排在本地结果后面的服务器结果。本地的已经摆满、此刻不让用键盘(车开起来了)时不问,问的途中变了也不摆。
    private func serverHits(matching query: String, after local: [Song]) async -> [ServerSearchHit] {
        guard local.count < maximumItemCount(), allowsServerResults() else { return [] }
        let hits = await searchServer(query, !local.isEmpty)
        guard allowsServerResults() else { return [] }
        var shown = Set(local.map(\.id))
        return hits.filter { shown.insert($0.song.id).inserted }
    }

    private func cancelAndFlush(_ session: Session) {
        session.searchTask?.cancel()
        session.searchTask = nil
        let pending = session.pendingCompletion
        session.pendingCompletion = nil
        session.displayedSnapshot = .empty
        pending?.invoke([])
    }
}

extension CarPlayKeyboardSearchCoordinator: CPSearchTemplateDelegate {
    func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        updatedSearchText searchText: String,
        completionHandler completion: @escaping ([CPListItem]) -> Void
    ) {
        let templateID = ObjectIdentifier(searchTemplate)
        guard let session = sessions[templateID],
              session.template === searchTemplate,
              isConnected(session.generation) else {
            completion([])
            return
        }

        cancelAndFlush(session)
        let normalized = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = max(0, maximumItemCount())
        if normalized.isEmpty {
            let queries = Self.normalizedRecentQueries(
                recentQueries(),
                limit: min(Self.recentQueryLimit, limit)
            )
            session.displayedSnapshot = .recentQueries(queries)
            let items = queries.map { query in
                makeRecentQueryItem(query, .recentQuery(query))
            }
            completion(items)
            return
        }

        let once = CarPlayOnceHandler(completion)
        session.pendingCompletion = once
        let delay = debounceDuration
        session.searchTask = Task { @MainActor [weak self, weak session] in
            defer { once.invoke([]) }
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, let session, !Task.isCancelled,
                  session.pendingCompletion === once,
                  self.isConnected(session.generation) else { return }

            let matches = await self.searchEntries(normalized)
            guard !Task.isCancelled, session.pendingCompletion === once,
                  self.isConnected(session.generation) else { return }
            let found = await self.serverHits(matching: normalized, after: matches)
            guard !Task.isCancelled, session.pendingCompletion === once else { return }
            session.searchTask = nil
            session.pendingCompletion = nil
            guard self.isConnected(session.generation), session.template != nil else { return }
            let maxItems = max(0, self.maximumItemCount())
            let local = Array(matches.prefix(maxItems))
            let remote = Array(found.prefix(maxItems - local.count))
            let snapshotID = UUID()
            var items = local.enumerated().map { index, entry in
                self.makeEntryItem(
                    entry,
                    index,
                    .song(snapshotID: snapshotID, index: index, songID: entry.id)
                )
            }
            items += remote.enumerated().map { offset, hit in
                let index = local.count + offset
                return self.makeServerItem(
                    hit, index, .song(snapshotID: snapshotID, index: index, songID: hit.song.id)
                )
            }
            session.displayedSnapshot = .entries(
                snapshotID: snapshotID, entries: local + remote.map(\.song), localCount: local.count
            )
            once.invoke(items)
        }
    }

    func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        selectedResult item: CPListItem,
        completionHandler completion: @escaping () -> Void
    ) {
        defer { completion() }
        let templateID = ObjectIdentifier(searchTemplate)
        guard let session = sessions[templateID],
              session.template === searchTemplate,
              isConnected(session.generation),
              let payload = item.userInfo as? CarPlayKeyboardSearchItemPayload else {
            return
        }

        switch payload {
        case .song(let snapshotID, let index, let songID):
            guard case .entries(let displayedID, let entries, let localCount) = session.displayedSnapshot,
                  displayedID == snapshotID else {
                return
            }
            guard entries.indices.contains(index), entries[index].id == songID else { return }
            // 与手机搜索页相同:本地的只排本地的,服务器搜到的只排服务器搜到的,不混成一个队列。
            if index < localCount {
                onSelectEntry(Array(entries[..<localCount]), index)
            } else {
                onSelectServerEntry(Array(entries[localCount...]), index - localCount)
            }
        case .recentQuery(let query):
            guard case .recentQueries(let queries) = session.displayedSnapshot,
                  queries.contains(query) else {
                return
            }
            onSelectRecentQuery(query)
        }
    }
}

extension CarPlaySceneDelegate: CPSessionConfigurationDelegate {
    func sessionConfiguration(
        _ sessionConfiguration: CPSessionConfiguration,
        limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface
    ) {
        guard self.sessionConfiguration === sessionConfiguration else { return }
        self.limitedUserInterfaces = limitedUserInterfaces
    }
}

extension CarPlaySceneDelegate {
    func currentLimitedUserInterfaces() -> CPLimitableUserInterface {
        limitedUserInterfaces.union(sessionConfiguration?.limitedUserInterfaces ?? [])
    }

    func shouldUseKeyboardSearch(supportsAudioSearchTemplate: Bool) -> Bool {
        CarPlaySearchPresentationPolicy.shouldUseKeyboardSearch(
            supportsAudioSearchTemplate: supportsAudioSearchTemplate,
            limitedUserInterfaces: currentLimitedUserInterfaces()
        )
    }

    func pushSearchTemplate() {
        if #available(iOS 27.0, *),
           shouldUseKeyboardSearch(supportsAudioSearchTemplate: true) {
            pushKeyboardSearchTemplate()
            return
        }
        pushRecentSearchesTemplate()
    }

    private func pushRecentSearchesTemplate() {
        let template = CPListTemplate(title: String(localized: "recent_searches"), sections: searchSections())
        template.userInfo = "carplay.search"
        safePush(template, label: "Search")
    }

    @available(iOS 27.0, *)
    private func pushKeyboardSearchTemplate() {
        guard interfaceController != nil,
              !navigationTransitionInFlight,
              !isNowPlayingTransitionInFlight else {
            return
        }
        let coordinator = resolvedKeyboardSearchCoordinator()
        let template = coordinator.makeSearchTemplate(generation: connectionGeneration)
        safePush(template, label: "Search")
    }

    private func resolvedKeyboardSearchCoordinator() -> CarPlayKeyboardSearchCoordinator {
        if let existing = keyboardSearchCoordinator {
            return existing
        }
        let serverSearch = CarPlayServerSearch()
        let coordinator = CarPlayKeyboardSearchCoordinator(
            isConnected: { [weak self] generation in
                self?.isConnected(generation: generation) ?? false
            },
            recentQueries: {
                UserDefaults.standard.stringArray(forKey: CloudKVSKey.recentSearches) ?? []
            },
            searchEntries: { query in
                await CarPlaySearchMatches.songs(matching: query, in: AppServices.shared.musicLibrary)
            },
            allowsServerResults: { [weak self] in
                self?.shouldUseKeyboardSearch(supportsAudioSearchTemplate: true) ?? false
            },
            searchServer: { query, besideLocalMatches in
                let services = AppServices.shared
                return await serverSearch.hits(
                    besideLocalMatches: besideLocalMatches, isOffline: NetworkMonitor.shared.isUnsatisfied
                ) { service in
                    service.search(
                        query: query,
                        sources: CarPlayServerSearch.sources(in: services.sourcesStore.sources),
                        disabledSourceIDs: services.musicLibrary.disabledSourceIDs,
                        library: services.musicLibrary,
                        sourceManager: services.sourceManager
                    )
                }
            },
            makeEntryItem: { [weak self] song, index, payload in
                guard let self else {
                    return CarPlayKeyboardSearchCoordinator.defaultEntryItem(song, index: index, payload: payload)
                }
                let item = self.songRowItem(song, title: song.title,
                                            loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: index))
                item.userInfo = payload
                return item
            },
            makeServerItem: { [weak self] hit, index, payload in
                guard let self else {
                    return CarPlayKeyboardSearchCoordinator.defaultServerItem(hit, index: index, payload: payload)
                }
                let item = self.songRowItem(hit.song, title: hit.song.title,
                                            loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: index))
                item.setDetailText(CarPlayKeyboardSearchCoordinator.serverDetail(for: hit))
                item.userInfo = payload
                return item
            },
            onSelectEntry: { [weak self] songs, index in self?.play(queue: songs, startAt: index) },
            onSelectServerEntry: { [weak self] songs, index in
                // 与手机搜索页点服务器结果相同:登记喜欢用的对应关系(只在内存里),再按选中的这一首起播。
                let services = AppServices.shared
                services.musicLibrary.searchFavorites.register(songs, sources: services.sourcesStore)
                self?.play(queue: songs, startAt: index)
            },
            onSelectRecentQuery: { [weak self] query in
                self?.pushSearchResults(for: query)
            }
        )
        keyboardSearchCoordinator = coordinator
        return coordinator
    }

    func handleSearchTemplateDisappeared(_ template: CPTemplate) {
        guard template is CPSearchTemplate,
              let coordinator = keyboardSearchCoordinator else { return }
        let remainsInStack = interfaceController?.templates.contains { $0 === template } ?? false
        guard !remainsInStack else { return }
        coordinator.unregister(template)
    }

    func searchSections() -> [CPListSection] {
        let recentQueries = UserDefaults.standard
            .stringArray(forKey: CloudKVSKey.recentSearches) ?? []
        let queries = CarPlayKeyboardSearchCoordinator.normalizedRecentQueries(
            recentQueries, limit: min(CarPlayKeyboardSearchCoordinator.recentQueryLimit, CPListTemplate.maximumItemCount)
        )
        let items = queries.map { query -> CPListItem in
            let item = CPListItem(
                text: query,
                detailText: nil,
                image: CarPlayTemplateImages.placeholder("magnifyingglass", artwork: false)
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.pushSearchResults(for: query)
                    completion()
                }
            }
            return item
        }

        let sectionItems: [CPListItem]
        if items.isEmpty {
            let empty = CPListItem(
                text: String(localized: "recent_searches"),
                detailText: String(localized: "carplay_search_no_results"),
                image: CarPlayTemplateImages.placeholder("iphone", artwork: false)
            )
            empty.isEnabled = false
            sectionItems = [empty]
        } else {
            sectionItems = items
        }

        return [CPListSection(items: sectionItems)]
    }

    func pushSearchResults(for query: String) {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let template = CPListTemplate(title: query, sections: [])
        // 先推一页空表再在后台搜:大曲库第一次搜要几秒,这期间说「搜索中」,搜完是空的才说没有结果。
        template.emptyViewTitleVariants = [
            normalized.isEmpty
                ? String(localized: "carplay_search_no_results")
                : String(localized: "searching"),
        ]
        safePush(template, label: "SearchResults")
        guard !normalized.isEmpty else { return }
        let generation = connectionGeneration
        Task { @MainActor [weak self, weak template] in
            guard let self else { return }
            let matches = await CarPlaySearchMatches.songs(matching: normalized, in: AppServices.shared.musicLibrary)
            guard self.connectionGeneration == generation,
                  self.interfaceController != nil,
                  let template else { return }
            template.emptyViewTitleVariants = [String(localized: "carplay_search_no_results")]
            let items = matches.prefix(CPListTemplate.maximumItemCount).enumerated().map { index, song -> CPListItem in
                self.songItem(
                    song,
                    ordinal: index + 1,
                    queueProvider: { (matches, index) },
                    loadsArtwork: CarPlayArtworkLoadPolicy.shouldLoad(index: index)
                )
            }
            template.updateSections([CPListSection(items: items)])
        }
    }
}
#endif
