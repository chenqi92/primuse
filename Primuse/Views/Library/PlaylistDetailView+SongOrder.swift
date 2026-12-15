import SwiftUI
import PrimuseKit

/// 歌单里歌的先后写回:本机歌单在本机改,服务器歌单写回服务器,写了就回到「歌单自己的顺序」。
extension PlaylistDetailView {
    var reorderSource: MusicSource? {
        guard !(currentPlaylist ?? playlist).allowsManualSongOrder else { return nil }
        return ServerPlaylistReorderService.source(for: playlist.id, sourcesStore: sourcesStore)
    }

    var allowsReordering: Bool {
        (currentPlaylist ?? playlist).allowsManualSongOrder || reorderSource != nil
    }

    var canRestoreFolderOrder: Bool {
        currentPlaylist?.usesManualFolderOrder == true
    }

    @ViewBuilder
    var restoreFolderOrderButton: some View {
        if let original = currentPlaylist, original.usesManualFolderOrder, let binding = original.folderBinding {
            Button("library_sections_restore_default_order", systemImage: "arrow.counterclockwise") {
                guard let source = sourcesStore.sources.first(where: { binding.matches(source: $0) }) else {
                    showScrapeFeedback(String(localized: "source_unavailable"), systemImage: "exclamationmark.circle", color: .red)
                    return
                }
                isRestoringFolderOrder = true
                Task {
                    defer { isRestoringFolderOrder = false }
                    let restored = await library.restoreFolderPlaylistOrder(
                        original, source: source, syncIndex: scanService?.syncStates[source.id]?.index
                    )
                    if restored {
                        displaySortRawValue = ""
                    } else {
                        showScrapeFeedback(String(localized: "source_file_action_failed"), systemImage: "exclamationmark.circle", color: .red)
                    }
                }
            }
            .disabled(isRestoringFolderOrder)
            .accessibilityIdentifier("playlistDetail.restoreFolderOrder")
        }
    }

    func finishSongReordering() {
        defer { songOrderDraft = nil }
        guard let songOrderDraft,
              let order = songOrderDraft.changedOrder(
                availableIDs: Set(library.entries(forPlaylist: playlist.id).map(\.id))
              ) else { return }
        commitSongOrder(order)
    }

    /// 返回有没有写(服务器歌单写不了时不写)。
    @discardableResult
    func commitSongOrder(_ order: [String]) -> Bool {
        guard let currentPlaylist else { return false }
        if currentPlaylist.allowsManualSongOrder {
            library.reorderPlaylistSongs(playlistID: playlist.id, listedOrder: order)
        } else if reorderSource == nil || !reorderOnServer(order) {
            return false
        }
        displaySortRawValue = ""
        return true
    }
}
