#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

/// Right-pane container. Owns its own NavigationStack so drilling into
/// AlbumDetail / ArtistDetail / PlaylistDetail still works inside the
/// macOS split view. Stack resets whenever sidebar selection changes.
struct MacDetailContainer: View {
    let route: MacRoute
    let homeModel: MacHomeView.Model
    let listeningStatsModel: ListeningStatsScreen.Model
    @Binding var searchText: String
    @Binding var songLocationRequest: SongLibraryLocationRequest?
    @Binding var spokenWordBookRequest: String?
    let onShowSongInLibrary: (Song) -> Void
    let onOpenLibrarySongs: () -> Void
    var onOpenSources: (() -> Void)? = nil
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var path = NavigationPath()
    @State private var albumDrill = MacFluentAlbumDrillCoordinator()
    @State private var isPoppingDetail = false
    @State private var rootRevealToken = 0
    @State private var popTask: Task<Void, Never>?

    var body: some View {
        MacFluentAlbumDrillHost(
            coordinator: albumDrill,
            onEscapeBack: closeFluentAlbum
        ) {
            NavigationStack(path: $path) {
                content
                    // 这一项还读整库数组时:歌曲模型不在内存里就显示加载、替它占用模型(6c 单元 4 U2b)。
                    .macLibraryPage(route.pageKind)
                    .modifier(MacFluentRootRevealModifier(trigger: rootRevealToken))
                    #if DEBUG
                    .onAppear {
                        MacRouteTiming.mark("appear")
                    }
                    #endif
                    .navigationBarBackButtonHidden(true)
                    // 压栈与退栈统一走 Fluent 钻取过渡,不再对整棵 content 子树抹除事务动画。
                    .navigationDestination(for: Album.self) { album in
                        fluentStackDestination {
                            AlbumDetailView(album: album, onMacInlineBack: popDetail)
                                .macLibraryPage(.albumDetail)
                        }
                    }
                    .navigationDestination(for: Artist.self) { artist in
                        fluentStackDestination {
                            ArtistDetailView(artist: artist, onMacInlineBack: popDetail)
                                .macLibraryPage(.artistDetail)
                        }
                    }
                    .navigationDestination(for: Playlist.self) { playlist in
                        fluentStackDestination {
                            PlaylistDetailView(playlist: playlist, onMacInlineBack: popDetail)
                                .macLibraryPage(.playlistDetail)
                        }
                    }
                    .navigationDestination(for: MacSearchCollectionDestination.self) { destination in
                        fluentStackDestination {
                            SearchCollectionDetailView(result: destination.result, onMacInlineBack: popDetail)
                                .macLibraryPage(.searchCollection)
                        }
                    }
                    .navigationDestination(for: AppleMusicCatalogArtistHit.self) { artist in
                        fluentStackDestination {
                            AppleMusicCatalogArtistView(artist: artist, onMacInlineBack: popDetail)
                                .macLibraryPage(.appleMusicArtist)
                        }
                    }
                    .navigationDestination(for: MacSpokenWordBookDestination.self) { destination in
                        fluentStackDestination {
                            SpokenWordBookDetailView(bookID: destination.bookID, onMacInlineBack: popDetail)
                                .macLibraryPage(.spokenWordBook)
                        }
                    }
                    .navigationDestination(for: SmartPlaylist.self) { smart in
                        fluentStackDestination {
                            SmartPlaylistDetailView(
                                smartPlaylistID: smart.id,
                                onMacInlineBack: popDetail
                            )
                            .macLibraryPage(.smartPlaylistDetail)
                        }
                    }
            }
            .environment(\.macFluentAlbumDrill, albumDrill)
        } detail: { album in
            AlbumDetailView(album: album, onMacInlineBack: closeFluentAlbum)
                .macLibraryPage(.albumDetail)
        }
        .environment(\.macFolderShowInLibrary) { song in
            onShowSongInLibrary(song)
        }
        .onAppear { consumeSpokenWordBookRequest() }
        .onDisappear {
            popTask?.cancel()
            albumDrill.cancelTasks()
        }
        .onChange(of: spokenWordBookRequest) { _, _ in consumeSpokenWordBookRequest() }
        .onChange(of: library.visibleSongCollectionRevision) { _, _ in
            guard let id = albumDrill.activeAlbum?.id else { return }
            albumDrill.syncResolvedAlbum(library.visibleAlbum(id: id))
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseRevealSearchResults)) { _ in
            // 标题栏里接着搜: 从结果点进去的专辑 / 艺人 / 歌单还压着时退回结果页。
            guard case .search = route else { return }
            albumDrill.resetImmediately()
            clearDetailPath()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseSelectPlaylists)) { _ in
            // 删除当前歌单后跳「歌单」总览。若这张歌单是 push 进来的 (从总览点入),
            // 详情栈里可能还压着它的空详情 — 这里主动清栈。
            albumDrill.resetImmediately()
            clearDetailPath()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenAlbum)) { note in
            guard let album = note.object as? Album else { return }
            if !AppleMusicCatalogAlbumIdentity.isCatalogAlbum(album.id) {
                albumDrill.open(
                    album,
                    sourceCornerRadius: Double(PMRadius.m),
                    reduceMotion: reduceMotion,
                    library: library
                )
                return
            }
            albumDrill.resetImmediately()
            pushAlbum(album)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenArtist)) { note in
            guard let artist = note.object as? Artist else { return }
            albumDrill.resetImmediately()
            if case .section(.artists) = route {
                clearDetailPath()
                return
            }
            pushArtist(artist)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenPlaylist)) { note in
            albumDrill.resetImmediately()
            popTask?.cancel()
            isPoppingDetail = false
            var transaction = Transaction()
            transaction.disablesAnimations = true
            if let playlist = note.object as? Playlist {
                withTransaction(transaction) { path.append(playlist) }
            } else if let playlist = note.object as? SmartPlaylist {
                withTransaction(transaction) { path.append(playlist) }
            }
        }
    }

    private func closeFluentAlbum() {
        albumDrill.close(reduceMotion: reduceMotion, library: library)
    }

    @ViewBuilder
    private func fluentStackDestination<Destination: View>(
        @ViewBuilder _ destination: () -> Destination
    ) -> some View {
        destination()
            .navigationBarBackButtonHidden(true)
            .modifier(MacFluentStackDetailModifier(isExiting: isPoppingDetail))
            .onExitCommand { popDetail() }
    }

    @ViewBuilder
    private var content: some View {
        // 这一栏的页面都不设 navigationTitle: 它会变成窗口标题, 每换一页 AppKit 就重排一次
        // 标题栏, 把红绿灯挪回系统默认的高度再被我们摆回来, 看着就是闪一下。窗口标题一直是
        // App 名, 页面名在页面自己的页头里。
        switch route {
        case .home:
            MacHomeView(model: homeModel, openLibrarySongs: onOpenLibrarySongs)
        case .stats:
            ListeningStatsScreen(model: listeningStatsModel)
        case .sources:
            MacSourcesView()
        case .search:
            SearchView(searchText: $searchText, onShowInLibrary: onShowSongInLibrary)
        case .section(let section):
            switch section {
            case .favorites:
                // 直接放在这一栏的栈里: 套一层 LibraryView 就多一个嵌套的导航栈, 从收藏点进去的
                // 专辑、艺人、歌单落在里层栈, 拿不到下面登记的、带返回键的详情页。
                FavoriteCollectionView()
            case .folders:
                HomeFolderManagementView()
            case .statistics:
                ListeningStatsScreen(model: listeningStatsModel)
            case .releaseDate:
                ReleaseDatePage()
            case .recommendations:
                AIRecommendationLibraryView()
            case .songs:
                SongListView(locationRequest: $songLocationRequest)
            case .spokenWord:
                SpokenWordLibraryView()
            case .albums:
                AlbumGridView()
            case .artists:
                ArtistListView()
            case .genres:
                GenreLibraryView()
            case .playlists:
                PlaylistListView()
            case .radio:
                MacRadioStationsView()
            case .podcasts:
                PodcastLibraryView()
            case .ambient:
                AmbientSoundsView()
            case .musicVideos:
                MusicVideoLibraryView()
            }
        case .liked:
            PlaylistDetailView(
                playlist: library.playlists.first(where: { $0.id == MusicLibrary.likedSongsPlaylistID })
                    ?? Playlist(id: MusicLibrary.likedSongsPlaylistID, name: String(localized: "playlist_liked_name"))
            )
        case .playlist(let playlist):
            PlaylistDetailView(playlist: playlist)
        case .smartPlaylist(let smart):
            SmartPlaylistDetailView(smartPlaylistID: smart.id)
        case .source(let id):
            MacSourceDetailView(sourceID: id, onOpenSources: onOpenSources)
        }
    }

    private func pushAlbum(_ album: Album) {
        popTask?.cancel()
        isPoppingDetail = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path.append(album)
        }
    }

    private func pushArtist(_ artist: Artist) {
        popTask?.cancel()
        isPoppingDetail = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path.append(artist)
        }
    }

    private func popDetail() {
        guard !path.isEmpty, !isPoppingDetail else { return }
        popTask?.cancel()
        isPoppingDetail = true
        let exitDelayMS = reduceMotion ? 130 : 170
        popTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(exitDelayMS))
            guard !Task.isCancelled, !path.isEmpty else {
                isPoppingDetail = false
                return
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                path.removeLast()
                isPoppingDetail = false
            }
            if path.isEmpty {
                rootRevealToken &+= 1
            }
        }
    }

    /// 播放页「转到这本书」: 只在「有声」一栏取走请求, 书压在书架上面。
    private func consumeSpokenWordBookRequest() {
        guard let bookID = spokenWordBookRequest,
              case .section(.spokenWord) = route else { return }
        spokenWordBookRequest = nil
        popTask?.cancel()
        isPoppingDetail = false
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path = NavigationPath()
            path.append(MacSpokenWordBookDestination(bookID: bookID))
        }
    }

    private func clearDetailPath() {
        popTask?.cancel()
        isPoppingDetail = false
        guard !path.isEmpty else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path = NavigationPath()
        }
    }
}

