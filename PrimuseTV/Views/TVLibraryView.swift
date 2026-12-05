#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 资料库网格的浏览位置。播放专辑会切到「正在播放」,资料库整页随之移出视图树;
/// 回来时靠它把渲染范围、滚动位置和焦点放回上次那张卡片,不再从头找起。
/// 普通引用类型而非 @Observable:焦点每挪一格就写一次,不能因此让资料库整页重算。
@MainActor
final class TVLibraryBrowseMemory {
    var albumID: String?
    var artistID: String?
    /// 上次聚焦的专辑 / 艺人在墙上的位置,同歌曲页:只用来免掉整墙逐个找。
    var albumIndex: Int?
    var artistIndex: Int?
    /// 歌曲页上次聚焦的那首和它在列表里的位置(位置只用来免掉几十万首里逐个找)。
    var songID: String?
    var songIndex: Int?
    /// MV 页上次聚焦的那首和它的位置,同歌曲页。
    var musicVideoSongID: String?
    var musicVideoSongIndex: Int?
    /// 从哪张专辑页开始播放、点的是哪一首。播放页按 Menu 回来时先回到这张专辑页、
    /// 焦点落在那一首,再按一次才回海报墙;在专辑页里按 Menu 关掉就清空。
    var albumDetailID: String?
    var albumDetailSongID: String?
    /// 同上,从艺人页开始播放的:回来先重开这位艺人的页。
    var artistDetail: TVArtist?
    var artistDetailSongID: String?
    /// 同上,从流派 / 排行点开的那一组歌(`TVSongCollectionView`)里开始播放的。
    var collectionDetail: TVBrowseDestination?
    var collectionDetailSongID: String?
    /// 流派墙上点开过的那一格:关掉流派页、从播放页回来时焦点回到它。
    var genreID: String?
    /// 文件夹页停在哪一层(经顶栏换页再回来也还在这一层),和在这里开播的那首。
    var folderPath: [LibraryFolderNodeID] = []
    var folderSongID: String?
    /// 只有从播放页按 Menu 回来的那一次才重开详情页;经顶栏换页再回来不弹。
    var restoresAfterPlayer = false

    /// 开播时记下新的那一页之前,先忘掉上一次从别的详情页开播的记录。
    func forgetDetails() {
        albumDetailID = nil
        albumDetailSongID = nil
        artistDetail = nil
        artistDetailSongID = nil
        collectionDetail = nil
        collectionDetailSongID = nil
        folderSongID = nil
    }
}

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
}

enum TVLibraryBackgroundWorkPolicy {
    static func refreshesRecommendations(for filter: TVLibraryView.Filter) -> Bool {
        filter == .recommendations
    }
}

/// tvOS 资料库 — 筛选条 + 网格(对应 tvos.jsx 的 TVLibraryArtboard)。
struct TVLibraryView: View {
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var openPlayer: () -> Void = {}
    var onReturnToTabs: () -> Void = {}
    var onModalActivityChanged: (Bool) -> Void = { _ in }

    /// 筛选条上的项与显隐规则在 Kit(`TVLibraryFilter`),推荐、排行默认收起。
    /// 电台已是与音乐并列的一级页(TVRadioPageView),不再是资料库里的一个筛选。
    typealias Filter = TVLibraryFilter
    @Binding var filter: Filter
    // crash-pattern: allow library-array-property 资料库推荐筛选页候选池(调用 store.recommendationCandidates(limit: 24),上界 24 首)
    @State private var recommendationCandidates: [Song] = []
    @State private var aiRecommendation = AIRecommendationViewModel()
    @AppStorage(AIRecommendationIntentStoragePolicy.storageKey)
    private var customRecommendationIntentsRawValue = ""
    @AppStorage(AIRecommendationIntentPresetVisibilityPolicy.storageKey)
    private var hiddenRecommendationPresetsRawValue = ""
    /// 手机、Mac 推荐页上改过的内置方向(名字、提示词),经 iCloud 同步过来。
    @AppStorage(AIRecommendationIntentPresetOverridePolicy.storageKey)
    private var recommendationPresetOverridesRawValue = ""
    @AppStorage(AIRecommendationIntentSelectionPolicy.storageKey)
    private var selectedRecommendationIntentID =
        AIRecommendationIntentSelectionPolicy.defaultSelectionID
    @FocusState private var focusedFilter: Filter?
    /// 筛选条末尾那颗「环境音」(有环境音时才有)。
    @FocusState private var focusesAmbientChip: Bool
    /// 网格里的专辑 / 艺人卡片,值见 `albumFocusID` / `artistFocusID`。
    @FocusState private var focusedGridItem: String?
    @AppStorage(LibraryAlbumBrowseOrder.tvStorageKey)
    private var albumOrderRawValue = LibraryAlbumBrowseOrder.tvDefault.rawValue
    @State private var artistNameSettings = ArtistNameSettingsStore.shared
    @AppStorage(TVLibraryFilterConfiguration.storageKey)
    private var filterConfigurationRawValue = ""
    @AppStorage(ArtistBrowseMode.storageKey)
    private var artistBrowseModeRaw = ArtistBrowseMode.allArtists.rawValue
    @AppStorage(AlbumArtistReleaseFilter.storageKey)
    private var hidesSingleOnlyAlbumArtists = false
    /// 专辑墙(含年份墙)与艺人墙每行几张,见 `TVBrowseGridMetrics.music(columns:)`。
    @AppStorage(TVBrowseGridMetrics.musicColumnsStorageKey)
    private var wallColumnsSetting = TVBrowseGridMetrics.music.columns
    /// 筛选行右端的几个菜单按钮(排序 / 列法 / 每行张数)。
    @FocusState private var focusedStripMenu: StripMenu?
    /// 右侧字母栏上的焦点;有值时网格中央浮出这个字母。
    @FocusState private var focusedIndexBucket: String?
    /// 网格里当前聚焦的卡片属于哪个字母,字母栏据此点亮。
    @State private var currentIndexBucket: String?
    @State private var gridJumpRequest: TVGridJumpRequest?
    @State private var selectedArtist: TVArtist?
    /// 艺人墙「只看喜欢」。
    @State private var showsLikedArtistsOnly = false
    @State private var opensPlayerAfterArtistDismissal = false
    @State private var selectedAlbum: TVAlbum?
    /// 从播放页回来重开专辑页时,焦点要落到的那一首。
    @State private var reopenedAlbumSongID: String?
    /// 同上,重开的艺人页 / 那一组歌里焦点要落到的那一首。
    @State private var reopenedArtistSongID: String?
    @State private var reopenedCollectionSongID: String?
    /// 流派 / 排行点开的那一组歌。
    @State private var selectedCollection: TVBrowseDestination?
    @State private var opensPlayerAfterCollectionDismissal = false
    /// 从播放页回来、文件夹页要把焦点放回的那首(只这一次)。
    @State private var folderReturnSongID: String?

    #if DEBUG
    /// 截图用的 `albumDetail` 只在首次进资料库时打开一次。
    @MainActor private static var didOpenDebugAlbumDetail = false
    #endif

    var focusRequest = 0
    var browseMemory = TVLibraryBrowseMemory()

