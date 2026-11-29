import Foundation
import Observation
import PrimuseKit

/// 曲库目录上的聚合计数快照,供资料库入口、侧栏、首页与播放器表面共用。
struct LibraryCatalogCountsSnapshot: Sendable, Equatable {
    var musicCount = 0
    var visibleSongCount = 0
    var albumCount = 0
    var artistCount = 0
    var genreCount = 0
    var ambientCount = 0
    var podcastEpisodeCount = 0
    var podcastShowCount = 0
    var spokenWordBookCount = 0
    var spokenWordChapterCount = 0
    var musicVideoCount = 0
    var visibleCountBySource: [String: Int] = [:]
    var hasPlayableVisibleSong = false
}

/// 每个 `LibraryCatalogHost` 共用一份的节流目录计数模型(跨 iOS、macOS、tvOS):
/// 目录空闲时立即在主线程外刷新,连续写入期间最多每秒刷新一次,并在收尾时补刷一次确保最终状态精确。
@MainActor
@Observable
final class LibraryCountsModel {
    private(set) var counts: LibraryCatalogCountsSnapshot?

    @ObservationIgnored private(set) weak var host: LibraryCatalogHost?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastRefreshAt: ContinuousClock.Instant?
    @ObservationIgnored private var dirty = false

    private init(host: LibraryCatalogHost) {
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
        await refresh()
    }

    private func catalogDidChange() {
        guard task == nil else {
            dirty = true
            return
        }
        let now = ContinuousClock.now
        let earliest = lastRefreshAt.map { $0.advanced(by: Self.minimumRefreshInterval) } ?? now
        scheduleRefresh(after: earliest > now ? earliest - now : .zero)
    }

    private func scheduleRefresh(after delay: Duration) {
        task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            await self?.refresh()
            guard let self else { return }
            self.task = nil
            self.lastRefreshAt = .now
            if self.dirty {
                self.dirty = false
                self.catalogDidChange()
            }
        }
    }

    private func refresh() async {
        guard let host, host.revisions.isReadable else { return }
        do {
            let next = try await host.reader.read { catalog -> LibraryCatalogCountsSnapshot in
                var snapshot = LibraryCatalogCountsSnapshot()
                snapshot.musicCount = try catalog.songCount(.visibleMusic)
                snapshot.visibleSongCount = try catalog.songCount(.visible)
                snapshot.albumCount = try catalog.albumKeys(visibleOnly: true).count
                snapshot.artistCount = try catalog.artistKeys(visibleOnly: true).count
                snapshot.genreCount = try catalog.genres().count
                snapshot.ambientCount = try catalog.songCount(LibrarySongScope(kinds: [.ambient]))
                snapshot.podcastEpisodeCount = try catalog.songCount(LibrarySongScope(kinds: [.podcast]))
                snapshot.podcastShowCount = try catalog.podcastShowCount()
                (snapshot.spokenWordBookCount, snapshot.spokenWordChapterCount) = try catalog.spokenWordTotals()
                snapshot.musicVideoCount = try catalog.musicVideoSongCount()
                snapshot.visibleCountBySource = try catalog.songCountsBySource(.visible)
                snapshot.hasPlayableVisibleSong = try catalog.containsSongs(LibrarySongScope(playableOnly: true))
                return snapshot
            }
            if counts != next { counts = next }
        } catch {
            plog("📚 catalog counts refresh failed: \(error)")
        }
    }
}

extension LibraryCountsModel {
    static func musicSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.musicCount ?? library.loadedCountsFallbackSnapshot()?.musicCount
    }

    static func visibleSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.visibleSongCount ?? library.loadedCountsFallbackSnapshot()?.visibleSongCount
    }

    static func visibleAlbumCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.albumCount ?? library.loadedCountsFallbackSnapshot()?.albumCount
    }

    static func visibleArtistCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.artistCount ?? library.loadedCountsFallbackSnapshot()?.artistCount
    }

    static func hasPlayableVisibleSong(in library: MusicLibrary) -> Bool? {
        shared(for: library)?.readableCounts?.hasPlayableVisibleSong
            ?? library.loadedCountsFallbackSnapshot()?.hasPlayableVisibleSong
    }

    static func hasLocalPodcastEpisodes(in library: MusicLibrary) -> Bool {
        if let snapshot = shared(for: library)?.readableCounts {
            return snapshot.podcastEpisodeCount > 0
        }
        return (library.loadedCountsFallbackSnapshot()?.podcastEpisodeCount ?? 0) > 0
    }

    static func genreCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.genreCount ?? library.loadedCountsFallbackSnapshot()?.genreCount
    }

    static func ambientSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.ambientCount ?? library.loadedCountsFallbackSnapshot()?.ambientCount
    }

    static func spokenWordBookCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.spokenWordBookCount
            ?? library.loadedCountsFallbackSnapshot()?.spokenWordBookCount
    }

    static func musicVideoSongCount(in library: MusicLibrary) -> Int? {
        shared(for: library)?.readableCounts?.musicVideoCount ?? library.loadedCountsFallbackSnapshot()?.musicVideoCount
    }
}
