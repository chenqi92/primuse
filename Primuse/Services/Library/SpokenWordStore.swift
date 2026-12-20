import Foundation
import os
import PrimuseKit

private let sharedClassificationSnapshotLock = OSAllocatedUnfairLock<SpokenWordClassificationInputs>(
    initialState: .empty
)

/// 分类只保存用户的明确修正，推断随标签变化。续听进度按条目保存，独立于当前播放队列。
/// 以本机 JSON 为准，通过 SpokenWordSyncPolicy 合并其他设备的修改和删除记录。
@MainActor
@Observable
final class SpokenWordStore {

    /// Explicit per-song corrections. Absent means "whatever the file says".
    private(set) var overrides: [String: ListeningContentKind] = [:]
    private(set) var positions: [String: StoredPosition] = [:]
    /// Marks the listener set inside items, ordered by position.
    private(set) var bookmarks: [String: [SpokenWordBookmark]] = [:]
    /// Items listened to the end (or marked so by hand). A book's shelf
    /// progress and "continue from" are built from this and `positions`.
    private(set) var finishedAt: [String: Date] = [:]
    /// Speeds the listener picked for single books, by `SpokenWordBook.id`.
    /// Absent means the global spoken-word speed.
    private(set) var bookRates: [String: Float] = [:]
    /// Books the listener archived, by `SpokenWordBook.id`. They stay on the
    /// library's shelf in a section of their own and leave every home and
    /// continue-listening list.
    private(set) var archivedAt: [String: Date] = [:]
    /// When removals and edits happened, so they survive a merge with a
    /// device that has not seen them yet.
    @ObservationIgnored private var ledger = SpokenWordSyncLedger()
    /// 服务端确认或 iCloud 带回的收听位置。只在本机保存来源，重启后仍能识别远端续播；
    /// 本机后续播放或手动修改改变时间戳后，这份确认即失效。
    @ObservationIgnored private var remoteListeningAt: [String: Date] = [:]
    /// 供视图观察的内容修订号，不包括仅变更删除时间戳的情况。
    @ObservationIgnored private(set) var revision = 0
    /// 归类、标签、书签、速度或归档使用这一项，不随自动保存的进度和完成标记刷新。
    @ObservationIgnored private(set) var nonProgressRevision = 0
    /// 本机关闭单独归类时，环境音按音乐算，手动归属与目录标签照旧保留。
    private(set) var separatesAmbient = AmbientSoundPreferences.isEnabled(in: .standard)
    @ObservationIgnored var recentGenres = RecentListeningGenres()
    /// 「自动归为环境音」的规则:单独一个 iCloud 键值(`AmbientSoundRules.storageKey`),只经 `setAmbientRules` 与同步改。
    var ambientRules = AmbientSoundRules.empty

    let localWrites: LatestSnapshotFileWriter
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var saveGeneration: UInt64 = 0
    let syncsThroughICloud: Bool
    /// 分书用的网盘 / UPnP 目录要不要存到本机、启动时读回(`loadBookItemFolders`)。
    /// 只有手机、Mac 上的 `shared`:电视自己存着同一份目录(`TVStore` 的 folder-*.json),
    /// 测试实例不碰全局的分书目录。
    private let persistsBookItemFolders: Bool
    @ObservationIgnored private var cloudPushTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCloudUrgency: CloudUrgency?
    @ObservationIgnored private var isRegisteredWithCloud = false

    /// `storeURL` is for tests; the app uses `shared`, the only instance that
    /// syncs.
    init(storeURL: URL? = nil) {
        syncsThroughICloud = storeURL == nil
        #if os(tvOS)
        persistsBookItemFolders = false
        #else
        persistsBookItemFolders = storeURL == nil
        #endif
        if let storeURL {
            localWrites = LatestSnapshotFileWriter(url: storeURL)
        } else {
            #if os(tvOS)
            let base = FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
                .appendingPathComponent("Primuse", isDirectory: true)
            #else
            let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
                .appendingPathComponent("Primuse", isDirectory: true)
            #endif
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            localWrites = LatestSnapshotFileWriter(url: base.appendingPathComponent("spoken_word.json"))
        }
        load()
        loadTaggedFolderFiles()
        loadBookItemFolders()
        startAmbientRules()
        if syncsThroughICloud {
            publishSharedClassificationSnapshot()
            CloudKVSSync.shared.registerMerging(key: Self.cloudStorageKey) { [weak self] in
                guard let self else { return }
                if self.isRegisteredWithCloud {
                    self.mergeCloudCopy()
                } else {
                    // The first reload runs inside `register`, i.e. while
                    // `shared` is still being created; a change notification
                    // from here would reach observers that read `shared`.
                    Task { @MainActor [weak self] in self?.mergeCloudCopy() }
                }
            }
            isRegisteredWithCloud = true
        }
    }

    // MARK: - Folder tags

    /// How each source spells its paths, which folder rules need to match
    /// songs. Kept current by `AppServices` from the source list.
    @ObservationIgnored private var folderTagSources: [LibraryFolderSourceDescriptor] = []
    /// Sources whose type alone makes everything in them spoken word (an
    /// audiobook server); nothing in them needs tagging.
    @ObservationIgnored private var declaredSpokenWordSources: [String: MusicSourceType] = [:]
    @ObservationIgnored private var cachedFolderRules: (revision: Int, rules: SpokenWordFolderRules)?
    @ObservationIgnored private var folderTagRefreshTask: Task<Void, Never>?

    /// 按文件 ID 寻址的网盘(`usesOpaqueDirectoryIdentifiers`)。
    @ObservationIgnored private var opaqueFolderSourceIDs: Set<String> = []
    /// 已经报给分书规则的「路径不是真实目录」的源; nil 表示还没报过(启动时那一次不必重新分类)。
    @ObservationIgnored private var reportedCatalogPathSourceIDs: Set<String>?
    /// 这些网盘的目录上下级,由宿主从扫描索引交来(手机 ScanService、电视 TVStore)。
    @ObservationIgnored private var folderTopologies: [String: SpokenWordFolderTopology] = [:]
    /// 分书靠扫描记下的目录认书的源(网盘与 UPnP,`groupsBooksByScannedFolders`);nil 表示还没报过。
    @ObservationIgnored private var bookFolderSourceIDs: Set<String>?
    /// 报给分书规则的目录(`SpokenWordBookSourcePaths`)。暂时没交来目录的源沿用上次的,
    /// 不让书在启动中、同步状态刚作废时先塌回不分目录;手机、Mac 上还存进本机文件,
    /// 启动时扫描索引装好之前就交给分书(`loadBookItemFolders`)。
    @ObservationIgnored private var reportedBookItemFolders: [String: SpokenWordBookItemFolders] = [:]
    /// 本机文件里那份对应的 `SpokenWordBookSourcePaths.itemFoldersRevision`,没变就不重写。
    /// 记修订号而不是留一份目录:索引装好后交来的那份一样时,启动时读回的那份就整个释放。
    @ObservationIgnored private var savedBookItemFoldersRevision: Int?
    @ObservationIgnored private var bookItemFolderSaveTask: Task<Void, Never>?
    @ObservationIgnored private var bookItemFolderWriteTask: Task<Void, Never>?
    /// 标签目录里的文件。落在本机文件里(不同步):启动时扫描索引往往还没装载,曲库先按
    /// 上次的结论分,等目录交来算出一样的结果就不必整库重分一次。
    @ObservationIgnored private var taggedFolderFileCache: [String: TaggedFolderFiles] = [:]
    /// 本次运行里已按当前目录算过的源;目录一换就要重算。
    @ObservationIgnored private var freshTaggedFolderSources: Set<String> = []
    @ObservationIgnored private var taggedFolderFileSaveTask: Task<Void, Never>?

