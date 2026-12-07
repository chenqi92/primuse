import SwiftUI
import PrimuseKit

/// 「同步歌单」面板里这张歌单的「保持同步」关联:关联到哪台服务器的哪个歌单、按哪种模式对齐、
/// 这台设备上次对齐的结果(时间或失败原因),可以马上再对一次或解除关联。解除不删服务端歌单。
struct PlaylistServerLinksSection: View {
    let playlistID: String
    let sources: [MusicSource]

    private var store: PlaylistServerLinkStore { .shared }

    var body: some View {
        let links = store.links(forPlaylist: playlistID)
        if !links.isEmpty {
            Section {
                ForEach(links) { link in
                    PlaylistServerLinkRow(
                        link: link,
                        source: sources.first { $0.id == link.sourceID },
                        status: store.status(forLink: link.id)
                    )
                }
            } header: {
                Text("playlist_server_link_section")
            } footer: {
                Text("playlist_server_link_section_footer")
            }
        }
    }
}

private struct PlaylistServerLinkRow: View {
    let link: PlaylistServerLink
    let source: MusicSource?
    let status: PlaylistServerLinkStatus?

    private var modeText: String {
        let supportsRemoving = source.map { ServerPlaylistWritebackPolicy.supportsRemoving($0.type) } ?? true
        if link.mode == .mirror && !supportsRemoving {
            return String(localized: "playlist_server_link_mode_append_unsupported")
        }
        let key: String.LocalizationValue = link.mode == .mirror
            ? "playlist_server_link_mode_mirror" : "playlist_server_link_mode_append"
        return String(localized: key)
    }

    private var statusText: String {
        if let status, let reason = status.lastFailureReason {
            return String(format: String(localized: "playlist_server_link_failed_format"), reason)
        }
        if let synced = status?.lastSyncedAt {
            return String(
                format: String(localized: "playlist_server_link_last_synced_format"),
                synced.formatted(.relative(presentation: .named))
            )
        }
        return String(localized: "playlist_server_link_never_synced")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: link.serverPlaylistName.isEmpty ? (source?.name ?? "") : link.serverPlaylistName)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Text(verbatim: [source?.name ?? "", modeText].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(verbatim: statusText)
                .font(.caption)
                .foregroundStyle(status?.isFailing == true ? Color.orange : Color.secondary)
                .lineLimit(3)
            HStack(spacing: 12) {
                Button("playlist_server_link_sync_now") {
                    PlaylistServerLinkSync.shared.reconcileSoon(linkID: link.id)
                }
                .disabled(source == nil)
                Button("playlist_server_link_unlink", role: .destructive) {
                    PlaylistServerLinkStore.shared.remove(linkID: link.id)
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderless)
            .padding(.top, 2)
        }
        .padding(.vertical, 2)
    }
}
