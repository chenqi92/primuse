import SwiftUI
import PrimuseKit

/// 歌单页一次重画里要读好几遍整张歌单(行、头图、续听、几个按钮的「有没有」)。每读一遍都是在主线程上按 id 从曲库目录
/// 取出全部成员,几千首的歌单一次重画就卡上好几百毫秒。内容没变就用上一次读的。
final class PlaylistRowsCache {
    struct Key: Equatable {
        let content: MusicLibrary.PlaylistContentVersion
        let playlistID: String
        /// 下面几样内容版本不管:置顶的歌排在最前面,停用的源、本机移除的歌不显示,目录提交过几批、交过几批写入。
        let pinned: [String] // crash-pattern: allow song-id-collection-property 用户在这一张歌单里手动置顶的几首
        let disabledSources: Set<String>
        let exclusions: UInt64
        let catalogSongs: UInt64
        let queuedWrites: UInt64

        /// 用上一次读的时也要跟着曲库重画:要看的几个版本每次都在这里读,重画的登记不靠真去读一遍。
        @MainActor
        init(library: MusicLibrary, playlistID: String) {
            content = library.playlistContentVersion
            self.playlistID = playlistID
            pinned = library.pinnedSongIDs(forPlaylist: playlistID)
            disabledSources = library.disabledPlaybackSourceIDs
            _ = library.deviceLocalExcludedSongIdentities.isEmpty // 版本号不登记观察,在这里登记
            exclusions = library.deviceLocalExclusionRevision
            catalogSongs = library.catalogHost?.revisions.songs ?? 0
            queuedWrites = library.catalogHost?.pendingWrites.lastSequence ?? 0
        }
    }

    /// 读回来的行;`isComplete` 为假时曲库那一刻答不全(还没装好、没读出来),只用这一次,不记。
    typealias Read = (entries: [MusicLibrary.PlaylistEntry], isComplete: Bool)

    private var cachedKey: Key?
    private var cachedEntries: [MusicLibrary.PlaylistEntry] = []
    private var cachedSongs: [Song]? // crash-pattern: allow library-array-property 正打开的这一张歌单的歌,至多 maxMaterializedRows 首,离开页面即放

    @MainActor
    static func read(_ library: MusicLibrary, playlistID: String) -> Read {
        let failures = library.catalogByIDReadFailureCount
        let answers = library.rangeLookupOutsideTheModel != nil && library.queuedSongFieldEdits.isEmpty
        let entries = library.entries(forPlaylist: playlistID)
        return (entries, answers && library.catalogByIDReadFailureCount == failures)
    }

    func entries(for key: Key, read: () -> Read) -> [MusicLibrary.PlaylistEntry] {
        if key == cachedKey { return cachedEntries }
        let found = read()
        cachedKey = found.isComplete ? key : nil
        cachedEntries = found.isComplete ? found.entries : []
        cachedSongs = nil
        return found.entries
    }

    /// 其中的歌,同 `MusicLibrary.playlistSongs`:歌单顺序,至多 `LibraryScale.maxMaterializedRows` 首。
    func songs(for key: Key, read: () -> Read) -> [Song] {
        if key == cachedKey, let cachedSongs { return cachedSongs }
        var found: [Song] = []
        for case .song(let song) in entries(for: key, read: read) {
            found.append(song)
            if found.count == LibraryScale.maxMaterializedRows { break }
        }
        if key == cachedKey { cachedSongs = found }
        return found
    }
}

extension PlaylistDetailView {
    /// 这张歌单的全部行,同 `library.entries(forPlaylist:)`。
    var playlistEntries: [MusicLibrary.PlaylistEntry] {
        rowsCache.entries(for: .init(library: library, playlistID: playlist.id)) {
            PlaylistRowsCache.read(library, playlistID: playlist.id)
        }
    }

    /// 歌单里存着的顺序 —— 手动重排改的是它,不跟随显示排序。
    var storedSongs: [Song] {
        rowsCache.songs(for: .init(library: library, playlistID: playlist.id)) {
            PlaylistRowsCache.read(library, playlistID: playlist.id)
        }
    }
}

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
                availableIDs: Set(playlistEntries.map(\.id))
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
