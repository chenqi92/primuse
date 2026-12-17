#if os(tvOS)
import SwiftUI
import PrimuseKit

enum TVHomePage: Identifiable {
    case settings
    case recommendations
    case ranking(HomeListeningPeriod, HomeListeningCategory)
    case genres
    case category(HomeFreeformBlockSource, title: String, sort: HomeFreeformSortOrder, play: Bool)
    case playlist(TVPlaylist)
    case songs(TVBrowseDestination)

    var id: String {
        switch self {
        case .settings: "settings"
        case .recommendations: "recommendations"
        case .ranking(let period, let category): "ranking." + period.rawValue + "." + category.rawValue
        case .genres: "genres"
        case .category(_, let title, _, _): "category." + title
        case .playlist(let list): "playlist." + list.id
        case .songs(let destination): "songs." + destination.id
        }
    }
}

struct TVHomeLinks {
    let focus: FocusState<String?>.Binding
    let open: (TVHomePage, String) -> Void
    let album: (TVAlbum, String) -> Void
    let player: () -> Void
}

struct TVHomeGenreRow: View {
    static let limit = 12
    let genres: [LibraryGenre]
    let links: TVHomeLinks

    var body: some View {
        TVRow(label: String(localized: "tab_genres"), rule: true) {
            ForEach(genres.prefix(Self.limit)) { genre in
                let choice = TVHomeLayout.genre(genre)
                let id = "home.genre." + genre.id
                TVFocusButton(radius: 20, scale: 1.04, lift: 4, action: {
                    links.open(.category(choice.source(), title: genre.name, sort: .recentlyAdded, play: false), id)
                }, focusBinding: links.focus, focusID: id) { _ in
                    TVHomeColorTile(title: genre.name, subtitle: PMString("ext.tv.songsCount", genre.songCount),
                                    icon: choice.icon, tint: Color(hex: choice.tintHex))
                        .frame(width: 330)
                }
            }
            if genres.count > Self.limit {
                TVFocusButton(radius: 20, scale: 1.04, lift: 4, action: {
                    links.open(.genres, "home.genres.all")
                }, focusBinding: links.focus, focusID: "home.genres.all") { _ in
                    TVHomeColorTile(title: String(localized: "see_all"), subtitle: String(localized: "tab_genres"),
                                    icon: "square.grid.2x2", tint: TVColor.brand).frame(width: 330)
                }
            }
        }
    }
}

struct TVHomeGenreList: View {
    @Environment(\.dismiss) private var dismiss
    @State private var selected: TVBrowseDestination?
    let openPlayer: () -> Void

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text("tab_genres").tvFont(.pageTitle).foregroundStyle(TVColor.text)
                    TVGenreBrowser { selected = $0 }
                }.padding(.horizontal, 80).padding(.vertical, 54)
            }
        }
        .onExitCommand { dismiss() }
        .tvFullScreenCover(item: $selected) { TVSongCollectionView(destination: $0, openPlayer: openPlayer) }
    }
}

