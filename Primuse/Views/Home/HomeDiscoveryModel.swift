import SwiftUI
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

enum HomeDiscoveryText {
    static func string(_ key: String) -> String {
        NSLocalizedString(key, tableName: "HomeDiscovery", bundle: .main, comment: "")
    }

    static func folderTitle(_ node: LibraryFolderNode) -> String {
        if let name = node.displayName, !name.isEmpty { return name }
        let key: String
        switch node.kind {
        case .source: key = "source_label"
        case .scanRoot, .folder: key = "library_folder_scan_root"
        case .librarySongs: key = "library_folder_apple_music_library_songs"
        case .playlist: key = "library_folder_apple_music_unnamed_playlist"
        case .notInPlaylist: key = "library_folder_apple_music_not_in_playlist"
        case .uncategorized: key = "library_folder_uncategorized"
        case .other: key = "library_folder_other"
        }
        return NSLocalizedString(key, comment: "")
    }
}

/// 首页文件夹区上一次画出来的几张卡片。
///
/// 文件夹索引每次冷启动都要把整库过一遍才建得出来，这期间首页只能放占位，建好后
/// 卡片把下面的区块整体顶开，滚动中看到的就是一跳。存下来的只是已显示的那几张卡片
/// 的外观（标题、数量、封面用哪几首），冷启动先照它画，索引建好后换成真实节点，
/// 尺寸不变。显示条件（置顶了哪些、显示几张）变了就不用它。
struct HomeFolderPreview: Codable, Sendable, Equatable {
    static let currentVersion = 1

    struct Node: Codable, Sendable, Equatable {
        let sourceID: String
        let kind: String
        let path: String
        let parentKind: String?
        let parentPath: String?
        let displayName: String?
        let directSongCount: Int
        let descendantSongCount: Int
        let childNodeCount: Int
        let displayedChildCount: Int
        let sourceDisplayName: String?
        // crash-pattern: allow song-id-collection-property bounded up to 4 cover song IDs per preview folder node
        let coverSongIDs: [String]

        var id: LibraryFolderNodeID? {
            LibraryFolderNodeKind(rawValue: kind).map {
                LibraryFolderNodeID(sourceID: sourceID, kind: $0, normalizedRelativePath: path)
            }
        }

        var node: LibraryFolderNode? {
            guard let id else { return nil }
            let parentID = parentKind.flatMap(LibraryFolderNodeKind.init(rawValue:)).map {
                LibraryFolderNodeID(sourceID: sourceID, kind: $0, normalizedRelativePath: parentPath ?? "")
            }
            return LibraryFolderNode(
                id: id, parentID: parentID, sourceID: sourceID, kind: id.kind,
                displayName: displayName, directSongCount: directSongCount,
                descendantSongCount: descendantSongCount, childNodeCount: childNodeCount
            )
        }
    }

    let version: Int
    let pinsRawValue: String
    let displayCount: Int
    let nodes: [Node]

    func matches(pinsRawValue: String, displayCount: Int) -> Bool {
        version == Self.currentVersion
            && self.pinsRawValue == pinsRawValue
            && self.displayCount == displayCount
    }
}

private actor HomeFolderPreviewStore {
    static let shared = HomeFolderPreviewStore()

    private let url = FileManager.default
        .primuseDirectoryURL(for: .cachesDirectory)
        .appendingPathComponent("Primuse", isDirectory: true)
        .appendingPathComponent("home-folder-preview.plist")

    func load() -> HomeFolderPreview? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(HomeFolderPreview.self, from: data)
    }

    func save(_ preview: HomeFolderPreview) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(preview).write(to: url, options: .atomic)
        } catch {
            plog("⚠️ Home folder preview write failed: \(error.localizedDescription)")
        }
    }
}

