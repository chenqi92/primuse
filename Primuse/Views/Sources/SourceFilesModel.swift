import Foundation
import Observation
import PrimuseKit

/// 一个源的文件页共用:曲库里这个源的歌按路径建好的索引。进下一层不重建,
/// 改名、删除、扫完一次之后重建。
///
/// 歌曲模型不在内存里时(真放掉、这次启动没装)从曲库目录答(U12):各目录的歌数按路径流式数一遍(只留每个目录一个数),
/// 每一层列出来的文件是哪几首按这些路径查(`listed`),目录变了按这个源的令牌重答;页面不再为此占用模型。
/// 目录答不了(读不了、读失败、一层的文件多于物化上限)时 `catalogCannotAnswer`:页面占用模型、装回来按原来的建。
@MainActor
@Observable
final class SourceFilesModel {
    let sourceID: String
    private(set) var index = SourceFileBrowserPolicy.LibraryIndex()
    private(set) var songsByPath: [String: [Song]] = [:]
    /// 第一次建好之前不说哪首「还没入库」,免得一进来整页先闪一遍橙字。
    private(set) var isLoaded = false
    /// 每重建一次加一。
    private(set) var revision = 0
    /// 正在文件页里勾选扫描目录时,记着开始勾之前的目录;点「完成」或离开文件页时
    /// 按前后差异重扫。各级目录页共用这一份,进下一层也还在勾选。
    private(set) var scopeEditingBaseline: [String]?
    /// 根页此刻在不在屏幕上。推进、返回时系统偶尔让它先消失再出现一下,
    /// 离开后过一会儿还不在,才算真的退出了文件页。
    @ObservationIgnored var isRootVisible = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// 这个源在本机占了多少:根页头上的大小和下面「本机占用」一段共用。
    let storage: SourceStorageUsageModel
    /// 这一份是从曲库目录答的(模型不在内存里)。
    private(set) var readsTheCatalog = false
    /// 目录答不了:页面占用模型,装回来按原来的建(U12)。
    private(set) var catalogCannotAnswer = false
    /// 从目录答时,按目录的歌数到了没有(没到时目录行不写数,不写成 0)。
    private(set) var countsAnswered = false
    /// 开着的各层列出来的文件(按这一层的路径),目录变了按它们重查。
    @ObservationIgnored private var listedPaths: [String: [String]] = [:]
    @ObservationIgnored private var listingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var catalogFollow: (listener: UUID, revisions: LibraryCatalogRevisions)?
    @ObservationIgnored private var catalogToken: UInt64?
    @ObservationIgnored private var catalogRefresh: Task<Void, Never>?
    @ObservationIgnored private var countsFolders = true

    init(sourceID: String) {
        self.sourceID = sourceID
        storage = SourceStorageUsageModel(sourceID: sourceID)
    }
}

extension SourceFilesModel {
    var isEditingScope: Bool { scopeEditingBaseline != nil }

    func beginScopeEditing(directories: [String]) {
        guard scopeEditingBaseline == nil else { return }
        scopeEditingBaseline = directories
        plog("🗂️ Source files scope editing began source=\(sourceID.prefix(8)) dirs=\(directories.count)")
    }

    /// 结束勾选,交回开始时的目录;本来没在勾选时为 nil。
    func endScopeEditing() -> [String]? {
        defer { scopeEditingBaseline = nil }
        return scopeEditingBaseline
    }

