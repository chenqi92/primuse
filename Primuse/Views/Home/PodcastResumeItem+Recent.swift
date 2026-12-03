import PrimuseKit
import SwiftUI

extension PodcastResumeItem {
    /// 同步版:在调用线程上读目录。只给不在主线程热路径上的调用方(App Intent、测试);
    /// 首页、Mac 首页与播客页的「接着听」走 `recentOffMain`,视图求值时不碰目录。
    static func recent(
        in library: MusicLibrary, limit: Int,
        progress: SpokenWordStore = .shared,
        subscription: @MainActor (String) -> (episode: PodcastEpisode, show: PodcastShow)? = { id in
            let store = PodcastStore.shared
            guard let found = store.episode(id: id), !store.state(for: found.episode).isFinished else { return nil }
            return found
        }
    ) -> [Self] {
        guard limit > 0 else { return [] }
        _ = library.localPodcastContentRevision
        var placements: [String: LibraryCatalogShowPlacement] = [:]
        if let catalog = library.catalogHost?.mirror.readableCatalog,
           let found = try? catalog.podcastShowPlacements(songIDs: progress.positions.keys) {
            placements = found
        }
        return assemble(
            in: library, limit: limit, progress: progress, placements: placements,
            fallbackTitle: { library.localPodcastShowTitle(forSongID: $0) }, subscription: subscription
        )
    }

    /// 异步版:目录那一步(节目归属、缺名时补节目名)经 `readableCatalogReader` 在主线程外读,
    /// 其余(进度、订阅、按 id 取歌)与同步版同一套,在主线程上做。结果与同步版一致。
    /// nil:此刻读不了(目录还没就绪、读失败、任务被取消),调用方保留上一次的答案,不当成「没有」。
    static func recentOffMain(
        in library: MusicLibrary, limit: Int,
        progress: SpokenWordStore = .shared,
        subscription: @MainActor (String) -> (episode: PodcastEpisode, show: PodcastShow)? = { id in
            let store = PodcastStore.shared
            guard let found = store.episode(id: id), !store.state(for: found.episode).isFinished else { return nil }
            return found
        }
    ) async -> [Self]? {
        guard limit > 0 else { return [] }
        guard let reader = library.readableCatalogReader else { return nil }
        let ids = Array(progress.positions.keys)
        let lookup: PodcastResumeShowLookup
        do {
            lookup = try await reader.read { catalog in
                let placements = try catalog.podcastShowPlacements(songIDs: ids)
                // 归属表里没有节目名的,再按「可见本机播客」的口径补一次(同步版逐首补的那一步)。
                let untitled = placements.filter { $0.value.title == nil }.map { $0.key }
                var titles: [String: String] = [:]
                if !untitled.isEmpty,
                   let visible = try? catalog.visiblePodcastShowPlacements(songIDs: untitled) {
                    for (songID, placement) in visible {
                        if let title = placement.title { titles[songID] = title }
                    }
                }
                return PodcastResumeShowLookup(placements: placements, fallbackTitles: titles)
            }
        } catch {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        return assemble(
            in: library, limit: limit, progress: progress, placements: lookup.placements,
            fallbackTitle: { lookup.fallbackTitles[$0] }, subscription: subscription
        )
    }

    /// 两个版本共用的拼装:只按听过的播客排序,资料库里的所有单集无需重新分组。
    private static func assemble(
        in library: MusicLibrary, limit: Int, progress: SpokenWordStore,
        placements: [String: LibraryCatalogShowPlacement],
        fallbackTitle: (String) -> String?,
        subscription: @MainActor (String) -> (episode: PodcastEpisode, show: PodcastShow)?
    ) -> [Self] {
        let positions = progress.positions
            .filter { placements[$0.key] != nil || PodcastIdentity.isEpisodeID($0.key) }
            .sorted {
                if $0.value.updatedAt != $1.value.updatedAt { return $0.value.updatedAt > $1.value.updatedAt }
                let lhsIsFeed = PodcastIdentity.isEpisodeID($0.key)
                if lhsIsFeed != PodcastIdentity.isEpisodeID($1.key) { return lhsIsFeed }
                return $0.key < $1.key
            }
        var items: [Self] = []
        for (id, stored) in positions {
            guard !progress.isFinished(songID: id) else { continue }
            if let placement = placements[id] {
                guard !progress.isArchived(bookID: placement.showID),
                      let song = library.unobservedVisibleSong(id: id), song.isPlayable else { continue }
                let title = placement.title ?? fallbackTitle(id) ?? song.albumTitle ?? song.title
                items.append(Self(source: .library(song, showID: placement.showID, showTitle: title), position: stored))
            } else if let (episode, show) = subscription(id) {
                var position = stored
                position.duration = episode.duration ?? stored.duration
                items.append(Self(source: .subscription(episode, show), position: position))
            }
            if items.count == limit { break }
        }
        return items
    }
}

/// 目录那一步在后台读出的东西,交回主线程拼装。
struct PodcastResumeShowLookup: Sendable {
    let placements: [String: LibraryCatalogShowPlacement]
    let fallbackTitles: [String: String]
}

/// 「接着听」的播客卡要不要重算:同步版求值时观察到的那些值。
/// 位置、听完、归档三张表读的是被观察的属性(它们变了视图才会重新求值),修订号与个数只拿来比较。
struct PodcastResumeRefreshKey: Equatable {
    let contentRevision: UInt64
    let catalogReadable: Bool
    let progressRevision: Int
    let positionCount: Int
    let finishedCount: Int
    let archivedCount: Int
    let subscribedShows: [PodcastShow]
    let subscribedEpisodeCount: Int

