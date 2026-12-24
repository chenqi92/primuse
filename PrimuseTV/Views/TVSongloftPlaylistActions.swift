#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVSongloftPlaylistTargets: View {
    let store: TVStore
    let pending: TVAddToPlaylistRequest
    @Binding var failure: String?

    var body: some View {
        if let id = pending.songIDs.first,
           let song = store.playableSong(id: id),
           let source = store.sourcesStore.source(id: song.sourceID),
           source.isEnabled, !source.isDeleted, source.type == .songloft {
            let scope = MusicSourceSecurityRevision.scopedFingerprint(for: source)
            ForEach(store.normalPlaylists) { playlist in
                if let id = ServerPlaylistWritebackPolicy.serverPlaylistID(fromMirrorPlaylistID: playlist.id, sourceID: source.id),
                   let key = Int64(id), key > 1, String(key) == id,
                   !ServerPlaylistMirror.readOnlyPlaylistIDs.contains(playlist.id) {
                    Button(verbatimTitle(source, playlist.name)) { add(source, scope: scope, id: id) }
                }
            }
            Button(verbatimTitle(source, String(localized: "new_playlist"))) { add(source, scope: scope, id: nil) }
        }
    }

    private func verbatimTitle(_ source: MusicSource, _ label: String) -> String {
        "\(source.name) · \(label)"
    }

    private func add(_ source: MusicSource, scope: String, id: String?) {
        Task {
            do { try await store.addSongloftSongs(pending, source: source, scope: scope, playlistID: id) }
            catch { failure = SourceErrorPresentation.userFacingDescription(error) }
        }
    }
}

/// 一首歌在一张能改的 Songloft 歌单里:哪张歌单,在服务器上是哪一首。
struct TVSongloftMember: Equatable {
    let playlistID: String
    let trackID: Int64

    /// 歌单详情页才传入歌单 ID，避免把一首歌在别处的菜单误当成歌单操作。
    @MainActor
    static func find(_ song: TVSong, inPlaylist playlistID: String?, store: TVStore) -> Self? {
        guard let playlistID, let target = SongloftPlaylistTarget.find(playlistID, in: store.sourcesStore),
              song.sourceID == target.source.id,
              let trackID = SongloftAPIProtocol.trackID(from: song.filePath) else { return nil }
        return Self(playlistID: playlistID, trackID: trackID)
    }
}

struct TVSongloftMemberButtons: View {
    let store: TVStore
    let member: TVSongloftMember
    @Binding var failure: String?

    var body: some View {
        Button("home_edit_move_up", systemImage: "arrow.up") { change(.up) }
        Button("home_edit_move_down", systemImage: "arrow.down") { change(.down) }
        Button("remove_from_playlist", systemImage: "text.badge.minus", role: .destructive) { change(.remove) }
    }

    /// 歌单所在的源点下去再取:菜单开着时它的地址、账号可能换过。
    private func change(_ action: TVStore.SongloftMemberAction) {
        guard let target = SongloftPlaylistTarget.find(member.playlistID, in: store.sourcesStore) else { return }
        Task {
            do { try await store.changeSongloftMember(action, trackID: member.trackID, target: target) }
            catch { failure = SourceErrorPresentation.userFacingDescription(error) }
        }
    }
}

extension View {
    func songloftPlaylistFailure(_ failure: Binding<String?>) -> some View {
        alert("playlist_kind_server_mirror", isPresented: Binding(
            get: { failure.wrappedValue != nil }, set: { if !$0 { failure.wrappedValue = nil } }
        )) {
            Button("ok", role: .cancel) {}
        } message: {
            Text(verbatim: failure.wrappedValue ?? "")
        }
    }
}
#endif
