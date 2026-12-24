import Foundation
import Observation
import PrimuseKit
import SwiftUI

/// 专辑页在曲库目录上的数据源(P3):目录按读音排好的键(按艺术家、标题、年份),
/// 页内搜索、只看喜欢、隐藏单曲专辑在主线程外按块筛掉,分段随之重切;专辑按页物化。
/// 按发行类别筛(RC-b)只看键:与目录里那一类的专辑键求交,保持浏览的先后。
/// 结果与内存路径(`AlbumGridOrder.layout` + `AlbumGridFilterRequest.filter`)一致。
struct LibraryAlbumBrowseQuery: LibraryListQuery {
    let order: LibraryAlbumBrowseOrder
    /// 按专辑的歌曲数从多到少(同数按标题顺序),同内存路径 `AlbumGridOrder.layout(.songCount)`。
    var bySongCount = false
    let unknownArtistName: String
    let currentYear: Int
    /// nil:不筛。
    let predicate: AlbumGridAlbumPredicate?
    /// 按发行类别筛:类别与手动选的发行类别(按歌记的在目录里对到专辑,同 `resolvedReleaseOverrides`);nil:不筛。
    var releaseFilter: (category: AlbumReleaseCategory, choices: AlbumReleaseCategoryStore.Snapshot)?

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let browse: LibraryCatalogBrowseKeys
        if bySongCount {
            guard let byTitle = try catalog.albumBrowseKeys(
                order: .title, unknownArtistName: unknownArtistName, currentYear: currentYear, visibleOnly: true
            ) else { return .empty }
            browse = try Self.sortedBySongCount(byTitle, catalog: catalog)
        } else if order == .recentlyAdded {
            // S5c:同 `RecentlyAddedAlbumPolicy.sorted(albums: visibleAlbums, songs: visibleSongs)`。
            browse = try catalog.recentlyAddedAlbumBrowseKeys()
        } else {
            guard let keys = try catalog.albumBrowseKeys(
                order: order, unknownArtistName: unknownArtistName, currentYear: currentYear, visibleOnly: true
            ) else { return .empty }
            browse = keys
        }
        let inCategory = try releaseCategoryKeys(catalog)
        let predicate = predicate.flatMap { $0.isEmpty ? nil : $0 }
        guard inCategory != nil || predicate != nil else {
            return LibraryListRows(ids: browse.keys, sections: [], revision: browse.revision, browseSections: browse.sections)
        }
        var keys = ContiguousArray<Int32>()
        var kept: [Int] = []
        var start = 0
        while start < browse.keys.count {
            let end = min(browse.keys.count, start + LibraryScale.maxMaterializedRows)
            // 先按发行类别筛(只看键),剩下的才物化来看页内的筛选条件。
            let positions = (start..<end).filter { inCategory?.contains(browse.keys[$0]) ?? true }
            start = end
            guard let predicate else {
                for position in positions {
                    keys.append(browse.keys[position])
                    kept.append(position)
                }
                continue
            }
            let chunk = positions.map { browse.keys[$0] }
            // `albums(keys:)` 保持顺序、跳过不在的键:数目对得上就按位置对回键,否则一个个取。
            let albums = try catalog.albums(keys: chunk, visibleCounts: true)
            for (offset, key) in chunk.enumerated() {
                let album: Album?
                if albums.count == chunk.count {
                    album = albums[offset]
                } else {
                    album = try catalog.albums(keys: [key], visibleCounts: true).first
                }
                guard let album, predicate.matches(album) else { continue }
                keys.append(key)
                kept.append(positions[offset])
            }
        }
        return LibraryListRows(
            ids: keys, sections: [], revision: browse.revision,
            browseSections: LibraryBrowseLayout<Album>.sections(browse.sections, keeping: kept)
        )
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Album] {
        try LibraryAlbumListQuery(visibleOnly: true).materialize(ids, catalog: catalog, rowCache: rowCache)
    }

    /// 按发行类别筛时那一类的专辑键(`LibraryReleaseCategoryFilter`);不筛时 nil。答不出(发行类别还没算齐、目录读不了)
    /// 时抛错:页面改走内存路径(`LibraryCatalogBrowseList` 记下失败的那组条件),不把「答不出」当成这一类一张都没有。
    private func releaseCategoryKeys(_ catalog: LibraryCatalog) throws -> Set<Int32>? {
        guard let releaseFilter else { return nil }
        guard let overrides = LibraryCatalogHost.releaseCategoryOverrides(releaseFilter.choices, catalog: catalog),
              let keys = try LibraryReleaseCategoryFilter(category: releaseFilter.category, overrides: overrides)
                .albumKeys(catalog: catalog) else { throw LibraryCatalogReaderError.unavailable }
        return keys
    }

    /// 标题顺序的键按专辑的(可见)歌曲数稳定地重排:多的在前,一样多的保持标题顺序。分批物化取歌曲数。
    static func sortedBySongCount(_ byTitle: LibraryCatalogBrowseKeys, catalog: LibraryCatalog) throws -> LibraryCatalogBrowseKeys {
        var counts: [Int] = []
        counts.reserveCapacity(byTitle.keys.count)
        var start = 0
        while start < byTitle.keys.count {
            let end = min(byTitle.keys.count, start + LibraryScale.maxMaterializedRows)
            let chunk = Array(byTitle.keys[start..<end])
            let albums = try catalog.albums(keys: chunk, visibleCounts: true)
            if albums.count == chunk.count {
                counts.append(contentsOf: albums.map(\.songCount))
            } else {
                for key in chunk { counts.append(try catalog.albums(keys: [key], visibleCounts: true).first?.songCount ?? 0) }
            }
            start = end
        }
        let order = byTitle.keys.indices.sorted { counts[$0] != counts[$1] ? counts[$0] > counts[$1] : $0 < $1 }
        return LibraryCatalogBrowseKeys(keys: ContiguousArray(order.map { byTitle.keys[$0] }), sections: [], revision: byTitle.revision)
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool { true }
}

