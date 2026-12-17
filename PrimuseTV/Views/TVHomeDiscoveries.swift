#if os(tvOS)
import SwiftUI
import PrimuseKit

struct TVListeningHistory: Sendable {
    var ledger: ListeningLedger?

    func database() async throws -> ListeningLedger {
        if let ledger { return ledger }
        return try await PlayHistoryStore.shared.historyDatabase()
    }
}

extension EnvironmentValues {
    @Entry var tvListeningHistory = TVListeningHistory()
}

private extension HomeListeningCategory {
    var poster: Int {
        switch self {
        case .songs: 0
        case .artists: 1
        case .albums: 2
        case .folders: 3
        }
    }

    var tint: Color {
        switch self {
        case .songs: Color(hex: "#762d4e")
        case .artists: Color(hex: "#392956")
        case .albums: Color(hex: "#104858")
        case .folders: Color(hex: "#673646")
        }
    }

    var chartTitle: String {
        switch self {
        case .songs: PMString("ext.tv.homeStyle.songs")
        case .artists: PMString("ext.tv.homeStyle.artists")
        case .albums: PMString("ext.tv.homeStyle.albums")
        case .folders: TVDiscoveryText.string("folders")
        }
    }
}

struct TVHomeChartsShelf: View {
    let links: TVHomeLinks
    @Environment(TVStore.self) private var store
    @Environment(\.scenePhase) private var phase
    @Environment(\.tvListeningHistory) private var listeningHistory
    @State private var period = HomeListeningPeriod.week
    @State private var charts: [HomeListeningCategory: [ListeningLedger.ChartPreview]] = [:]
    @State private var historyRevision = 0
    private let categories: [HomeListeningCategory] = [.songs, .artists, .albums]

    private var refreshKey: String {
        "\(period.rawValue)#\(store.recommendationRevision)#\(historyRevision)"
            + "#\(PlayHistoryStore.shared.resolutionRevision)#\(store.library.artistNameConfiguration.cacheSignature)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 24) {
                Text(PMString("ext.tv.homeStyle.myCharts")).tvFont(.sectionTitle)
                TVHomeMenu(title: rangeTitle(period), icon: "calendar") {
                    ForEach(HomeListeningPeriod.allCases, id: \.self) { value in
                        Button(rangeTitle(value)) {
                            if value != period { charts = [:]; period = value }
                        }
                    }
                }
                Spacer()
                TVPillButton(title: String(localized: "see_all"), systemImage: "chevron.forward",
                             focusBinding: links.focus, focusID: "chart.all") {
                    links.open(.ranking(period, .songs), "chart.all")
                }
            }
            HStack(spacing: 24) {
                ForEach(categories, id: \.self) { category in
                    chart(category)
                }
            }
            .focusSection()
        }
        .foregroundStyle(TVColor.text)
        .onReceive(NotificationCenter.default.publisher(for: .primuseListeningStatsDidChange)) { _ in
            historyRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            historyRevision &+= 1
        }
        .onChange(of: phase) { _, new in if new == .active { historyRevision &+= 1 } }
        .task(id: refreshKey) {
            let range = period
            let configuration = store.library.artistNameConfiguration
            guard let ledger = try? await listeningHistory.database(), !Task.isCancelled else { return }
            let request = Task.detached(priority: .utility) {
                try ledger.chartPreviews(period: range, configuration: configuration)
            }
            let result = await withTaskCancellationHandler {
                try? await request.value
            } onCancel: { request.cancel() }
            guard !Task.isCancelled, let result else { return }
            charts = result
        }
    }

    private func rangeTitle(_ period: HomeListeningPeriod) -> String {
        NSLocalizedString("stats_range_" + period.rawValue, comment: "")
    }

    private func chart(_ category: HomeListeningCategory) -> some View {
        let id = "chart." + category.rawValue
        let lines = charts[category] ?? []
        return TVFocusButton(radius: 23, scale: 1.035, lift: 4, action: {
            links.open(.ranking(period, category), id)
        }, focusBinding: links.focus, focusID: id) { _ in
            GeometryReader { geo in
                ZStack(alignment: .trailing) {
                    category.tint
                    TVHomeIllustration(tile: category.poster)
                        .frame(width: geo.size.width * 0.56)
                        .mask(LinearGradient(stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .white.opacity(0.24), location: 0.36),
                            .init(color: .white, location: 0.63)
                        ], startPoint: .leading, endPoint: .trailing))
                    LinearGradient(colors: [.clear, .black.opacity(0.52)], startPoint: .top, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(category.chartTitle)
                            .tvFont(.cardTitle, weight: .bold).minimumScaleFactor(0.7).lineLimit(1)
                            .padding(.bottom, 5)
                        if lines.isEmpty {
                            Text(TVDiscoveryText.string("empty_ranking")).tvFont(.caption)
                                .foregroundStyle(.white.opacity(0.78)).lineLimit(2)
                        }
                        ForEach(lines.indices, id: \.self) { index in
                            HStack(spacing: 13) {
                                Text("0\(index + 1)").monospacedDigit().bold().italic()
                                    .foregroundStyle(index == 0 ? Color(hex: "#ffdb86") : .white)
                                Text(lines[index].title).lineLimit(1)
                                Spacer(minLength: 3)
                                Text(String(format: TVDiscoveryText.string("play_count"), lines[index].playCount))
                                    .monospacedDigit().foregroundStyle(.white.opacity(0.88)).lineLimit(1)
                                    .minimumScaleFactor(0.75).layoutPriority(1)
                            }
                            .tvFont(.caption, weight: .medium)
                        }
                    }
                    .frame(width: geo.size.width * 0.585, alignment: .leading)
                    .padding(.leading, 26)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 222)
            .foregroundStyle(.white)
            .clipShape(.rect(cornerRadius: 23))
        }
        .accessibilityIdentifier("tv.home." + id)
    }
}

