import CryptoKit
import Foundation
import PrimuseKit
import os
#if os(iOS)
import BackgroundTasks
#if os(iOS)
import UIKit
#endif
#endif

typealias ServerMirrorApplyFence = @MainActor () -> Bool

/// 扫描检查点和已提交的目录索引。App 启动先恢复检查点，目录索引后台准备后发布。
struct ScanServiceStartupState: Sendable {
    let checkpoints: [String: ScanCheckpoint]
    /// 各源已提交的同步状态,每个源各存各的文件(`SourceSyncStateDirectory`);
    /// 旧版本那一整份 `source-sync-states.json` 在第一次读的时候迁过来。
    let syncStates: SourceSyncStateDirectory.LoadResult

    init(checkpoints: [String: ScanCheckpoint], syncStates: SourceSyncStateDirectory.LoadResult) {
        self.checkpoints = checkpoints
        self.syncStates = syncStates
    }

    static func load(checkpointURL: URL, syncStateURL: URL) -> ScanServiceStartupState {
        let checkpoints = ScanCheckpointFileStore.load(from: checkpointURL)
        let syncStates = SourceSyncStateDirectory.load(
            directory: SourceSyncStateDirectory.directory(forLegacySnapshot: syncStateURL),
            legacyURL: syncStateURL
        )
        return ScanServiceStartupState(checkpoints: checkpoints, syncStates: syncStates)
    }
}

/// 每个服务持有自己的后台读取。等待完成后取出一次，释放预热端持有的大索引。
final class ScanServiceStartupPrewarm: Sendable {
    private struct Slot: Sendable {
        var checkpointURL: URL?
        var syncStateURL: URL?
        var state: ScanServiceStartupState?
    }

    private let slot = OSAllocatedUnfairLock<Slot>(initialState: Slot())
    /// 解码跑在这条私有串行队列上, `take` 用同一条队列的 `sync` 等待。
    /// `DispatchGroup.wait()` / 信号量都不会把等待方的优先级借给被等的块,
    /// 主线程 (userInteractive) 于是干等一个 userInitiated 的解码; 而
    /// `DispatchQueue.sync` 会对串行队列里还在排队/正在执行的块做优先级覆盖,
    /// 正是这里需要的防优先级反转。(`DispatchWorkItem.wait()` 有同样的覆盖
    /// 语义, 但 DispatchWorkItem 不是 Sendable, 放不进这个 Sendable 句柄。)
    private let decodeQueue = DispatchQueue(
        label: "com.primuse.scanservice.startup-prewarm",
        qos: .userInitiated
    )

    func start(checkpointURL: URL, syncStateURL: URL) {
        let shouldStart = slot.withLock { slot -> Bool in
            guard slot.checkpointURL == nil else { return false }
            slot.checkpointURL = checkpointURL
            slot.syncStateURL = syncStateURL
            return true
        }
        guard shouldStart else { return }
        decodeQueue.async { [self] in
            let loaded = ScanServiceStartupState.load(
                checkpointURL: checkpointURL,
                syncStateURL: syncStateURL
            )
            self.slot.withLock { $0.state = loaded }
        }
    }

    func take(checkpointURL: URL, syncStateURL: URL) -> ScanServiceStartupState? {
        let matches = slot.withLock { slot -> Bool in
            guard let prewarmedURL = slot.checkpointURL else {
                // 还没预热过: 先占位, 免得之后再启动一次没人来取的解码。
                slot.checkpointURL = checkpointURL
                slot.syncStateURL = syncStateURL
                return false
            }
            return prewarmedURL == checkpointURL && slot.syncStateURL == syncStateURL
        }
        guard matches else { return nil }
        // 串行队列: 这个空块一定排在解码之后, sync 返回时结果已经写回 slot,
        // 期间主线程的优先级被借给还没跑完的解码 (见 decodeQueue 的说明)。
        // 没有预热过的路径在上面就返回了, 所以这里不会凭空等一个空队列。
        decodeQueue.sync {}
        return slot.withLock { slot in
            defer { slot.state = nil }
            return slot.state
        }
    }

    func waitUntilReady() async {
        await withCheckedContinuation { continuation in
            decodeQueue.async { continuation.resume() }
        }
    }
}

/// How much of the device a running scan may consume. Background audio keeps
/// the process alive without a UIKit assertion, so a scan may continue while
/// the app is backgrounded — but only on a deliberately reduced profile so it
/// cannot compete with the audio render thread.
/// 「只重扫这个文件夹」要重扫哪一个。
struct SourceFolderRescanRequest: Sendable, Equatable {
    enum Target: Sendable, Equatable {
        /// 资料库「文件夹」页：文件夹里一首歌当锚点，再往上几层（见 `LibraryFolderRescanAnchor`）。
        case anchor(songID: String, levelsAbove: Int)
        /// 选目录页：连接器原始写法的目录本身在前，再依次是浏览经过的各级上级
        /// 用于确认 ID 型网盘的范围，上级不作为这次重扫的起点。
        case directory(candidates: [String])
    }

    let target: Target

    init(anchorSongID: String, levelsAbove: Int) {
        target = .anchor(songID: anchorSongID, levelsAbove: levelsAbove)
    }

    init(directoryCandidates: [String]) {
        target = .directory(candidates: directoryCandidates)
    }
}

enum ScanExecutionProfile: Sendable, Equatable {
    /// Foreground, or a finite background window backed by a UIKit assertion.
    case standard
    /// Backgrounded with audio playing: the process stays alive because of
    /// playback, so scanning runs at the lowest priority and commits to the
    /// observable library far less often.
    case backgroundPlayback
}

/// Pure cadence/priority values for `ScanExecutionProfile`. Kept free of any
/// service state so the background-playback budget is unit-testable.
enum ScanExecutionProfilePolicy {
    /// 每 200 首提交一次 (见 ScanService.flushBatchSize 的历史注释)。
    static let standardFlushBatchSize = 200
    static let standardFlushInterval: TimeInterval = 1.5
    static let standardProgressPublishInterval: TimeInterval = 0.75
    /// Twice the batch and a much longer ceiling: every flush runs
    /// `addSongs` (rebuildIndex + snapshot persistence) on the main actor,
    /// which is exactly the work that must stay out of the audio path.
    static let backgroundPlaybackFlushBatchSize = 400
    static let backgroundPlaybackFlushInterval: TimeInterval = 5
    /// 第一次提交之后的节奏。每次提交在主线程上的成本随整库大小走, 不随这批
    /// 有几首 —— 3 万首的库里 1.5 秒一次, 资料库与首页每 1.5 秒整页失效重算一遍。
    /// 第一次仍按上面的快节奏提交, 新源不至于久久空着; 之后放宽到这里。
    static let standardSettledFlushBatchSize = 1000
    static let standardSettledFlushInterval: TimeInterval = 5
    static let backgroundPlaybackSettledFlushBatchSize = 2000
    static let backgroundPlaybackSettledFlushInterval: TimeInterval = 10
    /// Nothing observes scan progress while the app is backgrounded, so
    /// publishing it only rate-limits the observation churn on resume.
    static let backgroundPlaybackProgressPublishInterval: TimeInterval = 5

    static func flushBatchSize(for profile: ScanExecutionProfile) -> Int {
        switch profile {
        case .standard: standardFlushBatchSize
        case .backgroundPlayback: backgroundPlaybackFlushBatchSize
        }
    }

    static func flushInterval(for profile: ScanExecutionProfile) -> TimeInterval {
        switch profile {
        case .standard: standardFlushInterval
        case .backgroundPlayback: backgroundPlaybackFlushInterval
        }
    }

    /// `completedFlushes` 是本轮扫描已经做过的中间提交次数。
    static func flushBatchSize(
        for profile: ScanExecutionProfile,
        completedFlushes: Int
    ) -> Int {
        guard completedFlushes > 0 else { return flushBatchSize(for: profile) }
        switch profile {
        case .standard: return standardSettledFlushBatchSize
        case .backgroundPlayback: return backgroundPlaybackSettledFlushBatchSize
        }
    }

    static func flushInterval(
        for profile: ScanExecutionProfile,
        completedFlushes: Int
    ) -> TimeInterval {
        guard completedFlushes > 0 else { return flushInterval(for: profile) }
        switch profile {
        case .standard: return standardSettledFlushInterval
        case .backgroundPlayback: return backgroundPlaybackSettledFlushInterval
        }
    }

    static func progressPublishInterval(for profile: ScanExecutionProfile) -> TimeInterval {
        switch profile {
        case .standard: standardProgressPublishInterval
        case .backgroundPlayback: backgroundPlaybackProgressPublishInterval
        }
    }

    /// Foreground priorities are unchanged; only the background-playback
    /// profile is demoted so the audio pipeline always wins the CPU.
    static func taskPriority(
        for profile: ScanExecutionProfile,
        context: BaiduSnapshotExecutionContext
    ) -> TaskPriority {
        switch profile {
        case .backgroundPlayback:
            .background
        case .standard:
            context == .userInitiatedForeground ? .userInitiated : .utility
        }
    }
}

#if os(iOS)
/// 扫描持有的系统后台会话。`BGContinuedProcessingTask` 只在 iOS 26+ 存在, 所以
/// ScanService 依赖这个协议而不是具体类型; 低版本与 macOS 上整块退化成"没有
/// 会话", 扫描的生命周期与从前完全一样。
@MainActor
private protocol ScanBackgroundContinuation: AnyObject {
    var identifier: UUID { get }
    var isGranted: Bool { get }
    func update(scannedCount: Int, totalCount: Int)
    func updateAuxiliaryProgress(_ count: Int)
    func finish(scanCompleted: Bool)
}

#if !targetEnvironment(macCatalyst)
@available(iOS 26.0, *)
@MainActor
private final class ScanContinuedProcessingSession: ScanBackgroundContinuation {
    let identifier: UUID
    private let sourceName: String
    private var task: BGContinuedProcessingTask?
    private var finished = false
    private var scannedCount: Int
    private var totalCount: Int
    private var auxiliaryCount = 0
    private var lastProgressPublishedAt = Date.distantPast
    private var progressWatchdog: Task<Void, Never>?
    private let progressTimeout: Duration
    private let started: () -> Void
    private let expired: (ScanContinuedProcessingPolicy.Interruption) -> Void
    private var taskIdentifier: String { "com.welape.yuanyin.source-scan.\(identifier.uuidString)" }
    var isGranted: Bool { task != nil && !finished }

    init(
        identifier: UUID,
        sourceName: String,
        scannedCount: Int,
        totalCount: Int,
        started: @escaping () -> Void,
        expired: @escaping (ScanContinuedProcessingPolicy.Interruption) -> Void,
        progressTimeout: Duration = .seconds(20)
    ) {
        self.identifier = identifier
        self.sourceName = sourceName
        self.scannedCount = max(0, scannedCount)
        self.totalCount = max(0, totalCount)
        self.started = started
        self.expired = expired
        self.progressTimeout = progressTimeout
    }

    func submit() -> Bool {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier, using: .main
        ) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, !self.finished,
                      let task = task as? BGContinuedProcessingTask else {
                    // 扫描可能先于授权结束；迟到的系统会话也需要正常收尾。
                    Self.completeSystemTask(task)
                    return
                }
                self.task = task
                plog("📂 Scan: continued task granted id=\(self.identifier)")
                task.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        self?.endInterruptedContinuation(reason: .systemExpiration)
                    }
                }
                self.restartProgressWatchdog()
                self.publishProgress(force: true)
                self.started()
            }
        }
        guard registered else { return false }
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier,
            title: String(localized: "scan_in_progress"),
            subtitle: ScanContinuedProcessingPolicy.progressSubtitle(
                sourceName: sourceName,
                scannedCount: scannedCount,
                totalCount: totalCount
            )
        )
        // 被系统拒绝就退回原来的生命周期, 不排队等一个开始时机不定、可能已经
        // 与用户后来的操作对不上的任务。
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            finished = true
            plog("📂 Scan: continued processing unavailable: \(error)")
            return false
        }
    }

    func update(scannedCount: Int, totalCount: Int) {
        guard !finished else { return }
        if task != nil, scannedCount > self.scannedCount { restartProgressWatchdog() }
        self.scannedCount = max(0, scannedCount)
        self.totalCount = max(0, totalCount)
        publishProgress(force: false)
    }

    func updateAuxiliaryProgress(_ count: Int) {
        guard !finished, count > auxiliaryCount else { return }
        auxiliaryCount = count
        if task != nil { restartProgressWatchdog() }
        publishProgress(force: false)
    }

    private func publishProgress(force: Bool) {
        guard let task else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastProgressPublishedAt) >= 1 else { return }
        lastProgressPublishedAt = now
        let units = ScanContinuedProcessingPolicy.progressUnits(
            scannedCount: scannedCount,
            totalCount: totalCount
        )
        if units.completed > task.progress.completedUnitCount {
            restartProgressWatchdog()
        }
        task.progress.totalUnitCount = units.total + Int64(auxiliaryCount)
        task.progress.completedUnitCount = units.completed + Int64(auxiliaryCount)
        task.updateTitle(
            String(localized: "scan_in_progress"),
            subtitle: ScanContinuedProcessingPolicy.progressSubtitle(
                sourceName: sourceName,
                scannedCount: scannedCount,
                totalCount: totalCount
            )
        )
    }

    private func restartProgressWatchdog() {
        // 系统可能在约 30 秒无进展后直接挂失败卡片；提前交回执行权，
        // 不用虚构进度续命。只以实际歌曲或专辑分页进展重置计时。
        progressWatchdog?.cancel()
        let timeout = progressTimeout
        progressWatchdog = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.endInterruptedContinuation(reason: .stalled)
        }
    }

    private func endInterruptedContinuation(reason: ScanContinuedProcessingPolicy.Interruption) {
        guard !finished else { return }
        plog("📂 Scan: continued task interrupted id=\(identifier) reason=\(reason)")
        finish(scanCompleted: false)
        expired(reason)
    }

    func finish(scanCompleted: Bool) {
        guard !finished else { return }
        finished = true
        progressWatchdog?.cancel()
        progressWatchdog = nil
        plog("📂 Scan: continued task finished id=\(identifier) scanCompleted=\(scanCompleted) granted=\(task != nil)")
        if let task {
            task.expirationHandler = nil
            Self.completeSystemTask(task)
            self.task = nil
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        }
    }

    private static func completeSystemTask(_ task: BGTask) {
        if let continued = task as? BGContinuedProcessingTask {
            // 结束的是系统执行会话；应用内的扫描数量与断点仍保留真实进度。
            let total = max(1, continued.progress.totalUnitCount, continued.progress.completedUnitCount)
            continued.progress.totalUnitCount = total
            continued.progress.completedUnitCount = total
        }
        task.setTaskCompleted(success: true)
    }
}
#endif
#endif

/// Manages music source scanning state and tasks.
/// Lives in the SwiftUI environment so scan progress persists across navigation.
/// 扫描等待被唤醒的原因。等待方要能分辨"这个任务真的跑完了"和"它已经不是
/// 这个源在册的任务了", 否则一次取消会让它把还活着的别的源也当成等完了。
private enum ScanWaitWake: Sendable {
    case taskFinished
    case registrationChanged
}

/// 一次性闩。`Task<Void, Never>.value` 不理会等待方的取消, 所以"这活已经被
/// 取消掉了"只能从外面把等待放掉。全部在主 actor 上 resume。
@MainActor
private final class ScanWaitLatch {
    private var continuation: CheckedContinuation<ScanWaitWake, Never>?

    init(_ continuation: CheckedContinuation<ScanWaitWake, Never>) {
        self.continuation = continuation
    }

    func resume(_ wake: ScanWaitWake) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: wake)
    }
}

@MainActor
@Observable
final class ScanService {
    /// Full-metadata scanners report only IDs they actually inspected. AppServices
    /// wires this to MetadataBackfillService after both services are initialized.
    @ObservationIgnored var metadataInspectionHandler: ((Set<String>) -> Void)?
    /// 同账号别的设备读好标签的行。AppServices 只给文件型网络源接上;本机还没扫过
    /// 这个源时它会先去 iCloud 取一次最新的。
    @ObservationIgnored var peerScanSeedProvider: ((MusicSource) async -> PeerScanSeedLookup?)?
    /// 扫描用上了别的设备的行,交给补读服务记检查标记、安排封面与歌词。
    @ObservationIgnored var peerSeedAdoptionHandler: (([PeerScanSeedAdoption]) -> Void)?
    /// Successful catalogue access can reopen an exhausted metadata-read
    /// circuit breaker without coupling ScanService to the backfill worker.
    @ObservationIgnored var successfulSourceScanHandler: ((String, SourceScanLifecycleCompletion) -> Void)?
    @ObservationIgnored var folderTagRereadHandler: FolderTagReread?
    /// Called whenever `folderHierarchyRevision` advances. AppServices uses it
    /// to hand the ID-addressed drives' folders to the library's album-artist
    /// inference, which cannot read them from those songs' paths.
    @ObservationIgnored var folderHierarchyChangeHandler: (() -> Void)?
    /// AppServices injects the radio store without making every scan call site
    /// carry another dependency. Invoked only after a successful server-library
    /// catalogue commit, alongside server playlist mirroring.
    @ObservationIgnored var serverRadioSyncHandler: ((MusicSource, ServerMirrorApplyFence) async -> Void)?
    /// Emby favorites are user annotations rather than ordinary playlists.
    /// Refresh them only after the authoritative song catalogue has committed,
    /// so server item IDs can be reconciled to stable local song IDs.
    @ObservationIgnored var serverFavoriteSyncHandler: ((MusicSource, ServerMirrorApplyFence) async -> Void)?
    /// AppServices supplies live playback/network/power pressure for automatic
    /// paged server catalogues. Explicit user scans keep their existing policy.
    @ObservationIgnored var automaticServerCatalogWorkAllowedHandler: ((BaiduSnapshotExecutionContext) -> Bool)?
    @ObservationIgnored var automaticRefreshEnabledHandler: ((String) -> Bool)?
    @ObservationIgnored var automaticRefreshIntervalHandler: ((String) -> SourceAutomaticRefreshInterval)?
    @ObservationIgnored var automaticRefreshDidStartHandler: ((String) -> Void)?
    /// 用户给这个源选的「服务端删掉的歌」移除方式（来源卡片上的选项，AppServices 接到
    /// `ServerCatalogAutoRefreshCoordinator`）。没接上时按默认的「确认后移除」。
    @ObservationIgnored var serverCatalogRemovalModeHandler: ((String) -> ServerCatalogRemovalMode)?

    /// 真正被观察的那一份。写入一律经过下面的 `scanStates`。
    private var scanStateStorage: [String: ScanState] = [:]

    /// 哪些源此刻在扫。进度一秒变好几次, 但"在不在扫"一轮通常只翻两次 ——
    /// 只需要这个判定的地方(按钮禁用态、长按菜单项)读它, 就不必跟着每一帧
    /// 进度重算。长按菜单在 SwiftUI 里是独立宿主, 那里也不适合再挂一层读
    /// `@Environment` 的子视图。
    private(set) var scanningSourceIDs: Set<String> = []
    var synologyAPIs: [String: SynologyAPI] = [:]
    private var activeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeFolderScans: Set<String> = []
    let postScanMaintenance = SourceMaintenanceQueue(defaults: .standard, persistenceKey: "scan.postMaintenance.pending")
    @ObservationIgnored private var queuedAutomaticScans: [String: QueuedAutomaticScan] = [:]
    @ObservationIgnored private var automaticScanOrder: [String] = []
    @ObservationIgnored private var automaticScanDrainTask: Task<Void, Never>?
    /// Monotonic token bumped on every `scanSource` launch and every
    /// `cancelScan`. A scan task captures its generation at registration
    /// and checks it before any terminal write (defer cleanup, final
    /// `scanStates`/background-task release). Without this, a cancelled-
    /// but-still-suspended old task would, on resume, run its `defer` and
    /// wipe `activeTasks`/the UIBackgroundTask assertion belonging to a
    /// *new* scan the user launched in between — letting two scans of the
    /// same source run concurrently and clobber each other's state.
    /// Mirrors `MetadataBackfillService.workerGeneration`.
    private var scanGenerations: [String: Int] = [:]
    private var localImportScanRevisions: [String: (generation: Int, revision: String?)] = [:]
    private var checkpoints: [String: ScanCheckpoint] = [:]
    /// Serial off-main checkpoint writes. A checkpoint can contain thousands
    /// of Song values, so JSON encoding it on the main actor visibly stalls
    /// scrolling even though scanning itself is asynchronous.
    private var checkpointWriteTask: Task<Bool, Never>?
    /// A checkpoint contains the complete accumulated song array. Encoding it
    /// after every 1.5-second library flush keeps a core busy for most of a
    /// large scan even though the work is off-main. Ten-second persistence is
    /// still frequent enough for resume while avoiding a queue of full-library
    /// JSON encodes. Cancellation and completion always force a final write.
    private var lastCheckpointPersistenceAt = Date.distantPast
    /// 还没写完的断点写入。前一次还在写(大曲库的走查进度段要落盘、磁盘又忙)时不再排
    /// 新的定时写入:排着的每一次都握着一份那时的快照,越排越多就一直占着内存。
    /// 强制写入(取消、完成)照常排队;定时写入等前一次写完后写最新的那份。
    @ObservationIgnored private var inFlightCheckpointWrites = 0
    /// Size of the last checkpoint snapshot that reached disk. It drives the
    /// adaptive persistence interval: a multi-megabyte checkpoint is rewritten
    /// far less often than a small one (see ScanCheckpointPersistencePolicy).
    private var lastCheckpointEncodedByteCount = 0
    #if os(iOS)
    private var backgroundTaskIDs: [String: UIBackgroundTaskIdentifier] = [:]
    /// True while the app is backgrounded with audio playing. Playback keeps
    /// the process eligible to run, so scans continue on the reduced
    /// `.backgroundPlayback` profile instead of being cancelled outright.
    @ObservationIgnored private var backgroundPlaybackProfileActive = false
    /// 用户在前台发起的扫描向系统申请到的 continued processing 会话, 按源记账。
    @ObservationIgnored
    private var continuedScanSessions: [String: any ScanBackgroundContinuation] = [:]
    /// 本进程内这些源的当前扫描意图来自用户的前台操作。系统收回后台时间之后
    /// 用户回到前台, 凭它决定还能不能再申请一次。
    @ObservationIgnored private var userInitiatedScanIntents: Set<String> = []
    #endif
    /// Sources whose latest scan was started by the listener in the app.
    /// Unlike `userInitiatedScanIntents` this covers every platform and every
    /// source type; it only decides whether a failure notification is sent.
    @ObservationIgnored private var userInitiatedScanSourceIDs: Set<String> = []

    private let checkpointStore: ScanCheckpointFileStore
    private let pagedCatalogStore: PagedSongCatalogStagingStore?
    private let syncStateURL: URL
    private(set) var syncStates: [String: SourceSyncState] = [:]
    private var syncStateStore: SourceSyncStateFileStore!
    private var syncStateMutationEpochs: [String: UInt64] = [:]
    private var syncStateAppliedRevisions: [String: UInt64] = [:]
    @ObservationIgnored private var startupPreparation: ScanServiceStartupPrewarm?
    @ObservationIgnored private var deferredStartupWorkGeneration = 0
    private(set) var isStartupStateReady = false
    /// Runs the one-time server/UPnP folder-topology migration sequentially.
    /// The scan itself remains owned by `activeTasks`; cancelling this task only
    /// prevents another legacy source from starting during a scene transition.
    @ObservationIgnored private var folderTopologyRebuildTask: Task<Void, Never>?
    private var folderTopologyRebuildGeneration = 0
    /// Re-runs the foreground resume once every checkpoint skipped for its
    /// automatic-resume backoff becomes eligible again. Cancelled together with
    /// the active scans when the scene leaves the foreground.
    @ObservationIgnored private var deferredForegroundResumeTask: Task<Void, Never>?
    /// Armed on `.inactive`, disarmed on `.active`, fired synchronously on
    /// `.background`. iOS raises `.inactive` for Control Center, an incoming
    /// call, a Face ID prompt and every foreground return, none of which is a
    /// reason to throw away a running scan's preflight and directory walk.
    @ObservationIgnored private var deferredSceneTransitionCancelTask: Task<Void, Never>?
    /// Parked `waitForActiveScansToComplete` callers, woken by a scan task's
    /// completion or by `cancelScan`; see `awaitScanTask`.
    @ObservationIgnored private var scanWaitLatches: [ScanWaitLatch] = []
    /// The store the running scans publish their counter to. Only used to force
    /// a coalesced source write through on cancellation.
    @ObservationIgnored private weak var coalescingSourceStore: SourcesStore?
    /// True while a BGProcessing wake request is actually on file. A finite
    /// background window may only defer a resume when this later wake exists.
    @ObservationIgnored private(set) var hasScheduledBackgroundResume = false
    @ObservationIgnored private let connectorProvider: ((MusicSource) -> any MusicSourceConnector)?
    @ObservationIgnored private let diagnosticProvider: ((MusicSource, [String]) async -> SourceDiagnosticReport)?
    @ObservationIgnored var automaticScansAllowed: () -> Bool = {
        #if os(iOS)
        !LaunchDiagnostics.isSafeModeActive
        #else
        true
        #endif
    }
    /// Invalidates folder indexes when a committed provider scan changes the
    /// ID/name/parent topology without adding or removing any songs.
    private(set) var folderHierarchyRevision = 0

    init(
        fileManager: FileManager = .default,
        defersSyncStateLoading: Bool = false,
        connectorProvider: ((MusicSource) -> any MusicSourceConnector)? = nil,
        diagnosticProvider: ((MusicSource, [String]) async -> SourceDiagnosticReport)? = nil
    ) {
        self.connectorProvider = connectorProvider
        self.diagnosticProvider = diagnosticProvider
        let directory = Self.startupDirectory(fileManager: fileManager)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let resolvedCheckpointURL = directory.appendingPathComponent(Self.checkpointFileName)
        let resolvedSyncStateURL = directory.appendingPathComponent(Self.syncStateFileName)
        // 检查点关系到扫描恢复，先读小文件；庞大的已提交索引不阻塞首帧。
        let startedAt = Date()
        let preparation: ScanServiceStartupPrewarm?
        let startupState: ScanServiceStartupState
        if defersSyncStateLoading {
            let pending = ScanServiceStartupPrewarm()
            pending.start(checkpointURL: resolvedCheckpointURL, syncStateURL: resolvedSyncStateURL)
            preparation = pending
            startupState = ScanServiceStartupState(
                checkpoints: ScanCheckpointFileStore.load(from: resolvedCheckpointURL),
                syncStates: SourceSyncStateDirectory.LoadResult()
            )
        } else {
            preparation = nil
            startupState = ScanServiceStartupState.load(
                checkpointURL: resolvedCheckpointURL, syncStateURL: resolvedSyncStateURL
            )
        }
        checkpointStore = ScanCheckpointFileStore(
            checkpointURL: resolvedCheckpointURL,
            initialCheckpoints: startupState.checkpoints
        )
        do {
            let store = try PagedSongCatalogStagingStore(
                path: directory.appendingPathComponent("paged-catalog-staging.sqlite").path
            )
            // Before any scan of this launch can reset a stage: owner
            // generations left by an earlier process must not outrank it.
            do {
                try store.releaseOwnershipFromEarlierLaunch()
            } catch {
                plog("⚠️ Catalogue stage ownership release failed: \(error.localizedDescription)")
            }
            pagedCatalogStore = store
        } catch {
            pagedCatalogStore = nil
            plog("⚠️ Navidrome staging unavailable; compatibility scans will be merge-only: \(error.localizedDescription)")
        }
        syncStateURL = resolvedSyncStateURL
        loadCheckpoints(startupState.checkpoints)
        if let pagedCatalogStore {
            let resumableStageSessions = startupState.checkpoints.compactMapValues {
                $0.subsonicCatalogState?.stageSessionID
            }
            // 启动时的例行整理,不是用户刚做的操作:留在后台优先级,给启动让路。
            SourceCacheReclamationQueue.enqueue(priority: .background) {
                do {
                    let discarded = try await pagedCatalogStore.discardUnresumableStagesInBatches(
                        keepingStageSessionIDs: resumableStageSessions,
                        afterBatch: Self.waitForCatalogCleanupWindow
                    )
                    if !discarded.isEmpty {
                        plog("🗂️ Discarded \(discarded.count) unresumable catalogue stage(s)")
                    }
                } catch {
                    plog("⚠️ Catalogue stage cleanup failed: \(error.localizedDescription)")
                }
            }
        }
        startupPreparation = preparation
        if let preparation {
            Task { @MainActor [weak self] in
                await preparation.waitUntilReady()
                self?.finishStartupStateLoading()
            }
        } else {
            installStartupSyncStates(startupState)
        }
        let elapsedMilliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        plog(
            "🗂️ Scan startup state ready in \(elapsedMilliseconds)ms "
                + "deferred=\(defersSyncStateLoading) checkpoints=\(startupState.checkpoints.count) "
                + "syncStates=\(startupState.syncStates.states.count)"
        )
        observeSourceConfigurationChanges()
    }

    /// 进度帧的发布闸门。`publishScanProgress` 自己带节流, 而按页/按目录驱动的
    /// 那两路回调原本一次不漏地写进 `scanStates` —— 连接器快起来一秒几十次,
    /// 每一次都让来源页整张列表重算。收尾帧不受限, 否则进度条会停在中途。
    private var lastProgressFrameBySourceID: [String: Date] = [:]

    /// 测试看:每个源最近一次走查的「已有的歌」在曲库目录上的影子比对结果。
    private(set) var lastExistingLookupShadowReports: [String: ScanExistingSongsShadowReport] = [:]

    /// 测试看:每个源最近一次文件走查的提交(只交遇到的 id 与改过的行)和原来整份终态快照的比对结果
    /// (`ScanFileWalkCommitShadow`)。没做比对的那一轮是 nil。
    private(set) var lastFileWalkCommitShadowReports: [String: ScanExistingSongsShadowReport] = [:]
    /// 测试用:强行开或关上面的比对(关掉时走查不带整份快照,与发布版相同)。
    @ObservationIgnored var fileWalkCommitShadowOverride: Bool?

    @ObservationIgnored private var normalizedDirectoryMemo: [[String]: [String]] = [:]

}

extension ScanService {
    /// A drift-tolerant walk may move onto a new catalogue revision this many
    /// times in a row without staging a page before it is reported as failed.
    private static let maximumCatalogDriftReanchorsWithoutProgress = 5
    /// How long a catalogue walk waits for the server's own library scan
    /// (Navidrome `getScanStatus.scanning`) before parking as interrupted.
    private static let maximumServerScanWait: TimeInterval = 20 * 60
    private static let serverScanPollInterval: Duration = .seconds(15)

    private nonisolated static let checkpointFileName = "scan-checkpoints.json"
    private nonisolated static let syncStateFileName = "source-sync-states.json"

    /// Identifier used for BGProcessingTask scheduling.
    /// Must match `BGTaskSchedulerPermittedIdentifiers` in Info.plist.
    nonisolated static let backgroundTaskIdentifier = "com.welape.yuanyin.scan-resume"

    private nonisolated static let scopeFingerprintMemo =
        OSAllocatedUnfairLock<[String: ScopeFingerprintMemoEntry]>(initialState: [:])
}

extension ScanService {
    typealias FolderTagReread = @MainActor ([String], String, @escaping (MetadataTagRereadProgress) -> Void) async -> MetadataTagRereadProgress
    struct ScanState: Equatable {
        var isScanning: Bool = false
        var currentFile: String = ""
        var scannedCount: Int = 0
        /// Newly-added songs from the current scan run (excludes already-known
        /// files that the scanner skipped). UI surfaces this as "新增 N 首"
        /// so a re-scan that finds nothing new shows 0 instead of "2205
        /// files scanned" — which used to make users think every file was
        /// being reprocessed.
        var addedCount: Int = 0
        var totalCount: Int = 0
        var failureMessage: String?
        /// A safe first-pass snapshot retained unmatched rows. The next
        /// foreground scan is the explicit confirmation required before prune.
        var reconciliationMessage: String?
        /// Google Drive 已选文件:有这么多首歌不在所选文件里,等用户选「移除」或「保留」。
        var pickedFilesRemovalCount: Int?
        /// A checkpoint may contain only an unfinished directory queue, before
        /// the scanner has discovered its first song.
        var hasPendingWork: Bool = false

        var progress: Double {
            guard totalCount > 0 else { return 0 }
            return Double(scannedCount) / Double(totalCount)
        }

        var canResume: Bool {
            // Progress counts can survive a terminal failure that already
            // discarded its checkpoint; they do not imply resumable work.
            !isScanning && hasPendingWork
        }
    }

    /// 扫描期间目录对账、变更清点这些回调一秒能来几十次, 而 Observation 从不
    /// 比较新旧值 —— 哪怕写进去的和上一次一模一样, 来源页整张列表也会跟着重算
    /// 一遍, 在主线程上跟滑动抢帧。内容没变的写入在这里就挡掉。
    private(set) var scanStates: [String: ScanState] {
        get { scanStateStorage }
        set {
            guard newValue != scanStateStorage else { return }
            scanStateStorage = newValue
            refreshScanningSourceIDs()
        }
    }

    private func refreshScanningSourceIDs() {
        var next: Set<String> = []
        for (sourceID, state) in scanStateStorage where state.isScanning {
            next.insert(sourceID)
        }
        guard next != scanningSourceIDs else { return }
        scanningSourceIDs = next
    }
    private struct QueuedAutomaticScan {
        let isRefresh: Bool
        let start: () -> Void
    }

    func cancelQueuedAutomaticRefresh(for sourceID: String) {
        guard queuedAutomaticScans[sourceID]?.isRefresh == true else { return }
        discardQueuedAutomaticScan(for: sourceID)
    }

    private func discardQueuedAutomaticScan(for sourceID: String) {
        queuedAutomaticScans.removeValue(forKey: sourceID)
        automaticScanOrder.removeAll { $0 == sourceID }
    }

    private func drainAutomaticScansIfIdle() {
        while activeTasks.isEmpty, !automaticScanOrder.isEmpty {
            let sourceID = automaticScanOrder.removeFirst()
            queuedAutomaticScans.removeValue(forKey: sourceID)?.start()
        }
    }

