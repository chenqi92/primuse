#if os(iOS)
import Foundation
import Observation
import PrimuseKit

// 手机上 CarPlay 编辑器(设置 → CarPlay)在歌曲模型不在内存里时的整库清单(U11)。模型在内存里时编辑器照旧读整库投影
// (`CarPlayEditorCatalog.project`);不在时那份投影从曲库目录取,只有首页各块要的那一点(C2),整库的歌、专辑、艺人不在里面。
// 这里补上编辑器要的那几样:「添加内容」的歌与专辑候选(分页、带查找),预览里各分页的前几项、艺人 / 歌单 / 专辑 / 文件夹那一页的歌、
// 搜索结果。内容与先后与投影里的相同:歌按资料库歌曲页「按标题」的先后(`songKeysByTitle`,投影里是 `SongListSnapshotBuilder`
// 的 `.title`),专辑、艺人按 `localizedStandardCompare`、同名保持原来的先后;每一项的写法也相同。

/// 「添加内容」的歌或专辑候选:整份按标题排好的行号 / 键(歌是资料库「按标题」的先后,专辑按 `localizedStandardCompare`),
/// 查找时只读标题列筛(同 `localizedStandardContains`),
/// 候选项按页物化。同投影里的 `searchItems[.song]` / `searchItems[.album]` 再按查找词筛。
struct CarPlayPickerCatalogQuery: LibraryListQuery {
    let kind: CarPlayLayoutItem.Kind
    /// 去掉两端空白的查找词;空:不筛。
    let query: String
    /// 歌的整份标题顺序按目录修订号记在这里(选歌页一份,U12);nil:每次都排。
    var songOrder: CarPlayPickerSongOrder?

    var listsSongs: Bool { kind != .album }

    func fetchRows(_ catalog: LibraryCatalog) throws -> LibraryListRows {
        let query = query
        let matches: (String) -> Bool = { $0.localizedStandardContains(query) }
        switch kind {
        case .album:
            let list = try catalog.albumKeysByStandardTitle()
            let keys = query.isEmpty ? list.keys : try catalog.albumKeys(list.keys, whereTitle: matches)
            return LibraryListRows(ids: keys, sections: [], revision: list.revision)
        default:
            let list = try songOrder?.songKeys(in: catalog) ?? catalog.songKeysByTitle()
            let rowids = query.isEmpty ? list.keys : try catalog.songRowids(list.keys, whereTitle: matches)
            return LibraryListRows(ids: rowids, sections: [], revision: list.revision)
        }
    }

    func materialize(_ ids: [Int32], catalog: LibraryCatalog, rowCache: LibraryRowCache) throws -> [Int32: CarPlayLayoutItem] {
        var result: [Int32: CarPlayLayoutItem] = [:]
        switch kind {
        case .album:
            for (key, album) in try LibraryAlbumListQuery(visibleOnly: true).materialize(ids, catalog: catalog, rowCache: rowCache) {
                result[key] = CarPlayLayoutItem(id: album.id, kind: .album, targetID: album.id, title: album.displayTitle)
            }
        default:
            for (rowid, song) in zip(ids, try rowCache.songs(forRowids: ids, in: catalog)) {
                guard let song else { continue }
                result[rowid] = CarPlayLayoutItem(id: song.id, kind: .song, targetID: song.id, title: song.title)
            }
        }
        return result
    }

    /// 标题、成员一变先后就可能变:都重排(列表模型防抖,连着变的时候停下来才排一次)。
    func isAffected(by change: LibraryCatalogChange) -> Bool { true }
}

/// 「添加内容」歌曲候选的整份标题顺序,按目录修订号记住(U12):打开、换查找词、目录静下来一秒后都要这一份,
/// 目录没变(修订号相同)就用上一次排好的。现在按存下来的二进制键排(资料库「按标题」的先后,10 万首几十毫秒),
/// 以前按 `localizedStandardCompare` 整列排在 50 万首上要几秒。只留一份行号(4 字节一首),跟着选歌页走,
/// 页面关了就放掉。先后就是 `songKeysByTitle` 排出来的那一份。
final class CarPlayPickerSongOrder: @unchecked Sendable {
    private let lock = NSLock()
    private var memo: (catalog: ObjectIdentifier, list: LibraryCatalogKeyList)?
    private var sortCount = 0

    /// 整份排过几次(测试用)。
    var sorts: Int { lock.withLock { sortCount } }