struct TVHomeRankingPage: View {
    let period: HomeListeningPeriod
    let category: HomeListeningCategory
    let openPlayer: () -> Void
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var destination: TVBrowseDestination?
    @State private var selected: HomeListeningCategory?

    var body: some View {
        let current = selected ?? category
        HStack(alignment: .top, spacing: 60) {
            TVHomeIllustration(tile: current.poster)
                .frame(width: 465, height: 620)
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .center, endPoint: .bottom))
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(PMString("ext.tv.homeStyle.myCharts")).tvFont(.caption, weight: .semibold)
                        Text(current.chartTitle).tvFont(.pageTitle).lineLimit(2).minimumScaleFactor(0.68)
                    }.padding(36).foregroundStyle(.white)
                }
                .clipShape(.rect(cornerRadius: 30))
                .padding(.top, 70)
            ScrollView(showsIndicators: false) {
                TVRankingBrowser(period: period, category: category, onCategoryChange: { selected = $0 },
                                 onOpen: { destination = $0 })
                    .padding(.vertical, 70).padding(.horizontal, 20)
            }
        }
        .padding(.horizontal, 68)
        .background(TVAmbientBackdrop(tint: current.tint, tint2: TVColor.brand, strength: 0.72))
        .onExitCommand { dismiss() }
        .tvFullScreenCover(item: $destination) { item in
            TVSongCollectionView(destination: item, openPlayer: openPlayer).environment(store)
        }
    }
}

enum TVHomeMixItem: Identifiable {
    case album(TVAlbum, String)
    case song(TVSong, String)

    var id: String {
        switch self {
        case .song(let song, _): "mix.song." + song.id
        case .album(let album, _): "mix.album." + album.id
        }
    }

    var title: String {
        switch self {
        case .song(let song, _): song.title
        case .album(let album, _): album.displayTitle
        }
    }

    var subtitle: String {
        switch self {
        case .song(let song, let reason): reason.isEmpty ? song.artist : reason
        case .album(let album, let reason): reason.isEmpty ? album.artist : reason
        }
    }
}

struct TVHomeDiscoveryMix: View {
    let expanded: Bool
    let links: TVHomeLinks
    let items: [TVHomeMixItem]
    let scene: AIRecommendationScene?
    let chooseScene: (AIRecommendationScene) -> Void
    let summary: String?

    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: String?
    @State private var selectedAlbum: TVAlbum?