/// Per-source detail host on macOS. Distinguishes disabled sources and
/// unauthorized Apple Music from an empty active source so users never see a
/// misleading "Add a music source to get started" prompt.
private struct MacSourceDetailView: View {
    let sourceID: String
    var onOpenSources: (() -> Void)? = nil

    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(AppleMusicService.self) private var appleMusic
    @Environment(AppleMusicLibraryService.self) private var appleMusicLibrary
    @Environment(\.scenePhase) private var scenePhase

    private var source: MusicSource? {
        sourcesStore.source(id: sourceID)
    }

    var body: some View {
        Group {
            if let source, !source.isEnabled {
                VStack(spacing: 12) {
                    EmptyStateView(
                        // 源名是用户起的: 用插值传进去(键是 "%@"), 不拿它当本地化键去查。
                        titleKey: "\(source.name)",
                        descriptionKey: "source_disabled_empty_desc",
                        systemImage: "eye.slash",
                        actionLabel: "source_enable_on_this_device",
                        action: {
                            sourcesStore.setEnabledOnThisDevice(source.id, true)
                        }
                    )
                    manageSourcesButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PMColor.bg.ignoresSafeArea())
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sourceDetail.disabled")
            } else if let source, source.type == .appleMusic, appleMusic.authState != .authorized {
                VStack(spacing: 12) {
                    unauthorizedAppleMusicView(source)
                    manageSourcesButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PMColor.bg.ignoresSafeArea())
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sourceDetail.appleMusicUnauthorized")
                .onAppear { appleMusic.refreshAuthorizationStatus() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { appleMusic.refreshAuthorizationStatus() }
                }
            } else {
                SongListView(sourceID: sourceID, onOpenSources: onOpenSources)
            }
        }
    }

