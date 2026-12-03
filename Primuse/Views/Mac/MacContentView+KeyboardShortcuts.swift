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
}
#endif
