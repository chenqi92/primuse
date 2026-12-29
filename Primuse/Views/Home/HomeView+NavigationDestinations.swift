import PrimuseKit
import SwiftUI

/// 首页数据变化通知观察者：放在零尺寸背景叶节点中，避免在滚动内容主链上叠加多层 `ModifiedContent` 与响应链包装。
struct HomeNotificationObservers: View {
    let tintProvider: CoverTintProvider
    let onRefreshSnapshot: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .primusePlaybackHistoryDidChange)) { _ in
                onRefreshSnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseListeningStatsDidChange)) { _ in
                onRefreshSnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                onRefreshSnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
                onRefreshSnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidCache)) { note in
                tintProvider.invalidateArtwork(from: note)
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseArtworkDidInvalidate)) { note in
                tintProvider.invalidateArtwork(from: note)
            }
    }
}

/// 拆分 `HomeView.navigationRoot` 的第一组导航目标，截断单条超深泛型修饰链，降低首次进入首页时的运行时元数据递归开销。
struct HomePrimaryDestinationsModifier: ViewModifier {
    #if os(iOS)
    let heroRecommendations: HomeHeroRecommendationCatalog
    #endif
    @Binding var showRadioBatchAdd: Bool
    @Binding var pushedSpacePage: ListeningSpace?
    let podcastNavigation: PodcastNavigationModel

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .navigationDestination(for: HomeHeroRecommendationDestination.self) { destination in
                switch destination {
                case .albums:
                    HomeHeroRecommendationDetail(model: heroRecommendations.albums, content: .albums)
                        .minimalNavigationDetail()
                case .songs(let theme):
                    HomeHeroRecommendationDetail(model: heroRecommendations.collection(theme), content: .songs)
                        .minimalNavigationDetail()
                }
            }
            #endif
            .sheet(isPresented: $showRadioBatchAdd) {
                RadioBatchAddView()
            }
            .navigationDestination(item: $pushedSpacePage) { space in
                if space == .radio {
                    HomeRadioStationsPage()
                } else if space == .podcast {
                    PodcastLibraryView()
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                } else if space == .ambient {
                    AmbientSoundsView()
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                } else {
                    SpokenWordLibraryView()
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                }
            }
            .podcastRouteDestinations()
            .podcastNavigationDestinations(podcastNavigation)
            .navigationDestination(for: Album.self) {
                AlbumDetailView(album: $0)
                    .mediaZoomDestination(.album, id: $0.id)
            }
            .navigationDestination(for: Artist.self) {
                ArtistDetailView(artist: $0)
                    .mediaZoomDestination(.artist, id: $0.id)
            }
            .navigationDestination(for: Playlist.self) {
                PlaylistDetailView(playlist: $0)
                    .mediaZoomDestination(.playlist, id: $0.id)
            }
            .navigationDestination(for: SmartPlaylist.self) {
                SmartPlaylistDetailView(smartPlaylistID: $0.id)
                    .mediaZoomDestination(.smartPlaylist, id: $0.id)
            }
            .navigationDestination(for: MediaZoomScopedDestination.self) { route in
                switch route {
                case .album(let album, let scope):
                    AlbumDetailView(album: album)
                        .mediaZoomDestination(.album, id: album.id, scope: scope)
                case .artist(let artist, let scope):
                    ArtistDetailView(artist: artist)
                        .mediaZoomDestination(.artist, id: artist.id, scope: scope)
                case .playlist(let playlist, let scope):
                    PlaylistDetailView(playlist: playlist)
                        .mediaZoomDestination(.playlist, id: playlist.id, scope: scope)
                case .smartPlaylist(let smart, let scope):
                    SmartPlaylistDetailView(smartPlaylistID: smart.id)
                        .mediaZoomDestination(.smartPlaylist, id: smart.id, scope: scope)
                case .likedSongs(let slice, let scope):
                    HomeFreeformSliceDetailView(destination: slice)
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                        .mediaZoomDestination(.playlist, id: MusicLibrary.likedSongsPlaylistID, scope: scope)
                }
            }
    }
}

/// 拆分 `HomeView.navigationRoot` 的第二组自由版面与曲库子页导航目标及电台弹窗。
struct HomeLibraryDestinationsModifier: ViewModifier {
    @Environment(MusicLibrary.self) private var library
    @Binding var pendingInsecureHomeStation: RadioStation?
    let onAllowInsecureRadio: (RadioStation) -> Void

    @ViewBuilder
    private func pageWhenReady<Page: View>(@ViewBuilder _ content: @escaping () -> Page) -> some View {
        #if os(iOS)
        LibraryReadyContent(readiness: .catalog, content: content)
        #else
        content()
        #endif
    }