/// 专辑页的筛选条件(目录路径与内存路径共用)。
struct AlbumGridAlbumPredicate: Sendable {
    let query: String
    let likedOnly: Bool
    let hidesSingleSongAlbums: Bool
    let favorites: LibraryFavoriteLedger
    let unknownArtistName: String
    /// 只留这些专辑(离线可放的);nil:不按离线筛。
    var offlineAlbumIDs: Set<String>? = nil

    var isEmpty: Bool { query.isEmpty && !likedOnly && !hidesSingleSongAlbums && offlineAlbumIDs == nil }

    func matches(_ album: Album) -> Bool {
        if let offlineAlbumIDs, !offlineAlbumIDs.contains(album.id) { return false }
        if hidesSingleSongAlbums && album.songCount == 1 { return false }
        if likedOnly && !favorites.isLiked(LibraryFavoriteKey.id(
            kind: .album, albumTitle: album.title, artistName: album.artistName ?? "",
            unknownArtistName: unknownArtistName
        )) { return false }
        if !query.isEmpty && !album.displayTitle.localizedCaseInsensitiveContains(query)
            && !(album.artistName?.localizedCaseInsensitiveContains(query) ?? false)
            && !(album.year.map(String.init)?.contains(query) ?? false) { return false }
        return true
    }
}

/// 一组专辑页条件对应的目录列表。条件变了先在后台把新列表取好,再换下旧的(打字搜索时不闪成转圈)。
struct AlbumGridCatalogKey: Hashable, Sendable {
    let order: LibraryAlbumBrowseOrder
    let bySongCount: Bool
    let query: String
    let likedOnly: Bool
    let hidesSingleSongAlbums: Bool
    let favoritesRevision: Int
    /// 只看离线可放的(或全局离线模式):专辑 id 那一份由页面在目录上算好(`offlinePlayableAlbumIDs`)。
    let offlineOnly: Bool
    let offlineRevision: Int
    /// 按发行类别筛(RC-b:目录里的发行类别算齐了才走目录);nil:不筛。
    var releaseCategory: AlbumReleaseCategory?
    /// 按发行类别筛时手动分类的修订号(改了分类重查);不筛时 0。
    var releaseChoicesRevision = 0
}