    @ObservationIgnored private var cachedFolderTagTable: (revision: Int, table: [String: [String: ListeningContentKind]])?
}

extension SpokenWordStore {
    struct StoredPosition: Codable, Equatable, Sendable {
        var position: TimeInterval
        var duration: TimeInterval
        var updatedAt: Date

        var fractionComplete: Double {
            guard duration > 0, position.isFinite else { return 0 }
            return min(1, max(0, position / duration))
        }
    }

    private struct Payload: Codable, Sendable {
        var overrides: [String: String]
        var positions: [String: StoredPosition]
        var bookmarks: [String: [SpokenWordBookmark]]?
        var finishedAt: [String: Date]?
        var bookRates: [String: Float]?
        var archivedAt: [String: Date]?
        // crash-pattern: allow song-id-collection-property explicit user overrides marking individual tracks as podcasts
        var podcastSongIDs: [String]?
        // crash-pattern: allow song-id-collection-property explicit user overrides marking individual tracks as ambient sound
        var ambientSongIDs: [String]?
        var ledger: SpokenWordSyncLedger?
        var remoteListeningAt: [String: Date]?
    }

    /// How soon a change should reach the other devices.
    enum CloudUrgency: Int, Comparable {
        /// Only a resume position moved: batched, it changes every 15 s.
        case relaxed
        /// Something the listener did on purpose.
        case prompt

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// Key-value store key for the synced document.
    static let cloudStorageKey = "primuse_spoken_word_sync_v1"
    private static let promptCloudPushDelay: Duration = .seconds(3)
    private static let relaxedCloudPushDelay: Duration = .seconds(90)

    static let shared = SpokenWordStore()

    nonisolated static var currentClassificationSnapshot: SpokenWordClassificationInputs {
        sharedClassificationSnapshotLock.withLock { $0 }
    }

    private func publishSharedClassificationSnapshot() {
        guard syncsThroughICloud else { return }
        let snapshot = classificationSnapshot
        sharedClassificationSnapshotLock.withLock { $0 = snapshot }
    }

    // MARK: - Classification

    /// Played the spoken-word way: a book or one of the listener's podcast files.
    func isSpokenWord(_ song: Song) -> Bool { kind(for: song).isSpokenWordListening }

    func isPodcast(_ song: Song) -> Bool { kind(for: song) == .podcast }

    func isAudiobookshelfEpisode(_ song: Song) -> Bool {
        guard declaredSpokenWordSources[song.sourceID] == .audiobookshelf,
              case .episode = AudiobookshelfAPIProtocol.trackReference(from: song.filePath)?.kind else { return false }
        return true
    }

    /// 环境音:不进音乐的整库集合,播放方式照音乐。
    func isAmbient(_ song: Song) -> Bool { kind(for: song) == .ambient }

    /// 算作音乐:不是有声书、播客,也不是环境音。随机、推荐、统计、上报这些只认它。
    func isMusic(_ song: Song) -> Bool { kind(for: song) == .music }

    /// 打开或关掉「单独归类环境音」。关掉不删任何记录,曲库随后整库重新分一次。
    func setSeparatesAmbient(_ enabled: Bool) {
        AmbientSoundPreferences.setEnabled(enabled, in: .standard)
        guard separatesAmbient != enabled else { return }
        separatesAmbient = enabled
        revision &+= 1
        nonProgressRevision &+= 1
        publishSharedClassificationSnapshot()
        NotificationCenter.default.post(name: .primuseSpokenWordDidChange, object: nil)
        scheduleFolderTagReclassification()
    }

    /// Whether this song's kind was set by hand rather than inferred.
    func hasOverride(songID: String) -> Bool { overrides[songID] != nil }

    /// Snapshot for the library aggregation, which classifies off the main
    /// actor and must not reach back into this object.
    var overrideSnapshot: [String: ListeningContentKind] { overrides }

    /// Per-song corrections, folder tags and ambient rules, for the library's
    /// classification pass and for the player, which must agree with it.
    /// Also carries the songs that are only in a mirrored playlist, so every
    /// path that splits the library leaves them out of the music lists.
    var classificationSnapshot: SpokenWordClassificationInputs {
        SpokenWordClassificationInputs(
            overrides: overrides,
            folderRules: folderRules,
            collectionOnlySongIDs: CollectionOnlySongStore.shared.songIDs,
            catalogPathSourceIDs: reportedCatalogPathSourceIDs ?? [],
            itemFoldersRevision: SpokenWordBookSourcePaths.itemFoldersRevision,
            separatesAmbient: separatesAmbient,
            ambientRules: ambientRules
        )
    }

    private var folderRules: SpokenWordFolderRules {
        if let cached = cachedFolderRules, cached.revision == nonProgressRevision { return cached.rules }
        let folders = SpokenWordFolderTag.folderTags(in: overrides)
        let rules = SpokenWordFolderRules(
            folderTags: folders,
            sources: folderTagSources,
            declaredSpokenWordSourceIDs: Set(declaredSpokenWordSources.keys),
            audiobookshelfSourceIDs: Set(declaredSpokenWordSources.compactMap { $0.value == .audiobookshelf ? $0.key : nil }),
            hasPodcastDecision: hasExplicitPodcastLibraryDecision(sourceID:libraryID:),
            taggedFileKinds: taggedFolderFiles(folders: folders)
        )
        cachedFolderRules = (nonProgressRevision, rules)
        return rules
    }

    // MARK: - Folder tags on item-id cloud drives

    /// 一个网盘源标签目录里的文件,连同算出它们时的标签目录。
    private struct TaggedFolderFiles: Codable, Equatable {
        var folders: [String]
        var files: Set<String>
        var folderKinds: [String: ListeningContentKind]?
        var fileKinds: [String: ListeningContentKind]?

        var tags: [String: ListeningContentKind] {
            folderKinds ?? Dictionary(uniqueKeysWithValues: folders.map { ($0, .spokenWord) })
        }

        var kinds: [String: ListeningContentKind] {
            fileKinds ?? Dictionary(uniqueKeysWithValues: files.map { ($0, .spokenWord) })
        }
    }

    private var taggedFolderFilesURL: URL {
        localWrites.url.deletingLastPathComponent().appendingPathComponent("spoken_word_folder_files.json")
    }

