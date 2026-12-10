#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

/// Mac 右键菜单里的「添加到歌单」:子菜单直接列出歌单(`PlaylistQuickAddTargets`),点一下就加,
/// 不再先弹一张表。最上面「新建歌单…」,歌单多时最下面「其他歌单…」打开原来那张表。
@MainActor
enum MacPlaylistQuickAddMenu {
    @MainActor
    private final class ActionTrampoline: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
        @objc func invoke(_ sender: Any?) { handler() }
    }

    /// 一首或几首歌的「添加到歌单」(原生右键菜单)。已经在某个歌单里的那首打勾、不能再点。
    static func item(
        songs: [Song],
        library: MusicLibrary,
        sourcesStore: SourcesStore?,
        sourceManager: SourceManager?,
        onMore: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let targets = PlaylistQuickAddTargets.make(
            songs: songs, library: library, sourcesStore: sourcesStore, sourceManager: sourceManager
        )
        let songIDs = songs.map(\.id)
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.addItem(action(String(localized: "playlist_quick_add_new"), symbol: "plus") {
            promptNewPlaylist { _ = PlaylistQuickAdd.createPlaylist(named: $0, adding: songIDs, library: library) }
        })
        if !targets.local.isEmpty {
            submenu.addItem(.separator())
            for playlist in targets.local {
                let added = songIDs.count == 1 && library.contains(songID: songIDs[0], inPlaylist: playlist.id)
                let entry = action(playlist.name) {
                    PlaylistQuickAdd.add(songIDs: songIDs, to: playlist, library: library)
                }
                entry.state = added ? .on : .off
                entry.isEnabled = !added
                submenu.addItem(entry)
            }
        }
        if !targets.server.isEmpty, let sourcesStore, let sourceManager {
            submenu.addItem(.separator())
            submenu.addItem(.sectionHeader(title: targets.serverTitle ?? String(localized: "playlist_kind_server_mirror")))
            for playlist in targets.server {
                let added = songIDs.count == 1 && library.contains(songID: songIDs[0], inPlaylist: playlist.id)
                let entry = action(playlist.name) {
                    PlaylistQuickAdd.addToServer(
                        songs, playlist: playlist, library: library,
                        sourcesStore: sourcesStore, sourceManager: sourceManager
                    )
                }
                entry.state = added ? .on : .off
                entry.isEnabled = !added
                submenu.addItem(entry)
            }
        }
        if targets.hasMoreLocal {
            submenu.addItem(.separator())
            submenu.addItem(action(String(localized: "playlist_quick_add_more"), symbol: "ellipsis.circle", perform: onMore))
        }
        return container(submenu)
    }

    /// 多选的「添加到歌单」(批量右键菜单):新建歌单,或直接列本地歌单,按页面列表的先后加;
    /// 服务器歌单在「其他歌单…」那张表里。
    static func batchItem(quickAdd: SongBatchQuickAdd, onMore: @escaping @MainActor () -> Void) -> NSMenuItem {
        let targets = PlaylistQuickAddTargets.make(songs: [], library: quickAdd.library, sourcesStore: nil, sourceManager: nil)
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.addItem(action(String(localized: "playlist_quick_add_new"), symbol: "plus") {
            promptNewPlaylist(for: quickAdd)
        })
        submenu.addItem(.separator())
        for playlist in targets.local {
            submenu.addItem(action(playlist.name) { quickAdd.add(playlist) })
        }
        if !targets.local.isEmpty { submenu.addItem(.separator()) }
        submenu.addItem(action(String(localized: "playlist_quick_add_more"), symbol: "ellipsis.circle", perform: onMore))
        return container(submenu)
    }

    /// 多选时的「新建歌单…」:建好后把选中的歌加进去。
    static func promptNewPlaylist(for quickAdd: SongBatchQuickAdd) {
        promptNewPlaylist { name in
            quickAdd.add(quickAdd.library.createPlaylist(name: name))
        }
    }

    /// 「新建歌单…」:问一个名字,给了名字才建。
    static func promptNewPlaylist(_ create: @escaping @MainActor (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = String(localized: "new_playlist")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = String(localized: "playlist_name")
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "create"))
        alert.addButton(withTitle: String(localized: "cancel"))
        alert.window.initialFirstResponder = field
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { create(name) }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated { finish(response) }
            }
        } else {
            finish(alert.runModal())
        }
    }

    private static func container(_ submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "add_to_playlist"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "text.badge.plus", accessibilityDescription: nil)
        item.submenu = submenu
        return item
    }

    private static func action(
        _ title: String,
        symbol: String? = nil,
        perform: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let trampoline = ActionTrampoline(perform)
        let item = NSMenuItem(title: title, action: #selector(ActionTrampoline.invoke(_:)), keyEquivalent: "")
        item.target = trampoline
        item.representedObject = trampoline
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }
}

