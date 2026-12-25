#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacKeyboardShortcutCommandReceiver: ViewModifier {
    let onToggleQueue: () -> Void
    let onToggleNowPlaying: () -> Void
    let onLocateCurrentSong: () -> Void
    let onEditCurrentSongTags: () -> Void
    let onNavigateBack: () -> Void
    let onNavigateForward: () -> Void
    let onSelectSidebarIndex: (Int) -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .primuseToggleQueuePanel)) { _ in
                onToggleQueue()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseToggleNowPlaying)) { _ in
                onToggleNowPlaying()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseLocateCurrentSong)) { _ in
                onLocateCurrentSong()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseEditCurrentSongTags)) { _ in
                onEditCurrentSongTags()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseNavigateBack)) { _ in
                onNavigateBack()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseNavigateForward)) { _ in
                onNavigateForward()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseSelectSidebarIndex)) { note in
                guard let index = note.object as? Int else { return }
                onSelectSidebarIndex(index)
            }
    }
}

/// 菜单栏「工具」与「显示」里的几条命令发来的通知。单独成一个修饰器, 主容器那条长修饰链
/// 再加 onReceive 会超出类型检查的时间上限。
struct MacPanelCommandReceiver: ViewModifier {
    let onOpenTool: (MacTool) -> Void
    let onToggleRecommendations: () -> Void
    let onOpenListeningStats: () -> Void
    let onFocusSearch: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .primuseOpenMacTool)) { note in
                guard let tool = (note.object as? String).flatMap(MacTool.init(rawValue:)) else { return }
                onOpenTool(tool)
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseToggleRecommendationsPanel)) { _ in
                onToggleRecommendations()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseOpenListeningStats)) { _ in
                onOpenListeningStats()
            }
            .onReceive(NotificationCenter.default.publisher(for: .primuseFocusSearch)) { _ in
                onFocusSearch()
            }
    }
}

@MainActor
enum MacMainWindowNavigation {
    struct OverlayState: Equatable {
        let isNowPlayingPresented: Bool
        let isWindowFullScreen: Bool
        let showsFullscreenEffectPicker: Bool

        var isFullScreenNowPlaying: Bool {
            isWindowFullScreen && isNowPlayingPresented
        }
    }

    /// Sidebar and its resize handle must stay hidden during full-screen Now Playing
    /// even if the user manually expanded the sidebar while in library full-screen.
    static func showsSidebar(
        sidebarCollapsed: Bool,
        isFullScreenNowPlaying: Bool
    ) -> Bool {
        !sidebarCollapsed && !isFullScreenNowPlaying
    }

    /// Defers shell chrome restoration from `willExitFullScreen` to `didExitFullScreen`
    /// while a full-screen Music Video or Immersive stage is active so title bar, sidebar,
    /// bottom bar, and trailing panels do not reveal mid-transition over the exiting stage.
    static func shouldDeferFullScreenExitShellRestore(
        isFullScreenNowPlaying: Bool,
        isMusicVideoActive: Bool,
        isImmersiveEffectActive: Bool
    ) -> Bool {
        isFullScreenNowPlaying && (isMusicVideoActive || isImmersiveEffectActive)
    }

    static func canGoBack(routeSwitch: MacRouteSwitch, overlay: OverlayState) -> Bool {
        if overlay.showsFullscreenEffectPicker || overlay.isFullScreenNowPlaying {
            return false
        }
        if overlay.isNowPlayingPresented {
            return true
        }
        return routeSwitch.canPopDetail || routeSwitch.canGoBack
    }

    static func canGoForward(routeSwitch: MacRouteSwitch, overlay: OverlayState) -> Bool {
        if overlay.showsFullscreenEffectPicker || overlay.isNowPlayingPresented {
            return false
        }
        return routeSwitch.canGoForward
    }