    private func taggedFolderFiles(folders: [String: [String: ListeningContentKind]]) -> [String: [String: ListeningContentKind]] {
        var result: [String: [String: ListeningContentKind]] = [:]
        var cacheChanged = false
        for sourceID in opaqueFolderSourceIDs {
            let tagged = (folders[sourceID] ?? [:]).filter { !SpokenWordFolderTag.isReservedPath($0.key) }
            guard !tagged.isEmpty else {
                if taggedFolderFileCache.removeValue(forKey: sourceID) != nil { cacheChanged = true }
                continue
            }
            let cached = taggedFolderFileCache[sourceID]
            if let topology = folderTopologies[sourceID], !topology.isEmpty {
                if let cached, cached.tags == tagged, freshTaggedFolderSources.contains(sourceID) {
                    result[sourceID] = cached.kinds
                    continue
                }
                let kinds = topology.fileKinds(in: tagged)
                // 网盘按 ID 认上下级:子目录里的书没归进来时,看这一行的 files 与目录数对不对得上。
                plog("🎧 Folder tags: cloud source \(sourceID.prefix(8))… \(tagged.count) tag(s) "
                    + "(music \(tagged.values.filter { $0 == .music }.count)) → \(kinds.count) file(s) "
                    + "across \(topology.fileParents.count) indexed file(s), \(topology.directoryParents.count) folder link(s)")
                let entry = TaggedFolderFiles(
                    folders: tagged.keys.sorted(), files: Set(kinds.keys), folderKinds: tagged, fileKinds: kinds
                )
                freshTaggedFolderSources.insert(sourceID)
                if entry != cached {
                    taggedFolderFileCache[sourceID] = entry
                    cacheChanged = true
                }
                result[sourceID] = entry.kinds
            } else if let cached, cached.tags == tagged {
                // 还没有目录(启动中、同步状态刚作废):沿用上次的结论,不让书先掉回音乐。
                result[sourceID] = cached.kinds
            } else {
                plog("🎧 Folder tags: cloud source \(sourceID.prefix(8))… has \(tagged.count) tag(s) but no scanned folders yet; they apply after the next scan")
            }
        }
        for sourceID in taggedFolderFileCache.keys where !opaqueFolderSourceIDs.contains(sourceID) {
            taggedFolderFileCache.removeValue(forKey: sourceID)
            cacheChanged = true
        }
        if cacheChanged { scheduleTaggedFolderFileSave() }
        return result
    }

    /// 宿主在扫描索引变化时(扫描提交、同步状态作废)交来各网盘源的目录上下级。
    /// 交来的是全部网盘源:不在里面的源算作暂时没有目录,沿用上次的结论。
    func updateFolderTopologies(_ topologies: [String: SpokenWordFolderTopology]) {
        let previous = folderTopologies
        folderTopologies = topologies
        var affectsTags = false
        for sourceID in Set(previous.keys).union(topologies.keys) where previous[sourceID] != topologies[sourceID] {
            freshTaggedFolderSources.remove(sourceID)
            if taggedFolderFileCache[sourceID] != nil || hasFolderTags(sourceID: sourceID) { affectsTags = true }
        }
        // 分书按真实目录和文件名认书、排章节;歌曲路径只是文件 ID(UPnP 是资源地址)。
        var bookFolders = reportedBookItemFolders
        for (sourceID, topology) in topologies where !topology.isEmpty {
            bookFolders[sourceID] = topology.bookItemFolders
        }
        if let bookSources = bookFolderSourceIDs, !bookSources.isEmpty {
            bookFolders = bookFolders.filter { bookSources.contains($0.key) }
        }
        let regroupsBooks = reportBookItemFolders(bookFolders)
        guard affectsTags || regroupsBooks else { return }
        if affectsTags { cachedFolderRules = nil }
        publishSharedClassificationSnapshot()
        scheduleFolderTagReclassification()
    }

    /// 交给分书规则;变了就安排写进本机文件。true 表示书要重新分。
    @discardableResult
    private func reportBookItemFolders(_ folders: [String: SpokenWordBookItemFolders]) -> Bool {
        reportedBookItemFolders = folders
        guard SpokenWordBookSourcePaths.update(itemFolders: folders) else { return false }
        scheduleBookItemFolderSave()
        return true
    }

    // MARK: - Book folders across launches

    /// 放在缓存目录:丢了只是启动后到扫描索引装好前那一阵按没有目录分书,和没有这份文件时一样。
    private var bookItemFoldersURL: URL {
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
            .appendingPathComponent("spoken_word_book_folders.txt")
    }

    /// 启动时读回上次报给分书的目录,在曲库第一次分书之前交给 `SpokenWordBookSourcePaths`。
    /// 扫描索引在后台装载,装好之前曲库已经在分书:没有这份目录时,网盘、UPnP 上没标签的书
    /// 先一个文件一本,等索引装好再合回去。索引装好后交来的目录和这份一样,不再重分。
    private func loadBookItemFolders() {
        guard persistsBookItemFolders else { return }
        let startedAt = ProcessInfo.processInfo.systemUptime
        guard let data = try? Data(contentsOf: bookItemFoldersURL),
              let folders = SpokenWordBookItemFoldersArchive.decode(data),
              !folders.isEmpty else { return }
        reportedBookItemFolders = folders
        SpokenWordBookSourcePaths.update(itemFolders: folders)
        savedBookItemFoldersRevision = SpokenWordBookSourcePaths.itemFoldersRevision
        let files = folders.values.reduce(0) { $0 + $1.fileParents.count }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        plog("Book folders restored: sources=\(folders.count) files=\(files) bytes=\(data.count) ms=\(elapsed)")
    }

    /// 目录只在扫描提交、同步状态作废、源增删时变;攒几秒写一次,写的是那时的最新一份。
    private func scheduleBookItemFolderSave() {
        guard persistsBookItemFolders, bookItemFolderSaveTask == nil else { return }
        bookItemFolderSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            self.bookItemFolderSaveTask = nil
            self.saveBookItemFolders()
        }
    }

    /// 编码和写盘在后台;前后两次写按顺序来,旧的不会盖住新的。
    private func saveBookItemFolders() {
        let revision = SpokenWordBookSourcePaths.itemFoldersRevision
        guard revision != savedBookItemFoldersRevision else { return }
        savedBookItemFoldersRevision = revision
        let folders = reportedBookItemFolders
        let url = bookItemFoldersURL
        let previous = bookItemFolderWriteTask
        bookItemFolderWriteTask = Task.detached(priority: .utility) {
            await previous?.value
            if folders.isEmpty {
                try? FileManager.default.removeItem(at: url)
                return
            }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? SpokenWordBookItemFoldersArchive.encode(folders).write(to: url, options: .atomic)
        }
    }

    private func hasFolderTags(sourceID: String) -> Bool {
        overrides.contains { key, kind in
            guard kind != .music, let tag = SpokenWordFolderTag.parse(overrideKey: key) else { return false }
            return tag.sourceID == sourceID && !SpokenWordFolderTag.isReservedPath(tag.path)
        }
    }

    private func loadTaggedFolderFiles() {
        guard let data = try? Data(contentsOf: taggedFolderFilesURL),
              let cache = try? JSONDecoder().decode([String: TaggedFolderFiles].self, from: data) else { return }
        taggedFolderFileCache = cache
    }

