import SwiftUI
import PrimuseKit

enum HomeRecentlyAddedSongsMetrics {
    static let tileHeight: CGFloat = 60
}

/// 首页「最近添加的歌曲」:按入库先后列最近加进来的歌。点一首从它开始往后放,
/// 标题旁的播放键从最新的一首放起(长按可以随机放),和「最近添加」专辑那一块一样一键收听。
/// 排布(列表、横排、网格)、横排行数与首数在界面编辑里调。
struct HomeRecentlyAddedSongsSection<Trailing: View>: View {
    /// 区块里摆出来的那几首。
    let songs: [Song] // crash-pattern: allow library-array-property bounded displayed recently added songs on Home
    /// 播放键和点歌时排进队列的歌:比摆出来的多,按入库先后,最新的在前。
    let queue: [Song] // crash-pattern: allow library-array-property bounded top 60 recently added songs for Home playback
    let style: HomeSectionLayoutStyle
    var rows = 2
    /// 没单独调过条目数:网格在宽画布上补满最后一行,从 `queue` 里接着取。
    var fillsLastRow = false
    var usesPadMetrics = false
    /// 界面编辑里只看版面,不响应点击。
    var isInteractive = true
    @ViewBuilder let trailing: () -> Trailing

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        VStack(alignment: .leading, spacing: style == .grid ? 14 : 10) {
            header
                .padding(.horizontal, 20)
            content
        }
        .allowsHitTesting(isInteractive)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("home_section_recently_added_songs")
                .font(.title3)
                .fontWeight(.bold)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Button { play(from: nil, shuffled: false) } label: {
                Label("home_play_recently_added", systemImage: "play.fill")
                    .labelStyle(.iconOnly)
                    .font(.subheadline.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .disabled(playableQueue.isEmpty)
            .contextMenu {
                Button("play", systemImage: "play.fill") { play(from: nil, shuffled: false) }
                Button("shuffle", systemImage: "shuffle") { play(from: nil, shuffled: true) }
            }
            .accessibilityIdentifier("home.recentSongs.play")
            trailing()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch style {
        case .carousel: carousel
        case .list: list
        case .grid: grid
        }
    }

    // MARK: - 横排

    private var carousel: some View {
        let rowCount = max(1, min(rows, songs.count))
        let width: CGFloat = usesPadMetrics ? 300 : 250
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(
                rows: Array(repeating: GridItem(.fixed(HomeRecentlyAddedSongsMetrics.tileHeight), spacing: 10, alignment: .top), count: rowCount),
                spacing: 10
            ) {
                ForEach(songs) { song in
                    PMScrollingButton { play(from: song) } label: {
                        tile(song)
                            .frame(width: width, height: HomeRecentlyAddedSongsMetrics.tileHeight)
                    }
                    .contextMenu { songMenu(song) }
                }
            }
            .padding(.horizontal, 20)
        }
        .pmStopsAtVerticalBar()
        .accessibilityIdentifier("home.recentSongs.carousel")
    }