struct TVHomeCategoryDetail: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: HomeFreeformBlockSource
    let title: String
    let sort: HomeFreeformSortOrder
    let play: Bool
    let openPlayer: () -> Void
    @State private var destination: TVBrowseDestination?
    @State private var failed = false
    @State private var retry = 0
    @State private var started = false

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            if let destination, !destination.songIDs.isEmpty {
                TVSongCollectionView(destination: destination, openPlayer: openPlayer)
            } else if failed || destination != nil {
                TVEmptyState(icon: "music.note", title: title,
                             subtitle: failed ? String(localized: "library_preparing")
                                : TVDiscoveryText.string("home_freeform_slice_empty"),
                             actionTitle: String(localized: "retry"), action: { retry += 1 })
            } else {
                ProgressView()
            }
        }
        .onExitCommand { dismiss() }
        .task(id: "\(store.libraryBrowseRevision).\(store.readableCatalogReader != nil).\(retry)") {
            failed = false
            guard let reader = store.readableCatalogReader else { failed = true; return }
            do {
                let ids = try await reader.read {
                    try $0.freeformCategorySongIDs(source: source, sort: sort, limit: LibraryScale.maxMaterializedRows)
                }
                try Task.checkCancellation()
                destination = TVBrowseDestination(id: title, title: title, songIDs: ids)
                if play, !started, !ids.isEmpty, store.playResolvedQueue(songIDs: ids, shuffled: store.shuffleEnabled) {
                    started = true
                    openPlayer()
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

struct TVHomeCanvas: View {
    let scheme: HomeFreeformScheme
    let links: TVHomeLinks

    var body: some View {
        let rows = TVHomeLayout.rows(scheme)
        if rows.isEmpty && !scheme.showsClassicHero {
            TVPillButton(title: TVDiscoveryText.string("home_freeform_add_block"), systemImage: "plus",
                         focusBinding: links.focus, focusID: "home.add") { links.open(.settings, "home.add") }
        }
        LazyVStack(alignment: .leading, spacing: 36) {
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 36) {
                    ForEach(row.blocks) { block in
                        TVHomeSlice(block: block, links: links)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }
}

private struct TVHomeSlice: View {
    @Environment(TVStore.self) private var store
    let block: HomeFreeformBlock
    let links: TVHomeLinks
    @State private var fetched: [TVHomeItem] = []
    @AppStorage(RecentlyAddedAlbumPolicy.showsExternalAlbumsKey) private var showsExternalAlbums = false
    @State private var loaded = false
    @State private var failed = false
    @State private var retry = 0

    private struct Request: Hashable {
        let block: HomeFreeformBlock
        let library: Int
        let readable: Bool
        let history: Int
        let playlists: String
        let retry: Int
    }

    private var request: Request {
        var history = 0
        var playlists = ""
        switch block.source {
        case .dynamicFeed(.recentlyPlayed): history = store.playHistoryRevision
        case .playlist, .smartPlaylist, .dynamicFeed(.allPlaylists):
            playlists = "\(store.library.playlistCollectionRevision).\(store.library.libraryReviewRevision)"
            if case .smartPlaylist = block.source { history = store.playHistoryRevision }
        default: break
        }
        return Request(block: block, library: store.libraryBrowseRevision, readable: store.readableCatalogReader != nil,
                       history: history, playlists: playlists, retry: retry)
    }

    private var detail: TVHomePage? {
        switch block.source {
        case .genre, .tagValue:
            return .category(block.source, title: block.title, sort: block.sortOrder, play: false)
        case .playlist(let id, _), .smartPlaylist(let id, _, _):
            return store.playlists.first(where: { $0.id == id }).map(TVHomePage.playlist)
        default:
            return nil
        }
    }

    var body: some View {
        // 最近添加与默认首页共用目录修订缓存，切换方案不重复扫描专辑。
        let items = block.source == .dynamicFeed(.recentlyAddedAlbums)
            ? store.recentlyAddedAlbumsForHome(includingExternalSongs: showsExternalAlbums)
                .prefix(block.itemLimit).map(TVHomeItem.album)
            : fetched
        VStack(alignment: .leading, spacing: 16) {
            if block.showsHeader {
                HStack(spacing: 18) {
                    Image(systemName: block.iconName ?? "music.note").foregroundStyle(TVColor.textMuted)
                    Text(verbatim: block.title).tvFont(.sectionTitle).lineLimit(1)
                    Spacer(minLength: 8)
                    if let detail, TVHomeLayout.granularity(block.source) != .summaryCard {
                        let id = block.id + ".all"
                        TVPillButton(title: String(localized: "see_all"), systemImage: "chevron.right",
                                     focusBinding: links.focus, focusID: id) { links.open(detail, id) }
                    }
                }
            }
            if items.isEmpty {
                if failed {
                    TVPillButton(title: String(localized: "retry"), systemImage: "arrow.clockwise") { retry += 1 }
                } else if loaded {
                    Text(TVDiscoveryText.string("home_freeform_slice_empty"))
                        .tvFont(.caption).foregroundStyle(TVColor.textMuted).frame(minHeight: 100)
                } else {
                    ProgressView().frame(minHeight: 120)
                }
            } else {
                layout(items)
            }
        }
        .foregroundStyle(TVColor.text)
        .focusSection()
        .task(id: request) {
            if block.source == .dynamicFeed(.recentlyAddedAlbums) { loaded = true; return }
            guard let reader = store.readableCatalogReader else { return }
            do {
                if loaded { try await Task.sleep(for: .milliseconds(220)) }
                let results = try await store.homeItems(block, reader: reader)
                try Task.checkCancellation()
                fetched = results
                loaded = true
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    @ViewBuilder private func layout(_ items: [TVHomeItem]) -> some View {
        switch block.displayStyle {
        case .horizontalList, .coverCarousel, .heroBanner, .collageCard:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(cellHeight), spacing: 22),
                                      count: min(items.count, max(1, block.rowCount))), spacing: 26) {
                    cells(items)
                }
                .padding(.horizontal, 16).padding(.vertical, 20)
            }
        case .verticalList, .coverGrid, .colorBlocks, .compactCards:
            let columns = min(items.count, max(1, block.columnCount))
            VStack(spacing: 20) {
                ForEach(0..<((items.count + columns - 1) / columns), id: \.self) { row in
                    HStack(spacing: 24) {
                        ForEach(0..<columns, id: \.self) { column in
                            let index = row * columns + column
                            if index < items.count {
                                cell(items, index: index).frame(maxWidth: .infinity)
                            } else {
                                Color.clear.frame(maxWidth: .infinity).frame(height: 1)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
        }
    }

    private var cover: CGFloat { block.coverSize == .large ? 226 : 158 }
    private var cellHeight: CGFloat {
        switch block.displayStyle {
        case .horizontalList: 112
        case .coverCarousel: cover + 96
        case .collageCard: cover + 136
        default: cover + 40
        }
    }

    private func cells(_ items: [TVHomeItem]) -> some View {
        ForEach(items.indices, id: \.self) { cell(items, index: $0) }
    }

    private func cell(_ items: [TVHomeItem], index: Int) -> some View {
        let id = "\(block.id).\(index)"
        let item = items[index]
        return TVFocusButton(radius: 18, scale: 1.025, lift: 2, action: { select(item, id: id, items: items) },
                             focusBinding: links.focus, focusID: id) { focused in
            TVHomeCell(item: item, block: block, cover: cover, focused: focused)
        }
    }

    private func select(_ item: TVHomeItem, id: String, items: [TVHomeItem]) {
        let play = block.tapBehavior == .playImmediately
        switch item {
        case .category(let source, let title, _, _):
            links.open(.category(source, title: title, sort: block.sortOrder, play: play), id)
        case .album(let album):
            if play { store.play(album: album); links.player() }
            else { links.album(album, id) }
        case .playlist(let list):
            if play {
                if store.play(playlist: list) { links.player() }
            } else { links.open(.playlist(list), id) }
        case .song(let song):
            let ids = items.compactMap { $0.song?.id }
            if block.tapBehavior == .openDetail {
                let current = TVBrowseDestination(id: block.id, title: block.title, songIDs: ids)
                links.open(detail ?? .songs(current), id)
            } else if store.play(song, in: ids) {
                links.player()
            }
        }
    }
}

private struct TVHomeColorTile: View {
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color

    var body: some View {
        ZStack(alignment: .leading) {
            LinearGradient(colors: [tint, tint.opacity(0.62)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(.black)
            Image(systemName: icon).font(.system(size: 108, weight: .bold))
                .rotationEffect(.degrees(-12)).opacity(0.18)
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 16)
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: title).tvFont(.cardTitle, weight: .bold).lineLimit(2)
                Text(verbatim: subtitle).tvFont(.caption).opacity(0.9).lineLimit(1)
            }
            .shadow(color: .black.opacity(0.32), radius: 4, y: 2)
            .padding(24)
        }
        .foregroundStyle(.white)
        .frame(height: 162)
        .clipShape(.rect(cornerRadius: 18))
    }
}

private struct TVHomeCell: View {
    let item: TVHomeItem
    let block: HomeFreeformBlock
    let cover: CGFloat
    let focused: Bool

    private var tint: Color {
        Color(hex: HomeFreeformLibrarySuggestionPolicy.tintHex(for: item.title))
    }

    private var icon: String {
        if case .category(_, _, let icon, _) = item { return icon }
        return block.iconName ?? "music.note"
    }

    @ViewBuilder var body: some View {
        switch block.displayStyle {
        case .colorBlocks:
            TVHomeColorTile(title: item.title, subtitle: item.subtitle, icon: icon, tint: tint)
        case .coverCarousel, .coverGrid:
            let size: CGFloat = block.displayStyle == .coverGrid ? 180 : cover
            VStack(alignment: .leading, spacing: 12) {
                artwork(size)
                caption
            }
            .frame(width: size, alignment: .leading)
            .padding(.bottom, 6)
        case .collageCard:
            VStack(alignment: .leading, spacing: 16) {
                artwork(cover)
                caption
            }
            .frame(width: cover, alignment: .leading)
            .padding(18)
            .background(tint.opacity(0.32))
        case .heroBanner:
            HStack(spacing: 22) {
                artwork(cover)
                caption.frame(width: 316, alignment: .leading)
            }
            .padding(20)
            .background(LinearGradient(colors: [tint.opacity(0.58), TVColor.card], startPoint: .leading, endPoint: .trailing))
        case .compactCards, .horizontalList, .verticalList:
            let compact = block.displayStyle == .compactCards
            HStack(spacing: 18) {
                artwork(compact ? 96 : 76)
                caption
                Spacer(minLength: 0)
            }
            .padding(compact ? 18 : 12)
            .frame(width: block.displayStyle == .horizontalList ? 486 : nil, alignment: .leading)
            .background(focused ? TVColor.surfaceStrong : TVColor.card)
        }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: item.title).tvFont(.cardTitle).lineLimit(1)
            Text(verbatim: item.subtitle).tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(1)
        }
    }

    @ViewBuilder private func artwork(_ size: CGFloat) -> some View {
        switch item {
        case .song(let song):
            TVBrowseSongArtwork(song: song, size: size)
        case .album(let album):
            TVArtworkView(coverKey: album.id, artist: album.artist, album: album.title,
                          tint: album.tint, tint2: album.tint2, glyph: album.glyph, size: size, radius: 12)
        case .playlist(let list):
            TVPlaylistArtworkView(playlist: list, size: size, height: size)
        case .category(_, _, _, let covers):
            if block.displayStyle == .collageCard, covers.count == 4 {
                Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                    ForEach(0..<2) { row in
                        GridRow {
                            ForEach(0..<2) { column in
                                TVBrowseSongArtwork(song: covers[row * 2 + column], size: (size - 3) / 2)
                            }
                        }
                    }
                }
            } else if let first = covers.first {
                TVBrowseSongArtwork(song: first, size: size)
            } else {
                Image(systemName: icon).font(.system(size: size * 0.42)).foregroundStyle(.white)
                    .frame(width: size, height: size).background(tint.gradient, in: .rect(cornerRadius: 14))
            }
        }
    }
}
#endif