    @discardableResult
    static func performBack(
        routeSwitch: MacRouteSwitch,
        overlay: OverlayState,
        closeNowPlaying: () -> Void,
        navigateToRoute: (MacRoute) -> Void
    ) -> Bool {
        if overlay.showsFullscreenEffectPicker || overlay.isFullScreenNowPlaying {
            return false
        }
        if overlay.isNowPlayingPresented {
            closeNowPlaying()
            return true
        }
        if routeSwitch.popDetailIfPossible() {
            return true
        }
        guard let previous = routeSwitch.popBack(current: routeSwitch.requested) else {
            return false
        }
        navigateToRoute(previous)
        return true
    }

    @discardableResult
    static func performForward(
        routeSwitch: MacRouteSwitch,
        overlay: OverlayState,
        navigateToRoute: (MacRoute) -> Void
    ) -> Bool {
        if overlay.showsFullscreenEffectPicker || overlay.isNowPlayingPresented {
            return false
        }
        guard let next = routeSwitch.popForward(current: routeSwitch.requested) else {
            return false
        }
        navigateToRoute(next)
        return true
    }

    static func makeHandler(
        routeSwitch: MacRouteSwitch,
        overlay: @escaping @MainActor () -> OverlayState,
        closeNowPlaying: @escaping @MainActor () -> Void,
        navigateToRoute: @escaping @MainActor (MacRoute) -> Void
    ) -> MacSwipeNavigationHandler {
        MacSwipeNavigationHandler(
            canGoBack: {
                canGoBack(routeSwitch: routeSwitch, overlay: overlay())
            },
            canGoForward: {
                canGoForward(routeSwitch: routeSwitch, overlay: overlay())
            },
            performBack: {
                performBack(
                    routeSwitch: routeSwitch,
                    overlay: overlay(),
                    closeNowPlaying: closeNowPlaying,
                    navigateToRoute: navigateToRoute
                )
            },
            performForward: {
                performForward(
                    routeSwitch: routeSwitch,
                    overlay: overlay(),
                    navigateToRoute: navigateToRoute
                )
            }
        )
    }
}

extension MacContentView {
    var mainWindowNavigationOverlayState: MacMainWindowNavigation.OverlayState {
        MacMainWindowNavigation.OverlayState(
            isNowPlayingPresented: nowPlayingPresented,
            isWindowFullScreen: isWindowFullScreen,
            showsFullscreenEffectPicker: showsFullscreenEffectPicker
        )
    }

    var mainWindowNavigationHandler: MacSwipeNavigationHandler {
        MacMainWindowNavigation.makeHandler(
            routeSwitch: routeSwitch,
            overlay: { mainWindowNavigationOverlayState },
            closeNowPlaying: {
                pmWithAnimation(.panel) {
                    nowPlayingPresented = false
                }
            },
            navigateToRoute: { route in
                requestRoute(route, recordsHistory: false)
            }
        )
    }

    func toggleQueuePanelFromShortcut() {
        pmWithAnimation(.panel) {
            queuePresented.toggle()
            if queuePresented { showsRecommendationsPanel = false }
        }
    }

    func toggleNowPlayingFromShortcut() {
        guard player.currentSong != nil || nowPlayingPresented else { return }
        pmWithAnimation(.panel) {
            nowPlayingPresented.toggle()
            if nowPlayingPresented { showsRecommendationsPanel = false }
        }
    }

    func locateCurrentSongFromShortcut() {
        guard !player.isLiveRadio, !player.currentItemIsSpokenWord,
              let song = player.currentSong else { return }
        let songID = NowPlayingLibraryActions.locationSongID(for: song, library: library)
        guard let target = library.visibleSong(id: songID) else { return }
        showSongInLibrary(target)
    }

    func editCurrentSongTagsFromShortcut() {
        guard !player.isLiveRadio, let song = player.currentSong else { return }
        guard !PodcastPlaybackSong.isEpisode(song) else { return }
        let target = library.song(id: song.id) ?? song
        tagEditorSong = target
    }

