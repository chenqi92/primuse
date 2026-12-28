import SwiftUI
import PrimuseKit

enum SearchRecommendationOriginPolicy {
    nonisolated static func intelligentIDs<ID: Hashable>(
        primary: [ID], recommended: [ID], isCurrentQuery: Bool
    ) -> Set<ID> {
        guard isCurrentQuery else { return [] }
        return Set(recommended).subtracting(primary)
    }
}

struct SearchRecommendationBadge: View {
    var body: some View {
        Label("library_recommendations_title", systemImage: "sparkles")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.1), in: Capsule())
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SearchArtworkRecommendationBadge: View {
    var iconOnly = false

    var body: some View {
        Group {
            if iconOnly {
                Image(systemName: "sparkles")
                    .frame(width: 12, height: 12)
                    .padding(4)
                    .accessibilityLabel(Text("library_recommendations_title"))
            } else {
                Label("library_recommendations_title", systemImage: "sparkles")
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(Color.accentColor)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5) }
        .lineLimit(1)
        .allowsHitTesting(false)
    }
}

extension View {
    func searchRecommendationOverlay(isRecommended: Bool, iconOnly: Bool = false, inset: CGFloat = 6) -> some View {
        overlay(alignment: .topTrailing) {
            if isRecommended {
                SearchArtworkRecommendationBadge(iconOnly: iconOnly)
                    .padding(inset)
            }
        }
    }
}

enum SearchResultActionTarget {
    case album(String)
    case artist(String)
    case collection(SearchCollectionResult)

    var moreMenuAccessibilityIdentifier: String {
        switch self {
        case .album(let id): "search.album.more.\(id)"
        case .artist(let id): "search.artist.more.\(id)"
        case .collection(let result): "search.collection.more.\(result.id)"
        }
    }

    @MainActor
    func songs(in library: MusicLibrary) -> [PrimuseKit.Song] {
        switch self {
        case .album(let id): library.albumSongs(id)
        case .artist(let id): library.artistSongs(id)
        case .collection(let result): result.songs(in: library)
        }
    }

    @MainActor
    func addToLiked(in library: MusicLibrary) {
        library.likeSongs(songs(in: library).map(\.id))
    }
}

/// 搜索行只保留索引快照和节点,打开详情或执行操作时才取整组 ID。
struct SearchFolderSelection: Hashable, Sendable {
    let index: LibraryFolderIndex
    let nodeID: LibraryFolderNodeID

    var count: Int { index.node(withID: nodeID)?.descendantSongCount ?? 0 }
    var songIDs: [String] { index.songIDs(in: nodeID, scope: .descendants) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.nodeID == rhs.nodeID && lhs.index === rhs.index
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(nodeID)
        hasher.combine(ObjectIdentifier(index))
    }

    func resolve() async -> [String] {
        await Task.detached(priority: .userInitiated) { songIDs }.value
    }
}

struct SearchCollectionResult: Identifiable, Hashable, Sendable {
    enum Target: Hashable, Sendable {
        case playlist(String)
        case smartPlaylist(String)
        case folder(LibraryFolderNodeID)
    }

    let target: Target
    let title: String
    let detail: String
    var folder: SearchFolderSelection?
    var folderSongIDs: [String] { folder?.songIDs ?? [] }
    var relatedConcept: String?
    /// 不是按名字、而是因为收着搜到的这首歌列出来的歌单：点开歌单时定位到这一首。
    var locatedSongID: String?

    var id: Target { target }
    var section: SearchResultSection {
        if case .folder = target { return .folders }
        return .playlists
    }
    var icon: String {
        switch target {
        case .playlist: "music.note.list"
        case .smartPlaylist: "sparkles"
        case .folder: "folder.fill"
        }
    }

    @MainActor
    func songs(in library: MusicLibrary) -> [PrimuseKit.Song] {
        switch target {
        case .playlist(let id): library.playlistSongs(id)
        case .smartPlaylist:
            songIDs(in: library).prefix(LibraryScale.maxMaterializedRows).compactMap { library.visibleSong(id: $0) }
        case .folder: folderSongIDs.compactMap { library.song(id: $0) }
        }
    }

