import SwiftUI
import PrimuseKit

struct PlaylistRemovalRequest {
    let playlistIDs: Set<String>
    let smartPlaylistIDs: Set<String>
    let localCount: Int
    let mirrorCount: Int

    init(playlists: [Playlist] = [], smartPlaylistIDs: Set<String> = []) {
        let ids = Set(playlists.map(\.id).filter { !MusicLibrary.isSystemPlaylist($0) })
        self.playlistIDs = ids
        self.smartPlaylistIDs = smartPlaylistIDs
        self.mirrorCount = ids.filter(MirrorPlaylistIdentity.isMirrorPlaylist).count
        self.localCount = ids.count - mirrorCount + smartPlaylistIDs.count
    }

    var message: String {
        var parts: [String] = []
        if localCount > 0 {
            parts.append(String(format: String(localized: "playlist_delete_local_confirm_format"), localCount))
        }
        if mirrorCount > 0 {
            parts.append(String(format: String(localized: "playlist_delete_mirror_confirm_format"), mirrorCount))
        }
        return parts.joined(separator: "\n\n")
    }
}

private struct PlaylistRemovalAlert: ViewModifier {
    @Binding var request: PlaylistRemovalRequest?
    @Environment(MusicLibrary.self) private var library
    let onRemoved: (PlaylistRemovalRequest) -> Void

    func body(content: Content) -> some View {
        content.alert("delete_playlist", isPresented: Binding(
            get: { request != nil },
            set: { if !$0 { request = nil } }
        ), presenting: request) { removal in
            Button("cancel", role: .cancel) {}
            Button("delete", role: .destructive) {
                library.removePlaylistsFromLibrary(ids: removal.playlistIDs)
                for id in removal.smartPlaylistIDs { library.deleteSmartPlaylist(id: id) }
                onRemoved(removal)
            }
        } message: { removal in
            Text(verbatim: removal.message)
        }
    }
}

extension View {
    func playlistRemovalAlert(
        _ request: Binding<PlaylistRemovalRequest?>,
        onRemoved: @escaping (PlaylistRemovalRequest) -> Void = { _ in }
    ) -> some View {
        modifier(PlaylistRemovalAlert(request: request, onRemoved: onRemoved))
    }
}
