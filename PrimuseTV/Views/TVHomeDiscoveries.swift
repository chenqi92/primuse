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

extension HomeListeningCategory {
    var posterTile: Int {
        switch self {
        case .songs: 0
        case .artists: 1
        case .albums: 2
        case .folders: 3
        }
    }

    var stageTint: Color {
        switch self {
        case .songs: Color(hex: "#7a2648")
        case .artists: Color(hex: "#2f2358")
        case .albums: Color(hex: "#0f4959")
        case .folders: Color(hex: "#673646")
        }
    }

    var stageSecondaryTint: Color {
        switch self {
        case .songs: Color(hex: "#2a1228")
        case .artists: Color(hex: "#131836")
        case .albums: Color(hex: "#0b2233")
        case .folders: Color(hex: "#241520")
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

// MARK: - 无边框全出血封面组件

/// 裁去 `TVArtworkView` 外沿 1pt 描边的无边框封面画布，供全出血海报舞台与多图无缝拼贴使用。
struct TVBorderlessArtwork: View {
    var album: TVAlbum? = nil
    var song: TVSong? = nil
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 0
    var showsPlaceholder: Bool = true
    var maxSampleSide: CGFloat? = nil

    @Environment(TVStore.self) private var store
    @State private var hasResolvedArtwork = false

    var body: some View {
        let bleed: CGFloat = 4
        let safeW = max(1, width)
        let safeH = max(1, height)
        Color.clear
            .frame(width: safeW, height: safeH)
            .overlay {
                if showsPlaceholder || song != nil || album != nil {
                    artworkContent(width: safeW + bleed, height: safeH + bleed)
                        .opacity(showsPlaceholder || hasResolvedArtwork ? 1 : 0)
                }
            }
            .clipped()
            .clipShape(.rect(cornerRadius: cornerRadius))
            .contentShape(.rect(cornerRadius: cornerRadius))
            .accessibilityHidden(true)
            .onChange(of: album?.id) { _, _ in hasResolvedArtwork = false }
            .onChange(of: song?.id) { _, _ in hasResolvedArtwork = false }
    }

    @ViewBuilder
    private func artworkContent(width: CGFloat, height: CGFloat) -> some View {
        let sampledLimit = maxSampleSide ?? min(720, max(width, height))
        if let song {
            let palette = album == nil && !song.albumID.isEmpty ? store.artworkPalettes[song.albumID] : nil
            let fallback = TVLibraryTint.colors(song.albumID.isEmpty ? song.title : song.albumID)
            let resolvedTint = album?.tint ?? palette.map { TVLibraryTint.color($0.primary) } ?? fallback.0
            let resolvedTint2 = album?.tint2 ?? palette.map { TVLibraryTint.color($0.secondary) } ?? fallback.1
            TVArtworkView(
                coverKey: song.albumID,
                artist: song.artist,
                album: album?.title ?? "",
                songID: song.id,
                coverRef: song.coverRef,
                tint: resolvedTint,
                tint2: resolvedTint2,
                glyph: album?.glyph ?? TVLibraryTint.glyph(song.title),
                size: width,
                height: height,
                radius: 0,
                maxSampleSide: sampledLimit,
                onResolutionChange: { resolved in
                    if hasResolvedArtwork != resolved { hasResolvedArtwork = resolved }
                }
            )
        } else if let album {
            TVArtworkView(
                coverKey: album.id,
                artist: album.artist,
                album: album.title,
                tint: album.tint,
                tint2: album.tint2,
                glyph: album.glyph,
                size: width,
                height: height,
                radius: 0,
                maxSampleSide: sampledLimit,
                onResolutionChange: { resolved in
                    if hasResolvedArtwork != resolved { hasResolvedArtwork = resolved }
                }
            )
        } else if showsPlaceholder {
            TVMusicPlaceholder(tint: TVColor.brand, tint2: .black, size: width, height: height)
        }
    }
}

// MARK: - 听歌榜优先共享实时榜单数据板

struct TVHomeChartSlide: Identifiable, Equatable {
    struct PodiumEntry: Identifiable, Equatable {
        let id: String
        let ordinal: Int
        let title: String
        let subtitle: String
        let playCount: Int
        let deltaText: String?
        let isPositiveDelta: Bool
        let song: TVSong?
        let album: TVAlbum?
        let artist: TVArtist?
    }

    let id: String
    let category: HomeListeningCategory
    let rankID: String?
    let ordinal: Int
    let eyebrow: String
    let title: String
    let subtitle: String
    let badgeText: String?
    let isHighlightBadge: Bool
    let playCount: Int
    let listenedMinutes: Int
    let songCount: Int
    let song: TVSong?
    let album: TVAlbum?
    let artist: TVArtist?
    let firstSongID: String?
    let tint: Color
    let tint2: Color
    let podium: [PodiumEntry]
}

struct TVHomeResolvedRankVisual: Equatable {
    let song: TVSong?
    let album: TVAlbum?
    let artist: TVArtist?
    let firstSongID: String?
    let tint: Color
    let tint2: Color
}

@MainActor
@Observable
final class TVHomeChartsBoard {
    var period: HomeListeningPeriod = .week
    var hasManualPeriod = false
    var ranksByCategory: [HomeListeningCategory: [HomeListeningRank]] = [:]
    var loadedSignature: String?
    @ObservationIgnored var cachedVisualRevisionKey: String?
    @ObservationIgnored var cachedVisuals: [String: TVHomeResolvedRankVisual] = [:]
    @ObservationIgnored var cachedSlidesKey: String?
    @ObservationIgnored var cachedSlides: [TVHomeChartSlide] = []

    init() {}
}

extension TVHomeChartsBoard {
    static let rankLimit = 10
    static let categories: [HomeListeningCategory] = [.songs, .artists, .albums]

    static func rangeTitle(_ period: HomeListeningPeriod) -> String {
        NSLocalizedString("stats_range_" + period.rawValue, comment: "")
    }

    static func movementBadge(for rank: HomeListeningRank, ordinal: Int) -> (text: String, highlight: Bool)? {
        if rank.isNewEntry {
            return (TVDiscoveryText.string("new_entry"), true)
        }
        if let gained = rank.positionsGained, gained > 0 {
            return ("▲ " + String(format: TVDiscoveryText.string("positions_gained"), gained), true)
        }
        if ordinal == 1 {
            return ("★ " + TVDiscoveryText.string("champion"), true)
        }
        if let gained = rank.positionsGained, gained < 0 {
            return ("▼ " + String(format: TVDiscoveryText.string("positions_lost"), -gained), false)
        }
        return nil
    }

    func selectPeriod(_ value: HomeListeningPeriod) {
        hasManualPeriod = true
        guard value != period else { return }
        period = value
        loadedSignature = nil
    }

    func ranks(for category: HomeListeningCategory) -> [HomeListeningRank] {
        ranksByCategory[category] ?? []
    }

    var topSongs: [HomeListeningRank] {
        ranks(for: .songs)
    }

    var hasAnyRanks: Bool {
        Self.categories.contains { !(ranksByCategory[$0]?.isEmpty ?? true) }
    }

    func refresh(
        signature: String,
        listeningHistory: TVListeningHistory,
        configuration: ArtistNameConfiguration
    ) async {
        let fullKey = "\(period.rawValue)#\(hasManualPeriod)#\(signature)"
        if loadedSignature == fullKey { return }
        guard let ledger = try? await listeningHistory.database(), !Task.isCancelled else { return }
        let requested = period
        let manual = hasManualPeriod
        let limit = Self.rankLimit
        let cats = Self.categories

        let request = Task.detached(priority: .userInitiated) { () -> (HomeListeningPeriod, [HomeListeningCategory: [HomeListeningRank]])? in
            func query(_ target: HomeListeningPeriod) throws -> [HomeListeningCategory: [HomeListeningRank]] {
                var map: [HomeListeningCategory: [HomeListeningRank]] = [:]
                for category in cats {
                    try Task.checkCancellation()
                    map[category] = try ledger.ranks(
                        period: target,
                        category: category,
                        limit: limit,
                        configuration: configuration
                    )
                }
                return map
            }

            let initial = try query(requested)
            let hasInitial = cats.contains { !(initial[$0]?.isEmpty ?? true) }
            if hasInitial || manual {
                return (requested, initial)
            }
            for fallback in [HomeListeningPeriod.month, .year, .all] where fallback != requested {
                try Task.checkCancellation()
                let candidate = try query(fallback)
                if cats.contains(where: { !(candidate[$0]?.isEmpty ?? true) }) {
                    return (fallback, candidate)
                }
            }
            return (requested, initial)
        }

        let resolved = await withTaskCancellationHandler {
            try? await request.value
        } onCancel: {
            request.cancel()
        }
        guard !Task.isCancelled, let (resolvedPeriod, map) = resolved else { return }
        if !hasManualPeriod && period != resolvedPeriod {
            period = resolvedPeriod
        }
        ranksByCategory = map
        loadedSignature = "\(period.rawValue)#\(hasManualPeriod)#\(signature)"
        cachedVisualRevisionKey = nil
        cachedVisuals.removeAll(keepingCapacity: true)
        cachedSlidesKey = nil
        cachedSlides.removeAll(keepingCapacity: true)
    }

    func playableSongIDs(for rank: HomeListeningRank, in store: TVStore) -> [String] {
        var seen = Set<String>()
        return rank.songGroups.compactMap { copies in
            copies.first { store.library.visibleSong(id: $0)?.isPlayable == true }
        }.filter { seen.insert($0).inserted }
    }

    func playableSongIDs(for category: HomeListeningCategory, startingAt rankID: String? = nil, in store: TVStore) -> [String] {
        let list = ranks(for: category)
        guard !list.isEmpty else { return [] }
        if category == .songs {
            var all = list.flatMap { playableSongIDs(for: $0, in: store) }
            var seen = Set<String>()
            all = all.filter { seen.insert($0).inserted }
            if let rankID,
               let target = list.first(where: { $0.id == rankID }),
               let firstSong = playableSongIDs(for: target, in: store).first,
               let idx = all.firstIndex(of: firstSong), idx > 0 {
                return Array(all[idx...]) + Array(all[..<idx])
            }
            return all
        }
        if let rankID, let target = list.first(where: { $0.id == rankID }) {
            return playableSongIDs(for: target, in: store)
        }
        if let first = list.first {
            return playableSongIDs(for: first, in: store)
        }
        return []
    }

    private func ensureVisualCacheValid(in store: TVStore) {
        let revKey = "\(loadedSignature ?? "")#\(period.rawValue)#\(store.libraryBrowseRevision)#\(store.albumArtworkPaletteRevision)"
        guard cachedVisualRevisionKey != revKey else { return }
        cachedVisualRevisionKey = revKey
        cachedVisuals.removeAll(keepingCapacity: true)
    }

    func cachedVisual(
        for rank: HomeListeningRank,
        category: HomeListeningCategory,
        in store: TVStore
    ) -> TVHomeResolvedRankVisual {
        ensureVisualCacheValid(in: store)
        let cacheKey = "\(category.rawValue)|\(rank.id)|\(rank.artworkSongID ?? "")"
        if let hit = cachedVisuals[cacheKey] { return hit }
        let repSong = rank.artworkSongID.flatMap { store.song($0) }
            ?? rank.songGroups.lazy.flatMap { $0 }.compactMap { store.song($0) }.first
        let repAlbum = repSong.flatMap { store.albumOf($0) }
        var resolvedArtist: TVArtist?
        if category == .artists {
            let key = ArtistIdentityPolicy.groupingKey(rank.title)
            resolvedArtist = store.library.visibleArtist(id: key).map { TVArtistMapper().map($0) }
        }
        let firstPlayable = repSong?.id ?? rank.songGroups.lazy.flatMap { $0 }.first {
            store.library.visibleSong(id: $0)?.isPlayable == true
        }
        let built = TVHomeResolvedRankVisual(
            song: repSong,
            album: repAlbum,
            artist: resolvedArtist,
            firstSongID: firstPlayable,
            tint: repAlbum?.tint ?? resolvedArtist?.tint ?? category.stageTint,
            tint2: repAlbum?.tint2 ?? resolvedArtist?.tint2 ?? category.stageSecondaryTint
        )
        cachedVisuals[cacheKey] = built
        return built
    }

    func resolveVisuals(
        for rank: HomeListeningRank,
        category: HomeListeningCategory,
        in store: TVStore
    ) -> (song: TVSong?, album: TVAlbum?, artist: TVArtist?, tint: Color, tint2: Color) {
        let v = cachedVisual(for: rank, category: category, in: store)
        return (v.song, v.album, v.artist, v.tint, v.tint2)
    }

    func slides(store: TVStore, fallback: TVHomeHeroSnapshot) -> [TVHomeChartSlide] {
        ensureVisualCacheValid(in: store)
        let slideCacheKey = "\(cachedVisualRevisionKey ?? "")#\(fallback.hero.id)#\(fallback.displayedSongCount)"
        if cachedSlidesKey == slideCacheKey, !cachedSlides.isEmpty {
            return cachedSlides
        }
        let rangeLabel = Self.rangeTitle(period)
        var result: [TVHomeChartSlide] = []

        func makePodium(for category: HomeListeningCategory) -> [TVHomeChartSlide.PodiumEntry] {
            Array(ranks(for: category).prefix(3).enumerated()).map { offset, entry in
                let visuals = cachedVisual(for: entry, category: category, in: store)
                let badge = Self.movementBadge(for: entry, ordinal: offset + 1)
                let count = entry.totalSongCount ?? 0
                let sub: String = switch category {
                case .artists:
                    count > 0 ? PMString("ext.tv.songsCount", count) : ""
                default:
                    entry.subtitle
                }
                return TVHomeChartSlide.PodiumEntry(
                    id: entry.id,
                    ordinal: offset + 1,
                    title: entry.title,
                    subtitle: sub,
                    playCount: entry.playCount,
                    deltaText: badge?.text,
                    isPositiveDelta: badge?.highlight ?? false,
                    song: visuals.song,
                    album: visuals.album,
                    artist: visuals.artist
                )
            }
        }

        let podiums: [HomeListeningCategory: [TVHomeChartSlide.PodiumEntry]] = Dictionary(
            uniqueKeysWithValues: Self.categories.map { ($0, makePodium(for: $0)) }
        )

        // 1. 三榜各自冠军轮番登台（单曲榜 NO.1 → 专辑榜 NO.1 → 艺人榜 NO.1）
        for category in [HomeListeningCategory.songs, .albums, .artists] {
            guard let champion = ranks(for: category).first else { continue }
            let visuals = cachedVisual(for: champion, category: category, in: store)
            let badge = Self.movementBadge(for: champion, ordinal: 1)
            let championCount = champion.totalSongCount ?? 0
            let subtitle: String = switch category {
            case .artists:
                championCount > 0 ? PMString("ext.tv.songsCount", championCount) : PMString("ext.tv.homeStyle.artists")
            default:
                champion.subtitle.isEmpty ? category.chartTitle : champion.subtitle
            }
            result.append(TVHomeChartSlide(
                id: "champion.\(category.rawValue).\(champion.id)",
                category: category,
                rankID: champion.id,
                ordinal: 1,
                eyebrow: "\(rangeLabel)  ·  \(category.chartTitle)",
                title: champion.title,
                subtitle: subtitle,
                badgeText: badge?.text,
                isHighlightBadge: badge?.highlight ?? true,
                playCount: champion.playCount,
                listenedMinutes: max(0, Int((champion.listenedSeconds / 60).rounded())),
                songCount: championCount,
                song: visuals.song,
                album: visuals.album,
                artist: visuals.artist,
                firstSongID: visuals.firstSongID,
                tint: visuals.tint,
                tint2: visuals.tint2,
                podium: podiums[category] ?? []
            ))
        }

        // 2. 补充单曲榜第 2–4 名高热曲目进入轮播，丰富舞台层次
        let extraSongs = ranks(for: .songs).dropFirst().prefix(3)
        for (idx, rank) in extraSongs.enumerated() {
            let ordinal = idx + 2
            let visuals = cachedVisual(for: rank, category: .songs, in: store)
            let badge = Self.movementBadge(for: rank, ordinal: ordinal)
            result.append(TVHomeChartSlide(
                id: "song.\(ordinal).\(rank.id)",
                category: .songs,
                rankID: rank.id,
                ordinal: ordinal,
                eyebrow: "\(rangeLabel)  ·  \(HomeListeningCategory.songs.chartTitle)",
                title: rank.title,
                subtitle: rank.subtitle,
                badgeText: badge?.text,
                isHighlightBadge: badge?.highlight ?? false,
                playCount: rank.playCount,
                listenedMinutes: max(0, Int((rank.listenedSeconds / 60).rounded())),
                songCount: rank.totalSongCount ?? 0,
                song: visuals.song,
                album: visuals.album,
                artist: visuals.artist,
                firstSongID: visuals.firstSongID,
                tint: visuals.tint,
                tint2: visuals.tint2,
                podium: podiums[.songs] ?? []
            ))
        }

        let builtSlides: [TVHomeChartSlide]
        if !result.isEmpty {
            builtSlides = Array(result.prefix(TVHomeRotation.limit))
        } else {
            let heroAlbum = fallback.heroAlbum
            let heroSong = fallback.heroSong
            builtSlides = [
                TVHomeChartSlide(
                    id: "fallback.\(fallback.hero.id)",
                    category: .songs,
                    rankID: nil,
                    ordinal: 1,
                    eyebrow: PMString("ext.tv.homeStyle.myCharts"),
                    title: fallback.hero.displayTitle,
                    subtitle: fallback.hero.artist,
                    badgeText: fallback.eyebrow,
                    isHighlightBadge: true,
                    playCount: 0,
                    listenedMinutes: 0,
                    songCount: fallback.displayedSongCount,
                    song: heroSong,
                    album: heroAlbum ?? fallback.hero,
                    artist: nil,
                    firstSongID: heroSong?.id,
                    tint: fallback.hero.tint,
                    tint2: fallback.hero.tint2,
                    podium: []
                )
            ]
        }
        cachedSlidesKey = slideCacheKey
        cachedSlides = builtSlides
        return builtSlides
    }
}

// MARK: - 听歌榜优先：三榜真封面三联拼贴画廊

struct TVHomeChartsShelf: View {
    let board: TVHomeChartsBoard
    let links: TVHomeLinks

    @Environment(TVStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 22) {
                Text(PMString("ext.tv.homeStyle.myCharts"))
                    .tvFont(.sectionTitle)
                TVHomeMenu(title: TVHomeChartsBoard.rangeTitle(board.period), icon: "calendar") {
                    ForEach(HomeListeningPeriod.allCases, id: \.self) { value in
                        Button(TVHomeChartsBoard.rangeTitle(value)) {
                            board.selectPeriod(value)
                        }
                    }
                }
                Spacer()
                TVPillButton(title: String(localized: "see_all"), systemImage: "chevron.forward",
                             focusBinding: links.focus, focusID: "chart.all") {
                    links.open(.ranking(board.period, .songs), "chart.all")
                }
            }
            HStack(spacing: 26) {
                ForEach(TVHomeChartsBoard.categories, id: \.self) { category in
                    chartCollageCard(category)
                }
            }
            .focusSection()
        }
        .foregroundStyle(TVColor.text)
    }

    private func chartCollageCard(_ category: HomeListeningCategory) -> some View {
        let id = "chart." + category.rawValue
        let entries = Array(board.ranks(for: category).prefix(3))
        return TVFocusButton(radius: 26, scale: 1.035, lift: 4, action: {
            links.open(.ranking(board.period, category), id)
        }, focusBinding: links.focus, focusID: id) { focused in
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let firstVisual = entries.first.map { board.resolveVisuals(for: $0, category: category, in: store) }
                let primaryTint = firstVisual?.tint ?? category.stageTint
                let secondaryTint = firstVisual?.tint2 ?? category.stageSecondaryTint

                ZStack(alignment: .leading) {
                    LinearGradient(
                        colors: [primaryTint.opacity(0.92), secondaryTint, Color(hex: "#090a10")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )

                    // 右侧 54%：真实 Top 3 封面 1+2 无缝三联拼贴海报
                    triptychCollage(entries: entries, category: category, width: w * 0.56, height: h)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .mask(LinearGradient(stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .white.opacity(0.62), location: 0.28),
                            .init(color: .white.opacity(0.96), location: 0.54),
                            .init(color: .white, location: 1.0)
                        ], startPoint: .leading, endPoint: .trailing))

                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.66), location: 0.0),
                            .init(color: .black.opacity(0.52), location: 0.48),
                            .init(color: .black.opacity(0.14), location: 0.72),
                            .init(color: .black.opacity(0.32), location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(category.chartTitle)
                                .tvFont(size: 32, weight: .heavy, relativeTo: .title2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Spacer(minLength: 4)
                        }
                        .padding(.bottom, 4)

                        if entries.isEmpty {
                            Text(TVDiscoveryText.string("empty_ranking"))
                                .tvFont(.caption)
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(2)
                        } else {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { index, rank in
                                podiumLine(rank: rank, index: index, highlighted: focused && index == 0)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 26)
                    .padding(.trailing, 14)
                    .padding(.vertical, 26)
                    .frame(width: w * 0.56, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 318)
            .foregroundStyle(.white)
            .drawingGroup()
            .clipShape(.rect(cornerRadius: 26))
        }
        .accessibilityIdentifier("tv.home." + id)
    }

    @ViewBuilder
    private func triptychCollage(
        entries: [HomeListeningRank],
        category: HomeListeningCategory,
        width: CGFloat,
        height: CGFloat
    ) -> some View {
        if entries.isEmpty {
            TVHomeIllustration(tile: category.posterTile)
                .frame(width: width, height: height)
        } else if category == .artists {
            let lead = board.resolveVisuals(for: entries[0], category: .artists, in: store)
            ZStack(alignment: .trailing) {
                TVBorderlessArtwork(album: lead.album, song: lead.song, width: width, height: height)
                    .opacity(0.55)
                HStack(spacing: -22) {
                    ForEach(Array(entries.prefix(2).reversed().enumerated()), id: \.offset) { idx, entry in
                        let vis = board.resolveVisuals(for: entry, category: .artists, in: store)
                        let diameter = idx == 1 ? min(height * 0.68, 212) : min(height * 0.48, 150)
                        if let artist = vis.artist {
                            TVArtistArtworkView(artist: artist, size: diameter)
                                .shadow(color: .black.opacity(0.48), radius: 18, y: 8)
                        } else {
                            TVBorderlessArtwork(album: vis.album, song: vis.song, width: diameter, height: diameter, cornerRadius: diameter / 2)
                                .shadow(color: .black.opacity(0.48), radius: 18, y: 8)
                        }
                    }
                }
                .padding(.trailing, 24)
            }
            .frame(width: width, height: height)
            .clipped()
        } else if entries.count == 1 {
            let lead = board.resolveVisuals(for: entries[0], category: category, in: store)
            TVBorderlessArtwork(album: lead.album, song: lead.song, width: width, height: height)
        } else {
            let gap: CGFloat = 3
            let mainW = (width * 0.62).rounded(.down)
            let sideW = max(1, width - mainW - gap)
            let lead = board.resolveVisuals(for: entries[0], category: category, in: store)
            let second = board.resolveVisuals(for: entries[1], category: category, in: store)
            HStack(spacing: gap) {
                TVBorderlessArtwork(album: lead.album, song: lead.song, width: mainW, height: height)
                if entries.count >= 3 {
                    let third = board.resolveVisuals(for: entries[2], category: category, in: store)
                    let topH = ((height - gap) / 2).rounded(.down)
                    let bottomH = max(1, height - topH - gap)
                    VStack(spacing: gap) {
                        TVBorderlessArtwork(album: second.album, song: second.song, width: sideW, height: topH)
                        TVBorderlessArtwork(album: third.album, song: third.song, width: sideW, height: bottomH)
                    }
                } else {
                    TVBorderlessArtwork(album: second.album, song: second.song, width: sideW, height: height)
                }
            }
            .frame(width: width, height: height)
            .clipped()
        }
    }

    private func podiumLine(rank: HomeListeningRank, index: Int, highlighted: Bool) -> some View {
        let rankColor: Color = switch index {
        case 0: Color(hex: "#ffe08a")
        case 1: Color(hex: "#dce6f7")
        default: Color(hex: "#e7b99a")
        }
        return HStack(spacing: 12) {
            Text(verbatim: "0\(index + 1)")
                .tvFont(size: index == 0 ? 27 : 23, weight: .black, design: .rounded, relativeTo: .caption)
                .monospacedDigit()
                .italic()
                .foregroundStyle(rankColor)
                .frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: rank.title)
                    .tvFont(.caption, weight: index == 0 ? .bold : .semibold)
                    .foregroundStyle(highlighted ? Color(hex: "#fff4d2") : .white)
                    .lineLimit(1)
                if !rank.subtitle.isEmpty && index == 0 {
                    Text(verbatim: rank.subtitle)
                        .tvFont(.meta)
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(String(format: TVDiscoveryText.string("play_count"), rank.playCount))
                .tvFont(.meta, weight: .semibold)
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.86))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.white.opacity(index == 0 ? 0.18 : 0.10), in: Capsule())
                .lineLimit(1)
                .fixedSize()
        }
    }
}

