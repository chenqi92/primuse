#if os(tvOS)
import Foundation
import Intents
import PrimuseKit

/// 交给 Siri 的电台、播客节目与有声书名(`INVocabulary`)。
///
/// 书名从曲库目录里已经分好的书(`book` + `songBook`)在主线程外读,不解码整库歌曲、不重新分组;本机播客也按节目取名。
/// 启动、资料库就绪、每次回到前台
/// 都会要一次:请求先等一会儿合并,曲库这两类内容、听书进度、订阅和电台都没变就不再读、不再登记。
/// 以前每次都在主线程上整库读歌、分书,有声书多的库每次进 App 都要卡一秒多。
@MainActor
final class TVSiriVocabularyRefresher {
    private struct Inputs: Equatable {
        let spokenWordRevision: UInt64
        let localPodcastRevision: UInt64
        let progressRevision: Int
        let subscriptionIDs: [String]
        let stationNames: [String]
    }

    private struct StandaloneShowInputs: Equatable {
        let subscriptionIDs: [String]
        let stationNames: [String]
    }

    struct Lists: Sendable {
        let books: [String]
        let shows: [String]
    }

    typealias Publisher = @MainActor (_ shows: [String], _ books: [String]?) -> Void
    typealias CatalogReader = @Sendable (
        LibraryCatalogReader,
        [String: SpokenWordBookProgressIndex.Progress],
        [PodcastShow]
    ) async -> Lists?

    /// 启动、就绪、回到前台挨得很近,等这一会儿合成一次读;也让开刚到前台最忙的那几秒。
    private nonisolated static let defaultSettleDelay: Duration = .seconds(3)
    private nonisolated static let titleLimit = 50

    private let settleDelay: Duration
    private let isAuthorized: @MainActor () -> Bool
    private let catalogReaderProvider: @MainActor (TVStore) -> LibraryCatalogReader?
    private let readCatalog: CatalogReader
    private let publish: Publisher

    private var applied: Inputs?
    private var appliedStandaloneShows: StandaloneShowInputs?
    private var pending: Inputs?
    private var task: Task<Void, Never>?

    nonisolated init() {
        self.settleDelay = Self.defaultSettleDelay
        self.isAuthorized = { TVSiriAuthorizationRuntime.isAuthorized }
        self.catalogReaderProvider = { $0.readableCatalogReader }
        self.readCatalog = Self.read
        self.publish = Self.defaultPublish
    }

    init(
        settleDelay: Duration = TVSiriVocabularyRefresher.defaultSettleDelay,
        isAuthorized: @escaping @MainActor () -> Bool = { TVSiriAuthorizationRuntime.isAuthorized },
        catalogReaderProvider: @escaping @MainActor (TVStore) -> LibraryCatalogReader? = { $0.readableCatalogReader },
        readCatalog: @escaping CatalogReader = TVSiriVocabularyRefresher.read,
        publish: @escaping Publisher = TVSiriVocabularyRefresher.defaultPublish
    ) {
        self.settleDelay = settleDelay
        self.isAuthorized = isAuthorized
        self.catalogReaderProvider = catalogReaderProvider
        self.readCatalog = readCatalog
        self.publish = publish
    }

    private nonisolated static func defaultPublish(shows: [String], books: [String]?) {
        let vocabulary = INVocabulary.shared()
        vocabulary.setVocabularyStrings(NSOrderedSet(array: shows), of: .mediaShowTitle)
        if let books {
            vocabulary.setVocabularyStrings(NSOrderedSet(array: books), of: .mediaAudiobookTitle)
        }
    }