    var body: some View {
        GeometryReader { geo in
            let indexSections = letterIndexSections
            let indexBarSpace = indexSections.isEmpty ? 0 : TVLetterIndexBar.width + Self.indexBarGap
            let cell = gridMetrics.cellWidth(pageWidth: geo.size.width - indexBarSpace)
            VStack(alignment: .leading, spacing: 24) {
                filterStrip(trailingInset: indexBarSpace)
                ScrollViewReader { proxy in
                    HStack(alignment: .top, spacing: Self.indexBarGap) {
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 30) {
                                titleRow
                                    .id("tv.library.contentTop")
                                grid(cell: cell, proxy: proxy, onFolderNavigation: {
                                    proxy.scrollTo("tv.library.contentTop", anchor: .top)
                                })
                            }
                            .padding(.horizontal, TVBrowseGridMetrics.edgeInset)
                            .padding(.top, 8)
                            .padding(.bottom, TVSpace.pageBottom)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .focusSection()
                        .overlay { TVLetterIndexWatermark(bucket: focusedIndexBucket) }
                        .onAppear { revealBrowseAnchor(with: proxy) }
                        .id(filter)
                        // 换筛选时新的一面墙淡入、轻轻升上来;旧的那面直接拿掉,不和新的叠着
                        // 一起画。焦点这时停在筛选胶囊上,两面墙里都没有焦点。
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .offset(y: 24)),
                            removal: .identity
                        ))
                        if !indexSections.isEmpty {
                            TVLetterIndexBar(
                                availableBuckets: Set(indexSections.map(\.bucket)),
                                currentBucket: currentIndexBucket,
                                focusedBucket: $focusedIndexBucket,
                                onSelect: jumpToIndexBucket
                            )
                            .frame(maxHeight: .infinity, alignment: .center)
                        }
                    }
                    .animation(reduceMotion ? nil : TVPageMotion.animation, value: filter)
                }
            }
            .padding(.horizontal, TVSpace.pageH)
            .padding(.top, TVSpace.pageTop)
        }
        .background(TVColor.bg)
        // 焦点停在网格深处时,第一次 Menu 先回到筛选条(网格位置不动),再按一次才回顶栏。
        // 排序 / 列法 / 每行张数这几个菜单就在筛选条右端,从它们按 Menu 直接回顶栏。
        .onExitCommand {
            if focusedGridItem != nil || focusedIndexBucket != nil {
                focusedFilter = filter
            } else {
                onReturnToTabs()
            }
        }
        .onChange(of: focusRequest) { restoreContentFocus() }
        .task(id: BrowseLayoutRequest(
            filter: filter,
            albumOrder: wallOrder,
            artistMode: artistBrowseMode,
            hidesSingleOnlyAlbumArtists: hidesSingleOnlyAlbumArtists,
            revision: filter == .albums || filter == .years
                ? store.albumBrowseRevision(wallOrder)
                : filter == .artists ? store.artistBrowseRevision(artistBrowseMode)
                : filter == .songs ? store.songBrowseRevision : store.libraryBrowseRevision
        )) {
            switch filter {
            case .albums, .years: await store.prepareAlbumBrowseLayout(wallOrder)
            case .artists: await store.prepareArtistBrowseLayout(artistBrowseMode)
            case .songs: await store.prepareSongBrowseLayout()
            default: break
            }
        }
        .onChange(of: filter) { _, _ in resetLetterIndex() }
        .onAppear(perform: leaveHiddenFilter)
        .onChange(of: store.library.hasMusicVideoContent) { _, _ in leaveHiddenFilter() }
        .onChange(of: filterConfigurationRawValue) { _, _ in leaveHiddenFilter() }
        .onChange(of: artistBrowseModeRaw) { _, _ in
            // 换了列法,上次停的那位可能已经不在墙上;网格从头开始,焦点留在列法菜单上。
            browseMemory.artistID = nil
            resetLetterIndex()
        }
        .onChange(of: hidesSingleOnlyAlbumArtists) { _, _ in
            browseMemory.artistID = nil
            resetLetterIndex()
        }
        .onChange(of: albumOrderRawValue) { _, _ in
            // 换了排序方式,上次停的那张卡片在新顺序里的位置没有意义;网格从头开始,
            // 焦点留在排序菜单上。
            browseMemory.albumID = nil
            resetLetterIndex()
        }
        .onAppear(perform: normalizeRecommendationIntentSelectionIfNeeded)
        .onChange(of: selectedRecommendationIntentID) { _, _ in
            normalizeRecommendationIntentSelectionIfNeeded()
        }
        .onChange(of: customRecommendationIntentsRawValue) { _, _ in
            normalizeRecommendationIntentSelectionIfNeeded()
        }
        .onChange(of: hiddenRecommendationPresetsRawValue) { _, _ in
            normalizeRecommendationIntentSelectionIfNeeded()
        }
        .task(id: recommendationTaskKey) {
            guard TVLibraryBackgroundWorkPolicy.refreshesRecommendations(for: filter) else {
                return
            }
            let candidates = await store.recommendationCandidates(limit: 24)
            guard !Task.isCancelled,
                  TVLibraryBackgroundWorkPolicy.refreshesRecommendations(for: filter) else {
                return
            }
            recommendationCandidates = candidates
            await aiRecommendation.refresh(
                scene: .automatic,
                intent: selectedRecommendationIntent?.semanticIntent,
                candidates: candidates,
                using: intelligence,
                reuseSurface: .tvLibrary
            )
        }
        .tvFullScreenCover(item: $selectedArtist, onDismiss: finishArtistDismissal) { artist in
            TVArtistDetailView(
                artist: artist,
                openPlayer: {
                    browseMemory.forgetDetails()
                    browseMemory.artistDetail = artist
                    browseMemory.artistDetailSongID = store.currentSongID
                    opensPlayerAfterArtistDismissal = true
                },
                initialFocusSongID: reopenedArtistSongID
            )
                .environment(store)
        }
        .onChange(of: selectedArtist) { _, artist in
            onModalActivityChanged(artist != nil)
        }
        .onDisappear {
            if selectedArtist != nil {
                onModalActivityChanged(false)
            }
        }
        .tvFullScreenCover(item: $selectedCollection, onDismiss: finishCollectionDismissal) { destination in
            TVSongCollectionView(
                destination: destination,
                openPlayer: {
                    browseMemory.forgetDetails()
                    browseMemory.collectionDetail = destination
                    browseMemory.collectionDetailSongID = store.currentSongID
                    opensPlayerAfterCollectionDismissal = true
                },
                initialFocusSongID: reopenedCollectionSongID
            )
                .environment(store)
        }
        .onChange(of: selectedCollection != nil) { _, active in
            onModalActivityChanged(active)
        }
        .onDisappear {
            if selectedCollection != nil {
                onModalActivityChanged(false)
            }
        }
        .modifier(TVAlbumDetailPresenter(
            album: $selectedAlbum,
            openPlayer: openPlayer,
            onPresentationChanged: onModalActivityChanged,
            initialFocusSongID: reopenedAlbumSongID,
            onPlaybackStarted: { albumID, songID in
                browseMemory.forgetDetails()
                browseMemory.albumDetailID = albumID
                browseMemory.albumDetailSongID = songID
            },
            onClosed: {
                browseMemory.albumDetailID = nil
                browseMemory.albumDetailSongID = nil
                reopenedAlbumSongID = nil
                restoreContentFocus()
            }
        ))
        .onAppear(perform: reopenDetailAfterPlayer)
        #if DEBUG
        .task {
            guard TVDebugLaunch.screen == "albumDetail", !Self.didOpenDebugAlbumDetail else { return }
            Self.didOpenDebugAlbumDetail = true
            var tries = 0
            while store.albums.isEmpty && tries < 25 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                tries += 1
            }
            // TV_ALBUM_DETAIL=<专辑名片段> 打开指定的专辑;TV_ALBUM_DETAIL_PLAY=1 进页后播第一首
            // (留在专辑页,看正在播放那一行)。
            let environment = ProcessInfo.processInfo.environment
            let wanted = environment["TV_ALBUM_DETAIL"].flatMap { name in
                store.albums.first { $0.title.localizedCaseInsensitiveContains(name) }
            }
            selectedAlbum = wanted
                ?? store.albums.first { (4...40).contains(store.songIDs(forAlbum: $0.id).count) }
                ?? store.albums.first
            if environment["TV_ALBUM_DETAIL_PLAY"] == "1", let album = selectedAlbum {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let songIDs = store.songIDs(forAlbum: album.id)
                if let first = songIDs.first.flatMap({ store.song($0) }) {
                    _ = store.play(first, in: songIDs)
                }
            }
        }
        .task {
            // 截图用:TV_SCREEN=libraryIndex 等专辑墙排好后从字母栏跳到 TV_INDEX_JUMP(默认 M)。
            // TV_LIBRARY_FILTER=artists 看艺人墙,TV_ALBUM_ORDER=title|artist|year|recentlyAdded 换排序。
            guard TVDebugLaunch.screen == "libraryIndex", !Self.didRunDebugIndexJump else { return }
            Self.didRunDebugIndexJump = true
            let environment = ProcessInfo.processInfo.environment
            if let order = environment["TV_ALBUM_ORDER"].flatMap(LibraryAlbumBrowseOrder.init(rawValue:)) {
                albumOrderRawValue = order.rawValue
            }
            // TV_LIBRARY_FILTER=artists|years 换到艺人墙 / 年份墙。
            if let requested = environment["TV_LIBRARY_FILTER"].flatMap(Filter.init(rawValue:)) {
                filter = requested
            }
            // TV_LIKED_ARTISTS=1:艺人墙只看喜欢的。
            if environment["TV_LIKED_ARTISTS"] == "1" { showsLikedArtistsOnly = true }
            // TV_ARTIST_MODE=albumArtists|allArtists:艺人墙的列法。
            if let mode = environment["TV_ARTIST_MODE"].flatMap(ArtistBrowseMode.init(rawValue:)) {
                artistBrowseModeRaw = mode.rawValue
            }
            // TV_GRID_COLUMNS=4…7:专辑 / 艺人墙每行几张。
            if let columns = environment["TV_GRID_COLUMNS"].flatMap({ Int($0) }) {
                wallColumnsSetting = columns
            }
            let bucket = environment["TV_INDEX_JUMP"] ?? "M"
            guard bucket != "-" else { return }
            var tries = 0
            while letterIndexSections.isEmpty && tries < 50 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                tries += 1
            }
            try? await Task.sleep(nanoseconds: 800_000_000)
            let target = letterIndexSections.first { $0.bucket >= bucket }?.bucket ?? letterIndexSections.last?.bucket
            if let target { jumpToIndexBucket(target) }
        }
        #endif
    }

    #if DEBUG
    @MainActor private static var didRunDebugIndexJump = false
    #endif

    private static let indexBarGap: CGFloat = 16

    private var albumOrder: LibraryAlbumBrowseOrder { .resolved(albumOrderRawValue) }
    private var artistBrowseMode: ArtistBrowseMode { .resolved(artistBrowseModeRaw) }

    /// 专辑墙实际用的排序:「年份」筛选就是按年份排、按年代分段的专辑墙。
    private var wallOrder: LibraryAlbumBrowseOrder { filter == .years ? .year : albumOrder }

    /// 专辑墙(含年份墙)与艺人墙:筛选行右端多一个「每行几张」菜单,网格按它排。
    private var showsWallControls: Bool {
        filter == .albums || filter == .years || filter == .artists
    }

    /// 网格的尺子。只有专辑 / 艺人墙跟「每行几张」走;其余筛选不用它排卡片,照旧一行四张。
    private var gridMetrics: TVBrowseGridMetrics {
        showsWallControls ? .music(columns: wallColumnsSetting) : .music
    }

    private enum StripMenu: Hashable {
        case albumOrder, artistBrowse, gridColumns
    }

    private var filterConfiguration: TVLibraryFilterConfiguration {
        .decode(filterConfigurationRawValue)
    }

    /// 停在被关掉的筛选上(设置里刚关、或从旧版本带过来)就回到专辑墙。MV 页在曲库里
    /// 一个 MV 都没有时也一样。
    private func leaveHiddenFilter() {
        var resolved = filterConfiguration.resolved(filter)
        if resolved == .musicVideos, !store.library.hasMusicVideoContent { resolved = .albums }
        if resolved != filter { filter = resolved }
    }

    /// 筛选条上实际摆出来的项:「MV」只在曲库里有 MV 时出现。
    private var stripFilters: [TVLibraryFilter] {
        let visible = filterConfiguration.visibleFilters
        guard !store.library.hasMusicVideoContent else { return visible }
        return visible.filter { $0 != .musicVideos }
    }

    /// 专辑墙分段的标题:按年份排时分段是年代(和手机上「发行日期」页同一套),其余是首字母。
    private static func albumSectionTitle(_ bucket: String) -> String {
        switch ReleaseDateBrowseLayout.Era(id: bucket) {
        case .decade(let start):
            String(format: String(localized: "library_release_date_decade_format"), start)
        case .earlier:
            String(
                format: String(localized: "library_release_date_earlier_format"),
                ReleaseDateBrowseLayoutBuilder.earliestDecade
            )
        case .unknown:
            String(localized: "library_release_date_unknown")
        case nil:
            bucket
        }
    }

    private struct BrowseLayoutRequest: Equatable {
        let filter: Filter
        let albumOrder: LibraryAlbumBrowseOrder
        let artistMode: ArtistBrowseMode
        let hidesSingleOnlyAlbumArtists: Bool
        let revision: Int
    }

    /// 当前网格的首字母分段;没有(其他筛选、按年份 / 最近添加)时不显示字母栏。
    private var letterIndexSections: [LibraryBrowseSection] {
        switch filter {
        case .albums:
            guard albumOrder.hasLetterIndex else { return [] }
            return store.albumBrowseLayout(albumOrder)?.sections ?? []
        case .artists:
            guard !showsLikedArtistsOnly else { return [] }
            return store.artistBrowseLayout(artistBrowseMode)?.sections ?? []
        case .songs:
            return store.songBrowseLayout()?.sections ?? []
        default:
            return []
        }
    }

    /// 从播放页按 Menu 回来:起播的那张专辑页 / 艺人页 / 那一组歌不带动画地重新挂上,
    /// 焦点落回刚播的那首;在文件夹里开播的,文件夹页自己把焦点放回那首。
    private func reopenDetailAfterPlayer() {
        let restores = browseMemory.restoresAfterPlayer
        browseMemory.restoresAfterPlayer = false
        guard restores else {
            browseMemory.forgetDetails()
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        if let albumID = browseMemory.albumDetailID, let album = store.album(albumID) {
            reopenedAlbumSongID = browseMemory.albumDetailSongID
            withTransaction(transaction) { selectedAlbum = album }
        } else if let artist = browseMemory.artistDetail, !store.songs(forArtistID: artist.id).isEmpty {
            reopenedArtistSongID = browseMemory.artistDetailSongID
            withTransaction(transaction) { selectedArtist = artist }
        } else if let destination = browseMemory.collectionDetail {
            reopenedCollectionSongID = browseMemory.collectionDetailSongID
            withTransaction(transaction) { selectedCollection = destination }
        } else if filter == .folders, let songID = browseMemory.folderSongID {
            folderReturnSongID = songID
        } else {
            browseMemory.forgetDetails()
        }
    }

    private func jumpToIndexBucket(_ bucket: String) {
        currentIndexBucket = bucket
        gridJumpRequest = TVGridJumpRequest(bucket: bucket, serial: (gridJumpRequest?.serial ?? 0) + 1)
    }

    private func noteFocusedSection(_ bucket: String) {
        if currentIndexBucket != bucket { currentIndexBucket = bucket }
    }

    private func resetLetterIndex() {
        currentIndexBucket = nil
        gridJumpRequest = nil
    }

    private static func albumFocusID(_ id: String) -> String { "album:" + id }
    private static func artistFocusID(_ id: String) -> String { "artist:" + id }
    private static func songFocusID(_ id: String) -> String { "song:" + id }

    /// 歌曲页上次聚焦的那首在当前列表里的位置;记下的位置对不上(曲库变了)才逐个找。
    private func rememberedSongIndex(in ids: TVSongIDList) -> Int? {
        ids.index(ofID: browseMemory.songID, near: browseMemory.songIndex)
    }

    private func rememberedMusicVideoIndex(in ids: [String]) -> Int? {
        guard let id = browseMemory.musicVideoSongID else { return nil }
        if let index = browseMemory.musicVideoSongIndex, ids.indices.contains(index), ids[index] == id { return index }
        return ids.firstIndex(of: id)
    }

    /// 当前筛选下记住的那张卡片;已从曲库消失的不算。
    private var browseAnchorFocusID: String? {
        switch filter {
        case .albums, .years:
            guard let id = browseMemory.albumID, store.album(id) != nil else { return nil }
            return Self.albumFocusID(id)
        case .artists:
            guard let id = browseMemory.artistID,
                  store.containsBrowsableArtist(id: id, mode: artistBrowseMode) else {
                return nil
            }
            return Self.artistFocusID(id)
        case .songs:
            guard let id = browseMemory.songID, store.song(id) != nil else { return nil }
            return Self.songFocusID(id)
        case .musicVideos:
            guard let id = browseMemory.musicVideoSongID, store.song(id) != nil else { return nil }
            return Self.songFocusID(id)
        case .genres:
            guard let id = browseMemory.genreID,
                  TVGenreShelfCache.shared.contains(genreID: id) else { return nil }
            return TVGenreBrowser.focusID(id)
        default:
            return nil
        }
    }

    /// 网格重建后先滚到记住的卡片:懒加载网格只为可见区域建视图,
    /// 不滚过去,稍后按下方向键时那张卡片还不存在,焦点就放不上去。
    private func revealBrowseAnchor(with proxy: ScrollViewProxy) {
        let anchor: String?
        switch filter {
        case .albums, .years: anchor = browseMemory.albumID
        case .artists: anchor = browseMemory.artistID
        case .songs: anchor = browseMemory.songID
        case .musicVideos: anchor = browseMemory.musicVideoSongID
        case .genres: anchor = browseMemory.genreID
        default: anchor = nil
        }
        guard let anchor, browseAnchorFocusID != nil else { return }
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(anchor, anchor: .center)
        }
    }

    /// 从顶栏按下、关掉弹层之后焦点回到哪:有记住的卡片就回到它,否则落在筛选条。
    private func restoreContentFocus() {
        if let focusID = browseAnchorFocusID {
            focusedGridItem = focusID
        } else {
            focusedFilter = filter
        }
    }

    /// 页标题与字母栏提示;排序、列法、每行几张在筛选行右端(`stripMenus`)。
    private var titleRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).tvFont(.pageTitle).foregroundStyle(TVColor.text)
                .lineLimit(1)
            // 右边有字母栏时提示一句:几千位艺人、几万首歌不用一行行往下翻。
            if !letterIndexSections.isEmpty {
                Label(PMString("ext.tv.library.indexHint"), systemImage: "arrow.right.to.line")
                    .tvFont(.meta)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 筛选行右端:专辑墙的排序、艺人墙的列法(连同「只看收藏的」),以及两面墙的每行几张。
    /// 都收成菜单按钮,按钮上只写当前那一项:标题旁不再摆一排和筛选长得一样的胶囊,
    /// 「艺术家」「年份」也不会上下两行各出现一次。图标用排序 / 筛选 / 网格,和左边的筛选分得开。
    private var stripMenus: some View {
        HStack(spacing: 14) {
            if filter == .albums {
                albumOrderMenu
            }
            if filter == .artists {
                artistBrowseMenu
            }
            gridColumnsMenu
        }
    }

    /// 筛选行右端的一颗菜单按钮:外观同筛选胶囊(不画选中色,聚焦时反白),按下弹出系统菜单。
    /// 菜单里的选项用 `Toggle`,当前那一项带勾(同播放页长按菜单里的睡眠定时)。
    /// 选完菜单收起,焦点回到这颗按钮上。
    private func stripMenu<Content: View>(
        _ menu: StripMenu, title: String, systemImage: String, @ViewBuilder content: () -> Content
    ) -> some View {
        let items = content()
        return Menu { items } label: {
            TVFilterChipLabel(title: title, systemImage: systemImage, isFocused: focusedStripMenu == menu)
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedStripMenu, equals: menu)
        .focusEffectDisabled()
    }

    /// 专辑墙的排序方式与合并选项。选了别的排序,网格从头排(见 `onChange(of: albumOrderRawValue)`)。
    private var albumOrderMenu: some View {
        stripMenu(.albumOrder, title: Self.sortChipTitle(albumOrder), systemImage: "arrow.up.arrow.down") {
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

    /// 排序按钮上的字:「按艺术家」而不是「艺术家」,不和同一行的筛选「艺术家」「年份」撞名。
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
        return stripMenu(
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
                            resetLetterIndex()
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

    /// 专辑墙(含年份墙)、艺人墙每行几张:张数越多海报越小,一屏看得越多。
    /// 换了之后网格按新列数整面重建(见 `grid` 里的 `.id`),记住的那张卡片照旧放回,
    /// 窗口起点按新列数整行对齐。
    private var gridColumnsMenu: some View {
        let current = gridMetrics.columns
        return stripMenu(
            .gridColumns,
            title: Self.gridColumnsTitle(current),
            systemImage: "square.grid.3x3"
        ) {
            Section(String(localized: "tv_library_grid_columns")) {
                ForEach(TVBrowseGridMetrics.musicColumnOptions, id: \.self) { count in
                    Toggle(isOn: Binding(
                        get: { count == current },
                        set: { _ in wallColumnsSetting = count }
                    )) {
                        Text(Self.gridColumnsTitle(count))
                    }
                }
            }
        }
        .accessibilityLabel(Text("tv_library_grid_columns"))
        .accessibilityValue(Text(Self.gridColumnsTitle(current)))
        .accessibilityIdentifier("tv.library.gridColumns")
    }

    private static func gridColumnsTitle(_ count: Int) -> String {
        String(format: String(localized: "tv_library_grid_columns_format"), count)
    }

    private var title: String {
        switch filter {
        case .albums:
            // 选「喜欢」时数的是墙上那几张,不是整库。
            let count = albumOrder == .liked
                ? store.albumBrowseLayout(.liked)?.items.count ?? 0
                : store.visibleAlbumCount
            return PMString("ext.tv.library.title.albums", count)
        case .recommendations: return PMString("library_recommendations_title")
        case .artists:
            let count = showsLikedArtistsOnly
                ? store.likedArtistBrowseLayout(artistBrowseMode).items.count
                : store.browsableArtistCount(artistBrowseMode)
            return PMString("ext.tv.library.title.artists", count)
        case .songs: return PMString("ext.tv.library.title.songs", TVFmt.count(store.musicSongCount))
        case .musicVideos: return filter.display + " · " + TVFmt.count(store.musicVideoSongCount)
        case .genres, .folders, .years, .ranking: return filter.display
        }
    }

    /// 第一行:左边是横向滚动的筛选胶囊,右端是当前这面墙的菜单(`stripMenus`,不随胶囊滚走)。
    /// 整行一个焦点区:从最后一颗筛选往右就到菜单。菜单右沿让出 `trailingInset`(字母栏那一列),
    /// 与网格右沿对齐、不压在字母栏上方,从菜单往下落到网格第一行而不是字母栏。
    private func filterStrip(trailingInset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(PMString("ext.tv.library.eyebrow")).tvFont(.eyebrow)
                .foregroundStyle(TVColor.textMuted)
            HStack(spacing: 14) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(stripFilters) { item in
                            Button { filter = item } label: {
                                TVFilterChipLabel(
                                    title: item.display, systemImage: item.icon,
                                    isSelected: item == filter, isFocused: focusedFilter == item
                                )
                            }
                            .buttonStyle(TVBareButtonStyle())
                            .focused($focusedFilter, equals: item)
                            .focusEffectDisabled()
                            .accessibilityIdentifier("tv.library.category." + item.rawValue)
                            .accessibilityAddTraits(item == filter ? [.isButton, .isSelected] : .isButton)
                        }
                        // 环境音不在专辑、歌曲这些墙上:有内容时在筛选条末尾多一项,点开是一份列表,
                        // 点一段就循环着放(`TVStore.followAmbientPlayMode`)。
                        if store.library.hasAmbientContent {
                            Button { openAmbientSounds() } label: {
                                TVFilterChipLabel(
                                    title: String(localized: "listening_space_ambient"),
                                    systemImage: ListeningSpace.ambient.systemImage, isFocused: focusesAmbientChip
                                )
                            }
                            .buttonStyle(TVBareButtonStyle())
                            .focused($focusesAmbientChip)
                            .focusEffectDisabled()
                            .accessibilityIdentifier("tv.library.category.ambient")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .frame(maxWidth: .infinity)
                if showsWallControls {
                    stripMenus
                        .padding(.trailing, TVBrowseGridMetrics.edgeInset + trailingInset)
                }
            }
            .frame(height: 80)
        }
        .focusSection()
    }

    private func openAmbientSounds() {
        Task { @MainActor in
            let ids = await store.ambientSongIDs()
            selectedCollection = TVBrowseDestination(
                id: "ambient",
                title: String(localized: "listening_space_ambient"),
                songIDs: ids,
                isAmbient: true
            )
        }
    }

    @ViewBuilder
    private func grid(cell: CGFloat, proxy: ScrollViewProxy, onFolderNavigation: @escaping () -> Void) -> some View {
        let columns = gridMetrics.gridItems(cell: cell)
        let gap = gridMetrics.gap
        switch filter {
        case .albums, .years:
            if let layout = store.albumBrowseLayout(wallOrder) {
                TVIndexedGrid(
                    items: layout.items, sections: layout.sections, columns: columns, spacing: gap,
                    revealingIndex: layout.items.index(ofID: browseMemory.albumID, near: browseMemory.albumIndex),
                    jumpRequest: gridJumpRequest,
                    scrollProxy: proxy,
                    focusItem: { focusedGridItem = Self.albumFocusID($0) },
                    onSectionFocused: noteFocusedSection,
                    sectionTitle: Self.albumSectionTitle
                ) { index, album, focusChanged in
                    TVAlbumCard(album: album, width: cell,
                                subtitleOverride: album.year > 0 ? "\(album.artist) · \(album.year)" : album.artist,
                                action: openPlayer,
                                onFocusChanged: { focused in
                                    focusChanged(focused)
                                    if focused {
                                        browseMemory.albumID = album.id
                                        browseMemory.albumIndex = index
                                    }
                                },
                                onOpen: { selectedAlbum = album },
                                focusBinding: $focusedGridItem,
                                focusID: Self.albumFocusID(album.id))
                        .accessibilityIdentifier("tv.library.album.\(index)")
                }
                // 换排序或每行张数都整面重建:窗口起点、已渲染张数是按旧排序 / 旧列数攒下的。
                // 重建时记住的那张卡片由 `revealingIndex` 放回,窗口按新列数整行对齐。
                .id("\(wallOrder.rawValue)#\(columns.count)")
                .onAppear { revealBrowseAnchor(with: proxy) }
                .transition(TVPageMotion.contentReveal)
            } else {
                browseLayoutPlaceholder
            }
        case .recommendations:
            VStack(alignment: .leading, spacing: 22) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(recommendationIntents) { intent in
                            TVFocusButton(
                                radius: 18,
                                scale: 1.05,
                                lift: 4,
                                action: {
                                    selectedRecommendationIntentID = intent.id
                                    CloudKVSSync.shared.markChanged(
                                        key: CloudKVSKey.aiRecommendationSelectedIntent
                                    )
                                }
                            ) { focused in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(intent.title)
                                        .tvFont(.caption, weight: .semibold)
                                    Text(intent.detail)
                                        .tvFont(.meta)
                                        .lineLimit(2, reservesSpace: true)
                                        .opacity(0.75)
                                }
                                .foregroundStyle(
                                    focused ? TVColor.onFocusFill
                                        : (effectiveSelectedRecommendationIntentID == intent.id
                                           ? TVColor.onBrand : TVColor.text)
                                )
                                .padding(.horizontal, 24)
                                .frame(width: 250, height: 110, alignment: .leading)
                                .background(
                                    focused ? TVColor.focusFill
                                        : (effectiveSelectedRecommendationIntentID == intent.id
                                           ? TVColor.brand : TVColor.surface),
                                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                                )
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }

                if let selectedRecommendationIntent {
                    recommendationIntentDetails(selectedRecommendationIntent)
                }

                HStack(spacing: 10) {
                    Image(systemName: aiRecommendation.summaryText == nil
                          ? "iphone.and.arrow.forward" : "sparkles")
                    Text(aiRecommendation.statusText)
                    if let summary = aiRecommendation.summaryText {
                        Text("· \(summary)").foregroundStyle(TVColor.textMuted)
                    }
                }
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(TVColor.text)

                let recommendationSongs = displayedRecommendationSongs
                let recommendationQueueSongIDs = recommendationSongs.map(\.id)
                LazyVStack(spacing: 10) {
                    ForEach(Array(recommendationSongs.enumerated()), id: \.element.id) { index, song in
                        TVSongRow(
                            song: song,
                            ordinal: index + 1,
                            largestOrdinal: recommendationSongs.count,
                            reason: aiRecommendation.reason(for: song.id),
                            queueSongIDs: recommendationQueueSongIDs,
                            action: openPlayer
                        )
                    }
                }
            }
        case .artists:
            if let layout = showsLikedArtistsOnly
                ? store.likedArtistBrowseLayout(artistBrowseMode)
                : store.artistBrowseLayout(artistBrowseMode) {
                TVIndexedGrid(
                    items: layout.items, sections: layout.sections, columns: columns, spacing: gap,
                    revealingIndex: layout.items.index(ofID: browseMemory.artistID, near: browseMemory.artistIndex),
                    jumpRequest: gridJumpRequest,
                    scrollProxy: proxy,
                    focusItem: { focusedGridItem = Self.artistFocusID($0) },
                    onSectionFocused: noteFocusedSection
                ) { index, artist, focusChanged in
                    TVArtistCard(
                        artist: artist,
                        size: cell * 0.82,
                        action: { selectedArtist = artist },
                        onFocusChanged: { focused in
                            focusChanged(focused)
                            if focused {
                                browseMemory.artistID = artist.id
                                browseMemory.artistIndex = index
                            }
                        },
                        focusBinding: $focusedGridItem,
                        focusID: Self.artistFocusID(artist.id)
                    )
                        .frame(width: cell)
                        .accessibilityIdentifier("tv.library.artist.\(index)")
                }
                // 同专辑墙:每行张数变了整面重建,窗口按新列数整行对齐。
                .id(columns.count)
                .onAppear { revealBrowseAnchor(with: proxy) }
                .transition(TVPageMotion.contentReveal)
            } else {
                browseLayoutPlaceholder
            }
        case .songs:
            // 几千首也能按右侧字母栏跳:按标题读音排好、分段,只渲染一个窗口(同艺人墙)。
            if let layout = store.songBrowseLayout() {
                let songIDs = layout.items
                // 目录排的那一页不常驻整份 id:点歌时 `playFromSongsPage` 在后台取好整份再排队。
                let servesFromCatalog = songIDs.catalog != nil
                TVIndexedGrid(
                    items: TVSongIDItems(list: songIDs), sections: layout.sections,
                    columns: [GridItem(.flexible())], spacing: 10,
                    revealingIndex: rememberedSongIndex(in: songIDs),
                    jumpRequest: gridJumpRequest,
                    scrollProxy: proxy,
                    focusItem: { focusedGridItem = Self.songFocusID($0) },
                    onSectionFocused: noteFocusedSection
                ) { index, item, focusChanged in
                    if let song = store.song(item.id) {
                        TVSongRow(
                            song: song,
                            ordinal: index + 1,
                            largestOrdinal: songIDs.count,
                            queueSongIDs: servesFromCatalog ? nil : songIDs.source,
                            playInList: servesFromCatalog ? { await store.playFromSongsPage($0) } : nil,
                            action: openPlayer,
                            onFocusChanged: { focused in
                                focusChanged(focused)
                                if focused {
                                    browseMemory.songID = item.id
                                    browseMemory.songIndex = index
                                }
                            },
                            focusBinding: $focusedGridItem,
                            focusID: Self.songFocusID(item.id)
                        )
                    }
                }
                .onAppear { revealBrowseAnchor(with: proxy) }
                .transition(TVPageMotion.contentReveal)
            } else {
                browseLayoutPlaceholder
            }
        case .musicVideos:
            // MV 按添加先后排、不分字母段;点一首从它开始按 MV 连着放,带同名 MV 的歌也直接出画面。
            let songIDs = store.musicVideoSongIDs
            TVIndexedGrid(
                items: TVSongIDItems(ids: songIDs), sections: [],
                columns: [GridItem(.flexible())], spacing: 10,
                revealingIndex: rememberedMusicVideoIndex(in: songIDs),
                jumpRequest: gridJumpRequest,
                scrollProxy: proxy,
                focusItem: { focusedGridItem = Self.songFocusID($0) },
                onSectionFocused: noteFocusedSection
            ) { index, item, focusChanged in
                if let song = store.song(item.id) {
                    TVSongRow(
                        song: song,
                        ordinal: index + 1,
                        largestOrdinal: songIDs.count,
                        queueSongIDs: songIDs,
                        playsMusicVideo: true,
                        action: openPlayer,
                        onFocusChanged: { focused in
                            focusChanged(focused)
                            if focused {
                                browseMemory.musicVideoSongID = item.id
                                browseMemory.musicVideoSongIndex = index
                            }
                        },
                        focusBinding: $focusedGridItem,
                        focusID: Self.songFocusID(item.id)
                    )
                }
            }
            .onAppear { revealBrowseAnchor(with: proxy) }
            .transition(TVPageMotion.contentReveal)
        case .genres:
            TVGenreBrowser(
                revealingGenreID: browseMemory.genreID,
                focusBinding: $focusedGridItem,
                onOpen: { destination in
                    browseMemory.genreID = destination.id
                    selectedCollection = destination
                }
            )
        case .folders:
            TVFolderBrowser(
                openPlayer: {
                    browseMemory.forgetDetails()
                    browseMemory.folderSongID = store.currentSongID
                    openPlayer()
                },
                onNavigation: onFolderNavigation,
                revealRow: { proxy.scrollTo($0, anchor: .center) },
                browseMemory: browseMemory,
                focusBinding: $focusedGridItem,
                returnSongID: $folderReturnSongID
            )
        case .ranking:
            TVRankingBrowser(onOpen: { selectedCollection = $0 })
        }
    }

    /// 第一次打开专辑 / 艺人墙、或刚换排序方式时,后台排序要零点几秒。
    private var browseLayoutPlaceholder: some View {
        ProgressView()
            .frame(maxWidth: .infinity, minHeight: 320)
    }

    private enum RecommendationIntentKind {
        case defaultSelection
        case preset(AIRecommendationIntentPreset)
        case custom(UUID)
    }

    private struct RecommendationIntent: Identifiable {
        var id: String
        var title: String
        var detail: String
        var semanticIntent: String?
        var kind: RecommendationIntentKind
    }

    private var recommendationIntents: [RecommendationIntent] {
        AIRecommendationIntentCatalog.options(
            customRawValue: customRecommendationIntentsRawValue,
            hiddenPresetsRawValue: hiddenRecommendationPresetsRawValue,
            presetOverridesRawValue: recommendationPresetOverridesRawValue
        ).map { option in
            let kind: RecommendationIntentKind
            switch option.source {
            case .defaultSelection: kind = .defaultSelection
            case .preset(let preset): kind = .preset(preset)
            case .custom(let id): kind = .custom(id)
            }
            return RecommendationIntent(
                id: option.id,
                title: option.title,
                detail: option.detail,
                semanticIntent: option.prompt,
                kind: kind
            )
        }
    }

    private var effectiveSelectedRecommendationIntentID: String {
        AIRecommendationIntentSelectionPolicy.normalizedSelectionID(
            selectedRecommendationIntentID,
            availableSelectionIDs: Set(recommendationIntents.map(\.id))
        )
    }

    private var selectedRecommendationIntent: RecommendationIntent? {
        recommendationIntents.first { $0.id == effectiveSelectedRecommendationIntentID }
            ?? recommendationIntents.first
    }

    private var recommendationRefreshKey: String {
        [
            String(store.recommendationRevision),
            effectiveSelectedRecommendationIntentID,
            customRecommendationIntentsRawValue,
            hiddenRecommendationPresetsRawValue,
            recommendationPresetOverridesRawValue,
            String(intelligence.settingsStore.revision),
            String(intelligence.regionAvailability.revision),
        ].joined(separator: "#")
    }

    private var recommendationTaskKey: String {
        TVLibraryBackgroundWorkPolicy.refreshesRecommendations(for: filter)
            ? "active#\(recommendationRefreshKey)"
            : "inactive"
    }

    private func normalizeRecommendationIntentSelectionIfNeeded() {
        let normalizedID = effectiveSelectedRecommendationIntentID
        guard normalizedID != selectedRecommendationIntentID else { return }
        selectedRecommendationIntentID = normalizedID
        CloudKVSSync.shared.markChanged(
            key: CloudKVSKey.aiRecommendationSelectedIntent
        )
    }

    private func removeRecommendationIntent(_ intent: RecommendationIntent) {
        switch intent.kind {
        case .defaultSelection:
            return
        case .preset(let preset):
            hiddenRecommendationPresetsRawValue =
                AIRecommendationIntentPresetVisibilityPolicy.hiding(
                    preset,
                    in: hiddenRecommendationPresetsRawValue
                )
            CloudKVSSync.shared.markChanged(
                key: CloudKVSKey.aiRecommendationHiddenPresets
            )
            // 和手机、Mac 一样连改写一起丢掉,以后恢复内置方向拿回的是原样。
            if AIRecommendationIntentPresetOverridePolicy.override(
                for: preset,
                in: recommendationPresetOverridesRawValue
            ) != nil {
                recommendationPresetOverridesRawValue = AIRecommendationIntentPresetOverridePolicy.removing(
                    preset,
                    in: recommendationPresetOverridesRawValue
                )
                CloudKVSSync.shared.markChanged(key: CloudKVSKey.aiRecommendationPresetOverrides)
            }
        case .custom(let id):
            let remaining = AIRecommendationIntentStoragePolicy
                .decode(customRecommendationIntentsRawValue)
                .filter { $0.id != id }
            customRecommendationIntentsRawValue =
                AIRecommendationIntentStoragePolicy.encode(remaining)
            CloudKVSSync.shared.markChanged(
                key: CloudKVSKey.aiRecommendationIntents
            )
        }
    }

    @ViewBuilder
    private func recommendationIntentDetails(_ intent: RecommendationIntent) -> some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 8) {
                Text(intent.detail)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            switch intent.kind {
            case .defaultSelection:
                EmptyView()
            case .preset, .custom:
                TVFocusButton(radius: 12, scale: 1.04, lift: 3) {
                    removeRecommendationIntent(intent)
                } label: { focused in
                    Label(
                        PMString("ai_recommendation_custom_remove"),
                        systemImage: "trash"
                    )
                    .tvFont(.caption, weight: .semibold)
                    .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 60)
                    .background(
                        focused ? TVColor.brand : TVColor.surfaceStrong,
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                }
            }
        }
        .padding(18)
        .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 16))

        if !AIRecommendationIntentPresetVisibilityPolicy
            .hiddenPresets(hiddenRecommendationPresetsRawValue).isEmpty {
            TVFocusButton(radius: 12, scale: 1.03, lift: 2) {
                hiddenRecommendationPresetsRawValue =
                    AIRecommendationIntentPresetVisibilityPolicy.restoringAll()
                CloudKVSSync.shared.markChanged(
                    key: CloudKVSKey.aiRecommendationHiddenPresets
                )
            } label: { focused in
                Label(
                    PMString("ai_recommendation_presets_restore"),
                    systemImage: "arrow.counterclockwise"
                )
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(focused ? TVColor.onBrand : TVColor.text)
                .padding(.horizontal, 16)
                .frame(minHeight: 60)
                .background(
                    focused ? TVColor.brand : TVColor.surfaceStrong,
                    in: RoundedRectangle(cornerRadius: 12)
                )
            }
        }
    }

    private var displayedRecommendationSongs: [TVSong] {
        aiRecommendation.orderedSongs(from: recommendationCandidates).compactMap {
            store.song($0.id)
        }
    }

    private func finishArtistDismissal() {
        reopenedArtistSongID = nil
        guard opensPlayerAfterArtistDismissal else {
            browseMemory.artistDetail = nil
            browseMemory.artistDetailSongID = nil
            return
        }
        opensPlayerAfterArtistDismissal = false
        TVModalHandoff.afterFocusSettles(openPlayer)
    }

    private func finishCollectionDismissal() {
        reopenedCollectionSongID = nil
        guard opensPlayerAfterCollectionDismissal else {
            browseMemory.collectionDetail = nil
            browseMemory.collectionDetailSongID = nil
            return
        }
        opensPlayerAfterCollectionDismissal = false
        TVModalHandoff.afterFocusSettles(openPlayer)
    }
}

