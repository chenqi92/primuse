import Foundation
import PrimuseKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// 艺人页两排专辑(他发行的、他参与的)在歌曲模型不在内存里时从曲库目录取(6c 单元 4 详情页):候选
/// (`artistAlbumShelfCandidates`:署名有他的、专辑艺人是他的、他唱的歌所在的)交给同一个
/// `ArtistAlbumShelfPolicy.partition`,发行的那几张的专辑分类一并算好(`ReleaseCategoryCatalog`),
/// 两排的成员、先后、分到哪一排与模型在内存里时相同。
struct ArtistCatalogShelves: Equatable {
    struct Key: Hashable {
        let artistID: String
        let displayName: String
        let catalog: [UInt64]
    }

    let key: Key
    let release: [Album]
    let appearsOn: [Album]

    /// 模型不在内存里、曲库可用、目录读得了时这一刻的键(读的视图跟着目录变);否则 nil(读内存模型)。
    @MainActor
    static func key(artistID: String, displayName: String, library: MusicLibrary) -> Key? {
        guard library.isUsable, let revisions = library.catalogHost?.revisions,
              revisions.isReadable else { return nil }
        return Key(
            artistID: artistID, displayName: displayName,
            catalog: [revisions.albums, revisions.artists, revisions.membership, revisions.everything]
        )
    }

    /// 货架那一轮任务的键:目录的键,加上艺人的歌读到时的键 —— 歌读到了(换成这一刻的键)要再算一次。
    struct Request: Equatable {
        let key: Key?
        let songs: CatalogSongGroup.ReadKey?

        @MainActor
        init(artistID: String, displayName: String, library: MusicLibrary, songs: CatalogGroupSongs) {
            key = ArtistCatalogShelves.key(artistID: artistID, displayName: displayName, library: library)
            self.songs = songs.loadedKey
        }
    }

    /// 读不出来时 nil(页面先空着这两排,下一次目录变了再读)。
    @MainActor
    static func load(_ key: Key, songs: [Song], library: MusicLibrary) async -> ArtistCatalogShelves? {
        guard let reader = library.readableCatalogReader else { return nil }
        let songAlbumIDs = Set(songs.compactMap(\.albumID))
        do {
            let candidates = try await reader.read {
                try $0.artistAlbumShelfCandidates(
                    artistID: key.artistID, displayName: key.displayName, songAlbumIDs: songAlbumIDs
                )
            }
            let partition = ArtistAlbumShelfPolicy.partition(
                albums: candidates.albums, artistID: key.artistID, displayName: key.displayName,
                songAlbumIDs: songAlbumIDs, isCredited: { candidates.creditedAlbumIDs.contains($0.id) }
            )
            // 发行的按分类分排:分类先算好再交出去,货架不先全摆在「专辑」里再挪。
            await ReleaseCategoryCatalog.shared.prefetch(partition.releases, library: library)
            return ArtistCatalogShelves(key: key, release: partition.releases, appearsOn: partition.appearsOn)
        } catch {
            plog("🎤 artist shelves from the catalog failed: \(error)")
            return nil
        }
    }
}

#if os(macOS)
struct MacArtistPopularSongRow: View {
    let song: Song
    let index: Int
    let playCount: Int
    let isCurrent: Bool
    let showsRowNumbers: Bool
    let onPlay: () -> Void

    var body: some View {
        PMScrollingButton(action: onPlay) {
            HStack(spacing: 12) {
                if showsRowNumbers {
                    Text("\(index + 1)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PMColor.textFaint)
                        .frame(width: 24)
                }

                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 32,
                    cornerRadius: 4,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )

                Text(verbatim: song.title)
                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? PMColor.brand : PMColor.text)
                    .lineLimit(1)

                Spacer(minLength: 12)
                PMFormatPill.forFormat(song.codecFormat.displayName)
                    .frame(width: 70, alignment: .leading)

                Text(verbatim: LibraryCountText.plays(playCount))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 72, alignment: .trailing)

                Text(verbatim: song.duration.formattedDuration)
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textMuted)
                    .frame(width: 58, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .macSongScrollingRowSurface(selected: isCurrent)
            // 行底色自带 0.12 的高亮动画, 序号与字色不跟上就会分两段到达。
            .pmAnimation(.hover, value: isCurrent)
        }
    }
}

