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
    nonisolated static let limit = 12
    let genres: [LibraryGenre]
    let links: TVHomeLinks
    var style: TVHomeStyle = .classic
    var covers: [String: [TVSong]] = [:]

    var body: some View {
        let classic = style == .classic
        TVRow(label: String(localized: "tab_genres"), rule: classic) {
            ForEach(genres.prefix(Self.limit)) { genre in
                let choice = TVHomeLayout.genre(genre)
                let id = "home.genre." + genre.id
                let songs = covers[genre.id] ?? []
                TVFocusButton(radius: classic ? 20 : 24, scale: 1.04, lift: 4, action: {
                    links.open(.category(choice.source(), title: genre.name, sort: .recentlyAdded, play: false), id)
                }, focusBinding: links.focus, focusID: id) { _ in
                    if classic {
                        TVHomeColorTile(title: genre.name, subtitle: PMString("ext.tv.songsCount", genre.songCount),
                                        icon: choice.icon, tint: Color(hex: choice.tintHex))
                            .frame(width: 330)
                    } else {
                        TVHomeGenreCollageTile(
                            title: genre.name,
                            subtitle: PMString("ext.tv.songsCount", genre.songCount),
                            icon: choice.icon,
                            tint: Color(hex: choice.tintHex),
                            songs: songs
                        )
                        .frame(width: 396)
                    }
                }
            }
            if genres.count > Self.limit {
                TVFocusButton(radius: classic ? 20 : 24, scale: 1.04, lift: 4, action: {
                    links.open(.genres, "home.genres.all")
                }, focusBinding: links.focus, focusID: "home.genres.all") { _ in
                    TVHomeColorTile(title: String(localized: "see_all"), subtitle: String(localized: "tab_genres"),
                                    icon: "square.grid.2x2", tint: TVColor.brand)
                        .frame(width: classic ? 330 : 320, height: classic ? 162 : 212)
                }
            }
        }
    }
}

/// 新模式下的无边框三封面流派拼贴宽卡：取该流派真实代表作拼成右出血三联画幅
private struct TVHomeGenreCollageTile: View {
    let title: String
    let subtitle: String
    let icon: String
    let tint: Color
    let songs: [TVSong]

    var body: some View {
        ZStack(alignment: .leading) {
            LinearGradient(
                colors: [tint, tint.opacity(0.66), Color(hex: "#0d0e15")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .background(.black)

            if songs.isEmpty {
                Image(systemName: icon)
                    .font(.system(size: 112, weight: .bold))
                    .rotationEffect(.degrees(-12))
                    .opacity(0.20)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 18)
            } else {
                collageArtwork(width: 244, height: 212)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .mask(LinearGradient(stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .white.opacity(0.64), location: 0.36),
                        .init(color: .white, location: 0.72)
                    ], startPoint: .leading, endPoint: .trailing))
            }

            LinearGradient(
                colors: [.black.opacity(0.38), .black.opacity(0.72)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white.opacity(0.86))
                Spacer(minLength: 0)
                Text(verbatim: title)
                    .tvFont(.cardTitle, weight: .bold)
                    .lineLimit(2)
                Text(verbatim: subtitle)
                    .tvFont(.caption)
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)
            }
            .shadow(color: .black.opacity(0.36), radius: 5, y: 2)
            .padding(24)
            .frame(width: 252, alignment: .leading)
        }
        .foregroundStyle(.white)
        .frame(height: 212)
        .drawingGroup()
        .clipShape(.rect(cornerRadius: 24))
    }

    @ViewBuilder
    private func collageArtwork(width: CGFloat, height: CGFloat) -> some View {
        if songs.count == 1 {
            TVBorderlessArtwork(song: songs[0], width: width, height: height)
        } else {
            let gap: CGFloat = 3
            let leftW = (width * 0.60).rounded(.down)
            let rightW = max(1, width - leftW - gap)
            HStack(spacing: gap) {
                TVBorderlessArtwork(song: songs[0], width: leftW, height: height)
                if songs.count >= 3 {
                    let halfH = ((height - gap) / 2).rounded(.down)
                    VStack(spacing: gap) {
                        TVBorderlessArtwork(song: songs[1], width: rightW, height: halfH)
                        TVBorderlessArtwork(song: songs[2], width: rightW, height: max(1, height - halfH - gap))
                    }
                } else {
                    TVBorderlessArtwork(song: songs[1], width: rightW, height: height)
                }
            }
            .frame(width: width, height: height)
            .clipped()
        }
    }
}