    /// The songs as IDs. A folder result can be most of a large library, so
    /// the detail page keeps only these and resolves the rows it shows.
    @MainActor
    func songIDs(in library: MusicLibrary) -> [String] {
        switch target {
        case .playlist(let id): library.songIDs(forPlaylist: id)
        case .smartPlaylist:
            smartPlaylist(in: library)
                .map { SmartPlaylistEngine.currentMatchedSongIDs($0, in: library, history: PlayHistoryStore.shared) } ?? []
        case .folder: folderSongIDs
        }
    }

    /// 同 `songIDs(in:)`,在主线程外取:智能歌单命中得多时要重新扫一遍整库。nil:曲库此刻答不了。
    @MainActor
    func resolvedSongIDs(in library: MusicLibrary) async -> [String]? {
        switch target {
        case .playlist(let id): return await library.playlistMemberIDsOffTheMain(id)
        case .smartPlaylist:
            guard let smart = smartPlaylist(in: library) else { return [] }
            return await SmartPlaylistEngine.matchedSongIDsReportingFailure(smart, in: library, history: .shared)
        case .folder: return await folder?.resolve() ?? []
        }
    }

    @MainActor
    func smartPlaylist(in library: MusicLibrary) -> SmartPlaylist? {
        guard case .smartPlaylist(let id) = target else { return nil }
        return library.smartPlaylists.first { $0.id == id }
    }

    /// 结果行上写的首数。只用数好的数,不为它把整张歌单的歌取出来。
    @MainActor
    func songCount(in library: MusicLibrary) -> Int {
        switch target {
        case .playlist(let id): library.playlistCountForDisplay(id)
        case .smartPlaylist:
            smartPlaylist(in: library).flatMap { SmartPlaylistEngine.summary($0, in: library, history: .shared)?.count } ?? 0
        case .folder: folder?.count ?? 0
        }
    }
}

enum SearchCatalogTextPolicy {
    nonisolated static func matches(_ text: String, query: String) -> Bool {
        let query = ListeningSpaceSearchPolicy.normalized(query)
        guard !query.isEmpty else { return false }
        let text = ListeningSpaceSearchPolicy.normalized(text)
        if text.contains(query) { return true }
        let words = query.split(separator: " ")
        return words.count > 1 && words.allSatisfy { text.contains($0) }
    }

    nonisolated static func collections(
        query: String,
        playlists: [Playlist],
        smartPlaylists: [SmartPlaylist],
        folderIndex: LibraryFolderIndex?,
        limit: Int = 60
    ) -> [SearchCollectionResult] {
        let normalized = ListeningSpaceSearchPolicy.normalized(query)
        guard limit > 0, !normalized.isEmpty else { return [] }
        let words = normalized.split(separator: " ")
        var best: [(result: SearchCollectionResult, exact: Bool)] = []
        // 同名时保留遍历先后,只维护最终可能显示的前 limit 条。
        func consider(_ title: String, _ make: () -> SearchCollectionResult) {
            let text = ListeningSpaceSearchPolicy.normalized(title)
            guard text.contains(normalized) || (words.count > 1 && words.allSatisfy({ text.contains($0) })) else { return }
            let exact = text == normalized
            var lower = 0
            var upper = best.count
            while lower < upper {
                let middle = (lower + upper) / 2
                let other = best[middle]
                let precedes = exact != other.exact ? exact : title.localizedStandardCompare(other.result.title) == .orderedAscending
                if precedes { upper = middle } else { lower = middle + 1 }
            }
            guard lower < limit else { return }
            if best.count == limit { best.removeLast() }
            best.insert((make(), exact), at: lower)
        }
        for playlist in playlists where !playlist.isDeleted {
            guard !Task.isCancelled else { return [] }
            consider(playlist.name) { SearchCollectionResult(target: .playlist(playlist.id), title: playlist.name, detail: "") }
        }
        for playlist in smartPlaylists where !playlist.isDeleted {
            guard !Task.isCancelled else { return [] }
            consider(playlist.name) { SearchCollectionResult(target: .smartPlaylist(playlist.id), title: playlist.name, detail: "") }
        }
        guard let index = folderIndex else { return best.map(\.result) }
        for source in index.sourceNodeIDs.reversed() {
            for id in index.subtreeIDs(of: source) {
                guard !Task.isCancelled else { return [] }
                guard let node = index.node(withID: id), node.descendantSongCount > 0 else { continue }
                guard node.kind == .folder || node.kind == .scanRoot, let name = node.displayName else { continue }
                consider(name) {
                    var ancestors: [String] = []
                    var parentID = node.parentID
                    while let id = parentID, let parent = index.node(withID: id) {
                        if let name = parent.displayName { ancestors.append(name) }
                        parentID = parent.parentID
                    }
                    return SearchCollectionResult(
                        target: .folder(node.id), title: name,
                        detail: ancestors.reversed().joined(separator: " › "),
                        folder: SearchFolderSelection(index: index, nodeID: node.id)
                    )
                }
            }
        }
        return best.map(\.result)
    }
}