/// 首页的整库目录索引存哪儿。曲库里没有有声书、环境音时，首页、歌曲页、车机照的是同一份歌、
/// 同一套规则，存进 `LibraryFolderIndexReuseCache` 共用一份；有的话首页按全部可见歌建（有声书的
/// 文件夹照书架那样读），歌曲页只建音乐，同一个键下两份不一样，首页那份单独放一格。
final class HomeDiscoveryFolderIndexCache: @unchecked Sendable {
    static let shared = HomeDiscoveryFolderIndexCache()

    private let lock = NSLock()
    private var privateKey: LibraryFolderIndexReuseKey?
    private var privateSpokenWordIDs: Set<String> = []
    private var privateDirectoryNames: [String: [String: String]] = [:]
    private var privateIndex: LibraryFolderIndex?

    private init() {
        NotificationCenter.default.addObserver(
            forName: .primuseMemoryPressure,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.releaseAll()
        }
    }

    func releaseAll() {
        let droppedShared = LibraryFolderIndexReuseCache.shared.removeAll()
        let droppedPrivate = removeAllPrivate()
        if droppedShared != nil || droppedPrivate != nil {
            Task.detached(priority: .utility) {
                withExtendedLifetime((droppedShared, droppedPrivate)) {}
            }
        }
    }

    func index(
        for key: LibraryFolderIndexReuseKey,
        spokenWordSongIDs: Set<String>,
        directoryNames: [String: [String: String]] = [:],
        sharesLibraryIndex: Bool
    ) -> LibraryFolderIndex? {
        if sharesLibraryIndex && directoryNames.values.allSatisfy(\.isEmpty) {
            return LibraryFolderIndexReuseCache.shared.index(for: key)
        }
        return lock.withLock {
            privateKey == key
                && privateSpokenWordIDs == spokenWordSongIDs
                && privateDirectoryNames == directoryNames
                ? privateIndex : nil
        }
    }

    func store(
        _ index: LibraryFolderIndex,
        for key: LibraryFolderIndexReuseKey,
        spokenWordSongIDs: Set<String>,
        directoryNames: [String: [String: String]] = [:],
        sharesLibraryIndex: Bool
    ) {
        let displaced: LibraryFolderIndex?
        if sharesLibraryIndex && directoryNames.values.allSatisfy(\.isEmpty) {
            displaced = LibraryFolderIndexReuseCache.shared.store(index, for: key)
        } else {
            displaced = lock.withLock {
                let previous = privateIndex
                privateKey = key
                privateSpokenWordIDs = spokenWordSongIDs
                privateDirectoryNames = directoryNames
                privateIndex = index
                return previous === index ? nil : previous
            }
        }
        if let displaced {
            Task.detached(priority: .utility) { withExtendedLifetime(displaced) {} }
        }
    }

    /// 只认存着的正是 `index` 的那一格，另一格里别人的索引不会被改记。
    func rekey(
        _ index: LibraryFolderIndex,
        from old: LibraryFolderIndexReuseKey,
        to new: LibraryFolderIndexReuseKey
    ) {
        LibraryFolderIndexReuseCache.shared.rekey(index, from: old, to: new)
        lock.withLock {
            guard privateIndex === index, privateKey == old else { return }
            privateKey = new
        }
    }

    private func removeAllPrivate() -> LibraryFolderIndex? {
        lock.withLock {
            let previous = privateIndex
            privateKey = nil
            privateSpokenWordIDs = []
            privateDirectoryNames = [:]
            privateIndex = nil
            return previous
        }
    }
}

@MainActor
@Observable
final class HomeDiscoveryModel {

