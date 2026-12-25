import SwiftUI
import PrimuseKit

/// 资料库「发行日期」这一页(iPhone 的分类、Mac 侧栏共用这一个入口,U10)。
/// - 歌曲模型在内存里:照旧是 `ReleaseDateLibraryView`(内存里的专辑分组),一行不改。
/// - 不在内存里而曲库目录答得出:从目录给同样的年代、年份、先后、计数与分布图(`ReleaseDateCatalogQuery`),
///   专辑按页物化,不装模型。
/// - 目录答不了(读不了、读失败):显示加载(已经有一份的照旧显示),读失败的由列表自己隔一段再读 —— 不拿空数组说「没有专辑」。
struct ReleaseDatePage: View {
    @Environment(MusicLibrary.self) private var library
    @State private var catalogList = ReleaseDateCatalogList(retryDelays: AlbumGridCatalogKey.retryDelays)
    @State private var findText = ""
    @State private var collapsedDecades: Set<String> = []

    var body: some View {
        Group {
            if catalogList.hasGivenUp {
                LibraryReadFailedView { catalogList.retry() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if catalogKey != nil {
                // 「在找」按眼前这份列表的条件算:新条件的列表取好之前先留着上一份,不拿没筛的列表当找的结果。
                ReleaseDateCatalogPage(
                    model: catalogList.model, isFinding: catalogList.key.map { !$0.find.isEmpty } ?? false,
                    findText: $findText, collapsedDecades: $collapsedDecades
                )
                .onDisappear { catalogList.pageLeft() }
            } else if library.catalogHost == nil, library.isReady {
                ReleaseDateLibraryView()
            } else {
                MascotLoadingView(.page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: desiredCatalogKey) {
            if let key = desiredCatalogKey {
                updateCatalogList(key)
            } else {
                catalogList.reset()
            }
        }
    }

    private var desiredCatalogKey: ReleaseDateCatalogKey? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        return ReleaseDateCatalogKey(find: findText.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 目录此刻给得出这一页;读失败后先退避重试，用尽后显示 `LibraryReadFailedView`。
    private var catalogKey: ReleaseDateCatalogKey? {
        guard let key = desiredCatalogKey else { return nil }
        return catalogList.failedKey == key ? nil : key
    }

    private func updateCatalogList(_ key: ReleaseDateCatalogKey) {
        guard let host = library.catalogHost else { return }
        catalogList.update(key, host: host, query: ReleaseDateCatalogQuery(
            unknownArtistName: String(localized: "unknown_artist"),
            currentYear: Calendar.current.component(.year, from: Date()),
            find: LibraryFindPolicy.query(key.find)
        ))
    }
}

/// 一组页面条件对应的目录列表(此页只有「在本页里找」一项)。
struct ReleaseDateCatalogKey: Hashable, Sendable {
    let find: String
}

typealias ReleaseDateCatalogList = LibraryCatalogBrowseList<ReleaseDateCatalogQuery, ReleaseDateCatalogKey>

/// 发行日期页在曲库目录上的数据源:`releaseDateBrowseKeys`(与内存里 `ReleaseDateBrowseLayoutBuilder` 同序、同分组),
/// 「在本页里找」按专辑名、艺术家、年份在主线程外按块筛(同内存那一份 `LibraryFindPolicy` 的规则),分段随之重切;
/// 专辑按页物化。
struct ReleaseDateCatalogQuery: LibraryListQuery {
    let unknownArtistName: String
    let currentYear: Int
    var find: LibraryFindPolicy.Query?

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let browse = try catalog.releaseDateBrowseKeys(unknownArtistName: unknownArtistName, currentYear: currentYear)
        guard let find else {
            return LibraryListRows(ids: browse.keys, sections: [], revision: browse.revision, browseSections: browse.sections)
        }
        var keys = ContiguousArray<Int32>()
        var kept: [Int] = []
        var start = 0
        while start < browse.keys.count {
            let end = min(browse.keys.count, start + LibraryScale.maxMaterializedRows)
            let chunk = Array(browse.keys[start..<end])
            // `albums(keys:)` 保持顺序、跳过不在的键:数目对得上就按位置对回键,否则一个个取。
            let albums = try catalog.albums(keys: chunk, visibleCounts: true)
            for (offset, key) in chunk.enumerated() {
                let album: Album?
                if albums.count == chunk.count {
                    album = albums[offset]
                } else {
                    album = try catalog.albums(keys: [key], visibleCounts: true).first
                }
                guard let album, Self.matches(find, album) else { continue }
                keys.append(key)
                kept.append(start + offset)
            }
            start = end
        }
        return LibraryListRows(
            ids: keys, sections: [], revision: browse.revision,
            browseSections: LibraryBrowseLayout<Album>.sections(browse.sections, keeping: kept)
        )
    }

    /// 与内存那一页的「在本页里找」同一组字段。
    static func matches(_ find: LibraryFindPolicy.Query, _ album: Album) -> Bool {
        LibraryFindPolicy.matches(find, fields: [album.displayTitle, album.artistName, album.year.map(String.init)])
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: Album] {
        try LibraryAlbumListQuery(visibleOnly: true).materialize(ids, catalog: catalog, rowCache: rowCache)
    }

    func isAffected(by change: LibraryCatalogChange) -> Bool { true }
}

/// 目录那一份的页面:与 `ReleaseDateLibraryView.content` 同样的页头、分布图、年代与年份标题、网格、点按与菜单,
/// 年份里的专辑按位置从列表模型取(没物化到的先画占位格)。
struct ReleaseDateCatalogPage: View {
    let model: LibraryListModel<ReleaseDateCatalogQuery>?
    let isFinding: Bool
    @Binding var findText: String
    @Binding var collapsedDecades: Set<String>

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    private let favorites = LibraryFavoritesStore.shared
    #if os(iOS)
    @Environment(\.pmHeightClass) private var heightClass
    #endif

    var body: some View {
        Group {
            if let model, !model.isLoading {
                // 「没有专辑」只看整库(没筛的列表,或找的时候目录的专辑计数);计数还没读到时不算没有。
                if model.count == 0, !isFinding || libraryAlbumCount == 0 {
                    EmptyStateView(titleKey: "no_albums", descriptionKey: "no_albums_desc", systemImage: "calendar")
                } else {
                    content(model, outline: ReleaseDateBrowseOutline(
                        sections: model.browseSections, currentYear: Calendar.current.component(.year, from: Date())
                    ))
                }
            } else {
                MascotLoadingView(.page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(iOS)
        .libraryPageFind(text: $findText, prompt: "filter_albums_placeholder")
        #endif
    }

    private var libraryAlbumCount: Int? {
        LibraryHubCatalogCountsModel.shared(for: library)?.readableCounts?.albums
    }

    private func content(_ model: LibraryListModel<ReleaseDateCatalogQuery>, outline: ReleaseDateBrowseOutline) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    #if os(macOS)
                    HStack(alignment: .center, spacing: PMSpace.m) {
                        Text("library_release_date_title")
                            .font(.system(size: 32, weight: .bold))
                            .tracking(-0.5)
                            .foregroundStyle(PMColor.text)
                            .lineLimit(1)
                            .layoutPriority(1)
                        Spacer(minLength: PMSpace.m)
                        MacLibraryFindField(text: $findText, prompt: "filter_albums_placeholder")
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.top, 28)
                    .padding(.bottom, 12)
                    #endif
                    if isFinding, outline.decades.isEmpty {
                        ContentUnavailableView.search(text: findText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    // 找专辑时分布图让开,同内存那一页。
                    if !isFinding {
                        ReleaseDateDistributionChart(
                            bars: outline.chartBars,
                            albumCount: outline.albumCount,
                            title: ReleaseDateLibraryView.title(for:)
                        ) { era in
                            guard outline.decades.contains(where: { $0.era == era }) else { return }
                            collapsedDecades.remove(era.id)
                            pmWithAnimation(.list) {
                                proxy.scrollTo(era.id, anchor: .top)
                            }
                        }
                        .padding(.horizontal, horizontalInset)
                        .padding(.top, 8)
                        .padding(.bottom, 16)
                    }

                    ForEach(outline.decades) { decade in
                        Section {
                            if isFinding || !collapsedDecades.contains(decade.id) {
                                ForEach(decade.years) { @Sendable year in
                                    LazyItemCell {
                                        yearBlock(year, showsHeader: decade.era != .unknown, model: model)
                                    }
                                }
                            }
                        } header: {
                            decadeHeader(decade)
                                .id(decade.id)
                        }
                    }
                }
                .padding(.bottom, 32)
            }
            #if os(iOS)
            .pmExtendsUnderVerticalBar()
            #else
            .background(PMColor.bg.ignoresSafeArea())
            #endif
        }
    }

    private func decadeHeader(_ decade: ReleaseDateBrowseOutline.Decade) -> some View {
        let collapsed = collapsedDecades.contains(decade.id)
        return Button {
            pmWithAnimation(.list) {
                if collapsed { _ = collapsedDecades.remove(decade.id) } else { _ = collapsedDecades.insert(decade.id) }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: ReleaseDateLibraryView.title(for: decade.era))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                Text(verbatim: ReleaseDateLibraryView.albumCountText(decade.albumCount))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
            }
            .padding(.horizontal, horizontalInset)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(pinnedHeaderBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(Text(LocalizedStringKey(
            collapsed ? "library_release_date_collapsed" : "library_release_date_expanded"
        )))
    }

    private func yearBlock(
        _ year: ReleaseDateBrowseOutline.Year, showsHeader: Bool, model: LibraryListModel<ReleaseDateCatalogQuery>
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsHeader, let value = year.year {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: String(value))
                        .font(.headline)
                        .monospacedDigit()
                    Text(verbatim: ReleaseDateLibraryView.albumCountText(year.range.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: gridSpacing) {
                ForEach(year.range, id: \.self) { @Sendable index in
                    LazyItemCell {
                        // 按位置取:还没物化到的先画占位格,同时排期取那一页(`LibraryListModel`)。
                        if let album = model.item(at: index) {
                            albumCell(album)
                        } else {
                            AlbumCardPlaceholder()
                        }
                    }
                }
            }
            .pmCoversExtendUnderVerticalBar()
        }
        .padding(.horizontal, horizontalInset)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .onAppear {
            let end = min(year.range.upperBound, year.range.lowerBound + 48)
            model.prefetch(visibleRange: year.range.lowerBound..<end)
        }
    }

    @ViewBuilder
    private func albumCell(_ album: Album) -> some View {
        #if os(iOS)
        NavigationLink(value: album) {
            AlbumCardView(album: album, usesCoverZoomSource: true)
        }
        .buttonStyle(.pmPressable)
        .contextMenu { albumMenu(album) }
        #else
        NavigationLink(value: album) {
            AlbumCardView(album: album)
        }
        .buttonStyle(.plain)
        .contextMenu { albumMenu(album) }
        .pmScrollingHoverLift()
        #endif
    }

    private func albumMenu(_ album: Album) -> some View {
        LibraryCollectionMenuItems(
            isLiked: favorites.isLiked(album),
            toggleLike: { favorites.toggle(album) },
            songs: { library.albumSongs(album.id) },
            player: player,
            donation: .album(id: album.id)
        )
    }

    // MARK: 尺寸(同 `ReleaseDateLibraryView`)

    private var columns: [GridItem] {
        #if os(iOS)
        [GridItem(.adaptive(minimum: heightClass.value(104, compact: 96)), spacing: 14, alignment: .top)]
        #else
        [GridItem(.adaptive(minimum: 150), spacing: 24, alignment: .top)]
        #endif
    }

    private var gridSpacing: CGFloat {
        #if os(iOS)
        heightClass.value(18, compact: 14)
        #else
        24
        #endif
    }

    private var horizontalInset: CGFloat {
        #if os(iOS)
        16
        #else
        PMSpace.xxxl
        #endif
    }

    private var pinnedHeaderBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        PMColor.bg
        #endif
    }
}