    func refresh(library: MusicLibrary, countsFolders: Bool) {
        refreshTask?.cancel()
        self.countsFolders = countsFolders
        if !library.isReady {
            refreshFromTheCatalog(library: library)
            return
        }
        leaveTheCatalog()
        // crash-pattern: allow legacy-library-api 只在模型在内存里时(原来的读法,随模型一起从 SourceFilesView 挪过来)
        let songs = library.visibleSongs(forSourceID: sourceID)
        refreshTask = Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                (
                    index: SourceFileBrowserPolicy.LibraryIndex(
                        songPaths: songs.map(\.filePath),
                        countsFolders: countsFolders
                    ),
                    byPath: Dictionary(grouping: songs, by: \.filePath)
                )
            }.value
            guard !Task.isCancelled, let self else { return }
            self.index = built.index
            self.songsByPath = built.byPath
            self.isLoaded = true
            self.revision &+= 1
        }
    }

    func songs(atPath path: String) -> [Song] {
        songsByPath[path] ?? []
    }

    /// 这个目录里(含子目录)已入库的歌,按路径自然排序。
    func songs(underFolder path: String) -> [Song] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let isRoot = path == "/" || path.isEmpty
        return songsByPath
            .filter { isRoot || $0.key.hasPrefix(prefix) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .flatMap(\.value)
    }
}

// MARK: - 歌曲模型不在内存里时(U12)

extension SourceFilesModel {
    /// 一层同时至多物化几首(多了就答不了,页面占用模型)。测试里改小。
    static var listingSongLimit = LibraryScale.maxMaterializedRows
    /// 开着的各层合起来至多留几首;多了只留最近列的那一层。
    static let listedSongBudget = 20_000

    /// 目录行上的歌数。从目录答、计数还没到时(或目录答不了时)nil(不写成 0);模型在内存里同原来。
    func folderCount(_ path: String) -> Int? {
        if catalogCannotAnswer || (readsTheCatalog && !countsAnswered) { return nil }
        return index.songCount(inFolder: path)
    }

    /// 页面要不要替自己占用模型:只在模型不在内存里、目录又答不了的时候。
    func needsTheSongModel(_ library: MusicLibrary) -> Bool {
        !library.isReady && (catalogCannotAnswer || library.readableCatalogReader == nil)
    }

    /// 一层列出来了:记下它的文件,从目录答时查这些文件是曲库里的哪几首。原样交回列表(页面照旧摆它)。
    func listed(
        _ listing: SourceFileBrowserPolicy.Listing, at location: String, library: MusicLibrary
    ) -> SourceFileBrowserPolicy.Listing {
        let paths = listing.audioFiles.map(\.entry.path)
        listedPaths[location] = paths
        if readsTheCatalog, let reader = library.readableCatalogReader {
            loadListing(location, paths: paths, reader: reader)
        }
        return listing
    }

    /// 「播放这个文件夹」的队列。模型在内存里同原来(`songs(underFolder:)`);从目录答时按同一个先后从目录取,
    /// 太多(超过物化上限)或读失败时占用模型照原来取;都不行是 nil(不放,不当成空文件夹)。
    func queue(underFolder path: String, library: MusicLibrary) async -> [Song]? {
        if library.isReady { return songs(underFolder: path) }
        if readsTheCatalog, let reader = library.readableCatalogReader {
            let sourceID = sourceID
            do {
                let songs = try await reader.read { catalog -> [Song]? in
                    guard let rowids = try catalog.sourceFolderQueueRowids(sourceID: sourceID, folder: path) else { return nil }
                    return try catalog.songs(rowids: rowids)
                }
                if let songs { return songs }
            } catch {
                plog("🗂️ Source folder queue from the catalog failed source=\(sourceID.prefix(8)): \(error)")
            }
        }
        // crash-pattern: allow legacy-library-api 只在模型在内存里时(占用模型装回来之后,同原来按这个源的歌建)
        return await SongModelArrayRead.read(library) { Self.folderSongs(library.visibleSongs(forSourceID: self.sourceID), under: path) }
    }

    /// 同 `songs(underFolder:)`,在给的歌上算(模型装回来之后,页面那一份可能是从目录答的、只有列过的文件)。
    private static func folderSongs(_ songs: [Song], under path: String) -> [Song] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let isRoot = path == "/" || path.isEmpty
        return Dictionary(grouping: songs, by: \.filePath)
            .filter { isRoot || $0.key.hasPrefix(prefix) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .flatMap(\.value)
    }

