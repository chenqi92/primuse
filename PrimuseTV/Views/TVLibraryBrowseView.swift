#if os(tvOS)
import SwiftUI
import PrimuseKit

enum TVDiscoveryText {
    static func string(_ key: String) -> String {
        NSLocalizedString(key, tableName: "HomeDiscovery", comment: "")
    }
}

struct TVBrowseDestination: Identifiable {
    let id: String
    let title: String
    // crash-pattern: allow song-id-collection-property 正打开的那一个流派、榜单或环境音的歌,只存 id,关掉这一页就放掉
    let songIDs: [String]
    /// 环境音那一份:每段单独循环着放,不给随机与串烧。
    var isAmbient = false
}

struct TVSongCollectionView: View {
    @Environment(TVStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let destination: TVBrowseDestination
    /// 开始播放时调用:播放页盖在这一页上,关掉后回到这里。
    var openPlayer: () -> Void = {}

    @FocusState private var focusedSongID: String?
    @State private var tapRead = TVTapRead()

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            HStack(alignment: .top, spacing: 50) {
                VStack(alignment: .leading, spacing: 24) {
                    Text(destination.title).tvFont(.pageTitle)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(PMString("ext.tv.songsCount", destination.songIDs.count))
                        .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                    TVPillButton(title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid) {
                        play(shuffled: false)
                    }
                    if !destination.isAmbient {
                        TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle") {
                            play(shuffled: true)
                        }
                        // 串烧要把每一首整首取出来,一个流派几万首时只取前面这一截。
                        TVMedleyButton(songIDs: Array(destination.songIDs.prefix(LibraryScale.maxMaterializedRows)),
                                       onStarted: finishPlayback)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 410, alignment: .leading)
                .focusSection()
                ScrollView {
                    TVPagedSongIDList(
                        songIDs: destination.songIDs,
                        spacing: 14,
                        playInList: { song in
                            play(shuffled: store.shuffleEnabled, startingAt: song.id)
                            return false
                        },
                        focusBinding: $focusedSongID
                    )
                        .padding(18)
                }
                .focusSection()
            }
            .padding(.horizontal, 80).padding(.vertical, 54)
            .foregroundStyle(TVColor.text)
        }
        .onExitCommand { dismiss() }
        .onDisappear { tapRead.cancel() }
    }

    private func play(shuffled: Bool, startingAt songID: String? = nil) {
        tapRead.play(destination.songIDs, in: store, shuffled: shuffled, startingAt: songID, started: finishPlayback)
    }

    /// 开播了:打开播放页,这一页留着。
    private func finishPlayback() { openPlayer() }
}

/// 流派墙。点开的那一组歌由资料库页挂出来(和艺人页一样)。
struct TVGenreBrowser: View {
    @Environment(TVStore.self) private var store
    /// 上次点开的那一格:首次渲染就覆盖到它,焦点才放得回去。
    var revealingGenreID: String? = nil
    /// 资料库网格的焦点绑定,每格的 id 见 `focusID(_:)`。
    var focusBinding: FocusState<String?>.Binding? = nil
    var onOpen: (TVBrowseDestination) -> Void = { _ in }

    static func focusID(_ genreID: String) -> String { "genre:" + genreID }

    /// 流派在主线程外取(两条整库聚合查询),取到之前显示上一次的内容;没有上一次时是进度条,不是「没有流派」。
    @State private var shelf = TVGenreShelfCache.shared.last
    /// 按了一格、歌还在读:又按了别的、离开这一页都作废。
    @State private var tapRead = TVTapRead()

    private struct LoadKey: Hashable {
        let genres: UInt64
        let readable: Bool
    }

    private var loadKey: LoadKey {
        let revisions = store.library.catalogHost?.revisions
        return LoadKey(genres: revisions?.genres ?? 0, readable: revisions?.isReadable ?? false)
    }

