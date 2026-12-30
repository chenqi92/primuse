#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// 自由分类区块点击「查看全部」或分类磁贴后展开的切片详情页。
struct HomeFreeformSliceDetailView: View {
    let destination: HomeFreeformSliceDestination
    var onClose: (() -> Void)? = nil

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(RadioStationsStore.self) private var radioStore
    #if os(iOS)
    @Environment(\.pmHeightClass) private var heightClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(CollectionCoverWall.preferenceKey) private var usesCoverWall = CollectionCoverWall.defaultEnabled
    @AppStorage(PlaylistDetailDisplayPreferences.compactHeaderKey) private var prefersCompactHeader = false
    @State private var hasWallCovers = false
    @State private var isFindPresented = false
    #endif
    @State private var query = ""
    @State private var mode: ContentMode = .songs
    @State private var isPrepared = false
    // crash-pattern: allow song-id-collection-property bounded up to 500 matched playable song IDs in a freeform slice detail page
    @State private var matchedSongIDs: [String] = []
    // crash-pattern: allow library-array-property bounded up to 200 displayed songs in a freeform slice detail page
    @State private var songs: [Song] = []
    // crash-pattern: allow library-array-property bounded up to 120 aggregated albums in a freeform slice detail page
    @State private var albums: [Album] = []
    @State private var curatedItems: [HomeFreeformCardItem] = []

    private enum ContentMode: String, CaseIterable, Identifiable {
        case songs
        case albums

        var id: String { rawValue }
    }

    private static let maxDetailSongs = 200
    private nonisolated static let maxDetailQueueIDs = 500

    private var tint: Color {
        switch destination {
        case .ruleSlice(_, _, _, _, let hex):
            Color(freeformHex: hex) ?? Color.accentColor
        case .blockAll(let block):
            Color(freeformHex: block.tintHex) ?? Color.accentColor
        default:
            Color.accentColor
        }
    }