/// 智能推荐模式专属：双排紧凑声轨拼接墙（无框封面左贴齐 + 序号/曲名/格式胶囊）
struct TVHomeRecentTrackWall: View {
    let label: String
    let songs: [TVSong]
    let focusBinding: FocusState<String?>.Binding
    let cardID: (String) -> String
    let openPlayer: () -> Void

    @Environment(TVStore.self) private var store

    var body: some View {
        let displayed = Array(songs.prefix(14))
        let rowsCount = displayed.count >= 4 ? 2 : 1
        VStack(alignment: .leading, spacing: 18) {
            Text(label)
                .tvFont(.sectionTitle)
                .foregroundStyle(TVColor.text)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(
                    rows: Array(repeating: GridItem(.fixed(118), spacing: 20), count: rowsCount),
                    spacing: 24
                ) {
                    ForEach(Array(displayed.enumerated()), id: \.element.id) { @Sendable index, song in
                        LazyItemCell { trackTile(song: song, ordinal: index + 1, allIDs: displayed.map(\.id)) }
                    }
                }
                .padding(.vertical, 18)
                .padding(.horizontal, 14)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }

    private func trackTile(song: TVSong, ordinal: Int, allIDs: [String]) -> some View {
        let id = cardID(song.id)
        return TVFocusButton(
            radius: 20,
            scale: 1.03,
            lift: 2,
            action: {
                if store.play(song, in: allIDs) {
                    openPlayer()
                }
            },
            focusBinding: focusBinding,
            focusID: id
        ) { focused in
            HStack(spacing: 18) {
                TVBorderlessArtwork(song: song, width: 118, height: 118)

                Text(verbatim: String(format: "%02d", ordinal))
                    .tvFont(.caption, weight: .bold)
                    .monospacedDigit()
                    .foregroundStyle(focused ? TVColor.onFocusFill.opacity(0.65) : TVColor.textGhost)
                    .frame(width: 34, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: song.title)
                        .tvFont(.cardTitle, weight: .semibold)
                        .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.text)
                        .lineLimit(1)
                    HStack(spacing: 10) {
                        Text(verbatim: song.artist)
                            .tvFont(.caption)
                            .foregroundStyle(focused ? TVColor.onFocusFill.opacity(0.76) : TVColor.textMuted)
                            .lineLimit(1)
                        if !song.format.isEmpty {
                            Text(verbatim: song.format.uppercased())
                                .tvFont(.meta, weight: .bold)
                                .foregroundStyle(focused ? TVColor.onFocusFill : TVColor.textMuted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(
                                    (focused ? TVColor.onFocusFill : TVColor.text).opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .fixedSize()
                        }
                    }
                }
                Spacer(minLength: 10)
            }
            .padding(.trailing, 20)
            .frame(width: 472, height: 118)
            .background(focused ? TVColor.focusFill : TVColor.cardElev)
            .clipShape(.rect(cornerRadius: 20))
        }
        .tvSpeculativeWarmStart(songID: song.id, active: focusBinding.wrappedValue == id)
    }
}

/// 新模式下「最近添加」排首位的无边框三专辑拼接起播海报卡
struct TVHomeRecentAddedCollageCard: View {
    let albums: [TVAlbum]
    let focusBinding: FocusState<String?>.Binding
    let focusID: String
    let action: () -> Void

