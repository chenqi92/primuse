#if os(iOS)
import SwiftUI
import PrimuseKit

struct SearchSuggestions {
    struct Request: Equatable {
        let catalog: ObjectIdentifier
        let songs: UInt64
        let history: Int
        let playlists: Int
        let configuration: ArtistNameConfiguration
        let day: Date

        @MainActor
        init?(library: MusicLibrary, historyStore: PlayHistoryStore = .shared) {
            guard let reader = library.readableCatalogReader else { return nil }
            catalog = ObjectIdentifier(reader)
            songs = MusicDiscoveryEngine.catalogForYouRevision(library)
            history = historyStore.ledgerRevision
            playlists = library.playlistCollectionRevision
            configuration = library.artistNameConfiguration
            day = Calendar.current.startOfDay(for: Date())
        }
    }

    var request: Request?
    var artists: [String] = []
    var recommendations: [MusicDiscoveryResult] = []

    /// 输入按播放时间倒序，同次数保留最近听过的名字在前。合唱里同一人每首只算一次。
    static func frequentArtists(in plays: [Song], configuration: ArtistNameConfiguration) -> [String] {
        var ranks: [String: (name: String, count: Int, first: Int)] = [:]
        for song in plays.prefix(256) {
            var credited = Set<String>()
            for name in song.effectiveArtistNames(configuration: configuration) {
                let key = ArtistIdentityPolicy.groupingKey(name)
                guard !key.isEmpty, credited.insert(key).inserted else { continue }
                let first = ranks.count
                ranks[key, default: (name, 0, first)].count += 1
            }
        }
        return ranks.values.sorted {
            $0.count == $1.count ? $0.first < $1.first : $0.count > $1.count
        }.prefix(24).map(\.name)
    }

    @MainActor
    static func load(_ request: Request, library: MusicLibrary, history: PlayHistoryStore = .shared) async -> Self? {
        guard let reader = library.readableCatalogReader else { return nil }
        let ids = history.entries.prefix(256).map(\.songID)
        let excluded = library.dislikedSongIDs
        let artists = try? await reader.read(qos: .utility) { catalog in
            let plays = try catalog.songs(ids: ids, scope: .visibleMusic)
            return frequentArtists(in: plays.filter { !excluded.contains($0.id) }, configuration: request.configuration)
        }
        guard !Task.isCancelled else { return nil }
        let picks = await MusicDiscoveryEngine.catalogDailyRecommendations(in: library, history: history, limit: 12)
        guard !Task.isCancelled else { return nil }
        let playable = (picks ?? []).filter { $0.song.isPlayable && !excluded.contains($0.song.id) }
        return Self(
            request: artists == nil || picks == nil ? nil : request,
            artists: artists ?? [],
            recommendations: playable.sorted {
                $0.song.coverArtFileName?.isEmpty == false && $1.song.coverArtFileName?.isEmpty != false
            }
        )
    }
}

struct SearchSuggestionsView: View {
    @Binding var suggestions: SearchSuggestions
    let history: [String]
    let scope: LibrarySearchScope?
    let onSearch: (String) -> Void
    let onRemove: (String) -> Void
    let onClear: () -> Void
    let onPlay: (Song) -> Void

    @Environment(MusicLibrary.self) private var library
    @Environment(\.pmHeightClass) private var heightClass

