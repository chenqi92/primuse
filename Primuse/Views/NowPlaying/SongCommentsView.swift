import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 会话状态

/// 单曲评论列表会话状态：管理排序、多源切换、分页、本地过滤与加载状态。
@MainActor
@Observable
final class SongCommentsSession {

    var sort: SongCommentSort = .hot
    /// `nil` 表示按配置顺序自动回退；非空表示用户手动锁定某一个评论服务。
    var selectedServerID: String?
    private(set) var phase: Phase = .idle
    private(set) var activeServer: CommentAPIServer?
    private(set) var totalCount: Int?
    private(set) var hotComments: [SongCommentItem] = []
    private(set) var comments: [SongCommentItem] = []
    private(set) var hasMore = false
    private(set) var isLoadingMore = false
    private(set) var loadMoreError: String?
    private(set) var toastMessage: String?

    @ObservationIgnored private let service: SongCommentService
    @ObservationIgnored private var nextPage = 2
    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private var loadedRequestSignature: RequestSignature?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var loadMoreTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private(set) var contentRevision: UInt = 0
    @ObservationIgnored private(set) var visibleSectionsComputeCount = 0
    @ObservationIgnored private var cachedVisibleSections: CachedVisibleSections?

    init(service: SongCommentService = .shared) {
        self.service = service
    }
}

