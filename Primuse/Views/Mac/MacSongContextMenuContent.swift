#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

enum MacSongContextMenuItemID: String, Equatable, Sendable {
    case play
    case insertNext
    case addToQueue
    case showInLibrary
    case songInfo
    case copyTitle
    case scrape
    case editTags
    case editLyrics
    case rereadTags
    case addToPlaylist
    case similarSongs
    case moveListeningKind
    case shuffleLink
    case offlineActions
    case feedback
    case share
    case batchSelect
    case togglePin
    case removeFromPlaylist
}

/// 跨歌曲页、专辑详情、艺人详情、歌单详情、智能歌单详情与搜索结果页统一复用的 macOS 单曲右键菜单。
/// 与外层 `SongSelectionAwareContextMenu` 配合使用时自动支持多选批量操作。
struct MacSongContextMenuContent: View {
    let song: Song
    var selection: SongSelectionModel? = nil
    let onPlay: (Song) -> Void
    var onShowInLibrary: ((Song) -> Void)? = nil
    var onAddToPlaylist: ((Song) -> Void)? = nil
    let onPerformAction: (Song, SongRowActionRequest.Action) -> Void
    var pinState: Bool? = nil
    var onTogglePin: ((Song, Bool) -> Void)? = nil
    var onRemoveFromPlaylist: ((Song) -> Void)? = nil

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourceManager.self) private var sourceManager

    static func visibleItemIDs(
        isAppleMusicSystemSong: Bool,
        isMusic: Bool,
        isSelectionActive: Bool,
        hasSelectionModel: Bool,
        hasShowInLibrary: Bool = false,
        hasPinToggle: Bool = false,
        canRemoveFromPlaylist: Bool = false
    ) -> [MacSongContextMenuItemID] {
        var items: [MacSongContextMenuItemID] = [.play, .insertNext, .addToQueue]
        if hasShowInLibrary { items.append(.showInLibrary) }
        items.append(contentsOf: [
            .songInfo, .copyTitle, .scrape, .editTags, .editLyrics, .rereadTags, .addToPlaylist,
        ])
        if isMusic { items.append(.similarSongs) }
        items.append(contentsOf: [.moveListeningKind, .shuffleLink])
        if !isAppleMusicSystemSong { items.append(.offlineActions) }
        items.append(contentsOf: [.feedback, .share])
        if hasSelectionModel && !isSelectionActive { items.append(.batchSelect) }
        if hasPinToggle { items.append(.togglePin) }
        if canRemoveFromPlaylist { items.append(.removeFromPlaylist) }
        return items
    }

    var body: some View {
        let latest = library.song(id: song.id) ?? song

        Section {
            Button {
                onPlay(latest)
            } label: {
                Label(String(localized: "play"), systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.insertNextInQueue([latest])
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.appendToQueue([latest])
            } label: {
                Label(String(localized: "add_to_queue"), systemImage: "text.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)
        }

        Section {
            if let onShowInLibrary {
                Button {
                    onShowInLibrary(latest)
                } label: {
                    Label("show_in_library", systemImage: "music.note.list")
                        .labelStyle(.titleAndIcon)
                }
            }

            Button {
                onPerformAction(latest, .info)
            } label: {
                Label(String(localized: "song_info"), systemImage: "info.circle")
                    .labelStyle(.titleAndIcon)
            }

            SongCopyTitleButton(song: latest)

            MacSongMetadataMenuItems(song: latest) { action in
                onPerformAction(library.song(id: song.id) ?? latest, action)
            }

            MacPlaylistQuickAddMenuContent(song: latest) {
                if let onAddToPlaylist {
                    onAddToPlaylist(latest)
                } else {
                    onPerformAction(latest, .addToPlaylist)
                }
            }

            if SpokenWordStore.shared.isMusic(latest) {
                Button {
                    onPerformAction(latest, .similar)
                } label: {
                    Label(String(localized: "similar_songs"), systemImage: "sparkles")
                        .labelStyle(.titleAndIcon)
                }
            }

            ListeningKindMoveButtons(current: SpokenWordStore.shared.kind(for: latest)) { kind in
                SpokenWordStore.shared.move([library.song(id: song.id) ?? latest], to: kind)
                library.refreshContentClassification()
            }

            SongShuffleLinkMenu(songID: latest.id)
        }

        if latest.sourceID != AppleMusicLibraryService.systemSourceID {
            Section {
                SongOfflineActionButtons(
                    song: latest,
                    snapshot: sourceManager.offlineAudioSnapshotEntry(for: latest).snapshot
                )
                .task(id: latest.id) {
                    await sourceManager.ensureOfflineAudioSnapshot(for: latest)
                }
            }
        }

        Section {
            SongFeedbackMenuButtons(songID: latest.id)

            Button {
                onPerformAction(latest, .share)
            } label: {
                Label(String(localized: "share"), systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
            }

            if let selection, !selection.isActive {
                Button {
                    selection.activate(seed: latest.id)
                } label: {
                    Label("batch_select", systemImage: "checkmark.circle")
                        .labelStyle(.titleAndIcon)
                }
            }

            if let pinState, let onTogglePin {
                Button {
                    onTogglePin(latest, !pinState)
                } label: {
                    Label(
                        pinState ? "playlist_unpin" : "radio_manage_pin_top",
                        systemImage: pinState ? "pin.slash" : "arrow.up.to.line"
                    )
                    .labelStyle(.titleAndIcon)
                }
            }

            if let onRemoveFromPlaylist {
                Button(role: .destructive) {
                    onRemoveFromPlaylist(latest)
                } label: {
                    Label("remove_from_playlist", systemImage: "trash")
                        .labelStyle(.titleAndIcon)
                }
            }
        }
    }
}

/// 原生 AppKit `NSTableView`（歌曲页与艺人全部歌曲页）与 SwiftUI `MacSongContextMenuContent` 的统一入口：
/// 在 `MacSongContextMenuBuilder.buildMenu` 基础上补齐「相似歌曲」与「批量选择」菜单项，消除双栈菜单漂移。
@MainActor
enum MacUnifiedSongNSMenu {
    @MainActor
    private final class Trampoline: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
        @objc func invoke(_ sender: Any?) { handler() }
    }

    static func build(
        for song: Song,
        library: MusicLibrary,
        player: AudioPlayerService,
        sourceManager: SourceManager,
        sourcesStore: SourcesStore,
        backfill: MetadataBackfillService,
        selection: SongSelectionModel? = nil,
        actions: MacSongContextMenuActions,
        onSimilar: (@MainActor (Song) -> Void)? = nil
    ) -> NSMenu {
        let latest = library.song(id: song.id) ?? song
        let menu = MacSongContextMenuBuilder.buildMenu(
            for: song,
            library: library,
            player: player,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            backfill: backfill,
            actions: actions
        )

        if let onSimilar, SpokenWordStore.shared.isMusic(latest) {
            let similarItem = makeItem(
                title: String(localized: "similar_songs"),
                symbol: "sparkles"
            ) {
                onSimilar(library.song(id: song.id) ?? latest)
            }
            if let playlistIndex = menu.items.firstIndex(where: { $0.hasSubmenu && $0.title == String(localized: "add_to_playlist") }) {
                menu.insertItem(similarItem, at: playlistIndex + 1)
            } else {
                let secondSeparator = menu.items.enumerated().dropFirst(4).first(where: { $0.element.isSeparatorItem })?.offset
                menu.insertItem(similarItem, at: secondSeparator ?? menu.items.count)
            }
        }

        if let selection, !selection.isActive {
            let selectItem = makeItem(
                title: String(localized: "batch_select"),
                symbol: "checkmark.circle"
            ) {
                selection.activate(seed: latest.id)
            }
            menu.addItem(selectItem)
        }

        return menu
    }

    private static func makeItem(
        title: String,
        symbol: String,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let trampoline = Trampoline(action)
        let item = NSMenuItem(title: title, action: #selector(Trampoline.invoke(_:)), keyEquivalent: "")
        item.target = trampoline
        item.representedObject = trampoline
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.isEnabled = true
        return item
    }
}
#endif
