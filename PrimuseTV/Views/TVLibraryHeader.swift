#if os(tvOS)
import SwiftUI
import PrimuseKit

extension ArtistBrowseMode {
    var title: String {
        switch self {
        case .allArtists: return String(localized: "artist_browse_all")
        case .albumArtists: return String(localized: "artist_browse_album_artists")
        }
    }

    var systemImage: String {
        switch self {
        case .allArtists: return "music.mic"
        case .albumArtists: return "square.stack"
        }
    }
}

extension LibraryAlbumBrowseOrder {
    var title: String {
        switch self {
        case .artist: return String(localized: "artist_label")
        case .title: return String(localized: "title_label")
        case .year: return String(localized: "year_label")
        case .recentlyAdded: return String(localized: "recently_added")
        case .liked: return String(localized: "library_favorite_filter_short")
        }
    }

    var systemImage: String {
        switch self {
        case .artist: return "person"
        // 不用 textformat:它在中文环境下被系统换成「格式」两个字。
        case .title: return "abc"
        case .year: return "calendar"
        case .recentlyAdded: return "clock"
        case .liked: return LikeSymbolStyle.current.outline
        }
    }
}

extension TVLibraryFilter {
    var display: String {
        switch self {
        case .albums: return String(localized: "tab_albums")
        case .songs: return String(localized: "tab_songs")
        case .musicVideos: return String(localized: "library_music_videos_title")
        case .artists: return String(localized: "tab_artists")
        case .genres: return String(localized: "tab_genres")
        case .folders: return TVDiscoveryText.string("folders")
        case .years: return String(localized: "year_label")
        case .recommendations: return PMString("library_recommendations_title")
        case .ranking: return TVDiscoveryText.string("ranking")
        }
    }

    var icon: String {
        switch self {
        case .albums: return "square.stack"
        case .songs: return "music.note"
        case .musicVideos: return "play.rectangle"
        case .artists: return "person.2"
        case .genres: return "guitars"
        case .folders: return "folder"
        case .years: return "calendar"
        case .recommendations: return "sparkles"
        case .ranking: return "chart.bar"
        }
    }

    /// 专辑墙(含年份墙)与艺人墙:页头右边有「每行张数」,网格按它排。
    var isPosterWall: Bool {
        self == .albums || self == .years || self == .artists
    }
}

/// 资料库页头上能停焦点的几颗按钮。值由资料库页持有:网格深处按 Menu、从顶栏按下来又没有记住的卡片时,
/// 焦点都回到 `category`。
enum TVLibraryHeaderControl: Hashable {
    case category, albumOrder, artistBrowse, gridColumns, musicVideoStyle, musicVideoRegion
}

/// 资料库的页头:一行,放在滚动区最上面,往下翻时跟着滚走。
///
/// 左边是「分类」菜单按钮,写着当前分类和数量(它也是这一页的标题);按下弹出系统菜单列出各分类
/// (照设置里的显隐,MV 只在曲库里有 MV 时出现),有环境音时末尾另起一段「环境音」。菜单里不算数量,
/// 开菜单不读整库。右边是当前这面墙的菜单:专辑墙的排序、艺人墙的列法,以及两面墙的每行张数
/// (专辑墙、年份墙还在这里选封面文字);MV 页是曲风、地区两颗筛选。选完菜单收起,焦点回到按下的那颗按钮上。
struct TVLibraryHeader: View {
    @Environment(TVStore.self) private var store
    let filter: TVLibraryFilter
    @Binding var showsLikedArtistsOnly: Bool
    var focus: FocusState<TVLibraryHeaderControl?>.Binding
    /// 从分类菜单选了另一类。
    var onSelect: (TVLibraryFilter) -> Void
    var onOpenAmbient: () -> Void
    /// 「只看收藏的」开关变了。
    var onLikedArtistsChanged: () -> Void
    /// 翻页方式、每行张数或 MV 的筛选马上要变了(资料库页先忘掉记住的卡片,新墙从头排)。
    var onWallLayoutWillChange: () -> Void

    @AppStorage(TVLibraryFilterConfiguration.storageKey)
    private var filterConfigurationRawValue = ""
    @AppStorage(LibraryAlbumBrowseOrder.tvStorageKey)
    private var albumOrderRawValue = LibraryAlbumBrowseOrder.tvDefault.rawValue
    @AppStorage(ArtistBrowseMode.storageKey)
    private var artistBrowseModeRaw = ArtistBrowseMode.allArtists.rawValue
    @AppStorage(AlbumArtistReleaseFilter.storageKey)
    private var hidesSingleOnlyAlbumArtists = false
    @AppStorage(TVBrowseGridMetrics.musicColumnsStorageKey)
    private var wallColumnsSetting = TVBrowseGridMetrics.music.columns
    @AppStorage(TVLibraryCoverTitleMode.storageKey)
    private var coverTitleModeRawValue = TVLibraryCoverTitleMode.default.rawValue
    @AppStorage(TVAlbumPagePlan.storageKey) private var paged = TVAlbumPagePlan.defaultPaged
    @State private var artistNameSettings = ArtistNameSettingsStore.shared