    private func refreshFromTheCatalog(library: MusicLibrary) {
        guard let host = library.catalogHost, host.revisions.isReadable else {
            // 目录读不了:页面占用模型;装回来后页面再叫一次 `refresh`。
            catalogCannotAnswer = true
            return
        }
        readsTheCatalog = true
        catalogCannotAnswer = false
        follow(host.revisions, library: library)
        catalogToken = host.revisions.token(forSourceID: sourceID)
        let reader = host.reader
        let sourceID = sourceID
        let countsFolders = countsFolders
        refreshTask = Task { [weak self] in
            do {
                let counts = countsFolders
                    ? try await reader.readCancellable { catalog, cancellation in
                        try catalog.sourceFolderSongCounts(sourceID: sourceID, isCancelled: { cancellation.isCancelled })
                    }
                    : SourceFileBrowserPolicy.LibraryIndex()
                guard !Task.isCancelled, let self else { return }
                self.index = counts
                self.countsAnswered = true
                self.revision &+= 1
            } catch is CancellationError {
                return
            } catch {
                plog("🗂️ Source folder counts from the catalog failed source=\(sourceID.prefix(8)): \(error)")
                self?.catalogCannotAnswer = true
            }
        }
        for (location, paths) in listedPaths {
            loadListing(location, paths: paths, reader: reader)
        }
    }

    /// 这一层的文件是曲库里的哪几首;查好之前这一层不说「还没入库」(`isLoaded`)。答不了时页面占用模型。
    private func loadListing(_ location: String, paths: [String], reader: LibraryCatalogReader) {
        listingTasks[location]?.cancel()
        isLoaded = false
        let sourceID = sourceID
        let limit = Self.listingSongLimit
        listingTasks[location] = Task { [weak self] in
            let answer: [Song]??
            do {
                answer = try await reader.read { try $0.songs(sourceID: sourceID, filePaths: paths, limit: limit) }
            } catch {
                plog("🗂️ Source file rows from the catalog failed source=\(sourceID.prefix(8)): \(error)")
                answer = .some(nil)
            }
            guard !Task.isCancelled, let self else { return }
            self.listingTasks[location] = nil
            guard let songs = answer ?? nil else {
                self.catalogCannotAnswer = true
                return
            }
            self.adopt(songs, paths: paths, location: location)
        }
    }

    private func adopt(_ songs: [Song], paths: [String], location: String) {
        var byPath = songsByPath
        if byPath.values.reduce(0, { $0 + $1.count }) + songs.count > Self.listedSongBudget {
            // 开过的层太多:只留这一层。
            byPath = [:]
            listedPaths = listedPaths.filter { $0.key == location }
        }
        for path in paths { byPath[path] = nil }
        for (path, group) in Dictionary(grouping: songs, by: \.filePath) { byPath[path] = group }
        songsByPath = byPath
        isLoaded = listingTasks.isEmpty
        revision &+= 1
    }

    /// 从目录答时跟着这个源在目录里的令牌:变了(扫描、改名、删除写进目录)等 300 毫秒再重答。
    private func follow(_ revisions: LibraryCatalogRevisions, library: MusicLibrary) {
        guard catalogFollow == nil else { return }
        let listener = revisions.addListener { [weak self, weak library] _ in
            guard let self, let library else { return false }
            guard self.readsTheCatalog, !library.isReady,
                  revisions.token(forSourceID: self.sourceID) != self.catalogToken else { return true }
            self.catalogRefresh?.cancel()
            self.catalogRefresh = Task { [weak self, weak library] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, let library, self.readsTheCatalog, !library.isReady else { return }
                self.refresh(library: library, countsFolders: self.countsFolders)
            }
            return true
        }
        catalogFollow = (listener, revisions)
    }

    /// 模型回来了、按原来的建:目录那一份的状态清掉。
    private func leaveTheCatalog() {
        guard readsTheCatalog || catalogCannotAnswer || catalogFollow != nil else { return }
        readsTheCatalog = false
        catalogCannotAnswer = false
        countsAnswered = false
        catalogRefresh?.cancel()
        for task in listingTasks.values { task.cancel() }
        listingTasks = [:]
        if let follow = catalogFollow { follow.revisions.removeListener(follow.listener) }
        catalogFollow = nil
    }
}