    /// 换到「音乐源」那一页由窗口来做; 没接上时不显示这颗键。
    @ViewBuilder
    private var manageSourcesButton: some View {
        if let onOpenSources {
            Button(action: onOpenSources) {
                Text("sources_manage_action")
                    .fontWeight(.medium)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
            .clipShape(Capsule())
        }
    }

    private func unauthorizedAppleMusicView(_ source: MusicSource) -> some View {
        let needsSystemSettings = appleMusic.authState == .denied || appleMusic.authState == .restricted
        return EmptyStateView(
            titleKey: "\(source.name)",
            descriptionKey: needsSystemSettings ? "apple_music_notice_denied" : "apple_music_library_not_authorized",
            systemImage: "music.note.list",
            actionLabel: needsSystemSettings ? "open_system_settings" : "settings_apple_music_connect",
            action: {
                if needsSystemSettings {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Media") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    // 授权成功后接着同步一次, 和其它「连接 Apple Music」入口一样; 不同步的话换过去的列表是空的。
                    Task {
                        await appleMusic.requestAuthorization()
                        if appleMusic.authState == .authorized { appleMusicLibrary.sync() }
                    }
                }
            }
        )
    }
}

/// 详情栈里的一本有声书。单独一个类型, 免得和别处以 String 压栈的目的地撞上。
struct MacSpokenWordBookDestination: Hashable {
    let bookID: String
}

/// 搜索结果里点进去的歌单 / 文件夹。压进 path 才能被返回键和「接着搜」退掉;
/// 按目标比较, 免得比对路径时把整个文件夹的歌曲 id 过一遍。
struct MacSearchCollectionDestination: Hashable {
    let result: SearchCollectionResult

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.result.id == rhs.result.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(result.id)
    }
}