private struct TVDetailMoreMenuLabel: View {
    let focused: Bool

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
            .frame(width: 36, height: 36)
            .padding(18)
            .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
            .tvFocusRing(focused, radius: 14, scale: 1.04, lift: 6)
    }
}

/// TV artist destination shared by Library and Search. It keeps the artist's
/// queue scope explicit instead of treating an artist card as a player shortcut.
///
/// 右栏在歌曲上面是这位艺人的专辑,和 iPhone / Mac 艺人页同一套归属、分类与先后:「专辑」「单曲与 EP」
/// 「现场」「参与作品」各一排横排,新的在前。按下专辑先进专辑页(叠在这一页上面),长按是整张播放、
/// 随机播放;在专辑页里开播和在这一页开播一样去播放页。
struct TVArtistDetailView: View {
    private var introAddition = LibraryInsightAddition()
    @FocusState private var moreFocused: Bool
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let artist: TVArtist
    /// 开始播放时调用,这时 `store.currentSongID` 就是开播的那一首。
    var openPlayer: () -> Void = {}
    /// 打开时焦点落到的歌(从播放页回来时是刚播的那首);nil 照系统默认落在「全部播放」。
    /// 那一首是从这一页的专辑卡片(专辑页、长按菜单)开播的,焦点落回那张卡片(见 `restoreFocusTarget`)。
    var initialFocusSongID: String? = nil