// MARK: - 听歌榜优先：Viozi 式建筑感大数字 Top 10 海报长廊

struct TVHomeTopTenShelf: View {
    let board: TVHomeChartsBoard
    let links: TVHomeLinks

    @Environment(TVStore.self) private var store

    var body: some View {
        let topSongs = Array(board.topSongs.prefix(10))
        if !topSongs.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    Text(HomeListeningCategory.songs.chartTitle)
                        .tvFont(.sectionTitle)
                        .foregroundStyle(TVColor.text)
                    Text(TVHomeChartsBoard.rangeTitle(board.period))
                        .tvFont(.caption, weight: .semibold)
                        .foregroundStyle(TVColor.textFaint)
                    Spacer()
                    TVPillButton(
                        title: PMString("ext.tv.home.playAll"),
                        systemImage: "play.fill",
                        focusBinding: links.focus,
                        focusID: "chart.top10.playAll"
                    ) {
                        let queue = board.playableSongIDs(for: .songs, in: store)
                        if store.playResolvedQueue(songIDs: queue, shuffled: false) {
                            links.player()
                        }
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 34) {
                        ForEach(Array(topSongs.enumerated()), id: \.element.id) { index, rank in
                            rankedPoster(rank: rank, ordinal: index + 1)
                        }
                    }
                    .padding(.vertical, 28)
                    .padding(.horizontal, 20)
                }
                .scrollClipDisabled()
            }
            .focusSection()
        }
    }

    private func rankedPoster(rank: HomeListeningRank, ordinal: Int) -> some View {
        let visuals = board.cachedVisual(for: rank, category: .songs, in: store)
        let cardW: CGFloat = 228
        let focusID = "chart.top10.\(rank.id)"
        let numberGradient: LinearGradient = switch ordinal {
        case 1:
            LinearGradient(colors: [Color(hex: "#ffe28a"), Color(hex: "#c97b2c").opacity(0.18)],
                           startPoint: .top, endPoint: .bottom)
        case 2:
            LinearGradient(colors: [Color(hex: "#eef4ff"), Color(hex: "#7c8ca8").opacity(0.16)],
                           startPoint: .top, endPoint: .bottom)
        case 3:
            LinearGradient(colors: [Color(hex: "#f5c49e"), Color(hex: "#8f5536").opacity(0.16)],
                           startPoint: .top, endPoint: .bottom)
        default:
            LinearGradient(colors: [TVColor.text.opacity(0.54), TVColor.text.opacity(0.08)],
                           startPoint: .top, endPoint: .bottom)
        }

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom, spacing: -18) {
                Text(verbatim: String(ordinal))
                    .font(.system(size: ordinal >= 10 ? 132 : 156, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .tracking(ordinal >= 10 ? -10 : -6)
                    .foregroundStyle(numberGradient)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: 186, alignment: .bottom)
                    .drawingGroup()
                    .offset(y: 22)
                    .accessibilityHidden(true)

                Button {
                    let queue = board.playableSongIDs(for: .songs, startingAt: rank.id, in: store)
                    if !queue.isEmpty, store.playResolvedQueue(songIDs: queue, shuffled: false) {
                        links.player()
                    }
                } label: {
                    TVBorderlessArtwork(album: visuals.album, song: visuals.song, width: cardW, height: cardW, cornerRadius: 16)
                        .overlay(alignment: .topTrailing) {
                            Text(String(format: TVDiscoveryText.string("play_count"), rank.playCount))
                                .tvFont(.meta, weight: .bold)
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.62), in: Capsule())
                                .padding(12)
                        }
                }
                .buttonStyle(.card)
                .modifier(TVExternalFocusModifier(binding: links.focus, id: focusID))
                .tvSpeculativeWarmStart(
                    songID: visuals.firstSongID,
                    active: links.focus.wrappedValue == focusID
                )
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: rank.title)
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if let badge = TVHomeChartsBoard.movementBadge(for: rank, ordinal: ordinal), ordinal <= 3 || rank.isNewEntry || (rank.positionsGained ?? 0) > 0 {
                        Text(verbatim: badge.text)
                            .tvFont(.meta, weight: .bold)
                            .foregroundStyle(badge.highlight ? TVColor.brand : TVColor.textMuted)
                            .lineLimit(1)
                    } else if !rank.subtitle.isEmpty {
                        Text(verbatim: rank.subtitle)
                            .tvFont(.caption)
                            .foregroundStyle(TVColor.textFaint)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.leading, ordinal >= 10 ? 92 : 62)
            .frame(width: cardW + (ordinal >= 10 ? 92 : 62), alignment: .leading)
        }
    }
}