    private(set) var index: LibraryFolderIndex?
    /// The audiobook chapters the index was built with; their folders read as on the shelf.
    // crash-pattern: allow song-id-collection-property spoken-word song IDs snapshot used to classify audiobook folders
    private(set) var spokenWordSongIDs: Set<String> = []
    /// 首页文件夹卡片要重画：索引换了、封面换了、最近播放时间变了。
    private(set) var revision = 0
    /// 只在播放记录真的变了时加一。排行只关心这个，不该跟着元数据回填一首首重算。
    private(set) var historyRevision = 0
    /// 冷启动时索引建好之前，首页文件夹区照它画。
    private(set) var homePreview: HomeFolderPreview?
    @ObservationIgnored private var homePreviewLoadStarted = false
    @ObservationIgnored private(set) var hasPublishedIndex = false
    @ObservationIgnored private var savedHomePreview: HomeFolderPreview?
    @ObservationIgnored private var previewSourceNames: [String: String] = [:]
    @ObservationIgnored private var previewChildCounts: [LibraryFolderNodeID: Int] = [:]
    /// 当前被某个文件夹拿来当封面的歌。回填改到它们才需要重画卡片。
    // crash-pattern: allow song-id-collection-property bounded set of cover song IDs across visible folder cards
    @ObservationIgnored private var coverSongIDSet: Set<String> = []
    @ObservationIgnored private var publishedHistorySignature: HistorySignature?
    var nameRevision = 0
    /// 只存当封面的歌(每个文件夹至多 4 首)。整库的歌按需从资料库取, 不在这里再存
    /// 一份 —— 二十多万首的曲库光这张表就要常驻上百 MB。
    // crash-pattern: allow library-array-property bounded up to 4 cover songs per folder card
    @ObservationIgnored private(set) var songsByID: [String: Song] = [:]
    @ObservationIgnored private(set) var folderCoverSongIDs: [LibraryFolderNodeID: [String]] = [:]
    @ObservationIgnored private(set) var lastPlayedByFolder: [LibraryFolderNodeID: Date] = [:]
    @ObservationIgnored private weak var boundLibrary: MusicLibrary?
    /// 模型不在内存里时没预挑过的文件夹在后台按段挑封面(见 `coverSongs(for:)`)。
    @ObservationIgnored let catalogCovers = HomeFolderCatalogCoverQueue()
    @ObservationIgnored private var pinnedCoverNodeIDs: Set<LibraryFolderNodeID> = []
    @ObservationIgnored private var preparedRequest: Request?
    @ObservationIgnored var handledMetadataToken: UUID?
    @ObservationIgnored private var preparedDirectoryNames: [String: [String: String]] = [:]
    @ObservationIgnored private var historySignature: HistorySignature?
    /// 首页文件夹区的置顶照这份索引解析好的结果(没置顶过时是各源前几个有歌的目录,要把每个源的子目录走一遍):建好索引时
    /// 在后台算好一起发布,视图的 body 只取它;置顶或显示张数改了才在主线程上重算一次。
    @ObservationIgnored private var resolvedPins: HomeFolderResolvedPins?
    /// 正显示着的目录页(`requiresIndex` 的观察者出现时登记、消失时注销;退到后台不算消失)。
    @ObservationIgnored private var visibleIndexClients: Set<UUID> = []
    /// 同一 `HomeDiscoveryModel` 上首页与推入的目录页共享的单飞构建槽,避免两个观察者并发启动两份整库目录遍历抢占读连接。
    @ObservationIgnored var inFlightIndexBuild: HomeDiscoveryInFlightIndexBuild?
    #if DEBUG
    /// 测试:在主线程上解析置顶的次数。
    @ObservationIgnored private(set) var pinResolutionsForTesting = 0
    #endif
    @ObservationIgnored nonisolated(unsafe) private var memoryPressureObserver: NSObjectProtocol?

    init() {
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: .primuseMemoryPressure, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseRebuildableIndex(keepingVisible: HomeDiscoveryModel.isApplicationForegroundActive)
            }
        }
    }

    deinit {
        if let memoryPressureObserver { NotificationCenter.default.removeObserver(memoryPressureObserver) }
    }
}

extension HomeDiscoveryModel {
    struct Request: Equatable {
        let collection: Int
        let playlists: Int
        let hierarchy: Int
        let names: Int
        let sources: [LibraryFolderSourceDescriptor]
        /// 目录的成员修订号:索引按目录建时,目录跟上内存(新加的歌入了目录)要再建一次。
        var catalogMembership: UInt64 = 0
    }