    /// 主线程外调用(列表模型的读)。修订号与上次排的那份相同就直接给;排好的那份带着它自己读到的修订号。
    func songKeys(in catalog: LibraryCatalog) throws -> LibraryCatalogKeyList {
        let identity = ObjectIdentifier(catalog)
        let revision = try catalog.revision()
        if let memo = lock.withLock({ memo }), memo.catalog == identity, memo.list.revision == revision {
            return memo.list
        }
        let list = try catalog.songKeysByTitle()
        lock.withLock {
            memo = (identity, list)
            sortCount += 1
        }
        return list
    }
}

struct CarPlayPickerCatalogKey: Hashable, Sendable {
    let kind: CarPlayLayoutItem.Kind
    let query: String
}

typealias CarPlayPickerCatalogList = LibraryCatalogBrowseList<CarPlayPickerCatalogQuery, CarPlayPickerCatalogKey>

extension CarPlayEditorCatalog.Snapshot {
    /// 从曲库目录取的那份(模型不在内存里时),记上是第几份:编辑器按它换整库清单的答案。
    func fromTheCatalog(_ generation: Int) -> Self {
        var copy = self
        copy.catalogGeneration = generation
        return copy
    }
}

/// 编辑器预览里的整库清单,模型不在内存里时从曲库目录取:主线程外读,按首页投影的代(`catalogGeneration`,
/// 跟着目录变)记住;换了代先留着上一份、读好再换。还没答出、答不出时 nil(预览摆转圈,不摆「没有内容」)。
/// 同一份同时只读一次。
@MainActor
@Observable
final class CarPlayEditorPreviewLists {
    /// 有新答案就变:预览据此重画。
    private(set) var revision = 0
    @ObservationIgnored private var answers: [Request: (generation: Int, answer: Answer)] = [:]
    @ObservationIgnored private var reading: [Request: Int] = [:]
    @ObservationIgnored private weak var answeredHost: LibraryCatalogHost?
    /// 搜索要整份按标题排好的歌(与「添加内容」同一份先后),这一代排过就留着。
    @ObservationIgnored private var sortedSongs: (generation: Int, keys: ContiguousArray<Int32>)?
    @ObservationIgnored private let retry = CatalogRetryTimer()

    init() {}
}

extension CarPlayEditorPreviewLists {
    static let shared = CarPlayEditorPreviewLists()
    /// 预览各分页、详情页列出的条数(同投影里取的前几项)。
    nonisolated static let pageLimit = 60
    nonisolated static let folderSongLimit = 30

    enum Request: Hashable, Sendable {
        /// 「歌曲」分页:按标题的前 60 首。
        case songs
        /// 「专辑」分页:按标题的前 60 张。
        case albums
        /// 「艺人」分页:按名字的前 60 位(答案是艺人)。
        case artists
        /// 艺人那一页:第一署名是他的歌,库内顺序,前 60 首(同投影里按 `song.artistID` 分的组)。
        case artistSongs(String)
        /// 歌单那一页:成员里可见的前 60 首,成员的先后(重复的照列)。
        case playlistSongs(String, members: [String])
        /// 专辑那一页:专辑的可见歌曲按 `AlbumTrackOrder`,前 60 首。
        case albumSongs(String)
        /// 文件夹那一页:这一层的歌里可见的前 30 首,索引的先后。
        case folderSongs([String])
        /// 搜索:按标题排好的歌里标题或艺人名含这个词的前 60 首。
        case search(String)
    }

    enum Answer: Sendable {
        case items([CarPlayHomeItem])
        case artists([Artist])
    }

    /// 预览要的这一份(歌、专辑、详情、搜索)。`generation`:眼下这份首页投影的代。
    func items(_ request: Request, generation: Int, library: MusicLibrary) -> [CarPlayHomeItem]? {
        guard case .items(let items)? = answer(request, generation: generation, library: library) else { return nil }
        return items
    }

    /// 「艺人」分页:按名字的前 60 位。
    func artists(generation: Int, library: MusicLibrary) -> [Artist]? {
        guard case .artists(let artists)? = answer(.artists, generation: generation, library: library) else { return nil }
        return artists
    }