    /// 歌曲行与专辑卡片共用:歌曲行的值是歌曲 id,专辑卡片见 `albumFocusID`。
    @FocusState private var focusedSongID: String?
    @State private var albumShelves: TVArtistAlbumShelves?
    /// 几排专辑的先后与显隐,跟着 iPhone / Mac 艺人页的「调整区块」(经 iCloud 同步到这里)。
    @AppStorage(ArtistPageSectionLayout.storageKey) private var sectionLayoutRawValue = ""
    /// 在这一页上打开的专辑页。
    @State private var selectedAlbum: TVAlbum?
    /// 打开专辑页的那张卡片:专辑页按 Menu 关掉时焦点回到它,在专辑页里开播时记下它。
    @State private var openedAlbumFocusID: String?

    /// 从这一页的专辑卡片开播的那一次。播放页回来重开艺人页时,外面只带回艺人和那首歌,
    /// 靠它认出焦点该落回哪张卡片;每次从艺人页开播都会改写或清掉它,不会留到别的场合。
    private struct AlbumPlaybackReturn {
        let artistID: String
        let songID: String?
        let focusID: String
    }
    @MainActor private static var albumPlaybackReturn: AlbumPlaybackReturn?

    /// 右栏一千一百多点宽:一排放得下五张整卡,第六张露出一截,看得出还能往右翻。
    private static let albumCardWidth: CGFloat = 200

    private var songs: [TVSong] { store.songs(forArtistID: artist.id) }

    /// 从播放页回来时焦点要落到的那一项:专辑卡片开播的落回卡片,否则是那首歌。
    private var restoreFocusTarget: String? {
        guard let initialFocusSongID else { return nil }
        if let entry = Self.albumPlaybackReturn, entry.artistID == artist.id,
           entry.songID == initialFocusSongID {
            return entry.focusID
        }
        return initialFocusSongID
    }