    var body: some View {
        Group {
            if let shelf {
                content(shelf)
            } else if store.library.catalogHost?.mirror.caughtUpCatalog == nil {
                TVEmptyState(icon: "guitars", title: String(localized: "tab_genres"))
                    .frame(minHeight: 400)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 400)
            }
        }
        .task(id: loadKey) {
            let library = store.library
            // 目录此刻答不了(还有没落盘的写入、读失败)时过一会儿再问,间隔逐次加倍到 4 秒;
            // 页面消失任务取消即停。只在第一次失败时记日志。
            var delay = Duration.milliseconds(500)
            var attempt = 0
            while !Task.isCancelled {
                let loaded = await TVGenreShelfCache.shared.refresh(
                    load: { try await library.loadCatalogGenres() },
                    preview: { store.song($0) },
                    logsFailure: attempt == 0
                )
                if loaded {
                    if let last = TVGenreShelfCache.shared.last { shelf = last }
                    break
                }
                attempt += 1
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(4))
            }
        }
        .onDisappear { tapRead.cancel() }
    }

    @ViewBuilder
    private func content(_ shelf: TVGenreShelf) -> some View {
        let genres = shelf.genres
        if genres.isEmpty {
            TVEmptyState(icon: "guitars", title: String(localized: "tab_genres"))
                .frame(minHeight: 400)
        } else {
            // 标签乱的曲库流派能上千个:分页渲染,焦点走到末尾附近再续。
            TVPagedGrid(
                genres,
                columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .top), count: 3),
                spacing: 26,
                revealing: revealingGenreID.flatMap { id in genres.firstIndex { $0.id == id } }
            ) { _, genre, focusChanged in
                let previewSongs = shelf.previews[genre.id] ?? []
                TVFocusButton(radius: 18, scale: 1.03, lift: 0, action: {
                    tapRead.start { await store.library.genreSongIDsOffTheMain(genre.id) } then: { ids in
                        // 读到空的(刚停用了源、刚删光)就停在这里,不打开一张空页。
                        if !ids.isEmpty { onOpen(TVBrowseDestination(id: genre.id, title: genre.name, songIDs: ids)) }
                    }
                }, onFocusChanged: focusChanged,
                   focusBinding: focusBinding, focusID: Self.focusID(genre.id)) { focused in
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 6) {
                            ForEach(previewSongs, id: \.id) { song in
                                TVBrowseSongArtwork(song: song, size: 76)
                            }
                        }
                        Text(genre.name).tvFont(.cardTitle).lineLimit(2, reservesSpace: true)
                        Text(PMString("ext.tv.songsCount", genre.songCount)).tvFont(.caption)
                            .foregroundStyle(TVColor.textMuted)
                    }
                    .padding(24).frame(maxWidth: .infinity, alignment: .leading)
                    .background(focused ? TVColor.surfaceStrong : TVColor.card)
                }
            }
            .foregroundStyle(TVColor.text)
        }
    }
}

struct TVFolderBrowser: View {
    @Environment(TVStore.self) private var store
    @State private var index: LibraryFolderIndex?
    @State private var path: [LibraryFolderNodeID]
    /// 最近一次「增量扫描此目录」:哪个文件夹、扫到哪一步了。
    @State private var rescan: TVFolderRescanState?
    /// 刚换了一层:按下的那一行随旧列表一起拿掉,焦点会落空(看不到描边,要再按一下方向键)。
    /// 进下一层落到第一行,退回上一层落到刚才进去的那个文件夹。放完清空。
    @State private var levelFocus: LevelFocus?
    /// 开始播放时调用,这时 `store.currentSongID` 就是开播的那一首。
    var openPlayer: () -> Void
    var onNavigation: () -> Void
    /// 把某一行(歌曲 id 或文件夹的滚动 id)滚进可见范围:资料库页的 `ScrollViewProxy`。
    var revealRow: (String) -> Void
    /// 停在哪一层记在这里:经典顶栏换页时资料库页整页移出视图树,回来还在这一层。
    var browseMemory: TVLibraryBrowseMemory?
    /// 资料库页的焦点绑定:歌曲行与「全部播放」的焦点 id 见下面几个常量。
    var focusBinding: FocusState<String?>.Binding?

    static let songFocusPrefix = "folderSong:"
    static let playAllFocusID = "folder.playAll"

    private enum LevelFocus: Equatable {
        case firstRow
        case node(LibraryFolderNodeID)
    }

