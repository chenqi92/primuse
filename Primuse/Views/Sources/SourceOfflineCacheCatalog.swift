import Foundation
import Observation
import PrimuseKit

/// 音乐源卡片「全部下载」要下的歌(U11)。模型在内存里时照旧是 `playableSongs(forSourceID:)` 那一份数组;不在内存里
/// (放掉了,或这次启动没装)时点下去那一刻只记下是哪个源,确认框之前从曲库目录取这个源的可播歌曲的行号、按页估算
/// (`OfflineSourceCachePages`),开始下载后也按页取。目录答不出时不弹确认框、什么都不下,不当成这个源一首没有。
enum SourceCacheSongs: Sendable {
    case songs([Song])
    /// 还没问目录。
    case catalog(sourceID: String)
    /// 目录给出的行号与估算时算好的这一轮起点。
    case pages(OfflineSourceCachePages, tally: OfflineSourceCacheTally)

    /// 点下「全部下载」那一刻:模型在内存里时照旧取整源的可播歌曲,不在时只记下源。
    @MainActor
    static func forSource(_ sourceID: String, library: MusicLibrary) -> SourceCacheSongs {
        guard SourceCachePlayableSources.readsTheCatalog(library) else {
            return .songs(library.playableSongs(forSourceID: sourceID))
        }
        return .catalog(sourceID: sourceID)
    }

    /// 确认框要的估算(与要下的歌一起);目录答不出时 nil。模型在内存里时与原来同一个调用。
    @MainActor
    func prepared(
        library: MusicLibrary, sourceManager: SourceManager
    ) async -> (songs: SourceCacheSongs, estimate: SourceManager.OfflineSourceCacheEstimate)? {
        let pages: OfflineSourceCachePages
        switch self {
        case .songs(let songs):
            return (self, await sourceManager.offlineSourceCacheEstimate(for: songs))
        case .catalog(let sourceID):
            guard let plan = await OfflineSourceCachePages.plan(sourceID: sourceID, library: library) else { return nil }
            pages = plan
        case .pages(let plan, _):
            pages = plan
        }
        guard let estimated = await sourceManager.offlineSourceCacheEstimate(for: pages) else { return nil }
        return (.pages(pages, tally: estimated.tally), estimated.estimate)
    }

    /// 开始下载。模型在内存里时与原来同一个调用;目录那一份按页下。
    @MainActor
    func download(sourceID: String, sourceName: String, sourceManager: SourceManager) async -> OfflineDownloadBatchResult {
        switch self {
        case .songs(let songs):
            return await sourceManager.downloadSourceForOffline(sourceID: sourceID, sourceName: sourceName, songs: songs)
        case .pages(let pages, let tally):
            return await sourceManager.downloadSourceForOffline(
                sourceID: sourceID, sourceName: sourceName, pages: pages, tally: tally
            )
        case .catalog:
            // 确认之前已经换成 `.pages`;走不到这里。什么都不下,也不弹「完成」。
            var result = OfflineDownloadBatchResult(requestedCount: 0, completedCount: 0, failedCount: 0, inProgressCount: 0, byteCount: 0)
            result.wasCancelled = true
            return result
        }
    }
}

/// 卡片上「全部下载」(以及「浏览文件夹」)显示与否:这个源有没有能放的歌。模型在内存里时照旧读
/// `sourceIDsWithPlayableSongs`;不在内存里(可用)时问曲库目录(每个源可播歌曲的首数,与源的个数同阶),
/// 跟着目录变化在主线程外重读;还没答出、答不出时当作「有」(不知道不是没有,按钮留着,点下去目录答不出就什么都不下)。
/// 卡片只读这一份集合,不读目录修订号:扫描期间修订号一秒变几回,读了整张卡片就跟着重建。
@MainActor
@Observable
final class SourceCachePlayableSources {
    /// 目录答出的、有可播歌曲的源;nil:还没答出。
    private(set) var sourceIDs: Set<String>?
    @ObservationIgnored private var hostID: ObjectIdentifier?
    @ObservationIgnored private weak var library: MusicLibrary?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var following = false

    init() {}
}

extension SourceCachePlayableSources {
    static let shared = SourceCachePlayableSources()

    static func readsTheCatalog(_ library: MusicLibrary) -> Bool {
        library.isUsable && library.catalogHost != nil
    }

    func hasPlayableSongs(_ sourceID: String, library: MusicLibrary) -> Bool {
        guard Self.readsTheCatalog(library) else { return library.sourceIDsWithPlayableSongs.contains(sourceID) }
        follow(library)
        return sourceIDs?.contains(sourceID) ?? true
    }

    /// 看得见的下载按钮问这一个:目录还没答出时按源自己记的首数,空源上不会先闪出一颗按钮、答出来又收走。
    func hasPlayableSongsToOffer(_ source: MusicSource, library: MusicLibrary) -> Bool {
        let answer = hasPlayableSongs(source.id, library: library)
        guard Self.readsTheCatalog(library), sourceIDs == nil else { return answer }
        return source.songCount > 0
    }

    /// 测试用:等这一轮读完。
    func waitForAnswer() async {
        while let task { await task.value }
    }

    private func follow(_ library: MusicLibrary) {
        guard let host = library.catalogHost else { return }
        self.library = library
        let id = ObjectIdentifier(host)
        guard hostID != id || !following else { return }
        if hostID != id { sourceIDs = nil }
        hostID = id
        following = true
        observe(host)
        reload(host)
    }

    /// 目录可读与否、歌曲与成员变了就重读(源的启用、停用会让整个目录变)。模型装回来以后卡片照旧读那份集合,
    /// 这里不再跟(扫描期间不白读),下次又从目录答时再跟上。
    private func observe(_ host: LibraryCatalogHost) {
        withObservationTracking {
            let revisions = host.revisions
            _ = revisions.isReadable
            _ = revisions.songs
            _ = revisions.membership
            _ = revisions.everything
        } onChange: { [weak self, weak host] in
            Task { @MainActor in
                guard let self, let host, self.hostID == ObjectIdentifier(host) else { return }
                guard let library = self.library, Self.readsTheCatalog(library) else {
                    self.following = false
                    return
                }
                self.observe(host)
                self.reload(host)
            }
        }
    }

    /// 同一时刻只读一份;读的途中又变了,读完再来一次。读失败留着上一份。
    private func reload(_ host: LibraryCatalogHost) {
        guard task == nil else {
            pending = true
            return
        }
        pending = false
        let reader = host.reader
        let id = ObjectIdentifier(host)
        task = Task { @MainActor [weak self] in
            let counts = try? await reader.read {
                try $0.songCountsBySource(LibrarySongScope(playableOnly: true))
            }
            guard let self else { return }
            self.task = nil
            guard self.hostID == id else { return }
            if let counts {
                let next = Set(counts.filter { $0.value > 0 }.keys)
                if next != self.sourceIDs { self.sourceIDs = next }
            }
            if self.pending { self.reload(host) }
        }
    }
}