    var body: some View {
        // 一次算好:歌曲数、列表、播放全部三处都要用,别让同一次刷新反复扫这个艺人。
        let artistSongIDs = songs.map(\.id)
        let restoreTarget = restoreFocusTarget
        ZStack {
            TVAmbientBackdrop(tint: artist.tint, tint2: artist.tint2, strength: 0.55)
            TVColor.bg.opacity(0.34).ignoresSafeArea()
            HStack(alignment: .top, spacing: 72) {
                VStack(alignment: .leading, spacing: 24) {
                    TVArtistArtworkView(artist: artist, size: 280, presentationRole: .animatedHero)
                    Text(artist.name)
                        .tvFont(.pageTitle)
                        .foregroundStyle(TVColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(countText(songCount: artistSongIDs.count))
                        .tvFont(.body)
                        .foregroundStyle(TVColor.textMuted)
                    // 左栏只有 440 宽，中文的两颗按钮加一颗心就放不下一行，放不下的折到下一行。
                    TVButtonFlow {
                        TVPillButton(
                            title: PMString("ext.tv.home.playAll"),
                            systemImage: "play.fill",
                            style: .solid,
                            action: { play(shuffled: false) }
                        )
                        TVPillButton(
                            title: PMString("ext.tv.home.shuffle"),
                            systemImage: "shuffle",
                            action: { play(shuffled: true) }
                        )
                        TVFavoriteIconButton(
                            isLiked: LibraryFavoritesStore.shared.isLiked(artistNamed: artist.name),
                            action: { LibraryFavoritesStore.shared.toggle(artistNamed: artist.name) }
                        )
                        TVMedleyButton(songIDs: artistSongIDs) { finishPlayback() }
                        let addIntro = introAddition.menu(for: insightIdentity, details: insightDetails)
                        if !addIntro.items.isEmpty {
                            Menu { addIntro } label: { TVDetailMoreMenuLabel(focused: moreFocused) }
                                .menuStyle(.button)
                                .buttonStyle(TVBareButtonStyle())
                                .focused($moreFocused)
                                .focusEffectDisabled()
                                .accessibilityLabel(Text("more"))
                                .accessibilityIdentifier("tv.artist.more")
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 440, alignment: .leading)
                // 左栏撑满整高、自成焦点区:从右栏任何一排(专辑排、歌曲深处)按左键都回到这几颗按钮。
                .frame(maxHeight: .infinity, alignment: .top)
                .focusSection()

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            TVLibraryInsightBlock(subject: insightIdentity, details: insightDetails)
                            if let albumShelves {
                                let layout = ArtistPageSectionLayout.decode(sectionLayoutRawValue)
                                ForEach(layout.arranged(albumShelves.shelves, on: .tvOS, section: { $0.kind })) { shelf in
                                    albumShelf(shelf)
                                }
                            }
                            TVEyebrow(text: PMString("ext.tv.search.songs"))
                                .padding(.bottom, 6)
                            if artistSongIDs.isEmpty {
                                TVEmptyState(
                                    icon: "music.note",
                                    title: PMString("ext.tv.search.noMatch")
                                )
                                .frame(minHeight: 360)
                            } else {
                                TVPagedSongIDList(
                                    songIDs: artistSongIDs,
                                    alignment: .leading,
                                    action: { finishPlayback() },
                                    focusBinding: $focusedSongID,
                                    // 落回专辑卡片时不必把歌曲列表铺到那一首。
                                    revealingSongID: restoreTarget == initialFocusSongID ? initialFocusSongID : nil
                                )
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 20)
                        .padding(.bottom, TVScrollEdgeFade.bottom)
                    }
                    .tvScrollEdgeFade()
                    .focusSection()
                    .tvRestoresFocus(to: restoreTarget, in: $focusedSongID, reveal: {
                        if let restoreTarget { proxy.scrollTo(restoreTarget, anchor: .center) }
                    })
                }
            }
            .padding(.horizontal, 100)
            .padding(.vertical, 72)
        }
        .onExitCommand { dismiss() }
        .modifier(TVAlbumDetailPresenter(
            album: $selectedAlbum,
            openPlayer: { finishPlayback(returningTo: openedAlbumFocusID) },
            onClosed: restoreOpenedAlbumFocus
        ))
        // 上次分好的还作数就先用上(从专辑页、播放页回来重开时),不等后台再分一遍。
        .onAppear {
            if albumShelves == nil { albumShelves = store.cachedArtistAlbumShelves(for: artist) }
        }
        // 曲库、署名、专辑分类变了就重分;分好之前沿用上一份,不先把几排拿掉。
        .task(id: store.artistAlbumShelvesKey(for: artist)) {
            guard let shelves = await store.artistAlbumShelves(for: artist), !Task.isCancelled else { return }
            if shelves != albumShelves { albumShelves = shelves }
        }
        .background { introAddition.presentation(for: insightIdentity, details: insightDetails) }
        .accessibilityIdentifier("tv.artist.detail")
    }

    /// 一排专辑。一位艺人能有几十上百张(「群星」名下的合辑),横排只建出看得见的卡片。
    /// 每排自成焦点区:从上一排靠右的卡片往下按,这一排卡片少、正下方没有卡片时也能进来。
    private func albumShelf(_ shelf: TVArtistAlbumShelves.Shelf) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TVEyebrow(text: NSLocalizedString(shelf.kind.titleKey, comment: ""))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(shelf.albums) { album in
                        albumCard(album, in: shelf.kind)
                    }
                }
                // 给首尾卡片的焦点放大和描边留出地方。
                .padding(.horizontal, 14)
                .padding(.vertical, 20)
            }
            .focusSection()
        }
    }

    @ViewBuilder
    private func albumCard(_ album: Album, in kind: TVArtistAlbumShelves.Kind) -> some View {
        if let card = store.album(album.id) {
            let focusID = Self.albumFocusID(kind, albumID: album.id)
            TVAlbumCard(
                album: card,
                width: Self.albumCardWidth,
                subtitleOverride: Self.albumCardSubtitle(album, card: card, in: kind),
                action: { finishPlayback(returningTo: focusID) },
                onOpen: {
                    openedAlbumFocusID = focusID
                    selectedAlbum = card
                },
                focusBinding: $focusedSongID,
                focusID: focusID
            )
            // 从播放页回来落回这张卡片时,`scrollTo` 按它找。
            .id(focusID)
        }
    }

    /// 同一张专辑可以同时在「专辑」和「现场」两排里,焦点 id 带上排。
    private static func albumFocusID(_ kind: TVArtistAlbumShelves.Kind, albumID: String) -> String {
        "artistAlbum:\(kind.rawValue):\(albumID)"
    }

    /// 发行的写年份(没写年份时写首数,同 iPhone);参与的是别人署名的,先写是谁的再写年份。
    private static func albumCardSubtitle(
        _ album: Album,
        card: TVAlbum,
        in kind: TVArtistAlbumShelves.Kind
    ) -> String {
        let year = album.year.flatMap { $0 > 0 ? String($0) : nil }
        if kind == .appearsOn {
            let parts: [String?] = [card.artist, year]
            return parts.compactMap { $0 }.joined(separator: " · ")
        }
        return year ?? PMString("ext.tv.songsCount", album.songCount)
    }

    /// 「12 首 · 4 张专辑」;专辑数同 Mac 艺人页的口径(发行与参与合计)。
    private func countText(songCount: Int) -> String {
        let songsText = PMString("ext.tv.songsCount", songCount)
        guard let albumCount = albumShelves?.albumCount, albumCount > 0 else { return songsText }
        return "\(songsText) · \(albumCount) \(String(localized: "albums_count"))"
    }

    /// 专辑页按 Menu 关掉:焦点回到打开它的那张卡片。
    private func restoreOpenedAlbumFocus() {
        guard let openedAlbumFocusID else { return }
        focusedSongID = openedAlbumFocusID
    }

    private var insightIdentity: LibraryInsightSubject {
        .artist(name: artist.name, genres: [], albums: [], tracks: [])
    }

    /// 按下生成时才收集:这位艺人的专辑、前几首歌和最常见的风格。
    private func insightDetails() -> LibraryInsightSubject {
        let artistSongs = songs
        var seenAlbumIDs: Set<String> = []
        let albums = artistSongs.compactMap { song -> LibraryInsightSubject.AlbumReference? in
            guard seenAlbumIDs.insert(song.albumID).inserted, let album = store.album(song.albumID) else {
                return nil
            }
            return .init(title: album.title, year: album.year > 0 ? album.year : nil)
        }
        return .artist(
            name: artist.name,
            genres: LibraryInsightSubject.topGenres(artistSongs.map { store.library.song(id: $0.id)?.genre }),
            albums: albums,
            tracks: artistSongs.prefix(20).map(\.title)
        )
    }

    private func play(shuffled: Bool) {
        guard store.playResolvedQueue(songIDs: songs.map(\.id), shuffled: shuffled) else {
            return
        }
        finishPlayback()
    }

    /// 在这一页开始播放了(歌曲行、全部 / 随机、串烧、专辑卡片的长按菜单、叠在上面的专辑页)。
    /// `albumFocusID`:从哪张专辑卡片开播的,播放页回来重开这一页时焦点落回它。
    private func finishPlayback(returningTo albumFocusID: String? = nil) {
        Self.albumPlaybackReturn = albumFocusID.map {
            AlbumPlaybackReturn(artistID: artist.id, songID: store.currentSongID, focusID: $0)
        }
        openPlayer()
        dismiss()
    }
}

/// 专辑页的挂载:由持有专辑卡片的页面(资料库 / 首页 / 搜索)各挂一份。
/// 在专辑页里开始播放时先记下「关闭后去播放页」,等覆盖层真正收起再切换,
/// 不在覆盖层还在时换掉底下的页面。
struct TVAlbumDetailPresenter: ViewModifier {
    @Environment(TVStore.self) private var store
    @Binding var album: TVAlbum?
    var openPlayer: () -> Void
    /// 登记弹层在不在(停掉播放快捷键、压住顶栏的焦点换页),与艺人页用同一条通道。
    var onPresentationChanged: (Bool) -> Void = { _ in }
    /// 打开时焦点落到的曲目(从播放页回来时是刚播的那首);nil 落在「全部播放」。
    var initialFocusSongID: String? = nil
    /// 在专辑页里开始播放:专辑 id 与开播的那首(点的那首,或全部 / 随机 / 串烧开播的第一首)。
    var onPlaybackStarted: (String, String?) -> Void = { _, _ in }
    /// 用户在专辑页按 Menu 关掉(不是因为开始播放而收起)。
    var onClosed: () -> Void = {}
    @State private var opensPlayerAfterDismissal = false

    func body(content: Content) -> some View {
        content
            .tvFullScreenCover(item: $album, onDismiss: finishDismissal) { album in
                TVAlbumDetailView(
                    albumID: album.id,
                    fallback: album,
                    initialFocusSongID: initialFocusSongID,
                    openPlayer: { albumID, songID in
                        onPlaybackStarted(albumID, songID)
                        opensPlayerAfterDismissal = true
                    }
                )
                .environment(store)
            }
            .onChange(of: album) { _, album in
                onPresentationChanged(album != nil)
            }
            .onDisappear {
                if album != nil {
                    onPresentationChanged(false)
                }
            }
    }

    private func finishDismissal() {
        guard opensPlayerAfterDismissal else {
            onClosed()
            return
        }
        opensPlayerAfterDismissal = false
        TVModalHandoff.afterFocusSettles(openPlayer)
    }
}

/// 专辑页大封面的缓慢浮动:六七秒一个来回地上浮几点、略微放大,投影跟着变远变淡,像离开了
/// 页面;左右再按另一个节奏挪一点,两个节奏错开就不显得机械。只动封面这一层(动画限定在
/// 修饰器里,页面推入的位移不会被带着循环),「减弱动态效果」打开时静止。
private struct TVArtworkGentleFloat: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lifted = false
    @State private var drifted = false

    func body(content: Content) -> some View {
        content
            .animation(reduceMotion ? nil : .easeInOut(duration: 6.5).repeatForever(autoreverses: true)) {
                $0
                    .shadow(
                        color: TVColor.focusShadow.opacity(lifted ? 0.75 : 0.55),
                        radius: lifted ? 34 : 20,
                        x: 0,
                        y: lifted ? 26 : 12
                    )
                    .scaleEffect(lifted ? 1.02 : 1)
                    .offset(y: lifted ? -7 : 0)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 9.5).repeatForever(autoreverses: true)) {
                $0.offset(x: drifted ? 4 : 0)
            }
            .task(id: reduceMotion) {
                guard !reduceMotion else {
                    lifted = false
                    drifted = false
                    return
                }
                // 等页面推入的动画走完再开始,封面先稳稳落位。
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                lifted = true
                drifted = true
            }
    }
}

/// 专辑页:按下专辑封面先看到整张专辑的曲目,从哪一首点下去就从哪一首播,整张专辑仍是队列。
/// 像打开的 CD 盒:左栏是封面(后面探出半张盘)、艺人、全部播放 / 随机播放和专辑简介
/// (长了自己慢慢滚,按下看全文);右栏是曲目;专辑文件夹里有封底图时铺成整页背景。
/// 串烧、补全专辑信息、恢复文件标签收在「更多」里。
struct TVAlbumDetailView: View {
    private var introAddition = LibraryInsightAddition()
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// 打开时的那份;封面取色、曲库刷新后按 id 重新取。
    let fallback: TVAlbum
    /// 打开时焦点落到的曲目;nil 落在「全部播放」。
    var initialFocusSongID: String?
    /// 开始播放:专辑 id 与开播的那首(全部 / 随机 / 串烧是开播的第一首;不是本专辑的歌时为 nil)。
    var openPlayer: (String, String?) -> Void = { _, _ in }
    /// 当前显示的专辑。补全专辑信息改了专辑名时专辑会换 id,跟着它的歌走过去。
    @State private var albumID: String
    @State private var showsAlbumScrape = false
    @State private var showsCoverPicker = false
    // crash-pattern: allow song-id-collection-property 当前打开的单张专辑补全前曲目 ID 快照
    @State private var songIDsBeforeScrape: [String] = []
    @State private var showsRestoreConfirmation = false
    /// 长按曲目选了「从本机移除」,等确认。
    @State private var pendingRemoval: TVLibraryRemovalRequest?
    @State private var pendingPlaylistAdd: TVAddToPlaylistRequest?
    /// 「恢复文件标签」进行中 / 刚做完:显示在按钮下面,离开这一页才清掉。
    @State private var restoreProgress: TVRestoreFileTagsProgress?
    /// 这张专辑里有在电视上补全 / 匹配改过标签的歌(只补空缺的不打「用户编辑」标记)。
    @State private var hasLocallyScrapedSongs = false
    /// 资料库里只收了几首的 Apple Music 专辑:目录里其余的曲目(见 `TVAppleMusicPlayer.albumRemainder`)。
    @State private var appleMusicRemainder: TVAppleMusicPlayer.AlbumRemainder?
    /// 专辑文件夹里的封底(见 `TVAlbumBackArtwork`),没有就是 nil、背景照旧是封面取色。
    @State private var backCover: BackCover?
    /// 专辑文件夹里的盘面图,画在封面后面那张盘上。
    @State private var discFace: CGImage?
    /// 「更多」里选了串烧,等流量确认(见 `TVMedleyConfirmation`)。
    @State private var pendingMedleyIDs: [String]?
    /// 「更多」按钮与确认面板里的「取消」,值见 `RestoreFocus`。
    @FocusState private var focusedRestoreControl: String?
    @FocusState private var focusedTrackID: String?
    @Namespace private var detailFocus

    private enum RestoreFocus {
        static let more = "album.more"
        static let cancel = "restore.cancel"
    }

    private struct BackCover {
        let id: String
        let image: CGImage
    }

    /// 左栏宽:封面加探出来的半张盘,下面一排按钮放得下四颗(德语这类长文案放不下的折到下一行)。
    private static let leftColumnWidth: CGFloat = 660
    private static let coverSize: CGFloat = 260

    init(
        albumID: String,
        fallback: TVAlbum,
        initialFocusSongID: String? = nil,
        openPlayer: @escaping (String, String?) -> Void = { _, _ in }
    ) {
        self.fallback = fallback
        self.initialFocusSongID = initialFocusSongID
        self.openPlayer = openPlayer
        _albumID = State(initialValue: albumID)
    }

    /// 「关于这张专辑」:`songs` 为空时只是身份(专辑名 + 艺人),按下生成时再带上曲目与风格。
    static func insightSubject(album: TVAlbum, songs: [TVSong], library: MusicLibrary? = nil) -> LibraryInsightSubject {
        let artist = album.artist == String(localized: "unknown_artist") ? "" : album.artist
        return .album(
            title: album.title,
            artist: artist,
            year: album.year > 0 ? album.year : nil,
            genres: library.map { library in
                LibraryInsightSubject.topGenres(songs.map { library.song(id: $0.id)?.genre })
            } ?? [],
            tracks: songs.map(\.title)
        )
    }

    private struct Track: Identifiable {
        let id: String
        let song: TVSong
        let number: Int
        /// 多碟专辑里每张碟的第一首带上碟号,在它上面画分组标题。
        let discHeader: Int?
    }

