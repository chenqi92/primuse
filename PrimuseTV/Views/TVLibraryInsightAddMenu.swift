import PrimuseKit
import SwiftUI

struct TVArtistHeading: View {
    let name: String
    let addIntro: LibraryInsightAddMenu
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 18) {
            Text(verbatim: name)
                .tvFont(.pageTitle)
                .foregroundStyle(TVColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Menu {
                ArtistFavoriteAction(name: name)
                addIntro
            } label: { TVDetailMoreMenuLabel(focused: isFocused) }
            .menuStyle(.button)
            .buttonStyle(TVBareButtonStyle())
            .focused($isFocused)
            .focusEffectDisabled()
            .accessibilityLabel(Text("more"))
            .accessibilityIdentifier("tv.artist.more")
        }
    }
}

struct TVDetailMoreMenuLabel: View {
    let focused: Bool

    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
            .frame(width: 36, height: 36)
            .padding(18)
            .background(focused ? TVColor.focusFill : TVColor.surfaceStrong)
            .tvFocusRing(focused, radius: 14, scale: 1.04, lift: 6)
    }
}

extension TVAlbumDetailView {
    /// 「关于这张专辑」:`songs` 为空时只是身份(专辑名 + 艺人),按下生成时再带上曲目与风格。
    static func insightSubject(album: TVAlbum, songs: [TVSong], library: MusicLibrary? = nil) -> LibraryInsightSubject {
        let artist = album.artist == String(localized: "unknown_artist") ? "" : album.artist
        return .album(
            title: album.title,
            artist: artist,
            year: album.year > 0 ? album.year : nil,
            genres: library.map { library in
                LibraryInsightSubject.topGenres(songs.map { library.song(id: $0.id)?.genre })
            } ?? [],
            tracks: songs.map(\.title)
        )
    }
}
