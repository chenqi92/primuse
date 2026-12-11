import PrimuseKit
import SwiftUI

struct LocateCurrentSongButton: View {
    let player: AudioPlayerService
    let library: MusicLibrary
    var isEditing = false
    var titled = false
    let contains: (String) -> Bool
    var isVisible: (String) -> Bool = { _ in true }
    let locate: (String, Bool) -> Void
    #if os(macOS)
    @State private var filteredTarget: String?
    #endif

    func targetID(player: AudioPlayerService, library: MusicLibrary) -> String? {
        guard !isEditing, !player.isLiveRadio, !player.currentItemIsSpokenWord,
              let song = player.currentSong else { return nil }
        let canonicalID = NowPlayingLibraryActions.locationSongID(for: song, library: library)
        if contains(canonicalID) { return canonicalID }
        return canonicalID != song.id && contains(song.id) ? song.id : nil
    }

    var body: some View {
        #if os(macOS)
        Group {
            if let songID = targetID(player: player, library: library) {
                Button {
                    if isVisible(songID) { locate(songID, false) }
                    else { filteredTarget = songID }
                } label: {
                    Image(systemName: "scope")
                        .macControlChrome(iconOnly: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("locate_current_song"))
                .accessibilityIdentifier("songList.locateCurrent")
                .help(Text("locate_current_song"))
            }
        }
        .filteredSongLocationAlert($filteredTarget, locate: locateClearingFilters)
        #else
        if let songID = targetID(player: player, library: library) {
            toolbarButton(target: songID)
        }
        #endif
    }

    /// 「清除筛选并定位」：确认时这首还在页面里才定位。
    func locateClearingFilters(_ songID: String) {
        if contains(songID) { locate(songID, true) }
    }

    #if os(iOS)
    func toolbarButton(target songID: String, filteredTarget pageTarget: Binding<String?>? = nil) -> PMLocateToolbarButton {
        PMLocateToolbarButton(titled: titled) {
            if isVisible(songID) { locate(songID, false) }
            else if let pageTarget { pageTarget.wrappedValue = songID }
            else { locate(songID, true) }
        }
    }

    @ViewBuilder
    func menuItem(target songID: String?, filteredTarget pageTarget: Binding<String?>) -> some View {
        if let songID {
            PMMenuQuickActionButton(
                shortKey: "toolbar_quick_locate_short",
                fullKey: "locate_current_song",
                systemImage: "scope"
            ) {
                if isVisible(songID) { locate(songID, false) }
                else { pageTarget.wrappedValue = songID }
            }
            .accessibilityIdentifier("songList.locateCurrent")
        }
    }
    #endif
}

extension View {
    func filteredSongLocationAlert(_ target: Binding<String?>, locate: @escaping (String) -> Void) -> some View {
        alert("locate_current_song", isPresented: Binding(
            get: { target.wrappedValue != nil },
            set: { if !$0 { target.wrappedValue = nil } }
        ), presenting: target.wrappedValue) { songID in
            Button("clear_filters_and_locate") { locate(songID) }
            Button("cancel", role: .cancel) {}
        }
    }
}
