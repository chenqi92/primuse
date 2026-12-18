#if os(tvOS)
import SwiftUI
import PrimuseKit

/// 首页的焦点记忆与跨换页复用的推荐状态。首页随顶栏换页移出视图树时保留推荐候选与 AI 推荐模型,
/// 切回首页当帧即展示既有内容,避免重新查库与布局二次跳变。
@MainActor
final class TVHomeBrowseMemory {
    /// 打开专辑页的那张卡片:专辑页按 Menu 关掉时焦点回到它。
    var cardID: String?
    let aiRecommendation = AIRecommendationViewModel()
    let chartsBoard = TVHomeChartsBoard()
    var topGenres: [LibraryGenre] = []
    var genreCovers: [String: [TVSong]] = [:]
    var recommendationCandidateKey: String?
    // crash-pattern: allow library-array-property 首页推荐候选缓存,上界 12 首
    var recommendationCandidates: [Song] = []
    var cachedDiscoveryKey: String?
    var cachedMixItems: [TVHomeMixItem] = []
    var cachedRecAlbumIDs: [String] = []
    var cachedRecReasons: [String: String] = [:]

    /// 换页签回来时不恢复焦点(焦点照旧在顶栏);推荐缓存留着。
    func forget() {
        cardID = nil
    }

    /// 内存告警或退后台清理可重建数组；保留 `cardID` 以维持返回时的焦点恢复。
    func releaseRebuildableCaches() {
        topGenres.removeAll(keepingCapacity: false)
        genreCovers.removeAll(keepingCapacity: false)
        recommendationCandidateKey = nil
        recommendationCandidates.removeAll(keepingCapacity: false)
        cachedDiscoveryKey = nil
        cachedMixItems.removeAll(keepingCapacity: false)
        cachedRecAlbumIDs.removeAll(keepingCapacity: false)
        cachedRecReasons.removeAll(keepingCapacity: false)
    }
}