    private struct HistorySignature: Equatable {
        let revision: Int
        let day: Date
        let calendar: Calendar
        let localeIdentifier: String
    }

    private static let maximumCachedCoverFolders = 256

    func bindLibrary(_ library: MusicLibrary) {
        boundLibrary = library
    }

    func needsRebuild(
        for request: Request,
        metadataToken: UUID,
        directoryNames: [String: [String: String]]
    ) -> Bool {
        index == nil || preparedRequest != request
            || handledMetadataToken != metadataToken
            || preparedDirectoryNames != directoryNames
    }

    func publish(
        index: LibraryFolderIndex,
        songs: [String: Song],
        covers: [LibraryFolderNodeID: [String]],
        pinnedNodeIDs: Set<LibraryFolderNodeID> = [],
        request: Request,
        metadataToken: UUID,
        directoryNames: [String: [String: String]],
        spokenWordSongIDs: Set<String> = [],
        resolvedPins: HomeFolderResolvedPins? = nil
    ) {
        self.resolvedPins = resolvedPins
        self.songsByID = songs
        self.folderCoverSongIDs = covers
        self.pinnedCoverNodeIDs = pinnedNodeIDs
        self.coverSongIDSet = Set(covers.values.joined())
        self.index = index
        self.spokenWordSongIDs = spokenWordSongIDs
        homePreview = nil
        hasPublishedIndex = true
        previewSourceNames = [:]
        previewChildCounts = [:]
        preparedRequest = request
        handledMetadataToken = metadataToken
        preparedDirectoryNames = directoryNames
        historySignature = nil
        refreshHistory()
    }

    func coverSongs(for nodeID: LibraryFolderNodeID) -> [Song] {
        if let cachedIDs = folderCoverSongIDs[nodeID] {
            return cachedIDs.compactMap { songsByID[$0] ?? boundLibrary?.unobservedVisibleSong(id: $0) }
        }
        guard let index, let library = boundLibrary else { return [] }
        // U3c:不在主线程上逐首读目录,交给后台按段挑,挑好重画;这一刻先画文件夹图标。
        catalogCovers.request(nodeID, in: index, library: library, model: self)
        return []
    }

    /// 后台从曲库目录挑好的封面(`HomeFolderCatalogCoverQueue`);索引换过了的不收,已经有的不覆盖。
    func adoptCatalogCovers(_ picked: [LibraryFolderNodeID: [Song]], for index: LibraryFolderIndex) {
        guard self.index === index, !picked.isEmpty else { return }
        if folderCoverSongIDs.count >= Self.maximumCachedCoverFolders { trimCoverCacheToPinnedNodes() }
        for (nodeID, songs) in picked where folderCoverSongIDs[nodeID] == nil {
            folderCoverSongIDs[nodeID] = songs.map(\.id)
            for song in songs {
                songsByID[song.id] = song
                coverSongIDSet.insert(song.id)
            }
        }
        revision &+= 1
    }

    private func trimCoverCacheToPinnedNodes() {
        guard index != nil else { return }
        folderCoverSongIDs = folderCoverSongIDs.filter { pinnedCoverNodeIDs.contains($0.key) }
        coverSongIDSet = Set(folderCoverSongIDs.values.joined())
        songsByID = songsByID.filter { coverSongIDSet.contains($0.key) }
    }

    func refreshHistory() {
        let calendar = ListeningCalendar.current
        let signature = HistorySignature(
            revision: PlayHistoryStore.shared.revision,
            day: calendar.startOfDay(for: Date()),
            calendar: calendar,
            localeIdentifier: Locale.current.identifier
        )
        guard historySignature != signature else { return }
        var dates: [LibraryFolderNodeID: Date] = [:]
        let entries = PlayHistoryStore.shared.entries
        // 目录版索引按 id 找节点要查目录:几千条记录一次查完,不逐条查。
        let nodesBySongID = index?.nodeIDs(containingSongIDs: entries.map(\.songID)) ?? [:]
        for entry in entries {
            var nodeID = nodesBySongID[entry.songID]
            while let id = nodeID {
                dates[id] = max(dates[id] ?? .distantPast, entry.playedAt)
                nodeID = index?.node(withID: id)?.parentID
            }
        }
        lastPlayedByFolder = dates
        historySignature = signature
        revision &+= 1
        // 重新发布索引会把 historySignature 清掉再算一遍，那一次播放记录没变。
        if publishedHistorySignature != signature {
            publishedHistorySignature = signature
            historyRevision &+= 1
        }
    }

