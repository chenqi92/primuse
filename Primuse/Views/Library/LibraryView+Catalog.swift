import Foundation
import Observation
import PrimuseKit

/// 资料库入口与 Mac 侧栏上的计数(P2a)。都是目录里的 SQL 计数,与内存模型的口径一致:
/// - `music`:`musicSongs.count`(可见音乐);
/// - `visibleSongs`:`visibleSongs.count`(文件夹入口);
/// - `albums`:`visibleAlbums.count`;`artists`:`visibleArtists.count`(「全部艺术家」列法);
/// - `genres`:`visibleGenres.count`;`ambient`:`ambientSongs.count`;
/// - `podcast`:`localPodcastSongs.count`(本机的播客单集);
/// - `musicVideos`:`musicVideoSongs.count`(带 MV 的音乐,读 MV 标志位);
/// - `visibleBySource`:`visibleSongCount(forSourceID:)`。
/// 有声书本数目录还没有不逐首解码的查法,照旧读内存模型。
struct LibraryHubCatalogCounts: Sendable, Equatable {
    var music = 0
    var visibleSongCount = 0
    var albums = 0
    var artists = 0
    var genres = 0
    var ambient = 0
    var podcast = 0
    /// 本机播客有几档节目(`localPodcastShowCount`)。
    var podcastShows = 0
    /// 有声书几本、几章(`spokenWordBookCount` / `spokenWordChapterCount`)。
    var spokenWordBooks = 0
    var spokenWordChapters = 0
    var musicVideos = 0
    var visibleBySource: [String: Int] = [:]
    /// `visibleSongs.contains(where: \.isPlayable)`
    var hasPlayableVisibleSong = false
}

/// 每个目录一份的计数模型(资料库入口、Mac 侧栏、播放相关入口共用):直接委托给统一的 `LibraryCountsModel`,
/// 共享同一次节流查询与可观察快照。
@MainActor
@Observable
final class LibraryHubCatalogCountsModel {
    private let backing: LibraryCountsModel

    private init(backing: LibraryCountsModel) {
        self.backing = backing
    }
}

extension LibraryHubCatalogCountsModel {
    static let minimumRefreshInterval: Duration = LibraryCountsModel.minimumRefreshInterval

    private static var models: [ObjectIdentifier: LibraryHubCatalogCountsModel] = [:]

    /// 这个曲库的目录对应的那一份;曲库没带目录时为 nil。
    static func shared(for library: MusicLibrary) -> LibraryHubCatalogCountsModel? {
        guard let host = library.catalogHost else { return nil }
        let key = ObjectIdentifier(host)
        if let model = models[key], model.backing.host === host { return model }
        models = models.filter { $0.value.backing.host != nil }
        let model = LibraryHubCatalogCountsModel(backing: LibraryCountsModel.shared(for: host))
        models[key] = model
        return model
    }

    var counts: LibraryHubCatalogCounts? {
        backing.counts.map(Self.mapCounts)
    }

    /// 目录可读时的计数(读 `isReadable` 与 `counts`,两者变了视图都会重画)。
    var readableCounts: LibraryHubCatalogCounts? {
        backing.readableCounts.map(Self.mapCounts)
    }

    /// 曲库计数已经读到、一首可见的歌都没有。文件夹页据此不再一直转圈、直接给空状态:这时建文件夹索引的
    /// 几条退出路径都不会发布索引。计数没读到(冷启动、目录还没跟上)时为 false,照旧等索引。
    static func isKnownEmpty(_ library: MusicLibrary) -> Bool {
        library.isUsable && shared(for: library)?.readableCounts?.visibleSongCount == 0
    }

    /// 有没有本机的播客单集:目录可读时数目录,否则问内存兜底。
    static func hasLocalPodcastEpisodes(in library: MusicLibrary) -> Bool {
        LibraryCountsModel.hasLocalPodcastEpisodes(in: library)
    }

