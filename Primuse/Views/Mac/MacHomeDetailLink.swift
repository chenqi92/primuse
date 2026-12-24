#if os(macOS)
import SwiftUI
import PrimuseKit

/// 首页卡片上进专辑、艺人、歌单、资料库播客节目的那一下。macOS 26 起是 value 式 `NavigationLink`;
/// macOS 15 上是点按面,由详情栈收到通知后压栈(标题栏、播放页进专辑也走这条),原因见 `PMScrollingButton`。
struct MacHomeDetailLink<Label: View>: View {
    private enum Target {
        case album(Album)
        case artist(Artist)
        case playlist(Playlist)
        case smartPlaylist(SmartPlaylist)
        case libraryPodcastShow(MacSpokenWordBookDestination)
    }

    private let target: Target
    private let label: Label

    init(album: Album, @ViewBuilder label: () -> Label) {
        target = .album(album)
        self.label = label()
    }

    init(artist: Artist, @ViewBuilder label: () -> Label) {
        target = .artist(artist)
        self.label = label()
    }

    init(playlist: Playlist, @ViewBuilder label: () -> Label) {
        target = .playlist(playlist)
        self.label = label()
    }

    init(smartPlaylist: SmartPlaylist, @ViewBuilder label: () -> Label) {
        target = .smartPlaylist(smartPlaylist)
        self.label = label()
    }

    init(libraryPodcastShowID showID: String, @ViewBuilder label: () -> Label) {
        target = .libraryPodcastShow(MacSpokenWordBookDestination(bookID: showID, collection: .localPodcasts))
        self.label = label()
    }

    var body: some View {
        if PMScrollingControls.usesButtons {
            switch target {
            case .album(let album):
                NavigationLink(value: album) { label }
                    .buttonStyle(.plain)
            case .artist(let artist):
                NavigationLink(value: artist) { label }
                    .buttonStyle(.plain)
            case .playlist(let playlist):
                NavigationLink(value: playlist) { label }
                    .buttonStyle(.plain)
            case .smartPlaylist(let playlist):
                NavigationLink(value: playlist) { label }
                    .buttonStyle(.plain)
            case .libraryPodcastShow(let destination):
                NavigationLink(value: destination) { label }
                    .buttonStyle(.plain)
            }
        } else {
            label.pmScrollingTapSurface(action: open)
        }
    }

    private func open() {
        switch target {
        case .album(let album):
            NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: album)
        case .artist(let artist):
            NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
        case .playlist(let playlist):
            NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: playlist)
        case .smartPlaylist(let playlist):
            NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: playlist)
        case .libraryPodcastShow(let destination):
            destination.openInDetailStack()
        }
    }
}
#endif