// MARK: - Windows Fluent 2 连贯封面飞行与钻取协调器（120Hz 实时时钟驱动）

/// 任意专辑入口 ↔ 专辑详情的 Fluent 2 连贯封面飞行状态协调器。
@MainActor
@Observable
final class MacFluentAlbumDrillCoordinator {
    var state = FluentDrillTransitionPolicy.State()
    var activeAlbum: Album?
    var flyingImage: NSImage?
    var transitionStartedAt: TimeInterval = 0
    var transitionDuration: TimeInterval = 0
    var transitionReduceMotion = false
    var viewportSize = FluentDrillTransitionPolicy.Size(width: 0, height: 0)
    @ObservationIgnored var completionTask: Task<Void, Never>?
    @ObservationIgnored let registry = MacFluentCoverRegistry()

    init() {}
}

extension MacFluentAlbumDrillCoordinator {
    var isShowingDetail: Bool {
        activeAlbum != nil && state.isShowingDetail
    }

    func isCoverFlightActive(reduceMotion: Bool) -> Bool {
        guard activeAlbum != nil, state.isTransitioning else { return false }
        return FluentDrillTransitionPolicy.shouldFlyCover(
            source: state.activeFlightFromRect,
            destination: state.activeFlightToRect,
            viewport: viewportSize,
            reduceMotion: reduceMotion
        )
    }

    func hiddenCoverID(reduceMotion: Bool) -> String? {
        guard let id = state.flightID,
              state.shouldHideArtwork(id: id, viewport: viewportSize, reduceMotion: reduceMotion) else {
            return nil
        }
        return id
    }

    func rawProgress(at timestamp: TimeInterval) -> Double {
        guard state.isTransitioning else {
            return state.phase == .presented ? 1 : 0
        }
        guard transitionDuration > 0 else { return 1 }
        return min(max((timestamp - transitionStartedAt) / transitionDuration, 0), 1)
    }

    func coverFrame(at timestamp: TimeInterval) -> FluentDrillTransitionPolicy.CoverFrame? {
        guard state.isTransitioning,
              let fromRect = state.activeFlightFromRect,
              let toRect = state.activeFlightToRect else { return nil }
        let raw = rawProgress(at: timestamp)
        let eased = state.phase == .entering
            ? FluentDrillTransitionPolicy.enterEase(raw)
            : FluentDrillTransitionPolicy.exitEase(raw)
        return FluentDrillTransitionPolicy.coverFrame(
            from: fromRect,
            to: toRect,
            fromCornerRadius: state.activeFlightFromRadius,
            toCornerRadius: state.activeFlightToRadius,
            progress: eased
        )
    }