    private static func nodeFocusID(_ id: LibraryFolderNodeID) -> String {
        "folderNode:\(id.sourceID)|\(id.kind)|\(id.normalizedRelativePath)"
    }

    init(
        openPlayer: @escaping () -> Void = {},
        onNavigation: @escaping () -> Void = {},
        revealRow: @escaping (String) -> Void = { _ in },
        browseMemory: TVLibraryBrowseMemory? = nil,
        focusBinding: FocusState<String?>.Binding? = nil
    ) {
        self.openPlayer = openPlayer
        self.onNavigation = onNavigation
        self.revealRow = revealRow
        self.browseMemory = browseMemory
        self.focusBinding = focusBinding
        _path = State(initialValue: browseMemory?.folderPath ?? [])
    }

    private var current: LibraryFolderNode? {
        path.last.flatMap { index?.node(withID: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let index {
                if let current {
                    HStack(spacing: 22) {
                        TVPillButton(title: String(localized: "tv_remote_back"), systemImage: "chevron.left") {
                            path.removeLast()
                        }
                        Text(currentTitle(current, index: index)).tvFont(.sectionTitle).lineLimit(2)
                        Spacer(minLength: 0)
                        TVPillButton(
                            title: PMString("ext.tv.home.playAll"), systemImage: "play.fill", style: .solid,
                            focusBinding: focusBinding, focusID: Self.playAllFocusID
                        ) {
                            let ids = LibraryFolderBrowsePolicy.trackOrderedSongIDs(
                                in: current.id, scope: .descendants, index: index, isVisible: store.isVisibleFolderSong
                            )
                            if store.playResolvedQueue(songIDs: ids, shuffled: false) { openPlayer() }
                        }
                        if let anchor = rescanAnchor(for: current, index: index) {
                            TVPillButton(title: String(localized: "folder_scan_incremental"),
                                         systemImage: "arrow.clockwise") {
                                startRescan(current.id, anchor: anchor)
                            }
                            .accessibilityIdentifier("tv.library.folder.rescan")
                        }
                    }
                    if let rescan, rescan.nodeID == current.id {
                        TVFolderRescanStatusLine(phase: rescan.phase)
                    }
                }
                let nodes = current.map { index.children(of: $0.id) } ?? index.sourceNodes
                TVPagedList(
                    nodes, alignment: .leading, spacing: 22,
                    revealing: levelFocusNodeIndex(in: nodes)
                ) { _, node, onFocusChanged in
                    TVFocusButton(radius: 14, scale: 1.02, lift: 0,
                                  action: { enter(node, index: index) },
                                  onFocusChanged: onFocusChanged,
                                  focusBinding: focusBinding,
                                  focusID: Self.nodeFocusID(node.id)) { focused in
                        HStack(spacing: 22) {
                            Image(systemName: node.kind == .source ? "server.rack" : "folder.fill")
                                .font(.system(size: 34)).foregroundStyle(TVColor.brand).frame(width: 50)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(Self.title(node)).tvFont(.cardTitle).lineLimit(2)
                                Text(String(format: TVDiscoveryText.string("folder_counts"), node.childNodeCount, node.descendantSongCount))
                                    .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                            }
                            Spacer(minLength: 12)
                            Image(systemName: "chevron.right").tvFont(.caption)
                        }
                        .padding(24).frame(maxWidth: .infinity, alignment: .leading)
                        .background(focused ? TVColor.surfaceStrong : TVColor.card)
                    }
                    // 滚动 id 与焦点 id 相同,退回上一层时先滚到它。
                    .id(Self.nodeFocusID(node.id))
                }
                // 每一层各自从第一页渲染起,退回上一层时 `revealing` 才对得上那一层。
                .id(path)
                if let current {
                    let ids = LibraryFolderBrowsePolicy.trackOrderedSongIDs(
                        in: current.id, scope: .direct, index: index, isVisible: store.isVisibleFolderSong
                    )
                    TVPagedSongIDList(
                        songIDs: ids, alignment: .leading, spacing: 22, action: openPlayer,
                        focusBinding: focusBinding, focusIDPrefix: Self.songFocusPrefix
                    )
                } else if nodes.isEmpty {
                    TVEmptyState(icon: "folder", title: TVDiscoveryText.string("no_folders"), subtitle: TVDiscoveryText.string("folders_hint"))
                        .frame(minHeight: 350)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 300)
            }
        }
        .foregroundStyle(TVColor.text)
        // 索引按目录建时,目录跟上内存(歌入了目录)、刚才读不了现在又能读了,也要再建一次。
        .task(id: "\(store.recommendationRevision)-\(store.library.catalogHost?.revisions.membership ?? 0)-\(store.library.readableCatalogReader != nil)") {
            let built = await store.makeFolderIndex(keeping: index)
            guard !Task.isCancelled else { return }
            index = built
            if path.contains(where: { built.node(withID: $0) == nil }) { path = [] }
        }
        .background {
            if let focusBinding, levelFocus != nil, let index {
                let target = levelFocusTarget(index: index)
                Color.clear.tvRestoresFocus(
                    to: target,
                    in: focusBinding,
                    reveal: {
                        guard let target else { return }
                        // 歌曲行的滚动 id 是歌曲 id 本身,文件夹行的就是焦点 id。
                        revealRow(target.hasPrefix(Self.songFocusPrefix)
                            ? String(target.dropFirst(Self.songFocusPrefix.count)) : target)
                    },
                    onSettled: { levelFocus = nil }
                )
            }
        }
        .onChange(of: path) { old, value in
            browseMemory?.folderPath = value
            levelFocus = value.count < old.count ? .node(old[value.count]) : .firstRow
            onNavigation()
        }
        .onExitCommand(perform: path.isEmpty ? nil : { path.removeLast() })
        #if DEBUG
        .task {
            // 截图用:TV_SCREEN=folderRescan 进第一个能重扫的源里的第一个文件夹并重扫它
            // (日志 `📂 TV folder rescan … result=completed`);TV_FOLDER_RESCAN=0 只进去不扫。
            guard TVDebugLaunch.screen == "folderRescan", !Self.didRunDebugRescan else { return }
            Self.didRunDebugRescan = true
            // 文件夹索引刚启动时可能还没有歌(只有源和扫描根),等到能走到一个有歌的文件夹。
            var target: (trail: [LibraryFolderNodeID], node: LibraryFolderNode, anchor: LibraryFolderRescanAnchor)?
            for _ in 0..<75 {
                if let index,
                   let source = index.sourceNodes.first(where: { store.canRescanFolder(sourceID: $0.id.sourceID) }) {
                    var trail: [LibraryFolderNodeID] = []
                    var node = source
                    while let child = index.children(of: node.id).first(where: { $0.kind == .scanRoot || $0.kind == .folder }) {
                        trail.append(child.id)
                        node = child
                        if child.kind == .folder { break }
                    }
                    if node.kind == .folder, let anchor = rescanAnchor(for: node, index: index) {
                        target = (trail, node, anchor)
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard let target else { return }
            path = target.trail
            plog("📂 TV folder rescan debug depth=\(target.trail.count) levels=\(target.anchor.levelsAbove)")
            guard ProcessInfo.processInfo.environment["TV_FOLDER_RESCAN"] != "0" else { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let node = target.node, anchor = target.anchor
            startRescan(node.id, anchor: anchor)
        }
        #endif
    }

    #if DEBUG
    @MainActor private static var didRunDebugRescan = false
    #endif

    /// 换了一层之后焦点要落到的那一行:退回来时是刚才进去的那个文件夹(源下面只有一个扫描根、
    /// 进去时跳过了一层的,落在那个源上),进去时是第一个子文件夹、没有就第一首歌、再没有就「全部播放」。
    private func levelFocusTarget(index: LibraryFolderIndex) -> String? {
        let nodes = current.map { index.children(of: $0.id) } ?? index.sourceNodes
        if case .node(let id) = levelFocus {
            if let node = nodes.first(where: { $0.id == id })
                ?? nodes.first(where: { $0.kind == .source && $0.id.sourceID == id.sourceID }) {
                return Self.nodeFocusID(node.id)
            }
        }
        if let first = nodes.first { return Self.nodeFocusID(first.id) }
        guard let current else { return nil }
        let songIDs = LibraryFolderBrowsePolicy.trackOrderedSongIDs(
            in: current.id, scope: .direct, index: index, isVisible: store.isVisibleFolderSong
        )
        return songIDs.first.map { Self.songFocusPrefix + $0 } ?? Self.playAllFocusID
    }

    /// 退回上一层时,刚才进去的那个文件夹在列表里排第几(排在第一页之后也要先渲染出来)。
    private func levelFocusNodeIndex(in nodes: [LibraryFolderNode]) -> Int? {
        guard case .node(let id) = levelFocus else { return nil }
        return nodes.firstIndex { $0.id == id }
    }

    /// 只有源里真实的目录(扫描根和它下面的文件夹)能单独重扫,而且电视得能自己列这个源的目录。
    private func rescanAnchor(for node: LibraryFolderNode, index: LibraryFolderIndex) -> LibraryFolderRescanAnchor? {
        guard store.canRescanFolder(sourceID: node.id.sourceID) else { return nil }
        return LibraryFolderRescanAnchor.make(for: node.id, in: index)
    }

    private func startRescan(_ nodeID: LibraryFolderNodeID, anchor: LibraryFolderRescanAnchor) {
        // 扫描器一次只扫一个源;正在扫的时候按钮不变灰(变灰会把焦点挤走),状态行照常显示进度。
        guard store.activeScanSourceID == nil, rescan?.phase != .running else { return }
        rescan = TVFolderRescanState(nodeID: nodeID, phase: .running)
        Task { @MainActor in
            switch await store.rescanFolder(sourceID: nodeID.sourceID, anchor: anchor) {
            case .completed: rescan = TVFolderRescanState(nodeID: nodeID, phase: .completed)
            case .failed(let message): rescan = TVFolderRescanState(nodeID: nodeID, phase: .failed(message))
            case .cancelled, .busy, .unavailable: rescan = nil
            }
        }
    }

    private func enter(_ node: LibraryFolderNode, index: LibraryFolderIndex) {
        let children = index.children(of: node.id)
        if node.kind == .source, children.count == 1, children[0].kind == .scanRoot {
            path.append(children[0].id)
        } else {
            path.append(node.id)
        }
    }

    private func currentTitle(_ node: LibraryFolderNode, index: LibraryFolderIndex) -> String {
        if node.kind == .scanRoot, node.displayName == nil,
           let source = index.sourceNodes.first(where: { $0.id.sourceID == node.id.sourceID }) {
            return Self.title(source)
        }
        return Self.title(node)
    }

    static func title(_ node: LibraryFolderNode) -> String {
        if let name = node.displayName, !name.isEmpty { return name }
        let key: String
        switch node.kind {
        case .uncategorized: key = "library_folder_uncategorized"
        case .other: key = "library_folder_other"
        case .librarySongs: key = "library_folder_apple_music_library_songs"
        case .notInPlaylist: key = "library_folder_apple_music_not_in_playlist"
        case .playlist: key = "library_folder_apple_music_unnamed_playlist"
        case .scanRoot, .folder, .source: key = "library_folder_scan_root"
        }
        return NSLocalizedString(key, comment: "")
    }
}

struct TVFolderRescanState: Equatable {
    enum Phase: Equatable {
        case running
        case completed
        case failed(String)
    }
    let nodeID: LibraryFolderNodeID
    let phase: Phase
}

/// 文件夹页顶部的一行重扫状态。扫描进度一秒变好几次,只在这一行里读,
/// 不让整个文件夹列表跟着重算。
private struct TVFolderRescanStatusLine: View {
    @Environment(TVStore.self) private var store
    let phase: TVFolderRescanState.Phase

    var body: some View {
        HStack(spacing: 14) {
            switch phase {
            case .running:
                ProgressView()
                Text(verbatim: String(localized: "scan_in_progress"))
                if store.scanner.indexed > 0 {
                    Text(verbatim: PMString("ext.tv.songsCount", store.scanner.indexed))
                        .monospacedDigit()
                }
            case .completed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(TVColor.brand)
                Text(verbatim: String(localized: "scan_complete"))
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(TVColor.warn)
                Text(verbatim: message).lineLimit(2)
            }
        }
        .tvFont(.caption)
        .foregroundStyle(TVColor.textMuted)
        .accessibilityElement(children: .combine)
    }
}

/// 排行。点开的那一组歌由资料库页挂出来,从播放页回来才能重开它。
struct TVRankingBrowser: View {
    @Environment(\.tvListeningHistory) private var listeningHistory
    @Environment(TVStore.self) private var store
    @State private var period = HomeListeningPeriod.all
    @State private var category = HomeListeningCategory.songs
    let onOpen: (TVBrowseDestination) -> Void
    let onCategoryChange: (HomeListeningCategory) -> Void

    init(period: HomeListeningPeriod = .all, category: HomeListeningCategory = .songs,
         onCategoryChange: @escaping (HomeListeningCategory) -> Void = { _ in },
         onOpen: @escaping (TVBrowseDestination) -> Void = { _ in }) {
        _period = State(initialValue: period)
        _category = State(initialValue: category)
        self.onCategoryChange = onCategoryChange
        self.onOpen = onOpen
    }

    @State private var ranks: [HomeListeningRank] = []
    @State private var historyRevision = 0

    /// 按文件夹排要读曲库:这会儿读不出来就先不排,能读了再排。
    private var canRank: Bool { category != .folders || store.library.readableCatalogReader != nil }

    private var rankingIdentity: String {
        "\(period.rawValue)#\(category.rawValue)#\(store.recommendationRevision)#\(historyRevision)#\(canRank)"
            + "#\(PlayHistoryStore.shared.resolutionRevision)#\(store.library.artistNameConfiguration.cacheSignature)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 14) {
                ForEach(HomeListeningPeriod.allCases, id: \.self) { value in
                    TVSelectionButton(title: NSLocalizedString("stats_range_" + value.rawValue, comment: ""), selected: value == period) { period = value }
                }
            }.focusSection()
            HStack(spacing: 14) {
                ForEach(HomeListeningCategory.allCases, id: \.self) { value in
                    TVSelectionButton(
                        title: value == .folders ? TVDiscoveryText.string("folders") : NSLocalizedString("stats_rank_" + value.rawValue, comment: ""),
                        selected: category == value
                    ) { category = value }
                }
            }.focusSection()
            if ranks.isEmpty {
                TVEmptyState(icon: "chart.bar", title: TVDiscoveryText.string("empty_ranking"), subtitle: TVDiscoveryText.string("ranking_hint"))
                    .frame(minHeight: 350)
            } else {
                TVPagedList(ranks, alignment: .leading, spacing: 24) { offset, rank, onFocusChanged in
                    let playable = rank.songGroups.compactMap { copies in
                        copies.first { store.library.visibleSong(id: $0)?.isPlayable == true }
                    }
                    TVFocusButton(radius: 14, scale: 1.02, lift: 0, action: {
                        // 同一首歌在几个源里各有一份时只列一份（库里还在的那份）。
                        onOpen(TVBrowseDestination(id: rank.id, title: rank.title,
                                                   songIDs: playable))
                    }, onFocusChanged: onFocusChanged) { focused in
                        HStack(spacing: 20) {
                            Text(String(offset + 1)).tvFont(.sectionTitle).monospacedDigit().frame(width: 50)
                                .foregroundStyle(offset < 3 ? TVColor.brand : TVColor.textMuted)
                            if let song = rank.artworkSongID.flatMap({ store.song($0) }) ?? rank.songGroups.flatMap({ $0 }).lazy.compactMap({ store.song($0) }).first {
                                TVBrowseSongArtwork(song: song, size: 74)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(rank.title).tvFont(.cardTitle).lineLimit(2)
                                Text(rank.subtitle).tvFont(.caption).foregroundStyle(TVColor.textMuted).lineLimit(1)
                            }
                            Spacer(minLength: 10)
                            Text(String(format: TVDiscoveryText.string("play_count"), rank.playCount))
                                .tvFont(.caption).foregroundStyle(TVColor.textMuted)
                            Image(systemName: "chevron.right").tvFont(.caption)
                        }.padding(22).background(focused ? TVColor.surfaceStrong : TVColor.card)
                    }
                    .disabled(playable.isEmpty)
                    .opacity(playable.isEmpty ? 0.5 : 1)
                }
            }
        }
        .foregroundStyle(TVColor.text)
        .onChange(of: period) { _, _ in ranks = [] }
        .onChange(of: category) { _, value in
            ranks = []
            onCategoryChange(value)
        }
        .task(id: rankingIdentity) {
            guard canRank else { return }
            let selectedPeriod = period
            let selectedCategory = category
            let folders = selectedCategory == .folders ? await store.makeFolderIndex() : nil
            let configuration = store.library.artistNameConfiguration
            guard let ledger = try? await listeningHistory.database() else { return }
            let result = try? await Task.detached(priority: .userInitiated) {
                try ledger.ranks(period: selectedPeriod, category: selectedCategory, limit: 200,
                                 configuration: configuration, folders: folders)
            }.value
            guard !Task.isCancelled, let result else { return }
            ranks = result
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseListeningStatsDidChange)) { _ in historyRevision &+= 1 }
    }
}

struct TVSelectionButton: View {
    let title: String
    let selected: Bool
    var action: () -> Void

