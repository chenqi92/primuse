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

extension MacContentView {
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

    func navigateBackFromShortcut() {
        if routeSwitch.popDetailIfPossible() {
            return
        }
        guard let previous = routeSwitch.popBack(current: routeSwitch.requested) else { return }
        requestRoute(previous, recordsHistory: false)
    }

    func navigateForwardFromShortcut() {
        guard let next = routeSwitch.popForward(current: routeSwitch.requested) else { return }
        requestRoute(next, recordsHistory: false)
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