    func body(content: Content) -> some View {
        content
            .navigationDestination(for: HomeFreeformNavigationRoute.self) { route in
                switch route {
                case .slice(let slice):
                    HomeFreeformSliceDetailView(destination: slice)
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                case .album(let album):
                    AlbumDetailView(album: album)
                        .navigationPopHitTestShield(.album, id: album.id)
                case .artist(let artist):
                    ArtistDetailView(artist: artist)
                        .navigationPopHitTestShield(.artist, id: artist.id)
                case .playlist(let playlist):
                    PlaylistDetailView(playlist: playlist)
                        .navigationPopHitTestShield(.playlist, id: playlist.id)
                case .smartPlaylist(let smart):
                    SmartPlaylistDetailView(smartPlaylistID: smart.id)
                        .navigationPopHitTestShield(.smartPlaylist, id: smart.id)
                case .builtin(let builtin):
                    switch builtin {
                    case .recentlyAddedAlbums:
                        pageWhenReady { RecentlyAddedAlbumsView() }
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    case .recentlyAddedSongs:
                        pageWhenReady { HomeRecentlyAddedSongsView() }
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    case .recentlyPlayed:
                        pageWhenReady { RecentlyPlayedAllView() }
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    case .topArtists:
                        pageWhenReady { HomeTopArtistsAllView() }
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    case .playlists:
                        pageWhenReady {
                            PlaylistListView()
                                .environment(\.libraryStackRegistersCollectionDetails, true)
                        }
                        #if os(iOS)
                        .navigationTitle(Text("tab_playlists"))
                        .navigationBarTitleDisplayMode(.inline)
                        .minimalNavigationDetail()
                        #endif
                    case .quickAccess:
                        FavoriteCollectionView()
                            #if os(iOS)
                            .navigationTitle(Text("library_quick_access"))
                            .navigationBarTitleDisplayMode(.inline)
                            .minimalNavigationDetail()
                            #endif
                    case .musicVideos:
                        pageWhenReady { MusicVideoLibraryView() }
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    case .radio:
                        HomeRadioStationsPage()
                    case .audiobooks:
                        SpokenWordLibraryView()
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    case .podcasts:
                        PodcastLibraryView()
                            #if os(iOS)
                            .minimalNavigationDetail()
                            #endif
                    }
                }
            }
            .navigationDestination(for: HomeLibraryPage.self) { page in
                switch page {
                case .recentAlbum(let id):
                    pageWhenReady {
                        if let album = library.visibleAlbum(id: id) {
                            AlbumDetailView(album: album)
                                .mediaZoomDestination(.album, id: id)
                        } else {
                            ContentUnavailableView("no_albums", systemImage: "square.stack")
                        }
                    }
                case .recentlyAddedAlbums:
                    pageWhenReady { RecentlyAddedAlbumsView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                case .recentlyAddedSongs:
                    pageWhenReady { HomeRecentlyAddedSongsView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                case .recentlyPlayed:
                    pageWhenReady { RecentlyPlayedAllView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                case .topArtists:
                    pageWhenReady { HomeTopArtistsAllView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                case .playlists:
                    pageWhenReady {
                        PlaylistListView()
                            .environment(\.libraryStackRegistersCollectionDetails, true)
                    }
                    #if os(iOS)
                    .navigationTitle(Text("tab_playlists"))
                    .navigationBarTitleDisplayMode(.inline)
                    .minimalNavigationDetail()
                    #endif
                case .quickAccess:
                    FavoriteCollectionView()
                        #if os(iOS)
                        .navigationTitle(Text("library_quick_access"))
                        .navigationBarTitleDisplayMode(.inline)
                        .minimalNavigationDetail()
                        #endif
                case .musicVideos:
                    pageWhenReady { MusicVideoLibraryView() }
                        #if os(iOS)
                        .minimalNavigationDetail()
                        #endif
                }
            }
            .alert("insecure_http_warning_title", isPresented: Binding(
                get: { pendingInsecureHomeStation != nil },
                set: { if !$0 { pendingInsecureHomeStation = nil } }
            )) {
                Button("cancel", role: .cancel) {
                    pendingInsecureHomeStation = nil
                }
                Button("insecure_http_continue", role: .destructive) {
                    guard let station = pendingInsecureHomeStation,
                          let url = station.url,
                          let trustTarget = TrustedHTTPTransport.trustTarget(for: url) else { return }
                    SSLTrustStore.shared.allowInsecureHTTP(domain: trustTarget)
                    pendingInsecureHomeStation = nil
                    onAllowInsecureRadio(station)
                }
            } message: {
                Text(String(
                    format: String(localized: "insecure_http_warning_message %@"),
                    pendingInsecureHomeStation?.url.flatMap(TrustedHTTPTransport.trustTarget(for:)) ?? ""
                ))
            }
    }
}