/// tvOS 首页 — 支持经典杂志版式、智能推荐优先无界拼贴画布与听歌榜优先巨幕领奖台。
struct TVHomeView: View {
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence
    @Environment(\.tvListeningHistory) private var listeningHistory
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppThemePreferences.accentHexKey)
    private var accentHex = AppThemePreferences.defaultAccentHex
    @AppStorage(AppThemePreferences.coverDrivenAmbientKey)
    private var coverDrivenAmbient = AppThemePreferences.defaultCoverDrivenAmbient
    @AppStorage("primuse.ai.recommendationScene.v1")
    private var recommendationSceneRawValue = AIRecommendationScene.automatic.rawValue
    @AppStorage(TVHomeStyle.storageKey) private var homeStyleRaw: String?
    private var homeStyle: TVHomeStyle { .resolved(homeStyleRaw) }
    @AppStorage(TVHomeSectionConfiguration.storageKey) private var homeSectionsRawValue = ""
    @AppStorage(TVHomeLayout.storageKey) private var layoutRawValue = ""
    @State private var topGenres: [LibraryGenre]
    @State private var genreCovers: [String: [TVSong]]
    @State private var homePage: TVHomePage?
    @AppStorage(RecentlyAddedAlbumPolicy.showsExternalAlbumsKey) private var showsExternalAlbums = false
    // crash-pattern: allow library-array-property 首页推荐候选池(调用 store.recommendationCandidates(limit: 12),上界 12 首)
    @State private var recommendationCandidates: [Song]
    @State private var recommendationHistoryRevision = 0
    @State private var recommendationClockRevision = 0
    @State private var chartsStatsRevision = 0
    @State private var spotlightTint: Color?
    @State private var spotlightTint2: Color?
    @State private var showsRadioAdd = false
    /// 这次「添加电台」是从空首页的按钮打开的:加上第一个台后空态整块换成了电台排,
    /// 原来的按钮不在了,关闭时由这里把焦点放到第一张电台卡片上。
    @State private var radioAddFromEmptyState = false
    @State private var radioDeleteRequest: TVRadioDeleteRequest?
    @State private var selectedAlbum: TVAlbum?
    @FocusState private var focusedRadioID: String?
    /// 电台以外的卡片(歌曲 / 专辑),值是 `cardID(_:_:)`。关掉专辑页时据此放回焦点。
    @FocusState private var focusedCardID: String?
    /// 关掉专辑页时放回哪张卡片,以及跨换页的推荐缓存,由 TVRoot 持有(首页会整页移出视图树)。
    let browseMemory: TVHomeBrowseMemory
    private var aiRecommendation: AIRecommendationViewModel { browseMemory.aiRecommendation }
    private var chartsBoard: TVHomeChartsBoard { browseMemory.chartsBoard }
    /// 记住的卡片已经不在了:焦点照旧回顶栏。
    var onReturnToTabs: () -> Void = {}
    var openPlayer: () -> Void = {}
    /// 「全部电台」卡片:切到「电台」一级页。
    var openRadioLibrary: () -> Void = {}
    /// 电台的添加 / 重命名 / 删除确认弹层。只报弹层在不在,关闭后的焦点由这里和系统负责,
    /// TVRoot 不改焦点(它的关闭处理会把首页的焦点送回顶栏)。
    var onModalPresentationChanged: (Bool) -> Void = { _ in }

    init(
        browseMemory: TVHomeBrowseMemory = TVHomeBrowseMemory(),
        onReturnToTabs: @escaping () -> Void = {},
        openPlayer: @escaping () -> Void = {},
        openRadioLibrary: @escaping () -> Void = {},
        onModalPresentationChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.browseMemory = browseMemory
        self.onReturnToTabs = onReturnToTabs
        self.openPlayer = openPlayer
        self.openRadioLibrary = openRadioLibrary
        self.onModalPresentationChanged = onModalPresentationChanged
        _recommendationCandidates = State(initialValue: browseMemory.recommendationCandidates)
        _topGenres = State(initialValue: browseMemory.topGenres)
        _genreCovers = State(initialValue: browseMemory.genreCovers)
    }

    /// 首页电台那一排最多放几个台。台多的时候(音乐源镜像动辄上千个)整排一次性构造
    /// 会很卡,其余的去「电台」页看,那里是懒加载的网格。
    static let homeRadioLimit = 20
    /// 封面故事的大封面:比原来大一号,圆角收小一点,像杂志上印的照片。
    static let heroArtworkSize: CGFloat = 420

    #if DEBUG
    /// 截图用的 `radioAdd` 只在首次进首页时打开一次。
    @MainActor private static var didOpenDebugRadioAdd = false
    #endif

    /// 刊头上的日期,跟系统语言(「10月18日 星期六」「Saturday, October 18」)。
    private var issueDate: String {
        // 每 15 分钟的时钟刷新也让刊头过了零点换日期。
        _ = recommendationClockRevision
        return Date.now.formatted(.dateTime.month(.wide).day().weekday(.wide))
    }

    var body: some View {
        // 封面故事的所有值每次求值只算一遍(`TVHomeHeroSnapshot`);曲库有没有、几首几张都在里面,
        // 取主线程外读好的那一份,body 里不读目录。
        let snap = TVHomeHeroSnapshot.current(store: store)
        let scheme = HomeFreeformWorkspace.decode(layoutRawValue).activeFreeformScheme
        let showsGenres = snap.hasRealLibrary && scheme == nil && homeSections.isShown(.genres)
        let initialSlide = homeStyle == .charts ? chartsBoard.slides(store: store, fallback: snap).first : nil
        let activePrimaryTint = (homeStyle != .classic ? (spotlightTint ?? initialSlide?.tint) : nil) ?? snap.hero.tint
        let activeSecondaryTint = (homeStyle != .classic ? (spotlightTint2 ?? initialSlide?.tint2) : nil) ?? snap.hero.tint2
        let bleeds = TVHomeTopChromePolicy.bleedsUnderTopChrome(.home, style: homeStyle)
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ZStack {
                TVAmbientBackdrop(tint: activePrimaryTint, tint2: activeSecondaryTint, strength: homeStyle == .classic ? 0.7 : 0.86)
                GeometryReader { geo in
                    ZStack {
                        RadialGradient(colors: [(coverDrivenAmbient ? activePrimaryTint : heroAmbientTint(snap)).opacity(0.42), .clear],
                                       center: UnitPoint(x: 0.78, y: 0.28),
                                       startRadius: 0, endRadius: geo.size.width * 0.55)
                        LinearGradient(colors: heroScrim,
                                       startPoint: .leading, endPoint: .trailing)
                    }
                }
            }
            // 经典首页的大幅模糊封面色只留在内容区，不溢出到顶栏；两种新风格一直铺到屏幕上沿（见 `TVHomeTopChrome`）。
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: bleeds ? .black : .clear, location: 0),
                                       .init(color: .black, location: 0.16)],
                               startPoint: .top, endPoint: .bottom)
            }
            // 几层铺满全屏的光晕、渐变连同蒙版合成一张图：系统侧栏展开、收起时内容区每一帧都整个重画，
            // 不合成就每帧都把它们重算一遍、再离屏套一次蒙版。
            .modifier(TVHomeFlattened())
            .ignoresSafeArea(edges: bleeds ? .all : [.horizontal, .bottom])
            .allowsHitTesting(false)

            if !snap.hasRealLibrary && (snap.isLoading || !store.library.isReady || store.isPreparingLibraryContent) {
                ProgressView(String(localized: "library_quick_access_loading"))
                    .tvFont(.caption)
            } else if !snap.hasRealLibrary && store.radioStations.isEmpty {
                TVEmptyState(
                    icon: "music.note.house",
                    title: PMString("ext.tv.home.empty"),
                    subtitle: store.cloudSnapshotNeedsUpload ? PMString("ext.tv.home.snapshotMissing") : PMString("ext.tv.home.emptyWithRadio"),
                    actionTitle: PMString("ext.tv.radio.add"),
                    // 没有曲库时删掉最后一个台,整页换成这个空态,删除后的焦点交给这颗按钮。
                    focusBinding: $focusedRadioID,
                    focusID: TVRadioFocusID.add,
                    action: {
                        radioAddFromEmptyState = true
                        showsRadioAdd = true
                    }
                ).tvPage()
            } else {
                // 新风格的主舞台往上铺到屏幕上沿：铺多高看滚动区上沿让出的安全区，滚动不裁上沿。
                GeometryReader { geo in
                    ScrollView(.vertical, showsIndicators: false) {
                        Group {
                            if homeStyle == .classic {
                                classicScrollContent(snap: snap, scheme: scheme)
                            } else {
                                modernScrollContent(snap: snap, scheme: scheme, topBleed: geo.safeAreaInsets.top)
                            }
                        }
                        .task(id: showsGenres ? store.library.catalogHost?.revisions.genres : nil) {
                            if showsGenres { await refreshGenres() }
                        }
                    }
                    .scrollClipDisabled(bleeds)
                    .ignoresSafeArea(.container, edges: homeStyle == .classic ? [] : [.horizontal, .bottom])
                    .overlay(alignment: .top) {
                        if bleeds { TVHomeTopScrim(safeAreaTop: geo.safeAreaInsets.top) }
                    }
                }
            }
        }
        .tvFullScreenCover(isPresented: $showsRadioAdd, onDismiss: focusRadioRowAfterAdd) {
            TVRadioAddView().environment(store)
        }
        .onChange(of: showsRadioAdd) { _, shows in onModalPresentationChanged(shows) }
        .tvFullScreenCover(item: $homePage, onDismiss: focusRememberedCard) { page in
            homeDestination(page).environment(store).environment(intelligence)
        }
        .onChange(of: homePage?.id) { _, id in onModalPresentationChanged(id != nil) }
        .modifier(TVAlbumDetailPresenter(
            album: $selectedAlbum,
            openPlayer: openPlayer,
            onPresentationChanged: onModalPresentationChanged,
            onClosed: focusRememberedCard
        ))
        .onDisappear {
            if homePage == nil && selectedAlbum == nil { browseMemory.forget() }
            if showsRadioAdd { onModalPresentationChanged(false) }
        }
        // 删掉一张后焦点交给同一排的邻居;这一排删空了就交给「添加电台」卡片,
        // 没有曲库时则是整页空态上的「添加电台」按钮。
        .modifier(TVRadioDeleteConfirmationHost(
            request: $radioDeleteRequest,
            focus: $focusedRadioID,
            currentIDs: { homeRadioStations.map(\.id) },
            store: store,
            onPresentationChanged: onModalPresentationChanged
        ))
        #if DEBUG
        .onAppear {
            if TVDebugLaunch.screen == "radioAdd", !Self.didOpenDebugRadioAdd {
                Self.didOpenDebugRadioAdd = true
                showsRadioAdd = true
            }
        }
        #endif
        .task(id: store.libraryBrowseRevision) {
            AlbumRecommendationService.shared.refresh(library: store.library)
            // 居家场景的点亮;场景那一排还没点亮时是空的,挂在它自己身上的任务不会跑。
            ListeningIntentService.shared.refresh(library: store.library)
        }
        .task(id: recommendationRefreshKey) {
            guard showsRecommendations, intelligence.shouldShowRemoteRecommendations,
                  !recommendationCandidates.isEmpty, recommendationAlbumsReady else { return }
            await aiRecommendation.refresh(
                scene: recommendationScene,
                candidates: recommendationCandidates,
                using: intelligence,
                unit: recommendationUnit,
                albumCandidates: recommendationAlbumCandidates,
                reuseSurface: .tvHome
            )
        }
        .task(id: recommendationCandidateRefreshKey) {
            let key = recommendationCandidateRefreshKey
            // 首页关掉了推荐那一排就不必再挑候选。
            guard intelligence.settingsStore.recommendationsEnabled,
                  showsRecommendations else {
                recommendationCandidates = []
                browseMemory.recommendationCandidates = []
                browseMemory.recommendationCandidateKey = nil
                return
            }
            if browseMemory.recommendationCandidateKey == key, !recommendationCandidates.isEmpty {
                return
            }
            let loaded = await store.recommendationCandidates(limit: 12)
            guard !Task.isCancelled else { return }
            recommendationCandidates = loaded
            browseMemory.recommendationCandidates = loaded
            browseMemory.recommendationCandidateKey = key
        }
        .onReceive(NotificationCenter.default.publisher(for: .primusePlaybackHistoryDidChange)) { _ in
            recommendationHistoryRevision &+= 1
            chartsStatsRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseListeningStatsDidChange)) { _ in
            chartsStatsRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            chartsStatsRevision &+= 1
        }
        .onChange(of: scenePhase) { _, next in
            if next == .active { chartsStatsRevision &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseMemoryPressure)) { _ in
            guard scenePhase != .active else { return }
            browseMemory.releaseRebuildableCaches()
        }
        .task(id: chartsRefreshKey) {
            guard homeStyle == .charts else { return }
            await chartsBoard.refresh(
                signature: chartsDataSignature,
                listeningHistory: listeningHistory,
                configuration: store.library.artistNameConfiguration
            )
        }
        .onReceive(
            Timer.publish(every: 15 * 60, on: .main, in: .common).autoconnect()
        ) { _ in
            recommendationClockRevision &+= 1
        }
    }

    private var homeSections: TVHomeSectionConfiguration { .decode(homeSectionsRawValue) }

    private var showsRecommendations: Bool {
        homeStyle == .recommendations || homePage?.id == TVHomePage.recommendations.id
            || (homeSections.isShown(.recommendations) && !HomeFreeformWorkspace.decode(layoutRawValue).isFreeformActive)
    }

    private var chartsDataSignature: String {
        "\(store.recommendationRevision)#\(chartsStatsRevision)"
            + "#\(PlayHistoryStore.shared.resolutionRevision)"
            + "#\(store.library.artistNameConfiguration.cacheSignature)"
    }

    private var chartsRefreshKey: String? {
        guard homeStyle == .charts else { return nil }
        return "\(chartsBoard.period.rawValue)#\(chartsBoard.hasManualPeriod)#\(chartsDataSignature)"
    }

    private func classicScrollContent(snap: TVHomeHeroSnapshot, scheme: HomeFreeformScheme?) -> some View {
        VStack(alignment: .leading, spacing: 30) {
            if !snap.hasRealLibrary && store.cloudSnapshotNeedsUpload {
                Label(PMString("ext.tv.home.snapshotMissing"), systemImage: "icloud.and.arrow.up")
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
            }
            if snap.hasRealLibrary, let scheme {
                if scheme.showsClassicHero { heroZone(snap) }
                else { masthead }
                TVHomeCanvas(scheme: scheme, links: homeLinks)
            } else {
                if snap.hasRealLibrary && !homeSections.isShown(.albumPick) { masthead }
                let sections = homeStyle.sections(homeSections.visibleSections)
                if snap.hasRealLibrary, sections.first == .albumPick {
                    heroZone(snap)
                    let remaining = Array(sections.dropFirst())
                    if !remaining.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 30) {
                            ForEach(remaining, id: \.self) { section in
                                homeSection(section, snap: snap)
                            }
                        }
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 30) {
                        ForEach(sections, id: \.self) { section in
                            homeSection(section, snap: snap)
                        }
                    }
                }
            }
        }
        .tvPage()
    }

    private func modernScrollContent(snap: TVHomeHeroSnapshot, scheme: HomeFreeformScheme?, topBleed: CGFloat) -> some View {
        let remote = intelligence.shouldShowRemoteRecommendations && !recommendationCandidates.isEmpty
        let feed = cachedModernDiscoveryFeed(snap: snap, remote: remote)
        let mixItems = feed.mixItems
        let recAlbumIDs = feed.recAlbumIDs
        let recReasons = feed.recReasons

        return VStack(alignment: .leading, spacing: 26) {
            if !snap.hasRealLibrary && store.cloudSnapshotNeedsUpload {
                Label(PMString("ext.tv.home.snapshotMissing"), systemImage: "icloud.and.arrow.up")
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .padding(.horizontal, TVSpace.pageH)
                    .tvPageTop()
            }
            if snap.hasRealLibrary {
                TVHomeSpotlight(
                    snapshot: snap,
                    style: homeStyle,
                    links: homeLinks,
                    chartsBoard: homeStyle == .charts ? chartsBoard : nil,
                    recommendedAlbumIDs: recAlbumIDs,
                    recommendedReasons: recReasons,
                    mixCompanions: mixItems,
                    scene: homeStyle == .recommendations && remote ? recommendationScene : nil,
                    // 场景切换入口留在紧邻下方的「智能推荐」标题栏，Spotlight 只展示场景眉标，避免上下重复且操作栏折行。
                    chooseScene: nil,
                    onPaletteChange: { primary, secondary in
                        if spotlightTint != primary { spotlightTint = primary }
                        if spotlightTint2 != secondary { spotlightTint2 = secondary }
                    },
                    topBleed: topBleed
                )
                .modifier(TVHomeStageTopTracking())
            }
            LazyVStack(alignment: .leading, spacing: 42) {
                if snap.hasRealLibrary {
                    if homeStyle == .charts {
                        TVHomeChartsShelf(board: chartsBoard, links: homeLinks)
                        TVHomeTopTenShelf(board: chartsBoard, links: homeLinks)
                    } else {
                        discoveryMix(expanded: false, items: mixItems)
                    }
                }
                if snap.hasRealLibrary, let scheme {
                    TVHomeCanvas(scheme: scheme, links: homeLinks)
                } else {
                    ForEach(homeStyle.sections(homeSections.visibleSections), id: \.self) { section in
                        homeSection(section, snap: snap)
                    }
                }
            }
            .padding(.horizontal, TVSpace.pageH)
            .padding(.top, snap.hasRealLibrary ? 0 : TVSpace.pageTop)
        }
        .padding(.bottom, TVSpace.pageBottom)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// 首次显示还没有流派卡片，读取任务挂在始终存在的首页内容容器上。
    private func refreshGenres() async {
        var delay = Duration.milliseconds(300)
        while !Task.isCancelled {
            if let reader = store.readableCatalogReader {
                do {
                    if !topGenres.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                    let limit = TVHomeGenreRow.limit + 1
                    let (top, sampleSongs) = try await reader.read { catalog -> ([LibraryGenre], [String: [Song]]) in
                        let genres = try catalog.genres(topBySongCount: limit)
                        var samples: [String: [Song]] = [:]
                        for genre in genres.prefix(TVHomeGenreRow.limit) {
                            let choice = TVHomeLayout.genre(genre)
                            let ids = try catalog.freeformCategorySongIDs(source: choice.source(), sort: .recentlyAdded, limit: 3)
                            if !ids.isEmpty {
                                samples[genre.id] = try catalog.songs(ids: ids, scope: .visibleMusic)
                            }
                        }
                        return (genres, samples)
                    }
                    try Task.checkCancellation()
                    let mapped = sampleSongs.mapValues { $0.map(store.songMapper.map) }
                    topGenres = top
                    genreCovers = mapped
                    browseMemory.topGenres = top
                    browseMemory.genreCovers = mapped
                    return
                } catch is CancellationError { return }
                catch {
                    if delay == .milliseconds(300) { plog("TV home genres unavailable: \(error)") }
                }
            }
            do { try await Task.sleep(for: delay) } catch { return }
            delay = min(delay * 2, .seconds(4))
        }
    }

    private var homeLinks: TVHomeLinks {
        TVHomeLinks(focus: $focusedCardID, open: { page, id in
            browseMemory.cardID = id
            homePage = page
        }, album: { album, id in
            browseMemory.cardID = id
            selectedAlbum = album
        }, player: openPlayer)
    }

    @ViewBuilder private func homeDestination(_ page: TVHomePage) -> some View {
        switch page {
        case .settings: TVHomeSectionsSettingsView()
        case .recommendations: discoveryMix(expanded: true)
        case .ranking(let period, let category):
            TVHomeRankingPage(period: period, category: category, openPlayer: openPlayer)
        case .genres: TVHomeGenreList(openPlayer: openPlayer)
        case .category(let source, let title, let sort, let play):
            TVHomeCategoryDetail(source: source, title: title, sort: sort, play: play, openPlayer: openPlayer)
        case .playlist(let list): TVPlaylistDetailView(playlist: list, openPlayer: openPlayer)
        case .songs(let destination): TVSongCollectionView(destination: destination, openPlayer: openPlayer)
        }
    }

    /// 首页的一排。此刻没内容的排什么也不画(不占间距)。
    @ViewBuilder
    private func homeSection(_ section: TVHomeSection, snap: TVHomeHeroSnapshot) -> some View {
        switch section {
        case .albumPick:
            if snap.hasRealLibrary { heroZone(snap) }
        case .homeScenes:
            if snap.hasRealLibrary {
                TVHomeSceneRow(
                    focusBinding: $focusedCardID,
                    cardID: { cardID("scene", $0.rawValue) },
                    reflectionTint: heroAmbientTint(snap),
                    onStarted: { _ in openPlayer() }
                )
            }
        case .recommendations:
            if homeStyle == .charts {
                discoveryMix(expanded: false, cameo: true)
            } else if intelligence.shouldShowRemoteRecommendations,
                      !recommendationCandidates.isEmpty {
                intelligentRecommendationSection
            } else {
                // 主线程外读好的那一份(`TVHomeAlbumRow`),一次求值只取一遍;冷启动第一份到之前这一排不画。
                let recommended = store.recommended
                if !recommended.isEmpty {
                    TVRow(label: PMString("ext.tv.home.madeForYou"), rule: homeStyle == .classic) {
                        ForEach(Array(recommended.enumerated()), id: \.offset) { _, album in
                            albumCard(album, row: "made")
                        }
                    }
                }
            }
        case .recentlyPlayed:
            if snap.hasRealLibrary {
                let classic = homeStyle == .classic
                let recentlyPlayed = store.recentlyPlayed
                if !recentlyPlayed.isEmpty {
                    if homeStyle == .recommendations {
                        TVHomeRecentTrackWall(
                            label: PMString("ext.tv.home.recentlyPlayed"),
                            songs: recentlyPlayed,
                            focusBinding: $focusedCardID,
                            cardID: { cardID("recent", $0) },
                            openPlayer: openPlayer
                        )
                    } else {
                        TVRow(label: PMString("ext.tv.home.recentlyPlayed"), rule: classic) {
                            ForEach(Array(recentlyPlayed.enumerated()), id: \.element.id) { index, song in
                                TVSongCard(song: song, ordinal: index + 1, action: openPlayer)
                                    .focused($focusedCardID, equals: cardID("recent", song.id))
                            }
                        }
                    }
                } else if snap.heroAlbum == nil {
                    let leading = store.leadingVisibleSongs(limit: 15)
                    if homeStyle == .recommendations, !leading.isEmpty {
                        TVHomeRecentTrackWall(
                            label: PMString("ext.tv.nav.library"),
                            songs: leading,
                            focusBinding: $focusedCardID,
                            cardID: { cardID("songs", $0) },
                            openPlayer: openPlayer
                        )
                    } else {
                        TVRow(label: PMString("ext.tv.nav.library"), rule: classic) {
                            ForEach(Array(leading.enumerated()), id: \.element.id) { index, song in
                                TVSongCard(song: song, ordinal: index + 1, action: openPlayer)
                                    .focused($focusedCardID, equals: cardID("songs", song.id))
                            }
                        }
                    }
                }
            }
        case .genres:
            if snap.hasRealLibrary, !topGenres.isEmpty {
                TVHomeGenreRow(genres: topGenres, links: homeLinks, style: homeStyle, covers: genreCovers)
            }
        case .likedAlbums:
            if snap.hasRealLibrary {
                let likedAlbums = store.likedAlbums
                if !likedAlbums.isEmpty {
                    TVRow(label: String(localized: "library_liked_albums_title"), rule: homeStyle == .classic) {
                        ForEach(likedAlbums) { album in
                            albumCard(album, row: "liked")
                        }
                    }
                }
            }
        case .recentlyAdded:
            if snap.albumCount > 0 {
                let recentAlbums = store.recentlyAddedAlbumsForHome(includingExternalSongs: showsExternalAlbums)
                TVRow(label: PMString("ext.tv.home.recentlyAdded"), rule: homeStyle == .classic,
                      showsExternalAlbums: $showsExternalAlbums) {
                    if homeStyle == .classic {
                        recentlyAddedPlayCard
                    } else {
                        TVHomeRecentAddedCollageCard(
                            albums: recentAlbums,
                            focusBinding: $focusedCardID,
                            focusID: cardID("added", "play-recent")
                        ) {
                            if store.playRecentlyAdded(includingExternalSongs: showsExternalAlbums) { openPlayer() }
                        }
                    }
                    ForEach(recentAlbums) { album in
                        albumCard(album, row: "added")
                    }
                }
            }
        case .radio:
            radioRow
        }
    }

    /// 「最近添加」这一排打头的播放卡片(#390):从最新的专辑起,把最近加进来的歌连着放。
    private var recentlyAddedPlayCard: some View {
        let id = cardID("added", "play-recent")
        return TVRadioTileCard(
            icon: "play.fill",
            title: String(localized: "home_play_recently_added"),
            subtitle: String(localized: "home_play_recently_added_subtitle"),
            dashed: false,
            width: 240,
            focusBinding: $focusedCardID,
            focusID: id
        ) {
            if store.playRecentlyAdded(includingExternalSongs: showsExternalAlbums) { openPlayer() }
        }
    }

    /// 有曲库没电台时也留着这一排,末尾的卡片就是电视端添加电台的入口。
    private var radioRow: some View {
        TVRow(
            label: PMString("ext.tv.radio.title"),
            sub: store.radioStations.isEmpty
                ? nil
                : TVRadioText.stationCount(store.radioStations.count),
            rule: homeStyle == .classic
        ) {
            let homeStations = homeRadioStations
            // 长按挪动只在这一排里算,台不会被挪出首页。
            let homeStationIDs = homeStations.map(\.id)
            ForEach(homeStations) { station in
                TVRadioStationCard(
                    station: station,
                    siblingIDs: homeStationIDs,
                    focusBinding: $focusedRadioID,
                    onDelete: {
                        radioDeleteRequest = TVRadioDeleteRequest(station: $0, siblingIDs: homeStationIDs)
                    },
                    onModalPresentationChanged: onModalPresentationChanged,
                    action: openPlayer
                )
            }
            if store.radioStations.count > Self.homeRadioLimit {
                TVRadioAllStationsCard(count: store.radioStations.count, action: openRadioLibrary)
            }
            TVRadioAddCard(focusBinding: $focusedRadioID) { showsRadioAdd = true }
        }
    }

    private var homeRadioStations: [RadioStation] {
        Array(store.radioStations.prefix(Self.homeRadioLimit))
    }

    private func focusRadioRowAfterAdd() {
        guard radioAddFromEmptyState else { return }
        radioAddFromEmptyState = false
        guard let first = store.radioStations.first?.id else { return }
        Task { @MainActor in
            await Task.yield()
            focusedRadioID = first
        }
    }

    // MARK: - 关掉专辑页后的焦点

    /// 同一张专辑 / 同一首歌会出现在好几排里,焦点 id 带上所在的那一排。
    private func cardID(_ row: String, _ id: String) -> String { row + ":" + id }

    /// 按下专辑卡片先进专辑页;在专辑页里起播,播放页盖在专辑页上。专辑页按 Menu 关掉时焦点回到这张卡片。
    private func albumCard(_ album: TVAlbum, row: String) -> some View {
        let id = cardID(row, album.id)
        return TVAlbumCard(album: album, action: openPlayer,
                           onOpen: {
                               browseMemory.cardID = id
                               selectedAlbum = album
                           },
                           focusBinding: $focusedCardID, focusID: id,
                           showsExternalAlbums: row == "added" ? $showsExternalAlbums : nil)
    }

    /// 专辑页刚收起时设的焦点可能被吞掉,没落上就再设一次;
    /// 那张卡片已经不在(比如那张专辑被删了)就交回顶栏。用掉即忘。
    private func focusRememberedCard() {
        guard let target = browseMemory.cardID else { return }
        browseMemory.cardID = nil
        if TVHomeStageFocus.owns(target) {
            // 主舞台的按钮归舞台自己的焦点管：写进外层焦点由舞台接走，外层随即清空，不能当成「没落上」送回顶栏。
            Task { @MainActor in
                focusedCardID = target
                try? await Task.sleep(for: .milliseconds(300))
                focusedCardID = target
            }
            return
        }
        Task { @MainActor in
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
                focusedCardID = target
                try? await Task.sleep(nanoseconds: 100_000_000)
                if focusedCardID == target { break }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let landed = focusedCardID == target
            #if DEBUG
            plog("TV home return focus=\(landed ? "card" : "other") target=\(target.prefix(24))")
            #endif
            if !landed, focusedCardID == nil, focusedRadioID == nil { onReturnToTabs() }
        }
    }

    private var recommendationScene: AIRecommendationScene {
        AIRecommendationScene(rawValue: recommendationSceneRawValue) ?? .automatic
    }

    /// 推荐单位(歌曲 / 专辑 / 混合),与手机、Mac 的同一个设置项。
    @AppStorage(AIRecommendationUnit.storageKey)
    private var recommendationUnitRawValue = AIRecommendationUnit.defaultUnit.rawValue

    private var recommendationUnit: AIRecommendationUnit {
        .stored(recommendationUnitRawValue)
    }

    /// 智能推荐这一排开头的整张专辑候选:主视觉那张情景推荐之后排着的,本地
    /// `AlbumRecommender` 挑的;智能服务只在其中重排。
    private var recommendationAlbumPool: [AlbumRecommendation] {
        guard recommendationUnit.includesAlbums else { return [] }
        return AlbumRecommendationService.shared
            .forYouAlbumCandidates(excludingCurrentPick: true)
            .filter { store.album($0.albumID) != nil }
    }

    /// 要专辑时,等本地专辑推荐算出来再去问,免得冷启动先问一次只有歌曲的。
    private var recommendationAlbumsReady: Bool {
        !recommendationUnit.includesAlbums || AlbumRecommendationService.shared.recommendations != nil
    }

    private var recommendationAlbumCandidates: [AIRecommendationAlbumCandidate] {
        recommendationAlbumPool.map {
            $0.intelligenceCandidate(genre: store.library.visibleAlbum(id: $0.albumID)?.genre)
        }
    }

    /// 专辑卡在前(混合:两张),智能服务挑的先放、没挑的由本地结果补上,再接歌曲。
    private func recommendationEntries(songs: [TVSong], albums: [AlbumRecommendation]) -> [AIRecommendationFeedEntry] {
        AIRecommendationFeedComposer.compose(
            unit: recommendationUnit,
            intelligentAlbumKeys: aiRecommendation.isStreaming ? [] : aiRecommendation.orderedAlbumKeys,
            localAlbumKeys: albums.map(\.albumID),
            songIDs: songs.map(\.id)
        )
    }

    private func recommendedAlbumReason(_ albumID: String) -> String {
        if let reason = aiRecommendation.albumReason(for: albumID), !reason.isEmpty { return reason }
        return recommendationAlbumPool.first { $0.albumID == albumID }?.reason.text ?? ""
    }

    /// 按下进专辑页(与首页其它专辑卡一致),整张播放在专辑页里按原曲序进行。
    private func recommendedAlbumCard(_ album: TVAlbum, reason: String? = nil) -> some View {
        let id = cardID("aiAlbum", album.id)
        let resolvedReason = reason ?? recommendedAlbumReason(album.id)
        return TVAlbumCard(
            album: album,
            subtitleOverride: resolvedReason.isEmpty ? nil : resolvedReason,
            action: openPlayer,
            onOpen: {
                browseMemory.cardID = id
                selectedAlbum = album
            },
            focusBinding: $focusedCardID,
            focusID: id
        )
    }

    private var recommendationCandidateRefreshKey: String {
        "\(store.recommendationRevision)#\(recommendationHistoryRevision)#"
            + "\(intelligence.settingsStore.recommendationsEnabled)#\(showsRecommendations)"
    }

    private var recommendationRefreshKey: String? {
        guard showsRecommendations, intelligence.shouldShowRemoteRecommendations,
              !recommendationCandidates.isEmpty else { return nil }
        return [
            recommendationSceneRawValue,
            recommendationUnitRawValue,
            String(recommendationAlbumsReady),
            recommendationAlbumPool.map(\.albumID).joined(separator: "|"),
            String(intelligence.settingsStore.revision),
            String(intelligence.regionAvailability.revision),
            String(recommendationHistoryRevision),
            String(recommendationClockRevision),
            recommendationCandidates.map(\.id).joined(separator: "|"),
        ].joined(separator: "#")
    }

    private var displayedRecommendationSongs: [TVSong] {
        aiRecommendation.orderedSongs(from: recommendationCandidates).compactMap {
            store.song($0.id)
        }
    }

    private func resolvedDiscoveryItems(snap: TVHomeHeroSnapshot? = nil) -> [TVHomeMixItem] {
        let remote = intelligence.shouldShowRemoteRecommendations && !recommendationCandidates.isEmpty
        let songs = remote ? displayedRecommendationSongs : []
        let entries = remote ? recommendationEntries(songs: songs, albums: recommendationAlbumPool) : []
        let items = entries.compactMap { entry -> TVHomeMixItem? in
            switch entry {
            case .album(let id):
                return store.album(id).map { .album($0, recommendedAlbumReason(id)) }
            case .song(let id):
                return songs.first { $0.id == id }.map { .song($0, aiRecommendation.reason(for: id) ?? "") }
            }
        }
        var resolved = items
        if resolved.isEmpty { resolved = store.recommended.map { .album($0, "") } }
        if resolved.isEmpty {
            let snapshot = snap ?? TVHomeHeroSnapshot.current(store: store)
            if let album = snapshot.heroAlbum { resolved = [.album(album, "")] }
            else if let song = snapshot.heroSong { resolved = [.song(song, "")] }
        }
        return resolved
    }

    private func cachedModernDiscoveryFeed(
        snap: TVHomeHeroSnapshot,
        remote: Bool
    ) -> (mixItems: [TVHomeMixItem], recAlbumIDs: [String], recReasons: [String: String]) {
        let aiKeys = remote && !aiRecommendation.isStreaming ? aiRecommendation.orderedAlbumKeys.joined(separator: ",") : ""
        let candKeys = remote ? recommendationCandidates.map(\.id).joined(separator: ",") : ""
        let cacheKey = [
            String(store.libraryBrowseRevision),
            String(store.recommendationRevision),
            String(store.albumArtworkPaletteRevision),
            String(recommendationHistoryRevision),
            recommendationSceneRawValue,
            recommendationUnitRawValue,
            String(remote),
            String(aiRecommendation.isStreaming),
            aiKeys,
            candKeys,
            aiRecommendation.summaryText ?? "",
            snap.hero.id,
        ].joined(separator: "#")
        if browseMemory.cachedDiscoveryKey == cacheKey, !browseMemory.cachedMixItems.isEmpty {
            return (browseMemory.cachedMixItems, browseMemory.cachedRecAlbumIDs, browseMemory.cachedRecReasons)
        }
        let mix = resolvedDiscoveryItems(snap: snap)
        let pool = remote ? recommendationAlbumPool : []
        let albumIDs = remote
            ? (aiRecommendation.isStreaming ? [] : aiRecommendation.orderedAlbumKeys) + pool.map(\.albumID)
            : store.recommended.map(\.id)
        let reasons = Dictionary(
            albumIDs.compactMap { id -> (String, String)? in
                let text = aiRecommendation.albumReason(for: id).flatMap { $0.isEmpty ? nil : $0 }
                    ?? pool.first { $0.albumID == id }?.reason.text ?? ""
                return text.isEmpty ? nil : (id, text)
            },
            uniquingKeysWith: { first, _ in first }
        )
        browseMemory.cachedDiscoveryKey = cacheKey
        browseMemory.cachedMixItems = mix
        browseMemory.cachedRecAlbumIDs = albumIDs
        browseMemory.cachedRecReasons = reasons
        return (mix, albumIDs, reasons)
    }

    private func discoveryMix(expanded: Bool, cameo: Bool = false, items: [TVHomeMixItem]? = nil) -> some View {
        let remote = intelligence.shouldShowRemoteRecommendations && !recommendationCandidates.isEmpty
        let resolved = items ?? cachedModernDiscoveryFeed(snap: TVHomeHeroSnapshot.current(store: store), remote: remote).mixItems
        return TVHomeDiscoveryMix(
            expanded: expanded,
            links: homeLinks,
            items: resolved,
            scene: remote ? recommendationScene : nil,
            chooseScene: { recommendationSceneRawValue = $0.rawValue },
            summary: remote ? (aiRecommendation.summaryText ?? aiRecommendation.statusText) : nil,
            cameo: cameo
        )
    }

    private var intelligentRecommendationSection: some View {
        let albumPool = recommendationAlbumPool
        let albumsByID = Dictionary(
            albumPool.compactMap { candidate in store.album(candidate.albumID).map { (candidate.albumID, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        let songs = displayedRecommendationSongs
        let songsByID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = recommendationEntries(songs: songs, albums: albumPool)
        return VStack(alignment: .leading, spacing: 14) {
            // 和其它排一样一个栏目一道细线,线压在情景按钮上面。
            Rectangle()
                .fill(TVColor.text.opacity(0.18))
                .frame(height: 1)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(AIRecommendationScene.allCases, id: \.self) { scene in
                        recommendationSceneButton(scene)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            if let summary = aiRecommendation.summaryText {
                Text(summary)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(2)
                    .padding(.horizontal, 20)
            }
            let songOrdinals = Dictionary(entries.compactMap { entry -> String? in
                if case .song(let id) = entry { return id }
                return nil
            }.enumerated().map { ($0.element, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
            TVRow(
                label: PMString("ai_recommendation_home_title"),
                sub: aiRecommendation.statusText
            ) {
                ForEach(entries) { entry in
                    switch entry {
                    case .album(let albumID):
                        if let album = albumsByID[albumID] {
                            let reason = aiRecommendation.albumReason(for: albumID).flatMap { $0.isEmpty ? nil : $0 }
                                ?? albumPool.first { $0.albumID == albumID }?.reason.text ?? ""
                            recommendedAlbumCard(album, reason: reason)
                        }
                    case .song(let songID):
                        if let song = songsByID[songID] {
                            TVSongCard(
                                song: song,
                                ordinal: songOrdinals[songID],
                                reason: aiRecommendation.reason(for: song.id) ?? "",
                                action: openPlayer
                            )
                            .focused($focusedCardID, equals: cardID("ai", song.id))
                        }
                    }
                }
            }
        }
        #if DEBUG
        .task(id: entries.first?.id) {
            // 截图钩子 TV_SCREEN=homeAI:焦点放到智能推荐这一排的第一张,首页滚到这一排。
            guard TVDebugLaunch.screen == "homeAI", let first = entries.first else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            switch first {
            case .album(let albumID): focusedCardID = cardID("aiAlbum", albumID)
            case .song(let songID): focusedCardID = cardID("ai", songID)
            }
        }
        #endif
    }

    private func recommendationSceneButton(_ scene: AIRecommendationScene) -> some View {
        let selected = recommendationScene == scene
        return TVFocusButton(
            capsule: true,
            scale: 1.05,
            lift: 4,
            action: { recommendationSceneRawValue = scene.rawValue }
        ) { focused in
            Text(scene.localizedName)
                .tvFont(.caption, weight: .semibold)
                .foregroundStyle(focused ? TVColor.onFocusFill : (selected ? TVColor.onBrand : TVColor.text))
                .padding(.horizontal, 24)
                .padding(.vertical, 13)
                .background(
                    focused ? TVColor.focusFill : (selected ? TVColor.brand : TVColor.surface),
                    in: Capsule()
                )
        }
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func heroZone(_ snap: TVHomeHeroSnapshot) -> some View {
        TVHomeClassicHeroView(
            snap: snap,
            issueDate: issueDate,
            ambientTint: heroAmbientTint(snap),
            artworkSize: Self.heroArtworkSize,
            layoutRawValue: $layoutRawValue,
            onOpenSettings: { homePage = .settings },
            openPlayer: openPlayer
        )
    }

    private var masthead: some View {
        TVHomeClassicMasthead(
            issueDate: issueDate,
            layoutRawValue: $layoutRawValue,
            onOpenSettings: { homePage = .settings }
        )
    }

    private var heroScrim: [Color] {
        if colorScheme == .dark {
            return [.black.opacity(0.84), .black.opacity(0.66), .black.opacity(0.16), .clear]
        }
        return [TVColor.bg.opacity(0.98), TVColor.bg.opacity(0.82),
                TVColor.bg.opacity(0.26), .clear]
    }

    private func heroAmbientTint(_ snap: TVHomeHeroSnapshot) -> Color {
        coverDrivenAmbient ? snap.hero.tint : TVColor.brand(hex: accentHex)
    }
}
#endif
