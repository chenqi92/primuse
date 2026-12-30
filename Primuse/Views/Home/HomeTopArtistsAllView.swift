#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 「常听艺人」点开后的完整排行页：合并本机听歌记录与已连接媒体服务端的播放统计，
/// 按播放次数从多到少列出艺人，点击艺人进入详情页。
struct HomeTopArtistsAllView: View {
    /// Mac 首页内嵌整页替换时的返回回调；iOS / iPadOS 走导航栈，不传。
    var onBack: (() -> Void)? = nil
    var historyStore: PlayHistoryStore = .shared

    nonisolated static let pageLimit = 200

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(RadioStationsStore.self) private var radioStore
    @Environment(SourcesStore.self) private var sourcesStore: SourcesStore?
    @Environment(ServerListeningStatsService.self) private var serverStats: ServerListeningStatsService?
    @State private var period: HomeListeningPeriod = .all
    @State private var rows: [HomeTopArtistsRanking.Row] = []
    @State private var scopeNote: String = ""
    @State private var searchText = ""
    @State private var loadedPeriod: HomeListeningPeriod?

    private struct Request: Equatable {
        let period: HomeListeningPeriod
        let historySnapshot: PlayHistoryStore.SnapshotRevision
        let historyResolution: Int
        let membership: Int
        let collection: Int
        let artistNameConfiguration: ArtistNameConfiguration
        let serverFingerprint: String
        let serverRevision: Int
    }

    private var eligibleSources: [MusicSource] {
        HomeListeningRankingSources.eligibleServerSources(in: sourcesStore?.sources ?? [])
    }

    private var currentRequest: Request {
        let sources = eligibleSources
        return Request(
            period: period,
            historySnapshot: historyStore.snapshotRevision,
            historyResolution: historyStore.resolutionRevision,
            membership: MergedListeningServers.membershipRevision(of: library),
            collection: library.catalogHost.map { Int(truncatingIfNeeded: $0.revisions.membership) }
                ?? library.visibleSongCollectionRevision,
            artistNameConfiguration: library.artistNameConfiguration,
            serverFingerprint: sources.map { $0.id + ":" + ServerListeningStatsFingerprint.configuration(for: $0) }
                .joined(separator: ","),
            serverRevision: sources.isEmpty ? 0 : (serverStats?.snapshotsRevision ?? 0)
        )
    }

    private var pageTitle: String {
        HomeFreeformText.string("home_freeform_feed_topArtists")
    }

    private var filteredRows: [HomeTopArtistsRanking.Row] {
        guard loadedPeriod == period else { return [] }
        guard let query = LibraryFindPolicy.query(searchText) else { return rows }
        return rows.filter { LibraryFindPolicy.matches(query, fields: [$0.displayName, $0.title]) }
    }