    private func scheduleTaggedFolderFileSave() {
        taggedFolderFileSaveTask?.cancel()
        taggedFolderFileSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            let cache = self.taggedFolderFileCache
            let url = self.taggedFolderFilesURL
            await Task.detached(priority: .utility) {
                if cache.isEmpty {
                    try? FileManager.default.removeItem(at: url)
                } else if let data = try? JSONEncoder().encode(cache) {
                    try? data.write(to: url, options: .atomic)
                }
            }.value
        }
    }

    func folderKind(sourceID: String, path: String) -> ListeningContentKind {
        overrides[SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: path)] ?? .music
    }

    /// 保存明确的目录分类,音乐也覆盖文件扩展名与流派。
    func setFolderKind(_ kind: ListeningContentKind, sourceID: String, path: String) {
        setFolderTag(kind, sourceID: sourceID, path: path)
    }

    /// 选目录页上这一行的标签:自己的,或最近一级打了标签的上级的。`ancestors` 是浏览经过的
    /// 各级目录(外层在前),按 ID 寻址的网盘只能靠它认出上级。
    func folderTagState(
        sourceID: String,
        sourceType: MusicSourceType,
        path: String,
        ancestors: [String] = []
    ) -> SpokenWordFolderTagState {
        SpokenWordFolderTagState.resolve(
            path: path,
            ancestors: ancestors,
            sourceType: sourceType,
            tags: folderTagTable(observing: overrides)[sourceID] ?? [:]
        )
    }

    /// 在选目录页上把一个目录改成 `kind`。和上级一致就去掉自己的标签、继续跟着上级;
    /// 没有上级标签时也保存明确选择,避免音乐目录又被文件标签分走。
    func setFolderKind(
        _ kind: ListeningContentKind,
        sourceID: String,
        path: String,
        following state: SpokenWordFolderTagState
    ) {
        let stored = state.storedTag(choosing: kind)
        plog("🎧 Folder tag: source \(sourceID.prefix(8))… \(path) → \(kind.rawValue) "
            + "(own \(state.own?.rawValue ?? "none") → \(stored?.rawValue ?? "none"), "
            + "parent \(state.inherited.rawValue)\(state.inheritedFrom.map { " from \($0)" } ?? ""))")
        setFolderTag(stored, sourceID: sourceID, path: path)
    }

    /// 各源的目录标签。传进来的 `overrides` 只为让读它的视图随标签变化刷新;表按版本号缓存,
    /// 选目录页每行都要查一次,不必每行都把整张修正表扫一遍。
    private func folderTagTable(
        observing overrides: [String: ListeningContentKind]
    ) -> [String: [String: ListeningContentKind]] {
        if let cached = cachedFolderTagTable, cached.revision == nonProgressRevision { return cached.table }
        let table = SpokenWordFolderTag.folderTags(in: overrides)
        cachedFolderTagTable = (nonProgressRevision, table)
        return table
    }

    /// Whether `path` of a source is tagged as spoken word.
    func isSpokenWordFolder(sourceID: String, path: String) -> Bool {
        overrides[SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: path)] == .spokenWord
    }

    /// Tags (or untags) a scanned folder. The library is reclassified shortly
    /// after, once for a burst of changes.
    func setSpokenWordFolder(_ isSpokenWord: Bool, sourceID: String, path: String) {
        setFolderTag(isSpokenWord ? .spokenWord : nil, sourceID: sourceID, path: path)
    }

    private func setFolderTag(_ kind: ListeningContentKind?, sourceID: String, path: String) {
        let key = SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: path)
        guard overrides[key] != kind else { return }
        let wasPodcast = overrides[key] == .podcast
        let wasAmbient = overrides[key] == .ambient
        let now = Date()
        overrides[key] = kind
        ledger.overrideChangedAt[key] = now
        if wasPodcast || kind == .podcast { ledger.podcastMarkChangedAt[key] = now }
        if wasAmbient || kind == .ambient { ledger.ambientMarkChangedAt[key] = now }
        didChange(cloud: .prompt)
        scheduleFolderTagReclassification()
    }

    // MARK: - Whole-source and server-library tags

    func wholeSourceKind(sourceID: String) -> ListeningContentKind? {
        overrides[SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: SpokenWordFolderTag.wholeSourcePath)]
    }

    func setWholeSourceKind(_ kind: ListeningContentKind?, sourceID: String) {
        setFolderTag(kind, sourceID: sourceID, path: SpokenWordFolderTag.wholeSourcePath)
    }

    func libraryKind(sourceID: String, libraryID: String) -> ListeningContentKind? {
        overrides[SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: SpokenWordFolderTag.libraryPath(libraryID: libraryID))]
    }

    /// 这一库的归属有没有定过(用户选的,或第一次见到时的默认)。
    func hasSpokenWordLibraryDecision(sourceID: String, libraryID: String) -> Bool {
        let key = SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: SpokenWordFolderTag.libraryPath(libraryID: libraryID))
        return overrides[key] != nil || ledger.overrideChangedAt[key] != nil
    }

    func hasExplicitPodcastLibraryDecision(sourceID: String, libraryID: String) -> Bool {
        let key = SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: SpokenWordFolderTag.libraryPath(libraryID: libraryID))
        return ledger.podcastMarkChangedAt[key] != nil
    }

    func setLibraryKind(
        _ kind: ListeningContentKind?,
        sourceID: String,
        libraryID: String,
        marksPodcastDecision: Bool = false
    ) {
        let path = SpokenWordFolderTag.libraryPath(libraryID: libraryID)
        let key = SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: path)
        if marksPodcastDecision, ledger.podcastMarkChangedAt[key] == nil {
            ledger.podcastMarkChangedAt[key] = Date()
            if overrides[key] == kind {
                didChange(cloud: .prompt)
                scheduleFolderTagReclassification()
                return
            }
        }
        setFolderTag(kind, sourceID: sourceID, path: path)
    }

    /// 库改成「跟随来源」:去掉库标签并记下定过,之后扫描不再按库名或库类型把它默认归到有声。
    func setLibraryFollowsSource(sourceID: String, libraryID: String) {
        let key = SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: SpokenWordFolderTag.libraryPath(libraryID: libraryID))
        if overrides[key] != nil {
            setFolderTag(nil, sourceID: sourceID, path: SpokenWordFolderTag.libraryPath(libraryID: libraryID))
            return
        }
        guard ledger.overrideChangedAt[key] == nil else { return }
        ledger.overrideChangedAt[key] = Date()
        didChange(cloud: .prompt)
    }

    func registerDefaultSpokenWordLibraries(sourceID: String, libraries: [ServerLibraryDescriptor]) {
        var changed = false
        let now = Date()
        for library in libraries where library.defaultsToSpokenWord {
            let key = SpokenWordFolderTag.overrideKey(sourceID: sourceID, path: SpokenWordFolderTag.libraryPath(libraryID: library.id))
            let legacy = library.kind == .podcasts && overrides[key] == .spokenWord && ledger.podcastMarkChangedAt[key] == nil
            guard legacy || (overrides[key] == nil && ledger.overrideChangedAt[key] == nil) else { continue }
            overrides[key] = library.kind == .podcasts ? .podcast : .spokenWord
            if library.kind == .podcasts { ledger.podcastMarkChangedAt[key] = now }
            ledger.overrideChangedAt[key] = now
            changed = true
        }
        guard changed else { return }
        didChange(cloud: .prompt)
        scheduleFolderTagReclassification()
    }

    /// `pruningStaleTags: false` 只更新路径写法、不清标签(Apple TV 各源扫描范围可与手机不同)。
    func updateFolderTagSources(_ sources: [MusicSource], pruningStaleTags: Bool = true) {
        let descriptors = sources.filter { !$0.isDeleted }.map(LibraryFolderSourceDescriptor.init(source:))
        let scanned = Dictionary(
            sources.map { ($0.id, (type: $0.type, directories: $0.scannedDirectories)) },
            uniquingKeysWith: { first, _ in first }
        )
        var removed = false
        let now = Date()
        for key in overrides.keys where pruningStaleTags && SpokenWordFolderTag.isFolderKey(key) {
            // 保留整源与分库保留路径;按文件 ID 寻址的网盘目录标签也一律留着。
            guard let tag = SpokenWordFolderTag.parse(overrideKey: key),
                  !SpokenWordFolderTag.isReservedPath(tag.path),
                  let entry = scanned[tag.sourceID],
                  !entry.directories.isEmpty,
                  !entry.type.usesOpaqueDirectoryIdentifiers,
                  !entry.directories.contains(where: {
                      SourceDirectorySelectionPolicy.covers($0, tag.path, for: entry.type)
                  }) else { continue }
            switch overrides.removeValue(forKey: key) {
            case .podcast: ledger.podcastMarkChangedAt[key] = now
            case .ambient: ledger.ambientMarkChangedAt[key] = now
            default: break
            }
            ledger.overrideChangedAt[key] = now
            removed = true
        }
        let descriptorsChanged = descriptors != folderTagSources
        folderTagSources = descriptors
        let declared = Dictionary(
            sources.lazy
                .filter { !$0.isDeleted && $0.type.declaredListeningContentKind == .spokenWord }
                .map { ($0.id, $0.type) },
            uniquingKeysWith: { first, _ in first }
        )
        let declaredChanged = declared != declaredSpokenWordSources
        declaredSpokenWordSources = declared
        let opaque = Set(
            sources.lazy
                .filter { !$0.isDeleted && $0.type.usesOpaqueDirectoryIdentifiers }
                .map(\.id)
        )
        let opaqueChanged = opaque != opaqueFolderSourceIDs
        opaqueFolderSourceIDs = opaque
        // 删掉的源(含启动时从本机文件读回、其间已删的)不再留着目录。
        let bookSources = Set(
            sources.lazy
                .filter { !$0.isDeleted && $0.type.groupsBooksByScannedFolders }
                .map(\.id)
        )
        if bookSources != bookFolderSourceIDs {
            bookFolderSourceIDs = bookSources
            if reportedBookItemFolders.keys.contains(where: { !bookSources.contains($0) }) {
                reportBookItemFolders(reportedBookItemFolders.filter { bookSources.contains($0.key) })
            }
        }
        // 曲库型服务器按条目 id 合成路径, 分书时不能拿它当文件夹。曲库第一次分书之前就要报上去;
        // 之后源有增减, 书要按新的认法重新分。
        let catalogPaths = Set(
            sources.lazy
                .filter { !$0.isDeleted && !$0.type.itemPathsNameFolders }
                .map(\.id)
        )
        let catalogPathsChanged = reportedCatalogPathSourceIDs != nil
            && reportedCatalogPathSourceIDs != catalogPaths
        reportedCatalogPathSourceIDs = catalogPaths
        SpokenWordBookSourcePaths.update(catalogSourceIDs: catalogPaths)
        if removed {
            didChange(cloud: .prompt)
        } else if descriptorsChanged || declaredChanged || opaqueChanged {
            cachedFolderRules = nil
            publishSharedClassificationSnapshot()
        }
        let hasTags = overrides.keys.contains(where: SpokenWordFolderTag.isFolderKey)
        if removed || ((descriptorsChanged || opaqueChanged) && hasTags) || declaredChanged
            || catalogPathsChanged {
            scheduleFolderTagReclassification()
        }
    }

    func scheduleFolderTagReclassification() {
        folderTagRefreshTask?.cancel()
        folderTagRefreshTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            NotificationCenter.default.post(name: .primuseSpokenWordClassificationDidChange, object: nil)
        }
    }

    /// Applies an explicit kind to whole selections (a song, an album, a
    /// folder). Passing nil returns those songs to inference.
    func setKind(_ kind: ListeningContentKind?, forSongIDs songIDs: [String]) {
        guard !songIDs.isEmpty else { return }
        var changed = false
        let now = Date()
        for songID in songIDs where overrides[songID] != kind {
            let wasPodcast = overrides[songID] == .podcast
            let wasAmbient = overrides[songID] == .ambient
            overrides[songID] = kind
            // Stamped so a later correction on another device wins, and a
            // return to inference is not undone by an older override.
            ledger.overrideChangedAt[songID] = now
            if wasPodcast || kind == .podcast { ledger.podcastMarkChangedAt[songID] = now }
            if wasAmbient || kind == .ambient { ledger.ambientMarkChangedAt[songID] = now }
            changed = true
        }
        // Positions and finished marks stay when an item becomes music: only
        // spoken-word playback and the shelf read them, so they lie unused
        // until the item is marked back, and a book marked music by mistake
        // then continues where it was.
        guard changed else { return }
        didChange(cloud: .prompt)
    }

    // MARK: - Positions

    func position(forSongID songID: String) -> StoredPosition? { positions[songID] }

    func progress(forSongID songID: String) -> SpokenWordItemProgress {
        let stored = positions[songID]
        return SpokenWordItemProgress(
            knownDuration: stored?.duration, position: stored?.position,
            positionUpdatedAt: stored?.updatedAt, finishedAt: finishedAt[songID]
        )
    }

    /// 续播时往回退多少:固定的几秒(关着智能回退时),按上次听到这里过了多久(#363),或不退
    /// (暂停着落到这里、等真正开播时再按停了多久退)。
    enum ResumeRewind: Equatable {
        case fixed
        case smart(limit: TimeInterval)
        case unchanged
    }

    func resumePosition(for song: Song, rewind: ResumeRewind = .fixed) -> TimeInterval? {
        let stored = positions[song.id]
        let amount: TimeInterval
        switch rewind {
        case .fixed:
            amount = SpokenWordProgressPolicy.resumeRewind
        case .smart(let limit):
            let away = stored.map { Date().timeIntervalSince($0.updatedAt) } ?? 0
            amount = SpokenWordSmartRewindPolicy.rewind(afterAway: away, limit: limit)
        case .unchanged:
            amount = 0
        }
        if let stored, AudiobookshelfAPIProtocol.trackReference(from: song.filePath) != nil,
           stored.position.isFinite, stored.position >= 0 {
            return max(0, stored.position - amount)
        }
        return SpokenWordProgressPolicy.resumePosition(
            stored: stored?.position,
            duration: resolvedDuration(for: song),
            rewind: amount
        )
    }

    /// Records where playback is. Called on pause, track change, seek,
    /// backgrounding and on a timer while playing.
    func rememberPosition(
        _ position: TimeInterval,
        duration: TimeInterval,
        forSongID songID: String, precise: Bool = false
    ) {
        let active = precise && position.isFinite && position >= 0 && (duration <= 0 || position < duration)
        guard active || SpokenWordProgressPolicy.shouldRemember(position: position, duration: duration) else {
            // Inside the closing stretch the item counts as heard: the
            // position goes and the item is marked finished, so the book
            // moves on to the next chapter.
            if duration > 0, position.isFinite, position > 0,
               position > duration - SpokenWordProgressPolicy.completionTailThreshold {
                markFinished(true, songIDs: [songID])
            } else {
                clearPosition(forSongID: songID)
            }
            return
        }
        let stored = StoredPosition(
            position: position,
            duration: duration,
            updatedAt: Date()
        )
        guard positions[songID] != stored else { return }
        positions[songID] = stored
        ledger.positionClearedAt.removeValue(forKey: songID)
        // Listening again to a finished item keeps it finished, like a song
        // played twice; only "mark as unfinished" reopens it. The position
        // is still kept, so the replay continues where it stopped.
        evictOldestIfNeeded()
        didChange(cloud: .relaxed, progressOnly: true)
    }

    /// 按服务端顺序合并一批，保留本机更晚的决定。淘汰、通知完成之后再让播放器读取进度。
    func mergeServerProgress<Record>(
        _ entries: ArraySlice<Record>, audiobookshelf: Bool,
        resolve: (Record) -> ServerProgress?, didAdopt: (Record) -> Void
    ) -> Int {
        var adopted: [Int] = []
        var changed = false
        for index in entries.indices {
            guard let (songID, position, duration, isFinished, updatedAt) = resolve(entries[index]) else { continue }
            guard position.isFinite, position >= 0, duration.isFinite, duration >= 0 else { continue }
            let stored = StoredPosition(position: position, duration: duration, updatedAt: updatedAt)
            if let newest = lastChange(forSongID: songID), newest.timeIntervalSinceReferenceDate >= updatedAt.timeIntervalSinceReferenceDate {
                guard newest == updatedAt, remoteListeningChange(forSongID: songID) == nil else { continue }
                let matches = isFinished
                    ? finishedAt[songID] == updatedAt && positions[songID] == nil
                    : positions[songID] == stored
                guard matches else { continue }
            } else if isFinished {
                // ABS 的整书时间轴已越过这一章。独立按章上报的服务仍保留本机重听位置。
                guard finishedAt[songID] == nil || (audiobookshelf && positions[songID] != nil) else { continue }
                finishedAt[songID] = updatedAt
                ledger.unfinishedAt.removeValue(forKey: songID)
                _ = removePosition(songID, at: updatedAt)
                changed = true
            } else {
                // ABS 明确指定了所在文件，章节开头的 0 秒也必须覆盖旧位置。
                guard audiobookshelf || SpokenWordProgressPolicy.shouldRemember(position: position, duration: duration),
                      positions[songID] != stored else { continue }
                if audiobookshelf { removeFinished(songID, at: updatedAt) }
                positions[songID] = stored
                ledger.positionClearedAt.removeValue(forKey: songID)
                changed = true
            }
            remoteListeningAt[songID] = updatedAt
            adopted.append(index)
        }
        if changed {
            evictOldestIfNeeded()
            didChange(cloud: .relaxed, progressOnly: true)
        } else if !adopted.isEmpty {
            scheduleSave()
        }
        for index in adopted { didAdopt(entries[index]) }
        return adopted.count
    }

    /// 只把仍是最新决定的远端收听记录交给跨设备续播；本机手动标记不会成为换章依据。
    func remoteListeningChange(forSongID songID: String) -> Date? {
        guard let adopted = remoteListeningAt[songID], lastChange(forSongID: songID) == adopted else { return nil }
        return adopted
    }

    /// 对这一条最后一次的决定(位置、听完、清掉、取消听完)的时间。服务端带回来的按服务端的时间记。
    func lastChange(forSongID songID: String) -> Date? {
        [
            positions[songID]?.updatedAt,
            finishedAt[songID],
            ledger.positionClearedAt[songID],
            ledger.unfinishedAt[songID],
        ].compactMap { $0 }.max()
    }

    // MARK: - Finished

    func isFinished(songID: String) -> Bool { finishedAt[songID] != nil }

    func finishedDate(forSongID songID: String) -> Date? { finishedAt[songID] }

    /// Marks items heard (or not). Marking heard drops the resume position;
    /// marking unheard only clears the mark, so an item being heard again
    /// continues from where that stopped. Nothing else reopens an item.
    func markFinished(_ finished: Bool, songIDs: [String]) {
        guard !songIDs.isEmpty else { return }
        var changed = false
        let now = Date()
        for songID in songIDs {
            if finished {
                // Heard to the end again: the finish moves to now, so the
                // book sorts by when it was last heard through.
                if finishedAt[songID] == nil || positions[songID] != nil {
                    finishedAt[songID] = now
                    ledger.unfinishedAt.removeValue(forKey: songID)
                    changed = true
                }
                if removePosition(songID, at: now) { changed = true }
            } else if removeFinished(songID, at: now) {
                changed = true
            }
        }
        guard changed else { return }
        evictOldestIfNeeded()
        didChange(cloud: .prompt, progressOnly: true)
    }

    /// Removes a position as a listener's decision (a tombstone goes with
    /// it), unlike eviction or pruning, which only forget locally.
    @discardableResult
    private func removePosition(_ songID: String, at date: Date) -> Bool {
        guard positions.removeValue(forKey: songID) != nil else { return false }
        ledger.positionClearedAt[songID] = date
        return true
    }

    @discardableResult
    private func removeFinished(_ songID: String, at date: Date) -> Bool {
        guard finishedAt.removeValue(forKey: songID) != nil else { return false }
        ledger.unfinishedAt[songID] = date
        return true
    }

    // MARK: - Bookmarks

    func bookmarks(forSongID songID: String) -> [SpokenWordBookmark] {
        bookmarks[songID] ?? []
    }

    @discardableResult
    func addBookmark(_ bookmark: SpokenWordBookmark) -> Bool {
        let existing = bookmarks[bookmark.songID] ?? []
        let updated = SpokenWordBookmarkPolicy.inserting(bookmark, into: existing)
        guard updated != existing else { return false }
        bookmarks[bookmark.songID] = updated
        let now = Date()
        // The policy drops the oldest past its limit; that is a deletion too.
        let kept = Set(updated.map(\.id))
        for dropped in existing where !kept.contains(dropped.id) {
            ledger.bookmarkEditedAt.removeValue(forKey: dropped.id.uuidString)
            ledger.bookmarkDeletedAt[dropped.id.uuidString] = now
        }
        didChange(cloud: .prompt)
        return true
    }

    func removeBookmark(id: UUID, songID: String) {
        guard var list = bookmarks[songID] else { return }
        let before = list.count
        list.removeAll { $0.id == id }
        guard list.count != before else { return }
        bookmarks[songID] = list.isEmpty ? nil : list
        ledger.bookmarkEditedAt.removeValue(forKey: id.uuidString)
        ledger.bookmarkDeletedAt[id.uuidString] = Date()
        didChange(cloud: .prompt)
    }

    func renameBookmark(id: UUID, songID: String, title: String) {
        guard var list = bookmarks[songID],
              let index = list.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, list[index].title != trimmed else { return }
        list[index].title = trimmed
        bookmarks[songID] = list
        ledger.bookmarkEditedAt[id.uuidString] = Date()
        didChange(cloud: .prompt)
    }

    func clearPosition(forSongID songID: String) {
        guard removePosition(songID, at: Date()) else { return }
        didChange(cloud: .prompt, progressOnly: true)
    }

    func clearProgress(songIDs: some Sequence<String>) {
        let now = Date()
        var changed = false
        for id in songIDs {
            if removePosition(id, at: now) { changed = true }
            if removeFinished(id, at: now) { changed = true }
            remoteListeningAt.removeValue(forKey: id)
        }
        if changed { didChange(cloud: .prompt, progressOnly: true) }
    }

    // MARK: - Per-book speed

    /// The speed the listener picked for this book, nil when it follows the
    /// global spoken-word speed.
    func playbackRate(forBookID bookID: String) -> Float? { bookRates[bookID] }

    /// Stores (or with nil, forgets) a book's own speed.
    func setPlaybackRate(_ rate: Float?, forBookID bookID: String) {
        let value = rate.map(SpokenWordPlaybackRatePolicy.clamped)
        guard bookRates[bookID] != value else { return }
        bookRates[bookID] = value
        ledger.rateChangedAt[bookID] = Date()
        didChange(cloud: .prompt)
    }

    // MARK: - Archive

    var archivedBookIDs: Set<String> { Set(archivedAt.keys) }

    func isArchived(bookID: String) -> Bool { archivedAt[bookID] != nil }

    /// Archives books (or takes them back out). Listening to an archived book
    /// does not take it out; only this does.
    func setArchived(_ archived: Bool, bookIDs: [String]) {
        let now = Date()
        var changed = false
        for bookID in bookIDs {
            if archived {
                guard archivedAt[bookID] == nil else { continue }
                archivedAt[bookID] = now
                ledger.unarchivedAt.removeValue(forKey: bookID)
            } else {
                guard archivedAt.removeValue(forKey: bookID) != nil else { continue }
                ledger.unarchivedAt[bookID] = now
            }
            changed = true
        }
        guard changed else { return }
        didChange(cloud: .prompt)
    }

    // MARK: - Books regrouped under new ids

    /// The library gave books new ids (old id → new id): their speed, effects, chapter order
    /// and archive mark go with them; old ids keep theirs for devices not yet regrouped.
    func carryBookState(renames: [String: String]) {
        Self.carryDeviceBookPreferences(renames: renames)
        let affected = renames.keys.contains { bookID in
            bookRates[bookID] != nil || archivedAt[bookID] != nil
                || ledger.rateChangedAt[bookID] != nil || ledger.unarchivedAt[bookID] != nil
        }
        guard affected else { return }
        let state = SpokenWordSyncPolicy.state(from: makeRecords())
        let carried = SpokenWordSyncPolicy.carryingBookState(state, renames: renames)
        guard carried != state else { return }
        adopt(SpokenWordSyncPolicy.records(from: carried))
        scheduleCloudPush(.relaxed)
    }

    private func resolvedDuration(for song: Song) -> TimeInterval {
        // A bare row can still have a remembered duration from when it played.
        song.duration > 0 ? song.duration : (positions[song.id]?.duration ?? 0)
    }

    private func evictOldestIfNeeded() {
        let limit = SpokenWordProgressPolicy.maximumRememberedItems
        if positions.count > limit {
            let ordered = positions.sorted { $0.value.updatedAt < $1.value.updatedAt }
            for (songID, _) in ordered.prefix(positions.count - limit) {
                positions.removeValue(forKey: songID)
                if finishedAt[songID] == nil { remoteListeningAt[songID] = nil }
            }
        }
    }

    // MARK: - Persistence

    func didChange(cloud urgency: CloudUrgency?, progressOnly: Bool = false) {
        revision &+= 1
        if !progressOnly {
            nonProgressRevision &+= 1
            publishSharedClassificationSnapshot()
        }
        scheduleSave()
        if let urgency { scheduleCloudPush(urgency) }
        NotificationCenter.default.post(name: .primuseSpokenWordDidChange, object: nil)
    }

    private func load() {
        guard let data = try? Data(contentsOf: localWrites.url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        overrides = SpokenWordOverrideStorage.overrides(
            from: payload.overrides,
            podcastSongIDs: Set(payload.podcastSongIDs ?? []),
            ambientSongIDs: Set(payload.ambientSongIDs ?? [])
        )
        positions = payload.positions
        bookmarks = payload.bookmarks ?? [:]
        finishedAt = payload.finishedAt ?? [:]
        bookRates = payload.bookRates ?? [:]
        archivedAt = payload.archivedAt ?? [:]
        ledger = payload.ledger ?? SpokenWordSyncLedger()
        remoteListeningAt = payload.remoteListeningAt ?? [:]
    }

    private func scheduleSave() {
        saveGeneration &+= 1
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.persistLocally(waitForWrite: false)
        }
    }

    /// 主线程只取快照，覆盖项转换、远端时间戳校验和编码都在写入队列完成。
    func persistLocally(waitForWrite: Bool = true) {
        if let pending = saveTask {
            pending.cancel()
            saveTask = nil
            localWrites.enqueue { [overrides, positions, bookmarks, finishedAt, bookRates, archivedAt, ledger, remoteListeningAt] in
                let confirmed = remoteListeningAt.filter { id, stamp in
                    [positions[id]?.updatedAt, finishedAt[id], ledger.positionClearedAt[id], ledger.unfinishedAt[id]]
                        .compactMap { $0 }.max() == stamp
                }
                return try JSONEncoder().encode(Payload(
                    overrides: SpokenWordOverrideStorage.storedValues(overrides), positions: positions, bookmarks: bookmarks,
                    finishedAt: finishedAt, bookRates: bookRates, archivedAt: archivedAt,
                    podcastSongIDs: SpokenWordOverrideStorage.podcastIDs(overrides).sorted(),
                    ambientSongIDs: SpokenWordOverrideStorage.ambientIDs(overrides).sorted(),
                    ledger: ledger, remoteListeningAt: confirmed
                ))
            }
        }
        if waitForWrite { localWrites.flush() }
    }

    func flush(waitForWrites: Bool = true) {
        if waitForWrites, let urgency = pendingCloudUrgency { scheduleCloudPush(urgency, immediately: true) }
        persistLocally(waitForWrite: waitForWrites)
        if let pending = bookItemFolderSaveTask {
            pending.cancel()
            bookItemFolderSaveTask = nil
            saveBookItemFolders()
        }
    }

    // MARK: - iCloud

    private var makeRecords: @Sendable () -> SpokenWordLocalRecords {
        { [positions, finishedAt, bookmarks, overrides, bookRates, archivedAt, ledger] in
            SpokenWordLocalRecords(
                positions: positions.mapValues { .init(position: $0.position, duration: $0.duration, updatedAt: $0.updatedAt) },
                finishedAt: finishedAt, bookmarks: bookmarks, overrides: SpokenWordOverrideStorage.storedValues(overrides),
                bookRates: bookRates, archivedAt: archivedAt, podcastSongIDs: SpokenWordOverrideStorage.podcastIDs(overrides),
                ambientSongIDs: SpokenWordOverrideStorage.ambientIDs(overrides), ledger: ledger
            )
        }
    }

    func finishSceneWrites() async {
        if pendingCloudUrgency != nil {
            cloudPushTask?.cancel()
            cloudPushTask = nil
            pendingCloudUrgency = nil
            await reconcileCloud()
        } else {
            await cloudPushTask?.value
        }
        persistLocally(waitForWrite: false)
        await localWrites.finishPendingWrites()
        await bookItemFolderWriteTask?.value
    }

    /// 合并期间自己或另一台设备可能已经前进。两份输入都没变才能回写，否则重新排队。
    func mergeBeforeBackgroundUpload(read: () -> Data?, publish: (Data) -> Void) async -> Bool {
        let generation = saveGeneration
        let snapshot = makeRecords
        let data = read()
        let result = await Task.detached(priority: .utility) {
            let remote = SpokenWordSyncPolicy.decode(data) ?? .empty
            let merged = SpokenWordSyncPolicy.merge(SpokenWordSyncPolicy.state(from: snapshot()), remote)
            let now = Date()
            let local = SpokenWordSyncPolicy.records(from: SpokenWordSyncPolicy.retained(merged, now: now))
            return (local, Self.uploadData(merged, over: remote, now: now), remote)
        }.value
        guard !Task.isCancelled, read() == data, generation == saveGeneration else { return false }
        adopt(result.0)
        confirmRemotePositions(result.2)
        if let upload = result.1 { publish(upload) }
        return true
    }

    /// 进度攒 90 秒，手动操作几秒内提交。
    private func scheduleCloudPush(_ urgency: CloudUrgency, immediately: Bool = false) {
        guard syncsThroughICloud else { return }
        if !immediately, let pending = pendingCloudUrgency, pending >= urgency, cloudPushTask != nil { return }
        pendingCloudUrgency = max(pendingCloudUrgency ?? urgency, urgency)
        cloudPushTask?.cancel()
        let delay = urgency == .prompt ? Self.promptCloudPushDelay : Self.relaxedCloudPushDelay
        cloudPushTask = Task { [weak self] in
            if !immediately { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            pendingCloudUrgency = nil
            await reconcileCloud()
        }
    }

    private func mergeCloudCopy() {
        guard UserDefaults.standard.data(forKey: Self.cloudStorageKey) != nil else { return }
        Task { [weak self] in await self?.reconcileCloud() }
    }

    private func reconcileCloud() async {
        guard syncsThroughICloud else { return }
        let applied = await mergeBeforeBackgroundUpload(
            read: { UserDefaults.standard.data(forKey: Self.cloudStorageKey) }, publish: publish
        )
        if !applied, !Task.isCancelled { scheduleCloudPush(.prompt) }
    }

    func mergeCloudState(_ remote: SpokenWordSyncState) {
        let merged = SpokenWordSyncPolicy.merge(SpokenWordSyncPolicy.state(from: makeRecords()), remote)
        adopt(SpokenWordSyncPolicy.records(from: SpokenWordSyncPolicy.retained(merged, now: Date())))
        confirmRemotePositions(remote)
    }

    private func confirmRemotePositions(_ remote: SpokenWordSyncState) {
        var confirmed = false
        // 完成标记也可能是手动设置的；只有云端位置与合并后的最新收听记录一致才确认来源。
        for (songID, register) in remote.positions {
            guard let value = register.value,
                  positions[songID] == StoredPosition(position: value.position, duration: value.duration,
                                                       updatedAt: register.stamp),
                  lastChange(forSongID: songID) == register.stamp,
                  remoteListeningChange(forSongID: songID) == nil else { continue }
            remoteListeningAt[songID] = register.stamp
            confirmed = true
        }
        if confirmed {
            scheduleSave()
            NotificationCenter.default.post(name: .primuseRemoteListeningProgressDidChange, object: self)
        }
    }

    /// Replaces the local dictionaries with a merged state when it differs.
    private func adopt(_ records: SpokenWordLocalRecords) {
        let nextPositions = records.positions.mapValues {
            StoredPosition(position: $0.position, duration: $0.duration, updatedAt: $0.updatedAt)
        }
        let nextOverrides = SpokenWordOverrideStorage.overrides(
            from: records.overrides,
            podcastSongIDs: records.podcastSongIDs,
            ambientSongIDs: records.ambientSongIDs
        )
        let overridesChanged = nextOverrides != overrides || records.ledger.podcastMarkChangedAt != ledger.podcastMarkChangedAt
        let contentChanged = nextPositions != positions
            || records.finishedAt != finishedAt
            || records.bookmarks != bookmarks
            || overridesChanged
            || records.bookRates != bookRates
            || records.archivedAt != archivedAt
        let progressOnly = !overridesChanged
            && records.bookmarks == bookmarks
            && records.bookRates == bookRates
            && records.archivedAt == archivedAt
        guard contentChanged || records.ledger != ledger else { return }
        positions = nextPositions
        finishedAt = records.finishedAt
        bookmarks = records.bookmarks
        overrides = nextOverrides
        bookRates = records.bookRates
        archivedAt = records.archivedAt
        ledger = records.ledger
        guard contentChanged else {
            scheduleSave()
            return
        }
        didChange(cloud: nil, progressOnly: progressOnly)
        if overridesChanged {
            NotificationCenter.default.post(name: .primuseSpokenWordClassificationDidChange, object: nil)
        }
    }

    private nonisolated static func uploadData(_ merged: SpokenWordSyncState, over remote: SpokenWordSyncState, now: Date) -> Data? {
        let upload = SpokenWordSyncPolicy.uploadState(SpokenWordSyncPolicy.pruned(merged, now: now))
        return upload == remote ? nil : SpokenWordSyncPolicy.encode(upload)
    }

    private func publish(_ data: Data) {
        UserDefaults.standard.set(data, forKey: Self.cloudStorageKey)
        CloudKVSSync.shared.markChanged(key: Self.cloudStorageKey)
    }
}

extension Notification.Name {
    static let primuseRemoteListeningProgressDidChange = Notification.Name("primuse.remoteListeningProgressDidChange")
    static let primuseSpokenWordDidChange = Notification.Name("primuse.spokenWordDidChange")
    /// Posted when kind corrections arrived from another device, so the
    /// library can re-run the music / spoken-word split.
    static let primuseSpokenWordClassificationDidChange =
        Notification.Name("primuse.spokenWordClassificationDidChange")
}

extension SpokenWordSmartRewindPolicy {
    /// 「回退上限」各档的显示:不到一分钟按秒写,其余按分钟写。
    static func limitLabel(_ seconds: Int) -> String {
        seconds < 60
            ? String(format: String(localized: "seconds_value_format"), seconds)
            : String(format: String(localized: "minutes_value_format"), seconds / 60)
    }
}