    /// `containingNodeID`:调用方已经批量查好的节点(`.some(nil)` 表示不在索引里);nil 时这里自己查。
    func updateMetadata(song: Song, containingNodeID: LibraryFolderNodeID?? = nil) {
        let previousCover = songsByID[song.id]?.coverArtFileName
        if songsByID[song.id] != nil { songsByID[song.id] = song }
        var coversChanged = false
        if song.coverArtFileName != nil {
            var nodeID = containingNodeID ?? index?.nodeID(containingSongID: song.id)
            while let id = nodeID {
                if let existing = folderCoverSongIDs[id],
                   existing.count < 4,
                   !existing.contains(song.id) {
                    folderCoverSongIDs[id, default: []].append(song.id)
                    coverSongIDSet.insert(song.id)
                    songsByID[song.id] = song
                    coversChanged = true
                }
                nodeID = index?.node(withID: id)?.parentID
            }
        }
        // 卡片上只有封面取自歌曲本身；启动时回填一首首改标签，别的字段变了不值得
        // 让首页所有文件夹卡片重画。文件夹页的歌曲列表直接读资料库，不靠这个计数。
        if coversChanged
            || (coverSongIDSet.contains(song.id) && previousCover != song.coverArtFileName) {
            revision &+= 1
        }
    }

    /// 首页文件夹区此刻该画的节点。索引还没建好时用上次存下的样子；两者都没有
    /// 时返回 nil，由调用方画同尺寸的占位。
    func homeNodes(pinsRawValue: String, displayCount: Int) -> [LibraryFolderNode]? {
        if let index {
            return Array(
                pins(from: pinsRawValue)
                    .compactMap { index.node(withID: $0) }
                    .prefix(HomeFolderPinStorage.displayCount(displayCount))
            )
        }
        guard let homePreview,
              homePreview.matches(pinsRawValue: pinsRawValue, displayCount: displayCount) else { return nil }
        return homePreview.nodes.compactMap(\.node)
    }

    /// 索引建好前占位要摆几张。用户自己置顶过就按置顶数，否则按设置的显示张数。
    func homePlaceholderCount(pinsRawValue: String, displayCount: Int) -> Int {
        let limit = HomeFolderPinStorage.displayCount(displayCount)
        guard !pinsRawValue.isEmpty else { return limit }
        return min(limit, HomeFolderPinStorage.decode(pinsRawValue).count)
    }

    func sourceDisplayName(for sourceID: String) -> String? {
        index?.sourceNode(for: sourceID)?.displayName ?? previewSourceNames[sourceID]
    }

    func previewDisplayedChildCount(for id: LibraryFolderNodeID) -> Int? {
        index == nil ? previewChildCounts[id] : nil
    }

    /// 冷启动时读回上次的首页文件夹卡片，封面用的歌从资料库里现取，已经不在库里
    /// 的就不画。只在索引还没建好时用。
    func loadHomePreviewIfNeeded(songForID: (String) -> Song?) async {
        guard index == nil, !homePreviewLoadStarted else { return }
        homePreviewLoadStarted = true
        guard let preview = await HomeFolderPreviewStore.shared.load(),
              preview.version == HomeFolderPreview.currentVersion,
              index == nil else { return }
        savedHomePreview = preview
        for entry in preview.nodes {
            guard let id = entry.id else { continue }
            let covers = entry.coverSongIDs.filter { songID in
                guard let song = songForID(songID) else { return false }
                songsByID[songID] = song
                return true
            }
            folderCoverSongIDs[id] = covers
            previewChildCounts[id] = entry.displayedChildCount
            if let name = entry.sourceDisplayName { previewSourceNames[entry.sourceID] = name }
        }
        homePreview = preview
    }

