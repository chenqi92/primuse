import SwiftUI
import PrimuseKit

struct AlbumDetailView: View {
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @Environment(AudioPlayerService.self) private var player
    @Environment(MusicLibrary.self) private var library
    @Environment(SourceManager.self) private var sourceManager
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MetadataBackfillService.self) private var backfill
    @Environment(MusicScraperService.self) private var scraperService
    @Environment(ScraperSettingsStore.self) private var scraperSettings
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.pmHeightClass) private var heightClass
    /// 系统工具栏竖排到侧边时(iPhone Duo)非 nil:工具栏按钮带上标题,收进系统溢出菜单时看得懂。
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @Environment(CoverTintProvider.self) private var coverTints
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.songRowStyle) private var songRowStyle
    /// 模型不在内存里时封面借的那首(`ArtworkSongCatalogMemo`),整页底色跟着它。
    @State private var catalogArtworkSong: Song?
    #elseif os(macOS)
    @Environment(\.locale) private var locale
    #endif
    let album: Album
    private let onMacInlineBack: (() -> Void)?
    private var introAddition = LibraryInsightAddition()

    @AppStorage("album.showsTrackArtwork") private var showsTrackArtwork = true

    @State private var showNoScraperSourceAlert = false
    @State private var showArtworkEditor = false
    @State private var coverReadAlbumID: String?
    @State private var coverReadToast = PMToastPresenter()
    /// 「批量编辑标签」:整张专辑的歌一起改同一项(流派、年份、专辑名…),不用先进多选。
    @State private var showsBatchTagEditor = false
    @State private var showsRestoreFileTagsConfirmation = false
    @State private var serverMediaShareTarget: ServerMediaShareTarget?
    @State private var selection = SongSelectionModel()
    @State private var songLocation = SongListLocation()
    /// 资料库里只收了几首的 Apple Music 专辑,按目录补全后的整张(见 `completeAlbum`)。
    @State private var appleMusicCompletion: AppleMusicAlbumCompletion?
    @State private var loadedSongs = CatalogGroupSongs()
    /// 目录现拼的专辑取曲目这一趟走完了(没取到时显示说明,而不是一直转圈)。
    @State private var catalogAlbumLoadFinished = false
    #if os(macOS)
    /// 曲目右键菜单里的刮削数据、编辑标签、编辑歌词、重新读取文件标签，交给 `macSongActionHost`。
    @State private var macSongAction: SongRowActionRequest?
    #endif

    init(album: Album, onMacInlineBack: (() -> Void)? = nil) {
        self.album = album
        self.onMacInlineBack = onMacInlineBack
    }

    private var locateCurrentButton: some View {
        LocateCurrentSongButton(
            player: player, library: library, isEditing: selection.isActive,
            contains: { id in albumSongs.contains { $0.id == id } }
        ) { songID, _ in songLocation.locate(songID) }
    }

    private var copyrightFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SongContentMetadata.copyrightNotices(for: albumSongs), id: \.self) { notice in
                Text(verbatim: notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 12)
    }

    private var songs: [Song] { loadedSongs.songs(for: .album(album.id)) } // 主线程外读好的那份,body 里不读目录

    private var albumArtists: [Artist] { library.linkedArtists(for: album) }

    private var albumArtist: Artist? { albumArtists.first }

    private var multiArtistSeparator: String {
        if let raw = album.artistName {
            if raw.contains(" • ") { return "•" }
            if raw.contains(" & ") { return "&" }
        }
        return "·"
    }

    @ViewBuilder
    private func albumArtistLink(centered: Bool) -> some View {
        let artists = albumArtists
        if artists.count == 1, let artist = artists.first {
            NavigationLink(value: artist) {
                HStack(spacing: 4) {
                    Text(verbatim: album.artistName ?? artist.name)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("go_to_artist"))
            .accessibilityIdentifier("albumArtistLink")
        } else if artists.count > 1 {
            AlbumArtistLinkFlow(spacing: 6, rowSpacing: 4, centered: centered) {
                ForEach(Array(artists.enumerated()), id: \.element.id) { index, artist in
                    HStack(spacing: 6) {
                        if index > 0 {
                            Text(verbatim: multiArtistSeparator)
                                .opacity(0.65)
                                .accessibilityHidden(true)
                        }
                        NavigationLink(value: artist) {
                            HStack(spacing: 3) {
                                Text(verbatim: artist.name)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint(Text("go_to_artist"))
                        .accessibilityIdentifier(index == 0 ? "albumArtistLink" : "albumArtistLink.\(index)")
                    }
                }
            }
        } else {
            Text(verbatim: album.artistName ?? String(localized: "unknown_artist"))
        }
    }

    /// 列表里显示、播放用的整张专辑:Apple Music 专辑补上资料库里没有的曲目,其余专辑就是 `songs`。
    /// 资料库那几首每次按 ID 重新取,改过的标签、删掉的歌马上反映出来。
    private var albumSongs: [Song] {
        guard let completion = appleMusicCompletion else { return songs }
        return completion.songs.compactMap { song in
            completion.catalogOnlySongIDs.contains(song.id) ? song : library.song(id: song.id)
        }
    }

    /// 资料库里没有、按 Apple Music 目录补上的那几首。只能播,不参与选择和整理。
    private func isCatalogOnly(_ song: Song) -> Bool {
        appleMusicCompletion?.catalogOnlySongIDs.contains(song.id) == true
    }

    /// 曲库里一首都没有、按 Apple Music 目录现拼的专辑(见 `AppleMusicCatalogAlbumIdentity`)。
    /// 收藏、评价、简介、改封面、刮削这些按曲库专辑记账的入口都不出现。
    private var isCatalogAlbum: Bool {
        AppleMusicCatalogAlbumIdentity.isCatalogAlbum(album.id)
    }

    private var albumDuration: TimeInterval {
        albumSongs.reduce(0) { $0 + $1.duration.sanitizedDuration }
    }

    private func loadAppleMusicCompletion() async {
        if isCatalogAlbum {
            let completion = await AppServices.shared.appleMusicLibrary.catalogAlbumSongs(for: album)
            guard !Task.isCancelled else { return }
            withAnimation(PMMotion.list.resolved(reduceMotion: reduceMotion)) {
                appleMusicCompletion = completion
                catalogAlbumLoadFinished = true
            }
            return
        }
        let librarySongs = songs
        guard !librarySongs.isEmpty,
              librarySongs.allSatisfy({ $0.sourceID == AppleMusicLibraryService.systemSourceID }) else {
            appleMusicCompletion = nil
            return
        }
        let completion = await AppServices.shared.appleMusicLibrary.completeAlbum(
            librarySongs,
            title: album.title,
            artist: album.artistName
        )
        guard !Task.isCancelled, completion != appleMusicCompletion else { return }
        withAnimation(PMMotion.list.resolved(reduceMotion: reduceMotion)) {
            appleMusicCompletion = completion
        }
    }

    private var downloadableSongs: [Song] {
        sourcesStore.downloadableSongs(in: songs)
    }

    /// 这张专辑发起的批量离线下载在 `SourceManager` 里的登记键。下着的时候下载键停下这一轮(#336)。
    private var offlineBatchOwnerID: String { "album:" + album.id }

    private var isOfflineBatchRunning: Bool {
        sourceManager.activeOfflineBatchOwnerIDs.contains(offlineBatchOwnerID)
    }

    private func toggleOfflineBatch() {
        if isOfflineBatchRunning {
            sourceManager.cancelOfflineBatch(ownerID: offlineBatchOwnerID)
        } else {
            sourceManager.downloadForOffline(songs: downloadableSongs, ownerID: offlineBatchOwnerID)
        }
    }

    /// 这张专辑里有手动编辑或刮削改过、不再跟随文件标签的歌。
    private var hasUserEditedSongs: Bool {
        songs.contains { $0.userMetadataEditedAt != nil }
    }

    private func restoreFileTags() {
        let songIDs = songs.map(\.id)
        plog("🔁 restore file tags album=\(album.id.prefix(12)) songs=\(songIDs.count)")
        Task { await backfill.restoreFileTags(songIDs: songIDs) }
    }

    #if os(iOS)
    /// 整页底色取自这张专辑的封面 —— 跟封面视图挑的是同一首歌(优先用曲库目录记忆的首选封面歌)。
    private var artworkTintSong: Song? {
        catalogArtworkSong ?? MusicLibrary.preferredArtworkSong(among: songs) ?? albumSongs.first
    }

    private var tint: LibraryDetailTintStyle {
        .artwork(
            artworkTintSong.flatMap { coverTints.tint(forSongID: $0.id) },
            colorScheme: colorScheme
        )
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
        #if os(iOS)
        .task(id: "\(album.id)#\(library.songModelGenerationForArtworkMemo)") {
            catalogArtworkSong = await ArtworkSongCatalogMemo.shared.preferredSong(for: .album(album.id), library: library)
        }
        .libraryDetailTint(from: artworkTintSong)
        .minimalNavigationDetail()
        .modifier(AlbumScrollEdgeEffectModifier())
        .librarySearchContext {
            LibrarySearchScope(
                title: album.displayTitle,
                songIDs: Set(songs.map(\.id)),
                kind: .album,
                detail: album.artistName
            )
        }
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let paused = scraperService.pausedSourceSummary(for: songs) {
                HStack {
                    Text(verbatim: paused)
                    Spacer()
                    Button("retry") { scraperService.resumePendingScrape(in: library) }
                    Button("cancel", role: .cancel) { scraperService.cancel() }
                }
                .font(.callout)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(.regularMaterial)
            }
        }
        .songLocationReader(songLocation, revision: albumSongs.map(\.id))
        .onDisappear { songLocation.cancel() }
        .songBatchActions(
            selection: selection,
            orderedIDs: { orderedSongIDs },
            resolve: { library.song(id: $0) }
        )
        .scraperSourceRequiredAlert(isPresented: $showNoScraperSourceAlert)
        // 平时挂在工具栏的「⋯」上（见 iosBody）；系统竖栏的溢出菜单和 Mac 头部菜单
        // 没有本页的视图可挂，才由整页弹。
        .confirmationDialog(
            Text("restore_file_tags"),
            isPresented: Binding(
                get: { !moreMenuHostsDialogs && showsRestoreFileTagsConfirmation },
                set: { showsRestoreFileTagsConfirmation = $0 }
            ),
            titleVisibility: .visible
        ) {
            restoreFileTagsActions
        } message: {
            Text("restore_file_tags_message")
        }
        .background {
            if !isCatalogAlbum {
                introAddition.presentation(for: insightIdentity, details: insightDetails, songs: { songs })
            }
        }
        .sheet(isPresented: $showsBatchTagEditor) {
            BatchTagEditorView(songs: songs)
        }
        .sheet(isPresented: $showArtworkEditor) {
            LibraryArtworkEditorSheet(
                owner: LibraryArtworkOwner(kind: .album, id: album.id),
                title: String(localized: "artwork_editor_title"),
                songs: songs
            )
        }
        .sheet(item: $serverMediaShareTarget) { target in
            ServerMediaShareSheet(target: target)
        }
        .task(id: CatalogSongGroup.album(album.id).readKey(library: library)) { await loadedSongs.load(.album(album.id), library: library) }
        .task(id: songs.map(\.id)) {
            await loadAppleMusicCompletion()
        }
        .pmToastHost(coverReadToast)
        .onChange(of: album.id) { _, _ in
            coverReadAlbumID = nil
            coverReadToast.dismissAll()
        }
        .task(id: coverReadAlbumID) {
            guard let id = coverReadAlbumID, id == album.id else { return }
            defer { if coverReadAlbumID == id { coverReadAlbumID = nil } }
            coverReadToast.show(.init(key: id, message: String(localized: "scraping_album_covers"),
                                      showsProgress: true, duration: nil))
            do {
                let found = try await sourceManager.rereadAlbumCover(albumID: id, in: library)
                try Task.checkCancellation()
                coverReadToast.show(.init(key: id, message: found
                    ? String(localized: "reread_album_cover_done") : String(localized: "reread_album_cover_not_found"),
                    systemImage: found ? "checkmark" : "photo"))
            } catch {
                if Task.isCancelled || error is CancellationError {
                    coverReadToast.dismiss(key: id)
                } else {
                    coverReadToast.show(.init(key: id, message: error.localizedDescription,
                                              systemImage: "exclamationmark.circle", tone: .error))
                }
            }
        }
    }

    private var canRereadAlbumCover: Bool {
        coverReadAlbumID == nil && !songs.isEmpty
    }

    /// 工具栏里有自己的「⋯」时(普通 iPhone/iPad)确认框挂在它上面;
    /// 系统竖栏(iPhone Duo)把菜单收进系统溢出菜单、Mac 用头部菜单，这两种退回整页。
    private var moreMenuHostsDialogs: Bool {
        #if os(iOS)
        verticalBarEdge == nil
        #else
        false
        #endif
    }

    @ViewBuilder
    private var restoreFileTagsActions: some View {
        Button("restore_file_tags_confirm", role: .destructive, action: restoreFileTags)
        Button("cancel", role: .cancel) {}
    }

    /// 「关于这张专辑」的身份:只看专辑名和专辑艺人。
    private var insightIdentity: LibraryInsightSubject {
        .album(title: album.title, artist: insightArtistName, year: album.year, genres: [], tracks: [])
    }

    private var addIntroMenu: LibraryInsightAddMenu {
        introAddition.menu(for: insightIdentity, details: insightDetails, songs: { songs })
    }

    private var insightArtistName: String {
        let name = album.artistName ?? ""
        return name == String(localized: "unknown_artist") ? "" : name
    }

    /// 点「生成」时才收集:按碟号与曲序排好的曲名和最常见的风格。
    private func insightDetails() -> LibraryInsightSubject {
        let ordered = discSections.flatMap(\.songs)
        return .album(
            title: album.title,
            artist: insightArtistName,
            year: album.year,
            genres: LibraryInsightSubject.topGenres(ordered.map(\.genre)),
            tracks: ordered.map(\.title)
        )
    }

    /// 专辑里曲库那几首共同的分类(音乐 / 有声书 / 播客 / 环境音),分属几类时为 nil。
    private var songsListeningKind: ListeningContentKind? {
        ListeningKindMoveButtons.sharedKind(of: songs.lazy.map(\.id), in: library)
    }

    /// 整张专辑搬到另一类:一本书被标成音乐后,在这里一次标回有声书,不必一首一首地改。
    /// 和单曲、批量菜单一样走 `move`,目录或文件本身已经是这一类的歌只清掉手动记录。
    private func moveSongs(to kind: ListeningContentKind) {
        selection.deactivate()
        SpokenWordStore.shared.move(songs, to: kind)
        library.refreshContentClassification()
    }

    /// 全选和"按看到的顺序入队"都要用列表实际渲染的顺序。
    private var orderedSongIDs: [String] {
        albumSongs.filter { !isCatalogOnly($0) }.map(\.id)
    }

    private struct DiscSection: Identifiable {
        let number: Int
        let songs: [Song] // crash-pattern: allow library-array-property bounded tracks of one disc in a single album
        var id: Int { number }
        var title: String { "\(String(localized: "disc_label")) \(number)" }
    }

    private var discSections: [DiscSection] {
        // Group the canonical library order without reordering tracks in the UI.
        let grouped = Dictionary(grouping: albumSongs, by: AlbumTrackOrder.discNumber(for:))
        return grouped.keys.sorted().map { DiscSection(number: $0, songs: grouped[$0] ?? []) }
    }

    private var albumServerMediaShareTarget: ServerMediaShareTarget? {
        guard let sourceID = songs.first?.sourceID,
              let source = sourcesStore.source(id: sourceID) else { return nil }
        return try? ServerMediaShareTargetPolicy.makeTarget(
            kind: .album,
            title: album.title,
            songs: songs,
            source: source
        )
    }

    private var albumFavorite: LibraryDetailFavoriteToggle {
        let favorites = LibraryFavoritesStore.shared
        let album = album
        return LibraryDetailFavoriteToggle(isLiked: favorites.isLiked(album)) {
            favorites.toggle(album)
        }
    }

    #if os(iOS)
    private var iosBody: some View {
        let discs = discSections
        let showsDiscHeaders = discs.contains { $0.number > 1 }
        return ImmersiveLibraryDetailScrollView { insets in
            iosHero(insets: insets)
        } content: {
            Group {
                if discs.isEmpty, isCatalogAlbum || !loadedSongs.isLoaded(.album(album.id)) {
                    catalogAlbumPlaceholder
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else {
                    trackList(discs: discs, showsDiscHeaders: showsDiscHeaders)
                    copyrightFooter
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 16)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { locateCurrentButton }
            if verticalBarEdge != nil {
                // 系统竖栏(iPhone Duo):「⋯」里的动作并进系统溢出菜单。
                if #available(iOS 27.0, *) {
                    ToolbarOverflowMenu {
                        HiddenWhileSelectingSongs(selection: selection) {
                            albumMoreMenuContent
                        }
                        SongSelectionOptionsToolbarItem(
                            selection: selection,
                            orderedIDs: { orderedSongIDs },
                            asOverflowItems: true
                        )
                    }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    HiddenWhileSelectingSongs(selection: selection) {
                        Menu {
                            albumMoreMenuContent
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .accessibilityLabel(Text("a11y_more_actions"))
                        .accessibilityIdentifier("albumDetail.more")
                        // 菜单里「恢复文件标签」的确认框挂在这颗「⋯」上，从按钮长出来。
                        .confirmationDialog(
                            Text("restore_file_tags"),
                            isPresented: $showsRestoreFileTagsConfirmation,
                            titleVisibility: .visible
                        ) {
                            restoreFileTagsActions
                        } message: {
                            Text("restore_file_tags_message")
                        }
                    }
                }
            }
            SongSelectionToolbarItems(
                selection: selection,
                orderedIDs: { orderedSongIDs },
                titled: verticalBarEdge != nil,
                includesOptions: verticalBarEdge == nil
            )
        }
    }

    /// 专辑页右上角「⋯」：顶上一行是接下来播放、加入队列、离线下载，下面是这张专辑本身的整理。
    /// 收藏在头图那一行的心上，播放与随机也在那里。
    @ViewBuilder
    private var albumMoreMenuContent: some View {
        let playable = albumSongs.filteredPlayable()
        let downloads = downloadableSongs
        PMMenuQuickActions {
            PMMenuQuickActionButton(
                shortKey: "insert_next_short",
                fullKey: "insert_next",
                systemImage: "text.line.first.and.arrowtriangle.forward"
            ) {
                _ = player.insertNextInQueue(playable)
            }
            .disabled(playable.isEmpty)

            PMMenuQuickActionButton(
                shortKey: "add_to_queue_short",
                fullKey: "add_to_queue",
                systemImage: "text.line.last.and.arrowtriangle.forward"
            ) {
                player.appendToQueue(playable)
            }
            .disabled(playable.isEmpty)

            if !downloads.isEmpty {
                if isOfflineBatchRunning {
                    PMMenuQuickActionButton(
                        shortKey: "offline_download_stop",
                        fullKey: "offline_download_stop",
                        systemImage: "stop.circle"
                    ) {
                        toggleOfflineBatch()
                    }
                } else {
                    PMMenuQuickActionButton(
                        shortKey: "offline_download",
                        fullKey: "offline_download",
                        systemImage: "arrow.down.circle"
                    ) {
                        toggleOfflineBatch()
                    }
                }
            }
        }

        AlbumReleaseCategoryMenu(album: album)

        Toggle(isOn: $showsTrackArtwork) {
            Label("album_show_track_artwork", systemImage: "photo")
        }

        if !isCatalogAlbum {
            Section {
                addIntroMenu
                if let target = albumServerMediaShareTarget {
                    Button {
                        serverMediaShareTarget = target
                    } label: {
                        Label("server_share_action", systemImage: "link.badge.plus")
                    }
                }
                Button {
                    showArtworkEditor = true
                } label: {
                    Label("artwork_edit", systemImage: "photo.badge.plus")
                }
                Button {
                    coverReadAlbumID = album.id
                } label: {
                    Label("reread_album_cover", systemImage: "arrow.clockwise")
                }
                .disabled(!canRereadAlbumCover)
                .accessibilityIdentifier("albumDetail.rereadCover")
                if !songs.isEmpty {
                    Button {
                        showsBatchTagEditor = true
                    } label: {
                        Label("batch_edit_title", systemImage: "square.and.pencil")
                    }
                }
                // 只在有改过的歌时出现。
                if hasUserEditedSongs {
                    Button {
                        showsRestoreFileTagsConfirmation = true
                    } label: {
                        Label("restore_file_tags", systemImage: "arrow.uturn.backward")
                    }
                }
                if !songs.isEmpty {
                    ListeningKindMoveButtons(current: songsListeningKind) { moveSongs(to: $0) }
                }
            }
        }
    }

    @ViewBuilder
    private func iosHero(insets: ImmersiveLibraryDetailInsets) -> some View {
        if heightClass.isCompact {
            compactHero(insets: insets)
        } else {
            VStack(spacing: 0) {
                Color.clear
                    .aspectRatio(1 / 1.12, contentMode: .fit)
                    .frame(maxHeight: 560)
                    .overlay {
                        GeometryReader { geometry in
                            let side = max(geometry.size.width, geometry.size.height)
                            heroArtwork(side: side, cornerRadius: 0, showsPlaceholder: true, isAnimationVisible: true)
                                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                                .clipped()
                                .mask {
                                    LinearGradient(
                                        stops: [
                                            .init(color: .black, location: 0),
                                            .init(color: .black, location: 0.58),
                                            .init(color: .black.opacity(0.65), location: 0.78),
                                            .init(color: .clear, location: 1),
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                }
                                .overlay(alignment: .top) {
                                    LinearGradient(colors: [.black.opacity(0.24), .clear], startPoint: .top, endPoint: .bottom)
                                        .frame(height: insets.top + 60)
                                }
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }

                VStack(spacing: 18) {
                    heroIdentityText(centered: true)
                    albumHeroActions
                    heroSynopsis(compact: false)
                }
                .padding(.leading, insets.leading + 20)
                .padding(.trailing, insets.trailing + 20)
                .padding(.top, -36)
                .padding(.bottom, 20)
            }
        }
    }

    private var albumHeroActions: some View {
        AlbumHeroActionRow(
            playDisabled: albumSongs.filteredPlayable().isEmpty,
            shuffleDisabled: albumSongs.filteredPlayable().count < 2,
            play: { playAll() },
            shuffle: shuffleAll,
            favorite: isCatalogAlbum ? nil : albumFavorite
        )
        .frame(maxWidth: 320)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func heroSynopsis(compact: Bool) -> some View {
        if !isCatalogAlbum {
            LibraryInsightSynopsis(
                subject: insightIdentity,
                details: insightDetails,
                songs: { songs },
                compact: compact
            )

            LibraryReviewSection(subject: .album(album.id), compact: true, onArtwork: true)
        }
    }

    // 横屏保留小封面，给首屏曲目留下空间。
    private func compactHero(insets: ImmersiveLibraryDetailInsets) -> some View {
        let compact = heightClass.isCompact
        // 无障碍字号下横排放不下, 一律回到竖排居中。
        let stacksIdentity = !compact || dynamicTypeSize.isAccessibilitySize
        let coverSide: CGFloat = compact ? 88 : 190
        let heroTopPadding: CGFloat = compact ? 18 : 52
        let heroBottomPadding: CGFloat = compact ? 16 : 26
        let blockSpacing: CGFloat = compact ? 14 : 18

        return VStack(alignment: stacksIdentity ? .center : .leading, spacing: blockSpacing) {
            if stacksIdentity {
                VStack(spacing: 14) {
                    heroCover(side: coverSide)
                    heroIdentityText(centered: true)
                }
                .frame(maxWidth: .infinity)
            } else {
                HStack(alignment: .center, spacing: 16) {
                    heroCover(side: coverSide)
                    heroIdentityText(centered: false)
                }
            }

            albumHeroActions
            heroSynopsis(compact: compact)
        }
        // 底色铺满整幅屏幕, 文字与按钮按侧留在安全区内 —— 横屏两侧安全区不一定相等。
        .padding(.leading, insets.leading + 20)
        .padding(.trailing, insets.trailing + 20)
        .padding(.top, insets.top + heroTopPadding)
        .padding(.bottom, heroBottomPadding)
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            heroBackdrop(
                coverSide: coverSide,
                // 竖排时封面居中; 横排(手机横屏)时封面贴在左侧安全区里。
                coverCenterX: stacksIdentity ? nil : insets.leading + 20 + coverSide / 2,
                coverCenterY: insets.top + heroTopPadding + coverSide / 2,
                topInset: insets.top
            )
        }
    }

    /// 头图背后那层封面氛围:把这张封面放大、轻度虚化,以封面为中心铺满头图上半截,再往下化进整页底色。
    ///
    /// 整页底色只取了封面主色一种颜色,平铺开来很素;这一层让封面里的画面往四周延伸出去 ——
    /// 上半屏是这张专辑自己的画面,跟艺人页的人像海报一个分量。
    /// 每个通道都乘一个上限再铺:浅色封面放大开是一片白,不压住的话标题和返回键都读不清。
    /// 上限 0.5 时纯白封面也只压到 4:1;渐隐从封面下沿就开始,艺人名那一行已经掺进整页底色。
    private func heroBackdrop(
        coverSide: CGFloat,
        coverCenterX: CGFloat?,
        coverCenterY: CGFloat,
        topInset: CGFloat
    ) -> some View {
        let coverBottom = coverCenterY + coverSide / 2
        return GeometryReader { geometry in
            let width = geometry.size.width
            let height = max(geometry.size.height, 1)
            // 渐隐收在头图里面:手机横屏头图很矮,收不完就在头图下沿留一道硬边。
            let fadeEnd = min(coverBottom + 280, height)
            let fadeStart = min(coverBottom + 10, fadeEnd * 0.6)
            // 放大后的边缘落在屏幕外: 虚化会把边缘化成透明, 留在屏幕里就是一圈暗边。
            let side = max(width, coverBottom + 60) * 1.3
            // 按封面那么大取图(跟头图共用一份解码),放大交给图层。
            // 取图路径跟上面的封面一样走头图那一套,只是不放动画:静态卡片要先确认专辑封面
            // 缓存是空的才肯换歌曲封面,远端源上这一步慢、或者迟迟等不到,封面早出来了这一层
            // 还空着,上半屏只剩一块平涂底色。
            heroArtwork(side: coverSide, cornerRadius: 0, showsPlaceholder: false, isAnimationVisible: false)
            .scaleEffect(side / coverSide)
            .blur(radius: 20)
            .saturation(1.25)
            .colorMultiply(Color(white: 0.5))
            .position(x: coverCenterX ?? width / 2, y: coverCenterY)
            .frame(width: width, height: height)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: fadeStart / height),
                        .init(color: .black.opacity(0.32), location: (fadeStart + fadeEnd) / 2 / height),
                        .init(color: .clear, location: fadeEnd / height),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .overlay(alignment: .top) {
                // 顶部压一点暗, 返回键和工具栏读得清。
                LinearGradient(
                    colors: [.black.opacity(0.18), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: topInset + 64)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func heroCover(side: CGFloat) -> some View {
        heroArtwork(side: side, cornerRadius: side > 140 ? 14 : 10, showsPlaceholder: true, isAnimationVisible: true)
            .shadow(color: .black.opacity(0.34), radius: 18, y: 10)
            .accessibilityHidden(true)
    }

    /// 头图封面:曲库专辑走专辑封面那一套(用户换的封面、缓存、动态封面);
    /// 目录现拼的专辑直接用 Apple Music 给的封面。
    @ViewBuilder
    private func heroArtwork(
        side: CGFloat,
        cornerRadius: CGFloat,
        showsPlaceholder: Bool,
        isAnimationVisible: Bool
    ) -> some View {
        if isCatalogAlbum {
            CachedArtworkView(
                coverFileName: album.coverArtPath,
                size: side,
                cornerRadius: cornerRadius,
                sourceID: AppleMusicLibraryService.systemSourceID,
                showsPlaceholder: showsPlaceholder
            )
        } else {
            AlbumArtworkView(
                album: album,
                size: side,
                cornerRadius: cornerRadius,
                showsPlaceholder: showsPlaceholder,
                presentationRole: .animatedHero,
                isAnimationVisible: isAnimationVisible
            )
        }
    }

    private func heroIdentityText(centered: Bool) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 6) {
            Text(album.displayTitle)
                .font(.title2.weight(.bold))
                .foregroundStyle(.white)
                .lineLimit(heightClass.isCompact ? 2 : 3)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.22), radius: 12, y: 2)

            albumArtistLink(centered: centered)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: heroMetaLine)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.62))
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }

    private var heroMetaLine: String {
        var parts: [String] = []
        if let year = album.year { parts.append(String(year)) }
        // 目录现拼的专辑取到曲目之前不写「0 首」。
        if !albumSongs.isEmpty {
            parts.append(LibraryCountText.songs(albumSongs.count))
            parts.append(formatDuration(albumDuration))
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func trackList(discs: [DiscSection], showsDiscHeaders: Bool) -> some View {
        let largestTrackNumber = max(
            discs.map { $0.songs.count }.max() ?? 1,
            discs.flatMap(\.songs).compactMap { AlbumTrackOrder.trackNumber(for: $0) }.max() ?? 1
        )
        return LazyVStack(spacing: 0) {
            ForEach(discs) { disc in
                if showsDiscHeaders {
                    Text(verbatim: disc.title)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.top, 20)
                        .padding(.bottom, 8)
                        .accessibilityAddTraits(.isHeader)
                }

                ForEach(Array(disc.songs.enumerated()), id: \.element.id) { index, song in
                    let trackNumber = AlbumTrackOrder.displayNumber(for: song, indexInDisc: index)
                    Group {
                        if isCatalogOnly(song) {
                            catalogTrackRow(song, trackNumber: trackNumber, largestTrackNumber: largestTrackNumber)
                        } else {
                            SongRowView(
                                song: song,
                                isPlaying: player.currentSong?.id == song.id,
                                showAlbum: false,
                                showsArtwork: showsTrackArtwork,
                                trackNumber: trackNumber,
                                largestTrackNumber: largestTrackNumber,
                                selection: selection,
                                context: SongRowView.context(for: song, sourcesStore: sourcesStore, backfill: backfill)
                            )
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                playSong(song)
                            }
                            .songSelectable(
                                songID: song.id,
                                selection: selection,
                                orderedIDs: { orderedSongIDs }
                            )
                        }
                    }
                    .songLocationRow(song.id)

                    if index < disc.songs.count - 1 {
                        Divider()
                            .padding(.leading, showsTrackArtwork ? 12 + songRowStyle.artworkSize + songRowStyle.artworkSpacing : 12)
                            .overlay(alignment: .leading) {
                                // 随机时这两首连着放(#335):两张封面之间画个链环。
                                AlbumShuffleLinkGlyph(songID: song.id, nextSongID: disc.songs[index + 1].id)
                                    .frame(width: 16, height: 16)
                                    .offset(x: showsTrackArtwork ? 12 + songRowStyle.artworkSize / 2 - 8 : 12)
                            }
                    }
                }
            }
        }
        // 专辑详情页的行都在同一张专辑里, 宽行不必再补一列专辑名。
        .songRowColumnsContainer(showsAlbum: false)
        .libraryDetailSection(tint: tint, cornerRadius: 20)
    }

    /// 资料库里没有、按 Apple Music 目录补上的一首。点了照样从这首起整张接着播;
    /// 编辑标签、删除、加进歌单这些整理曲库的操作对它没有对象,所以只有播放,没有菜单。
    /// 封面和字色压淡一档,再标上 Apple Music,一眼分得出哪几首还不在资料库里。
    private func catalogTrackRow(_ song: Song, trackNumber: Int, largestTrackNumber: Int) -> some View {
        let style = songRowStyle
        let isCurrent = player.currentSong?.id == song.id
        return HStack(spacing: style.artworkSpacing) {
            if showsTrackArtwork {
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: style.artworkSize,
                    cornerRadius: style.artworkCornerRadius,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .frame(width: style.artworkSize, height: style.artworkSize)
                .opacity(0.7)
            }

            VStack(alignment: .leading, spacing: style.textSpacing) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    SongRowTrackNumber(number: trackNumber, largestNumber: largestTrackNumber)
                    Text(song.title)
                        .font(style.titleFont)
                        .lineLimit(1)
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                    SongContentRatingBadge(song: song)
                }

                HStack(spacing: 4) {
                    Image(systemName: "applelogo")
                    Text(verbatim: "Apple Music")
                    if let artist = library.artistDisplayName(for: song) {
                        Text(verbatim: "·")
                        Text(verbatim: artist)
                    }
                    if song.duration > 0 {
                        Text(verbatim: "·")
                        Text(verbatim: song.duration.formattedDuration)
                            .monospacedDigit()
                    }
                }
                .font(style.subtitleFont)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            playSong(song)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                MacLibraryHeader(
                    eyebrow: "album_label",
                    title: album.displayTitle,
                    subtitle: albumSubtitle,
                    iconSystemName: "square.stack.fill",
                    coverSong: isCatalogAlbum ? albumSongs.first : nil,
                    coverAlbum: isCatalogAlbum ? nil : album,
                    onBack: onMacInlineBack.map { onBack in
                        {
                            selection.deactivate()
                            onBack()
                        }
                    },
                    backAccessibilityIdentifier: "albumInlineBack",
                    canPlay: !albumSongs.filteredPlayable().isEmpty,
                    onPlay: { playAll() },
                    onShuffle: shuffleAll,
                    moreMenu: albumMoreMenu,
                    favorite: isCatalogAlbum ? nil : albumFavorite,
                    synopsis: isCatalogAlbum ? nil : AnyView(LibraryInsightSynopsis(
                        subject: insightIdentity,
                        details: insightDetails,
                        songs: { songs }
                    )),
                    artworkBackdrop: true,
                    subtitleContent: AnyView(macAlbumSubtitle)
                )

                VStack(alignment: .leading, spacing: PMSpace.l) {
                    if !isCatalogAlbum {
                        LibraryReviewSection(subject: .album(album.id))
                    }
                    macToolbar

                    if albumSongs.isEmpty, isCatalogAlbum || !loadedSongs.isLoaded(.album(album.id)) {
                        catalogAlbumPlaceholder
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                    } else if albumSongs.isEmpty {
                        EmptyStateView(
                            titleKey: "no_songs",
                            descriptionKey: "no_songs_desc",
                            systemImage: "music.note"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    } else {
                        macTrackTable
                        copyrightFooter
                    }
                }
                .padding(.horizontal, PMSpace.xxxl)
                .padding(.top, PMSpace.l)
            }
            .padding(.bottom, 112)
        }
        .background(PMColor.bg.ignoresSafeArea())
        .macSongActionHost(macSongAction)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func scrapeAlbum(parts: ScrapeParts) {
        guard scraperSettings.hasEnabledSource(for: parts) else {
            showNoScraperSourceAlert = true
            return
        }
        scraperService.scrapeMissingMetadata(songs: songs, in: library, parts: parts)
    }

    /// header 右上角"更多"按钮的菜单内容。播放 / 队列 / 离线 / 前往艺术家。
    private var albumMoreMenu: AnyView {
        let playable = albumSongs.filteredPlayable()
        let artworkItem = MacHeaderMoreMenu.Item(
            icon: showsTrackArtwork ? "checkmark.square" : "square",
            title: String(localized: "album_show_track_artwork")
        ) { showsTrackArtwork.toggle() }
        let playItems: [MacHeaderMoreMenu.Item] = [
            .init(icon: "play.fill", title: String(localized: "play_all"), enabled: !playable.isEmpty) { playAll() },
            .init(icon: "shuffle", title: String(localized: "shuffle"), enabled: !playable.isEmpty, action: shuffleAll),
            .init(icon: "text.line.last.and.arrowtriangle.forward", title: String(localized: "add_to_queue"),
                  enabled: !playable.isEmpty) { player.appendToQueue(playable) },
            .init(icon: "text.line.first.and.arrowtriangle.forward", title: String(localized: "insert_next"),
                  enabled: !playable.isEmpty) { player.insertNextInQueue(playable) },
        ]
        if isCatalogAlbum {
            // 目录现拼的专辑没有可整理的曲库曲目:只留播放这一组,和能找到的艺人页。
            var sections = [playItems, [artworkItem]]
            let artistItems = macGoToArtistMenuItems
            if !artistItems.isEmpty {
                sections.append(artistItems)
            }
            return AnyView(MacHeaderMoreMenu(sections: sections))
        }

        var second: [MacHeaderMoreMenu.Item] = [
            artworkItem,
            .init(icon: "photo.badge.plus", title: String(localized: "artwork_edit")) {
                showArtworkEditor = true
            },
            .init(icon: "arrow.clockwise", title: String(localized: "reread_album_cover"),
                  enabled: canRereadAlbumCover) { coverReadAlbumID = album.id },
            .init(icon: "square.and.pencil", title: String(localized: "batch_edit_title"),
                  enabled: !songs.isEmpty) {
                showsBatchTagEditor = true
            },
            .init(icon: "wand.and.stars", title: String(localized: "scrape_missing_metadata"),
                  trailing: songs.count.formatted(),
                  enabled: !songs.isEmpty && !scraperService.isScraping) {
                scrapeAlbum(parts: .all)
            },
            .init(icon: "text.quote", title: String(localized: "scrape_parts_lyrics_only"),
                  enabled: !songs.isEmpty && !scraperService.isScraping) {
                scrapeAlbum(parts: .lyrics)
            },
            .init(icon: "photo", title: String(localized: "scrape_parts_cover_only"),
                  enabled: !songs.isEmpty && !scraperService.isScraping) {
                scrapeAlbum(parts: .cover)
            },
            .init(icon: "arrow.uturn.backward", title: String(localized: "restore_file_tags"),
                  enabled: hasUserEditedSongs) {
                showsRestoreFileTagsConfirmation = true
            },
        ]
        if !downloadableSongs.isEmpty {
            let isDownloading = isOfflineBatchRunning
            second.insert(.init(
                icon: isDownloading ? "stop.circle" : "arrow.down.circle",
                title: isDownloading
                    ? String(localized: "offline_download_stop")
                    : String(localized: "offline_download")
            ) {
                toggleOfflineBatch()
            }, at: 1)
        }
        if !songs.isEmpty {
            for kind in ListeningKindMoveButtons.targets(
                from: songsListeningKind,
                separatesAmbient: SpokenWordStore.shared.separatesAmbient
            ) {
                let label = ListeningKindMoveButtons.label(for: kind)
                second.append(.init(icon: label.systemImage, title: label.title) { moveSongs(to: kind) })
            }
        }
        second.append(contentsOf: macGoToArtistMenuItems)
        if let target = albumServerMediaShareTarget {
            second.append(.init(
                icon: "link.badge.plus",
                title: String(localized: "server_share_action")
            ) {
                serverMediaShareTarget = target
            })
        }

        return AnyView(MacHeaderMoreMenu(sections: [
            [
                .init(icon: "checkmark.circle",
                      title: selection.isActive
                          ? String(localized: "done")
                          : String(localized: "batch_select"),
                      enabled: !songs.isEmpty) {
                    if selection.isActive {
                        selection.deactivate()
                    } else {
                        selection.activate()
                    }
                },
            ],
            playItems,
            second,
        ], additionalItems: AnyView(addIntroMenu)))
    }

    private var macGoToArtistMenuItems: [MacHeaderMoreMenu.Item] {
        let artists = albumArtists
        if artists.count == 1, let artist = artists.first {
            return [.init(icon: "music.mic", title: String(localized: "go_to_artist")) {
                NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
            }]
        }
        return artists.map { artist in
            MacHeaderMoreMenu.Item(icon: "music.mic", title: artist.name) {
                NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
            }
        }
    }

    private var macAlbumSubtitle: some View {
        HStack(spacing: 4) {
            if let name = album.artistName, !name.isEmpty {
                albumArtistLink(centered: false)
                    .layoutPriority(1)
                if !albumSubtitle.isEmpty {
                    Text(verbatim: "·")
                }
            }
            Text(verbatim: albumSubtitle)
        }
    }

    private var albumSubtitle: String {
        var parts: [String] = []
        if let year = album.year {
            parts.append("\(year)")
        }
        if !albumSongs.isEmpty {
            parts.append(LibraryCountText.songs(albumSongs.count))
            parts.append(formatDuration(albumDuration))
        }
        return parts.joined(separator: " · ")
    }

    private var macToolbar: some View {
        let downloads = downloadableSongs
        return HStack(spacing: 8) {
            // 「songs_count」是跟在数字后面的量词(中文「首歌曲」), 单独当分区标题读不通; 与歌单页同用「歌曲」。
            Text("tab_songs")
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .foregroundStyle(PMColor.textFaint)
            Spacer()
            locateCurrentButton
            if !downloads.isEmpty {
                let isDownloading = isOfflineBatchRunning
                MacControlIconButton(
                    systemImage: isDownloading ? "stop.circle" : "arrow.down.circle",
                    help: isDownloading ? "offline_download_stop" : "offline_download"
                ) {
                    toggleOfflineBatch()
                }
            }
        }
        // 表格正上方的工具条, 和歌单、智能歌单页同一档(`MacControlTier.toolbar`)。
        .macControlTier(.toolbar)
        .padding(.top, -2)
    }

    private var macTrackTable: some View {
        let discs = discSections
        let showsDiscHeaders = discs.contains { $0.number > 1 }
        let largestTrackNumber = max(
            discs.map { $0.songs.count }.max() ?? 1,
            discs.flatMap(\.songs).compactMap { AlbumTrackOrder.trackNumber(for: $0) }.max() ?? 1
        )
        let ordinalWidth = MacOrdinalColumn.width(
            for: largestTrackNumber, minimum: 28, fontSize: 11, locale: locale, showsNumbers: showsRowNumbers
        )
        return VStack(spacing: 0) {
            HStack(spacing: PMSpace.s10) {
                Text(showsRowNumbers ? "#" : "").frame(width: ordinalWidth, alignment: .center)
                if showsTrackArtwork { Color.clear.frame(width: 36) }
                Text("sort_title").frame(maxWidth: .infinity, alignment: .leading)
                Text("sort_artist").frame(width: 180, alignment: .leading)
                Text("sort_format").frame(width: 70, alignment: .leading)
                Text("track_duration_short").frame(width: 58, alignment: .trailing)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(PMColor.textFaint)
            .padding(.horizontal, PMSpace.s8)
            .padding(.vertical, 6)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            LazyVStack(spacing: 1) {
                ForEach(discs) { disc in
                    if showsDiscHeaders {
                        macDiscHeader(disc, isFirst: disc.id == discs.first?.id)
                    }

                    ForEach(Array(disc.songs.enumerated()), id: \.element.id) { index, song in
                        let nextSongID = index < disc.songs.count - 1 ? disc.songs[index + 1].id : nil
                        if isCatalogOnly(song) {
                            macTrackRow(song, index: index, nextSongID: nextSongID, ordinalWidth: ordinalWidth)
                                .songLocationRow(song.id)
                                .contextMenu {
                                    macCatalogTrackMenu(for: song)
                                }
                        } else {
                            macTrackRow(song, index: index, nextSongID: nextSongID, ordinalWidth: ordinalWidth)
                                .songLocationRow(song.id)
                                .songSelectable(
                                    songID: song.id,
                                    selection: selection,
                                    orderedIDs: { orderedSongIDs },
                                    defaultAction: { playSong(song) }
                                )
                                .contextMenu {
                                    // 菜单里读曲库、离线状态、有声分类、多选状态：放进小视图，建行时不读；多选时作用于全部选中的歌。
                                    SongSelectionAwareContextMenu(selection: selection, songID: song.id) { macTrackContextMenu(for: song) }
                                }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func macCatalogTrackMenu(for song: Song) -> some View {
        Section {
            Button {
                playSong(song)
            } label: {
                Label(String(localized: "play"), systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!song.isPlayable)

            Button {
                player.insertNextInQueue([song])
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!song.isPlayable)

            Button {
                player.appendToQueue([song])
            } label: {
                Label(String(localized: "add_to_queue"), systemImage: "text.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!song.isPlayable)
        }

        Section {
            SongCopyTitleButton(song: song)
        }
    }

    @ViewBuilder
    private func macTrackContextMenu(for song: Song) -> some View {
        let latest = library.song(id: song.id) ?? song
        Section {
            Button {
                playSong(latest)
            } label: {
                Label(String(localized: "play"), systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.insertNextInQueue([latest])
            } label: {
                Label("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)

            Button {
                player.appendToQueue([latest])
            } label: {
                Label(String(localized: "add_to_queue"), systemImage: "text.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .disabled(!latest.isPlayable)
        }

        Section {
            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .info)
            } label: {
                Label(String(localized: "song_info"), systemImage: "info.circle")
                    .labelStyle(.titleAndIcon)
            }

            SongCopyTitleButton(song: latest)

            MacSongMetadataMenuItems(song: latest) { action in
                macSongAction = SongRowActionRequest(song: library.song(id: song.id) ?? latest, action: action)
            }

            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .addToPlaylist)
            } label: {
                Label(String(localized: "add_to_playlist"), systemImage: "text.badge.plus")
                    .labelStyle(.titleAndIcon)
            }

            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .similar)
            } label: {
                Label(String(localized: "similar_songs"), systemImage: "sparkles")
                    .labelStyle(.titleAndIcon)
            }

            ListeningKindMoveButtons(current: SpokenWordStore.shared.kind(for: latest)) { kind in
                SpokenWordStore.shared.move([library.song(id: song.id) ?? latest], to: kind)
                library.refreshContentClassification()
            }

            SongShuffleLinkMenu(songID: latest.id)
        }

        if latest.sourceID != AppleMusicLibraryService.systemSourceID {
            Section {
                SongOfflineActionButtons(
                    song: latest,
                    snapshot: sourceManager.offlineAudioSnapshotEntry(for: latest).snapshot
                )
                .task(id: latest.id) {
                    await sourceManager.ensureOfflineAudioSnapshot(for: latest)
                }
            }
        }

        Section {
            SongFeedbackMenuButtons(songID: latest.id)

            Button {
                macSongAction = SongRowActionRequest(song: latest, action: .share)
            } label: {
                Label(String(localized: "share"), systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
            }

            if !selection.isActive {
                Button {
                    selection.activate(seed: latest.id)
                } label: {
                    Label(String(localized: "batch_select"), systemImage: "checkmark.circle")
                        .labelStyle(.titleAndIcon)
                }
            }
        }
    }

    private func macDiscHeader(_ disc: DiscSection, isFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isFirst {
                Rectangle().fill(PMColor.divider).frame(height: 0.5)
                    .padding(.top, PMSpace.m)
            }
            Text(verbatim: disc.title)
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .foregroundStyle(PMColor.textMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, PMSpace.s8)
                .padding(.top, PMSpace.m)
                .padding(.bottom, PMSpace.s8)
                .accessibilityAddTraits(.isHeader)
        }
    }

    /// 资料库里没有、按 Apple Music 目录补上的那几首压淡一档,格式那一列换成 Apple Music 标记。
    private func macTrackRow(_ song: Song, index: Int, nextSongID: String?, ordinalWidth: CGFloat) -> some View {
        let isCurrent = player.currentSong?.id == song.id
        let catalogOnly = isCatalogOnly(song)
        let trackNumber = AlbumTrackOrder.displayNumber(for: song, indexInDisc: index)
        return Button { playSong(song) } label: {
            HStack(spacing: PMSpace.s10) {
                ZStack {
                    if isCurrent {
                        SongRowPlayingWaveform(tint: PMColor.brand)
                            .pmFadeTransition()
                    } else if showsRowNumbers {
                        Text(verbatim: trackNumber.formatted(.number.locale(locale)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(1)
                            .pmFadeTransition()
                    }
                }
                .frame(width: ordinalWidth, alignment: .center)

                if showsTrackArtwork {
                    CachedArtworkView(
                        coverRef: song.coverArtFileName, songID: song.id,
                        size: 32, cornerRadius: PMRadius.xs,
                        sourceID: song.sourceID, filePath: song.filePath,
                        fileFormat: song.fileFormat
                    )
                    .opacity(catalogOnly ? 0.7 : 1)
                }

                HStack(spacing: 6) {
                    Text(song.title)
                        .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                        .foregroundStyle(isCurrent ? PMColor.brand : (catalogOnly ? PMColor.textMuted : PMColor.text))
                        .lineLimit(1)
                    SongContentRatingBadge(song: song)
                    // 随机时和下一首连着放(#335)。
                    AlbumShuffleLinkGlyph(songID: song.id, nextSongID: nextSongID)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(library.artistDisplayName(for: song) ?? "—")
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
                    .frame(width: 180, alignment: .leading)

                Group {
                    if catalogOnly {
                        Label {
                            Text(verbatim: "Apple Music")
                        } icon: {
                            Image(systemName: "applelogo")
                        }
                        .labelStyle(.iconOnly)
                        .font(.system(size: 11))
                        .foregroundStyle(PMColor.textFaint)
                        .help(Text(verbatim: "Apple Music"))
                    } else {
                        PMFormatPill.forFormat(song.codecFormat.displayName)
                    }
                }
                .frame(width: 70, alignment: .leading)

                Text(song.duration.formattedDuration)
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(PMColor.textFaint)
                    .frame(width: 58, alignment: .trailing)
            }
            .padding(.horizontal, PMSpace.s8)
            .padding(.vertical, 6)
            .pmRowBackground(selected: isCurrent)
            .contentShape(Rectangle())
            // 行底色自带 0.12 的高亮动画, 序号与字色不跟上就会分两段到达。
            .pmAnimation(.hover, value: isCurrent)
        }
        .buttonStyle(.plain)
    }
    #endif

    /// 目录现拼的专辑还在取曲目,或者没取到;曲库里的专辑还在读。
    @ViewBuilder
    private var catalogAlbumPlaceholder: some View {
        if isCatalogAlbum, catalogAlbumLoadFinished {
            EmptyStateView(
                titleKey: "no_songs",
                descriptionKey: "apple_music_catalog_album_unavailable",
                systemImage: "music.note"
            )
        } else {
            ProgressView()
        }
    }

    private func playAll(shuffled: Bool = false) {
        let playable = albumSongs.filteredPlayable()
        let queue = shuffled ? player.shufflePlayOrder(playable) : playable
        guard !queue.isEmpty else { return }
        if shuffled { player.shuffleEnabled = true }
        if !isCatalogAlbum {
            SiriMediaInteractionDonor.donate(.album(id: album.id), shuffled: shuffled)
        }
        Task { await player.play(queue: queue, startingAt: 0, recentItem: .init(kind: .album, entityID: album.id)) }
    }

    private func shuffleAll() {
        playAll(shuffled: true)
    }

    private func playSong(_ song: Song) {
        let queue = albumSongs.filteredPlayable()
        guard let index = queue.firstIndex(where: { $0.id == song.id }) else { return }
        // 目录补上的那几首不在曲库里,Siri 之后按 ID 也找不回来,不捐。
        if !isCatalogOnly(song) { SiriMediaInteractionDonor.donate(song: song) }
        Task { await player.play(queue: queue, startingAt: index, startsAtChosenSong: true, recentItem: .init(kind: .album, entityID: album.id)) }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        duration.formattedShort
    }
}

#if os(iOS)
private struct AlbumScrollEdgeEffectModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

private struct AlbumHeroActionRow: View {
    let playDisabled: Bool
    let shuffleDisabled: Bool
    let play: () -> Void
    let shuffle: () -> Void
    let favorite: LibraryDetailFavoriteToggle?

    var body: some View {
        LibraryDetailAdaptiveActionRow(adaptsAtAnyWidth: true) {
            buttons(playForm: .capsule)
        } reduced: {
            buttons(playForm: .capsule)
        } minimal: {
            buttons(playForm: .iconCapsule)
        }
    }

    private func buttons(playForm: LibraryDetailActionButton.Form) -> some View {
        HStack(spacing: 14) {
            LibraryDetailActionButton(
                title: "shuffle", systemImage: "shuffle", form: .circle,
                disabled: shuffleDisabled, action: shuffle
            )
            .accessibilityIdentifier("albumDetail.shuffle")

            LibraryDetailActionButton(
                title: "play", systemImage: "play.fill", emphasized: true,
                fillsWidth: true, form: playForm, disabled: playDisabled, action: play
            )
            .accessibilityIdentifier("albumDetail.play")

            if let favorite {
                LibraryDetailActionButton(
                    title: favorite.isLiked ? "library_favorite_unlike" : "library_favorite_like",
                    systemImage: LikeSymbolStyle.current.symbol(isLiked: favorite.isLiked), form: .circle,
                    disabled: false
                ) {
                    PMHaptics.likeToggled(isLiked: !favorite.isLiked)
                    favorite.toggle()
                }
                .pmLikeBurst(isLiked: favorite.isLiked, tint: .red)
                .accessibilityAddTraits(favorite.isLiked ? .isSelected : [])
                .accessibilityIdentifier("libraryDetail.favorite")
            }
        }
    }
}
#endif

/// 多位专辑艺人横向排开，行宽不够时自动换行；居中模式下每行各自居中，左对齐模式下紧贴内容宽。
private struct AlbumArtistLinkFlow: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 4
    var centered = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = arrange(maxWidth: maxWidth, subviews: subviews)
        let contentWidth = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + rowSpacing * CGFloat(max(0, rows.count - 1))
        let width = centered ? (proposal.width ?? contentWidth) : contentWidth
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let leadingOffset = centered ? max(0, (bounds.width - row.width) / 2) : 0
            var x = bounds.minX + leadingOffset
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                let rowOffset = (row.height - size.height) / 2
                subviews[index].place(at: CGPoint(x: x, y: y + rowOffset), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + rowSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > maxWidth, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}

extension MusicLibrary {
    /// 专辑署名对应的全部可跳转艺人，顺序与专辑署名一致。
    /// 结构化多专辑艺人（OpenSubsonic `artists` / `albumArtists`）与用户分隔符优先；
    /// 尚未重扫的旧库或展示拼接串（如 `A • B`、`A & B`、`A · B`）仅在拆出的名字命中库内真实艺人时逐个链接，
    /// 合辑的「群星 / Various Artists」等单艺人兜底回退到专辑艺人索引。
    func linkedArtists(for album: Album) -> [Artist] {
        func lookupByID(_ id: String) -> Artist? {
            visibleArtist(id: id) ?? visibleAlbumArtist(id: id)
        }
        func lookupByName(_ name: String) -> Artist? {
            let id = Self.hashID(ArtistIdentityPolicy.groupingKey(name))
            return lookupByID(id) ?? visibleArtist(named: name)
        }

        let credits = AlbumArtistCreditPolicy.resolvedCredits(
            for: album,
            configuration: artistNameConfiguration,
            isKnownTrackArtist: { visibleArtist(id: $0) != nil },
            knownTrackArtistName: { visibleArtist(id: $0)?.name },
            artistID: { Self.hashID(ArtistIdentityPolicy.groupingKey($0)) }
        )

        var resolved: [Artist] = []
        var seen = Set<String>()
        func append(_ artist: Artist) {
            if seen.insert(artist.id).inserted {
                resolved.append(artist)
            }
        }

        if credits.count > 1 {
            for credit in credits {
                if let artist = lookupByID(credit.id) ?? credit.name.flatMap(lookupByName) {
                    append(artist)
                }
            }
            if !resolved.isEmpty { return resolved }
        }

        if let id = album.artistID, let artist = visibleArtist(id: id) {
            return [artist]
        }

        if let raw = album.artistName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let parsedNames = ArtistNameParser.names(
                rawName: raw,
                sourceNames: album.sourceArtistNames,
                configuration: artistNameConfiguration
            )
            if parsedNames.count > 1 {
                for name in parsedNames {
                    if let artist = lookupByName(name) { append(artist) }
                }
                if !resolved.isEmpty { return resolved }
            }

            let fallbackPieces = ArtistLinkResolutionPolicy.fallbackPieces(of: raw)
            if fallbackPieces.count > 1 {
                for piece in fallbackPieces {
                    let id = Self.hashID(ArtistIdentityPolicy.groupingKey(piece))
                    if let artist = visibleArtist(id: id) ?? visibleArtist(named: piece) {
                        append(artist)
                    }
                }
                if resolved.count > 1 { return resolved }
                resolved.removeAll(keepingCapacity: true)
                seen.removeAll(keepingCapacity: true)
            }

            if let artist = lookupByName(raw) {
                return [artist]
            }
        }

        if let id = album.artistID, let artist = visibleAlbumArtist(id: id) {
            return [artist]
        }
        return []
    }

    /// 专辑署名优先，合辑的「群星」等只存在于专辑艺人索引中。
    func linkedArtist(for album: Album) -> Artist? {
        linkedArtists(for: album).first
    }
}

/// 随机时这首和下一首连着放(#335)的链环。单独成一个视图:只有它读那两份记录,
/// 改了连播只重画这一个小图标,不重画整张曲目表。
private struct AlbumShuffleLinkGlyph: View {
    @Environment(MusicLibrary.self) private var library
    let songID: String
    let nextSongID: String?

    var body: some View {
        if let nextSongID, library.isShuffleJoined(songID, to: nextSongID) {
            Image(systemName: "link")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("shuffle_link_joined_a11y"))
        }
    }
}