    func open(
        _ album: Album,
        sourceCornerRadius: Double = Double(PMRadius.m),
        reduceMotion: Bool,
        library: MusicLibrary
    ) {
        cancelTasks()
        let sourceRect = registry.rect(forSource: album.id)
        let now = Date().timeIntervalSinceReferenceDate
        let duration = reduceMotion
            ? FluentDrillTransitionPolicy.reducedMotionDuration
            : FluentDrillTransitionPolicy.enterDuration

        viewportSize = registry.viewportSize()
        flyingImage = MacFluentCoverSnapshot.resolve(album: album, library: library)
        activeAlbum = album
        transitionReduceMotion = reduceMotion
        transitionDuration = duration
        transitionStartedAt = now

        let generation = state.beginEnter(
            id: album.id,
            sourceRect: sourceRect,
            destinationRect: Self.predictedAlbumHeaderRect,
            sourceCornerRadius: sourceCornerRadius,
            destinationCornerRadius: Double(PMRadius.l)
        )

        registry.onDestinationLayout = { [weak self] id in
            guard let self, id == album.id, self.state.generation == generation else { return }
            DispatchQueue.main.async {
                guard self.state.generation == generation,
                      let measured = self.registry.rect(forDestination: id) else { return }
                self.viewportSize = self.registry.viewportSize()
                self.state.updateDestinationRect(measured, for: id)
            }
        }

        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration + 0.02))
            guard let self, !Task.isCancelled else { return }
            self.registry.onDestinationLayout = nil
            self.state.completeEnter(generation: generation)
        }
    }

    func close(
        sourceCornerRadius: Double? = nil,
        reduceMotion: Bool,
        library: MusicLibrary
    ) {
        guard let album = activeAlbum else { return }
        let now = Date().timeIntervalSinceReferenceDate
        let wasEntering = state.phase == .entering
        let liveCover = wasEntering ? coverFrame(at: now) : nil
        let priorProgress = wasEntering ? rawProgress(at: now) : 1

        cancelTasks()
        viewportSize = registry.viewportSize()
        let invalidRect = FluentDrillTransitionPolicy.Rect(x: 0, y: 0, width: 0, height: 0)
        let liveSource = wasEntering ? nil : (registry.rect(forSource: album.id) ?? invalidRect)
        let liveDestination = wasEntering ? nil : (registry.rect(forDestination: album.id) ?? invalidRect)

        guard let exit = state.beginExit(
            fromCurrentCoverRect: liveCover?.rect,
            fromCurrentCornerRadius: liveCover?.cornerRadius,
            sourceRect: liveSource,
            destinationRect: liveDestination,
            sourceCornerRadius: sourceCornerRadius,
            destinationCornerRadius: Double(PMRadius.l)
        ) else { return }

        if flyingImage == nil {
            flyingImage = MacFluentCoverSnapshot.resolve(album: album, library: library)
        }
        let baseDuration = reduceMotion
            ? FluentDrillTransitionPolicy.reducedMotionDuration
            : FluentDrillTransitionPolicy.exitDuration
        let duration = wasEntering
            ? max(0.16, baseDuration * max(0.40, priorProgress))
            : baseDuration

        transitionReduceMotion = reduceMotion
        transitionDuration = duration
        transitionStartedAt = now

        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration + 0.02))
            guard let self, !Task.isCancelled else { return }
            if self.state.completeExit(generation: exit.generation) {
                self.activeAlbum = nil
                self.flyingImage = nil
            }
        }
    }

    func syncResolvedAlbum(_ resolved: Album?) {
        guard activeAlbum != nil else { return }
        if let resolved {
            if resolved != activeAlbum { activeAlbum = resolved }
        } else if state.phase != .exiting {
            resetImmediately()
        }
    }

    func resetImmediately() {
        cancelTasks()
        state.reset()
        activeAlbum = nil
        flyingImage = nil
    }

    func cancelTasks() {
        registry.onDestinationLayout = nil
        completionTask?.cancel()
        completionTask = nil
    }

    /// MacLibraryHeader（`artworkBackdrop == true`）默认首屏封面落点预估；布局就绪后由实测坐标平滑校准。
    private static let predictedAlbumHeaderRect = FluentDrillTransitionPolicy.Rect(
        x: 36, y: 20, width: 196, height: 196
    )
}