/// 搜索结果「歌单」一块里收着搜到的歌的那几张（规则见 `SearchPlaylistMembershipPolicy`）。
/// 只取「歌曲」一块排在最前的几首；歌单成员在主线程外逐张找，主线程上只把找到的几张再核对一遍。
enum SearchPlaylistMembershipLookup {
    @MainActor
    static func results(
        enabled: Bool,
        matches: [LibrarySearchResult],
        library: MusicLibrary,
        excluding named: [SearchCollectionResult]
    ) async -> [SearchCollectionResult] {
        let songs = Array(matches.lazy.filter { $0.matchKind == .metadata }.map(\.song)
            .prefix(SearchPlaylistMembershipPolicy.maximumSongs))
        guard enabled, !songs.isEmpty else { return [] }
        // 藏起来的歌单(#589)不在搜索结果里列。
        let playlists = PlaylistHiddenState.shared.visible(library.playlists).filter { !$0.isDeleted }
        let members = library.playlistSongIDs
        let candidates = playlists.compactMap { playlist -> SearchPlaylistMembershipPolicy.Candidate? in
            guard let ids = members[playlist.id], !ids.isEmpty else { return nil }
            return .init(playlistID: playlist.id, memberIDs: ids)
        }
        let excluded = Set(named.compactMap { result -> String? in
            if case .playlist(let id) = result.target { return id }
            return nil
        })
        let songIDs = songs.map(\.id)
        let worker = Task.detached(priority: .utility) {
            SearchPlaylistMembershipPolicy.hits(
                songIDs: songIDs, candidates: candidates, excludingPlaylistIDs: excluded,
                isCancelled: { Task.isCancelled }
            )
        }
        let hits = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return [] }
        let titles = Dictionary(songs.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        return hits.compactMap { hit in
            // 成员里藏起来的（服务器歌单在本机移掉的）不算：歌单页里看不到它，也就定位不到。
            guard let playlist = library.playlist(id: hit.playlistID),
                  library.songIDs(forPlaylist: hit.playlistID).contains(hit.songID) else { return nil }
            return SearchCollectionResult(
                target: .playlist(playlist.id), title: playlist.name,
                detail: String(format: String(localized: "search_playlist_contains_song_format"), titles[hit.songID] ?? ""),
                locatedSongID: hit.songID
            )
        }
    }
}

/// 搜索结果里点开的歌单、文件夹。普通歌单进歌单页本身（因为收着搜到的歌列出来的，定位到那一首并闪一下）；
/// 智能歌单、文件夹，以及这张歌单已经不在了时，照旧是按结果列出歌的那一页。
struct SearchCollectionDestinationView: View {
    let result: SearchCollectionResult
    var onMacInlineBack: (() -> Void)? = nil
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        if case .playlist(let id) = result.target, let playlist = library.playlist(id: id) {
            PlaylistDetailView(playlist: playlist, initialLocationID: result.locatedSongID, onMacInlineBack: onMacInlineBack)
                .navigationPopHitTestShield(.playlist, id: playlist.id)
        } else {
            SearchCollectionDetailView(result: result, onMacInlineBack: onMacInlineBack)
        }
    }
}