extension AlbumGridCatalogKey {
    /// 读目录失败后自动重读的间隔,用完了才给「重试」。
    static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]

    /// 专辑页该不该说「没有专辑」:目录给出了确切的 0 才算。目录还读不好、读失败不是「没有」,
    /// 页面转圈或给重试;没有目录(没装目录的构建)时才拿不到答案就当没有。
    static func libraryHasNoAlbums(readableCount: Int?, hasCatalog: Bool, listCount: Int?) -> Bool {
        if let readableCount { return readableCount == 0 }
        if !hasCatalog { return true }
        return listCount == 0
    }

    /// 专辑页此刻能不能走目录:目录可读;按发行类别筛时还要目录里的发行类别算齐了(RC-b,在视图里读会跟着变)。
    /// 不能时页面照旧排内存里的专辑(模型不在内存里时先占用装回来)。
    @MainActor
    static func catalogAnswers(_ releaseCategory: AlbumReleaseCategory?, library: MusicLibrary) -> Bool {
        guard let host = library.catalogHost, host.revisions.isReadable else { return false }
        return releaseCategory == nil || host.releaseCategoriesComplete
    }
}

@MainActor
enum AlbumGridIntroFill {
    private static var preparedOverrides: [String: Set<AlbumReleaseCategory>]?

    static func prepare(_ library: MusicLibrary, releaseCategory: AlbumReleaseCategory?) async -> Bool {
        guard library.catalogHost?.revisions.isReadable == true else { return false }
        preparedOverrides = nil
        guard releaseCategory != nil else { return true }
        preparedOverrides = await library.resolvedReleaseOverrides(AlbumReleaseCategoryStore.shared.snapshot)
        return preparedOverrides != nil
    }

    static func albums(
        catalogKey key: AlbumGridCatalogKey?, filtered: [Album], library: MusicLibrary,
        favorites: LibraryFavoriteLedger, offlineAlbumIDs: Set<String>
    ) -> [Album] {
        guard let key else { return filtered }
        let predicate = AlbumGridAlbumPredicate(
            query: key.query, likedOnly: key.likedOnly, hidesSingleSongAlbums: key.hidesSingleSongAlbums,
            favorites: favorites, unknownArtistName: String(localized: "unknown_artist"),
            offlineAlbumIDs: key.offlineOnly ? offlineAlbumIDs : nil
        )
        let albums = library.catalogAlbums().filter(predicate.matches)
        guard let category = key.releaseCategory else { return albums }
        let overrides = preparedOverrides ?? [:]
        return albums.filter {
            (overrides[$0.id] ?? ReleaseCategoryCatalog.categories(for: $0, in: library)).contains(category)
        }
    }
}

/// 一组页面条件对应的目录列表(专辑页、艺人页)。条件变了先在后台把新列表取好,再换下旧的
/// (打字搜索时不闪成转圈);读目录失败的那组条件记下来(`failedKey`),页面据此显示「读取失败」。
/// 带 `retryDelays` 时失败后按这些间隔自动重读,用完了停下来等用户点重试(`retry()`)。不带时(页面上没有重试可点)
/// 一直隔一段再读,读到为止,不停在加载占位上;隔多久按没读出来的那次花了多少算,页面离开(`pageLeft()`)就停、回来再读。
@MainActor
@Observable
final class LibraryCatalogBrowseList<Query: LibraryListQuery, Key: Hashable & Sendable> {
    private(set) var model: LibraryListModel<Query>?
    private(set) var key: Key?
    private(set) var failedKey: Key?
    /// 同一组条件连着读失败的次数;换了条件、读成功、`reset()` 后归零。
    private(set) var failureCount = 0

    @ObservationIgnored private var pendingKey: Key?
    @ObservationIgnored private var pendingTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var lastRequest: (key: Key, reader: LibraryCatalogReader, revisions: LibraryCatalogRevisions?, query: Query)?
    @ObservationIgnored private var railCache: (generation: UInt64, offers: Bool, model: LibraryIndexRailModel?)?
    @ObservationIgnored private let pageSize: Int
    /// 目录变了等多久再重查(要整表重排的列表放长一点:连着变的时候停下来才排一次)。
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let retryDelays: [Duration]?
    @ObservationIgnored private var isAway = false

    init(pageSize: Int = 120, debounce: Duration = .milliseconds(250), retryDelays: [Duration]? = nil) {
        self.pageSize = pageSize
        self.debounce = debounce
        self.retryDelays = retryDelays
    }
}

extension LibraryCatalogBrowseList {
    func resolvedModel(for targetKey: Key, host: LibraryCatalogHost?) -> LibraryListModel<Query>? {
        if key == targetKey, let model { return model }
        if let warm: LibraryListModel<Query> = host?.warmPool.peekBrowseModel(for: targetKey),
           !warm.isLoading,
           warm.lastError == nil {
            return warm
        }
        return model
    }