    var body: some View {
        let request = scope == nil ? SearchSuggestions.Request(library: library) : nil
        ScrollView {
            VStack(alignment: .leading, spacing: heightClass.value(22, compact: 12)) {
                if !history.isEmpty {
                    SearchChipSection(
                        title: "recent_searches", items: history, onSearch: onSearch,
                        historyActions: .init(remove: onRemove, clear: onClear)
                    )
                }
                if request != nil {
                    discovery
                }
                librarySummary
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .task(id: request) {
            guard let request, suggestions.request != request else { return }
            // 直接开始打字时不启动推荐计算，清空输入则复用当前曲库和收听记录对应的推荐。
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            if let loaded = await SearchSuggestions.load(request, library: library), !Task.isCancelled {
                suggestions = loaded
            }
        }
    }

    @ViewBuilder
    private var discovery: some View {
        let frequent = suggestions.artists
        if !frequent.isEmpty {
            SearchChipSection(title: "search_frequent_artists", items: frequent, onSearch: onSearch)
        }
        HomeOfflinePlayable(suggestions.recommendations, song: { $0.song }) { picks in
            if !picks.isEmpty {
                if frequent.isEmpty {
                    let names = RecentArtistSuggestions.names(
                        from: picks.flatMap { $0.song.effectiveArtistNames(configuration: library.artistNameConfiguration) },
                        limit: 24
                    )
                    if !names.isEmpty {
                        SearchChipSection(title: "tab_artists", items: names, onSearch: onSearch)
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("search_song_picks")
                        .font(.title3.bold())
                        .accessibilityAddTraits(.isHeader)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(picks) { pick in
                                songCard(pick.song)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.horizontal, -20)
                    .pmStopsAtVerticalBar()
                }
            }
        }
    }

    private func songCard(_ song: Song) -> some View {
        let side = heightClass.value(132, compact: 104)
        return Button {
            guard library.containsVisibleSong(id: song.id), !library.isDisliked(songID: song.id) else { return }
            onPlay(song)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                CachedArtworkView(
                    coverRef: song.coverArtFileName, songID: song.id, size: side, cornerRadius: 12,
                    sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat,
                    showsPlaceholder: false
                )
                .background {
                    OptionalAppIconArtwork { SearchRecordArtwork(title: song.title) }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "play.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(8)
                }
                .accessibilityHidden(true)
                .padding(.bottom, 4)
                Text(verbatim: song.title)
                    .font(.subheadline.weight(.medium))
                Text(verbatim: library.artistDisplayName(for: song) ?? String(localized: "unknown_artist"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(width: side, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("play"))
        .accessibilityIdentifier("search.pick.\(song.id)")
    }

    private var librarySummary: some View {
        let count = scope.map { String($0.songIDs.count) } ?? SearchCatalogSupport.countText(.music, library)
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: scope?.title ?? String(localized: "library"))
                .font(.headline)
            let songs = count + " " + String(localized: "tab_songs")
            if scope == nil {
                let albums = SearchCatalogSupport.countText(.albums, library) + " " + String(localized: "tab_albums")
                let artists = SearchCatalogSupport.countText(.artists, library) + " " + String(localized: "tab_artists")
                Text(verbatim: [songs, albums, artists].joined(separator: " · "))
            } else {
                Text(verbatim: songs)
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(.bottom, 12)
    }
}

private struct SearchRecordArtwork: View {
    let title: String

    var body: some View {
        let inks: [Color] = [.teal, .indigo, .orange, .cyan, .pink, .purple, .green]
        let index = title.unicodeScalars.reduce(0) { ($0 * 31 + Int($1.value)) % inks.count }
        let ink = inks[index]
        Canvas { context, size in
            let side = size.width
            let center = CGPoint(x: side * 0.44, y: side * 0.45)
            func circle(_ radius: CGFloat) -> Path {
                let r = side * radius
                return Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
            }
            context.fill(circle(0.41), with: .conicGradient(
                Gradient(colors: [.black, .gray, .black, .black, .gray, .black, .black]), center: center
            ))
            for ring in 8...18 {
                context.stroke(circle(CGFloat(ring) / 46), with: .color(.white.opacity(0.22)), lineWidth: 0.5)
            }
            context.fill(circle(0.15), with: .color(ink))
            context.stroke(circle(0.12), with: .color(.white.opacity(0.6)), lineWidth: 1)
            context.fill(circle(0.023), with: .color(.black))
        }
        .background(LinearGradient(colors: [ink.opacity(0.4), ink], startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}

enum SearchChipRows {
    static let spacing: CGFloat = 8

    static func rows(_ items: [String], widths: [String: CGFloat], available: CGFloat) -> [[String]] {
        guard available > 0 else { return [] }
        var rows: [[String]] = []
        var used: CGFloat = 0
        for item in items {
            let width = min(available, widths[item] ?? available)
            if rows.isEmpty || used + spacing + width > available {
                rows.append([item])
                used = width
            } else {
                rows[rows.count - 1].append(item)
                used += spacing + width
            }
        }
        return rows
    }
}

private struct SearchChipWidths: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]

    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: max)
    }
}

private struct SearchChipSection: View {
    struct HistoryActions {
        let remove: (String) -> Void
        let clear: () -> Void
    }

    let title: LocalizedStringKey
    let items: [String]
    let onSearch: (String) -> Void
    var historyActions: HistoryActions?

    @State private var available: CGFloat = 0
    @State private var widths: [String: CGFloat] = [:]
    @State private var expanded = false
    @State private var start = 0

    var body: some View {
        let isHistory = historyActions != nil
        let offset = isHistory || start >= items.count ? 0 : start
        let batch = isHistory ? items : Array(items.dropFirst(offset).prefix(8))
        let allRows = SearchChipRows.rows(batch, widths: widths, available: available)
        let rows = allRows.prefix(isHistory && expanded ? allRows.count : 3)
        VStack(alignment: .leading, spacing: 4) {
            header(canExpand: allRows.count > 3, shown: rows.reduce(0) { $0 + $1.count }, offset: offset)
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: SearchChipRows.spacing) {
                    ForEach(rows[index], id: \.self) { item in
                        chip(item)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
        .background {
            // 只测量文字和内边距。折叠后不可见的项不创建按钮，也不进入旁白导航。
            ZStack {
                ForEach(items, id: \.self) { item in
                    label(item)
                        .fixedSize()
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(key: SearchChipWidths.self, value: [item: proxy.size.width])
                            }
                        }
                }
            }
            .hidden()
        }
        .onPreferenceChange(SearchChipWidths.self) { widths = $0 }
        .onChange(of: items) { _, _ in start = 0 }
    }

    private func header(canExpand: Bool, shown: Int, offset: Int) -> some View {
        HStack(spacing: 0) {
            Text(title)
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            if historyActions != nil && canExpand {
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(expanded ? Text("update_show_less") : Text("see_all"))
                .accessibilityIdentifier("search.history.toggle")
            }
            Spacer(minLength: 8)
            if let historyActions {
                Button(role: .destructive, action: historyActions.clear) {
                    Text("clear_all").frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("search.history.clear")
            } else if shown > 0, offset > 0 || items.count > shown {
                Button {
                    start = offset + shown < items.count ? offset + shown : 0
                } label: {
                    Label("album_pick_another_batch", systemImage: "arrow.triangle.2.circlepath")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("search.artist.next")
            }
        }
        .font(.subheadline)
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func chip(_ item: String) -> some View {
        let button = Button { onSearch(item) } label: {
            label(item)
                .background(historyActions == nil ? Color.accentColor.opacity(0.12) : Color(.secondarySystemBackground), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if let historyActions {
            button
                .contextMenu {
                    Button(role: .destructive) { historyActions.remove(item) } label: {
                        Label("delete", systemImage: "trash")
                    }
                }
                .accessibilityAction(named: Text("delete")) { historyActions.remove(item) }
                .accessibilityIdentifier("search.history.item")
        } else {
            button.accessibilityIdentifier("search.artist.item")
        }
    }

    private func label(_ item: String) -> some View {
        Text(verbatim: item)
            .font(.subheadline.weight(historyActions == nil ? .medium : .regular))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(minWidth: 44)
    }
}
#endif
