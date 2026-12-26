import PrimuseKit
import SwiftUI

/// 一档节目:头部(封面、名字、主播、订阅与播放)、简介、单集列表。
///
/// 没订阅也能进来先看、先听(从发现或 RSS 地址进来的预览);订阅只是一个按钮。
/// 单集列表按节目类型默认排序(连载从第一集起,其余最新在前),可筛未播/已下载,多季时按季分组。
struct PodcastShowDetailView: View {
    enum Source: Hashable {
        case show(String)
        case directory(PodcastDirectoryShow)
        case feed(URL)
    }

    let source: Source
    /// Mac 播放页弹框里它是最底下那页时,返回键(和退订后离开)直接关弹框;没给时退回上一页。
    var onMacInlineBack: (() -> Void)? = nil

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var showID: String?
    @State private var loadError: String?
    @State private var pendingInsecureHost: String?
    @State private var filter: PodcastEpisodeFilter = .all
    @State private var searchText = ""
    /// 由后台搜索索引防抖计算出的命中单集 ID；搜索框为空时为 nil（不做搜索过滤）。
    @State private var matchedSearchEpisodeIDs: Set<String>?
    @State private var searchEngine = PodcastEpisodeSearchEngine()
    @State private var expandsSummary = false
    @State private var showsSettings = false
    @State private var shareSelection: ListeningShareSelection?
    /// 退订确认从哪颗菜单发起:对勾和「…」都有这一项,各挂一份,只让发起的那颗弹。
    @State private var unsubscribeOrigin: UnsubscribeOrigin?
    @State private var pushedEpisodeID: String?
    @State private var isSubscribing = false
    /// 对勾菜单里「移到文件夹」「标签」要弹的命名框。
    @State private var organizer = PodcastShowOrganizer()

    private var store: PodcastStore { PodcastStore.shared }
    private var tint: Color { ListeningSpace.podcast.tint }