    /// 测试用:等手上在读的都读完。
    func waitForAnswers() async {
        while !reading.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func answer(_ request: Request, generation: Int, library: MusicLibrary) -> Answer? {
        _ = revision
        guard let host = library.catalogHost else { return nil }
        if answeredHost !== host {
            answers.removeAll()
            sortedSongs = nil
            answeredHost = host
        }
        let known = answers[request]
        // 目录读不了:留着上一份(没有就 nil),不去读。
        if known?.generation != generation, reading[request] != generation, host.revisions.isReadable {
            start(request, generation: generation, host: host, names: library.artistNameConfiguration)
        }
        return known?.answer
    }

    private func start(_ request: Request, generation: Int, host: LibraryCatalogHost, names: ArtistNameConfiguration) {
        reading[request] = generation
        let reader = host.reader
        let sorted = sortedSongs?.generation == generation ? sortedSongs?.keys : nil
        Task { @MainActor [weak self] in
            let startedCPU = CatalogRetry.cpuTime()
            let read = try? await reader.read { catalog in
                try Self.read(request, catalog: catalog, names: names, sortedSongs: sorted)
            }
            guard let self else { return }
            if self.reading[request] == generation { self.reading[request] = nil }
            guard self.answeredHost === host else { return }
            guard let read else {
                // 没读出来:隔一会儿让预览重画、再要一次,不然一直转圈(目录不动时这一代不会再变)。
                self.retry.failed(cost: CatalogRetry.cpuTime() - startedCPU) { [weak self] in self?.revision &+= 1 }
                return
            }
            if let keys = read.sortedSongs { self.sortedSongs = (generation, keys) }
            if (self.answers[request]?.generation ?? Int.min) <= generation {
                self.answers[request] = (generation, read.answer)
                // 这一下就会重画:等着的那次重读不用留(没读出来的那几份会跟着再要一次)。
                self.retry.succeeded()
                self.revision &+= 1
            }
        }
    }

    /// 主线程外:按投影里的写法(`CarPlayHomeCatalog.songItem` / `albumItem`,同 `project` 的每一项)拼出这一份。
    nonisolated static func read(
        _ request: Request, catalog: LibraryCatalog, names: ArtistNameConfiguration, sortedSongs: ContiguousArray<Int32>?
    ) throws -> (answer: Answer, sortedSongs: ContiguousArray<Int32>?) {
        func songItems(_ songs: [Song]) -> Answer {
            .items(songs.map { CarPlayHomeCatalog.songItem($0, names: names, queue: [$0.id]) })
        }
        /// `ids` 里可见的歌,先后不变(重复的照列),凑够 `limit` 首就停。
        func listedSongs(_ ids: [String], limit: Int) throws -> [Song] {
            var songs: [Song] = []
            var start = 0
            while start < ids.count, songs.count < limit {
                let end = min(ids.count, start + 500)
                songs += try catalog.songs(ids: Array(ids[start..<end]), scope: .visible)
                start = end
            }
            return Array(songs.prefix(limit))
        }
        switch request {
        case .songs:
            return (songItems(try catalog.songs(rowids: catalog.songKeysByTitle(limit: pageLimit).keys)), nil)
        case .albums:
            let keys = try catalog.albumKeysByStandardTitle(limit: pageLimit).keys
            return (.items(try catalog.albums(keys: keys, visibleCounts: true).map(CarPlayHomeCatalog.albumItem)), nil)
        case .artists:
            let keys = try catalog.artistKeysByStandardName(limit: pageLimit).keys
            return (.artists(try catalog.artists(keys: keys, visibleCounts: true)), nil)
        case .artistSongs(let artistID):
            return (songItems(try catalog.songs(rowids: catalog.visibleSongRowids(artistID: artistID, limit: pageLimit))), nil)
        case .playlistSongs(_, let members):
            return (songItems(try listedSongs(members, limit: pageLimit)), nil)
        case .albumSongs(let albumID):
            let rowids = try catalog.albumSongRowList(albumID: albumID).rowids
            // 整张专辑排了才知道前 60 首;比物化上限大的分段取,每段并进前 60 首里再排。
            var first: [Song] = []
            for start in stride(from: 0, to: rowids.count, by: LibraryScale.maxMaterializedRows) {
                let end = min(rowids.count, start + LibraryScale.maxMaterializedRows)
                first = Array(AlbumTrackOrder.sorted(first + (try catalog.songs(rowids: rowids[start..<end]))).prefix(pageLimit))
            }
            return (songItems(first), nil)
        case .folderSongs(let ids):
            return (songItems(try listedSongs(ids, limit: folderSongLimit)), nil)
        case .search(let query):
            let keys = try sortedSongs ?? catalog.songKeysByTitle().keys
            var found: [Song] = []
            var start = 0
            while start < keys.count, found.count < pageLimit {
                let end = min(keys.count, start + LibraryScale.maxMaterializedRows)
                for song in try catalog.songs(rowids: keys[start..<end]) where found.count < pageLimit {
                    if song.title.localizedStandardContains(query)
                        || (song.displayArtistName(configuration: names)?.localizedStandardContains(query) ?? false) {
                        found.append(song)
                    }
                }
                start = end
            }
            return (songItems(found), keys)
        }
    }
}
#endif