    var body: some View {
        let album = store.album(albumID) ?? fallback
        let songs = store.songs(forAlbum: albumID)
        let songIDs = songs.map(\.id)
        let tracks = Self.tracks(for: songs, library: store.library)
        // 有手动编辑或刮削改过、不再跟随文件标签的歌时才给「恢复文件标签」。
        let hasEditedSongs = hasLocallyScrapedSongs
            || songIDs.contains { store.library.song(id: $0)?.userMetadataEditedAt != nil }
        ZStack {
            TVAmbientBackdrop(
                tint: album.tint, tint2: album.tint2, strength: 0.55,
                image: backCover?.image, imageID: backCover?.id
            )
            // 封底上多是密密的字:压得比封面取色底再暗一些,左栏的字和右边的曲目才看得清。
            TVColor.bg.opacity(backCover == nil ? 0.34 : 0.46).ignoresSafeArea()
            HStack(alignment: .top, spacing: 64) {
                leftColumn(album: album, songs: songs, songIDs: songIDs, hasEditedSongs: hasEditedSongs)
                    .frame(width: Self.leftColumnWidth, alignment: .topLeading)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .focusSection()

                ScrollViewReader { trackListProxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 10) {
                            TVEyebrow(text: PMString("ext.tv.search.songs"))
                                .padding(.bottom, 6)
                            if tracks.isEmpty {
                                TVEmptyState(
                                    icon: "music.note",
                                    title: PMString("ext.tv.search.noMatch")
                                )
                                .frame(minHeight: 360)
                            } else {
                                // 「未知专辑」这类大专辑可能上千首,照样分页渲染。
                                TVPagedList(
                                    tracks, alignment: .leading, spacing: 10,
                                    revealing: initialFocusSongID.flatMap { id in tracks.firstIndex { $0.id == id } }
                                ) { index, track, onFocusChanged in
                                    VStack(alignment: .leading, spacing: 10) {
                                        if let disc = track.discHeader {
                                            Text(verbatim: "\(String(localized: "disc_label")) \(disc)")
                                                .tvFont(.eyebrow, weight: .semibold)
                                                .foregroundStyle(TVColor.textMuted)
                                                .padding(.top, track.id == tracks.first?.id ? 0 : 18)
                                                .padding(.leading, 22)
                                        }
                                        trackRow(
                                            track,
                                            nextTrackID: tracks.indices.contains(index + 1) ? tracks[index + 1].id : nil,
                                            albumArtist: album.artist,
                                            onFocusChanged: onFocusChanged
                                        ) {
                                            guard store.play(track.song, in: songIDs) else { return }
                                            finishPlayback(songID: track.id)
                                        }
                                    }
                                }
                            }
                            if let remainder = appleMusicRemainder {
                                appleMusicRemainderSection(remainder, albumArtist: album.artist)
                            }
                            ForEach(SongContentMetadata.copyrightNotices(
                                for: songs.compactMap { store.library.song(id: $0.id) }
                            ), id: \.self) { notice in
                                Text(verbatim: notice)
                                    .tvFont(.caption)
                                    .foregroundStyle(TVColor.textMuted)
                                    .padding(.horizontal, 22)
                                    .padding(.top, 10)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 20)
                        .padding(.bottom, TVScrollEdgeFade.bottom)
                    }
                    .tvScrollEdgeFade()
                    .focusSection()
                    .task {
                        // 从播放页回来:焦点放回刚播的那首。覆盖层呈现完、曲目行建出来之前设的焦点会被丢掉,
                        // 没落上就隔一会儿再设(机器忙、刚换了语言时呈现会慢),最多等三秒多;长专辑里那一首在
                        // 屏幕外时懒加载的列表还没建它那一行,先滚过去。
                        guard let initialFocusSongID else { return }
                        for attempt in 0..<8 {
                            try? await Task.sleep(nanoseconds: attempt == 0 ? 350_000_000 : 300_000_000)
                            guard !Task.isCancelled else { return }
                            trackListProxy.scrollTo(initialFocusSongID, anchor: .center)
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            focusedTrackID = initialFocusSongID
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            if focusedTrackID == initialFocusSongID { break }
                        }
                        #if DEBUG
                        plog("TV album detail reopened focus=\(focusedTrackID == initialFocusSongID ? "track" : "other")")
                        #endif
                    }
                }
            }
            .padding(.horizontal, 100)
            // 系统已经在上下各留了安全边距,这里只再让一点:简介要用左栏剩下的高度。
            .padding(.top, 20)
            .padding(.bottom, 28)
            // 确认面板盖在上面时底下不接焦点,方向键出不了面板。
            .disabled(showsRestoreConfirmation)

            if showsRestoreConfirmation {
                restoreConfirmation(songIDs)
                    // 收起时立刻拿掉,不淡出:焦点还在面板的按钮上,淡出放完那一下若碰上
                    // 送回「更多」键的那次焦点更新,UIKit 会断言闪退(见 `closeRestoreConfirmation`)。
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
                    .zIndex(5)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showsRestoreConfirmation)
        .focusScope(detailFocus)
        .modifier(TVLibraryRemovalConfirmation(request: $pendingRemoval))
        .modifier(TVAddToPlaylistDialog(request: $pendingPlaylistAdd))
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedleyIDs) { finishPlayback(songID: store.currentSongID) })
        .onExitCommand {
            if showsRestoreConfirmation {
                closeRestoreConfirmation()
            } else {
                dismiss()
            }
        }
        #if DEBUG
        .task {
            // 截图用:TV_SCREEN=albumDetail TV_RESTORE_DEBUG=1 先把第一首的标题改掉并打上「用户编辑」
            // (相当于刮削改过),弹出确认面板,6 秒后真的恢复;日志 `TV restore debug` 前后对比标题。
            // CUE 专辑上还把这一首的专辑艺术家、碟号换掉(补全拆专辑的样子),它会先离开这张专辑,
            // 恢复时靠同一张 CUE 的其它轨把它带回来;日志里 `tracks=` 是前后的曲目数。
            guard ProcessInfo.processInfo.environment["TV_RESTORE_DEBUG"] == "1",
                  let songID = store.currentSongIDs(forAlbum: albumID).first,
                  var edited = store.library.song(id: songID) else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let original = edited.title
            let tracksBefore = store.currentSongIDs(forAlbum: albumID).count
            edited.title = original + " · Scraped"
            if edited.isCueTrack {
                edited.albumArtistName = "Scraped Album Artist"
                edited.discNumber = 2
            }
            edited.userMetadataEditedAt = Date()
            store.library.replaceSong(edited)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let tracksSplit = store.currentSongIDs(forAlbum: albumID).count
            showsRestoreConfirmation = true
            focusedRestoreControl = RestoreFocus.cancel
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            restoreFileTags(store.currentSongIDs(forAlbum: albumID))
            while restoreProgress?.isFinished != true {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let after = store.library.song(id: songID)
            plog("TV restore debug before=\(original) edited=\(edited.title) after=\(after?.title ?? "-")"
                 + " stamp=\(after?.userMetadataEditedAt == nil ? "cleared" : "kept")"
                 + " cue=\(edited.isCueTrack) tracks=\(tracksBefore)->\(tracksSplit)->\(store.currentSongIDs(forAlbum: albumID).count)"
                 + " albumArtist=\(after?.albumArtistName ?? "-") disc=\(after?.discNumber.map(String.init) ?? "-")")
        }
        #endif
        .tvFullScreenCover(isPresented: $showsAlbumScrape, onDismiss: albumScrapeDismissed) {
            TVAlbumScrapeView(albumID: albumID).environment(store)
        }
        .tvFullScreenCover(isPresented: $showsCoverPicker) {
            TVAlbumCoverPicker(albumID: albumID).environment(store)
        }
        .task(id: songIDs) { await refreshLocallyScrapedSongs(songIDs) }
        .task(id: songIDs) { await loadAppleMusicRemainder(album: album, songIDs: songIDs) }
        .task(id: albumID) { await loadBackCover() }
        .task(id: discFaceSongID) { await loadDiscFace() }
        .background {
            introAddition.presentation(for: Self.insightSubject(album: album, songs: []), details: {
                Self.insightSubject(album: album, songs: songs, library: store.library)
            })
        }
        .accessibilityIdentifier("tv.album.detail")
    }

    /// 左栏:封面(后面探出半张盘)、专辑名、艺人、年份 · 首数 · 时长、一排按钮,剩下的高度都给简介。
    private func leftColumn(album: TVAlbum, songs: [TVSong], songIDs: [String], hasEditedSongs: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TVAlbumCaseArtwork(album: album, size: Self.coverSize, spinning: isPlayingThisAlbum, discFace: discFace) {
                TVArtworkView(album: album, size: Self.coverSize, radius: 14, presentationRole: .animatedHero)
                    .modifier(TVArtworkGentleFloat())
            }
            Text(album.displayTitle)
                .tvFont(.pageTitle)
                .foregroundStyle(TVColor.text)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 30)
            Text(album.artist)
                .tvFont(.body)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(1)
                .padding(.top, 8)
            Text(verbatim: Self.summary(album: album, songs: songs))
                .tvFont(.caption)
                .foregroundStyle(TVColor.textFaint)
                .padding(.top, 6)
            TVButtonFlow {
                TVPillButton(
                    title: String(localized: "play_all"),
                    systemImage: "play.fill",
                    style: .solid,
                    action: { play(songIDs, shuffled: false) }
                )
                .prefersDefaultFocus(initialFocusSongID == nil, in: detailFocus)
                TVPillButton(
                    title: String(localized: "shuffle"),
                    systemImage: "shuffle",
                    action: { play(songIDs, shuffled: true) }
                )
                if let libraryAlbum = store.library.visibleAlbum(id: albumID) {
                    TVFavoriteIconButton(
                        isLiked: LibraryFavoritesStore.shared.isLiked(libraryAlbum),
                        action: { LibraryFavoritesStore.shared.toggle(libraryAlbum) }
                    )
                }
                moreMenu(songIDs, hasEditedSongs: hasEditedSongs, addIntro: introAddition.menu(
                    for: Self.insightSubject(album: album, songs: []),
                    details: { Self.insightSubject(album: album, songs: songs, library: store.library) }
                ))
            }
            .disabled(songIDs.isEmpty)
            .padding(.top, 26)
            if let restoreProgress {
                Text(verbatim: Self.restoreStatus(restoreProgress))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .monospacedDigit()
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
            }
            // 简介拿剩下的高度:放不下的部分自己慢慢往上滚,按下看全文。
            TVLibraryInsightBlock(
                subject: Self.insightSubject(album: album, songs: []),
                details: { Self.insightSubject(album: album, songs: songs, library: store.library) },
                fillsHeight: true
            )
            .padding(.top, 28)
            .layoutPriority(-1)
        }
    }

    /// 这张专辑里的歌正在放(暂停时盘停下)。
    private var isPlayingThisAlbum: Bool {
        guard store.hasNowPlaying, store.isPlaying, let current = store.currentSongID else { return false }
        return store.song(current)?.albumID == albumID
    }

    /// 「更多」:串烧、补全专辑信息、恢复文件标签。外观同旁边的「喜欢」。选完菜单先收起、
    /// 焦点回到这颗按钮上,再弹确认框或打开补全页(见 `TVModalHandoff`)。
    private func moreMenu(_ songIDs: [String], hasEditedSongs: Bool, addIntro: LibraryInsightAddMenu) -> some View {
        let focused = focusedRestoreControl == RestoreFocus.more
        return Menu {
            Button(String(localized: "medley_play_selection"), systemImage: "rectangle.stack.badge.play") {
                TVModalHandoff.afterFocusSettles { pendingMedleyIDs = songIDs }
            }
            .disabled(!store.canPlayMedley(songIDs: songIDs))
            Button(String(localized: "tv_scrape_album_title"), systemImage: "wand.and.stars") {
                TVModalHandoff.afterFocusSettles {
                    songIDsBeforeScrape = songIDs
                    showsAlbumScrape = true
                }
            }
            Button(String(localized: "artwork_edit"), systemImage: "photo.on.rectangle") {
                TVModalHandoff.afterFocusSettles { showsCoverPicker = true }
            }
            addIntro
            // 有手动编辑或刮削改过、不再跟随文件标签的歌时才有。
            if hasEditedSongs {
                Button(String(localized: "restore_file_tags"), systemImage: "arrow.uturn.backward") {
                    TVModalHandoff.afterFocusSettles {
                        showsRestoreConfirmation = true
                        Task { @MainActor in
                            await Task.yield()
                            focusedRestoreControl = RestoreFocus.cancel
                        }
                    }
                }
                .disabled(restoreProgress?.isFinished == false)
            }
        } label: {
            TVDetailMoreMenuLabel(focused: focused)
        }
        .menuStyle(.button)
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedRestoreControl, equals: RestoreFocus.more)
        .focusEffectDisabled()
        .accessibilityLabel(Text("more"))
        .accessibilityIdentifier("tv.album.more")
    }

    /// 盘面图跟着这张专辑里正在放的那首(分碟专辑放到第二张就换第二张的盘面),没在放就看第一首。
    private var discFaceSongID: String? {
        if let current = store.currentSongID, store.song(current)?.albumID == albumID { return current }
        return store.songIDs(forAlbum: albumID).first
    }

    private func loadDiscFace() async {
        guard let songID = discFaceSongID, let song = store.library.song(id: songID) else {
            discFace = nil
            return
        }
        let found = await TVAlbumDiscArtwork.face(for: song, store: store)
        guard !Task.isCancelled else { return }
        discFace = found?.image
    }

    /// 专辑文件夹里有封底就铺成背景;专辑换了 id(补全改了专辑名)跟着重找。
    private func loadBackCover() async {
        guard let firstSongID = store.songIDs(forAlbum: albumID).first else {
            backCover = nil
            return
        }
        let found = await TVAlbumBackArtwork.softenedFirstImage(forAlbumSongID: firstSongID, store: store)
        guard !Task.isCancelled else { return }
        #if DEBUG
        plog("TV album back cover album=\(albumID.prefix(12)) found=\(found != nil)")
        #endif
        backCover = found.map { BackCover(id: $0.id, image: $0.image) }
    }

    private func albumScrapeDismissed() {
        followAlbumAfterScrape()
        // 刚补全完:读内存里的曲库(目录跟着写有一小段滞后)。
        Task { @MainActor in await refreshLocallyScrapedSongs(store.currentSongIDs(forAlbum: albumID)) }
    }

    /// 专辑里全是 Apple Music 的歌时,问一次目录这张专辑还有哪些曲目资料库里没有。
    private func loadAppleMusicRemainder(album: TVAlbum, songIDs: [String]) async {
        let librarySongs = songIDs.compactMap { store.library.song(id: $0) }
        guard !librarySongs.isEmpty,
              librarySongs.allSatisfy({ $0.sourceID == AppleMusicLibraryIdentity.sourceID }) else {
            appleMusicRemainder = nil
            return
        }
        let remainder = await TVAppleMusicPlayer.albumRemainder(
            title: album.title,
            artist: album.artist,
            librarySongs: librarySongs
        )
        guard !Task.isCancelled else { return }
        appleMusicRemainder = remainder
    }

    /// 曲目列表下面一段:Apple Music 上这张专辑其余的曲目。选中哪首都按 Apple Music 整张专辑
    /// 从那首开始放 —— 这几首不在曲库里,进不了电视的曲库队列。
    @ViewBuilder
    private func appleMusicRemainderSection(
        _ remainder: TVAppleMusicPlayer.AlbumRemainder,
        albumArtist: String
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "applelogo")
                .font(.system(size: 20, weight: .semibold))
            TVEyebrow(text: "Apple Music")
        }
        .foregroundStyle(TVColor.textFaint)
        .padding(.top, 28)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        ForEach(remainder.tracks) { track in
            appleMusicTrackRow(track, remainder: remainder, albumArtist: albumArtist)
        }
    }

    /// 资料库里没有的一首:字色压淡一档,没有长按菜单(收藏、加歌单都要曲库里的歌)。
    private func appleMusicTrackRow(
        _ track: TVAppleMusicPlayer.AlbumRemainder.Track,
        remainder: TVAppleMusicPlayer.AlbumRemainder,
        albumArtist: String
    ) -> some View {
        let showsArtist = !track.artist.isEmpty
            && track.artist.localizedCaseInsensitiveCompare(albumArtist) != .orderedSame
        return TVFocusButton(
            radius: 16, scale: 1.02, lift: 0,
            action: {
                store.playAppleMusicAlbum(
                    id: remainder.albumID,
                    title: remainder.title,
                    artist: remainder.artist,
                    startTrackID: track.id
                )
                finishPlayback(songID: nil)
            },
            focusBinding: $focusedTrackID, focusID: "appleMusic." + track.id
        ) { focused in
            HStack(spacing: 22) {
                Text(verbatim: showsRowNumbers ? "\(track.number)" : "")
                    .tvFont(.caption, design: .monospaced)
                    .foregroundStyle(TVColor.textFaint)
                    .frame(width: 56, alignment: .trailing)
                VStack(alignment: .leading, spacing: 4) {
                    Text(track.title).tvFont(.rowTitle)
                        .foregroundStyle(focused ? TVColor.text : TVColor.textMuted)
                        .lineLimit(1)
                    if showsArtist {
                        Text(track.artist).tvFont(.caption)
                            .foregroundStyle(TVColor.textFaint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                Text(TVFmt.time(track.duration))
                    .tvFont(.meta, design: .monospaced)
                    .foregroundStyle(TVColor.textFaint)
            }
            .padding(.horizontal, 22)
            .frame(minHeight: 84)
            .background(focused ? TVColor.surfaceStrong : TVColor.card.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("tv.album.appleMusicTrack.\(track.id)")
    }

    private func refreshLocallyScrapedSongs(_ songIDs: [String]) async {
        hasLocallyScrapedSongs = await store.metadataScraper.hasLocalTagChanges(songIDs: songIDs)
    }

    // MARK: 恢复文件标签

    private static func restoreStatus(_ progress: TVRestoreFileTagsProgress) -> String {
        if progress.isFinished {
            return String(
                format: String(localized: "metadata_status_reread_result_format"),
                Int64(progress.completed), Int64(progress.failed), Int64(progress.skipped)
            )
        }
        return String(
            format: String(localized: "metadata_status_reread_progress_format"),
            Int64(progress.processed), Int64(progress.total)
        )
    }

    /// 电视端弹框统一是「压暗背景 + 居中面板」;默认焦点在「取消」上。
    private func restoreConfirmation(_ songIDs: [String]) -> some View {
        ZStack {
            TVColor.bg.opacity(0.62).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                Text(String(localized: "restore_file_tags"))
                    .tvFont(.sectionTitle)
                    .foregroundStyle(TVColor.text)
                Text(String(localized: "restore_file_tags_message"))
                    .tvFont(.body)
                    .foregroundStyle(TVColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 18) {
                    TVPillButton(
                        title: String(localized: "restore_file_tags_confirm"),
                        systemImage: "arrow.uturn.backward",
                        style: .solid,
                        action: { restoreFileTags(songIDs) }
                    )
                    TVPillButton(
                        title: String(localized: "cancel"),
                        systemImage: "xmark",
                        focusBinding: $focusedRestoreControl,
                        focusID: RestoreFocus.cancel,
                        action: closeRestoreConfirmation
                    )
                }
            }
            .padding(36)
            .frame(width: 860, alignment: .leading)
            .tvPanel(radius: 22)
            // 面板底色是半透明的,压在曲目列表上会透出底下的字:垫一层不透明的页面底色。
            .background(TVColor.bg, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .focusSection()
        .accessibilityIdentifier("tv.album.restoreFileTags.confirm")
    }

    private func closeRestoreConfirmation() {
        showsRestoreConfirmation = false
        Task { @MainActor in
            await Task.yield()
            focusedRestoreControl = RestoreFocus.more
        }
    }

    private func restoreFileTags(_ songIDs: [String]) {
        closeRestoreConfirmation()
        songIDsBeforeScrape = songIDs
        restoreProgress = TVRestoreFileTagsProgress(total: songIDs.count)
        let scraper = store.metadataScraper
        Task { @MainActor in
            restoreProgress = await scraper.restoreFileTags(songIDs: songIDs) { restoreProgress = $0 }
            // 换回文件里的专辑名后,这张专辑的歌可能归到了另一个专辑 id 下。
            followAlbumAfterScrape()
            await refreshLocallyScrapedSongs(store.currentSongIDs(forAlbum: albumID))
        }
    }

    /// 补全改了专辑名(或专辑艺人)时,这张专辑的歌归到了新的专辑 id 下。
    private func followAlbumAfterScrape() {
        defer { songIDsBeforeScrape = [] }
        // 刚改完标签就要知道这张专辑还剩哪些歌:读内存里的曲库(目录跟着写有一小段滞后)。
        guard store.currentSongIDs(forAlbum: albumID).isEmpty,
              let moved = songIDsBeforeScrape.lazy.compactMap({ store.song($0)?.albumID }).first else { return }
        albumID = moved
    }

    private func trackRow(
        _ track: Track,
        nextTrackID: String?,
        albumArtist: String,
        onFocusChanged: @escaping (Bool) -> Void,
        action: @escaping () -> Void
    ) -> some View {
        let song = track.song
        let isCurrent = store.hasNowPlaying && store.currentSongID == song.id
        let showsArtist = !song.artist.isEmpty
            && song.artist.localizedCaseInsensitiveCompare(albumArtist) != .orderedSame
        return TVFocusButton(
            radius: 16, scale: 1.02, lift: 0,
            action: action, onFocusChanged: onFocusChanged,
            focusBinding: $focusedTrackID, focusID: track.id
        ) { focused in
            HStack(spacing: 22) {
                ZStack(alignment: .trailing) {
                    Text(verbatim: showsRowNumbers ? "\(track.number)" : "")
                        .tvFont(.caption, design: .monospaced)
                        .foregroundStyle(TVColor.textFaint)
                        .opacity(isCurrent ? 0 : 1)
                    if isCurrent {
                        TVNowPlayingBars(isPlaying: store.isPlaying)
                    }
                }
                .frame(width: 56, alignment: .trailing)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(song.title).tvFont(.rowTitle)
                            .foregroundStyle(isCurrent ? TVColor.brand : TVColor.text)
                            .lineLimit(1)
                        TVContentRatingBadge(songID: song.id)
                    }
                    if showsArtist {
                        Text(song.artist).tvFont(.caption)
                            .foregroundStyle(TVColor.textFaint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                // 随机时和下一首连着放(#335)。
                if let nextTrackID, store.isShuffleJoined(song.id, to: nextTrackID) {
                    Image(systemName: "link").font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(TVColor.textFaint)
                        .accessibilityLabel(Text("shuffle_link_joined_a11y"))
                }
                if store.isLiked(song.id) {
                    Image(systemName: LikeSymbolStyle.current.filled).font(.system(size: 22))
                        .foregroundStyle(TVColor.brand)
                }
                Text(TVFmt.time(song.duration))
                    .tvFont(.meta, design: .monospaced)
                    .foregroundStyle(TVColor.textFaint)
            }
            .padding(.horizontal, 22)
            .frame(minHeight: 84)
            .background(focused ? TVColor.surfaceStrong : TVColor.card,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .contextMenu {
            TVSongLikeMenuItem(store: store, songID: song.id)
            Button("add_to_playlist", systemImage: "text.badge.plus") {
                pendingPlaylistAdd = TVAddToPlaylistRequest(title: song.title, songIDs: [song.id])
            }
            Button("song_remove_from_device", systemImage: "minus.circle", role: .destructive) {
                pendingRemoval = TVLibraryRemovalRequest(title: song.title, songIDs: [song.id])
            }
        }
        .accessibilityIdentifier("tv.album.track.\(track.id)")
    }

    /// 年份 · 首数 · 总时长。
    private static func summary(album: TVAlbum, songs: [TVSong]) -> String {
        var parts: [String] = []
        if album.year > 0 { parts.append("\(album.year)") }
        parts.append(PMString("ext.tv.songsCount", songs.count))
        let total = songs.reduce(0) { $0 + TimeInterval.sanitized($1.duration) }
        if total > 0 { parts.append(total.formattedDuration) }
        return parts.joined(separator: " · ")
    }

    /// 轨号取标签里的(CUE 分轨就是 CUE 里的轨号),没有就按专辑里的顺序编号。
    /// `songs(forAlbum:)` 已按碟号、轨号排好,这里只标出每张碟的起点。
    private static func tracks(for songs: [TVSong], library: MusicLibrary) -> [Track] {
        let details = songs.map { library.song(id: $0.id) }
        let discs = Set(details.compactMap { $0?.discNumber }.filter { $0 > 0 })
        let isMultiDisc = discs.count > 1
        var previousDisc: Int?
        return songs.enumerated().map { index, song in
            let detail = details[index]
            let disc = detail?.discNumber ?? 0
            let header: Int?
            if isMultiDisc, disc > 0, disc != previousDisc {
                header = disc
                previousDisc = disc
            } else {
                header = nil
            }
            let number = detail?.trackNumber.flatMap { $0 > 0 ? $0 : nil } ?? index + 1
            return Track(id: song.id, song: song, number: number, discHeader: header)
        }
    }

    private func play(_ songIDs: [String], shuffled: Bool) {
        guard store.playResolvedQueue(songIDs: songIDs, shuffled: shuffled) else { return }
        // 全部 / 随机播放也记下开播的那一首:从播放页回来焦点落在它那一行,不是「全部播放」。
        finishPlayback(songID: store.currentSongID)
    }

    private func finishPlayback(songID: String?) {
        openPlayer(albumID, songID)
        dismiss()
    }
}

struct TVSongOrdinal: View {
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    let number: Int
    let largestNumber: Int

    var body: some View {
        if showsRowNumbers {
            Text(number, format: .number.grouping(.never))
                .tvFont(.meta, design: .monospaced)
                .foregroundStyle(TVColor.textFaint)
                .fixedSize()
        }
    }
}

/// 歌曲行 — 封面 + 标题/艺术家 + 时长。
struct TVSongRow: View {
    @Environment(TVStore.self) private var store
    @State private var pendingRemoval: TVLibraryRemovalRequest?
    @State private var pendingPlaylistAdd: TVAddToPlaylistRequest?
    let song: TVSong
    var ordinal: Int? = nil
    var largestOrdinal: Int = 1
    var reason: String? = nil
    // crash-pattern: allow song-id-collection-property 单张专辑/歌单等有界详情列表行入队 ID(整库歌曲页走 playInList)
    var queueSongIDs: [String]? = nil
    /// 队列要先在后台取的列表(目录排的「歌曲」页):给了就不看 `queueSongIDs`,放上了才调 `action`。
    var playInList: (@MainActor (TVSong) async -> Bool)? = nil
    /// 资料库「MV」页里的行:点了按 MV 放(带同名 MV 的歌也直接出画面)。
    var playsMusicVideo = false
    var action: () -> Void = {}
    /// 长列表分页要知道焦点走到哪一行了,见 `TVPagedSongIDList`。
    var onFocusChanged: (Bool) -> Void = { _ in }
    /// 父视图的焦点绑定(见 `TVFocusButton`):字母栏跳转、回到歌曲页时把焦点放到这一行。
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil

    var body: some View {
        let album = store.albumOf(song)
        let isCurrent = store.hasNowPlaying && store.currentSongID == song.id
        TVFocusButton(radius: TVRadius.card, scale: 1.02, lift: 0,
                      action: {
                          // 列表内点歌保持该列表为队列,并沿用当前随机开关;
                          // 没给列表时按可见曲库顺序续播。
                          if playsMusicVideo { store.prefersMusicVideoForNextPlay() }
                          if let playInList {
                              Task { @MainActor in
                                  guard await playInList(song) else { return }
                                  action()
                              }
                              return
                          }
                          if let queueSongIDs {
                              guard store.play(song, in: queueSongIDs) else { return }
                          } else { store.play(song) }
                          action()
                      },
                      onFocusChanged: onFocusChanged,
                      focusBinding: focusBinding,
                      focusID: focusID) { focused in
            HStack(spacing: 18) {
                TVArtworkView(coverKey: album?.id ?? "", artist: album?.artist ?? song.artist,
                              album: album?.title ?? "", songID: song.id, coverRef: song.coverRef,
                              tint: album?.tint ?? TVColor.brand,
                              tint2: album?.tint2 ?? .black, glyph: album?.glyph ?? "♪", size: 64, radius: 8)
                    .overlay {
                        if isCurrent {
                            ZStack {
                                Color.black.opacity(0.42)
                                TVNowPlayingBars(isPlaying: store.isPlaying, color: .white, barWidth: 4, height: 22)
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    if let reason {
                        Label(reason, systemImage: "sparkles")
                            .tvFont(.meta, weight: .semibold)
                            .foregroundStyle(TVColor.brand)
                            .lineLimit(1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let ordinal {
                            TVSongOrdinal(number: ordinal, largestNumber: largestOrdinal)
                        }
                        Text(song.title).tvFont(.cardTitle)
                            .foregroundStyle(isCurrent ? TVColor.brand : TVColor.text).lineLimit(2)
                        TVContentRatingBadge(songID: song.id)
                    }
                    Text(song.artist).tvFont(.caption)
                        .foregroundStyle(TVColor.textFaint).lineLimit(1)
                }
                Spacer(minLength: 0)
                if store.isLiked(song.id) {
                    Image(systemName: LikeSymbolStyle.current.filled).font(.system(size: 22)).foregroundStyle(TVColor.brand).accessibilityLabel(Text("liked_songs"))
                }
                Text(song.format).tvFont(.meta, weight: .semibold).foregroundStyle(TVColor.textGhost)
                Text(TVFmt.time(song.duration)).tvFont(.caption, design: .monospaced).foregroundStyle(TVColor.textFaint)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(focused ? TVColor.surfaceStrong : TVColor.card)
        }
        .contextMenu {
            TVDeferredMenuContent {
                TVSongLikeMenuItem(store: store, songID: song.id)
                Button("add_to_playlist", systemImage: "text.badge.plus") { pendingPlaylistAdd = TVAddToPlaylistRequest(title: song.title, songIDs: [song.id]) }
                Button("song_remove_from_device", systemImage: "minus.circle", role: .destructive) { pendingRemoval = TVLibraryRemovalRequest(title: song.title, songIDs: [song.id]) }
            }
        }
        .modifier(TVLibraryRemovalConfirmation(request: $pendingRemoval))
        .modifier(TVAddToPlaylistDialog(request: $pendingPlaylistAdd))
    }
}

/// 歌曲行长按菜单里的喜欢 / 取消喜欢与不喜欢(#193),与播放页封面菜单同一种写法。
/// 按值传入 store:菜单内容可能挪到独立宿主里求值,不读 `@Environment`。
struct TVSongLikeMenuItem: View {
    let store: TVStore
    let songID: String

    var body: some View {
        let liked = store.isLiked(songID)
        Button(
            PMString(liked ? "ext.tv.options.loved" : "ext.tv.options.love"),
            systemImage: LikeSymbolStyle.current.symbol(isLiked: liked)
        ) {
            store.toggleLiked(songID)
        }
        if store.canDislike(songID) {
            let disliked = store.isDisliked(songID)
            Button(
                disliked ? String(localized: "song_undislike") : String(localized: "song_dislike"),
                systemImage: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown"
            ) {
                store.toggleDisliked(songID)
            }
        }
        // 随机时连播(#335):和专辑里相邻的那首连着放,开着的打勾。
        ForEach(ShuffleLinkDirection.allCases, id: \.self) { direction in
            if store.shuffleLinkNeighborTitle(songID, direction) != nil {
                Button(
                    direction == .next
                        ? String(localized: "shuffle_link_next_long")
                        : String(localized: "shuffle_link_previous_long"),
                    systemImage: store.isShuffleLinked(songID, direction)
                        ? "checkmark"
                        : (direction == .next ? "forward.end" : "backward.end")
                ) {
                    store.toggleShuffleLink(songID, direction)
                }
            }
        }
        // 设过播放时间段的歌,长按就能开关它;时间段本身在播放页「更多」里编辑。
        if let song = store.library.song(id: songID), store.supportsPlaybackRange(for: song),
           let range = SongPlaybackRangeStore.shared.range(for: song) {
            let format = range.isEnabled
                ? String(localized: "playback_range_turn_off %@")
                : String(localized: "playback_range_turn_on %@")
            Button(
                String(format: format, SongPlaybackRangePolicy.rangeLabel(range)),
                systemImage: "selection.pin.in.out"
            ) {
                SongPlaybackRangeStore.shared.setEnabled(!range.isEnabled, for: song)
            }
        }
    }
}

/// 歌曲页给 `TVIndexedGrid` 的条目:只包一层 id,不为几十万首歌各建一份界面值。
struct TVSongIDItems: RandomAccessCollection {
    struct Item: Identifiable {
        let id: String
    }

    let list: TVSongIDList

    init(list: TVSongIDList) {
        self.list = list
    }

    init(ids: [String]) {
        list = TVSongIDList(source: ids)
    }

    var startIndex: Int { list.startIndex }
    var endIndex: Int { list.endIndex }
    subscript(position: Int) -> Item { Item(id: list[position]) }
}

/// 由歌曲 ID 列表驱动的分页歌曲列表。
///
/// 整份列表一次性交给 `ForEach`,遥控器就会失去响应 —— 原因和行数上限见
/// `TVLongListPagingPolicy`。点歌仍以完整列表入队,分页只影响渲染多少行。
struct TVPagedSongIDList: View {
    // crash-pattern: allow song-id-collection-property 单张专辑/艺人/歌单/流派详情页分页曲目 ID 列表
    let songIDs: [String]
    var alignment: HorizontalAlignment = .center
    var spacing: CGFloat = 10
    var action: () -> Void = {}
    /// 父视图的焦点绑定,每一行的焦点 id 是 `focusIDPrefix` + 歌曲 id(从播放页回来时放回刚播的那首)。
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusIDPrefix = ""
    /// 首次渲染就要覆盖到的那一首,免得它排在第一页之后、焦点放不上去。
    var revealingSongID: String? = nil

    @Environment(TVStore.self) private var store

    var body: some View {
        TVPagedList(
            songIDs, id: \.self, alignment: alignment, spacing: spacing,
            revealing: revealingSongID.flatMap { songIDs.firstIndex(of: $0) }
        ) { index, songID, onFocusChanged in
            if let song = store.song(songID) {
                TVSongRow(
                    song: song,
                    ordinal: index + 1,
                    largestOrdinal: songIDs.count,
                    queueSongIDs: songIDs,
                    action: action,
                    onFocusChanged: onFocusChanged,
                    focusBinding: focusBinding,
                    focusID: focusBinding == nil ? nil : focusIDPrefix + songID
                )
            }
        }
    }
}
/// 专辑页「更多」→「更换封面」:恢复自动,或从专辑文件夹(分碟专辑连同各碟的子文件夹)里的图片
/// 挑一张存成这张专辑的封面。和 iPhone、Mac 的「更换封面」是同一份专辑封面设置,会同步到别的设备。
struct TVAlbumCoverPicker: View {
    let albumID: String

    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedID: String?

    struct Picture: Identifiable, Sendable {
        let entry: TVDirEntry
        let sourceID: String

        var id: String { "\(sourceID)|\(entry.path)" }
    }

    private enum Phase: Equatable { case loading, ready, saving, failed }

    @State private var pictures: [Picture] = []
    @State private var phase: Phase = .loading

    private static let automaticID = "automatic"
    private static let cardSize: CGFloat = 220
    /// 分碟专辑每张碟一个文件夹;列这么多个就够把专辑里的图找全。
    private static let maximumFolders = 8

    private var owner: LibraryArtworkOwner { LibraryArtworkOwner(kind: .album, id: albumID) }

    private var isAutomatic: Bool {
        store.library.artworkPresentation(for: owner).resolution == .automatic
    }

    var body: some View {
        ZStack {
            TVAmbientBackdrop(tint: TVColor.brand, tint2: TVColor.brandSecondary, strength: 0.4)
            TVColor.bg.opacity(0.5).ignoresSafeArea()
            panel
                .padding(.horizontal, 90)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .task { await load() }
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("tv.album.cover-picker")
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 26) {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "artwork_edit"))
                    .tvFont(.pageTitle)
                    .foregroundStyle(TVColor.text)
                if let album = store.album(albumID) {
                    Text(verbatim: [album.displayTitle, album.artist].filter { !$0.isEmpty }.joined(separator: " · "))
                        .tvFont(.cardTitle)
                        .foregroundStyle(TVColor.textMuted)
                        .lineLimit(1)
                }
            }
            Text(String(localized: "artwork_choose_folder_image"))
                .tvFont(.eyebrow)
                .foregroundStyle(TVColor.textMuted)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 36) {
                    automaticCard
                    ForEach(pictures) { picture in
                        pictureCard(picture)
                    }
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 12)
            }
            .scrollClipDisabled()
            .focusSection()
            status
        }
        .padding(.horizontal, 60).padding(.vertical, 46)
        .frame(maxWidth: 1500, alignment: .leading)
        .tvPanel(radius: 26)
        .disabled(phase == .saving)
    }

    @ViewBuilder
    private var status: some View {
        switch phase {
        case .loading, .saving:
            ProgressView()
        case .failed:
            Text(String(localized: "artwork_invalid_image"))
                .tvFont(.caption)
                .foregroundStyle(TVColor.textMuted)
        case .ready:
            if pictures.isEmpty {
                Text(String(localized: "artwork_folder_images_empty"))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
            }
        }
    }

    private var automaticCard: some View {
        let focused = focusedID == Self.automaticID
        return Button {
            _ = store.library.setAutomaticArtwork(for: owner)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous)
                        .fill(TVColor.surfaceStrong)
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 56, weight: .light))
                        .foregroundStyle(TVColor.textMuted)
                }
                .frame(width: Self.cardSize, height: Self.cardSize)
                .overlay(alignment: .topTrailing) { if isAutomatic { selectedBadge } }
                .tvFocusRing(focused, radius: TVRadius.cover)
                Text(String(localized: "artwork_mode_automatic"))
                    .tvFont(.rowTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                    .frame(width: Self.cardSize, alignment: .leading)
            }
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedID, equals: Self.automaticID)
        .focusEffectDisabled()
    }

    private func pictureCard(_ picture: Picture) -> some View {
        let focused = focusedID == picture.id
        return Button {
            choose(picture)
        } label: {
            VStack(alignment: .leading, spacing: 14) {
                TVAlbumFolderPictureThumbnail(picture: picture, size: Self.cardSize)
                    .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
                    .tvFocusRing(focused, radius: TVRadius.cover)
                Text(verbatim: picture.entry.name)
                    .tvFont(.meta)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: Self.cardSize, alignment: .leading)
            }
        }
        .buttonStyle(TVBareButtonStyle())
        .focused($focusedID, equals: picture.id)
        .focusEffectDisabled()
    }

    private var selectedBadge: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 34))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, TVColor.brand)
            .padding(12)
    }

    private func load() async {
        var seenFolders: Set<String> = []
        var seenPictures: Set<String> = []
        var found: [Picture] = []
        for songID in store.songIDs(forAlbum: albumID) {
            guard seenFolders.count < Self.maximumFolders,
                  let song = store.library.song(id: songID),
                  seenFolders.insert(TVAlbumBackArtwork.directoryKey(for: song)).inserted,
                  let listing = await TVAlbumFolderPictures.listing(for: song, store: store) else { continue }
            guard !Task.isCancelled else { return }
            // 专辑文件夹里的排在前面,各碟子文件夹里的跟在后面。
            for entry in (listing.albumFolder ?? []) + listing.songFolder {
                let picture = Picture(entry: entry, sourceID: song.sourceID)
                if seenPictures.insert(picture.id).inserted { found.append(picture) }
            }
        }
        pictures = found
        phase = .ready
    }

    private func choose(_ picture: Picture) {
        guard phase != .saving else { return }
        phase = .saving
        Task {
            if await save(picture) {
                dismiss()
            } else {
                phase = .failed
            }
        }
    }

    private func save(_ picture: Picture) async -> Bool {
        guard let data = await TVAlbumFolderPictures.originalData(
            of: picture.entry,
            sourceID: picture.sourceID,
            store: store
        ) else { return false }
        let processed = await Task.detached(priority: .userInitiated) {
            LibraryArtworkImageProcessor.processUpload(data)
        }.value
        guard let processed,
              let contentID = await MetadataAssetStore.shared.storeCustomArtwork(processed) else { return false }
        return store.library.setUploadedArtwork(contentID: contentID, for: owner)
    }
}