    private func scheduleAutomaticScanDrain() {
        guard automaticScanDrainTask == nil, !automaticScanOrder.isEmpty else { return }
        automaticScanDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.automaticScanDrainTask = nil
            guard !Task.isCancelled else { return }
            self.drainAutomaticScansIfIdle()
        }
    }
    /// macOS has no scene-background flush before quit, so keep the widest
    /// checkpoint interval shorter there than on iOS, where cancellation on
    /// `.inactive` always forces a final write.
    private static var maximumCheckpointPersistenceInterval: TimeInterval {
        #if os(macOS)
        60
        #else
        ScanCheckpointPersistencePolicy.maximumInterval
        #endif
    }

    /// The profile every running scan currently obeys. Derived rather than
    /// stored per scan: a scan started in the foreground and still running
    /// after the scene backgrounds during playback must adopt the reduced
    /// cadence too.
    var currentExecutionProfile: ScanExecutionProfile {
        #if os(iOS)
        backgroundPlaybackProfileActive && UIApplication.shared.applicationState != .active
            ? .backgroundPlayback
            : .standard
        #else
        .standard
        #endif
    }

    /// True while at least one scan task is in flight.
    var hasActiveScans: Bool { !activeTasks.isEmpty }

    /// 系统已经为这个源的扫描授予了 continued processing 时间: 进程会一直活到
    /// 任务结束或被系统收回, 所以场景切到后台不该再把它取消掉。
    func hasContinuedProcessingTime(for sourceID: String) -> Bool {
        #if os(iOS)
        continuedScanSessions[sourceID]?.isGranted == true
        #else
        false
        #endif
    }

    #if os(iOS)
    /// Enters/leaves the background-playback execution profile.
    ///
    /// Entering releases the per-scan UIApplication assertions: background
    /// audio already keeps the process alive, and holding a ~30 s assertion
    /// would only let its expiration handler cancel an otherwise healthy scan
    /// (the same reasoning as `MetadataBackfillService.setExecutionMode`).
    /// Leaving re-acquires an assertion for every active scan while the app is
    /// still backgrounded, so the existing expiration → `cancelScan` →
    /// forced-checkpoint path protects the data before iOS suspends us.
    func setBackgroundPlaybackActive(_ active: Bool) {
        guard backgroundPlaybackProfileActive != active else { return }
        backgroundPlaybackProfileActive = active
        if active {
            for sourceID in Array(backgroundTaskIDs.keys) {
                endBackgroundTask(for: sourceID)
            }
        } else {
            guard UIApplication.shared.applicationState != .active else { return }
            for sourceID in Array(activeTasks.keys) where backgroundTaskIDs[sourceID] == nil {
                beginBackgroundTask(for: sourceID)
            }
        }
    }
    #endif

    func whenStartupStateReady() async {
        if let preparation = startupPreparation {
            await preparation.waitUntilReady()
            finishStartupStateLoading()
        }
    }

    // Mutations must see the persisted baseline even if they arrive before
    // background preparation finishes. Browsing can wait for the revision.
    private func finishStartupStateLoading() {
        guard let preparation = startupPreparation else { return }
        let state = preparation.take(
            checkpointURL: syncStateURL.deletingLastPathComponent().appendingPathComponent(Self.checkpointFileName),
            syncStateURL: syncStateURL
        )
        startupPreparation = nil
        guard let state else { return }
        installStartupSyncStates(state)
        advanceFolderHierarchyRevision()
        plog("🗂️ Scan startup state published sources=\(state.syncStates.states.count)")
    }

    private func installStartupSyncStates(_ state: ScanServiceStartupState) {
        let loaded = state.syncStates
        for problem in loaded.problems {
            plog("⚠️ Source sync state: \(problem)")
        }
        if let migrated = loaded.migratedSourceCount {
            plog("🗂️ Source sync state migrated to per-source files sources=\(migrated)")
        }
        var indexRows = 0
        var mappedIndexes = 0
        var populatedIndexes = 0
        var mappedBytes = 0
        var heapBytes = 0
        for index in loaded.states.values.map(\.index) where !index.isEmpty {
            populatedIndexes += 1
            indexRows += index.count
            if index.isMemoryMapped { mappedIndexes += 1 }
            mappedBytes += index.mappedByteCount
            heapBytes += index.heapByteCount
        }
        let indexSummary = "rows=\(indexRows) mapped=\(mappedIndexes)/\(populatedIndexes) "
            + "fileMB=\(mappedBytes / 1_048_576) heapMB=\(heapBytes / 1_048_576)"
        plog("🗂️ Source sync indexes \(indexSummary) pendingFormatUpgrades=\(loaded.pendingFormatUpgrades.count)")
        applySyncStates(loaded.states)
        if let legacyURL = loaded.legacySnapshotURL {
            // 迁移没能完成:这次启动照旧写整份旧文件,下次启动再迁。
            syncStateStore = SourceSyncStateFileStore(
                url: legacyURL, initialStates: syncStates,
                initialSnapshotIsPersisted: loaded.legacySnapshotIsPersisted
            )
        } else {
            syncStateStore = SourceSyncStateFileStore(
                directory: SourceSyncStateDirectory.directory(forLegacySnapshot: syncStateURL),
                initialStates: syncStates,
                persistedRecords: loaded.records
            )
            scheduleIndexFormatUpgrade(loaded.pendingFormatUpgrades)
        }
        isStartupStateReady = true
    }

    /// 旧版本写的索引这次读进了堆里:启动忙完之后在后台改写成能映射的格式,写完换成映射的那份。
    /// 不在启动读盘的路上做(那时主线程可能正等着读完),写失败的按退避记录隔一段时间再试。
    private func scheduleIndexFormatUpgrade(_ sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty, let store = syncStateStore else { return }
        // 这期间提交过的源不换:那时手里已经是提交后的那份了。
        let appliedRevisions = sourceIDs.reduce(into: [String: UInt64]()) {
            $0[$1] = syncStateAppliedRevisions[$1, default: 0]
        }
        Task(priority: .background) { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            let upgraded = await store.upgradeIndexFormats(sourceIDs)
            guard let self else { return }
            var swapped = 0
            for (sourceID, index) in upgraded {
                guard self.syncStateAppliedRevisions[sourceID, default: 0] == appliedRevisions[sourceID],
                      let current = self.syncStates[sourceID]?.index,
                      !current.isMemoryMapped, current.count == index.count else { continue }
                self.syncStates[sourceID]?.index = index
                swapped += 1
            }
            plog("🗂️ Source sync index format upgrade mapped=\(swapped) rewritten=\(upgraded.count)/\(sourceIDs.count)")
        }
    }

    private nonisolated static func startupDirectory(fileManager: FileManager) -> URL {
        fileManager.primuseDirectoryURL(for: .applicationSupportDirectory)
            .appendingPathComponent("Primuse", isDirectory: true)
    }

    /// Any persisted source edit can also represent a credential-only change
    /// whose secret is stored outside `MusicSource`. Cancel the active
    /// generation synchronously so an old authenticated request cannot commit
    /// after the source row has switched accounts with an otherwise identical
    /// public fingerprint.
    ///
    /// 同一条通知也会由 iCloud 拉回来的记录触发 —— 包括本机几分钟前刚推上去的
    /// 那一份。那种回写一个字段都没改, 以前却照样把正在跑的扫描连同检查点、
    /// 同步状态一起清掉: 改完目录后的那次深度重扫就这样半路没了, 删除对账
    /// 只在扫描收尾做, 被取消勾选的目录里的歌于是一直留在资料库里。所以云端
    /// 来的记录先拿这一行算一次扫描作用域指纹, 跟检查点 / 同步状态记着的那份
    /// 一样就什么都不动; 指纹的算法与 `scanSource` 相同, 目录、连接身份、
    /// `modifiedAt`、凭据版本任何一样变了都会不同。本机的编辑照旧一律取消 ——
    /// 指纹里的 `modifiedAt` 只精确到秒, 不拿它替本机编辑做判断。
    private func observeSourceConfigurationChanges() {
        NotificationCenter.default.addObserver(
            forName: .primuseSourcesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let sourceIDs = note.userInfo?["ids"] as? [String] else { return }
            let cameFromRemote = (note.userInfo?["origin"] as? String) == "remote"
            let changedSources = note.userInfo?["sources"] as? [String: MusicSource] ?? [:]
            let previousSources = note.userInfo?["previousSources"] as? [String: MusicSource] ?? [:]
            MainActor.assumeIsolated {
                self.finishStartupStateLoading()
                for sourceID in sourceIDs {
                    if cameFromRemote,
                       let source = changedSources[sourceID],
                       self.scanScopeIsCurrent(for: source) {
                        continue
                    }
                    if self.activeTasks[sourceID] != nil {
                        self.cancelScan(for: sourceID)
                    }
                    self.removeCheckpoint(for: sourceID)
                    if let previous = previousSources[sourceID],
                       let current = changedSources[sourceID],
                       self.carrySyncStateAcrossContentNeutralEdit(
                           previous: previous,
                           current: current
                       ) {
                        continue
                    }
                    self.invalidateSyncState(for: sourceID)
                }
            }
        }
    }

    /// 只改了线路、名称这类不碰内容的字段（例如给 NAS 加一个外网地址）时，同步
    /// 状态描述的仍是同一份内容：留着它，把作用域指纹换成新行的，目录页就不会
    /// 空到下次扫描，定期增量同步也不必先走一次完整遍历。进行中的扫描已由调用方
    /// 取消；这里先推进写入序号再写，被取消的那次扫描迟到的写入会被挡在外面。
    /// 返回 false 时调用方照旧作废同步状态。
    private func carrySyncStateAcrossContentNeutralEdit(
        previous: MusicSource,
        current: MusicSource
    ) -> Bool {
        guard SourceScanContentScopePolicy.contentUnchanged(previous: previous, current: current),
              let directories = scanDirectories(for: current),
              var state = syncStates[current.id] else { return false }
        state.scopeFingerprint = Self.scopeFingerprint(for: current, directories: directories)
        if state.identityScopeFingerprint != nil {
            state.identityScopeFingerprint = Self.scopeFingerprint(for: current, directories: [])
        }
        syncStateMutationEpochs[current.id] = syncStateMutationEpochs[current.id, default: 0] &+ 1
        syncStates[current.id] = state
        Task { [weak self] in
            do {
                try await self?.persistSyncState(state)
            } catch {
                plog("⚠️ Source sync state rescope not persisted source=\(current.id.prefix(8)): \(error.localizedDescription)")
            }
        }
        plog("🛡️ Source edit kept folder topology source=\(current.id.prefix(8)) scope=content-unchanged")
        return true
    }

    /// True when the checkpoint or sync state on file was built for exactly
    /// this row, so the notification changed nothing a scan depends on.
    private func scanScopeIsCurrent(for source: MusicSource) -> Bool {
        guard let directories = scanDirectories(for: source),
              let bound = checkpoints[source.id]?.scopeFingerprint
                ?? syncStates[source.id]?.scopeFingerprint else { return false }
        return bound == Self.scopeFingerprint(for: source, directories: directories)
    }

    /// The directories a scan of this row walks: the "/" sentinel for sources
    /// that always cover their whole library, otherwise the user's selection
    /// with children of a selected parent dropped. Nil when a directory source
    /// has nothing selected, which is not a scan at all.
    private func scanDirectories(for source: MusicSource) -> [String]? {
        let dirs: [String]
        if source.type.scansEntireLibrary {
            dirs = ["/"]
        } else {
            dirs = source.scannedDirectories
            guard !dirs.isEmpty else { return nil }
        }
        return normalizedDirectories(dirs)
    }

    private func invalidateSyncState(for sourceID: String) {
        advanceSyncStateMutationEpoch(for: sourceID, discardingState: true)
    }

    private func advanceSyncStateMutationEpoch(
        for sourceID: String,
        discardingState: Bool
    ) {
        finishStartupStateLoading()
        let mutationEpoch = syncStateMutationEpochs[sourceID, default: 0] &+ 1
        syncStateMutationEpochs[sourceID] = mutationEpoch
        if discardingState, syncStates.removeValue(forKey: sourceID) != nil {
            advanceFolderHierarchyRevision()
        }
        guard let syncStateStore else { return }
        Task {
            do {
                if discardingState {
                    _ = try await syncStateStore.invalidate(
                        sourceID: sourceID,
                        mutationEpoch: mutationEpoch
                    )
                } else {
                    _ = try await syncStateStore.advanceMutationEpoch(
                        sourceID: sourceID,
                        mutationEpoch: mutationEpoch
                    )
                }
            } catch {
                plog("⛔ Source sync state invalidation failed: \(error.localizedDescription)")
            }
        }
    }

    /// 已提交的索引本身(紧凑存放,不展开)。成批读请顺序遍历 `values`。
    func libraryFolderSyncIndex(
        for sourceID: String
    ) -> SourceSyncIndex {
        syncStates[sourceID]?.index ?? SourceSyncIndex()
    }

    /// Parent folders for the given sources' files, read from the same sync
    /// index the folder view uses. Only ID-addressed drives belong here: a
    /// path-addressed source already carries its folder in every path.
    func albumArtistFolderIndex(for sourceIDs: Set<String>) -> AlbumArtistFolderIndex {
        var parentsBySource: [String: [String: String]] = [:]
        for sourceID in sourceIDs {
            guard let index = syncStates[sourceID]?.index else { continue }
            parentsBySource[sourceID] = AlbumArtistFolderIndex.parents(fromSyncIndex: index)
        }
        return AlbumArtistFolderIndex(parentsBySource: parentsBySource)
    }

    /// 网盘目录上的「有声」标签按同一份索引匹配歌曲。文件那一半直接用专辑艺术家推断已经
    /// 取出的那份(同一个字典,不另占内存),这里补目录的上下级,以及分书要看的目录名与文件名。
    /// 扫描根在索引里没有行,它的名字由调用方从源里取来(`rootNames`,源 ID → 扫描根 → 名字)。
    /// 专辑艺术家推断只取网盘的那份,`fileParents` 里没有 UPnP,它的文件那一半从索引现取
    /// (扫描时走过的容器,`ConnectorLibraryFolderHierarchy`)。
    func spokenWordFolderTopologies(
        for sourceIDs: Set<String>,
        fileParents: AlbumArtistFolderIndex,
        rootNames: [String: [String: String]] = [:]
    ) -> [String: SpokenWordFolderTopology] {
        var result: [String: SpokenWordFolderTopology] = [:]
        for sourceID in sourceIDs {
            guard let index = syncStates[sourceID]?.index else { continue }
            let files = fileParents.parentsBySource[sourceID]
                ?? AlbumArtistFolderIndex.parents(fromSyncIndex: index)
            guard !files.isEmpty else { continue }
            result[sourceID] = SpokenWordFolderTopology(
                fileParents: files,
                directoryParents: SpokenWordFolderTopology.directoryParents(fromSyncIndex: index),
                names: SpokenWordFolderTopology.names(fromSyncIndex: index),
                rootNames: rootNames[sourceID] ?? [:]
            )
        }
        return result
    }

    func prepareForFileRename(sourceID: String) async throws {
        await whenStartupStateReady()
        cancelScan(for: sourceID)
        removeCheckpoint(for: sourceID)
        if let syncStateStore {
            _ = try await syncStateStore.advanceMutationEpoch(
                sourceID: sourceID, mutationEpoch: syncStateMutationEpochs[sourceID, default: 0])
        }
        try await waitForCheckpointPersistence()
    }

    func recordMetadataFileReplacement(original: Song, updated: Song, in library: MusicLibrary,
                                       providerKeys: (old: String, new: String)? = nil) async throws {
        await whenStartupStateReady()
        guard original.id == updated.id, original.sourceID == updated.sourceID,
              original.filePath != updated.filePath
                || original.lyricsFileName != updated.lyricsFileName
                || original.coverArtFileName != updated.coverArtFileName
                || original.mvPath != updated.mvPath else { return }
        let sourceID = original.sourceID
        // An in-flight scan still holds the old remote ID. Fence its pending
        // snapshot before publishing the replacement under the existing Song ID.
        cancelScan(for: sourceID)
        removeCheckpoint(for: sourceID)
        if let syncStateStore {
            _ = try await syncStateStore.advanceMutationEpoch(
                sourceID: sourceID, mutationEpoch: syncStateMutationEpochs[sourceID, default: 0]
            )
        }
        try await library.relocateFile(original: original, updated: updated)
        try await waitForCheckpointPersistence()
        guard original.filePath != updated.filePath, let committed = syncStates[sourceID] else { return }
        // 已提交的索引是映射的文件:改一行要整份拷进堆里(几十万行时上百 MB),不在主线程上做。
        let baseline = (revision: syncStateAppliedRevisions[sourceID, default: 0],
                        epoch: syncStateMutationEpochs[sourceID, default: 0])
        let edited = await Task.detached(priority: .userInitiated) {
            Self.relocatingIndexedFile(in: committed, original: original, updated: updated, providerKeys: providerKeys)
        }.value
        // 改写期间这个源又提交过、或作废了:不拿旧的底子盖回去,下次扫描自己对得上。
        guard let edited,
              syncStateAppliedRevisions[sourceID, default: 0] == baseline.revision,
              syncStateMutationEpochs[sourceID, default: 0] == baseline.epoch,
              syncStates[sourceID] != nil else { return }
        try await persistSyncState(edited)
    }

    /// 一首歌的文件换了位置以后,扫描索引里它那一行搬到新键下(歌曲 ID 不变)。找不到那一行、
    /// 或新键已被别的歌占着时返回 nil。
    private nonisolated static func relocatingIndexedFile(
        in committed: SourceSyncState,
        original: Song,
        updated: Song,
        providerKeys: (old: String, new: String)?
    ) -> SourceSyncState? {
        var state = committed
        let candidates = [providerKeys?.old, original.filePath, "path:\(original.filePath.lowercased())"].compactMap { $0 }
        guard let oldKey = candidates.first(where: { state.index[$0]?.songIDs == [original.id] }),
              var entry = state.index[oldKey],
              !entry.isDirectory else { return nil }
        let newKey = providerKeys?.new ?? (oldKey.hasPrefix("path:") ? "path:\(updated.filePath.lowercased())" : updated.filePath)
        guard state.index[newKey] == nil || state.index[newKey]?.songIDs == [original.id] else { return nil }
        state.index.removeValue(forKey: oldKey)
        entry.stableKey = newKey
        entry.path = updated.filePath
        let previousParent = (original.filePath as NSString).deletingLastPathComponent
        let newParent = (updated.filePath as NSString).deletingLastPathComponent
        if previousParent != newParent {
            entry.parentPath = newParent.isEmpty || newParent == "." ? "/" : newParent
        }
        if oldKey.hasPrefix("path:") || entry.displayName == (original.filePath as NSString).lastPathComponent {
            entry.displayName = (updated.filePath as NSString).lastPathComponent
        }
        entry.size = updated.fileSize
        entry.modifiedDate = updated.lastModified
        entry.revision = updated.revision
        entry.sidecarFingerprint = nil
        state.index[newKey] = entry
        if oldKey != newKey { state.identityAliases[oldKey] = newKey }
        state.missingStableKeys.removeValue(forKey: oldKey)
        state.missingStableKeys.removeValue(forKey: newKey)
        return state
    }

    /// 文件页给一个目录改了名:里面的歌换成新路径(歌曲 ID 不变,播放记录、歌单都还在),
    /// 扫描索引里这棵子树一起搬过去,下次扫描按原来的 ID 认回它们,不会删掉一批再新增一批。
    /// 发出的位置变更通知让本机缓存与离线下载跟着改名。返回搬过去的歌。
    func recordFolderRelocation(
        sourceID: String,
        from oldPath: String,
        to newPath: String,
        in library: MusicLibrary
    ) async throws -> [Song] {
        await whenStartupStateReady()
        cancelScan(for: sourceID)
        removeCheckpoint(for: sourceID)
        if let syncStateStore {
            _ = try await syncStateStore.advanceMutationEpoch(
                sourceID: sourceID, mutationEpoch: syncStateMutationEpochs[sourceID, default: 0]
            )
        }
        let moved = try await library.relocateFolder(sourceID: sourceID, from: oldPath, to: newPath)
        try await waitForCheckpointPersistence()
        if let committed = syncStates[sourceID] {
            // 同上:整份拷索引不在主线程上做;期间这个源又提交过、作废了就不写。
            let baseline = (revision: syncStateAppliedRevisions[sourceID, default: 0],
                            epoch: syncStateMutationEpochs[sourceID, default: 0])
            let relocatedState = await Task.detached(priority: .userInitiated) { () -> SourceSyncState? in
                var state = committed
                return SourceFolderRelocationPolicy.relocate(&state, from: oldPath, to: newPath) > 0 ? state : nil
            }.value
            if let relocatedState,
               syncStateAppliedRevisions[sourceID, default: 0] == baseline.revision,
               syncStateMutationEpochs[sourceID, default: 0] == baseline.epoch,
               syncStates[sourceID] != nil {
                try await persistSyncState(relocatedState)
            }
        }
        plog("📁 Folder relocated source=\(sourceID.prefix(8))… songs=\(moved.count)")
        return moved
    }

    /// The catalogue revision the last committed walk or incremental pass
    /// saw. A server change check that has no baseline of its own yet compares
    /// against it rather than refreshing blind.
    func committedCatalogRevision(for sourceID: String) -> String? {
        syncStates[sourceID]?.catalogSyncMarker?.catalogRevision
    }

    func sourceFileName(for song: Song) -> String? {
        guard let index = syncStates[song.sourceID]?.index else { return nil }
        // Opaque file-ID providers use the ID as their stable key. Path-based
        // providers use the scanner's normalized path key instead.
        let keys = FnMusicAPIProtocol.trackGUID(from: song.filePath) != nil
            ? ["hierarchy-song:\(song.id)"]
            : [song.filePath, "path:\(song.filePath.lowercased())"]
        for key in keys {
            guard let item = index[key],
                  !item.isDirectory, item.path == song.filePath,
                  item.songIDs.contains(song.id),
                  let name = item.displayName, !name.isEmpty else { continue }
            return name
        }
        return nil
    }

    /// `startFolderTopologyRebuildsIfNeeded` 有没有可能要干活:启动状态还没读完(答不了),或者有启用中的、
    /// 可能要重建目录层级的音乐源(服务端曲库、UPnP、用不透明条目 ID 的网盘)。不读曲库,所以歌曲模型
    /// 不在内存里时也答得出;真要不要重建(源里有没有歌、同步状态缺不缺层级)在曲库发布之后照旧细查。
    func mayNeedFolderTopologyRebuild(sourceStore: SourcesStore) -> Bool {
        guard isStartupStateReady else { return true }
        guard folderTopologyRebuildTask == nil else { return false }
        return sourceStore.sources.contains { source in
            source.isEnabled && !source.isDeleted
                && (source.type.isServerLibrary || source.type == .upnp || source.type.usesOpaqueDirectoryIdentifiers)
        }
    }

    func startFolderTopologyRebuildsIfNeeded(
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?
    ) {
        guard isStartupStateReady else {
            let generation = deferredStartupWorkGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.whenStartupStateReady()
                guard self.deferredStartupWorkGeneration == generation else { return }
                self.startFolderTopologyRebuildsIfNeeded(
                    sourceManager: sourceManager, library: library,
                    sourceStore: sourceStore, scraperService: scraperService
                )
            }
            return
        }
        guard folderTopologyRebuildTask == nil else { return }
        guard !Self.shouldDeferAutomaticServerCatalogWork(
            context: .foregroundResume,
            resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(.foregroundResume) ?? true
        ) else { return }
        let populatedSourceIDs = Set(library.songCountsBySourceID().filter { $0.value > 0 }.map(\.key))
        let sourceIDs = sourceStore.sources
            .filter { source in
                // 用不透明条目 ID 的网盘同样只能从同步状态恢复文件夹层级，
                // 丢了就得靠这里重走一次目录遍历。
                let usesOpaqueTopology = source.type.usesOpaqueDirectoryIdentifiers
                guard source.isEnabled,
                      !source.isDeleted,
                      source.type.isServerLibrary
                        || source.type == .upnp
                        || usesOpaqueTopology,
                      populatedSourceIDs.contains(source.id) else { return false }
                return true
            }
            .map(\.id)
        guard !sourceIDs.isEmpty else { return }

        folderTopologyRebuildGeneration += 1
        let generation = folderTopologyRebuildGeneration
        folderTopologyRebuildTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.folderTopologyRebuildGeneration == generation {
                    self.folderTopologyRebuildTask = nil
                }
            }
            for sourceID in sourceIDs {
                guard !Self.shouldDeferAutomaticServerCatalogWork(
                    context: .foregroundResume,
                    resourcesAllowWork: self.automaticServerCatalogWorkAllowedHandler?(.foregroundResume) ?? true
                ) else { return }
                guard !Task.isCancelled,
                      let source = sourceStore.source(id: sourceID),
                      source.isEnabled,
                      !source.isDeleted else { continue }
                let recoversInterruptedCommit = !source.type.usesOpaqueDirectoryIdentifiers
                    && self.checkpoints[sourceID] != nil
                if !recoversInterruptedCommit {
                    let state = self.syncStates[sourceID]
                    let worker = Task.detached(priority: .utility) {
                        SourceSyncFolderTopologyPolicy.requiresRebuild(sourceType: source.type, state: state)
                    }
                    let needsRebuild = await withTaskCancellationHandler {
                        await worker.value
                    } onCancel: { worker.cancel() }
                    guard needsRebuild,
                          self.syncStates[sourceID]?.scanEpoch == state?.scanEpoch,
                          self.syncStates[sourceID]?.lastSuccessfulSyncAt == state?.lastSuccessfulSyncAt,
                          self.syncStates[sourceID]?.index.count == state?.index.count else { continue }
                }
                guard !Task.isCancelled,
                      let current = sourceStore.source(id: sourceID), current.isEnabled, !current.isDeleted,
                      MusicSourceScopeFingerprint.make(for: current) == MusicSourceScopeFingerprint.make(for: source),
                      !Self.shouldDeferAutomaticServerCatalogWork(
                        context: .foregroundResume,
                        resourcesAllowWork: self.automaticServerCatalogWorkAllowedHandler?(.foregroundResume) ?? true
                      ) else { continue }
                guard self.scanSource(
                    source,
                    mode: .deep,
                    snapshotExecutionContext: .foregroundResume,
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService
                ) else { continue }
                if let scanTask = self.activeTasks[sourceID] {
                    await scanTask.value
                }
            }
        }
    }

    func pauseFolderTopologyRebuildScheduling() {
        folderTopologyRebuildGeneration += 1
        folderTopologyRebuildTask?.cancel()
        folderTopologyRebuildTask = nil
    }

    /// 资料库「文件夹」页能不能只重扫其中一个文件夹。群晖经典连接走专用的 File Station
    /// 遍历，没有逐目录对账的索引，只能整源扫。
    static func supportsFolderRescan(_ source: MusicSource) -> Bool {
        source.type.supportsFolderRescan
            && !(source.type == .synology && source.connectionConfiguration == nil)
    }

    /// 只重扫所选子树；整源扫描留下的断点独立保留。
    @discardableResult
    func rescanFolder(
        of source: MusicSource,
        request: SourceFolderRescanRequest,
        mode: SourceSyncMode = .automatic,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService? = nil
    ) -> Bool {
        guard Self.supportsFolderRescan(source) else { return false }
        return scanSource(
            source,
            mode: mode,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService,
            folderRescan: request
        )
    }

    @discardableResult
    func scanSource(
        _ source: MusicSource,
        mode: SourceSyncMode = .automatic,
        snapshotExecutionContext: BaiduSnapshotExecutionContext = .userInitiatedForeground,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService? = nil,
        folderRescan: SourceFolderRescanRequest? = nil,
        requestsContinuedProcessing: Bool = true,
        automaticRefreshIsAllowed: (() -> Bool)? = nil
    ) -> Bool {
        guard snapshotExecutionContext == .userInitiatedForeground || automaticScansAllowed() else { return false }
        finishStartupStateLoading()
        let source = sourceStore.source(id: source.id) ?? source
        guard activeTasks[source.id] == nil else { return false }
        guard !source.isDeleted else {
            removeCheckpoint(for: source.id)
            scanStates[source.id] = nil
            return false
        }
        guard source.isEnabled else { return false }
        if snapshotExecutionContext != .userInitiatedForeground {
            guard checkpoints[source.id]?.isPausedByUser != true else { return false }
            guard automaticRefreshIsAllowed?() ?? true else { return false }
            if !activeTasks.isEmpty {
                if queuedAutomaticScans[source.id] == nil {
                    let expectedScope = MusicSourceScopeFingerprint.make(for: source)
                    automaticScanOrder.append(source.id)
                    queuedAutomaticScans[source.id] = QueuedAutomaticScan(
                        isRefresh: automaticRefreshIsAllowed != nil,
                        start: { [weak self] in
                            guard let self, let current = sourceStore.source(id: source.id),
                                  MusicSourceScopeFingerprint.make(for: current) == expectedScope else { return }
                            self.scanSource(
                                current, mode: mode, snapshotExecutionContext: snapshotExecutionContext,
                                sourceManager: sourceManager, library: library, sourceStore: sourceStore,
                                scraperService: scraperService, folderRescan: folderRescan,
                                requestsContinuedProcessing: requestsContinuedProcessing,
                                automaticRefreshIsAllowed: automaticRefreshIsAllowed
                            )
                        }
                    )
                }
                return false
            }
        }
        // 手动扫描或已经轮到的请求接管同一来源，不能在它完成后再补跑旧请求。
        discardQueuedAutomaticScan(for: source.id)
        if Self.requiresAutomaticServerCatalogResourceGate(source.type),
           Self.shouldDeferAutomaticServerCatalogWork(
               context: snapshotExecutionContext,
               resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(snapshotExecutionContext) ?? true
           ) {
            recordScanInterruption(sourceID: source.id)
            return false
        }

        // 整库来源没有额外的目录选择步骤。Local 已由用户选择的 basePath
        // 确定范围；媒体服务器与 Apple Music Library 也天然是完整资料库。
        // 统一用 "/" 哨兵触发 connector.scanSongs(from: "/")，避免 Local
        // 因 extraConfig 没有目录数组而在保存后静默跳过扫描。
        guard let normalizedDirs = scanDirectories(for: source) else { return false }
        let checkpointScopeFingerprint = Self.scopeFingerprint(
            for: source,
            directories: normalizedDirs
        )
        let folderRoots: Set<String>?
        if let folderRescan {
            guard Self.supportsFolderRescan(source) else { return false }
            guard mode != .deep || folderTagRereadHandler != nil else { return false }
            let prior = syncStates[source.id].flatMap {
                $0.matchesScope(sourceID: source.id, scopeFingerprint: checkpointScopeFingerprint) ? $0 : nil
            }
            let selected = normalizedDirs + (prior?.rootIdentities.map(\.currentPath) ?? [])
            switch folderRescan.target {
            case .directory(let candidates):
                folderRoots = SourceSyncSubtreePolicy.directoryRoots(
                    candidates: candidates, selectedRoots: selected, sourceType: source.type
                )
            case .anchor(let songID, let levels):
                if let prior, let path = SourceSyncSubtreePolicy.directory(
                    containingSongID: songID, levelsAbove: levels, in: prior.index
                ) {
                    folderRoots = source.type.usesOpaqueDirectoryIdentifiers ? [path] :
                        SourceSyncSubtreePolicy.directoryRoots(candidates: [path], selectedRoots: selected, sourceType: source.type)
                } else if !source.type.usesOpaqueDirectoryIdentifiers,
                          let song = library.song(id: songID), song.sourceID == source.id, levels >= 0 {
                    var path = (song.filePath as NSString).deletingLastPathComponent
                    for _ in 0..<levels {
                        guard !SourceDirectorySelectionPolicy.isRootPath(path) else { return false }
                        path = (path as NSString).deletingLastPathComponent
                    }
                    folderRoots = SourceSyncSubtreePolicy.directoryRoots(
                        candidates: [path], selectedRoots: selected, sourceType: source.type
                    )
                } else {
                    return false
                }
            }
            guard folderRoots?.isEmpty == false else { return false }
        } else {
            folderRoots = nil
        }
        // Provider-native folder rows and their songs form one snapshot. They
        // remain atomic, but Navidrome can stage complete search3 pages in a
        // private checkpoint and resume without publishing a partial library.
        let requiresAtomicCatalogCommit = source.type.isServerLibrary || source.type == .upnp
        if mode == .deep, folderRoots == nil, !requiresAtomicCatalogCommit {
            // “Deep Scan” is an explicit fresh reconciliation. The ordinary
            // scan action resumes a checkpoint; carrying that partial queue
            // into this mode would make the two operations behave identically.
            removeCheckpoint(for: source.id)
        }
        // Atomic catalogue scans ignore the old checkpoint below, but keep its
        // durable recovery marker until the fresh preparing checkpoint replaces
        // it. This closes the relaunch window between detecting an interrupted
        // song/topology commit and recording the corrective deep scan.
        let supportsAtomicCatalogResume = source.type.usesPagedCatalogStaging
        let checkpoint = folderRoots != nil || mode == .deep
            || (requiresAtomicCatalogCommit && !supportsAtomicCatalogResume)
            ? nil
            : resumeCheckpoint(
                for: source.id,
                directories: normalizedDirs,
                scopeFingerprint: checkpointScopeFingerprint
            )
        let resumeSongs = checkpoint?.songs ?? []
        let resumesPagedCatalog = checkpoint?.subsonicCatalogState != nil
        let resumedSnapshotProgress = checkpoint?.baiduSnapshotState.map {
            BaiduSnapshotProgressPolicy.progress(for: $0)
        }
        let resumeCount = resumedSnapshotProgress?.completedCount
            ?? checkpoint?.subsonicCatalogState?.stagedSongCount
            ?? checkpoint?.scannedSongCount
            ?? checkpoint?.songs.count
            ?? 0
        let resumeTotal = resumedSnapshotProgress?.totalCount
            ?? checkpoint?.totalCount
            ?? 0

        if !resumeSongs.isEmpty, !resumesPagedCatalog {
            // resume 阶段恢复 checkpoint 内容, 是部分扫描结果, 不应触发"已删除"
            // 通知 (otherwise listener 会把还没扫到的歌的本地缓存全清)。
            // 这次 addSongs 带 pruneMissingSongs: false, 不会移除任何没出现在
            // 入参里的歌, 所以不需要再把该源的已知歌全量回灌 —— 那是一次跑在
            // scenePhase 回调里的 O(资料库) 合并。这里只补齐资料库中还缺的
            // checkpoint 行, 外加路径/大小/版本已经和 checkpoint 对不上的行 ——
            // 后者不能等首次增量 flush: 这次续扫要是在 flush 之前就失败
            // (登录/诊断失败、后台窗口到期、checkScanCommitFence 抛错),
            // 资料库会继续留着旧的 filePath/fileSize/revision,
            // MetadataBackfill.isStillReadable 会据此把这些行的读取结果全丢掉。
            // 其余字段的更新仍由首次增量 flush 与 completeScan 通过
            // existingForScan 一并提交, 完整扫描结束后再做真正的删除对账。
            // 连接器扫描的 checkpoint 只存还没入库的那一小段 (见
            // `ScanCheckpoint.songs`), 所以这里通常只有几十行; 专用 NAS
            // 遍历仍然存整份快照, 两种都按缺什么补什么处理。
            let seedSongs = resumeSongs.filter { row in
                guard let existing = library.song(id: row.id) else { return true }
                return Self.resumeSeedNeedsUpdate(checkpointRow: row, libraryRow: existing)
            }
            if !seedSongs.isEmpty {
                library.addSongs(
                    seedSongs,
                    affectedSourceIDs: Set([source.id]),
                    notifyRemovals: false,
                    pruneMissingSongs: false
                )
            }
            let acceptedCount = library.songCountsBySourceID()[source.id] ?? 0
            rememberCoalescingSourceStore(sourceStore)
            sourceStore.updateLocalCoalesced(source.id) { $0.songCount = acceptedCount }
        }

        lastProgressFrameBySourceID[source.id] = nil
        scanStates[source.id] = ScanState(
            isScanning: true,
            currentFile: String(localized: "source_diag_preparing_scan"),
            scannedCount: resumeCount,
            totalCount: resumeTotal,
            hasPendingWork: true
        )

        // Make the scan intent durable before diagnose/login/connect can issue
        // network I/O. Existing progress for the same scope wins unchanged;
        // FnMusic receives only a restart-from-page-1 intent, never a partial
        // catalogue. Apple Music uses its separate library sync path.
        let initialCheckpointWrite: Task<Bool, Never>?
        if source.type == .appleMusic || folderRoots != nil {
            initialCheckpointWrite = nil
        } else {
            checkpoints[source.id] = ScanCheckpointPreparationPolicy.preparingCheckpoint(
                existing: checkpoint,
                directories: normalizedDirs,
                mode: mode,
                scopeFingerprint: checkpointScopeFingerprint
            )
            checkpoints[source.id]?.isPausedByUser = false
            initialCheckpointWrite = persistCheckpoints(force: true)
        }

        beginBackgroundTask(for: source.id)

        postScanMaintenance.isPaused = true
        postScanMaintenance.invalidate(sourceID: source.id)
        scanGenerations[source.id, default: 0] += 1
        let generation = scanGenerations[source.id] ?? 0
        // Only the latest scan of a source decides whether its failure is
        // worth a notification.
        if snapshotExecutionContext == .userInitiatedForeground {
            userInitiatedScanSourceIDs.insert(source.id)
        } else {
            userInitiatedScanSourceIDs.remove(source.id)
        }
        if folderRoots != nil { activeFolderScans.insert(source.id) }
        if folderRoots == nil, LocalImportService.isManagedSource(source) {
            localImportScanRevisions[source.id] = (generation, LocalImportService.pendingScanRevision)
        }

        let taskPriority = ScanExecutionProfilePolicy.taskPriority(
            for: currentExecutionProfile,
            context: snapshotExecutionContext
        )
        let task = Task(priority: taskPriority) {
            // 6c: 这一轮扫描(连同提交和收尾)跑完之前占住歌曲模型,跑到一半模型被放掉,后面读到的就是空库。
            // 模型此刻在内存里才占(立刻拿到);启动装载中照旧不等,由提交前的就绪等待接住。
            // 写在下面的收尾之前:收尾先跑(它会接着起排队的扫描),然后才放手。
            let modelHold: MusicLibrary.SongModelHold? = library.isReady ? await library.holdSongModel(.scan) : nil
            defer { modelHold?.end(); endLateSongModelHold(sourceID: source.id, generation: generation) }
            defer {
                // Only release shared state if we're still the current scan.
                // A cancelled-but-resuming old task must not wipe the
                // activeTasks entry / background-task assertion of a newer
                // scan the user launched after cancelling this one.
                if isCurrentScan(source.id, generation: generation) {
                    activeTasks[source.id] = nil
                    activeFolderScans.remove(source.id)
                    endBackgroundTask(for: source.id)
                    let state = scanStates[source.id]
                    let completed = state?.canResume != true && state?.failureMessage == nil
                    if completed { forgetUserInitiatedScanIntent(for: source.id) }
                    finishContinuedProcessing(for: source.id, scanCompleted: completed)
                    drainAutomaticScansIfIdle()
                    postScanMaintenance.isPaused = !activeTasks.isEmpty
                }
                if localImportScanRevisions[source.id]?.generation == generation {
                    localImportScanRevisions[source.id] = nil
                }
            }

            if let initialCheckpointWrite,
               await initialCheckpointWrite.value == false {
                guard !Task.isCancelled,
                      isCurrentScan(source.id, generation: generation),
                      sourceCanContinue(source.id, sourceStore: sourceStore) else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(
                        for: SourceError.connectionFailed("Unable to persist scan checkpoint"),
                        source: source
                    ),
                    scannedCount: resumeCount,
                    totalCount: resumeTotal
                )
                return
            }

            guard !Task.isCancelled,
                  isCurrentScan(source.id, generation: generation),
                  sourceCanContinue(source.id, sourceStore: sourceStore) else {
                if isCurrentScan(source.id, generation: generation) {
                    scanStates[source.id] = nil
                }
                return
            }

            if source.type == .baiduPan,
               snapshotExecutionContext == .foregroundResume {
                do {
                    try await Task.sleep(
                        for: .seconds(BaiduSnapshotExecutionPolicy.foregroundResumeDelay)
                    )
                } catch {
                    if isCurrentScan(source.id, generation: generation) {
                        recordScanInterruption(
                            sourceID: source.id,
                            scannedCount: resumeCount,
                            totalCount: resumeTotal
                        )
                    }
                    return
                }
                guard !Task.isCancelled,
                      isCurrentScan(source.id, generation: generation),
                      sourceCanContinue(source.id, sourceStore: sourceStore) else {
                    return
                }
            }

            // Synology has a dedicated authenticated scan path below and may
            // already hold the exact API session established by the directory
            // picker (including a just-completed TOTP challenge). Running the
            // generic connector preflight first can reuse a connector created
            // before the user corrected a bad password, falsely rejecting the
            // scan before that valid session gets a chance to run.
            let usesDedicatedSynologyScan = source.type == .synology
                && source.connectionConfiguration == nil
            if !usesDedicatedSynologyScan {
                let diagnosticDirectories = folderRoots?.sorted() ?? normalizedDirs
                let preflight: SourceDiagnosticReport
                if let diagnosticProvider {
                    preflight = await diagnosticProvider(source, diagnosticDirectories)
                } else {
                    preflight = await sourceManager.diagnose(source: source, directories: diagnosticDirectories)
                }
                guard isCurrentScan(source.id, generation: generation),
                      sourceCanContinue(source.id, sourceStore: sourceStore) else {
                    if isCurrentScan(source.id, generation: generation) {
                        scanStates[source.id] = nil
                    }
                    return
                }
                if preflight.wasCancelled {
                    recordScanInterruption(
                        sourceID: source.id,
                        scannedCount: resumeCount,
                        totalCount: resumeTotal
                    )
                    return
                }
                if preflight.blockingFailure != nil {
                    recordScanFailure(
                        sourceID: source.id,
                        message: sourceManager.scanFailureMessage(for: preflight),
                        scannedCount: resumeCount,
                        totalCount: resumeTotal
                    )
                    return
                }
            }

            scanStates[source.id]?.currentFile = checkpoint?.currentFile ?? ""

            if usesDedicatedSynologyScan {
                await scanSynology(
                    source: source,
                    generation: generation,
                    directories: normalizedDirs,
                    resumeSongs: resumeSongs,
                    snapshotExecutionContext: snapshotExecutionContext,
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService,
                    checkpoint: checkpoints[source.id] ?? checkpoint
                )
            } else if source.type != .appleMusic {
                await scanConnectorSource(
                    source: source,
                    generation: generation,
                    directories: normalizedDirs,
                    resumeSongs: resumeSongs,
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService,
                    mode: mode,
                    snapshotExecutionContext: snapshotExecutionContext,
                    checkpoint: folderRoots == nil ? checkpoints[source.id] ?? checkpoint : nil,
                    folderRoots: folderRoots
                )
            } else {
                // Apple Music 不走文件 scan, 走 AppleMusicLibraryService.sync()
                // 拉 user library (用户在 Settings 里手动点同步)。这里 noop。
            }
        }
        activeTasks[source.id] = task
        if automaticRefreshIsAllowed != nil {
            automaticRefreshDidStartHandler?(source.id)
        }
        requestContinuedProcessing(
            for: source,
            context: snapshotExecutionContext,
            allowsSystemTask: requestsContinuedProcessing,
            scannedCount: resumeCount,
            totalCount: resumeTotal
        )
        return true
    }

    /// 用户在前台点「扫描 / 继续扫描」时向系统申请一段 continued processing
    /// 时间。iOS 26 起这是让一次用户发起的长任务在离开 app 之后继续跑的正规
    /// 途径; 在此之前扫描只有 ~30 秒的 UIKit 断言, 加一次由系统决定时机的
    /// BGProcessing 唤醒, 所以离开 app 基本等于扫描停住 (#99)。
    /// - Parameter allowsSystemTask: 设备传输每收完一个文件就扫一次, 每次都申请会让系统
    ///   任务卡片一首一弹、一首一响 (#201); 这类扫描传 false, 只走普通的前台生命周期。
    private func requestContinuedProcessing(
        for source: MusicSource,
        context: BaiduSnapshotExecutionContext,
        allowsSystemTask: Bool = true,
        scannedCount: Int,
        totalCount: Int
    ) {
        #if os(iOS)
        // 不申请系统任务的扫描也不记意图, 免得回到前台续扫时补申请一次。
        guard allowsSystemTask else { return }
        if context == .userInitiatedForeground,
           !Self.isForegroundOnlyScanSource(source.type) {
            userInitiatedScanIntents.insert(source.id)
        }
        #if !targetEnvironment(macCatalyst)
        guard #available(iOS 26.0, *) else { return }
        guard ScanContinuedProcessingPolicy.requestDisposition(
            context: context,
            isForegroundOnlySource: Self.isForegroundOnlyScanSource(source.type),
            isApplicationActive: UIApplication.shared.applicationState == .active,
            hasUserInitiatedIntent: userInitiatedScanIntents.contains(source.id),
            hasExistingSession: continuedScanSessions[source.id] != nil
        ) == .submit else { return }
        let sourceID = source.id
        let identifier = UUID()
        let session = ScanContinuedProcessingSession(
            identifier: identifier,
            sourceName: source.name,
            scannedCount: scannedCount,
            totalCount: totalCount,
            started: { [weak self] in
                // 时间已经由系统给出, 那条 ~30 秒的断言只剩下取消扫描的能力。
                self?.endBackgroundTask(for: sourceID)
            },
            expired: { [weak self] reason in
                guard let self,
                      self.continuedScanSessions[sourceID]?.identifier == identifier else { return }
                self.continuedScanSessions[sourceID] = nil
                guard reason.pausesScan(
                    isApplicationActive: UIApplication.shared.applicationState == .active,
                    isBackgroundPlaybackActive: self.backgroundPlaybackProfileActive
                ) else { return }
                // expiration 也可能来自用户点取消，不能在前台继续或自动重启。
                self.cancelScan(for: sourceID, automaticallyResumes: reason != .systemExpiration)
            }
        )
        continuedScanSessions[sourceID] = session
        if !session.submit() { continuedScanSessions[sourceID] = nil }
        #endif
        #endif
    }

    /// 只在前台跑的扫描: 百度网盘的快照遍历 (见 `suspendForegroundOnlyScans`),
    /// 以及根本不走文件扫描的 Apple Music。
    nonisolated static func isForegroundOnlyScanSource(_ sourceType: MusicSourceType) -> Bool {
        sourceType == .baiduPan
            || sourceType == .appleMusic
            || sourceType == .appleMusicLibrary
    }

    private func finishContinuedProcessing(for sourceID: String, scanCompleted: Bool) {
        #if os(iOS)
        guard let session = continuedScanSessions.removeValue(forKey: sourceID) else { return }
        session.finish(scanCompleted: scanCompleted)
        #endif
    }

    private func forgetUserInitiatedScanIntent(for sourceID: String) {
        #if os(iOS)
        userInitiatedScanIntents.remove(sourceID)
        #endif
    }

    private func updateContinuedProcessingProgress(
        for sourceID: String,
        scannedCount: Int,
        totalCount: Int
    ) {
        #if os(iOS)
        continuedScanSessions[sourceID]?.update(
            scannedCount: scannedCount,
            totalCount: totalCount
        )
        #endif
    }

    /// Starts a fresh incremental scan after the user finishes changing a
    /// source's directory selection.
    ///
    /// Directory pickers persist their binding while the sheet is open. The
    /// caller captures the selection before presenting the picker and passes
    /// it here when the picker closes. Comparing normalized effective roots
    /// avoids rescanning for ordering changes or a child directory that is
    /// already covered by a selected parent.
    func scanAfterDirectorySelectionChange(
        sourceID: String,
        previousDirectories: [String],
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService? = nil
    ) {
        guard let source = sourceStore.source(id: sourceID),
              source.isEnabled,
              !source.isDeleted else { return }

        let previous = normalizedDirectories(previousDirectories)
        let current = normalizedDirectories(source.scannedDirectories)
        guard !current.isEmpty, current != previous else { return }

        // A checkpoint belongs to the old directory scope. If a scan is
        // currently running, invalidate it before launching the replacement;
        // generation fencing keeps the cancelled task from overwriting the
        // new scan's state when its async work eventually unwinds.
        cancelScan(for: sourceID)
        removeCheckpoint(for: sourceID)
        scanSource(
            source,
            mode: .deep,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    /// Google Drive 在选择器里选完文件之后:和改了扫描目录一样,停掉正在跑的扫描、丢掉旧断点、
    /// 完整扫一遍。再次选择时目录仍是「/」,`scanAfterDirectorySelectionChange` 会因为目录没变
    /// 什么都不做,所以单独一个入口。
    ///
    /// 开扫之前先在同步状态上记下「这一轮暂存移除」,所以不论扫描范围变没变、中途有没有重启,
    /// 这一轮列表里没有的歌都只暂存待确认,不会被删(`GoogleDrivePickedFilesRemovalPolicy`)。
    /// 记不下来就不扫。
    @discardableResult
    func scanAfterPickedFilesChange(
        sourceID: String,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService? = nil
    ) async -> Bool {
        guard let source = sourceStore.source(id: sourceID),
              source.isEnabled,
              !source.isDeleted,
              source.usesGoogleDrivePickedFiles else { return false }
        cancelScan(for: sourceID)
        removeCheckpoint(for: sourceID)
        guard await requestPickedFilesRemovalHold(sourceID: sourceID) else { return false }
        guard let current = sourceStore.source(id: sourceID), current.usesGoogleDrivePickedFiles else { return false }
        return scanSource(
            current,
            mode: .deep,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    /// 在已有的同步状态上挂一个空的待确认,让下一次完整扫描走暂存。源上已经挂着这类确认
    /// (待确认、已保留、已确认移除)时原样留着;没有同步状态时扫描范围本来就对不上,也会暂存。
    private func requestPickedFilesRemovalHold(sourceID: String) async -> Bool {
        guard var state = syncStates[sourceID] else { return true }
        if let kind = state.reconciliation?.kind,
           GoogleDrivePickedFilesRemovalPolicy.holdKinds.contains(kind) {
            return true
        }
        state.reconciliation = SourceSyncReconciliation(
            kind: .pickedFilesRemovalConfirmation,
            unresolvedStableKeys: [],
            detectedAt: Date()
        )
        state.requiresDeepScan = true
        do {
            try await persistSyncState(state)
            return true
        } catch {
            plog("⚠️ Picked-files scan not started for \(sourceID.prefix(8))…: hold marker not saved: \(error.localizedDescription)")
            return false
        }
    }

    /// 用户在「这些歌不在所选文件里」上选了移除:记下确认,再完整扫一遍。只移除确认时列出的、
    /// 而且这一轮仍然不在列表里的歌;期间又被选回来的照旧留着。
    func confirmPickedFilesRemoval(
        sourceID: String,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService? = nil
    ) async {
        guard await recordPickedFilesRemovalDecision(sourceID: sourceID, as: .pickedFilesRemovalConfirmed) else { return }
        await scanAfterPickedFilesChange(
            sourceID: sourceID,
            sourceManager: sourceManager,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService
        )
    }

    /// 用户选了保留:歌都留着,不再提示,直到又有新的歌不在列表里。
    func keepPickedFilesRemoval(sourceID: String) async {
        _ = await recordPickedFilesRemovalDecision(sourceID: sourceID, as: .pickedFilesRemovalKept)
    }

    private func recordPickedFilesRemovalDecision(
        sourceID: String,
        as kind: SourceSyncReconciliation.Kind
    ) async -> Bool {
        // 提示只在没在扫描时显示;正在扫的那一轮提交时会按它开始时的状态重新给出提示。
        guard scanStates[sourceID]?.isScanning != true,
              var state = syncStates[sourceID],
              let pending = state.reconciliation,
              pending.kind == .pickedFilesRemovalConfirmation,
              !pending.unresolvedStableKeys.isEmpty else { return false }
        state.reconciliation = SourceSyncReconciliation(
            kind: kind,
            unresolvedStableKeys: pending.unresolvedStableKeys,
            detectedAt: pending.detectedAt
        )
        do {
            try await persistSyncState(state)
        } catch {
            plog("⚠️ Picked-files removal decision not saved for \(sourceID.prefix(8))…: \(error.localizedDescription)")
            return false
        }
        if var scanState = scanStates[sourceID] {
            scanState.reconciliationMessage = nil
            scanState.pickedFilesRemovalCount = nil
            scanStates[sourceID] = scanState
        }
        plog("☁️ Picked-files removal for \(sourceID.prefix(8))…: \(kind.rawValue) count=\(pending.unresolvedStableKeys.count)")
        return true
    }

    /// A completed source has no continuation work. Lifecycle code uses this
    /// gate so entering the background does not manufacture a scan task just
    /// to discover that the checkpoint store is empty.
    var hasResumableScanWork: Bool {
        guard automaticScansAllowed() else { return false }
        let now = Date()
        return scanStates.contains { sourceID, state in
            state.canResume
                && (checkpoints[sourceID]?.canAutomaticallyResume(at: now) ?? true)
        }
    }

    /// Earliest moment at which a resumable checkpoint that is currently
    /// backing off after an automatic resume failure becomes eligible again.
    /// Nil when no resumable source is backing off. Baidu Pan is excluded
    /// because its snapshot walk only ever resumes in the foreground.
    func nextAutomaticResumeDate(
        at now: Date = Date(),
        sourceStore: SourcesStore?,
        networkSourcesOnly: Bool = false
    ) -> Date? {
        guard automaticScansAllowed() else { return nil }
        let backingOff = scanStates.compactMap { sourceID, state -> ScanCheckpoint? in
            guard state.canResume, activeTasks[sourceID] == nil,
                  let checkpoint = checkpoints[sourceID] else { return nil }
            if let sourceStore {
                guard let source = sourceStore.source(id: sourceID),
                      source.isEnabled, !source.isDeleted,
                      source.type != .baiduPan, source.type != .appleMusicLibrary else { return nil }
                if networkSourcesOnly {
                    #if os(iOS)
                    guard !LocalImportService.isManagedSource(source) else { return nil }
                    #else
                    guard source.type != .local else { return nil }
                    #endif
                }
            }
            return checkpoint
        }
        return ScanCheckpoint.earliestAutomaticResumeDate(in: backingOff, after: now)
    }

    /// 扫描期间向 library 批量提交的阈值 (以及进度发布节流)。改大可以显著
    /// 降低 main actor 上 rebuildIndex / persistSnapshot 的频率, 避免 1w+ 首
    /// 库 scale 时出现 "扫描期间 UI 卡顿"。1w 首库下从原本的每 10 首提交一次
    /// (1000 次 rebuildIndex) 降到每 200 首一次 (50 次), 主线程阻塞时间下降
    /// 20×。数值本身在 ScanExecutionProfilePolicy, 前台档位保持不变;
    /// 后台播放档位提交得更少, 见该 policy 的注释。
    ///
    /// Live cadence for the profile the app is in right now: a scan started in
    /// the foreground and still running after the scene backgrounds during
    /// playback adopts the reduced cadence on its next iteration.
    private func currentFlushBatchSize(completedFlushes: Int) -> Int {
        ScanExecutionProfilePolicy.flushBatchSize(
            for: currentExecutionProfile,
            completedFlushes: completedFlushes
        )
    }

    private func currentFlushInterval(completedFlushes: Int) -> TimeInterval {
        ScanExecutionProfilePolicy.flushInterval(
            for: currentExecutionProfile,
            completedFlushes: completedFlushes
        )
    }

    /// 中间提交到点了, 但用户正在滑动列表: 先攒着, 停稳之后下一次进度回调再交。
    /// 一次提交在主线程上整库合并、换可见集合, 正好落在滑动里就是顿一下。
    /// 一直在滑也最多压 15 秒、8 批(`LibraryPublishTimingPolicy`); 终态提交、
    /// 出错让路前的 `commitReadRowsBeforeExit` 都不经过这里。
    private func holdsIntermediateCommitForScroll(
        holdingSince: inout Date?,
        pendingCount: Int,
        batchSize: Int,
        sourceName: String
    ) -> Bool {
        let now = Date()
        let gate = LibraryPublishTimingPolicy.scrollGate(
            activity: UserScrollActivityMonitor.shared.activity(now: now),
            holdingSince: holdingSince,
            pendingCount: pendingCount,
            batchSize: batchSize,
            now: now
        )
        if gate == .hold {
            if holdingSince == nil {
                holdingSince = now
                plog("⏸ \(sourceName): holding scan commit while the list scrolls")
            }
            return true
        }
        if let since = holdingSince {
            plog("📥 \(sourceName): committing scan rows held \(String(format: "%.1f", now.timeIntervalSince(since)))s for scrolling"
                + (gate == .proceedDespiteScrolling ? " (still scrolling)" : ""))
        }
        holdingSince = nil
        return false
    }

    private var currentProgressPublishInterval: TimeInterval {
        ScanExecutionProfilePolicy.progressPublishInterval(for: currentExecutionProfile)
    }

    private func allowsProgressFrame(for sourceID: String, isFinal: Bool = false) -> Bool {
        let now = Date()
        if !isFinal,
           let last = lastProgressFrameBySourceID[sourceID],
           now.timeIntervalSince(last) < currentProgressPublishInterval {
            return false
        }
        lastProgressFrameBySourceID[sourceID] = now
        return true
    }

    /// Re-launch any source whose scan was interrupted (has a checkpoint with
    /// unfinished progress) and is not already running. Idempotent — safe to
    /// call on every app foreground or background-task wake.
    func resumePendingScans(
        context: BaiduSnapshotExecutionContext = .foregroundResume,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?
    ) {
        guard automaticScansAllowed() else { return }
        guard isStartupStateReady else {
            let generation = deferredStartupWorkGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.whenStartupStateReady()
                guard self.deferredStartupWorkGeneration == generation else { return }
                self.resumePendingScans(
                    context: context, sourceManager: sourceManager, library: library,
                    sourceStore: sourceStore, scraperService: scraperService
                )
            }
            return
        }
        deferredForegroundResumeTask?.cancel()
        deferredForegroundResumeTask = nil
        let now = Date()
        for (sourceID, state) in Array(scanStates) where state.canResume {
            guard activeTasks[sourceID] == nil else { continue }
            guard checkpoints[sourceID]?.canAutomaticallyResume(at: now) ?? true else {
                continue
            }
            let source = sourceStore.source(id: sourceID)
            switch ScanCheckpointSourcePolicy.disposition(
                sourceExists: source != nil,
                isEnabled: source?.isEnabled ?? false,
                isDeleted: source?.isDeleted ?? true
            ) {
            case .discard:
                removeCheckpoint(for: sourceID)
                continue
            case .retain:
                continue
            case .resume:
                break
            }
            guard let source else { continue }
            // Apple Music Library 扫描会触发 ITLibrary 初始化,弹出"访问其他
            // App 数据"的 macOS Sandbox 授权对话框。它是读本地 iTunes 数据库
            // 的全量枚举,没有"接着上次扫到一半的位置"这种增量语义,checkpoint
            // 没意义。所以启动时不主动恢复,等用户在源列表里手动点扫描再触发。
            if source.type == .appleMusicLibrary { continue }
            if source.type == .baiduPan,
               case .deferred = BaiduSnapshotRefreshPolicy.eligibility(
                   context: context,
                   hasDeterminedNetwork: NetworkMonitor.shared.hasDeterminedPath,
                   isReachable: NetworkMonitor.shared.isReachable,
                   isExpensive: NetworkMonitor.shared.isExpensive,
                   isConstrained: NetworkMonitor.shared.isConstrained,
                   isLowPowerModeEnabled: Self.isLowPowerModeEnabled,
                   hasSeriousThermalPressure: Self.hasSeriousThermalPressure
               ) {
                continue
            }
            scanSource(
                source,
                snapshotExecutionContext: context,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService
            )
        }
        // A checkpoint that is still backing off keeps its durable delay, but
        // the foreground must not strand it: nothing else re-enters this path
        // while the app stays active, so revisit it once the delay elapses.
        guard context == .foregroundResume,
              let resumeDate = nextAutomaticResumeDate(at: now, sourceStore: sourceStore) else { return }
        let delay = max(1, resumeDate.timeIntervalSince(now) + 1)
        deferredForegroundResumeTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.deferredForegroundResumeTask = nil
            self.resumePendingScans(
                context: .foregroundResume,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService
            )
        }
    }

    /// Starts only cheap provider-native delta checks that are already backed
    /// by a committed cursor. It never performs the first scan and never walks
    /// NAS/WebDAV/SMB trees in the background.
    func startPeriodicQuickSyncIfNeeded(
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?
    ) {
        guard isStartupStateReady else {
            let generation = deferredStartupWorkGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.whenStartupStateReady()
                guard self.deferredStartupWorkGeneration == generation else { return }
                self.startPeriodicQuickSyncIfNeeded(
                    sourceManager: sourceManager, library: library,
                    sourceStore: sourceStore, scraperService: scraperService
                )
            }
            return
        }
        let now = Date()
        for source in sourceStore.sources {
            guard activeTasks[source.id] == nil,
                  let next = nextPeriodicSyncDate(for: source), next.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate else {
                continue
            }
            scanSource(
                source,
                mode: .quick,
                snapshotExecutionContext: .foregroundResume,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService,
                automaticRefreshIsAllowed: { [weak self] in
                    guard let self, let current = sourceStore.source(id: source.id),
                          let next = self.nextPeriodicSyncDate(for: current) else { return false }
                    return next.timeIntervalSinceReferenceDate <= Date().timeIntervalSinceReferenceDate
                }
            )
        }
    }

    /// Earliest native-cursor refresh due date, used to submit the next iOS
    /// BGProcessing request even when there is no interrupted work.
    func nextPeriodicSyncDate(sourceStore: SourcesStore) -> Date? {
        sourceStore.sources.compactMap { nextPeriodicSyncDate(for: $0) }.min()
    }

    private func nextPeriodicSyncDate(for source: MusicSource) -> Date? {
        guard automaticScansAllowed(), source.isEnabled,
              !source.isDeleted,
              checkpoints[source.id]?.isPausedByUser != true,
              Self.supportsPeriodicNativeSync(source.type),
              automaticRefreshEnabledHandler?(source.id) == true,
              let directories = periodicDirectories(for: source),
              let state = syncStates[source.id],
              state.isUsable(
                  sourceID: source.id,
                  scopeFingerprint: Self.scopeFingerprint(for: source, directories: directories)
              ),
              !SourceSyncFolderTopologyPolicy.requiresRebuild(
                  sourceType: source.type,
                  state: state
              ) else { return nil }
        let interval = automaticRefreshIntervalHandler?(source.id) ?? .sixHours
        guard let next = SourcePeriodicSyncPolicy.nextSyncDate(for: state, interval: interval) else { return nil }
        // 游标提交之后还可能保存目录和资料库，以最终完成时间作为下一轮的下限。
        return max(next, source.lastScannedAt?.addingTimeInterval(interval.timeInterval) ?? .distantPast)
    }

    private nonisolated static func supportsPeriodicNativeSync(_ type: MusicSourceType) -> Bool {
        SourcePeriodicSyncPolicy.supportsAutomaticRefresh(type)
    }

    private nonisolated static var isLowPowerModeEnabled: Bool {
        #if os(iOS)
        ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        false
        #endif
    }

    private nonisolated static var hasSeriousThermalPressure: Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            true
        case .nominal, .fair:
            false
        @unknown default:
            true
        }
    }

    private func canContinueBaiduSnapshot(
        context: BaiduSnapshotExecutionContext,
        sourceID: String,
        generation: Int,
        sourceStore: SourcesStore
    ) -> Bool {
        guard isCurrentScan(sourceID, generation: generation),
              sourceCanContinue(sourceID, sourceStore: sourceStore) else {
            return false
        }
        return BaiduSnapshotRefreshPolicy.eligibility(
            context: context,
            hasDeterminedNetwork: NetworkMonitor.shared.hasDeterminedPath,
            isReachable: NetworkMonitor.shared.isReachable,
            isExpensive: NetworkMonitor.shared.isExpensive,
            isConstrained: NetworkMonitor.shared.isConstrained,
            isLowPowerModeEnabled: Self.isLowPowerModeEnabled,
            hasSeriousThermalPressure: Self.hasSeriousThermalPressure
        ) == .allowed
    }

    private func periodicDirectories(for source: MusicSource) -> [String]? {
        let directories = source.type.scansEntireLibrary ? ["/"] : source.scannedDirectories
        guard !directories.isEmpty else { return nil }
        return normalizedDirectories(directories)
    }

    /// Schedule a BGProcessingTask that iOS will fire when the device is
    /// idle (and ideally plugged in / on Wi-Fi). The task handler resumes
    /// any pending scans and runs metadata backfill. Should be called when
    /// the app moves to background.
    /// - Parameter backfillPending: pass `true` if `MetadataBackfillService`
    ///   still has bare songs to process — we'll schedule even when no scan
    ///   has a checkpoint, so backfill can keep running in the background.
    func scheduleBackgroundResumeIfNeeded(
        backfillPending: Bool = false,
        backfillRequiresNetworkConnectivity: Bool = true,
        scrapePending: Bool = false,
        localImportPending: Bool = false,
        sourceStore: SourcesStore? = nil
    ) {
        #if os(iOS)
        let now = Date()
        let mayResumeScans = automaticScansAllowed()
        let hasScanWork = scanStates.contains { sourceID, state in
            guard state.isScanning || (mayResumeScans && state.canResume
                    && (checkpoints[sourceID]?.canAutomaticallyResume(at: now) ?? true)) else {
                return false
            }
            // Baidu has no native delta feed. Its resumable tree snapshot is
            // foreground-only and must never be the reason for a BGProcessing
            // wake that would enumerate the cloud tree behind the user's back.
            return sourceStore?.source(id: sourceID)?.type != .baiduPan
        }
        let hasNetworkScanWork = scanStates.contains { sourceID, state in
            guard state.isScanning || (mayResumeScans && state.canResume
                    && (checkpoints[sourceID]?.canAutomaticallyResume(at: now) ?? true)) else {
                return false
            }
            guard let source = sourceStore?.source(id: sourceID) else { return true }
            guard source.type != .baiduPan else { return false }
            #if os(iOS)
            return !LocalImportService.isManagedSource(source)
            #else
            return source.type != .local
            #endif
        }
        let periodicDate = sourceStore.flatMap { nextPeriodicSyncDate(sourceStore: $0) }
        // A resumable checkpoint inside its failure backoff is not immediate
        // work, but cancelling the request would drop its only later wake.
        let deferredScanDate = nextAutomaticResumeDate(at: now, sourceStore: sourceStore)
        let deferredNetworkScanDate = nextAutomaticResumeDate(
            at: now, sourceStore: sourceStore, networkSourcesOnly: true
        )
        guard hasScanWork || backfillPending || scrapePending
                || localImportPending || periodicDate != nil || deferredScanDate != nil else {
            // A request submitted by an older build (or before the last item
            // completed) otherwise survives indefinitely and can wake a clean
            // library only to discover that there is no work left.
            BGTaskScheduler.shared.cancel(
                taskRequestWithIdentifier: Self.backgroundTaskIdentifier
            )
            hasScheduledBackgroundResume = false
            return
        }

        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
        // An interrupted iOS local import can finish entirely from the app
        // sandbox. Do not make that recovery wait for network availability
        // when it is the only reason for this background request.
        request.requiresNetworkConnectivity = hasNetworkScanWork
            || (backfillPending && backfillRequiresNetworkConnectivity)
            || scrapePending || periodicDate != nil || deferredNetworkScanDate != nil
        request.requiresExternalPower = false
        let immediateWork = hasScanWork || backfillPending || scrapePending
            || localImportPending
        let earliestUsefulWake = Date(timeIntervalSinceNow: 60)
        request.earliestBeginDate = immediateWork
            ? earliestUsefulWake
            : [periodicDate, deferredScanDate].compactMap { $0 }.map { max($0, earliestUsefulWake) }.min()
        do {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
            try BGTaskScheduler.shared.submit(request)
            hasScheduledBackgroundResume = true
        } catch {
            // BGTaskScheduler.Error.unavailable on simulator and when entitlement missing.
            // Don't crash — auto-resume on foreground still works.
            // Without a wake on file the finite-window gate must never defer.
            hasScheduledBackgroundResume = false
            plog("⚠️ BGProcessing submit failed: \(error)")
        }
        #endif
        // macOS has no BGTaskScheduler — scans run while the app is open.
    }

    /// True while `generation` is still the latest scan launched for this
    /// source. Used to fence terminal writes of a stale (cancelled) task.
    func isCurrentScan(_ sourceID: String, generation: Int) -> Bool {
        scanGenerations[sourceID] == generation
    }

    /// `cancelScan` has no store in hand, so record the one the intermediate
    /// counters publish to. Held weakly — a released store has nothing to
    /// flush.
    private func rememberCoalescingSourceStore(_ sourceStore: SourcesStore) {
        guard coalescingSourceStore !== sourceStore else { return }
        coalescingSourceStore = sourceStore
    }

    func cancelScan(for sourceID: String, automaticallyResumes: Bool = true) {
        discardQueuedAutomaticScan(for: sourceID)
        activeTasks[sourceID]?.cancel()
        activeTasks[sourceID] = nil
        postScanMaintenance.invalidate(sourceID: sourceID)
        postScanMaintenance.isPaused = !activeTasks.isEmpty
        // Invalidate the cancelled task's generation so its still-suspended
        // body can't run terminal cleanup/state writes once it resumes.
        scanGenerations[sourceID, default: 0] += 1
        advanceSyncStateMutationEpoch(for: sourceID, discardingState: false)
        scanStates[sourceID]?.isScanning = false
        scanStates[sourceID]?.hasPendingWork = checkpoints[sourceID] != nil
        let wasFolderScan = activeFolderScans.remove(sourceID) != nil
        if !automaticallyResumes {
            if !wasFolderScan { checkpoints[sourceID]?.isPausedByUser = true }
            forgetUserInitiatedScanIntent(for: sourceID)
        }
        persistCheckpoints(force: true)
        // The source card's counter stops moving here, so its last coalesced
        // value must reach disk with the checkpoint rather than wait out the
        // debounce window that nothing will close.
        coalescingSourceStore?.flushCoalescedPersist()
        endBackgroundTask(for: sourceID)
        // 扫描停了, 系统任务卡片不能继续留在那儿转。
        finishContinuedProcessing(for: sourceID, scanCompleted: false)
        // 这条记录已经从 activeTasks 摘掉了。任何正挂在它上面的等待现在等的
        // 都是一个不再属于本服务的任务, 放它们回去重新判断。
        releaseScanWaits()
        scheduleAutomaticScanDrain()
    }

    /// Cancel every in-flight scan. Used by the BGProcessingTask expiration
    /// handler so iOS doesn't kill us mid-write.
    func cancelAllActiveScans() {
        deferredStartupWorkGeneration &+= 1
        queuedAutomaticScans.removeAll()
        automaticScanOrder.removeAll()
        automaticScanDrainTask?.cancel()
        automaticScanDrainTask = nil
        deferredSceneTransitionCancelTask?.cancel()
        deferredSceneTransitionCancelTask = nil
        deferredForegroundResumeTask?.cancel()
        deferredForegroundResumeTask = nil
        var keptContinuedScan = false
        for sourceID in Array(activeTasks.keys) {
            // 系统刚为这次扫描授予了 continued processing 时间, 取消它就是把
            // 执行权白白扔回去 —— 用户离开 app 之后扫描停住正是 #99。它自己
            // 的到期回调会在系统收回时间时落检查点并取消。
            guard !hasContinuedProcessingTime(for: sourceID) else {
                keptContinuedScan = true
                continue
            }
            cancelScan(for: sourceID)
        }
        // 留下来继续跑的那些没走 cancelScan 的强制落盘, 而系统随时可能收回
        // 执行权, 所以这一刻仍然要把当前进度写下去。
        if keptContinuedScan {
            persistCheckpoints(force: true)
            coalescingSourceStore?.flushCoalescedPersist()
        }
    }

    /// Single entry point for the scene handler. `.inactive` arms the
    /// debounce; `.active` and `.background` are handed to the policy as the
    /// phase observed inside that window, which is what decides whether the
    /// cancellation happens at all.
    func sceneTransitionPhaseChanged(_ phase: ScenePhaseKind) {
        guard phase != .inactive else {
            scheduleSceneTransitionScanCancel()
            return
        }
        switch SceneTransitionScanQuiescePolicy
            .cancelDisposition(nextPhaseWithinDebounce: phase) {
        case .skip:
            abortSceneTransitionScanCancel()
        case .cancelNow:
            // `.background`: run it synchronously, ahead of anything
            // suspension-related, so every checkpoint and the coalesced source
            // counters are durable by the time iOS can suspend us.
            cancelAllActiveScans()
        }
    }

    /// Arm the `.inactive` scan cancellation instead of running it now.
    ///
    /// A Control Center pull, an incoming call, a Face ID prompt and every
    /// return from the background all raise `.inactive`. Cancelling there costs
    /// the preflight, the login and the directory walk already done, and the
    /// checkpoint carries no automatic-resume failure, so the restart is
    /// immediate — pure churn. The window deliberately leaves scan library
    /// mutations running for up to `inactiveCancelDebounce` inside
    /// `beginSceneTransitionQuiescence()`; that only defers the portable
    /// snapshot write, and iOS always delivers `.background` before suspending,
    /// where `sceneTransitionPhaseChanged(.background)` closes the window.
    private func scheduleSceneTransitionScanCancel() {
        // The deferred foreground retry is a timer, not a scan. Drop it now so
        // it cannot start fresh work inside the debounce window.
        deferredForegroundResumeTask?.cancel()
        deferredForegroundResumeTask = nil
        guard !activeTasks.isEmpty else { return }
        deferredSceneTransitionCancelTask?.cancel()
        deferredSceneTransitionCancelTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                for: .seconds(SceneTransitionScanQuiescePolicy.inactiveCancelDebounce)
            )
            guard !Task.isCancelled, let self else { return }
            self.deferredSceneTransitionCancelTask = nil
            guard SceneTransitionScanQuiescePolicy
                .cancelDisposition(nextPhaseWithinDebounce: nil) == .cancelNow else { return }
            self.cancelAllActiveScans()
        }
    }

    /// The scene came back to the foreground inside the debounce window: the
    /// app never really left, so the scans keep running.
    private func abortSceneTransitionScanCancel() {
        guard deferredSceneTransitionCancelTask != nil else { return }
        deferredSceneTransitionCancelTask?.cancel()
        deferredSceneTransitionCancelTask = nil
        plog("📂 Scene returned to the foreground — keeping \(activeTasks.count) scan(s) running")
    }

    /// True when a finite background window is long enough to make a resume
    /// worthwhile. Background audio keeps the window unbounded (#99: playback
    /// must not stop scanning); without it, a window that cannot even cover the
    /// preflight is left to the BGProcessing wake that is already on file.
    func shouldResumeInCurrentBackgroundWindow(isBackgroundPlaybackActive: Bool) -> Bool {
        #if os(iOS)
        return SceneTransitionScanQuiescePolicy.shouldResumeInFiniteBackgroundWindow(
            secondsRemaining: UIApplication.shared.backgroundTimeRemaining,
            isBackgroundPlaybackActive: isBackgroundPlaybackActive,
            hasScheduledProcessingWake: hasScheduledBackgroundResume
        )
        #else
        return true
        #endif
    }

    /// Baidu refresh is a foreground-only snapshot walk. If the user leaves
    /// the app mid-run, persist its queue and resume only after the app becomes
    /// active again; do not spend the finite UIKit background window traversing
    /// the cloud tree.
    func suspendForegroundOnlyScans(sourceStore: SourcesStore) {
        for sourceID in Array(activeTasks.keys)
        where sourceStore.source(id: sourceID)?.type == .baiduPan {
            cancelScan(for: sourceID)
        }
    }

    /// Waits until no scan is active. Used inside the BGProcessingTask handler
    /// so we can mark the task complete only after work finishes.
    ///
    /// Awaiting the task itself instead of polling gives back the up-to-five
    /// seconds of background budget every wake used to burn between the last
    /// scan finishing and scraping starting. A finished scan clears its own
    /// `activeTasks` entry in the task body's `defer` (only while it is still
    /// the current generation) and `cancelScan` removes the entry
    /// synchronously, so a cancelled task is never awaited; awaiting from the
    /// main actor yields it, so scans that resume during the wait are simply
    /// picked up by the next iteration. Deliberately no `Task.isCancelled`
    /// early return — the drain must not abandon a live scan.
    func waitForActiveScansToComplete() async {
        // 记下已经等过的 (源, 任务), 这样即使某条记录因为代次不再是当前的而
        // 没被它自己的 defer 摘掉, 也不会在一个已完成的任务上空转; 同一个源
        // 换了新任务仍然会被等到。
        var settled: [String: Task<Void, Never>] = [:]
        while true {
            drainAutomaticScansIfIdle()
            guard let pending = activeTasks.first(where: { settled[$0.key] != $0.value }) else { break }
            switch await awaitScanTask(pending.value) {
            case .taskFinished:
                settled[pending.key] = pending.value
            case .registrationChanged:
                // 有源被取消了。被取消的那个已经从 activeTasks 摘掉、代次也
                // 推进过了 (检查点在 cancelScan 里同步落盘), 等它把在飞的网络
                // 请求走完没有意义; 还挂在册上的那个则重新挂回去接着等。
                guard activeTasks[pending.key] != pending.value else { continue }
                settled[pending.key] = pending.value
            }
        }
    }

    /// Wait for one scan task, but let a cancellation of that task — or of the
    /// caller — end the wait instead of standing guard until an in-flight
    /// WebDAV/Synology request unwinds. Swift cancellation is cooperative and
    /// `Task<Void, Never>.value` ignores the awaiting task's cancellation, so
    /// the completion stays the primary signal and `cancelScan` supplies the
    /// second one.
    private func awaitScanTask(_ task: Task<Void, Never>) async -> ScanWaitWake {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ScanWaitWake, Never>) in
                let latch = ScanWaitLatch(continuation)
                scanWaitLatches.append(latch)
                Task { @MainActor [weak self] in
                    await task.value
                    self?.scanWaitLatches.removeAll { $0 === latch }
                    latch.resume(.taskFinished)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseScanWaits() }
        }
    }

    /// Wake every parked `waitForActiveScansToComplete`; each one re-checks
    /// whether the task it was waiting on is still the registered one.
    private func releaseScanWaits() {
        let latches = scanWaitLatches
        scanWaitLatches.removeAll()
        for latch in latches { latch.resume(.registrationChanged) }
    }

    func removeCheckpoint(for sourceID: String) {
        discardQueuedAutomaticScan(for: sourceID)
        // 检查点没了就没有"未完成的扫描"可言, 用户那次操作的意图跟着结束。
        forgetUserInitiatedScanIntent(for: sourceID)
        let stageSessionID = checkpoints[sourceID]?.subsonicCatalogState?.stageSessionID
        checkpoints[sourceID] = nil
        persistCheckpoints(force: true)
        if let stageSessionID, let pagedCatalogStore {
            Self.scheduleCatalogCleanup(store: pagedCatalogStore, sourceID: sourceID, stageSessionID: stageSessionID)
        }
        if scanStates[sourceID]?.canResume == true {
            scanStates[sourceID] = nil
        }
    }

    private static func scheduleCatalogCleanup(
        store: PagedSongCatalogStagingStore, sourceID: String, stageSessionID: String
    ) {
        // 扫描用过的暂存分页,用户看不到也不占多少空间:留在后台优先级。
        SourceCacheReclamationQueue.enqueue(priority: .background) {
            do {
                try await store.discardInBatches(sourceID: sourceID, stageSessionID: stageSessionID,
                                                afterBatch: waitForCatalogCleanupWindow)
            } catch is CancellationError { }
            catch { plog("⚠️ Catalogue stage cleanup deferred: \(error.localizedDescription)") }
        }
    }

    nonisolated private static func waitForCatalogCleanupWindow(_ removed: Int) async throws {
        #if os(iOS)
        while await MainActor.run(body: { UIApplication.shared.applicationState != .active }) {
            try await Task.sleep(for: .seconds(1))
        }
        #endif
        try Task.checkCancellation()
    }

    func removeSynologyAPI(for sourceID: String) {
        synologyAPIs[sourceID] = nil
    }

    // MARK: - Synology Scan

    private func scanSynology(
        source: MusicSource,
        generation: Int,
        directories: [String],
        resumeSongs: [Song],
        snapshotExecutionContext: BaiduSnapshotExecutionContext,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        checkpoint: ScanCheckpoint?,
        trustedRetryCount: Int = 0
    ) async {
        let scopeFingerprint = Self.scopeFingerprint(
            for: source,
            directories: directories
        )
        let api: SynologyAPI
        if let existing = synologyAPIs[source.id] {
            api = existing
        } else {
            let created = SynologyAPI(
                host: source.host ?? "",
                port: source.port ?? 5001,
                useSsl: source.useSsl,
                connectionMode: source.effectiveSynologyConnectionMode,
                alternateTLSValidationHostname: source.alternateTLSValidationHostname
            )
            synologyAPIs[source.id] = created
            api = created
        }

        let isLoggedIn = await api.isLoggedIn
        do {
            try checkScanCommitFence(
                sourceID: source.id,
                generation: generation,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                sourceStore: sourceStore
            )
        } catch {
            return
        }
        if !isLoggedIn {
            let password: String
            switch KeychainService.passwordLookup(for: source.id) {
            case .found(let savedPassword):
                password = savedPassword
            case .notFound:
                recordScanFailure(
                    sourceID: source.id,
                    message: String(localized: "scan_needs_connect")
                )
                return
            case .temporarilyUnavailable(let status):
                plog("⏳ Synology scan deferred: credential temporarily unavailable status=\(status)")
                recordScanFailure(
                    sourceID: source.id,
                    message: String(localized: "credential_temporarily_unavailable"),
                    error: CloudDriveError.credentialTemporarilyUnavailable(status)
                )
                return
            case .failed(let status):
                plog("⛔ Synology scan stopped: credential read failed status=\(status)")
                recordScanFailure(
                    sourceID: source.id,
                    message: String(localized: "credential_read_failed")
                )
                return
            }
            let loginResult = await api.login(
                account: source.username ?? "",
                password: password,
                deviceName: source.rememberDevice ? AppConstants.trustedDeviceName : nil,
                deviceId: source.rememberDevice ? source.deviceId : nil
            )
            do {
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
            } catch {
                return
            }

            if loginResult.needs2FA {
                recordScanFailure(
                    sourceID: source.id,
                    message: loginResult.errorMessage ?? String(localized: "scan_needs_connect")
                )
                return
            }

            guard loginResult.success else {
                // Check if login failure is due to SSL certificate issue
                if let error = loginResult.underlyingError {
                    let trusted = await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                    do {
                        try checkScanCommitFence(
                            sourceID: source.id,
                            generation: generation,
                            expectedScopeFingerprint: scopeFingerprint,
                            expectedScopeDirectories: directories,
                            sourceStore: sourceStore
                        )
                    } catch {
                        return
                    }
                    // 域名早已受信时 handleSSLErrorIfNeeded 会立刻返回 true,
                    // 所以必须给自动重启封顶, 否则一直握手失败的主机会让扫描
                    // 无限自我重启。超限后落到下面的失败上报 + 退避。
                    if trusted, ScanTLSTrustRetryPolicy.shouldRetry(afterTrustedRetries: trustedRetryCount) {
                        scanStates[source.id] = ScanState(isScanning: true)
                        await scanSynology(
                            source: source,
                            generation: generation,
                            directories: directories,
                            resumeSongs: resumeSongs,
                            snapshotExecutionContext: snapshotExecutionContext,
                            sourceManager: sourceManager,
                            library: library,
                            sourceStore: sourceStore,
                            scraperService: scraperService,
                            checkpoint: checkpoints[source.id] ?? checkpoint,
                            trustedRetryCount: trustedRetryCount + 1
                        )
                        return
                    }
                }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(
                        for: SourceError.connectionFailed(loginResult.errorMessage ?? "Login failed"),
                        source: source
                    )
                )
                return
            }

            if let did = loginResult.deviceId {
                sourceStore.updateLocal(source.id) { $0.deviceId = did }
            }
        }

        let scanner = SynologyScanner(api: api, sourceID: source.id)
        // Seed the scanner with the live library songs for this source (not
        // just resumeSongs, which is empty on a fresh rescan) — same reason
        // as scanConnectorSource. Without it, each intermediate flush below
        // only carries the partially-scanned subset, so addSongs would strip
        // every not-yet-rescanned song from this source and cleanPlaylist/
        // cleanPlaybackHistory would permanently remove them from playlists
        // (incl. Liked) and recents. Carrying the known set through keeps the
        // flush sets complete; genuine deletions are still reconciled at the
        // scanner's terminal yield after a full walk.
        let librarySongsSnapshot = await songModelForScan(library, sourceID: source.id, generation: generation) ? library.songs : []
        let hiddenTracks = library.locallyRemovedEntries(forSourceID: source.id)
            .map(\.song).filter(SourceFileDeletionPolicy.isFileSegment)
        let knownExisting = await Task.detached(priority: .utility) {
            librarySongsSnapshot.filter { $0.sourceID == source.id } + hiddenTracks
        }.value
        do {
            try checkScanCommitFence(
                sourceID: source.id,
                generation: generation,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                sourceStore: sourceStore
            )
        } catch {
            return
        }
        // On resume, merge the known set in too (checkpoint entries win on id
        // collision) — passing only resumeSongs would drop the rest on the
        // first flush, exactly the stripping the comment above warns about.
        let existingForScan: [Song]
        if resumeSongs.isEmpty {
            existingForScan = knownExisting
        } else {
            let resumeIDs = Set(resumeSongs.map(\.id))
            existingForScan = resumeSongs + knownExisting.filter { !resumeIDs.contains($0.id) }
        }

        let nextScanEpoch = (syncStates[source.id]?.scanEpoch ?? 0) + 1
        let resumableDirectoryState: SourceScanResumeState? = {
            guard let state = checkpoint?.directoryState, state.isUsable else { return nil }
            return state
        }()
        let stream = await scanner.scan(
            directories: directories,
            existingSongs: existingForScan,
            startingCount: existingForScan.count,
            resumeState: resumableDirectoryState
        )

        do {
            var lastSongs: [Song] = []
            var lastIncrementalUpdate = 0
            var lastFlushAt = Date()
            var lastProgressPublishedAt = Date.distantPast
            var lastDirectoryState = resumableDirectoryState
            var completedFlushes = 0
            var commitHeldForScrollSince: Date?
            for try await update in stream {
                if Self.requiresAutomaticServerCatalogResourceGate(source.type),
                   Self.shouldDeferAutomaticServerCatalogWork(
                    context: snapshotExecutionContext,
                    resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(snapshotExecutionContext) ?? true
                ) {
                    try await waitForCheckpointPersistence()
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    recordScanInterruption(
                        sourceID: source.id,
                        scannedCount: update.scannedCount,
                        totalCount: update.totalCount
                    )
                    return
                }
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                let metadataInspectedSongIDs = await scanner.takeMetadataInspectedSongIDs()
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                metadataInspectionHandler?(metadataInspectedSongIDs)
                publishScanProgress(
                    sourceID: source.id,
                    scannedCount: update.scannedCount,
                    addedCount: nil,
                    totalCount: update.totalCount,
                    currentFile: update.currentFile,
                    lastPublishedAt: &lastProgressPublishedAt
                )
                lastSongs = update.songs

                if let directoryState = update.resumeState {
                    lastDirectoryState = directoryState
                    persistCheckpoint(
                        sourceID: source.id,
                        directories: directories,
                        songs: lastSongs,
                        totalCount: update.totalCount,
                        currentFile: update.currentFile,
                        directoryState: directoryState
                    )
                }

                let pendingDelta = update.scannedCount - lastIncrementalUpdate
                let timeSinceFlush = Date().timeIntervalSince(lastFlushAt)
                let flushBatchSize = currentFlushBatchSize(completedFlushes: completedFlushes)
                if (pendingDelta >= flushBatchSize
                    || (pendingDelta > 0
                        && timeSinceFlush >= currentFlushInterval(completedFlushes: completedFlushes)))
                    && !holdsIntermediateCommitForScroll(
                        holdingSince: &commitHeldForScrollSince,
                        pendingCount: pendingDelta,
                        batchSize: flushBatchSize,
                        sourceName: source.name
                    ) {
                    // 中间 flush ── lastSongs 是当前累积的部分扫描结果, 还没
                    // 扫到的歌会被 addSongs 临时移除, 下次 flush 又补回。
                    // 这种"伪移除"不该触发缓存清理, 否则扫描中用户的本地
                    // 缓存被反复清空。逐首的派生字段先在后台算好。
                    let prepared = await library.prepareIncomingSongsOffMain(lastSongs)
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    library.addSongs(
                        prepared,
                        affectedSourceIDs: Set([source.id]),
                        mergeServerCatalogRows: false,
                        // 中间 flush 每 1.5 s 一次。派生集合与 Spotlight 脏位
                        // 合并到短上限的延后维护里, 免得滚动时每次 flush 都
                        // 在主线程上重发一遍整库可见集合; 最终提交仍然立即维护。
                        indexMaintenance: .deferredIncremental
                    )
                    // 不用 `songs.filter {}.count`: 那会为了一个计数临时分配
                    // 一整份匹配歌曲数组 (整库 retain 一遍)。
                    let acceptedCount = library.songCountsBySourceID()[source.id] ?? 0
                    rememberCoalescingSourceStore(sourceStore)
                    sourceStore.updateLocalCoalesced(source.id) { $0.songCount = acceptedCount }
                    if update.resumeState == nil {
                        persistCheckpoint(
                            sourceID: source.id,
                            directories: directories,
                            songs: lastSongs,
                            totalCount: update.totalCount,
                            currentFile: update.currentFile
                        )
                    }
                    lastIncrementalUpdate = update.scannedCount
                    lastFlushAt = Date()
                    completedFlushes += 1
                }
            }

            let metadataInspectedSongIDs = await scanner.takeMetadataInspectedSongIDs()
            try checkScanCommitFence(
                sourceID: source.id,
                generation: generation,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                sourceStore: sourceStore
            )
            metadataInspectionHandler?(metadataInspectedSongIDs)
            // Synology doesn't go through CloudPlaybackSource — skip prewarm sweep.
            try await completeScan(
                sourceID: source.id,
                generation: generation,
                songs: lastSongs,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService,
                syncState: SourceSyncState(
                    sourceID: source.id,
                    scopeFingerprint: scopeFingerprint,
                    index: SourceSyncIndex(lastDirectoryState?.index ?? [:]),
                    scanEpoch: nextScanEpoch,
                    lastFullScanAt: Date(),
                    lastSuccessfulSyncAt: Date()
                ),
                source: source
            )
        } catch let error where OperationCancellationPolicy.isCancellation(error) {
            // Scan was cancelled (e.g. source deleted) — clean up silently.
            // Skip the write if a newer scan already took over this source,
            // otherwise we'd stomp its in-progress state back to idle.
            if isCurrentScan(source.id, generation: generation) {
                recordScanInterruption(sourceID: source.id)
            }
        } catch {
            do {
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
            } catch {
                return
            }
            let trusted = await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
            do {
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
            } catch {
                return
            }
            // Retry scan after user trusted the domain, 但自动重启只给一次:
            // 受信域名的 SSL 错误会立刻返回 trusted, 不封顶就是死循环。
            if trusted, ScanTLSTrustRetryPolicy.shouldRetry(afterTrustedRetries: trustedRetryCount) {
                scanStates[source.id] = ScanState(isScanning: true)
                await scanSynology(
                    source: source,
                    generation: generation,
                    directories: directories,
                    resumeSongs: resumeSongs,
                    snapshotExecutionContext: snapshotExecutionContext,
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService,
                    checkpoint: checkpoints[source.id] ?? checkpoint,
                    trustedRetryCount: trustedRetryCount + 1
                )
                return
            }
            recordScanFailure(
                sourceID: source.id,
                message: sourceManager.scanFailureMessage(for: error, source: source),
                error: error
            )
            notifyScanFailed(
                for: source,
                message: sourceManager.scanFailureMessage(for: error, source: source)
            )
        }
    }

    // MARK: - Connector Scan

    /// 本机已存着同一份封面内容时让这首歌直接指过去(见 `ConnectorScanner.adoptingPeerSeed`)。
    private nonisolated static func linkPeerSeedCover(songID: String, contentKey: String) -> String? {
        MetadataAssetStore.shared.linkCoverContentIfPresent(contentKey, forSongID: songID, origin: .embedded)
    }

    private func scanConnectorSource(
        source: MusicSource,
        generation: Int,
        directories: [String],
        resumeSongs: [Song],
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        mode: SourceSyncMode,
        snapshotExecutionContext: BaiduSnapshotExecutionContext,
        checkpoint: ScanCheckpoint?,
        trustedRetryCount: Int = 0,
        folderRoots: Set<String>? = nil
    ) async {
        let connector = connectorProvider?(source) ?? sourceManager.connector(for: source)
        let peerSeeds = await peerScanSeedProvider?(source)
        let scanner = ConnectorScanner(
            connector: connector,
            sourceID: source.id,
            carriesServerSongIdentities: source.type.isSubsonicFamily,
            peerSeeds: peerSeeds,
            peerCoverLinker: Self.linkPeerSeedCover
        )
        let requiresAtomicCatalogCommit = source.type.isServerLibrary || source.type == .upnp
        // Pass songs from the live library (for this source) as the
        // existing-set, not just resumeSongs. Without this, re-scanning
        // a finished source would walk the full tree and yield every file
        // as "new" — wasteful, and the UI's "scanned X" counter looked
        // like all files were being reprocessed even when nothing changed
        // remotely. With it, the scanner skips known files at the
        // listFiles-stream level and `addedCount` tracks just the actual
        // delta.
        // 只在服务端歌单里的歌(`admitCollectionOnlySongs`)从来不在走查里, 不算进「这一轮少了哪些」,
        // 否则几百首插件歌曲每轮都被当成一大批消失, 连真删掉的歌也跟着等确认。
        let collectionOnlySongIDs = CollectionOnlySongStore.shared.songIDs(forSourceID: source.id)
        let scopeFingerprint = Self.scopeFingerprint(for: source, directories: directories)
        let identityScopeFingerprint = Self.scopeFingerprint(for: source, directories: [])
        let scanFenceIsValid: () -> Bool = {
            do {
                try self.checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                return true
            } catch {
                return false
            }
        }

        // 先问服务器"自上次以来变了什么"。答得上来就不用把 7 万首再拉一遍;
        // 答不上来 (没有基线、到了该走一次全量的时候、服务器不认这个过滤)
        // 就落回下面的完整分页遍历。
        if source.type.usesPagedCatalogStaging,
           let incrementalConnector = connector as? any IncrementalSongCatalogConnector,
           let previousState = syncStates[source.id],
           previousState.isUsable(sourceID: source.id, scopeFingerprint: scopeFingerprint),
           let marker = previousState.catalogSyncMarker,
           ServerCatalogIncrementalSyncPolicy.refusal(
               mode: mode,
               marker: marker,
               lastFullScanAt: previousState.lastFullScanAt,
               requiresDeepScan: previousState.requiresDeepScan
           ) == nil,
           // 还有歌在等完整走查确认删除时不走增量：目录没动时这一轮不列 id，会把缺席
           // 读成「都还在」、把攒下的证词清零，Jellyfin/Emby 少了一大批就永远确认不了
           // （#155）。新提交会顺带置 `requiresDeepScan`，这里兜住旧版本写下的状态。
           previousState.reconciliation?.kind != .serverCatalogMassDisappearance {
            let knownExisting = (await songModelForScan(library, sourceID: source.id, generation: generation) ? library.songs : []).filter {
                $0.sourceID == source.id && !collectionOnlySongIDs.contains($0.id)
            }
            let handled = await performCatalogIncrementalSync(
                source: source,
                generation: generation,
                directories: directories,
                connector: incrementalConnector,
                marker: marker,
                previousState: previousState,
                knownSongs: knownExisting,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint
            )
            if handled { return }
            guard scanFenceIsValid() else { return }
        }

        var activeCheckpoint = checkpoint
        // Offset-based Subsonic catalogues do not expose a sufficiently strong
        // immutable revision for deletions. Every family member may still use
        // the durable paged path and publish merge-only page observations.
        var allowsAuthoritativeCatalogPrune = !source.type.isSubsonicFamily
        if source.type.usesPagedCatalogStaging,
           let pagedConnector = connector as? any ResumablePagedSongCatalogConnector,
           let pagedCatalogStore {
            let handled = await scanPagedServerCatalog(
                source: source,
                generation: generation,
                directories: directories,
                connector: pagedConnector,
                stagingStore: pagedCatalogStore,
                sourceManager: sourceManager,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService,
                mode: mode,
                snapshotExecutionContext: snapshotExecutionContext,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                checkpoint: activeCheckpoint
            )
            if handled { return }
            guard scanFenceIsValid() else { return }
            // `unavailable` sends the scan back to the connector's own walk.
            // Subsonic's legacy album walk has no strong, immutable revision
            // behind it, so it may add and refresh rows but must never turn a
            // moving or partial listing into deletions. A media server's walk
            // does check the reported total on every page, and keeps the
            // authority its source type declares.
            allowsAuthoritativeCatalogPrune =
                source.type.catalogDeletionAuthority == .authoritative
            activeCheckpoint = checkpoints[source.id]
        } else if activeCheckpoint?.subsonicCatalogState != nil {
            do {
                try await resetPagedServerCatalogCheckpoint(
                    sourceID: source.id,
                    generation: generation,
                    directories: directories,
                    mode: mode,
                    scopeFingerprint: scopeFingerprint,
                    catalogRevision: nil,
                    replacingStageSessionID: activeCheckpoint?.subsonicCatalogState?.stageSessionID,
                    stagingStore: pagedCatalogStore,
                    sourceStore: sourceStore
                )
                guard scanFenceIsValid() else { return }
                activeCheckpoint = checkpoints[source.id]
            } catch {
                guard scanFenceIsValid() else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(for: error, source: source),
                    error: error
                )
                return
            }
        }

        // 深度影子校验时:目录跟上内存模型之后,紧接着(这一段主线程里不再让出)取下面的已有歌曲,
        // 同时冻结一份目录,两边是同一时刻的样子。歌曲模型不在内存里时没有数组可比,不冻结。
        let existingLookupCatalog = library.isReady ? await existingLookupShadowCatalog(library: library) : nil

        // On resume, the scanner must start from the *full* known set (seeded
        // into the library above), not just the checkpoint slice — otherwise
        // the first intermediate flush below drops every not-yet-rewalked song
        // and cleanPlaylistEntries() permanently un-playlists them.
        let hiddenTracks = library.locallyRemovedEntries(forSourceID: source.id)
            .map(\.song).filter { SourceFileDeletionPolicy.isFileSegment($0) && !collectionOnlySongIDs.contains($0.id) }
        let genericResumeSongs = activeCheckpoint?.subsonicCatalogState == nil ? (activeCheckpoint?.songs ?? []) : []
        // 歌曲模型不在内存里:整源文件走查从曲库目录的一个版本起步,别的走法先把模型占回来(`fileWalkCatalogStart`)。
        let catalogStart = library.isReady ? nil : await fileWalkCatalogStart(source: source, connector: connector,
            library: library, generation: generation, folderRoots: folderRoots, mode: mode, checkpoint: activeCheckpoint,
            scopeFingerprint: scopeFingerprint, resumeSongs: genericResumeSongs, hiddenTracks: hiddenTracks, collectionOnlyIDs: collectionOnlySongIDs)
        let knownExisting = catalogStart != nil ? [] : library.songs.filter {
            $0.sourceID == source.id && !collectionOnlySongIDs.contains($0.id)
        } + hiddenTracks
        let known = FileWalkKnownSongs(songs: knownExisting, hidden: hiddenTracks, catalog: catalogStart)
        let existingForScan: [Song]
        if genericResumeSongs.isEmpty {
            existingForScan = knownExisting
        } else {
            let resumeIDs = Set(genericResumeSongs.map(\.id))
            existingForScan = genericResumeSongs + knownExisting.filter { !resumeIDs.contains($0.id) }
        }

        let storedState = syncStates[source.id]
        let scopedState = storedState.flatMap { state in
            state.matchesScope(sourceID: source.id, scopeFingerprint: scopeFingerprint)
                ? state
                : nil
        }
        var workingState = scopedState

        if connector is any ResumableSnapshotMusicSourceConnector {
            let reusableState: SourceSyncState? = if let scopedState {
                scopedState
            } else if storedState?.matchesIdentityScope(
                sourceID: source.id,
                identityScopeFingerprint: identityScopeFingerprint
            ) == true {
                storedState
            } else {
                nil
            }
            if storedState == nil || reusableState != nil {
                workingState = Self.restoringLegacyPathIndex(
                    base: reusableState,
                    sourceID: source.id,
                    scopeFingerprint: scopeFingerprint,
                    identityScopeFingerprint: identityScopeFingerprint,
                    songs: existingForScan,
                    directories: directories
                )
            }
        }

        if let folderRoots {
            if !(connector is any ResumableSnapshotMusicSourceConnector), !source.type.usesOpaqueDirectoryIdentifiers,
               scopedState == nil || scopedState?.requiresDeepScan == true
                || scopedState?.indexBaselineLost == true {
                let scopedSongs = existingForScan.filter { song in
                    folderRoots.contains { SourceDirectorySelectionPolicy.covers($0, song.filePath, for: source.type) }
                }
                workingState = Self.restoringLegacyPathIndex(
                    base: scopedState, sourceID: source.id, scopeFingerprint: scopeFingerprint,
                    identityScopeFingerprint: identityScopeFingerprint, songs: scopedSongs, directories: Array(folderRoots)
                )
            }
            var state = workingState ?? SourceSyncState(
                sourceID: source.id, scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint, requiresDeepScan: true
            )
            if scopedState == nil {
                state.requiresDeepScan = true
                state.lastFullScanAt = nil
            }
            do {
                try await performFolderRescan(
                    roots: folderRoots, mode: mode, source: source, generation: generation, directories: directories,
                    state: state, scanner: scanner, local: connector as? LocalFileSource,
                    existingSongs: existingForScan, library: library,
                    sourceStore: sourceStore, scraperService: scraperService, sourceManager: sourceManager
                )
            } catch {
                guard scanFenceIsValid() else { return }
                if OperationCancellationPolicy.isCancellation(error) {
                    recordScanInterruption(sourceID: source.id)
                } else {
                    recordScanFailure(sourceID: source.id,
                                      message: sourceManager.scanFailureMessage(for: error, source: source),
                                      error: error)
                }
            }
            return
        }

        if connector is any ResumableSnapshotMusicSourceConnector,
           case .deferred = BaiduSnapshotRefreshPolicy.eligibility(
               context: snapshotExecutionContext,
               hasDeterminedNetwork: NetworkMonitor.shared.hasDeterminedPath,
               isReachable: NetworkMonitor.shared.isReachable,
               isExpensive: NetworkMonitor.shared.isExpensive,
               isConstrained: NetworkMonitor.shared.isConstrained,
               isLowPowerModeEnabled: Self.isLowPowerModeEnabled,
               hasSeriousThermalPressure: Self.hasSeriousThermalPressure
           ) {
            recordScanInterruption(sourceID: source.id)
            return
        }

        var effectiveDirectories = directories
        var rootIdentities = workingState?.rootIdentities ?? []
        if let rootConnector = connector as? any PersistentRootIdentityConnector {
            do {
                let resolution = try await rootConnector.resolveRootIdentities(
                    configuredRoots: directories,
                    previous: rootIdentities
                )
                guard scanFenceIsValid() else { return }
                effectiveDirectories = resolution.effectiveRoots
                rootIdentities = resolution.identities
            } catch SourceRootResolutionError.requiresReselection(let path) {
                guard scanFenceIsValid() else { return }
                do {
                    try await clearCheckpointAndWait(for: source.id)
                } catch {
                    plog("⛔ Unable to clear relocated-root checkpoint for \(source.name): \(error.localizedDescription)")
                }
                guard scanFenceIsValid() else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(
                        for: SourceError.pathNotFound(path),
                        source: source
                    )
                )
                return
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                if scanFenceIsValid() {
                    recordScanInterruption(sourceID: source.id)
                }
                return
            } catch {
                guard scanFenceIsValid() else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(for: error, source: source),
                    error: error
                )
                return
            }
        }

        let quickOnly = activeCheckpoint?.isQuickOnly == true
            || (activeCheckpoint == nil && mode == .quick)
        let supportsStatefulRefresh = connector is any IncrementalMusicSourceConnector
            || connector is any ResumableSnapshotMusicSourceConnector
        if activeCheckpoint?.permitsStatefulRefresh != false,
           mode != .deep,
           supportsStatefulRefresh,
           let state = workingState,
           state.isUsable(sourceID: source.id, scopeFingerprint: scopeFingerprint),
           !SourceSyncFolderTopologyPolicy.requiresRebuild(
               sourceType: source.type,
               state: state
           ),
           !state.cursors.isEmpty
                || (connector is any ResumableSnapshotMusicSourceConnector
                    && (!state.index.isEmpty || activeCheckpoint?.baiduSnapshotState != nil)) {
            var snapshotRestartCount = 0
            quickSyncLoop: while true {
                do {
                    if try await performQuickSync(
                        source: source,
                        generation: generation,
                        directories: effectiveDirectories,
                        state: state,
                        connector: connector,
                        scanner: scanner,
                        existingSongs: existingForScan,
                        library: library,
                        sourceStore: sourceStore,
                        scraperService: scraperService,
                        sourceManager: sourceManager,
                        rootIdentities: rootIdentities,
                        snapshotExecutionContext: snapshotExecutionContext,
                        checkpoint: checkpoints[source.id] ?? activeCheckpoint
                    ) {
                        return
                    }
                    break quickSyncLoop
                } catch let error where OperationCancellationPolicy.isCancellation(error) {
                    if scanFenceIsValid() {
                        if connector is any ResumableSnapshotMusicSourceConnector {
                            try? await waitForCheckpointPersistence()
                        }
                        if scanFenceIsValid() {
                            recordScanInterruption(sourceID: source.id)
                        }
                    }
                    return
                } catch BaiduSnapshotExecutionError.snapshotRestartRequired(let telemetry) {
                    guard scanFenceIsValid() else { return }
                    if let checkpoint = checkpoints[source.id] {
                        checkpoints[source.id] = checkpoint.restartingSnapshotTraversal(
                            telemetry: telemetry
                        )
                    }
                    do {
                        try await waitForCheckpointPersistence()
                    } catch {
                        guard scanFenceIsValid() else { return }
                        recordScanFailure(
                            sourceID: source.id,
                            message: sourceManager.scanFailureMessage(for: error, source: source),
                            error: error
                        )
                        return
                    }
                    guard scanFenceIsValid() else { return }
                    snapshotRestartCount += 1
                    guard snapshotRestartCount <= 2,
                          BaiduSnapshotExecutionPolicy.shouldContinueImmediately(
                              context: snapshotExecutionContext
                          ),
                          canContinueBaiduSnapshot(
                              context: snapshotExecutionContext,
                              sourceID: source.id,
                              generation: generation,
                              sourceStore: sourceStore
                          ) else {
                        recordScanInterruption(sourceID: source.id)
                        return
                    }
                    await Task.yield()
                    continue quickSyncLoop
                } catch BaiduSnapshotExecutionError.reconciliationRequiresDeepScan(let telemetry) {
                    guard scanFenceIsValid() else { return }
                    do {
                        if var diagnosticState = syncStates[source.id] {
                            diagnosticState.lastTelemetry = telemetry
                            try await persistSyncState(diagnosticState)
                        }
                        try checkScanCommitFence(
                            sourceID: source.id,
                            generation: generation,
                            expectedScopeFingerprint: scopeFingerprint,
                            expectedScopeDirectories: directories,
                            sourceStore: sourceStore
                        )
                        try await clearCheckpointAndWait(for: source.id)
                        try checkScanCommitFence(
                            sourceID: source.id,
                            generation: generation,
                            expectedScopeFingerprint: scopeFingerprint,
                            expectedScopeDirectories: directories,
                            sourceStore: sourceStore
                        )
                    } catch let error where OperationCancellationPolicy.isCancellation(error) {
                        return
                    } catch {
                        guard isCurrentScan(source.id, generation: generation) else { return }
                        recordScanFailure(
                            sourceID: source.id,
                            message: sourceManager.scanFailureMessage(for: error, source: source),
                            error: error
                        )
                        return
                    }
                    recordScanFailure(
                        sourceID: source.id,
                        message: String(localized: "baidu_snapshot_deep_scan_required")
                    )
                    return
                } catch BaiduSnapshotExecutionError.budgetExhausted(_, let telemetry) {
                    guard scanFenceIsValid() else { return }
                    if var checkpoint = checkpoints[source.id] {
                        checkpoint.baiduTelemetry = telemetry
                        checkpoint.updatedAt = Date()
                        checkpoints[source.id] = checkpoint
                    }
                    do {
                        try await waitForCheckpointPersistence()
                    } catch {
                        guard scanFenceIsValid() else { return }
                        recordScanFailure(
                            sourceID: source.id,
                            message: sourceManager.scanFailureMessage(for: error, source: source),
                            error: error
                        )
                        return
                    }
                    guard scanFenceIsValid() else { return }
                    guard BaiduSnapshotExecutionPolicy.shouldContinueImmediately(
                        context: snapshotExecutionContext
                    ), canContinueBaiduSnapshot(
                        context: snapshotExecutionContext,
                        sourceID: source.id,
                        generation: generation,
                        sourceStore: sourceStore
                    ) else {
                        recordScanInterruption(sourceID: source.id)
                        return
                    }
                    // Explicit refreshes continue from the durable queue. An
                    // automatic foreground resume stops after one short slice.
                    await Task.yield()
                    continue quickSyncLoop
                } catch {
                    guard scanFenceIsValid() else { return }
                    plog("⚠️ Quick sync failed for \(source.name); keeping committed cursor: \(error.localizedDescription)")
                    recordScanFailure(
                        sourceID: source.id,
                        message: sourceManager.scanFailureMessage(for: error, source: source),
                        error: error
                    )
                    return
                }
            }
        }

        if quickOnly {
            do {
                if var deepRequiredState = scopedState {
                    deepRequiredState.requiresDeepScan = true
                    try await persistSyncState(deepRequiredState)
                }
                guard scanFenceIsValid() else { return }
                try await clearCheckpointAndWait(for: source.id)
                guard scanFenceIsValid() else { return }
                scanStates[source.id] = nil
            } catch {
                guard scanFenceIsValid() else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(for: error, source: source),
                    error: error
                )
            }
            return
        }

        do {
            // From this point onward the operation is a full walk. Persist the
            // promotion so an explicit deep scan or an automatic deep fallback
            // cannot turn back into a provider quick sync after cold launch.
            try await promoteCheckpointToFullScanAndWait(for: source.id)
            guard scanFenceIsValid() else { return }
        } catch {
            guard scanFenceIsValid() else { return }
            recordScanFailure(
                sourceID: source.id,
                message: sourceManager.scanFailureMessage(for: error, source: source),
                error: error
            )
            return
        }

        var baselineCursors = activeCheckpoint?.baselineCursors ?? [:]
        if baselineCursors.isEmpty, supportsStatefulRefresh {
            do {
                if let snapshot = connector as? any ResumableSnapshotMusicSourceConnector {
                    baselineCursors = try await snapshot.initialSnapshotMarker(
                        for: effectiveDirectories
                    )
                } else if let incremental = connector as? any IncrementalMusicSourceConnector {
                    baselineCursors = try await incremental.initialChangeCursors(
                        for: effectiveDirectories
                    )
                }
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                return
            } catch {
                // The full scan is still useful. Mark the state for another
                // deep scan rather than claiming stateful refresh coverage.
                plog("⚠️ Unable to capture synchronization baseline for \(source.name): \(error.localizedDescription)")
            }
            do {
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
            } catch {
                return
            }
        }
        if !baselineCursors.isEmpty {
            do {
                try await persistBaselineCursorsAndWait(
                    baselineCursors,
                    sourceID: source.id
                )
                guard scanFenceIsValid() else { return }
            } catch {
                guard scanFenceIsValid() else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(for: error, source: source),
                    error: error
                )
                return
            }
        }
        let nextScanEpoch = (workingState?.scanEpoch ?? 0) + 1
        let resumableDirectoryState: SourceScanResumeState? = {
            guard (activeCheckpoint?.resolvedDirectories ?? directories) == effectiveDirectories,
                  let state = activeCheckpoint?.directoryState,
                  state.isUsable else { return nil }
            return state
        }()
        // 深度影子校验(DEBUG、诊断开关、测试)时,走查问「已有的歌」的同时再问一遍跟上的曲库目录比对。
        let existingLookupShadow = existingForScan.isEmpty || catalogStart != nil ? nil : existingLookupCatalog.map {
            ScanExistingSongsCatalogShadow(
                catalog: $0, pendingWrites: nil, sourceID: source.id,
                excludedIDs: collectionOnlySongIDs, overrides: genericResumeSongs + hiddenTracks
            )
        }
        defer {
            lastExistingLookupShadowReports[source.id] = existingLookupShadow?.report
            if let report = existingLookupShadow?.report {
                plog("🧪 scan existing-song lookups on the catalog source=\(LogRedactionPolicy.digest(source.id)) \(report.logLine)")
            }
        }
        // 按目录列文件的走查,以及在模型不在内存里时从曲库目录起步的服务器走查:终态不带整份源快照,
        // 提交只用这一轮遇到的歌的 id 和改过的行。模型在内存里时的服务器目录扫描与快照源照旧。
        let commitsFileWalkChanges = (!requiresAtomicCatalogCommit && !(connector is any SongScanningConnector)) || catalogStart != nil
        // 影子校验时走查照旧带上整份终态快照, 只拿来和新提交对一遍, 提交本身不用它。
        let shadowsFileWalkCommit = commitsFileWalkChanges && catalogStart == nil && !(connector is any SongScanningConnector)
            && fileWalkCommitShadowEnabled(library: library, knownSongCount: existingForScan.count)
        lastFileWalkCommitShadowReports[source.id] = nil
        let stream = await scanner.scan(
            directories: effectiveDirectories,
            existingSongs: existingForScan,
            startingCount: existingForScan.count,
            resumeState: resumableDirectoryState,
            // 紧凑形式直接交给走查对照身份,不展开成字典。
            identityIndex: SourceSyncIdentityReusePolicy.reusableIndex(
                from: workingState,
                sourceID: source.id,
                scopeFingerprint: scopeFingerprint
            ),
            identityMissingStableKeys: workingState?.missingStableKeys ?? [:],
            scanEpoch: nextScanEpoch,
            existingLookupShadow: existingLookupShadow, existingCatalog: catalogStart,
            fileWalkCarriesSnapshot: !commitsFileWalkChanges || shadowsFileWalkCommit
        )

        // 扫描失败时用它把已经走通的目录层级留下来,见
        // `preserveDiscoveredFolderTopology`。
        var lastObservedSyncIndex = SourceScanWalkLog()
        var lastObservedPendingDirectories: [String] = []

        // 走过但还没进资料库的行。checkpoint 只带这一小段: 已经发布的行由
        // 资料库自己持久化, 把整份累积目录再塞进 checkpoint 只会让每次落盘
        // 重新编码一遍全库 —— 而写入间隔本来就随体积变长, 越大的库反而存得
        // 越少。带上尾巴就能既小又频繁。
        //
        // 续扫带回来的行(上一轮读到、还没入库)也从这条尾巴走: 走查拿它们当已有的歌, 没变就
        // 不会再记一遍, 原来只随终态的整份快照入库。放回尾巴后随下一次中间提交或终态提交入库,
        // 再被打断时也照样留在 checkpoint 里。
        var unpublishedRows: [Song] = commitsFileWalkChanges ? genericResumeSongs : []
        // 文件走查最后一条: 走完了没有, 以及这一轮遇到的歌(走查进度里的紧凑记录)。
        var terminalFileWalk: (outcome: ConnectorScanner.FileWalkOutcome, walkLog: SourceScanWalkLog)?
        // 影子校验用: 这一轮中间提交交过的行。
        var shadowSubmittedRows: [Song] = []
        var completedFlushes = 0
        // 扫描中途出错或让路时, 已经读到的行照样入库: 提交间隔放宽之后, 两次提交
        // 之间可能攒着上千首, 不能因为后面一页读失败就让这些已经读好的歌一起消失,
        // 要等下一轮扫描才出现。只合并、不修剪, 和中间提交一样; 被取消(源删了、
        // 范围改了、用户停止)时围栏不成立, 照旧什么都不写, 这些行留在 checkpoint 里。
        func commitReadRowsBeforeExit() {
            guard !unpublishedRows.isEmpty, scanFenceIsValid() else { return }
            let rows = unpublishedRows
            unpublishedRows.removeAll()
            library.addSongs(
                rows,
                affectedSourceIDs: Set([source.id]),
                notifyRemovals: false,
                pruneMissingSongs: false,
                mergeServerCatalogRows: source.type.isSubsonicFamily,
                indexMaintenance: .deferredIncremental
            )
            let acceptedCount = library.scanSongCount(forSourceID: source.id)
                ?? (library.isReady ? library.songCountsBySourceID()[source.id] : nil) ?? 0
            rememberCoalescingSourceStore(sourceStore)
            sourceStore.updateLocalCoalesced(source.id) { $0.songCount = acceptedCount }
            plog("📥 \(source.name): committed \(rows.count) read row(s) before the scan stopped")
        }

        do {
            var lastSongs: [Song] = []
            var lastIncrementalMutation = 0
            var lastFlushAt = Date()
            var lastProgressPublishedAt = Date.distantPast
            // 已经边扫边发过行的整库源, 终态快照会和资料库里的现状相等,
            // `SourceCatalogSnapshotPolicy.hasChanges` 因此会把首次扫描误判成
            // 空操作, 连带跳过后台刮削入队。
            var publishedIntermediateRows = false
            var changedCatalogSongIDs: Set<String> = []
            var commitHeldForScrollSince: Date?
            for try await update in stream {
                if Self.requiresAutomaticServerCatalogResourceGate(source.type),
                   Self.shouldDeferAutomaticServerCatalogWork(
                    context: snapshotExecutionContext,
                    resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(snapshotExecutionContext) ?? true
                ) {
                    try await waitForCheckpointPersistence()
                    guard scanFenceIsValid() else { return }
                    commitReadRowsBeforeExit()
                    recordScanInterruption(
                        sourceID: source.id,
                        scannedCount: update.scannedCount,
                        totalCount: update.totalCount
                    )
                    return
                }
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                let metadataInspectedSongIDs = await scanner.takeMetadataInspectedSongIDs()
                let peerSeedAdoptions = await scanner.takePeerSeedAdoptions()
                let changedRows = await scanner.takePendingChangedSongs()
                unpublishedRows.append(contentsOf: changedRows)
                if source.type == .fnMusic {
                    changedCatalogSongIDs.formUnion(changedRows.map(\.id))
                }
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                metadataInspectionHandler?(metadataInspectedSongIDs)
                if !peerSeedAdoptions.isEmpty { peerSeedAdoptionHandler?(peerSeedAdoptions) }
                publishScanProgress(
                    sourceID: source.id,
                    scannedCount: update.scannedCount,
                    addedCount: update.addedCount,
                    totalCount: update.totalCount,
                    currentFile: update.currentFile,
                    lastPublishedAt: &lastProgressPublishedAt
                )
                if update.carriesFullSnapshot {
                    lastSongs = update.songs
                }

                if let directoryState = update.resumeState {
                    lastObservedSyncIndex = directoryState.walkLog
                    lastObservedPendingDirectories = directoryState.pendingDirectories
                    if let outcome = update.fileWalkOutcome {
                        terminalFileWalk = (outcome, directoryState.walkLog)
                    }
                    // Update the in-memory checkpoint on every completed (or
                    // in-flight) directory. Disk encoding remains throttled;
                    // cancellation forces the latest snapshot to disk.
                    persistCheckpoint(
                        sourceID: source.id,
                        directories: directories,
                        songs: unpublishedRows,
                        scannedSongCount: update.scannedCount,
                        totalCount: update.totalCount,
                        currentFile: update.currentFile,
                        directoryState: directoryState,
                        baselineCursors: baselineCursors,
                        resolvedDirectories: effectiveDirectories
                    )
                }

                // Flush 阈值: 每 flushBatchSize 首新增/更新一次, 或者距上次 flush
                // 超过 flushInterval 也强制 flush。原本是每 10 首一次, 1w 首库
                // 时 1000 次 rebuildIndex / persistSnapshot 把 main actor 卡到
                // 用户能感觉到。
                // 通用文件连接器仍以 addedCount 表示新增；服务器连接器则用
                // mutationCount 同时覆盖新增和元数据更新。取较大值可兼容两种协议。
                let observedMutationCount = max(update.mutationCount, update.addedCount)
                let pendingDelta = observedMutationCount - lastIncrementalMutation
                let timeSinceFlush = Date().timeIntervalSince(lastFlushAt)
                let flushBatchSize = currentFlushBatchSize(completedFlushes: completedFlushes)
                let shouldFlushIncrementally =
                    (pendingDelta >= flushBatchSize
                        || (pendingDelta > 0
                            && timeSinceFlush >= currentFlushInterval(completedFlushes: completedFlushes)))
                    && !holdsIntermediateCommitForScroll(
                        holdingSince: &commitHeldForScrollSince,
                        pendingCount: pendingDelta,
                        batchSize: flushBatchSize,
                        sourceName: source.name
                    )
                if shouldFlushIncrementally {
                    // 中间 flush 只交这一批新增/刷新的行, 不再把整份累积目录
                    // 重新提交一遍 —— 后者在 7 万首的库里等于每 1.5 s 重跑一次
                    // 整库准入判定与索引合并, 全在主线程上。
                    //
                    // 只合并、不修剪、不通知删除: 还没扫到的歌不该被当成远端
                    // 少了一首而清掉本地缓存。删除对账留给 completeScan 的终态
                    // 快照, 整库目录源的文件夹层级也一样。7 万首的媒体服务器
                    // 原本要等整轮走完才第一次入库, 期间资料库和首页都是空的。
                    let changedRows = unpublishedRows
                    // 逐首的派生字段先在后台算好, 主线程上只做合并。和服务端已有
                    // 行合并的源要按合并结果重算, 照原路提交。
                    var prepared: MusicLibrary.PreparedIncomingSongs?
                    if !changedRows.isEmpty, !source.type.isSubsonicFamily {
                        prepared = await library.prepareIncomingSongsOffMain(changedRows)
                        try checkScanCommitFence(
                            sourceID: source.id,
                            generation: generation,
                            expectedScopeFingerprint: scopeFingerprint,
                            expectedScopeDirectories: directories,
                            sourceStore: sourceStore
                        )
                    }
                    unpublishedRows.removeAll(keepingCapacity: true)
                    if shadowsFileWalkCommit { shadowSubmittedRows.append(contentsOf: changedRows) }
                    if !changedRows.isEmpty {
                        if let prepared {
                            library.addSongs(
                                prepared,
                                affectedSourceIDs: Set([source.id]),
                                mergeServerCatalogRows: false,
                                indexMaintenance: .deferredIncremental
                            )
                        } else {
                            library.addSongs(
                                changedRows,
                                affectedSourceIDs: Set([source.id]),
                                notifyRemovals: false,
                                pruneMissingSongs: false,
                                mergeServerCatalogRows: source.type.isSubsonicFamily,
                                // 派生集合与 Spotlight 脏位合并到短上限的延后维护里,
                                // 免得滚动时每次 flush 都在主线程上重发一遍整库可见
                                // 集合; 最终提交仍然立即维护。
                                indexMaintenance: .deferredIncremental
                            )
                        }
                        publishedIntermediateRows = true
                        // 不用 `songs.filter {}.count`: 那会为了一个计数临时分配
                        // 一整份匹配歌曲数组 (整库 retain 一遍)。
                        let acceptedCount = library.scanSongCount(forSourceID: source.id)
                            ?? (library.isReady ? library.songCountsBySourceID()[source.id] : nil) ?? 0
                        rememberCoalescingSourceStore(sourceStore)
                        sourceStore.updateLocalCoalesced(source.id) { $0.songCount = acceptedCount }
                    }
                    if update.resumeState == nil, !requiresAtomicCatalogCommit {
                        persistCheckpoint(
                            sourceID: source.id,
                            directories: directories,
                            songs: unpublishedRows,
                            scannedSongCount: update.scannedCount,
                            totalCount: update.totalCount,
                            currentFile: update.currentFile,
                            baselineCursors: baselineCursors,
                            resolvedDirectories: effectiveDirectories
                        )
                    }
                    lastIncrementalMutation = observedMutationCount
                    lastFlushAt = Date()
                    completedFlushes += 1
                }
            }

            // The server added or removed rows while the walk was paging, so
            // some rows may have slid past the cursor unread. What was read is
            // still good; the absence of the rest proves nothing.
            if let driftReporter = connector as? any CatalogDriftReportingConnector,
               await driftReporter.takeCatalogDriftObservation(),
               allowsAuthoritativeCatalogPrune {
                allowsAuthoritativeCatalogPrune = false
                plog("↻ \(source.name): catalogue moved during the walk; committing without removals")
            }

            let metadataInspectedSongIDs = await scanner.takeMetadataInspectedSongIDs()
            let peerSeedAdoptions = await scanner.takePeerSeedAdoptions()
            // 文件走查这一轮遇到的歌(含没变的)。没有整份快照可依, 走完的走查最后一条必带终态;
            // 没带、或者没走完(那样流会先抛错), 都当没走完: 一首不删, 读到的行照样入库。
            var walkedSongIDs: Set<String>?
            if commitsFileWalkChanges {
                guard let terminal = terminalFileWalk, terminal.outcome == .complete else {
                    throw SourceError.connectionFailed("The directory walk ended without a complete result")
                }
                // 最后一条到手之后走查不会再记行; 再取一次, 没有快照兜着, 一行都不能落下。
                let lateRows = await scanner.takePendingChangedSongs()
                unpublishedRows.append(contentsOf: lateRows)
                walkedSongIDs = terminal.walkLog.songIDSet()
            }
            try checkScanCommitFence(
                sourceID: source.id,
                generation: generation,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                sourceStore: sourceStore
            )
            metadataInspectionHandler?(metadataInspectedSongIDs)
            if !peerSeedAdoptions.isEmpty { peerSeedAdoptionHandler?(peerSeedAdoptions) }
            let scanIndex = await scanner.syncIndexSnapshot()
            let scanReconciliation = await scanner.syncReconciliationSnapshot()
            // 同一扫描范围下一轮走查少了一大批，和硬盘没挂上、共享文件夹暂时是空的读起来
            // 一模一样：照服务端目录的规矩先留着，再完整走查几次都不在才删。零星删歌照旧
            // 一次就删；扫描范围改了（移掉了文件夹）没有上一份状态，也照旧立刻删。
            // 百度网盘的快照有自己的删除确认（`scanReconciliation`）。
            var deletionPlan: ServerCatalogDeletionConfirmationPolicy.Plan?
            var prunableSongIDs: Set<String>?
            // Google Drive 已选文件:选择文件之后的那一轮(换了令牌、改了源,扫描范围就对不上上一份
            // 状态)和源上还挂着移除确认时,列表里没有的歌一首都不自己删,留着等用户确认。
            var pickedFilesHold: GoogleDrivePickedFilesRemovalPolicy.Outcome?
            if allowsAuthoritativeCatalogPrune,
               source.usesGoogleDrivePickedFiles,
               GoogleDrivePickedFilesRemovalPolicy.holdsRemovals(
                   scopeMatchesPreviousState: scopedState != nil,
                   storedKind: storedState?.reconciliation?.kind
               ) {
                let existingIDs = known.ids
                let snapshotIDs = walkedSongIDs ?? Set(lastSongs.lazy.map(\.id))
                let stored = storedState?.reconciliation
                let outcome = GoogleDrivePickedFilesRemovalPolicy.outcome(
                    missingSongIDs: existingIDs.subtracting(snapshotIDs),
                    storedKind: stored?.kind,
                    storedSongIDs: Set(stored?.unresolvedStableKeys ?? [])
                )
                pickedFilesHold = outcome
                prunableSongIDs = snapshotIDs.union(outcome.retainedMissingSongIDs)
                plog("⏸ \(source.name): picked-files scan keeps \(outcome.retainedMissingSongIDs.count) song(s) missing from the authorized files, removes \(outcome.removedSongIDs.count) confirmed (stored=\(stored?.kind.rawValue ?? "nil"))")
            }
            if pickedFilesHold == nil,
               allowsAuthoritativeCatalogPrune,
               let previousState = workingState,
               !(connector is any ResumableSnapshotMusicSourceConnector) {
                // 不先拼出整源的 id 数组再建集合。文件走查直接用这一轮遇到的歌的 id:
                // 「开始时有、这一轮没遇到」与拿整份终态快照算出来的是同一批。
                let existingIDs = known.ids
                let snapshotIDs = walkedSongIDs ?? Set(lastSongs.lazy.map(\.id))
                let plan = ServerCatalogDeletionConfirmationPolicy.plan(
                    existingSongIDs: existingIDs,
                    authoritativeSongIDs: snapshotIDs,
                    previousMissingCounts: previousState.missingCatalogSongIDs,
                    previousEvidenceRevision: previousState.deletionEvidenceRevision,
                    currentRevision: UUID().uuidString,
                    authority: .authoritative
                )
                deletionPlan = plan
                if plan.hasPendingConfirmations {
                    prunableSongIDs = ServerCatalogDeletionConfirmationPolicy.retainedAuthoritativeSongIDs(
                        existingSongIDs: existingIDs,
                        authoritativeSongIDs: snapshotIDs,
                        confirmedDeletionSongIDs: plan.confirmedDeletionSongIDs
                    )
                    plog("⏸ \(source.name): keeping \(plan.pendingSongIDs.count) song(s) missing from the walk until another complete scan confirms (mass=\(plan.isMassDisappearance))")
                }
            }
            let heldDisappearance: SourceSyncReconciliation?
            if let pickedFilesHold {
                heldDisappearance = pickedFilesHold.reconciliation.map { kind in
                    SourceSyncReconciliation(
                        kind: kind,
                        unresolvedStableKeys: Array(pickedFilesHold.unresolvedSongIDs),
                        detectedAt: Date()
                    )
                }
            } else {
                heldDisappearance = deletionPlan.flatMap { plan in
                    plan.holdsMassDisappearance
                        ? SourceSyncReconciliation(
                            kind: .serverCatalogMassDisappearance,
                            unresolvedStableKeys: Array(plan.pendingSongIDs),
                            detectedAt: Date()
                        )
                        : nil
                }
            }
            let candidateState = SourceSyncState(
                sourceID: source.id,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                cursors: baselineCursors,
                index: scanIndex,
                pendingDirectories: [],
                scanEpoch: nextScanEpoch,
                // 还有歌在等确认时下一轮要完整走查：增量对账看不到「还是没有」。
                requiresDeepScan: (supportsStatefulRefresh && baselineCursors.isEmpty)
                    || heldDisappearance != nil,
                lastFullScanAt: Date(),
                lastSuccessfulSyncAt: Date(),
                identityAliases: workingState?.identityAliases ?? [:],
                rootIdentities: rootIdentities,
                reconciliation: scanReconciliation.reconciliation ?? heldDisappearance,
                missingStableKeys: scanReconciliation.missingStableKeys,
                missingCatalogSongIDs: deletionPlan?.missingCounts ?? [:],
                deletionEvidenceRevision: deletionPlan?.evidenceRevision
            )
            var commitSongs = lastSongs
            var commitAuthoritativeSongIDs = prunableSongIDs
            var fileWalkCommit: FileWalkCommit?
            if let walkedSongIDs {
                // 文件走查的提交: 还没入库的改动行, 加上剪枝用的权威集合 —— 有歌在等确认删除时
                // 是留下它们的那一份, 否则就是这一轮遇到的歌。没变的行不再交一遍。
                let authoritativeSongIDs = prunableSongIDs ?? walkedSongIDs
                // 只交遇到过的行: 续扫带回来、这一轮没再遇到的(文件已经不在了)原来也不在终态快照里。
                let rows = Self.deduplicatingLatestSongs(unpublishedRows.filter { walkedSongIDs.contains($0.id) })
                // 开始时资料库里这个源的歌(排在本机隐藏的文件分段前面)有没有要删的, 在后台看一遍。
                let knownLibrarySongCount = known.libraryCount
                let removesKnownSongs = await known.removesAny(notIn: authoritativeSongIDs, pruning: allowsAuthoritativeCatalogPrune)
                if shadowsFileWalkCommit {
                    let submittedRows = shadowSubmittedRows + rows
                    let terminalSnapshot = lastSongs
                    let report = await Task.detached(priority: .utility) {
                        ScanFileWalkCommitShadow.compare(
                            start: knownExisting, terminalSnapshot: terminalSnapshot,
                            encountered: walkedSongIDs, submitted: submittedRows
                        )
                    }.value
                    lastFileWalkCommitShadowReports[source.id] = report
                    plog("🧪 scan file-walk commit against the terminal snapshot source=\(LogRedactionPolicy.digest(source.id)) \(report.logLine)")
                }
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                commitSongs = rows
                commitAuthoritativeSongIDs = authoritativeSongIDs
                fileWalkCommit = (walkedSongIDs, removesKnownSongs, knownLibrarySongCount)
            }
            try await completeScan(
                sourceID: source.id,
                generation: generation,
                songs: commitSongs,
                authoritativeSongIDs: commitAuthoritativeSongIDs,
                pruneMissingSongs: allowsAuthoritativeCatalogPrune,
                forcesCatalogCommit: publishedIntermediateRows,
                changedCatalogSongIDs: source.type == .fnMusic ? changedCatalogSongIDs : nil,
                fileWalk: fileWalkCommit,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService,
                sourceManager: sourceManager,
                syncState: allowsAuthoritativeCatalogPrune ? candidateState : nil,
                source: source
            )
        } catch let error where OperationCancellationPolicy.isCancellation(error) {
            // Scan was cancelled (e.g. source deleted) — clean up silently.
            // Skip the write if a newer scan already took over this source,
            // otherwise we'd stomp its in-progress state back to idle.
            if isCurrentScan(source.id, generation: generation) {
                recordScanInterruption(sourceID: source.id)
            }
        } catch {
            guard scanFenceIsValid() else { return }
            commitReadRowsBeforeExit()
            if Self.isMissingConnectorRootError(error) {
                // ConnectorScanner only lets a missing-path error escape for
                // a selected root. Clear its durable resume intent so the UI
                // cannot loop forever on "Continue Scan" with that stale root.
                do {
                    try await clearCheckpointAndWait(for: source.id)
                } catch {
                    plog("⛔ Unable to clear missing-root checkpoint for \(source.name): \(error.localizedDescription)")
                }
                guard scanFenceIsValid() else { return }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(for: error, source: source),
                    error: error
                )
                notifyScanFailed(
                    for: source,
                    message: sourceManager.scanFailureMessage(for: error, source: source)
                )
                return
            }
            let trusted = await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
            guard scanFenceIsValid() else { return }
            // Retry scan after user trusted the domain, 自动重启同样封顶一次。
            if trusted, ScanTLSTrustRetryPolicy.shouldRetry(afterTrustedRetries: trustedRetryCount) {
                scanStates[source.id] = ScanState(isScanning: true)
                await scanConnectorSource(
                    source: source,
                    generation: generation,
                    directories: directories,
                    resumeSongs: resumeSongs,
                    sourceManager: sourceManager,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService,
                    mode: mode,
                    snapshotExecutionContext: snapshotExecutionContext,
                    checkpoint: checkpoints[source.id] ?? checkpoint,
                    trustedRetryCount: trustedRetryCount + 1
                )
                return
            }
            guard scanFenceIsValid() else { return }
            let discoveredSyncIndex = await scanner.syncIndexSnapshot()
            await preserveDiscoveredFolderTopology(
                source: source,
                discovered: discoveredSyncIndex,
                fallbackIndex: lastObservedSyncIndex,
                pendingDirectories: lastObservedPendingDirectories,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                scanEpoch: nextScanEpoch,
                rootIdentities: rootIdentities,
                previousState: workingState
            )
            guard scanFenceIsValid() else { return }
            recordScanFailure(
                sourceID: source.id,
                message: sourceManager.scanFailureMessage(for: error, source: source),
                error: error
            )
            notifyScanFailed(
                for: source,
                message: sourceManager.scanFailureMessage(for: error, source: source)
            )
        }
    }

    /// 扫描以失败告终时,把这次已经走通的目录层级留下来。
    ///
    /// 用不透明条目 ID 的网盘,`Song.filePath` 是提供方的条目 ID,文件夹层级
    /// 只存在于同步状态的目录行里,推不出来。歌曲在扫描途中就被增量写进资料
    /// 库了,而目录行只在整次扫描成功时才提交 —— 中途任何一个子目录失败
    /// (限频、偶发内部错误)都会让用户看到「歌都在,却没有文件夹」,重开 App
    /// 也回不来。这里补一份只供浏览的层级。
    ///
    /// 它刻意不具权威性:`requiresDeepScan` 保持为真,所以下次仍然完整遍历,
    /// 也不会被当成增量基线;游标、`lastFullScanAt` 与删除对账状态都原样沿用
    /// 上一份,这次失败的扫描不会把任何一首歌判成已删除。没走完的目录队列
    /// 一并留下,层级因此仍会被排进自动重建。
    private func preserveDiscoveredFolderTopology(
        source: MusicSource,
        discovered: SourceSyncIndex,
        fallbackIndex: SourceScanWalkLog,
        pendingDirectories: [String],
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        scanEpoch: Int64,
        rootIdentities: [SourceSyncRootIdentity],
        previousState: SourceSyncState?
    ) async {
        guard source.type.usesOpaqueDirectoryIdentifiers else { return }
        // 已经有一份层级就别拿半份结果盖掉它。
        if let previousState, previousState.index.hasDirectoryEntries { return }
        let index = discovered.hasDirectoryEntries ? discovered : fallbackIndex.materializedIndex()
        guard index.hasDirectoryEntries else { return }
        do {
            try await persistSyncState(SourceSyncState(
                sourceID: source.id,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                cursors: previousState?.cursors ?? [:],
                index: index,
                // 留下「还有目录没走完」的痕迹:层级不完整,
                // `SourceSyncFolderTopologyPolicy` 据此在下次回到前台时自动
                // 补一次完整遍历。
                pendingDirectories: pendingDirectories,
                scanEpoch: scanEpoch,
                requiresDeepScan: true,
                lastFullScanAt: previousState?.lastFullScanAt,
                lastSuccessfulSyncAt: previousState?.lastSuccessfulSyncAt,
                identityAliases: previousState?.identityAliases ?? [:],
                rootIdentities: rootIdentities,
                reconciliation: previousState?.reconciliation,
                missingStableKeys: previousState?.missingStableKeys ?? [:]
            ))
        } catch {
            plog("⚠️ 未能保留 \(source.name) 的部分文件夹层级: \(error.localizedDescription)")
        }
    }

    /// Keeps the source card moving while a change pass reads the catalogue's
    /// id listing, which is the one part of an incremental sync that can take
    /// as long as a scan.
    private func publishCatalogCheckProgress(
        sourceID: String,
        checkedCount: Int? = nil,
        totalCount: Int? = nil
    ) {
        guard var state = scanStates[sourceID], state.isScanning else { return }
        let isFinalFrame = checkedCount != nil && checkedCount == totalCount
        guard allowsProgressFrame(for: sourceID, isFinal: isFinalFrame) else { return }
        state.currentFile = String(localized: "source_diag_checking_changes")
        // Counts arrive only once the id listing starts. Until then the card
        // keeps whatever a resumed scan already put there rather than dropping
        // to zero and back.
        if let checkedCount { state.scannedCount = checkedCount }
        if let totalCount { state.totalCount = totalCount }
        state.failureMessage = nil
        scanStates[sourceID] = state
    }

    /// Commits one incremental catalogue pass, or returns false to let the
    /// complete walk take over.
    ///
    /// Deletions are the reason this is not simply "apply the change feed".
    /// A feed can only name rows that still exist, so the connector has to have
    /// read the catalogue's complete id listing before anything may be removed;
    /// when it has not, `authoritativeSongIDs` is nil and the reconciliation
    /// below sees every known row as present.
    private func performCatalogIncrementalSync(
        source: MusicSource,
        generation: Int,
        directories: [String],
        connector: any IncrementalSongCatalogConnector,
        marker: ServerCatalogSyncMarker,
        previousState: SourceSyncState,
        knownSongs: [Song],
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        scopeFingerprint: String,
        identityScopeFingerprint: String
    ) async -> Bool {
        let fenceIsValid: () -> Bool = {
            do {
                try self.checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                return true
            } catch {
                return false
            }
        }
        do {
            guard fenceIsValid() else { return true }
            publishCatalogCheckProgress(sourceID: source.id)
            let progressSourceID = source.id
            let changes = try await connector.songCatalogChanges(
                since: marker,
                knownSongs: knownSongs,
                progress: { [weak self] checkedCount, totalCount in
                    Task { @MainActor in
                        self?.publishCatalogCheckProgress(
                            sourceID: progressSourceID,
                            checkedCount: checkedCount,
                            totalCount: totalCount
                        )
                    }
                }
            )
            guard fenceIsValid() else { return true }

            let existingByID = IndexedSongSnapshot(knownSongs)
            // Same merge the complete walk applies to a staged page: a stable
            // remote row keeps the lyrics, replay gain and pinyin this device
            // backfilled, and only a real content replacement overwrites them.
            let upserts = changes.upserts.map { scanned -> Song in
                var incoming = scanned.song
                if let existing = existingByID[incoming.id] {
                    incoming = ServerSongCatalogMergePolicy.merged(
                        existing: existing,
                        incoming: incoming
                    )
                }
                return incoming
            }

            // Rows this device removed locally are kept out of the library but
            // still have retained records, and they obey the same rule as the
            // complete walk: one listing that fails to name them is not
            // permission to forget them.
            let knownSongIDs = Set(existingByID.keys)
                .union(library.locallyRemovedSongIDs(forSourceID: source.id))
            let authoritativeSongIDs = changes.authoritativeSongIDs ?? knownSongIDs
            // 每一轮列全 id 的增量对账各算一票：内容派生的修订在目录稳定后就不再变，
            // 拿它当证词身份会让缺席永远停在一票。
            let deletionPlan = ServerCatalogDeletionConfirmationPolicy.plan(
                existingSongIDs: knownSongIDs,
                authoritativeSongIDs: authoritativeSongIDs,
                previousMissingCounts: previousState.missingCatalogSongIDs,
                previousEvidenceRevision: previousState.deletionEvidenceRevision,
                currentRevision: nil,
                authority: source.type.catalogDeletionAuthority,
                removalMode: serverCatalogRemovalModeHandler?(source.id) ?? .confirmFirst
            )
            let prunableSongIDs = ServerCatalogDeletionConfirmationPolicy
                .retainedAuthoritativeSongIDs(
                    existingSongIDs: knownSongIDs,
                    authoritativeSongIDs: authoritativeSongIDs,
                    confirmedDeletionSongIDs: deletionPlan.confirmedDeletionSongIDs
                )
            if !deletionPlan.confirmedDeletionSongIDs.isEmpty {
                plog("🗑️ \(source.name): removing \(deletionPlan.confirmedDeletionSongIDs.count) song(s) the server no longer lists")
            }

            // This pass only saw part of the catalogue, so its folder rows are
            // merged into the committed topology instead of replacing it.
            var mergedIndex = previousState.index
            for item in changes.hierarchyItems {
                mergedIndex[item.stableKey] = item
            }

            let committedAt = Date()
            let candidateState = SourceSyncState(
                sourceID: source.id,
                scopeFingerprint: scopeFingerprint,
                identityScopeFingerprint: identityScopeFingerprint,
                index: mergedIndex,
                scanEpoch: previousState.scanEpoch + 1,
                // Losing a suspicious share of the source is exactly where an
                // incremental answer should stop being trusted: the next pass
                // verifies the catalogue completely instead of taking the
                // change feed's word for it a second time.
                requiresDeepScan: deletionPlan.isMassDisappearance,
                // Deliberately not refreshed: the periodic complete walk is the
                // backstop for anything the change feed failed to report, and
                // moving this would postpone it forever.
                lastFullScanAt: previousState.lastFullScanAt,
                lastSuccessfulSyncAt: committedAt,
                identityAliases: previousState.identityAliases,
                rootIdentities: previousState.rootIdentities,
                reconciliation: deletionPlan.holdsMassDisappearance
                    ? SourceSyncReconciliation(
                        kind: .serverCatalogMassDisappearance,
                        unresolvedStableKeys: Array(deletionPlan.pendingSongIDs),
                        detectedAt: committedAt
                    )
                    : nil,
                missingCatalogSongIDs: deletionPlan.missingCounts,
                deletionEvidenceRevision: deletionPlan.evidenceRevision,
                catalogSyncMarker: changes.marker
            )
            try await completeScan(
                sourceID: source.id,
                generation: generation,
                songs: upserts,
                authoritativeSongIDs: prunableSongIDs,
                pruneMissingSongs: true,
                expectedScopeFingerprint: scopeFingerprint,
                expectedScopeDirectories: directories,
                library: library,
                sourceStore: sourceStore,
                scraperService: scraperService,
                sourceManager: sourceManager,
                syncState: candidateState,
                source: source
            )
            guard fenceIsValid() else { return true }
            let inspectedIDs = Set(
                changes.upserts.compactMap { $0.titleMetadataInspected ? $0.song.id : nil }
            )
            if !inspectedIDs.isEmpty {
                metadataInspectionHandler?(inspectedIDs)
            }
            plog("⚡️ \(source.name): incremental catalogue sync committed \(upserts.count) row(s)")
            return true
        } catch let error where OperationCancellationPolicy.isCancellation(error) {
            if fenceIsValid() {
                recordScanInterruption(sourceID: source.id)
            }
            return true
        } catch PagedSongCatalogError.unavailable {
            // The connector said it cannot answer incrementally — Plex has no
            // usable change filter, and a server that ignores the one Jellyfin
            // and Emby take reports it here too. This is the designed answer,
            // not a failure, so it walks the catalogue without a warning.
            return fenceIsValid() ? false : true
        } catch {
            // Every other failure — an unreadable answer, a moved catalogue, a
            // dropped connection — also hands the scan to the complete walk,
            // which reports its own outcome. An incremental shortcut must never
            // be the reason a scan fails.
            guard fenceIsValid() else { return true }
            plog("↷ \(source.name): incremental catalogue sync failed (\(error.localizedDescription)); walking the catalogue")
            return false
        }
    }

    private func updateCatalogPreparationProgress(sourceID: String, generation: Int, count: Int) {
        guard isCurrentScan(sourceID, generation: generation) else { return }
        #if os(iOS)
        continuedScanSessions[sourceID]?.updateAuxiliaryProgress(count)
        #endif
    }

    /// 文件走查交给 `completeScan` 的终态(一次提交里的局部值,不常驻):这一轮遇到的歌的 id(含没变的);
    /// 扫描开始时资料库里这个源的歌(不算仅歌单的行)有没有不在权威集合里、要删的;当时一共多少首。
    private typealias FileWalkCommit = (songIDs: Set<String>, removesKnownSongs: Bool, knownSongCount: Int)

    /// 文件走查的提交要不要拿整份终态快照对一遍:深度影子校验开着时,以及 DEBUG 下不超过 10 万首的源
    /// (与深度影子校验的默认范围相同)。比对要走查照旧拼出整份快照,发布版默认不做。
    private func fileWalkCommitShadowEnabled(library: MusicLibrary, knownSongCount: Int) -> Bool {
        if let fileWalkCommitShadowOverride { return fileWalkCommitShadowOverride }
        if library.catalogScanLookupShadowEnabled { return true }
        #if DEBUG
        return knownSongCount <= 100_000
        #else
        return false
        #endif
    }

    /// 走查「这个源扫描开始时已有的歌」的目录影子用的目录:深度影子校验开着、目录跟上了内存模型
    /// (没有还在路上的改动)时,冻结此刻的目录。调用方紧接着取已有的歌,中间不让出主线程。
    /// 冻结视图拖住检查点直到这一轮扫描结束,只在诊断时这样做。
    private func existingLookupShadowCatalog(library: MusicLibrary) async -> LibraryCatalog? {
        guard library.catalogScanLookupShadowEnabled else { return nil }
        for _ in 0..<3 {
            guard await library.catalogReaderCaughtUp() != nil, let host = library.catalogHost else { return nil }
            // 等的时候主线程上可能又有了改动:这一刻没有还在路上的改动才算同一时刻。
            guard host.pendingWrites.pendingCount == 0, host.pendingWrites.answersLikeMemory else { continue }
            return try? host.mirror.readableCatalog?.live.frozenView()
        }
        return nil
    }

    func preparePagedCatalogSeed(
        source: MusicSource, library: MusicLibrary
    ) async -> (IndexedSongSnapshot, [String: String]) {
        let songs = await songModelForScan(library, sourceID: source.id, generation: scanGenerations[source.id] ?? 0) ? library.songs : []
        let collectionOnlyIDs = CollectionOnlySongStore.shared.songIDs(forSourceID: source.id)
        let worker = Task.detached(priority: .utility) {
            let existing = songs.filter {
                $0.sourceID == source.id && !collectionOnlyIDs.contains($0.id)
            }
            // Preserve IDs across Navidrome's server-side ID migration.
            let carried = source.type.isSubsonicFamily
                ? SubsonicSongIdentityCarryPolicy.songIDsByServerSongID(existing) {
                    NavidromeCanonicalIDPolicy.canonicalID($0)
                }
                : [:]
            return (IndexedSongSnapshot(existing), carried)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Only changed rows, hierarchy and IDs survive into the commit. Holding
    /// the lookup's old song array across publication forces an extra full copy.
    func preparePagedCatalogCommit(
        sourceID: String, library: MusicLibrary,
        stagingStore: PagedSongCatalogStagingStore, enrichment: ServerCatalogEnrichment?
    ) async throws -> (PagedSongCatalogStageDelta, SourceSyncIndex, Set<String>) {
        let songs = await songModelForScan(library, sourceID: sourceID, generation: scanGenerations[sourceID] ?? 0) ? library.songs : []
        // 上次提交的索引: 目录没变的重扫直接沿用它; 变了也直接读成紧凑索引, 不经过整本字典。
        let publishedIndex = syncStates[sourceID]?.index ?? SourceSyncIndex()
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let existing = IndexedSongSnapshot(songs, sourceID: sourceID)
            let delta = try stagingStore.delta(
                sourceID: sourceID, existingByID: existing, enrichment: enrichment
            )
            let index = try stagingStore.loadHierarchyIndex(sourceID: sourceID, reusing: publishedIndex)
            return (delta, index, existing.keys)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Publish durable pages as previews; enrich and reconcile the final verified snapshot.
    private func scanPagedServerCatalog(
        source: MusicSource,
        generation: Int,
        directories: [String],
        connector: any ResumablePagedSongCatalogConnector,
        stagingStore: PagedSongCatalogStagingStore,
        sourceManager: SourceManager,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        mode: SourceSyncMode,
        snapshotExecutionContext: BaiduSnapshotExecutionContext,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        checkpoint: ScanCheckpoint?
    ) async -> Bool {
        let enrichmentProvider = connector as? any ServerCatalogEnrichingConnector
        let ratingObserver = connector as? any ServerRatingObservingConnector
        let libraryObserver = connector as? any ServerLibraryListingConnector
        let enrichmentScanID = UUID()
        var scanCommitted = false
        defer {
            let shouldDrainObservations = !scanCommitted
            Task {
                await enrichmentProvider?.endCatalogEnrichment(scanID: enrichmentScanID)
                if shouldDrainObservations {
                    _ = await ratingObserver?.takeObservedServerRatings()
                    _ = await ratingObserver?.takeObservedSongAlbumIDs()
                    _ = await libraryObserver?.takeObservedServerLibraries()
                }
            }
        }
        let catalogPath = directories.first ?? "/"
        var pageSize = SubsonicCatalogPagingPolicy.pageSize
        var pagedSeed = await preparePagedCatalogSeedFromCatalogOrModel(
            source: source, library: library, generation: generation
        )
        let pagedFenceIsValid: () -> Bool = {
            do {
                try self.checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                return true
            } catch {
                return false
            }
        }
        var resumeCheckpoint = checkpoint
        var activeStageSessionID = checkpoint?.subsonicCatalogState?.stageSessionID
        var snapshotRestartCount = 0
        // A busy public server keeps ingesting while a 70,000-row walk is under
        // way, so a strict snapshot restarted from zero never finishes. Sources
        // with stable row ids keep their staged pages instead, move onto the
        // new revision and commit the result as add-and-update only.
        let toleratesCatalogDrift = source.type.toleratesPagedCatalogDrift
        var catalogDriftObserved = false
        var driftReanchorsWithoutProgress = 0
        var serverScanWaitStartedAt: Date?
        func persistPagedCatalogState(
            _ snapshot: PagedSongCatalogStageSnapshot,
            totalCount: Int,
            currentFile: String
        ) {
            persistCheckpoint(
                sourceID: source.id,
                directories: directories,
                songs: [],
                totalCount: totalCount,
                currentFile: currentFile,
                directoryState: SourceScanResumeState(
                    pendingDirectories: [],
                    encounteredSongIDs: [],
                    index: [:]
                ),
                subsonicCatalogState: SubsonicCatalogResumeState(
                    pageSize: pageSize,
                    stageSessionID: snapshot.stageSessionID,
                    catalogRevision: snapshot.catalogRevision,
                    nextOffset: snapshot.nextOffset,
                    completedPageCount: snapshot.completedPageCount,
                    stagedSongCount: snapshot.stagedSongCount,
                    stagedItemCount: snapshot.stagedItemCount,
                    firstPageItemIDs: snapshot.firstPageItemIDs,
                    observedCatalogDrift: catalogDriftObserved ? true : nil
                )
            )
        }

        pagedSnapshotLoop: while snapshotRestartCount < 2 {
            do {
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                if Self.shouldDeferAutomaticServerCatalogWork(
                    context: snapshotExecutionContext,
                    resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(snapshotExecutionContext) ?? true
                ) {
                    try await waitForCheckpointPersistence()
                    guard pagedFenceIsValid() else { return true }
                    recordScanInterruption(sourceID: source.id)
                    return true
                }

                let initialRevision = try await connector.stableSongCatalogRevision()
                try await enrichmentProvider?.beginCatalogEnrichment(scanID: enrichmentScanID, revision: initialRevision)
                let preferredPageSize = try await connector.preferredSongCatalogPageSize()
                pageSize = SubsonicCatalogPagingPolicy.resumedPageSize(
                    saved: resumeCheckpoint?.subsonicCatalogState?.pageSize,
                    preferred: preferredPageSize
                )
                let expectedCatalogCount = try await connector.expectedSongCatalogCount() ?? 0
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                let persistedState = resumeCheckpoint?.subsonicCatalogState
                let storedSnapshot = try await Task.detached(priority: .utility) {
                    try stagingStore.snapshot(sourceID: source.id)
                }.value
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                let canResume: Bool = {
                    guard let persistedState,
                          let storedSnapshot,
                          initialRevision?.isEmpty == false,
                          persistedState.schemaVersion
                            == SubsonicCatalogResumeState.currentSchemaVersion,
                          persistedState.pageSize == pageSize,
                          persistedState.stageSessionID == storedSnapshot.stageSessionID,
                          persistedState.catalogRevision == storedSnapshot.catalogRevision,
                          storedSnapshot.scopeFingerprint == scopeFingerprint,
                          toleratesCatalogDrift
                            || storedSnapshot.catalogRevision == initialRevision,
                          storedSnapshot.completedPageCount >= persistedState.completedPageCount,
                          storedSnapshot.stagedSongCount >= persistedState.stagedSongCount,
                          storedSnapshot.stagedItemCount >= (persistedState.stagedItemCount ?? 0),
                          storedSnapshot.firstPageItemIDs == persistedState.firstPageItemIDs,
                          resumeCheckpoint?.directoryState?.isUsable == true else {
                        return false
                    }
                    return true
                }()

                var stageSnapshot: PagedSongCatalogStageSnapshot
                if canResume, let storedSnapshot, toleratesCatalogDrift {
                    if persistedState?.observedCatalogDrift == true {
                        catalogDriftObserved = true
                    }
                    if storedSnapshot.catalogRevision == initialRevision {
                        stageSnapshot = storedSnapshot
                    } else {
                        catalogDriftObserved = true
                        plog("↻ \(source.name): catalogue moved since page \(storedSnapshot.completedPageCount); keeping \(storedSnapshot.stagedItemCount) staged row(s) and continuing")
                        let reanchoredSessionID = storedSnapshot.stageSessionID
                        let reanchoredOffset = storedSnapshot.nextOffset
                        stageSnapshot = try await Task.detached(priority: .utility) {
                            try stagingStore.reanchor(
                                sourceID: source.id,
                                stageSessionID: reanchoredSessionID,
                                catalogRevision: initialRevision,
                                nextOffset: reanchoredOffset
                            )
                        }.value
                        try checkScanCommitFence(
                            sourceID: source.id,
                            generation: generation,
                            expectedScopeFingerprint: scopeFingerprint,
                            expectedScopeDirectories: directories,
                            sourceStore: sourceStore
                        )
                        persistPagedCatalogState(
                            stageSnapshot,
                            totalCount: expectedCatalogCount,
                            currentFile: ""
                        )
                    }
                } else if canResume, let storedSnapshot {
                    let verificationPage = try await connector.songCatalogPage(
                        from: catalogPath,
                        offset: 0,
                        pageSize: pageSize
                    )
                    let confirmedRevision = try await connector.stableSongCatalogRevision()
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    guard verificationPage.itemIDs == storedSnapshot.firstPageItemIDs,
                          confirmedRevision == initialRevision else {
                        throw PagedSongCatalogError.snapshotChangedDuringPagination
                    }
                    stageSnapshot = storedSnapshot
                } else {
                    try await resetPagedServerCatalogCheckpoint(
                        sourceID: source.id,
                        generation: generation,
                        directories: directories,
                        mode: mode,
                        scopeFingerprint: scopeFingerprint,
                        catalogRevision: initialRevision,
                        replacingStageSessionID: storedSnapshot?.stageSessionID,
                        stagingStore: stagingStore,
                        sourceStore: sourceStore
                    )
                    resumeCheckpoint = checkpoints[source.id]
                    let resetSnapshot = try await Task.detached(priority: .utility) {
                        try stagingStore.snapshot(sourceID: source.id)
                    }.value
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    guard let resetSnapshot else {
                        throw PagedSongCatalogStagingError.missingStage
                    }
                    stageSnapshot = resetSnapshot
                }
                activeStageSessionID = stageSnapshot.stageSessionID

                var lastProgressPublishedAt = Date.distantPast
                var terminalProbeOffset = stageSnapshot.nextOffset == nil
                    ? stageSnapshot.stagedItemCount
                    : nil
                var observedEmptyTerminalOffset: Int?
                var pagesWithoutNewItems = 0
                while let offset = stageSnapshot.nextOffset {
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    if Self.shouldDeferAutomaticServerCatalogWork(
                        context: snapshotExecutionContext,
                        resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(snapshotExecutionContext) ?? true
                    ) {
                        try await waitForCheckpointPersistence()
                        guard pagedFenceIsValid() else { return true }
                        recordScanInterruption(
                            sourceID: source.id,
                            scannedCount: stageSnapshot.stagedSongCount
                        )
                        return true
                    }

                    var page = try await connector.songCatalogPage(
                        from: catalogPath,
                        offset: offset,
                        pageSize: pageSize
                    )
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    if offset == 0, page.itemIDs.isEmpty {
                        // Empty-query search is not universally implemented.
                        // The legacy album walk is the only compatible path
                        // that can distinguish an unsupported empty query from
                        // a genuinely empty library without pruning live data.
                        throw PagedSongCatalogError.unavailable
                    }
                    guard page.itemIDs.count <= pageSize else {
                        throw PagedSongCatalogError.snapshotChangedDuringPagination
                    }
                    if let expectedNextOffset = page.nextOffset {
                        guard !page.itemIDs.isEmpty,
                              expectedNextOffset == offset + page.itemIDs.count else {
                            throw PagedSongCatalogError.snapshotChangedDuringPagination
                        }
                    }
                    guard SubsonicCatalogPagingPolicy.isWithinSongLimit(
                        stageSnapshot.stagedItemCount + page.itemIDs.count
                    ) else {
                        throw SourceError.connectionFailed(
                            "Subsonic song catalog exceeded the safety limit"
                        )
                    }
                    // The offset window as the server answered it; dropping
                    // rows seen before must not move the terminal probe.
                    let receivedItemCount = page.itemIDs.count
                    var skippedRowCount = 0
                    if toleratesCatalogDrift, !page.itemIDs.isEmpty {
                        // Rows added or removed ahead of the cursor shift the
                        // window, so a row read on an earlier page comes back.
                        let lookupIDs = page.itemIDs
                        var seenItemIDs = try await Task.detached(priority: .utility) {
                            try stagingStore.stagedItemIDs(sourceID: source.id, among: lookupIDs)
                        }.value
                        let keptItemIDs = lookupIDs.filter { seenItemIDs.insert($0).inserted }
                        skippedRowCount = lookupIDs.count - keptItemIDs.count
                        page = PagedSongCatalogPage(
                            songs: page.songs,
                            itemIDs: keptItemIDs,
                            nextOffset: page.nextOffset
                        )
                    }

                    var pageSongs = pagedSeed.songIDsByServerSongID.isEmpty
                        ? page.songs
                        : page.songs.map { scannedSong in
                            scannedSong.carryingSongIdentity(
                                isExistingSongID: { pagedSeed.contains($0) },
                                songIDsByServerSongID: pagedSeed.songIDsByServerSongID
                            )
                        }
                    if toleratesCatalogDrift, !pageSongs.isEmpty {
                        // Songs are matched on their final id: item ids and song
                        // ids differ (video rows, carried Navidrome identities).
                        let lookupSongIDs = pageSongs.map(\.song.id)
                        var seenSongIDs = try await Task.detached(priority: .utility) {
                            try stagingStore.stagedSongIDs(sourceID: source.id, among: lookupSongIDs)
                        }.value
                        let keptSongs = pageSongs.filter { seenSongIDs.insert($0.song.id).inserted }
                        skippedRowCount = max(skippedRowCount, pageSongs.count - keptSongs.count)
                        pageSongs = keptSongs
                    }
                    if skippedRowCount > 0 {
                        catalogDriftObserved = true
                        plog("↻ \(source.name): \(skippedRowCount) row(s) at offset \(offset) were already staged; skipped")
                    }
                    pagesWithoutNewItems = receivedItemCount > 0 && page.itemIDs.isEmpty
                        ? pagesWithoutNewItems + 1 : 0
                    guard pagesWithoutNewItems < 3 else {
                        throw SourceError.connectionFailed(PMString("error.catalog.invalidPageCount"))
                    }
                    let inspectedSongIDs = Set(pageSongs.compactMap { scannedSong in
                        scannedSong.titleMetadataInspected ? scannedSong.song.id : nil
                    })
                    // The terminal delta merges with the live library. Staging local
                    // enrichment here duplicates lyrics and pins stale local values.
                    let catalogPageSongs = pageSongs.map(\.song)
                    let pageExistingByID = await existingSongsForPagedPage(
                        ids: catalogPageSongs.map(\.id), seed: &pagedSeed,
                        source: source, library: library, generation: generation
                    )
                    try checkScanCommitFence(
                        sourceID: source.id, generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories, sourceStore: sourceStore
                    )
                    let stagedPageSongs = pageSongs.map { scannedSong -> Song in
                        var incoming = scannedSong.song
                        if let existing = pageExistingByID[incoming.id] {
                            incoming = ServerSongCatalogMergePolicy.merged(existing: existing, incoming: incoming)
                        }
                        return incoming
                    }
                    let hierarchyItems = pageSongs.flatMap(\.providerHierarchyItems)
                    let addedOnPage = stagedPageSongs.reduce(into: 0) { count, song in
                        if !pagedSeed.contains(song.id) { count += 1 }
                    }
                    let stageSessionID = stageSnapshot.stageSessionID
                    let pageNextOffset = page.nextOffset
                    let pageItemIDs = page.itemIDs
                    let updatedStageSnapshot: PagedSongCatalogStageSnapshot
                    do {
                        updatedStageSnapshot = try await Task.detached(priority: .utility) {
                            try stagingStore.stagePage(
                                sourceID: source.id,
                                stageSessionID: stageSessionID,
                                scopeFingerprint: scopeFingerprint,
                                catalogRevision: initialRevision,
                                offset: offset,
                                nextOffset: pageNextOffset,
                                itemIDs: pageItemIDs,
                                songs: catalogPageSongs,
                                metadataInspectedSongIDs: inspectedSongIDs,
                                hierarchyItems: hierarchyItems,
                                addedSongCount: addedOnPage
                            )
                        }.value
                    } catch let stagingError as PagedSongCatalogStagingError {
                        plog("↻ \(source.name): page at offset \(offset) rejected by the stage (\(stagingError))")
                        throw PagedSongCatalogError.snapshotChangedDuringPagination
                    }
                    try checkScanCommitFence(
                        sourceID: source.id,
                        generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories,
                        sourceStore: sourceStore
                    )
                    stageSnapshot = updatedStageSnapshot
                    driftReanchorsWithoutProgress = 0
                    if receivedItemCount == 0, page.songs.isEmpty, page.nextOffset == nil {
                        observedEmptyTerminalOffset = offset
                    }
                    terminalProbeOffset = SubsonicCatalogPagingPolicy
                        .terminalVerificationOffset(
                            currentOffset: offset,
                            receivedCount: receivedItemCount,
                            nextOffset: page.nextOffset
                        ) ?? terminalProbeOffset
                    persistPagedCatalogState(
                        stageSnapshot,
                        totalCount: expectedCatalogCount,
                        currentFile: page.songs.last?.displayName ?? ""
                    )
                    // The page is durable and has passed duplicate/offset
                    // validation. Publish it as merge-only observation; only
                    // the terminal staged snapshot may reconcile hierarchy or
                    // remove rows.
                    let changedPageSongs = await filterChangedPagedPreviewSongs(stagedPageSongs, library: library)
                    try checkScanCommitFence(
                        sourceID: source.id, generation: generation,
                        expectedScopeFingerprint: scopeFingerprint,
                        expectedScopeDirectories: directories, sourceStore: sourceStore
                    )
                    if !changedPageSongs.isEmpty {
                        library.addSongs(
                            changedPageSongs,
                            affectedSourceIDs: Set([source.id]),
                            notifyRemovals: false,
                            pruneMissingSongs: false,
                            mergeServerCatalogRows: true,
                            // 分页提交同样是中间结果, 终态快照才做对账。
                            indexMaintenance: .deferredIncremental
                        )
                        let acceptedCount = library.scanSongCount(forSourceID: source.id)
                            ?? (library.isReady ? library.songCountsBySourceID()[source.id] : nil) ?? 0
                        rememberCoalescingSourceStore(sourceStore)
                        sourceStore.updateLocalCoalesced(source.id) { $0.songCount = acceptedCount }
                    }
                    publishScanProgress(
                        sourceID: source.id,
                        scannedCount: stageSnapshot.stagedSongCount,
                        addedCount: stageSnapshot.addedSongCount,
                        totalCount: expectedCatalogCount,
                        currentFile: page.songs.last?.displayName ?? "",
                        lastPublishedAt: &lastProgressPublishedAt
                    )
                }

                let finalRevisionBeforePage = try await connector.stableSongCatalogRevision()
                if SubsonicCatalogPagingPolicy.needsTerminalProbe(
                    terminalOffset: terminalProbeOffset,
                    observedEmptyTerminalOffset: observedEmptyTerminalOffset
                ), let terminalProbeOffset {
                    let terminalProbe = try await connector.songCatalogPage(
                        from: catalogPath,
                        offset: terminalProbeOffset,
                        pageSize: pageSize
                    )
                    guard terminalProbe.itemIDs.isEmpty,
                          terminalProbe.songs.isEmpty else {
                        // A short page is only authoritative when the next
                        // offset is truly empty. This catches servers that
                        // silently truncate search3 while keeping a stable
                        // scan revision.
                        if toleratesCatalogDrift {
                            // The provider may cap a page below our requested
                            // width. Resume at the actual end, not a rounded offset.
                            let reopenedOffset = terminalProbeOffset
                            let reopenedSessionID = stageSnapshot.stageSessionID
                            stageSnapshot = try await Task.detached(priority: .utility) {
                                try stagingStore.reanchor(
                                    sourceID: source.id,
                                    stageSessionID: reopenedSessionID,
                                    catalogRevision: finalRevisionBeforePage,
                                    nextOffset: reopenedOffset
                                )
                            }.value
                            catalogDriftObserved = true
                            persistPagedCatalogState(
                                stageSnapshot,
                                totalCount: expectedCatalogCount,
                                currentFile: ""
                            )
                        }
                        throw PagedSongCatalogError.snapshotChangedDuringPagination
                    }
                }
                let finalFirstPage = try await connector.songCatalogPage(
                    from: catalogPath,
                    offset: 0,
                    pageSize: pageSize
                )
                let finalRevisionAfterPage = try await connector.stableSongCatalogRevision()
                if finalRevisionBeforePage != initialRevision
                    || finalRevisionAfterPage != initialRevision
                    || finalFirstPage.itemIDs != stageSnapshot.firstPageItemIDs {
                    // Every page was read, just not from one still catalogue.
                    // A drift-tolerant walk keeps what it saw and gives up the
                    // right to remove anything.
                    guard toleratesCatalogDrift else {
                        throw PagedSongCatalogError.snapshotChangedDuringPagination
                    }
                    catalogDriftObserved = true
                }
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                if Self.shouldDeferAutomaticServerCatalogWork(
                    context: snapshotExecutionContext,
                    resourcesAllowWork: automaticServerCatalogWorkAllowedHandler?(snapshotExecutionContext) ?? true
                ) {
                        try await waitForCheckpointPersistence()
                        guard pagedFenceIsValid() else { return true }
                        recordScanInterruption(
                            sourceID: source.id,
                            scannedCount: stageSnapshot.stagedSongCount
                        )
                        return true
                    }

                let enrichment = try await enrichmentProvider?.finishCatalogEnrichment(scanID: enrichmentScanID) { [weak self] count in
                    await self?.updateCatalogPreparationProgress(sourceID: source.id, generation: generation, count: count)
                }
                try checkScanCommitFence(sourceID: source.id, generation: generation,
                                         expectedScopeFingerprint: scopeFingerprint,
                                         expectedScopeDirectories: directories, sourceStore: sourceStore)
                // The terminal walk no longer needs its opening snapshot.
                // Release it before preparing the delta and publishing new rows.
                pagedSeed.clear()
                let stagedCommit = try await preparePagedCatalogCommitFromCatalogOrModel(
                    sourceID: source.id, generation: generation, library: library,
                    stagingStore: stagingStore, enrichment: enrichment
                )
                plog("Catalog commit prepared source=\(source.id.prefix(8)) upserts=\(stagedCommit.delta.upserts.count) hierarchy=\(stagedCommit.index.count)")
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )

                let previousState = syncStates[source.id]
                let committedAt = Date()
                // This snapshot passed terminal verification: every page was
                // read, the revision held still before and after, the first
                // page still matches and the offset past the end is empty. It
                // is therefore one trustworthy witness of what the account can
                // see — still not authority, because the marker describes the
                // server-wide scanner rather than this account's view.
                //
                // Rows the user removed on this device are no longer in
                // `library.songs`, but their retained records are recoverable
                // and obey the same rule: one snapshot that fails to list them
                // is not permission to forget them.
                let knownSongIDs = stagedCommit.existingIDs
                    .union(library.locallyRemovedSongIDs(forSourceID: source.id))
                // 证词按这一次完整走查记，不按服务端修订记。Navidrome 的 `lastScan`
                // 只在服务端重新扫描资料库时才动，删完文件、服务端扫过一次后就停住，
                // 按它去重会让缺席永远停在一票、再扫多少次都删不掉（#155）；媒体服务器
                // 的修订由内容派生，目录稳定后也不再变。同一个暂存会话（断点续扫、
                // 提交重放）仍是同一份证词。
                let deletionEvidenceRevision = ServerCatalogDeletionConfirmationPolicy
                    .walkObservationRevision(
                        catalogRevision: initialRevision,
                        stageSessionID: stageSnapshot.stageSessionID
                    )
                let deletionPlan = ServerCatalogDeletionConfirmationPolicy.plan(
                    existingSongIDs: knownSongIDs,
                    authoritativeSongIDs: stagedCommit.delta.authoritativeSongIDs,
                    previousMissingCounts: previousState?.missingCatalogSongIDs ?? [:],
                    previousEvidenceRevision: previousState?.deletionEvidenceRevision,
                    currentRevision: deletionEvidenceRevision,
                    authority: source.type.catalogDeletionAuthority,
                    removalMode: serverCatalogRemovalModeHandler?(source.id) ?? .confirmFirst
                )
                let prunableSongIDs = ServerCatalogDeletionConfirmationPolicy
                    .retainedAuthoritativeSongIDs(
                        existingSongIDs: knownSongIDs,
                        authoritativeSongIDs: stagedCommit.delta.authoritativeSongIDs,
                        confirmedDeletionSongIDs: deletionPlan.confirmedDeletionSongIDs
                    )
                // A walk that re-anchored mid-way is a union of observations
                // from a moving catalogue: rows shifted past the cursor were
                // never read, so their absence proves nothing. It adds and
                // updates only, leaves the deletion evidence as it was, and
                // records the rows it actually holds so the next incremental
                // pass lists every id and fetches whatever this one missed.
                if catalogDriftObserved {
                    plog("↻ \(source.name): catalogue moved during the walk; committing \(stageSnapshot.stagedItemCount) of \(expectedCatalogCount) row(s) without removals")
                } else {
                    if !deletionPlan.confirmedDeletionSongIDs.isEmpty {
                        plog("🗑️ \(source.name): removing \(deletionPlan.confirmedDeletionSongIDs.count) song(s) confirmed gone from the server catalogue")
                    }
                    if deletionPlan.hasPendingConfirmations {
                        plog("⏸ \(source.name): keeping \(deletionPlan.pendingSongIDs.count) song(s) missing from the catalogue until another complete walk confirms (mass=\(deletionPlan.isMassDisappearance))")
                    }
                }
                let candidateState = SourceSyncState(
                    sourceID: source.id,
                    scopeFingerprint: scopeFingerprint,
                    identityScopeFingerprint: identityScopeFingerprint,
                    index: stagedCommit.index,
                    scanEpoch: (previousState?.scanEpoch ?? 0) + 1,
                    // 少了一大批还在等确认时，下一轮必须是完整走查：增量对账在目录
                    // 没动时不列 id，确认不了也会把证词清零。漂移的走查沿用上一份证词，
                    // 这个要求也一起沿用。
                    requiresDeepScan: catalogDriftObserved
                        ? previousState?.requiresDeepScan ?? false
                        : deletionPlan.holdsMassDisappearance,
                    lastFullScanAt: committedAt,
                    lastSuccessfulSyncAt: committedAt,
                    identityAliases: previousState?.identityAliases ?? [:],
                    rootIdentities: previousState?.rootIdentities ?? [],
                    // 漂移的走查不动证词，卡片上的说明也照旧留着。
                    reconciliation: catalogDriftObserved
                        ? previousState?.reconciliation
                        : deletionPlan.holdsMassDisappearance
                            ? SourceSyncReconciliation(
                                kind: .serverCatalogMassDisappearance,
                                unresolvedStableKeys: Array(deletionPlan.pendingSongIDs),
                                detectedAt: committedAt
                            )
                            : nil,
                    missingCatalogSongIDs: catalogDriftObserved
                        ? previousState?.missingCatalogSongIDs ?? [:]
                        : deletionPlan.missingCounts,
                    deletionEvidenceRevision: catalogDriftObserved
                        ? previousState?.deletionEvidenceRevision
                        : deletionPlan.evidenceRevision,
                    // This walk verified the whole catalogue, so it is the
                    // baseline the next pass may ask "what changed" against.
                    catalogSyncMarker: ServerCatalogIncrementalSyncPolicy.seedMarker(
                        catalogRevision: initialRevision,
                        itemCount: catalogDriftObserved
                            ? stageSnapshot.stagedItemCount
                            : expectedCatalogCount,
                        now: committedAt
                    )
                )
                try await completeScan(
                    sourceID: source.id,
                    generation: generation,
                    songs: stagedCommit.delta.upserts,
                    // Prune against the retained set, not the raw snapshot: it
                    // removes exactly the confirmed rows and leaves absences
                    // that are still gathering witnesses in place.
                    authoritativeSongIDs: catalogDriftObserved ? nil : prunableSongIDs,
                    pruneMissingSongs: !catalogDriftObserved,
                    pagedCatalogExistingIDs: stagedCommit.fromCatalog ? stagedCommit.existingIDs : nil,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    library: library,
                    sourceStore: sourceStore,
                    scraperService: scraperService,
                    sourceManager: sourceManager,
                    syncState: candidateState,
                    source: source
                )
                scanCommitted = true
                try checkScanCommitFence(
                    sourceID: source.id,
                    generation: generation,
                    expectedScopeFingerprint: scopeFingerprint,
                    expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )
                if !stagedCommit.delta.metadataInspectedSongIDs.isEmpty {
                    metadataInspectionHandler?(stagedCommit.delta.metadataInspectedSongIDs)
                }
                Self.scheduleCatalogCleanup(store: stagingStore, sourceID: source.id,
                                            stageSessionID: stageSnapshot.stageSessionID)
                return true
            } catch PagedSongCatalogError.unavailable {
                guard pagedFenceIsValid() else { return true }
                do {
                    if let activeStageSessionID {
                        Self.scheduleCatalogCleanup(store: stagingStore, sourceID: source.id,
                                                    stageSessionID: activeStageSessionID)
                        guard pagedFenceIsValid() else { return true }
                    }
                    try await resetPagedServerCatalogCheckpoint(
                        sourceID: source.id,
                        generation: generation,
                        directories: directories,
                        mode: mode,
                        scopeFingerprint: scopeFingerprint,
                        catalogRevision: nil,
                        replacingStageSessionID: nil,
                        stagingStore: nil,
                        sourceStore: sourceStore
                    )
                } catch {
                    guard !OperationCancellationPolicy.isCancellation(error),
                          pagedFenceIsValid() else {
                        return true
                    }
                    recordScanFailure(
                        sourceID: source.id,
                        message: sourceManager.scanFailureMessage(for: error, source: source),
                        error: error
                    )
                    return true
                }
                return pagedFenceIsValid() ? false : true
            } catch PagedSongCatalogError.snapshotChangedDuringPagination {
                guard pagedFenceIsValid() else { return true }
                if toleratesCatalogDrift,
                   activeStageSessionID != nil,
                   driftReanchorsWithoutProgress < Self.maximumCatalogDriftReanchorsWithoutProgress {
                    // Back to the top, which moves the staged pages onto the
                    // revision the server reports now and reads on from there.
                    driftReanchorsWithoutProgress += 1
                    catalogDriftObserved = true
                    plog("↻ \(source.name): catalogue moved during pagination; continuing from the staged pages (\(driftReanchorsWithoutProgress))")
                    resumeCheckpoint = checkpoints[source.id]
                    await Task.yield()
                    continue pagedSnapshotLoop
                }
                snapshotRestartCount += 1
                do {
                    // Before this walk has adopted a stage, whatever the store
                    // holds is the one to replace — the loop's own reset does
                    // the same. Its owner generation may come from an earlier
                    // launch, so it can't be outranked by this launch's count.
                    var replacingStageSessionID = activeStageSessionID
                    if replacingStageSessionID == nil {
                        replacingStageSessionID = try await Task.detached(priority: .utility) {
                            try stagingStore.snapshot(sourceID: source.id)
                        }.value?.stageSessionID
                        guard pagedFenceIsValid() else { return true }
                    }
                    // Keep the fresh stage as ours, so a second restart
                    // replaces it rather than being refused by it.
                    activeStageSessionID = try await resetPagedServerCatalogCheckpoint(
                        sourceID: source.id,
                        generation: generation,
                        directories: directories,
                        mode: mode,
                        scopeFingerprint: scopeFingerprint,
                        catalogRevision: nil,
                        replacingStageSessionID: replacingStageSessionID,
                        stagingStore: stagingStore,
                        sourceStore: sourceStore
                    )
                    guard pagedFenceIsValid() else { return true }
                    resumeCheckpoint = checkpoints[source.id]
                } catch {
                    guard !OperationCancellationPolicy.isCancellation(error),
                          pagedFenceIsValid() else {
                        return true
                    }
                    recordScanFailure(
                        sourceID: source.id,
                        message: sourceManager.scanFailureMessage(for: error, source: source),
                        error: error
                    )
                    return true
                }
                guard pagedFenceIsValid() else { return true }
                guard snapshotRestartCount < 2 else {
                    let error = SourceError.connectionFailed(
                        "Server catalog changed during pagination"
                    )
                    recordScanFailure(
                        sourceID: source.id,
                        message: sourceManager.scanFailureMessage(for: error, source: source),
                        error: error
                    )
                    return true
                }
                await Task.yield()
                continue pagedSnapshotLoop
            } catch PagedSongCatalogError.serverScanInProgress {
                // A server rebuilding its library — often the full scan this
                // app just asked for at launch — is not a catalogue that moved
                // under the walk. Retrying at once only burned the restart
                // budget in milliseconds and failed the scan; the staged pages
                // stay valid, so wait for the server and pick up from them.
                guard pagedFenceIsValid() else { return true }
                let now = Date()
                if serverScanWaitStartedAt == nil {
                    serverScanWaitStartedAt = now
                    plog("⏳ \(source.name): server is scanning its library; waiting before reading the catalogue")
                }
                guard now.timeIntervalSince(serverScanWaitStartedAt ?? now)
                        < Self.maximumServerScanWait else {
                    plog("⏳ \(source.name): server still scanning after \(Int(Self.maximumServerScanWait / 60)) min; parking the scan as interrupted")
                    try? await waitForCheckpointPersistence()
                    guard pagedFenceIsValid() else { return true }
                    recordScanInterruption(sourceID: source.id)
                    return true
                }
                if var state = scanStates[source.id] {
                    state.isScanning = true
                    state.currentFile = String(localized: "scan_waiting_for_server_scan")
                    state.failureMessage = nil
                    scanStates[source.id] = state
                }
                try? await Task.sleep(for: Self.serverScanPollInterval)
                guard pagedFenceIsValid() else { return true }
                resumeCheckpoint = checkpoints[source.id]
                continue pagedSnapshotLoop
            } catch let error where OperationCancellationPolicy.isCancellation(error) {
                if pagedFenceIsValid() {
                    try? await waitForCheckpointPersistence()
                    if pagedFenceIsValid() {
                        recordScanInterruption(
                            sourceID: source.id,
                            scannedCount: 0
                        )
                    }
                }
                return true
            } catch {
                guard pagedFenceIsValid() else { return true }
                try? await waitForCheckpointPersistence()
                guard pagedFenceIsValid() else { return true }
                recordScanFailure(
                    sourceID: source.id,
                    message: sourceManager.scanFailureMessage(for: error, source: source),
                    error: error,
                    scannedCount: 0
                )
                notifyScanFailed(
                    for: source,
                    message: sourceManager.scanFailureMessage(for: error, source: source)
                )
                return true
            }
        }
        return true
    }

    @discardableResult
    private func resetPagedServerCatalogCheckpoint(
        sourceID: String,
        generation: Int,
        directories: [String],
        mode: SourceSyncMode,
        scopeFingerprint: String,
        catalogRevision: String?,
        replacingStageSessionID: String?,
        stagingStore: PagedSongCatalogStagingStore?,
        sourceStore: SourcesStore
    ) async throws -> String? {
        try checkScanCommitFence(
            sourceID: sourceID,
            generation: generation,
            expectedScopeFingerprint: scopeFingerprint,
            expectedScopeDirectories: directories,
            sourceStore: sourceStore
        )
        var resetSessionID: String?
        if let stagingStore {
            let nextSessionID = UUID().uuidString
            resetSessionID = nextSessionID
            try await Task.detached(priority: .utility) {
                try stagingStore.reset(
                    sourceID: sourceID,
                    stageSessionID: nextSessionID,
                    ownerGeneration: generation,
                    replacingStageSessionID: replacingStageSessionID,
                    scopeFingerprint: scopeFingerprint,
                    catalogRevision: catalogRevision
                )
            }.value
        }
        try checkScanCommitFence(
            sourceID: sourceID,
            generation: generation,
            expectedScopeFingerprint: scopeFingerprint,
            expectedScopeDirectories: directories,
            sourceStore: sourceStore
        )
        checkpoints[sourceID] = ScanCheckpointPreparationPolicy.preparingCheckpoint(
            existing: nil,
            directories: normalizedDirectories(directories),
            mode: mode,
            scopeFingerprint: scopeFingerprint
        )
        try await waitForCheckpointPersistence()
        try checkScanCommitFence(
            sourceID: sourceID,
            generation: generation,
            expectedScopeFingerprint: scopeFingerprint,
            expectedScopeDirectories: directories,
            sourceStore: sourceStore
        )
        return resetSessionID
    }

    /// Posts the "scan failed" notification, worded like the failure shown on
    /// the source card. Automatic scans (launch resume, directory upkeep,
    /// background wake-ups) fail quietly into that card: a banner about work
    /// nobody asked for, often while away from the home network, only
    /// confuses.
    private func notifyScanFailed(for source: MusicSource, message: String) {
        let isUserInitiated = userInitiatedScanSourceIDs.contains(source.id)
        let title = String(localized: "notify_scan_failed_title")
        let body = String(format: String(localized: "notify_scan_failed_body"), source.name, message)
        Task { @MainActor in
            await UserNotificationService.shared.postFailure(
                category: .scanFailed,
                title: title,
                body: body,
                isUserInitiated: isUserInitiated
            )
        }
    }

    /// 「重新扫描此文件夹」：只把这棵子树重新列一遍，每个列出的目录对自己权威——没了的删、
    /// 新增的收、只为大小/修改时间/版本变了的文件重建行（标签由回填再读），子树外的歌和目录
    /// 原样带过去。一层一层往下走：每轮只列上一轮刚确认还在的目录的子目录，服务器上已经
    /// 删掉的子目录由它父目录那一轮清掉，不会因为「路径不存在」让整次重扫失败。
    /// 原生增量游标不动，也不算一次完整扫描（`lastFullScanAt` 不变）。
    private func performFolderRescan(
        roots: Set<String>,
        mode: SourceSyncMode,
        source: MusicSource,
        generation: Int,
        directories: [String],
        state: SourceSyncState,
        scanner: ConnectorScanner,
        local: LocalFileSource?,
        existingSongs: [Song],
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        sourceManager: SourceManager
    ) async throws {
        guard let root = roots.sorted().first else { return }
        let rootName = state.index.directoryItems.first { $0.path == root }?.displayName
            ?? (source.type.usesOpaqueDirectoryIdentifiers ? String(localized: "library_browse_folder") : (root as NSString).lastPathComponent)
        scanStates[source.id]?.currentFile = rootName
        let startedAt = Date()
        let nextScanEpoch = state.scanEpoch + 1
        var songs = existingSongs
        // 逐层改写这一份紧凑索引(第一次改动时拷一份,不展开成字典)。
        var index = state.index
        var listed: Set<String> = []
        var frontier = roots
        var changedCount = 0
        if let local {
            // 本地整源扫描使用组合版本和本地 CUE/ISO 分轨 ID，子目录沿用同一个读取器。
            (songs, index) = try await Self.scanLocalSubtree(
                local, roots: roots, existing: existingSongs, state: state, epoch: nextScanEpoch
            )
            frontier = []
        }
        while !frontier.isEmpty {
            try Task.checkCancellation()
            try checkSourceStillEnabled(source.id, sourceStore: sourceStore)
            guard isCurrentScan(source.id, generation: generation) else {
                throw CancellationError()
            }
            let result = try await scanner.reconcileChangedDirectories(
                frontier,
                deletedStableKeys: [],
                existingSongs: songs,
                existingIndex: index,
                scanEpoch: nextScanEpoch,
                allowedArtworkParents: listed
            )
            songs = result.songs
            index = result.index
            changedCount += result.changedCount
            listed.formUnion(frontier)
            let justListed = frontier
            frontier = Set(index.directoryItems.compactMap { directory in
                guard let parent = directory.parentPath,
                      justListed.contains(SourceSyncSubtreePolicy.scanDirectory(parent, sourceType: source.type)) else { return nil }
                let child = SourceSyncSubtreePolicy.scanDirectory(directory.path, sourceType: source.type)
                return listed.contains(child) ? nil : child
            })
        }
        if local == nil {
            plog("📂 \(source.name): folder rescan listed \(listed.count) folder(s), \(changedCount) change(s) in \(Int(Date().timeIntervalSince(startedAt) * 1000))ms")
        }
        let folderPeerSeedAdoptions = await scanner.takePeerSeedAdoptions()
        if !folderPeerSeedAdoptions.isEmpty { peerSeedAdoptionHandler?(folderPeerSeedAdoptions) }

        var candidateState = state
        candidateState.index = index
        candidateState.scanEpoch = nextScanEpoch
        candidateState.lastSuccessfulSyncAt = Date()
        // The library may gain songs or metadata in other folders while the server is listing this one.
        let (upserts, removedIDs, scannedCount, addedCount, rereadIDs) = await Task.detached(priority: .utility) { [songs, index] in
            var previous = Dictionary(existingSongs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var addedCount = 0
            let changed = songs.filter { song in
                let old = previous.removeValue(forKey: song.id)
                if old == nil { addedCount += 1 }
                return old != song
            }
            let visited = index.values.lazy.filter { $0.seenEpoch == nextScanEpoch }
            let scannedCount = visited.reduce(0) { $0 + $1.songIDs.count }
            let rereadIDs = mode == .deep ? visited.flatMap(\.songIDs).sorted() : []
            return (changed, Set(previous.keys), scannedCount, addedCount, rereadIDs)
        }.value
        var progressTimestamp = Date.distantPast
        publishScanProgress(
            sourceID: source.id,
            scannedCount: scannedCount,
            addedCount: addedCount,
            totalCount: scannedCount,
            currentFile: rootName,
            lastPublishedAt: &progressTimestamp
        )
        try await completeScan(
            sourceID: source.id,
            generation: generation,
            songs: upserts,
            pruneMissingSongs: !removedIDs.isEmpty,
            folderRemovedSongIDs: removedIDs,
            folderTagRereadIDs: rereadIDs,
            expectedScopeFingerprint: Self.scopeFingerprint(
                for: source,
                directories: directories
            ),
            expectedScopeDirectories: directories,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService,
            sourceManager: sourceManager,
            syncState: candidateState,
            source: source
        )
    }

    @concurrent
    private nonisolated static func scanLocalSubtree(
        _ local: LocalFileSource, roots: Set<String>, existing: [Song], state: SourceSyncState, epoch: Int64
    ) async throws -> ([Song], SourceSyncIndex) {
        func isInScope(_ path: String) -> Bool {
            roots.contains { SourceDirectorySelectionPolicy.covers($0, path, for: .local) }
        }
        try await local.connect()
        let scoped = existing.filter { isInScope($0.filePath) }
        let prior = IndexedSongSnapshot(scoped)
        var visited: [Song] = []
        for root in roots.sorted() {
            let stream = try await local.scanSongs(from: root, existingSongs: existing)
            for try await row in stream {
                try Task.checkCancellation()
                var song = row.song
                guard isInScope(song.filePath) else { continue }
                if let old = prior[song.id] {
                    song = SongUserMetadataPolicy.preservingUserEdits(from: old, in: song)
                    song.dateAdded = old.dateAdded
                }
                visited.append(song)
            }
        }
        var rebuilt = state
        for entry in state.index.values where isInScope(entry.path) && !(entry.isDirectory && roots.contains(entry.path)) {
            rebuilt.index[entry.stableKey] = nil
        }
        rebuilt.scanEpoch = epoch
        let index = restoringLegacyPathIndex(
            base: rebuilt, sourceID: state.sourceID, scopeFingerprint: state.scopeFingerprint,
            identityScopeFingerprint: state.identityScopeFingerprint ?? state.scopeFingerprint,
            songs: visited, directories: Array(roots)
        )
        return (existing.filter { !isInScope($0.filePath) } + visited, index?.index ?? rebuilt.index)
    }

    private func performQuickSync(
        source: MusicSource,
        generation: Int,
        directories: [String],
        state: SourceSyncState,
        connector: any MusicSourceConnector,
        scanner: ConnectorScanner,
        existingSongs: [Song],
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        sourceManager: SourceManager,
        rootIdentities: [SourceSyncRootIdentity],
        snapshotExecutionContext: BaiduSnapshotExecutionContext,
        checkpoint: ScanCheckpoint?
    ) async throws -> Bool {
        scanStates[source.id]?.currentFile = String(localized: "source_quick_sync")
        let snapshotBudget = BaiduSnapshotExecutionPolicy.refreshBudget(
            for: snapshotExecutionContext
        )
        let changes: IncrementalSourceChanges
        if let snapshotConnector = connector as? any ResumableSnapshotMusicSourceConnector {
            do {
                changes = try await snapshotConnector.snapshotChanges(
                    from: state, roots: directories, rootIdentities: rootIdentities,
                    resumeState: checkpoint?.baiduSnapshotState, budget: snapshotBudget
                ) { [weak self] resumeState, telemetry in
                    await self?.persistBaiduSnapshotProgress(
                        sourceID: source.id, generation: generation, effectiveDirectories: directories,
                        resumeState: resumeState, telemetry: telemetry
                    )
                }
            } catch BaiduSnapshotDiffError.duplicateStableKey where checkpoint?.baiduSnapshotState != nil {
                throw BaiduSnapshotExecutionError.snapshotRestartRequired(checkpoint?.baiduTelemetry ?? SourceSyncTelemetry(resumed: true))
            }
        } else if let incremental = connector as? any IncrementalMusicSourceConnector {
            changes = try await incremental.changes(
                since: state.cursors,
                roots: directories,
                index: state.index
            )
        } else {
            return false
        }
        guard !changes.requiresDeepScan else {
            plog("↻ Native cursor requires a deep reconciliation for \(source.name)")
            return false
        }
        try Task.checkCancellation()
        try checkSourceStillEnabled(source.id, sourceStore: sourceStore)
        guard isCurrentScan(source.id, generation: generation) else {
            throw CancellationError()
        }

        let nextScanEpoch = state.scanEpoch + 1
        if changes.changedParentPaths.isEmpty && changes.deletedStableKeys.isEmpty {
            var candidateState = state
            candidateState.cursors = changes.cursors
            candidateState.index = changes.reconciledIndex ?? state.index
            candidateState.pendingDirectories = []
            candidateState.scanEpoch = nextScanEpoch
            candidateState.requiresDeepScan = false
            candidateState.lastSuccessfulSyncAt = Date()
            candidateState.identityAliases = changes.identityAliases
                ?? candidateState.identityAliases
            candidateState.rootIdentities = changes.rootIdentities
                ?? candidateState.rootIdentities
            candidateState.missingStableKeys = changes.missingStableKeys
                ?? candidateState.missingStableKeys
            candidateState.reconciliation = changes.reconciliation
            candidateState.lastTelemetry = changes.telemetry

            // The provider cursor advanced, but the committed library snapshot
            // did not change. Persisting the whole JSON library here turns a
            // no-op sync of a large catalog into an avoidable full rewrite.
            try await persistSyncState(candidateState)
            postScanMaintenance.markPending(source.id)
            // 最终提交: 用精确计数, 不吃缓存聚合的"总数相等就复用"启发式 ──
            // 并发扫描下另一个源的中间 flush 可能刚好补平总数, 源卡片就会一直
            // 停在提交前的数字。
            let acceptedCount = library.exactSongCount(forSourceID: source.id)
            sourceStore.updateLocal(source.id) {
                $0.songCount = acceptedCount
                $0.lastScannedAt = Date()
            }
            try await clearCheckpointAndWait(for: source.id)
            guard isCurrentScan(source.id, generation: generation) else {
                throw CancellationError()
            }
            scanStates[source.id] = Self.completedScanState(syncState: candidateState)
            enqueuePostScanMaintenance(
                source: source, generation: generation,
                scopeFingerprint: Self.scopeFingerprint(for: source, directories: directories),
                directories: directories, syncState: candidateState, library: library,
                sourceStore: sourceStore, sourceManager: sourceManager
            )
            publishSuccessfulScanLifecycle(
                sourceID: source.id,
                completion: .committedNoChanges
            )
            return true
        }

        let requiresCompleteListings = connector is any ResumableSnapshotMusicSourceConnector
        let retainedMissingKeys = Set(changes.reconciliation?.unresolvedStableKeys ?? [])
        let result: ConnectorScanner.IncrementalResult
        var combinedTelemetry = changes.telemetry
        let snapshotWorkCount = checkpoints[source.id]?.baiduSnapshotState.map {
            BaiduSnapshotProgressPolicy.progress(for: $0).totalCount
        } ?? max(scanStates[source.id]?.scannedCount ?? 0, 0)
        if requiresCompleteListings,
           let budgeted = connector as? any SnapshotReconciliationBudgetConnector {
            await budgeted.beginSnapshotReconciliationBudget(
                .uninterruptedReconciliation,
                consumed: changes.telemetry
            )
            do {
                publishBaiduReconciliationProgress(
                    sourceID: source.id, snapshotWorkCount: snapshotWorkCount,
                    completedDirectoryCount: 0, totalDirectoryCount: changes.changedParentPaths.count,
                    currentDirectory: scanStates[source.id]?.currentFile ?? ""
                )
                result = try await scanner.reconcileChangedDirectories(
                    changes.changedParentPaths,
                    deletedStableKeys: changes.deletedStableKeys,
                    retainedMissingKeys: retainedMissingKeys,
                    existingSongs: existingSongs,
                    existingIndex: changes.reconciledIndex ?? state.index,
                    scanEpoch: nextScanEpoch,
                    requiresCompleteListings: true
                ) { [weak self] completedCount, totalCount, currentDirectory in
                    await self?.publishBaiduReconciliationProgress(
                        sourceID: source.id, snapshotWorkCount: snapshotWorkCount,
                        completedDirectoryCount: completedCount, totalDirectoryCount: totalCount,
                        currentDirectory: currentDirectory
                    )
                }
                combinedTelemetry = await budgeted.finishSnapshotReconciliationBudget()
                    ?? combinedTelemetry
            } catch let error as BaiduSnapshotExecutionError {
                let finalTelemetry = await budgeted.finishSnapshotReconciliationBudget()
                if case .budgetExhausted = error {
                    throw BaiduSnapshotExecutionError.reconciliationRequiresDeepScan(
                        finalTelemetry ?? changes.telemetry ?? SourceSyncTelemetry(budgetExhausted: true)
                    )
                }
                throw error
            } catch is ConnectorSnapshotReconciliationError, BaiduSnapshotDiffError.duplicateStableKey {
                let finalTelemetry = await budgeted.finishSnapshotReconciliationBudget()
                throw BaiduSnapshotExecutionError.snapshotRestartRequired(
                    finalTelemetry ?? changes.telemetry ?? SourceSyncTelemetry()
                )
            } catch {
                _ = await budgeted.finishSnapshotReconciliationBudget()
                throw error
            }
        } else {
            result = try await scanner.reconcileChangedDirectories(
                changes.changedParentPaths,
                deletedStableKeys: changes.deletedStableKeys,
                retainedMissingKeys: retainedMissingKeys,
                existingSongs: existingSongs,
                existingIndex: changes.reconciledIndex ?? state.index,
                scanEpoch: nextScanEpoch,
                requiresCompleteListings: false
            )
        }
        let quickSyncPeerSeedAdoptions = await scanner.takePeerSeedAdoptions()
        if !quickSyncPeerSeedAdoptions.isEmpty { peerSeedAdoptionHandler?(quickSyncPeerSeedAdoptions) }
        var candidateState = state
        candidateState.cursors = changes.cursors
        candidateState.index = result.index
        candidateState.pendingDirectories = []
        candidateState.scanEpoch = nextScanEpoch
        candidateState.requiresDeepScan = false
        candidateState.lastSuccessfulSyncAt = Date()
        candidateState.identityAliases = changes.identityAliases
            ?? candidateState.identityAliases
        candidateState.rootIdentities = changes.rootIdentities
            ?? candidateState.rootIdentities
        candidateState.missingStableKeys = changes.missingStableKeys
            ?? candidateState.missingStableKeys
        candidateState.reconciliation = changes.reconciliation
        candidateState.lastTelemetry = combinedTelemetry

        var progressTimestamp = Date.distantPast
        publishScanProgress(
            sourceID: source.id,
            scannedCount: result.songs.count,
            addedCount: result.changedCount,
            totalCount: result.songs.count,
            currentFile: "",
            lastPublishedAt: &progressTimestamp
        )
        try await completeScan(
            sourceID: source.id,
            generation: generation,
            songs: result.songs,
            expectedScopeFingerprint: Self.scopeFingerprint(
                for: source,
                directories: directories
            ),
            expectedScopeDirectories: directories,
            library: library,
            sourceStore: sourceStore,
            scraperService: scraperService,
            sourceManager: sourceManager,
            syncState: candidateState,
            source: source
        )
        return true
    }

    struct FnMusicCatalogCommitPlan: Sendable {
        let songs: [Song]
        let enrichmentSongs: [Song]
        let authoritativeSongIDs: Set<String>
        let hasRemovals: Bool
    }

    nonisolated static func fnMusicCatalogCommitPlan(
        existing: [Song],
        candidate: [Song],
        changedSongIDs: Set<String>?,
        authoritativeSongIDs: Set<String>?,
        pruneMissingSongs: Bool
    ) -> FnMusicCatalogCommitPlan {
        let existingByID = IndexedSongSnapshot(existing)
        let authoritativeIDs = authoritativeSongIDs ?? Set(candidate.map(\.id))
        // 已分批入库的变化仍要补全; 未变化的旧行不能覆盖扫描期间刚读好的标签。
        let changed = candidate.filter {
            changedSongIDs?.contains($0.id) != false || existingByID[$0.id] == nil
        }
        return FnMusicCatalogCommitPlan(
            songs: changed.filter { existingByID[$0.id] != $0 },
            enrichmentSongs: changed,
            authoritativeSongIDs: authoritativeIDs,
            hasRemovals: pruneMissingSongs && existing.contains { !authoritativeIDs.contains($0.id) }
        )
    }

    private func completeScan(
        sourceID: String,
        generation: Int,
        songs: [Song],
        authoritativeSongIDs: Set<String>? = nil,
        pruneMissingSongs: Bool = true,
        folderRemovedSongIDs: Set<String>? = nil,
        folderTagRereadIDs: [String] = [],
        // True when the walk already published rows into the library. The
        // terminal snapshot then equals what is already stored, so the change
        // detection below would otherwise read a first scan as a no-op.
        forcesCatalogCommit: Bool = false,
        changedCatalogSongIDs: Set<String>? = nil,
        // 文件走查与目录起步走查的提交: `songs` 只有这一轮改过、还没入库的行(不是整份源快照),
        // `authoritativeSongIDs` 是剪枝用的集合, 这里是走查遇到的歌和判断有没有变化要的两样。
        fileWalk: FileWalkCommit? = nil,
        pagedCatalogExistingIDs: Set<String>? = nil,
        expectedScopeFingerprint: String? = nil,
        expectedScopeDirectories: [String] = [],
        library: MusicLibrary,
        sourceStore: SourcesStore,
        scraperService: MusicScraperService?,
        sourceManager: SourceManager? = nil,
        syncState: SourceSyncState? = nil,
        source: MusicSource? = nil
    ) async throws {
        guard isCurrentScan(sourceID, generation: generation) else {
            throw CancellationError()
        }
        let isCatalogCommit = fileWalk != nil || pagedCatalogExistingIDs != nil
        // 提交对着整座曲库算「这个源已有哪些歌、哪些要留下」:歌曲模型不在内存里时那是空的,算出来的保留集合
        // 只剩这一轮扫到的,接下来的 `addSongs` 会把这个源其余的歌剪掉。没装好就等它装好(等的这一会儿
        // 扫描可能已被取代);下面每次读整库数组之前再问一次,不在了就按取消收场,断点留着。
        if !library.isReady, Self.scanEndWaitsForTheModel(isCatalogCommit: isCatalogCommit, library: library) {
            await library.whenReady()
            guard isCurrentScan(sourceID, generation: generation) else {
                throw CancellationError()
            }
        }
        if let expectedScopeFingerprint {
            try checkSourceScope(
                sourceID: sourceID,
                directories: expectedScopeDirectories,
                scopeFingerprint: expectedScopeFingerprint,
                sourceStore: sourceStore
            )
        }
        var catalogSongs = songs
        var catalogAuthoritativeSongIDs = authoritativeSongIDs
        // 只在服务端歌单里的歌不在走查里, 整源替换时照留; 走查列出来的那些已经是曲库里的歌,
        // 不再算仅歌单, 目录没别的变化、下面不提交时也要放回歌曲列表。
        let walkedSongIDs = fileWalk?.songIDs ?? Set(songs.lazy.map(\.id))
        let trackedCollectionOnlyIDs = CollectionOnlySongStore.shared.songIDs(forSourceID: sourceID)
        if !trackedCollectionOnlyIDs.isDisjoint(with: walkedSongIDs) {
            CollectionOnlySongStore.shared.replace(
                trackedCollectionOnlyIDs.subtracting(walkedSongIDs),
                forSourceID: sourceID
            )
            library.refreshContentClassification()
        }
        let collectionOnlySongIDs = trackedCollectionOnlyIDs.subtracting(walkedSongIDs)
        let detectedCatalogChanges: Bool
        if let folderRemovedSongIDs {
            detectedCatalogChanges = !songs.isEmpty || !folderRemovedSongIDs.isEmpty
        } else if let authoritativeSongIDs, source?.type.usesPagedCatalogStaging == true {
            let existingIDs: Set<String>
            if let pagedCatalogExistingIDs {
                existingIDs = pagedCatalogExistingIDs
            } else {
                guard library.isReady else { throw CancellationError() }
                let librarySongsSnapshot = library.songs
                existingIDs = await Task.detached(priority: .utility) {
                    Set(librarySongsSnapshot.lazy.filter { $0.sourceID == sourceID }.map(\.id))
                }.value
            }
            // "Does this commit remove rows?", not "are the two sets equal?".
            // `authoritativeSongIDs` legitimately carries ids the live library
            // does not have — new songs, and the retained records of rows this
            // device removed locally — so set inequality would force a full
            // catalogue rewrite on every no-op scan.
            detectedCatalogChanges = !songs.isEmpty
                || !existingIDs.subtracting(authoritativeSongIDs).subtracting(collectionOnlySongIDs).isEmpty
        } else if pagedCatalogExistingIDs != nil {
            detectedCatalogChanges = !songs.isEmpty
        } else if let fileWalk {
            // 文件走查与目录起步走查只交改过的行与遇到的歌的 id, 没有整份快照可比: 有行要写、开始时库里的歌
            // 有要删的, 才算有变化。再看一眼这个源在库里的歌数: 和开始时不一样, 说明扫描途中别处
            // 加过或删过行, 也照有变化提交(没遇到的行在提交里剪掉), 与拿整份快照比时相同。
            if !songs.isEmpty || fileWalk.removesKnownSongs {
                detectedCatalogChanges = true
            } else if forcesCatalogCommit {
                detectedCatalogChanges = false
            } else {
                let librarySongCount = library.scanSongCount(forSourceID: sourceID)
                    .map { $0 - collectionOnlySongIDs.filter { library.storedSong(id: $0) != nil }.count }
                detectedCatalogChanges = librarySongCount != fileWalk.knownSongCount
            }
        } else if source?.type.isSubsonicFamily == true {
            guard library.isReady else { throw CancellationError() }
            let existingSongs = library.songs.filter { $0.sourceID == sourceID }
            let prepared = await Task.detached(priority: .utility) {
                let merged = ServerSongCatalogMergePolicy.mergedSnapshot(
                    existing: existingSongs,
                    candidate: songs
                )
                return (
                    merged,
                    SourceCatalogSnapshotPolicy.hasChanges(
                        existing: existingSongs,
                        candidate: merged
                    )
                )
            }.value
            catalogSongs = prepared.0
            detectedCatalogChanges = prepared.1
        } else if source?.type == .fnMusic {
            guard library.isReady else { throw CancellationError() }
            let existingSongs = library.songs.filter {
                $0.sourceID == sourceID && !collectionOnlySongIDs.contains($0.id)
            }
            let plan = await Task.detached(priority: .utility) {
                Self.fnMusicCatalogCommitPlan(
                    existing: existingSongs,
                    candidate: songs,
                    changedSongIDs: changedCatalogSongIDs,
                    authoritativeSongIDs: authoritativeSongIDs,
                    pruneMissingSongs: pruneMissingSongs
                )
            }.value
            catalogSongs = plan.songs
            catalogAuthoritativeSongIDs = plan.authoritativeSongIDs
            detectedCatalogChanges = !plan.songs.isEmpty || plan.hasRemovals
            plog("source=\(LogRedactionPolicy.digest(sourceID)) FN catalog commit walked=\(songs.count) changed=\(plan.enrichmentSongs.count) upserts=\(plan.songs.count) prune=\(pruneMissingSongs) removals=\(plan.hasRemovals)")
        } else if let source, !source.type.isServerLibrary, source.type != .upnp {
            // Unchanged file trees only need their sync/checkpoint state updated.
            // Republishing the full catalogue repeats library-wide indexing and
            // enrichment, especially when several sources finish together.
            guard library.isReady else { throw CancellationError() }
            let librarySongs = library.songs
            detectedCatalogChanges = await Task.detached(priority: .utility) {
                SourceCatalogSnapshotPolicy.hasChanges(
                    existing: librarySongs.filter { $0.sourceID == sourceID },
                    candidate: songs
                )
            }.value
        } else {
            detectedCatalogChanges = true
        }
        let commitsCatalogSnapshot = detectedCatalogChanges || forcesCatalogCommit
        try Task.checkCancellation()
        guard isCurrentScan(sourceID, generation: generation) else {
            throw CancellationError()
        }
        if let expectedScopeFingerprint {
            try checkSourceScope(
                sourceID: sourceID,
                directories: expectedScopeDirectories,
                scopeFingerprint: expectedScopeFingerprint,
                sourceStore: sourceStore
            )
        }

        // 整源提交的逐首派生字段先在后台算好(模型在内存里、要和服务端已有行合并的照原路), 扫完
        // 一个上万首的源时主线程上只剩合并与剪枝。
        var preparedCatalog: MusicLibrary.PreparedIncomingSongs?
        if commitsCatalogSnapshot, source?.type.isSubsonicFamily != true || (!library.isReady && isCatalogCommit) {
            preparedCatalog = await library.prepareIncomingSongsOffMain(catalogSongs)
            try Task.checkCancellation()
            guard isCurrentScan(sourceID, generation: generation) else {
                throw CancellationError()
            }
            if let expectedScopeFingerprint {
                try checkSourceScope(
                    sourceID: sourceID,
                    directories: expectedScopeDirectories,
                    scopeFingerprint: expectedScopeFingerprint,
                    sourceStore: sourceStore
                )
            }
        }
        let previousFolderMemberships: [String: [String]]
        if let source {
            previousFolderMemberships = library.folderPlaylistBindings(for: source)
                .reduce(into: [:]) { result, entry in
                    result[entry.key] = library.rawSongIDs(forPlaylist: entry.key)
                }
        } else {
            previousFolderMemberships = [:]
        }
        if let removedIDs = folderRemovedSongIDs, !removedIDs.isEmpty {
            guard library.isReady else { throw CancellationError() }
            var keep = Set(library.songs.lazy.filter { $0.sourceID == sourceID }.map(\.id))
            keep.formUnion(library.locallyRemovedEntries(forSourceID: sourceID).map { $0.song.id })
            keep.formUnion(walkedSongIDs)
            keep.subtract(removedIDs)
            catalogAuthoritativeSongIDs = keep
        }
        // 没给权威集合时剪枝按这次交上来的歌算, 仅歌单的行要并进去才留得下。
        let prunedAgainstIDs: Set<String>? = pruneMissingSongs && !collectionOnlySongIDs.isEmpty
            ? (catalogAuthoritativeSongIDs ?? Set(catalogSongs.map(\.id))).union(collectionOnlySongIDs)
            : catalogAuthoritativeSongIDs
        if let preparedCatalog, try await committedScanWithoutTheModel(
            preparedCatalog, sourceID: sourceID, generation: generation, catalogCommit: isCatalogCommit,
            prunes: pruneMissingSongs, keeping: prunedAgainstIDs,
            mergeServerCatalogRows: source?.type.isSubsonicFamily == true,
            scope: (expectedScopeFingerprint, expectedScopeDirectories), library: library, sourceStore: sourceStore
        ) {
        } else if let preparedCatalog, source?.type.isSubsonicFamily != true {
            library.addSongs(
                preparedCatalog,
                affectedSourceIDs: Set([sourceID]),
                notifyRemovals: true,
                pruneMissingSongs: pruneMissingSongs,
                authoritativeIncomingIDs: prunedAgainstIDs,
                mergeServerCatalogRows: false,
                indexMaintenance: .immediate
            )
        } else if commitsCatalogSnapshot {
            library.addSongs(
                catalogSongs,
                affectedSourceIDs: Set([sourceID]),
                pruneMissingSongs: pruneMissingSongs,
                authoritativeIncomingIDs: prunedAgainstIDs,
                mergeServerCatalogRows: source?.type.isSubsonicFamily == true
            )
        }
        // A previous attempt may have updated live memory but failed both its
        // incremental song-store write and full recovery. Its retry can now be
        // a catalogue no-op, yet must still flush the pending durable state
        // before the checkpoint is cleared.
        guard case .success = await library.persistIncrementalWithoutWaitingForTheModel() else {
            throw SourceError.connectionFailed("Unable to persist the music library")
        }
        library.finishScanIngest()
        try checkScanCommitFence(
            sourceID: sourceID,
            generation: generation,
            expectedScopeFingerprint: expectedScopeFingerprint,
            expectedScopeDirectories: expectedScopeDirectories,
            sourceStore: sourceStore
        )
        if let syncState {
            try await persistSyncState(syncState)
        }
        var rereadSummary: String?
        if !folderTagRereadIDs.isEmpty, let folderTagRereadHandler {
            try checkScanCommitFence(
                sourceID: sourceID, generation: generation, expectedScopeFingerprint: expectedScopeFingerprint,
                expectedScopeDirectories: expectedScopeDirectories, sourceStore: sourceStore
            )
            var lastUpdate = Date.distantPast
            let result = await folderTagRereadHandler(folderTagRereadIDs, sourceID) { progress in
                guard self.isCurrentScan(sourceID, generation: generation) else { return }
                self.publishScanProgress(
                    sourceID: sourceID, scannedCount: progress.processed, addedCount: nil, totalCount: progress.total,
                    currentFile: String(localized: "reread_song_tags_in_progress"), lastPublishedAt: &lastUpdate
                )
            }
            if result.isCancelled { throw CancellationError() }
            if result.failed > 0 || result.skipped > 0 {
                rereadSummary = String(format: String(localized: "metadata_status_reread_result_format"),
                                       result.completed, result.failed, result.skipped)
            }
        }
        try checkScanCommitFence(
            sourceID: sourceID,
            generation: generation,
            expectedScopeFingerprint: expectedScopeFingerprint,
            expectedScopeDirectories: expectedScopeDirectories,
            sourceStore: sourceStore
        )
        // Use the post-tombstone count from the library, not the raw scan
        // count — otherwise a deleted-then-rescanned song shows as still
        // present in the source card while the library actually filters it.
        // 最终提交要精确值: 缓存聚合只在"总数相等"时才被认为是新的, 并发扫描
        // 下这个条件可能被另一个源的中间 flush 偶然满足。仅歌单的行不算源里的歌。
        let acceptedCount = (library.scanSongCount(forSourceID: sourceID) ?? (library.isReady ? library.songCountsBySourceID()[sourceID] : nil) ?? 0)
            - collectionOnlySongIDs.filter { library.storedSong(id: $0) != nil }.count
        sourceStore.updateLocal(sourceID) {
            $0.songCount = acceptedCount
            $0.lastScannedAt = Date()
        }
        postScanMaintenance.markPending(sourceID)
        // 注意: 这里不做整库 prewarm。之前会一首歌拉 1MB head + 256KB tail,
        // 818 首 ~ 1GB 后台流量, 大部分歌用户根本不会听。删掉, 让 prewarm
        // 走「按需」路径: AudioPlayerService.play 时调 cacheInBackground
        // 给当前曲做 prewarm, 启动 task 给 currentSong + 队列做 prewarm。
        // Wipe both checkpoint and live state. The source card now reads
        // `lastScannedAt` for the "scanned X songs" line; without clearing
        // scanStates, `canResume` would read true forever (totalCount is
        // always 0 since we removed Phase 1 counting) and the UI would
        // show "click to resume scan" on a finished source.
        if folderRemovedSongIDs == nil { try await clearCheckpointAndWait(for: sourceID) }
        try checkScanCommitFence(
            sourceID: sourceID,
            generation: generation,
            expectedScopeFingerprint: expectedScopeFingerprint,
            expectedScopeDirectories: expectedScopeDirectories,
            sourceStore: sourceStore
        )
        scanStates[sourceID] = checkpoints[sourceID].map(Self.pendingScanState)
            ?? Self.completedScanState(syncState: syncState)
        if let rereadSummary {
            var state = scanStates[sourceID] ?? ScanState()
            state.reconciliationMessage = rereadSummary
            scanStates[sourceID] = state
        }
        if let pending = localImportScanRevisions[sourceID], pending.generation == generation {
            LocalImportService.clearPendingScan(ifRevisionMatches: pending.revision)
        }

        if let source {
            enqueuePostScanMaintenance(
                source: source, generation: generation,
                scopeFingerprint: expectedScopeFingerprint, directories: expectedScopeDirectories,
                syncState: syncState, library: library, sourceStore: sourceStore,
                sourceManager: sourceManager,
                refreshFolderPlaylists: pruneMissingSongs || folderRemovedSongIDs != nil,
                previousMemberships: previousFolderMemberships
            )
        }
        publishSuccessfulScanLifecycle(
            sourceID: sourceID,
            completion: commitsCatalogSnapshot ? .committedSnapshot : .committedNoChanges
        )
    }

    // MARK: - Helpers

    private func publishSuccessfulScanLifecycle(
        sourceID: String,
        completion: SourceScanLifecycleCompletion
    ) {
        guard SourceScanLifecyclePolicy.shouldNotifySuccessfulScan(
            for: completion
        ) else { return }
        successfulSourceScanHandler?(sourceID, completion)
    }

    private func publishBaiduReconciliationProgress(
        sourceID: String,
        snapshotWorkCount: Int,
        completedDirectoryCount: Int,
        totalDirectoryCount: Int,
        currentDirectory: String
    ) {
        let isFinalFrame = completedDirectoryCount >= totalDirectoryCount
        guard allowsProgressFrame(for: sourceID, isFinal: isFinalFrame) else { return }
        var state = scanStates[sourceID] ?? ScanState(isScanning: true)
        state.isScanning = true
        state.scannedCount = snapshotWorkCount + completedDirectoryCount
        state.totalCount = snapshotWorkCount + totalDirectoryCount
        state.currentFile = currentDirectory
        state.hasPendingWork = true
        state.failureMessage = nil
        state.reconciliationMessage = nil
        scanStates[sourceID] = state
    }

    private func publishScanProgress(
        sourceID: String,
        scannedCount: Int,
        addedCount: Int?,
        totalCount: Int,
        currentFile: String,
        lastPublishedAt: inout Date
    ) {
        let now = Date()
        guard now.timeIntervalSince(lastPublishedAt) >= currentProgressPublishInterval else {
            return
        }
        var state = scanStates[sourceID] ?? ScanState(isScanning: true)
        state.isScanning = true
        state.scannedCount = scannedCount
        if let addedCount {
            state.addedCount = addedCount
        }
        state.totalCount = totalCount
        state.currentFile = currentFile
        state.failureMessage = nil
        state.reconciliationMessage = nil
        // One dictionary write produces one observation change instead of
        // publishing each ScanState field independently.
        scanStates[sourceID] = state
        lastPublishedAt = now
        updateContinuedProcessingProgress(
            for: sourceID,
            scannedCount: scannedCount,
            totalCount: totalCount
        )
    }

    private func recordScanFailure(
        sourceID: String,
        message: String,
        error: Error? = nil,
        scannedCount: Int? = nil,
        totalCount: Int? = nil
    ) {
        if !activeFolderScans.contains(sourceID), let checkpoint = checkpoints[sourceID] {
            checkpoints[sourceID] = checkpoint.recordingAutomaticResumeFailure()
            persistCheckpoints(force: true)
        }
        var state = scanStates[sourceID] ?? ScanState()
        state.isScanning = false
        // 自动扫描(启动续扫、目录维护、后台唤醒)碰上连不上、限流这类过一会儿自己会好的
        // 问题，不在源卡片上挂红框：下一次自动扫描照常重来，用户此刻也做不了什么。
        // 用户自己点的扫描、登录失效这类要人处理的失败照旧显示。
        if !userInitiatedScanSourceIDs.contains(sourceID),
           let error, SourceManager.isTransientScanFailure(error) {
            plog("⏸ Automatic scan of \(sourceID) stopped on a transient failure; not surfacing it: \(error.localizedDescription)")
            state.failureMessage = nil
        } else {
            state.failureMessage = message
        }
        state.reconciliationMessage = nil
        state.hasPendingWork = checkpoints[sourceID] != nil
        if let scannedCount {
            state.scannedCount = scannedCount
        }
        if let totalCount {
            state.totalCount = totalCount
        }
        scanStates[sourceID] = state
    }

    private func recordScanInterruption(
        sourceID: String,
        scannedCount: Int? = nil,
        totalCount: Int? = nil
    ) {
        var state = scanStates[sourceID] ?? ScanState()
        state.isScanning = false
        state.failureMessage = nil
        state.hasPendingWork = checkpoints[sourceID] != nil
        if let scannedCount {
            state.scannedCount = scannedCount
        }
        if let totalCount {
            state.totalCount = totalCount
        }
        scanStates[sourceID] = state
    }

    private func loadCheckpoints(_ decoded: [String: ScanCheckpoint]) {
        checkpoints = decoded
        for (sourceID, checkpoint) in decoded {
            scanStates[sourceID] = Self.pendingScanState(checkpoint)
        }
    }

    private static func pendingScanState(_ checkpoint: ScanCheckpoint) -> ScanState {
        let snapshotProgress = checkpoint.baiduSnapshotState.map { BaiduSnapshotProgressPolicy.progress(for: $0) }
        return ScanState(
            isScanning: false, currentFile: checkpoint.currentFile,
            scannedCount: snapshotProgress?.completedCount ?? checkpoint.scannedSongCount ?? checkpoint.songs.count,
            totalCount: snapshotProgress?.totalCount ?? checkpoint.totalCount, hasPendingWork: true
        )
    }

    func resumePostScanMaintenance(
        sourceManager: SourceManager, library: MusicLibrary,
        sourceStore: SourcesStore, scraperService: MusicScraperService
    ) {
        for sourceID in postScanMaintenance.pendingSourceIDs {
            guard let source = sourceStore.source(id: sourceID), !source.isDeleted else {
                postScanMaintenance.discard(sourceID: sourceID)
                continue
            }
            guard source.isEnabled, activeTasks[sourceID] == nil,
                  checkpoints[sourceID] == nil else { continue }
            let directories = normalizedDirectories(source.scannedDirectories)
            enqueuePostScanMaintenance(
                source: source, generation: scanGenerations[sourceID] ?? 0,
                scopeFingerprint: Self.scopeFingerprint(for: source, directories: directories),
                directories: directories, syncState: syncStates[sourceID], library: library,
                sourceStore: sourceStore, sourceManager: sourceManager
            )
        }
    }

    private func enqueuePostScanMaintenance(
        source: MusicSource, generation: Int, scopeFingerprint: String?, directories: [String],
        syncState: SourceSyncState?, library: MusicLibrary, sourceStore: SourcesStore,
        sourceManager: SourceManager?,
        refreshFolderPlaylists: Bool = true,
        previousMemberships: [String: [String]] = [:]
    ) {
        // Restored jobs have no active scan, but still use the same generation fence.
        if scanGenerations[source.id] == nil { scanGenerations[source.id] = generation }
        // The first scoped scan owns only its subtree. Album artwork and drive folder playlists
        // replace source-wide snapshots, so they need a complete provider hierarchy.
        let committedState = syncState.flatMap { $0.requiresDeepScan && $0.lastFullScanAt == nil ? nil : $0 }
        postScanMaintenance.enqueue(sourceID: source.id) { [weak self] in
            guard let self, let ticket = self.postScanMaintenance.operationToken(for: source.id) else { throw CancellationError() }
            // S7g: 文件夹歌单与服务端镜像都从曲库目录作答(单步答不了时各自按需占模型);这里只在歌手图目录真有变化时占模型。
            let modelHold = await self.postScanMaintenanceHold(library, source: source, syncState: committedState)
            defer { modelHold?.end() }
            let fence: ServerMirrorApplyFence = {
                guard self.postScanMaintenance.operationToken(for: source.id) == ticket,
                      let current = sourceStore.source(id: source.id), current.isEnabled, !current.isDeleted else { return false }
                return (try? self.checkScanCommitFence(
                    sourceID: source.id, generation: generation,
                    expectedScopeFingerprint: scopeFingerprint, expectedScopeDirectories: directories,
                    sourceStore: sourceStore
                )) != nil
            }
            guard fence() else { throw CancellationError() }
            if let syncState = committedState {
                let catalog = await Task.detached(priority: .utility) {
                    let built = SourceArtistArtworkCatalog(sourceID: source.id, index: syncState.index)
                    // 这是整源替换。整份索引里一张歌手图候选都没有时(服务器源的层级里只有歌名,
                    // 永远如此)引用必然为空, 每首歌的上级目录表用不上: 存一份空的,
                    // 45 万首时省下约 40MB 常驻。
                    return built.candidatesByDirectory.isEmpty
                        ? SourceArtistArtworkCatalog(sourceID: source.id, index: SourceSyncIndex())
                        : built
                }.value
                guard fence() else { throw CancellationError() }
                if modelHold != nil, Self.artistArtworkCatalogNeedsUpdate(
                    current: library.automaticArtistArtworkCatalogsBySource[source.id], next: catalog
                ) {
                    await library.updateAutomaticArtistArtworkCatalogOffMain(catalog, applyFence: fence)
                }
            }
            guard fence() else { throw CancellationError() }
            if refreshFolderPlaylists {
                try await self.refreshFolderPlaylistsForCommittedScan(
                    source: source, generation: generation, scopeFingerprint: scopeFingerprint,
                    directories: directories, syncState: committedState, library: library,
                    sourceStore: sourceStore, previousMemberships: previousMemberships
                )
            }
            if source.type.isServerLibrary, let sourceManager {
                let mirrorModel = ServerMirrorSongModelAccess(library: library)
                defer { mirrorModel.end() }
                await ServerPlaylistSyncService.sync(
                    source: source, sourceManager: sourceManager, library: library, applyFence: fence, songModel: mirrorModel
                )
                guard fence() else { throw CancellationError() }
                await self.serverFavoriteSyncHandler?(source, fence)
                guard fence() else { throw CancellationError() }
                await self.serverRadioSyncHandler?(source, fence)
            }
            guard fence() else { throw CancellationError() }
        }
    }

    private func refreshFolderPlaylistsForCommittedScan(
        source: MusicSource,
        generation: Int,
        scopeFingerprint: String?,
        directories: [String],
        syncState: SourceSyncState?,
        library: MusicLibrary,
        sourceStore: SourcesStore,
        previousMemberships: [String: [String]] = [:]
    ) async throws {
        guard syncState?.reconciliation == nil else { return }
        let bindings = library.folderPlaylistBindings(for: source)
        guard !bindings.isEmpty else { return }
        let committedIndex = syncState?.index
        let memberships: [String: [String]]
        // 目录跟上这次提交后在目录上建这个源的文件夹索引;跟不上、读失败才先占模型再按整库歌曲数组建。
        if let reader = await library.catalogReaderCaughtUp(),
           let fromCatalog = try? await reader.folderPlaylistMemberships(
               bindings: bindings, source: source, syncIndex: committedIndex
           ) {
            memberships = fromCatalog
        } else {
            try Task.checkCancellation()
            let fallbackHold: MusicLibrary.SongModelHold? = library.isReady ? nil : await library.holdSongModel(.scan)
            defer { fallbackHold?.end() }
            guard library.isReady else { return }
            let committedSongs = library.songs
            let task = Task.detached(priority: .utility) {
                FolderPlaylistMembershipPolicy.memberships(
                    bindings: bindings, source: source,
                    songs: committedSongs, syncIndex: committedIndex
                )
            }
            memberships = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }
        try Task.checkCancellation()
        try checkScanCommitFence(
            sourceID: source.id, generation: generation,
            expectedScopeFingerprint: scopeFingerprint, expectedScopeDirectories: directories,
            sourceStore: sourceStore
        )
        guard !memberships.isEmpty else { return }
        library.applyFolderPlaylistMemberships(
            memberships, expectedBindings: bindings, previousMemberships: previousMemberships
        )
        // Membership is stored in the playlist snapshot, not the incremental
        // song database. Its generation check also retries a prior failed write
        // without rewriting an already durable, unchanged snapshot.
        guard case .success = await library.persistNowAndWait() else {
            throw SourceError.connectionFailed("Unable to persist folder playlists")
        }
        try checkScanCommitFence(
            sourceID: source.id, generation: generation,
            expectedScopeFingerprint: scopeFingerprint, expectedScopeDirectories: directories,
            sourceStore: sourceStore
        )
    }

    private func applySyncStates(_ decoded: [String: SourceSyncState]) {
        syncStates = decoded
        for (sourceID, state) in decoded
        where state.reconciliation != nil && scanStates[sourceID] == nil {
            scanStates[sourceID] = Self.completedScanState(syncState: state)
        }
    }

    private static func completedScanState(
        syncState: SourceSyncState?
    ) -> ScanState? {
        guard let syncState, let reconciliation = syncState.reconciliation else { return nil }
        let message: String
        switch reconciliation.kind {
        case .baiduIdentityAndDeletionConfirmation:
            // 百度快照的两次确认自己会在下一轮刷新里收尾，用户不必做什么，也不影响
            // 播放和浏览，不在源卡片上挂提示。
            return nil
        case .pickedFilesRemovalConfirmation:
            let count = reconciliation.unresolvedStableKeys.count
            guard count > 0 else { return nil }
            return ScanState(
                isScanning: false,
                reconciliationMessage: String(format: String(localized: "gdrive_removal_pending_format"), count),
                pickedFilesRemovalCount: count
            )
        case .pickedFilesRemovalKept, .pickedFilesRemovalConfirmed:
            // 用户已经选过:保留的不再提示;确认移除的等下一次完整扫描收尾。
            return nil
        case .serverCatalogMassDisappearance:
            // 说清还要再完整扫描几次、在哪里改成不保留（#155）。只有服务端目录的走查
            // 记目录标记，也只有它有「服务端删掉的歌」那个设置；SMB 这类目录走查换一句。
            message = String(
                format: syncState.catalogSyncMarker == nil
                    ? String(localized: "scan_prune_held_format")
                    : String(localized: "catalog_prune_held_format"),
                reconciliation.unresolvedStableKeys.count,
                ServerCatalogDeletionConfirmationPolicy.remainingMassDisappearanceWitnesses(
                    unresolvedSongIDs: reconciliation.unresolvedStableKeys,
                    missingCounts: syncState.missingCatalogSongIDs
                )
            )
        }
        return ScanState(isScanning: false, reconciliationMessage: message)
    }

    func persistSyncState(_ state: SourceSyncState) async throws {
        let sourceID = state.sourceID
        let mutationEpoch = syncStateMutationEpochs[sourceID, default: 0]
        guard let receipt = try await syncStateStore.upsert(
            state,
            expectedMutationEpoch: mutationEpoch
        ) else {
            throw CancellationError()
        }
        guard syncStateMutationEpochs[sourceID, default: 0] == mutationEpoch,
              receipt.sourceRevision > syncStateAppliedRevisions[sourceID, default: 0] else {
            throw CancellationError()
        }
        // 落盘后存储换成映射文件的那份(内容相同):常驻的已提交索引不占堆,
        // 扫描手里那份随扫描结束放掉。
        var state = state
        if let committedIndex = receipt.committedIndex {
            state.index = committedIndex
        }

        let previousState = syncStates[sourceID]
        let changesFolderHierarchy = previousState == nil
            || previousState?.scopeFingerprint != state.scopeFingerprint
            || previousState?.identityScopeFingerprint != state.identityScopeFingerprint
            || previousState.map { Self.committedIndexChanged(from: $0.index, to: state.index) } == true
            || previousState?.identityAliases != state.identityAliases
            || previousState?.rootIdentities != state.rootIdentities
            || previousState?.reconciliation != state.reconciliation
        syncStateAppliedRevisions[sourceID] = receipt.sourceRevision
        syncStates[sourceID] = state
        if changesFolderHierarchy {
            advanceFolderHierarchyRevision()
        }
    }

    /// 提交前后的索引是不是变了,不在主线程上逐行比两份映射的文件(冷页会读盘)。
    /// 映射的索引只来自启动时读的文件和提交后换上的新文件:存储层只有在索引内容变了的时候
    /// 才写新文件、换新映射,内容没变时回执给的就是原来那一份(同一块存储)。所以两边都是映射的
    /// 时候,是不是同一块存储就说明了变没变;有一边在堆上(映射失败、旧格式、旧整份 JSON)时
    /// 才逐行比,那时数据本来就在内存里。
    private nonisolated static func committedIndexChanged(from previous: SourceSyncIndex, to next: SourceSyncIndex) -> Bool {
        if previous.isIdentical(to: next) { return false }
        if previous.isMemoryMapped, next.isMemoryMapped { return true }
        return previous != next
    }

    private func advanceFolderHierarchyRevision() {
        folderHierarchyRevision &+= 1
        folderHierarchyChangeHandler?()
    }

    private func persistBaiduSnapshotProgress(
        sourceID: String,
        generation: Int,
        effectiveDirectories: [String],
        resumeState: BaiduSnapshotResumeState,
        telemetry: SourceSyncTelemetry
    ) {
        guard isCurrentScan(sourceID, generation: generation) else { return }
        guard var checkpoint = checkpoints[sourceID] else { return }
        checkpoint.phase = .scanning
        checkpoint.currentFile = resumeState.pendingDirectories.last ?? ""
        checkpoint.updatedAt = Date()
        checkpoint.resolvedDirectories = effectiveDirectories
        checkpoint.baiduSnapshotState = resumeState
        checkpoint.baiduTelemetry = telemetry
        checkpoint = checkpoint.clearingAutomaticResumeFailure()
        let progress = BaiduSnapshotProgressPolicy.progress(for: resumeState)
        checkpoint.totalCount = progress.totalCount
        checkpoints[sourceID] = checkpoint

        var scanState = scanStates[sourceID] ?? ScanState(isScanning: true)
        scanState.isScanning = true
        scanState.currentFile = checkpoint.currentFile
        scanState.scannedCount = progress.completedCount
        scanState.totalCount = progress.totalCount
        scanState.hasPendingWork = true
        scanState.failureMessage = nil
        scanStates[sourceID] = scanState
        persistCheckpoints(force: Task.isCancelled)
    }

    private func persistCheckpoint(
        sourceID: String,
        directories: [String],
        songs: [Song],
        scannedSongCount: Int? = nil,
        totalCount: Int,
        currentFile: String,
        directoryState: SourceScanResumeState? = nil,
        baselineCursors: [String: String]? = nil,
        resolvedDirectories: [String]? = nil,
        subsonicCatalogState: SubsonicCatalogResumeState? = nil
    ) {
        let existing = checkpoints[sourceID]
        checkpoints[sourceID] = ScanCheckpoint(
            phase: .scanning,
            intent: existing?.intent ?? .fullScan,
            directories: normalizedDirectories(directories),
            songs: songs,
            scannedSongCount: scannedSongCount ?? existing?.scannedSongCount,
            totalCount: totalCount,
            currentFile: currentFile,
            updatedAt: Date(),
            scopeFingerprint: existing?.scopeFingerprint,
            resolvedDirectories: resolvedDirectories ?? existing?.resolvedDirectories,
            directoryState: directoryState ?? existing?.directoryState,
            baselineCursors: baselineCursors ?? existing?.baselineCursors,
            baiduSnapshotState: existing?.baiduSnapshotState,
            baiduTelemetry: existing?.baiduTelemetry,
            subsonicCatalogState: subsonicCatalogState ?? existing?.subsonicCatalogState,
            automaticResumeFailureCount: 0,
            automaticResumeAfter: nil
        )
        persistCheckpoints(force: subsonicCatalogState != nil)
    }

    @discardableResult
    private func persistCheckpoints(force: Bool = false) -> Task<Bool, Never>? {
        let now = Date()
        let interval = ScanCheckpointPersistencePolicy.interval(
            encodedByteCount: lastCheckpointEncodedByteCount,
            maximumInterval: Self.maximumCheckpointPersistenceInterval
        )
        guard force
                || (inFlightCheckpointWrites == 0
                    && now.timeIntervalSince(lastCheckpointPersistenceAt) >= interval) else { return nil }
        lastCheckpointPersistenceAt = now
        let snapshot = checkpoints
        let store = checkpointStore
        let previous = checkpointWriteTask
        inFlightCheckpointWrites += 1
        let writeTask = Task.detached(priority: .utility) { [weak self] in
            _ = await previous?.value
            let succeeded: Bool
            do {
                let byteCount = try await store.replace(with: snapshot)
                if byteCount > 0 {
                    await self?.recordCheckpointPersistence(encodedByteCount: byteCount)
                }
                succeeded = true
            } catch {
                plog("⛔ Scan checkpoint persistence failed: \(error.localizedDescription)")
                succeeded = false
            }
            await self?.finishCheckpointWrite()
            return succeeded
        }
        checkpointWriteTask = writeTask
        return writeTask
    }

    private func recordCheckpointPersistence(encodedByteCount: Int) {
        lastCheckpointEncodedByteCount = encodedByteCount
    }

    private func finishCheckpointWrite() {
        inFlightCheckpointWrites -= 1
    }

    private func waitForCheckpointPersistence(force: Bool = true) async throws {
        guard let writeTask = persistCheckpoints(force: force) else { return }
        guard await writeTask.value else {
            throw SourceError.connectionFailed("Unable to persist scan checkpoint")
        }
    }

    private func clearCheckpointAndWait(for sourceID: String) async throws {
        let previous = checkpoints[sourceID]
        checkpoints[sourceID] = nil
        do {
            try await waitForCheckpointPersistence()
        } catch {
            if checkpoints[sourceID] == nil, let previous {
                checkpoints[sourceID] = previous
                // Cancellation may have observed the temporarily empty
                // checkpoint while its removal was being persisted.
                scanStates[sourceID]?.hasPendingWork = true
            }
            throw error
        }
    }

    private func promoteCheckpointToFullScanAndWait(for sourceID: String) async throws {
        guard let previous = checkpoints[sourceID] else { return }
        let promoted = previous.promotedToFullScan()
        guard promoted != previous else { return }
        checkpoints[sourceID] = promoted
        do {
            try await waitForCheckpointPersistence()
        } catch {
            if checkpoints[sourceID] == promoted {
                checkpoints[sourceID] = previous
            }
            throw error
        }
    }

    private func persistBaselineCursorsAndWait(
        _ baselineCursors: [String: String],
        sourceID: String
    ) async throws {
        guard var updated = checkpoints[sourceID],
              updated.baselineCursors != baselineCursors else { return }
        let previous = updated
        updated.baselineCursors = baselineCursors
        updated.updatedAt = Date()
        updated = updated.clearingAutomaticResumeFailure()
        checkpoints[sourceID] = updated
        do {
            try await waitForCheckpointPersistence()
        } catch {
            if checkpoints[sourceID] == updated {
                checkpoints[sourceID] = previous
            }
            throw error
        }
    }

    private func beginBackgroundTask(for sourceID: String) {
        #if os(iOS)
        endBackgroundTask(for: sourceID)
        // Background audio already keeps the process eligible to run. Taking a
        // finite UIKit assertion here would only let its ~30 s expiration
        // cancel a scan the playback profile is deliberately keeping alive.
        // `setBackgroundPlaybackActive(false)` re-acquires it when playback
        // stops while the app is still backgrounded.
        guard currentExecutionProfile != .backgroundPlayback else { return }
        // 系统授予的 continued processing 时间同样不需要这条断言, 拿着它只会
        // 让 ~30 秒的到期回调把一次系统还允许继续的扫描取消掉。
        guard !hasContinuedProcessingTime(for: sourceID) else { return }
        backgroundTaskIDs[sourceID] = UIApplication.shared.beginBackgroundTask(withName: "scan-\(sourceID)") { [weak self] in
            // UIKit invokes the handler on the main thread. Ending the assertion
            // synchronously keeps the release inside the expiration grace period
            // even when the main actor queue is backed up by other work.
            MainActor.assumeIsolated {
                self?.cancelScan(for: sourceID)
            }
        }
        #endif
    }

    private func endBackgroundTask(for sourceID: String) {
        #if os(iOS)
        guard let taskID = backgroundTaskIDs.removeValue(forKey: sourceID),
              taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
        #endif
    }

    private func normalizedDirectories(_ directories: [String]) -> [String] {
        if let normalized = normalizedDirectoryMemo[directories] { return normalized }
        let normalized = SynologyScanner.deduplicateDirectories(directories).sorted()
        if normalizedDirectoryMemo.count >= 64 { normalizedDirectoryMemo.removeAll(keepingCapacity: true) }
        normalizedDirectoryMemo[directories] = normalized
        return normalized
    }

    /// 续扫播种时 checkpoint 行与资料库行的取舍。checkpoint 行是这次扫描刚
    /// 走到的真相, 所以只要定位用的三个字段 (相对路径、文件大小、provider
    /// revision) 有一个对不上, 就立刻用 checkpoint 行纠正资料库, 而不是等
    /// 首次增量 flush —— 首次 flush 之前失败的续扫会把旧值一直留着,
    /// MetadataBackfill 的 isStillReadable / backfillResultForApply 正是拿这
    /// 三个字段判断结果还属不属于同一个文件。其余字段相同的行一律跳过,
    /// 续扫仍然不会做 O(资料库) 的全量回灌。
    nonisolated static func resumeSeedNeedsUpdate(
        checkpointRow: Song,
        libraryRow: Song
    ) -> Bool {
        checkpointRow.filePath != libraryRow.filePath
            || checkpointRow.fileSize != libraryRow.fileSize
            || checkpointRow.revision != libraryRow.revision
    }

    nonisolated static func scopeFingerprint(
        for source: MusicSource,
        directories: [String]
    ) -> String {
        let securityRevision = MusicSourceSecurityRevision.revision(for: source.id)
        // 扫描循环每处理一次进度要核两遍; 输入没变就用上一次的结果。
        if let cached = scopeFingerprintMemo.withLock({ $0[source.id] }),
           cached.securityRevision == securityRevision,
           cached.directories == directories,
           cached.source == source {
            return cached.fingerprint
        }
        let identity = MusicSourceScopeFingerprint.make(
            for: source,
            directories: directories
        )
        // SourcesStore persists ISO-8601 timestamps at whole-second precision.
        // Canonicalize to that same representation so a cold launch does not
        // discard a valid checkpoint solely because Date lost sub-seconds.
        let sourceRevision = Int64(source.modifiedAt.timeIntervalSince1970.rounded(.down))
        // Keep the previously persisted fingerprint representation stable while
        // avoiding Optional's debug interpolation, which is not a data format.
        let securityRevisionComponent = securityRevision
            .map { "Optional(\($0))" }
            ?? "nil"
        let digest = SHA256.hash(
            data: Data("\(identity)\u{1E}\(sourceRevision)\u{1E}\(securityRevisionComponent)".utf8)
        )
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()
        scopeFingerprintMemo.withLock {
            if $0.count >= 64 { $0.removeAll(keepingCapacity: true) }
            $0[source.id] = ScopeFingerprintMemoEntry(
                source: source,
                directories: directories,
                securityRevision: securityRevision,
                fingerprint: fingerprint
            )
        }
        return fingerprint
    }

    private struct ScopeFingerprintMemoEntry: Sendable {
        let source: MusicSource
        let directories: [String]
        let securityRevision: UInt64?
        let fingerprint: String
    }

    nonisolated static func shouldDeferAutomaticServerCatalogWork(
        context: BaiduSnapshotExecutionContext,
        resourcesAllowWork: Bool
    ) -> Bool {
        context != .userInitiatedForeground && !resourcesAllowWork
    }

    nonisolated static func requiresAutomaticServerCatalogResourceGate(
        _ sourceType: MusicSourceType
    ) -> Bool {
        sourceType.isServerLibrary || sourceType == .upnp || sourceType == .synology
    }

    func checkSourceScope(
        sourceID: String,
        directories: [String],
        scopeFingerprint: String,
        sourceStore: SourcesStore
    ) throws {
        guard let currentSource = sourceStore.source(id: sourceID),
              currentSource.isEnabled,
              !currentSource.isDeleted,
              Self.scopeFingerprint(
                for: currentSource,
                directories: normalizedDirectories(directories)
              ) == scopeFingerprint else {
            throw CancellationError()
        }
    }

    private func checkScanCommitFence(
        sourceID: String,
        generation: Int,
        expectedScopeFingerprint: String?,
        expectedScopeDirectories: [String],
        sourceStore: SourcesStore
    ) throws {
        try Task.checkCancellation()
        guard isCurrentScan(sourceID, generation: generation) else {
            throw CancellationError()
        }
        if let expectedScopeFingerprint {
            try checkSourceScope(
                sourceID: sourceID,
                directories: expectedScopeDirectories,
                scopeFingerprint: expectedScopeFingerprint,
                sourceStore: sourceStore
            )
        }
    }

    /// Reconstructs file and parent identities from legacy song paths. The next listing
    /// can reconcile local rows in a folder or migrate Baidu's path keys to provider IDs.
    private nonisolated static func restoringLegacyPathIndex(
        base: SourceSyncState?,
        sourceID: String,
        scopeFingerprint: String,
        identityScopeFingerprint: String,
        songs: [Song],
        directories: [String]
    ) -> SourceSyncState? {
        guard base != nil || !songs.isEmpty else { return nil }
        var state = base ?? SourceSyncState(
            sourceID: sourceID,
            scopeFingerprint: scopeFingerprint,
            identityScopeFingerprint: identityScopeFingerprint
        )
        state.scopeFingerprint = scopeFingerprint
        state.identityScopeFingerprint = identityScopeFingerprint
        let alreadyIndexed = Set(state.index.values.flatMap(\.songIDs))
        for song in songs where !alreadyIndexed.contains(song.id) && !song.filePath.isEmpty {
            var key = BaiduSnapshotIdentity.legacyPathKey(song.filePath)
            if var entry = state.index[key], entry.path == song.filePath {
                if !entry.songIDs.contains(song.id) {
                    entry.songIDs.append(song.id)
                    entry.songIDs.sort()
                }
                state.index[key] = entry
                continue
            }
            // The historical key lower-cased paths, so two valid remote names
            // that differ only by case can collide. Preserve both orphan rows
            // for conservative fingerprint reconciliation instead of letting
            // dictionary insertion silently discard one Song ID.
            if state.index[key] != nil {
                key += "#song:\(song.id)"
            }
            let rawParent = (song.filePath as NSString).deletingLastPathComponent
            let parent = rawParent.isEmpty || rawParent == "." ? "/" : rawParent
            state.index[key] = SourceSyncIndexedItem(
                stableKey: key,
                path: song.filePath,
                displayName: (song.filePath as NSString).lastPathComponent,
                parentPath: parent,
                isDirectory: false,
                songIDs: [song.id],
                size: song.fileSize,
                modifiedDate: song.lastModified,
                revision: song.revision,
                seenEpoch: state.scanEpoch
            )
        }
        state.index = SourceSyncSubtreePolicy.restoringPathAncestors(in: state.index, selectedRoots: directories)
        return state
    }

    private nonisolated static func isMissingConnectorRootError(_ error: Error) -> Bool {
        switch error {
        case CloudDriveError.fileNotFound,
             SourceError.pathNotFound,
             SourceError.fileNotFound:
            return true
        default:
            return false
        }
    }

    private func resumeCheckpoint(
        for sourceID: String,
        directories: [String],
        scopeFingerprint: String
    ) -> ScanCheckpoint? {
        guard let checkpoint = checkpoints[sourceID] else { return nil }
        guard checkpoint.directories == directories,
              checkpoint.scopeFingerprint == scopeFingerprint else {
            removeCheckpoint(for: sourceID)
            return nil
        }
        return checkpoint
    }

    private func sourceCanContinue(_ sourceID: String, sourceStore: SourcesStore) -> Bool {
        guard let live = sourceStore.source(id: sourceID) else { return false }
        return live.isEnabled && !live.isDeleted
    }

    private func checkSourceStillEnabled(_ sourceID: String, sourceStore: SourcesStore) throws {
        guard let live = sourceStore.source(id: sourceID), !live.isDeleted else {
            removeCheckpoint(for: sourceID)
            throw CancellationError()
        }
        guard live.isEnabled else { throw CancellationError() }
    }
}