    /// 把首页此刻显示的文件夹卡片存下来，下次冷启动先照它画。
    func persistHomePreview(pinsRawValue: String, displayCount: Int) {
        guard let index,
              let preview = buildHomePreview(pinsRawValue: pinsRawValue, displayCount: displayCount, in: index),
              preview != savedHomePreview else { return }
        savedHomePreview = preview
        Task(priority: .utility) {
            await HomeFolderPreviewStore.shared.save(preview)
        }
    }

    /// 退后台或收到内存告警时，先将当前可见文件夹卡片同步保留进 `homePreview` 避免回前台首帧布局跳变，
    /// 再将整库文件夹索引与辅助字典交到后台队列释放，并同步清空全局可重建文件夹索引缓存。
    func releaseRebuildableIndex() {
        HomeDiscoveryFolderIndexCache.shared.releaseAll()
        preserveHomePreviewBeforeRelease()

        let droppedIndex = index
        let droppedSpokenWordSongIDs = spokenWordSongIDs
        let droppedResolvedPins = resolvedPins
        let droppedPreparedRequest = preparedRequest
        let droppedPreparedDirectoryNames = preparedDirectoryNames

        index = nil
        spokenWordSongIDs = []
        resolvedPins = nil
        pinnedCoverNodeIDs = []
        preparedRequest = nil
        handledMetadataToken = nil
        preparedDirectoryNames = [:]
        historySignature = nil
        if droppedIndex != nil
            || !droppedSpokenWordSongIDs.isEmpty
            || droppedResolvedPins != nil
            || droppedPreparedRequest != nil
            || !droppedPreparedDirectoryNames.isEmpty {
            Task.detached(priority: .utility) {
                withExtendedLifetime((
                    droppedIndex,
                    droppedSpokenWordSongIDs,
                    droppedResolvedPins,
                    droppedPreparedRequest,
                    droppedPreparedDirectoryNames
                )) {}
            }
        }
    }

    /// 退后台、前台的内存告警(`keepingVisible`)时有目录页正显示着:只放共用的索引缓存,页面用的这份留着,
    /// 回来页面原样、不用整库重建(前台放了也是马上重建)。后台的内存告警照样全放。返回是否放了这份索引。
    @discardableResult func releaseRebuildableIndex(keepingVisible: Bool) -> Bool {
        guard keepingVisible, !visibleIndexClients.isEmpty else { releaseRebuildableIndex(); return true }
        HomeDiscoveryFolderIndexCache.shared.releaseAll()
        return false
    }

    func setIndexVisible(_ visible: Bool, for client: UUID) {
        if visible { visibleIndexClients.insert(client) } else { visibleIndexClients.remove(client) }
    }

    #if canImport(UIKit)
    static var isApplicationForegroundActive: Bool { UIApplication.shared.applicationState == .active }
    #else
    static var isApplicationForegroundActive: Bool { false }
    #endif

    private func buildHomePreview(
        pinsRawValue: String,
        displayCount: Int,
        in index: LibraryFolderIndex
    ) -> HomeFolderPreview? {
        guard let nodes = homeNodes(pinsRawValue: pinsRawValue, displayCount: displayCount) else { return nil }
        return HomeFolderPreview(
            version: HomeFolderPreview.currentVersion,
            pinsRawValue: pinsRawValue,
            displayCount: displayCount,
            nodes: nodes.map { node in
                HomeFolderPreview.Node(
                    sourceID: node.sourceID,
                    kind: node.id.kind.rawValue,
                    path: node.id.normalizedRelativePath,
                    parentKind: node.parentID?.kind.rawValue,
                    parentPath: node.parentID?.normalizedRelativePath,
                    displayName: node.displayName,
                    directSongCount: node.directSongCount,
                    descendantSongCount: node.descendantSongCount,
                    childNodeCount: node.childNodeCount,
                    displayedChildCount: node.kind == .source
                        ? LibraryFolderBrowsePolicy.displayedChildCount(in: index, of: node.id)
                        : node.childNodeCount,
                    sourceDisplayName: index.sourceNode(for: node.sourceID)?.displayName,
                    coverSongIDs: coverSongs(for: node.id).map(\.id)
                )
            }
        )
    }

