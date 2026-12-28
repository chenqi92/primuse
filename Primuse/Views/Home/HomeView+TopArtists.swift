import PrimuseKit
import SwiftUI

extension HomeView {
    /// 「常听艺术家」画成人像卡片时的样子。标题、位数、横排几行、网格都和圆形头像那一种（`artistsSection`）一样，
    /// 点进去的也是同一张艺术家页。
    func artistCardsSection(_ style: HomeSectionLayoutStyle, cardStyle rawCardStyle: HomeArtistStyle = .portraitCard) -> some View {
        let artists = model.snapshot.topArtists
        let ranked = model.snapshot.topArtistsHasHistory
        let titleKey: LocalizedStringKey = ranked ? "home_top_artists_title" : "tab_artists"
        let cardStyle = rawCardStyle.resolvedCardStyle

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(titleKey).font(.title3).fontWeight(.bold)
                Spacer()
                if !editorMode { homeViewAllLink(.topArtists, id: "home.topArtists.viewAll") }
            }
            .padding(.horizontal, 20)

            if style == .grid {
                HomeSectionGrid(
                    section: .topArtists, items: artists, chosenCount: chosenItemCount(.topArtists),
                    baseCount: defaultItemCount(.topArtists), rowSpacing: 20, artistStyle: cardStyle
                ) { artist, shown in
                    let rank = ranked ? shown.firstIndex(where: { $0.id == artist.id }).map { shown.distance(from: shown.startIndex, to: $0) + 1 } : nil
                    artistCardLink(artist, rank: rank, cardStyle: cardStyle)
                }
                .padding(.horizontal, 20)
                // iPhone Duo 竖栏:最右一列卡片伸进竖栏,系统的玻璃胶囊浮在上面。
                .pmCoversExtendUnderVerticalBar()
            } else {
                let side = coverCardWidth(for: .topArtists)
                let shown = Array(artists.prefix(sectionItemCount(.topArtists)))
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(
                        rows: carouselRows(
                            .topArtists,
                            height: HomeArtistPortraitCard.carouselRowHeight(width: side),
                            itemCount: shown.count
                        ),
                        spacing: 14
                    ) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, artist in
                            artistCardLink(artist, side: side, rank: ranked ? index + 1 : nil, cardStyle: cardStyle)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .pmStopsAtVerticalBar()
            }
        }
    }

    private func artistCardLink(_ artist: Artist, side: CGFloat? = nil, rank: Int? = nil, cardStyle: HomeArtistStyle = .portraitCard) -> some View {
        NavigationLink(value: artist) {
            HomeArtistPortraitCard(
                artist: artist,
                side: side,
                detail: LibraryCountText.songs(artist.songCount),
                rank: rank,
                cardStyle: cardStyle
            )
        }
        .buttonStyle(.pmPressable)
    }

    /// 同 `topArtistsForHome`:可见艺人里名字与听过的艺人一字不差的那位(按听的先后、去重),
    /// 不到 `limit` 位时按艺人列表的顺序补上没出现过的。
    nonisolated static func catalogTopArtists(
        reader: LibraryCatalogReader,
        historyNames: [String],
        limit: Int
    ) async throws -> [Artist] {
        try await reader.read { catalog in
            let keys = try catalog.artistKeys(visibleOnly: true).keys
            var result: [Artist] = []
            var seen = Set<String>()
            if !historyNames.isEmpty {
                let visibleKeys = Set(keys)
                var byName: [String: Artist?] = [:]
                for name in historyNames {
                    if byName[name] == nil {
                        let id = LibraryCatalogReader.artistIDs(forNames: [name]).first
                        let artist = try id.flatMap { try catalog.artistKey(id: $0) }
                            .flatMap { visibleKeys.contains($0) ? $0 : nil }
                            .flatMap { try catalog.artists(keys: [$0], visibleCounts: true).first }
                        byName[name] = .some(artist?.name == name ? artist : nil)
                    }
                    if let artist = byName[name] ?? nil, seen.insert(artist.id).inserted {
                        result.append(artist)
                    }
                }
            }
            var start = 0
            while result.count < limit, start < keys.count {
                let end = min(keys.count, start + max(limit, 64))
                for artist in try catalog.artists(keys: keys[start..<end], visibleCounts: true)
                where seen.insert(artist.id).inserted {
                    result.append(artist)
                    if result.count >= limit { break }
                }
                start = end
            }
            return result
        }
    }
}
