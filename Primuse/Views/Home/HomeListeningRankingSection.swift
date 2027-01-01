import SwiftUI
import PrimuseKit

struct HomeListeningRankingSection: View {
    @Environment(HomeDiscoveryModel.self) private var model
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(ServerListeningStatsService.self) private var serverStats: ServerListeningStatsService?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.playerCoversContent) private var playerCoversContent
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.homeGridCanvas) private var gridCanvas
    @AppStorage(LibraryReviewPreferences.enabledKey) private var reviewsEnabled = false
    @AppStorage("primuse.home.listeningPeriod") private var period = HomeListeningPeriod.all
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var category: HomeListeningCategory = .songs
    @State private var ranks: [HomeListeningRank] = []
    @State private var mergedNotes = MergedListeningNotes()
    /// `ranks` 算的是哪一张榜。切换分类后新榜要等后台算完才到，这段时间屏幕上
    /// 还是旧榜 —— 封面形状、点了播什么都得跟着旧榜走，不能跟着刚选中的分类走。
    @State private var rankedCategory: HomeListeningCategory = .songs
    @State private var rankedPeriod: HomeListeningPeriod = .all
    @State private var isLoading = true
    @State private var showsExpandedRanking = false
    /// 横着翻过一次（转过横屏、展开过折叠屏）。之后竖着拿时，收起的名次留在原处、只是不显示。
    @State private var hasShownColumns = false
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var layoutRawValue = ""

    private var layout: HomeSectionLayoutConfiguration {
        HomeConfigurationDecodeCache.sectionLayout(layoutRawValue)
    }

    /// 列表：展开后列到第几名，调到 5 及以下就不再提供展开（展开反而比收起还少，
    /// 那个按钮就没有意义了）。横排：货架铺到第几名。可在界面编辑里调整。
    private var expandedRankLimit: Int {
        layout.itemCount(for: .listeningRanking)
            ?? HomeSectionLayoutPolicy.defaultItemCount(for: .listeningRanking)
    }
    @State private var preparedRequest: Request?

    /// 上一次算好的榜。首页顶部切到电台、有声书再切回来时这一块整块重建,先摆上它:不再先转圈
    /// 再弹出榜单,选的时间范围和分类也不退回默认(#283)。只在这次运行里记着。
    private struct Board {
        let request: Request
        let ranks: [HomeListeningRank]
        let notes: MergedListeningNotes
    }
    @MainActor private static var lastBoard: Board?

    init() {
        guard let board = Self.lastBoard,
              board.request.period.rawValue == (UserDefaults.standard.string(forKey:"primuse.home.listeningPeriod") ?? "all")
        else { return }
        _category = State(initialValue: board.request.category)
        _ranks = State(initialValue: board.ranks)
        _mergedNotes = State(initialValue: board.notes)
        _rankedCategory = State(initialValue: board.request.category)
        _rankedPeriod = State(initialValue: board.request.period)
        _isLoading = State(initialValue: false)
        _preparedRequest = State(initialValue: board.request)
    }

    /// 歌曲、艺人、专辑榜不必等目录索引。内容分类变化独立刷新榜单，
    /// 只有目录榜需要跟随目录索引版本。
    struct Request: Equatable {
        let history: Int
        let collection: Int
        let classification: Int
        let historySnapshot: PlayHistoryStore.SnapshotRevision
        /// 记录里本机找不到的歌后台补认完一轮就变：重装、换设备后封面和播放跟着落到本机那一份上。
        let historyResolution: Int
        let folders: Int
        let period: HomeListeningPeriod
        let category: HomeListeningCategory
        let calendar: Calendar
        let artistNameConfiguration: ArtistNameConfiguration
        let serverConfigurationFingerprint: String?
        let serverSnapshotRevision: Int

        @MainActor
        init(
            model: HomeDiscoveryModel,
            library: MusicLibrary,
            period: HomeListeningPeriod,
            category: HomeListeningCategory,
            calendar: Calendar = ListeningCalendar.current,
            mergedSources: [MusicSource] = [],
            serverSnapshotRevision: Int = 0
        ) {
            history = model.historyRevision
            collection = library.catalogHost.map { Int(truncatingIfNeeded: $0.revisions.membership) } ?? library.visibleSongCollectionRevision
            classification = library.spokenWordClassificationRevision
            historySnapshot = PlayHistoryStore.shared.snapshotRevision
            historyResolution = PlayHistoryStore.shared.resolutionRevision
            folders = category == .folders ? model.revision : 0
            self.period = period
            self.category = category
            self.calendar = calendar
            artistNameConfiguration = library.artistNameConfiguration
            serverConfigurationFingerprint = mergedSources.isEmpty
                ? nil
                : mergedSources.map { $0.id + ":" + ServerListeningStatsFingerprint.configuration(for: $0) }.joined(separator: ",")
            self.serverSnapshotRevision = mergedSources.isEmpty ? 0 : serverSnapshotRevision
        }
    }

    var eligibleServerSources: [MusicSource] {
        HomeListeningRankingSources.eligibleServerSources(in: sourcesStore?.sources ?? [])
    }

    /// 想要「领奖台在左、名次榜在右」：iPad，以及所有横屏的手机。真正并不并排还要看
    /// 这一栏实际有多宽，见 `ListeningRankBoardLayout`。
    private var usesSideBySideBoard: Bool {
        sizeClass == .regular || heightClass.isCompact
    }

    /// iPhone Duo 内屏横握时各区块按手机的尺寸等级排，只看尺寸等级认不出来，要看画布：占到整行时也和 iPad 一样并排，
    /// 占半栏时放不下，`ListeningRankBoardLayout` 仍上下叠。
    static func prefersSideBySide(isPadOrLandscape: Bool, canvas: HomeGridCanvas) -> Bool {
        isPadOrLandscape || canvas == .wide
    }

    /// 第四名起分列横着翻，高度跟着领奖台，不再往下展开（MSG-234）：iPad、横屏的手机、iPhone Duo 内屏横握。
    /// 手机竖着拿仍是一名一行、可以展开；Mac 上用鼠标翻不动横滑，照旧铺开。
    private var usesColumns: Bool {
        #if os(iOS)
        Self.prefersSideBySide(isPadOrLandscape: usesSideBySideBoard, canvas: gridCanvas)
        #else
        false
        #endif
    }

    private var usesPadMetrics: Bool {
        sizeClass == .regular && !heightClass.isCompact
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ListeningRankHeaderLayout(prefersOneRow: usesColumns) {
                heading
                periodMenu
                categoryPicker
            }

            if showsLoadingPlaceholder {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 170)
                    .background(cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 20)
                    // 骨架、榜单、空态共处一个 VStack,交叉淡入会让两块同时占位
                    // 把下面的说明文字顶开,所以走「旧的直接走、新的淡进来」。
                    .pmAppearFade(.contentAppear)
            } else if !ranks.isEmpty {
                Group {
                    if layout.style(for: .listeningRanking) == .carousel {
                        shelf
                    } else {
                        board.padding(.horizontal, 20)
                    }
                }
                .pmAppearFade(.contentAppear)
                // 换榜时整块重建：领奖台的入场只在新榜站上来时走一次，
                // 播放记录更新引起的原地刷新不重播。淡入挂在 id 里面才会跟着重播。
                .id(BoardIdentity(period: rankedPeriod, category: rankedCategory))
            } else {
                emptyStateCard
            }

            if !scopeDescription.isEmpty {
                Text(scopeDescription)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .padding(.horizontal, 20)
            }
        }
        .contentShape(Rectangle())
        #if os(iOS)
        .gesture(HorizontalPageSwipeGesture(respectsLibraryGestures: true) { event in
            if case .ended(let distance, let velocity) = event {
                switchCategory(distance, velocity: velocity)
            }
        })
        #elseif os(macOS)
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            guard layout.style(for: .listeningRanking) != .carousel,
                  abs(drag.translation.width) > abs(drag.translation.height) * 1.5 else { return }
            switchCategory(drag.translation.width, velocity: drag.velocity.width)
        })
        #endif
        .task(id: playerCoversContent ? nil : currentRequest) {
            guard !playerCoversContent else { return }
            // 只有已展示的同一张榜静默更新时才让出转场时间。
            if !ranks.isEmpty, preparedRequest?.category == category, preparedRequest?.period == period {
                await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 5)
            }
            guard !Task.isCancelled, !playerCoversContent else { return }
            await refresh()
        }
        .onChange(of: period) { _, _ in showsExpandedRanking = false }
        .onChange(of: category) { _, _ in showsExpandedRanking = false }
    }

    private struct BoardIdentity: Hashable {
        let period: HomeListeningPeriod
        let category: HomeListeningCategory
    }

    private var showsLoadingPlaceholder: Bool { isLoading }

    @ViewBuilder
    private var emptyStateCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "trophy")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(HomeDiscoveryText.string("empty_ranking"))
                .font(.headline)
            Text(HomeDiscoveryText.string("ranking_hint"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 150)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 20)
        .pmAppearFade(.contentAppear)
    }

    private var scopeDescription: String {
        [category == .folders ? HomeDiscoveryText.string("folder_ranking_scope") : "", mergedNotes.scopeSuffix()]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: - 顶栏

    private var heading: some View {
        Text(HomeDiscoveryText.string("ranking"))
            .font(.title3.bold()).fixedSize(horizontal: true, vertical: false)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("home.listeningRanking")
    }

    /// 时间范围收进标题右侧的一个小菜单。首页别的区块都没有分段控件，
    /// 这里横着摆一条会让这一块读起来像设置页。
    private var periodMenu: some View {
        Menu {
            Picker("stats_range", selection: $period) {
                ForEach(HomeListeningPeriod.allCases, id: \.self) { period in
                    Text(LocalizedStringKey("stats_range_" + period.rawValue)).tag(period)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(LocalizedStringKey("stats_range_" + period.rawValue))
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(cardSurface, in: Capsule())
            .contentShape(Capsule())
        }
        .accessibilityLabel(Text("stats_range"))
        .accessibilityValue(Text(LocalizedStringKey("stats_range_" + period.rawValue)))
        .accessibilityIdentifier("home.rankingPeriod")
    }

    static func swipeTarget(from current: HomeListeningCategory, distance: CGFloat,
                            velocity: CGFloat, rtl: Bool) -> HomeListeningCategory {
        let categories = HomeListeningCategory.allCases
        guard abs(distance) >= 52 || HomeFaceSwipePolicy.exits(translationX: distance, velocityX: velocity),
              !(distance * velocity < 0 && abs(velocity) >= HomeFaceSwipePolicy.reversalVelocity),
              let index = categories.firstIndex(of: current) else { return current }
        let next = index + ((distance < 0) != rtl ? 1 : -1)
        return categories.indices.contains(next) ? categories[next] : current
    }

    private func switchCategory(_ distance: CGFloat, velocity: CGFloat) {
        category = Self.swipeTarget(from: category, distance: distance, velocity: velocity,
                                    rtl: layoutDirection == .rightToLeft)
    }

    private var categoryPicker: some View {
        ScrollViewReader { proxy in
            categoryChips.onChange(of: category) { _, selected in
                proxy.scrollTo(selected, anchor: .center)
            }
        }
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(HomeListeningCategory.allCases, id: \.self) { item in
                    Button { category = item } label: {
                        // 选中与否字重不变：字重一变胶囊宽度跟着变，整排会抖一下。
                        Text(categoryTitle(item))
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14).frame(minHeight: 32)
                            .foregroundStyle(category == item ? Color.accentColor : Color.secondary)
                            .background(
                                category == item ? Color.accentColor.opacity(0.15) : cardSurface,
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(category == item ? .isSelected : [])
                    .accessibilityIdentifier("home.rankingCategory." + item.rawValue)
                    .id(item)
                }
            }
            .padding(.horizontal, 20)
        }
        .pmStopsAtVerticalBar()
    }

    private func categoryTitle(_ category: HomeListeningCategory) -> String {
        category == .folders ? HomeDiscoveryText.string("folders")
            : NSLocalizedString("stats_rank_" + category.rawValue, comment: "")
    }

    // MARK: - 列表：领奖台 + 名次榜

    /// 竖着拿、或 Mac 上看得到几名。
    private var listedCount: Int {
        HomeListeningRankBoardPolicy.visibleCount(
            total: ranks.count, expandedLimit: expandedRankLimit, isExpanded: showsExpandedRanking
        )
    }

    /// 横着翻的时候一共几名。
    private var columnCount: Int {
        HomeListeningRankBoardPolicy.shelfCount(total: ranks.count, expandedLimit: expandedRankLimit)
    }

    private var offersExpansion: Bool {
        !usesColumns
            && HomeListeningRankBoardPolicy.offersExpansion(total: ranks.count, expandedLimit: expandedRankLimit)
    }

    /// Mac：长榜单独占满区块，避免展开后十几行挤在领奖台右侧。
    static func expandsAcrossBoard(remainingRows: Int, expanded: Bool) -> Bool {
        expanded && remainingRows > 5
    }

    private var board: some View {
        let podium = HomeListeningRankBoardPolicy.podiumSize
        let shownCount = usesColumns ? columnCount : listedCount
        // 横竖屏之间只换排布、不换子树：名次行和领奖台上都挂着长按菜单，旋转时把菜单的宿主换掉是
        // 记录在案的崩溃形态。横过屏以后，竖着收起的那几名也留着，只是不显示；没横过的手机不多建。
        let keptCount = usesColumns || hasShownColumns ? max(shownCount, columnCount) : shownCount
        let podiumCount = min(shownCount, podium)
        let rows = Array(ranks.prefix(keptCount).enumerated().dropFirst(podium))
        let shownRows = max(0, shownCount - podium)
        let showsCard = shownRows > 0 || offersExpansion
        let fullWidth = Self.expandsAcrossBoard(remainingRows: shownRows, expanded: offersExpansion && showsExpandedRanking)
        return ListeningRankBoardLayout(
            prefersSideBySide: !fullWidth && Self.prefersSideBySide(isPadOrLandscape: usesSideBySideBoard, canvas: gridCanvas),
            minimumColumnWidth: usesColumns ? ListeningRankRowsLayout.minimumColumnWidth(for: typeSize) : nil
        ) {
            ListeningRankPodium(count: podiumCount) { place in
                podiumColumn(ranks[place], place: place)
            }
            .frame(maxWidth: (usesColumns || usesSideBySideBoard) && showsCard ? 360 : .infinity)

            if showsCard {
                rankCard(rows, shown: shownRows, fullWidth: fullWidth)
            }
        }
        .onChange(of: usesColumns, initial: true) { _, inColumns in
            if inColumns { hasShownColumns = true }
        }
    }

    private var podiumMetrics: ListeningRankPodiumMetrics {
        heightClass.isCompact ? .compactHeight : ListeningRankPodiumMetrics()
    }

    private func podiumColumn(_ rank: HomeListeningRank, place: Int) -> some View {
        ListeningRankPodiumColumn(place: place, tintSong: artworkSong(for: rank), metrics: podiumMetrics) {
            VStack(spacing: 4) {
                rankAction(rank) {
                    ListeningRankPodiumHeadline(
                        place: place, title: rankTitle(rank), subtitle: rank.subtitle,
                        playCount: rank.playCount, trend: rank.trend, metrics: podiumMetrics
                    ) { size in
                        rankArtwork(rank, size: size, cornerRadius: place == 0 ? 12 : 10)
                    }
                }
                .buttonStyle(.pmPressable)
                .contextMenu { rankMenu(rank) }

                if rankedCategory == .songs, reviewsEnabled, let song = artworkSong(for: rank) {
                    compactRatingPicker(for: song, symbolSize: 9, buttonSize: 17)
                }
            }
        }
    }

    private func rankCard(
        _ rows: [(offset: Int, element: HomeListeningRank)], shown: Int, fullWidth: Bool
    ) -> some View {
        VStack(spacing: 0) {
            ListeningRankRows(ids: rows.map(\.element.id), inColumns: usesColumns, shown: shown, fillsWidth: fullWidth) {
                ForEach(rows, id: \.element.id) { position, rank in
                    let isShown = position < HomeListeningRankBoardPolicy.podiumSize + shown
                    rankRow(rank, position: position)
                        .overlay(alignment: .bottom) { Divider().padding(.leading, 53) }
                        .opacity(isShown ? 1 : 0)
                        .allowsHitTesting(isShown)
                        .accessibilityHidden(!isShown)
                }
            }

            if offersExpansion {
                Button {
                    pmWithAnimation(.list) {
                        showsExpandedRanking.toggle()
                    }
                } label: {
                    Label(
                        showsExpandedRanking
                            ? HomeDiscoveryText.string("collapse_ranking")
                            : String(
                                format: HomeDiscoveryText.string("expand_top_n"),
                                expandedRankLimit
                            ),
                        systemImage: showsExpandedRanking ? "chevron.up" : "chevron.down"
                    )
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tint)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.rankingExpand")
            }
        }
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func rankRow(_ rank: HomeListeningRank, position: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            rankAction(rank) {
                ListeningRankRowLabel(
                    position: position, title: rankTitle(rank), subtitle: rank.subtitle,
                    playCount: rank.playCount, listenedSeconds: rank.listenedSeconds,
                    trend: rank.trend,
                    share: HomeListeningRankBoardPolicy.share(
                        playCount: rank.playCount, leaderPlayCount: ranks.first?.playCount ?? 0
                    ),
                    showsDuration: true
                ) {
                    rankArtwork(rank, size: 42, cornerRadius: 8)
                }
            }
            .buttonStyle(.plain)

            if rankedCategory == .songs, reviewsEnabled, let song = artworkSong(for: rank) {
                HStack {
                    Spacer(minLength: 70)
                    compactRatingPicker(for: song)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 7)
            }
        }
        .contextMenu { rankMenu(rank) }
    }

    // MARK: - 横排：大数字货架

    private var shelf: some View {
        let count = HomeListeningRankBoardPolicy.shelfCount(total: ranks.count, expandedLimit: expandedRankLimit)
        let artworkSize: CGFloat = usesPadMetrics ? 128 : heightClass.value(108, compact: 84)
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 16) {
                ForEach(Array(ranks.prefix(count).enumerated()), id: \.element.id) { @Sendable position, rank in LazyItemCell {
                    rankAction(rank) {
                        ListeningRankShelfCard(
                            position: position, title: rankTitle(rank), subtitle: rank.subtitle,
                            playCount: rank.playCount, trend: rank.trend, artworkSize: artworkSize
                        ) { size in
                            rankArtwork(rank, size: size, cornerRadius: 11)
                        }
                    }
                    .buttonStyle(.pmPressable)
                    .contextMenu { rankMenu(rank) }
                } }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
        .pmStopsAtVerticalBar()
    }

    // MARK: - 共用

    /// 点一名上榜项目会发生什么：目录进目录，歌曲从这一首起播整张榜，
    /// 艺人和专辑进它们上榜的那些歌。
    @ViewBuilder
    private func rankAction<Content: View>(
        _ rank: HomeListeningRank, @ViewBuilder label: () -> Content
    ) -> some View {
        if let folderID = rank.folderID {
            NavigationLink {
                HomeFolderBrowser(nodeID: folderID)
                    .environment(model)
            } label: { label() }
        } else if rankedCategory == .songs {
            Button {
                // 歌曲榜一名就是一首歌：在几个源里各有一份时只放能播的那份，不连放两遍。
                HomeDiscoveryPlayback.play(
                    ids: ranks.compactMap { playableSongIDs($0).first },
                    startingAt: playableSongIDs(rank).first,
                    library: library, player: player
                )
            } label: { label() }
            .disabled(!canPlay(rank))
            .opacity(canPlay(rank) ? 1 : 0.5)
        } else {
            NavigationLink {
                HomeRankedSongsView(title: rank.title, songIDs: playableSongIDs(rank))
            } label: { label() }
            .disabled(!canPlay(rank))
            .opacity(canPlay(rank) ? 1 : 0.5)
        }
    }

    @ViewBuilder
    private func rankMenu(_ rank: HomeListeningRank) -> some View {
        Button("play", systemImage: "play.fill") { play(rank) }
            .disabled(!canPlay(rank))
    }

    @ViewBuilder
    private func rankArtwork(_ rank: HomeListeningRank, size: CGFloat, cornerRadius: CGFloat) -> some View {
        if let folderID = rank.folderID, let node = model.index?.node(withID: folderID) {
            HomeFolderArtwork(node: node, size: size)
        } else {
            ListeningRankArtwork(
                song: artworkSong(for: rank), size: size,
                isArtist: rankedCategory == .artists, cornerRadius: cornerRadius,
                candidateSongIDs: rank.songGroups.flatMap { $0 },
                isAlbum: rankedCategory == .albums,
                album: rankedCategory == .albums
                    ? library.visibleAlbum(titled: rank.title, artistName: rank.subtitle) : nil,
                artist: rankedCategory == .artists ? library.visibleArtist(named: rank.title) : nil
            )
        }
    }

    private func artworkSong(for rank: HomeListeningRank) -> Song? {
        // 封面回填只重绘当前榜单，不把替换令牌放进 Request 重算播放历史。
        ListeningRankArtwork.candidates(
            preferredSongID: rank.artworkSongID, songIDs: rank.songGroups.flatMap { $0 },
            library: library
        ).first
    }

    private func compactRatingPicker(
        for song: Song, symbolSize: CGFloat = 10, buttonSize: CGFloat = 18
    ) -> some View {
        LibraryReviewRatingPicker(
            rating: library.libraryReview(for: .song(song.id))?.rating,
            foregroundStyle: .yellow,
            symbolSize: symbolSize,
            buttonSize: buttonSize
        ) { rating in
            let review = library.libraryReview(for: .song(song.id))
            library.updateLibraryReview(
                for: .song(song.id),
                rating: rating == review?.rating ? nil : rating,
                comment: review?.comment ?? ""
            )
        }
    }

    private func rankTitle(_ rank: HomeListeningRank) -> String {
        if let id = rank.folderID, let node = model.index?.node(withID: id) {
            return HomeDiscoveryText.folderTitle(node)
        }
        return rank.title
    }

    private func play(_ rank: HomeListeningRank) {
        if let folderID = rank.folderID {
            HomeDiscoveryPlayback.playFolder(folderID, shuffle: false, model: model, library: library, player: player)
        } else {
            HomeDiscoveryPlayback.play(ids: playableSongIDs(rank), library: library, player: player)
        }
    }

    private func canPlay(_ rank: HomeListeningRank) -> Bool {
        rank.songIDs.contains { isPlayable($0) }
    }

    private func isPlayable(_ id: String) -> Bool {
        library.unobservedVisibleSong(id: id)?.isPlayable == true
    }

    /// 这一名里的歌，每首一份：同一首歌在几个源里各有一份时取能播的那份。
    private func playableSongIDs(_ rank: HomeListeningRank) -> [String] {
        rank.songGroups.compactMap { group in group.first { isPlayable($0) } }
    }

    private var cardSurface: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    private var currentRequest: Request {
        Request(
            model: model,
            library: library,
            period: period,
            category: category,
            mergedSources: eligibleServerSources,
            serverSnapshotRevision: serverStats?.snapshotsRevision ?? 0
        )
    }

    private func refresh() async {
        let request = currentRequest
        // Lazy-stack reappearance must not collapse a loaded card to its
        // spinner height and repeatedly move it across the visible boundary.
        guard preparedRequest != request else { return }
        isLoading = ranks.isEmpty
        let preview: (@MainActor (HomeListeningMergedRanking.Output) -> Void)?
        if ranks.isEmpty {
            preview = { local in
                guard !Task.isCancelled, currentRequest == request, !playerCoversContent else { return }
                preparedRequest = nil
                showBoard(local, request: request)
            }
        } else {
            preview = nil
        }
        guard let merged = await HomeListeningMergedRanking.compute(
            sources: eligibleServerSources, stats: serverStats, reader: PlaybackCatalogAccess.reader(for: library),
            limit: max(20, expandedRankLimit + 1),
            membership: MergedListeningServers.membershipRevision(of: library),
            folders: category == .folders ? model.index : nil,
            period: period, category: category, calendar: request.calendar,
            artistNameConfiguration: request.artistNameConfiguration, onLocal: preview
        ), !Task.isCancelled, currentRequest == request else {
            if !Task.isCancelled { isLoading = false }
            return
        }
        showBoard(merged, request: request)
        preparedRequest = request
        Self.lastBoard = Board(request: request, ranks: merged.ranks, notes: merged.notes)
    }

    private func showBoard(_ board: HomeListeningMergedRanking.Output, request: Request) {
        if board.ranks != ranks { ranks = board.ranks }
        if board.notes != mergedNotes { mergedNotes = board.notes }
        rankedCategory = request.category
        rankedPeriod = request.period
        isLoading = false
    }
}

/// 标题、时间范围、分类三样怎么排。宽屏上并成一行，把地方留给榜单；放不下时（手机竖着拿、半栏、大字号）
/// 分类另起一行。子视图依次是标题、时间范围、分类。
struct ListeningRankHeaderLayout: Layout {
    let prefersOneRow: Bool

    /// 和首页各区块左右的留白一致；分类那排自己带着这段留白，滑过去时能贴到屏幕边。
    private static let margin: CGFloat = 20
    private static let spacing: CGFloat = 8
    private static let rowSpacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = arrange(width: proposal.width, subviews: subviews)
        return CGSize(
            width: frames.reduce(proposal.width ?? 0) { max($0, $1.maxX) },
            height: frames.reduce(0) { max($0, $1.maxY) }
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews)) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(width proposed: CGFloat?, subviews: Subviews) -> [CGRect] {
        guard subviews.count == 3 else { return [] }
        let title = subviews[0].sizeThatFits(.unspecified)
        let categories = subviews[2].sizeThatFits(.unspecified)
        let natural = subviews[1].sizeThatFits(.unspecified)
        let width = proposed.flatMap { $0.isFinite ? $0 : nil }
            ?? 2 * Self.margin + title.width + Self.spacing + natural.width
        let period = subviews[1].sizeThatFits(ProposedViewSize(
            width: max(0, min(natural.width, width - 2 * Self.margin - title.width - Self.spacing)), height: nil
        ))
        let oneRow = prefersOneRow
            && 2 * Self.margin + title.width + categories.width + period.width <= width
        let height = max(title.height, period.height, oneRow ? categories.height : 0)
        func centered(_ size: CGSize, x: CGFloat) -> CGRect {
            CGRect(x: x, y: (height - size.height) / 2, width: size.width, height: size.height)
        }
        return [
            centered(title, x: Self.margin),
            centered(period, x: width - Self.margin - period.width),
            oneRow
                ? centered(categories, x: Self.margin + title.width)
                : CGRect(x: 0, y: height + Self.rowSpacing, width: width, height: categories.height),
        ]
    }
}