    @discardableResult
    func navigateBackInMainWindow() -> Bool {
        MacMainWindowNavigation.performBack(
            routeSwitch: routeSwitch,
            overlay: mainWindowNavigationOverlayState,
            closeNowPlaying: {
                pmWithAnimation(.panel) {
                    nowPlayingPresented = false
                }
            },
            navigateToRoute: { previous in
                requestRoute(previous, recordsHistory: false)
            }
        )
    }

    @discardableResult
    func navigateForwardInMainWindow() -> Bool {
        MacMainWindowNavigation.performForward(
            routeSwitch: routeSwitch,
            overlay: mainWindowNavigationOverlayState,
            navigateToRoute: { next in
                requestRoute(next, recordsHistory: false)
            }
        )
    }

    func navigateBackFromShortcut() {
        _ = navigateBackInMainWindow()
    }

    func navigateForwardFromShortcut() {
        _ = navigateForwardInMainWindow()
    }

    func selectSidebarDestinationFromShortcut(index: Int) {
        if index == 0 {
            requestRoute(.home)
            return
        }
        let defaults = UserDefaults.standard
        let visibleSections = LibraryDisplayConfiguration.visibleSections(
            orderRawValue: defaults.string(forKey: LibraryDisplayConfiguration.sectionOrderKey) ?? "",
            hiddenRawValue: defaults.string(forKey: LibraryDisplayConfiguration.hiddenSectionsKey) ?? ""
        )
        .filter { $0 != .ambient || library.hasAmbientContent }
        .filter { $0 != .musicVideos || library.hasMusicVideoContent }
        .filter(MacSidebarLibraryLayout.isLibraryGroupRow)

        let sectionOffset = index - 1
        guard visibleSections.indices.contains(sectionOffset) else { return }
        requestRoute(.section(visibleSections[sectionOffset]))
    }

    var defersFullScreenExitShellRestoreUntilDidExit: Bool {
        MacMainWindowNavigation.shouldDeferFullScreenExitShellRestore(
            isFullScreenNowPlaying: isFullScreenNowPlaying,
            isMusicVideoActive: player.isMusicVideoPlaybackActive || player.pendingMusicVideoPlayID != nil,
            isImmersiveEffectActive: fullscreenPlayerEffect != .native
                && MacFullScreenPlayerPolicy.offersEffects(
                    hasCurrentSong: player.currentSong != nil,
                    isLiveRadio: player.isLiveRadio,
                    isSpokenWord: player.currentItemIsSpokenWord && !player.isLiveRadio
                )
        )
    }

    func syncHostWindow(_ window: NSWindow?) {
        let previous = hostWindow
        if hostWindow !== window {
            hostWindow = window
        }
        if let window {
            MacMainWindowCommandQueue.shared.attach(window: window)
        } else if let previous {
            MacMainWindowCommandQueue.shared.detach(window: previous)
        }
    }

    func consumePendingSystemActivityIfNeeded() {
        guard library.isUsable,
              MacSystemActivityRouter.shared.pending != nil,
              let request = MacSystemActivityRouter.shared.consume() else { return }
        switch request {
        case .item(let item):
            openSpotlightItem(item)
        case .search(let query):
            searchText = query
            selectRoute(.search)
        }
    }

    func openSpotlightItem(_ item: SpotlightItem) {
        switch item {
        case .song(let id):
            let request = CatalogLibraryQueueRequest(
                leadingIDs: [id], kinds: nil, excludedIDs: [id], requiresFirstLeadingSong: true, startsAtChosenSong: true
            )
            Task {
                _ = await player.playLibraryFromCatalog(request, caller: "Spotlight")
            }
        case .album(let id):
            guard let album = library.visibleAlbum(id: id) else { return }
            NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: album)
        case .artist(let id):
            guard let artist = library.visibleArtist(id: id) else { return }
            NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
        case .playlist(let id):
            guard let playlist = library.playlists.first(where: { $0.id == id }) else { return }
            selectRoute(.playlist(playlist))
        }
    }
}
#endif