    private func tile(_ song: Song) -> some View {
        HStack(spacing: 10) {
            artwork(song, size: 48, cornerRadius: 8)
            titles(song)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 6)
        .frame(maxHeight: .infinity)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 列表

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                PMScrollingButton { play(from: song) } label: { listRow(song) }
                    .contextMenu { songMenu(song) }
                if index < songs.count - 1 {
                    Divider().padding(.leading, 60)
                }
            }
        }
        .padding(.horizontal, 20)
        .accessibilityIdentifier("home.recentSongs.list")
    }

    private func listRow(_ song: Song) -> some View {
        HStack(spacing: 12) {
            artwork(song, size: 48, cornerRadius: 8)
            titles(song)
            Spacer(minLength: 8)
            Text(song.dateAdded, format: .relative(presentation: .named))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    // MARK: - 网格

    private var grid: some View {
        HomeSectionGrid(
            section: .recentlyAddedSongs, items: queue, chosenCount: fillsLastRow ? nil : songs.count,
            baseCount: songs.count, rowSpacing: 18, alignment: .leading
        ) { song, _ in
            PMScrollingButton { play(from: song) } label: { gridCard(song) }
                .contextMenu { songMenu(song) }
        }
        .padding(.horizontal, 20)
        // iPhone Duo 竖栏:最右一列封面伸进竖栏,系统的玻璃胶囊浮在上面。
        .pmCoversExtendUnderVerticalBar()
        .accessibilityIdentifier("home.recentSongs.grid")
    }

    private func gridCard(_ song: Song) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    CachedArtworkView(
                        coverRef: song.coverArtFileName,
                        songID: song.id,
                        size: 240,
                        cornerRadius: 0,
                        sourceID: song.sourceID,
                        filePath: song.filePath,
                        fileFormat: song.fileFormat,
                        fillsProposedSize: true
                    )
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                }
            Text(song.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.top, 6)
            Text(artistName(song))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.top, 1)
        }
        .contentShape(Rectangle())
    }

    // MARK: - 零件

    private func artwork(_ song: Song, size: CGFloat, cornerRadius: CGFloat) -> some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: size,
            cornerRadius: cornerRadius,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat
        )
    }

    private func titles(_ song: Song) -> some View {
        let isCurrent = player.currentSong?.id == song.id
        return VStack(alignment: .leading, spacing: 2) {
            Text(song.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .lineLimit(1)
            Text(artistName(song))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func artistName(_ song: Song) -> String {
        library.artistDisplayName(for: song) ?? String(localized: "unknown_artist")
    }

    @ViewBuilder
    private func songMenu(_ song: Song) -> some View {
        Button("play", systemImage: "play.fill") { play(from: song) }
            .disabled(!song.isPlayable)
        Button("insert_next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            player.insertNextInQueue([song])
        }
        .disabled(!song.isPlayable)
        Button("add_to_queue", systemImage: "text.badge.plus") {
            player.appendToQueue([song])
        }
        .disabled(!song.isPlayable)
    }

    private var cardSurface: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    // MARK: - 播放

    private var playableQueue: [Song] {
        queue.filter(\.isPlayable)
    }

    /// 不传歌就从最新的一首放起;点了某一首就按身份在能放的那些里找它,找不到(刚被删、不可播)就不放,
    /// 不从别的歌放起。
    private func play(from song: Song?, shuffled: Bool = false) {
        let songs = playableQueue
        guard !songs.isEmpty else { return }
        if shuffled {
            player.shuffleEnabled = true
            let order = player.shufflePlayOrder(songs)
            Task { await player.play(queue: order, startingAt: 0) }
            return
        }
        var index = 0
        if let song {
            guard let found = songs.firstIndex(where: { $0.id == song.id }) else { return }
            index = found
        }
        player.shuffleEnabled = false
        Task { await player.play(queue: songs, startingAt: index, startsAtChosenSong: song != nil) }
    }
}

extension HomeRecentlyAddedSongsSection where Trailing == EmptyView {
    init(
        songs: [Song],
        queue: [Song],
        style: HomeSectionLayoutStyle,
        rows: Int = 2,
        fillsLastRow: Bool = false,
        usesPadMetrics: Bool = false,
        isInteractive: Bool = true
    ) {
        self.init(
            songs: songs,
            queue: queue,
            style: style,
            rows: rows,
            fillsLastRow: fillsLastRow,
            usesPadMetrics: usesPadMetrics,
            isInteractive: isInteractive,
            trailing: { EmptyView() }
        )
    }
}

/// 首页「最近添加的歌曲」推进来的「全部」页:从曲库目录按入库时间降序分页物化,支持页内查找、全部播放与随机播放。
struct HomeRecentlyAddedSongsView: View {
    static let catalogScope: LibrarySongScope = .visibleMusic

    static let limits = [50, 100, 500, 0]
    @AppStorage("primuse.home.recentlyAddedSongs.limit") private var limit = 0

    static func listQuery(searchText: String = "", limit: Int = 0) -> LibrarySongListQuery {
        let limited = limit > 0 && limits.contains(limit)
        return LibrarySongListQuery(
            limited ? .newest(limit, catalogScope) : .sorted(.dateAdded, catalogScope),
            find: LibraryFindPolicy.query(searchText)
        )
    }

    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MetadataBackfillService.self) private var backfill
    @Environment(\.songRowStyle) private var rowStyle
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    #if os(macOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    @State private var list: LibraryListModel<LibrarySongListQuery>?
    @State private var sharedSong: Song?
    @State private var searchText = ""
    @State private var appliedSearchText = ""

    private struct ListKey: Equatable {
        let isReadable: Bool
        let find: LibraryFindPolicy.Query?
        let limit: Int
    }

    private var matchingList: LibraryListModel<LibrarySongListQuery>? {
        let expected = Self.listQuery(searchText: appliedSearchText, limit: limit)
        guard let list, list.query.content == expected.content, list.query.find == expected.find else { return nil }
        return list
    }

    private var listKey: ListKey {
        ListKey(
            isReadable: library.catalogHost?.revisions.isReadable == true,
            find: LibraryFindPolicy.query(appliedSearchText), limit: limit
        )
    }

    var body: some View {
        ScrollView {
            if let list = matchingList {
                if list.isLoading, list.count == 0 {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 200)
                } else if list.lastError != nil, list.count == 0 {
                    LibraryReadFailedView {
                        Task { await list.reload() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else if list.count == 0 {
                    if LibraryFindPolicy.query(appliedSearchText) != nil {
                        ContentUnavailableView.search(text: appliedSearchText)
                    } else {
                        EmptyStateView(
                            titleKey: "no_songs",
                            descriptionKey: "no_songs_desc",
                            systemImage: "music.note"
                        )
                    }
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(0..<list.count, id: \.self) { position in
                            rowSlot(position: position, list: list)
                                .id(position)
                        }
                    }
                    #if os(macOS)
                    .background(PMColor.bgElev, in: RoundedRectangle(cornerRadius: 8))
                    .padding(24)
                    #endif
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .songRowColumnsContainer()
        #if os(iOS)
        .navigationTitle("home_section_recently_added_songs")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.immediately)
        .searchable(text: $searchText, prompt: Text("filter_songs_placeholder"))
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                playbackButtons(titled: verticalBarEdge != nil)
            }
        }
        #else
        .navigationBarBackButtonHidden(true)
        .safeAreaInset(edge: .top, spacing: 0) { macHeader }
        #endif
        .task(id: searchText) {
            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            appliedSearchText = searchText
        }
        .task(id: listKey) {
            await reloadList(for: listKey)
        }
        // 点进专辑、换到别的标签页时列表留着,只停下来:回来还在原处,离开期间曲库变了才在后台重读。
        .onAppear { list?.resumeFromPark() }
        .onDisappear { list?.deactivate() }
        // 列表刷新或回收原歌曲行时，保留分享页和它打开的系统面板。
        .sheet(item: $sharedSong) { song in
            SongShareSheet(song: song)
        }
        .accessibilityIdentifier("home.recentSongs.all")
    }

    @ViewBuilder
    private func rowSlot(
        position: Int,
        list: LibraryListModel<LibrarySongListQuery>
    ) -> some View {
        VStack(spacing: 0) {
            if let song = list.item(at: position) {
                SongRowView(
                    song: song,
                    isPlaying: player.currentSong?.id == song.id,
                    trackNumber: position + 1,
                    largestTrackNumber: list.count,
                    shareSelection: $sharedSong,
                    context: SongRowView.context(
                        for: song,
                        sourcesStore: sourcesStore,
                        backfill: backfill
                    )
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .onTapGesture { playSong(song) }
                .accessibilityIdentifier("home.recentSongs.all.row.\(song.id)")
            } else {
                placeholderRow
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }

            if position < list.count - 1 {
                Divider()
                    .padding(.leading, rowStyle.separatorLeadingInset)
                    .accessibilityHidden(true)
            }
        }
    }

    private var placeholderRow: some View {
        HStack(spacing: rowStyle.artworkSpacing) {
            RoundedRectangle(cornerRadius: rowStyle.artworkCornerRadius)
                .fill(Color.secondary.opacity(0.12))
                .frame(width: rowStyle.artworkSize, height: rowStyle.artworkSize)
            VStack(alignment: .leading, spacing: rowStyle.textSpacing) {
                Text(verbatim: "Song title placeholder")
                    .font(rowStyle.titleFont)
                Text(verbatim: "Artist placeholder")
                    .font(rowStyle.subtitleFont)
            }
            .redacted(reason: .placeholder)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func playbackButtons(titled: Bool) -> some View {
        let count = matchingList?.count ?? 0
        Menu {
            Picker("smart_limit", selection: $limit) {
                ForEach(Self.limits, id: \.self) { value in
                    if value == 0 { Text("smart_limit_placeholder").tag(value) }
                    else { Text(value.formatted()).tag(value) }
                }
            }
        } label: {
            if limit > 0 {
                Label(limit.formatted(), systemImage: "line.3.horizontal.decrease.circle.fill")
                    .labelStyle(.titleAndIcon)
            } else {
                PMToolbarItemLabel("smart_limit", systemImage: "line.3.horizontal.decrease.circle", titled: titled)
            }
        }
        .accessibilityLabel(Text("smart_limit"))
        .accessibilityValue(limit == 0 ? Text("smart_limit_placeholder") : Text(limit.formatted()))
        .accessibilityIdentifier("home.recentSongs.all.limit")

        Button { playAll(shuffled: true) } label: {
            PMToolbarItemLabel("shuffle", systemImage: "shuffle", titled: titled)
        }
        .disabled(count < 2)
        .accessibilityLabel(Text("shuffle"))
        .accessibilityIdentifier("home.recentSongs.all.shuffle")

        Button { playAll(shuffled: false) } label: {
            PMToolbarItemLabel("play_all", systemImage: "play.fill", titled: titled)
        }
        .disabled(count == 0)
        .accessibilityLabel(Text("play_all"))
        .accessibilityIdentifier("home.recentSongs.all.playAll")
    }

    #if os(macOS)
    private var macHeader: some View {
        HStack(alignment: .center, spacing: 14) {
            Text("home_section_recently_added_songs")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(PMColor.text)
                .lineLimit(1)
            Spacer(minLength: 16)
            TextField("filter_songs_placeholder", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)
            playbackButtons(titled: false)
            MacNavigationBackButton(accessibilityIdentifier: "home.recentSongs.all.back") {
                dismiss()
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 8)
        .background(PMColor.bg)
    }
    #endif

    private func reloadList(for key: ListKey) async {
        guard key.isReadable, let host = library.catalogHost else {
            list?.deactivate()
            list = nil
            return
        }
        let query = Self.listQuery(searchText: appliedSearchText, limit: key.limit)
        if let current = list, current.query.content == query.content, current.query.find == query.find {
            return
        }
        let next = LibraryListModel(
            query: query,
            reader: host.reader,
            revisions: host.revisions
        )
        await next.reload()
        guard !Task.isCancelled else {
            next.deactivate()
            return
        }
        next.activate(initialReload: false)
        list?.deactivate()
        list = next
    }

    private func withOrderedSongIDs(_ body: @escaping @MainActor ([String]) -> Void) {
        guard let list = matchingList, let reader = library.catalogHost?.reader else {
            LibraryReadFailureNotice.show()
            return
        }
        var rowids = ContiguousArray<Int32>()
        rowids.reserveCapacity(list.count)
        for index in 0..<list.count {
            if let rowid = list.rowid(at: index) { rowids.append(rowid) }
        }
        Task { @MainActor in
            let ids = try? await reader.songIDs(rowids: rowids, scope: Self.catalogScope)
            guard matchingList === list else { return }
            LibraryReadFailureNotice.deliver(ids, body)
        }
    }

    private func playAll(shuffled: Bool) {
        withOrderedSongIDs { ids in
            player.shuffleEnabled = shuffled
            Task { await player.play(queueIDs: ids, order: shuffled ? .shuffled : .asGiven) }
        }
    }

    private func playSong(_ song: Song) {
        guard song.isPlayable else { return }
        withOrderedSongIDs { ids in
            guard let index = ids.firstIndex(of: song.id) else { return }
            SiriMediaInteractionDonor.donate(song: song)
            Task {
                await player.play(
                    queueIDs: ids,
                    startingAt: index,
                    order: .rotatedToStart,
                    playableOnly: false
                )
            }
        }
    }
}