    var body: some View {
        let preview = Array(albums.prefix(3))
        let tint = preview.first?.tint ?? TVColor.brand
        VStack(alignment: .leading, spacing: 0) {
            TVFocusButton(
                radius: 22,
                scale: 1.045,
                lift: 4,
                action: action,
                focusBinding: focusBinding,
                focusID: focusID
            ) { _ in
                ZStack(alignment: .bottomLeading) {
                    LinearGradient(
                        colors: [tint.opacity(0.85), Color(hex: "#12131c")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    if preview.count >= 3 {
                        HStack(spacing: 3) {
                            TVBorderlessArtwork(album: preview[0], width: 214, height: 240)
                            VStack(spacing: 3) {
                                TVBorderlessArtwork(album: preview[1], width: 143, height: 118)
                                TVBorderlessArtwork(album: preview[2], width: 143, height: 119)
                            }
                        }
                    } else if let first = preview.first {
                        TVBorderlessArtwork(album: first, width: 360, height: 240)
                    }

                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.12), location: 0.0),
                            .init(color: .black.opacity(0.45), location: 0.50),
                            .init(color: .black.opacity(0.90), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 48, height: 48)
                            .background(.white, in: Circle())
                        Spacer(minLength: 0)
                        Text(String(localized: "home_play_recently_added"))
                            .tvFont(.cardTitle, weight: .bold)
                            .lineLimit(1)
                        Text(String(localized: "home_play_recently_added_subtitle"))
                            .tvFont(.caption)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                    }
                    .padding(22)
                }
                .foregroundStyle(.white)
                .frame(width: 360, height: 240)
                .clipShape(.rect(cornerRadius: 22))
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
            // 首页本身就是懒加载列表,嵌在里面的这一层在异步渲染帧里会到别的线程上现建,见 `LazyItemCell`。
            ForEach(rows) { @Sendable row in LazyItemCell {
                HStack(alignment: .top, spacing: 36) {
                    ForEach(row.blocks) { block in
                        TVHomeSlice(block: block, links: links)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } }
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
    @State private var tapRead = TVTapRead()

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
        case .curatedGroup(let entries) where entries.contains(where: HomeFreeformPlaylistGroupPolicy.isPlaylistEntry):
            playlists = "\(store.library.playlistCollectionRevision).\(store.library.libraryReviewRevision)"
            if entries.contains(where: { $0.kind == .smartPlaylist }) {
                history = store.playHistoryRevision
            }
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

    private var resolvedTitle: String {
        let trimmed = block.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return block.title }
        if HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(block.source) {
            return String(localized: "home_section_playlists")
        }
        return block.title
    }

    private var resolvedIcon: String {
        if let icon = block.iconName, !icon.isEmpty { return icon }
        if HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(block.source) {
            return "music.note.list"
        }
        return "music.note"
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
                    Image(systemName: resolvedIcon).foregroundStyle(TVColor.textMuted)
                    Text(verbatim: resolvedTitle).tvFont(.sectionTitle).lineLimit(1)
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
        .onDisappear { tapRead.cancel() }
    }

    @ViewBuilder private func layout(_ items: [TVHomeItem]) -> some View {
        switch block.displayStyle {
        case .depthCarousel:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 20) {
                    ForEach(items.indices, id: \.self) { @Sendable index in
                        LazyItemCell { cell(items, index: index).modifier(TVHomeCoverTilt()) }
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 26)
            }
            .frame(height: cellHeight + 52)
        case .horizontalList, .coverCarousel, .artistCards, .heroBanner, .collageCard, .editorial:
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
        case .editorial: cover + 148
        case .coverCarousel, .depthCarousel, .artistCards: cover + 96
        case .collageCard: cover + 136
        default: cover + 40
        }
    }

    private func cells(_ items: [TVHomeItem]) -> some View {
        ForEach(items.indices, id: \.self) { @Sendable index in LazyItemCell { cell(items, index: index) } }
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
                tapRead.play(list, in: store, started: links.player)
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

private struct TVHomeCoverTilt: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    func body(content: Content) -> some View {
        let reduced = reducesMotion
        return content.visualEffect { effect, proxy in
            let middle = proxy.size.width / 2
            let offset = middle - (proxy.bounds(of: .scrollView(axis: .horizontal))?.midX ?? middle)
            let pose = HomeFreeformPolicy.carouselPose(position: offset / max(1, proxy.size.width + 20), reduceMotion: reduced)
            return effect.scaleEffect(pose.scale)
                .rotation3DEffect(.degrees(pose.degrees), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
        }
    }
}

private struct TVHomeCell: View {
    @Environment(TVStore.self) private var store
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

    private var excerpt: String? {
        let library = store.library
        switch item {
        case .album(let album):
            let artist = album.artist == String(localized: "unknown_artist") ? "" : album.artist
            let subject = LibraryInsightSubject.album(title: album.title, artist: artist, year: album.year, genres: [], tracks: [])
            return HomeEditorialCopy.excerpt(for: subject, library: library, title: item.title)
        case .playlist(let list):
            if list.kind == .smart {
                guard let smart = library.allSmartPlaylists.first(where: { $0.id == list.id && !$0.isDeleted }) else { return nil }
                return HomeEditorialCopy.excerpt(for: smart)
            }
            return HomeEditorialCopy.excerpt(library.playlist(id: list.id)?.descriptionText, title: item.title)
        default: return nil
        }
    }

    @ViewBuilder var body: some View {
        switch block.displayStyle {
        case .editorial:
            if let excerpt {
                HomeEditorialCard(title: item.title, detail: item.subtitle, excerpt: excerpt,
                                  tint: tint, side: cover + 58, artwork: artwork)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    artwork(cover)
                    caption
                }.frame(width: cover, alignment: .leading)
            }
        case .colorBlocks:
            TVHomeColorTile(title: item.title, subtitle: item.subtitle, icon: icon, tint: tint)
        case .coverCarousel, .depthCarousel, .artistCards, .coverGrid:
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

// MARK: - 经典首页杂志刊头与主视觉

struct TVHomeClassicMasthead: View {
    let issueDate: String
    @Binding var layoutRawValue: String
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            Text(verbatim: issueDate)
                .tvFont(.meta, weight: .semibold)
                .tracking(1.4)
                .foregroundStyle(TVColor.textMuted)
                .lineLimit(1)
                .fixedSize()
            Rectangle().fill(TVColor.text.opacity(0.16)).frame(height: 1)
            TVHomeSchemePicker(rawValue: $layoutRawValue, onEdit: onOpenSettings)
        }
        .accessibilityElement(children: .contain)
    }
}

struct TVHomeClassicHeroView: View {
    let snap: TVHomeHeroSnapshot
    let issueDate: String
    let ambientTint: Color
    let artworkSize: CGFloat
    @Binding var layoutRawValue: String
    let onOpenSettings: () -> Void
    let openPlayer: () -> Void

    @Environment(TVStore.self) private var store
    @FocusState private var menuFocused: Bool
    @State private var pendingMedley: [String]?
    @State private var tapRead = TVTapRead()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVHomeClassicMasthead(
                issueDate: issueDate,
                layoutRawValue: $layoutRawValue,
                onOpenSettings: onOpenSettings
            )
            HStack(alignment: .center, spacing: 64) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        Capsule()
                            .fill(ambientTint)
                            .frame(width: 36, height: 5)
                        Text(snap.eyebrow.uppercased())
                            .tvFont(.eyebrow, weight: .bold)
                            .tracking(3)
                            .foregroundStyle(TVColor.text.opacity(0.86))
                            .lineLimit(1)
                    }
                    Text(snap.hero.title)
                        .tvFont(size: 76, weight: .bold, design: .serif, relativeTo: .largeTitle)
                        .tracking(-1)
                        .foregroundStyle(TVColor.text)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .padding(.top, 18)
                    if !snap.hero.artist.isEmpty {
                        Text(snap.hero.artist)
                            .tvFont(size: 34, weight: .medium, relativeTo: .title3)
                            .foregroundStyle(TVColor.textMuted)
                            .lineLimit(1)
                            .padding(.top, 10)
                    }
                    if let heroReason = snap.reason {
                        pullQuote(heroReason)
                            .padding(.top, 26)
                    }
                    factStrip
                        .padding(.top, snap.reason == nil ? 22 : 24)
                    heroButtons
                        .padding(.top, 30)
                }
                Spacer(minLength: 0)
                heroArtwork
                    .shadow(color: .black.opacity(0.24), radius: 28, y: 14)
            }
            .padding(.top, 34)
            .focusSection()
        }
        .frame(minHeight: 420)
        .padding(.bottom, 10)
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedley, tapRead: tapRead, onStarted: openPlayer))
    }

    private func pullQuote(_ text: String) -> some View {
        Text(verbatim: text)
            .tvFont(size: 28, design: .serif, relativeTo: .body)
            .foregroundStyle(TVColor.text.opacity(0.9))
            .lineSpacing(4)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 820, alignment: .leading)
    }

    private var factStrip: some View {
        HStack(spacing: 20) {
            ForEach(Array(snap.facts(store: store).enumerated()), id: \.offset) { index, fact in
                if index > 0 {
                    Rectangle()
                        .fill(TVColor.text.opacity(0.26))
                        .frame(width: 1, height: 24)
                }
                Text(verbatim: fact)
                    .tvFont(.caption, weight: .semibold)
                    .tracking(0.6)
                    .monospacedDigit()
                    .foregroundStyle(TVColor.textMuted)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var heroButtons: some View {
        TVButtonFlow(spacing: 16, lineSpacing: 16) {
            if let heroAlbum = snap.heroAlbum, let pick = snap.albumPick {
                TVPillButton(title: String(localized: "album_pick_play"), systemImage: "play.fill") {
                    if store.playResolvedQueue(songIDs: store.albumPlaybackSongIDs(heroAlbum.id), shuffled: false) {
                        openPlayer()
                    }
                }
                TVPillButton(title: String(localized: "album_pick_another"), systemImage: "arrow.triangle.2.circlepath",
                             action: { AlbumRecommendationService.shared.showAnother() })
                    .disabled(!AlbumRecommendationService.shared.canShowAnother)
                TVHomeMoreMenu(focus: $menuFocused, pendingMedley: $pendingMedley, tapRead: tapRead, player: openPlayer) {
                    Button("album_pick_dismiss", systemImage: "hand.thumbsdown") {
                        AlbumRecommendationService.shared.dismiss(albumID: pick.albumID)
                    }
                }
            } else {
                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill",
                             action: { tapRead.playAll(in: store, shuffled: false, started: openPlayer) })
                TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle",
                             action: { tapRead.playAll(in: store, shuffled: true, started: openPlayer) })
                TVMedleyButton(isAvailable: store.canPlayLibraryMedley,
                               resolveSongIDs: { await store.library.visibleMusicIDsOffTheMain() }, onStarted: openPlayer)
            }
        }
    }

    @ViewBuilder
    private var heroArtwork: some View {
        if let heroAlbum = snap.heroAlbum {
            TVArtworkView(album: heroAlbum, size: artworkSize, radius: 10)
        } else if let heroSong = snap.heroSong {
            TVArtworkView(
                coverKey: "",
                artist: heroSong.artist,
                album: "",
                songID: heroSong.id,
                coverRef: heroSong.coverRef,
                tint: snap.hero.tint,
                tint2: snap.hero.tint2,
                glyph: snap.hero.glyph,
                size: artworkSize,
                radius: 10
            )
        } else {
            TVMusicPlaceholder(
                tint: snap.hero.tint,
                tint2: snap.hero.tint2,
                size: artworkSize,
                radius: 10
            )
        }
    }
}
#endif