enum SearchPlaybackSelectionPolicy {
    @MainActor
    static func currentSong(for result: PrimuseKit.Song, in library: MusicLibrary) -> PrimuseKit.Song? {
        guard let current = library.song(id: result.id), current.isPlayable else { return nil }
        return current
    }
}

struct SearchFolderSnapshotKey: Equatable {
    let collectionRevision: Int
    let hierarchyRevision: Int
    let sources: [LibraryFolderSourceDescriptor]
    /// 按目录建时目录的修订号;目录不可读时为 0。
    var catalogRevision: Int64 = 0
}

struct SearchFolderProviderInput: Sendable {
    let descriptor: LibraryFolderSourceDescriptor
    let items: SourceSyncIndex
    let rootNames: [String: String]
    let usesIndexedRoots: Bool

    nonisolated func resolvedDescriptor() -> LibraryFolderSourceDescriptor {
        guard !items.isEmpty else { return descriptor }
        let indexedRoots = items.values.filter { $0.isDirectory && $0.parentPath == nil }
            .sorted { $0.path < $1.path }
        let paths = usesIndexedRoots && !indexedRoots.isEmpty
            ? indexedRoots.map(\.path) : descriptor.scanRoots
        return descriptor.withProviderHierarchy(LibraryFolderProviderHierarchy(
            roots: paths.map { path in
                LibraryFolderProviderRootDescriptor(
                    path: path,
                    displayName: indexedRoots.first { $0.path == path }?.displayName
                        ?? rootNames[path]
                        ?? (descriptor.pathSemantics == .hierarchical && path != "/"
                            ? (path as NSString).lastPathComponent : nil)
                )
            },
            items: items.values.map {
                LibraryFolderProviderItemDescriptor(
                    path: $0.path, displayName: $0.displayName,
                    parentPath: $0.parentPath, isDirectory: $0.isDirectory
                )
            }
        ))
    }
}

struct SearchCollectionDetailView: View {
    let result: SearchCollectionResult
    var onMacInlineBack: (() -> Void)? = nil
    var initialLocation: SongLibraryLocationRequest? = nil
    var folderModel: HomeDiscoveryModel? = nil
    @Environment(MusicLibrary.self) private var library
    @Environment(AudioPlayerService.self) private var player
    @Environment(SourcesStore.self) private var sourcesStore
    @Environment(MetadataBackfillService.self) private var backfill

    /// Resolved once per result. A `List` of a folder holding most of a large
    /// library made SwiftUI register every row up front — seconds on the main
    /// thread — so the page keeps IDs and a lazy stack resolves what it shows.
    @State private var songIDs: [String] = [] // crash-pattern: allow song-id-collection-property bounded song IDs of the single opened search collection
    /// 模型不在内存里时按页从曲库目录物化的行(6c 单元 4 U9b)。
    @State private var pagedRows = SearchCollectionRows()
    @State private var songLocation = SongListLocation()
    @State private var consumedInitialLocationID: UUID?
    @State private var folderLocationDestination: FolderSongLocationRequest?