enum ArtistAllSongsSorter {
    struct Request: Equatable {
        let songsKey: CatalogSongGroup.ReadKey
        let sortOrder: LibrarySongSortOrder
        let playCountsVersion: UInt64
        let downloadedRevision: UInt64
        let sourceSignature: [String]
    }

    static func sortOffMainActor(
        songs: [Song],
        order: LibrarySongSortOrder,
        sortValues: SongListSortValues,
        onWorkerStart: (@Sendable () -> Void)? = nil
    ) async -> [Song]? {
        await Task.detached(priority: .userInitiated) {
            onWorkerStart?()
            guard !Task.isCancelled else { return nil }
            guard let snapshot = try? SongListSnapshotBuilder.buildCancellable(
                songs: songs,
                order: order,
                sortValues: sortValues
            ) else { return nil }
            guard !Task.isCancelled else { return nil }
            let byID = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return snapshot.orderedSongIDs.compactMap { byID[$0] }
        }.value
    }
}
#endif

struct ArtistAllSongsView: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MetadataBackfillService.self) private var backfill
    #if os(iOS)
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    #endif
    #if os(macOS)
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    let artist: Artist
    var initialLocationID: String? = nil
    #if os(macOS)
    var onMacInlineBack: (() -> Void)? = nil
    #endif
    @State private var songLocation = SongListLocation()
    @State private var selection = SongSelectionModel()
    @State private var loadedSongs = CatalogGroupSongs()
    #if os(iOS)
    /// 进页面要定位的那一首已经要过了：之后歌又读了一遍、从下一层返回时不再跳回去。
    @State private var initialLocationHandled = false
    @State private var locateTask: Task<Void, Never>?
    #endif
    #if os(macOS)
    @State private var macScrollChrome = MacSongScrollChromeModel()
    @State private var showViewOptions = false
    @State private var sortOrder: LibrarySongSortOrder? = nil
    // crash-pattern: allow library-array-property bounded sorted songs of the single displayed artist
    @State private var sortedSongs: [Song] = []
    @State private var sortedSongsKey: ArtistAllSongsSorter.Request?
    @State private var sortedSongsRevision: UInt64 = 0
    // crash-pattern: allow song-id-collection-property bounded downloaded song IDs of the single displayed artist
    @State private var downloadedSongIDs: Set<String> = []
    @State private var downloadedRevision: UInt64 = 0
    @State private var songPlays = SongPlayCountPage()
    @State private var macSongAction: SongRowActionRequest?
    @State private var playbackRangeRequest: SongPlaybackRangeEditor.Request?
    @State private var tableLayout: MacSongTableLayout

    init(
        artist: Artist,
        initialLocationID: String? = nil,
        onMacInlineBack: (() -> Void)? = nil,
        tableLayout: MacSongTableLayout? = nil
    ) {
        self.artist = artist
        self.initialLocationID = initialLocationID
        self.onMacInlineBack = onMacInlineBack
        _tableLayout = State(initialValue: tableLayout ?? MacSongTableLayout(scope: .artist))
    }
    #else
    init(artist: Artist, initialLocationID: String? = nil) {
        self.artist = artist
        self.initialLocationID = initialLocationID
    }
    #endif

    private var loadedSongsKey: CatalogSongGroup.ReadKey? {
        loadedSongs.isLoaded(.artist(artist.id)) ? loadedSongs.loadedKey : nil
    }

    /// 主线程外读好的那份(`CatalogGroupSongs`),body 里不读目录。
    private var songs: [Song] { loadedSongs.songs(for: .artist(artist.id)) }

    #if os(macOS)
    private var macSortRequest: ArtistAllSongsSorter.Request? {
        guard let sortOrder, let songsKey = loadedSongsKey else { return nil }
        let usesPlayCounts = sortOrder.criterion == .playCount
        let usesDownloaded = sortOrder.criterion == .downloaded
        let usesSources = sortOrder.criterion == .source
        return ArtistAllSongsSorter.Request(
            songsKey: songsKey,
            sortOrder: sortOrder,
            playCountsVersion: usesPlayCounts ? songPlays.revision : 0,
            downloadedRevision: usesDownloaded ? downloadedRevision : 0,
            sourceSignature: usesSources ? sourcesStore.sources.map { "\($0.id)=\($0.name)" } : []
        )
    }

    private var displayedSongs: [Song] {
        guard sortOrder != nil, let songsKey = loadedSongsKey else { return songs }
        if sortedSongsKey?.songsKey == songsKey {
            return sortedSongs
        }
        return songs
    }
    #endif

    var body: some View {
        Group {
            #if os(macOS)
            macBody
            #else
            iosBody
            #endif
        }
        .task(id: CatalogSongGroup.artist(artist.id).readKey(library: library)) {
            await loadedSongs.load(.artist(artist.id), library: library)
        }
        .onDisappear {
            #if os(iOS)
            locateTask?.cancel()
            #endif
            songLocation.cancel()
        }
        .songBatchActions(
            selection: selection,
            orderedIDs: { batchOrderedSongIDs },
            resolve: { library.song(id: $0) }
        )
    }

    private var batchOrderedSongIDs: [String] {
        #if os(macOS)
        displayedSongs.map(\.id)
        #else
        songs.map(\.id)
        #endif
    }

    #if os(iOS)
    private var iosBody: some View {
        Group {
            if songs.isEmpty, loadedSongs.isLoaded(.artist(artist.id)) {
                EmptyStateView(
                    titleKey: "no_songs",
                    descriptionKey: "no_songs_desc",
                    systemImage: "music.note"
                )
            } else if songs.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(EnumeratedRows(songs), id: \.element.id) { index, song in
                            SongRowView(
                                song: song,
                                isPlaying: player.currentSong?.id == song.id,
                                trackNumber: index + 1,
                                largestTrackNumber: songs.count,
                                selection: selection,
                                context: SongRowView.context(
                                    for: song,
                                    sourcesStore: sourcesStore,
                                    backfill: backfill
                                )
                            )
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .onTapGesture { playSong(song, in: songs) }
                            .accessibilityElement(children: .combine)
                            .songSelectableLocationRow(
                                song.id,
                                selection: selection,
                                identifier: "artistSong.\(song.id)",
                                orderedIDs: { songs.map(\.id) }
                            )

                            if index != songs.count - 1 {
                                Divider()
                                    .padding(.leading, 66)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
            }
        }
        .songLocationReader(songLocation, revision: songs.map(\.id))
        // 进页面时歌还在读：读到了、列表换上来之后再定位，不对着转圈的占位滚。
        .task(id: loadedSongs.isLoaded(.artist(artist.id))) {
            guard let initialLocationID, !initialLocationHandled,
                  songs.contains(where: { $0.id == initialLocationID }) else { return }
            initialLocationHandled = true
            locate(initialLocationID)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                LocateCurrentSongButton(
                    player: player, library: library,
                    isEditing: selection.isActive,
                    contains: { id in songs.contains { $0.id == id } }
                ) { songID, _ in locate(songID) }
            }
        }
        .navigationTitle("all_songs_section")
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            SongSelectionToolbarItems(
                selection: selection,
                orderedIDs: { songs.map(\.id) },
                titled: verticalBarEdge != nil
            )
        }
        .minimalNavigationDetail()
        .librarySearchContext {
            let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return LibrarySearchScope(
                title: name.isEmpty ? String(localized: "unknown_artist") : name,
                songIDs: Set(songs.map(\.id)),
                kind: .artist
            )
        }
    }

    private func locate(_ songID: String) {
        locateTask?.cancel()
        let location = songLocation
        locateTask = Task { _ = await location.locateUntilRevealed(songID) }
    }
    #endif

    #if os(macOS)
    private struct MacDownloadedProbe: Equatable {
        let needed: Bool
        let songsKey: CatalogSongGroup.ReadKey?
        let offlineRevision: Int
    }

    private var macDownloadedProbe: MacDownloadedProbe {
        let needed = (tableLayout.visibleColumns.contains(.downloaded) || sortOrder?.criterion == .downloaded)
            && loadedSongsKey != nil
        return MacDownloadedProbe(
            needed: needed,
            songsKey: loadedSongsKey,
            offlineRevision: needed ? sourceManager.offlineAudioSnapshotRevision : 0
        )
    }

    private var macBody: some View {
        let rows = displayedSongs
        return VStack(spacing: 0) {
            macHeader
            if rows.isEmpty, loadedSongs.isLoaded(.artist(artist.id)) {
                EmptyStateView(
                    titleKey: "no_songs",
                    descriptionKey: "no_songs_desc",
                    systemImage: "music.note"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                MascotLoadingView(.page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MacSongNativeTableView(
                    config: macTableConfig(for: rows),
                    reduceMotion: reduceMotion
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(PMColor.bg.ignoresSafeArea())
        .navigationBarBackButtonHidden(true)
        .macSongActionHost(macSongAction)
        .sheet(item: $playbackRangeRequest) { request in
            SongPlaybackRangeEditor(
                song: library.song(id: request.song.id) ?? request.song,
                purpose: request.purpose
            )
        }
        .task(id: macDownloadedProbe) {
            await refreshMacDownloadedSongIDs()
        }
        .songPlayCounts($songPlays, for: loadedSongsKey,
                        when: tableLayout.activeColumns.contains(.plays) || sortOrder?.criterion == .playCount) { songs }
        .task(id: macSortRequest) {
            await refreshMacSortedSongs(for: macSortRequest)
        }
        .task(id: initialLocationID) {
            guard let initialLocationID else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            locateMacSong(initialLocationID)
        }
    }

    /// Mac 的窗口工具栏不放页面内容: 页名、「定位当前歌曲」、视图选项和返回都摆在页内, 和搜索结果页一样。
    private var macHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("all_songs_section")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(PMColor.text)
                .lineLimit(1)
            Spacer(minLength: 16)
            LocateCurrentSongButton(
                player: player, library: library,
                isEditing: selection.isActive,
                contains: { id in songs.contains { $0.id == id } }
            ) { songID, _ in locateMacSong(songID) }
            MacControlIconButton(systemImage: "slider.horizontal.3", help: "songs_view_options") {
                showViewOptions.toggle()
            }
            .accessibilityIdentifier("artistAllSongs.viewOptions")
            .popover(isPresented: $showViewOptions, arrowEdge: .bottom) {
                MacSongTableViewOptionsPopover(layout: tableLayout)
            }
            MacNavigationBackButton(accessibilityIdentifier: "artistAllSongsInlineBack") {
                selection.deactivate()
                if let onMacInlineBack { onMacInlineBack() } else { dismiss() }
            }
        }
        .padding(.horizontal, PMSpace.xxxl)
        .padding(.top, 20)
        .padding(.bottom, 10)
    }

    private func locateMacSong(_ songID: String) {
        songLocation.visibilityProvider = { id in
            macScrollChrome.nativeRowVisibilityProvider?(id) ?? false
        }
        songLocation.locate(songID)
    }

    private func refreshMacDownloadedSongIDs() async {
        guard macDownloadedProbe.needed else { return }
        let ids = await sourceManager.downloadedSongIDs(in: songs)
        guard !Task.isCancelled, ids != downloadedSongIDs else { return }
        downloadedSongIDs = ids
        downloadedRevision &+= 1
    }

    private func refreshMacSortedSongs(for request: ArtistAllSongsSorter.Request?) async {
        guard let request else {
            if sortedSongsKey != nil {
                sortedSongs = []
                sortedSongsKey = nil
                sortedSongsRevision &+= 1
            }
            return
        }
        guard sortedSongsKey != request else { return }
        let base = songs
        let usesPlayCounts = request.sortOrder.criterion == .playCount
        let usesDownloaded = request.sortOrder.criterion == .downloaded
        let usesSources = request.sortOrder.criterion == .source
        let values = SongListSortValues(
            playCountsBySongID: usesPlayCounts ? songPlays.counts : [:],
            downloadedSongIDs: usesDownloaded ? downloadedSongIDs : [],
            sourceNamesByID: usesSources
                ? Dictionary(sourcesStore.sources.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                : [:]
        )
        guard let sorted = await ArtistAllSongsSorter.sortOffMainActor(
            songs: base,
            order: request.sortOrder,
            sortValues: values
        ) else { return }
        guard !Task.isCancelled, macSortRequest == request else { return }
        sortedSongs = sorted
        sortedSongsKey = request
        sortedSongsRevision &+= 1
    }

    private func macTableConfig(for rows: [Song]) -> MacSongNativeTableConfig {
        let ordinalWidth = MacOrdinalColumn.width(
            for: max(1, rows.count), minimum: 32, fontSize: 11, locale: locale, showsNumbers: showsRowNumbers
        )
        let columns = tableLayout.activeColumns
        let columnWidths = Dictionary(uniqueKeysWithValues: columns.map { ($0, tableLayout.width($0)) })
        let sourceLookup = columns.contains(.source)
            ? MacSongTableLayout.sourceDisplayLookup(for: sourcesStore.sources)
            : [:]
        let playCounts = columns.contains(.plays) ? songPlays.counts : [:]
        let locateRequest: MacSongNativeLocateRequest? = {
            guard songLocation.needsScroll,
                  let request = songLocation.request,
                  let rowIndex = rows.firstIndex(where: { $0.id == request.songID }) else { return nil }
            return MacSongNativeLocateRequest(requestID: request.id, songID: request.songID, rowIndex: rowIndex)
        }()

        var rowHasher = Hasher()
        rowHasher.combine(artist.id)
        rowHasher.combine(library.visibleSongCollectionRevision)
        rowHasher.combine(loadedSongsKey?.catalog)
        rowHasher.combine(sortOrder)
        rowHasher.combine(sortedSongsRevision)
        rowHasher.combine(rows.count)
        if sortOrder?.criterion == .playCount {
            rowHasher.combine(songPlays.revision)
        }
        if sortOrder?.criterion == .downloaded {
            rowHasher.combine(downloadedRevision)
        }

        var visualHasher = Hasher()
        visualHasher.combine(library.playlistMembershipRevision)
        visualHasher.combine(LikeSymbolStyle.current)
        visualHasher.combine(PMColor.brand)
        visualHasher.combine(library.songReplacementToken)
        visualHasher.combine(library.visibleSongCollectionRevision)
        visualHasher.combine(loadedSongsKey?.catalog)
        visualHasher.combine(PlayHistoryStore.shared.revision)
        visualHasher.combine(songPlays.revision)
        visualHasher.combine(sourceManager.offlineAudioSnapshotRevision)
        visualHasher.combine(downloadedRevision)

        return MacSongNativeTableConfig(
            rowCount: rows.count,
            rowRevision: rowHasher.finalize(),
            loadedGeneration: 0,
            visualRevision: visualHasher.finalize(),
            isCompact: false,
            rowHeight: tableLayout.rowDensity.rowHeight,
            showsRowNumbers: showsRowNumbers,
            ordinalWidth: ordinalWidth,
            showsHeader: tableLayout.showsHeader,
            columns: columns,
            columnWidths: columnWidths,
            sortOrder: sortOrder,
            currentSongID: player.currentSong?.id,
            locatedSongID: songLocation.highlightedSongID,
            selectionIsActive: selection.isActive,
            selectionRevision: selection.selectionRevision,
            locale: locale,
            playCountsBySongID: playCounts,
            isSongDownloaded: { downloadedSongIDs.contains($0) },
            sourceLookup: sourceLookup,
            resetKey: "\(artist.id)\u{1F}\(tableLayout.rowDensity.rawValue)",
            locateRequest: locateRequest,
            chromeModel: macScrollChrome,
            tableLayout: tableLayout,
            library: library,
            sourceManager: sourceManager,
            selection: selection,
            songAt: { rows.indices.contains($0) ? rows[$0] : nil },
            cachedSongAt: { rows.indices.contains($0) ? rows[$0] : nil },
            orderedSongIDs: { rows.map(\.id) },
            resolveAllSongIDs: { $0(rows.map(\.id)) },
            resolveRangeSongIDs: { range, done in
                guard !rows.isEmpty else { return }
                let lo = max(0, min(range.lowerBound, rows.count - 1))
                let hi = max(lo, min(range.upperBound, rows.count - 1))
                done(rows[lo...hi].map(\.id))
            },
            onPrefetchRange: { _ in },
            onPlay: { playSong($0, in: rows) },
            onSort: { criterion in
                sortOrder = sortOrder?.selecting(criterion) ?? LibrarySongSortOrder.defaultOrder(for: criterion)
            },
            enablesMetadataLinks: tableLayout.enablesMetadataLinks,
            onOpenArtist: { song in
                guard let target = MacSongTableNavigation.targetArtist(for: song, in: library) else { return }
                if target.id == artist.id {
                    selection.deactivate()
                    if let onMacInlineBack { onMacInlineBack() } else { dismiss() }
                } else {
                    MacSongTableNavigation.openArtist(target)
                }
            },
            onOpenNamedArtist: { song, name, index in
                guard let target = MacSongTableNavigation.targetArtist(named: name, index: index, for: song, in: library) else { return }
                if target.id == artist.id {
                    selection.deactivate()
                    if let onMacInlineBack { onMacInlineBack() } else { dismiss() }
                } else {
                    MacSongTableNavigation.openArtist(target)
                }
            },
            onOpenAlbum: { song in
                MacSongTableNavigation.openAlbum(for: song, in: library)
            },
            buildContextMenu: { buildMacContextMenu(for: $0, in: rows) },
            onScrollInteractionChanged: { _ in },
            onLocateRevealed: { songLocation.reveal($0, requestID: $1) }
        )
    }

    private func buildMacContextMenu(for song: Song, in rows: [Song]) -> NSMenu {
        MacUnifiedSongNSMenu.build(
            for: song,
            library: library,
            player: player,
            sourceManager: sourceManager,
            sourcesStore: sourcesStore,
            backfill: backfill,
            selection: selection,
            actions: MacSongContextMenuActions(
                play: { playSong($0, in: rows) },
                showInfo: { macSongAction = SongRowActionRequest(song: $0, action: .info) },
                scrape: { macSongAction = SongRowActionRequest(song: $0, action: .scrape) },
                editTags: { macSongAction = SongRowActionRequest(song: $0, action: .editTags) },
                editLyrics: { macSongAction = SongRowActionRequest(song: $0, action: .editLyrics) },
                addToPlaylist: { macSongAction = SongRowActionRequest(song: $0, action: .addToPlaylist) },
                rereadTags: { macSongAction = SongRowActionRequest(song: $0, action: .rereadTags) },
                openPlaybackRange: { playbackRangeRequest = .init(song: $0, purpose: $1) },
                share: { macSongAction = SongRowActionRequest(song: $0, action: .share) }
            ),
            onSimilar: { macSongAction = SongRowActionRequest(song: $0, action: .similar) }
        )
    }
    #endif

    /// 点一首:按列表先后排队,跳过别的「不喜欢」的歌,点的这一首照放(`ArtistPlaybackQueue`)。
    private func playSong(_ song: Song, in orderedSongs: [Song]) {
        guard let start = ArtistPlaybackQueue.songs(
            orderedSongs, disliked: library.dislikedSongIDs, startingAt: song.id
        ) else { return }
        SiriMediaInteractionDonor.donate(song: song)
        Task { await player.play(queue: start.queue, startingAt: start.index, startsAtChosenSong: true) }
    }
}

extension ArtistAlbumsGrid {
    static func subtitle(for album: Album) -> String {
        if let year = album.year, year > 0 {
            return String(year)
        }
        return LibraryCountText.songs(album.songCount)
    }
}

extension ArtistDetailView {
    @MainActor
    static func makeFavoriteToggle(
        artistName: String,
        favorites: LibraryFavoritesStore = .shared
    ) -> LibraryDetailFavoriteToggle {
        let isLiked = favorites.isLiked(artistNamed: artistName)
        return LibraryDetailFavoriteToggle(isLiked: isLiked) {
            PMHaptics.likeToggled(isLiked: !isLiked)
            favorites.toggle(artistNamed: artistName)
        }
    }
}

extension View {
    /// 能多选又能定位的歌曲行：先套多选，界面测试的标识和定位的滚动身份挂在最外层。多选在 iOS 上把行包进 `HStack`，
    /// 滚动身份留在里面时懒加载列表找不到还没建出来的那一行，「定位」就停在原处（艺人「全部歌曲」4,000 首时停在第一首）。
    func songSelectableLocationRow(
        _ songID: String,
        selection: SongSelectionModel,
        identifier: String,
        orderedIDs: @escaping () -> [String]
    ) -> some View {
        songSelectable(songID: songID, selection: selection, orderedIDs: orderedIDs)
            .accessibilityIdentifier(identifier)
            .songLocationRow(songID)
    }
}

extension SongListLocation {
    static let locateRetryPauses: [Duration] = [.milliseconds(150), .milliseconds(300), .milliseconds(500)]

    /// 定位一首，那一行没露出来就隔一会儿再要一次：列表刚换上来（进页面时歌还在读）头一回滚的时候可能还没排版，
    /// 懒加载列表远处的行高也还是估的。露出来（`reveal` 落下 `needsScroll`）、手指一拖（`cancel`）、换了目标或任务取消就停，
    /// 至多 `retryPauses.count + 1` 次、一秒以内，没有待滚的定位时不空转。返回要了几次。
    @discardableResult
    func locateUntilRevealed(
        _ songID: String,
        retryPauses: [Duration] = SongListLocation.locateRetryPauses
    ) async -> Int {
        guard !Task.isCancelled else { return 0 }
        locate(songID)
        var attempts = 1
        for pause in retryPauses where needsScroll {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled, needsScroll, request?.songID == songID else { break }
            locate(songID)
            attempts += 1
        }
        return attempts
    }
}
