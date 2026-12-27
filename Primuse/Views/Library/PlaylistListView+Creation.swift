import PrimuseKit
import SwiftUI

/// 刚建好的那一个歌单：关掉输入框就打开它，接着往里加歌、换封面。
enum CreatedPlaylist: Hashable {
    case playlist(Playlist)
    case smart(SmartPlaylist)

    /// 名字只有空白时不建。曲库还没装载完时只是先记下来，这会儿打不开，返回 nil。
    @MainActor
    static func create(named name: String, description: String = "", in library: MusicLibrary) -> CreatedPlaylist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let created = CreatedPlaylist.playlist(library.createPlaylist(name: trimmed, descriptionText: description))
        return created.isListed(in: library) ? created : nil
    }

    @MainActor
    func isListed(in library: MusicLibrary) -> Bool {
        switch self {
        case .playlist(let playlist): library.playlist(id: playlist.id) != nil
        case .smart(let smart): library.smartPlaylists.contains { $0.id == smart.id }
        }
    }
}

/// 歌单页「新建」的三种：普通、AI、规则。输入框和编辑页关上之后打开刚建的那一个。
struct PlaylistCreationModifier: ViewModifier {
    @Binding var showsNewPlaylist: Bool
    @Binding var showsSmartEditor: Bool
    @Binding var showsAIEditor: Bool
    #if os(macOS)
    /// 侧栏里新建的换到它那一页；不给时压在当前这一页上面。
    var openOnMac: ((CreatedPlaylist) -> Void)?
    #endif
    @Environment(MusicLibrary.self) private var library
    @State private var name = ""
    /// 编辑页还开着时先记在这里，等它收起来再打开。
    @State private var created: CreatedPlaylist?
    #if os(iOS)
    @State private var opened: CreatedPlaylist?
    #else
    @State private var description = ""
    #endif

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .alert("new_playlist", isPresented: $showsNewPlaylist) {
                TextField("playlist_name", text: $name)
                Button("cancel", role: .cancel) { name = "" }
                Button("create") {
                    open(CreatedPlaylist.create(named: name, in: library))
                    name = ""
                }
            }
            .navigationDestination(item: $opened) { opened in
                switch opened {
                case .playlist(let playlist):
                    PlaylistDetailView(playlist: playlist).mediaZoomDestination(.playlist, id: playlist.id)
                case .smart(let smart):
                    SmartPlaylistDetailView(smartPlaylistID: smart.id).mediaZoomDestination(.smartPlaylist, id: smart.id)
                }
            }
            #elseif os(macOS)
            .sheet(isPresented: $showsNewPlaylist, onDismiss: {
                name = ""
                description = ""
                openCreated()
            }, content: {
                MacNewPlaylistSheet(
                    name: $name,
                    description: $description,
                    onCancel: { showsNewPlaylist = false },
                    onCreate: { name in
                        created = CreatedPlaylist.create(named: name, description: description, in: library)
                        showsNewPlaylist = false
                    }
                )
            })
            #endif
            .sheet(isPresented: $showsSmartEditor, onDismiss: openCreated) {
                SmartPlaylistEditorView(existing: nil) { created = .smart($0) }
                    #if os(macOS)
                    .macLibraryPage(.smartPlaylistEditor)
                    #endif
            }
            .sheet(isPresented: $showsAIEditor, onDismiss: openCreated) {
                AIPlaylistEditorView(existing: nil) { created = .smart($0) }
                    #if os(macOS)
                    .macLibraryPage(.smartPlaylistEditor)
                    #endif
            }
    }

    private func openCreated() {
        open(created)
        created = nil
    }

    private func open(_ created: CreatedPlaylist?) {
        guard let created, created.isListed(in: library) else { return }
        #if os(iOS)
        opened = created
        #elseif os(macOS)
        if let openOnMac { return openOnMac(created) }
        switch created {
        case .playlist(let playlist): NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: playlist)
        case .smart(let smart): NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: smart)
        }
        #endif
    }
}