    var body: some View {
        HStack(spacing: 14) {
            categoryMenu
            Spacer(minLength: 24)
            if filter == .albums {
                albumOrderMenu
            }
            if filter == .artists {
                artistBrowseMenu
            }
            if filter.isPosterWall {
                gridColumnsMenu
            }
            if filter == .musicVideos, let options = store.musicVideoFilterOptions {
                if options.offersStyles {
                    musicVideoFilterMenu(.musicVideoStyle, systemImage: "guitars", options: options.styles, choice: \.style)
                        .accessibilityIdentifier("tv.library.musicVideoStyle")
                }
                if options.offersRegions {
                    musicVideoFilterMenu(.musicVideoRegion, systemImage: "globe", options: options.regions, choice: \.region)
                        .accessibilityIdentifier("tv.library.musicVideoRegion")
                }
            }
        }
        .task(id: filter == .musicVideos ? store.musicVideoClassificationKey : nil) {
            if filter == .musicVideos { await store.classifyMusicVideos() }
        }
        // 换到别的分类就清掉筛选:下次进来少了一半 MV,容易以为丢了。
        .onChange(of: filter) { old, _ in
            if old == .musicVideos { store.musicVideoBrowse.filter = MusicVideoFilter() }
        }
        // 网格第一行往上按,落在这一行里离得最近的那颗按钮上。
        .focusSection()
    }

    private var albumOrder: LibraryAlbumBrowseOrder { .resolved(albumOrderRawValue) }
    private var artistBrowseMode: ArtistBrowseMode { .resolved(artistBrowseModeRaw) }

    /// 按钮上的数量:只算当前这一类,用现有的计数。流派、文件夹、年份、推荐、排行只写名字。
    private var categoryCount: Int? {
        switch filter {
        case .albums:
            // 选「喜欢」时数的是墙上那几张,不是整库。
            return albumOrder == .liked
                ? store.albumBrowseLayout(.liked)?.items.count ?? 0
                : store.visibleAlbumCount
        case .artists:
            return showsLikedArtistsOnly
                ? store.likedArtistBrowseLayout(artistBrowseMode).items.count
                : store.browsableArtistCount(artistBrowseMode)
        case .songs:
            return store.musicSongCount
        case .musicVideos:
            // 和下面的列表共用一份按修订号缓存的 id,不另查一次库;筛选之后数的是列出来的那几支。
            return store.shownMusicVideoSongIDs.count
        case .genres, .folders, .years, .recommendations, .ranking:
            return nil
        }
    }

