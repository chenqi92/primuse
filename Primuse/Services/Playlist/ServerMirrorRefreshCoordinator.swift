import Foundation
import PrimuseKit

/// 一轮服务端镜像刷新等待曲库目录可用(不再装载内存歌曲模型)。
@MainActor
final class ServerMirrorSongModelAccess {
    private weak var library: MusicLibrary?

    init(library: MusicLibrary?) { self.library = library }

    func acquire(step: String, sourceID: String, reason: String) async {
        guard let library else { return }
        await library.whenUsable()
    }

    func end() {}
}

/// 把服务端镜像(歌单 /「喜欢」/ 电台)的刷新从曲库扫描里拆出来。
///
/// 这三样原本只在 `ScanService` 的扫描收尾里跑, 而扫描只在曲库真的变了、目录探针
/// (`ServerCatalogAutoRefreshPolicy`) 判定需要重扫时才会自动发生 —— 用户在服务器上
/// 只新建了一个歌单、没加歌, 就一直看不到(#142)。
///
/// 曲库没变也该能看到服务器上新建的歌单, 所以这里按源单独刷一次: 冷启动一次,
/// 回到前台且过了冷却再一次。不遍历曲库, 也不改任何扫描状态。
///
/// 这不是几个小请求: 飞牛的歌单明细一首歌一整行, 两个源的歌单加起来四万行。App 在后台时一个源都不开始
/// (系统会把 App 直接在后台启动, 那也算), 排着等回到前台; 已经读到一半的在两页之间歇着。
@MainActor
final class ServerMirrorRefreshCoordinator {
    /// 一次刷新要按歌单逐个拉明细, 比目录探针的一个请求贵, 冷却也给得更长。
    static let cooldown: TimeInterval = 30 * 60
    /// 与目录探针一样避开首屏: 启动这几秒的网络留给正在播的那首歌。
    private let launchDelay: Duration
    private let background: AppBackgroundState

    private let sourcesStore: SourcesStore
    private let sourceManager: SourceManager
    private let library: MusicLibrary
    private let scanService: ScanService
    private let refreshMirrors: (MusicSource, @escaping ServerMirrorApplyFence, ServerMirrorSongModelAccess) async -> Void

    /// 发起时间, 不是成功时间: 连不上的服务器也要按冷却退避, 否则每次切回前台都要等一轮超时。
    private var lastRefreshStartedAt: [String: Date] = [:]
    private var runningTask: Task<Void, Never>?
    private var didScheduleColdLaunch = false

    init(
        sourcesStore: SourcesStore,
        sourceManager: SourceManager,
        library: MusicLibrary,
        scanService: ScanService,
        launchDelay: Duration = .seconds(6),
        background: AppBackgroundState = AppBackgroundFlag.flag,
        refreshMirrors: @escaping (MusicSource, @escaping ServerMirrorApplyFence, ServerMirrorSongModelAccess) async -> Void
    ) {
        self.sourcesStore = sourcesStore
        self.sourceManager = sourceManager
        self.library = library
        self.scanService = scanService
        self.launchDelay = launchDelay
        self.background = background
        self.refreshMirrors = refreshMirrors
    }

    func startColdLaunchRefresh() {
        guard !didScheduleColdLaunch else { return }
        didScheduleColdLaunch = true
        start(after: launchDelay)
    }

    func applicationDidBecomeActive() {
        // 冷启动那一轮还没排上就别插队, 它自己会跑。
        guard didScheduleColdLaunch else { return }
        start(after: .zero)
    }

    private func start(after delay: Duration) {
        guard runningTask == nil else { return }
        runningTask = Task(priority: .utility) { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self else { return }
            // 清干净再返回: 漏掉一次就再也没有下一轮了。
            defer { self.runningTask = nil }
            // 在后台启动的: 排着的就是这一轮, 回到前台、过了首屏才开始; 期间 `applicationDidBecomeActive`
            // 看到它在就不另起一轮, 所以既不会漏也不会跑两遍。
            while self.background.isSet, !Task.isCancelled {
                await self.background.waitWhileSet()
                try? await Task.sleep(for: self.launchDelay)
            }
            guard !Task.isCancelled else { return }
            // 库还在准备时服务端歌单会被整份判成"一首都对不上"而不建 —— 等发布完再对。
            guard self.sourcesStore.sources.contains(where: { self.isDue($0, now: Date()) }) else { return }
            if !self.library.isUsable { await self.library.whenUsable() }
            let songModel = ServerMirrorSongModelAccess(library: self.library)
            defer { songModel.end() }
            await self.refreshDueSources(songModel: songModel)
        }
    }

    private func refreshDueSources(songModel: ServerMirrorSongModelAccess) async {
        for id in sourcesStore.sources.map(\.id) {
            guard !Task.isCancelled else { return }
            guard let queued = sourcesStore.source(id: id), isDue(queued, now: Date()) else { continue }
            // 用户正在滑动、播放页正在展开收起、封面和歌词正在互换时，等停稳再开始这个源（最多 15 秒）。
            // 只是开着播放页不算：照常刷新，不取消已经开始的那一轮。
            // 上一个源读着的时候退到了后台: 这个源留到回来再开始。
            repeat {
                await background.waitWhileSet()
                await UserScrollActivityMonitor.shared.waitUntilSettled()
            } while background.isSet && !Task.isCancelled
            let now = Date()
            guard !Task.isCancelled, let source = sourcesStore.source(id: id), isDue(source, now: now) else { continue }
            lastRefreshStartedAt[source.id] = now

            // 刷新期间源被停用 / 删除 / 改了凭据, 或者扫描接手了这个源, 拿回来的
            // 快照就不该再落地 —— 与扫描收尾用的是同一道闸。
            let scopeFingerprint = MusicSourceSecurityRevision.scopedFingerprint(for: source)
            let sourceID = source.id
            let applyFence: ServerMirrorApplyFence = { [weak self] in
                guard let self, !Task.isCancelled,
                      let current = self.sourcesStore.source(id: sourceID),
                      current.isEnabled,
                      !current.isDeleted,
                      MusicSourceSecurityRevision.scopedFingerprint(for: current) == scopeFingerprint,
                      self.scanService.scanStates[sourceID]?.isScanning != true else { return false }
                return true
            }
            guard applyFence() else { continue }
            await LibraryPasses.readingServerPages { await refreshMirrors(source, applyFence, songModel) }
        }
    }

    private func isDue(_ source: MusicSource, now: Date) -> Bool {
        guard source.type.isServerLibrary, source.isEnabled, !source.isDeleted else { return false }
        // 还没扫过的源本地没有歌可对, 歌单只会被判成"对不上"而不建。等它先扫一次。
        guard source.lastScannedAt != nil || source.songCount > 0 else { return false }
        // 扫描收尾会做同一件事, 别和它抢。上次没做完的收尾在启动时接着做, 也算在内: 不然两边各拉一遍全部歌单、
        // 各整库对照一遍。做完的那一刻起按冷却算。
        guard scanService.scanStates[source.id]?.isScanning != true,
              !scanService.postScanMaintenance.isUnderway(sourceID: source.id) else { return false }
        // 当前网络路径下这个源的每个地址都探测失败过, 现在去连只会白等一轮超时。
        guard !sourceManager.unreachablePlaybackSourceIDs.contains(source.id) else { return false }
        let runs = [lastRefreshStartedAt[source.id], scanService.postScanMaintenance.lastCompleted(sourceID: source.id)]
        guard let last = runs.compactMap({ $0 }).max() else { return true }
        return now.timeIntervalSince(last) >= Self.cooldown
    }
}