    var body: some View {
        let request = currentRequest
        let matches = filteredRows
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                #if os(macOS)
                MacLibraryFindField(text: $searchText, prompt: "filter_artists_placeholder", width: 180)
                #endif
                content(matches)
                if !scopeNote.isEmpty, !matches.isEmpty {
                    Text(verbatim: scopeNote)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, Self.horizontalPadding)
            .padding(.top, 12)
            .padding(.bottom, Self.bottomPadding)
        }
        .task(id: request) {
            await load(request)
        }
        #if os(iOS)
        .libraryPageFind(text: $searchText, prompt: "filter_artists_placeholder")
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        #else
        .background(PMColor.bg.ignoresSafeArea())
        .navigationBarBackButtonHidden(true)
        #endif
        .accessibilityIdentifier("home.topArtists.all")
    }

    #if os(macOS)
    private static let horizontalPadding = PMSpace.xxxl
    private static let bottomPadding: CGFloat = 112
    #else
    private static let horizontalPadding: CGFloat = 20
    private static let bottomPadding: CGFloat = 24
    #endif

    @ViewBuilder
    private var header: some View {
        #if os(macOS)
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("home_title")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textMuted)
                Text(verbatim: pageTitle)
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(PMColor.text)
                    .accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 16)
            periodPicker
                .fixedSize()
            if let onBack {
                MacNavigationBackButton(accessibilityIdentifier: "home.topArtists.all.back", action: onBack)
            }
        }
        .padding(.top, 12)
        #else
        periodPicker
        #endif
    }

    private var periodPicker: some View {
        Picker("stats_range", selection: $period) {
            ForEach(HomeListeningPeriod.allCases, id: \.self) { choice in
                Text(LocalizedStringKey("stats_range_" + choice.rawValue)).tag(choice)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("home.topArtists.all.period")
    }

    @ViewBuilder
    private func content(_ matches: [HomeTopArtistsRanking.Row]) -> some View {
        if loadedPeriod != period {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 200)
        } else if rows.isEmpty {
            EmptyStateView(
                titleKey: "stats_empty_title",
                descriptionKey: "stats_empty_desc",
                systemImage: "music.mic"
            )
        } else if matches.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(matches.enumerated()), id: \.element.id) { index, row in
                    rowEntry(row)
                    if index < matches.count - 1 {
                        Divider().padding(.leading, 94)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func rowEntry(_ row: HomeTopArtistsRanking.Row) -> some View {
        if let artist = row.artist {
            #if os(iOS)
            NavigationLink(value: artist) {
                rowLabel(row, showsChevron: true)
            }
            .buttonStyle(.plain)
            .contextMenu { artistContextMenu(artist) }
            .accessibilityIdentifier("home.topArtists.all.row.\(row.position)")
            #else
            Button {
                NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
            } label: {
                rowLabel(row, showsChevron: true)
            }
            .buttonStyle(.plain)
            .contextMenu { artistContextMenu(artist) }
            .accessibilityIdentifier("home.topArtists.all.row.\(row.position)")
            #endif
        } else if !row.playableSongIDs.isEmpty {
            Button {
                HomeFreeformPlaybackCoordinator.playSongIDs(row.playableSongIDs, shuffled: false, player: player)
            } label: {
                rowLabel(row, showsChevron: false)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    HomeFreeformPlaybackCoordinator.playSongIDs(row.playableSongIDs, shuffled: false, player: player)
                } label: {
                    Label(String(localized: "play"), systemImage: "play.fill")
                }
                Button {
                    HomeFreeformPlaybackCoordinator.playSongIDs(row.playableSongIDs, shuffled: true, player: player)
                } label: {
                    Label(String(localized: "shuffle"), systemImage: "shuffle")
                }
            }
            .accessibilityIdentifier("home.topArtists.all.row.\(row.position)")
        } else {
            rowLabel(row, showsChevron: false)
                .accessibilityIdentifier("home.topArtists.all.row.\(row.position)")
        }
    }

    private func rowLabel(_ row: HomeTopArtistsRanking.Row, showsChevron: Bool) -> some View {
        let isPodium = row.position <= HomeListeningRankBoardPolicy.podiumSize
        return HStack(spacing: 12) {
            Text(verbatim: row.position.formatted())
                .font(.subheadline.weight(isPodium ? .bold : .semibold).monospacedDigit())
                .foregroundStyle(isPodium ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(minWidth: 26, alignment: .trailing)

            rowArtwork(row)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let songCount = row.artist?.songCount, songCount > 0 {
                    Text(verbatim: LibraryCountText.songs(songCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Text(verbatim: LibraryCountText.plays(row.playCount))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(isPodium ? .primary : .secondary)
                .lineLimit(1)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func rowArtwork(_ row: HomeTopArtistsRanking.Row) -> some View {
        if let artist = row.artist {
            ArtistArtworkView(artist: artist, size: 48, cornerRadius: 24)
        } else if let song = row.fallbackSongID.flatMap({ library.unobservedVisibleSong(id: $0) }) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 48,
                cornerRadius: 24,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                placeholderIcon: "music.mic"
            )
        } else {
            CachedArtworkView(
                coverRef: nil,
                songID: nil,
                size: 48,
                cornerRadius: 24,
                placeholderIcon: "music.mic"
            )
        }
    }

    @ViewBuilder
    private func artistContextMenu(_ artist: Artist) -> some View {
        let card = HomeFreeformCardItem(
            id: "artist:\(artist.id)", title: artist.name,
            subtitle: LibraryCountText.songs(artist.songCount),
            badge: nil, tintHex: nil, symbolName: "music.mic",
            coverSongs: [], payload: .artist(artist)
        )
        Button {
            HomeFreeformPlaybackCoordinator.playItem(
                card, within: [], shuffled: false, library: library, player: player, radioStore: radioStore
            )
        } label: {
            Label(String(localized: "play"), systemImage: "play.fill")
        }
        Button {
            HomeFreeformPlaybackCoordinator.playItem(
                card, within: [], shuffled: true, library: library, player: player, radioStore: radioStore
            )
        } label: {
            Label(String(localized: "shuffle"), systemImage: "shuffle")
        }
    }

    private func load(_ request: Request) async {
        let loaded = await HomeTopArtistsRanking.loadRows(
            period: request.period,
            limit: Self.pageLimit,
            sources: eligibleSources,
            stats: serverStats,
            library: library,
            historyStore: historyStore
        )
        guard !Task.isCancelled, currentRequest == request else { return }
        if let loaded {
            rows = loaded.rows
            scopeNote = loaded.scopeNote
        } else if loadedPeriod != request.period {
            rows = []
            scopeNote = ""
        }
        loadedPeriod = request.period
    }
}

enum HomeTopArtistsRanking {
    struct Row: Identifiable, Equatable {
        let id: String
        let position: Int
        let title: String
        let playCount: Int
        let artist: Artist?
        let fallbackSongID: String?
        // crash-pattern: allow song-id-collection-property bounded up to 50 playable song IDs for an unmatched ranked artist row
        let playableSongIDs: [String]

        var displayName: String { artist?.name ?? title }
    }

    struct Loaded {
        let rows: [Row]
        let scopeNote: String
    }

    @MainActor
    static func loadRows(
        period: HomeListeningPeriod,
        limit: Int,
        sources: [MusicSource] = [],
        stats: ServerListeningStatsService? = nil,
        library: MusicLibrary,
        historyStore: PlayHistoryStore = .shared
    ) async -> Loaded? {
        let reader = PlaybackCatalogAccess.reader(for: library)
        guard let merged = await HomeListeningMergedRanking.compute(
            sources: sources,
            stats: stats,
            reader: reader,
            limit: limit,
            membership: MergedListeningServers.membershipRevision(of: library),
            folders: nil,
            period: period,
            category: .artists,
            calendar: ListeningCalendar.current,
            artistNameConfiguration: library.artistNameConfiguration,
            historyStore: historyStore
        ) else {
            return nil
        }

        let artistsByName = await resolveVisibleArtists(
            named: merged.ranks.map(\.title),
            reader: reader,
            library: library
        )
        let built = merged.ranks.enumerated().map { index, rank -> Row in
            let matched = artistsByName[rank.title] ?? artistsByName[rank.title.lowercased()]
            let playable: [String] = matched == nil
                ? Array(rank.songGroups.compactMap { group in
                    group.first { library.unobservedVisibleSong(id: $0)?.isPlayable == true }
                }.prefix(50))
                : []
            let fallbackSong = rank.artworkSongID ?? playable.first ?? rank.songIDs.first
            return Row(
                id: rank.id,
                position: index + 1,
                title: rank.title,
                playCount: rank.playCount,
                artist: matched,
                fallbackSongID: fallbackSong,
                playableSongIDs: playable
            )
        }
        return Loaded(rows: built, scopeNote: merged.notes.scopeSuffix())
    }

    /// 自由排版「常听艺人」货架数据源：iOS 快照已有按播放次数排序的 `topArtists` 时直接用；
    /// Mac 或快照为空时按播放历史从多到少取，不足 `limit` 位时按曲库艺人顺序补齐。
    @MainActor
    static func shelfArtists(
        snapshot: [Artist],
        isRankedSnapshot: Bool,
        limit: Int,
        library: MusicLibrary,
        historyStore: PlayHistoryStore = .shared
    ) async -> [Artist] {
        if isRankedSnapshot, !snapshot.isEmpty {
            return Array(snapshot.prefix(limit))
        }
        let poolLimit = max(limit, 20)
        let configuration = library.artistNameConfiguration
        let historyNames: [String]
        if let ledger = try? await historyStore.historyDatabase() {
            historyNames = (try? await Task.detached(priority: .utility) {
                try ledger.ranks(period: .all, category: .artists, limit: poolLimit, configuration: configuration).map(\.title)
            }.value) ?? []
        } else {
            historyNames = []
        }
        if let reader = PlaybackCatalogAccess.reader(for: library),
           let resolved = try? await catalogTopArtists(reader: reader, historyNames: historyNames, limit: poolLimit) {
            return Array(resolved.prefix(limit))
        }
        if !historyNames.isEmpty {
            var result: [Artist] = []
            var seen = Set<String>()
            for name in historyNames {
                if let artist = library.visibleArtist(named: name), seen.insert(artist.id).inserted {
                    result.append(artist)
                    if result.count >= limit { return result }
                }
            }
            for artist in snapshot where seen.insert(artist.id).inserted {
                result.append(artist)
                if result.count >= limit { break }
            }
            if !result.isEmpty { return result }
        }
        return Array(snapshot.prefix(limit))
    }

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
                        if result.count >= limit { return result }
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

    @MainActor
    private static func resolveVisibleArtists(
        named names: [String],
        reader: LibraryCatalogReader?,
        library: MusicLibrary
    ) async -> [String: Artist] {
        let uniqueNames = Array(Set(names))
        guard !uniqueNames.isEmpty else { return [:] }
        if let reader,
           let resolved = try? await reader.read({ catalog -> [String: Artist] in
               let visibleKeys = Set(try catalog.artistKeys(visibleOnly: true).keys)
               var wantedKeys: [Int32] = []
               var seenKeys = Set<Int32>()
               for name in uniqueNames {
                   if let id = LibraryCatalogReader.artistIDs(forNames: [name]).first,
                      let key = try catalog.artistKey(id: id),
                      visibleKeys.contains(key),
                      seenKeys.insert(key).inserted {
                       wantedKeys.append(key)
                   }
               }
               guard !wantedKeys.isEmpty else { return [:] }
               let fetched = try catalog.artists(keys: wantedKeys, visibleCounts: true)
               var map: [String: Artist] = [:]
               for artist in fetched {
                   map[artist.name] = artist
                   let lowered = artist.name.lowercased()
                   if map[lowered] == nil { map[lowered] = artist }
               }
               return map
           }) {
            return resolved
        }
        var fallback: [String: Artist] = [:]
        for name in uniqueNames {
            if let artist = library.visibleArtist(named: name) {
                fallback[name] = artist
                let lowered = artist.name.lowercased()
                if fallback[lowered] == nil { fallback[lowered] = artist }
            }
        }
        return fallback
    }
}
#endif