/// 专辑总览与详情的 Fluent 2 钻取宿主：TimelineView 120Hz 同步时钟驱动，零跳延迟起飞、零过冲落位。
struct MacFluentAlbumDrillHost<Overview: View, Detail: View>: View {
    let coordinator: MacFluentAlbumDrillCoordinator
    let onEscapeBack: () -> Void
    @ViewBuilder let overview: () -> Overview
    @ViewBuilder let detail: (Album) -> Detail
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: !coordinator.state.isTransitioning)) { context in
            content(at: context.date.timeIntervalSinceReferenceDate)
        }
    }

    @ViewBuilder
    private func content(at timestamp: TimeInterval) -> some View {
        let phase = coordinator.state.phase
        let isShowing = coordinator.isShowingDetail
        let hasFlight = coordinator.isCoverFlightActive(reduceMotion: reduceMotion)
        let raw = coordinator.rawProgress(at: timestamp)
        let layer = resolvedLayerFrame(phase: phase, rawProgress: raw, hasCoverFlight: hasFlight)
        let anchor = FluentDrillTransitionPolicy.overviewAnchor(
            source: coordinator.state.sourceRect,
            viewport: coordinator.viewportSize
        )
        let continuum = MacFluentContinuumState(
            headerOpacity: layer.detailHeaderOpacity,
            headerOffsetX: layer.detailHeaderOffsetX,
            contentOpacity: layer.detailContentOpacity,
            contentOffsetY: layer.detailContentOffsetY
        )

        ZStack {
            overview()
                .scaleEffect(layer.overviewScale, anchor: UnitPoint(x: anchor.x, y: anchor.y))
                .opacity(layer.overviewOpacity)
                .clipped()
                .disabled(isShowing)
                .allowsHitTesting(!isShowing)
                .accessibilityHidden(isShowing)

            if let album = coordinator.activeAlbum {
                detail(album)
                    .id(album.id)
                    .environment(\.macFluentContinuum, continuum)
                    .opacity(layer.detailBackdropOpacity)
                    .allowsHitTesting(phase == .presented)
                    .onExitCommand(perform: onEscapeBack)
                    .zIndex(1)
            }

            if hasFlight,
               let album = coordinator.activeAlbum,
               let frame = coordinator.coverFrame(at: timestamp) {
                MacFluentFlyingCoverView(
                    album: album,
                    image: coordinator.flyingImage,
                    frame: frame
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .zIndex(2)
            }
        }
        .background {
            MacFluentCanvasProbe(registry: coordinator.registry)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .environment(\.macFluentCoverRegistry, coordinator.registry)
        .environment(\.macFluentHiddenCoverID, coordinator.hiddenCoverID(reduceMotion: reduceMotion))
    }

    private func resolvedLayerFrame(
        phase: FluentDrillTransitionPolicy.Phase,
        rawProgress: Double,
        hasCoverFlight: Bool
    ) -> FluentDrillTransitionPolicy.LayerFrame {
        switch phase {
        case .idle:
            return FluentDrillTransitionPolicy.layerFrame(
                direction: .drillOut, progress: 1, hasCoverFlight: false, reduceMotion: true
            )
        case .presented:
            return FluentDrillTransitionPolicy.layerFrame(
                direction: .drillIn, progress: 1, hasCoverFlight: false, reduceMotion: true
            )
        case .entering:
            return FluentDrillTransitionPolicy.layerFrame(
                direction: .drillIn, progress: rawProgress,
                hasCoverFlight: hasCoverFlight, reduceMotion: reduceMotion
            )
        case .exiting:
            return FluentDrillTransitionPolicy.layerFrame(
                direction: .drillOut, progress: rawProgress,
                hasCoverFlight: hasCoverFlight, reduceMotion: reduceMotion
            )
        }
    }
}

private struct MacFluentFlyingCoverView: View {
    let album: Album
    let image: NSImage?
    let frame: FluentDrillTransitionPolicy.CoverFrame

    var body: some View {
        let width = CGFloat(frame.rect.width)
        let height = CGFloat(frame.rect.height)
        let radius = CGFloat(frame.cornerRadius)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .clipShape(shape)
            } else {
                let side = max(width, height, 1)
                AlbumArtworkView(
                    album: album,
                    size: side,
                    cornerRadius: radius,
                    presentationRole: .staticFirstFrame,
                    isAnimationVisible: false
                )
                .frame(width: width, height: height)
                .clipShape(shape)
            }
        }
        .overlay {
            if frame.borderHighlightOpacity > 0.005 {
                shape.strokeBorder(.white.opacity(frame.borderHighlightOpacity), lineWidth: 1)
            }
        }
        .shadow(
            color: .black.opacity(frame.shadowOpacity),
            radius: CGFloat(frame.shadowRadius),
            y: CGFloat(frame.shadowRadius * 0.42)
        )
        .position(x: CGFloat(frame.rect.midX), y: CGFloat(frame.rect.midY))
    }
}