    @MainActor
    init(library: MusicLibrary, progress: SpokenWordStore = .shared, store: PodcastStore = .shared) {
        contentRevision = library.localPodcastContentRevision
        catalogReadable = library.readableCatalogReader != nil
        progressRevision = progress.revision
        positionCount = progress.positions.count
        finishedCount = progress.finishedAt.count
        archivedCount = progress.archivedAt.count
        subscribedShows = store.subscribedShows
        subscribedEpisodeCount = store.episodesByShow.values.reduce(0) { $0 + $1.count }
    }
}

extension View {
    /// 在后台算「接着听」的播客项,算好写进 `items`;视图求值时不读目录。第一个答案回来之前 `items` 保持原样
    /// (首页上就是没有播客卡);读不了时保留上一次的答案。
    func podcastResumeRefresh(_ items: Binding<[PodcastResumeItem]>, limit: Int, library: MusicLibrary) -> some View {
        modifier(PodcastResumeRefreshModifier(items: items, limit: limit, library: library))
    }
}

private struct PodcastResumeRefreshModifier: ViewModifier {
    @Binding var items: [PodcastResumeItem]
    let limit: Int
    let library: MusicLibrary

    func body(content: Content) -> some View {
        // 内容为空时(还没有答案)视图树里没有叶子,`.task` 不会启动:放一个不占面积的叶子专门挂它。
        ZStack {
            content
            Color.clear
                .frame(width: 0, height: 0)
                .task(id: PodcastResumeRefreshKey(library: library)) {
                    guard let answer = await PodcastResumeItem.recentOffMain(in: library, limit: limit) else { return }
                    items = answer
                }
        }
    }
}

/// 自己带着「接着听」播客项状态的容器:把结果交给 `content` 去画,求值时不读目录。
struct PodcastResumeItemsHost<Content: View>: View {
    let limit: Int
    @ViewBuilder let content: ([PodcastResumeItem]) -> Content

    @Environment(MusicLibrary.self) private var library
    @State private var items: [PodcastResumeItem] = []

    var body: some View {
        content(items)
            .podcastResumeRefresh($items, limit: limit, library: library)
    }
}