    var body: some View {
        TVFocusButton(radius: 14, scale: 1.02, lift: 0, action: action) { focused in
            Text(title).tvFont(.caption, weight: .semibold).lineLimit(2)
                .padding(.horizontal, 24).frame(minHeight: 64)
                .foregroundStyle(selected ? TVColor.onBrand : TVColor.text)
                .background(selected ? TVColor.brand : (focused ? TVColor.surfaceStrong : TVColor.card))
        }
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

struct TVBrowseSongArtwork: View {
    @Environment(TVStore.self) private var store
    let song: TVSong
    let size: CGFloat

    var body: some View {
        let album = store.albumOf(song)
        TVArtworkView(coverKey: song.albumID, artist: song.artist, album: album?.title ?? "", songID: song.id,
                      coverRef: song.coverRef, tint: album?.tint ?? TVColor.brand, tint2: album?.tint2 ?? .black,
                      glyph: album?.glyph ?? "♪", size: size, radius: 10)
    }
}

extension TVStore {
    /// 文件夹页和资料库一样不列这台电视上移除的源(源记录还在、别的设备照常用)和电视放不了的类型:
    /// 它们的歌都藏着,列出来只剩一个没有歌、在这里又删不掉的源和扫描根目录。停用、删除的源由描述里的开关排除。
    ///
    /// 曲库这会儿读不出来(刚启动、刚从后台回来,或者读失败)时接着用 `shown`,也就是页面上已经列出来的那份;还没有才只列源和扫描根目录。
    /// 换成没有歌的一份,看着像歌全没了,还会从打开的文件夹里退出来。
    func makeFolderIndex(keeping shown: LibraryFolderIndex? = nil) async -> LibraryFolderIndex {
        let sources = sourcesStore.allSources
            .filter { !isRemovedOnThisTVOnly($0.id) && StreamResolverRegistry.tvSupportedTypes.contains($0.type) }
            .map { LibraryFolderSourceDescriptor(source: $0) }
        if let reader = library.readableCatalogReader {
            // 目录可读:按目录建(音乐,加上标成「其他」的文件夹里的),索引里每首歌只留行号,也不先按 id 物化整库。
            do {
                return try await reader.folderIndex { catalog, isCancelled in
                    try LibraryFolderIndexBuilder.build(
                        sources: sources,
                        catalog: LibraryFolderCatalogInput(
                            catalog: catalog, kinds: LibraryCatalogContentKind.folderKinds, ordersSpokenWordLikeShelf: false
                        ),
                        isCancelled: isCancelled
                    )
                }
            } catch is CancellationError {
                return shown ?? LibraryFolderIndexBuilder.build(sources: sources, songs: [])
            } catch {
                plog("⚠️ TV folder index from catalog failed: \(error)")
            }
        }
        // 目录不可读或读失败时只保留源和扫描根目录骨架，不在主线程物化整库歌曲。
        return shown ?? LibraryFolderIndexBuilder.build(sources: sources, songs: [])
    }
}
#endif