    func refresh(store: TVStore, subscriptions overrideSubscriptions: [PodcastShow]? = nil) {
        guard isAuthorized() else { return }
        let library = store.library
        let progressStore = SpokenWordStore.shared
        let stations = SiriRadioStationCatalog.appShortcutStations(
            from: store.radioStations,
            enabledSourceIDs: Set(store.sourcesStore.sources.lazy.filter(\.isEnabled).map(\.id))
        ).map(\.name)
        let subscriptions = overrideSubscriptions ?? PodcastStore.shared.shows
        let inputs = Inputs(
            spokenWordRevision: library.spokenWordContentRevision,
            localPodcastRevision: library.localPodcastContentRevision,
            progressRevision: progressStore.revision,
            subscriptionIDs: subscriptions.map(\.id),
            stationNames: stations
        )
        guard inputs != applied, task == nil || inputs != pending else { return }
        task?.cancel()
        pending = inputs
        let progress = Self.progress(positions: progressStore.positions, finishedAt: progressStore.finishedAt)
        let delay = settleDelay
        task = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            let started = ContinuousClock.now
            if let reader = self.catalogReaderProvider(store) {
                let lists = await self.readCatalog(reader, progress, subscriptions)
                guard !Task.isCancelled else { return }
                self.task = nil
                self.pending = nil
                if let lists {
                    self.applied = inputs
                    self.appliedStandaloneShows = nil
                    // 每次调用整类替换:播客节目和电台同属 `.mediaShowTitle`,一起交。
                    self.publish(lists.shows + stations, lists.books)
                    pdiag("🎙️ TV Siri vocabulary books=\(lists.books.count) shows=\(lists.shows.count) stations=\(stations.count) read=\(started.duration(to: .now))")
                    return
                }
                // 目录短暂读取失败:若已经登记过曲库词表,保留已有条目,不用仅含 RSS 的列表覆盖掉本机播客节目。
                guard self.applied == nil else { return }
            } else {
                self.task = nil
                self.pending = nil
            }
            // 目录暂不可用（如仅听电台/RSS 播客）: 先登记不依赖曲库的订阅播客和电台，
            // 保留 `applied == nil` 以便目录就绪后补登记有声书与本机播客。
            let standalone = StandaloneShowInputs(
                subscriptionIDs: inputs.subscriptionIDs,
                stationNames: stations
            )
            guard standalone != self.appliedStandaloneShows else { return }
            self.appliedStandaloneShows = standalone
            let rssShows = SiriPodcastShow.catalog(
                subscriptions: subscriptions,
                libraryShows: [TVSpokenWordShelfItem](),
                limit: Self.titleLimit
            ).map(\.title)
            self.publish(rssShows + stations, nil)
            pdiag("🎙️ TV Siri vocabulary (no catalog) shows=\(rssShows.count) stations=\(stations.count)")
        }
    }

    /// 书名取目录里分好的书;节目名先订阅、再补本机节目。
    private nonisolated static func read(
        reader: LibraryCatalogReader,
        progress: [String: SpokenWordBookProgressIndex.Progress],
        subscriptions: [PodcastShow]
    ) async -> Lists? {
        do {
            return try await reader.read(qos: .utility) { catalog in
                let books = try TVSpokenWordShelfItem.read(from: catalog, kind: .spokenWord, progress: progress)
                    .prefix(titleLimit).map(\.title)
                let local = subscriptions.count < titleLimit
                    ? try TVSpokenWordShelfItem.read(from: catalog, kind: .podcast) : []
                let shows = SiriPodcastShow.catalog(subscriptions: subscriptions, libraryShows: local, limit: titleLimit)
                return Lists(books: books, shows: shows.map(\.title))
            }
        } catch {
            plog("🎙️ TV Siri vocabulary: catalog read failed (\(error))")
            return nil
        }
    }

    /// 听书进度(位置与听完)按目录分书要的样子交过去,同 iPhone 的 `SpokenWordBookProgressIndex.storedProgress`。
    /// Top Shelf 读在听的书也用它。
    nonisolated static func progress(
        positions: [String: SpokenWordStore.StoredPosition], finishedAt: [String: Date]
    ) -> [String: SpokenWordBookProgressIndex.Progress] {
        var result = positions.mapValues {
            SpokenWordBookProgressIndex.Progress(position: $0.position, duration: $0.duration, updatedAt: $0.updatedAt)
        }
        for (id, date) in finishedAt {
            let position = positions[id]
            result[id] = SpokenWordBookProgressIndex.Progress(
                position: position?.position, duration: position?.duration,
                updatedAt: position?.updatedAt, finishedAt: date
            )
        }
        return result
    }
}
#endif