    private static func mapCounts(_ snapshot: LibraryCatalogCountsSnapshot) -> LibraryHubCatalogCounts {
        var counts = LibraryHubCatalogCounts()
        counts.music = snapshot.musicCount
        counts.visibleSongCount = snapshot.visibleSongCount
        counts.albums = snapshot.albumCount
        counts.artists = snapshot.artistCount
        counts.genres = snapshot.genreCount
        counts.ambient = snapshot.ambientCount
        counts.podcast = snapshot.podcastEpisodeCount
        counts.podcastShows = snapshot.podcastShowCount
        counts.spokenWordBooks = snapshot.spokenWordBookCount
        counts.spokenWordChapters = snapshot.spokenWordChapterCount
        counts.musicVideos = snapshot.musicVideoCount
        counts.visibleBySource = snapshot.visibleCountBySource
        counts.hasPlayableVisibleSong = snapshot.hasPlayableVisibleSong
        return counts
    }
}

/// 流派页在曲库目录上的数据(P3):可见流派与每个流派卡片的代表歌曲,与内存里的
/// `visibleGenres`(`LibraryGenreIndexBuilder`)一致。页面在的时候跟踪目录变化,节流重读
/// (空闲时立刻读,连续变化时最多每秒一次);流派只有几十到几千个,整份留着。
@MainActor
@Observable
final class GenreCatalogList {
    private(set) var genres: [LibraryGenre]?

    @ObservationIgnored private weak var host: LibraryCatalogHost?
    @ObservationIgnored private var listenerID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastRefreshAt: ContinuousClock.Instant?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private let retry = CatalogRetryTimer()

    init() {}
}

extension GenreCatalogList {
    var isSubscribed: Bool { listenerID != nil }

    /// 目录可读且已经读到时的流派;否则 nil(调用方照旧读内存模型)。
    var readableGenres: [LibraryGenre]? {
        readableGenres(host: host)
    }

    /// 先登记对 `genres` 与 `host.revisions.isReadable` 的观察,避免首次 `body` 求值早于 `onAppear` 时因 `self.host` 为空漏掉观察订阅。
    func readableGenres(host: LibraryCatalogHost?) -> [LibraryGenre]? {
        let loaded = genres
        guard let activeHost = host ?? self.host, activeHost.revisions.isReadable else { return nil }
        return loaded
    }

    func activate(host: LibraryCatalogHost) {
        if self.host !== host {
            deactivate()
            genres = nil
            lastRefreshAt = nil
        }
        guard listenerID == nil else { return }
        self.host = host
        listenerID = host.revisions.addListener { [weak self] change in
            guard let self else { return false }
            if change.invalidatesEverything || change.changesMembership || !change.updatedRowids.isEmpty {
                self.catalogDidChange()
            }
            return true
        }
        catalogDidChange()
    }

    func deactivate() {
        if let listenerID { host?.revisions.removeListener(listenerID) }
        listenerID = nil
        task?.cancel()
        task = nil
        dirty = false
        retry.succeeded()
    }

    private func catalogDidChange() {
        retry.cancel()
        guard task == nil else {
            dirty = true
            return
        }
        let now = ContinuousClock.now
        let earliest = lastRefreshAt.map { $0.advanced(by: LibraryHubCatalogCountsModel.minimumRefreshInterval) } ?? now
        let delay = earliest > now ? earliest - now : .zero
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let started = CatalogRetry.cpuTime()
            let didRead = await self?.refresh() ?? false
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            if didRead {
                self.lastRefreshAt = .now
            }
            if self.dirty {
                self.dirty = false
                self.catalogDidChange()
            } else if !didRead, self.host?.revisions.isReadable == true {
                self.retry.failed(cost: CatalogRetry.cpuTime() - started) { [weak self] in self?.catalogDidChange() }
            }
        }
    }

    /// 读到了为 true。没读到(目录变回可读时会收到变化;可读却读失败的隔一会儿再读)时为 false。
    private func refresh() async -> Bool {
        guard let host, host.revisions.isReadable else { return false }
        do {
            let next = try await host.reader.read { catalog -> [LibraryGenre] in
                let representatives = try catalog.genreRepresentativeSongIDs()
                return try catalog.genres().map { genre in
                    LibraryGenre(
                        id: genre.id, name: genre.name, songCount: genre.songCount, albumCount: genre.albumCount,
                        representativeSongIDs: representatives[genre.id] ?? []
                    )
                }
            }
            if genres != next { genres = next }
            retry.succeeded()
            return true
        } catch {
            plog("🏷️ catalog genres failed: \(error)")
            return false
        }
    }
}