private struct HomeRankedSongsView: View {
    let title: String
    let songIDs: [String] // crash-pattern: allow song-id-collection-property bounded song IDs belonging to a single ranked item
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        List {
            ForEach(Array(songIDs.enumerated()), id: \.element) { index, id in
                if let song = library.unobservedVisibleSong(id: id) {
                    SongRowView(song: song, isPlaying: player.currentSong?.id == id,
                                trackNumber: index + 1, largestTrackNumber: songIDs.count)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            HomeDiscoveryPlayback.play(ids: songIDs, startingAt: id, library: library, player: player)
                        }
                }
            }
        }
        .navigationTitle(title)
        #if os(iOS)
        .minimalNavigationDetail()
        #else
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: 90)
        }
        #endif
    }
}

/// 领奖台与名次卡的排布:想并排、而且这一栏确实放得下才并排,否则上下叠。
///
/// 只看 size class 不够 —— iPad mini 竖屏开着侧栏时详情栏只有四百多点,仍是 regular。
/// 领奖台三张封面加评分最窄三百来点,名次卡最窄两百出头,硬并排时整块比这一栏还宽,
/// 把首页整个撑宽,左右两边的内容一起被裁掉。宽度要在布局阶段按父视图给的建议宽度判,
/// 不能测完再写回状态:溢出时量到的正是被撑大的宽度。
struct ListeningRankBoardLayout: Layout {
    let prefersSideBySide: Bool
    /// 名次卡按领奖台的高度分列横着翻（`ListeningRankRows`）时，一列最窄多宽；nil 是照常往下排。
    /// 分列的卡片多窄都排得下，并不并排就按放不放得下一列算。
    var minimumColumnWidth: CGFloat?

