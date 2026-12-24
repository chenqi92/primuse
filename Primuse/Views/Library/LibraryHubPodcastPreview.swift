import Foundation
import Observation
import PrimuseKit

/// 资料库入口「播客」那一行的本机单集小封面(至多 3 集、各在不同节目里)。在主线程外从曲库目录读好留在这里,
/// 视图求值时只拿这一份,不读目录(以前每次求值都在主线程上读三趟目录,启动时连接被整库导出占着就一直等)。
/// 目录的书修订号、目录可不可读、停用的源、本机移除这几样变了才重读;读的期间和读不出来时显示上一份。
@MainActor
@Observable
final class LibraryHubPodcastPreview {
    // crash-pattern: allow library-array-property 至多 3 首(LocalPodcastPreviewPolicy.limit),资料库入口的小封面
    private(set) var episodes: [Song] = []
    @ObservationIgnored private var state = KeyedPrefetchState<Key>()
    @ObservationIgnored private weak var library: MusicLibrary?

    private init(library: MusicLibrary) {
        self.library = library
    }
}

extension LibraryHubPodcastPreview {
    struct Key: Equatable, Sendable {
        let books: UInt64
        let readable: Bool
        let disabledSourceIDs: Set<String>
        let deviceLocalExclusions: UInt64

        /// 此刻的键;在视图里读时登记对这几样输入的观察。
        @MainActor
        init(_ library: MusicLibrary) {
            let revisions = library.catalogHost?.revisions
            books = revisions?.books ?? 0
            readable = revisions?.isReadable ?? false
            disabledSourceIDs = library.disabledSourceIDs
            deviceLocalExclusions = library.deviceLocalExclusionRevision
        }
    }

    private static var models: [ObjectIdentifier: LibraryHubPodcastPreview] = [:]

    /// 这个曲库的那一份(资料库首页重建时接着用读好的)。
    static func shared(for library: MusicLibrary) -> LibraryHubPodcastPreview {
        let id = ObjectIdentifier(library)
        if let model = models[id], model.library === library { return model }
        models = models.filter { $0.value.library != nil }
        let model = LibraryHubPodcastPreview(library: library)
        models[id] = model
        return model
    }

    /// 在视图里读:登记对这份封面与那几样输入的观察,输入变了就排一次后台重读,先给手上这一份。
    var currentEpisodes: [Song] {
        let shown = episodes
        guard let library else { return shown }
        let key = Key(library)
        if state.request(key) { startReading(key) }
        return shown
    }

    /// 开过几次读(测试用)。
    var startedReads: Int { state.startedReads }

    private func startReading(_ first: Key) {
        Task { [weak self] in
            var key = first
            while true {
                let read = await self?.library?.localPodcastPreviewSongsOffTheMain()
                guard let self else { return }
                if let read, read != self.episodes { self.episodes = read }
                guard let next = self.state.finish(key, succeeded: read != nil) else { return }
                key = next
                // 扫描入库时书修订号一直在变:接着读的那一次隔一会儿,与计数模型同一节奏。
                try? await Task.sleep(for: LibraryCountsModel.minimumRefreshInterval)
            }
        }
    }
}

/// 首页播客那一块的一档资料库节目:自己的文件标成播客的,或 Audiobookshelf 这类媒体服务播客库里的。
struct HomeLibraryPodcastShow: Equatable, Identifiable {
    /// 节目页(`SpokenWordBookDetailView(collection: .localPodcasts)`)认的 id。
    let id: String
    let title: String
    let episodeCount: Int
    /// 最新的一集,给封面、标题与时长。
    let newestEpisode: Song
    /// 那一集的日期,与节目页单集列表同一条规则(Audiobookshelf 的是发布日期)。
    let newestDate: Date?

    init(_ show: LibraryCatalogPodcastShow, newestEpisode: Song) {
        id = show.id
        title = show.title ?? newestEpisode.albumTitle ?? newestEpisode.title
        episodeCount = show.episodeCount
        self.newestEpisode = newestEpisode
        newestDate = SpokenWordBookItem(song: newestEpisode).addedAt
    }
}

/// 首页(默认首页、自由首页、Mac 首页)播客那一块要的资料库节目,按最新一集从新到旧,至多
/// `HomePodcastShelfPolicy.maximumLibraryShows` 档。和上面的 `LibraryHubPodcastPreview` 一样在主线程外读好留在这里,
/// 视图求值不读目录;入库时目录修订号一直在变,隔多久重读一次按上一次花的时间放大(大库少读)。
@MainActor
@Observable
final class HomeLibraryPodcastShows {
    /// nil:还没读到过(目录还没准备好),不等于没有节目。
    private(set) var shows: [HomeLibraryPodcastShow]?
    /// `shows` 每换一份加一。
    private(set) var generation = 0
    @ObservationIgnored private var state = KeyedPrefetchState<LibraryHubPodcastPreview.Key>()
    @ObservationIgnored private var lastReadAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastReadCost: Duration?
    @ObservationIgnored private weak var library: MusicLibrary?

    private init(library: MusicLibrary) {
        self.library = library
    }
}

extension HomeLibraryPodcastShows {
    private static var models: [ObjectIdentifier: HomeLibraryPodcastShows] = [:]

    static func shared(for library: MusicLibrary) -> HomeLibraryPodcastShows {
        let id = ObjectIdentifier(library)
        if let model = models[id], model.library === library { return model }
        models = models.filter { $0.value.library != nil }
        let model = HomeLibraryPodcastShows(library: library)
        models[id] = model
        return model
    }

    /// 开过几次读(测试用)。
    var startedReads: Int { state.startedReads }

    /// 在视图里调:登记对曲库那几样输入的观察,变了就排一次后台重读。同样的输入再调不重读。
    func follow() {
        guard let library else { return }
        let key = LibraryHubPodcastPreview.Key(library)
        if state.request(key) { startReading(key) }
    }

    private func startReading(_ first: LibraryHubPodcastPreview.Key) {
        Task { [weak self] in
            var key = first
            var retries = 0
            while true {
                if let pause = self?.pauseBeforeNextRead { try? await Task.sleep(for: pause) }
                let started = ContinuousClock.now
                let read = await self?.library?.recentPodcastShowsOffTheMain(limit: HomePodcastShelfPolicy.maximumLibraryShows)
                guard let self else { return }
                if let read {
                    self.lastReadCost = ContinuousClock.now - started
                    self.lastReadAt = ContinuousClock.now
                    self.publish(read.map { HomeLibraryPodcastShow($0.show, newestEpisode: $0.newestEpisode) })
                } else if key.readable, retries < 3 {
                    // 目录能读、只是还没跟上刚入库的那些:过一会儿再问,别等到下一次曲库变化。
                    retries += 1
                    try? await Task.sleep(for: LibraryCountsModel.minimumRefreshInterval)
                    continue
                }
                guard let next = self.state.finish(key, succeeded: read != nil) else { return }
                key = next
                retries = 0
            }
        }
    }

    private func publish(_ next: [HomeLibraryPodcastShow]) {
        guard next != shows else { return }
        shows = next
        generation += 1
    }

    /// 离上一次读完还要再隔多久;没读成过的不等。
    private var pauseBeforeNextRead: Duration? {
        guard let lastReadAt else { return nil }
        let interval = LibraryDerivedRefreshPolicy.catalogStatisticsInterval(
            minimum: LibraryCountsModel.minimumRefreshInterval, lastCost: lastReadCost
        )
        let remaining = lastReadAt + interval - ContinuousClock.now
        return remaining > .zero ? remaining : nil
    }
}
