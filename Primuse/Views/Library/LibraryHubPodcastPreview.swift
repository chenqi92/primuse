import Foundation
import Observation
import PrimuseKit

/// 资料库入口「播客」那一行的本机单集小封面(至多 3 集、各在不同节目里)。在主线程外从曲库目录读好留在这里,
/// 视图求值时只拿这一份,不读目录(以前每次求值都在主线程上读三趟目录,启动时连接被整库导出占着就一直等)。
/// 目录的书修订号、目录可不可读、停用的源、本机移除这几样变了才重读;读的期间和读不出来时显示上一份。
@MainActor
@Observable
final class LibraryHubPodcastPreview {
    // crash-pattern: allow library-array-property 至多 3 首(LocalPodcastPreviewPolicy.limit),资料库入口的小封面
    private(set) var episodes: [Song] = []
    @ObservationIgnored private var state = KeyedPrefetchState<Key>()
    @ObservationIgnored private weak var library: MusicLibrary?

    private init(library: MusicLibrary) {
        self.library = library
    }
}

extension LibraryHubPodcastPreview {
    struct Key: Equatable, Sendable {
        let books: UInt64
        let readable: Bool
        let disabledSourceIDs: Set<String>
        let deviceLocalExclusions: UInt64
    }

    private static var models: [ObjectIdentifier: LibraryHubPodcastPreview] = [:]

    /// 这个曲库的那一份(资料库首页重建时接着用读好的)。
    static func shared(for library: MusicLibrary) -> LibraryHubPodcastPreview {
        let id = ObjectIdentifier(library)
        if let model = models[id], model.library === library { return model }
        models = models.filter { $0.value.library != nil }
        let model = LibraryHubPodcastPreview(library: library)
        models[id] = model
        return model
    }

    /// 在视图里读:登记对这份封面与那几样输入的观察,输入变了就排一次后台重读,先给手上这一份。
    var currentEpisodes: [Song] {
        let shown = episodes
        guard let library else { return shown }
        let revisions = library.catalogHost?.revisions
        let key = Key(
            books: revisions?.books ?? 0,
            readable: revisions?.isReadable ?? false,
            disabledSourceIDs: library.disabledSourceIDs,
            deviceLocalExclusions: library.deviceLocalExclusionRevision
        )
        if state.request(key) { startReading(key) }
        return shown
    }

    /// 开过几次读(测试用)。
    var startedReads: Int { state.startedReads }

    private func startReading(_ first: Key) {
        Task { [weak self] in
            var key = first
            while true {
                let read = await self?.library?.localPodcastPreviewSongsOffTheMain()
                guard let self else { return }
                if let read, read != self.episodes { self.episodes = read }
                guard let next = self.state.finish(key, succeeded: read != nil) else { return }
                key = next
                // 扫描入库时书修订号一直在变:接着读的那一次隔一会儿,与计数模型同一节奏。
                try? await Task.sleep(for: LibraryCountsModel.minimumRefreshInterval)
            }
        }
    }
}