/// SwiftUI 右键菜单(歌单、专辑、艺人、智能歌单、搜索结果的行)里的同一个子菜单。
/// 单独成一个视图:菜单弹出来时才读歌单,建行时不读。
struct MacPlaylistQuickAddMenuContent: View {
    let song: Song
    /// 「其他歌单…」:打开原来那张挑歌单的表。
    let onMore: () -> Void
    @Environment(MusicLibrary.self) private var library
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(SourceManager.self) private var sourceManager: SourceManager?

    var body: some View {
        let targets = PlaylistQuickAddTargets.make(
            songs: [song], library: library, sourcesStore: sourcesStore, sourceManager: sourceManager
        )
        Menu {
            Button {
                let songID = song.id
                MacPlaylistQuickAddMenu.promptNewPlaylist {
                    _ = PlaylistQuickAdd.createPlaylist(named: $0, adding: [songID], library: library)
                }
            } label: {
                Label("playlist_quick_add_new", systemImage: "plus")
            }
            if !targets.local.isEmpty {
                Divider()
                ForEach(targets.local) { playlist in
                    entry(playlist) { PlaylistQuickAdd.add(songIDs: [song.id], to: playlist, library: library) }
                }
            }
            if !targets.server.isEmpty, let sourcesStore, let sourceManager {
                Section(targets.serverTitle ?? String(localized: "playlist_kind_server_mirror")) {
                    ForEach(targets.server) { playlist in
                        entry(playlist) {
                            PlaylistQuickAdd.addToServer(
                                [song], playlist: playlist, library: library,
                                sourcesStore: sourcesStore, sourceManager: sourceManager
                            )
                        }
                    }
                }
            }
            if targets.hasMoreLocal {
                Divider()
                Button(action: onMore) {
                    Label("playlist_quick_add_more", systemImage: "ellipsis.circle")
                }
            }
        } label: {
            Label(String(localized: "add_to_playlist"), systemImage: "text.badge.plus")
                .labelStyle(.titleAndIcon)
        }
    }

    @ViewBuilder
    private func entry(_ playlist: Playlist, add: @escaping () -> Void) -> some View {
        if library.contains(songID: song.id, inPlaylist: playlist.id) {
            Button {} label: { Label { Text(verbatim: playlist.name) } icon: { Image(systemName: "checkmark") } }
                .disabled(true)
        } else {
            Button(action: add) { Text(verbatim: playlist.name) }
        }
    }
}

/// 多选时右键菜单(「已选择 N 首」那一组)里的「添加到歌单」:直接列本地歌单,其余在「其他歌单…」那张表里。
struct MacBatchPlaylistQuickAddMenuContent: View {
    let quickAdd: SongBatchQuickAdd
    let onMore: () -> Void

    var body: some View {
        let targets = PlaylistQuickAddTargets.make(
            songs: [], library: quickAdd.library, sourcesStore: nil, sourceManager: nil
        )
        Menu {
            Button {
                MacPlaylistQuickAddMenu.promptNewPlaylist(for: quickAdd)
            } label: {
                Label("playlist_quick_add_new", systemImage: "plus")
            }
            Divider()
            ForEach(targets.local) { playlist in
                Button { quickAdd.add(playlist) } label: { Text(verbatim: playlist.name) }
            }
            if !targets.local.isEmpty { Divider() }
            Button(action: onMore) {
                Label("playlist_quick_add_more", systemImage: "ellipsis.circle")
            }
        } label: {
            Label(String(localized: "add_to_playlist"), systemImage: "text.badge.plus")
                .labelStyle(.titleAndIcon)
        }
    }
}
#endif