extension SongCommentsSession {
    static let maxCachedComments = 500

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case empty
        case failed(String)
    }

    private struct RequestSignature: Equatable {
        let songID: String
        let serverID: String?
        let sort: SongCommentSort
        let storeRevision: UInt
    }

    private struct VisibleSectionsCacheKey: Equatable {
        let contentRevision: UInt
        let sort: SongCommentSort
        let moderation: SongCommentModeration
    }

    private struct CachedVisibleSections {
        let key: VisibleSectionsCacheKey
        let hot: [SongCommentItem]
        let regular: [SongCommentItem]
    }

    /// 供界面渲染的「精彩热评」与「全部评论」（实时应用本地隐藏与屏蔽规则，并按修订号缓存过滤去重结果）。
    func visibleSections(using moderation: SongCommentModerationStore) -> (hot: [SongCommentItem], regular: [SongCommentItem]) {
        let currentSort = sort
        let rawHot = hotComments
        let rawRegular = comments
        let currentModeration = moderation.moderation
        let key = VisibleSectionsCacheKey(
            contentRevision: contentRevision,
            sort: currentSort,
            moderation: currentModeration
        )
        if let cached = cachedVisibleSections, cached.key == key {
            return (cached.hot, cached.regular)
        }

        visibleSectionsComputeCount += 1
        let filteredHot = moderation.filter(rawHot)
        let filteredRegular = moderation.filter(rawRegular)
        let resolved: (hot: [SongCommentItem], regular: [SongCommentItem])
        if currentSort == .hot {
            if !filteredHot.isEmpty {
                let hotIDs = Set(filteredHot.map(\.id))
                let deduped = filteredRegular.filter { !hotIDs.contains($0.id) }
                resolved = (filteredHot, deduped)
            } else {
                resolved = ([], filteredRegular)
            }
        } else if !filteredRegular.isEmpty {
            resolved = ([], filteredRegular)
        } else {
            resolved = ([], filteredHot)
        }
        cachedVisibleSections = CachedVisibleSections(key: key, hot: resolved.hot, regular: resolved.regular)
        return resolved
    }

    func cancel() {
        fetchTask?.cancel()
        fetchTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) {
                self?.toastMessage = nil
            }
        }
    }

    /// 加载或刷新第一页评论。相同签名且非强制刷新时不重复请求。
    func load(
        query: SongCommentQuery?,
        store: CommentAPIServerStore,
        forceRefresh: Bool = false
    ) {
        guard let query else {
            cancel()
            resetContent(phase: .empty)
            loadedRequestSignature = nil
            return
        }
        let enabledServers = store.enabledServers
        guard !enabledServers.isEmpty else {
            cancel()
            resetContent(phase: .failed(String(localized: "comments_server_none")))
            loadedRequestSignature = nil
            return
        }
        if let selectedServerID, !enabledServers.contains(where: { $0.id == selectedServerID }) {
            self.selectedServerID = nil
        }

        let signature = RequestSignature(
            songID: query.songID,
            serverID: selectedServerID,
            sort: sort,
            storeRevision: store.revision
        )
        if !forceRefresh, signature == loadedRequestSignature, phase == .loaded || phase == .empty {
            return
        }

        fetchTask?.cancel()
        loadMoreTask?.cancel()
        isLoadingMore = false
        loadMoreError = nil

        let isSameSongSwitch = loadedRequestSignature?.songID == query.songID
        if !isSameSongSwitch || (hotComments.isEmpty && comments.isEmpty) {
            phase = .loading
            hotComments = []
            comments = []
            contentRevision &+= 1
            totalCount = nil
            hasMore = false
        } else {
            phase = .loading
        }

        let requestedSort = sort
        let preferredID = selectedServerID
        let targetService = service
        fetchTask = Task { [weak self] in
            do {
                let result = try await targetService.fetchFirstPage(
                    query: query,
                    servers: enabledServers,
                    preferredServerID: preferredID,
                    sort: requestedSort,
                    forceRefresh: forceRefresh
                )
                guard !Task.isCancelled, let self else { return }
                self.loadedRequestSignature = signature
                if let result {
                    self.activeServer = result.server
                    self.totalCount = result.page.total
                    self.hotComments = Array(result.page.hotComments.prefix(Self.maxCachedComments))
                    self.comments = Array(result.page.comments.prefix(Self.maxCachedComments))
                    self.contentRevision &+= 1
                    self.hasMore = result.page.hasMore && self.comments.count < Self.maxCachedComments
                    self.nextCursor = result.page.nextCursor
                    self.nextPage = 2
                    self.phase = result.page.isEmpty ? .empty : .loaded
                } else {
                    self.activeServer = enabledServers.first(where: { $0.id == preferredID }) ?? enabledServers.first
                    self.totalCount = 0
                    self.hotComments = []
                    self.comments = []
                    self.contentRevision &+= 1
                    self.hasMore = false
                    self.nextCursor = nil
                    self.nextPage = 2
                    self.phase = .empty
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.loadedRequestSignature = nil
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func loadMore(query: SongCommentQuery?) {
        guard hasMore, !isLoadingMore, let query, let server = activeServer else { return }
        if comments.count >= Self.maxCachedComments {
            hasMore = false
            return
        }
        isLoadingMore = true
        loadMoreError = nil
        let targetPage = nextPage
        let cursor = nextCursor
        let requestedSort = sort

        let targetService = service
        loadMoreTask?.cancel()
        loadMoreTask = Task { [weak self] in
            do {
                let page = try await targetService.fetchNextPage(
                    server: server,
                    query: query,
                    sort: requestedSort,
                    page: targetPage,
                    cursor: cursor
                )
                guard !Task.isCancelled, let self else { return }
                let remainingBudget = max(0, Self.maxCachedComments - self.comments.count)
                let existingIDs = Set(self.comments.map(\.id)).union(self.hotComments.map(\.id))
                let appended = Array(page.comments.filter { !existingIDs.contains($0.id) }.prefix(remainingBudget))
                if !appended.isEmpty {
                    self.comments.append(contentsOf: appended)
                    self.contentRevision &+= 1
                }
                if let total = page.total { self.totalCount = total }
                self.nextCursor = page.nextCursor
                self.nextPage = targetPage + 1
                self.hasMore = page.hasMore && !appended.isEmpty && self.comments.count < Self.maxCachedComments
                self.isLoadingMore = false
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.isLoadingMore = false
                self.loadMoreError = error.localizedDescription
            }
        }
    }

    /// 供单元测试验证有界分页与按修订号缓存过滤去重行为。
    func installSnapshotForTesting(
        hotComments: [SongCommentItem] = [],
        comments: [SongCommentItem] = [],
        hasMore: Bool = false
    ) {
        self.hotComments = Array(hotComments.prefix(Self.maxCachedComments))
        self.comments = Array(comments.prefix(Self.maxCachedComments))
        self.hasMore = hasMore && self.comments.count < Self.maxCachedComments
        self.phase = (self.hotComments.isEmpty && self.comments.isEmpty) ? .empty : .loaded
        self.contentRevision &+= 1
    }

    func appendNextPageForTesting(_ incoming: [SongCommentItem], serverHasMore: Bool) {
        let remainingBudget = max(0, Self.maxCachedComments - comments.count)
        let existingIDs = Set(comments.map(\.id)).union(hotComments.map(\.id))
        let appended = Array(incoming.filter { !existingIDs.contains($0.id) }.prefix(remainingBudget))
        if !appended.isEmpty {
            comments.append(contentsOf: appended)
            contentRevision &+= 1
        }
        hasMore = serverHasMore && !appended.isEmpty && comments.count < Self.maxCachedComments
    }

    private func resetContent(phase: Phase) {
        self.phase = phase
        activeServer = nil
        totalCount = nil
        hotComments = []
        comments = []
        contentRevision &+= 1
        hasMore = false
        isLoadingMore = false
        loadMoreError = nil
        nextPage = 2
        nextCursor = nil
    }
}

// MARK: - 底部弹框 / Mac 面板入口

/// 音乐播放页点「查看评论」弹出的底部弹框（iOS 半屏/全屏可拖拽 Sheet；macOS 独立样式弹窗）。
struct SongCommentsSheet: View {
    let song: Song?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var session: SongCommentsSession
    @State private var serverStore: CommentAPIServerStore
    @State private var moderationStore: SongCommentModerationStore
    @AppStorage(LibraryReviewPreferences.enabledKey) private var ownCommentsEnabled = false
    @State private var pendingSettingID: String?
    #if !os(macOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    init(
        song: Song?,
        service: SongCommentService = .shared,
        serverStore: CommentAPIServerStore = .shared,
        moderationStore: SongCommentModerationStore = .shared
    ) {
        self.song = song
        _session = State(initialValue: SongCommentsSession(service: service))
        _serverStore = State(initialValue: serverStore)
        _moderationStore = State(initialValue: moderationStore)
    }

    private var query: SongCommentQuery? {
        song.map(SongCommentQuery.init(song:))
    }

    var body: some View {
        #if os(macOS)
        macSheetBody
        #else
        iosSheetBody
        #endif
    }

    #if !os(macOS)
    private var iosSheetBody: some View {
        // 按弹框此刻的宽度排:同一次布局里就定下一栏还是两栏,弹出来时不先排一栏再跳成两栏。
        GeometryReader { proxy in
            let width = Double(proxy.size.width)
            if SongCommentsPresentationPolicy.usesTwoColumns(width: width, isCompactHeight: verticalSizeClass == .compact) {
                wideSheetBody(width: width)
            } else {
                VStack(spacing: 0) {
                    sheetSongHeader(showsClose: true)
                    toolbar
                    Divider()
                        .opacity(0.45)
                    streamBody(column: .single)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = session.toastMessage {
                SongCommentsToastPill(message: toast)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task(id: loadTaskKey) {
            session.load(query: query, store: serverStore)
        }
        .onDisappear(perform: disappear)
    }

    /// 够宽时(iPhone Duo 内屏、iPad)排成两栏,不再一窄条评论、右边空着:左栏是歌曲、我的评论和热评,
    /// 右栏是全部评论和翻页。
    private func wideSheetBody(width: Double) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                sheetSongHeader(showsClose: false)
                toolbar
                Divider()
                    .opacity(0.45)
                streamBody(column: .leading)
            }
            .frame(width: SongCommentsPresentationPolicy.leadingColumnWidth(totalWidth: width))

            Divider()
                .opacity(0.45)

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    if serverStore.hasEnabledServers {
                        Image(systemName: "text.bubble")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Text("comments_section_all")
                            .font(.subheadline.weight(.semibold))
                    }
                    Spacer(minLength: 8)
                    closeButton
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 8)
                streamBody(column: .trailing)
            }
        }
    }

    private func sheetSongHeader(showsClose: Bool) -> some View {
        HStack(spacing: 12) {
            if let song {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 40,
                    cornerRadius: 9,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.16), radius: 5, y: 2)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("comments_title")
                        .font(.headline.weight(.semibold))
                    if let count = displayHeaderCount {
                        Text(verbatim: count)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.primary.opacity(0.08), in: Capsule())
                    }
                }
                if let song {
                    Text(verbatim: songSubtitle(song))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsClose {
                closeButton
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(.primary.opacity(0.08), in: Circle())
                .contentShape(Circle().inset(by: -6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("close"))
    }
    #endif

    #if os(macOS)
    private var macSheetBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let song {
                    CachedArtworkView(
                        coverRef: song.coverArtFileName,
                        songID: song.id,
                        size: 38,
                        cornerRadius: 8,
                        sourceID: song.sourceID,
                        filePath: song.filePath,
                        fileFormat: song.fileFormat
                    )
                    .frame(width: 38, height: 38)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("comments_title")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(PMColor.text)
                        if let count = displayHeaderCount {
                            Text(verbatim: count)
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(PMColor.textMuted)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(PMColor.bgElev, in: Capsule())
                        }
                    }
                    if let song {
                        Text(verbatim: songSubtitle(song))
                            .font(.system(size: 12))
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if serverStore.hasEnabledServers {
                    Button {
                        session.load(query: query, store: serverStore, forceRefresh: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(PMColor.textMuted)
                            .frame(width: 28, height: 28)
                            .background(PMColor.bgElev, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(Text("comments_refresh"))
                    .disabled(session.phase == .loading)
                }

                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(PMColor.textMuted)
                        .frame(width: 26, height: 26)
                        .background(PMColor.bgElev, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(Text("close"))
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 12)

            toolbar

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            streamBody(column: .single)
        }
        .overlay(alignment: .bottom) {
            if let toast = session.toastMessage {
                SongCommentsToastPill(message: toast)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 540, idealHeight: 640)
        .background(PMColor.bg)
        .task(id: loadTaskKey) {
            session.load(query: query, store: serverStore)
        }
        .onDisappear(perform: disappear)
    }
    #endif

    /// 排序与多源切换。没配评论服务、只看自己的评论时不显示。
    @ViewBuilder
    private var toolbar: some View {
        if serverStore.hasEnabledServers {
            SongCommentsToolbarBar(
                session: session,
                servers: serverStore.enabledServers,
                appearance: nil,
                onSelectSort: { sort in
                    session.sort = sort
                    session.load(query: query, store: serverStore)
                },
                onSelectServer: { serverID in
                    session.selectedServerID = serverID
                    session.load(query: query, store: serverStore, forceRefresh: true)
                },
                onManageServers: {
                    pendingSettingID = SongCommentsEntry.serviceSettingID
                    dismiss()
                }
            )
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    private func streamBody(column: SongCommentsColumn) -> some View {
        SongCommentsStreamBody(
            song: song,
            query: query,
            session: session,
            serverStore: serverStore,
            moderationStore: moderationStore,
            appearance: nil,
            isCarousel: false,
            showsMine: ownCommentsEnabled,
            onOpenServiceSettings: {
                pendingSettingID = SongCommentsEntry.serviceSettingID
                dismiss()
            },
            column: column
        )
    }

    private func disappear() {
        session.cancel()
        // 「添加评论服务」:弹框收起之后再跳设置,不然设置页被弹框挡在后面。
        guard let id = pendingSettingID else { return }
        pendingSettingID = nil
        SettingsNavigation.shared.open(id)
    }

    private var loadTaskKey: String {
        "\(song?.id ?? "")|\(serverStore.revision)"
    }

    private var displayHeaderCount: String? {
        guard let total = session.totalCount, total > 0 else { return nil }
        return CommentAPIServerPolicy.compactLikeCount(total)
    }

    private func songSubtitle(_ song: Song) -> String {
        if let artist = song.artistName, !artist.isEmpty {
            return "\(song.title) · \(artist)"
        }
        return song.title
    }
}

extension View {
    /// 播放页弹出评论页的样子:iPhone 半屏起、可拉满;常规宽度的画布(iPad、iPhone Duo 内屏)用整页大小的弹框,
    /// 够宽时里面排成两栏(`SongCommentsPresentationPolicy.usesTwoColumns`)。
    func songCommentsPresentation() -> some View {
        #if os(iOS)
        presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
            .presentationSizing(.page)
            .playerPresentationColorScheme()
        #else
        playerPresentationColorScheme()
        #endif
    }
}

// MARK: - iOS 播放页转轮「评论」面

#if os(iOS)
/// 转轮的「评论」一面：与底部弹框共享同一套评论会话与卡片排版，融入转轮玻璃底与 120Hz 手势防误触。
/// 停稳（`context.isSettled`）才发起网络请求，滑动预览期间保持轻盈零掉帧。
struct NowPlayingCarouselCommentsFace: View {
    let context: NowPlayingCarouselFaceContext
    let appearance: NowPlayingAppearance
    let songOverride: Song?

    @Environment(AudioPlayerService.self) private var player
    @State private var session: SongCommentsSession
    @State private var serverStore: CommentAPIServerStore
    @State private var moderationStore: SongCommentModerationStore
    @AppStorage(LibraryReviewPreferences.enabledKey) private var ownCommentsEnabled = false

    init(
        context: NowPlayingCarouselFaceContext,
        appearance: NowPlayingAppearance,
        songOverride: Song? = nil,
        service: SongCommentService = .shared,
        serverStore: CommentAPIServerStore = .shared,
        moderationStore: SongCommentModerationStore = .shared
    ) {
        self.context = context
        self.appearance = appearance
        self.songOverride = songOverride
        _session = State(initialValue: SongCommentsSession(service: service))
        _serverStore = State(initialValue: serverStore)
        _moderationStore = State(initialValue: moderationStore)
    }

    private var currentSong: Song? { songOverride ?? player.currentSong }
    private var query: SongCommentQuery? { currentSong.map(SongCommentQuery.init(song:)) }

    var body: some View {
        if currentSong == nil {
            NowPlayingCarouselEmptyNote(
                symbol: "bubble.left.and.text.bubble.right",
                title: "player_carousel_nothing_playing",
                message: nil,
                appearance: appearance
            )
            .frame(maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if serverStore.hasEnabledServers {
                    toolbar
                }
                SongCommentsStreamBody(
                    song: currentSong,
                    query: query,
                    session: session,
                    serverStore: serverStore,
                    moderationStore: moderationStore,
                    appearance: appearance,
                    isCarousel: true,
                    showsMine: ownCommentsEnabled,
                    onOpenServiceSettings: { SettingsNavigation.shared.open(SongCommentsEntry.serviceSettingID) }
                )
            }
            .overlay(alignment: .bottom) {
                if let toast = session.toastMessage {
                    SongCommentsToastPill(message: toast)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .task(id: "\(currentSong?.id ?? "")|\(context.isSettled)|\(serverStore.revision)") {
                guard context.isSettled else { return }
                session.load(query: query, store: serverStore)
            }
            .onDisappear { session.cancel() }
        }
    }

    /// 排序、多源切换和条数。
    private var toolbar: some View {
        HStack(spacing: 10) {
            SongCommentsToolbarBar(
                session: session,
                servers: serverStore.enabledServers,
                appearance: appearance,
                onSelectSort: { sort in
                    session.sort = sort
                    session.load(query: query, store: serverStore)
                },
                onSelectServer: { serverID in
                    session.selectedServerID = serverID
                    session.load(query: query, store: serverStore, forceRefresh: true)
                },
                onManageServers: { SettingsNavigation.shared.open(SongCommentsEntry.serviceSettingID) }
            )

            if let total = session.totalCount, total > 0 {
                Text(verbatim: CommentAPIServerPolicy.compactLikeCount(total))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(appearance.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(appearance.primary.opacity(0.10), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
}
#endif
