import SwiftUI
import PrimuseKit

/// 智能歌单详情页。规则型会实时匹配资料库；AI 型按生成时保存的跨设备歌曲身份
/// 解析，并可从详情页继续输入描述追加歌曲。
struct SmartPlaylistDetailView: View {
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    /// 歌曲行写不写专辑、时长,跟普通歌单页「⋯ › 显示」同一份设置(#425)。
    @AppStorage(PlaylistDetailDisplayPreferences.showsAlbumKey) private var showsRowAlbum = true
    @AppStorage(PlaylistDetailDisplayPreferences.showsDurationKey) private var showsRowDuration = true
    /// 用 ID 查找而不是直接持值, 让规则编辑后 detail 能跟着 library 状态刷新。
    let smartPlaylistID: String
    private let onMacInlineBack: (() -> Void)?

    init(smartPlaylistID: String, onMacInlineBack: (() -> Void)? = nil) {
        self.smartPlaylistID = smartPlaylistID
        self.onMacInlineBack = onMacInlineBack
    }

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MetadataBackfillService.self) private var backfill
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(ScraperSettingsStore.self) private var scraperSettings
    #if os(iOS)
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(CollectionCoverWall.preferenceKey) private var usesCoverWallHeader = CollectionCoverWall.defaultEnabled
    #elseif os(macOS)
    @Environment(\.locale) private var locale
    #endif
    /// 系统工具栏竖排到侧边时(iPhone Duo)非 nil:工具栏按钮带上标题,收进系统溢出菜单时看得懂。
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge

    @State private var showEditor = false
    @State private var pendingRemoval: PlaylistRemovalRequest?
    @State private var songLocation = SongListLocation()
    @State private var matchedCache = SmartPlaylistMatchedCache()
    /// 点「重试」加一,让 `.task` 按同一组输入重新取。
    @State private var matchAttempt = 0
    /// 目录上的匹配结果填进 `matchedCache` 之后加一,让页面重画。
    @State private var catalogMatchRevision: UInt64 = 0
    @State private var showNoScraperSourceAlert = false
    /// 「在歌单里找歌」的输入。只筛眼前的行：播放照旧按整张歌单。
    @State private var findText = ""
    #if os(iOS)
    @State private var isFindPresented = false
    /// 「⋯」菜单里点了定位、那首歌却被找歌的输入筛掉了：菜单项上挂不住 alert，「清除筛选并定位」挂在页面上。
    @State private var filteredLocationTarget: String?
    #elseif os(macOS)
    /// 歌曲右键菜单里的刮削数据、编辑标签、编辑歌词、重新读取文件标签，交给 `macSongActionHost`。
    @State private var macSongAction: SongRowActionRequest?
    /// 歌曲表手工分窗：页面滚到的首行（按 `SongListScrollWindow.rowStride` 取整）和表格行在滚动内容里的起点。
    @State private var macTableFirstVisibleRow = 0
    /// Mac 表格的多选(⌘ 点、⇧ 点、⌘A),批量操作同普通歌单。
    @State private var selection = SongSelectionModel()
    @State private var macTableRowsTop: CGFloat = 0

    private nonisolated static let macScrollContentSpace = "smartPlaylistMacScrollContent"
    private static let macSongRowHeight: CGFloat = 44
    private static let macRowSpacing: CGFloat = 1
    private static var macRowStride: CGFloat { macSongRowHeight + macRowSpacing }
    #endif

    /// 手机横屏 (纵向紧凑) 才把头部换成矮横带。Mac 没有纵向尺寸等级, 恒为 false。
    private var usesCompactHeaderLayout: Bool {
        #if os(iOS)
        heightClass.isCompact
        #else
        false
        #endif
    }

    private var smart: SmartPlaylist? {
        library.smartPlaylists.first(where: { $0.id == smartPlaylistID })
    }

    private var matchToken: SmartPlaylistEngine.MatchToken? {
        smart.map { SmartPlaylistEngine.matchToken(for: $0, in: library, history: PlayHistoryStore.shared) }
    }

    /// 在内存里匹配(AI 歌单、目录读不了)时这一页要整库数组。
    private var needsTheSongModel: Bool { if case .catalog? = matchToken { false } else { matchToken != nil } }

    /// 按同一组输入记一份结果(随机排序不因重画重洗)。目录可读时由 `.task(id: matchToken)` 在目录上匹配好填进来;
    /// AI 歌单与目录读不了时在内存里匹配,模型不在内存里时给上一份、页面替自己占用(6c U6a)。
    private var matched: [Song] {
        _ = catalogMatchRevision
        guard let smart, let token = matchToken else { return [] }
        switch token {
        case .uncached:
            let songs = SmartPlaylistEngine.match(smart, in: library, history: PlayHistoryStore.shared)
            matchedCache.store(songs, for: token)
            return songs
        case .memory:
            return matchedCache.songs(for: token) {
                SmartPlaylistEngine.match(smart, in: library, history: PlayHistoryStore.shared)
            }
        case .catalog:
            return matchedCache.songs
        }
    }

    /// 目录上的那份一次都还没取到:列表转圈, 不说「没有匹配的歌」。
    private var isLoadingCatalogMatch: Bool {
        _ = catalogMatchRevision
        guard case .catalog? = matchToken else { return false }
        return !matchedCache.hasLoaded && !matchedCache.showsFailure
    }

    /// 取任务的身份:输入变了或点了重试都重取。
    private var matchTaskID: SmartPlaylistMatchTaskID { SmartPlaylistMatchTaskID(token: matchToken, attempt: matchAttempt) }

    /// 读失败而且还没有任何一份好结果时,页面给重试,不说「没有匹配的歌」。有上一份好结果时继续显示它。
    private func retryMatch() {
        matchedCache.clearFailure()
        matchAttempt += 1
    }

    private func loadCatalogMatch() async {
        guard let smart, let token = matchToken, case .catalog = token, !matchedCache.holds(token) else { return }
        let songs = await SmartPlaylistEngine.matchedSongsRetrying(smart, in: library, history: PlayHistoryStore.shared)
        guard !Task.isCancelled else { return }
        if let songs { matchedCache.store(songs, for: token) } else { matchedCache.storeFailure() }
        catalogMatchRevision &+= 1
    }

    /// 这张智能歌单发起的批量离线下载在 `SourceManager` 里的登记键。下着的时候下载键停下这一轮(#336)。
    private var offlineBatchOwnerID: String { "smart:" + smartPlaylistID }

    private var isOfflineBatchRunning: Bool {
        sourceManager.activeOfflineBatchOwnerIDs.contains(offlineBatchOwnerID)
    }

    private func toggleOfflineBatch(_ matched: [Song]) {
        if isOfflineBatchRunning {
            sourceManager.cancelOfflineBatch(ownerID: offlineBatchOwnerID)
        } else {
            sourceManager.downloadForOffline(
                songs: sourcesStore.downloadableSongs(in: matched),
                ownerID: offlineBatchOwnerID
            )
        }
    }

    private var findQuery: LibraryFindPolicy.Query? {
        LibraryFindPolicy.query(findText)
    }

    /// 输入框弹着(哪怕还没输字)也算在找: 头部让开, 结果紧挨着输入框。
    private var isFinding: Bool {
        #if os(iOS)
        isFindPresented || findQuery != nil
        #else
        findQuery != nil
        #endif
    }

    private struct ShownRow: Identifiable {
        let offset: Int
        let song: Song
        var id: String { song.id }
    }

    /// 找歌时只留命中的行, 顺序不变。
    private func shownRows(_ matched: [Song]) -> [ShownRow] {
        let rows = matched.enumerated().map { ShownRow(offset: $0.offset, song: $0.element) }
        guard let query = findQuery else { return rows }
        return rows.filter { LibraryFindPolicy.matches(query, song: $0.song) }
    }

    var body: some View {
        // matched 每次访问都可能整库匹配一遍,一次 body 里只取一次快照往下传。
        let matched = self.matched
        #if os(macOS)
        let rows = shownRows(matched)
        return AnyView(macBody(matched, rows: rows)
            .songBatchActions(selection: selection, orderedIDs: { rows.map(\.id) }, resolve: { library.song(id: $0) })
            .task(id: matchTaskID) { await loadCatalogMatch() }
            .onDisappear { songLocation.cancel() }
            .playlistRemovalAlert($pendingRemoval) { _ in
                NotificationCenter.default.post(name: .primuseSelectPlaylists, object: nil)
            }
            .macSongActionHost(macSongAction)
            .scraperSourceRequiredAlert(isPresented: $showNoScraperSourceAlert)
            .playlistHiddenProtection(reference: PlaylistGrouping.reference(id: smartPlaylistID, smart: true), onMacInlineBack: onMacInlineBack))
        #else
        return AnyView(legacyBody(matched)
                .task(id: matchTaskID) { await loadCatalogMatch() }
                .songLocationReader(songLocation, revision: shownRows(matched).map(\.id))
                .onDisappear { songLocation.cancel() }
                // 平时不占地方, 点右上角的放大镜才在导航栏下面钉出输入框。
                .libraryDetailFind(isPresented: $isFindPresented, text: $findText, prompt: "playlist_find_prompt")
                .minimalNavigationDetail()
                .librarySearchContext {
                    LibrarySearchScope(
                        title: smart?.name ?? String(localized: "tab_playlists"),
                        songIDs: Set(self.matched.map(\.id)),
                        kind: .smartPlaylist
                    )
                }
                .scraperSourceRequiredAlert(isPresented: $showNoScraperSourceAlert)
                .playlistHiddenProtection(reference: PlaylistGrouping.reference(id: smartPlaylistID, smart: true), onMacInlineBack: onMacInlineBack))
        #endif
    }

    private func locateCurrentButton(_ songs: [Song]) -> LocateCurrentSongButton {
        LocateCurrentSongButton(
            player: player, library: library, titled: verticalBarEdge != nil,
            contains: { id in songs.contains { $0.id == id } },
            isVisible: { id in shownRows(songs).contains { $0.id == id } }
        ) { songID, clearsFilters in
            if clearsFilters {
                findText = ""
                #if os(iOS)
                isFindPresented = false
                #endif
            }
            songLocation.locate(songID)
        }
    }

    private func legacyBody(_ matched: [Song]) -> some View {
        Group {
            if let smart {
                // iPhone Duo 内屏横握时头部在左栏、曲目在右栏；其它设备原样单栏。
                LibraryDetailWideColumns {
                    // 头部顶到屏幕上沿, 返回键和工具栏按钮浮在头部上。
                    LibraryDetailTopBleedScroll(bleedsUnderTopBar: !isFinding) { topInset in
                        VStack(spacing: 20) {
                            // 找歌时头部让开: 键盘弹起后剩下的那点高度全留给结果。
                            if !isFinding {
                                legacyHeader(smart, matched: matched, topInset: topInset)
                                    .libraryDetailMatchedHeader()

                                smartReviewSection(smart)
                                    .pmLayoutSwitchFade()
                            }

                            smartListSections(smart, matched: matched)
                                .pmLayoutSwitchFade()
                        }
                    }
                } header: {
                    VStack(spacing: 20) {
                        legacyHeader(smart, matched: matched)
                            .libraryDetailMatchedHeader()

                        smartReviewSection(smart)
                    }
                } content: {
                    VStack(spacing: 20) {
                        smartListSections(smart, matched: matched)
                    }
                }
                .navigationBarTitleDisplayMode(.inline)
                #if os(iOS)
                .toolbar {
                    let locate = locateCurrentButton(matched)
                    let locateTarget = locate.targetID(player: player, library: library)
                    PMCollapsibleToolbar(actionCount: locateTarget == nil ? 3 : 4, showsPinned: locateTarget != nil, pinned: {
                        if let locateTarget { locate.toolbarButton(target: locateTarget, filteredTarget: $filteredLocationTarget) }
                    }) {
                        Button {
                            pmWithAnimation(.control) { isFindPresented = true }
                        } label: {
                            PMToolbarItemLabel("playlist_find_prompt", systemImage: "magnifyingglass", titled: verticalBarEdge != nil)
                        }
                        .disabled(matched.isEmpty)
                        .accessibilityIdentifier("smartPlaylist.find")
                        // 钉为「开始听」里的一个意图。
                        let pinned = ListeningIntentService.shared.isSmartPlaylistPinned(smart.id)
                        Button {
                            ListeningIntentService.shared.setSmartPlaylistPinned(!pinned, playlistID: smart.id)
                        } label: {
                            PMToolbarItemLabel(
                                pinned ? "listening_intent_unpin_smart_playlist" : "listening_intent_pin_smart_playlist",
                                systemImage: pinned ? "pin.fill" : "pin",
                                titled: verticalBarEdge != nil
                            )
                        }
                        .accessibilityIdentifier("smartPlaylist.pinIntent")
                    } primary: { collapsesActions in
                        if collapsesActions {
                            collapsedMoreMenu(smart, matched: matched)
                        } else {
                            editButton(smart)
                        }
                    }
                }
                .filteredSongLocationAlert($filteredLocationTarget) { songID in
                    locateCurrentButton(matched).locateClearingFilters(songID)
                }
                #endif
                .sheet(isPresented: $showEditor) {
                    editor(for: smart)
                }
            } else {
                ContentUnavailableView(
                    "smart_playlist_unavailable",
                    systemImage: "questionmark.circle"
                )
            }
        }
    }

    #if os(iOS)
    /// 四颗键时顶栏只剩这颗「⋯」系统菜单：定位、找歌、钉选排在菜单顶上一行，下面是编辑。
    private func collapsedMoreMenu(_ smart: SmartPlaylist, matched: [Song]) -> some View {
        let pinned = ListeningIntentService.shared.isSmartPlaylistPinned(smart.id)
        return PMToolbarMoreMenu(collapsesShortcuts: true, titled: verticalBarEdge != nil) {
            PMMenuQuickActionButton(
                shortKey: "toolbar_quick_find_short",
                fullKey: "playlist_find_prompt",
                systemImage: "magnifyingglass"
            ) {
                pmWithAnimation(.control) { isFindPresented = true }
            }
            .disabled(matched.isEmpty)
            .accessibilityIdentifier("smartPlaylist.find")
            PMMenuQuickActionButton(
                shortKey: pinned ? "listening_intent_unpin" : "listening_intent_pin",
                fullKey: pinned ? "listening_intent_unpin_smart_playlist" : "listening_intent_pin_smart_playlist",
                systemImage: pinned ? "pin.fill" : "pin"
            ) {
                ListeningIntentService.shared.setSmartPlaylistPinned(!pinned, playlistID: smart.id)
            }
            .accessibilityIdentifier("smartPlaylist.pinIntent")
        } items: {
            editButton(smart, titled: true)
        }
    }

    private func editButton(_ smart: SmartPlaylist, titled: Bool = false) -> some View {
        Button {
            showEditor = true
        } label: {
            PMToolbarItemLabel(
                smart.aiConfiguration?.isListeningScene == true ? "listening_scene_edit" : (smart.effectiveKind == .ai ? "ai_playlist_add_songs" : "smart_playlist_edit"),
                systemImage: smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3",
                titled: titled || verticalBarEdge != nil
            )
        }
    }
    #endif

    private func smartReviewSection(_ smart: SmartPlaylist) -> some View {
        LibraryReviewSection(
            subject: .playlist(smart.id),
            compact: true
        )
        .padding(.horizontal)
    }

    /// 头部之下的操作与曲目表。单栏时它们与头部排在同一列里，两栏时单独成右栏。
    @ViewBuilder
    private func smartListSections(_ smart: SmartPlaylist, matched: [Song]) -> some View {
        if smart.effectiveKind == .ai, !isFinding {
            Button {
                showEditor = true
            } label: {
                Label(smart.aiConfiguration?.isListeningScene == true ? "listening_scene_edit" : "ai_playlist_add_songs", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal)
        }

        // Songs
        let rows = shownRows(matched)
        if isLoadingCatalogMatch {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        } else if matchedCache.showsFailure {
            LibraryReadFailedView { retryMatch() }.padding(.top, 24)
        } else if matched.isEmpty {
            EmptyStateView(
                titleKey: "smart_playlist_no_matches",
                descriptionKey: emptyDescriptionKey(for: smart),
                systemImage: "magnifyingglass"
            )
            .padding(.top, 24)
            .pmAppearFade(.contentAppear)
        } else if rows.isEmpty {
            ContentUnavailableView.search(text: findText)
                .padding(.top, 40)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    let song = row.song
                    SongRowView(
                        song: song,
                        isPlaying: player.currentSong?.id == song.id,
                        showAlbum: showsRowAlbum,
                        showsDuration: showsRowDuration,
                        trackNumber: index + 1,
                        largestTrackNumber: rows.count,
                        showsActions: SongRowPreferences.showsPlaylistActionButton(),
                        context: SongRowView.context(for: song, sourcesStore: sourcesStore, backfill: backfill)
                    )
                    .songLocationRow(song.id)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .onTapGesture { playSong(song) }

                    Divider().padding(.leading, 50)
                }
            }
            #if os(iOS)
            .songRowColumnsContainer(showsAlbum: showsRowAlbum)
            #endif
            // 只在"空态 ⇄ 曲目表"重建时淡入一次: 匹配结果变化不换
            // 分支, 不会每次刷新都重放; 表内的行一律不动。
            .pmAppearFade(.contentAppear)
        }
    }

    /// 竖屏是「居中大色块 + 名称 + 计数 + 摘要 + 操作行」的竖排;手机横屏换成「左色块 + 右信息与操作」的矮横带
    /// (`AnyLayout`,视图身份不随旋转变)。`topInset`:状态栏加导航栏那一截,封面墙铺过去,单封面头部让开。
    @ViewBuilder
    private func legacyHeader(_ smart: SmartPlaylist, matched: [Song], topInset: CGFloat = 0) -> some View {
        #if os(iOS)
        // 封面够多时头部换成封面墙（#114），墙面自带名称与歌曲数；手机横屏首屏放不下一面墙。
        if usesCoverWallHeader, !usesCompactHeaderLayout,
           matchedCache.coverWallAvailable({ CollectionCoverWall.isAvailable(for: matched) }) {
            coverWallHeader(smart, matched: matched, topInset: topInset)
        } else {
            classicHeader(smart, matched: matched)
                .padding(.top, topInset)
        }
        #else
        classicHeader(smart, matched: matched)
            .padding(.top, topInset)
        #endif
    }

    #if os(iOS)
    private func coverWallHeader(_ smart: SmartPlaylist, matched: [Song], topInset: CGFloat) -> some View {
        VStack(spacing: 8) {
            CollectionCoverWallHeader(
                title: smart.name,
                subtitle: LibraryCountText.songs(matched.count),
                titleSymbol: smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3",
                songs: matched,
                nowPlaying: player.currentSong,
                wallHeight: horizontalSizeClass == .regular ? 340 : 300,
                topInset: topInset
            ) {
                EmptyView()
            }

            Text(playlistSummary(smart))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal)

            legacyActionButtons(matched)
                .padding(.horizontal)
                .padding(.top, 12)
        }
    }
    #endif

    private func classicHeader(_ smart: SmartPlaylist, matched: [Song]) -> some View {
        let compact = usesCompactHeaderLayout
        let coverSide: CGFloat = compact ? 116 : 180
        let glyphSize: CGFloat = compact ? 44 : 60
        let bandLayout = compact
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
            : AnyLayout(VStackLayout(spacing: 8))
        let detailAlignment: HorizontalAlignment = compact ? .leading : .center
        let detailLayout = AnyLayout(VStackLayout(alignment: detailAlignment, spacing: 8))
        let stackedTopPadding: CGFloat = compact ? 0 : 12
        let rowHorizontalPadding: CGFloat? = compact ? 0 : nil
        let titleLineLimit: Int? = compact ? 2 : nil
        let summaryLineLimit = compact ? 2 : 3
        let summaryAlignment: TextAlignment = compact ? .leading : .center
        let bandTopPadding: CGFloat = compact ? 10 : 20
        let bandHorizontalPadding: CGFloat = compact ? 16 : 0

        return bandLayout {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(
                        colors: smart.effectiveKind == .ai
                            ? [.pink.opacity(0.78), .orange.opacity(0.72)]
                            : [.purple.opacity(0.7), .blue.opacity(0.7)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                Image(systemName: smart.effectiveKind == .ai
                      ? "sparkles"
                      : "slider.horizontal.3")
                    .font(.system(size: glyphSize))
                    .foregroundStyle(.white)
            }
            .frame(width: coverSide, height: coverSide)

            detailLayout {
                VStack(alignment: detailAlignment, spacing: 8) {
                    Text(smart.name)
                        .font(.title2)
                        .fontWeight(.bold)
                        .lineLimit(titleLineLimit)

                    Text(LibraryCountText.songs(matched.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text(playlistSummary(smart))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(summaryAlignment)
                        .padding(.horizontal, rowHorizontalPadding)
                        .lineLimit(summaryLineLimit)
                }

                legacyActionButtons(matched)
                    .padding(.horizontal, rowHorizontalPadding)
                    .padding(.top, stackedTopPadding)
            }
        }
        .padding(.top, bandTopPadding)
        .padding(.horizontal, bandHorizontalPadding)
    }

    /// 三颗等宽的带字按钮。放不下时（普通 iPhone 上的中文、iPhone Duo 两栏的左栏）先把随机与下载收成图标、
    /// 再连「播放全部」也只留图标，文字不折行。
    private func legacyActionButtons(_ matched: [Song]) -> some View {
        LibraryDetailAdaptiveActionRow(adaptsAtAnyWidth: true) {
            legacyLabeledActionButtons(matched)
        } reduced: {
            legacyCompactActionButtons(matched, showsPlayTitle: true)
        } minimal: {
            legacyCompactActionButtons(matched, showsPlayTitle: false)
        }
    }

    private func legacyCompactActionButtons(_ matched: [Song], showsPlayTitle: Bool) -> some View {
        HStack(spacing: 12) {
            Button {
                playAll()
            } label: {
                if showsPlayTitle {
                    Label("play_all", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                } else {
                    Label("play_all", systemImage: "play.fill")
                        .labelStyle(.iconOnly)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .prominentLabelOnAccent()
            .disabled(matched.isEmpty && !matchedCache.showsFailure)

            Button {
                playAll(shuffled: true)
            } label: {
                Label("shuffle", systemImage: "shuffle")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.bordered)
            .disabled(matched.isEmpty && !matchedCache.showsFailure)

            if sourcesStore.containsDownloadableSong(in: matched) {
                let isDownloading = isOfflineBatchRunning
                Button {
                    toggleOfflineBatch(matched)
                } label: {
                    Label(
                        isDownloading ? "offline_download_stop" : "offline_download",
                        systemImage: isDownloading ? "stop.circle" : "arrow.down.circle"
                    )
                    .labelStyle(.iconOnly)
                    .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func legacyLabeledActionButtons(_ matched: [Song]) -> some View {
        HStack(spacing: 12) {
            Button {
                playAll()
            } label: {
                Label("play_all", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .prominentLabelOnAccent()
            .disabled(matched.isEmpty && !matchedCache.showsFailure)

            Button {
                playAll(shuffled: true)
            } label: {
                Label("shuffle", systemImage: "shuffle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(matched.isEmpty && !matchedCache.showsFailure)

            if sourcesStore.containsDownloadableSong(in: matched) {
                let isDownloading = isOfflineBatchRunning
                Button {
                    toggleOfflineBatch(matched)
                } label: {
                    Label(
                        isDownloading ? "offline_download_stop" : "offline_download",
                        systemImage: isDownloading ? "stop.circle" : "arrow.down.circle"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    #if os(macOS)
    private func macBody(_ matched: [Song], rows: [ShownRow]) -> some View {
        Group {
            if let smart {
                GeometryReader { geometry in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            macHeader(smart, matched: matched)

                            VStack(alignment: .leading, spacing: PMSpace.l) {
                                macDefinitionCard(smart)
                                LibraryReviewSection(subject: .playlist(smart.id))
                                macToolbar(smart, matched: matched, displayedCount: rows.count)

                                if isLoadingCatalogMatch {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding(.top, 48)
                                } else if matchedCache.showsFailure {
                                    LibraryReadFailedView { retryMatch() }.frame(maxWidth: .infinity).padding(.top, 48)
                                } else if matched.isEmpty {
                                    EmptyStateView(
                                        titleKey: "smart_playlist_no_matches",
                                        descriptionKey: emptyDescriptionKey(for: smart),
                                        systemImage: "magnifyingglass"
                                    )
                                    .frame(maxWidth: .infinity)
                                    .padding(.top, 48)
                                    .pmAppearFade(.contentAppear)
                                } else if rows.isEmpty {
                                    ContentUnavailableView.search(text: findText)
                                        .frame(maxWidth: .infinity)
                                        .padding(.top, 32)
                                } else {
                                    macSongTable(matched, rows: rows, viewportHeight: geometry.size.height)
                                        .pmAppearFade(.contentAppear)
                                }
                            }
                            .padding(.horizontal, PMSpace.xxxl)
                            .padding(.top, PMSpace.l)
                        }
                        .padding(.bottom, 112)
                        .coordinateSpace(.named(Self.macScrollContentSpace))
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .songLocationScrollPosition(
                        songLocation,
                        revision: [AnyHashable(rows.map(\.id)), AnyHashable(macTableRowsTop)]
                    ) { songID, viewportHeight in
                        guard let index = rows.firstIndex(where: { $0.id == songID }) else { return nil }
                        return macTableRowsTop + CGFloat(index) * Self.macRowStride
                            + Self.macSongRowHeight / 2 - viewportHeight / 2
                    }
                    .onScrollGeometryChange(for: Int.self) { scroll in
                        let offset = max(0, scroll.visibleRect.minY - macTableRowsTop)
                        let row = Int(floor(offset / Self.macRowStride))
                        return row / SongListScrollWindow.rowStride * SongListScrollWindow.rowStride
                    } action: { _, row in
                        var transaction = Transaction(animation: nil)
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            macTableFirstVisibleRow = row
                        }
                    }
                }
                .background(PMColor.bg.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                .sheet(isPresented: $showEditor) {
                    editor(for: smart)
                }
            } else {
                ContentUnavailableView(
                    "smart_playlist_unavailable",
                    systemImage: "questionmark.circle"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PMColor.bg.ignoresSafeArea())
            }
        }
    }

    private func macHeader(_ smart: SmartPlaylist, matched: [Song]) -> some View {
        MacLibraryHeader(
            eyebrow: smart.effectiveKind == .ai
                ? "ai_smart_playlists_section"
                : "rule_smart_playlists_section",
            title: smart.name,
            subtitle: "\(LibraryCountText.songs(matched.count)) · \(playlistSummary(smart))",
            iconSystemName: smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3",
            coverSong: matched.first(where: { $0.coverArtFileName?.isEmpty == false }) ?? matched.first,
            accent: Color(red: 0.62, green: 0.44, blue: 0.90),
            darkAccent: Color(red: 0.22, green: 0.24, blue: 0.42),
            onBack: onMacInlineBack,
            backAccessibilityIdentifier: "smartPlaylistInlineBack",
            canPlay: matched.contains(where: \.isPlayable) || matchedCache.showsFailure,
            onPlay: { playAll() },
            onShuffle: {
                playAll(shuffled: true)
            },
            moreMenu: smartMoreMenu(smart, matched: matched)
        )
    }

    /// header 右上角"更多"菜单: 编辑规则 / 离线 / 删除。删除走这里 + 侧栏右键,
    /// 不再放在规则编辑器弹框里。
    private func smartMoreMenu(_ smart: SmartPlaylist, matched: [Song]) -> AnyView {
        let playable = matched.filteredPlayable()
        let editTitle = smart.effectiveKind == .ai
            ? String(localized: smart.aiConfiguration?.isListeningScene == true ? "listening_scene_edit" : "ai_playlist_add_songs")
            : String(localized: "smart_edit_rules")
        var actions: [MacHeaderMoreMenu.Item] = [
            .init(
                icon: smart.effectiveKind == .ai ? "sparkles" : "slider.horizontal.3",
                title: editTitle
            ) { showEditor = true },
            .init(icon: "wand.and.stars", title: String(localized: "scrape_missing_metadata"),
                  trailing: matched.count.formatted(),
                  enabled: !matched.isEmpty && !scraperService.isScraping) {
                guard scraperSettings.hasEnabledSource else {
                    showNoScraperSourceAlert = true
                    return
                }
                scraperService.scrapeMissingMetadata(songs: matched, in: library)
            },
        ]
        if sourcesStore.containsDownloadableSong(in: matched) {
            let isDownloading = isOfflineBatchRunning
            actions.insert(.init(
                icon: isDownloading ? "stop.circle" : "arrow.down.circle",
                title: isDownloading
                    ? String(localized: "offline_download_stop")
                    : String(localized: "offline_download")
            ) {
                toggleOfflineBatch(matched)
            }, at: 1)
        }
        return AnyView(MacHeaderMoreMenu(sections: [
            [
                .init(icon: "play.fill", title: String(localized: "play_all"),
                      enabled: !playable.isEmpty || matchedCache.showsFailure) { playAll() },
                .init(icon: "shuffle", title: String(localized: "shuffle"),
                      enabled: !playable.isEmpty || matchedCache.showsFailure) {
                    playAll(shuffled: true)
                },
                .init(icon: "text.line.last.and.arrowtriangle.forward", title: String(localized: "add_to_queue"),
                      enabled: !playable.isEmpty) {
                    player.appendToQueue(playable)
                },
                .init(icon: "text.line.first.and.arrowtriangle.forward", title: String(localized: "up_next"),
                      enabled: !playable.isEmpty) {
                    player.insertNextInQueue(playable)
                },
            ],
            actions,
            [
                .init(icon: "trash", title: String(localized: "delete"),
                      isDestructive: true) { deleteSmart(smart) },
            ],
        ]))
    }

    private func deleteSmart(_ smart: SmartPlaylist) {
        pendingRemoval = PlaylistRemovalRequest(smartPlaylistIDs: [smart.id])
    }

    private func macDefinitionCard(_ smart: SmartPlaylist) -> some View {
        let isAI = smart.effectiveKind == .ai
        return HStack(spacing: 12) {
            Image(systemName: isAI ? "sparkles" : "slider.horizontal.3")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(PMColor.brand)

            VStack(alignment: .leading, spacing: 3) {
                Text(LocalizedStringKey(
                    isAI ? "ai_playlist_prompt_section" : "smart_rules_section"
                ))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Text(playlistSummary(smart))
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(2)
            }

            Spacer()

            Button {
                showEditor = true
            } label: {
                Text(LocalizedStringKey(
                    smart.aiConfiguration?.isListeningScene == true ? "listening_scene_edit" : (isAI ? "ai_playlist_add_songs" : "smart_edit_rules")
                ))
                    .macControlChrome()
            }
            .buttonStyle(.plain)
            .macControlTier(.toolbar)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pmGlass(cornerRadius: PMRadius.m10)
    }

    private func macToolbar(_ smart: SmartPlaylist, matched: [Song], displayedCount: Int) -> some View {
        // 只留"歌曲"小标题。下载 / 编辑入口都在上方: 编辑在"智能规则"卡片的
        // "编辑规则"按钮, 下载/编辑/删除在 header 右上角"更多"菜单, 不再重复。
        HStack(spacing: 8) {
            // 「songs_count」是跟在数字后面的量词(中文「首歌曲」), 单独当分区标题读不通; 与歌单页同用「歌曲」。
            Text("tab_songs")
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .foregroundStyle(PMColor.textFaint)
            if findQuery != nil {
                Text(verbatim: LibraryCountText.results(displayedCount))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
                    .accessibilityIdentifier("smartPlaylist.filterCount")
            }
            Spacer()
            locateCurrentButton(matched)
            if !matched.isEmpty {
                MacLibraryFindField(text: $findText, prompt: "playlist_find_prompt")
            }
        }
        // 和歌单页同一条工具条: 26 高(`MacControlTier.toolbar`)。
        .macControlTier(.toolbar)
        .padding(.top, -2)
    }

    private func macSongTable(_ matched: [Song], rows: [ShownRow], viewportHeight: CGFloat) -> some View {
        let ordinalWidth = MacOrdinalColumn.width(
            for: matched.count, minimum: 28, fontSize: 11, locale: locale, showsNumbers: showsRowNumbers
        )
        let window = SongListScrollWindow.range(
            totalCount: rows.count,
            firstVisibleRow: macTableFirstVisibleRow,
            viewportHeight: Double(viewportHeight),
            rowHeight: Double(Self.macRowStride)
        )
        return VStack(spacing: 0) {
            HStack(spacing: PMSpace.s10) {
                Text(showsRowNumbers ? "#" : "").frame(width: ordinalWidth, alignment: .center)
                Color.clear.frame(width: 36)
                Text("sort_title").frame(maxWidth: .infinity, alignment: .leading)
                Text("sort_artist").frame(width: 180, alignment: .leading)
                Text("sort_album").frame(width: 180, alignment: .leading)
                Text("sort_format").frame(width: 64, alignment: .leading)
                Text("track_duration_short").frame(width: 56, alignment: .trailing)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
            .padding(.horizontal, PMSpace.s8)
            .padding(.vertical, 6)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            VStack(spacing: 0) {
                Color.clear
                    .frame(height: CGFloat(window.lowerBound) * Self.macRowStride)
                    .accessibilityHidden(true)

                ForEach(Array(rows[window].enumerated()), id: \.element.id) { offset, row in
                    macSongRow(row.song, index: window.lowerBound + offset, ordinalWidth: ordinalWidth, orderedIDs: { rows.map(\.id) })
                        .songLocationRow(row.song.id)
                        .songSelectable(
                            songID: row.song.id, selection: selection, orderedIDs: { rows.map(\.id) },
                            defaultAction: { playSong(row.song) }
                        )
                        .contextMenu {
                            // 菜单里读曲库、离线状态、多选状态：放进小视图，建行时不读。
                            SongSelectionAwareContextMenu(selection: selection, songID: row.song.id) {
                                macSmartSongContextMenu(for: row.song)
                            }
                        }
                        .frame(height: Self.macSongRowHeight)
                        .padding(.bottom, Self.macRowSpacing)
                }

                Color.clear
                    .frame(height: CGFloat(rows.count - window.upperBound) * Self.macRowStride)
                    .accessibilityHidden(true)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(Self.macScrollContentSpace)).minY
            } action: { top in
                guard abs(macTableRowsTop - top) > 0.5 else { return }
                macTableRowsTop = top
            }
            .padding(.vertical, 4)
        }
    }

    private func macSongRow(_ song: Song, index: Int, ordinalWidth: CGFloat, orderedIDs: @escaping () -> [String]) -> some View {
        let isCurrent = player.currentSong?.id == song.id
        return Button { selection.performRowPrimaryAction(songID: song.id, orderedIDs: orderedIDs) { playSong(song) } } label: {
            HStack(spacing: PMSpace.s10) {
                ZStack {
                    if isCurrent {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(PMColor.brand)
                    } else if showsRowNumbers {
                        Text(verbatim: (index + 1).formatted(.number.locale(locale)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(1)
                    }
                }
                .frame(width: ordinalWidth, alignment: .center)

                CachedArtworkView(
                    coverRef: song.coverArtFileName, songID: song.id,
                    size: 32, cornerRadius: PMRadius.xs,
                    sourceID: song.sourceID, filePath: song.filePath,
                    fileFormat: song.fileFormat
                )

                Text(song.title)
                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? PMColor.brand : PMColor.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(library.artistDisplayName(for: song) ?? "—")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
                    .frame(width: 180, alignment: .leading)

                Text(song.albumTitle ?? "—")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
                    .frame(width: 180, alignment: .leading)

                PMFormatPill.forFormat(song.codecFormat.displayName)
                    .frame(width: 64, alignment: .leading)

                Text(song.duration.formattedDuration)
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textFaint)
                    .frame(width: 56, alignment: .trailing)
            }
            .padding(.horizontal, PMSpace.s8)
            .padding(.vertical, 6)
            .pmRowBackground(selected: isCurrent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func macSmartSongContextMenu(for song: Song) -> some View {
        let latest = library.song(id: song.id) ?? song
        Section {
            Button {
                playSong(latest)
            } label: {
                Label(String(localized: "play"), systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.insertNextInQueue([latest])
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.appendToQueue([latest])
            } label: {
                Label(String(localized: "add_to_queue"), systemImage: "text.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)
        }

        Section {
            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .info)
            } label: {
                Label(String(localized: "song_info"), systemImage: "info.circle")
                    .labelStyle(.titleAndIcon)
            }

            SongCopyTitleButton(song: latest)

            MacSongMetadataMenuItems(song: latest) { action in
                macSongAction = SongRowActionRequest(song: library.song(id: song.id) ?? latest, action: action)
            }

            MacPlaylistQuickAddMenuContent(song: latest) {
                macSongAction = SongRowActionRequest(song: latest, action: .addToPlaylist)
            }

            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .similar)
            } label: {
                Label(String(localized: "similar_songs"), systemImage: "sparkles")
                    .labelStyle(.titleAndIcon)
            }
        }

        if latest.sourceID != AppleMusicLibraryService.systemSourceID {
            Section {
                SongOfflineActionButtons(
                    song: latest,
                    snapshot: sourceManager.offlineAudioSnapshotEntry(for: latest).snapshot
                )
                .task(id: latest.id) {
                    await sourceManager.ensureOfflineAudioSnapshot(for: latest)
                }
            }
        }

        Section {
            SongFeedbackMenuButtons(songID: latest.id)

            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .share)
            } label: {
                Label(String(localized: "share"), systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
            }
        }
    }
    #endif

    // MARK: - Playback

    private func playAll(shuffled: Bool = false) {
        let playable = matched.filteredPlayable().skippingDisliked(library.dislikedSongIDs)
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        guard !queue.isEmpty else {
            if matchedCache.showsFailure { LibraryReadFailureNotice.show() }
            return
        }
        if shuffled { player.shuffleEnabled = true }
        SiriMediaInteractionDonor.donate(.playlist(id: smartPlaylistID), shuffled: shuffled)
        Task { await player.play(queue: queue, startingAt: 0, recentItem: .init(kind: .playlist, entityID: smartPlaylistID)) }
    }

    private func playSong(_ song: Song) {
        let queue = matched.filteredPlayable().skippingDisliked(library.dislikedSongIDs, keeping: song.id)
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        SiriMediaInteractionDonor.donate(.playlist(id: smartPlaylistID), shuffled: false)
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true, recentItem: .init(kind: .playlist, entityID: smartPlaylistID)) }
    }

    // MARK: - Definition summary

    @ViewBuilder
    private func editor(for smart: SmartPlaylist) -> some View {
        if smart.effectiveKind == .ai {
            AIPlaylistEditorView(existing: smart)
        } else {
            SmartPlaylistEditorView(existing: smart)
        }
    }

    private func emptyDescriptionKey(for smart: SmartPlaylist) -> LocalizedStringKey {
        smart.effectiveKind == .ai
            ? "ai_playlist_no_suggestions"
            : "smart_playlist_no_matches_desc"
    }

    private func playlistSummary(_ smart: SmartPlaylist) -> String {
        if smart.effectiveKind == .ai {
            guard let prompt = smart.aiConfiguration?.lastPrompt, !prompt.isEmpty else {
                return String(localized: "ai_smart_playlists_section")
            }
            return String(
                format: String(localized: "ai_playlist_prompt_summary_format"),
                prompt
            )
        }
        return rulesSummary(smart)
    }

    private func rulesSummary(_ smart: SmartPlaylist) -> String {
        let groups = smart.effectiveRuleGroups
        if groups.isEmpty {
            return String(localized: "smart_playlist_no_rules")
        }
        return groups.map { group in
            let join = group.combinator == .and
                ? String(localized: "smart_playlist_combinator_and")
                : String(localized: "smart_playlist_combinator_or")
            let body = group.rules
                .map { ruleLabel($0) }
                .joined(separator: " \(join) ")
            if group.isExcluded {
                return "\(String(localized: "smart_rule_group_excluded")): \(body)"
            }
            return body
        }
        .joined(separator: " · ")
    }

    private func ruleLabel(_ rule: SmartPlaylistRule) -> String {
        let field = fieldLabel(rule.field)
        let op = opLabel(rule.op)
        return "\(field) \(op) \(rule.value)"
    }

    private func fieldLabel(_ field: SmartPlaylistField) -> String {
        String(localized: LocalizedStringResource(stringLiteral: "smart_field_\(field.rawValue)"))
    }

    private func opLabel(_ op: SmartPlaylistOperator) -> String {
        switch op {
        case .equals: return "="
        case .notEquals: return "≠"
        case .contains: return "⊇"
        case .notContains: return "⊉"
        case .greaterThan: return ">"
        case .lessThan: return "<"
        case .between: return "∈"
        }
    }
}
