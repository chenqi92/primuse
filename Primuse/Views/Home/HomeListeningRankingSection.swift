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
    @AppStorage(LibraryReviewPreferences.enabledKey) private var reviewsEnabled = false
    @AppStorage(HomeListeningRankingSourceStorage.sourceIDKey) var selectedSourceID = ""
    @State private var period: HomeListeningPeriod = .week
    @State private var category: HomeListeningCategory = .songs
    @State private var ranks: [HomeListeningRank] = []
    @State private var mergedNotes = MergedListeningNotes()
    /// `ranks` 算的是哪一张榜。切换分类后新榜要等后台算完才到，这段时间屏幕上
    /// 还是旧榜 —— 封面形状、点了播什么都得跟着旧榜走，不能跟着刚选中的分类走。
    @State private var rankedCategory: HomeListeningCategory = .songs
    @State private var rankedPeriod: HomeListeningPeriod = .week
    @State private var rankedShowsDuration = true
    @State private var rankedBasis: ServerListeningStatsRankingBasis = .cumulative
    @State private var rankedSourceID = ""
    @State private var isLoading = true
    @State private var showsExpandedRanking = false
    @State private var manualServerRefreshTask: Task<Void, Never>?
    @AppStorage(HomeSectionLayoutConfiguration.storageKey) private var layoutRawValue = ""

    private var layout: HomeSectionLayoutConfiguration {
        HomeSectionLayoutConfiguration.decode(layoutRawValue)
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
        let showsDuration: Bool
        let basis: ServerListeningStatsRankingBasis
        let sourceID: String
    }
    @MainActor private static var lastBoard: Board?

    init() {
        let savedSourceID = UserDefaults.standard.string(forKey: HomeListeningRankingSourceStorage.sourceIDKey) ?? ""
        guard let board = Self.lastBoard, board.sourceID == savedSourceID else { return }
        _period = State(initialValue: board.request.period)
        _category = State(initialValue: board.request.category)
        _ranks = State(initialValue: board.ranks)
        _rankedCategory = State(initialValue: board.request.category)
        _rankedPeriod = State(initialValue: board.request.period)
        _rankedShowsDuration = State(initialValue: board.showsDuration)
        _rankedBasis = State(initialValue: board.basis)
        _rankedSourceID = State(initialValue: board.sourceID)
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
        let folders: Int
        let period: HomeListeningPeriod
        let category: HomeListeningCategory
        let calendar: Calendar
        let artistNameConfiguration: ArtistNameConfiguration
        let serverSourceID: String?
        let serverConfigurationFingerprint: String?
        let serverSnapshotRevision: Int

        @MainActor
        init(
            model: HomeDiscoveryModel,
            library: MusicLibrary,
            period: HomeListeningPeriod,
            category: HomeListeningCategory,
            calendar: Calendar = ListeningCalendar.current,
            serverSource: MusicSource? = nil,
            mergedSources: [MusicSource] = [],
            serverSnapshotRevision: Int = 0
        ) {
            history = serverSource == nil ? model.historyRevision : 0
            collection = library.catalogHost.map { Int(truncatingIfNeeded: $0.revisions.membership) } ?? library.visibleSongCollectionRevision
            classification = library.spokenWordClassificationRevision
            historySnapshot = PlayHistoryStore.shared.snapshotRevision
            folders = category == .folders ? model.revision : 0
            self.period = period
            self.category = category
            self.calendar = calendar
            artistNameConfiguration = library.artistNameConfiguration
            serverSourceID = serverSource?.id
            serverConfigurationFingerprint = serverSource.map(ServerListeningStatsFingerprint.configuration(for:))
                ?? (mergedSources.isEmpty ? nil : mergedSources.map { $0.id + ":" + ServerListeningStatsFingerprint.configuration(for: $0) }.joined(separator: ","))
            self.serverSnapshotRevision = serverSource == nil && mergedSources.isEmpty ? 0 : serverSnapshotRevision
        }
    }

    var eligibleServerSources: [MusicSource] {
        HomeListeningRankingSourceStorage.eligibleServerSources(in: sourcesStore?.sources ?? [])
    }

    var selectedServerSource: MusicSource? {
        HomeListeningRankingSourceStorage.resolvedSource(
            storedID: selectedSourceID,
            sources: sourcesStore?.sources ?? []
        )
    }

    private var activeServerState: ServerListeningStatsService.SourceSnapshotState? {
        guard let source = selectedServerSource else { return nil }
        return serverStats?.state(for: source)
    }

    private var supportsTimeRanges: Bool {
        guard let source = selectedServerSource else { return true }
        if let snapshot = activeServerState?.snapshot {
            return snapshot.payload.temporalDetail == .events
        }
        return source.type.serverListeningStatsCapability == .eventHistoryWithAggregateFallback
    }

    private var effectivePeriod: HomeListeningPeriod {
        supportsTimeRanges ? period : .all
    }

    /// 想要「领奖台在左、名次榜在右」：iPad，以及所有横屏的手机。真正并不并排还要看
    /// 这一栏实际有多宽，见 `ListeningRankBoardLayout`。
    private var usesSideBySideBoard: Bool {
        sizeClass == .regular || heightClass.isCompact
    }

    private var usesPadMetrics: Bool {
        sizeClass == .regular && !heightClass.isCompact
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                heading
                Spacer(minLength: 8)
                if !eligibleServerSources.isEmpty {
                    sourceMenu
                }
                periodMenu
            }
            .padding(.horizontal, 20)

            categoryPicker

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
                .id(BoardIdentity(period: rankedPeriod, category: rankedCategory, sourceID: rankedSourceID))
            } else {
                emptyStateCard
            }

            Text(scopeDescription)
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.horizontal, 20)
        }
        .task(id: playerCoversContent ? nil : currentRequest) {
            guard !playerCoversContent else { return }
            // 刚收起播放页、正在滑时先等停稳（最多几秒），不和转场抢。
            await UserScrollActivityMonitor.shared.waitUntilSettled(maximumHold: 5)
            guard !Task.isCancelled, !playerCoversContent else { return }
            await refresh()
        }
        .onChange(of: period) { _, _ in showsExpandedRanking = false }
        .onChange(of: category) { _, _ in showsExpandedRanking = false }
        .onChange(of: selectedSourceID) { _, _ in showsExpandedRanking = false }
        .onDisappear {
            manualServerRefreshTask?.cancel()
        }
    }

    private struct BoardIdentity: Hashable {
        let period: HomeListeningPeriod
        let category: HomeListeningCategory
        let sourceID: String
    }

    private var showsLoadingPlaceholder: Bool {
        if let state = activeServerState, state.snapshot == nil, state.isRefreshing {
            return true
        }
        return isLoading
    }

    @ViewBuilder
    private var emptyStateCard: some View {
        let serverError = selectedServerSource != nil && activeServerState?.snapshot == nil
            ? activeServerState?.errorMessage
            : nil
        let hasCumulativeFallback = selectedServerSource != nil
            && effectivePeriod != .all
            && (activeServerState?.snapshot?.payload.allTimePlayCount ?? 0) > 0

        VStack(spacing: 8) {
            Image(systemName: serverError == nil ? "trophy" : "exclamationmark.triangle")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(
                serverError == nil
                    ? HomeDiscoveryText.string("empty_ranking")
                    : String(localized: "stats_server_unavailable_title")
            )
            .font(.headline)
            Text(
                serverError
                    ?? (hasCumulativeFallback
                        ? HomeDiscoveryText.string("ranking_server_empty_period_hint")
                        : HomeDiscoveryText.string("ranking_hint"))
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

            if serverError != nil, let source = selectedServerSource {
                Button {
                    triggerManualServerRefresh(for: source)
                } label: {
                    Label("stats_server_refresh", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            } else if hasCumulativeFallback {
                Button {
                    period = .all
                } label: {
                    Text("stats_range_all")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 150)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 20)
        .pmAppearFade(.contentAppear)
    }

    private var scopeDescription: String {
        guard let source = selectedServerSource else {
            let base = HomeDiscoveryText.string(category == .folders ? "folder_ranking_scope" : "ranking_scope")
            let suffix = sourceChoice.isMerged ? mergedNotes.scopeSuffix() : ""
            return suffix.isEmpty ? base : base + " · " + suffix
        }
        let isFolder = category == .folders
        let usesCumulative = !supportsTimeRanges || effectivePeriod == .all && (
            activeServerState?.snapshot?.payload.temporalDetail == .aggregate
            || activeServerState?.snapshot?.payload.cumulativeTracks != nil
            || rankedBasis == .cumulative
        )
        let formatKey: String
        switch (isFolder, usesCumulative) {
        case (false, true): formatKey = "ranking_server_cumulative_scope"
        case (false, false): formatKey = "ranking_server_events_scope"
        case (true, true): formatKey = "ranking_server_folder_cumulative_scope"
        case (true, false): formatKey = "ranking_server_folder_events_scope"
        }
        var text = String(format: HomeDiscoveryText.string(formatKey), source.name)
        if let state = activeServerState, state.snapshot != nil, !state.staleReasons.isEmpty {
            let stale = serverStaleSummary(state.staleReasons)
            if !stale.isEmpty {
                text += " · " + stale
            }
        }
        return text
    }

    private func serverStaleSummary(_ reasons: Set<ServerListeningStatsStaleReason>) -> String {
        let order: [ServerListeningStatsStaleReason] = [
            .expired, .clockChanged, .recoveredBackup, .refreshFailed,
        ]
        return order.filter(reasons.contains).map { reason in
            switch reason {
            case .expired: String(localized: "stats_server_stale_expired")
            case .clockChanged: String(localized: "stats_server_stale_clock")
            case .recoveredBackup: String(localized: "stats_server_stale_backup")
            case .refreshFailed: String(localized: "stats_server_stale_refresh")
            }
        }.joined(separator: " · ")
    }

    // MARK: - 顶栏

    private var heading: some View {
        Text(HomeDiscoveryText.string("ranking"))
            .font(.title3.bold()).fixedSize(horizontal: true, vertical: false)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("home.listeningRanking")
    }

    private var currentSourceLabel: String { sourceLabel }

    private var sourceMenu: some View {
        Menu {
            Picker(
                String(localized: "stats_data_source"),
                selection: Binding(
                    get: { sourceChoice.storageValue },
                    set: { selectedSourceID = $0 }
                )
            ) {
                Text("stats_source_all").tag("")
                Text(HomeDiscoveryText.string("ranking_source_primuse")).tag(ListeningStatsSourceChoice.deviceStorageValue)
                ForEach(eligibleServerSources) { source in
                    Text(source.name).tag(source.id)
                }
            }

            if let source = selectedServerSource {
                Divider()
                Button {
                    triggerManualServerRefresh(for: source)
                } label: {
                    Label("stats_server_refresh", systemImage: "arrow.clockwise")
                }
                .disabled(activeServerState?.isRefreshing == true)
            }
        } label: {
            HStack(spacing: 5) {
                if activeServerState?.isRefreshing == true, activeServerState?.snapshot != nil {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: sourceIcon)
                        .font(.caption2.weight(.semibold))
                }
                Text(currentSourceLabel)
                    .lineLimit(1)
                    .frame(maxWidth: 112)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 11)
            .frame(minHeight: 32)
            .background(cardSurface, in: Capsule())
            .contentShape(Capsule())
        }
        .accessibilityLabel(Text("stats_data_source"))
        .accessibilityValue(Text(currentSourceLabel))
        .accessibilityIdentifier("home.rankingSource")
    }

    private func triggerManualServerRefresh(for source: MusicSource) {
        guard let serverStats else { return }
        manualServerRefreshTask?.cancel()
        manualServerRefreshTask = Task { @MainActor in
            await serverStats.refreshSourceSnapshot(source)
        }
    }

    /// 时间范围收进标题右侧的一个小菜单。首页别的区块都没有分段控件，
    /// 这里横着摆一条会让这一块读起来像设置页。
    @ViewBuilder
    private var periodMenu: some View {
        if supportsTimeRanges {
            Menu {
                Picker("stats_range", selection: $period) {
                    ForEach(HomeListeningPeriod.allCases, id: \.self) { period in
                        Text(LocalizedStringKey("stats_range_" + period.rawValue)).tag(period)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(LocalizedStringKey("stats_range_" + effectivePeriod.rawValue))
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
            .accessibilityValue(Text(LocalizedStringKey("stats_range_" + effectivePeriod.rawValue)))
            .accessibilityIdentifier("home.rankingPeriod")
        } else {
            Text("stats_range_all")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(cardSurface, in: Capsule())
                .accessibilityLabel(Text("stats_range"))
                .accessibilityValue(Text("stats_range_all"))
                .accessibilityIdentifier("home.rankingPeriod")
        }
    }

    private var categoryPicker: some View {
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

    private var visibleRanks: ArraySlice<HomeListeningRank> {
        ranks.prefix(
            HomeListeningRankBoardPolicy.visibleCount(
                total: ranks.count, expandedLimit: expandedRankLimit, isExpanded: showsExpandedRanking
            )
        )
    }

    private var offersExpansion: Bool {
        HomeListeningRankBoardPolicy.offersExpansion(total: ranks.count, expandedLimit: expandedRankLimit)
    }

    private var board: some View {
        let podiumCount = min(visibleRanks.count, HomeListeningRankBoardPolicy.podiumSize)
        let rows = Array(visibleRanks.enumerated().dropFirst(HomeListeningRankBoardPolicy.podiumSize))
        let showsCard = !rows.isEmpty || offersExpansion
        // 横竖屏之间只换排布、不换子树：名次行和领奖台上都挂着长按菜单，
        // 旋转时把菜单的宿主换掉是记录在案的崩溃形态。
        return ListeningRankBoardLayout(prefersSideBySide: usesSideBySideBoard) {
            ListeningRankPodium(count: podiumCount) { place in
                podiumColumn(ranks[place], place: place)
            }
            .frame(maxWidth: usesSideBySideBoard && showsCard ? 360 : .infinity)

            if showsCard {
                rankCard(rows)
            }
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

    private func rankCard(_ rows: [(offset: Int, element: HomeListeningRank)]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows, id: \.element.id) { position, rank in
                if position != rows.first?.offset {
                    Divider().padding(.leading, 53)
                }
                rankRow(rank, position: position)
            }

            if offersExpansion {
                if !rows.isEmpty { Divider() }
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
                    showsDuration: rankedShowsDuration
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
                ForEach(Array(ranks.prefix(count).enumerated()), id: \.element.id) { position, rank in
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
                }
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
        } else {
            NavigationLink {
                HomeRankedSongsView(title: rank.title, songIDs: playableSongIDs(rank))
            } label: { label() }
            .disabled(!canPlay(rank))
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
        rank.distinctSongIDs { isPlayable($0) }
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
            period: effectivePeriod,
            category: category,
            serverSource: selectedServerSource,
            mergedSources: sourceChoice.isMerged ? eligibleServerSources : [],
            serverSnapshotRevision: serverStats?.snapshotsRevision ?? 0
        )
    }

    private func refresh() async {
        let request = currentRequest
        // Lazy-stack reappearance must not collapse a loaded card to its
        // spinner height and repeatedly move it across the visible boundary.
        guard preparedRequest != request,
              let reader = PlaybackCatalogAccess.reader(for: library) else { return }

        let folders = category == .folders ? model.index : nil
        let period = effectivePeriod
        let category = category

        if sourceChoice.isMerged {
            isLoading = ranks.isEmpty || rankedSourceID != selectedSourceID
            guard let merged = await HomeListeningMergedRanking.compute(
                sources: eligibleServerSources, stats: serverStats, reader: reader,
                membership: MergedListeningServers.membershipRevision(of: library), folders: folders,
                period: period, category: category, calendar: request.calendar,
                artistNameConfiguration: request.artistNameConfiguration
            ), currentRequest == request else { return }
            if merged.ranks != ranks { ranks = merged.ranks }
            if merged.notes != mergedNotes { mergedNotes = merged.notes }
            finishLocalLikeBoard(merged.ranks, request: request)
            return
        }

        if let source = selectedServerSource {
            if let serverStats, serverStats.musicPayload(for: source) == nil {
                if ranks.isEmpty || rankedSourceID != source.id {
                    isLoading = true
                }
                _ = await serverStats.loadCachedIfNeeded(for: source)
                guard !Task.isCancelled else { return }
            }

            guard let payload = serverStats?.musicPayload(for: source) else {
                if !ranks.isEmpty { ranks = [] }
                rankedCategory = category
                rankedPeriod = period
                rankedShowsDuration = false
                rankedSourceID = source.id
                if let serverStats, serverStats.shouldRefreshInBackground(for: source) {
                    isLoading = true
                    await serverStats.refreshSourceSnapshot(source)
                    return
                }
                let refreshing = serverStats?.state(for: source).isRefreshing ?? false
                isLoading = refreshing
                if !refreshing {
                    preparedRequest = currentRequest
                }
                return
            }

            isLoading = ranks.isEmpty || rankedSourceID != source.id
            let sourceID = source.id
            let settledRequest = currentRequest
            guard let matchedSongs = await ServerListeningSongLookup.matchedSongs(
                reader: reader, payload: payload, sourceID: sourceID
            ) else { return }
            let task = Task.detached(priority: .utility) {
                HomeListeningRanking.serverRanks(
                    payload: payload,
                    sourceID: sourceID,
                    librarySongs: matchedSongs,
                    folders: folders,
                    period: period,
                    category: category,
                    calendar: settledRequest.calendar,
                    artistNameConfiguration: settledRequest.artistNameConfiguration
                )
            }
            let serverResult = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, currentRequest == settledRequest else { return }
            if serverResult.ranks != ranks { ranks = serverResult.ranks }
            rankedCategory = category
            rankedPeriod = serverResult.appliedPeriod
            rankedShowsDuration = serverResult.showsDuration
            rankedBasis = serverResult.basis
            rankedSourceID = sourceID
            isLoading = false
            preparedRequest = settledRequest
            Self.lastBoard = Board(
                request: settledRequest,
                ranks: serverResult.ranks,
                showsDuration: serverResult.showsDuration,
                basis: serverResult.basis,
                sourceID: sourceID
            )
            if let serverStats, serverStats.shouldRefreshInBackground(for: source) {
                await serverStats.refreshSourceSnapshot(source)
            }
            return
        }

        isLoading = ranks.isEmpty || rankedSourceID != selectedSourceID
        // Music only: audiobook chapters are not songs to rank.
        let events = PlayHistoryStore.shared.musicEntries.map(\.listeningEvent)
        let referencedIDs = Array(Set(events.map(\.songID)))
        guard let matched = try? await reader.songsChunked(ids: referencedIDs, scope: .visible) else { return }
        let songsByID = Dictionary(matched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let task = Task.detached(priority: .utility) {
            HomeListeningRanking.ranks(events: events, songs: songsByID, folders: folders,
                                       period: period, category: category, calendar: request.calendar,
                                       artistNameConfiguration: request.artistNameConfiguration)
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, currentRequest == request else { return }
        // 结果没变就不写：写一次整张榜连同领奖台都要重新描述。
        if result != ranks { ranks = result }
        finishLocalLikeBoard(result, request: request)
    }

    /// 本机和「全部」的榜：都按播放记录的时间算，时长可以显示。
    private func finishLocalLikeBoard(_ result: [HomeListeningRank], request: Request) {
        rankedCategory = category
        rankedPeriod = effectivePeriod
        rankedShowsDuration = true
        rankedBasis = .events
        rankedSourceID = selectedSourceID
        isLoading = false
        preparedRequest = request
        Self.lastBoard = Board(
            request: request,
            ranks: result,
            showsDuration: true,
            basis: .events,
            sourceID: selectedSourceID
        )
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
private struct ListeningRankBoardLayout: Layout {
    let prefersSideBySide: Bool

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
            let cardSize = card.sizeThatFits(ProposedViewSize(width: cardWidth, height: nil))
            return [
                CGRect(origin: .zero, size: podiumSize),
                CGRect(x: podiumSize.width + Self.rowSpacing, y: 0,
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
            + card.sizeThatFits(narrowest).width
            + Self.titleAllowance
        return required <= width
    }
}
