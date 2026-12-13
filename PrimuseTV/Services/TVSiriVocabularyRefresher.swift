#if os(tvOS)
import Foundation
import Intents
import PrimuseKit

/// 交给 Siri 的电台、播客节目与有声书名(`INVocabulary`)。
///
/// 书名从曲库目录里已经分好的书(`book` + `songBook`)在主线程外读,不解码整库歌曲、不重新分组;本机播客的单集
/// 与节目归属也在主线程外读(同 iPhone 的 `siriPodcastCatalogOutsideTheModel`)。启动、资料库就绪、每次回到前台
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

    private struct Lists: Sendable {
        let books: [String]
        let shows: [String]
    }

    /// 启动、就绪、回到前台挨得很近,等这一会儿合成一次读;也让开刚到前台最忙的那几秒。
    private static let settleDelay: Duration = .seconds(3)
    private nonisolated static let titleLimit = 50

    private var applied: Inputs?
    private var pending: Inputs?
    private var task: Task<Void, Never>?

    nonisolated init() {}

    func refresh(store: TVStore) {
        guard TVSiriAuthorizationRuntime.isAuthorized else { return }
        let library = store.library
        let progressStore = SpokenWordStore.shared
        let stations = SiriRadioStationCatalog.appShortcutStations(
            from: store.radioStations,
            enabledSourceIDs: Set(store.sourcesStore.sources.lazy.filter(\.isEnabled).map(\.id))
        ).map(\.name)
        let subscriptions = PodcastStore.shared.shows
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
        task = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            let started = ContinuousClock.now
            let lists: Lists? = if let reader = store.readableCatalogReader {
                await Self.read(reader: reader, progress: progress, subscriptions: subscriptions)
            } else {
                nil
            }
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.pending = nil
            // 目录这会儿答不了:下一次请求(资料库就绪、回到前台)再读。
            guard let lists else { return }
            self.applied = inputs
            // 每次调用整类替换:播客节目和电台同属 `.mediaShowTitle`,一起交。
            let vocabulary = INVocabulary.shared()
            vocabulary.setVocabularyStrings(NSOrderedSet(array: lists.shows + stations), of: .mediaShowTitle)
            vocabulary.setVocabularyStrings(NSOrderedSet(array: lists.books), of: .mediaAudiobookTitle)
            pdiag("🎙️ TV Siri vocabulary books=\(lists.books.count) shows=\(lists.shows.count) stations=\(stations.count) read=\(started.duration(to: .now))")
        }
    }

    /// 书名取目录里分好的书;节目名先订阅、再按库内顺序补本机节目(单集读到物化上限为止)。
    private nonisolated static func read(
        reader: LibraryCatalogReader,
        progress: [String: SpokenWordBookProgressIndex.Progress],
        subscriptions: [PodcastShow]
    ) async -> Lists? {
        do {
            return try await reader.read(qos: .utility) { catalog in
                let books = try catalog.spokenWordBooks(kind: .spokenWord, progress: progress)
                    .prefix(titleLimit).map(\.title)
                var episodes: [Song] = []
                try catalog.forEachSong(LibrarySongScope(kinds: [.podcast])) { _, song in
                    guard episodes.count < LibraryScale.maxMaterializedRows else { return false }
                    episodes.append(song)
                    return true
                }
                let placements = try catalog.podcastShowPlacements(songIDs: episodes.map(\.id))
                let shows = SiriPodcastShow.catalog(
                    subscriptions: subscriptions, libraryEpisodes: episodes,
                    libraryShowCount: Set(placements.values.map(\.showID)).count, limit: titleLimit
                ) { id in
                    guard let placement = placements[id], let title = placement.title else { return nil }
                    return (placement.showID, title)
                }
                return Lists(books: books, shows: shows.map(\.title))
            }
        } catch {
            plog("🎙️ TV Siri vocabulary: catalog read failed (\(error))")
            return nil
        }
    }

    /// 听书进度(位置与听完)按目录分书要的样子交过去,同 iPhone 的 `SpokenWordBookProgressIndex.storedProgress`。
    /// Top Shelf 读在听的书也用它。
    static func progress(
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