    var body: some View {
        let loadedShow = showID.flatMap { store.show(id: $0) }
        Group {
            #if os(macOS)
            VStack(spacing: 0) {
                macNavigationBar(showsSearch: loadedShow != nil)
                pageBody(loadedShow: loadedShow)
            }
            #else
            pageBody(loadedShow: loadedShow)
            #endif
        }
        // 挂在整页上:还在读、读不出来的时候也要退得掉。
        .podcastPushedPageChrome(onBack: onMacInlineBack)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await load() }
        // 进来时看到的新单集算看过了;待在页里时刷出来的新集,离开时一并算上。
        .onDisappear {
            if let showID { store.markNewEpisodesSeen(showID: showID) }
        }
        .podcastInsecureHTTPAlert(host: $pendingInsecureHost) { Task { await load() } }
        .podcastShowOrganizerAlerts(organizer)
        .navigationDestination(item: $pushedEpisodeID) { id in
            PodcastEpisodeDetailView(episodeID: id, opensShow: false)
        }
    }

    @ViewBuilder
    private func pageBody(loadedShow: PodcastShow?) -> some View {
        if let show = loadedShow {
            content(show)
        } else if let loadError {
            ContentUnavailableView {
                Label("podcast_load_failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("podcast_retry") { Task { await load() } }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            MascotLoadingView(.page)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    #if os(macOS)
    private func macNavigationBar(showsSearch: Bool) -> some View {
        HStack(spacing: 12) {
            PodcastInlineBackButton(action: onMacInlineBack)
            Spacer()
            if showsSearch {
                MacSheetSearchField(
                    text: $searchText,
                    prompt: Text("podcast_search_episodes_prompt"),
                    tint: tint
                )
                .frame(maxWidth: 260)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
    #endif

    private func load() async {
        loadError = nil
        do {
            switch source {
            case .show(let id):
                store.loadIfNeeded()
                showID = id
            case .directory(let directoryShow):
                showID = try await store.preview(directoryShow: directoryShow).id
            case .feed(let url):
                showID = try await store.preview(feedURL: url).id
            }
            if let showID { store.markNewEpisodesSeen(showID: showID) }
        } catch PodcastNetwork.Failure.insecureHTTP(let host) {
            pendingInsecureHost = host
        } catch {
            loadError = error.localizedDescription
        }
    }

    // MARK: - Content

    private struct ShowSearchKey: Equatable {
        let showID: String
        let version: PodcastEpisodeSearchVersion
        let query: String
    }

    private func content(_ show: PodcastShow) -> some View {
        let all = store.episodes(forShowID: show.id)
        let searchKey = PodcastEpisodeSearchPolicy.tokens(from: searchText).isEmpty ? nil : ShowSearchKey(
            showID: show.id, version: store.episodeSearchVersion(for: show), query: searchText
        )
        let searchMatches = searchKey == nil ? nil : matchedSearchEpisodeIDs
        let ordered = PodcastEpisodeListPolicy.ordered(all, order: show.effectiveEpisodeOrder)
        let visible = ordered.filter { episode in
            filter.includes(store.state(for: episode)) && (searchMatches?.contains(episode.id) ?? true)
        }
        let groups = PodcastEpisodeListPolicy.seasonGroups(visible, order: show.effectiveEpisodeOrder)
        return List {
            Section {
                header(show, episodes: all)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 8, trailing: 16))
                controls(show, total: all.count, visible: visible.count)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            if visible.isEmpty {
                Section {
                    Text(all.isEmpty ? "podcast_no_episodes" : "podcast_no_matching_episodes")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 30)
                        .listRowSeparator(.hidden)
                }
            }
            ForEach(groups) { group in
                Section {
                    ForEach(group.episodes) { episode in
                        row(episode, show: show, in: all)
                    }
                } header: {
                    if let season = group.season, groups.count > 1 {
                        Text(String(format: String(localized: "podcast_season_format"), season))
                            .font(.headline)
                    } else if groups.count > 1 {
                        Text("podcast_season_other").font(.headline)
                    }
                }
            }
        }
        .listStyle(.plain)
        #if os(iOS)
        .navigationTitle(show.title)
        .searchable(text: $searchText, prompt: Text("podcast_search_episodes_prompt"))
        #endif
        .refreshable {
            if store.isSubscribed(show.id) { await store.refresh(showID: show.id) }
        }
        .task(id: searchKey) {
            guard let searchKey else {
                matchedSearchEpisodeIDs = nil
                await searchEngine.discardIndex()
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard let currentShow = store.show(id: searchKey.showID),
                  store.episodeSearchVersion(for: currentShow) == searchKey.version else { return }
            let currentEpisodes = store.episodes(forShowID: searchKey.showID)
            let source = PodcastEpisodeSearchSource(version: searchKey.version, episodes: currentEpisodes)
            let matches = await searchEngine.matchingEpisodeIDs(
                sources: [searchKey.showID: source], query: searchKey.query, limit: currentEpisodes.count
            )
            guard !Task.isCancelled else { return }
            matchedSearchEpisodeIDs = Set(matches)
        }
        .releasesPodcastSearchIndex(searchEngine)
        .sheet(item: $shareSelection) { ListeningShareExportView(selection: $0) }
        .sheet(isPresented: $showsSettings) {
            NavigationStack { PodcastShowSettingsView(showID: show.id) }
            #if os(macOS)
                .frame(minWidth: 420, minHeight: 460)
            #endif
        }
    }

    private enum UnsubscribeOrigin {
        case subscribedMenu
        case moreMenu
    }

    private func unsubscribeConfirmation(_ origin: UnsubscribeOrigin) -> Binding<Bool> {
        Binding(
            get: { unsubscribeOrigin == origin },
            set: { if !$0 { unsubscribeOrigin = nil } }
        )
    }

    @ViewBuilder
    private func unsubscribeActions(_ show: PodcastShow) -> some View {
        Button("podcast_unsubscribe", role: .destructive) {
            store.unsubscribe(show.id)
            if let onMacInlineBack { onMacInlineBack() } else { dismiss() }
        }
    }

    private func row(_ episode: PodcastEpisode, show: PodcastShow, in all: [PodcastEpisode]) -> some View {
        let continuing = Array(PodcastEpisodeListPolicy.continuation(from: episode.id, in: all, state: store.state(for:)).dropFirst())
        let state = store.state(for: episode)
        return PodcastEpisodeRow(episode: episode, show: show, continuing: continuing) {
            pushedEpisodeID = episode.id
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .podcastEpisodeContextMenu(episode, continuing: continuing)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                store.setPlayed(!state.isFinished, episode: episode)
            } label: {
                if state.isFinished {
                    Label("podcast_mark_unplayed", systemImage: "circle")
                } else {
                    Label("podcast_mark_played", systemImage: "checkmark.circle")
                }
            }
            .tint(tint)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if PodcastDownloadStore.shared.isDownloaded(episode.id) {
                // 删的是下载文件,单集行一般留着:不用 destructive(#475 那种集合视图断言闪退)。
                Button {
                    PodcastDownloadStore.shared.delete(episode.id)
                } label: {
                    Label("podcast_remove_download", systemImage: "trash")
                }
                .tint(.red)
            } else {
                Button {
                    PodcastDownloadStore.shared.download(episode)
                } label: {
                    Label("podcast_download", systemImage: "arrow.down.circle")
                }
                .tint(.blue)
            }
            Button {
                let song = PodcastPlaybackSong.song(for: episode, show: show)
                _ = player.insertNextInQueue([song])
            } label: {
                Label("insert_next_short", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .tint(.orange)
        }
    }

    // MARK: - Header

    /// 封面右边一栏:名字、主播、一行信息,底下是播放/订阅与两颗圆键;
    /// 封面顶边对齐名字、底边对齐按钮(#320)。本地节目页同一套排法。
    private func header(_ show: PodcastShow, episodes: [PodcastEpisode]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SpokenWordHeaderRowLayout(preferredSide: PodcastHeaderMetrics.preferredSide, maximumSide: PodcastHeaderMetrics.maximumSide) {
                SpokenWordHeaderArtworkSlot { side in
                    PodcastArtwork(show: show, size: side, cornerRadius: 14)
                        .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(show.title)
                        .font(.title3.weight(.bold))
                        .lineLimit(3)
                    if let author = show.author, !author.isEmpty {
                        Text(author)
                            .font(.subheadline)
                            .foregroundStyle(tint)
                            .lineLimit(2)
                    }
                    if let meta = metaLine(show, episodes: episodes) {
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 10)
                    actionRow(show, episodes: episodes)
                        .frame(maxWidth: PodcastHeaderMetrics.actionRowMaxWidth, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            // 归进的文件夹与贴的标签;在对勾菜单里改。
            if store.isSubscribed(show.id) {
                RadioStationOrganizeLabels(folderName: show.assignedFolderName, tagNames: show.assignedTagNames, maximumTags: 4)
            }
            if let summary = PodcastShowNotes.plainSummary(show.summary, limit: 2_000) {
                PodcastShowSummary(text: summary, isExpanded: $expandsSummary)
            }
            if let failure = store.refreshFailures[show.id] {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func metaLine(_ show: PodcastShow, episodes: [PodcastEpisode]) -> String? {
        var parts: [String] = []
        if let category = show.categories.first { parts.append(PodcastFormat.category(category)) }
        if !episodes.isEmpty {
            parts.append(String(format: String(localized: "podcast_episode_count %lld"), episodes.count))
        }
        if let latest = PodcastFormat.date(show.latestEpisodeAt) {
            parts.append(String(format: String(localized: "podcast_updated_format"), latest))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 订了:主键是播放(最新一集/继续/从第一集),旁边一个对勾(节目设置、文件夹与标签、退订)和「…」。
    /// 没订:主键是订阅,播放退成旁边的圆键。和单集页同一套尺寸。
    private func actionRow(_ show: PodcastShow, episodes: [PodcastEpisode]) -> some View {
        let subscribed = store.isSubscribed(show.id)
        let target = PodcastEpisodeListPolicy.resumeTarget(in: episodes, isSerial: show.isSerial, state: store.state(for:))
        return HStack(spacing: 10) {
            if subscribed {
                if let target {
                    Button {
                        play(target, episodes: episodes)
                    } label: {
                        playLabel(target, show: show)
                    }
                    .buttonStyle(PodcastPrimaryKeyStyle(tint: tint))
                    .accessibilityIdentifier("podcast.show.play")
                }
                Menu {
                    Button {
                        showsSettings = true
                    } label: {
                        Label("podcast_show_settings", systemImage: "slider.horizontal.3")
                    }
                    PodcastShowOrganizeMenus(organizer: organizer, shows: [show], folders: store.folders, tags: store.tags)
                    Divider()
                    Button(role: .destructive) {
                        unsubscribeOrigin = .subscribedMenu
                    } label: {
                        Label("podcast_unsubscribe", systemImage: "minus.circle")
                    }
                } label: {
                    PodcastCircleKey(systemName: "checkmark", foreground: tint)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .accessibilityLabel(Text("podcast_subscribed"))
                .accessibilityIdentifier("podcast.show.subscribed")
                // 退订确认挂在发起它的菜单上，从这颗圆键长出来。
                .confirmationDialog(
                    "podcast_unsubscribe_confirm_title",
                    isPresented: unsubscribeConfirmation(.subscribedMenu),
                    titleVisibility: .visible
                ) {
                    unsubscribeActions(show)
                } message: {
                    Text("podcast_unsubscribe_confirm_message")
                }
            } else {
                Button {
                    isSubscribing = true
                    if let adopted = store.adopt(previewID: show.id) {
                        showID = adopted.id
                    }
                    isSubscribing = false
                } label: {
                    PodcastPrimaryKeyLabel(titleKey: "podcast_subscribe", systemImage: "plus")
                }
                .buttonStyle(PodcastPrimaryKeyStyle(tint: tint))
                .disabled(isSubscribing)
                .accessibilityIdentifier("podcast.show.subscribe")
                if let target {
                    Button {
                        play(target, episodes: episodes)
                    } label: {
                        PodcastCircleKey(
                            systemName: player.currentSong?.id == target.id && player.isPlaying ? "pause.fill" : "play.fill",
                            foreground: tint
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("podcast_play_latest"))
                }
            }
            Menu {
                moreMenu(show)
            } label: {
                PodcastCircleKey(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel(Text("more"))
            .accessibilityIdentifier("podcast.show.more")
            .confirmationDialog(
                "podcast_unsubscribe_confirm_title",
                isPresented: unsubscribeConfirmation(.moreMenu),
                titleVisibility: .visible
            ) {
                unsubscribeActions(show)
            } message: {
                Text("podcast_unsubscribe_confirm_message")
            }
        }
    }

    private func play(_ target: PodcastEpisode, episodes: [PodcastEpisode]) {
        if player.currentSong?.id == target.id {
            player.togglePlayPause()
        } else {
            let continuing = Array(PodcastEpisodeListPolicy.continuation(from: target.id, in: episodes, state: store.state(for:)).dropFirst())
            PodcastPlaybackLauncher.play(target, continuing: continuing, player: player) { pendingInsecureHost = $0 }
        }
    }

    @ViewBuilder
    private func playLabel(_ target: PodcastEpisode, show: PodcastShow) -> some View {
        if player.currentSong?.id == target.id && player.isPlaying {
            PodcastPrimaryKeyLabel(titleKey: "pause", systemImage: "pause.fill")
        } else if store.state(for: target).isInProgress {
            PodcastPrimaryKeyLabel(titleKey: "podcast_continue", systemImage: "play.fill")
        } else if show.isSerial {
            PodcastPrimaryKeyLabel(titleKey: "podcast_play_from_start", systemImage: "play.fill")
        } else {
            PodcastPrimaryKeyLabel(titleKey: "podcast_play_latest", systemImage: "play.fill")
        }
    }

    private func controls(_ show: PodcastShow, total: Int, visible: Int) -> some View {
        HStack(spacing: 10) {
            Picker("podcast_filter", selection: $filter) {
                Text("podcast_filter_all").tag(PodcastEpisodeFilter.all)
                Text("podcast_filter_unplayed").tag(PodcastEpisodeFilter.unplayed)
                Text("podcast_filter_downloaded").tag(PodcastEpisodeFilter.downloaded)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)
            Spacer(minLength: 0)
            if store.isSubscribed(show.id) {
                Menu {
                    Picker("podcast_episode_order", selection: Binding(
                        snapshot: show.effectiveEpisodeOrder,
                        set: { order in
                            store.updateDefinition(show.id) { $0.settings.episodeOrder = order }
                        }
                    )) {
                        Text("podcast_order_newest").tag(PodcastEpisodeOrder.newestFirst)
                        Text("podcast_order_oldest").tag(PodcastEpisodeOrder.oldestFirst)
                    }
                    .pickerStyle(.inline)
                } label: {
                    // 和本地节目页同一种排序键:图标后面写着现在按什么排。
                    PodcastOrderMenuLabel(title: show.effectiveEpisodeOrder == .oldestFirst
                        ? "podcast_order_oldest"
                        : "podcast_order_newest")
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("podcast_episode_order"))
            }
        }
    }

    @ViewBuilder
    private func moreMenu(_ show: PodcastShow) -> some View {
        if store.isSubscribed(show.id) {
            Button {
                Task { await store.refresh(showID: show.id) }
            } label: {
                Label("refresh", systemImage: "arrow.clockwise")
            }
            Button {
                store.markAllPlayed(showID: show.id)
            } label: {
                Label("podcast_mark_all_played", systemImage: "checkmark.circle")
            }
            Button {
                showsSettings = true
            } label: {
                Label("podcast_show_settings", systemImage: "slider.horizontal.3")
            }
        }
        Button(ListeningShareText.string("share"), systemImage: "square.and.arrow.up") {
            shareSelection = .init(title: show.title, podcasts: [show])
        }
        if let website = show.websiteURL {
            Link(destination: website) {
                Label("podcast_open_website", systemImage: "safari")
            }
        }
        if PodcastAvailabilityService.shared.allowsCustomFeeds {
            Button {
                PodcastClipboard.copy(show.feedURL.absoluteString)
            } label: {
                Label("podcast_copy_feed_url", systemImage: "doc.on.doc")
            }
        }
        if store.isSubscribed(show.id) {
            Divider()
            Button(role: .destructive) {
                unsubscribeOrigin = .moreMenu
            } label: {
                Label("podcast_unsubscribe", systemImage: "minus.circle")
            }
        }
    }
}

/// 节目简介:排出来超过三行才给「展开」。按真实排版量,不按字数猜 ——
/// 中文七十来字就满三行,英文一百多字在宽屏上可能还不到。
private struct PodcastShowSummary: View {
    let text: String
    @Binding var isExpanded: Bool
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private static let collapsedLineLimit = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(isExpanded ? nil : Self.collapsedLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) { measurements }
            if isExpanded || fullHeight > collapsedHeight + 1 {
                Button(isExpanded ? "podcast_show_less" : "podcast_show_more") {
                    pmWithAnimation(.panel) { isExpanded.toggle() }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(ListeningSpace.podcast.tint)
            }
        }
    }

    /// 同宽排两份看不见的:限三行的和不限行的,一样高就是没被截。展开收起都不影响它们。
    private var measurements: some View {
        ZStack(alignment: .topLeading) {
            Text(text)
                .font(.subheadline)
                .lineLimit(Self.collapsedLineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { collapsedHeight = $0 }
            Text(text)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
        }
        .hidden()
        .accessibilityHidden(true)
    }
}

enum PodcastClipboard {
    @MainActor
    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// 一档节目自己的设置:单集顺序、新单集自动下载、跳过片头片尾、这档的下载。
struct PodcastShowSettingsView: View {
    let showID: String

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss
    /// 刚打开「仅保留最新一集」、这档节目又有较早单集的下载:问一次要不要现在删掉。
    @State private var asksToRemoveOlderDownloads = false
    @State private var showsAudioEffects = false
    private var store: PodcastStore { PodcastStore.shared }

    var body: some View {
        let _ = SpokenWordStore.shared.revision
        let _ = SpokenWordAudioEffectsPreferences.shared.revision
        Form {
            if let show = store.show(id: showID) {
                Section {
                    Picker("podcast_episode_order", selection: binding(\.episodeOrder, show: show)) {
                        Text(show.isSerial ? "podcast_order_auto_serial" : "podcast_order_auto_episodic").tag(PodcastEpisodeOrder?.none)
                        Text("podcast_order_newest").tag(PodcastEpisodeOrder?.some(.newestFirst))
                        Text("podcast_order_oldest").tag(PodcastEpisodeOrder?.some(.oldestFirst))
                    }
                    Toggle("podcast_auto_download", isOn: binding(\.autoDownloadsNewEpisodes, show: show))
                    Toggle("podcast_keep_only_latest_episode", isOn: keepOnlyLatestBinding(show: show))
                        .accessibilityIdentifier("podcast.show.keepOnlyLatest")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("podcast_auto_download_footer")
                        Text("podcast_keep_latest_footer")
                    }
                }
                Section {
                    let scopeID = PodcastPlaybackSong.bookID(for: show)
                    Button {
                        showsAudioEffects = true
                    } label: {
                        LabeledContent("spoken_word_speed_short") {
                            Text(audioEffectsSummary(forScopeID: scopeID))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.primary)
                }
                Section {
                    Picker("podcast_skip_intro", selection: binding(\.skipIntroSeconds, show: show)) {
                        ForEach(PodcastShowSettings.skipChoices, id: \.self) { seconds in
                            Text(secondsLabel(seconds)).tag(seconds)
                        }
                    }
                    Picker("podcast_skip_outro", selection: binding(\.skipOutroSeconds, show: show)) {
                        ForEach(PodcastShowSettings.skipChoices, id: \.self) { seconds in
                            Text(secondsLabel(seconds)).tag(seconds)
                        }
                    }
                } footer: {
                    Text("podcast_skip_footer")
                }
                let bytes = PodcastDownloadStore.shared.bytes(forShowID: show.id)
                if bytes > 0 {
                    Section {
                        LabeledContent("podcast_downloads_size", value: PodcastFormat.bytes(bytes))
                        Button("podcast_remove_show_downloads", role: .destructive) {
                            PodcastDownloadStore.shared.deleteAll(showID: show.id)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsAudioEffects) {
            if let show = store.show(id: showID) {
                SpokenWordAudioEffectsSheet(
                    targetBookID: PodcastPlaybackSong.bookID(for: show),
                    isPodcastContext: true
                )
                .presentationDetents([.medium, .large])
                #if os(macOS)
                .frame(minWidth: 380, minHeight: 420)
                #endif
            }
        }
        .alert("podcast_keep_latest_confirm_title", isPresented: $asksToRemoveOlderDownloads) {
            Button("podcast_keep_latest_confirm_remove", role: .destructive) {
                store.removeOlderDownloadsForKeepLatest(showID: showID)
            }
            Button("podcast_keep_latest_confirm_keep", role: .cancel) {}
        } message: {
            Text("podcast_keep_latest_confirm_message")
        }
        #if os(macOS)
        // Mac 弹框: 标题行 + 底栏「完成」; 弹框里导航标题不显示, 工具栏的「完成」是系统蓝。
        .macFormSheet(title: Text("podcast_show_settings"), systemImage: "slider.horizontal.3") {
            Button("done") { dismiss() }
                .buttonStyle(.macSheetPrimary)
                .keyboardShortcut(.defaultAction)
        }
        #else
        .navigationTitle("podcast_show_settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("done") { dismiss() }
            }
        }
        #endif
    }

    private func audioEffectsSummary(forScopeID scopeID: String) -> String {
        let rate = SpokenWordPlaybackRatePolicy.bookRate(
            stored: SpokenWordStore.shared.playbackRate(forBookID: scopeID),
            globalSpokenWordRate: player.playbackSettings.spokenWordPlaybackRate
        )
        var parts = [SpokenWordPlaybackRatePolicy.label(for: rate)]
        let override = SpokenWordAudioEffectsPreferences.shared.override(forScopeID: scopeID)
        let globalSmart = SpokenWordAudioEffectsPolicy.globalSmartSpeedLevel(
            enabled: player.playbackSettings.spokenWordSmartSpeedEnabled,
            preferredLevel: player.playbackSettings.spokenWordSmartSpeedLevel
        )
        let smartLevel = SpokenWordAudioEffectsPolicy.effectiveSmartSpeedLevel(
            space: .podcast,
            override: override,
            globalLevel: globalSmart
        )
        if smartLevel != .off {
            parts.append(smartLevel.localizedTitle)
        }
        let voiceBoost = SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
            space: .podcast,
            override: override,
            globalSpokenWordEnabled: player.playbackSettings.spokenWordVoiceBoostEnabled
        )
        if voiceBoost {
            parts.append(String(localized: "spoken_word_voice_boost"))
        }
        let gainDB = SpokenWordGainPolicy.effectiveGainDB(
            space: .podcast, override: override, globalGainDB: player.playbackSettings.spokenWordGainDB
        )
        if gainDB > 0 {
            parts.append(SpokenWordGainPolicy.title(forGainDB: gainDB))
        }
        return parts.joined(separator: " · ")
    }

    private func secondsLabel(_ seconds: Int) -> String {
        seconds == 0
            ? String(localized: "podcast_skip_off")
            : String(format: String(localized: "podcast_seconds_format %lld"), seconds)
    }

    /// 打开开关本身只清自动下载的旧集。这档节目若还有别的较早下载(手动下的、升级前下的),问一次要不要一起删;
    /// 不问就删会删掉用户特意留的,不问也不删则开关看起来没起作用。
    private func keepOnlyLatestBinding(show: PodcastShow) -> Binding<Bool> {
        let base = binding(\.keepOnlyLatestEpisode, show: show)
        return Binding(
            snapshot: base.wrappedValue,
            set: { isOn in
                base.wrappedValue = isOn
                if isOn, store.olderDownloadCountForKeepLatest(showID: showID) > 0 {
                    asksToRemoveOlderDownloads = true
                }
            }
        )
    }

    private func binding<Value: Sendable>(_ keyPath: WritableKeyPath<PodcastShowSettings, Value> & Sendable, show: PodcastShow) -> Binding<Value> {
        Binding(
            snapshot: store.show(id: showID)?.settings[keyPath: keyPath] ?? show.settings[keyPath: keyPath],
            set: { value in store.updateDefinition(showID) { $0.settings[keyPath: keyPath] = value } }
        )
    }
}

extension View {
    /// Mac 的窗口工具栏不放页面内容: 推进来的播客页自己画返回键(`PodcastInlineBackButton`), 系统的返回箭头要藏掉。
    /// 那颗键多半在列表的第一行里, 往下一滚就没了, 所以整页另外登记一份(见 `macDetailBack`)。
    /// `onBack` 同返回键的: 没给时退回上一页。其他平台原样返回。
    func podcastPushedPageChrome(onBack: (() -> Void)? = nil) -> some View {
        #if os(macOS)
        navigationBarBackButtonHidden(true).modifier(MacPodcastPageBack(onBack: onBack))
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct MacPodcastPageBack: ViewModifier {
    let onBack: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.macDetailBack { if let onBack { onBack() } else { dismiss() } }
    }
}
#endif