/// 「更换封面」里一张文件夹图片的缩略图;读图、缩图和缓存与专辑封底共用。
private struct TVAlbumFolderPictureThumbnail: View {
    let picture: TVAlbumCoverPicker.Picture
    let size: CGFloat

    @Environment(TVStore.self) private var store
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            TVColor.surfaceStrong
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(TVColor.textFaint)
            }
        }
        .frame(width: size, height: size)
        .task(id: picture.id) {
            let file = TVAlbumFolderPictures.file(picture.entry)
            let key = TVAlbumBackArtwork.memoryKey(sourceID: picture.sourceID, file: file)
            if let cached = PlayerBackdropMemoryCache.shared.image(forKey: key) {
                image = cached
                return
            }
            let load = TVAlbumBackArtwork.loader(file: file, sourceID: picture.sourceID, store: store)
            let loaded = await Task.detached(priority: .userInitiated) { await load() }.value
            guard let loaded, !Task.isCancelled else { return }
            PlayerBackdropMemoryCache.shared.insert(loaded, forKey: key)
            image = loaded
        }
    }
}
struct TVContentRatingBadge: View {
    @Environment(TVStore.self) private var store
    let songID: String?

    var body: some View {
        if let songID, store.library.song(id: songID)?.contentMetadata?.isExplicit == true {
            Image(systemName: "e.square.fill")
                .font(.system(size: 18))
                .foregroundStyle(TVColor.textMuted)
                .fixedSize()
                .accessibilityLabel(Text(PMString("content_explicit")))
        }
    }
}
#endif