    func update(_ next: Key, host: LibraryCatalogHost, query: @autoclosure () -> Query) {
        isAway = false
        if next != key,
           host.revisions.isReadable,
           let warm: LibraryListModel<Query> = host.warmPool.browseModel(for: next),
           !warm.isLoading,
           warm.lastError == nil {
            retryTask?.cancel()
            retryTask = nil
            pendingTask?.cancel()
            pendingTask = nil
            pendingKey = nil
            failedKey = nil
            failureCount = 0
            let resolvedQuery = warm.query
            lastRequest = (next, host.reader, host.revisions, resolvedQuery)
            let previous = model
            warm.resumeFromPark()
            model = warm
            key = next
            railCache = nil
            if let previous, previous !== warm { previous.deactivate() }
            return
        }
        update(next, reader: host.reader, revisions: host.revisions, query: query(), warmHost: host)
    }

    func update(
        _ next: Key,
        reader: LibraryCatalogReader,
        revisions: LibraryCatalogRevisions?,
        query: Query,
        warmHost: LibraryCatalogHost? = nil
    ) {
        isAway = false
        if next == key {
            dropSupersededRead()
            return
        }
        guard next != pendingKey, next != failedKey else { return }
        // 换了一组条件:旧的失败记录作废(回到那组条件时要能重读)。
        failedKey = nil
        if lastRequest?.key != next { failureCount = 0 }
        retryTask?.cancel()
        retryTask = nil
        pendingTask?.cancel()
        pendingKey = next
        lastRequest = (next, reader, revisions, query)
        let model = LibraryListModel(
            query: query, reader: reader, revisions: revisions,
            pageSize: pageSize, prefetchDistance: pageSize, debounce: debounce
        )
        pendingTask = Task { [weak self, weak warmHost] in
            let startedCPU = CatalogRetry.cpuTime()
            await model.reload()
            guard let self, !Task.isCancelled, self.pendingKey == next else { return }
            self.pendingKey = nil
            if let error = model.lastError {
                plog("📚 catalog browse list read failed (\(error))")
                self.failedKey = next
                self.failureCount += 1
                self.scheduleRetry(cost: CatalogRetry.cpuTime() - startedCPU)
                return
            }
            model.activate(initialReload: false)
            let previous = self.model
            self.model = model
            self.key = next
            self.railCache = nil
            self.failureCount = 0
            if self.failedKey == next { self.failedKey = nil }
            warmHost?.warmPool.storeBrowseModel(model, for: next)
            if let previous, previous !== model { previous.deactivate() }
        }
    }

    /// 又回到正显示着的这组条件(查找词刚打就清掉):别的条件还在读、等着重读的都作废,不然它读完会盖上来,
    /// 查找框空着、列的却是查到的那几项。
    private func dropSupersededRead() {
        guard pendingKey != nil || failedKey != nil else { return }
        pendingTask?.cancel()
        pendingTask = nil
        pendingKey = nil
        retryTask?.cancel()
        retryTask = nil
        failedKey = nil
        failureCount = 0
    }

    /// 读失败之后用户点了重试:按同一组条件马上再读一次,失败的次数重新数。
    func retry() {
        guard let request = lastRequest, failedKey == request.key else { return }
        failureCount = 0
        failedKey = nil
        update(request.key, reader: request.reader, revisions: request.revisions, query: request.query)
    }

    /// 自动重读用完了,只能等用户点重试。
    var hasGivenUp: Bool {
        guard failedKey != nil, let retryDelays else { return false }
        return failureCount > retryDelays.count
    }

    /// 页面离开了:不带 `retryDelays` 的不在看不见的地方一直重读;没读出来的那组条件不记着,回来 `update` 时重新读。
    func pageLeft() {
        guard retryDelays == nil else { return }
        isAway = true
        guard let waiting = retryTask else { return }
        waiting.cancel()
        retryTask = nil
        failedKey = nil
    }

