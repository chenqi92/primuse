import Foundation
import Observation
import PrimuseKit

/// 曲库目录上的聚合计数快照,供资料库入口、侧栏、首页与播放器表面共用。
typealias LibraryCatalogCountsSnapshot = LibraryCatalogCountsOverview

/// 每个 `LibraryCatalogHost` 共用一份的节流目录计数模型(跨 iOS、macOS、tvOS):
/// 目录空闲时立即在主线程外刷新;连续写入期间两次之间至少隔一秒,大库按上一次花的时间拉长
/// (`LibraryDerivedRefreshPolicy.catalogStatisticsInterval`),并在收尾时补刷一次确保最终状态精确。
@MainActor
@Observable
final class LibraryCountsModel {
    private(set) var counts: LibraryCatalogCountsSnapshot?

    @ObservationIgnored private(set) weak var host: LibraryCatalogHost?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastRefreshAt: ContinuousClock.Instant?
    /// 上一次整库计数在读连接上花的时间;决定连续写入期间下一次至少隔多久。
    @ObservationIgnored private var lastRefreshCost: Duration?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private let retry = CatalogRetryTimer()

    init(host: LibraryCatalogHost) {
        self.host = host
        if host.revisions.isReadable,
           let catalog = host.mirror.readableCatalog,
           (try? catalog.containsSongs(.everything)) == false {
            self.counts = LibraryCatalogCountsSnapshot()
        }
        host.revisions.addListener { [weak self] _ in
            guard let self else { return false }
            self.catalogDidChange()
            return true
        }
        scheduleRefresh(after: .zero)
    }
}

extension LibraryCountsModel {
    static let minimumRefreshInterval: Duration = .seconds(1)

    private static var models: [ObjectIdentifier: LibraryCountsModel] = [:]

    static func shared(for library: MusicLibrary) -> LibraryCountsModel? {
        guard let host = library.catalogHost else { return nil }
        return shared(for: host)
    }

    static func shared(for host: LibraryCatalogHost) -> LibraryCountsModel {
        let key = ObjectIdentifier(host)
        if let model = models[key], model.host === host { return model }
        models = models.filter { $0.value.host != nil }
        let model = LibraryCountsModel(host: host)
        models[key] = model
        return model
    }

    /// 目录可读且已读到计数时返回快照;否则返回 nil。同时登记对 `isReadable` 与 `counts` 的观察。
    var readableCounts: LibraryCatalogCountsSnapshot? {
        guard let host, host.revisions.isReadable else { return nil }
        return counts
    }

    func refreshNow() async {
        _ = await refresh()
    }

    private func catalogDidChange() {
        retry.cancel()
        // 成批删除期间每批都变一次：先记着，删完补一次准的（`catchUpAfterBulkRemoval`）。
        guard task == nil, host?.bulkRemovals ?? 0 == 0 else {
            dirty = true
            return
        }
        let now = ContinuousClock.now
        let interval = LibraryDerivedRefreshPolicy.catalogStatisticsInterval(
            minimum: Self.minimumRefreshInterval, lastCost: lastRefreshCost
        )
        let earliest = lastRefreshAt.map { $0.advanced(by: interval) } ?? now
        scheduleRefresh(after: earliest > now ? earliest - now : .zero)
    }

    /// 成批删除做完（或停下）了：补上压着的那次计数。这个目录还没人要过计数时什么都不做。
    static func catchUpAfterBulkRemoval(on host: LibraryCatalogHost) {
        guard let model = models[ObjectIdentifier(host)], model.host === host, model.dirty, model.task == nil else { return }
        model.dirty = false
        model.catalogDidChange()
    }

    private func scheduleRefresh(after delay: Duration) {
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            let started = CatalogRetry.cpuTime()
            let isSettled = await self?.refresh() ?? true
            guard let self else { return }
            self.task = nil
            self.lastRefreshAt = .now
            if self.dirty {
                self.dirty = false
                self.catalogDidChange()
            } else if !isSettled {
                self.retry.failed(cost: CatalogRetry.cpuTime() - started) { [weak self] in self?.catalogDidChange() }
            }
        }
    }

    /// 目录可读却没数出来时为 false,隔一会儿再数;目录不可读时等它变回可读(那时会收到变化)。
    private func refresh() async -> Bool {
        guard let host, host.revisions.isReadable else { return true }
        do {
            let (next, cost) = try await host.reader.read { catalog -> (LibraryCatalogCountsSnapshot, Duration) in
                let started = ContinuousClock.now
                return (try catalog.countsOverview(), ContinuousClock.now - started)
            }
            lastRefreshCost = cost
            if counts != next { counts = next }
            retry.succeeded()
            return true
        } catch {
            plog("📚 catalog counts refresh failed: \(error)")
            return false
        }
    }
}

extension LibraryCountsModel {
    static func musicSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.musicCount
    }

    static func visibleSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.visibleSongCount
    }

    static func visibleAlbumCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.albumCount
    }

    static func visibleArtistCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.artistCount
    }

    static func hasPlayableVisibleSong(in library: MusicLibrary) -> Bool? {
        shared(for: library)?.readableCounts?.hasPlayableVisibleSong
            ?? (try? library.catalogHost?.mirror.caughtUpCatalog?.containsSongs(LibrarySongScope(playableOnly: true)))
    }

    static func hasLocalPodcastEpisodes(in library: MusicLibrary) -> Bool {
        if let snapshot = shared(for: library)?.readableCounts {
            return snapshot.podcastEpisodeCount > 0
        }
        return (try? library.catalogHost?.mirror.caughtUpCatalog?.containsSongs(LibrarySongScope(kinds: [.podcast]))) ?? false
    }

    static func genreCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.genreCount
    }

    static func ambientSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.ambientCount
    }

    static func spokenWordBookCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.spokenWordBookCount
    }

    /// 一个启用的音乐源里的有声书本数与章数；目录还没读到、源停用了或里面还没有书时为 nil。
    static func spokenWordCounts(sourceID: String, in library: MusicLibrary) -> LibraryCatalogSpokenWordSourceCounts? {
        shared(for: library)?.readableCounts?.spokenWordCountsBySource[sourceID]
    }

    static func musicVideoSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.musicVideoCount
    }
}