    private static let rowSpacing: CGFloat = 20
    private static let columnSpacing: CGFloat = 14
    /// 并排时名次卡除了自身最窄宽度,还要给歌名留出的余量 —— 刚好塞下时歌名全成省略号。
    private static let titleAllowance: CGFloat = 64

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = arrange(width: proposal.width, subviews: subviews)
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        return union.isNull ? .zero : CGSize(width: union.maxX, height: union.maxY)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, arrange(width: bounds.width, subviews: subviews)) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    /// 并排时的分法与原来的 `HStack(alignment: .top, spacing: 20)` 相同:领奖台先拿
    /// 一半(被它自己的 360 上限和最窄宽度夹住),名次卡拿剩下的。上下叠时与
    /// `VStack(spacing: 14)` 相同:各自按整栏宽度量,水平居中。
    private func arrange(width: CGFloat?, subviews: Subviews) -> [CGRect] {
        guard let podium = subviews.first else { return [] }
        guard subviews.count > 1 else {
            let size = podium.sizeThatFits(ProposedViewSize(width: width, height: nil))
            return [CGRect(origin: .zero, size: size)]
        }
        let card = subviews[1]

        if usesRow(width: width, podium: podium, card: card) {
            guard let width else {
                let podiumSize = podium.sizeThatFits(.unspecified)
                let cardSize = card.sizeThatFits(.unspecified)
                return [
                    CGRect(origin: .zero, size: podiumSize),
                    CGRect(x: podiumSize.width + Self.rowSpacing, y: 0,
                           width: cardSize.width, height: cardSize.height),
                ]
            }
            let podiumSize = podium.sizeThatFits(
                ProposedViewSize(width: max(0, (width - Self.rowSpacing) / 2), height: nil)
            )
            let cardWidth = max(0, width - Self.rowSpacing - podiumSize.width)
            let cardSize = card.sizeThatFits(
                ProposedViewSize(width: cardWidth, height: minimumColumnWidth == nil ? nil : podiumSize.height)
            )
            return [
                // 一边高一点时，另一边往下站，两边落在同一条底线上。
                CGRect(x: 0, y: minimumColumnWidth == nil ? 0 : max(0, cardSize.height - podiumSize.height),
                       width: podiumSize.width, height: podiumSize.height),
                CGRect(x: podiumSize.width + Self.rowSpacing,
                       y: minimumColumnWidth == nil ? 0 : max(0, podiumSize.height - cardSize.height),
                       width: cardSize.width, height: cardSize.height),
            ]
        }

        let proposal = ProposedViewSize(width: width, height: nil)
        let podiumSize = podium.sizeThatFits(proposal)
        let cardSize = card.sizeThatFits(proposal)
        let columnWidth = max(podiumSize.width, cardSize.width)
        return [
            CGRect(x: (columnWidth - podiumSize.width) / 2, y: 0,
                   width: podiumSize.width, height: podiumSize.height),
            CGRect(x: (columnWidth - cardSize.width) / 2, y: podiumSize.height + Self.columnSpacing,
                   width: cardSize.width, height: cardSize.height),
        ]
    }

    private func usesRow(width: CGFloat?, podium: LayoutSubview, card: LayoutSubview) -> Bool {
        guard prefersSideBySide else { return false }
        // 求理想尺寸(没有建议宽度)时按并排报。
        guard let width, width.isFinite else { return true }
        let narrowest = ProposedViewSize(width: 0, height: nil)
        let required = podium.sizeThatFits(narrowest).width
            + Self.rowSpacing
            + (minimumColumnWidth ?? card.sizeThatFits(narrowest).width + Self.titleAllowance)
        return required <= width
    }
}