    private func scheduleRetry(cost: Duration) {
        guard !hasGivenUp, let request = lastRequest, failedKey == request.key else { return }
        guard !isAway else { failedKey = nil; return }
        let delay = retryDelays.map { $0[failureCount - 1] }
            ?? LibraryIndexMaintenancePolicy.catalogUnavailableRetryDelay(afterWaits: failureCount, lastCost: cost)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.failedKey == request.key else { return }
            self.failedKey = nil
            self.update(request.key, reader: request.reader, revisions: request.revisions, query: request.query)
        }
    }

    /// 停用当前列表(离开目录路径时)。
    func reset() {
        pendingTask?.cancel()
        pendingTask = nil
        retryTask?.cancel()
        retryTask = nil
        pendingKey = nil
        lastRequest = nil
        failedKey = nil
        failureCount = 0
        model?.deactivate()
        model = nil
        key = nil
        railCache = nil
    }

    /// 右缘字母条:分段没变就沿用同一个模型(界面按身份比较)。
    func railModel(offers: Bool) -> LibraryIndexRailModel? {
        guard let model else { return nil }
        let generation = model.listGeneration
        if let railCache, railCache.generation == generation, railCache.offers == offers { return railCache.model }
        let rail = offers ? LibraryIndexRailModel(sections: model.browseSections) : nil
        let useful = rail?.isUseful == true ? rail : nil
        railCache = (generation, offers, useful)
        return useful
    }
}

typealias AlbumGridCatalogList = LibraryCatalogBrowseList<LibraryAlbumBrowseQuery, AlbumGridCatalogKey>

/// 还没物化到的专辑格:与 `AlbumCardView` 同样的尺寸。
struct AlbumCardPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.quaternary)
                .aspectRatio(1, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Album title").font(.caption).fontWeight(.medium).lineLimit(1)
                Text(verbatim: "Artist").font(.caption2).lineLimit(1)
            }
            .redacted(reason: .placeholder)
        }
        .accessibilityHidden(true)
    }
}

@MainActor
final class AlbumGridFilterCache {
    static let shared = AlbumGridFilterCache()
    private var latest: AlbumGridFilteredAlbums?

    func entry(for request: AlbumGridFilterRequest) -> AlbumGridFilteredAlbums? {
        latest?.request == request ? latest : nil
    }

    func store(_ entry: AlbumGridFilteredAlbums) {
        let previous = latest
        latest = entry
        Task.detached(priority: .utility) { withExtendedLifetime(previous) {} }
    }
}

extension ArtistNameSettingsStore {
    var mergesCollaborativeBinding: Binding<Bool> {
        Binding(
            snapshot: configuration.mergesCollaborativeAlbums,
            set: { self.setMergesCollaborativeAlbums($0) }
        )
    }

    var mergesSameNamedBinding: Binding<Bool> {
        Binding(
            snapshot: configuration.mergesSameNamedAlbums,
            set: { self.setMergesSameNamedAlbums($0) }
        )
    }

    /// iOS 顶栏与页头系统菜单收起回右上角按钮约 0.35s；先给快照值并等菜单收完再改配置与整库分组，
    /// 避免收起中途重建工具栏菜单并阻塞主线程把半收起的玻璃按钮卡在右上角。
    var menuMergesCollaborativeBinding: Binding<Bool> {
        Binding(
            snapshot: configuration.mergesCollaborativeAlbums,
            set: { self.setMergesCollaborativeAlbumsAfterMenuDismissal($0) }
        )
    }

    var menuMergesSameNamedBinding: Binding<Bool> {
        Binding(
            snapshot: configuration.mergesSameNamedAlbums,
            set: { self.setMergesSameNamedAlbumsAfterMenuDismissal($0) }
        )
    }
}

/// 专辑页顶栏菜单里的两个合并开关(只收 Binding,不读环境,满足工具栏环境门禁)。
struct AlbumMergeMenuSection: View {
    @Binding var mergesCollaborative: Bool
    @Binding var mergesSameNamed: Bool

    var body: some View {
        Section {
            Toggle(isOn: $mergesCollaborative) {
                Label("artist_name_settings_merge_collaborative_albums", systemImage: "square.stack")
            }
            .accessibilityIdentifier("albumGrid.mergeCollaborativeAlbums")
            Toggle(isOn: $mergesSameNamed) {
                Label("artist_name_settings_merge_same_named_albums", systemImage: "rectangle.stack")
            }
            .accessibilityIdentifier("albumGrid.mergeSameNamedAlbums")
        }
    }
}