    private func preserveHomePreviewBeforeRelease() {
        let preview: HomeFolderPreview?
        if let index {
            let pinsRawValue = UserDefaults.standard.string(forKey: HomeFolderPinStorage.key) ?? ""
            let displayCount = UserDefaults.standard.object(forKey: HomeFolderPinStorage.displayCountKey) as? Int
                ?? HomeFolderPinStorage.defaultDisplayCount
            preview = buildHomePreview(pinsRawValue: pinsRawValue, displayCount: displayCount, in: index) ?? savedHomePreview
            if let preview, preview != savedHomePreview {
                savedHomePreview = preview
                Task(priority: .utility) {
                    await HomeFolderPreviewStore.shared.save(preview)
                }
            }
        } else {
            preview = homePreview ?? savedHomePreview
        }

        guard let preview else {
            previewSourceNames = [:]
            previewChildCounts = [:]
            folderCoverSongIDs = [:]
            coverSongIDSet = []
            songsByID = [:]
            lastPlayedByFolder = [:]
            return
        }

        var nextCovers: [LibraryFolderNodeID: [String]] = [:]
        var nextChildCounts: [LibraryFolderNodeID: Int] = [:]
        var nextSourceNames: [String: String] = [:]
        var keptSongIDs: Set<String> = []
        var keptNodeIDs: Set<LibraryFolderNodeID> = []
        for entry in preview.nodes {
            guard let id = entry.id else { continue }
            keptNodeIDs.insert(id)
            nextChildCounts[id] = entry.displayedChildCount
            if let name = entry.sourceDisplayName {
                nextSourceNames[entry.sourceID] = name
            }
            nextCovers[id] = entry.coverSongIDs
            keptSongIDs.formUnion(entry.coverSongIDs)
        }
        homePreview = preview
        previewSourceNames = nextSourceNames
        previewChildCounts = nextChildCounts
        folderCoverSongIDs = nextCovers
        coverSongIDSet = keptSongIDs
        songsByID = songsByID.filter { keptSongIDs.contains($0.key) }
        lastPlayedByFolder = lastPlayedByFolder.filter { keptNodeIDs.contains($0.key) }
    }

    /// 置顶的目录(按存下的先后,索引里没有的不算)。照这份索引解析过同样的置顶与显示张数就直接给那一份:首页每次重画都要问,
    /// 没置顶过的要把每个源的子目录走一遍(真机 40 万首、Debug 构建一次 1 秒)。
    func pins(from rawValue: String) -> [LibraryFolderNodeID] {
        let count = UserDefaults.standard.object(forKey: HomeFolderPinStorage.displayCountKey) as? Int
            ?? HomeFolderPinStorage.defaultDisplayCount
        if let resolvedPins, resolvedPins.answers(raw: rawValue, displayCount: count) { return resolvedPins.ids }
        #if DEBUG
        pinResolutionsForTesting += 1
        #endif
        let ids = HomeFolderPinStorage.resolvedPins(rawValue, index: index, defaultCount: count)
        if index != nil { resolvedPins = HomeFolderResolvedPins(raw: rawValue, displayCount: count, ids: ids) }
        return ids
    }

    func songs(
        in id: LibraryFolderNodeID,
        scope: LibraryFolderSongScope = .descendants,
        songForID: (String) -> Song?
    ) -> [Song] {
        LibraryFolderBrowsePolicy.sortedSongs(
            (index?.songIDs(in: id, scope: scope) ?? []).compactMap(songForID),
            spokenWordSongIDs: spokenWordSongIDs
        )
    }
}