    var body: some View {
        if expanded {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 28) {
                    heading
                    if let summary {
                        Text(summary).tvFont(.body).foregroundStyle(TVColor.textMuted).lineLimit(3)
                    }
                    if items.isEmpty {
                        ProgressView(PMString("ext.tv.scan.loading"))
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24), count: 4), spacing: 26) {
                        ForEach(items) { card($0) }
                    }
                }
                .padding(.horizontal, 70).padding(.vertical, 58)
            }
            .background(TVAmbientBackdrop(tint: TVColor.brandSecondary, tint2: TVColor.brand, strength: 0.65))
            .onExitCommand { dismiss() }
            .modifier(TVAlbumDetailPresenter(album: $selectedAlbum, openPlayer: links.player))
        } else {
            VStack(alignment: .leading, spacing: 17) {
                heading
                HStack(spacing: 24) {
                    ForEach(items.prefix(4)) { card($0) }
                    if !items.isEmpty && items.count < 4 {
                        ForEach(items.count..<4, id: \.self) { _ in Color.clear.frame(height: 222) }
                    }
                }
                .focusSection()
            }
        }
    }

    private var heading: some View {
        HStack(spacing: 20) {
            Text(scene == nil ? PMString("ext.tv.home.madeForYou") : PMString("library_recommendations_title"))
                .tvFont(expanded ? .pageTitle : .sectionTitle).lineLimit(1).minimumScaleFactor(0.75)
            if let scene {
                TVHomeMenu(title: scene.localizedName, icon: "sparkles") {
                    ForEach(AIRecommendationScene.allCases, id: \.self) { option in
                        Button(option.localizedName) { chooseScene(option) }
                    }
                }
            }
            Spacer()
            if !expanded {
                TVPillButton(title: String(localized: "see_all"), systemImage: "chevron.forward",
                             focusBinding: links.focus, focusID: "mix.all") {
                    links.open(.recommendations, "mix.all")
                }
            } else if !items.isEmpty {
                TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid) {
                    let ids = items.flatMap { item -> [String] in
                        switch item {
                        case .song(let song, _): [song.id]
                        case .album(let album, _): store.albumPlaybackSongIDs(album.id)
                        }
                    }
                    var seen = Set<String>()
                    if store.playResolvedQueue(songIDs: ids.filter { seen.insert($0).inserted }, shuffled: false) {
                        links.player()
                    }
                }
            }
        }
        .foregroundStyle(TVColor.text)
    }

    private func card(_ item: TVHomeMixItem) -> some View {
        TVFocusButton(radius: 23, scale: 1.04, lift: 4, action: {
            switch item {
            case .album(let album, _):
                if expanded { selectedAlbum = album } else { links.album(album, item.id) }
            case .song(let song, _):
                let ids = items.compactMap { if case .song(let entry, _) = $0 { return entry.id }; return nil }
                if store.playResolvedQueue(songIDs: ids, shuffled: false, startingAt: song.id) { links.player() }
            }
        }, focusBinding: expanded ? $focused : links.focus, focusID: item.id) { _ in
            GeometryReader { geo in
                let side = max(geo.size.width, geo.size.height)
                ZStack(alignment: .bottomLeading) {
                    Group {
                        switch item {
                        case .album(let album, _): TVArtworkView(album: album, size: side)
                        case .song(let song, _): TVBrowseSongArtwork(song: song, size: side)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    LinearGradient(colors: [.black.opacity(0.04), .black.opacity(0.88)], startPoint: .top, endPoint: .bottom)
                    VStack(alignment: .leading, spacing: 7) {
                        Text(item.title).tvFont(.cardTitle, weight: .bold).lineLimit(1)
                        Text(item.subtitle).tvFont(.caption).lineLimit(expanded ? 2 : 1).opacity(0.85)
                    }.padding(22)
                }.foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity).frame(height: expanded ? 308 : 222)
            .clipShape(.rect(cornerRadius: 23))
        }
    }
}
#endif