    var body: some View {
        let ids = songIDs
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                #if os(macOS)
                macHeader(songCount: ids.count)
                #endif
                Button {
                    Task { await player.play(queueIDs: ids) }
                } label: {
                    Label("play_all", systemImage: "play.fill")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(ids.isEmpty)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Divider().padding(.leading, 20)
                ForEach(EnumeratedRows(ids), id: \.element) { index, songID in
                    // 定位的滚动目标挂在每行最外层:懒加载还没建出来的行也找得到。
                    // 那一页还在取时占一行的位;取完了已删、不可见的歌不占位。
                    VStack(spacing: 0) {
                        if let song = pagedRows.song(at: index, id: songID, library: library) {
                            SongRowView(song: song, isPlaying: player.currentSong?.id == song.id,
                                        trackNumber: index + 1, largestTrackNumber: ids.count,
                                        context: SongRowView.context(for: song, sourcesStore: sourcesStore, backfill: backfill))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    guard let index = ids.firstIndex(of: songID) else { return }
                                    Task { await player.play(queueIDs: ids, startingAt: index, playableOnly: false, startsAtChosenSong: true) }
                                }
                            Divider().padding(.leading, 66)
                        } else if pagedRows.isLoading(at: index) {
                            Color.clear
                                .frame(height: 60)
                                .accessibilityHidden(true)
                            Divider().padding(.leading, 66)
                        }
                    }
                    .songLocationRow(songID)
                    .onAppear { pagedRows.prefetch(visibleRange: index..<(index + 1)) }
                }
            }
        }
        .task(id: result.id) {
            guard let ids = await library.untilTheCatalogAnswers({ await result.resolvedSongIDs(in: library) }) else { return }
            songIDs = ids
            if let initialLocation, consumedInitialLocationID != initialLocation.id {
                consumedInitialLocationID = initialLocation.id
                songLocation.locate(initialLocation.songID)
            }
        }
        .task(id: SearchCollectionRowsKey(ids: songIDs, released: library.catalogHost?.revisions.isReadable == true)) {
            await pagedRows.refresh(ids: songIDs, library: library)
        }
        .songLocationReader(songLocation, revision: songIDs)
        .onDisappear {
            songLocation.cancel()
            pagedRows.stop()
        }
        #if os(iOS)
        .navigationTitle(result.title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { locateCurrentButton }
        }
        .navigationDestination(item: $folderLocationDestination) { destination in
            if let folderModel {
                HomeFolderBrowser(nodeID: destination.nodeID, initialLocation: destination.song)
                    .environment(folderModel)
            }
        }
        .minimalNavigationDetail()
        .librarySearchContext {
            LibrarySearchScope(title: result.title, songIDs: Set(ids),
                               kind: result.section == .folders ? .folder : .playlist,
                               detail: result.detail)
        }
        #endif
        .playlistHiddenProtection(reference: hiddenReference, onMacInlineBack: onMacInlineBack)
    }

    private var hiddenReference: String? {
        switch result.target {
        case .playlist(let id):
            MusicLibrary.isSystemPlaylist(id) ? nil : PlaylistGrouping.reference(id: id)
        case .smartPlaylist(let id):
            PlaylistGrouping.reference(id: id, smart: true)
        case .folder:
            nil
        }
    }

    private var locateCurrentButton: some View {
        LocateCurrentSongButton(player: player, library: library, contains: { songID in
            songIDs.contains(songID) || folderModel?.index?.nodeID(containingSongID: songID) != nil
        }) { songID, _ in
            if songIDs.contains(songID) {
                songLocation.locate(songID)
            } else if let index = folderModel?.index,
                      let nodeID = LibraryFolderBrowsePolicy.displayedNodeID(containingSongID: songID, in: index) {
                folderLocationDestination = FolderSongLocationRequest(
                    nodeID: nodeID, song: SongLibraryLocationRequest(songID: songID)
                )
            }
        }
    }

    #if os(macOS)
    /// Mac 的窗口工具栏是隐藏的, 导航标题和系统返回键都看不到, 页内自己摆。
    private func macHeader(songCount: Int) -> some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(result.section.title)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textMuted)
                Text(verbatim: result.title)
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(PMColor.text)
                    .lineLimit(2)
                // id 还没载入时不写「0 首」, 免得进页先闪一下。
                Text(verbatim: [result.detail, songCount > 0 ? "\(songCount) \(String(localized: "songs_count"))" : ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 12))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }
            Spacer(minLength: 16)
            locateCurrentButton
            if let onMacInlineBack {
                MacNavigationBackButton(
                    accessibilityIdentifier: "searchCollectionInlineBack",
                    action: onMacInlineBack
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 8)
    }
    #endif
}
