#if os(macOS)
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
    @Environment(\.macDetailBackRouter) private var backRouter
    @State private var storedPath = NavigationPath()
    @State private var registeredNavigationID: UUID?

    /// 详情栈每变一次(推进、返回、清空)都算换了一页:连击里换页之后的那几下不交给新页(`MultiClickPageGuard`)。
    private var path: NavigationPath {
        get { storedPath }
        nonmutating set {
            // 系统原样写回同一条栈不算换页:不然同一页上的双击播放也会被吞掉。
            if newValue != storedPath { MacMultiClickPageMonitor.shared.pageDidChange() }
            storedPath = newValue
        }
    }

    var body: some View {
        NavigationStack(path: Binding(get: { path }, set: { newPath, transaction in
            withTransaction(transaction) { path = newPath }
        })) {
            content
                // 这一项还读整库数组时:歌曲模型不在内存里就显示加载、替它占用模型(6c 单元 4 U2b)。
                .macLibraryPage(route.pageKind)
                #if DEBUG
                .onAppear {
                    MacRouteTiming.mark("appear")
                }
                #endif
                .navigationBarBackButtonHidden(true)
                .transaction { transaction in
                    transaction.animation = nil
                }
                // push/pop 本身仍然是无动画的(见 pushAlbum/pushArtist), 详情页
                // 自己淡入一下, 免得点进去像换了张截图。
                .navigationDestination(for: Album.self) { album in
                    AlbumDetailView(album: album, onMacInlineBack: popDetail)
                        .macLibraryPage(.albumDetail)
                        .navigationBarBackButtonHidden(true)
                        .pmPageEnter()
                }
                .navigationDestination(for: Artist.self) { artist in
                    ArtistDetailView(artist: artist, onMacInlineBack: popDetail)
                        .macLibraryPage(.artistDetail)
                        .navigationBarBackButtonHidden(true)
                        .pmPageEnter()
                }
                .navigationDestination(for: MacArtistAllSongsDestination.self) { destination in
                    ArtistAllSongsView(
                        artist: destination.artist,
                        initialLocationID: destination.initialLocationID,
                        onMacInlineBack: popDetail
                    )
                    .macLibraryPage(.artistDetail)
                    .navigationBarBackButtonHidden(true)
                    .pmPageEnter()
                }
                .navigationDestination(for: Playlist.self) { playlist in
                    PlaylistDetailView(playlist: playlist, onMacInlineBack: popDetail)
                        .macLibraryPage(.playlistDetail)
                        .navigationBarBackButtonHidden(true)
                        .pmPageEnter()
                }
                .navigationDestination(for: MacSearchCollectionDestination.self) { destination in
                    SearchCollectionDestinationView(result: destination.result, onMacInlineBack: popDetail)
                        .macLibraryPage(.searchCollection)
                        .navigationBarBackButtonHidden(true)
                        .pmPageEnter()
                }
                .navigationDestination(for: AppleMusicCatalogArtistHit.self) { artist in
                    AppleMusicCatalogArtistView(artist: artist, onMacInlineBack: popDetail)
                        .macLibraryPage(.appleMusicArtist)
                        .navigationBarBackButtonHidden(true)
                        .pmPageEnter()
                }
                .navigationDestination(for: MacSpokenWordBookDestination.self) { destination in
                    SpokenWordBookDetailView(
                        bookID: destination.bookID, collection: destination.collection, onMacInlineBack: popDetail
                    )
                        .macLibraryPage(.spokenWordBook)
                        .navigationBarBackButtonHidden(true)
                        .pmPageEnter()
                }
                .navigationDestination(for: SmartPlaylist.self) { smart in
                    SmartPlaylistDetailView(
                        smartPlaylistID: smart.id,
                        onMacInlineBack: popDetail
                    )
                    .macLibraryPage(.smartPlaylistDetail)
                    .navigationBarBackButtonHidden(true)
                    .pmPageEnter()
                }
        }
        .environment(\.macFolderShowInLibrary) { song in
            onShowSongInLibrary(song)
        }
        .onAppear {
            MacMultiClickPageMonitor.shared.install()
            if let backRouter {
                let navID = backRouter.navigationID
                registeredNavigationID = navID
                backRouter.setDetailPathHandler(
                    navigationID: navID,
                    depth: { path.count },
                    pop: { popDetailIfNeeded() }
                )
            }
            consumeSpokenWordBookRequest()
        }
        .onDisappear {
            if let navID = registeredNavigationID {
                backRouter?.clearDetailPathHandler(navigationID: navID)
                registeredNavigationID = nil
            }
        }
        .onChange(of: spokenWordBookRequest) { _, _ in consumeSpokenWordBookRequest() }
        .onChange(of: sourcesStore.sources.map(\.id), initial: true) { _, ids in
            let validIDs = Set(ids)
            backRouter?.pruneSourceRowHighlights(validSourceIDs: validIDs)
            if case .source(let viewedID) = route, !validIDs.contains(viewedID) {
                onOpenSources?()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseRevealSearchResults)) { _ in
            // 标题栏里接着搜: 从结果点进去的专辑 / 艺人 / 歌单还压着时退回结果页。
            guard case .search = route else { return }
            clearDetailPath()
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseSelectPlaylists)) { _ in
            // 删除当前歌单后跳「歌单」总览。若这张歌单是 push 进来的 (从总览点入),
            // 详情栈里可能还压着它的空详情 — 这里主动清栈。
            guard !path.isEmpty else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                path = NavigationPath()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenAlbum)) { note in
            guard let album = note.object as? Album else { return }
            // 专辑分区由网格自己打开;目录现拼的专辑网格里没有,照常推进详情栈。
            if case .section(.albums) = route, !AppleMusicCatalogAlbumIdentity.isCatalogAlbum(album.id) {
                clearDetailPath()
                return
            }
            pushAlbum(album)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenArtist)) { note in
            guard let artist = note.object as? Artist else { return }
            if case .section(.artists) = route {
                clearDetailPath()
                return
            }
            pushArtist(artist)
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenArtistAllSongs)) { note in
            guard let destination = note.object as? MacArtistAllSongsDestination else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { path.append(destination) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDetailOpenPlaylist)) { note in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            if let playlist = note.object as? Playlist {
                withTransaction(transaction) { path.append(playlist) }
            } else if let playlist = note.object as? SmartPlaylist {
                withTransaction(transaction) { path.append(playlist) }
            } else if let destination = note.object as? MacSpokenWordBookDestination {
                withTransaction(transaction) { path.append(destination) }
            }
        }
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
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path.append(album)
        }
    }

    private func pushArtist(_ artist: Artist) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path.append(artist)
        }
    }

    private func popDetail() {
        _ = popDetailIfNeeded()
    }

    private func popDetailIfNeeded() -> Bool {
        guard !path.isEmpty else { return false }
        path.removeLast()
        return true
    }

    /// 播放页「转到这本书」: 只在「有声」一栏取走请求, 书压在书架上面。
    private func consumeSpokenWordBookRequest() {
        guard let bookID = spokenWordBookRequest,
              case .section(.spokenWord) = route else { return }
        spokenWordBookRequest = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path = NavigationPath()
            path.append(MacSpokenWordBookDestination(bookID: bookID))
        }
    }

    private func clearDetailPath() {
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
            if source == nil {
                MacSourcesView()
            } else if let source, !source.isEnabled {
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

/// 详情栈里的一本有声书, 或资料库里的一档播客节目。单独一个类型, 免得和别处以 String 压栈的目的地撞上。
struct MacSpokenWordBookDestination: Hashable {
    let bookID: String
    var collection: SpokenWordCollection = .books

    /// 压进此刻这一栏的详情栈, 返回仍回到原来那一页。与歌单同一条通知, 由容器按传来的类型分别处理。
    @MainActor
    func openInDetailStack() {
        NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: self)
    }
}

/// 详情栈里的艺人「全部歌曲」页。压进 `NavigationPath` 才能在其中点击专辑/艺人后正常入栈并返回。
struct MacArtistAllSongsDestination: Hashable {
    let artist: Artist
    let initialLocationID: String?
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
#endif