    private var filteredSongs: [Song] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return songs }
        return songs.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed)
                || ($0.artistName?.localizedCaseInsensitiveContains(trimmed) == true)
                || ($0.albumTitle?.localizedCaseInsensitiveContains(trimmed) == true)
        }
    }

    private var filteredAlbums: [Album] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return albums }
        return albums.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(trimmed)
                || ($0.artistName?.localizedCaseInsensitiveContains(trimmed) == true)
        }
    }

    var body: some View {
        detailScroll
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onClose {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("done") { onClose() }
                    }
                }
            }
            #endif
            .task(id: "\(destination.id)-\(library.searchRevision)-\(library.playlistCollectionRevision)-\(PlaylistHiddenState.shared.revision)-\(library.readableCatalogReader != nil)") {
                await loadContent()
            }
    }

    @ViewBuilder
    private var detailScroll: some View {
        #if os(iOS)
        if showsCoverWall {
            let isFinding = isFindPresented || !query.isEmpty
            LibraryDetailTopBleedScroll(bleedsUnderTopBar: !isFinding) { topInset in
                VStack(spacing: 20) {
                    if !isFinding {
                        coverWallHeader(topInset: topInset)
                    }
                    detailItems
                }
                .padding(.bottom, 100)
            }
            .accessibilityIdentifier("home.freeform.sliceDetail")
            .libraryDetailFind(isPresented: $isFindPresented, text: $query, prompt: "search_title")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        pmWithAnimation(.control) { isFindPresented = true }
                    } label: {
                        Label("search_title", systemImage: "magnifyingglass")
                    }
                    .accessibilityIdentifier("home.freeform.likedFind")
                }
            }
        } else {
            classicScroll
                .navigationTitle(destination.displayTitle)
                .scrollDismissesKeyboard(.immediately)
                .searchable(text: $query)
        }
        #else
        classicScroll
        #endif
    }

    #if os(iOS)
    private var showsCoverWall: Bool {
        destination.isLikedSongs && usesCoverWall && !prefersCompactHeader && !heightClass.isCompact
            && (!isPrepared || hasWallCovers)
    }

    private var wallSubtitle: String {
        if isPrepared, matchedSongIDs.count < Self.maxDetailQueueIDs {
            return LibraryCountText.songs(matchedSongIDs.count)
        }
        // 切片队列有上限，不能把截断后的长度当成喜欢的歌曲总数。
        guard let count = library.playlistCountIfReadyForDisplay(MusicLibrary.likedSongsPlaylistID) else { return "" }
        return LibraryCountText.songs(count)
    }

    private func coverWallHeader(topInset: CGFloat) -> some View {
        VStack(spacing: 12) {
            CollectionCoverWallHeader(
                title: destination.displayTitle,
                subtitle: wallSubtitle,
                songs: songs,
                nowPlaying: player.currentSong,
                songsAreLoading: !isPrepared,
                wallHeight: horizontalSizeClass == .regular ? 340 : 300,
                topInset: topInset
            ) {
                EmptyView()
            }
            .accessibilityIdentifier("home.freeform.likedCoverWall")

            if !matchedSongIDs.isEmpty {
                playbackButtons(expanded: true)
                    .controlSize(.large)
                    .tint(tint)
                    .padding(.horizontal)
            }
        }
    }
    #endif

    private var classicScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                #if os(macOS)
                HStack(spacing: 12) {
                    if let onClose {
                        Button {
                            onClose()
                        } label: {
                            Label(String(localized: "back"), systemImage: "chevron.left")
                        }
                        .buttonStyle(.bordered)
                        .macDetailBack(onClose)
                    }
                    Spacer()
                    TextField(String(localized: "search_title"), text: $query)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                #endif

                headerCard
                    .padding(.horizontal, 20)
                    .padding(.top, 8)

                detailItems
            }
            .padding(.bottom, 100)
        }
        .accessibilityIdentifier("home.freeform.sliceDetail")
    }

    @ViewBuilder
    private var detailItems: some View {
        if !isPrepared {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
        } else if !curatedItems.isEmpty {
            curatedGrid
        } else if songs.isEmpty && albums.isEmpty {
            ContentUnavailableView(
                HomeFreeformText.string("home_freeform_slice_empty"),
                systemImage: "music.note"
            )
            .padding(.vertical, 36)
        } else {
            if !albums.isEmpty && !songs.isEmpty {
                Picker("", selection: $mode) {
                    Text("tab_songs").tag(ContentMode.songs)
                    Text("tab_albums").tag(ContentMode.albums)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
            }

            if mode == .albums && !albums.isEmpty {
                albumsGrid
            } else {
                songsList
            }
        }
    }

    private var headerCard: some View {
        let representativeItem = HomeFreeformCardItem(
            id: destination.id,
            title: destination.displayTitle,
            subtitle: LibraryCountText.songs(matchedSongIDs.count),
            badge: nil,
            tintHex: nil,
            symbolName: "sparkles.rectangle.stack",
            coverSongs: Array(songs.prefix(4)),
            payload: .slice(destination, songIDs: matchedSongIDs)
        )
        return HStack(spacing: 16) {
            HomeFreeformArtworkThumb(
                item: representativeItem,
                size: 96,
                cornerRadius: 14,
                prefersCollage: songs.count >= 4
            )
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)

            VStack(alignment: .leading, spacing: 8) {
                Text(destination.displayTitle)
                    .font(.title3.weight(.bold))
                    .lineLimit(2)

                if !matchedSongIDs.isEmpty, matchedSongIDs.count < Self.maxDetailQueueIDs {
                    Text(LibraryCountText.songs(matchedSongIDs.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !matchedSongIDs.isEmpty {
                    playbackButtons(expanded: false)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: [tint.opacity(0.18), Color.primary.opacity(0.03)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }

    private func playbackButtons(expanded: Bool) -> some View {
        let containerID = HomeFreeformPlaybackCoordinator.sliceResumeID(destination)
        let _ = PlaylistResumeLedger.shared.revision
        let resumeOffer = HomeFreeformPlaybackCoordinator.resumeOffer(
            containerID: containerID, songIDs: matchedSongIDs, player: player
        )
        return HStack(spacing: expanded ? 10 : 8) {
            if let resumeOffer {
                Button {
                    HomeFreeformPlaybackCoordinator.resumeTrackableSongIDs(
                        matchedSongIDs, containerID: containerID, offer: resumeOffer, player: player
                    )
                } label: {
                    Label("playlist_resume_continue", systemImage: "play.circle.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(tint)
            }
            Button {
                HomeFreeformPlaybackCoordinator.playTrackableSongIDs(
                    matchedSongIDs, containerID: containerID, shuffled: false, player: player
                )
            } label: {
                if expanded {
                    Label("play", systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(.text(on: tint))
                        .frame(maxWidth: .infinity, minHeight: 24)
                } else {
                    Label("play", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
            .buttonBorderShape(expanded ? .automatic : .capsule)

            Button {
                HomeFreeformPlaybackCoordinator.playSongIDs(matchedSongIDs, shuffled: true, player: player)
            } label: {
                if expanded {
                    ViewThatFits(in: .horizontal) {
                        Label("shuffle", systemImage: "shuffle").fixedSize()
                        Image(systemName: "shuffle")
                    }
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 24)
                } else {
                    Image(systemName: "shuffle")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(expanded ? .automatic : .capsule)
            .accessibilityLabel(Text("shuffle"))
        }
    }

    private var songsList: some View {
        LazyVStack(spacing: 0) {
            ForEach(EnumeratedRows(filteredSongs), id: \.element.id) { index, song in
                let isPlaying = player.currentSong?.id == song.id
                Button {
                    let queue = filteredSongs.map(\.id)
                    HomeFreeformPlaybackCoordinator.playSongIDs(
                        queue.isEmpty ? matchedSongIDs : queue,
                        startingWith: song,
                        shuffled: false,
                        player: player
                    )
                } label: {
                    HStack(spacing: 12) {
                        CachedArtworkView(
                            coverRef: song.coverArtFileName,
                            songID: song.id,
                            size: 46,
                            cornerRadius: 8,
                            sourceID: song.sourceID,
                            filePath: song.filePath,
                            fileFormat: song.fileFormat
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                .lineLimit(1)
                            Text(song.artistName ?? String(localized: "unknown_artist"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if let year = song.year, (1900...2100).contains(year) {
                            Text(verbatim: String(year))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 7)
                    .padding(.horizontal, 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if index < filteredSongs.count - 1 {
                    Divider().padding(.leading, 78).padding(.trailing, 20)
                }
            }
        }
    }

    private var albumsGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 14, alignment: .top)], spacing: 18) {
            ForEach(filteredAlbums) { album in
                #if os(iOS)
                NavigationLink(value: album) {
                    AlbumCardView(album: album, showsSongCount: true)
                }
                .buttonStyle(.plain)
                #else
                Button {
                    let card = HomeFreeformDataResolver.albumCard(album, artworkSong: nil, tintHex: nil)
                    HomeFreeformPlaybackCoordinator.playItem(
                        card, within: [], shuffled: false, library: library, player: player, radioStore: radioStore
                    )
                } label: {
                    AlbumCardView(album: album, showsSongCount: true)
                }
                .buttonStyle(.plain)
                #endif
            }
        }
        .padding(.horizontal, 20)
    }

    private var curatedTapBehavior: HomeFreeformTapBehavior {
        if case .blockAll(let block) = destination {
            return block.tapBehavior
        }
        return .automatic
    }

    private var curatedGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 156), spacing: 12)], spacing: 12) {
            ForEach(curatedItems) { item in
                curatedGridCell(item)
                    .contextMenu {
                        Button {
                            HomeFreeformPlaybackCoordinator.playItem(
                                item, within: [], shuffled: false, library: library, player: player, radioStore: radioStore
                            )
                        } label: {
                            Label(String(localized: "play"), systemImage: "play.fill")
                        }
                        Button {
                            HomeFreeformPlaybackCoordinator.playItem(
                                item, within: [], shuffled: true, library: library, player: player, radioStore: radioStore
                            )
                        } label: {
                            Label(String(localized: "shuffle"), systemImage: "shuffle")
                        }
                    }
            }
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func curatedGridCell(_ item: HomeFreeformCardItem) -> some View {
        if curatedTapBehavior == .playImmediately {
            Button {
                HomeFreeformPlaybackCoordinator.playItem(
                    item, within: [], shuffled: false, library: library, player: player, radioStore: radioStore
                )
            } label: {
                curatedCardBody(item)
            }
            .buttonStyle(.plain)
        } else {
            #if os(iOS)
            switch item.payload {
            case .playlist(let playlist, _):
                NavigationLink(value: playlist) { curatedCardBody(item) }
                    .buttonStyle(.plain)
            case .smartPlaylist(let smart, _):
                NavigationLink(value: smart) { curatedCardBody(item) }
                    .buttonStyle(.plain)
            case .album(let album):
                NavigationLink(value: album) { curatedCardBody(item) }
                    .buttonStyle(.plain)
            case .artist(let artist):
                NavigationLink(value: artist) { curatedCardBody(item) }
                    .buttonStyle(.plain)
            default:
                Button {
                    HomeFreeformPlaybackCoordinator.playItem(
                        item, within: [], shuffled: false, library: library, player: player, radioStore: radioStore
                    )
                } label: {
                    curatedCardBody(item)
                }
                .buttonStyle(.plain)
            }
            #else
            Button {
                switch item.payload {
                case .playlist(let playlist, _):
                    NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: playlist)
                case .smartPlaylist(let smart, _):
                    NotificationCenter.default.post(name: .primuseDetailOpenPlaylist, object: smart)
                case .album(let album):
                    NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: album)
                case .artist(let artist):
                    NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
                default:
                    HomeFreeformPlaybackCoordinator.playItem(
                        item, within: [], shuffled: false, library: library, player: player, radioStore: radioStore
                    )
                }
            } label: {
                curatedCardBody(item)
            }
            .buttonStyle(.plain)
            #endif
        }
    }

    private func curatedCardBody(_ item: HomeFreeformCardItem) -> some View {
        HStack(spacing: 10) {
            HomeFreeformArtworkThumb(item: item, size: 46, cornerRadius: 9, prefersCollage: true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// 任务取消(离开了页面、曲库又变了)时为 nil:只算了一半的几张卡不当成整组。
    static func curatedItems(
        _ entries: [HomeFreeformCuratedEntry], sortOrder: HomeFreeformSortOrder, library: MusicLibrary
    ) async -> [HomeFreeformCardItem]? {
        var loaded: [HomeFreeformCardItem] = []
        for entry in entries {
            guard !Task.isCancelled else { return nil }
            if let item = await HomeFreeformDataResolver.resolveCuratedEntry(entry, sortOrder: sortOrder, library: library) {
                loaded.append(item)
            }
        }
        return Task.isCancelled ? nil : StoredItemIdentity.distinct(loaded, by: \.id)
    }

    private func loadContent() async {
        // 目录还读不了:读出来的空不算「没有内容」,原来的照旧摆着;能读了键会变、再来一次。
        guard !library.isWaitingForTheCatalog else { return }
        var ids: [String] = []
        var initialGranularity: HomeFreeformContentGranularity = .songs

        switch destination {
        case .ruleSlice(let title, let group, let sort, let granularity, _):
            initialGranularity = granularity
            ids = await HomeFreeformDataResolver.evaluateRuleMatch(
                id: "slice.rule.\(group.id)", title: title, group: group, sortOrder: sort,
                limit: Self.maxDetailQueueIDs, includeExactTotal: false, library: library
            ).songIDs

        case .genreSlice(let genreID, let genreName, let sort, let granularity):
            initialGranularity = granularity
            if let reader = PlaybackCatalogAccess.reader(for: library),
               let fetched = try? await reader.read({ catalog -> [String] in
                   let rows = try catalog.genreSongRowList(genreID: genreID).rowids
                   return try catalog.songs(rowids: Array(rows.prefix(Self.maxDetailQueueIDs))).map(\.id)
               }), !fetched.isEmpty {
                ids = fetched
            } else {
                let group = SmartPlaylistRuleGroup(
                    rules: [SmartPlaylistRule(field: .genre, op: .contains, value: genreName)],
                    combinator: .and
                )
                ids = await HomeFreeformDataResolver.evaluateRuleMatch(
                    id: "slice.genre.\(genreID)", title: genreName, group: group, sortOrder: sort,
                    limit: Self.maxDetailQueueIDs, includeExactTotal: false, library: library
                ).songIDs
            }

        case .folderSlice(let encodedID, let folderTitle, let sort, let granularity):
            initialGranularity = granularity
            if let nodeID = HomeFolderPinStorage.decode(encodedID).first {
                var rules = [SmartPlaylistRule(field: .sourceID, op: .equals, value: nodeID.sourceID)]
                if !nodeID.normalizedRelativePath.isEmpty {
                    rules.append(SmartPlaylistRule(field: .directory, op: .contains, value: nodeID.normalizedRelativePath))
                }
                let group = SmartPlaylistRuleGroup(rules: rules, combinator: .and)
                ids = await HomeFreeformDataResolver.evaluateRuleMatch(
                    id: "slice.folder.\(encodedID)", title: folderTitle, group: group, sortOrder: sort,
                    limit: Self.maxDetailQueueIDs, includeExactTotal: false, library: library
                ).songIDs
            }

        case .artistSlice(let artistID, _, _, let granularity):
            initialGranularity = granularity
            if let reader = PlaybackCatalogAccess.reader(for: library),
               let fetched = try? await reader.read({ catalog -> [String] in
                   let rows = try catalog.artistSongRowList(artistID: artistID).rowids
                   return try catalog.songs(rowids: Array(rows.prefix(Self.maxDetailQueueIDs))).map(\.id)
               }) {
                ids = fetched
            }

        case .blockAll(let block):
            switch block.source {
            case .curatedGroup(let entries) where block.showsPlaylistSongs && HomeFreeformPlaylistGroupPolicy.isPlaylistGroup(entries):
                ids = await HomeFreeformDataResolver.playlistMix(entries, limit: Self.maxDetailQueueIDs, library: library)
            case .curatedGroup(let entries):
                // 重算期间原来那几张照旧摆着,不闪成「没有内容」。
                guard let loaded = await Self.curatedItems(entries, sortOrder: block.sortOrder, library: library) else { return }
                curatedItems = loaded
                isPrepared = true
                return
            case .playlist(let playlistID, _):
                let removed = library.locallyRemovedMirrorSongs(in: playlistID)
                ids = library.songIDs(forPlaylist: playlistID).filter { !removed.contains($0) }
            case .smartPlaylist(let smartID, _, let granularity):
                initialGranularity = granularity
                if let smart = library.smartPlaylists.first(where: { $0.id == smartID }) {
                    ids = await SmartPlaylistEngine.matchedSongIDs(smart, in: library, history: PlayHistoryStore.shared)
                }
            default:
                let resolved = await HomeFreeformDataResolver.resolve(
                    block: block, library: library, snapshot: HomeFreeformSnapshotContext(),
                    books: nil, radioStore: radioStore
                )
                ids = resolved.playableSongIDs
            }
        }

        guard !Task.isCancelled else { return }
        let queueIDs = Array(ids.prefix(Self.maxDetailQueueIDs))

        let boundedSongIDs = Array(queueIDs.prefix(Self.maxDetailSongs))
        var materialized: [Song] = []
        if let reader = PlaybackCatalogAccess.reader(for: library),
           let fetched = try? await reader.songs(ids: boundedSongIDs, visibility: .visible) {
            let byID: [String: Song] = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            materialized = boundedSongIDs.compactMap { byID[$0] }
        } else {
            materialized = boundedSongIDs.compactMap { library.visibleSong(id: $0) }
        }

        var seenAlbumIDs = Set<String>()
        var orderedAlbumIDs: [String] = []
        for song in materialized {
            if let aid = song.albumID, !aid.isEmpty, seenAlbumIDs.insert(aid).inserted {
                orderedAlbumIDs.append(aid)
            }
        }
        var loadedAlbums: [Album] = []
        if !orderedAlbumIDs.isEmpty {
            let cappedAlbumIDs = Array(orderedAlbumIDs.prefix(120))
            if let reader = PlaybackCatalogAccess.reader(for: library),
               let fetched = try? await reader.read({ try $0.albums(visibleIDs: cappedAlbumIDs) }) {
                let byID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                loadedAlbums = cappedAlbumIDs.compactMap { byID[$0] }
            }
        }

        guard !Task.isCancelled else { return }
        curatedItems = []
        matchedSongIDs = queueIDs
        #if os(iOS)
        hasWallCovers = destination.isLikedSongs && CollectionCoverWall.isAvailable(for: materialized)
        #endif
        songs = materialized
        albums = loadedAlbums
        // 只在第一次按这一块的设置选;回来时留在用户选的那一栏。
        if !isPrepared { mode = initialGranularity == .albums && !loadedAlbums.isEmpty ? .albums : .songs }
        isPrepared = true
    }
}
#endif