/// 任意专辑卡片统一入口：优先触发 Fluent 2 共享封面飞行钻取，目录现拼专辑或无宿主时自动回落详情栈。
struct MacFluentAlbumLink<Label: View>: View {
    let album: Album
    var cornerRadius: Double = Double(PMRadius.m)
    @ViewBuilder let label: () -> Label
    @Environment(MusicLibrary.self) private var library
    @Environment(\.macFluentAlbumDrill) private var fluentDrill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let fluentDrill, !AppleMusicCatalogAlbumIdentity.isCatalogAlbum(album.id) {
            Button {
                fluentDrill.open(
                    album,
                    sourceCornerRadius: cornerRadius,
                    reduceMotion: reduceMotion,
                    library: library
                )
            } label: {
                label()
            }
            .buttonStyle(.pmPressable)
        } else {
            NavigationLink(value: album, label: label)
                .buttonStyle(.plain)
        }
    }
}

/// 详情栈（非专辑页或目录现拼专辑推入）的 Fluent 2 钻入 / 钻出修饰符。
private struct MacFluentStackDetailModifier: ViewModifier {
    let isExiting: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entered = false

    func body(content: Content) -> some View {
        let shown = entered && !isExiting
        let offsetY: CGFloat = reduceMotion ? 0 : (
            isExiting ? CGFloat(FluentDrillTransitionPolicy.detailExitOffsetY) :
            (entered ? 0 : 14)
        )
        content
            .offset(y: offsetY)
            .opacity(shown ? 1 : 0)
            .onAppear {
                guard !entered else { return }
                let anim: Animation = reduceMotion
                    ? .easeOut(duration: FluentDrillTransitionPolicy.reducedMotionDuration)
                    : .timingCurve(0.10, 0.90, 0.20, 1.0, duration: 0.28)
                withAnimation(anim) { entered = true }
            }
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.14)
                    : .timingCurve(0.16, 0.88, 0.26, 1.0, duration: 0.20),
                value: isExiting
            )
    }
}

/// 详情栈退回根页时的 Fluent 前移复原，替代退栈一瞬间的生硬硬切。
private struct MacFluentRootRevealModifier: ViewModifier {
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRevealed = true

    func body(content: Content) -> some View {
        content
            .scaleEffect(isRevealed || reduceMotion ? 1 : 1.02)
            .opacity(isRevealed ? 1 : 0.35)
            .onChange(of: trigger) { _, _ in
                var reset = Transaction(animation: nil)
                reset.disablesAnimations = true
                withTransaction(reset) { isRevealed = false }
                let anim: Animation = reduceMotion
                    ? .easeOut(duration: 0.14)
                    : .timingCurve(0.16, 0.88, 0.26, 1.0, duration: 0.24)
                withAnimation(anim) { isRevealed = true }
            }
    }
}
#endif
