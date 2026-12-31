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

/// 「新建」菜单里能选的几种歌单。
enum PlaylistCreationRequest: String, CaseIterable, Identifiable {
    case playlist
    case rating
    case ai
    case smart

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .playlist: "new_playlist"
        case .rating: "new_rating_playlist"
        case .ai: "new_ai_smart_playlist"
        case .smart: "new_rule_smart_playlist"
        }
    }

    var systemImage: String {
        switch self {
        case .playlist: "music.note.list"
        case .rating: "star"
        case .ai: "sparkles"
        case .smart: "slider.horizontal.3"
        }
    }
}

#if os(iOS)
private extension Optional where Wrapped == PlaylistCreationRequest {
    /// 普通歌单只问个名字,用系统提示框。
    var asksForName: Bool {
        get { self == .playlist }
        set {
            if newValue { self = .playlist } else if self == .playlist { self = nil }
        }
    }

    /// 其余几种各有一页。
    var editor: PlaylistCreationRequest? {
        get { self == .playlist ? nil : self }
        set {
            if newValue != nil || self != .playlist { self = newValue }
        }
    }
}
#endif

/// 「新建」菜单里的几种歌单:iPhone、iPad 歌单页的「+」,Mac 歌单页和侧栏的「+」都用这一份。
struct PlaylistCreationMenuItems: View {
    let select: (PlaylistCreationRequest) -> Void

    var body: some View {
        ForEach(PlaylistCreationRequest.allCases) { request in
            Button { select(request) } label: { Label(request.titleKey, systemImage: request.systemImage) }
        }
    }
}

/// 歌单页「新建」的几种：普通、按评分、AI、规则。输入框和编辑页关上之后打开刚建的那一个。
struct PlaylistCreationModifier: ViewModifier {
    @Binding var request: PlaylistCreationRequest?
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
            .alert("new_playlist", isPresented: $request.asksForName) {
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
            .sheet(item: $request.editor, onDismiss: openCreated) { editor(for: $0) }
            #elseif os(macOS)
            .sheet(item: $request, onDismiss: {
                name = ""
                description = ""
                openCreated()
            }, content: { editor(for: $0) })
            #endif
    }

    @ViewBuilder
    private func editor(for request: PlaylistCreationRequest) -> some View {
        switch request {
        case .playlist:
            #if os(macOS)
            MacNewPlaylistSheet(
                name: $name,
                description: $description,
                onCancel: { self.request = nil },
                onCreate: { name in
                    created = CreatedPlaylist.create(named: name, description: description, in: library)
                    self.request = nil
                }
            )
            #endif
        case .rating:
            RatingPlaylistCreatorView { created = $0 }
                #if os(macOS)
                .macLibraryPage(.smartPlaylistEditor)
                #endif
        case .smart:
            SmartPlaylistEditorView(existing: nil) { created = .smart($0) }
                #if os(macOS)
                .macLibraryPage(.smartPlaylistEditor)
                #endif
        case .ai:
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

#if os(macOS)
extension Notification.Name {
    /// 侧栏「+」菜单选了一种新建的歌单,`object` 是 `PlaylistCreationRequest`。
    static let primuseSidebarRequestNewPlaylist = Notification.Name("primuse.sidebar.newPlaylist")
}

/// 侧栏「+」菜单里新建的歌单:侧栏只发通知,输入框和编辑页挂在主窗口上,建好换到它那一页。
struct MacSidebarPlaylistCreation: ViewModifier {
    let open: (CreatedPlaylist) -> Void
    @State private var request: PlaylistCreationRequest?

    func body(content: Content) -> some View {
        content
            .modifier(PlaylistCreationModifier(request: $request, openOnMac: open))
            .onReceive(NotificationCenter.default.publisher(for: .primuseSidebarRequestNewPlaylist)) { notification in
                request = notification.object as? PlaylistCreationRequest
            }
    }
}
#endif