// MARK: - 完整排行榜全屏页（左栏真封面三联海报）

struct TVHomeRankingPage: View {
    let period: HomeListeningPeriod
    let category: HomeListeningCategory
    let openPlayer: () -> Void
    @Environment(TVStore.self) private var store
    @Environment(\.tvListeningHistory) private var listeningHistory
    @Environment(\.dismiss) private var dismiss
    @State private var destination: TVBrowseDestination?
    @State private var selected: HomeListeningCategory?
    @State private var previewRanks: [HomeListeningRank] = []

    var body: some View {
        let current = selected ?? category
        HStack(alignment: .top, spacing: 60) {
            rankingPoster(for: current)
                .frame(width: 465, height: 620)
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.90)], startPoint: .center, endPoint: .bottom))
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(PMString("ext.tv.homeStyle.myCharts")).tvFont(.caption, weight: .semibold)
                            .foregroundStyle(.white.opacity(0.78))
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
        .background(TVAmbientBackdrop(tint: current.stageTint, tint2: TVColor.brand, strength: 0.72))
        .onExitCommand { dismiss() }
        .task(id: "\(period.rawValue)#\(current.rawValue)#\(store.recommendationRevision)") {
            guard current != .folders, let ledger = try? await listeningHistory.database() else {
                previewRanks = []
                return
            }
            let config = store.library.artistNameConfiguration
            let loaded = try? await Task.detached(priority: .utility) {
                try ledger.ranks(period: period, category: current, limit: 3, configuration: config)
            }.value
            if !Task.isCancelled { previewRanks = loaded ?? [] }
        }
        .tvFullScreenCover(item: $destination) { item in
            TVSongCollectionView(destination: item, openPlayer: openPlayer).environment(store)
        }
    }

    @ViewBuilder
    private func rankingPoster(for current: HomeListeningCategory) -> some View {
        if previewRanks.isEmpty {
            TVHomeIllustration(tile: current.posterTile)
        } else {
            let songs = previewRanks.compactMap { rank in
                rank.artworkSongID.flatMap { store.song($0) }
                    ?? rank.songGroups.lazy.flatMap { $0 }.compactMap { store.song($0) }.first
            }
            if songs.count >= 3 {
                VStack(spacing: 3) {
                    TVBorderlessArtwork(song: songs[0], width: 465, height: 382)
                    HStack(spacing: 3) {
                        TVBorderlessArtwork(song: songs[1], width: 231, height: 235)
                        TVBorderlessArtwork(song: songs[2], width: 231, height: 235)
                    }
                }
            } else if let first = songs.first {
                TVBorderlessArtwork(song: first, width: 465, height: 620)
            } else {
                TVHomeIllustration(tile: current.posterTile)
            }
        }
    }
}
#endif
