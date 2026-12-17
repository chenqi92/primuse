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
    var topGenres: [LibraryGenre] = []
    var recommendationCandidateKey: String?
    // crash-pattern: allow library-array-property 首页推荐候选缓存,上界 12 首
    var recommendationCandidates: [Song] = []

    /// 换页签回来时不恢复焦点(焦点照旧在顶栏);推荐缓存留着。
    func forget() {
        cardID = nil
    }
}

/// tvOS 首页 — Top Shelf hero + 三行横向 shelf(对应 tvos.jsx 的 TVHomeArtboard)。
struct TVHomeView: View {
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence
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
    @State private var homePage: TVHomePage?
    @AppStorage(RecentlyAddedAlbumPolicy.showsExternalAlbumsKey) private var showsExternalAlbums = false
    // crash-pattern: allow library-array-property 首页推荐候选池(调用 store.recommendationCandidates(limit: 12),上界 12 首)
    @State private var recommendationCandidates: [Song]
    @State private var recommendationHistoryRevision = 0
    @State private var recommendationClockRevision = 0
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
        ZStack {
            ZStack {
                TVAmbientBackdrop(tint: snap.hero.tint, tint2: snap.hero.tint2, strength: 0.7)
                GeometryReader { geo in
                    ZStack {
                        RadialGradient(colors: [heroAmbientTint(snap).opacity(0.4), .clear],
                                       center: UnitPoint(x: 0.8, y: 0.3),
                                       startRadius: 0, endRadius: geo.size.width * 0.5)
                        LinearGradient(colors: heroScrim,
                                       startPoint: .leading, endPoint: .trailing)
                    }
                }
            }
            // 大幅模糊的封面色只留在内容区，避免溢出到顶栏。
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black, location: 0.16)],
                               startPoint: .top, endPoint: .bottom)
            }
            // 几层铺满全屏的光晕、渐变连同蒙版合成一张图：系统侧栏展开、收起时内容区每一帧都整个重画，
            // 不合成就每帧都把它们重算一遍、再离屏套一次蒙版。
            .modifier(TVHomeFlattened())
            .ignoresSafeArea(edges: [.horizontal, .bottom])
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
                ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 30) {
                    // 只有电台、iCloud 里又确实还没有曲库:说清楚要去 iPhone / Mac 上传(连不上之类会自己重试的不提示)。
                    if !snap.hasRealLibrary && store.cloudSnapshotNeedsUpload {
                        Label(PMString("ext.tv.home.snapshotMissing"), systemImage: "icloud.and.arrow.up")
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted)
                    }
                    if snap.hasRealLibrary, homeStyle != .classic {
                        TVHomeSpotlight(snapshot: snap, style: homeStyle, links: homeLinks)
                        if homeStyle == .charts { TVHomeChartsShelf(links: homeLinks) }
                        else { discoveryMix(expanded: false) }
                    }
                    if snap.hasRealLibrary, let scheme {
                        if homeStyle == .classic {
                            if scheme.showsClassicHero { heroZone(snap) }
                            else { masthead }
                        }
                        TVHomeCanvas(scheme: scheme, links: homeLinks)
                    } else {
                        if homeStyle == .classic && snap.hasRealLibrary && !homeSections.isShown(.albumPick) { masthead }
                        ForEach(homeStyle.sections(homeSections.visibleSections), id: \.self) { section in
                            homeSection(section, snap: snap)
                        }
                    }
                }
                .tvPage()
                .task(id: showsGenres ? store.library.catalogHost?.revisions.genres : nil) {
                    if showsGenres { await refreshGenres() }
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

    /// 首次显示还没有流派卡片，读取任务挂在始终存在的首页内容容器上。
    private func refreshGenres() async {
        var delay = Duration.milliseconds(300)
        while !Task.isCancelled {
            if let reader = store.readableCatalogReader {
                do {
                    if !topGenres.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
                    let limit = TVHomeGenreRow.limit + 1
                    let top = try await reader.read { try $0.genres(topBySongCount: limit) }
                    try Task.checkCancellation()
                    topGenres = top
                    browseMemory.topGenres = top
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
            if intelligence.shouldShowRemoteRecommendations,
               !recommendationCandidates.isEmpty {
                intelligentRecommendationSection
            } else {
                // 主线程外读好的那一份(`TVHomeAlbumRow`),一次求值只取一遍;冷启动第一份到之前这一排不画。
                let recommended = store.recommended
                if !recommended.isEmpty {
                    TVRow(label: PMString("ext.tv.home.madeForYou"), rule: true) {
                        ForEach(Array(recommended.enumerated()), id: \.offset) { _, album in
                            albumCard(album, row: "made")
                        }
                    }
                }
            }
        case .recentlyPlayed:
            if snap.hasRealLibrary {
                // 这一排画出来才读,一次求值只读一遍;在这里读,最近播放变了这一排自己会重画。
                let recentlyPlayed = store.recentlyPlayed
                if !recentlyPlayed.isEmpty {
                    TVRow(label: PMString("ext.tv.home.recentlyPlayed"), rule: true) {
                        ForEach(Array(recentlyPlayed.enumerated()), id: \.element.id) { index, song in
                            TVSongCard(song: song, ordinal: index + 1, action: openPlayer)
                                .focused($focusedCardID, equals: cardID("recent", song.id))
                        }
                    }
                } else if snap.heroAlbum == nil {
                    TVRow(label: PMString("ext.tv.nav.library"), rule: true) {
                        ForEach(Array(store.leadingVisibleSongs(limit: 15).enumerated()), id: \.element.id) { index, song in
                            TVSongCard(song: song, ordinal: index + 1, action: openPlayer)
                                .focused($focusedCardID, equals: cardID("songs", song.id))
                        }
                    }
                }
            }
        case .genres:
            if snap.hasRealLibrary, !topGenres.isEmpty { TVHomeGenreRow(genres: topGenres, links: homeLinks) }
        case .likedAlbums:
            if snap.hasRealLibrary {
                let likedAlbums = store.likedAlbums
                if !likedAlbums.isEmpty {
                    TVRow(label: String(localized: "library_liked_albums_title"), rule: true) {
                        ForEach(likedAlbums) { album in
                            albumCard(album, row: "liked")
                        }
                    }
                }
            }
        case .recentlyAdded:
            if snap.albumCount > 0 {
                TVRow(label: PMString("ext.tv.home.recentlyAdded"), rule: true,
                      showsExternalAlbums: $showsExternalAlbums) {
                    recentlyAddedPlayCard
                    // 专辑在主线程外读(`TVHomeAlbumRow`,按目录修订与「显示外部专辑」),第一份到之前只有播放卡片。
                    ForEach(store.recentlyAddedAlbumsForHome(includingExternalSongs: showsExternalAlbums)) { album in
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
            rule: true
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

    private func discoveryMix(expanded: Bool) -> some View {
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
            let snapshot = TVHomeHeroSnapshot.current(store: store)
            if let album = snapshot.heroAlbum { resolved = [.album(album, "")] }
            else if let song = snapshot.heroSong { resolved = [.song(song, "")] }
        }
        return TVHomeDiscoveryMix(
            expanded: expanded, links: homeLinks, items: resolved,
            scene: remote ? recommendationScene : nil,
            chooseScene: { recommendationSceneRawValue = $0.rawValue },
            summary: remote ? (aiRecommendation.summaryText ?? aiRecommendation.statusText) : nil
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

    /// 首页主视觉排成一页音乐杂志的封面故事:刊头(Primuse 与今天的日期)压一道细线;左边是栏目
    /// (此刻的情景)、大字专辑名、艺人、推荐语做成引文、一行数据,右边是大封面。按钮与原来一样。
    private func heroZone(_ snap: TVHomeHeroSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            masthead
            HStack(alignment: .center, spacing: 64) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        Capsule()
                            .fill(heroAmbientTint(snap))
                            .frame(width: 36, height: 5)
                        Text(snap.eyebrow.uppercased())
                            .tvFont(.eyebrow, weight: .bold)
                            .tracking(3)
                            .foregroundStyle(TVColor.text.opacity(0.86))
                            .lineLimit(1)
                    }
                    Text(snap.hero.title)
                        .tvFont(size: 76, weight: .bold, design: .serif, relativeTo: .largeTitle)
                        .tracking(-1)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .padding(.top, 18)
                    if !snap.hero.artist.isEmpty {
                        Text(snap.hero.artist)
                            .tvFont(size: 34, weight: .medium, relativeTo: .title3)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                            .padding(.top, 10)
                    }
                    if let heroReason = snap.reason {
                        pullQuote(heroReason, snap: snap)
                            .padding(.top, 26)
                    }
                    factStrip(snap)
                        .padding(.top, snap.reason == nil ? 22 : 24)
                    heroButtons(snap)
                        .padding(.top, 30)
                }
                Spacer(minLength: 0)
                heroArtwork(snap)
                    .shadow(color: .black.opacity(0.5), radius: 36, y: 18)
            }
            .padding(.top, 34)
            // 连右边的封面一起划成一个焦点区:侧栏模式下从右上角的「正在播放」按下,回到这排键上,不越过封面跳到场景卡片。
            .focusSection()
        }
        .frame(minHeight: 420)
        .padding(.bottom, 10)
    }

    /// 刊头:左边 Primuse,右边今天的日期,中间一道细线拉满。
    private var masthead: some View {
        HStack(alignment: .center, spacing: 24) {
            Text(verbatim: "PRIMUSE")
                .tvFont(size: 28, weight: .black, design: .serif, relativeTo: .title3)
                .tracking(7)
                .foregroundStyle(TVColor.text)
            Rectangle()
                .fill(TVColor.text.opacity(0.28))
                .frame(height: 1)
            Text(verbatim: issueDate)
                .tvFont(.meta, weight: .semibold)
                .tracking(1.4)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(1)
                .fixedSize()
            TVHomeSchemePicker(rawValue: $layoutRawValue) { homePage = .settings }
        }
        .accessibilityElement(children: .contain)
    }

    /// 推荐语排成引文:封面色的大引号挂在第一行前面(引号本来就画在字高的上沿),正文用衬线字。
    private func pullQuote(_ text: String, snap: TVHomeHeroSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: "\u{201C}")
                .tvFont(size: 72, weight: .bold, design: .serif, relativeTo: .largeTitle)
                .foregroundStyle(heroAmbientTint(snap))
                .accessibilityHidden(true)
            Text(verbatim: text)
                .tvFont(size: 30, design: .serif, relativeTo: .body)
                .foregroundStyle(TVColor.text.opacity(0.9))
                .lineSpacing(4)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 820, alignment: .leading)
    }

    private func factStrip(_ snap: TVHomeHeroSnapshot) -> some View {
        HStack(spacing: 20) {
            ForEach(Array(snap.facts(store: store).enumerated()), id: \.offset) { index, fact in
                if index > 0 {
                    Rectangle()
                        .fill(TVColor.text.opacity(0.26))
                        .frame(width: 1, height: 24)
                }
                Text(verbatim: fact)
                    .tvFont(.caption, weight: .semibold)
                    .tracking(0.6)
                    .monospacedDigit()
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func heroButtons(_ snap: TVHomeHeroSnapshot) -> some View {
        // 英语、德语一排放不下这几颗，放不下的折到下一行。
        TVButtonFlow(spacing: 16, lineSpacing: 16) {
            if let heroAlbum = snap.heroAlbum, snap.albumPick != nil {
                // 推荐的专辑:整张按原曲序播放,换一张在这个情景的备选之间轮换。
                TVPillButton(title: String(localized: "album_pick_play"), systemImage: "play.fill", style: .solid,
                             action: { playHeroAlbum(heroAlbum) })
                TVPillButton(title: String(localized: "album_pick_another"), systemImage: "arrow.triangle.2.circlepath",
                             action: { AlbumRecommendationService.shared.showAnother() })
                    .disabled(!AlbumRecommendationService.shared.canShowAnother)
                // 「不再推荐」:不用长按菜单(首页随推荐、焦点频繁重算,遥控器长按出来的菜单会跟着闪),
                // 只放一个图标,一排按钮才放得下。
                TVFocusButton(radius: 14, scale: 1.04, lift: 6, action: {
                    guard let pick = snap.albumPick else { return }
                    AlbumRecommendationService.shared.dismiss(albumID: pick.albumID)
                }) { focused in
                    Image(systemName: "hand.thumbsdown")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                        .frame(width: 36, height: 36)
                        .padding(18)
                        .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
                }
                .accessibilityLabel(Text("album_pick_dismiss"))
            } else {
                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid,
                             action: { playHero(shuffle: false) })
            }
            TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle",
                         action: { playHero(shuffle: true) })
            TVMedleyButton(isAvailable: store.canPlayLibraryMedley, resolveSongIDs: { store.songIDs }, onStarted: openPlayer)
        }
    }

    @ViewBuilder
    private func heroArtwork(_ snap: TVHomeHeroSnapshot) -> some View {
        if let heroAlbum = snap.heroAlbum {
            TVArtworkView(album: heroAlbum, size: Self.heroArtworkSize, radius: 10)
        } else if let heroSong = snap.heroSong {
            TVArtworkView(
                coverKey: "",
                artist: heroSong.artist,
                album: "",
                songID: heroSong.id,
                coverRef: heroSong.coverRef,
                tint: snap.hero.tint,
                tint2: snap.hero.tint2,
                glyph: snap.hero.glyph,
                size: Self.heroArtworkSize,
                radius: 10
            )
        } else {
            TVMusicPlaceholder(
                tint: snap.hero.tint,
                tint2: snap.hero.tint2,
                size: Self.heroArtworkSize,
                radius: 10
            )
        }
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

    private func playHero(shuffle: Bool) {
        if store.playAll(shuffle: shuffle) { openPlayer() }
    }

    /// 整张专辑按碟号、轨号的原曲序播放。
    private func playHeroAlbum(_ album: TVAlbum) {
        if store.playResolvedQueue(songIDs: store.albumPlaybackSongIDs(album.id), shuffled: false) { openPlayer() }
    }
}
#endif