    private var categoryMenu: some View {
        let countText = categoryCount.map { TVFmt.count($0) }
        return Menu {
            TVDeferredMenuContent {
                Section(String(localized: "tv_library_category")) {
                    let configuration = TVLibraryFilterConfiguration.decode(filterConfigurationRawValue)
                    ForEach(configuration.menuFilters(hasMusicVideoContent: store.library.hasMusicVideoContent)) { item in
                        Toggle(isOn: Binding(get: { item == filter }, set: { _ in onSelect(item) })) {
                            Label(item.display, systemImage: item.icon)
                        }
                    }
                }
                // 环境音不是一面墙:点开是一份列表,点一段就循环着放(`TVStore.followAmbientPlayMode`)。
                if store.library.hasAmbientContent {
                    Section {
                        Button(action: onOpenAmbient) {
                            Label(String(localized: "listening_space_ambient"), systemImage: ListeningSpace.ambient.systemImage)
                        }
                    }
                }
            }
        } label: {
            TVLibraryCategoryLabel(
                title: filter.display, count: countText, systemImage: filter.icon,
                isFocused: focus.wrappedValue == .category
            )
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused(focus, equals: .category)
        .focusEffectDisabled()
        .accessibilityLabel(Text("tv_library_category"))
        .accessibilityValue(Text(verbatim: countText.map { filter.display + " · " + $0 } ?? filter.display))
        .accessibilityIdentifier("tv.library.category")
    }

    /// 页头右边的一颗菜单按钮:外观同电台的筛选胶囊(不画选中色,聚焦时反白),按下弹出系统菜单。
    /// 菜单里的选项用 `Toggle`,当前那一项带勾(同播放页长按菜单里的睡眠定时)。
    private func headerMenu<Content: View>(
        _ control: TVLibraryHeaderControl, title: String, systemImage: String, @ViewBuilder content: () -> Content
    ) -> some View {
        let items = content()
        return Menu { items } label: {
            TVFilterChipLabel(title: title, systemImage: systemImage, isFocused: focus.wrappedValue == control)
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused(focus, equals: control)
        .focusEffectDisabled()
    }

    /// MV 页的一颗筛选菜单。不筛时写菜单的名字,选了之后写选的那一档;每一项后面是有几支。
    private func musicVideoFilterMenu<Value: MusicVideoFilterValue>(
        _ control: TVLibraryHeaderControl, systemImage: String, options: [MusicVideoFilterOptions.Option<Value>],
        choice: WritableKeyPath<MusicVideoFilter, MusicVideoFilter.Choice<Value>>
    ) -> some View {
        func text(_ key: String) -> String { String(localized: String.LocalizationValue(key)) }
        let selected = store.musicVideoBrowse.filter[keyPath: choice]
        return headerMenu(
            control, title: text(selected == .any ? Value.menuTitleKey : selected.titleKey), systemImage: systemImage
        ) {
            Section(text(Value.menuTitleKey)) {
                ForEach(options, id: \.choice) { option in
                    Toggle(isOn: Binding(get: { option.choice == selected }, set: { _ in
                        guard option.choice != selected else { return }
                        onWallLayoutWillChange()
                        store.musicVideoBrowse.filter[keyPath: choice] = option.choice
                    })) {
                        Text(verbatim: "\(text(option.choice.titleKey)) (\(TVFmt.count(option.count)))")
                    }
                }
            }
        }
        .accessibilityLabel(Text(verbatim: text(Value.menuTitleKey)))
        .accessibilityValue(Text(verbatim: text(selected.titleKey)))
    }

    /// 专辑墙的排序方式与合并选项。选了别的排序,网格从头排(见资料库页的 `onChange(of: albumOrderRawValue)`)。
    private var albumOrderMenu: some View {
        headerMenu(.albumOrder, title: Self.sortChipTitle(albumOrder), systemImage: "arrow.up.arrow.down") {
            Section(String(localized: "sort_by")) {
                // 「喜欢」只在有喜欢的专辑（或正选着它）时出现。
                ForEach(LibraryAlbumBrowseOrder.allCases.filter {
                    $0 != .liked || albumOrder == .liked || LibraryFavoritesStore.shared.hasLikedAlbums
                }, id: \.self) { order in
                    Toggle(isOn: Binding(get: { order == albumOrder }, set: { _ in albumOrderRawValue = order.rawValue })) {
                        Label(order.title, systemImage: order.systemImage)
                    }
                }
            }
            Section {
                Toggle(isOn: Binding(
                    get: { artistNameSettings.configuration.mergesCollaborativeAlbums },
                    set: { artistNameSettings.setMergesCollaborativeAlbums($0) }
                )) {
                    Label("artist_name_settings_merge_collaborative_albums", systemImage: "square.stack")
                }
                Toggle(isOn: Binding(
                    get: { artistNameSettings.configuration.mergesSameNamedAlbums },
                    set: { artistNameSettings.setMergesSameNamedAlbums($0) }
                )) {
                    Label("artist_name_settings_merge_same_named_albums", systemImage: "rectangle.stack")
                }
            }
        }
        .accessibilityLabel(Text("sort_by"))
        .accessibilityValue(Text(albumOrder.title))
        .accessibilityIdentifier("tv.library.albumOrder")
    }

    /// 排序按钮上的字:「按艺术家」而不是「艺术家」,不和分类名「艺术家」「年份」撞名。
    /// 菜单里有「排序方式」标题,选项照旧用短名。
    private static func sortChipTitle(_ order: LibraryAlbumBrowseOrder) -> String {
        switch order {
        case .artist: return String(localized: "tv_library_sort_by_artist")
        case .title: return String(localized: "tv_library_sort_by_title")
        case .year: return String(localized: "tv_library_sort_by_year")
        case .recentlyAdded, .liked: return order.title
        }
    }

    /// 艺人墙列全部艺人还是只列专辑艺人;「只看收藏的」也收在这个菜单里,
    /// 有喜欢的艺人(或正开着)才出现。开着时按钮换成实心心形,标题后缀「收藏」。
    private var artistBrowseMenu: some View {
        var chipTitle = artistBrowseMode.title
        if showsLikedArtistsOnly {
            chipTitle += " · " + String(localized: "library_favorite_filter_short")
        }
        return headerMenu(
            .artistBrowse,
            title: chipTitle,
            systemImage: showsLikedArtistsOnly ? LikeSymbolStyle.current.filled : "line.3.horizontal.decrease"
        ) {
            Section(String(localized: "artist_browse_mode")) {
                ForEach(ArtistBrowseMode.allCases, id: \.self) { mode in
                    Toggle(isOn: Binding(
                        get: { mode == artistBrowseMode },
                        set: { _ in artistBrowseModeRaw = mode.rawValue }
                    )) {
                        Label(mode.title, systemImage: mode.systemImage)
                    }
                }
            }
            if artistBrowseMode == .albumArtists {
                Section {
                    Toggle(isOn: $hidesSingleOnlyAlbumArtists) {
                        Label(String(localized: "artist_browse_hide_singles_only"), systemImage: "square.stack")
                    }
                }
            }
            if showsLikedArtistsOnly || LibraryFavoritesStore.shared.hasLikedArtists {
                Section {
                    Toggle(isOn: Binding(
                        get: { showsLikedArtistsOnly },
                        set: { isOn in
                            showsLikedArtistsOnly = isOn
                            onLikedArtistsChanged()
                        }
                    )) {
                        Label(String(localized: "library_favorite_filter"), systemImage: LikeSymbolStyle.current.outline)
                    }
                }
            }
        }
        .accessibilityLabel(Text("artist_browse_mode"))
        .accessibilityValue(Text(chipTitle))
        .accessibilityIdentifier("tv.library.artistMode")
    }

    /// 专辑墙(含年份墙)、艺人墙每行几张:张数越多海报越小,一屏看得越多。换了之后网格按新列数从头排。
    /// 专辑墙、年份墙在这里还选封面文字:聚焦时浮在封面底部,或者一直写在封面下面(一行)。
    /// 艺人墙是圆头像,不认名字,名字一直写着,不列这一段。
    private var gridColumnsMenu: some View {
        let current = TVBrowseGridMetrics.music(columns: wallColumnsSetting).columns
        let coverTitles = TVLibraryCoverTitleMode.resolved(coverTitleModeRawValue)
        return headerMenu(
            .gridColumns,
            title: Self.gridColumnsTitle(current),
            systemImage: "square.grid.3x3"
        ) {
            if filter != .artists {
                Section(String(localized: "artist_layout")) {
                    Toggle(PMString("ext.tv.library.paged"), isOn: Binding(
                        get: { paged }, set: { _ in setPaging(true) }
                    ))
                    Toggle(String(localized: "search_display_continuous"), isOn: Binding(
                        get: { !paged }, set: { _ in setPaging(false) }
                    ))
                }
            }
            Section(String(localized: "tv_library_grid_columns")) {
                ForEach(TVBrowseGridMetrics.musicColumnOptions, id: \.self) { count in
                    Toggle(isOn: Binding(
                        get: { count == current },
                        set: { _ in
                            guard count != current else { return }
                            onWallLayoutWillChange()
                            wallColumnsSetting = count
                        }
                    )) {
                        Text(Self.gridColumnsTitle(count))
                    }
                }
            }
            if filter != .artists {
                Section(String(localized: "tv_library_cover_titles")) {
                    ForEach(TVLibraryCoverTitleMode.allCases, id: \.self) { mode in
                        Toggle(isOn: Binding(
                            get: { mode == coverTitles },
                            set: { _ in coverTitleModeRawValue = mode.rawValue }
                        )) {
                            Text(Self.coverTitlesTitle(mode))
                        }
                    }
                }
            }
        }
        .accessibilityLabel(Text("tv_library_grid_columns"))
        .accessibilityValue(Text(Self.gridColumnsTitle(current)))
        .accessibilityIdentifier("tv.library.gridColumns")
    }

    private func setPaging(_ enabled: Bool) {
        guard paged != enabled else { return }
        onWallLayoutWillChange()
        paged = enabled
    }

    private static func gridColumnsTitle(_ count: Int) -> String {
        String(format: String(localized: "tv_library_grid_columns_format"), count)
    }

    private static func coverTitlesTitle(_ mode: TVLibraryCoverTitleMode) -> String {
        switch mode {
        case .onFocus: return String(localized: "tv_library_cover_titles_on_focus")
        case .always: return String(localized: "tv_library_cover_titles_always")
        }
    }
}

/// 页头左边那颗「分类」按钮:分类图标、名字(大一号,它也是这一页的标题)、数量和向下的箭头。
/// 外观同右边的菜单胶囊:平时卡片底,聚焦时反白;焦点态只换颜色,不增删元素。
private struct TVLibraryCategoryLabel: View {
    let title: String
    let count: String?
    let systemImage: String
    let isFocused: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 26, weight: .semibold))
            Text(title)
                .tvFont(.sectionTitle)
            if let count {
                Text(verbatim: "· " + count)
                    .tvFont(size: 26, relativeTo: .title3)
                    .opacity(0.72)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 18, weight: .bold))
                .opacity(0.72)
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minHeight: 64)
        .padding(.horizontal, 22)
        .foregroundStyle(isFocused ? TVColor.onFocusFill : TVColor.text)
        .background(isFocused ? TVColor.focusFill : TVColor.card, in: .rect(cornerRadius: 14))
        .tvFocusRing(isFocused, radius: 14, scale: 1.04, lift: 0)
    }
}
#endif
