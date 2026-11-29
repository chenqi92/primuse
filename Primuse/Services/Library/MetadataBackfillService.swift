import CryptoKit
import Darwin
import Foundation
import PrimuseKit
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

#if os(iOS)
@MainActor
private protocol MetadataBackgroundContinuation: AnyObject {
    var identifier: UUID { get }
    var isGranted: Bool { get }
    func advance()
    func finish(success: Bool)
}

#if !targetEnvironment(macCatalyst)
@available(iOS 26.0, *)
@MainActor
private final class MetadataContinuedProcessingSession: MetadataBackgroundContinuation {
    let identifier: UUID
    private var task: BGContinuedProcessingTask?
    private var finished = false
    private var completed: Int64 = 0
    private var lastProgressPublishedAt = Date.distantPast
    private let total: Int64
    private let started: () -> Void
    private let expired: () -> Void
    private var taskIdentifier: String { "com.welape.yuanyin.metadata-reading.\(identifier.uuidString)" }
    var isGranted: Bool { task != nil && !finished }

    init(identifier: UUID, total: Int, started: @escaping () -> Void, expired: @escaping () -> Void) {
        self.identifier = identifier
        self.total = Int64(max(1, total))
        self.started = started
        self.expired = expired
    }

    func submit() -> Bool {
        let registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier, using: .main
        ) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, !self.finished, let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.task = task
                plog("📥 Backfill: continued task granted id=\(self.identifier) total=\(self.total)")
                task.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.finished else { return }
                        // 系统收回后台时间，不等于标签读取失败：app 还在前台时
                        // 读取会照常继续（见 start() 里对 applicationState 的
                        // 判断）。这时报失败，系统任务卡片会显示「任务失败」，
                        // 而用户在应用里看到的进度仍在往前走，两边对不上。
                        let continuesInForeground =
                            UIApplication.shared.applicationState == .active
                        plog("📥 Backfill: continued task expired id=\(self.identifier) foreground=\(continuesInForeground)")
                        self.finish(
                            success: continuesInForeground,
                            completesProgress: false
                        )
                        self.expired()
                    }
                }
                self.publishProgress()
                self.started()
            }
        }
        guard registered else { return false }
        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier,
            title: String(localized: "backfill_in_progress"),
            subtitle: "0 / \(total)"
        )
        // Rejection falls back to normal execution, never a delayed job that
        // could revive a source the user has since paused or removed.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            finished = true
            plog("📥 Backfill: continued processing unavailable: \(error)")
            return false
        }
    }

    func advance() {
        guard !finished else { return }
        completed += 1
        publishProgress()
    }

    private func publishProgress() {
        guard let task else { return }
        let now = Date()
        guard now.timeIntervalSince(lastProgressPublishedAt) >= 1 else { return }
        lastProgressPublishedAt = now
        // New rows can arrive while a source is scanning. Only worker
        // completion marks the system task finished, never a stale estimate.
        let currentTotal = max(total, completed + 1)
        task.progress.totalUnitCount = currentTotal
        task.progress.completedUnitCount = completed
        task.updateTitle(String(localized: "backfill_in_progress"), subtitle: "\(completed) / \(currentTotal)")
    }

    func finish(success: Bool) {
        finish(success: success, completesProgress: true)
    }

    /// - Parameter completesProgress: 是否把进度条补满。只有真正读完才补；
    ///   前台接手继续读时活儿还没干完，补满会让最后一眼的卡片说谎。
    private func finish(success: Bool, completesProgress: Bool) {
        guard !finished else { return }
        finished = true
        plog("📥 Backfill: continued task finished id=\(identifier) success=\(success) processed=\(completed)/\(total) granted=\(task != nil)")
        if let task {
            task.expirationHandler = nil
            if success, completesProgress {
                task.progress.completedUnitCount = task.progress.totalUnitCount
            }
            task.setTaskCompleted(success: success)
            self.task = nil
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        }
    }
}
#endif
#endif

enum SingleSongTagReadResult: Sendable, Equatable {
    case completed(MetadataReadCompletionKind)
    case alreadyReading
    case unsupported
    case failed(reason: String)
}

enum PlaybackSingleSongTagReadResult: Sendable, Equatable {
    case completed(MetadataReadCompletionKind)
    case alreadyReading
    case notNeeded
    case unsupported
    case cancelled
    case retryableFailure(reason: String)
    case failed(reason: String)
}

extension MetadataReadCompletionKind {
    var localizedRereadResult: String {
        switch self {
        case .embeddedTags:
            String(localized: "reread_song_tags_completed_embedded")
        case .sidecarMetadata:
            String(localized: "reread_song_tags_completed_sidecar")
        case .filenameInference:
            String(localized: "reread_song_tags_completed_filename")
        case .technicalProperties:
            String(localized: "reread_song_tags_completed_technical")
        case .verifiedNoMetadata:
            String(localized: "reread_song_tags_completed_no_metadata")
        }
    }
}

/// Fills in metadata for songs that were added by ConnectorScanner in
/// "bare-song" mode. File-oriented remote sources and local references read
/// only bounded metadata ranges here instead of blocking catalogue discovery
/// on one complete metadata parse per song.
///
/// Lifecycle:
/// - A real library/source mutation marks the durable queue dirty. iOS runs it
///   primarily in background/BGProcessing windows. A completed foreground
///   source scan drains small serial snapshots while the app stays active so
///   new rows receive metadata without restarting aggressive maintenance.
/// - The standard worker can use a small bounded amount of concurrency. iOS
///   background profiles deliberately trade throughput for smooth playback.
/// - Failed songs (corrupt / missing / decoder rejected) are recorded so we
///   don't retry them every launch. Successful ones are replaced in the
///   library and persist via `MusicLibrary.persistSnapshot()`.
/// 一次性闩: 把"worker 跑完了"和"这活已经不归我管了"收敛成同一次唤醒。
/// `Task<Void, Never>.value` 既不接受超时也不理会等待方的取消, 所以后者只能
/// 从外面把等待放掉。全部在主 actor 上 resume, 不存在重复 resume。
@MainActor
private final class MetadataBackfillWorkerWaitLatch {
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resume() {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume()
    }
}

@MainActor
@Observable
final class MetadataBackfillService {
    @ObservationIgnored private let artworkStore: MetadataAssetStore

    /// Persisted IDs whose bytes were read successfully but the expected
    /// metadata parser still produced no usable details.
    @ObservationIgnored private var failedSongIDs: MetadataBackfillFlagSet

    /// Persisted IDs that remain playable through a stream descriptor or the
    /// complete-file decoder even though bounded header reads cannot determine
    /// duration. This suppresses only the duration leg; title/artwork inspection
    /// remains independently eligible.
    @ObservationIgnored private var incompleteSongIDs: MetadataBackfillFlagSet

    /// Persisted IDs whose source object/path could not be read. They are not
    /// parser failures and surface as "check source" until an explicit retry,
    /// source availability change, or content-change notification clears them.
    @ObservationIgnored private var sourceIssueSongIDs: MetadataBackfillFlagSet

    /// 这次启动里发现不认 Range 的源(回 200 整个文件、或者连接器直说服务器忽略了 Range)。
    /// 之后它的歌只读首段, 尾部和离开头 16 MB 以外的读取不再发请求。不落盘: 服务器或代理的
    /// 配置会变, 下次启动再撞一次也只是一个不读响应体的请求; 已经记成「读不全」的行本来就不再自动重读。
    @ObservationIgnored private var rangeIgnoringSourceIDs: Set<String> = []

    /// Songs that parsed fine (have a usable duration) but yielded no
    /// extractable embedded artwork. Kept SEPARATE from `failedSongIDs`:
    /// a missing cover must not mark a song permanently failed (that dropped
    /// its duration update at flush and stuck it bare). These songs stay
    /// playable & recoverable; we only stop re-fetching them *for artwork*.
    @ObservationIgnored private var artworkGivenUpIDs: MetadataBackfillFlagSet

    /// Songs whose embedded title has been checked under the metadata-title
    /// policy. Older builds intentionally kept the filename even after parsing
    /// tags, so every backfillable remote song needs one successful pass after
    /// upgrading. Persisting the IDs makes this a one-time repair rather than a
    /// Range request on every launch.
    @ObservationIgnored private var titleCheckedIDs: MetadataBackfillFlagSet

    /// Songs whose album-artist field has been inspected, including files that
    /// legitimately contain neither an album artist nor a track artist. Absence
    /// is a completed result; without this independent marker those rows remain
    /// eligible forever whenever they have an album title.
    @ObservationIgnored private var albumArtistCheckedIDs: MetadataBackfillFlagSet

    /// Songs already reread because the library-wide verdict said their stored
    /// album artist settled nothing (see
    /// `AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs`). That
    /// verdict survives a reread whenever the file genuinely carries no
    /// ALBUMARTIST, so without an independent marker the same folder would be
    /// reread on every pass. Persisted, it stays a one-time repair.
    @ObservationIgnored private var albumArtistRecheckedIDs: MetadataBackfillFlagSet

    /// Current verdict: songs still holding an album artist that no neighbour
    /// can confirm and that no earlier reread has settled. Folding the whole
    /// library by folder costs one pass, so it is refreshed on its own slow
    /// schedule off the main actor rather than with every reconciliation.
    @ObservationIgnored private var albumArtistUnconfirmedIDs: MetadataBackfillFlagSet
    @ObservationIgnored private var albumArtistVerdictSongGeneration: UInt64?
    @ObservationIgnored private var albumArtistVerdictComputedAt = Date.distantPast

    /// Songs whose track-artist field has been inspected. Track artist is
    /// independent from duration and album artist: a valid FLAC STREAMINFO
    /// block can complete duration while a later Vorbis-comment block has not
    /// yet been read. Persisting absence prevents an artist-less file from
    /// looping forever after one complete bounded inspection.
    @ObservationIgnored private var artistCheckedIDs: MetadataBackfillFlagSet

    /// 用上别的设备读好标签的歌,封面按那台设备给的内容哈希分组:一组只让代表去读
    /// 文件,其余的先记进 `artworkGivenUpIDs` 等着,代表读到封面后全组指到同一份内容。
    @ObservationIgnored private var peerCoverGroups: [String: PeerCoverGroup] = [:]
    @ObservationIgnored private var peerCoverKeyBySongID: [String: String] = [:]
    /// 那台设备有内嵌歌词、本机没有缓存的歌。不为它们单独排队,播放时读一次文件。
    @ObservationIgnored private var peerLyricsPendingIDs: MetadataBackfillFlagSet
    /// 内嵌封面等露面时读一次首段的歌(见 `DeferredEmbeddedArtworkState.awaitingDisplay`)。
    /// 同时在 `artworkGivenUpIDs` 里, 后台队列不为封面排它们。
    @ObservationIgnored private var deferredArtworkIDs: MetadataBackfillFlagSet
    @ObservationIgnored private var inspectedArtworkDeferralTask: Task<Void, Never>?
    /// 远端源有界首尾段没看全、内嵌封面可能在窗口外的歌: 只等它整首进了播放缓存再从缓存里取,
    /// 不再为封面发网络请求(见 `DeferredEmbeddedArtworkState.awaitingPlayback`)。也在
    /// `artworkGivenUpIDs` 里。和 `deferredArtworkIDs` 一起存在 peer seed 状态文件里。
    @ObservationIgnored private var playbackArtworkIDs: MetadataBackfillFlagSet
    /// 等播放缓存补封面的 FLAC 歌:图片块在文件里的位置(按块补图用),和 `playbackArtworkIDs` 同进同出。
    @ObservationIgnored private var deferredFLACPictureHeaders: [String: Int] = [:]
    /// 这次启动里露面读取已经读过的歌(不论结果), 滑来滑去不再读。
    @ObservationIgnored private var displayArtworkAttemptedIDs: Set<String> = []
    @ObservationIgnored private var displayArtworkReadingIDs: Set<String> = []
    /// 正在放、封面等播放缓存写完的歌。缓存文件一变就看一眼, 整首到了就从里面取封面。
    @ObservationIgnored private var artworkAwaitingCacheIDs: Set<String> = []
    @ObservationIgnored private var playbackCacheArtworkObserver: NSObjectProtocol?
    @ObservationIgnored private var playbackCacheArtworkTask: Task<Void, Never>?
    @ObservationIgnored private var playbackCacheArtworkRecheck = false
    /// 读完一轮标签(至少读了一首)时告诉 AppServices,好让别的设备早点拿到结果。
    @ObservationIgnored var readingProgressHandler: ((Int) -> Void)?
    /// 每批读好的行写进曲库之后报出 id。别的设备手改的标签在等这些行读完(见 `SongTagEditStore`)。
    @ObservationIgnored var tagReadsPublishedHandler: ((Set<String>) -> Void)?
    /// 这些歌读标签这边不会再去读了:读好写进了曲库,或者读不出、文件不在。后台在线补全在等它们
    /// (见 `willReadTags(of:)`)。
    @ObservationIgnored var tagReadsConcludedHandler: ((Set<String>) -> Void)?
    @ObservationIgnored var verifyVisibleLocalFile: ((Song) -> Void)?
    @ObservationIgnored private var peerCoverSweepTask: Task<Void, Never>?

    /// Consecutive transient failure count per song ID. Counts are persisted so
    /// relaunching the app or changing networks cannot reset the automatic retry
    /// budget and keep rereading the same permanently unreachable object.
    @ObservationIgnored private var transientFailureCounts: MetadataBackfillRetryCounts
    /// Source-wide authentication/connection failures use a separate budget so
    /// a 10k-song source cannot evade the cap by failing on a different row at
    /// every launch.
    @ObservationIgnored private(set) var sourceTransientFailureCounts: [String: Int] = [:]

    /// 连续回 5xx 的源的退让状态。和 `sourceTransientFailureCounts` 不同 ——
    /// 那条计的是"源整体不可用"并会把整批歌 park 掉; 网关 5xx 说明连接和鉴权
    /// 都是通的, 只是后端这一刻取不到文件, 所以这里只降速不 park。会话内有效:
    /// 重启 app 本来就该按正常节奏重新试一次。
    @ObservationIgnored private var gatewayBackoff = RemoteGatewayBackoffState()
    /// 退让期内正占着读取位的源。同一个源同时只放一个读取在飞。
    @ObservationIgnored private var gatewaySerializedSourceIDs: Set<String> = []

    /// Songs parked until another usable network path is observed. Every real
    /// transient failure parks immediately instead of being retried five times
    /// back-to-back in one worker loop.
    @ObservationIgnored private var sessionGivenUpIDs: MetadataBackfillFlagSet
    @ObservationIgnored private var sessionNetworkParkedIDs: MetadataBackfillFlagSet
    /// Repeated snapshots indicate a state-application problem rather than a
    /// transport problem and must not be unparked by a network transition.
    @ObservationIgnored private var sessionStallParkedIDs: MetadataBackfillFlagSet
    /// 本会话里已经记过「有文件不在本机、等网络」的源，日志每个源只写一次。
    @ObservationIgnored private var awaitingNetworkLoggedSourceIDs: Set<String> = []

    /// 上一个 worker 最后真正处理过的那一批 ID。
    ///
    /// 振荡守卫原来只在**一个 worker 的循环内**比较。可这一轮处理完的那几首
    /// 还挂在 `pendingFlushSongIDs` 里(`selectBatch` 会跳过它们), 于是同一个
    /// worker 第二次取快照拿到的是空的 → `break` 正常收尾 → 守卫一次都没比过。
    /// 几秒后新 worker 起来, pendingFlush 已经清空, 同一批歌又变回裸行被选中。
    /// 于是几首永远读不出时长/封面的歌每几秒重来一轮: 每轮重下一遍 head+tail,
    /// 每轮整库发布一次。跨代次记住它, 守卫才看得见这个重复。
    @ObservationIgnored private var lastProcessedSnapshotIDs: Set<String> = []

    /// Persisted marker for songs that still need another attempt after a
    /// transient transport failure. Unlike `sessionGivenUpIDs`, this set does
    /// not suppress queueing: it survives relaunch only so the UI can explain
    /// that these requests are retries rather than a new scan. A successful or
    /// terminal inspection removes the marker.
    @ObservationIgnored private var deferredRetryMembership: MetadataBackfillDeferredRetries

    /// 跟着 `MetadataBackfillDeferredRetries.revision` 走: 单首增删只在成员变化时前进, 批量改动传入非空就前进。歌曲行订阅的是这个版本号
    /// 而不是 `statusRevision`, 因此每 5 秒一次的状态对账不会再让所有可见行
    /// 重新求值 body。
    private(set) var deferredRetryRevision: Int = 0

    /// Exact context for the latest failed attempt. Queue membership remains in
    /// the dedicated ID sets above; these records exist so the source detail UI
    /// can distinguish parser rejection, missing files, transient transport,
    /// and source-wide availability failures after a relaunch.
    @ObservationIgnored private var diagnosticRecords: MetadataBackfillDiagnostics

    /// 上面这些逐首的账实际存在这里:迁移前照旧在内存(存 JSON),迁移后在曲库目录的 `songMaintenance` 表。
    @ObservationIgnored let maintenance: MetadataBackfillMaintenanceStore
    /// 目录还没接上时推迟的一次性修复与开工(`.catalog` 存法下,接上之前看不到账)。
    @ObservationIgnored private var maintenanceReadyActions: [@MainActor () -> Void] = []
    @ObservationIgnored private var maintenanceConnectTask: Task<Void, Never>?
    @ObservationIgnored private var maintenanceCatalogListener: UUID?
    @ObservationIgnored private var startRequestedBeforeMaintenanceReady = false

    /// Whether the cellular opt-in alert is currently visible. This is kept
    /// separate from `isWaitingForWiFi`: dismissing the alert must not make a
    /// deferred queue look active again.
    private(set) var pausedForCellular: Bool = false
    /// User opted into cellular backfill for this session only (not persisted).
    @ObservationIgnored private var cellularAllowedThisSession = false
    /// User dismissed the cellular prompt this session — don't re-prompt
    /// automatically until next launch.
    @ObservationIgnored private var cellularPromptDismissedThisSession = false

    let library: MusicLibrary
    private let sourceManager: SourceManager
    /// 到点的发布遇上用户在滑动时往后压, 见 `LibraryPublishTimingPolicy`。
    private let scrollActivityMonitor: UserScrollActivityMonitor
    let backfillableSourceIDs: () -> Set<String>
    /// Local discovery deliberately creates duration-less rows. Once that
    /// initial detail read succeeds, older fully-populated local rows must not
    /// be swept again merely because their optional artwork/title inspection
    /// markers predate the shared backfill pipeline.
    let bareOnlySourceIDs: () -> Set<String>
    /// 服务端曲库源(Subsonic 一族): 目录信息以服务端为准, 回填只为认编码读一次
    /// 文件头, 见 `MusicSourceType.readsContainerCodecFromFileHeader`。
    let containerCodecOnlySourceIDs: () -> Set<String>
    /// Sources whose bytes live in the app sandbox and remain readable while
    /// Wi-Fi-only blocks connector and File Provider traffic.
    private let offlineReadableSourceIDs: () -> Set<String>
    // A filesystem reader may use a mounted/provider volume. Its CPU budget
    // must not grant the offline network-policy exemption of sandbox copies.
    private let localFileSourceIDs: () -> Set<String>
    /// 打开这些源的原始文件不产生任何下载 —— 文件就在本机磁盘上。和上面两个
    /// 集合的区别在于它跨平台、也不参与 CPU/网络预算: 那两个各自按平台裁剪过,
    /// iOS 上的文件夹书签源两边都不在, 用它们判断「能不能白读一次完整文件」
    /// 会漏掉整整一类本地源。
    private let directFileSourceIDs: () -> Set<String>
    let manuallyReadableSourceIDs: () -> Set<String>
    var catalogProvidesOriginalMedia: (String) -> Bool = { _ in false }
    /// 标签读取走 URLSession 每主机连接池的源。只有一轮里的源全在这个集合里,
    /// 读取位才放宽 —— 见 `MusicSourceType.supportsParallelMetadataRangeReads`。
    private let pooledHTTPRangeSourceIDs: () -> Set<String>
    private let sourceFileName: (Song) -> String?
    private let metadataService = MetadataService()
    /// 整轨文件的几条 CUE 分轨补读时共用读到的首尾段, 见 `SharedFileRangeMemo`。
    private let cueTrackRanges = SharedFileRangeMemo()
    private let failedURL: URL
    private let incompleteURL: URL
    private let sourceIssueURL: URL
    private let artworkGivenUpURL: URL
    private let titleCheckedURL: URL
    private let albumArtistCheckedURL: URL
    private let albumArtistRecheckedURL: URL
    private let artistCheckedURL: URL
    private let deferredRetryURL: URL
    private let diagnosticsURL: URL
    private let retryCountsURL: URL
    private let sourceRetryCountsURL: URL
    private let queueStateURL: URL
    private let peerSeedStateURL: URL

    /// Songs currently being processed (for UI / cancellation).
    private(set) var pendingCount: Int = 0
    private(set) var processedCount: Int = 0
    private(set) var isRunning: Bool = false
    /// True while eligible work exists but the Wi-Fi-only gate prevents new
    /// metadata reads. Unlike the alert state, this remains true after the user
    /// chooses to keep waiting for Wi-Fi.
    private(set) var isWaitingForWiFi: Bool = false
    /// Cached in one library pass and consumed by all source cards. The old
    /// implementation filtered the complete song array once per card on every
    /// SwiftUI body update, multiplying work by source count during scrolling.
    private(set) var cachedRemainingCount: Int = 0
    private(set) var cachedFailedCount: Int = 0
    private(set) var remainingCountBySourceID: [String: Int] = [:]
    private(set) var cachedDeferredRetryCount: Int = 0
    private(set) var deferredRetryCountBySourceID: [String: Int] = [:]
    private(set) var cachedStatusCount: Int = 0
    private(set) var statusCountBySourceID: [String: Int] = [:]
    private(set) var sourceStatusSummaries: [String: MetadataBackfillSourceSummary] = [:]
    private(set) var statusRevision: Int = 0
    /// 当前已发布的展示行指纹, 见 `MetadataBackfillStatusSignature`。
    @ObservationIgnored private var statusDisplayItemsSignature =
        MetadataBackfillStatusSignature()
    /// Sources represented by the worker's current fixed snapshot. Per-source
    /// cards use this rather than the global worker flag, so an idle source does
    /// not show a spinner while another provider is being processed.
    private(set) var activeSourceIDs: Set<String> = []
    private(set) var manuallyReadingSongIDs: Set<String> = []
    private(set) var batchRereadingSourceIDs: Set<String> = []
    @ObservationIgnored private var activeReadSongIDs: Set<String> = []

    /// A deterministic playback failure is suppressed for this exact remote
    /// object for the rest of the launch. A changed path/revision/size gets a
    /// fresh probe, and failures recorded by the bulk worker do not block the
    /// playback-owned recovery path.
    @ObservationIgnored private var playbackTerminalFailureIdentities:
        Set<PlaybackTagReadIdentity> = []
    @ObservationIgnored private var lastRemainingCountRefreshAt = Date.distantPast
    @ObservationIgnored private var remainingCountComputationGeneration: UInt64 = 0
    /// A durable dirty bit separates "the library changed" from "run a full
    /// eligibility sweep on every lifecycle/network callback". The first run
    /// after upgrading reconciles once; a proven-clean library then stays
    /// silent across launches until a real song/source mutation marks it dirty.
    private var queueNeedsRefresh = true
    private var queueMutationGeneration: Int
    private var reconciledQueueGeneration = -1
    @ObservationIgnored private var persistedQueueState: QueueState?
    @ObservationIgnored private var queueStatePersistenceTask: Task<Void, Never>?

    @ObservationIgnored private var worker: Task<Void, Never>?
    /// 自动路径上把整库对账挪到 off-main 之后再 start() 的那个任务。
    @ObservationIgnored private var deferredQueueReconcileTask: Task<Void, Never>?
    @ObservationIgnored private var drainingWorker: Task<Void, Never>?
    /// Generation of the task parked in `drainingWorker`, so that task's own
    /// MainActor cleanup can clear it. Without this the handle outlives the
    /// drain until the next `start()`, and any await-based idle wait would
    /// never terminate.
    @ObservationIgnored private var drainingWorkerGeneration: Int?
    /// Set while the scene is only temporarily obscured (Control Center, a
    /// call, Face ID). Reads already in flight finish and are recorded; no new
    /// read is admitted and no interim batch is published.
    @ObservationIgnored private var isSceneTransitionPaused = false
    /// Parked `waitUntilIdle` callers, woken by the worker's completion or by
    /// `stop()`; see `awaitWorkerCompletionOrRelease`.
    @ObservationIgnored private var workerWaitLatches: [MetadataBackfillWorkerWaitLatch] = []
    @ObservationIgnored private(set) var executionMode: MetadataBackfillExecutionMode = .standard
    @ObservationIgnored private var activeScheduler: MetadataReadScheduler<Song, BackfillOutcome>?
    @ObservationIgnored private var batchSchedulers: [String: MetadataReadScheduler<String, MetadataTagRereadBatch.Outcome>] = [:]
    /// 标签读取状态页对筛选结果发起的批量重读, 按音乐源各一批。页面只看这里的进度,
    /// 离开页面、切到别的标签页、关掉弹出页都不影响读取; 见 `MetadataTagRereadQueue`。
    private(set) var userTagRereads: [String: MetadataTagRereadQueue] = [:]
    /// 每个源当前那一趟的任务。暂停 / 取消只取消它、不摘掉, 接着读的新任务先等它收尾。
    @ObservationIgnored private var userTagRereadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var userTagRereadGenerations: [String: Int] = [:]
    /// 状态页那一批此刻占着(`batchRereadingSourceIDs` 里由它放进去)的源。
    @ObservationIgnored private var userTagRereadHolderSourceIDs: Set<String> = []
    /// 整批接口(文件夹重读、恢复文件标签)在等状态页那一批让出这个源的个数。
    @ObservationIgnored private var tagRereadYieldRequests: [String: Int] = [:]
    @ObservationIgnored nonisolated(unsafe) private var configurationObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var playbackIsActive: () -> Bool
    /// Playback is starting or resuming a song from this source and is still
    /// waiting for its first audio.
    @ObservationIgnored private var playbackIsLoadingFromSource: (String) -> Bool
    private(set) var readingMode: MetadataReadingMode = .automatic
    private(set) var readingConfigurationRevision = 0
    private(set) var readingProgress: [String: MetadataReadingRate] = [:]
    @ObservationIgnored private var readProgressAccumulator: [String: MetadataReadingRate] = [:]
    @ObservationIgnored private var lastReadProgressPublishedAt = Date.distantPast
    @ObservationIgnored private var recentProcessingDuration: TimeInterval = 0.5
    /// 此刻正在读标签的读取位数(自动与手动重读合计), CPU 样本按它分摊。
    @ObservationIgnored private var activeTagReadCount = 0
    // 攒起来等发布的结果。这些必须活在 worker 这一层而不是单个快照里: 一次
    // 发布的代价与整库规模成正比, 与这一批有几首无关, 而低档位的快照只有
    // 8~48 行。按快照边界强制收尾, 等于把同一笔整库开销摊到更少的歌上 ——
    // 档位越低每首歌付得越多。跨快照累积, 发布只由完成量与时间间隔决定。
    @ObservationIgnored private var pendingFlush: [Song] = []
    @ObservationIgnored private var pendingMetadataInspectionIDs: Set<String> = []
    @ObservationIgnored private var pendingArtistInspectionIDs: Set<String> = []
    @ObservationIgnored private var artistInspectionIDsRequiringReplacement: Set<String> = []
    @ObservationIgnored private var lastFlushAt = Date.distantPast
    /// 到点的这一批从什么时候起因为用户在滑动被压着; 没压着是 nil。
    @ObservationIgnored private var scrollHoldStartedAt: Date?
    /// 压着的时候盯着滑动停下, 停稳后自己发布 —— 不能指望下一首读完来触发,
    /// 读得慢或网络卡住时那可能要很久。
    @ObservationIgnored private var scrollSettleWatch: Task<Void, Never>?
    /// 已读完但还没发布的歌。它们在资料库里仍然是"裸行", 所以必须和
    /// `manuallyReadingSongIDs` 一样从选取里排除, 否则下一个快照会把它们
    /// 再读一遍并触发"同一批 ID 反复出现"的停摆保护。
    @ObservationIgnored private var pendingFlushSongIDs: Set<String> = []
    /// 资料库发布的 CPU 不属于"这一首标签有多贵"——见 MetadataReadCPUSamplePolicy。
    @ObservationIgnored private var libraryPublishGeneration: UInt64 = 0
    /// 用深度而不是布尔: 发布中间有 await, 期间到达的完成回调可能再进来一次,
    /// 布尔会被内层提前清掉, 把外层那次发布的代价重新算进读取成本。
    @ObservationIgnored private var libraryPublishDepth = 0

    /// Session-scoped explicit user intent. Scene transitions may suspend the
    /// worker, but returning active resumes this source until its normal queue
    /// drains or the user taps Pause. A granted system continuation preserves
    /// the selected speed while ordinary background windows remain gentler.
    private(set) var userInitiatedSourceID: String?
    /// Automatic foreground intent for the iOS sandbox import source. It
    /// survives an active/inactive transition so a large import resumes from
    /// the next bounded snapshot instead of stopping after the first 24 rows.
    @ObservationIgnored private var automaticDeviceLocalSourceID: String?
    @ObservationIgnored private var automaticForegroundSourceIDs: Set<String> = []
    /// Source lifecycle notifications can arrive from the view, CloudKit and
    /// the global cleanup coordinator almost simultaneously. Coalesce them so
    /// removing several large sources scans the library once instead of once
    /// per notification/source on the main actor.
    @ObservationIgnored private var pendingDiscardSourceIDs: Set<String> = []
    @ObservationIgnored private var discardWorkTask: Task<Void, Never>?
    /// Exact session progress, kept non-observable so one completed network
    /// request doesn't invalidate every view that observes this service.
    @ObservationIgnored private var processedTotal: Int = 0
    @ObservationIgnored private var processedCountPublishedAt = Date.distantPast
    /// Debounced writer for the persisted metadata-state ID sets. Encoding and atomic
    /// file replacement run off the main actor.
    @ObservationIgnored private var statePersistenceTask: Task<Void, Never>?
    @ObservationIgnored private var statePersistenceTaskID: UInt64 = 0
    @ObservationIgnored private var statePersistenceDeadline: ContinuousClock.Instant?
    /// Bumped on every `start()` / `stop()`. The worker captures its own
    /// generation and uses it to decide whether the cleanup at end-of-Task
    /// should clear shared state — without this, a cancelled-but-still-
    /// finishing worker can wipe `worker`/`isRunning` set by a new `start()`
    /// that ran between cancel and Task.value resumption.
    @ObservationIgnored private var workerGeneration: Int = 0

    /// 速率采样与平台无关 ── iOS 和 macOS 的读取都要能看到这行日志。
    @ObservationIgnored private var throughputSampler = MetadataReadThroughputSampler()

    /// Worker 持有的 UIBackgroundTask ID, app 切到后台时给 backfill ~30 秒额外
    /// 收尾时间。worker 完成 / stop 时释放。expirationHandler 兜底 ── 系统提前
    /// 回收时主动 stop, 不留半挂状态。
    /// macOS 没有 UIBackgroundTask 机制 ── app 切后台就是后台进程, 不会被立即
    /// 挂起, 所以这块代码用 `#if os(iOS)` 整体守卫。
    #if os(iOS)
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var backgroundAssertionGeneration: UUID?
    @ObservationIgnored private var continuedProcessingSession: (any MetadataBackgroundContinuation)?
    @ObservationIgnored private var systemProcessingSessions: Set<UUID> = []
    @ObservationIgnored private var backgroundExecutionExpired = false
    /// 状态页那批重读退到后台时, 把手上在读的几首读完用的后台时间。和上面回填自己的
    /// 断言分开: 两边各自开始、各自交还, 谁到期都不连累另一边。
    @ObservationIgnored private var tagRereadBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var tagRereadBackgroundGeneration: UUID?
    #endif

    init(
        library: MusicLibrary,
        sourceManager: SourceManager,
        backfillableSourceIDs: @escaping () -> Set<String> = { [] },
        bareOnlySourceIDs: @escaping () -> Set<String> = { [] },
        containerCodecOnlySourceIDs: @escaping () -> Set<String> = { [] },
        offlineReadableSourceIDs: @escaping () -> Set<String> = { [] },
        localFileSourceIDs: @escaping () -> Set<String> = { [] },
        directFileSourceIDs: @escaping () -> Set<String> = { [] },
        manuallyReadableSourceIDs: (() -> Set<String>)? = nil,
        pooledHTTPRangeSourceIDs: @escaping () -> Set<String> = { [] },
        sourceFileName: @escaping (Song) -> String? = { _ in nil },
        playbackIsActive: @escaping () -> Bool = { false },
        playbackIsLoadingFromSource: @escaping (String) -> Bool = { _ in false },
        storageDirectory: URL? = nil,
        artworkStore: MetadataAssetStore = .shared
    ) {
        self.artworkStore = artworkStore
        self.playbackIsActive = playbackIsActive
        self.playbackIsLoadingFromSource = playbackIsLoadingFromSource
        self.library = library
        self.sourceManager = sourceManager
        self.backfillableSourceIDs = backfillableSourceIDs
        self.bareOnlySourceIDs = bareOnlySourceIDs
        self.containerCodecOnlySourceIDs = containerCodecOnlySourceIDs
        self.offlineReadableSourceIDs = offlineReadableSourceIDs
        self.localFileSourceIDs = localFileSourceIDs
        self.directFileSourceIDs = directFileSourceIDs
        self.manuallyReadableSourceIDs = manuallyReadableSourceIDs ?? backfillableSourceIDs
        self.pooledHTTPRangeSourceIDs = pooledHTTPRangeSourceIDs
        self.sourceFileName = sourceFileName
        self.scrollActivityMonitor = .shared
        let appSupport = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        let directory = storageDirectory ?? appSupport.appendingPathComponent("Primuse", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.failedURL = directory.appendingPathComponent("backfill-failed.json")
        self.incompleteURL = directory.appendingPathComponent("backfill-incomplete.json")
        self.sourceIssueURL = directory.appendingPathComponent("backfill-source-issues.json")
        self.artworkGivenUpURL = directory.appendingPathComponent("backfill-artwork-givenup.json")
        self.titleCheckedURL = directory.appendingPathComponent("backfill-title-checked.json")
        self.albumArtistCheckedURL = directory.appendingPathComponent("backfill-album-artist-checked.json")
        self.albumArtistRecheckedURL = directory.appendingPathComponent(
            "backfill-album-artist-rechecked.json"
        )
        self.artistCheckedURL = directory.appendingPathComponent("backfill-artist-checked.json")
        self.deferredRetryURL = directory.appendingPathComponent("backfill-deferred-retry.json")
        self.diagnosticsURL = directory.appendingPathComponent("backfill-diagnostics.json")
        self.retryCountsURL = directory.appendingPathComponent("backfill-retry-counts.json")
        self.sourceRetryCountsURL = directory.appendingPathComponent("backfill-source-retry-counts.json")
        self.queueStateURL = directory.appendingPathComponent("backfill-queue-state.json")
        self.peerSeedStateURL = directory.appendingPathComponent("backfill-peer-seeds.json")
        // 账存在哪:曲库带目录、而且旧 JSON 已经迁走(或者从来没有)时在目录;否则照旧在内存。
        let legacyFilesExist = [
            failedURL, incompleteURL, sourceIssueURL, artworkGivenUpURL, titleCheckedURL, albumArtistCheckedURL,
            albumArtistRecheckedURL, artistCheckedURL, deferredRetryURL, diagnosticsURL, retryCountsURL,
        ].contains { FileManager.default.fileExists(atPath: $0.path) }
        let maintenance = MetadataBackfillMaintenanceStore(
            storage: library.catalogHost != nil && !legacyFilesExist ? .catalog : .memory,
            log: { plog($0) }
        )
        self.maintenance = maintenance
        self.failedSongIDs = MetadataBackfillFlagSet(.failed, maintenance)
        self.incompleteSongIDs = MetadataBackfillFlagSet(.incomplete, maintenance)
        self.sourceIssueSongIDs = MetadataBackfillFlagSet(.sourceIssue, maintenance)
        self.artworkGivenUpIDs = MetadataBackfillFlagSet(.artworkGivenUp, maintenance)
        self.titleCheckedIDs = MetadataBackfillFlagSet(.titleChecked, maintenance)
        self.albumArtistCheckedIDs = MetadataBackfillFlagSet(.albumArtistChecked, maintenance)
        self.albumArtistRecheckedIDs = MetadataBackfillFlagSet(.albumArtistRechecked, maintenance)
        self.albumArtistUnconfirmedIDs = MetadataBackfillFlagSet(.albumArtistUnconfirmed, maintenance)
        self.artistCheckedIDs = MetadataBackfillFlagSet(.artistChecked, maintenance)
        self.peerLyricsPendingIDs = MetadataBackfillFlagSet(.peerLyricsPending, maintenance)
        self.deferredArtworkIDs = MetadataBackfillFlagSet(.deferredArtwork, maintenance)
        self.playbackArtworkIDs = MetadataBackfillFlagSet(.playbackArtwork, maintenance)
        self.sessionGivenUpIDs = MetadataBackfillFlagSet(.sessionGivenUp, maintenance)
        self.sessionNetworkParkedIDs = MetadataBackfillFlagSet(.sessionNetworkParked, maintenance)
        self.sessionStallParkedIDs = MetadataBackfillFlagSet(.sessionStallParked, maintenance)
        self.transientFailureCounts = MetadataBackfillRetryCounts(store: maintenance)
        self.diagnosticRecords = MetadataBackfillDiagnostics(store: maintenance)
        self.deferredRetryMembership = MetadataBackfillDeferredRetries(maintenance)
        let defaults = Self.queueDefaults
        queueMutationGeneration = defaults.integer(
            forKey: Self.queueMutationGenerationDefaultsKey
        )
        if let data = try? Data(contentsOf: queueStateURL),
           let state = try? JSONDecoder().decode(QueueState.self, from: data) {
            persistedQueueState = state
            reconciledQueueGeneration = state.reconciledGeneration
            queueNeedsRefresh = state.needsRefresh
                || (defaults.object(forKey: Self.queueDirtyDefaultsKey) as? Bool ?? true)
                || state.reconciledGeneration != queueMutationGeneration
            cachedRemainingCount = state.remainingCount
            cachedFailedCount = state.failedCount
            cachedDeferredRetryCount = state.deferredRetryCount
            cachedStatusCount = state.statusCount
            remainingCountBySourceID = state.remainingCountBySourceID
            deferredRetryCountBySourceID = state.deferredRetryCountBySourceID
            statusCountBySourceID = state.statusCountBySourceID
        }
        if maintenance.storage == .memory {
            loadPersistedIDSetCatalogs()
        }
        loadSourceRetryCounts()
        loadPeerSeedState()

        // S3: 这些一次性修复都要遍历 `library.songs`。库若尚未发布,
        // 它们会在空库上把各自的 done-key 永久标记为完成。改由就绪回调驱动:
        // 同步启动路径下库在 init 返回前已就绪, 回调立即执行, 顺序保持不变。
        // 账在目录里时还要等接上目录:没接上之前看到的是空账。
        library.onReady { [weak self] in
            self?.whenMaintenanceStateReady { [weak self] in
                self?.runOneTimeRepairsAfterLibraryReady()
            }
        }
        observeMaintenanceCatalog()

        // A re-scan that found a path with new bytes wipes the failed
        // mark so backfill re-attempts the song with the fresh file. The
        // song's metadata in the library is already reset to bare by
        // `MusicLibrary.addSongs`, so `start()` will pick it up next pass.
        readingConfigurationChanged()
        configurationObservers = Self.observeReadingConfigurationChanges { [weak self] name in
            guard let self else { return }
            if name == UserDefaults.didChangeNotification {
                let mode = MetadataReadingMode.resolve(
                    storedValue: UserDefaults.standard.string(forKey: MetadataBackfillExecutionPolicy.readingModeDefaultsKey),
                    legacyFastEnabled: UserDefaults.standard.bool(forKey: MetadataBackfillExecutionPolicy.highPerformanceAfterScanDefaultsKey)
                )
                guard mode != self.readingMode else { return }
            }
            self.readingConfigurationChanged()
        }

        NotificationCenter.default.addObserver(
            forName: .primuseSongContentChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let songs = (note.userInfo?["songs"] as? [Song]) ?? []
            guard !songs.isEmpty else { return }
            MainActor.assumeIsolated {
                let ids = Set(songs.map(\.id))
                self.failedSongIDs.subtract(ids)
                self.incompleteSongIDs.subtract(ids)
                self.sourceIssueSongIDs.subtract(ids)
                self.sessionGivenUpIDs.subtract(ids)
                self.sessionNetworkParkedIDs.subtract(ids)
                self.sessionStallParkedIDs.subtract(ids)
                self.lastProcessedSnapshotIDs.subtract(ids)
                self.mutateDeferredRetries { $0.subtract(ids) }
                for id in ids { self.diagnosticRecords[id] = nil }
                self.titleCheckedIDs.subtract(ids)
                self.albumArtistCheckedIDs.subtract(ids)
                self.albumArtistRecheckedIDs.subtract(ids)
                self.artistCheckedIDs.subtract(ids)
                self.forgetPeerSeedState(for: ids)
                for id in ids { self.transientFailureCounts[id] = nil }
                for sourceID in Set(songs.map(\.sourceID)) {
                    self.sourceTransientFailureCounts[sourceID] = nil
                }
                self.saveFailed()
                self.saveDeferredRetries()
                self.saveDiagnostics()
                self.saveInspectionState()
                self.saveRetryCounts()
                self.refreshQueue(startImmediately: Self.canRunAutomaticMaintenance)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseArtworkContentEvicted,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let refs = (note.userInfo?["refs"] as? Set<String>) ?? []
            guard !refs.isEmpty else { return }
            MainActor.assumeIsolated {
                self.clearEvictedArtworkReferences(refs)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseSourceDidSoftDelete,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let id = note.userInfo?["id"] as? String else { return }
            MainActor.assumeIsolated {
                self.discardWork(forSourceID: id)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .primuseSourceDidDelete,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let id = note.userInfo?["id"] as? String else { return }
            MainActor.assumeIsolated {
                self.discardWork(forSourceID: id)
            }
        }
    }

    deinit {
        for observer in configurationObservers { NotificationCenter.default.removeObserver(observer) }
    }

    /// A completed source scan proves that catalogue access has recovered and
    /// may also have committed brand-new bare rows. If an older outage exhausted
    /// the source-wide backfill circuit breaker, grant the unresolved rows one
    /// fresh bounded retry budget. Every successful scan with eligible rows
    /// refreshes the queue; an active iOS scene keeps running gentle serial
    /// snapshots until the eligible queue drains or the scene changes.
    @ObservationIgnored var automaticWorkIsAllowed: () -> Bool = { true }
    @ObservationIgnored private let sourceRecoveryQueue = SourceMaintenanceQueue()
    @ObservationIgnored private var scannerInspectionRecountTask: Task<Void, Never>?

    @ObservationIgnored private var detailsStatusCells: [String: DetailsStatusCell] = [:]
    @ObservationIgnored private var detailsStatusUseClock: UInt64 = 0

    @ObservationIgnored private var completedRemainingCounts: (RemainingCountsState, RemainingCountsComputation)?
    @ObservationIgnored private var pendingRemainingCounts: (RemainingCountsState, Task<RemainingCountsComputation, Never>)?
    @ObservationIgnored private(set) var remainingCountsComputationCount = 0
    /// 其中在主 actor 上同步算的次数(`refreshRemainingCounts`)。起补读的路上不许走到它,测试据此核对。
    @ObservationIgnored private(set) var mainActorRemainingCountsComputationCount = 0
    /// `start()` 先在后台执行器上数剩余、数完再进来的那一趟(见 `start(countingRemainingRows:)`)。
    /// `stop()` 取消它,`waitUntilIdle()` 先等它。
    @ObservationIgnored private var pendingCountedStart: Task<Void, Never>?
    /// 场景此刻在不在前台:对完剩余数才作的前台决定(`whenRemainingCountsAreCurrentForForegroundIntent`)执行时再问一次。
    /// macOS 上同 `resumeReadingAfterSourceRemoval`,一直算在前台。测试替换它。
    @ObservationIgnored var foregroundIsActive: @MainActor () -> Bool = {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }
    @ObservationIgnored private var mergedLyricsRepairTask: Task<Void, Never>?
    @ObservationIgnored private var didAttemptMergedLyricsRepair = false
    @ObservationIgnored private var batchSelectionCursor = BatchSelectionCursor()
}

extension MetadataBackfillService {
    // 首段读多少字节由 `RemoteMetadataReadPolicy.backfillInitialHeadByteCount`
    // 按格式和「要不要顺带取封面」决定: 取封面的仍然整段读 256 KB(封面多半就
    // 在里面), 不取的只读 32 KB, 不够再按标签自己声明的长度补。

    /// 一次性数据修复用的「文件大到头部读不完整」判据。原本写成 `headBytes * 2`,
    /// 认的是当年那一版的读取大小 —— 这些修复要认的是当年那个数, 不该跟着现在
    /// 的读取策略一起漂, 所以固化成字面量。
    private static let legacyTruncatedDurationFileSizeFloor: Int64 = 512 * 1024
    /// A declared ID3 boundary may place both artwork and the first MPEG frame
    /// beyond the initial slice. Expansion stays capped so one outlier cannot
    /// turn a library backfill into full-file downloads.
    private nonisolated static let maxMetadataHeadBytes = RemoteMetadataReadPolicy.maximumHeadByteCount
    private static let defaultMP3Bitrate = RemoteMetadataReadPolicy.defaultMP3BitRateKbps

    private nonisolated static let fallbackTailBytes: Int64 = 256 * 1024
    private nonisolated static let boundedHeadTagExtensions: Set<String> = ["ogg", "opus", "speex", "wma"]
    /// 等同源的那一个读取最多等这么久。等到了就接着读, 等不到就让出这一轮 ——
    /// 别的源的读取位不该被一个卡住的网关长期占着。取值要盖得住"最长退让 +
    /// 一次正常读取", 否则等待的读取位只会一轮轮空转。
    private static let gatewaySerializationWaitLimit: TimeInterval = 20

    /// UserDefaults key for "only run backfill on Wi-Fi". Default true.
    /// User-facing toggle lives in CloudSyncSettingsView.
    static let wifiOnlyDefaultsKey = "primuse.cloudScanWifiOnly"
    private nonisolated static let queueDirtyDefaultsKey =
        "primuse.metadataBackfill.queueDirty.v1"
    private nonisolated static let queueMutationGenerationDefaultsKey =
        "primuse.metadataBackfill.queueMutationGeneration.v1"
    /// 队列状态每变一次都要写, 不能写进 standard, 见 `LibraryMaintenanceDefaults`。
    nonisolated(unsafe) private static let queueDefaults = LibraryMaintenanceDefaults.migrating([
        queueDirtyDefaultsKey,
        queueMutationGenerationDefaultsKey,
    ])
    private static let statePersistenceDebounce: Duration = .seconds(5)
    private static let detailsStatusCellLimit = 4000

    /// 修复一批历史行是一次性的活, 不需要实时性: 库内容没动就不重算, 动过
    /// 也最多这个间隔算一次。扫描期间每 1.5 s 发布一次库, 跟着代次走会让整
    /// 场扫描每轮都白折一遍全库。
    private static let albumArtistVerdictInterval: TimeInterval = 300

    // MARK: - Merged SYLT lyrics repair

    private static let mergedLyricsRepairDoneKey = "primuse.lyrics.mergedSYLTRepair.v1"
    private static let mergedLyricsRepairAttemptsKey = "primuse.lyrics.mergedSYLTRepair.attempts"

    /// 分段读: 每段交给调度器的首数有上限。新并进来的歌下一段就能读到, 要借用这个源的
    /// 文件夹重读或「恢复文件标签」最多等一段。
    private static let userTagRereadChunkSize = 48

    // MARK: - Worker

    /// Flush cadence, batch size and worker count all come from
    /// MetadataBackfillExecutionPolicy. Standard work retains the historical
    /// three-worker throughput; iOS background modes are serial and throttled.
    /// Hard cap for a single song's metadata backfill. Some SMB/NAS stacks can
    /// leave a READ or AVFoundation metadata load suspended indefinitely for a
    /// damaged or locked file. Let that file go and keep the queue moving.
    private static let perSongTimeout: TimeInterval = 45
    /// A manual reread may materialize and probe one complete file after the
    /// bounded ranges prove insufficient.
    private static let explicitRereadTimeout: TimeInterval = 180

    /// 明确表示目标资源本身读不到的 HTTP 状态码。408 / 425 / 429 与 5xx 可以
    /// 重试,401 / 403 多半是 token 或权限还没就绪,都不在其列。
    private static let permanentAPIErrorCodes: Set<Int> = [
        400, 404, 405, 410, 414, 415, 416, 451,
    ]

    private nonisolated static let unknownPriority: Int8 = -2

    nonisolated static let maintenanceChunkSize = 1_024

    /// 远端只补读这么多音频帧:补零的 24 bit 立体声一帧十来 KB,够看二三十帧。
    private nonisolated static let remoteFLACFrameInspectionByteCount = 384 * 1024
}

extension MetadataBackfillService {
    private struct PeerCoverGroup: Codable, Sendable {
        var representative: String?
        var waiting: Set<String> = []
        /// 代表读到的封面在本机的内容哈希。之后才进库的组员直接指过去。
        var localContentKey: String?
    }

    private struct PeerSeedState: Codable, Sendable {
        var coverGroups: [String: PeerCoverGroup]
        var lyricsPending: [String]
        var deferredArtwork: [String]?
        var playbackArtwork: [String]?
        var flacPictureHeaders: [String: Int]?
    }

    /// 只读投影, 让原有的读取点保持不变。
    private var deferredRetrySongIDs: MetadataBackfillFlagSet {
        deferredRetryMembership.songIDs
    }

    /// 所有集合改动都经由这里: `body` 推进了版本号才发布(批量改动不比对成员, 见 `MetadataBackfillDeferredRetries`)。
    private func mutateDeferredRetries(
        _ body: (inout MetadataBackfillDeferredRetries) -> Bool
    ) {
        guard body(&deferredRetryMembership) else { return }
        deferredRetryRevision = deferredRetryMembership.revision
    }
    /// 迁移前的那些 JSON(迁进目录、确认落库后删掉)。
    private var legacyMaintenanceURLs: [URL] {
        [failedURL, incompleteURL, sourceIssueURL, artworkGivenUpURL, titleCheckedURL, albumArtistCheckedURL,
         albumArtistRecheckedURL, artistCheckedURL, deferredRetryURL, diagnosticsURL, retryCountsURL]
    }

    /// Publish prompt visibility only on a real state transition. During a
    /// connector scan `musicLibrary.songs.count` changes repeatedly and each
    /// change calls `refreshQueue()` → `start()`. Assigning observable `true`
    /// again for every batch makes SwiftUI treat one cellular pause as many
    /// alert presentation events even though there is only one source.
    private func setCellularPromptPresented(_ presented: Bool) {
        guard pausedForCellular != presented else { return }
        pausedForCellular = presented
        if presented {
            #if os(iOS)
            AppAlertCoordinator.shared.enqueue(.cellularBackfill)
            #endif
        } else {
            AppAlertCoordinator.shared.cancel(.cellularBackfill)
        }
    }

    private struct QueueState: Codable, Equatable, Sendable {
        let needsRefresh: Bool
        let reconciledGeneration: Int
        let remainingCount: Int
        let failedCount: Int
        let deferredRetryCount: Int
        let statusCount: Int
        let remainingCountBySourceID: [String: Int]
        let deferredRetryCountBySourceID: [String: Int]
        let statusCountBySourceID: [String: Int]
    }
    private struct PlaybackTagReadIdentity: Hashable, Sendable {
        let songID: String
        let sourceID: String
        let filePath: String
        let revision: String?
        let fileSize: Int64

        init(_ song: Song) {
            songID = song.id
            sourceID = song.sourceID
            filePath = song.filePath
            revision = song.revision
            fileSize = song.fileSize
        }
    }
    /// 整库对账要遍历全部歌曲, 只在发布前后才有新数可算, 所以节流窗口跟着
    /// 发布节奏走而不是固定 5 秒 —— 固定窗口在低档位上会按更小的快照反复
    /// 重扫整库, 恰好让档位越低开销越大。
    private var remainingCountRefreshInterval: TimeInterval {
        max(5, executionLimits.flushInterval)
    }
    private var readCPUSampleWindow: MetadataReadCPUSampleWindow {
        .init(publishGeneration: libraryPublishGeneration, publishInFlight: libraryPublishDepth > 0)
    }

    private var executionLimits: MetadataBackfillExecutionLimits {
        let budget = MetadataBackfillExecutionPolicy.limits(
            for: executionMode,
            preference: readingMode,
            environment: readingEnvironment(),
            continuedProcessing: hasContinuedProcessingTime,
            recentProcessingDuration: recentProcessingDuration
        )
        // Explicit batches temporarily own the shared budget. In-flight
        // automatic reads drain normally before those slots become available.
        // Hand-off in the other direction: while a batch is registered but
        // cannot run (app not active), its already-dispatched reads are still
        // in flight, so the automatic queue only takes the slots they leave
        // free instead of the full budget.
        let manualInFlight = batchSchedulers.values.reduce(0) { $0 + $1.inFlightCount }
        let automaticWorkerCount = Self.automaticWorkerCount(
            budgetWorkerCount: budget.workerCount,
            hasRegisteredManualBatch: !batchSchedulers.isEmpty,
            applicationIsActive: Self.applicationIsActive,
            manualInFlightCount: manualInFlight
        )
        return budget.withWorkerCount(
            MetadataBackfillSceneTransitionPolicy.workerCount(
                base: automaticWorkerCount,
                isPaused: isSceneTransitionPaused
            )
        )
    }

    /// A registered manual/explicit reread batch owns the shared worker budget
    /// — but only while it can actually make progress. The batch's own limits
    /// closure returns `workerCount 0` whenever the iOS app is not active, so
    /// keeping the automatic budget at zero as well left *both* queues without
    /// a worker until the app returned to the foreground.
    /// When the app is not active the automatic budget therefore applies as if
    /// no batch were registered; the batch reclaims ownership on the next
    /// `executionLimits` read once the app is active again.
    nonisolated static func manualBatchOwnsAutomaticBudget(
        hasRegisteredManualBatch: Bool,
        applicationIsActive: Bool
    ) -> Bool {
        hasRegisteredManualBatch && applicationIsActive
    }

    /// Worker count the automatic queue may use. A batch that owns the budget
    /// leaves nothing; a registered batch that cannot run still keeps the
    /// slots its in-flight reads occupy, so automatic + manual never exceed
    /// the device ceiling while the batch drains.
    nonisolated static func automaticWorkerCount(
        budgetWorkerCount: Int,
        hasRegisteredManualBatch: Bool,
        applicationIsActive: Bool,
        manualInFlightCount: Int
    ) -> Int {
        guard !manualBatchOwnsAutomaticBudget(
            hasRegisteredManualBatch: hasRegisteredManualBatch,
            applicationIsActive: applicationIsActive
        ) else { return 0 }
        return max(0, budgetWorkerCount - (hasRegisteredManualBatch ? manualInFlightCount : 0))
    }

    /// macOS has no application-state gate on manual batches, so ownership
    /// there keeps its historical "always active" meaning.
    private static var applicationIsActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }

    /// 交给资产库的「不要为了腾空间删掉」的封面引用。
    ///
    /// 本地源的内嵌封面没有任何远端可以回源: content 字节一旦被容量驱逐,
    /// 就只能重新解析音频文件。它占的空间远不如重建它的代价值钱, 所以让
    /// 容量驱逐跳过这些, 先去删刮削来的、随时能重新下载的封面。
    ///
    /// nil: 曲库此刻答不出来 —— 歌曲模型不在内存里(启动装载还没发布, 或者放掉了), `library.songs` 是空的。
    /// 「答不出来」不是「没有要保护的」: 拿空集去做容量驱逐, 这些封面就全成了可以删的。
    func evictionProtectedCoverRefs() -> Set<String>? {
        guard library.isReady else { return nil }
        let directIDs = directFileSourceIDs()
        var refs: Set<String> = []
        for song in library.songs where directIDs.contains(song.sourceID) || song.isCueTrack || song.isStreamDescriptor {
            guard let ref = song.coverArtFileName, !ref.isEmpty,
                  !ref.contains("/"), !ref.contains("://") else { continue }
            refs.insert(ref)
        }
        return refs
    }

    /// 定期清理里封面库的那一步(去重迁移、孤儿回收、容量驱逐)。曲库答不出哪些封面不许驱逐时整步不做,
    /// 返回 false: 调用方不把这一轮记成做完, 下一次到点再来。
    func performScheduledArtworkMaintenance(maximumArtworkBytes: Int64? = nil) async -> Bool {
        guard let protectedCoverRefs = evictionProtectedCoverRefs() else {
            plog("ScheduledFileMaintenance: artwork maintenance skipped, the library is not loaded")
            return false
        }
        guard let maximumArtworkBytes else {
            return await artworkStore.performScheduledContentMaintenance(protectedCoverRefs: protectedCoverRefs)
        }
        return await artworkStore.performScheduledContentMaintenance(
            protectedCoverRefs: protectedCoverRefs, maximumArtworkBytes: maximumArtworkBytes
        )
    }

    /// Explicit clearing or unexpected file loss reopens inspection. Intentional
    /// capacity eviction retains its reference and bypasses this repair path.
    private func clearEvictedArtworkReferences(_ refs: Set<String>) {
        guard !refs.isEmpty else { return }
        // 曲库没装好时歌曲表是空的,一行都对不上,这批引用就永远留在行上了:等装好再摘。
        guard library.isReady else {
            library.onReady { [weak self] in self?.clearEvictedArtworkReferences(refs) }
            return
        }
        let affected = library.songs.filter { song in
            guard let ref = song.coverArtFileName, !ref.isEmpty else { return false }
            return refs.contains(ref)
        }
        guard !affected.isEmpty else { return }
        let cleared = affected.map { song -> Song in
            var copy = song
            copy.coverArtFileName = nil
            return copy
        }
        let ids = Set(cleared.map(\.id))
        artworkGivenUpIDs.subtract(ids)
        sessionGivenUpIDs.subtract(ids)
        saveArtworkGivenUp()
        library.replaceSongs(cleared)
        plog("📥 Backfill: reopening \(cleared.count) rows whose cover bytes are missing")
        // 队列已标脏,`start()` 在后台执行器上重数剩余(6c)。
        markQueueDirty()
        start()
    }

    /// 引用指着封面库自己的文件、本机却读不到的歌, 摘掉引用交回补读和刮削。以前刮削
    /// 下载到的封面被封面库拒收(图不完整)时引用照样记上了, 这些歌显示默认封面, 刮削
    /// 缺失又因为引用不空一直跳过, 用户手上没有任何能修好它的操作。查文件在后台做。
    func reopenSongsWithUnreadableCoverFiles() async {
        let references = Set(library.songs.compactMap { song -> String? in
            guard let reference = song.coverArtFileName,
                  MetadataAssetStore.isLocalCoverFileName(reference) else { return nil }
            return reference
        })
        guard !references.isEmpty else { return }
        let store = artworkStore
        let missing = await Task.detached(priority: .utility) {
            references.filter {
                !store.hasReadableCoverFile(named: $0)
                    && !store.isCoverContentEvicted(named: $0)
            }
        }.value
        guard !missing.isEmpty, !Task.isCancelled else { return }
        plog("📥 Backfill: \(missing.count) cover references have no readable file on this device")
        clearEvictedArtworkReferences(missing)
    }

    private func readingEnvironment(sourceID: String? = nil) -> MetadataReadingEnvironment {
        let sourceIDs = sourceID.map { Set([$0]) } ?? activeSourceIDs
        // 读取预算沿用原来的两个集合。directFileSourceIDs 只回答「能不能白读
        // 一次完整文件」, 不该顺带把文件夹书签源提升成免网络策略的沙盒副本。
        let localIDs = offlineReadableSourceIDs().union(localFileSourceIDs())
        let offline = !sourceIDs.isEmpty && sourceIDs.isSubset(of: localIDs)
        return MetadataReadingEnvironment.current(
            playbackActive: playbackIsActive(),
            offlineSource: offline,
            // 多开读取位只对连接池型的源有意义, 而且要这一轮的源全都是 ——
            // 混进一个 SMB, 多出来的位会一起堵在它那条串行会话上。
            pooledHTTPRemoteSource: !offline
                && !sourceIDs.isEmpty
                && sourceIDs.isSubset(of: pooledHTTPRangeSourceIDs())
        )
    }

    func readingConstraint(forSource sourceID: String) -> MetadataReadingConstraint {
        _ = readingConfigurationRevision
        return MetadataBackfillExecutionPolicy.constraint(
            for: executionMode,
            environment: readingEnvironment(sourceID: sourceID),
            preference: readingMode
        )
    }

    func readingConfigurationChanged() {
        let wasPaused = !readingMode.readsAutomatically
        var resumesFromPause = false
        let mode = MetadataReadingMode.resolve(
            storedValue: UserDefaults.standard.string(forKey: MetadataBackfillExecutionPolicy.readingModeDefaultsKey),
            legacyFastEnabled: UserDefaults.standard.bool(forKey: MetadataBackfillExecutionPolicy.highPerformanceAfterScanDefaultsKey)
        )
        if mode != readingMode {
            readingMode = mode
            let now = Date()
            for sourceID in Array(readProgressAccumulator.keys) {
                readProgressAccumulator[sourceID] = MetadataReadingRate(startedAt: now)
            }
            readingProgress.removeAll()
            lastReadProgressPublishedAt = .distantPast
            plog("Backfill: reading preference -> \(mode.rawValue)")
            if !mode.readsAutomatically {
                // 切到暂停: 停掉 worker, 它会把攒下的那一批发布完再收尾。
                // 手动重读是用户主动发起的, 不在暂停范围内, 由下面的
                // configurationChanged() 原地换到最保守的预算。
                stop()
            } else if wasPaused {
                resumesFromPause = true
            }
        }
        readingConfigurationRevision += 1
        activeScheduler?.configurationChanged()
        for scheduler in batchSchedulers.values { scheduler.configurationChanged() }
        // 从暂停切回读取档位要真的重新开工; 只通知调度器不够, 暂停期间根本
        // 没有 worker 在跑。放在通知之后, 这样新 worker 看到的已经是新预算。
        if resumesFromPause { start() }
    }

    private func recordProcessingDuration(_ duration: TimeInterval) {
        guard duration.isFinite, duration >= 0 else { return }
        // React immediately to expensive parsing and recover gradually after
        // cheap reads; a single easy file cannot erase a heavy recent sample.
        recentProcessingDuration = max(duration, recentProcessingDuration * 0.8 + duration * 0.2)
        if readingEnvironment().thermalState == .serious {
            activeScheduler?.configurationChanged()
            for scheduler in batchSchedulers.values { scheduler.configurationChanged() }
        }
    }

    private func recordReadCompletion(sourceID: String) {
        let now = Date()
        readProgressAccumulator[sourceID, default: MetadataReadingRate(startedAt: now)]
            .recordCompletion(at: now)
        if now.timeIntervalSince(lastReadProgressPublishedAt) >= 2 {
            readingProgress = readProgressAccumulator
            lastReadProgressPublishedAt = now
        }
    }

    private var hasContinuedProcessingTime: Bool {
        #if os(iOS)
        continuedProcessingSession?.isGranted == true
        #else
        false
        #endif
    }

    /// Only call from a foreground user action, never from automatic upkeep
    /// or a defaults notification. The system owns progress and cancellation.
    func continueInBackgroundForUserAction() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard #available(iOS 26.0, *), UIApplication.shared.applicationState == .active,
              isRunning, continuedProcessingSession == nil else { return }
        backgroundExecutionExpired = false
        let identifier = UUID()
        let session = MetadataContinuedProcessingSession(identifier: identifier,
            total: remainingCount(forSource: userInitiatedSourceID),
            started: { [weak self] in
                self?.endBackgroundTaskIfHeld()
                self?.readingConfigurationChanged()
            }, expired: { [weak self] in
                guard let self, self.continuedProcessingSession?.identifier == identifier else { return }
                self.automaticForegroundSourceIDs.subtract(self.activeSourceIDs)
                self.automaticDeviceLocalSourceID = nil
                self.pauseUserInitiated()
                self.backgroundExecutionExpired = true
            })
        continuedProcessingSession = session
        if !session.submit() { continuedProcessingSession = nil }
        #endif
    }

    #if os(iOS)
    func beginSystemBackgroundProcessing(identifier: UUID) {
        systemProcessingSessions.insert(identifier)
        backgroundExecutionExpired = false
        endBackgroundTaskIfHeld()
    }

    func systemBackgroundProcessingExpired(identifier: UUID) {
        guard systemProcessingSessions.contains(identifier), UIApplication.shared.applicationState != .active,
              executionMode != .backgroundDuringPlayback,
              !hasContinuedProcessingTime else { return }
        backgroundExecutionExpired = true
        stop()
    }

    func endSystemBackgroundProcessing(_ identifier: UUID) {
        systemProcessingSessions.remove(identifier)
        if isRunning { beginBackgroundTaskIfNeeded() }
    }
    #endif

    /// 定期把实测读取速率和当时的限制条件打在同一行。
    ///
    /// 速率慢下来的原因有好几个互不相干的来源：读取位被压、正在播放、机器发热、
    /// 低电量。单看「慢」分不出是哪一个，凑在一行就能直接对号入座。
    private func logReadThroughputIfDue(totalCompleted: Int) {
        guard let sample = throughputSampler.record(totalCompleted: totalCompleted) else {
            return
        }
        let limits = executionLimits
        let environment = readingEnvironment()
        plog(
            "📥 Backfill throughput "
                + String(format: "%.0f", sample.itemsPerMinute) + "/min "
                + "(\(sample.processedInWindow) in "
                + String(format: "%.0f", sample.windowSeconds) + "s) "
                + "workers=\(limits.workerCount) delay=\(limits.interRequestDelay) "
                + "mode=\(readingMode.rawValue) exec=\(executionMode) "
                + "playback=\(environment.playbackActive) offline=\(environment.offlineSource) "
                + "thermal=\(environment.thermalState) lowPower=\(environment.lowPowerMode)"
        )
    }

    private func finishContinuedProcessing(success: Bool) {
        #if os(iOS)
        continuedProcessingSession?.finish(success: success)
        continuedProcessingSession = nil
        #endif
    }

    /// 一次性修复 / 迁移。它们全部需要读取已发布的 `library.songs`,
    /// 因此只在库就绪之后运行一次(D-Startup 的 S3 不变量)。
    private func runOneTimeRepairsAfterLibraryReady() {
        // 从「曲库就绪」到这里中间还等过维护账:到了这一刻曲库不在内存里的话,这些修复会在空库上跑完、
        // 各自的 done-key 永久落下。重新等就绪。
        guard library.isReady else {
            library.onReady { [weak self] in self?.runOneTimeRepairsAfterLibraryReady() }
            return
        }
        // 这些一次性修复原本写在 init 里, 抽出来之后 `defaults` 必须在本方法
        // 内重新取得 —— 仍然是同一个 `UserDefaults.standard`, 各修复的判定与
        // 落标语义不变。
        let defaults = UserDefaults.standard
        // The first deferred-retry implementation persisted every song in a
        // source snapshot after one connector failure. That inflated a three-
        // request network interruption into hundreds of visible retries. Clear
        // those ambiguous batch markers once; corrected builds persist only the
        // request that actually failed.
        let deferredBatchRepairKey = "primuse.backfillDeferredRetryReset.v2026_08_singleFailure"
        if !UserDefaults.standard.bool(forKey: deferredBatchRepairKey) {
            if !deferredRetrySongIDs.isEmpty {
                plog("📥 Backfill: clearing \(deferredRetrySongIDs.count) inflated deferred retry markers")
                mutateDeferredRetries { $0.removeAll() }
                saveDeferredRetries()
            }
            UserDefaults.standard.set(true, forKey: deferredBatchRepairKey)
        }

        // One-time migration. Earlier builds had an overly-aggressive
        // partial-merge rule that marked any song as failed when head
        // 256KB didn't yield a duration — even if a tail-fetch would
        // have recovered it (M4A with udta in head, moov at tail are
        // the common victim). Field reports surfaced ~500 stuck songs
        // per library. Wipe the persisted set so those songs get a
        // fresh attempt under the corrected logic. Versioned key
        // prevents repeating on every launch.
        // v2026_06: 回填失败判定改为「区分瞬时/永久」后,清一次旧的 failedSongIDs,
        // 让此前被瞬时错误(源未就绪等)误钉成永久失败的歌按新逻辑重试。
        let migrationKey = "primuse.backfillFailedReset.v2026_06_transientRetry"
        if !UserDefaults.standard.bool(forKey: migrationKey), !failedSongIDs.isEmpty {
            plog("📥 Backfill: wiping \(failedSongIDs.count) failedSongIDs (one-time migration: transient/permanent split)")
            failedSongIDs.removeAll()
            saveFailed()
        }

        // v2026_06b: artwork-only failures used to land in failedSongIDs, which
        // dropped the song's (already parsed) duration at flush and stuck it
        // bare — playable songs that merely lacked an embedded cover ended up
        // unplayable with no cover. Now they go to artworkGivenUpIDs instead.
        // Wipe the old persisted failures once so anything stuck purely for a
        // missing cover gets a fresh pass and keeps its duration.
        let artworkDecoupleKey = "primuse.backfillFailedReset.v2026_06b_artworkDecouple"
        if !UserDefaults.standard.bool(forKey: artworkDecoupleKey) {
            if !failedSongIDs.isEmpty {
                plog("📥 Backfill: wiping \(failedSongIDs.count) failedSongIDs (one-time: artwork/fail decouple)")
                failedSongIDs.removeAll()
                saveFailed()
            }
            UserDefaults.standard.set(true, forKey: artworkDecoupleKey)
        }
        UserDefaults.standard.set(true, forKey: migrationKey)

        // Second one-time migration. The previous backfill stamped
        // many songs with SFB's truncated-head duration estimate
        // (typically 6–12 s for raw MP3s without XING/LAME, since
        // SFB only saw the first 256 KB). Sweep the library for
        // songs whose stored duration is < half what (fileSize ×
        // 8 / bitRate) predicts, reset their duration to 0, and
        // clear any matching failed mark so they re-enter the
        // queue. The corrected `correctedDuration` helper now
        // overwrites bogus parser values on the next pass.
        let durationFixKey = "primuse.backfillFailedReset.v2026_05_truncatedDuration"
        if !UserDefaults.standard.bool(forKey: durationFixKey) {
            var resetSongs: [Song] = []
            for song in library.songs {
                guard let bitRate = song.bitRate, bitRate > 0,
                      song.fileSize > Self.legacyTruncatedDurationFileSizeFloor,
                      song.duration > 0 else { continue }
                let bytesPerSec = Double(bitRate) * 125.0
                let estimatedFromFileSize = Double(song.fileSize) / bytesPerSec
                if song.duration < estimatedFromFileSize * 0.5 {
                    var copy = song
                    copy.duration = 0
                    resetSongs.append(copy)
                    failedSongIDs.remove(song.id)
                }
            }
            if !resetSongs.isEmpty {
                plog("📥 Backfill: resetting \(resetSongs.count) songs with truncated-head duration to re-trigger backfill")
                library.replaceSongs(resetSongs)
                saveFailed()
            }
            UserDefaults.standard.set(true, forKey: durationFixKey)
        }

        // Third one-time migration. Some older backfill results stored
        // `bitRate = 0` alongside the truncated-head MP3 duration, so
        // the previous sweep (which required a parsed bitrate) missed
        // exactly the field-reported shape: 3-5 MB MP3s saved as
        // 10-15 second tracks. Use the same conservative 192kbps
        // fallback as `correctedDuration` and reset only when the saved
        // duration is less than half the file-size estimate.
        let durationFallbackFixKey = "primuse.backfillFailedReset.v2026_05_truncatedDurationFallbackBitrate"
        if !UserDefaults.standard.bool(forKey: durationFallbackFixKey) {
            var resetSongs: [Song] = []
            for song in library.songs {
                guard song.fileFormat == .mp3,
                      (song.bitRate ?? 0) <= 0,
                      song.fileSize > Self.legacyTruncatedDurationFileSizeFloor,
                      song.duration > 0 else { continue }
                let bytesPerSec = Double(Self.defaultMP3Bitrate) * 125.0
                let estimatedFromFileSize = Double(song.fileSize) / bytesPerSec
                if song.duration < estimatedFromFileSize * 0.5 {
                    var copy = song
                    copy.duration = 0
                    resetSongs.append(copy)
                    failedSongIDs.remove(song.id)
                }
            }
            if !resetSongs.isEmpty {
                plog("📥 Backfill: resetting \(resetSongs.count) MP3 songs with truncated duration + missing bitrate")
                library.replaceSongs(resetSongs)
                saveFailed()
            }
            UserDefaults.standard.set(true, forKey: durationFallbackFixKey)
        }

        // Fourth one-time migration. Playback used to let SFB rewrite
        // cloud-stream duration from partial Range reads, so a healthy
        // 2-4 minute MP3 could regress back to ~8 seconds after the
        // previous migrations had already run. Reset every implausibly
        // short MP3 again, using parsed bitrate when available and the
        // conservative 192kbps fallback otherwise.
        let streamRewriteFixKey = "primuse.backfillFailedReset.v2026_05_streamDurationRewrite"
        if !UserDefaults.standard.bool(forKey: streamRewriteFixKey) {
            var resetSongs: [Song] = []
            for song in library.songs {
                guard song.fileFormat == .mp3,
                      song.fileSize > Self.legacyTruncatedDurationFileSizeFloor,
                      song.duration > 0 else { continue }
                let effectiveBitRate = (song.bitRate ?? 0) > 0 ? song.bitRate! : Self.defaultMP3Bitrate
                let estimatedFromFileSize = Double(song.fileSize) / (Double(effectiveBitRate) * 125.0)
                if estimatedFromFileSize > 30, song.duration < estimatedFromFileSize * 0.5 {
                    var copy = song
                    copy.duration = 0
                    resetSongs.append(copy)
                    failedSongIDs.remove(song.id)
                }
            }
            if !resetSongs.isEmpty {
                plog("📥 Backfill: resetting \(resetSongs.count) MP3 songs after partial stream duration rewrite")
                library.replaceSongs(resetSongs)
                saveFailed()
            }
            UserDefaults.standard.set(true, forKey: streamRewriteFixKey)
        }

        // Fifth one-time migration. FLAC backfill used to rely entirely on
        // AVFoundation reading a truncated 256KB temp file. Field reports from
        // OneDrive showed those rows being marked failed because duration stayed
        // at 0. The reader now parses FLAC STREAMINFO directly from the header,
        // so clear failed marks for duration-less FLAC rows and let them retry.
        let flacStreamInfoFixKey = "primuse.backfillFailedReset.v2026_06_flacStreamInfo"
        if !UserDefaults.standard.bool(forKey: flacStreamInfoFixKey) {
            let flacIDs = Set(library.songs.lazy.filter {
                $0.fileFormat == .flac && $0.duration <= 0
            }.map(\.id))
            let resetIDs = failedSongIDs.intersection(flacIDs)
            if !resetIDs.isEmpty {
                failedSongIDs.subtract(resetIDs)
                saveFailed()
                plog("📥 Backfill: clearing \(resetIDs.count) failed FLAC rows for STREAMINFO retry")
            }
            UserDefaults.standard.set(true, forKey: flacStreamInfoFixKey)
        }

        // Sixth one-time migration. Before partial ID3 results were persisted,
        // an MP3 whose title/artist parsed correctly but whose duration did not
        // was pinned in failedSongIDs forever. Give those rows one fresh pass:
        // the native TIT2/TPE1/TALB reader can now recover their text, and the
        // worker saves that text even if duration remains unavailable.
        let partialID3FixKey = "primuse.backfillFailedReset.v2026_07_partialID3Text"
        if !UserDefaults.standard.bool(forKey: partialID3FixKey) {
            let mp3IDs = Set(library.songs.lazy.filter {
                $0.fileFormat == .mp3
            }.map(\.id))
            let resetIDs = failedSongIDs.intersection(mp3IDs)
            if !resetIDs.isEmpty {
                failedSongIDs.subtract(resetIDs)
                sessionGivenUpIDs.subtract(resetIDs)
                titleCheckedIDs.subtract(resetIDs)
                for id in resetIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveTitleChecked()
                plog("📥 Backfill: clearing \(resetIDs.count) failed MP3 rows for partial ID3 text retry")
            }
            UserDefaults.standard.set(true, forKey: partialID3FixKey)
        }

        // Seventh one-time migration. AVFoundation reports the duration of a
        // truncated WAV Range temp file from the bytes physically present,
        // commonly 0.495 s for our 256 KB head. WAVEHeaderParser now uses the
        // complete byte count advertised by the RIFF `data` chunk. Reset only
        // the unmistakable old signature on backfillable remote sources so a
        // genuinely short local sound effect is never touched.
        let waveDurationFixKey = "primuse.backfillReset.v2026_07_waveRangeDuration"
        if !UserDefaults.standard.bool(forKey: waveDurationFixKey) {
            let sourceIDs = backfillableSourceIDs()
            var resetSongs: [Song] = []
            for song in library.songs {
                guard sourceIDs.contains(song.sourceID),
                      song.fileFormat == .wav,
                      song.fileSize > Self.legacyTruncatedDurationFileSizeFloor,
                      song.duration > 0,
                      song.duration < 1.5 else { continue }
                var copy = song
                copy.duration = 0
                resetSongs.append(copy)
                failedSongIDs.remove(song.id)
                sessionGivenUpIDs.remove(song.id)
                titleCheckedIDs.remove(song.id)
                transientFailureCounts[song.id] = nil
            }
            if !resetSongs.isEmpty {
                plog("📥 Backfill: resetting \(resetSongs.count) remote WAV rows with truncated Range duration")
                library.replaceSongs(resetSongs)
                saveFailed()
                saveTitleChecked()
            }
            UserDefaults.standard.set(true, forKey: waveDurationFixKey)
        }

        // Eighth one-time migration. WebDAV/OpenList proxies that ignored a
        // Range request used to feed an invalid whole response into metadata
        // backfill, and those duration-less rows could already be persisted as
        // failed. Metadata reads now consume a bounded head/tail window without
        // weakening playback Range validation, so give only still-bare songs
        // from backfillable sources one fresh attempt under the corrected path.
        let rangeIgnoringProxyFixKey = "primuse.backfillFailedReset.v2026_08_rangeIgnoringProxy"
        if !UserDefaults.standard.bool(forKey: rangeIgnoringProxyFixKey) {
            let sourceIDs = backfillableSourceIDs()
            let retryIDs = Set(library.songs.lazy.filter {
                sourceIDs.contains($0.sourceID) && $0.duration <= 0
            }.map(\.id))
            let resetIDs = failedSongIDs.intersection(retryIDs)
            if !resetIDs.isEmpty {
                failedSongIDs.subtract(resetIDs)
                sessionGivenUpIDs.subtract(resetIDs)
                titleCheckedIDs.subtract(resetIDs)
                for id in resetIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveTitleChecked()
                plog("📥 Backfill: clearing \(resetIDs.count) failed rows for Range-ignoring proxy retry")
            }
            UserDefaults.standard.set(true, forKey: rangeIgnoringProxyFixKey)
        }

        // Ninth one-time migration. A bounded MP3 header can expose a valid
        // MPEG bitrate without carrying a Xing/VBRI duration. Older backfill
        // code marked that row failed before its file-size/bitrate estimate
        // ran, so it stayed on "details unavailable" even though the stream
        // itself was valid. Retry only the rows that already have enough
        // technical evidence for the corrected path; corrupt/unknown payloads
        // remain failed instead of receiving a fabricated duration.
        let mp3BitrateDurationFixKey = "primuse.backfillFailedReset.v2026_08_mp3BitrateDuration"
        if !UserDefaults.standard.bool(forKey: mp3BitrateDurationFixKey) {
            let sourceIDs = backfillableSourceIDs()
            let retryIDs = Set(library.songs.lazy.filter {
                sourceIDs.contains($0.sourceID)
                    && $0.fileFormat == .mp3
                    && $0.duration <= 0
                    && $0.fileSize > Self.legacyTruncatedDurationFileSizeFloor
                    && ($0.bitRate ?? 0) > 0
            }.map(\.id))
            let resetIDs = failedSongIDs.intersection(retryIDs)
            if !resetIDs.isEmpty {
                failedSongIDs.subtract(resetIDs)
                sessionGivenUpIDs.subtract(resetIDs)
                titleCheckedIDs.subtract(resetIDs)
                for id in resetIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveTitleChecked()
                plog("📥 Backfill: clearing \(resetIDs.count) failed MP3 rows for bitrate duration recovery")
            }
            UserDefaults.standard.set(true, forKey: mp3BitrateDurationFixKey)
        }

        // Tenth one-time migration. Authenticated WebDAV sources can
        // redirect a media GET to an object-store/CDN endpoint. Older sessions
        // intentionally stopped at that cross-endpoint 302 and persisted a
        // metadata-backfill failure mark for an otherwise playable MP3. The transport now follows
        // read-only media redirects after removing source credentials, so give
        // still-bare remote MP3 rows one fresh pass.
        let webDAVMediaRedirectFixKey = "primuse.backfillFailedReset.v2026_08_webDAVMediaRedirect"
        if !UserDefaults.standard.bool(forKey: webDAVMediaRedirectFixKey) {
            let sourceIDs = backfillableSourceIDs()
            let retryIDs = Set(library.songs.lazy.filter {
                sourceIDs.contains($0.sourceID)
                    && $0.fileFormat == .mp3
                    && $0.duration <= 0
                    && $0.fileSize > 0
            }.map(\.id))
            let resetIDs = failedSongIDs.intersection(retryIDs)
            if !resetIDs.isEmpty {
                failedSongIDs.subtract(resetIDs)
                sessionGivenUpIDs.subtract(resetIDs)
                titleCheckedIDs.subtract(resetIDs)
                for id in resetIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveTitleChecked()
                plog("📥 Backfill: clearing \(resetIDs.count) failed remote MP3 rows for media-redirect retry")
            }
            UserDefaults.standard.set(true, forKey: webDAVMediaRedirectFixKey)
        }

        // The legacy failure set mixed stale successes, temporary source
        // outages, unknown durations and real parser failures. Split only the
        // cases supported by current row data: completed rows are cleared,
        // stream/complete-file-decoder rows become playable-incomplete, and
        // ambiguous rows receive one fresh bounded read for classification.
        // No Song field or remote object is changed by this migration.
        let detailsStateMigrationKey = "primuse.backfillState.v2026_08_detailsState"
        if !UserDefaults.standard.bool(forKey: detailsStateMigrationKey) {
            let songsByID = Dictionary(uniqueKeysWithValues: library.songs.map { ($0.id, $0) })
            var completedCount = 0
            var incompleteCount = 0
            var retryCount = 0
            for id in failedSongIDs.members() {
                guard let song = songsByID[id] else {
                    failedSongIDs.remove(id)
                    continue
                }
                if song.duration > 0 {
                    failedSongIDs.remove(id)
                    completedCount += 1
                } else if song.isStreamDescriptor || song.fileFormat.requiresFFmpeg {
                    failedSongIDs.remove(id)
                    incompleteSongIDs.insert(id)
                    incompleteCount += 1
                } else {
                    failedSongIDs.remove(id)
                    titleCheckedIDs.remove(id)
                    retryCount += 1
                }
            }

            let suspiciousTitleIDs = Set(library.songs.lazy.filter {
                $0.userMetadataEditedAt == nil
                    && !ServerCatalogMetadataInspectionPolicy.hasUsableTitle($0.title)
            }.map(\.id))
            titleCheckedIDs.subtract(suspiciousTitleIDs)
            saveFailed()
            saveTitleChecked()
            UserDefaults.standard.set(true, forKey: detailsStateMigrationKey)
            plog(
                "📥 Backfill: migrated legacy details state "
                    + "(completed=\(completedCount) incomplete=\(incompleteCount) "
                    + "retry=\(retryCount) suspiciousTitles=\(suspiciousTitleIDs.count))"
            )
        }

        // Standalone DTS rows that were previously inspected from a bounded
        // prefix were persisted as playable-but-incomplete because the prefix
        // cannot expose the stream's total frame count. MusicLibrary repairs
        // their duration from the complete remote byte count before this
        // service is constructed; clear the stale technical-failure state once
        // so those rows do not remain permanently excluded from normal status.
        let dtsDurationStateRepairKey = "primuse.backfillState.v2026_08_dtsDuration"
        if !defaults.bool(forKey: dtsDurationStateRepairKey) {
            let completedDTSIDs = Set(library.songs.lazy.filter { song in
                song.fileFormat == .dts
                    && song.duration.isFinite
                    && song.duration > 0
                    && AudioDurationPolicy.provisionalStandaloneDTSDuration(
                        fileSize: song.fileSize,
                        bitRateKbps: song.bitRate,
                        fileExtension: (song.filePath as NSString).pathExtension
                    ) != nil
            }.map(\.id))
            let staleStateIDs = completedDTSIDs.intersection(
                incompleteSongIDs.union(failedSongIDs)
            )
            if !staleStateIDs.isEmpty {
                incompleteSongIDs.subtract(staleStateIDs)
                failedSongIDs.subtract(staleStateIDs)
                for id in staleStateIDs { diagnosticRecords[id] = nil }
                saveFailed()
                saveDiagnostics()
                markQueueDirty()
                plog("📥 Backfill: cleared stale DTS duration state for \(staleStateIDs.count) song(s)")
            }
            defaults.set(true, forKey: dtsDurationStateRepairKey)
        }

        // Remote rows produced by the lossy-title path could be locked in both
        // titleCheckedIDs and incompleteSongIDs. Retry suspicious titles once
        // with the raw-ID3/filename policy, and retry incomplete remote MP3s
        // with the expanded MPEG-frame probe and bounded duration fallback.
        let cloudTitleAndDurationFixKey = "primuse.backfillState.v2026_08_cloudTitleAndDuration"
        if !UserDefaults.standard.bool(forKey: cloudTitleAndDurationFixKey) {
            let sourceIDs = backfillableSourceIDs()
            let retryIDs = Set(library.songs.lazy.filter { song in
                guard sourceIDs.contains(song.sourceID),
                      song.userMetadataEditedAt == nil else {
                    return false
                }
                let suspiciousTitle = MediaMetadataTextRepair.isSuspicious(song.title)
                    || TextEncodingRepair.requiresRawByteVerification(song.title)
                let incompleteMP3 = song.fileFormat == .mp3
                    && song.duration <= 0
                    && self.incompleteSongIDs.contains(song.id)
                return suspiciousTitle || incompleteMP3
            }.map(\.id))
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                incompleteSongIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                titleCheckedIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveTitleChecked()
                plog("📥 Backfill: retrying \(retryIDs.count) remote rows for cloud title/duration repair")
            }
            UserDefaults.standard.set(true, forKey: cloudTitleAndDurationFixKey)
        }

        // 半小时上下的 fast-start m4a/m4b 以前只读 256 KB 首段, moov 放不下时一个标签都
        // 读不出来, 行被记成「读不全」或「读不了」后就再不重读 —— 有声书里时长长的那几集
        // 因此没有流派、专辑, 留在了音乐里。现在按 moov 的长度声明补读, 这些行各再读一次。
        let isoMoovHeadFixKey = "primuse.backfillState.v2026_10_isoMoovHead"
        if !UserDefaults.standard.bool(forKey: isoMoovHeadFixKey) {
            let sourceIDs = backfillableSourceIDs()
            let stuckIDs = incompleteSongIDs.union(failedSongIDs)
            let retryIDs = Set(library.songs.lazy.filter { song in
                stuckIDs.contains(song.id)
                    && sourceIDs.contains(song.sourceID)
                    && song.userMetadataEditedAt == nil
                    && RemoteMetadataInspectionPolicy.tailStrategy(
                        fileExtension: song.fileFormat.rawValue,
                        isExplicitReread: false
                    ) == .isoBaseMedia
            }.map(\.id))
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                incompleteSongIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                titleCheckedIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveTitleChecked()
                markQueueDirty()
                plog("📥 Backfill: retrying \(retryIDs.count) ISO rows whose moov outgrew the head read")
            }
            UserDefaults.standard.set(true, forKey: isoMoovHeadFixKey)
        }

        // 整本书的 m4b/m4a 常把 moov 放在几 GB 的 mdat 之后, 或者 moov 比 4 MB 的尾部窗口还大:
        // 首尾两段都够不着, 读完记成「读不全」(没有时长)后就再不重读。后来改成顺着顶层 box 链
        // 找 moov, 但已经记成读不全的行没有重开; 这次又认了文件头垫着 ID3v2、没有 ftyp 的老
        // QuickTime 文件。还没有时长的这类行各再读一次; 仍读不出的照旧记回原来的状态, 不会每轮重下。
        let isoMoovBeyondWindowsFixKey = "primuse.backfillState.v2026_11_isoMoovBeyondWindows"
        if !UserDefaults.standard.bool(forKey: isoMoovBeyondWindowsFixKey) {
            let sourceIDs = backfillableSourceIDs()
            let stuckIDs = incompleteSongIDs.union(failedSongIDs)
            let retryIDs = Set(library.songs.lazy.filter { song in
                stuckIDs.contains(song.id)
                    && song.duration <= 0
                    && sourceIDs.contains(song.sourceID)
                    && song.userMetadataEditedAt == nil
                    && RemoteMetadataInspectionPolicy.tailStrategy(
                        fileExtension: song.fileFormat.rawValue,
                        isExplicitReread: false
                    ) == .isoBaseMedia
            }.map(\.id))
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                incompleteSongIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveRetryCounts()
                markQueueDirty()
                plog("📥 Backfill: retrying \(retryIDs.count) ISO rows without duration for moov beyond the head/tail windows")
            }
            UserDefaults.standard.set(true, forKey: isoMoovBeyondWindowsFixKey)
        }

        // Track artist used to have no independent completion marker. A FLAC
        // row could therefore be considered complete as soon as STREAMINFO
        // supplied duration, even when its Vorbis comments were beyond the
        // first 256 KB. Reconcile the queue once and reopen only failed remote
        // FLAC rows that still have no artist; successful absence is persisted
        // by artistCheckedIDs after the new bounded inspection.
        let remoteFLACArtistFixKey = "primuse.backfillState.v2026_08_remoteFLACArtist"
        if !UserDefaults.standard.bool(forKey: remoteFLACArtistFixKey) {
            let missingArtistIDs = Set(library.songs.lazy.filter { song in
                song.fileFormat == .flac
                    && !Self.hasVisibleContent(song.artistName)
            }.map(\.id))
            let retryIDs = failedSongIDs.intersection(missingArtistIDs)
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                artistCheckedIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveInspectionState()
                plog("📥 Backfill: reopening \(retryIDs.count) remote FLAC rows for artist repair")
            }
            markQueueDirty()
            UserDefaults.standard.set(true, forKey: remoteFLACArtistFixKey)
        }

        // FLAC and ISO-base-media covers used to be inspected only when some
        // unrelated field (most often duration or artist) was also missing.
        // Reconcile once so existing duration-complete rows get the same single
        // embedded-artwork attempt as newly scanned files.
        let embeddedArtworkFixKey = "primuse.backfillState.v2026_08_embeddedArtworkFormats"
        if !UserDefaults.standard.bool(forKey: embeddedArtworkFixKey) {
            markQueueDirty()
            UserDefaults.standard.set(true, forKey: embeddedArtworkFixKey)
        }

        // The bounded reader now understands the tag containers used by the
        // custom decoder formats. Reopen those remote rows once so an older
        // title/artwork-complete marker cannot hide newly readable album,
        // artist, track, lyrics, ReplayGain, or artwork fields.
        let expandedTagFormatsKey = "primuse.backfillState.v2026_08_expandedTagContainers"
        if !UserDefaults.standard.bool(forKey: expandedTagFormatsKey) {
            let formats: Set<AudioFormat> = [
                .ape, .wv, .mpc, .tta,
                .ogg, .opus, .speex,
                .wma, .dsf, .dff,
                .wav, .aiff, .aif,
            ]
            let sourceIDs = backfillableSourceIDs()
            let retryIDs = Set(library.songs.lazy.filter {
                sourceIDs.contains($0.sourceID) && formats.contains($0.fileFormat)
            }.map(\.id))
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                incompleteSongIDs.subtract(retryIDs)
                sourceIssueSongIDs.subtract(retryIDs)
                artworkGivenUpIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                sessionNetworkParkedIDs.subtract(retryIDs)
                sessionStallParkedIDs.subtract(retryIDs)
                lastProcessedSnapshotIDs.subtract(retryIDs)
                mutateDeferredRetries { $0.subtract(retryIDs) }
                titleCheckedIDs.subtract(retryIDs)
                albumArtistCheckedIDs.subtract(retryIDs)
                albumArtistRecheckedIDs.subtract(retryIDs)
                artistCheckedIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveArtworkGivenUp()
                saveDeferredRetries()
                saveInspectionState()
                saveRetryCounts()
                plog("📥 Backfill: reopening \(retryIDs.count) rows for expanded tag containers")
            }
            markQueueDirty()
            UserDefaults.standard.set(true, forKey: expandedTagFormatsKey)
        }

        // Apple-produced M4A/ALAC files can store the song name only in an
        // iTunes or QuickTime metadata key that older readers skipped when
        // `commonKey` was nil. Reopen only untouched, non-CUE rows that still
        // carry a filename-derived title.
        let formatSpecificTitleKey = "primuse.backfillState.v2026_08_formatSpecificTitles"
        if !UserDefaults.standard.bool(forKey: formatSpecificTitleKey) {
            let sourceIDs = backfillableSourceIDs()
            let formats: Set<AudioFormat> = [.m4a, .alac]
            let retryIDs = Set(library.songs.lazy.filter { song in
                sourceIDs.contains(song.sourceID)
                    && formats.contains(song.fileFormat)
                    && MetadataTitleResolutionPolicy.shouldReinspectFileNameFallback(
                        currentTitle: song.title,
                        filePath: song.filePath,
                        userEdited: song.userMetadataEditedAt != nil,
                        isCueTrack: song.isCueTrack
                    )
            }.map(\.id))
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                incompleteSongIDs.subtract(retryIDs)
                sourceIssueSongIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                sessionNetworkParkedIDs.subtract(retryIDs)
                sessionStallParkedIDs.subtract(retryIDs)
                lastProcessedSnapshotIDs.subtract(retryIDs)
                mutateDeferredRetries { $0.subtract(retryIDs) }
                titleCheckedIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveDeferredRetries()
                saveInspectionState()
                saveRetryCounts()
                plog("📥 Backfill: reopening \(retryIDs.count) ISO media rows for embedded titles")
            }
            markQueueDirty()
            UserDefaults.standard.set(true, forKey: formatSpecificTitleKey)
        }

        // Rows whose title tag merely repeats the artist ("王菲 (1)" twice,
        // written by download tools that rename duplicates) were stored before
        // the copy counter was recognized. Re-read only untouched rows whose
        // filename still has an "a - b" pair the policy can check.
        let duplicatedArtistTitleKey = "primuse.backfillState.v2026_09_duplicatedArtistCopyCounter"
        if !UserDefaults.standard.bool(forKey: duplicatedArtistTitleKey) {
            let sourceIDs = backfillableSourceIDs()
            let retryIDs = Set(library.songs.lazy.filter { song in
                guard sourceIDs.contains(song.sourceID),
                      song.userMetadataEditedAt == nil, !song.isCueTrack,
                      let artist = song.artistName,
                      song.title.compare(artist, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
                else { return false }
                let stem = ((song.filePath as NSString).lastPathComponent as NSString).deletingPathExtension
                return stem.contains(" - ") || stem.contains(" _ ")
                    || stem.contains(" – ") || stem.contains(" — ")
            }.map(\.id))
            if !retryIDs.isEmpty {
                failedSongIDs.subtract(retryIDs)
                incompleteSongIDs.subtract(retryIDs)
                sourceIssueSongIDs.subtract(retryIDs)
                sessionGivenUpIDs.subtract(retryIDs)
                sessionNetworkParkedIDs.subtract(retryIDs)
                sessionStallParkedIDs.subtract(retryIDs)
                lastProcessedSnapshotIDs.subtract(retryIDs)
                mutateDeferredRetries { $0.subtract(retryIDs) }
                titleCheckedIDs.subtract(retryIDs)
                artistCheckedIDs.subtract(retryIDs)
                for id in retryIDs { transientFailureCounts[id] = nil }
                saveFailed()
                saveDeferredRetries()
                saveInspectionState()
                saveRetryCounts()
                plog("📥 Backfill: reopening \(retryIDs.count) rows whose title repeats the artist")
            }
            markQueueDirty()
            UserDefaults.standard.set(true, forKey: duplicatedArtistTitleKey)
        }

        // 封面落在 head/tail 两个有界窗口之外时(超过 4 MB 上限的 ID3 标签、
        // 夹在中段的 moov 等), 这首歌以前会被直接记进 artworkGivenUpIDs
        // 永久跳过。同一张专辑的标签由同一个工具写出、布局一致, 于是整张
        // 专辑集体没有封面, 而「重新读取标签」走的是同一条有界路径, 救不
        // 回来。现在本地源会在放弃之前完整读一次文件 —— 清一次旧集合, 让此前
        // 被永久跳过的歌重新试一遍。远端源后来改成不为封面整首下载: 有界窗口
        // 没看全的记进 `playbackArtworkIDs`, 等播放缓存里那份整首文件。
        let artworkCompleteReadKey = "primuse.backfillState.v2026_09_artworkCompleteRead"
        if !UserDefaults.standard.bool(forKey: artworkCompleteReadKey) {
            if !artworkGivenUpIDs.isEmpty {
                plog("📥 Backfill: reopening \(artworkGivenUpIDs.count) rows given up on embedded artwork")
                artworkGivenUpIDs.removeAll()
                saveArtworkGivenUp()
            }
            markQueueDirty()
            UserDefaults.standard.set(true, forKey: artworkCompleteReadKey)
        }

        // 旧队列可能已把「有时长但缺封面」的本地/群晖条目记为完成。
        // 只重算待办, 保留实际读过却没有封面的记录, 避免整库重复读取。
        let bareSourceArtworkKey = "primuse.backfillState.v2026_10_bareSourceArtwork"
        if !defaults.bool(forKey: bareSourceArtworkKey) {
            markQueueDirty()
            defaults.set(true, forKey: bareSourceArtworkKey)
        }

        let waveChunkRepairKey = "primuse.backfillState.v2026_11_waveTagChunks"
        if !defaults.bool(forKey: waveChunkRepairKey) {
            let remoteFiles = backfillableSourceIDs().subtracting(directFileSourceIDs())
                .subtracting(containerCodecOnlySourceIDs())
            let retryIDs = Set(library.songs.lazy.filter { song in
                song.fileFormat == .wav && remoteFiles.contains(song.sourceID)
                    && !song.isCueTrack && song.userMetadataEditedAt == nil
                    && (!Self.hasVisibleContent(song.artistName) || !Self.hasVisibleContent(song.albumTitle)
                        || Self.needsEmbeddedArtworkBackfill(song))
                    && (self.titleCheckedIDs.contains(song.id) || self.failedSongIDs.contains(song.id)
                        || self.artworkGivenUpIDs.contains(song.id))
            }.map(\.id))
            if !retryIDs.isEmpty {
                discardPersistedSongIDs(retryIDs)
                artworkGivenUpIDs.subtract(retryIDs)
                deferredArtworkIDs.subtract(retryIDs)
                playbackArtworkIDs.subtract(retryIDs)
                scheduleStatePersistence()
                markQueueDirty()
            }
            defaults.set(true, forKey: waveChunkRepairKey)
        }

        // Older capacity cleanup erased the cover reference as well as its
        // bytes. Only already-inspected, artwork-only rows move to on-play
        // recovery; unfinished titles, durations and other tags keep their queue.
        deferInspectedArtworkOnlyRows()
    }

    @discardableResult
    func deferInspectedArtworkOnlyRows() -> Task<Void, Never>? {
        inspectedArtworkDeferralTask?.cancel()
        inspectedArtworkDeferralTask = nil
        let readable = backfillableSourceIDs().intersection(manuallyReadableSourceIDs())
        guard !readable.isEmpty, !titleCheckedIDs.isEmpty else { return nil }
        let songs = library.songs
        let store = maintenance
        let peerCovers = peerCoverKeyBySongID
        let workReasons = makeRowWorkReasons()
        inspectedArtworkDeferralTask = Task { [weak self] in
            let scan = Task.detached(priority: .utility) {
                var ids = Set<String>()
                Self.forEachWithMaintenance(songs, store: store, where: { song in
                    readable.contains(song.sourceID) && !song.isCueTrack && !song.isStreamDescriptor
                        && peerCovers[song.id] == nil
                }) { song, row in
                    if row.flags.contains(.titleChecked), workReasons(song, row) == .artwork { ids.insert(song.id) }
                    return true
                }
                return Task.isCancelled ? Set<String>() : ids
            }
            let candidates = await withTaskCancellationHandler {
                await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.inspectedArtworkDeferralTask = nil
            // 筛选期间可能换源、补好标签或收到同伴封面, 只应用仍满足条件的结果。
            let currentSources = self.backfillableSourceIDs().intersection(self.manuallyReadableSourceIDs())
            let currentReasons = self.makeWorkReasonsPredicate()
            let ids = candidates.filter { id in
                guard self.titleCheckedIDs.contains(id), self.peerCoverKeyBySongID[id] == nil,
                      let song = self.library.storedSong(id: id) else { return false }
                return currentSources.contains(song.sourceID)
                    && !song.isCueTrack && !song.isStreamDescriptor
                    && currentReasons(song) == .artwork
            }
            guard !ids.isEmpty else { return }
            self.deferredArtworkIDs.formUnion(ids)
            self.artworkGivenUpIDs.formUnion(ids)
            self.saveArtworkGivenUp()
            self.markQueueDirty()
            plog("Backfill: deferred \(ids.count) inspected artwork-only rows until playback or explicit reread")
        }
        return inspectedArtworkDeferralTask
    }

    static func observeReadingConfigurationChanges(
        center: NotificationCenter = .default,
        didChange: @escaping @MainActor @Sendable (Notification.Name) -> Void
    ) -> [NSObjectProtocol] {
        // ProcessInfo starts thermal monitoring on the first state access.
        _ = ProcessInfo.processInfo.thermalState
        return [UserDefaults.didChangeNotification,
         ProcessInfo.thermalStateDidChangeNotification,
         Notification.Name.NSProcessInfoPowerStateDidChange].map { name in
            // MusicKit can post defaults changes while holding a lock needed
            // by the main thread. A main OperationQueue would synchronously
            // wait for that thread before our callback could enqueue its Task.
            center.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in didChange(name) }
            }
        }
    }

    /// Changes future dispatch cadence without discarding queue state. Moving
    /// into real background playback also releases the short UIKit assertion
    /// so its expiration cannot stop an audio-backed execution window.
    func setExecutionMode(_ mode: MetadataBackfillExecutionMode) {
        #if os(iOS)
        if MetadataBackfillExecutionPolicy.clearsBackgroundExpiration(entering: mode) {
            backgroundExecutionExpired = false
        }
        #endif
        guard executionMode != mode else { return }
        executionMode = mode
        readingConfigurationChanged()
        if mode == .backgroundDuringPlayback {
            // Real background audio already keeps the process eligible to run.
            // Holding a short UIApplication assertion here would make its
            // expiration handler stop an otherwise healthy slow queue at the
            // ~30 second boundary.
            endBackgroundTaskIfHeld()
        } else if isRunning {
            beginBackgroundTaskIfNeeded()
        }
        plog("📥 Backfill: execution mode -> \(String(describing: mode))")
    }

    /// Start (or resume) backfill. Idempotent — if a worker is already
    /// running this is a no-op. A durable clean state returns before touching
    /// the library array. Wi-Fi-only gating remains enforced before dispatch.
    func start() {
        start(countingRemainingRows: true)
    }

    /// `countingRemainingRows` 为 false:剩余数刚在后台执行器上对过账(见 `countRemainingRowsOffTheMainActorIfNeeded`),直接用。
    /// `remainingInSnapshot`:那一轮没落地时它的快照里还剩几首,只用来判断有没有活儿。
    private func start(countingRemainingRows: Bool, remainingInSnapshot: Int? = nil) {
        // Stage 2: 库异步发布。就绪之前 `hasPendingWork` 与剩余计数都算在空
        // 模型上, 这一轮会被当成"没有待办"直接收尾 (并清掉续跑状态)。改为
        // 等发布后重试; 下面 `worker == nil` 的幂等守卫让重复注册无害。模型不在内存里而目录答得了时不等(S7f)。
        guard libraryAnswersForBackfill else {
            if !library.isUsable { library.onUsable { [weak self] in self?.start() } } else { library.onReady { [weak self] in self?.start() } }
            return
        }
        // 账在目录里、还没接上:这时看到的是空账,会把读过的歌全当成没读。接上后再开工。
        guard maintenance.isReady else {
            if !startRequestedBeforeMaintenanceReady {
                startRequestedBeforeMaintenanceReady = true
                whenMaintenanceStateReady { [weak self] in
                    self?.startRequestedBeforeMaintenanceReady = false
                    self?.start()
                }
            }
            return
        }
        #if os(iOS)
        guard !backgroundExecutionExpired || UIApplication.shared.applicationState == .active else { return }
        #endif
        // 用户把自动标签读取关掉了。手动单首/单源重读走自己的入口, 不受影响。
        guard readingMode.readsAutomatically
                || !MetadataBackfillExecutionPolicy.honoursPausedPreference(executionMode) else {
            plog("📥 Backfill: skip (tag reading paused by the user)")
            return
        }
        if library.isReady, !(library.songModelResidencyEnabled && (executionMode == .background || executionMode == .backgroundDuringPlayback)) {
            repairMergedSynchronizedLyricsIfNeeded()
        }
        guard worker == nil else {
            // Worker still in flight — common during initial scan when
            // multiple onChange events fire. Logging was added because
            // a "spinner never stops" report initially looked like
            // start() wasn't being called at all.
            plog("📥 Backfill: skip (worker already running, gen=\(workerGeneration))")
            return
        }
        guard hasPendingWork else {
            finishContinuedProcessing(success: true)
            return
        }
        // 剩余数不在主线程上整库折一遍(5.5 万首时每回到前台主线程卡 0.3–0.6 s):对不上此刻就先在后台执行器上
        // 对账,对完再进来。
        if countingRemainingRows {
            // 已经在数了:数完会再进来。
            guard pendingCountedStart == nil else { return }
            if let counting = countRemainingRowsOffTheMainActorIfNeeded(
                force: queueNeedsRefresh || reconciledQueueGeneration != queueMutationGeneration,
                then: { service, landing in
                    service.pendingCountedStart = nil
                    // 每次触发至多数一次,这里只进不数剩余的那一条路,所以不会在一直变的曲库上转圈。
                    // 没落地的(数的时候队列又被标脏、被更新的一轮顶替、或者输入变了):先看一眼现成的结果;
                    // 对不上而那份快照里还有没读的,照样开工(有活儿这一点不因为晚了一点就错:读掉它们的只有
                    // 工作线程,它没在跑),界面上的数等下一次落地;快照里一首不剩就这一次不开工,队列保持原样
                    // (脏着的仍然脏着),等下一次触发再数 —— 同以前数不出来时。
                    if landing.applied || service.applyCachedRemainingCountsIfCurrent() {
                        service.start(countingRemainingRows: false)
                    } else if let remaining = landing.remainingInSnapshot, remaining > 0 {
                        service.start(countingRemainingRows: false, remainingInSnapshot: remaining)
                    } else {
                        plog("📥 Backfill: start skipped; the remaining count did not land (queue left as it is)")
                    }
                }
            ) {
                pendingCountedStart = counting
                return
            }
        }
        guard (remainingInSnapshot ?? cachedRemainingCount) > 0 else {
            finishContinuedProcessing(success: true)
            return
        }

        // Cellular gate. Backfill on a 2200-song cloud library is ~550MB, but
        // the managed iOS import source reads only sandbox files and a local
        // folder reads files already on this device. When both kinds are
        // pending, drain the offline rows first and defer only the
        // connector/File Provider rows.
        let networkBlocked = shouldBlockForCellular()
        let allowedSourceIDs = MetadataBackfillNetworkPolicy.allowedSourceIDs(
            networkIsBlocked: networkBlocked,
            offlineReadableSourceIDs: networkGateExemptSourceIDs()
        )
        if networkBlocked, allowedSourceIDs?.isEmpty != false {
            updateWaitingForWiFiState(presentPrompt: true)
            let path = NetworkMonitor.shared.isOnMeteredNetwork ? "metered" : "no usable network"
            plog("📥 Backfill: deferred (\(path) + Wi-Fi-only); pendingWork=\(hasPendingWork) prompt=\(pausedForCellular)")
            return
        }
        isWaitingForWiFi = networkBlocked && hasPendingNetworkReadableWork
        setCellularPromptPresented(false)

        let limits = executionLimits
        // The worker selects its first batch off-main; probing here repeats
        // the same full-library walk before the asynchronous worker starts.
        pendingCount = min(remainingInSnapshot ?? cachedRemainingCount, limits.snapshotLimit)
        processedTotal = 0
        processedCount = 0
        throughputSampler.reset()
        isRunning = true
        workerGeneration += 1
        let generation = workerGeneration
        readProgressAccumulator.removeAll()
        readingProgress.removeAll()
        beginBackgroundTaskIfNeeded()
        // Diagnostic: prove that we only pick still-bare songs. If you see
        // this number stay >0 forever you can compare against
        // `library.songs.count` to confirm no infinite reprocessing.
        plog("📥 Backfill: gen=\(generation) mode=\(String(describing: executionMode)) bareInLib=\(remainingCount) queued=\(pendingCount)")
        let previousWorker = drainingWorker
        drainingWorker = nil
        drainingWorkerGeneration = nil
        worker = Task { [weak self] in
            // Cancellation is cooperative. Let the previous parser release
            // its buffers and shared scheduler before admitting a new worker.
            await previousWorker?.value
            guard !Task.isCancelled else {
                // 还在等上一个 worker 收尾时就被 stop() 取消: 这个任务再也走不到
                // 下面的清理块, 而 stop() 已经把它挂到了 drainingWorker 上,
                // 所以那个句柄要在这里摘掉, 否则等待方只能一直等到宽限期。
                await MainActor.run { [weak self] in
                    guard let self,
                          self.drainingWorkerGeneration == generation else { return }
                    self.drainingWorker = nil
                    self.drainingWorkerGeneration = nil
                }
                return
            }
            // 6c: 这一轮补读跑完之前占住歌曲模型:后台跑到一半模型被放掉,下一批就是从空库里挑。
            // `start()` 只在模型在内存里时起工作线程,这里立刻拿到。
            let modelHold = await self?.holdSongModelIfLoaded()
            let processedBatch = await self?.runWorker() ?? false
            await MainActor.run { [weak self] in
                modelHold?.end()
                guard let self else { return }
                // A stopped worker parks itself in `drainingWorker`; clear that
                // handle here so a waiter can tell "still draining" from "done".
                if self.drainingWorkerGeneration == generation {
                    self.drainingWorker = nil
                    self.drainingWorkerGeneration = nil
                }
                guard self.workerGeneration == generation else { return }
                let processed = self.processedTotal
                let wasUserInitiated = self.executionMode == .userInitiated
                self.processedCount = processed
                self.worker = nil
                self.isRunning = false
                self.activeSourceIDs.removeAll()
                self.readingProgress.removeAll()
                self.pendingCount = 0
                self.cueTrackRanges.removeAll()
                if self.statePersistenceTask != nil {
                    self.scheduleStatePersistence(immediate: true)
                }
                self.updateWaitingForWiFiState(presentPrompt: true)
                self.endBackgroundTaskIfHeld()
                self.finishContinuedProcessing(
                    success: self.remainingCount(forSource: self.userInitiatedSourceID) == 0
                )
                if self.executionMode == .foregroundAfterSourceScan {
                    self.setExecutionMode(.standard)
                }
                if self.executionMode == .foregroundDeviceLocal,
                   let sourceID = self.automaticDeviceLocalSourceID,
                   self.remainingCount(forSource: sourceID) == 0 {
                    self.automaticDeviceLocalSourceID = nil
                    self.setExecutionMode(.standard)
                }
                if self.executionMode == .userInitiated,
                   let sourceID = self.userInitiatedSourceID,
                   self.remainingCount(forSource: sourceID) == 0 {
                    self.userInitiatedSourceID = nil
                    self.setExecutionMode(.standard)
                }
                #if os(iOS)
                if processedBatch, self.executionMode == .standard,
                   UIApplication.shared.applicationState == .active {
                    _ = self.resumeAutomaticForegroundIfNeeded()
                }
                #endif
                // 完成通知只给用户自己点开始的读取，而且要等队列全清；自动读取
                // 在后台悄悄做完，弹一条通知只会让人莫名其妙。
                if !self.hasPendingWork {
                    let processedCount = processed
                    Task {
                        await UserNotificationService.shared.postLongTaskCompletion(
                            category: .rescrapeLibraryDone,
                            title: String(localized: "backfill_done_title"),
                            body: String(format: String(localized: "backfill_done_body"), processedCount),
                            isUserInitiated: wasUserInitiated,
                            itemCount: processedCount
                        )
                    }
                }
            }
        }
    }

    private func beginBackgroundTaskIfNeeded() {
        #if os(iOS)
        guard !hasContinuedProcessingTime, systemProcessingSessions.isEmpty else { return }
        guard executionMode != .backgroundDuringPlayback else { return }
        guard UIApplication.shared.applicationState != .active else { return }
        guard backgroundTaskID == .invalid else { return }
        let assertionGeneration = UUID()
        backgroundAssertionGeneration = assertionGeneration
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "primuse.backfill") { [weak self] in
            // Runs on the main thread; release the assertion before the
            // expiration grace period ends instead of after a main-actor hop.
            MainActor.assumeIsolated {
                guard let self, self.backgroundAssertionGeneration == assertionGeneration else { return }
                if !self.hasContinuedProcessingTime, self.systemProcessingSessions.isEmpty,
                   UIApplication.shared.applicationState != .active {
                    self.backgroundExecutionExpired = true
                    self.stop()
                }
                // 到期回调返回前这条断言必须放掉。系统另给了处理时间、已经回到前台时不停读取,
                // 但断言同样到期了: 以前这几种情况直接返回, 断言一直挂着, 系统就按后台断言超时
                // 结束进程(MetricKit 里的 backgroundTaskAssertionTimeout)。
                self.endBackgroundTaskIfHeld()
            }
        }
        plog("📥 Backfill: beginBackgroundTask id=\(backgroundTaskID.rawValue)")
        #endif
    }

    private func endBackgroundTaskIfHeld() {
        #if os(iOS)
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundAssertionGeneration = nil
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
        plog("📥 Backfill: endBackgroundTask id=\(id.rawValue)")
        #endif
    }

    /// Stop the worker after the in-flight song finishes. Safe to call on
    /// background-task expiration; nothing is left in a half-state because
    /// `replaceSong` is atomic. Bumping the generation here is what tells
    /// the in-flight worker's MainActor cleanup block to skip — it's no
    /// longer the "current" worker, so it must not touch shared state.
    func stop(preservingContinuation: Bool = false) {
        if !preservingContinuation { finishContinuedProcessing(success: false) }
        deferredQueueReconcileTask?.cancel()
        deferredQueueReconcileTask = nil
        // 还在数剩余、没起工作线程的那一趟也作废:数完不再开工。
        pendingCountedStart?.cancel()
        pendingCountedStart = nil
        // A hard stop ends any scene-transition pause: the parked worker is
        // being cancelled, and its final flush must be allowed to publish.
        isSceneTransitionPaused = false
        let drainedGeneration = workerGeneration
        workerGeneration += 1
        if let worker {
            drainingWorker = worker
            drainingWorkerGeneration = drainedGeneration
        }
        worker?.cancel()
        worker = nil
        isRunning = false
        activeSourceIDs.removeAll()
        readingProgress.removeAll()
        pendingCount = 0
        cueTrackRanges.removeAll()
        updateWaitingForWiFiState(presentPrompt: false)
        if statePersistenceTask != nil {
            scheduleStatePersistence(immediate: true)
        }
        endBackgroundTaskIfHeld()
        if executionMode == .foregroundAfterSourceScan {
            setExecutionMode(.standard)
        }
        // The live worker just became a draining one. Anyone parked on it is
        // now waiting on work this service no longer owns.
        releaseWorkerWaits()
    }

    /// Starts a source-scoped foreground job only after an explicit user
    /// action. It keeps taking bounded snapshots until this source's
    /// ordinary eligible queue drains. Terminal per-song failures are recorded
    /// and skipped; only source-wide unavailability parks the remaining rows.
    @discardableResult
    func startUserInitiated(sourceID: String) -> Bool {
        guard backfillableSourceIDs().contains(sourceID),
              !library.disabledSourceIDs.contains(sourceID) else {
            return false
        }
        if worker != nil { stop() }
        userInitiatedSourceID = sourceID
        setExecutionMode(.userInitiated)
        refreshRemainingCounts(force: true)
        guard remainingCount(forSource: sourceID) > 0 else {
            finishContinuedProcessing(success: true)
            userInitiatedSourceID = nil
            setExecutionMode(.standard)
            return false
        }
        start()
        continueInBackgroundForUserAction()
        return isRunning || isWaitingForWiFi
    }

    func pauseUserInitiated(sourceID: String? = nil) {
        guard sourceID == nil || userInitiatedSourceID == sourceID else { return }
        if let pausedSourceID = userInitiatedSourceID {
            automaticForegroundSourceIDs.remove(pausedSourceID)
            if automaticDeviceLocalSourceID == pausedSourceID { automaticDeviceLocalSourceID = nil }
        }
        userInitiatedSourceID = nil
        stop()
        setExecutionMode(.standard)
    }

    func isUserInitiated(forSource sourceID: String) -> Bool {
        userInitiatedSourceID == sourceID
    }

    /// Scene transitions suspend network work but preserve the user's intent.
    /// Resume only after the app is active again; background callbacks continue
    /// to use the separately bounded `.background` profiles.
    @discardableResult
    func resumeUserInitiatedIfNeeded() -> Bool {
        guard let sourceID = userInitiatedSourceID,
              backfillableSourceIDs().contains(sourceID),
              !library.disabledSourceIDs.contains(sourceID) else {
            userInitiatedSourceID = nil
            return false
        }
        // A bounded background wake may have drained this source while the
        // scene was inactive. Reconcile once before restoring the foreground
        // intent so an already-finished job does not remain presented as a
        // user-paused session with no eligible rows. 6c: 对账由调用方先在后台执行器上
        // 做完(`whenRemainingCountsAreCurrentForForegroundIntent`),这里不在主线程上整库折一遍。
        guard remainingCount(forSource: sourceID) > 0 else {
            finishContinuedProcessing(success: true)
            userInitiatedSourceID = nil
            setExecutionMode(.standard)
            return false
        }
        setExecutionMode(.userInitiated)
        start()
        return true
    }

    /// Keep the intent from a completed foreground scan through scene changes.
    /// Background callbacks keep draining while execution time is available.
    @discardableResult
    func resumeAutomaticForegroundIfNeeded() -> Bool {
        guard automaticDeviceLocalSourceID != nil || !automaticForegroundSourceIDs.isEmpty else { return false }
        // 后台档位起的 worker 作用域是全库 (`makeBatchSelectionInput` 只给
        // `.userInitiated` 缩过范围)。`start()` 遇到在跑的 worker 是幂等的,
        // 所以不先停掉的话, 前台自动续跑设的新作用域要等下一批快照才生效,
        // 等于白等一整批。场景切换的暂停/恢复不受影响: 那时的档位不是后台档。
        let wasBackgroundScoped = worker != nil
            && (executionMode == .background || executionMode == .backgroundDuringPlayback)
        // 6c: 剩余数由调用方先在后台执行器上对到此刻(`whenRemainingCountsAreCurrentForForegroundIntent`)。
        let readable = backfillableSourceIDs().subtracting(library.disabledSourceIDs)
        automaticForegroundSourceIDs = automaticForegroundSourceIDs.filter {
            readable.contains($0) && remainingCount(forSource: $0) > 0
        }
        if let sourceID = automaticDeviceLocalSourceID,
           readable.contains(sourceID),
           offlineReadableSourceIDs().contains(sourceID),
           remainingCount(forSource: sourceID) > 0 {
            setExecutionMode(.foregroundDeviceLocal)
        } else {
            automaticDeviceLocalSourceID = nil
            guard !automaticForegroundSourceIDs.isEmpty else { return false }
            setExecutionMode(.foregroundAfterSourceScan)
        }
        if wasBackgroundScoped { stop(preservingContinuation: true) }
        start()
        return true
    }

    /// Re-evaluate active work after a source was enabled or disabled. Only
    /// that source's transient circuit-breaker state is reset; changing one
    /// connector must not silently grant fresh retries to every other source.
    /// Permanently unparseable rows remain excluded by `failedSongIDs`.
    func sourceAvailabilityChanged(forSourceID sourceID: String) {
        stop()
        if userInitiatedSourceID == sourceID,
           (!backfillableSourceIDs().contains(sourceID)
                || library.disabledSourceIDs.contains(sourceID)) {
            userInitiatedSourceID = nil
            setExecutionMode(.standard)
        }
        if automaticDeviceLocalSourceID == sourceID,
           (!offlineReadableSourceIDs().contains(sourceID)
                || library.disabledSourceIDs.contains(sourceID)) {
            automaticDeviceLocalSourceID = nil
            setExecutionMode(.standard)
        }
        let songIDs = Set(library.songs.lazy.filter {
            $0.sourceID == sourceID
        }.map(\.id))
        sourceIssueSongIDs.subtract(songIDs)
        sessionGivenUpIDs.subtract(songIDs)
        sessionNetworkParkedIDs.subtract(songIDs)
        sessionStallParkedIDs.subtract(songIDs)
        lastProcessedSnapshotIDs.subtract(songIDs)
        // 只清跟源可用性有关的那几种诊断;按账里的值判断,不逐首先读。
        diagnosticRecords.removeValues(
            forKeys: songIDs,
            ifStateIn: [.sourceUnavailable, .fileUnavailable, .retryPending, .stalled]
        )
        transientFailureCounts.removeValues(forKeys: songIDs)
        sourceTransientFailureCounts[sourceID] = nil
        gatewayBackoff.reset(sourceID: sourceID)
        saveFailed()
        saveDiagnostics()
        saveRetryCounts()
        refreshQueue(startImmediately: Self.canRunAutomaticMaintenance)
    }

    func sourceScanSucceeded(forSourceID sourceID: String) {
        batchSelectionCursor = BatchSelectionCursor()
        guard backfillableSourceIDs().contains(sourceID) else { return }
        sourceRecoveryQueue.enqueue(sourceID: sourceID) { [weak self] in
            guard let self else { return }
            while !self.automaticWorkIsAllowed() {
                try await Task.sleep(for: .milliseconds(250))
            }
            await self.recoverBackfillAfterScan(sourceID: sourceID)
        }
    }

    private func recoverBackfillAfterScan(sourceID: String) async {
        let reasons = makeRowWorkReasons()
        let snapshot = library.songs
        let store = maintenance
        let excludedFlags: MetadataBackfillMaintenanceFlags = [.failed, .sourceIssue, .sessionStallParked]
        let worker = Task.detached(priority: .utility) {
            var ids: Set<String> = []
            Self.forEachWithMaintenance(snapshot, store: store, where: { $0.sourceID == sourceID }) { song, row in
                if row.flags.isDisjoint(with: excludedFlags), !reasons(song, row).isEmpty {
                    ids.insert(song.id)
                }
                return true
            }
            return Task.isCancelled ? Set<String>() : ids
        }
        var retryableSongIDs = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, backfillableSourceIDs().contains(sourceID),
              !library.disabledSourceIDs.contains(sourceID) else { return }
        // 算的期间又失败、又出文件问题、又停滞了的去掉(按现在的账)。
        let candidates = retryableSongIDs
        let recheck: @Sendable () -> Set<String> = {
            Self.filterMaintenance(candidates, store: store) { $0.flags.isDisjoint(with: excludedFlags) }
        }
        retryableSongIDs = store.usesCatalog
            ? await Task.detached(priority: .utility) { recheck() }.value
            : recheck()
        guard backfillableSourceIDs().contains(sourceID), !library.disabledSourceIDs.contains(sourceID) else { return }
        guard !retryableSongIDs.isEmpty else { return }

        let sourceAttemptCount = sourceTransientFailureCounts[sourceID] ?? 0
        if MetadataBackfillSourceRecoveryPolicy.shouldRenewRetryBudget(
            sourceAttemptCount: sourceAttemptCount,
            unresolvedSongCount: retryableSongIDs.count
        ) {
            sessionGivenUpIDs.subtract(retryableSongIDs)
            sessionNetworkParkedIDs.subtract(retryableSongIDs)
            for songID in retryableSongIDs {
                transientFailureCounts[songID] = nil
            }
            sourceTransientFailureCounts[sourceID] = nil
            saveRetryCounts()
            plog(
                "📥 Backfill: successful source scan renewed exhausted retry budget "
                    + "source=\(sourceID) unresolved=\(retryableSongIDs.count)"
            )
        }

        #if os(iOS)
        if UIApplication.shared.applicationState == .active {
            automaticForegroundSourceIDs.insert(sourceID)
            if offlineReadableSourceIDs().contains(sourceID) {
                automaticDeviceLocalSourceID = sourceID
            }
            if userInitiatedSourceID == sourceID {
                setExecutionMode(.userInitiated)
            } else if userInitiatedSourceID == nil,
                      automaticDeviceLocalSourceID == sourceID {
                setExecutionMode(.foregroundDeviceLocal)
            } else if userInitiatedSourceID == nil {
                setExecutionMode(.foregroundAfterSourceScan)
            }
            refreshQueue(startImmediately: true)
        } else {
            refreshQueue(startImmediately: Self.canRunAutomaticMaintenance)
        }
        #else
        if userInitiatedSourceID == sourceID {
            setExecutionMode(.userInitiated)
        } else {
            setExecutionMode(.foregroundAfterSourceScan)
        }
        refreshQueue()
        #endif
    }

    /// Drop queued work for a source that was removed. The
    /// worker processes fixed snapshots, so without stopping it a deleted
    /// 10K-song source can keep burning through stale rows until relaunch.
    func discardWork(forSourceID sourceID: String) {
        discardWork(forSourceIDs: [sourceID])
    }

    func discardWork(forSourceIDs sourceIDs: Set<String>) {
        guard !sourceIDs.isEmpty else { return }
        for sourceID in sourceIDs { sourceRecoveryQueue.discard(sourceID: sourceID) }
        pendingDiscardSourceIDs.formUnion(sourceIDs)
        // Network work must stop immediately; only the potentially expensive
        // library/state sweep is debounced.
        stop()

        discardWorkTask?.cancel()
        discardWorkTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.flushPendingDiscardWork()
        }
    }

    /// Used by the source-cleanup coordinator after MusicLibrary has prepared
    /// the removed IDs off-main. Supplying that set avoids another full-library
    /// sweep on the main actor while preserving every persisted retry cleanup.
    func discardWorkNow(
        forSourceIDs sourceIDs: Set<String>,
        knownSongIDs: Set<String>
    ) async {
        guard !sourceIDs.isEmpty else { return }
        stop()
        pendingDiscardSourceIDs.subtract(sourceIDs)
        if pendingDiscardSourceIDs.isEmpty {
            discardWorkTask?.cancel()
            discardWorkTask = nil
        }
        await discardPersistedWork(
            forSourceIDs: sourceIDs,
            songIDs: knownSongIDs
        )
    }

    private func flushPendingDiscardWork() async {
        let sourceIDs = pendingDiscardSourceIDs
        guard !sourceIDs.isEmpty else { return }
        let songIDs: Set<String>
        if library.isReady {
            let songs = library.songs
            songIDs = await Task.detached(priority: .utility) {
                Set(songs.lazy.filter { sourceIDs.contains($0.sourceID) }.map(\.id))
            }.value
        } else if let fromCatalog = await Self.catalogSongIDs(ofSources: sourceIDs, library: library) {
            // 歌曲模型不在内存里:这几个源的歌从曲库目录按源取 id(含停用源,同上面的整库表),不装模型。
            songIDs = fromCatalog
        } else {
            // 目录也答不了:装回来再按整库表找(占用 `.userAction`);装不回来就留着,同以前。
            songIDs = await SongModelArrayRead.read(library) {
                // crash-pattern: allow legacy-library-api 装回来之后才读,同模型在内存里时的那一支
                Set(library.songs.lazy.filter { sourceIDs.contains($0.sourceID) }.map(\.id))
            } ?? []
        }
        guard !Task.isCancelled else { return }
        pendingDiscardSourceIDs.subtract(sourceIDs)
        discardWorkTask = nil
        await discardPersistedWork(forSourceIDs: sourceIDs, songIDs: songIDs)
    }

    /// 这些源(含停用的)在曲库目录里的歌曲 id,主线程外读一列;目录读不了时 nil。
    private static func catalogSongIDs(ofSources sourceIDs: Set<String>, library: MusicLibrary) async -> Set<String>? {
        guard let host = library.catalogHost, host.revisions.isReadable else { return nil }
        do {
            return try await host.reader.read { catalog in
                try sourceIDs.reduce(into: Set<String>()) { ids, sourceID in
                    ids.formUnion(try catalog.songIDSet(.source(sourceID)))
                }
            }
        } catch {
            plog("📥 Backfill: removed-source ids could not be read from the catalog (\(error))")
            return nil
        }
    }

    private func removeDiscardedIDs(_ removed: Set<String>, from ids: inout MetadataBackfillFlagSet) {
        ids.subtract(removed)
    }

    private func removeDiscardedIDs(_ removed: Set<String>, from ids: inout Set<String>) {
        guard !ids.isEmpty else { return }
        if ids.count < removed.count {
            ids = ids.filter { !removed.contains($0) }
        } else {
            ids.subtract(removed)
        }
    }

    private func discardPersistedWork(
        forSourceIDs sourceIDs: Set<String>,
        songIDs: Set<String>
    ) async {
        guard !sourceIDs.isEmpty else { return }
        // Even an empty removed source stopped the shared worker. Preserve
        // other sources' explicit intent and resume after cleanup completes.
        defer {
            markQueueDirty()
            resumeReadingAfterSourceRemoval()
        }
        automaticForegroundSourceIDs.subtract(sourceIDs)

        if let activeSourceID = userInitiatedSourceID,
           sourceIDs.contains(activeSourceID) {
            userInitiatedSourceID = nil
            setExecutionMode(.standard)
        }
        if let activeSourceID = automaticDeviceLocalSourceID,
           sourceIDs.contains(activeSourceID) {
            automaticDeviceLocalSourceID = nil
            setExecutionMode(.standard)
        }

        guard !songIDs.isEmpty else { return }
        var batch = Set<String>()
        batch.reserveCapacity(1_024)
        for id in songIDs {
            batch.insert(id)
            if batch.count == 1_024 {
                discardPersistedSongIDs(batch)
                batch.removeAll(keepingCapacity: true)
                await Task.yield()
            }
        }
        if !batch.isEmpty { discardPersistedSongIDs(batch) }
        for sourceID in sourceIDs {
            sourceTransientFailureCounts[sourceID] = nil
            gatewayBackoff.reset(sourceID: sourceID)
        }
        saveFailed()
        saveDeferredRetries()
        saveDiagnostics()
        saveInspectionState()
        saveRetryCounts()
    }

    private func discardPersistedSongIDs(_ songIDs: Set<String>) {
        removeDiscardedIDs(songIDs, from: &failedSongIDs)
        removeDiscardedIDs(songIDs, from: &incompleteSongIDs)
        removeDiscardedIDs(songIDs, from: &sourceIssueSongIDs)
        removeDiscardedIDs(songIDs, from: &sessionGivenUpIDs)
        removeDiscardedIDs(songIDs, from: &sessionNetworkParkedIDs)
        removeDiscardedIDs(songIDs, from: &sessionStallParkedIDs)
        removeDiscardedIDs(songIDs, from: &lastProcessedSnapshotIDs)
        mutateDeferredRetries { $0.subtract(songIDs) }
        diagnosticRecords.removeValues(forKeys: songIDs)
        removeDiscardedIDs(songIDs, from: &titleCheckedIDs)
        removeDiscardedIDs(songIDs, from: &albumArtistCheckedIDs)
        removeDiscardedIDs(songIDs, from: &albumArtistRecheckedIDs)
        removeDiscardedIDs(songIDs, from: &artistCheckedIDs)
        transientFailureCounts.removeValues(forKeys: songIDs)
    }

    private func resumeReadingAfterSourceRemoval() {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        whenRemainingCountsAreCurrentForForegroundIntent { [weak self] in
            guard let self else { return }
            if !self.resumeUserInitiatedIfNeeded(), !self.resumeAutomaticForegroundIfNeeded() {
                #if !os(iOS)
                self.start()
                #endif
            }
        }
    }

    /// Re-evaluate the queue every time the library changes (e.g. a fresh
    /// scan added new bare songs). Call after scan completion or song add.
    func refreshQueue(startImmediately: Bool = true) {
        markQueueDirty()
        switch MetadataBackfillQueueRefreshPolicy.reconciliation(
            startImmediately: startImmediately,
            workerIsRunning: worker != nil,
            requiresSynchronousStart: hasBlockingBackgroundSession
        ) {
        case .markDirtyOnly:
            return
        case .synchronous:
            start()
        case .deferredOffMain:
            scheduleDeferredQueueReconcile()
        }
    }

    /// 后台处理会话 / continued-processing 授权期间, 调用方
    /// (`BackgroundProcessingDrain` 的 start() + waitUntilIdle) 只看
    /// `worker != nil`, 所以 start() 必须留在调用方这一个 turn 上。
    private var hasBlockingBackgroundSession: Bool {
        #if os(iOS)
        !systemProcessingSessions.isEmpty || continuedProcessingSession != nil
        #else
        false
        #endif
    }

    /// 资料库每发布一批扫描结果就会走一次 refreshQueue; 原来紧接着的 start()
    /// 会在调用方这一个主 actor turn 上跑整库对账 (每个未完成行还要建一个展示
    /// 项)。这里改成先跑已有的 off-main 变体, 回来时队列已经干净, start() 里的
    /// force 变成 false 并被 5 秒节流跳过 —— 计数与 UI 语义不变。连续多次发布
    /// 只有最后一次会真正把 worker 拉起来。
    private func scheduleDeferredQueueReconcile() {
        let generation = workerGeneration
        deferredQueueReconcileTask?.cancel()
        deferredQueueReconcileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshRemainingCountsOffMain(force: true)
            guard !Task.isCancelled,
                  self.worker == nil,
                  self.workerGeneration == generation else { return }
            self.start()
        }
    }

    /// A genuinely new usable network path grants one more automatic attempt to
    /// work parked by transport failures, without resetting its persisted retry
    /// budget. Stalled state-application snapshots remain parked because a route
    /// change cannot make an in-memory library write start sticking.
    func networkPathChanged(startImmediately: Bool = true) {
        guard hasPendingWork || !sessionNetworkParkedIDs.isEmpty else { return }
        guard NetworkMonitor.shared.isReachable, !shouldBlockForCellular() else {
            updateWaitingForWiFiState(presentPrompt: true)
            if startImmediately, hasPendingOfflineReadableWork, worker == nil {
                start()
            }
            return
        }
        resumeNetworkParkedWork()
        if startImmediately, worker == nil { start() }
    }

    private func resumeNetworkParkedWork() {
        guard !sessionNetworkParkedIDs.isEmpty else { return }
        let retryableIDs = Set(sessionNetworkParkedIDs.filter { songID in
            guard let song = library.storedSong(id: songID) else { return false }
            return !Self.automaticRetriesExhausted(
                songID: songID,
                sourceID: song.sourceID,
                retryCounts: transientFailureCounts,
                sourceRetryCounts: sourceTransientFailureCounts
            )
        })
        guard !retryableIDs.isEmpty else { return }
        sessionNetworkParkedIDs.subtract(retryableIDs)
        sessionGivenUpIDs.subtract(retryableIDs)
        // 6c: 不在主线程上对账:标脏,接着的 `start()` 在后台执行器上重数。
        markQueueDirty()
        plog("📥 Backfill: network path changed; resumed \(retryableIDs.count) deferred inspections")
    }

    /// Called by scanners for IDs whose title source was already inspected in
    /// this scan. A usable server-catalog title does not prove that the file's
    /// album-artist tag was inspected, so that independent leg stays open.
    func acknowledgeScannerMetadataInspection(songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        // 都已经记过的就到此为止(原来比集合大小;账在目录里时按块查)。
        let unseen = Self.filterMaintenance(songIDs, store: maintenance) { !$0.flags.contains(.titleChecked) }
        guard !unseen.isEmpty else { return }
        titleCheckedIDs.formUnion(unseen)
        saveInspectionState()
        // 扫描每带回一批读过标签的歌都会走到这里, 节奏只受主线程忙闲限制;
        // 原来每次都在主线程上整库重算剩余数(几万首要几百毫秒)。改到后台算,
        // 连着到来的几批只算一次。
        guard scannerInspectionRecountTask == nil else { return }
        scannerInspectionRecountTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self else { return }
            self.scannerInspectionRecountTask = nil
            await self.refreshRemainingCountsOffMain(force: true)
        }
    }

    /// True when the system background-processing window this service was
    /// running in has already expired, so the system is taking the execution
    /// time back regardless of what the scene is doing.
    private var hasExpiredSystemBackgroundProcessing: Bool {
        #if os(iOS)
        backgroundExecutionExpired
        #else
        false
        #endif
    }

    /// Single entry point for the scene handler: the policy decides, this
    /// applies. Keeping the decision in `MetadataBackfillSceneTransitionPolicy`
    /// is what makes the shipped behaviour the behaviour its suite exercises.
    func applySceneTransition(phase: ScenePhaseKind, isPlaybackActive: Bool) {
        switch MetadataBackfillSceneTransitionPolicy.disposition(
            phase: phase,
            isPlaybackActive: isPlaybackActive,
            isSystemBackgroundProcessing: hasExpiredSystemBackgroundProcessing
        ) {
        case .pause:
            pauseForSceneTransition()
        case .hardStop:
            // `stop()` also clears the pause flag, so an expired background
            // window returning through `.active` cannot leave a parked worker
            // behind with a zero budget.
            stop(preservingContinuation: true)
        case .resume:
            resumeAfterSceneTransition()
        }
        // 看相位而不是上面的处置: 后台处理到期时回到前台也给的是硬停止,
        // 状态页那批照样要在回到前台时接着读。
        applyUserTagRereadScenePhase(phase)
        if phase == .background {
            // 账在目录里时:还没落库的改动退后台前落掉,行缓存放掉。
            let store = maintenance
            Task.detached(priority: .utility) {
                await store.flushNow()
                store.releaseMemory()
            }
        }
    }

    /// Suspend reading for a scene transition that may not be a real
    /// backgrounding.
    ///
    /// Cancelling the worker on `.inactive` throws away the bytes of every read
    /// that completed microseconds earlier: the scheduler's consumer loop
    /// breaks on `Task.isCancelled` before it drains the queued events, so a
    /// finished read is converted to `.cancelled` and its `completed` callback
    /// never runs. Dropping the worker count to zero instead keeps the worker,
    /// the snapshot and the accumulated batch alive while admitting no new I/O.
    private func pauseForSceneTransition() {
        guard !isSceneTransitionPaused else { return }
        isSceneTransitionPaused = true
        activeScheduler?.configurationChanged()
        for other in batchSchedulers.values { other.configurationChanged() }
        plog("📥 Backfill: paused for scene transition (gen=\(workerGeneration))")
    }

    /// The scene is back in the foreground: re-admit readers and let the
    /// accumulated batch publish on the next completion.
    private func resumeAfterSceneTransition() {
        guard isSceneTransitionPaused else { return }
        isSceneTransitionPaused = false
        activeScheduler?.configurationChanged()
        for other in batchSchedulers.values { other.configurationChanged() }
        plog("📥 Backfill: resumed after scene transition (gen=\(workerGeneration))")
    }

    /// Block until the worker finishes draining the current queue. Used by
    /// the BGProcessingTask handler so iOS doesn't yank us mid-work.
    ///
    /// A live worker is awaited directly and without a bound, which is the
    /// historical meaning and removes the up-to-five-second gap between the
    /// worker's last flush and the handler's `finish()`. After `stop()` the
    /// live task is parked in `drainingWorker`, still running its in-flight
    /// reads and final flush; the old `worker != nil` test returned
    /// immediately there and let the handler complete on top of that work.
    /// That drain is waited out too, but only up to `drainGrace`, so an
    /// expired BGProcessing task can never be held open by it.
    func waitUntilIdle(drainGrace: TimeInterval = MetadataBackfillDrainWaitPolicy.drainGrace) async {
        // `start()` 还在后台执行器上数剩余:等它数完、起了(或决定不起)工作线程再看。
        while let counting = pendingCountedStart {
            await counting.value
            if pendingCountedStart == counting { pendingCountedStart = nil }
        }
        // 宽限只约束"没有活着的 worker、只剩收尾任务"的那一段, 所以从观察到
        // 这个状态的那一刻开始计时, 而不是从进入等待开始。
        var drainStartedAt: ContinuousClock.Instant?
        while true {
            let liveWorker = worker
            if liveWorker != nil {
                drainStartedAt = nil
            } else if drainStartedAt == nil {
                drainStartedAt = ContinuousClock.now
            }
            guard MetadataBackfillDrainWaitPolicy.shouldKeepWaiting(
                hasWorker: liveWorker != nil,
                hasDrainingWorker: drainingWorker != nil,
                elapsedSinceStop: drainStartedAt.map { Self.seconds(since: $0) } ?? 0,
                grace: drainGrace,
                callerCancelled: Task.isCancelled
            ) else { return }
            if let live = liveWorker {
                await awaitWorkerCompletionOrRelease(live)
                continue
            }
            // The draining task is already cancelled; awaiting its value would
            // ignore the grace entirely (`Task<Void, Never>.value` cannot be
            // interrupted), so poll it at a sub-frame interval instead.
            try? await Task.sleep(
                for: .seconds(MetadataBackfillDrainWaitPolicy.drainPollInterval)
            )
        }
    }

    /// Wait for the live worker, but let `stop()` (which is what a
    /// BGProcessing expiry runs) and the caller's own cancellation end the wait
    /// immediately.
    ///
    /// `Task<Void, Never>.value` ignores the awaiting task's cancellation and
    /// takes no deadline, so a bare `await live.value` keeps standing guard over
    /// a worker that has already been moved aside and cancelled — the loop head,
    /// where the grace is enforced, is never reached again. Parking on a latch
    /// that `stop()` also releases keeps the completion itself as the primary
    /// signal while making "this is no longer my work" observable.
    private func awaitWorkerCompletionOrRelease(_ live: Task<Void, Never>) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let latch = MetadataBackfillWorkerWaitLatch(continuation)
                workerWaitLatches.append(latch)
                Task { @MainActor [weak self] in
                    await live.value
                    self?.workerWaitLatches.removeAll { $0 === latch }
                    latch.resume()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.releaseWorkerWaits() }
        }
    }

    /// Wake every parked `waitUntilIdle`; each one re-evaluates at its loop head.
    private func releaseWorkerWaits() {
        let latches = workerWaitLatches
        workerWaitLatches.removeAll()
        for latch in latches { latch.resume() }
    }

    private nonisolated static func seconds(since instant: ContinuousClock.Instant) -> TimeInterval {
        let components = (ContinuousClock.now - instant).components
        return TimeInterval(components.seconds)
            + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }

    /// Duration is the load-bearing signal for legacy rows, but the worker also
    /// owns one-time title, embedded-artwork, and album-artist inspections.
    /// Each leg has its own completion marker so a legitimately absent optional
    /// tag never makes the song eligible forever.
    static func isBareSong(_ song: Song) -> Bool {
        song.duration <= 0
    }

    /// 这首歌的标签还没读,而且这边还会去读它:网盘、NAS 扫描入库时只有文件名,歌手、时长都是空的。
    /// 读不出、文件不在、时长读不全而停下的不算,那几首不会再等来更多信息。
    func willReadTags(of song: Song) -> Bool {
        Self.isBareSong(song)
            && !failedSongIDs.contains(song.id)
            && !incompleteSongIDs.contains(song.id)
            && !sourceIssueSongIDs.contains(song.id)
            && backfillableSourceIDs().contains(song.sourceID)
    }

    /// True if there are bare songs in the library that backfill could
    /// process. Reflects queue state, not just whether a worker is
    /// currently running — a cellular-paused service shows
    /// `isRunning == false` but still has pending work that should keep
    /// BGProcessingTask scheduled.
    var hasPendingWork: Bool {
        queueNeedsRefresh
            || reconciledQueueGeneration != queueMutationGeneration
            || cachedRemainingCount > 0
    }

    var activityState: MetadataBackfillActivityState {
        .resolve(
            hasPendingWork: hasPendingWork,
            isRunning: isRunning,
            isWaitingForWiFi: isWaitingForWiFi,
            hasDeferredRetryWork: hasDeferredRetryWork
        )
    }

    func activityState(forSource sourceID: String) -> MetadataBackfillActivityState {
        .resolve(
            hasPendingWork: remainingCount(forSource: sourceID) > 0,
            isRunning: isRunning && activeSourceIDs.contains(sourceID),
            isWaitingForWiFi: isWaitingForWiFi,
            hasDeferredRetryWork: deferredRetryCount(forSource: sourceID) > 0
        )
    }

    /// Number of songs currently waiting for backfill. Used by the UI to
    /// show "loading details · N remaining" — the older `pendingCount`
    /// was a snapshot at start time so it could disagree with reality
    /// after Phase A added more bare songs mid-backfill.
    var remainingCount: Int {
        cachedRemainingCount
    }

    /// Persisted transient retries overlap with the active queue after a
    /// relaunch. `statusCount` avoids double-counting that overlap while still
    /// keeping a parked retry visible after the current worker gives up.
    var statusCount: Int {
        cachedStatusCount
    }

    var hasDeferredRetryWork: Bool {
        cachedDeferredRetryCount > 0
    }

    /// 一首歌在歌曲行上显示的读取状态。行只订阅自己那一格: 原来所有行都订阅同一个
    /// `statusRevision`, 补读时剩余数每对账一次(几秒一回), 屏上每一行都要重画。
    @Observable
    final class DetailsStatusCell {
        fileprivate(set) var revision = 0
        @ObservationIgnored fileprivate var song: Song?
        @ObservationIgnored fileprivate var isLocalSource = false
        @ObservationIgnored fileprivate var delivered: SongDetailsState?
        @ObservationIgnored fileprivate var lastUse: UInt64 = 0
    }

    func detailsState(for song: Song, isLocalSource: Bool) -> SongDetailsState {
        // The backing ID sets are intentionally observation-ignored: otherwise
        // completing one file invalidates every visible row that queried a
        // different ID. Each row observes only its own cell, which the status
        // reconciliation bumps when that row's state actually changed.
        let cell = detailsStatusCell(for: song.id)
        _ = cell.revision
        let containerCodecOnly = containerCodecOnlySourceIDs().contains(song.sourceID)
        let restrictToBareRows = restrictsToBareRows(song)
        let state = computeDetailsState(
            for: song,
            isLocalSource: isLocalSource,
            needsBackfill: { song, row in
                !Self.workReasons(song, restrictToBareRows: restrictToBareRows, row: row, containerCodecOnly: containerCodecOnly).isEmpty
            }
        )
        cell.song = song
        cell.isLocalSource = isLocalSource
        cell.delivered = state
        return state
    }

    private func detailsStatusCell(for songID: String) -> DetailsStatusCell {
        detailsStatusUseClock &+= 1
        if let cell = detailsStatusCells[songID] {
            cell.lastUse = detailsStatusUseClock
            return cell
        }
        if detailsStatusCells.count >= Self.detailsStatusCellLimit {
            // 留下最近用过的一半; 屏上的行每重画一次就刷新一次使用时间。
            let kept = detailsStatusCells
                .sorted { $0.value.lastUse > $1.value.lastUse }
                .prefix(Self.detailsStatusCellLimit / 2)
            detailsStatusCells = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        let cell = DetailsStatusCell()
        cell.lastUse = detailsStatusUseClock
        detailsStatusCells[songID] = cell
        return cell
    }

    /// 对账之后只给读取状态真变了的行发信号。
    private func refreshDetailsStatusCells() {
        guard !detailsStatusCells.isEmpty else { return }
        let reasons = makeRowWorkReasons()
        let needsBackfill: (Song, LibraryCatalogMaintenanceRow) -> Bool = { !reasons($0, $1).isEmpty }
        for cell in detailsStatusCells.values {
            guard let song = cell.song else { continue }
            let state = computeDetailsState(
                for: song,
                isLocalSource: cell.isLocalSource,
                needsBackfill: needsBackfill
            )
            if state != cell.delivered {
                cell.delivered = state
                cell.revision &+= 1
            }
        }
    }

    private func computeDetailsState(
        for song: Song,
        isLocalSource: Bool,
        needsBackfill: (Song, LibraryCatalogMaintenanceRow) -> Bool
    ) -> SongDetailsState {
        // 一首只取一次记账行(`.catalog` 下走行缓存)。
        let row = maintenance.row(song.id)
        let waitingForSource = row.flags.contains(.sourceIssue)
            || row.flags.contains(.sessionGivenUp)
            || Self.automaticRetriesExhausted(
                retryCount: row.retryCount,
                sourceID: song.sourceID,
                sourceRetryCounts: sourceTransientFailureCounts
            )
            || library.disabledSourceIDs.contains(song.sourceID)
            || (isWaitingForWiFi && needsBackfill(song, row))
        let confirmedFailure = row.flags.contains(.failed)
        let incomplete = row.flags.contains(.incomplete)
            || (isLocalSource && song.duration <= 0 && song.isPlayable)
        let reading = !waitingForSource
            && !confirmedFailure
            && needsBackfill(song, row)

        return .resolve(
            duration: song.duration,
            isStandaloneMusicVideo: song.isStandaloneMusicVideo,
            isPlayable: song.isPlayable,
            isReading: reading,
            isWaitingForSource: waitingForSource,
            isIncomplete: incomplete,
            hasConfirmedFailure: confirmedFailure
        )
    }

    /// Per-source variant — used by the source card so its "remaining"
    /// number matches the global storage page rather than counting
    /// songs that backfill has given up on.
    func remainingCount(forSource sourceID: String?) -> Int {
        guard let sourceID else { return cachedRemainingCount }
        return remainingCountBySourceID[sourceID] ?? 0
    }

    func deferredRetryCount(forSource sourceID: String?) -> Int {
        guard let sourceID else { return cachedDeferredRetryCount }
        return deferredRetryCountBySourceID[sourceID] ?? 0
    }

    func statusCount(forSource sourceID: String?) -> Int {
        guard let sourceID else { return cachedStatusCount }
        return statusCountBySourceID[sourceID] ?? 0
    }

    func isDeferredRetry(songID: String) -> Bool {
        // 只依赖成员版本号。`statusRevision` 每次状态对账都会前进, 让每一行
        // 都跟着重绘; 这里关心的只是"这首歌在不在重试集合里"。
        _ = deferredRetryRevision
        return deferredRetryMembership.contains(songID)
    }

    func refreshStatusSnapshot() {
        refreshRemainingCounts(force: true)
    }

    /// 音乐源页出现时对一次账。整库折一遍（五六万首时主线程上要几百毫秒）放到
    /// 后台执行器上，卡片先显示上一次的数，算完再换。
    func refreshStatusSnapshotOffMain() async {
        await refreshRemainingCountsOffMain(force: true)
    }

    func sourceStatusSummary(forSource sourceID: String) -> MetadataBackfillSourceSummary {
        sourceStatusSummaries[sourceID] ?? MetadataBackfillSourceSummary()
    }

    /// 状态页的展示行:打开页面时只为这一个源现算(主线程外),不再为所有源常驻一份。
    func loadStatusDisplayItems(
        forSource sourceID: String
    ) async -> [MetadataBackfillStatusDisplayItem] {
        guard let input = statusDisplayInput(forSource: sourceID) else { return [] }
        return await Task.detached(priority: .userInitiated) {
            Self.computeRemainingCounts(input).displayItems
        }.value
    }

    /// 同上,在调用方的线程上算(测试与同步调用方用)。
    func statusDisplayItems(
        forSource sourceID: String
    ) -> [MetadataBackfillStatusDisplayItem] {
        guard let input = statusDisplayInput(forSource: sourceID) else { return [] }
        return Self.computeRemainingCounts(input).displayItems
    }

    private func statusDisplayInput(forSource sourceID: String) -> RemainingCountsInput? {
        guard library.isReady, maintenance.isReady, backfillableSourceIDs().contains(sourceID) else { return nil }
        var input = makeRemainingCountsInput()
        input.sourceIDs = [sourceID]
        input.displaySourceID = sourceID
        return input
    }

    /// 本次启动对过账了(状态页第一次打开时据此决定要不要先强制对一次账)。
    func hasStatusDisplaySnapshot(forSource sourceID: String) -> Bool {
        completedRemainingCounts != nil && backfillableSourceIDs().contains(sourceID)
    }

    struct RemainingCountsInput: Sendable {
        var sourceIDs: Set<String>
        let bareOnlySourceIDs: Set<String>
        let containerCodecOnlySourceIDs: Set<String>
        let songs: [Song]
        let disabledSourceIDs: Set<String>
        /// 逐首的账按块从这里取(`.memory` 下是那几套集合,`.catalog` 下是目录)。
        let maintenance: MetadataBackfillMaintenanceStore
        let sourceTransientFailureCounts: [String: Int]
        let isWaitingForWiFi: Bool
        /// 有声内容只是缺时长、缺内嵌信息时不进标签检查(`MetadataBackfillItemStatePolicy.isListed`)。
        let spokenWordSongIDs: Set<String>
        /// 只为这个源收展示行(状态页);nil 时只算计数与展示行指纹。
        var displaySourceID: String?
        /// 目录可读、账也在目录里时:歌连同记账行从目录流式读(`forEachSongMaintenance`,叠上在途按 id 改动),
        /// 不逐首点查;读目录出错就退回 `songs`。
        var catalog: CatalogRemainingCountsSource?
        var requiresCatalog = false
    }

    private struct RemainingCountsState: Equatable {
        let songGeneration: UInt64
        /// 记账每改一次就变(原来逐套比较集合内容,现在比修订号,不再为缓存键复制整套集合)。
        let maintenanceRevision: UInt64
        let sourceIDs: Set<String>
        let bareOnlySourceIDs: Set<String>
        let containerCodecOnlySourceIDs: Set<String>
        let disabledSourceIDs: Set<String>
        let sourceTransientFailureCounts: [String: Int]
        let isWaitingForWiFi: Bool
        let spokenWordSongIDs: Set<String>

        init(input: RemainingCountsInput, songGeneration: UInt64, maintenanceRevision: UInt64) {
            self.songGeneration = songGeneration
            self.maintenanceRevision = maintenanceRevision
            self.sourceIDs = input.sourceIDs
            self.bareOnlySourceIDs = input.bareOnlySourceIDs
            self.containerCodecOnlySourceIDs = input.containerCodecOnlySourceIDs
            self.disabledSourceIDs = input.disabledSourceIDs
            self.sourceTransientFailureCounts = input.sourceTransientFailureCounts
            self.isWaitingForWiFi = input.isWaitingForWiFi
            self.spokenWordSongIDs = input.spokenWordSongIDs
        }
    }

    struct RemainingCountsComputation: Sendable {
        let remainingBySource: [String: Int]
        let deferredBySource: [String: Int]
        let statusBySource: [String: Int]
        let summaries: [String: MetadataBackfillSourceSummary]
        /// 只有 `displaySourceID` 那个源的展示行。
        let displayItems: [MetadataBackfillStatusDisplayItem]
        /// 在这趟(通常在后台执行器上的)遍历里顺带折出的展示行指纹。主 actor
        /// 只比较这一个值, 不再对成千上万条带字符串的展示行做字典相等比较。
        let displayItemsSignature: MetadataBackfillStatusSignature
        let remainingTotal: Int
        let deferredTotal: Int
        let statusTotal: Int
        let failedTotal: Int
        /// 歌曲模型不在内存里时目录读到一半出错:这一份答不了,不落地、不套用(S7f)。
        var catalogUnanswered = false
    }

    private func makeRemainingCountsInput() -> RemainingCountsInput {
        RemainingCountsInput(
            sourceIDs: backfillableSourceIDs(),
            bareOnlySourceIDs: bareOnlySourceIDs(),
            containerCodecOnlySourceIDs: containerCodecOnlySourceIDs(),
            songs: library.isReady ? library.songs : [],
            disabledSourceIDs: library.disabledSourceIDs,
            maintenance: maintenance,
            sourceTransientFailureCounts: sourceTransientFailureCounts,
            isWaitingForWiFi: isWaitingForWiFi,
            spokenWordSongIDs: library.spokenWordSongIDs,
            displaySourceID: nil,
            catalog: catalogRemainingCountsSource(),
            requiresCatalog: !library.isReady
        )
    }

    private func refreshRemainingCounts(force: Bool = false) {
        // Stage 2b: 库还在准备时整库是空的, 这一轮会把"0 条待办"对账并把
        // `needsRefresh: false` 写进 backfill-queue-state.json —— 之后没有任何
        // 人会把队列重新标脏(后台唤醒的进程里根本没有 SwiftUI 场景)。保持脏
        // 状态原样返回, 发布之后的任意一次对账都会重算。账在目录里、还没接上时同理。
        guard library.isReady, maintenance.isReady else { return }
        let now = Date()
        guard force
                || now.timeIntervalSince(lastRemainingCountRefreshAt)
                    >= remainingCountRefreshInterval else { return }
        lastRemainingCountRefreshAt = now
        remainingCountComputationGeneration &+= 1
        let input = makeRemainingCountsInput()
        let state = RemainingCountsState(
            input: input,
            songGeneration: library.songMutationGenerationForMaintenance,
            maintenanceRevision: maintenance.revision
        )
        if let cached = completedRemainingCounts, cached.0 == state {
            applyRemainingCounts(cached.1)
            return
        }
        remainingCountsComputationCount += 1
        mainActorRemainingCountsComputationCount += 1
        let result = Self.computeRemainingCounts(input)
        completedRemainingCounts = (state, result)
        applyRemainingCounts(result)
    }

    /// 整库才看得见同一目录里的兄弟文件, 所以「存着的专辑艺术家其实定不了
    /// 案」只能折一遍全库得出。放在后台执行器上算, 主 actor 只收结果。
    /// 按 (源, 专辑名) 分组流式判定,不再先建整库的判定输入数组(与整库一次判定结果相同)。
    private func refreshAlbumArtistVerdictOffMain() async {
        guard maintenance.isReady, library.isReady,
              !(library.songModelResidencyEnabled && (executionMode == .background || executionMode == .backgroundDuringPlayback)) else { return }
        let generation = library.songMutationGenerationForMaintenance
        let now = Date()
        guard albumArtistVerdictSongGeneration != generation else { return }
        guard albumArtistVerdictSongGeneration == nil || now.timeIntervalSince(albumArtistVerdictComputedAt) >= Self.albumArtistVerdictInterval else { return }
        let hold = await library.holdSongModel(.backfill)
        defer { hold.end() }
        guard library.isReady else { return }
        let (songs, folders, store) = (library.songs, library.albumArtistFolders, maintenance)
        let verdict = await Task.detached(priority: .utility) { () -> Set<String> in
            let unconfirmed = AlbumArtistInferencePolicy.unconfirmedAlbumArtistTrackIDs { body in
                for song in songs { body(MusicLibrary.albumArtistInferenceTrack(song, folders: folders)) }
            }
            // 已经为这条判定重读过的不再算(`albumArtistRecheckedIDs`)。
            let ordered = Array(unconfirmed)
            var result = Set<String>()
            for start in stride(from: 0, to: ordered.count, by: Self.maintenanceChunkSize) {
                let chunk = Array(ordered[start..<min(ordered.count, start + Self.maintenanceChunkSize)])
                for (id, row) in zip(chunk, store.rows(chunk)) where !row.flags.contains(.albumArtistRechecked) {
                    result.insert(id)
                }
            }
            return result
        }.value
        if albumArtistUnconfirmedIDs.members() != verdict {
            albumArtistUnconfirmedIDs.replace(with: verdict)
        }
        albumArtistVerdictSongGeneration = generation
        albumArtistVerdictComputedAt = now
    }

    /// 返回这一轮的数字落没落地(被顶替、输入变了、曲库不在内存里时没落地),以及数出来的快照里还剩几首。
    @discardableResult
    private func refreshRemainingCountsOffMain(force: Bool = false) async -> RemainingCountLanding {
        // 同 `refreshRemainingCounts`: 准备中的库不参与对账, 也不落盘。
        guard libraryAnswersForBackfill, maintenance.isReady else { return .notCounted }
        await refreshAlbumArtistVerdictOffMain()
        // 上面等过一回:曲库这期间不在内存里了的话,下面读到的是空的歌曲表,算出来就是「什么都不剩」(目录答得了时照常数)。
        guard libraryAnswersForBackfill else { return .notCounted }
        let now = Date()
        guard force
                || now.timeIntervalSince(lastRemainingCountRefreshAt)
                    >= remainingCountRefreshInterval else { return .notCounted }
        lastRemainingCountRefreshAt = now
        remainingCountComputationGeneration &+= 1
        let computationGeneration = remainingCountComputationGeneration
        let songMutationGeneration = libraryRowsGeneration
        let queueGeneration = queueMutationGeneration
        let input = makeRemainingCountsInput()
        let state = RemainingCountsState(
            input: input,
            songGeneration: songMutationGeneration,
            maintenanceRevision: maintenance.revision
        )
        let computation: RemainingCountsComputation
        if let cached = completedRemainingCounts, cached.0 == state, library.isReady || !cached.1.catalogUnanswered {
            computation = cached.1
        } else {
            let task: Task<RemainingCountsComputation, Never>
            if let pending = pendingRemainingCounts, pending.0 == state {
                task = pending.1
            } else {
                remainingCountsComputationCount += 1
                task = Task.detached(priority: .utility) { Self.computeRemainingCounts(input) }
                pendingRemainingCounts = (state, task)
            }
            computation = await task.value
            if pendingRemainingCounts?.0 == state { pendingRemainingCounts = nil }
            completedRemainingCounts = (state, computation)
        }
        // 算的时候又等过一回:曲库不在内存里了(目录也答不了)就不落地、不落盘,节流也退回去,装好后重新对账。
        guard libraryAnswersForBackfill, library.isReady || !computation.catalogUnanswered else {
            lastRemainingCountRefreshAt = .distantPast
            return .notCounted
        }
        // 代次被顶替与"输入真的变了"必须分开: 被顶替时接管的那次刷新还在跑,
        // 把节流时间戳退回 .distantPast 会让它之后的 start() 再次整库同步对账。
        // "歌曲代次动了"又要再分出来: 扫描每 1.5 s 发布一次库, 整场扫描里
        // 几乎每一次 off-main 对账都会跨过一次发布。那只说明快照稍微旧了,
        // 数字仍然自洽, 可以发给源卡片; 队列则保持脏着, 下一轮照旧对账。
        let superseded = remainingCountComputationGeneration != computationGeneration
        let application = MetadataBackfillRemainingCountRefreshPolicy.application(
            superseded: superseded,
            songGenerationChanged:
                libraryRowsGeneration != songMutationGeneration,
            queueGenerationChanged: queueMutationGeneration != queueGeneration,
            semanticInputsChanged: backfillableSourceIDs() != input.sourceIDs
                || bareOnlySourceIDs() != input.bareOnlySourceIDs
                || containerCodecOnlySourceIDs() != input.containerCodecOnlySourceIDs
                || library.disabledSourceIDs != input.disabledSourceIDs
                || isWaitingForWiFi != input.isWaitingForWiFi
        )
        switch application {
        case .discard:
            let staleReason: MetadataBackfillRemainingCountRefreshPolicy.StaleReason =
                superseded ? .supersededComputation : .inputsChanged
            if MetadataBackfillRemainingCountRefreshPolicy
                .throttleResetsAfterFailure(reason: staleReason) {
                lastRemainingCountRefreshAt = .distantPast
            }
            return RemainingCountLanding(applied: false, remainingInSnapshot: computation.remainingTotal)
        case .applyKeepingQueueDirty:
            // 这份快照算在一次资料库发布之前, 数字只能少算不会多算。发布给
            // 源卡片没问题, 但节流必须像 HEAD 上的 `.inputsChanged` 那样退回,
            // 否则接下来最多一个刷新间隔里, 谁都拿不到更新的数 —— 后台唤醒
            // 里没有 SwiftUI 场景去把队列重新标脏, 那就再没有别的信号了。
            lastRemainingCountRefreshAt = .distantPast
            applyRemainingCounts(computation, precedesLibraryPublication: true)
        case .apply:
            applyRemainingCounts(computation, precedesLibraryPublication: false)
        }
        return RemainingCountLanding(applied: true, remainingInSnapshot: computation.remainingTotal)
    }

    /// `trimmingCharacters(in:).isEmpty` 要为每个字段分配一个新字符串。整库
    /// 对账每首歌要问三个字段, 万首级曲库一轮就是几万次无谓分配, 而这一轮会
    /// 反复跑一整场回填。判定等价, 只是不分配。
    @inline(__always)
    private nonisolated static func hasVisibleContent(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.contains { !$0.isWhitespace && !$0.isNewline }
    }

    nonisolated static func computeRemainingCounts(
        _ input: RemainingCountsInput
    ) -> RemainingCountsComputation {
        var bySource: [String: Int] = [:]
        var deferredBySource: [String: Int] = [:]
        var statusBySource: [String: Int] = [:]
        var summaries: [String: MetadataBackfillSourceSummary] = [:]
        var displayItems: [MetadataBackfillStatusDisplayItem] = []
        var displayItemsSignature = MetadataBackfillStatusSignature()
        bySource.reserveCapacity(input.sourceIDs.count)
        deferredBySource.reserveCapacity(input.sourceIDs.count)
        statusBySource.reserveCapacity(input.sourceIDs.count)
        summaries.reserveCapacity(input.sourceIDs.count)
        for sourceID in input.sourceIDs {
            // 来源集合本身无序, 用异或折叠, 使增删来源同样算作变化。
            displayItemsSignature.combine(sourceID: sourceID)
        }
        var total = 0
        var deferredTotal = 0
        var statusTotal = 0
        var failedTotal = 0
        // 一首一首的判定,目录流式与内存走查共用。
        func visit(_ song: Song, _ row: LibraryCatalogMaintenanceRow) -> Bool {
            let workReasons = Self.workReasons(
                song,
                restrictToBareRows: MetadataBackfillEligibilityPolicy.restrictsToBareRows(
                    sourceUsesBareInventory: input.bareOnlySourceIDs.contains(song.sourceID),
                    isStreamDescriptor: song.isStreamDescriptor
                ),
                row: row,
                containerCodecOnly: input.containerCodecOnlySourceIDs.contains(song.sourceID)
            )
            let failed = row.flags.contains(.failed)
            let sourceIssue = row.flags.contains(.sourceIssue)
            let sessionGivenUp = row.flags.contains(.sessionGivenUp)
            let deferredRetry = row.flags.contains(.deferredRetry)
            let diagnostic = row.diagnostic
            let stillNeedsDetails = !workReasons.isEmpty
            let hasTerminalOrSourceFailure = failed || sourceIssue
            let automaticRetriesExhausted = Self.automaticRetriesExhausted(
                retryCount: row.retryCount,
                sourceID: song.sourceID,
                sourceRetryCounts: input.sourceTransientFailureCounts
            )
            let isDeferredRetry = deferredRetry
                && !hasTerminalOrSourceFailure
                && stillNeedsDetails
            if isDeferredRetry {
                deferredBySource[song.sourceID, default: 0] += 1
                deferredTotal += 1
            }

            let hasDeferredRetryState = deferredRetry
                || (row.retryCount > 0 && sessionGivenUp)
            let sourceUnavailable = input.disabledSourceIDs.contains(song.sourceID)
                || diagnostic?.state == .sourceUnavailable
                || (row.flags.contains(.sessionNetworkParked) && !hasDeferredRetryState)
                || ((input.sourceTransientFailureCounts[song.sourceID] ?? 0) > 0
                    && sessionGivenUp
                    && !hasDeferredRetryState)
            if let itemState = MetadataBackfillItemStatePolicy.resolve(
                needsInspection: stillNeedsDetails,
                hasUnreadableTags: failed,
                hasPlayableIncompleteDetails: row.flags.contains(.incomplete),
                hasFileIssue: sourceIssue,
                hasDeferredRetry: hasDeferredRetryState,
                isSourceUnavailable: sourceUnavailable,
                isStalled: row.flags.contains(.sessionStallParked),
                isWaitingForWiFi: input.isWaitingForWiFi
            ), MetadataBackfillItemStatePolicy.isListed(
                itemState, isSpokenWord: input.spokenWordSongIDs.contains(song.id)
            ) {
                summaries[song.sourceID, default: MetadataBackfillSourceSummary()]
                    .record(itemState)
                let displayItem = MetadataBackfillStatusDisplayItem(
                    songID: song.id,
                    title: song.title,
                    artistName: song.artistName,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat.rawValue.uppercased(),
                    hasMissingDuration: song.duration <= 0,
                    state: itemState,
                    workReasons: workReasons,
                    diagnostic: diagnostic,
                    attemptCount: max(
                        diagnostic?.attemptCount ?? 0,
                        max(
                            row.retryCount,
                            input.sourceTransientFailureCounts[song.sourceID] ?? 0
                        )
                    )
                )
                if song.sourceID == input.displaySourceID { displayItems.append(displayItem) }
                displayItemsSignature.combine(item: displayItem, sourceID: song.sourceID)
            }

            let hasFailed = hasTerminalOrSourceFailure
                || sessionGivenUp
                || automaticRetriesExhausted
            // `statusCount` is the truthful unresolved-inspection total shown
            // on source cards. A source circuit breaker can park hundreds of
            // untouched rows after one real request fails; keep all those rows
            // in the total while `deferredRetryCount` reports only the request
            // IDs that actually failed.
            if stillNeedsDetails && !hasTerminalOrSourceFailure {
                statusBySource[song.sourceID, default: 0] += 1
                statusTotal += 1
            }
            if hasFailed {
                if stillNeedsDetails { failedTotal += 1 }
                return true
            }
            guard stillNeedsDetails else { return true }
            bySource[song.sourceID, default: 0] += 1
            total += 1
            return true
        }
        var streamedFromCatalog = false
        if let catalog = input.catalog {
            do {
                try Self.streamRemainingCounts(
                    from: catalog, sourceIDs: input.sourceIDs, maintenance: input.maintenance, visit: visit
                )
                streamedFromCatalog = true
            } catch {
                // 读到一半出错:已经数进去的作废,整轮改数内存里的整库。
                plog("⚠️ Backfill: counting from the catalog failed, counting the in-memory library: \(error.localizedDescription)")
                bySource = [:]; deferredBySource = [:]; statusBySource = [:]; summaries = [:]; displayItems = []
                displayItemsSignature = MetadataBackfillStatusSignature()
                for sourceID in input.sourceIDs { displayItemsSignature.combine(sourceID: sourceID) }
                total = 0; deferredTotal = 0; statusTotal = 0; failedTotal = 0
            }
        }
        if !streamedFromCatalog {
            forEachWithMaintenance(
                input.songs,
                store: input.maintenance,
                where: { input.sourceIDs.contains($0.sourceID) },
                visit
            )
        }
        return RemainingCountsComputation(
            remainingBySource: bySource, deferredBySource: deferredBySource, statusBySource: statusBySource,
            summaries: summaries, displayItems: displayItems, displayItemsSignature: displayItemsSignature,
            remainingTotal: total, deferredTotal: deferredTotal, statusTotal: statusTotal, failedTotal: failedTotal,
            // 歌曲模型不在内存里而目录没数成:答不了,不是「什么都不剩」(S7f)。
            catalogUnanswered: input.requiresCatalog && !streamedFromCatalog
        )
    }

    /// - Parameter precedesLibraryPublication: pass `true` when the computation
    ///   ran across a library publication. The published numbers are then a
    ///   consistent past state — good enough for the source card — but the
    ///   queue stays dirty so `hasPendingWork` keeps answering honestly and the
    ///   next reconcile still runs, the queue-state file is not rewritten with a
    ///   total that is known to under-report, and a `0` total is not taken as
    ///   proof that there is nothing left to do.
    private func applyRemainingCounts(
        _ computation: RemainingCountsComputation,
        precedesLibraryPublication: Bool = false
    ) {
        let signpost = PrimuseSignposts.hitch.beginInterval("backfill.remainingCounts")
        defer { PrimuseSignposts.hitch.endInterval("backfill.remainingCounts", signpost) }
        var presentationChanged = false
        if remainingCountBySourceID != computation.remainingBySource {
            remainingCountBySourceID = computation.remainingBySource
            presentationChanged = true
        }
        if cachedRemainingCount != computation.remainingTotal {
            cachedRemainingCount = computation.remainingTotal
        }
        if deferredRetryCountBySourceID != computation.deferredBySource {
            deferredRetryCountBySourceID = computation.deferredBySource
            presentationChanged = true
        }
        if cachedDeferredRetryCount != computation.deferredTotal {
            cachedDeferredRetryCount = computation.deferredTotal
        }
        if statusCountBySourceID != computation.statusBySource {
            statusCountBySourceID = computation.statusBySource
            presentationChanged = true
        }
        if cachedStatusCount != computation.statusTotal {
            cachedStatusCount = computation.statusTotal
        }
        if cachedFailedCount != computation.failedTotal {
            cachedFailedCount = computation.failedTotal
        }
        if sourceStatusSummaries != computation.summaries {
            sourceStatusSummaries = computation.summaries
            presentationChanged = true
        }
        // 展示行不再常驻(状态页打开时按源现算):这里只比指纹,变了就推进 `statusRevision`,
        // 开着的状态页据此重取。
        if statusDisplayItemsSignature != computation.displayItemsSignature {
            statusDisplayItemsSignature = computation.displayItemsSignature
            presentationChanged = true
        }
        if presentationChanged {
            statusRevision = statusRevision == .max ? 1 : statusRevision + 1
        }
        refreshDetailsStatusCells()
        guard !precedesLibraryPublication else {
            // 只把数字发出去。落盘会把这个偏小的总数写进 backfill-queue-state.json,
            // 而后台唤醒里那份文件就是唯一的信号; `remainingTotal == 0` 同理,
            // 不能拿一个已知偏小的零去收掉 Wi-Fi 等待与蜂窝提示。
            return
        }
        reconciledQueueGeneration = queueMutationGeneration
        queueNeedsRefresh = false
        persistQueueStateIfNeeded(needsRefresh: false)
        if computation.remainingTotal == 0 {
            isWaitingForWiFi = false
            setCellularPromptPresented(false)
        }
    }

    private func markQueueDirty() {
        queueMutationGeneration = queueMutationGeneration == .max
            ? 1
            : queueMutationGeneration + 1
        queueNeedsRefresh = true
        let defaults = Self.queueDefaults
        defaults.set(
            queueMutationGeneration,
            forKey: Self.queueMutationGenerationDefaultsKey
        )
        defaults.set(true, forKey: Self.queueDirtyDefaultsKey)
        persistQueueStateIfNeeded(needsRefresh: true)
    }

    private func persistQueueStateIfNeeded(needsRefresh: Bool) {
        let state = QueueState(
            needsRefresh: needsRefresh,
            reconciledGeneration: reconciledQueueGeneration,
            remainingCount: cachedRemainingCount,
            failedCount: cachedFailedCount,
            deferredRetryCount: cachedDeferredRetryCount,
            statusCount: cachedStatusCount,
            remainingCountBySourceID: remainingCountBySourceID,
            deferredRetryCountBySourceID: deferredRetryCountBySourceID,
            statusCountBySourceID: statusCountBySourceID
        )
        guard persistedQueueState != state else { return }
        persistedQueueState = state
        let url = queueStateURL
        let previous = queueStatePersistenceTask
        queueStatePersistenceTask = Task.detached(priority: .utility) {
            _ = await previous?.value
            guard let data = try? JSONEncoder().encode(state) else { return }
            do {
                try data.write(to: url, options: .atomic)
                Self.queueDefaults.set(
                    state.needsRefresh,
                    forKey: Self.queueDirtyDefaultsKey
                )
            } catch {
                Self.queueDefaults.set(true, forKey: Self.queueDirtyDefaultsKey)
            }
        }
    }

    private static var canRunAutomaticMaintenance: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .background
        #else
        true
        #endif
    }

    /// Number of songs whose remaining inspection work is currently blocked by
    /// a terminal error, an exhausted retry budget, or a session park.
    var failedCount: Int {
        cachedFailedCount
    }

    private func recordDiagnostic(
        songID: String,
        state: MetadataBackfillItemState,
        reason: String?,
        attemptCount: Int
    ) {
        let resolvedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = MetadataBackfillDiagnosticRecord(
            state: state,
            reason: (resolvedReason?.isEmpty == false ? resolvedReason : nil)
                ?? String(localized: "metadata_status_reason_unknown"),
            attemptCount: attemptCount,
            lastAttemptAt: Date()
        )
        guard diagnosticRecords[songID] != record else { return }
        diagnosticRecords[songID] = record
        saveDiagnostics()
    }

    private func clearDiagnostic(songID: String) {
        guard diagnosticRecords.removeValue(forKey: songID) != nil else { return }
        saveDiagnostics()
    }

    /// Explicit user retry resets both per-song and source-wide automatic retry
    /// budgets. Only rows that still have inspection work and are actually
    /// blocked are reopened.
    @discardableResult
    func retryFailed(
        forSource sourceID: String? = nil,
        startImmediately: Bool = true
    ) -> Int {
        // 歌曲模型不在内存里(放掉了,或这次启动没装):逐首要看的歌曲表是空的,在这里找不到要重开的。有被拦下的账时
        // 先占用模型(`.userAction`)装回来再照常做(要知道重开了几首的,用 `retryFailedLoadingTheModelIfNeeded`);
        // 一条都没有就什么也不做,同模型在内存里时。
        guard library.isReady else {
            if hasBlockedInspectionRows {
                Task { @MainActor [weak self] in
                    _ = await self?.retryFailedLoadingTheModelIfNeeded(forSource: sourceID, startImmediately: startImmediately)
                }
            }
            return 0
        }
        let reasons = makeRowWorkReasons()
        let sourceRetryCounts = sourceTransientFailureCounts
        var retryIDs = Set<String>()
        var sourceIDs = Set<String>()
        // 逐首的账按块取(账在目录里时不逐首点查、不挤掉行缓存)。
        Self.forEachWithMaintenance(library.songs, store: maintenance, where: { song in
            sourceID == nil || song.sourceID == sourceID
        }) { song, row in
            if MetadataBackfillRetrySelectionPolicy.shouldReopen(
                needsInspection: !reasons(song, row).isEmpty,
                hasConfirmedFailure: row.flags.contains(.failed),
                hasFileIssue: row.flags.contains(.sourceIssue),
                isSessionParked: row.flags.contains(.sessionGivenUp),
                automaticRetriesExhausted: Self.automaticRetriesExhausted(
                    retryCount: row.retryCount,
                    sourceID: song.sourceID,
                    sourceRetryCounts: sourceRetryCounts
                )
            ) {
                retryIDs.insert(song.id)
                sourceIDs.insert(song.sourceID)
            }
            return true
        }
        guard !retryIDs.isEmpty else { return 0 }
        lastProcessedSnapshotIDs.subtract(retryIDs)
        displayArtworkAttemptedIDs.subtract(retryIDs)
        // An explicit retry reopens the affected rows as ordinary pending
        // inspection. Keeping every source-parked row in the deferred set would
        // recreate the misleading "hundreds of retries" count after one
        // connector failure. 失败、暂停、待重试、封面放弃、各项「读过了」、诊断与重试次数一笔清掉。
        maintenance.update(retryIDs, .init(
            clearFlags: [
                .failed, .incomplete, .sourceIssue, .sessionGivenUp, .sessionNetworkParked, .sessionStallParked,
                .deferredRetry, .artworkGivenUp, .deferredArtwork, .playbackArtwork,
                .titleChecked, .albumArtistChecked, .albumArtistRechecked, .artistChecked,
            ],
            retryCount: 0,
            note: .clear
        ))
        mutateDeferredRetries { $0.subtract(retryIDs) }
        for id in retryIDs { deferredFLACPictureHeaders[id] = nil }
        for sourceID in sourceIDs {
            sourceTransientFailureCounts[sourceID] = nil
            gatewayBackoff.reset(sourceID: sourceID)
        }
        saveFailed()
        saveDeferredRetries()
        saveDiagnostics()
        saveInspectionState()
        saveRetryCounts()
        plog("📥 Backfill: retryFailed reopened \(retryIDs.count) blocked inspections")
        // 6c: 不在主线程上对账:标脏,接着的 `start()` 在后台执行器上重数(单源的用户读取照旧当场数,见那里)。
        markQueueDirty()
        if startImmediately {
            if let sourceID {
                startUserInitiated(sourceID: sourceID)
            } else {
                start()
            }
        }
        return retryIDs.count
    }

    /// 同 `retryFailed`,歌曲模型不在内存里而有被拦下的账时先装回来(占用 `.userAction`,做完放手),返回重开了几首。
    /// 装不回来(超过 `SongModelArrayRead.defaultTimeout`)时 0,什么也没动。
    func retryFailedLoadingTheModelIfNeeded(forSource sourceID: String? = nil, startImmediately: Bool = true) async -> Int {
        if library.isReady { return retryFailed(forSource: sourceID, startImmediately: startImmediately) }
        guard hasBlockedInspectionRows else { return 0 }
        return await SongModelArrayRead.holding(library) {
            self.retryFailed(forSource: sourceID, startImmediately: startImmediately)
        } ?? 0
    }

    /// 有没有显式重试可能重开的账(确认失败、源出错、本次会话放弃、等着自动重试的)。不读歌曲表:只问账本。
    private var hasBlockedInspectionRows: Bool {
        cachedFailedCount > 0
            || [MetadataBackfillMaintenanceStore.Flags.failed, .sourceIssue, .sessionGivenUp, .deferredRetry]
                .contains { !maintenance.isEmpty($0) }
    }

    func retry(songID: String) {
        guard reopenInspection(for: songID) else { return }
        // 6c: 不在主线程上对账:标脏,`start()` 在后台执行器上重数。
        markQueueDirty()
        start()
    }

    /// Builds 1.9.8 through 1.10.1 cached every embedded SYLT document as one
    /// word-timed line, and automatic writers never replace word-level lyrics
    /// with line-level ones. Re-read just those songs once, the same way the
    /// "re-read tags" action does. A source that cannot be reached right now
    /// gets another try on a later launch (three at most).
    private func repairMergedSynchronizedLyricsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !didAttemptMergedLyricsRepair,
              mergedLyricsRepairTask == nil,
              !defaults.bool(forKey: Self.mergedLyricsRepairDoneKey) else { return }
        didAttemptMergedLyricsRepair = true
        let attempts = defaults.integer(forKey: Self.mergedLyricsRepairAttemptsKey)
        guard attempts < 3 else { return }
        defaults.set(attempts + 1, forKey: Self.mergedLyricsRepairAttemptsKey)

        let readableSourceIDs = manuallyReadableSourceIDs()
        let disabledSourceIDs = library.disabledSourceIDs
        let candidateIDs = library.songs.compactMap { song -> String? in
            guard MergedSynchronizedLyricsRepairPolicy.canCarrySYLT(song.fileFormat),
                  !song.isCueTrack,
                  !song.isStreamDescriptor,
                  readableSourceIDs.contains(song.sourceID),
                  !disabledSourceIDs.contains(song.sourceID) else { return nil }
            return song.id
        }
        guard !candidateIDs.isEmpty else {
            defaults.set(true, forKey: Self.mergedLyricsRepairDoneKey)
            return
        }
        mergedLyricsRepairTask = Task(priority: .utility) { [weak self] in
            var mergedIDs: [String] = []
            for songID in candidateIDs {
                guard !Task.isCancelled else { return }
                if let lines = await MetadataAssetStore.shared.cachedLyrics(forSongID: songID),
                   MergedSynchronizedLyricsRepairPolicy.isMergedDocument(lines) {
                    mergedIDs.append(songID)
                }
            }
            var repaired = 0
            var unresolved = 0
            let repairHold: MusicLibrary.SongModelHold? = mergedIDs.isEmpty ? nil : await self?.library.holdSongModel(.backfill)
            defer { Task { @MainActor in repairHold?.end() } }
            for songID in mergedIDs {
                guard !Task.isCancelled, let self else { return }
                if case .completed(_) = await self.rereadTags(songID: songID) {
                    repaired += 1
                } else {
                    unresolved += 1
                }
            }
            plog("📜 Merged SYLT lyrics repair: checked \(candidateIDs.count), merged \(mergedIDs.count), re-read \(repaired), unresolved \(unresolved)")
            if unresolved == 0 {
                UserDefaults.standard.set(true, forKey: Self.mergedLyricsRepairDoneKey)
            }
            self?.mergedLyricsRepairTask = nil
        }
    }

    func canRereadTags(for song: Song) -> Bool {
        !song.isCueTrack
            && !song.isStreamDescriptor
            && (manuallyReadableSourceIDs().contains(song.sourceID)
                || (EmbeddedMediaTrackInventory.supports(song) && catalogProvidesOriginalMedia(song.sourceID)))
            && !library.disabledSourceIDs.contains(song.sourceID)
    }

    func canRereadTags(songID: String, expectedSourceID: String) -> Bool {
        // 文件夹菜单逐行问这一句, 看的只是源和文件类型: 可见集那一行就够, 也不让菜单跟着
        // 每一次补读落库重算。
        guard let song = library.song(id: songID),
              song.sourceID == expectedSourceID else {
            return false
        }
        return canRereadTags(for: song)
    }

    func isRereadingTags(songID: String) -> Bool {
        manuallyReadingSongIDs.contains(songID)
            || activeReadSongIDs.contains(songID)
    }

    func needsPlaybackTagRead(
        songID: String,
        expectedSourceID: String
    ) -> Bool {
        guard let song = library.storedSong(id: songID),
              song.sourceID == expectedSourceID,
              canRereadTags(for: song),
              backfillableSourceIDs().contains(song.sourceID),
              !playbackTerminalFailureIdentities.contains(
                PlaybackTagReadIdentity(song)
              ) else {
            return false
        }
        return needsNetworkPlaybackTagRead(song)
            || DeferredEmbeddedArtworkPolicy.extractsFromPlaybackCache(
                state: deferredArtworkState(for: song)
            )
    }

    /// 放这首歌时还要再发网络读取的: 标签没读完、等着读内嵌歌词、封面等露面读取、
    /// 封面内容被容量清理掉。只等播放缓存的封面不算, 见 `awaitPlaybackCacheArtwork`。
    private func needsNetworkPlaybackTagRead(_ song: Song) -> Bool {
        needsBackfill(song) || peerLyricsPendingIDs.contains(song.id)
            || deferredArtworkIDs.contains(song.id)
            || song.coverArtFileName.map {
                artworkStore.isCoverContentEvicted(named: $0)
            } == true
    }

    /// Playback uses the same bounded single-file reader as the explicit menu
    /// action without reopening the whole-library queue or resetting persisted
    /// retry budgets. A track switch cancels the caller task and is recorded as
    /// a neutral outcome.
    func rereadTagsForPlayback(
        songID: String,
        expectedSourceID: String,
        awaitsCachedArtwork: Bool = true
    ) async -> PlaybackSingleSongTagReadResult {
        guard let song = library.storedSong(id: songID),
              song.sourceID == expectedSourceID,
              canRereadTags(for: song),
              backfillableSourceIDs().contains(song.sourceID) else {
            return .unsupported
        }
        guard needsPlaybackTagRead(
            songID: songID,
            expectedSourceID: expectedSourceID
        ) else {
            return .notNeeded
        }
        // 只差内嵌封面、而封面只能等播放缓存的歌: 不再发网络请求。登记下来, 这首歌整首
        // 进了播放缓存就从缓存文件里取。
        guard needsNetworkPlaybackTagRead(song) else {
            if awaitsCachedArtwork { awaitPlaybackCacheArtwork(for: song) }
            return .notNeeded
        }
        guard !activeReadSongIDs.contains(songID) else {
            return .alreadyReading
        }
        guard manuallyReadingSongIDs.insert(songID).inserted else {
            return .alreadyReading
        }
        defer { manuallyReadingSongIDs.remove(songID) }

        let outcome = await processOne(song, isExplicitReread: true)
        if outcome.cancelled { return .cancelled }
        let result = await applySingleSongTagReadOutcome(outcome, original: song)
        // 有界读取还是没找到、封面可能在窗口外: 接着等这次播放的缓存。
        if awaitsCachedArtwork, let live = library.storedSong(id: songID) {
            awaitPlaybackCacheArtwork(for: live)
        }
        let identity = PlaybackTagReadIdentity(song)
        switch result {
        case .completed(let kind):
            playbackTerminalFailureIdentities.remove(identity)
            return .completed(kind)
        case .alreadyReading:
            return .alreadyReading
        case .unsupported:
            return .unsupported
        case .failed(let reason):
            if outcome.transientFailure {
                return .retryableFailure(reason: reason)
            }
            playbackTerminalFailureIdentities.insert(identity)
            return .failed(reason: reason)
        }
    }

    // MARK: - 延后的内嵌封面

    func loadFLACArtworkForPlayback(for original: Song) async {
        let id = original.id
        while isRereadingTags(songID: id) {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        guard !Task.isCancelled, let song = library.visibleSong(id: id),
              PlaybackTagReadIdentity(song) == PlaybackTagReadIdentity(original),
              song.fileFormat == .flac, song.coverArtFileName?.isEmpty ?? true,
              sourceDefersEmbeddedArtwork(song), deferredArtworkState(for: song) != .checkedNone else { return }
        let allowsNetwork = readingMode.readsAutomatically && canDispatchUnderCurrentNetworkPolicy(song)
            && !rangeIgnoringSourceIDs.contains(song.sourceID)
        let header = deferredFLACPictureHeaders[id]
        let manager = sourceManager
        do {
            let data = try await Self.withHardTimeout(seconds: Self.explicitRereadTimeout) {
                try await manager.embeddedFLACCoverDuringPlayback(for: song, headerOffset: header, allowsNetwork: allowsNetwork)
            }
            if let data, await library.installEmbeddedCover(data, for: song, store: artworkStore) {
                finishDeferredArtwork(songID: id)
                if peerCoverKeyBySongID[id] != nil { schedulePeerCoverSweep() }
                return
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if allowsNetwork, Self.indicatesRangeUnsupported(error) { noteRangeIgnoringSource(song) }
        }
        if !Task.isCancelled { awaitPlaybackCacheArtwork(for: song) }
    }

    /// 这首歌的内嵌封面眼下在等什么, 见 `DeferredEmbeddedArtworkState`。
    private func deferredArtworkState(for song: Song) -> DeferredEmbeddedArtworkState {
        DeferredEmbeddedArtworkPolicy.state(
            hasCover: !(song.coverArtFileName?.isEmpty ?? true),
            formatSupportsEmbeddedArtwork: MetadataBackfillEligibilityPolicy.embeddedArtworkFormats
                .contains(song.fileFormat),
            awaitingDisplay: deferredArtworkIDs.contains(song.id),
            awaitingPlayback: playbackArtworkIDs.contains(song.id),
            artworkInspectionClosed: artworkGivenUpIDs.contains(song.id)
        )
    }

    /// 封面会延后的源: 按文件读标签的远端源。服务端曲库的封面走服务器的封面接口, 本机文件
    /// 整读没有网络代价, 都不在内。
    private func sourceDefersEmbeddedArtwork(_ song: Song) -> Bool {
        canRereadTags(for: song)
            && backfillableSourceIDs().contains(song.sourceID)
            && !directFileSourceIDs().contains(song.sourceID)
    }

    /// 有界读取没找到封面: 记下是等播放缓存, 还是看全了没有。
    private func noteArtworkMissDisposition(songID: String, awaitsPlayback: Bool, flacPictureHeader: Int? = nil) {
        deferredArtworkIDs.remove(songID)
        if awaitsPlayback {
            playbackArtworkIDs.insert(songID)
            if let flacPictureHeader { deferredFLACPictureHeaders[songID] = flacPictureHeader }
        } else {
            playbackArtworkIDs.remove(songID)
            deferredFLACPictureHeaders[songID] = nil
            artworkAwaitingCacheIDs.remove(songID)
        }
        scheduleStatePersistence()
    }

    private func displayArtworkReadAllowed() -> Bool {
        DeferredEmbeddedArtworkPolicy.displayReadAllowed(
            onUnmeteredNetwork: NetworkMonitor.shared.isOnUnmeteredNetwork,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalStateIsSeriousOrCritical: ProcessInfo.processInfo.thermalState == .serious
                || ProcessInfo.processInfo.thermalState == .critical,
            automaticReadingPaused: !readingMode.readsAutomatically
        )
    }

    /// 列表、网格、播放页上露面的歌: 封面在等露面读取的, 读一次首段找内嵌封面(按标签声明
    /// 的长度补, 最多 2 MB)。读取不在主线程上; 同时最多两首; 格子消失(任务被取消)就停,
    /// 下次露面再读。读完一次(不论有没有)这次启动里不再读; 首段看全了没有就记成没有, 以后
    /// 也不再读; 没看全的改等播放缓存。绝大多数歌第一行就返回, 不挂起。
    func loadDeferredEmbeddedArtworkForDisplay(songID: String) async {
        guard deferredArtworkIDs.contains(songID),
              !displayArtworkAttemptedIDs.contains(songID),
              !displayArtworkReadingIDs.contains(songID),
              let song = library.storedSong(id: songID),
              DeferredEmbeddedArtworkPolicy.readsOnDisplay(
                state: deferredArtworkState(for: song),
                sourceReadsFiles: sourceDefersEmbeddedArtwork(song),
                isCueTrack: song.isCueTrack,
                isStreamDescriptor: song.isStreamDescriptor,
                attemptedThisSession: false,
                alreadyReading: activeReadSongIDs.contains(songID)
                    || manuallyReadingSongIDs.contains(songID)
              ),
              displayArtworkReadAllowed() else { return }
        while displayArtworkReadingIDs.count >= DeferredEmbeddedArtworkPolicy.displayReadConcurrency {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !displayArtworkAttemptedIDs.contains(songID),
                  !displayArtworkReadingIDs.contains(songID) else { return }
        }
        guard !Task.isCancelled, displayArtworkReadAllowed(),
              !activeReadSongIDs.contains(songID),
              !manuallyReadingSongIDs.contains(songID) else { return }
        displayArtworkReadingIDs.insert(songID)
        defer { displayArtworkReadingIDs.remove(songID) }

        let sourceManager = self.sourceManager
        let metadataService = self.metadataService
        let ignoresRange = !song.isStreamDescriptor && rangeIgnoringSourceIDs.contains(song.sourceID)
        let started = Date()
        let result: DeferredArtworkReadResult
        do {
            result = try await Self.withHardTimeout(seconds: Self.perSongTimeout) {
                let reader = try await sourceManager.metadataRangeReader(for: song)
                return try await Self.readDisplayArtworkHead(
                    song: song,
                    reader: reader,
                    metadataService: metadataService,
                    sourceIgnoresRange: ignoresRange
                )
            }
        } catch {
            // 格子消失: 不算读过, 下次露面再读。
            if error is CancellationError || Task.isCancelled { return }
            displayArtworkAttemptedIDs.insert(songID)
            if Self.indicatesRangeUnsupported(error) { noteRangeIgnoringSource(song) }
            plog("🖼️ Deferred artwork: display read failed '\(song.title)': \(error.localizedDescription)")
            return
        }
        displayArtworkAttemptedIDs.insert(songID)
        plog(String(
            format: "🖼️ Deferred artwork: display read '%@' bytes=%d in %.2fs found=%@",
            song.title, result.inspectedByteCount, Date().timeIntervalSince(started),
            result.coverReference == nil ? "no" : "yes"
        ))
        await applyDeferredEmbeddedArtwork(result, to: song)
    }

    private struct DeferredArtworkReadResult: Sendable {
        /// 存进封面库的引用; nil 表示没找到。
        let coverReference: String?
        /// 没找到时: 这次没看全, 改等播放缓存。
        let awaitsPlayback: Bool
        let inspectedByteCount: Int
    }

    /// 露面读取: 首段 256 KB, 按 ID3 / FLAC 块链 / 开头的 moov / Ogg、WMA 的声明往后补,
    /// 最多 `displayMaximumHeadByteCount`。moov 在文件末尾的 MP4 不追过去, 等播放缓存。
    private nonisolated static func readDisplayArtworkHead(
        song: Song,
        reader: SourceManager.MetadataRangeReader,
        metadataService: MetadataService,
        sourceIgnoresRange: Bool
    ) async throws -> DeferredArtworkReadResult {
        let limit = DeferredEmbeddedArtworkPolicy.displayMaximumHeadByteCount
        let fileLimit = song.fileSize > 0 ? min(Int(clamping: song.fileSize), limit) : limit
        func fetch(_ offset: Int64, _ length: Int64) async throws -> Data {
            // 不认 Range 的源只有首段读得到(从 200 的整文件响应开头切)。
            if sourceIgnoresRange,
               !WholeResourceMetadataRangePolicy.consumesWholeResponsePrefix(
                requestedOffset: offset,
                requestedLength: length
               ) {
                throw MetadataRangeReadError.suffixRangeUnsupported
            }
            return try await reader.fetch(offset: offset, length: length, intent: .bulkBounded)
        }
        var data = try await fetch(
            0,
            Int64(min(fileLimit, DeferredEmbeddedArtworkPolicy.displayInitialHeadByteCount))
        )
        let parserExtension = RemoteMetadataInspectionPolicy.parserFileExtension(
            declaredFileExtension: song.fileFormat.rawValue,
            signature: AudioFileSignaturePolicy.inspect(data)
        )
        let isISOBaseMedia = RemoteMetadataInspectionPolicy.tailStrategy(
            fileExtension: parserExtension,
            isExplicitReread: false
        ) == .isoBaseMedia
        var locatedPicture: Data?
        var additionalPictureBytes = 0
        var skippedIncompleteHead = false
        while data.count < fileLimit {
            try Task.checkCancellation()
            let wanted: Int?
            if parserExtension == "mp3" {
                wanted = FileMetadataReader.id3TagByteCount(in: data)
            } else if parserExtension == "flac" {
                wanted = RemoteMetadataReadPolicy.expandedFLACReadSize(fileSize: song.fileSize, currentData: data)
                if let wanted, wanted > fileLimit, song.fileSize > 0, !sourceIgnoresRange {
                    // 连续读到上限也读不完整个块。把剩下的展示预算用在图片上，跳过填充。
                    skippedIncompleteHead = true
                    locatedPicture = try await RemoteMetadataReadPolicy.readFLACArtwork(
                        head: data, fileSize: song.fileSize, maximumFetchedBytes: fileLimit - data.count,
                        maximumRequests: 3, fetch: { offset, length in
                            let bytes = try await fetch(offset, length)
                            additionalPictureBytes += bytes.count
                            return bytes
                        }, decodePicture: FileMetadataReader.completeFLACPicture
                    )
                    break
                }
            } else if isISOBaseMedia {
                wanted = RemoteMetadataReadPolicy.expandedISOBaseMediaReadSize(
                    fileSize: song.fileSize,
                    currentData: data
                )
            } else if boundedHeadTagExtensions.contains(parserExtension) {
                wanted = EmbeddedTagMetadataParser.expandedHeadReadSize(
                    fileSize: song.fileSize,
                    currentData: data,
                    fileExtension: parserExtension
                )
            } else {
                wanted = nil
            }
            guard let wanted, min(wanted, fileLimit) > data.count else { break }
            let expanded = try await RemoteMetadataReadPolicy.extendingHead(
                data,
                to: min(wanted, fileLimit),
                fetch: fetch
            )
            guard expanded.count > data.count else { break }
            data = expanded
        }
        try Task.checkCancellation()
        let metadata = await metadataService.loadEmbeddedMetadata(
            from: data,
            fileExtension: song.fileFormat.rawValue,
            fallbackTitle: MediaMetadataTextRepair.fileNameTitle(from: song.filePath) ?? song.title
        )
        let inspectedByteCount = data.count + additionalPictureBytes
        if let cover = locatedPicture ?? metadata.coverArtData, !cover.isEmpty,
           let reference = await MetadataAssetStore.shared.storeAttributedCover(
            cover,
            songID: song.id,
            origin: .embedded
           ) {
            return DeferredArtworkReadResult(
                coverReference: reference,
                awaitsPlayback: false,
                inspectedByteCount: inspectedByteCount
            )
        }
        return DeferredArtworkReadResult(
            coverReference: nil,
            awaitsPlayback: skippedIncompleteHead || boundedArtworkMissAwaitsPlayback(
                song: song,
                parserExtension: parserExtension,
                inspectedHead: data,
                readsCompleteFile: false,
                containerMetadataComplete: false,
                tailUnreadable: false,
                byteLimit: limit
            ),
            inspectedByteCount: inspectedByteCount
        )
    }

    private func canExtractPlaybackCacheArtwork(for song: Song) -> Bool {
        let state = deferredArtworkState(for: song)
        if song.fileFormat == .flac, song.coverArtFileName?.isEmpty ?? true { return state != .checkedNone }
        return DeferredEmbeddedArtworkPolicy.extractsFromPlaybackCache(state: state)
    }

    /// 放这首歌时: 封面在等的, 播放缓存里已经有整首就马上取, 没有就登记下来, 缓存文件
    /// 一变再看。只读本机的缓存文件, 不发网络请求。
    private func awaitPlaybackCacheArtwork(for song: Song) {
        guard canExtractPlaybackCacheArtwork(for: song),
              sourceDefersEmbeddedArtwork(song),
              // 已经登记过的歌交给缓存变动通知, 播放状态反复变化时不再一遍遍去看缓存。
              artworkAwaitingCacheIDs.insert(song.id).inserted else { return }
        // 缓存关着时登记的歌永远等不到, 只留最近这些, 每次缓存变动要看的也有限。
        if artworkAwaitingCacheIDs.count > 64,
           let stale = artworkAwaitingCacheIDs.first(where: { $0 != song.id }) {
            artworkAwaitingCacheIDs.remove(stale)
        }
        if playbackCacheArtworkObserver == nil {
            playbackCacheArtworkObserver = NotificationCenter.default.addObserver(
                forName: .primuseAudioCacheFilesDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.schedulePlaybackCacheArtworkCheck()
                }
            }
        }
        schedulePlaybackCacheArtworkCheck()
    }

    private func schedulePlaybackCacheArtworkCheck() {
        guard !artworkAwaitingCacheIDs.isEmpty else { return }
        playbackCacheArtworkRecheck = true
        guard playbackCacheArtworkTask == nil else { return }
        playbackCacheArtworkTask = Task { [weak self] in
            await self?.extractAwaitedArtworkFromPlaybackCache()
            self?.playbackCacheArtworkTask = nil
        }
    }

    private func extractAwaitedArtworkFromPlaybackCache() async {
        while playbackCacheArtworkRecheck, !Task.isCancelled {
            playbackCacheArtworkRecheck = false
            for songID in Array(artworkAwaitingCacheIDs) {
                guard let song = library.storedSong(id: songID), canExtractPlaybackCacheArtwork(for: song) else {
                    artworkAwaitingCacheIDs.remove(songID)
                    continue
                }
                // 整首还没进缓存(正在边放边下, 或者缓存关着): 接着等下一次缓存变动。
                guard let url = await sourceManager.cachedURLForBackgroundRead(for: song) else { continue }
                let result = await Self.readCachedFileArtwork(url: url, songID: song.id)
                guard let result else { continue }
                artworkAwaitingCacheIDs.remove(songID)
                plog("🖼️ Deferred artwork: playback cache '\(song.title)' found=\(result.coverReference == nil ? "no" : "yes")")
                await applyDeferredEmbeddedArtwork(result, to: song)
            }
        }
    }

    /// 从播放缓存里那份整首文件取内嵌封面。读不出任何东西(文件刚被清掉、正在换)时返回 nil,
    /// 留着下次再看, 不当成「没有封面」。
    private nonisolated static func readCachedFileArtwork(
        url: URL,
        songID: String
    ) async -> DeferredArtworkReadResult? {
        let metadata = await FileMetadataReader.read(from: url)
        if let cover = metadata.coverArtData, !cover.isEmpty,
           let reference = await MetadataAssetStore.shared.storeAttributedCover(
            cover,
            songID: songID,
            origin: .embedded
           ) {
            return DeferredArtworkReadResult(coverReference: reference, awaitsPlayback: false, inspectedByteCount: 0)
        }
        guard metadata.hasTechnicalProperties else { return nil }
        return DeferredArtworkReadResult(coverReference: nil, awaitsPlayback: false, inspectedByteCount: 0)
    }

    /// 把露面读取或播放缓存读到的结果记下: 有封面就写进这一行; 没有就按看全没看全记去向。
    private func applyDeferredEmbeddedArtwork(_ result: DeferredArtworkReadResult, to song: Song) async {
        guard var live = library.storedSong(id: song.id),
              PlaybackTagReadIdentity(live) == PlaybackTagReadIdentity(song),
              live.coverArtFileName?.isEmpty ?? true else { return }
        guard let reference = result.coverReference else {
            artworkGivenUpIDs.insert(song.id)
            noteArtworkMissDisposition(songID: song.id, awaitsPlayback: result.awaitsPlayback)
            return
        }
        finishDeferredArtwork(songID: song.id)
        live.coverArtFileName = reference
        library.replaceSongs([live])
        if peerCoverKeyBySongID[song.id] != nil { schedulePeerCoverSweep() }
    }

    private func finishDeferredArtwork(songID: String) {
        deferredArtworkIDs.remove(songID)
        playbackArtworkIDs.remove(songID)
        deferredFLACPictureHeaders[songID] = nil
        artworkAwaitingCacheIDs.remove(songID)
        scheduleStatePersistence()
    }

    /// 别的设备恢复了文件标签:这些歌的标记已经撤掉,逐首按文件重读。返回读完了的,以及读不了
    /// 文件(CUE 分轨、服务端曲库、串流描述)、不必再等的;源停用、正在读、读失败的不算,留给下次。
    /// 不经 `restoreFileTags`:那会再记一次恢复,把恢复之后别处又改的字段也作废。
    func rereadForRemoteRestore(songIDs: [String]) async -> Set<String> {
        var settled: Set<String> = []
        for id in songIDs {
            guard !Task.isCancelled else { break }
            guard let song = library.storedSong(id: id) else {
                settled.insert(id)
                continue
            }
            guard !library.disabledSourceIDs.contains(song.sourceID) else { continue }
            guard manuallyReadableSourceIDs().contains(song.sourceID), canRereadTags(for: song) else {
                settled.insert(id)
                continue
            }
            switch await rereadTags(songID: id, expectedSourceID: song.sourceID) {
            case .completed, .unsupported: settled.insert(id)
            case .failed, .alreadyReading: break
            }
        }
        return settled
    }

    /// 恢复文件标签:清掉这些歌的「用户编辑」标记,再按文件重新读一遍 —— 手动编辑与刮削
    /// 改过的标题、艺术家、专辑、年份等换回文件里的标签。服务端曲库源和 CUE 分轨没有能单独
    /// 重读的文件,清掉标记后下一次同步 / 扫描跟随源里的值。返回实际重读的结果。
    func restoreFileTags(songIDs: [String]) async -> MetadataTagRereadProgress {
        let songs = songIDs.compactMap { library.storedSong(id: $0) }
        let cleared = songs.filter { $0.userMetadataEditedAt != nil }.map { song -> Song in
            var song = song
            song.userMetadataEditedAt = nil
            return song
        }
        // 其它设备上的手改(连只换过的封面)一起作废;要在撤掉标记之前记,没记过的老改动靠标记认。
        SongTagEditStore.shared.recordRestore(songIDs: songs.map(\.id))
        if !cleared.isEmpty { library.replaceSongs(cleared) }
        let rereadable = Dictionary(grouping: songs.filter(canRereadTags(for:)), by: \.sourceID)
        plog("🔁 restore file tags songs=\(songs.count) cleared=\(cleared.count) rereading=\(rereadable.values.reduce(0) { $0 + $1.count })")
        var result = MetadataTagRereadProgress(total: rereadable.values.reduce(0) { $0 + $1.count })
        for (sourceID, group) in rereadable {
            let partial = await rereadTags(songIDs: group.map(\.id), expectedSourceID: sourceID) { _ in }
            result.completed += partial.completed
            result.failed += partial.failed
            result.skipped += partial.skipped
            if partial.isCancelled { result.isCancelled = true }
        }
        return result
    }

    func rereadTags(
        songIDs: [String],
        expectedSourceID: String,
        progress: @escaping (MetadataTagRereadProgress) -> Void
    ) async -> MetadataTagRereadProgress {
        // 状态页那一批离开页面后还会一直读下去。它占着这个源时, 请它读完手上这一段就
        // 让出来, 等它让出来再读; 不等的话「恢复文件标签」和文件夹重读会整批算成跳过。
        await waitForUserTagRereadToYield(sourceID: expectedSourceID)
        guard batchRereadingSourceIDs.insert(expectedSourceID).inserted else {
            var result = MetadataTagRereadProgress(total: Set(songIDs).count)
            result.skipped = result.total
            progress(result)
            return result
        }
        defer {
            batchRereadingSourceIDs.remove(expectedSourceID)
            library.flushDeferredLibraryMaintenance()
            refreshStatusSnapshot()
        }
        let scheduler = beginRegisteredTagReread(sourceID: expectedSourceID)
        defer { endRegisteredTagReread(sourceID: expectedSourceID) }
        return await runTagRereadPass(
            songIDs: songIDs,
            sourceID: expectedSourceID,
            scheduler: scheduler
        ) { songID in
            let result = await self.rereadTags(songID: songID, expectedSourceID: expectedSourceID)
            switch result {
            case .completed: return .completed
            case .failed: return .failed
            case .alreadyReading, .unsupported: return .skipped
            }
        } progress: { value in
            progress(value)
        }
    }

    /// 显式批量重读登记进共享预算: 调度器与读速统计。整批接口与状态页那一批共用这几段,
    /// 两条路的并发上限、非前台不放新读取和节流因此始终一样。
    private func beginRegisteredTagReread(
        sourceID: String
    ) -> MetadataReadScheduler<String, MetadataTagRereadBatch.Outcome> {
        let scheduler = MetadataReadScheduler<String, MetadataTagRereadBatch.Outcome>()
        batchSchedulers[sourceID] = scheduler
        activeScheduler?.configurationChanged()
        readProgressAccumulator[sourceID] = MetadataReadingRate(startedAt: Date())
        readingProgress[sourceID] = nil
        return scheduler
    }

    private func endRegisteredTagReread(sourceID: String) {
        batchSchedulers[sourceID] = nil
        readingProgress[sourceID] = nil
        readProgressAccumulator[sourceID] = nil
        activeScheduler?.configurationChanged()
        for other in batchSchedulers.values { other.configurationChanged() }
    }

    private func runTagRereadPass(
        songIDs: [String],
        sourceID expectedSourceID: String,
        scheduler: MetadataReadScheduler<String, MetadataTagRereadBatch.Outcome>,
        read: @escaping @MainActor @Sendable (String) async -> MetadataTagRereadBatch.Outcome,
        progress: @escaping @MainActor (MetadataTagRereadProgress) -> Void
    ) async -> MetadataTagRereadProgress {
        var lastProcessed = 0
        return await MetadataTagRereadBatch.run(
            songIDs: songIDs,
            scheduler: scheduler,
            limits: { [self] in tagRereadLimits(sourceID: expectedSourceID) },
            read: read
        ) { [self] value in
            if value.processed > lastProcessed {
                recordReadCompletion(sourceID: expectedSourceID)
            }
            lastProcessed = value.processed
            progress(value)
            for other in batchSchedulers.values { other.configurationChanged() }
        }
    }

    private func tagRereadLimits(sourceID expectedSourceID: String) -> MetadataBackfillExecutionLimits {
        let budget = MetadataBackfillExecutionPolicy.limits(
            for: .userInitiated,
            preference: readingMode,
            environment: readingEnvironment(sourceID: expectedSourceID),
            recentProcessingDuration: recentProcessingDuration
        )
        #if os(iOS)
        if UIApplication.shared.applicationState != .active {
            return MetadataBackfillExecutionLimits(
                workerCount: 0, snapshotLimit: budget.snapshotLimit,
                interRequestDelay: budget.interRequestDelay, flushInterval: budget.flushInterval
            )
        }
        #endif
        let occupied = (activeScheduler?.inFlightCount ?? 0)
            + batchSchedulers.filter { $0.key != expectedSourceID }
                .values.reduce(0) { $0 + $1.inFlightCount }
        return budget.withWorkerCount(max(0, budget.workerCount - occupied))
    }

    /// 整批接口要用的源正被状态页那一批占着: 登记一个让路请求, 等那一批读完手上这一段
    /// 让出来。请求在拿到源的同一拍撤掉, 那一批看到源已被占就接着等。
    private func waitForUserTagRereadToYield(sourceID: String) async {
        guard userTagRereadHolderSourceIDs.contains(sourceID) else { return }
        tagRereadYieldRequests[sourceID, default: 0] += 1
        defer {
            let remaining = (tagRereadYieldRequests[sourceID] ?? 1) - 1
            tagRereadYieldRequests[sourceID] = remaining > 0 ? remaining : nil
        }
        plog("Tag reread: waiting for the status-page batch to yield source=\(sourceID.prefix(8))")
        while userTagRereadHolderSourceIDs.contains(sourceID), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    // MARK: - User tag reread batches

    func userTagReread(forSource sourceID: String) -> MetadataTagRereadQueue? {
        userTagRereads[sourceID]
    }

    /// 状态页「重新读取筛选结果」。这个源已有一批没结束就并进去(去重), 暂停着的顺带接着读;
    /// 否则另起一批。返回新加入的首数。
    @discardableResult
    func enqueueUserTagReread(songIDs: [String], sourceID: String) -> Int {
        if var queue = userTagRereads[sourceID], queue.isActive {
            let added = queue.merge(songIDs)
            var resumed = false
            if queue.phase == .paused { resumed = queue.resume() }
            userTagRereads[sourceID] = queue
            plog("Tag reread batch merged source=\(sourceID.prefix(8)) added=\(added) total=\(queue.total) processed=\(queue.processed) resumed=\(resumed)")
            launchUserTagRereadRunner(sourceID: sourceID)
            return added
        }
        let queue = MetadataTagRereadQueue(songIDs: songIDs)
        guard queue.isActive else { return 0 }
        userTagRereads[sourceID] = queue
        plog("Tag reread batch started source=\(sourceID.prefix(8)) total=\(queue.total)")
        launchUserTagRereadRunner(sourceID: sourceID)
        return queue.total
    }

    func pauseUserTagReread(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.pause() else { return }
        userTagRereads[sourceID] = queue
        userTagRereadTasks[sourceID]?.cancel()
        plog("Tag reread batch paused source=\(sourceID.prefix(8)) processed=\(queue.processed)/\(queue.total)")
    }

    func resumeUserTagReread(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.resume() else { return }
        userTagRereads[sourceID] = queue
        plog("Tag reread batch resumed source=\(sourceID.prefix(8)) remaining=\(queue.remainingCount)")
        launchUserTagRereadRunner(sourceID: sourceID)
    }

    func cancelUserTagReread(sourceID: String) {
        guard var queue = userTagRereads[sourceID], queue.cancel() else { return }
        userTagRereads[sourceID] = queue
        userTagRereadTasks[sourceID]?.cancel()
        plog("Tag reread batch cancelled source=\(sourceID.prefix(8)) processed=\(queue.processed)/\(queue.total)")
    }

    /// 完成提示已经给过: 页面重建或再次打开时不再弹。
    func markUserTagRereadResultAnnounced(sourceID: String) {
        guard userTagRereads[sourceID]?.shouldAnnounceResult == true else { return }
        userTagRereads[sourceID]?.markResultAnnounced()
    }

    /// 收起已经结束或取消的那一批的结果卡片。
    func dismissUserTagReread(sourceID: String) {
        guard let queue = userTagRereads[sourceID], !queue.isActive else { return }
        userTagRereads[sourceID] = nil
    }

    private func launchUserTagRereadRunner(sourceID: String) {
        guard userTagRereads[sourceID]?.phase == .running else { return }
        // 这一趟还在读: 新并进来的歌由它读完这一趟后接着读。
        if let current = userTagRereadTasks[sourceID], !current.isCancelled { return }
        // 被暂停 / 取消的那一趟可能还在等在读的几首收尾; 新的一趟等它退出再取剩下的,
        // 同一首不会被两趟同时读。
        let previous = userTagRereadTasks[sourceID]
        let generation = (userTagRereadGenerations[sourceID] ?? 0) &+ 1
        userTagRereadGenerations[sourceID] = generation
        userTagRereadTasks[sourceID] = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.runUserTagReread(sourceID: sourceID, generation: generation)
        }
    }

    private func runUserTagReread(sourceID: String, generation: Int) async {
        // 这一趟占着源时的调度器; 段与段之间不放源, 有人请它让路时才放。
        var scheduler: MetadataReadScheduler<String, MetadataTagRereadBatch.Outcome>?
        defer {
            if scheduler != nil { releaseUserTagRereadSource(sourceID) }
            if userTagRereadGenerations[sourceID] == generation {
                userTagRereadTasks[sourceID] = nil
            }
            endTagRereadBackgroundTimeIfDrained()
        }
        while !Task.isCancelled {
            guard var queue = userTagRereads[sourceID], queue.phase == .running else { return }
            let batchID = queue.id
            let songIDs = queue.takeNextRun(limit: Self.userTagRereadChunkSize)
            guard !songIDs.isEmpty else {
                if scheduler != nil {
                    releaseUserTagRereadSource(sourceID)
                    scheduler = nil
                }
                if var drained = userTagRereads[sourceID], drained.id == batchID,
                   drained.finishIfDrained() {
                    userTagRereads[sourceID] = drained
                    announceUserTagRereadFinished(drained)
                }
                return
            }
            userTagRereads[sourceID] = queue
            if scheduler == nil {
                // 文件夹重读或「恢复文件标签」正占着这个源, 或刚请这一批让过路: 等它们读完再
                // 接着读, 不在同一个源上叠两批, 也不把整批算成跳过。
                while !Task.isCancelled,
                      batchRereadingSourceIDs.contains(sourceID)
                        || (tagRereadYieldRequests[sourceID] ?? 0) > 0 {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard !Task.isCancelled, batchRereadingSourceIDs.insert(sourceID).inserted else {
                    if userTagRereads[sourceID]?.id == batchID {
                        userTagRereads[sourceID]?.returnUnfinished()
                    }
                    return
                }
                userTagRereadHolderSourceIDs.insert(sourceID)
                scheduler = beginRegisteredTagReread(sourceID: sourceID)
            }
            guard let chunkScheduler = scheduler else { return }
            let pass = await runTagRereadPass(
                songIDs: songIDs,
                sourceID: sourceID,
                scheduler: chunkScheduler
            ) { [weak self] songID in
                guard let self else { return .skipped }
                return await self.readForUserTagReread(
                    songID: songID,
                    sourceID: sourceID,
                    batchID: batchID
                )
            } progress: { [weak self] _ in
                self?.endTagRereadBackgroundTimeIfDrained()
            }
            if userTagRereads[sourceID]?.id == batchID {
                userTagRereads[sourceID]?.returnUnfinished()
            }
            if pass.isCancelled { return }
            if (tagRereadYieldRequests[sourceID] ?? 0) > 0 {
                plog("Tag reread batch yielding source=\(sourceID.prefix(8)) to another reread")
                releaseUserTagRereadSource(sourceID)
                scheduler = nil
            }
        }
    }

    private func releaseUserTagRereadSource(_ sourceID: String) {
        endRegisteredTagReread(sourceID: sourceID)
        userTagRereadHolderSourceIDs.remove(sourceID)
        batchRereadingSourceIDs.remove(sourceID)
        library.flushDeferredLibraryMaintenance()
        refreshStatusSnapshot()
    }

    /// 结果当场记进这一批, 不等调度器回调: 暂停或取消时已经写进资料库的那一首也算读完。
    /// 被暂停 / 取消 / 后台到期打断的读取不算失败, 留在待读里, 接着读时再读。
    private func readForUserTagReread(
        songID: String,
        sourceID: String,
        batchID: UUID
    ) async -> MetadataTagRereadBatch.Outcome {
        let result = await rereadTags(songID: songID, expectedSourceID: sourceID)
        let outcome: MetadataTagRereadBatch.Outcome
        switch result {
        case .completed:
            outcome = .completed
        case .failed:
            if Task.isCancelled { return .failed }
            outcome = .failed
        case .alreadyReading, .unsupported:
            outcome = .skipped
        }
        if userTagRereads[sourceID]?.id == batchID {
            userTagRereads[sourceID]?.record(songID, outcome: outcome)
        }
        return outcome
    }

    private func announceUserTagRereadFinished(_ queue: MetadataTagRereadQueue) {
        plog("Tag reread batch finished total=\(queue.total) completed=\(queue.completed) failed=\(queue.failed) skipped=\(queue.skipped)")
        // 页面不在前台时这一批也会读完; App 不在前台就照整源读取的做法发一条完成通知,
        // 回到页面时页面自己再给一次结果提示。
        let body = String(
            format: String(localized: "metadata_status_reread_result_format"),
            Int64(queue.completed), Int64(queue.failed), Int64(queue.skipped)
        )
        let count = queue.processed
        Task {
            await UserNotificationService.shared.postLongTaskCompletion(
                category: .rescrapeLibraryDone,
                title: String(localized: "backfill_done_title"),
                body: body,
                isUserInitiated: true,
                itemCount: count
            )
        }
    }

    private func applyUserTagRereadScenePhase(_ phase: ScenePhaseKind) {
        switch phase {
        case .inactive:
            // 非前台时批的预算是 0, 在读的照常读完, 不用另做什么。
            break
        case .background:
            beginTagRereadBackgroundTimeIfNeeded()
        case .active:
            resumeUserTagRereadsInForeground()
        }
    }

    /// 回到前台: 被系统打断的批接着读, 停在 0 预算上的那一趟重新放行。
    private func resumeUserTagRereadsInForeground() {
        endTagRereadBackgroundTimeIfDrained()
        for sourceID in Array(userTagRereads.keys) {
            guard var queue = userTagRereads[sourceID], queue.phase == .suspended,
                  queue.resume() else { continue }
            userTagRereads[sourceID] = queue
            plog("Tag reread batch resumed in foreground source=\(sourceID.prefix(8)) remaining=\(queue.remainingCount)")
            launchUserTagRereadRunner(sourceID: sourceID)
        }
        for scheduler in batchSchedulers.values { scheduler.configurationChanged() }
    }

    private var userTagRereadInFlightCount: Int {
        userTagRereads.keys.reduce(0) { $0 + (batchSchedulers[$1]?.inFlightCount ?? 0) }
    }

    /// 退到后台时手上还有在读的: 申请一段后台时间把它们读完。不再发起新的读取 —— 批的预算
    /// 在非前台时是 0。到期还没读完就停在这里, 剩下的记着, 回到前台接着读。
    private func beginTagRereadBackgroundTimeIfNeeded() {
        #if os(iOS)
        guard tagRereadBackgroundTaskID == .invalid,
              UIApplication.shared.applicationState != .active else { return }
        let inFlight = userTagRereadInFlightCount
        guard inFlight > 0 else { return }
        let generation = UUID()
        tagRereadBackgroundGeneration = generation
        tagRereadBackgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "primuse.tag-reread"
        ) { [weak self] in
            // 到期回调在主线程上; 返回之前必须把断言交还。
            MainActor.assumeIsolated {
                guard let self, self.tagRereadBackgroundGeneration == generation else { return }
                if UIApplication.shared.applicationState != .active {
                    self.suspendUserTagRereadsForBackground()
                }
                self.endTagRereadBackgroundTimeIfHeld()
            }
        }
        plog("Tag reread: beginBackgroundTask id=\(tagRereadBackgroundTaskID.rawValue) inFlight=\(inFlight)")
        #endif
    }

    /// 后台时间到期: 在读的取消, 剩下的(连同被取消的)记着等回到前台。
    private func suspendUserTagRereadsForBackground() {
        for sourceID in Array(userTagRereads.keys) {
            guard var queue = userTagRereads[sourceID], queue.suspend() else { continue }
            userTagRereads[sourceID] = queue
            userTagRereadTasks[sourceID]?.cancel()
            plog("Tag reread batch suspended (background time expired) source=\(sourceID.prefix(8)) remaining=\(queue.remainingCount)")
        }
    }

    private func endTagRereadBackgroundTimeIfDrained() {
        #if os(iOS)
        guard tagRereadBackgroundTaskID != .invalid else { return }
        guard UIApplication.shared.applicationState == .active
                || userTagRereadInFlightCount == 0 else { return }
        endTagRereadBackgroundTimeIfHeld()
        #endif
    }

    private func endTagRereadBackgroundTimeIfHeld() {
        #if os(iOS)
        guard tagRereadBackgroundTaskID != .invalid else { return }
        let id = tagRereadBackgroundTaskID
        tagRereadBackgroundGeneration = nil
        tagRereadBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
        plog("Tag reread: endBackgroundTask id=\(id.rawValue)")
        #endif
    }

    /// Immediately reads only the selected file. File-oriented remote sources
    /// reuse the bounded Range parser; local sources read their real file URL.
    /// This deliberately bypasses the whole-library queue so the action cannot
    /// disappear behind an older fixed snapshot.
    func rereadTags(
        songID: String,
        expectedSourceID: String? = nil
    ) async -> SingleSongTagReadResult {
        guard !Task.isCancelled else {
            return .failed(reason: String(localized: "reread_song_tags_failure_cancelled"))
        }
        guard let song = library.storedSong(id: songID),
              expectedSourceID == nil || song.sourceID == expectedSourceID,
              canRereadTags(for: song) else {
            return .unsupported
        }
        guard !activeReadSongIDs.contains(songID) else {
            return .alreadyReading
        }
        guard manuallyReadingSongIDs.insert(songID).inserted else {
            return .alreadyReading
        }
        defer { manuallyReadingSongIDs.remove(songID) }

        if catalogProvidesOriginalMedia(song.sourceID), EmbeddedMediaTrackInventory.supports(song) {
            guard let tracks = await sourceManager.embeddedTrackInventory(for: song, refreshing: true), !Task.isCancelled else {
                return .failed(reason: String(localized: "reread_song_tags_failure_unrecognized_audio"))
            }
            guard var live = library.storedSong(id: songID), EmbeddedMediaTrackInventory.sameMediaFile(song, live) else {
                return .failed(reason: String(localized: "reread_song_tags_failure_song_changed"))
            }
            live.embeddedMediaTracks = tracks
            library.replaceSongs([live])
            tagReadsConcludedHandler?([songID])
            return .completed(.technicalProperties)
        }

        if backfillableSourceIDs().contains(song.sourceID) {
            guard reopenInspection(for: songID) else {
                return .failed(reason: String(localized: "reread_song_tags_failure_song_changed"))
            }
            let outcome = await processOne(song, isExplicitReread: true)
            return await applySingleSongTagReadOutcome(outcome, original: song)
        }
        // 下面这条打开整个文件读。只给文件就在本机的源: 远端源要整首下载, 服务端曲库的
        // 标签和封面以服务器为准, 都不走这里。
        guard directFileSourceIDs().contains(song.sourceID) else {
            return .unsupported
        }

        do {
            let connector = try await sourceManager.connectorForSong(song)
            let startedAt = Date()
            let url = try await connector.localURL(for: song.filePath)
            defer {
                SourceManager.discardOneOffSourceDownload(
                    url,
                    sourceID: song.sourceID,
                    downloadedSince: startedAt
                )
            }
            let fallbackTitle = MediaMetadataTextRepair.fileNameTitle(from: song.filePath)
            var metadata = await metadataService.loadMetadata(
                for: url,
                cacheKey: song.id,
                allowOnlineFetch: false,
                fallbackTitle: fallbackTitle
            )
            if song.fileFormat.requiresFFmpeg,
               let info = try? await FFmpegAudioDecoder().fileInfo(for: url) {
                if metadata.duration <= 0 { metadata.duration = info.duration }
                if (metadata.sampleRate ?? 0) <= 0 {
                    metadata.sampleRate = info.sampleRate.finiteInt()
                }
                if (metadata.bitRate ?? 0) <= 0 { metadata.bitRate = info.bitRate }
                if (metadata.bitDepth ?? 0) <= 0 { metadata.bitDepth = info.bitDepth }
                metadata.hasTechnicalProperties = metadata.hasTechnicalProperties
                    || info.duration > 0
                    || info.sampleRate > 0
                    || (info.bitRate ?? 0) > 0
                    || (info.bitDepth ?? 0) > 0
            }
            guard !MetadataReadEvidencePolicy.completeReadIsUnrecognizedAudio(
                providedByteCount: 0,
                expectedFileByteCount: song.fileSize,
                hasCompleteFileAccess: metadata.hasCompleteFileAccess,
                signature: metadata.detectedFileSignature,
                hasTechnicalProperties: metadata.hasTechnicalProperties
            ) else {
                return .failed(
                    reason: String(localized: "reread_song_tags_failure_unrecognized_audio")
                )
            }
            guard let live = library.storedSong(id: song.id),
                  live.sourceID == song.sourceID,
                  live.filePath == song.filePath else {
                return .failed(reason: String(localized: "reread_song_tags_failure_song_changed"))
            }
            let merged = mergeSong(bare: live, metadata: metadata)
            if batchRereadingSourceIDs.contains(song.sourceID) {
                await library.replaceSongsPreparedOffMain([merged], maintenance: .deferred)
            } else {
                library.replaceSongs([merged])
            }
            return .completed(
                completionKind(for: metadata, original: live, merged: merged)
            )
        } catch {
            plog("⚠️ Single-song tag read failed for '\(song.title)': \(error.localizedDescription)")
            return .failed(reason: error.localizedDescription)
        }
    }

    @discardableResult
    private func reopenInspection(for songID: String) -> Bool {
        guard library.storedSong(id: songID) != nil else { return false }
        failedSongIDs.remove(songID)
        incompleteSongIDs.remove(songID)
        sourceIssueSongIDs.remove(songID)
        sessionGivenUpIDs.remove(songID)
        sessionNetworkParkedIDs.remove(songID)
        sessionStallParkedIDs.remove(songID)
        lastProcessedSnapshotIDs.remove(songID)
        mutateDeferredRetries { $0.insert(songID) }
        artworkGivenUpIDs.remove(songID)
        // 手动重读重新判断封面去向: 读完再按这次看到的记回「等露面」「等播放」或「没有」。
        deferredArtworkIDs.remove(songID)
        playbackArtworkIDs.remove(songID)
        displayArtworkAttemptedIDs.remove(songID)
        deferredFLACPictureHeaders[songID] = nil
        titleCheckedIDs.remove(songID)
        albumArtistCheckedIDs.remove(songID)
        albumArtistRecheckedIDs.remove(songID)
        artistCheckedIDs.remove(songID)
        transientFailureCounts[songID] = nil
        clearDiagnostic(songID: songID)
        if let sourceID = library.storedSong(id: songID)?.sourceID {
            sourceTransientFailureCounts[sourceID] = nil
            gatewayBackoff.reset(sourceID: sourceID)
        }
        saveFailed()
        saveDeferredRetries()
        saveInspectionState()
        saveRetryCounts()
        return true
    }

    private func applySingleSongTagReadOutcome(
        _ outcome: BackfillOutcome,
        original song: Song
    ) async -> SingleSongTagReadResult {
        let songID = song.id
        guard !outcome.cancelled else {
            return .failed(reason: String(localized: "reread_song_tags_failure_cancelled"))
        }

        if outcome.markFailed {
            failedSongIDs.insert(songID)
            incompleteSongIDs.remove(songID)
            sourceIssueSongIDs.remove(songID)
            recordDiagnostic(
                songID: songID,
                state: .unreadableTags,
                reason: outcome.failureReason,
                attemptCount: max(1, transientFailureCounts[songID] ?? 0)
            )
        } else if outcome.detailsIncomplete {
            incompleteSongIDs.insert(songID)
            failedSongIDs.remove(songID)
            sourceIssueSongIDs.remove(songID)
            recordDiagnostic(
                songID: songID,
                state: .playableIncomplete,
                reason: outcome.failureReason,
                attemptCount: max(1, transientFailureCounts[songID] ?? 0)
            )
        } else if outcome.sourceIssue {
            sourceIssueSongIDs.insert(songID)
            failedSongIDs.remove(songID)
            incompleteSongIDs.remove(songID)
            recordDiagnostic(
                songID: songID,
                state: .fileUnavailable,
                reason: outcome.failureReason,
                attemptCount: max(1, transientFailureCounts[songID] ?? 0)
            )
        }
        if outcome.transientFailure {
            mutateDeferredRetries { $0.insert(songID) }
            sessionGivenUpIDs.insert(songID)
            sessionNetworkParkedIDs.insert(songID)
            transientFailureCounts[songID] = MetadataBackfillRetryPolicy
                .attemptCountAfterFailure(currentCount: transientFailureCounts[songID] ?? 0)
            recordDiagnostic(
                songID: songID,
                state: outcome.sourceUnavailable ? .sourceUnavailable : .retryPending,
                reason: outcome.failureReason,
                attemptCount: transientFailureCounts[songID] ?? 1
            )
        }
        if outcome.artworkGivenUp {
            artworkGivenUpIDs.insert(songID)
            noteArtworkMissDisposition(songID: songID, awaitsPlayback: outcome.artworkAwaitsPlayback,
                                       flacPictureHeader: outcome.flacPictureHeader)
        }
        if outcome.titleInspected {
            markMetadataInspected(songID: songID)
        }
        if outcome.artistInspected, outcome.song == nil {
            markArtistInspected(songID: songID)
        }

        var applied = false
        if let updated = outcome.song,
           let validated = backfillResultForApply(updated) {
            if batchRereadingSourceIDs.contains(song.sourceID) {
                await library.replaceSongsPreparedOffMain([validated], maintenance: .deferred)
            } else {
                library.replaceSongs([validated])
            }
            if outcome.artistInspected { markArtistInspected(songID: songID) }
            markMetadataInspected(songID: songID)
            clearAutomaticRetryState(songID: songID, sourceID: song.sourceID)
            mutateDeferredRetries { $0.remove(songID) }
            if !outcome.markFailed && !outcome.detailsIncomplete && !outcome.sourceIssue {
                failedSongIDs.remove(songID)
                incompleteSongIDs.remove(songID)
                sourceIssueSongIDs.remove(songID)
                clearDiagnostic(songID: songID)
            }
            applied = true
        }

        let verifiedWithoutMutation = !applied
            && outcome.song == nil
            && outcome.titleInspected
            && !outcome.markFailed
            && !outcome.detailsIncomplete
            && !outcome.sourceIssue
            && !outcome.transientFailure
        if verifiedWithoutMutation {
            failedSongIDs.remove(songID)
            incompleteSongIDs.remove(songID)
            sourceIssueSongIDs.remove(songID)
            mutateDeferredRetries { $0.remove(songID) }
            clearAutomaticRetryState(songID: songID, sourceID: song.sourceID)
            clearDiagnostic(songID: songID)
        }

        saveFailed()
        saveArtworkGivenUp()
        saveDeferredRetries()
        saveInspectionState()
        saveRetryCounts()
        await refreshRemainingCountsOffMain(force: true)
        if applied || verifiedWithoutMutation
            || outcome.markFailed || outcome.detailsIncomplete || outcome.sourceIssue {
            tagReadsConcludedHandler?([songID])
        }
        if applied || verifiedWithoutMutation {
            return .completed(outcome.completionKind)
        }
        return .failed(
            reason: outcome.failureReason
                ?? String(localized: "reread_song_tags_failure_no_update")
        )
    }
    private func runWorker() async -> Bool {
        await inspectedArtworkDeferralTask?.value
        guard !Task.isCancelled else { return false }
        defer { library.flushDeferredLibraryMaintenance() }
        resetPendingFlushState()
        batchSelectionCursor = BatchSelectionCursor()
        // Outer loop: take a snapshot of bare songs, process the snapshot
        // sequentially, flush in batches. We deliberately do NOT call
        // `pickNextBatch` per-song — until we flush the batch the
        // already-processed songs still look "bare" in the library and
        // would be picked again, causing duplicate Range fetches and a
        // weird-looking processedCount that grows past pendingCount.
        // 上一个 worker 处理过的那一批也算"上一轮" —— 见
        // `lastProcessedSnapshotIDs` 的说明。
        var lastSnapshotIDs = lastProcessedSnapshotIDs
        var completedSnapshotPasses = 0
        var processedSongCount = 0
        var previousSnapshotWasAllMusic = false
        while !Task.isCancelled {
            if userInitiatedSourceID == nil, !automaticWorkIsAllowed() {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
                continue
            }
            let (canAnswer, limits, allowedSourceIDs) = await MainActor.run { [self] in
                let allowedSourceIDs = MetadataBackfillNetworkPolicy.allowedSourceIDs(
                    networkIsBlocked: shouldBlockForCellular(), offlineReadableSourceIDs: networkGateExemptSourceIDs()
                )
                return (libraryAnswersForBackfill, executionLimits, allowedSourceIDs)
            }
            guard canAnswer else {
                await MainActor.run { [weak self] in self?.library.onReady { [weak self] in self?.start() } }
                break
            }
            if allowedSourceIDs?.isEmpty == true {
                plog("📥 Backfill: pausing network rows (cellular detected mid-flight)")
                break
            }
            if let snapshotPassLimit = limits.snapshotPassLimit,
               completedSnapshotPasses >= snapshotPassLimit {
                break
            }

            let snapshot = await pickNextBatchOffMain(
                limit: limits.snapshotLimit,
                allowedSourceIDs: allowedSourceIDs
            )
            if snapshot.isEmpty { break }

            // Oscillation guard: if pickNextBatch keeps returning the
            // exact same set of song IDs after we already processed
            // them, our writes aren't sticking — replaceSongs failed,
            // backfill returned duration=0 despite reporting "done", or
            // some other code path is silently overwriting the merged
            // result back to bare. Bail to avoid burning quota in an
            // infinite loop, and surface the diagnostic so we can
            // pinpoint where the round-trip drops the duration.
            let snapIDs = Set(snapshot.map(\.id))
            if MetadataBackfillStallPolicy.shouldParkRepeatedSnapshot(
                previousIDs: lastSnapshotIDs,
                currentIDs: snapIDs
            ) {
                sessionGivenUpIDs.formUnion(snapIDs)
                sessionStallParkedIDs.formUnion(snapIDs)
                // 已经登记成停滞, 不必再拿它和下一个 worker 比一次。
                lastProcessedSnapshotIDs = []
                let deferredIDs = MetadataBackfillDeferredRetryPolicy.idsToPersist(
                    failedSongID: nil,
                    snapshotSongIDs: snapIDs,
                    cause: .repeatedSnapshot
                )
                mutateDeferredRetries { $0.formUnion(deferredIDs) }
                if !deferredIDs.isEmpty { saveDeferredRetries() }
                await refreshRemainingCountsOffMain(force: true)
                plog("⚠️ Backfill: pickNextBatch returned the same \(snapIDs.count) IDs after a full round — parked for this session")
                break
            }
            lastSnapshotIDs = snapIDs

            let spokenWordCount = Self.spokenWordCount(in: snapshot, spokenWordSongIDs: library.spokenWordSongIDs)
            if spokenWordCount > 0, previousSnapshotWasAllMusic {
                // 有声条目排在音乐后面(`selectBatch`):到这里说明眼下没有音乐要读了。
                plog("📥 Backfill: music rows done for now; reading spoken-word rows (\(spokenWordCount) in this batch)")
            }
            previousSnapshotWasAllMusic = spokenWordCount == 0

            activeSourceIDs = Set(snapshot.map(\.sourceID))
            await processSnapshot(snapshot, spokenWordCount: spokenWordCount)
            lastProcessedSnapshotIDs = snapIDs
            completedSnapshotPasses += 1
            processedSongCount += snapshot.count
        }
        // 收尾这一批必须落地 —— 它横跨了好几个快照, 也可能是被 stop() 取消的。
        // 发布走的 detached 准备任务不继承取消, 所以这里仍然能走完。
        await publishPendingFlushIfDue(isFinal: true)
        await sweepPeerCoverGroups()
        if processedSongCount > 0 {
            await MusicLibrary.returnFreedMemoryToSystem()
            readingProgressHandler?(processedSongCount)
        }
        return processedSongCount > 0
    }

    /// 整源熔断时要暂停的歌:这个源里还要读、没有失败也没有文件问题的。顺带回答它们是不是早就都暂停了。
    /// 账在内存里时照旧当场算;在目录里时按块取账,放到主线程外算(整源几十万首逐首点查会卡住界面)。
    private func unresolvedSongIDs(inSource sourceID: String) async -> (ids: Set<String>, allParked: Bool) {
        if !library.isReady, let fromCatalog = await unresolvedSongIDsFromCatalog(inSource: sourceID) { return fromCatalog }
        let reasons = makeRowWorkReasons()
        let (songs, store) = (library.songs, maintenance)
        let compute: @Sendable () -> (ids: Set<String>, allParked: Bool) = {
            var ids = Set<String>()
            var allParked = true
            Self.forEachWithMaintenance(songs, store: store, where: { $0.sourceID == sourceID }) { song, row in
                guard !row.flags.contains(.failed), !row.flags.contains(.sourceIssue),
                      !reasons(song, row).isEmpty else { return true }
                ids.insert(song.id)
                if !row.flags.contains(.sessionNetworkParked) { allParked = false }
                return true
            }
            return (ids, allParked)
        }
        guard store.usesCatalog else { return compute() }
        return await Task.detached(priority: .utility) { compute() }.value
    }

    /// 一批里已归到有声/播客的条目数,只用于日志。
    private static func spokenWordCount(in snapshot: [Song], spokenWordSongIDs: Set<String>) -> Int {
        guard !spokenWordSongIDs.isEmpty else { return 0 }
        return snapshot.reduce(0) { $0 + (spokenWordSongIDs.contains($1.id) ? 1 : 0) }
    }

    /// Process a fixed list of songs with the active bounded concurrency.
    /// Publication is owned by `publishPendingFlushIfDue` and deliberately
    /// outlives this snapshot. Each song in the snapshot is touched exactly once.
    private func processSnapshot(_ snapshot: [Song], spokenWordCount: Int) async {
        let environment = readingEnvironment()
        let limits = executionLimits
        plog("📥 processSnapshot: starting with \(snapshot.count) songs (music=\(snapshot.count - spokenWordCount) spokenWord=\(spokenWordCount)) workers=\(limits.workerCount) delay=\(limits.interRequestDelay) thermal=\(environment.thermalState) speed=\(readingMode.rawValue) continued=\(hasContinuedProcessingTime)")

        // 预热阶段: 按 source 分组, 给每个 source 调一次 batch prefetchMetadata
        // (百度网盘会一次拿 100 个 dlink, 其他 connector 默认 noop)。后续每首
        // 的 fetchRange 走 dlink cache 命中, 省掉 1w 次 filemetas API 配额。
        let songsBySource: [String: [Song]] = Dictionary(grouping: snapshot) { $0.sourceID }
        for (_, sourceSongs) in songsBySource {
            guard !Task.isCancelled else { return }
            guard executionLimits.workerCount > 0 else { break }
            guard let representative = sourceSongs.first else { continue }
            guard isStillEligible(representative),
                  canDispatchUnderCurrentNetworkPolicy(representative) else { continue }
            if let connector = try? await sourceManager.auxiliaryConnector(for: representative) {
                let paths = sourceSongs.map(\.filePath)
                await connector.prefetchMetadata(paths: paths)
            }
        }

        let scheduler = MetadataReadScheduler<Song, BackfillOutcome>()
        activeScheduler = scheduler
        defer {
            if activeScheduler === scheduler { activeScheduler = nil }
            for other in batchSchedulers.values { other.configurationChanged() }
        }
        let startedAt = Date()
        for sourceID in activeSourceIDs where readProgressAccumulator[sourceID] == nil {
            readProgressAccumulator[sourceID] = MetadataReadingRate(startedAt: startedAt)
        }
        await scheduler.run(
            items: snapshot,
            limits: { [self] in executionLimits },
            shouldRead: { [self] song in
                !manuallyReadingSongIDs.contains(song.id)
                    && isStillEligible(song)
                    && canDispatchUnderCurrentNetworkPolicy(song)
            },
            priority: executionMode == .backgroundDuringPlayback && !hasContinuedProcessingTime ? .background : .utility,
            read: { [self] song in
                await yieldWhilePlaybackLoads(from: song.sourceID)
                return await processOne(song)
            }
        ) { [self] song, outcome in
                let result = (song: song, outcome: outcome)
                if !outcome.cancelled {
                    recordReadCompletion(sourceID: song.sourceID)
                    #if os(iOS)
                    continuedProcessingSession?.advance()
                    #endif
                }
                for other in batchSchedulers.values { other.configurationChanged() }
                processedTotal += 1
                logReadThroughputIfDue(totalCompleted: processedTotal)
                // UI progress does not need per-file granularity. Publishing
                // every ten results prevents an Observable invalidation storm
                // while retaining responsive feedback. 读得快的源十首也就几十毫秒,
                // 进度卡一秒要重画十几次, 所以再按时间限一下。
                if processedTotal == pendingCount
                    || (processedTotal.isMultiple(of: 10)
                        && Date().timeIntervalSince(processedCountPublishedAt) >= 0.5) {
                    processedCount = processedTotal
                    processedCountPublishedAt = Date()
                }
                let songID = result.song.id
                let canRecordOutcome = isStillEligible(result.song)
                if result.outcome.sourceUnavailable, canRecordOutcome {
                    // A connection/authentication failure applies to the
                    // connector, not merely this 500-row snapshot. Park every
                    // unresolved row from the source so a large library emits
                    // one probe on this network path, not one probe per batch.
                    let sourceID = result.song.sourceID
                    let (sourceSongIDs, wasAlreadyParked) = await unresolvedSongIDs(inSource: sourceID)
                    sessionGivenUpIDs.formUnion(sourceSongIDs)
                    sessionNetworkParkedIDs.formUnion(sourceSongIDs)
                    let deferredIDs = MetadataBackfillDeferredRetryPolicy.idsToPersist(
                        failedSongID: songID,
                        snapshotSongIDs: sourceSongIDs,
                        cause: .sourceUnavailable
                    )
                    mutateDeferredRetries { $0.formUnion(deferredIDs) }
                    recordDiagnostic(
                        songID: songID,
                        state: .sourceUnavailable,
                        reason: result.outcome.failureReason,
                        attemptCount: MetadataBackfillRetryPolicy.attemptCountAfterFailure(
                            currentCount: sourceTransientFailureCounts[sourceID] ?? 0
                        )
                    )
                    if !deferredIDs.isEmpty { saveDeferredRetries() }
                    if !wasAlreadyParked {
                        let sourceAttempt = MetadataBackfillRetryPolicy.attemptCountAfterFailure(
                            currentCount: sourceTransientFailureCounts[sourceID] ?? 0
                        )
                        sourceTransientFailureCounts[sourceID] = sourceAttempt
                        saveRetryCounts()
                        let exhausted = MetadataBackfillRetryPolicy.hasExhaustedAutomaticAttempts(sourceAttempt)
                        plog("⚠️ Backfill: source \(sourceID) unavailable; parked \(sourceSongIDs.count) songs (attempt \(sourceAttempt), exhausted=\(exhausted))")
                    }
                }
                if result.outcome.markFailed, canRecordOutcome {
                    failedSongIDs.insert(songID)
                    incompleteSongIDs.remove(songID)
                    sourceIssueSongIDs.remove(songID)
                    mutateDeferredRetries { $0.remove(songID) }
                    clearAutomaticRetryState(songID: songID, sourceID: result.song.sourceID)
                    recordDiagnostic(
                        songID: songID,
                        state: .unreadableTags,
                        reason: result.outcome.failureReason,
                        attemptCount: 1
                    )
                    saveFailed()
                    saveDeferredRetries()
                }
                if result.outcome.detailsIncomplete, canRecordOutcome {
                    incompleteSongIDs.insert(songID)
                    failedSongIDs.remove(songID)
                    sourceIssueSongIDs.remove(songID)
                    mutateDeferredRetries { $0.remove(songID) }
                    clearAutomaticRetryState(songID: songID, sourceID: result.song.sourceID)
                    recordDiagnostic(
                        songID: songID,
                        state: .playableIncomplete,
                        reason: result.outcome.failureReason,
                        attemptCount: 1
                    )
                    saveFailed()
                    saveDeferredRetries()
                }
                if result.outcome.sourceIssue, canRecordOutcome {
                    sourceIssueSongIDs.insert(songID)
                    failedSongIDs.remove(songID)
                    incompleteSongIDs.remove(songID)
                    mutateDeferredRetries { $0.remove(songID) }
                    clearAutomaticRetryState(songID: songID, sourceID: result.song.sourceID)
                    recordDiagnostic(
                        songID: songID,
                        state: .fileUnavailable,
                        reason: result.outcome.failureReason,
                        attemptCount: 1
                    )
                    saveFailed()
                    saveDeferredRetries()
                }
                if canRecordOutcome,
                   result.outcome.markFailed || result.outcome.detailsIncomplete || result.outcome.sourceIssue {
                    tagReadsConcludedHandler?([songID])
                }
                if result.outcome.transientFailure,
                   MetadataBackfillRetryPolicy.shouldCountTransientFailure(
                    isCancellation: result.outcome.cancelled,
                    isTransient: result.outcome.transientFailure
                   ),
                   canRecordOutcome {
                    mutateDeferredRetries { $0.insert(songID) }
                    sessionGivenUpIDs.insert(songID)
                    sessionNetworkParkedIDs.insert(songID)
                    let count = MetadataBackfillRetryPolicy.attemptCountAfterFailure(
                        currentCount: transientFailureCounts[songID] ?? 0
                    )
                    transientFailureCounts[songID] = count
                    recordDiagnostic(
                        songID: songID,
                        state: result.outcome.sourceUnavailable
                            ? .sourceUnavailable
                            : .retryPending,
                        reason: result.outcome.failureReason,
                        attemptCount: count
                    )
                    saveDeferredRetries()
                    saveRetryCounts()
                    let exhausted = MetadataBackfillRetryPolicy.hasExhaustedAutomaticAttempts(count)
                    plog("⚠️ Backfill: '\(result.song.title)' deferred after transient failure (attempt \(count), exhausted=\(exhausted))")
                }
                if result.outcome.awaitingNetwork, canRecordOutcome {
                    // 只停这一轮，不记失败也不耗重试次数：换到能用的网络时
                    // `resumeNetworkParkedWork` 会把它放回队列。
                    sessionGivenUpIDs.insert(songID)
                    sessionNetworkParkedIDs.insert(songID)
                    if awaitingNetworkLoggedSourceIDs.insert(result.song.sourceID).inserted {
                        plog("📥 Backfill: source \(result.song.sourceID) has files not on this device; they wait for a usable network")
                    }
                }
                if result.outcome.artworkGivenUp {
                    // Stop re-fetching this song for artwork, but DON'T fail it —
                    // its duration update below still flushes and it stays playable.
                    artworkGivenUpIDs.insert(songID)
                    noteArtworkMissDisposition(songID: songID, awaitsPlayback: result.outcome.artworkAwaitsPlayback,
                                               flacPictureHeader: result.outcome.flacPictureHeader)
                    saveArtworkGivenUp()
                }
                if result.outcome.titleInspected, canRecordOutcome {
                    pendingMetadataInspectionIDs.insert(songID)
                }
                if result.outcome.artistInspected, canRecordOutcome {
                    pendingArtistInspectionIDs.insert(songID)
                    if result.outcome.song != nil {
                        // Persist this only after the matching replacement is
                        // applied. Otherwise a process exit between the marker
                        // write and the library flush could strand an unknown
                        // artist that is no longer eligible for repair.
                        artistInspectionIDsRequiringReplacement.insert(songID)
                    }
                }
                if let updated = result.outcome.song {
                    clearAutomaticRetryState(songID: songID, sourceID: result.song.sourceID)
                    if !result.outcome.markFailed
                        && !result.outcome.detailsIncomplete
                        && !result.outcome.sourceIssue {
                        let removedFailed = failedSongIDs.remove(songID) != nil
                        let removedIncomplete = incompleteSongIDs.remove(songID) != nil
                        let removedSourceIssue = sourceIssueSongIDs.remove(songID) != nil
                        let removedSessionPark = sessionGivenUpIDs.remove(songID) != nil
                        clearDiagnostic(songID: songID)
                        if removedFailed
                            || removedIncomplete
                            || removedSourceIssue
                            || removedSessionPark {
                            saveFailed()
                        }
                    }
                    pendingFlush.append(updated)
                    pendingFlushSongIDs.insert(updated.id)
                }

                await publishPendingFlushIfDue()

        }

        // 快照边界不再强制发布: 攒下的结果跟着 worker 走到下一个快照。失败与
        // 重试计数仍要对账, 但走节流而不是强制 —— 强制一次就是一次整库扫描,
        // 而后台播放档位的快照只有 8 行。
        await refreshRemainingCountsOffMain()
    }

    /// 发布攒下的结果。`isFinal` 只在 worker 收尾时为真 —— 那一批必须落地,
    /// 哪怕正处在场景过渡的静默窗口里。
    private func publishPendingFlushIfDue(isFinal: Bool = false) async {
        guard !pendingFlush.isEmpty
                || !pendingMetadataInspectionIDs.isEmpty
                || !pendingArtistInspectionIDs.isEmpty else { return }
        guard MetadataBackfillSceneTransitionPolicy.shouldPublishFlush(
            isPaused: isSceneTransitionPaused,
            isFinalFlush: isFinal
        ) else { return }
        let limits = executionLimits
        let now = Date()
        let pendingCount = pendingPublishCount
        let librarySongCount = library.isReady ? library.songs.count : publishSpacingSongCount()
        let spacing = LibraryPublishTimingPolicy.minimumBackfillPublishSpacing(
            librarySongCount: librarySongCount
        )
        if !isFinal {
            // 主闸门是完成量, 时间间隔只是慢档位下的兜底。两者都远大于首页的
            // 重算节流窗口, 所以连续发布会被首页合并成一次整库重算。大曲库上
            // 再按规模拉开间隔: 一次发布的代价跟着整库涨, 全速读内网 NAS 时
            // 64 首几秒就攒满。
            guard LibraryPublishTimingPolicy.isBackfillPublishDue(
                pendingCount: pendingCount,
                batchSize: limits.flushBatchSize,
                flushInterval: limits.flushInterval,
                sinceLastPublish: now.timeIntervalSince(lastFlushAt),
                librarySongCount: librarySongCount
            ) else { return }
            // 到点了, 但用户正在滑: 先攒着, 停稳再一次发布。收尾那一批不压。
            switch LibraryPublishTimingPolicy.scrollGate(
                activity: scrollActivityMonitor.activity(now: now),
                holdingSince: scrollHoldStartedAt,
                pendingCount: pendingCount,
                batchSize: limits.flushBatchSize,
                now: now
            ) {
            case .hold:
                if scrollHoldStartedAt == nil {
                    scrollHoldStartedAt = now
                    plog("⏸ Backfill: holding \(pendingCount) result(s) while the list scrolls")
                }
                watchForScrollSettle()
                return
            case .proceedDespiteScrolling:
                let held = scrollHoldStartedAt.map { now.timeIntervalSince($0) } ?? 0
                plog("📥 Backfill: publishing while the list still scrolls (held \(String(format: "%.1f", held))s, \(pendingCount) pending)")
            case .proceed:
                break
            }
        }
        let heldForScroll = scrollHoldStartedAt.map { now.timeIntervalSince($0) }
        scrollHoldStartedAt = nil

        // Partial metadata can be accompanied by markFailed=true (for example
        // TIT2 parsed but duration did not). Failure membership must stop
        // future network retries, not discard the useful result we already have.
        let flushSignpost = PrimuseSignposts.hitch.beginInterval("backfill.flushApply")
        libraryPublishDepth += 1
        libraryPublishGeneration &+= 1
        defer {
            libraryPublishDepth -= 1
            libraryPublishGeneration &+= 1
        }
        // 源集合每取一次都要把源列表筛一遍: 一批几千首, 只取一次。
        let readableSourceIDs = backfillableSourceIDs()
        var resolved = pendingFlush.compactMap {
            backfillResultForApply($0, backfillableSourceIDs: readableSourceIDs)
        }
        // 代表读到了封面:同组等着的歌在同一次发布里指过去,不多发布一次。
        let groupRows = peerCoverMemberRows(resolvedBy: resolved)
        if !groupRows.isEmpty {
            let resolvedIDs = Set(resolved.map(\.id))
            resolved.append(contentsOf: groupRows.filter { !resolvedIDs.contains($0.id) })
        }
        // 标记照旧按"已落地"记账 —— 逐字相同的行, 库里存的就是这个值,
        // 不存在"标记写了而替换没落地"的空档。
        let batchIDs = Set(resolved.map(\.id))
        // 和库里那一行逐字相同的结果不必再整库发布一次: 一次发布的代价与整库
        // 规模成正比(重发两个上万元素的可观察数组 + 首页/搜索/CarPlay 各一次
        // 整库重算), 与这一批有几首无关。读不出时长又找不到封面的歌每轮都会
        // 原样交回同一行, 这一条把那种空转的代价降到零。
        let batch = resolved.filter { library.storedSong(id: $0.id) != $0 }
        pendingFlush.removeAll(keepingCapacity: true)
        pendingFlushSongIDs.removeAll(keepingCapacity: true)
        lastFlushAt = Date()
        if !resolved.isEmpty {
            if !batch.isEmpty {
                await library.replaceSongsPreparedOffMain(batch, maintenance: .deferred)
            }
            // 重试记账按"这一轮确实读过这些行"来清, 和过滤前一致。
            clearDeferredRetries(in: resolved)
            plog(
                "📥 \(isFinal ? "final flush" : "flushed") \(batch.count) songs to library"
                    + (resolved.count == batch.count ? "" : " (unchanged=\(resolved.count - batch.count))")
                    + (heldForScroll.map { " (held \(String(format: "%.1f", $0))s for scrolling)" } ?? "")
                    + (spacing > 0 ? " (library=\(librarySongCount), spacing=\(Int(spacing))s)" : "")
            )
        }
        let artistIDsSafeToPersist = pendingArtistInspectionIDs
            .subtracting(artistInspectionIDsRequiringReplacement)
            .union(artistInspectionIDsRequiringReplacement.intersection(batchIDs))
        markArtistsInspected(songIDs: artistIDsSafeToPersist)
        pendingArtistInspectionIDs.subtract(artistIDsSafeToPersist)
        artistInspectionIDsRequiringReplacement.subtract(batchIDs)
        markMetadataInspected(songIDs: pendingMetadataInspectionIDs)
        pendingMetadataInspectionIDs.removeAll(keepingCapacity: true)
        if !batchIDs.isEmpty {
            tagReadsPublishedHandler?(batchIDs)
            tagReadsConcludedHandler?(batchIDs)
        }
        PrimuseSignposts.hitch.endInterval("backfill.flushApply", flushSignpost)
        await refreshRemainingCountsOffMain(force: isFinal)
    }

    private func resetPendingFlushState() {
        pendingFlush.removeAll()
        pendingFlushSongIDs.removeAll()
        pendingMetadataInspectionIDs.removeAll()
        pendingArtistInspectionIDs.removeAll()
        artistInspectionIDsRequiringReplacement.removeAll()
        lastFlushAt = Date()
        scrollHoldStartedAt = nil
        scrollSettleWatch?.cancel()
        scrollSettleWatch = nil
    }

    /// 攒着等发布的条数, 和发布闸门用的是同一个口径。
    private var pendingPublishCount: Int {
        max(pendingFlush.count, pendingMetadataInspectionIDs.count, pendingArtistInspectionIDs.count)
    }

    /// 压着一批时每 250 ms 看一眼: 滑动停稳(或压够久、攒够多)就自己发布。
    /// 发布前后照旧走 `publishPendingFlushIfDue` 的全部闸门, 场景暂停时仍然不发。
    private func watchForScrollSettle() {
        guard scrollSettleWatch == nil else { return }
        scrollSettleWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                guard let holdingSince = self.scrollHoldStartedAt else {
                    self.scrollSettleWatch = nil
                    return
                }
                let now = Date()
                let gate = LibraryPublishTimingPolicy.scrollGate(
                    activity: self.scrollActivityMonitor.activity(now: now),
                    holdingSince: holdingSince,
                    pendingCount: self.pendingPublishCount,
                    batchSize: self.executionLimits.flushBatchSize,
                    now: now
                )
                guard gate != .hold else { continue }
                self.scrollSettleWatch = nil
                await self.publishPendingFlushIfDue()
                return
            }
        }
    }

    private func shouldBlockForCellular() -> Bool {
        let wifiOnly = UserDefaults.standard.object(forKey: Self.wifiOnlyDefaultsKey) as? Bool ?? true
        // 用户本次会话已明确同意蜂窝 → 不再拦。
        return wifiOnly && !cellularAllowedThisSession && !NetworkMonitor.shared.isOnUnmeteredNetwork
    }

    /// 网络策略拦着（仅 Wi-Fi 遇上蜂窝，或者根本没网）时还能读的源：沙盒里的导入副本，加上
    /// 本机文件夹这类直接读文件的源。后者不是每首都在本机，开读前一首首看，见
    /// `localFileAwaitsNetwork`。
    private func networkGateExemptSourceIDs() -> Set<String> {
        offlineReadableSourceIDs().union(directFileSourceIDs())
    }

    private func localFileAwaitsNetwork(_ song: Song) async -> Bool {
        let sourceID = song.sourceID
        guard directFileSourceIDs().contains(sourceID),
              !offlineReadableSourceIDs().contains(sourceID) else { return false }
        return await Self.shouldDeferAutomaticLocalRead(
            networkRestricted: shouldBlockForCellular(),
            chapterCountOnly: song.contentMetadata?.isFileInspectionComplete == true
                && workReasons(for: song) == .contentMetadata
        ) {
            let connector = try await self.sourceManager.auxiliaryConnector(for: song)
            return try await connector.localURL(for: song.filePath)
        }
    }

    static func shouldDeferAutomaticLocalRead(
        networkRestricted: Bool,
        chapterCountOnly: Bool,
        resolveURL: () async throws -> URL
    ) async -> Bool {
        guard networkRestricted || chapterCountOnly,
              let url = try? await resolveURL() else { return false }
        if networkRestricted { return await UbiquitousPlaybackFile.readingNeedsNetwork(url) }
        // 旧书只缺章数时等文件落地再补，避免升级后为计数取回整本书。
        return await UbiquitousPlaybackFile.needsDownload(url)
    }

    /// A slow source answers one request at a time well enough: a tag read
    /// sent while playback waits for its first audio from the same source
    /// lengthens that wait. Hold the read until playback has its audio, up to a
    /// minute; playback that takes longer is failing for its own reasons.
    private func yieldWhilePlaybackLoads(from sourceID: String) async {
        guard playbackIsLoadingFromSource(sourceID) else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !Task.isCancelled,
              ContinuousClock.now < deadline,
              playbackIsLoadingFromSource(sourceID) {
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    private func canDispatchUnderCurrentNetworkPolicy(_ song: Song) -> Bool {
        !shouldBlockForCellular() || networkGateExemptSourceIDs().contains(song.sourceID)
    }

    private var hasPendingOfflineReadableWork: Bool {
        let offlineIDs = networkGateExemptSourceIDs()
        return remainingCountBySourceID.contains { sourceID, count in
            count > 0 && offlineIDs.contains(sourceID)
        }
    }

    private var hasPendingNetworkReadableWork: Bool {
        let offlineIDs = networkGateExemptSourceIDs()
        return remainingCountBySourceID.contains { sourceID, count in
            count > 0 && !offlineIDs.contains(sourceID)
        }
    }

    /// A mixed queue can wake without network and drain sandbox rows first.
    /// Once only connector/File Provider work remains, the next request asks
    /// BGTaskScheduler for network connectivity.
    var backgroundWakeRequiresNetworkConnectivity: Bool {
        // Stage 2b: 准备中的库走遍的是空模型。改用只读缓存的那个变体 —— 它对
        // "队列还脏着"给的是保守答案(需要网络), 不会把空对账固化下来。
        guard library.isReady else {
            return backgroundWakeRequiresNetworkConnectivityFromCachedCounts
        }
        if queueNeedsRefresh
            || reconciledQueueGeneration != queueMutationGeneration {
            // 6c: 不在主线程上整库重数(设备上退到后台约三秒、场景结算排下一次唤醒时,主线程卡 0.4–1 s):
            // 在后台执行器上对一次账;这一次先用缓存的答案(队列脏着时它只看源集合,是保守的),下一次排唤醒
            // 时就是新数。
            Task { @MainActor [weak self] in await self?.refreshRemainingCountsOffMain(force: true) }
        }
        return backgroundWakeRequiresNetworkConnectivityFromCachedCounts
    }

    /// 同一个判定, 但只读上一次对账/持久化下来的 `remainingCountBySourceID`,
    /// 不会触发整库遍历。scenePhase 提交与启动 .task 只是在决定 BGProcessing
    /// 请求要不要网络; 真正跑起来的路径 (2 秒延后任务、BGProcessing handler)
    /// 仍然用会强制刷新的那个属性, 稍旧的值会在那里被纠正。
    ///
    /// 队列已经标脏 (扫描刚发布一批歌, 对账被推到主 actor 之外) 时那份缓存
    /// 可能已经过期, 空的/上一轮的 pendingSourceIDs 会让判定一律回答"需要
    /// 网络"。这种情况下改用只看源集合的保守答案 —— 仍然不遍历资料库。
    var backgroundWakeRequiresNetworkConnectivityFromCachedCounts: Bool {
        let pendingSourceIDs = Set(remainingCountBySourceID.compactMap { sourceID, count in
            count > 0 ? sourceID : nil
        })
        return MetadataBackfillNetworkPolicy.backgroundWakeRequiresNetworkFromCachedCounts(
            queueNeedsReconcile: queueNeedsRefresh
                || reconciledQueueGeneration != queueMutationGeneration,
            hasPendingWork: hasPendingWork,
            pendingSourceIDs: pendingSourceIDs,
            backfillableSourceIDs: backfillableSourceIDs(),
            offlineReadableSourceIDs: networkGateExemptSourceIDs()
        )
    }

    private func updateWaitingForWiFiState(presentPrompt: Bool) {
        let waiting = hasPendingNetworkReadableWork && shouldBlockForCellular()
        if isWaitingForWiFi != waiting {
            isWaitingForWiFi = waiting
        }
        if presentPrompt {
            // 只在真连着计流量的网时问。没网、不让这个 App 联网时「本次允许」也发不出请求，
            // 弹「当前为蜂窝网络」既不对也没用 —— 只能安静等网络。
            let shouldPresent = waiting
                && NetworkMonitor.shared.isOnMeteredNetwork
                && !hasPendingOfflineReadableWork
                && !isRunning
                && !cellularPromptDismissedThisSession
            setCellularPromptPresented(shouldPresent)
        } else if !waiting {
            setCellularPromptPresented(false)
        }
    }

    /// 用户在蜂窝提示里选择「继续」。persist=true 时永久关闭「仅 WiFi」开关,
    /// 否则只放行本次会话。随后立即恢复回填。
    func allowCellular(persist: Bool) {
        cellularAllowedThisSession = true
        if persist {
            UserDefaults.standard.set(false, forKey: Self.wifiOnlyDefaultsKey)
        }
        isWaitingForWiFi = false
        setCellularPromptPresented(false)
        resumeNetworkParkedWork()
        if worker == nil { start() }
    }

    /// 用户选择「仅 WiFi / 暂不」。本会话不再自动弹蜂窝提示。
    func dismissCellularPrompt() {
        cellularPromptDismissedThisSession = true
        setCellularPromptPresented(false)
    }

    /// 服务器不认 Range 的几种说法: 元数据读取对回 200 的尾部/远处读取直接拒绝
    /// (`suffixRangeUnsupported`)、网盘直链回 200 时的 apiError(200)、NAS/S3/媒体服务器
    /// 连接器的「ignored the byte Range request」、回来的字节比要的多(SourceManager 的预取
    /// 也按这两条认)。206 而 Content-Range 对不上(`invalidRangeResponse`)不算: 连接器已经
    /// 在读到请求长度加 64 KB 之内拒了它, 而一次坏响应不足以让整个源都不读尾部, 照旧按
    /// 瞬时错误有限次重试。
    nonisolated static func indicatesRangeUnsupported(_ error: Error) -> Bool {
        switch error {
        case MetadataRangeReadError.suffixRangeUnsupported:
            return true
        case CloudDriveError.apiError(let code, _):
            return code == 200
        case SourceError.connectionFailed(let message):
            return message.contains("ignored") && message.contains("Range")
        default:
            break
        }
        if error is SpeculativeRangeReadError { return true }
        return (error as? URLError)?.code == .dataLengthExceedsMaximum
    }

    /// 记下这个源这次启动里不认 Range。STRM 不记: 每个文件可能指向不同的主机。
    private func noteRangeIgnoringSource(_ song: Song) {
        guard !song.isStreamDescriptor,
              rangeIgnoringSourceIDs.insert(song.sourceID).inserted else { return }
        plog("📥 Backfill: source \(song.sourceID) ignores Range; reading only the head of its files until relaunch")
    }

    /// 回填读取失败是否属于「瞬时、可重试」错误(连接/鉴权/超时/限流/网络/取消),
    /// 而非「永久」错误(文件已不存在、4xx 客户端错误)。瞬时错误不标 failed,
    /// 下一轮自动重试,避免重装/启动初期源未就绪时把歌永久钉成「无法读取」。
    static func isTransientBackfillError(_ error: Error) -> Bool {
        if error is BackfillHardTimeoutError { return true }
        if error is URLError { return true }
        if error is CancellationError { return true }
        switch error {
        case SourceError.connectionFailed, SourceError.credentialUnavailable,
             SourceError.authenticationFailed, SourceError.timeout:
            return true
        case SourceError.pathNotFound, SourceError.fileNotFound:
            return false // 文件确实不在了 —— 永久
        case CloudDriveError.notAuthenticated, CloudDriveError.tokenExpired,
             CloudDriveError.tokenRefreshFailed, CloudDriveError.rateLimited,
             CloudDriveError.invalidResponse, CloudDriveError.permissionDenied:
            return true
        case CloudDriveError.fileNotFound:
            return false
        case CloudDriveError.apiError(let code, _):
            // 只有明确说明「这个资源本身读不到」的 HTTP 码才算永久,其余一律
            // 倾向重试。各家网盘的业务码和 HTTP 码不共用编号空间(光鸭的 101
            // 内部错误、116 签名无效都是正数),按 HTTP 语义去读,会把一整批
            // 本来正常的歌永久钉成「信息不完善」,只能靠用户手动重新检查才
            // 恢复。确定性的永久码由连接器负责映射成 `fileNotFound`。
            return !permanentAPIErrorCodes.contains(code)
        default:
            return true // 未知的读取错误 → 当瞬时, 倾向重试而非永久卡死
        }
    }

    /// Only explicit account-wide failures park a source immediately. A failed
    /// file request needs independent endpoint evidence before doing so.
    static func isSourceUnavailableBackfillError(_ error: Error) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            return failure.isRateLimited || failure.statusCode == 401 || failure.statusCode == 429
                || (failure.retryAfter ?? 0) > 0
        }
        if error is SourceConnectionTerminalError {
            return true
        }
        switch error {
        case SourceError.authenticationFailed, SourceError.credentialUnavailable,
             CloudDriveError.notAuthenticated,
             CloudDriveError.credentialTemporarilyUnavailable,
             CloudDriveError.credentialReadFailed,
             CloudDriveError.tokenExpired,
             CloudDriveError.tokenRefreshFailed,
             CloudDriveError.tokenPersistenceFailed,
             CloudDriveError.permissionDenied(.accountAccess),
             CloudDriveError.rateLimited,
             CloudDriveError.downloadQuotaExceeded:
            return true
        case CloudDriveError.apiError(let code, _):
            return code == 401 || code == 429
        default:
            return false
        }
    }

    static func needsSourceEndpointProbe(_ error: Error) -> Bool {
        // 服务器把状态码回出来了, 端点显然是通的 —— 再探一次只是白花一个请求。
        if error is RemoteMetadataHTTPStatusError || error is RemoteDirectoryHTTPStatusError {
            return false
        }
        switch error {
        case SourceError.connectionFailed, SourceError.timeout: return true
        default: return SourceNetworkFailurePolicy.isNetworkFailure(error)
        }
    }

    /// Outcome of one backfill attempt. `song` is the merged result to
    /// flush into the library when present (preserves whatever fields we
    /// did parse, e.g. artist+album when duration was unreadable).
    /// `markFailed` tells the caller to add the original ID to
    /// `failedSongIDs` so backfill stops retrying — set even on partial
    /// merges so a duration-less file isn't picked up next pass.
    struct BackfillOutcome: Sendable {
        var song: Song?
        var markFailed: Bool
        var completionKind: MetadataReadCompletionKind = .verifiedNoMetadata
        /// Header bytes were read, but a dynamic/complete-file playback path
        /// can remain playable without a duration from this bounded parser.
        var detailsIncomplete: Bool = false
        /// The path/object could not be read and should be checked at the source.
        var sourceIssue: Bool = false
        /// Exact failure surfaced by an explicit single-song reread. Automatic
        /// maintenance keeps this diagnostic in the log, while the user action
        /// presents it together with file, format, and source identity.
        var failureReason: String? = nil
        /// The worker generation was cancelled. This is a neutral outcome.
        var cancelled: Bool = false
        /// A bounded header read completed, even if it yielded no replacement
        /// fields. This closes the independent title-inspection leg.
        var titleInspected: Bool = false
        /// The bounded region capable of containing track-artist text was read.
        /// This remains false when an expanded FLAC read fails, allowing a
        /// later network session to resume that specific inspection.
        var artistInspected: Bool = false
        /// Set when the attempt failed with a *transient* error (timeout /
        /// network / throttle). The caller records one persisted attempt and
        /// parks the song until a later network session.
        var transientFailure: Bool = false
        /// The connector cannot currently be used on this path (for example,
        /// the network timed out or an SMB password is missing). The caller
        /// parks every unresolved song from that source until another path.
        var sourceUnavailable: Bool = false
        /// Song parsed fine (has a usable duration) but has no extractable
        /// embedded artwork. Stop retrying it *for artwork* without marking it
        /// permanently failed — its duration update is still saved and it stays
        /// playable & recoverable.
        var artworkGivenUp: Bool = false
        /// 远端有界窗口没看全，播放时再取封面。
        var artworkAwaitsPlayback: Bool = false
        var flacPictureHeader: Int?
        /// 文件还没在这台设备上（iCloud 云盘里没下载、放在网络卷上），而网络策略眼下不让读。
        /// 不算失败、不耗重试次数，先停到能用的网络回来。
        var awaitingNetwork: Bool = false
    }

    private struct BackfillHardTimeoutError: LocalizedError, Sendable {
        let seconds: TimeInterval

        var errorDescription: String? {
            String(
                format: String(localized: "error_metadata_tag_read_timeout %@"),
                String(seconds.finiteInt())
            )
        }
    }

    struct BackfillRangeExpansionError: LocalizedError, Sendable {
        let format: String
        var errorDescription: String? {
            "\(format): \(String(localized: "relay_share_error_source_read"))"
        }
    }

    private final class AsyncTimeoutBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let continuation: CheckedContinuation<T, Error>
        private var didFinish = false
        private var workTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        func setTasks(workTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
            lock.lock()
            if didFinish {
                lock.unlock()
                workTask.cancel()
                timeoutTask.cancel()
                return
            }
            self.workTask = workTask
            self.timeoutTask = timeoutTask
            lock.unlock()
        }

        func succeed(_ value: T) {
            finish(.success(value))
        }

        func fail(_ error: Error) {
            finish(.failure(error))
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<T, Error>) {
            let tasks: (work: Task<Void, Never>?, timeout: Task<Void, Never>?)
            lock.lock()
            if didFinish {
                lock.unlock()
                return
            }
            didFinish = true
            tasks = (workTask, timeoutTask)
            lock.unlock()

            tasks.work?.cancel()
            tasks.timeout?.cancel()

            switch result {
            case .success(let value):
                continuation.resume(returning: value)
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private final class AsyncTimeoutCancellationRelay<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var box: AsyncTimeoutBox<T>?
        private var isCancelled = false

        func install(_ box: AsyncTimeoutBox<T>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                box.cancel()
                return
            }
            self.box = box
            lock.unlock()
        }

        func cancel() {
            let installed: AsyncTimeoutBox<T>?
            lock.lock()
            isCancelled = true
            installed = box
            lock.unlock()
            installed?.cancel()
        }
    }

    private nonisolated static func withHardTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let relay = AsyncTimeoutCancellationRelay<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = AsyncTimeoutBox<T>(continuation)
                relay.install(box)
                let timeoutNanoseconds = (max(0.1, seconds) * 1_000_000_000)
                    .finiteUInt64(or: 100_000_000)

                let workTask = Task {
                    do {
                        box.succeed(try await operation())
                    } catch {
                        box.fail(error)
                    }
                }

                let timeoutTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                        box.fail(BackfillHardTimeoutError(seconds: seconds))
                    } catch {
                        // The timeout task is cancelled when work finishes first.
                    }
                }

                box.setTasks(workTask: workTask, timeoutTask: timeoutTask)
            }
        } onCancel: {
            relay.cancel()
        }
    }

    private enum GatewayReadClearance {
        case proceed
        /// 放行, 并且这次读取独占了该源的读取位, 结束时要还回去。
        case proceedHoldingSlot
        /// 这一轮不读 —— 没有消耗任何重试配额, 下一轮快照会重新排到它。
        case skip
    }

    /// 退让窗口。连续 5xx 的源在这里被压成"一次一个请求, 中间还要歇一会"。
    private func awaitGatewayBackoffClearance(
        forSource sourceID: String
    ) async -> GatewayReadClearance {
        guard gatewayBackoff.failureCount(sourceID: sourceID) > 0 else { return .proceed }

        // 等在这里而不是直接跳过: 一整批同源的歌如果都被瞬间跳过, 这一轮快照
        // 几十毫秒就空转完了, 什么也没读到。
        let deadline = Date().addingTimeInterval(Self.gatewaySerializationWaitLimit)
        while gatewayBackoff.serializesReads(sourceID: sourceID),
              gatewaySerializedSourceIDs.contains(sourceID) {
            guard Date() < deadline else { return .skip }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return .skip
            }
            guard !Task.isCancelled else { return .skip }
        }

        // 从跳出循环到占位之间没有挂起点, 所以"没人占位"和"我占上了"是同一个
        // 原子步骤 —— 否则两个等在这里的读取会一起被放行, 串行就白做了。
        // 等的过程中别的读取可能已经成功并把退让撤掉, 所以状态都重新取一次。
        let holdsSlot = gatewayBackoff.serializesReads(sourceID: sourceID)
        if holdsSlot { gatewaySerializedSourceIDs.insert(sourceID) }
        let delay = gatewayBackoff.delay(sourceID: sourceID)
        if delay > 0 {
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                if holdsSlot { gatewaySerializedSourceIDs.remove(sourceID) }
                return .skip
            }
        }
        guard !Task.isCancelled else {
            if holdsSlot { gatewaySerializedSourceIDs.remove(sourceID) }
            return .skip
        }
        return holdsSlot ? .proceedHoldingSlot : .proceed
    }

    /// 5xx 是网关或它背后的存储的问题, 不是这一首歌的问题。记在源上, 下一首
    /// 同源的读取就会先退让 —— 否则几百首歌会在几分钟内把各自的重试配额全部
    /// 撞光, 等后端恢复时它们已经躺在"需要处理"里, 只能靠用户手动重试。
    private func recordGatewayFailureIfNeeded(_ error: Error, sourceID: String) {
        let statusCode: Int
        switch error {
        case let status as RemoteMetadataHTTPStatusError: statusCode = status.statusCode
        case let status as RemoteDirectoryHTTPStatusError: statusCode = status.statusCode
        default: return
        }
        guard RemoteGatewayBackoffPolicy.isGatewayFailure(statusCode: statusCode) else { return }
        let failures = gatewayBackoff.recordFailure(sourceID: sourceID)
        guard RemoteGatewayBackoffPolicy.serializesReads(consecutiveFailures: failures) else { return }
        plog(String(
            format: "📥 Backfill: gateway HTTP %d x%d source=%@ — single read slot, backing off %.0fs",
            statusCode,
            failures,
            sourceID,
            RemoteGatewayBackoffPolicy.delay(consecutiveFailures: failures)
        ))
    }

    /// Run one backfill against `song`. Returns a merged Song to flush
    /// (may be nil if extraction yielded nothing usable) and a flag
    /// indicating whether the attempt should be remembered as failed —
    /// the two are independent because some files parse partial tags
    /// (artist, album) but never expose duration.
    private func processOne(
        _ song: Song,
        isExplicitReread: Bool = false
    ) async -> BackfillOutcome {
        guard !Task.isCancelled else {
            return BackfillOutcome(song: nil, markFailed: false, cancelled: true)
        }
        guard isExplicitReread || !manuallyReadingSongIDs.contains(song.id) else {
            return BackfillOutcome(song: nil, markFailed: false)
        }
        guard activeReadSongIDs.insert(song.id).inserted else {
            return BackfillOutcome(song: nil, markFailed: false)
        }
        defer { activeReadSongIDs.remove(song.id) }
        if !isExplicitReread, await localFileAwaitsNetwork(song) {
            return BackfillOutcome(song: nil, markFailed: false, awaitingNetwork: true)
        }
        // 刚连着回 5xx 的源先退让再读 —— 理由见 RemoteGatewayBackoffPolicy。
        // 用户点下去的重读不排队也不退让: 那是一次有限的、他自己发起的操作,
        // 让它当场就走。
        let gatewayClearance: GatewayReadClearance
        if isExplicitReread {
            gatewayClearance = .proceed
        } else {
            gatewayClearance = await awaitGatewayBackoffClearance(forSource: song.sourceID)
        }
        guard gatewayClearance != .skip else {
            return BackfillOutcome(song: nil, markFailed: false, cancelled: Task.isCancelled)
        }
        let holdsGatewayReadSlot = gatewayClearance == .proceedHoldingSlot
        defer {
            if holdsGatewayReadSlot { gatewaySerializedSourceIDs.remove(song.sourceID) }
        }
        let started = Date()
        do {
            let timeout = isExplicitReread
                ? Self.explicitRereadTimeout
                : Self.perSongTimeout
            let outcome: BackfillOutcome
            if let request = tagReadRequest(for: song, started: started, isExplicitReread: isExplicitReread) {
                activeTagReadCount += 1
                defer { activeTagReadCount -= 1 }
                var concurrentReads = activeTagReadCount
                let cpuStarted = Self.processCPUTime()
                let sampleWindow = readCPUSampleWindow
                // 连接器在时限里解析: 登录卡住和读取卡住一样要放手。之后的读取、解析、
                // 合并都不在主线程上, 用户滑动时不会被一首首歌的零碎活插进来。
                let attempt = try await Self.withHardTimeout(seconds: timeout) { [sourceManager = self.sourceManager] in
                    let reader = try await sourceManager.metadataRangeReader(for: request.song)
                    return await Self.readTags(request, reader: reader)
                }
                concurrentReads = max(concurrentReads, activeTagReadCount)
                if attempt.rangeUnsupported { noteRangeIgnoringSource(song) }
                // 和资料库发布重叠的读取不是有效样本: rusage 是整个进程的 CPU, 会把
                // 那一批发布的代价记到这一首头上, 而发布的代价按批摊销, 歇得更久
                // 并不会让它变便宜 —— 只会让吞吐白掉一截。
                if !Task.isCancelled,
                   MetadataReadCPUSamplePolicy.acceptsSample(
                    before: sampleWindow, after: readCPUSampleWindow
                   ) {
                    recordProcessingDuration(MetadataBackfillExecutionPolicy.processingDuration(
                        cpuTimeBefore: cpuStarted, cpuTimeAfter: Self.processCPUTime(),
                        fallback: max(0, Date().timeIntervalSince(started) - attempt.rangeElapsed),
                        concurrentReads: concurrentReads
                    ))
                }
                outcome = try attempt.outcome.get()
            } else {
                outcome = BackfillOutcome(song: nil, markFailed: false)
            }
            notePeerSeedRead(song, outcome: outcome)
            return outcome
        } catch {
            let elapsed = Date().timeIntervalSince(started)
            let cancelled = error is CancellationError || Task.isCancelled
            if cancelled {
                plog("📥 Backfill: cancelled '\(song.title)' without consuming a retry")
                return BackfillOutcome(
                    song: nil,
                    markFailed: false,
                    cancelled: true
                )
            }
            let remainsReadable = isExplicitReread
                ? isStillReadable(song)
                : isStillEligible(song)
            if !remainsReadable {
                return BackfillOutcome(song: nil, markFailed: false)
            }
            // 服务器不认 Range(回 200 整个文件), 连首段都没读成: 重试只会一遍遍撞同一个 200。
            // 记成「读不全」不再自动重读, 时长照旧等播放时拿; 用户点的单曲重读有整首下载兜底。
            if !isExplicitReread, Self.indicatesRangeUnsupported(error) {
                noteRangeIgnoringSource(song)
                plog("📥 Backfill: '\(song.title)' source ignores Range; marking details incomplete without retry (\(error.localizedDescription))")
                return BackfillOutcome(
                    song: nil,
                    markFailed: false,
                    detailsIncomplete: true,
                    failureReason: String(
                        localized: "reread_song_tags_failure_requires_complete_technical_read"
                    ),
                    titleInspected: true,
                    artistInspected: true,
                    artworkGivenUp: true,
                    // 首段都没读成, 封面有没有不知道: 歌放过、进了播放缓存再从缓存里看。
                    artworkAwaitsPlayback: true
                )
            }
            // 只有「确定性永久」的错误(文件已不存在 / 4xx)才标记 failed —— 那种
            // 重试也没用,标记后不再浪费配额。连接/鉴权/超时/限流/网络这类是瞬时的
            // (常见于刚启动、源还没连上 / token 还没就绪),绝不能钉成永久失败,否则
            // 会一直卡在「无法读取歌曲详情」;不标记 → 下一轮回填自动重试。
            recordGatewayFailureIfNeeded(error, sourceID: song.sourceID)
            let transient = Self.isTransientBackfillError(error)
            if !transient {
                releasePeerCoverRepresentative(song.id)
            }
            var sourceUnavailable = Self.isSourceUnavailableBackfillError(error)
            if !sourceUnavailable, Self.needsSourceEndpointProbe(error) {
                sourceUnavailable = await sourceManager.metadataSourceEndpointsAreUnavailable(sourceID: song.sourceID)
            }
            guard !Task.isCancelled else {
                return BackfillOutcome(song: nil, markFailed: false, cancelled: true)
            }
            plog(String(format: "⚠️ Backfill failed for '%@' after %.2fs: %@ (%@)",
                        song.title, elapsed, error.localizedDescription,
                        transient ? "transient — will retry" : "permanent — marking failed"))
            return BackfillOutcome(
                song: nil,
                markFailed: false,
                sourceIssue: !transient,
                failureReason: error.localizedDescription,
                transientFailure: transient,
                sourceUnavailable: sourceUnavailable
            )
        }
    }

    /// 读一首歌要用到的主线程状态, 开读前在主线程上取一次。之后的读取、解析、合并
    /// 都在后台照它走, 不再一次次回主线程问。
    private struct TagReadRequest: Sendable {
        let song: Song
        let isExplicitReread: Bool
        let started: Date
        let metadataService: MetadataService
        /// 只有整文件读取(手动重读、本地源补封面)要回主线程找下载地址。
        let sourceManager: SourceManager
        let containerCodecOnly: Bool
        let directFile: Bool
        let restrictsToBareRows: Bool
        let titleChecked: Bool
        let artistChecked: Bool
        let sourceFileName: String?
        /// 只认编码的源以库里存着的那一行为底稿。
        let storedSong: Song?
        /// 这个源正在 5xx 退让: 读到字节就回主线程把退让撤掉。
        let gatewayRecovered: (@MainActor @Sendable () -> Void)?
        /// CUE 分轨按整轨文件共用读过的段; 别的歌为 nil, 各读各的。
        let sharedRangeFile: SharedFileRangeMemo.FileKey?
        let sharedRanges: SharedFileRangeMemo
        /// 这一轮里这个源已经被发现不认 Range: 首段以外(尾部、离开头 16 MB 以外)的读取
        /// 不再发请求。手动重读不用这个 —— 它有整首下载兜底。
        let sourceIgnoresRange: Bool
    }

    private struct TagReadAttempt: Sendable {
        let outcome: Result<BackfillOutcome, any Error>
        let rangeElapsed: TimeInterval
        /// 读的过程中有一段被服务器当成不认 Range 拒了。
        let rangeUnsupported: Bool
    }

    /// 一首歌里各段读取的耗时, 只在读它的那个任务里累加。
    private final class RangeReadTally {
        var elapsed: TimeInterval = 0
        var count = 0
        /// 直接用了同一整轨文件别的分轨刚读过的段, 没走网络。
        var shared = 0
        /// 有一段读取被判成服务器不认 Range; 之后首段以外的读取都不再发。
        var rangeUnsupported = false
    }

    private func tagReadRequest(
        for song: Song,
        started: Date,
        isExplicitReread: Bool
    ) -> TagReadRequest? {
        let remainsReadable = isExplicitReread
            ? isStillReadable(song)
            : isStillEligible(song)
        guard remainsReadable else { return nil }
        let sourceID = song.sourceID
        let containerCodecOnly = containerCodecOnlySourceIDs().contains(sourceID)
        let gatewayRecovered: (@MainActor @Sendable () -> Void)?
        if gatewayBackoff.failureCount(sourceID: sourceID) > 0 {
            gatewayRecovered = { [weak self] in
                guard let self, self.gatewayBackoff.failureCount(sourceID: sourceID) > 0 else { return }
                self.gatewayBackoff.recordSuccess(sourceID: sourceID)
                plog("📥 Backfill: gateway recovered source=\(sourceID)")
            }
        } else {
            gatewayRecovered = nil
        }
        var inputSong = song
        if let reference = song.coverArtFileName,
           artworkStore.isCoverContentEvicted(named: reference) {
            inputSong.coverArtFileName = nil
        }
        return TagReadRequest(
            song: inputSong,
            isExplicitReread: isExplicitReread,
            started: started,
            metadataService: metadataService,
            sourceManager: sourceManager,
            containerCodecOnly: containerCodecOnly,
            directFile: directFileSourceIDs().contains(sourceID),
            restrictsToBareRows: restrictsToBareRows(song),
            titleChecked: titleCheckedIDs.contains(song.id),
            artistChecked: artistCheckedIDs.contains(song.id),
            sourceFileName: sourceFileName(song),
            storedSong: containerCodecOnly ? library.storedSong(id: song.id) : nil,
            gatewayRecovered: gatewayRecovered,
            // 手动重读要看文件此刻的内容, 不拿别的分轨留下的字节。
            sharedRangeFile: song.isCueTrack && !isExplicitReread
                ? SharedFileRangeMemo.FileKey(
                    sourceID: song.sourceID,
                    path: song.filePath,
                    fileSize: song.fileSize,
                    revision: song.revision,
                    modifiedAt: song.lastModified
                )
                : nil,
            sharedRanges: cueTrackRanges,
            // STRM 的每个文件可能指向不同的主机, 不按源一刀切。
            sourceIgnoresRange: !isExplicitReread
                && !song.isStreamDescriptor
                && rangeIgnoringSourceIDs.contains(sourceID)
        )
    }

    private nonisolated static func readTags(
        _ request: TagReadRequest,
        reader: SourceManager.MetadataRangeReader
    ) async -> TagReadAttempt {
        let tally = RangeReadTally()
        do {
            let outcome = try await readTagsCore(request, reader: reader, tally: tally)
            return TagReadAttempt(
                outcome: .success(outcome),
                rangeElapsed: tally.elapsed,
                rangeUnsupported: tally.rangeUnsupported
            )
        } catch {
            return TagReadAttempt(
                outcome: .failure(error),
                rangeElapsed: tally.elapsed,
                rangeUnsupported: tally.rangeUnsupported
            )
        }
    }

    private nonisolated static func readTagsCore(
        _ request: TagReadRequest,
        reader: SourceManager.MetadataRangeReader,
        tally: RangeReadTally
    ) async throws -> BackfillOutcome {
        let song = request.song
        let isExplicitReread = request.isExplicitReread
        let started = request.started
        // The cached auxiliary connector shares provider login/rate limits,
        // while SMB ranges use its separate background connection.
        let readSession = FileMetadataReader.RangeReadSession()
        let rangeReadIntent: MetadataRangeReadIntent = isExplicitReread
            ? .explicitSingleFileCompleteFallback
            : .bulkBounded
        // 服务器不认 Range 时, 首段以外的读取要整首下载再切。手动重读读尾部只为封面时
        // 不这样做(见下面读尾部前的判断和 `DeferredEmbeddedArtworkPolicy`)。
        var completeFileFallbackAllowed = isExplicitReread
        var gatewayRecovered = request.gatewayRecovered
        func fetchRange(offset: Int64, length: Int64) async throws -> Data {
            // 同一个整轨文件的上一条分轨刚读过这一段: 直接解析, 不再下载一遍。
            if let file = request.sharedRangeFile,
               let shared = request.sharedRanges.data(for: file, offset: offset, length: length) {
                tally.shared += 1
                return shared
            }
            // 服务器不认 Range 时, 只有首段(离开头 16 MB 以内, 可以从 200 的整文件响应开头切)
            // 还读得到。已经知道这一点就不再发尾部和更远的请求, 直接按「尾部读不了」处理。
            if (request.sourceIgnoresRange || tally.rangeUnsupported),
               !WholeResourceMetadataRangePolicy.consumesWholeResponsePrefix(
                requestedOffset: offset,
                requestedLength: length
               ) {
                throw MetadataRangeReadError.suffixRangeUnsupported
            }
            let rangeStarted = Date()
            defer {
                tally.elapsed += Date().timeIntervalSince(rangeStarted)
                tally.count += 1
            }
            let data: Data
            do {
                data = try await reader.fetch(
                    offset: offset,
                    length: length,
                    intent: completeFileFallbackAllowed ? rangeReadIntent : .bulkBounded
                )
            } catch {
                if Self.indicatesRangeUnsupported(error) { tally.rangeUnsupported = true }
                throw error
            }
            // 真的读到字节就是网关恢复了, 立刻把退让撤掉。
            if let recovered = gatewayRecovered {
                gatewayRecovered = nil
                await recovered()
            }
            if let file = request.sharedRangeFile {
                request.sharedRanges.store(data, for: file, offset: offset, length: length)
            }
            return data
        }
        func extractMetadata(
            from data: Data,
            containerTailData: Data? = nil,
            id3TailData: Data? = nil,
            song: Song,
            readSession: FileMetadataReader.RangeReadSession
        ) async -> MetadataService.SongMetadata {
            await Self.extractMetadata(
                from: data,
                containerTailData: containerTailData,
                id3TailData: id3TailData,
                song: song,
                readSession: readSession,
                metadataService: request.metadataService
            )
        }
        func mergeSong(bare: Song, metadata: MetadataService.SongMetadata) -> Song {
            Self.mergeSong(
                bare: bare,
                metadata: metadata,
                restrictsToBareRows: request.restrictsToBareRows,
                sourceFileName: request.sourceFileName
            )
        }
        func completionKind(
            for metadata: MetadataService.SongMetadata,
            original song: Song,
            merged: Song
        ) -> MetadataReadCompletionKind {
            Self.completionKind(for: metadata, original: song, sourceFileName: request.sourceFileName)
        }
        if request.containerCodecOnly {
            return try await Self.probeContainerCodec(for: song, stored: request.storedSong, fetch: fetchRange)
        }
        if let selector = song.isoAudioTrack {
            let sheet = try await ISOAudioReader.sheet(fileName: "disc.iso", size: song.fileSize) { offset, length in
                try await reader.fetch(offset: offset, length: length, intent: rangeReadIntent)
            }
            guard let track = sheet?.files.flatMap(\.tracks).first(where: { $0.isoAudioTrack?.key == selector.key }),
                  let current = track.isoAudioTrack else { throw DiscImageFileSystem.Failure.missingFile }
            var metadata = MetadataService.SongMetadata(
                title: track.title ?? song.title, artist: track.performer ?? song.artistName,
                albumTitle: current.albumTitle ?? song.albumTitle, albumArtist: current.albumArtist ?? song.albumArtistName,
                trackNumber: song.trackNumber, duration: current.duration ?? song.duration,
                sampleRate: current.sampleRate, bitDepth: current.bitDepth
            )
            metadata.hasTechnicalProperties = current.duration != nil
            let merged = mergeSong(bare: song, metadata: metadata)
            return BackfillOutcome(song: merged, markFailed: false, completionKind: .embeddedTags,
                                   titleInspected: true, artistInspected: true, artworkGivenUp: true)
        }
        if song.isSACDTrack, let number = song.sacdTrackNumber {
            let disc = try await SACDISOReader.open(size: song.fileSize) { offset, length in
                try await reader.fetch(offset: offset, length: length, intent: rangeReadIntent)
            }
            guard let track = disc.tracks.first(where: { $0.number == number }) else {
                throw SACDISOReader.Failure.missingTrack
            }
            var metadata = MetadataService.SongMetadata(
                title: track.title ?? song.title, artist: track.performer ?? disc.performer,
                albumTitle: disc.title, albumArtist: disc.performer, trackNumber: number, year: song.year ?? disc.year,
                duration: track.duration, sampleRate: 2_822_400, bitDepth: 1
            )
            metadata.hasTechnicalProperties = true
            let merged = mergeSong(bare: song, metadata: metadata)
            return BackfillOutcome(
                song: merged, markFailed: false, completionKind: .embeddedTags,
                titleInspected: true, artistInspected: true, artworkGivenUp: true
            )
        }
        let fetchStarted = Date()
        // 不用顺带取封面的歌只读一小段: 标签本身几 KB 就够, 整段读会白拉两百多
        // KB。需要封面时仍然整段读 —— 封面多半就在里面, 一次取回比小段加补读
        // 既少一次往返、总字节也更少。
        let initialHeadBytes = Int64(RemoteMetadataReadPolicy.backfillInitialHeadByteCount(
            declaredFileExtension: song.fileFormat.rawValue,
            needsEmbeddedArtwork: Self.needsEmbeddedArtworkBackfill(song)
        ))
        let headData = try await fetchRange(offset: 0, length: initialHeadBytes)
        let fetchElapsed = Date().timeIntervalSince(fetchStarted)

        // Do not turn metadata backfill into a whole-library playback-cache
        // prewarm. At 256 KB per song, a 10K-song source caused ~2.5 GB of
        // unnecessary writes and sustained I/O pressure while the user was
        // browsing. Playback already prewarms the current song and queue on
        // demand through SourceManager.

        var inspectedTagTail: Data?
        var metadataInputData = headData
        var flacPictureHeader: Int?
        let initialParserExtension = RemoteMetadataInspectionPolicy.parserFileExtension(
            declaredFileExtension: song.fileFormat.rawValue,
            signature: AudioFileSignaturePolicy.inspect(headData)
        )
        var completeISOBaseMediaMetadata = false
        // moov 不在首段、离文件末尾又超过最大的尾部窗口(几 GB 的 mdat 之后、比尾部窗口还大的
        // 整本书 moov): 首尾两段都够不着, 以前只能记成「读不全」。记下位置, 读出时长时留一行日志。
        var moovBeyondBoundedWindows: Range<Int64>?
        var isoLocated: ISOBaseMediaRangeReader.Located?
        if RemoteMetadataInspectionPolicy.tailStrategy(
            fileExtension: initialParserExtension,
            isExplicitReread: isExplicitReread
        ) == .isoBaseMedia {
            do {
                isoLocated = try await ISOBaseMediaRangeReader.readLocated(
                    head: headData,
                    fileSize: song.fileSize,
                    fetch: { try await fetchRange(offset: $0, length: $1) }
                )
            } catch let error where Self.indicatesRangeUnsupported(error) {
                // 服务器不认 Range: 首段之外的 moov 够不着了。照首段能读的读完,
                // 不让整首歌按网络错误一遍遍重试。
                isoLocated = nil
            }
        }
        if let located = isoLocated {
            metadataInputData = located.metadataFile
            completeISOBaseMediaMetadata = true
            if located.moov.lowerBound >= Int64(headData.count),
               song.fileSize - located.moov.lowerBound > Int64(RemoteMetadataReadPolicy.maximumHeadByteCount) {
                moovBeyondBoundedWindows = located.moov
            }
        }
        var metadata = await extractMetadata(
            from: metadataInputData,
            song: song,
            readSession: readSession
        )
        if let located = isoLocated,
           let fragmentDuration = located.fragmentDuration,
           let source = located.fragmentDurationSource {
            // 补出的时长已经写进 moov; 解析器还是没给出时长就直接用它。
            if Self.metadataLooksMissing(metadata) {
                metadata.duration = fragmentDuration
                metadata.hasTechnicalProperties = true
            }
            let seconds = String(format: "%.1f", fragmentDuration)
            plog("📥 Backfill: '\(song.title)' fragmented MP4 duration \(seconds)s from \(source.rawValue) ranges=\(tally.count)")
        }
        if let moov = moovBeyondBoundedWindows, !Self.metadataLooksMissing(metadata) {
            let seconds = String(format: "%.1f", metadata.duration)
            let moovBytes = moov.upperBound - moov.lowerBound
            plog("📥 Backfill: '\(song.title)' recovered duration \(seconds)s from moov beyond head/tail windows offset=\(moov.lowerBound) bytes=\(moovBytes) ranges=\(tally.count)")
        }
        let declaredExtension = song.fileFormat.rawValue.lowercased()
        var parserExtension = RemoteMetadataInspectionPolicy.parserFileExtension(
            declaredFileExtension: declaredExtension,
            signature: metadata.detectedFileSignature
        )
        let needsArtistInspection = (song.artistName?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && !request.artistChecked
        var artistInspectionCompleted = !needsArtistInspection
            || metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if parserExtension == "mp3" {
            let id3ByteCount = FileMetadataReader.id3TagByteCount(in: headData)
            let hasTruncatedID3 = (id3ByteCount ?? 0) > headData.count
            let needsDurationExpansion = Self.metadataLooksMissing(metadata)
            let needsArtworkExpansion = Self.needsEmbeddedArtworkBackfill(song)
                && metadata.coverArtFileName == nil && metadata.coverArtData == nil
            let needsArtistExpansion = needsArtistInspection
                && metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            let expandedByteCount = RemoteMetadataReadPolicy.expandedReadSize(
                fileSize: song.fileSize,
                currentByteCount: headData.count,
                declaredID3ByteCount: id3ByteCount,
                metadataInsufficient: needsDurationExpansion && !hasTruncatedID3
            ).map { min($0, Self.maxMetadataHeadBytes) } ?? headData.count
            if (hasTruncatedID3 || needsDurationExpansion || needsArtworkExpansion || needsArtistExpansion),
               expandedByteCount > headData.count {
                do {
                    let expandedHead = try await RemoteMetadataReadPolicy.extendingHead(
                        metadataInputData, to: expandedByteCount, fetch: fetchRange
                    )
                    metadataInputData = expandedHead
                    metadata = await extractMetadata(
                        from: expandedHead,
                        song: song,
                        readSession: readSession
                    )
                    if needsArtistExpansion,
                       metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                        artistInspectionCompleted = true
                    }
                } catch {
                    throw error
                }
            }
        } else if parserExtension == "flac" {
            // FLAC metadata blocks declare their exact lengths. Walk only as
            // far as the visible block chain requires, so a 553 KB embedded
            // picture is recovered without charging every cover-less file the
            // full 4 MB ceiling.
            let needsFullTagInspection = !request.titleChecked
            var needsArtworkExpansion = Self.needsEmbeddedArtworkBackfill(song)
                && metadata.coverArtFileName == nil && metadata.coverArtData == nil
            var needsArtistExpansion = needsArtistInspection
                && metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            flacBlocks: while needsFullTagInspection || needsArtworkExpansion || needsArtistExpansion,
                  let step = RemoteMetadataReadPolicy.nextFLACHeadRead(fileSize: song.fileSize, currentData: metadataInputData) {
                let expandedByteCount: Int
                switch step {
                case .extend(let count): expandedByteCount = count
                case .deferredFrontPicture(let headerOffset):
                    // 截到 4 MiB 仍是半张图，块后的标签也读不到。
                    flacPictureHeader = headerOffset
                    if !request.directFile { break flacBlocks }
                    expandedByteCount = Self.maxMetadataHeadBytes
                }
                let expandedHead = try await RemoteMetadataReadPolicy.extendingHead(
                    metadataInputData, to: expandedByteCount, fetch: fetchRange
                )
                guard expandedHead.count > metadataInputData.count else {
                    throw BackfillRangeExpansionError(format: "FLAC")
                }
                metadataInputData = expandedHead
                metadata = await extractMetadata(
                    from: expandedHead,
                    song: song,
                    readSession: readSession
                )
                needsArtworkExpansion = Self.needsEmbeddedArtworkBackfill(song)
                    && metadata.coverArtFileName == nil && metadata.coverArtData == nil
                needsArtistExpansion = needsArtistInspection
                    && metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            }
            if needsArtistInspection { artistInspectionCompleted = true }
        } else if Self.boundedHeadTagExtensions.contains(parserExtension) {
            // ASF declares the complete header size and Ogg pages declare each
            // packet boundary. Expand only while the tag packet is visibly
            // incomplete, bounded by the same 4 MB metadata ceiling.
            while let expandedByteCount = EmbeddedTagMetadataParser.expandedHeadReadSize(
                fileSize: song.fileSize,
                currentData: metadataInputData,
                fileExtension: parserExtension
            ) {
                let expandedHead = try await RemoteMetadataReadPolicy.extendingHead(
                    metadataInputData, to: expandedByteCount, fetch: fetchRange
                )
                guard expandedHead.count > metadataInputData.count else {
                    throw BackfillRangeExpansionError(format: parserExtension)
                }
                metadataInputData = expandedHead
                metadata = await extractMetadata(
                    from: expandedHead,
                    song: song,
                    readSession: readSession
                )
            }
            if needsArtistInspection { artistInspectionCompleted = true }
        } else if !completeISOBaseMediaMetadata, RemoteMetadataInspectionPolicy.tailStrategy(
            fileExtension: parserExtension,
            isExplicitReread: isExplicitReread
        ) == .isoBaseMedia {
            // 半小时上下的 fast-start 单集, moov 连同排在它最后的标签就超出了首段,
            // AVFoundation 打不开截断的数据, 尾部读取也够不着 —— 按 moov 的长度声明补齐。
            while let expandedByteCount = RemoteMetadataReadPolicy.expandedISOBaseMediaReadSize(
                fileSize: song.fileSize,
                currentData: metadataInputData
            ) {
                let expandedHead = try await RemoteMetadataReadPolicy.extendingHead(
                    metadataInputData, to: expandedByteCount, fetch: fetchRange
                )
                guard expandedHead.count > metadataInputData.count else {
                    throw BackfillRangeExpansionError(format: parserExtension)
                }
                metadataInputData = expandedHead
            }
            if metadataInputData.count > headData.count {
                plog("📥 Backfill: '\(song.title)' expanded ISO head to moov end bytes=\(metadataInputData.count)")
                metadata = await extractMetadata(
                    from: metadataInputData,
                    song: song,
                    readSession: readSession
                )
            }
            if needsArtistInspection { artistInspectionCompleted = true }
        } else if needsArtistInspection {
            artistInspectionCompleted = true
        }
        parserExtension = RemoteMetadataInspectionPolicy.parserFileExtension(
            declaredFileExtension: declaredExtension,
            signature: metadata.detectedFileSignature
        )
        let tailStrategy: RemoteMetadataTailStrategy = completeISOBaseMediaMetadata ? .none : RemoteMetadataInspectionPolicy.tailStrategy(
            fileExtension: parserExtension,
            isExplicitReread: isExplicitReread
        )
        let needsSecondaryArtistRange = needsArtistInspection
            && metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            && (tailStrategy == .isoBaseMedia || tailStrategy == .mp3ID3 || parserExtension == "wav")
        let needsSecondaryArtworkRange = tailStrategy == .isoBaseMedia
            && Self.needsEmbeddedArtworkBackfill(song)
            && metadata.coverArtFileName == nil && metadata.coverArtData == nil
        let needsSecondaryTagRange = tailStrategy != .none
            && (!request.titleChecked
                || needsArtistInspection
                || (Self.needsEmbeddedArtworkBackfill(song)
                    && metadata.coverArtFileName == nil && metadata.coverArtData == nil))
        var suffixMetadataUnavailable = false
        // 尾部那段真读到了(这种格式不读尾部时只有首段): 有界窗口都看过了。
        var boundedTailInspected = tailStrategy == .none
        // 服务器不认 Range 时, 手动重读为尾部的时长、标题、艺人整首下载一次; 首段已经有了
        // 这些、尾部只为可能有的封面时不下载, 封面等播放缓存。
        let tailUsesCompleteFileFallback = DeferredEmbeddedArtworkPolicy.tailAllowsCompleteFileFallback(
            isExplicitReread: isExplicitReread,
            durationMissing: Self.metadataLooksMissing(metadata),
            artistNeedsTail: needsSecondaryArtistRange,
            headHasTitle: metadata.embeddedTitle?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        )
        completeFileFallbackAllowed = tailUsesCompleteFileFallback
        let needsMP3LyricTail = tailStrategy == .mp3ID3 && (song.fileSize <= 0 || Int64(metadataInputData.count) < song.fileSize)
        if Self.metadataLooksMissing(metadata)
            || needsMP3LyricTail
            || needsSecondaryArtistRange
            || needsSecondaryArtworkRange
            || needsSecondaryTagRange {
            do {
                if tailStrategy == .isoBaseMedia {
                    var readContainerTail = false
                    for tailSize in RemoteMetadataReadPolicy.containerTailReadSizes(fileSize: song.fileSize) {
                        do {
                            let tailData = try await fetchRange(offset: -Int64(tailSize), length: Int64(tailSize))
                            guard !tailData.isEmpty else { continue }
                            readContainerTail = true
                            metadata = await extractMetadata(
                                from: metadataInputData,
                                containerTailData: tailData,
                                song: song,
                                readSession: readSession
                            )
                            let foundArtist = metadata.artist?
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                            let foundArtwork = metadata.coverArtFileName != nil || metadata.coverArtData != nil
                            if !Self.metadataLooksMissing(metadata)
                                && (!needsSecondaryArtistRange || foundArtist)
                                && (!needsSecondaryArtworkRange || foundArtwork) {
                                break
                            }
                        } catch let error where Self.indicatesRangeUnsupported(error) {
                            throw error
                        } catch {
                            if needsSecondaryArtistRange || needsSecondaryArtworkRange { throw error }
                        }
                    }
                    if needsSecondaryArtistRange, readContainerTail {
                        artistInspectionCompleted = true
                    }
                    if readContainerTail { boundedTailInspected = true }
                } else if tailStrategy == .mp3ID3 {
                    do {
                        var tailData = try await fetchRange(offset: -Self.fallbackTailBytes, length: Self.fallbackTailBytes)
                        if let expanded = EmbeddedTagMetadataParser.expandedTailReadSize(
                            fileSize: song.fileSize, currentData: tailData, fileExtension: parserExtension
                        ), expanded > tailData.count {
                            tailData = try await fetchRange(offset: -Int64(expanded), length: Int64(expanded))
                        }
                        inspectedTagTail = tailData
                        metadata = await extractMetadata(
                            from: metadataInputData,
                            id3TailData: tailData,
                            song: song,
                            readSession: readSession
                        )
                        if needsSecondaryArtistRange { artistInspectionCompleted = true }
                        boundedTailInspected = true
                    } catch let error where Self.indicatesRangeUnsupported(error) {
                        throw error
                    } catch {
                        if needsSecondaryArtistRange { throw error }
                    }
                } else if tailStrategy == .apeV2 {
                    var tailData = try await fetchRange(offset: -Self.fallbackTailBytes, length: Self.fallbackTailBytes)
                    if let expanded = EmbeddedTagMetadataParser.expandedTailReadSize(
                        fileSize: song.fileSize,
                        currentData: tailData,
                        fileExtension: parserExtension
                    ), expanded > tailData.count {
                        tailData = try await fetchRange(offset: -Int64(expanded), length: Int64(expanded))
                    }
                    inspectedTagTail = tailData
                    metadata = await extractMetadata(
                        from: metadataInputData,
                        id3TailData: tailData,
                        song: song,
                        readSession: readSession
                    )
                    if needsArtistInspection { artistInspectionCompleted = true }
                    boundedTailInspected = true
                } else if tailStrategy == .dsfOffset,
                          let offset = EmbeddedTagMetadataParser.dsfMetadataOffset(in: metadataInputData),
                          offset < song.fileSize {
                    let header = try await fetchRange(offset: offset, length: 10)
                    let declared = EmbeddedTagMetadataParser.id3TagByteCount(in: header) ?? header.count
                    let available = max(0, song.fileSize - offset)
                    let byteCount = min(
                        Int64(RemoteMetadataReadPolicy.maximumHeadByteCount),
                        min(available, Int64(declared))
                    )
                    let tagData: Data
                    if byteCount > Int64(header.count) {
                        tagData = try await fetchRange(offset: offset, length: byteCount)
                    } else {
                        tagData = header
                    }
                    metadata = await extractMetadata(
                        from: metadataInputData,
                        id3TailData: tagData,
                        song: song,
                        readSession: readSession
                    )
                    if needsArtistInspection { artistInspectionCompleted = true }
                    boundedTailInspected = true
                } else if tailStrategy == .containerID3 {
                    let tailData: Data
                    if !request.directFile, let tags = try await EmbeddedTagMetadataParser.waveMetadataFile(
                        head: metadataInputData, fileSize: song.fileSize, fetch: fetchRange
                    ) {
                        tailData = tags
                    } else {
                        tailData = try await fetchRange(offset: -Self.fallbackTailBytes, length: Self.fallbackTailBytes)
                    }
                    metadata = await extractMetadata(
                        from: metadataInputData,
                        id3TailData: tailData,
                        song: song,
                        readSession: readSession
                    )
                    if needsArtistInspection { artistInspectionCompleted = true }
                    boundedTailInspected = true
                } else if tailStrategy == .genericEOF {
                    var tailData = try await fetchRange(offset: -Self.fallbackTailBytes, length: Self.fallbackTailBytes)
                    if let expanded = EmbeddedTagMetadataParser.expandedTailReadSize(
                        fileSize: song.fileSize,
                        currentData: tailData,
                        fileExtension: parserExtension
                    ), expanded > tailData.count {
                        tailData = try await fetchRange(offset: -Int64(expanded), length: Int64(expanded))
                    }
                    metadata = await extractMetadata(
                        from: metadataInputData,
                        id3TailData: tailData,
                        song: song,
                        readSession: readSession
                    )
                    if needsArtistInspection { artistInspectionCompleted = true }
                    boundedTailInspected = true
                }
            } catch let error where Self.indicatesRangeUnsupported(error) {
                // 网盘直链回 200 抛的是各自的错误, 一样算「尾部读不了」。
                if tailUsesCompleteFileFallback {
                    throw error
                }
                suffixMetadataUnavailable = true
                if needsArtistInspection {
                    artistInspectionCompleted = true
                }
                // Some WebDAV gateways ignore suffix Range requests and start
                // streaming the complete media object. Background scans keep
                // the already-read head metadata and skip the optional tail;
                // an explicit single-song reread may use the bounded complete-
                // file fallback selected by `rangeReadIntent` above, but only
                // when the tail carries tags the head did not (see
                // `tailUsesCompleteFileFallback`).
            }
        }
        completeFileFallbackAllowed = isExplicitReread

        // Bounded ranges answer the common tag layouts. A user-initiated
        // reread of a local file may still read that file completely (no
        // network cost): FFmpeg-only formats, unknown signatures, missing
        // duration and missing artwork. A remote file is downloaded completely
        // only when no duration can be recovered even from the bounded
        // estimates below, or the bytes are not recognizable audio at all.
        //
        // 远端源缺封面不再整首下载: 群晖等源上一首无损要下几十秒, 而首尾段已经读出了
        // 标签和时长。封面看全了没有就记下不再读; 可能在窗口外的等歌放过、进了播放缓存
        // 再从缓存文件里取(`playbackArtworkIDs`), 不多下载一个字节。
        let boundedReadMissedArtwork = Self.needsEmbeddedArtworkBackfill(song)
            && metadata.coverArtFileName == nil
            && metadata.coverArtData == nil
        let durationMissingFromBoundedTags = Self.metadataLooksMissing(metadata)
        var completeReadReason = request.directFile
            ? Self.completeFileReadReason(
                song: song, request: request, metadata: metadata,
                durationMissingFromBoundedTags: durationMissingFromBoundedTags,
                boundedReadMissedArtwork: boundedReadMissedArtwork,
                containerMetadataComplete: completeISOBaseMediaMetadata
            )
            : nil
        if completeReadReason == nil {
            // Raw CBR MP3s and some OpenList-backed streams have valid MPEG frames
            // but no Xing/VBRI duration. FileMetadataReader still recovers their
            // bitrate from the bounded prefix, which is sufficient to estimate the
            // complete duration from the authoritative remote file size. This must
            // happen before the duration-missing failure gate below; the previous
            // correction ran afterwards and was therefore unreachable for exactly
            // these rows.
            if song.fileFormat == .mp3,
               metadata.duration <= 0,
               metadata.detectedFileSignature == .mpegAudio,
               (metadata.bitRate ?? 0) > 0 {
                let estimated = RemoteMetadataReadPolicy.correctedMP3Duration(
                    parsed: metadata.duration,
                    fileSize: song.fileSize,
                    bitRateKbps: metadata.bitRate,
                    providedByteCount: metadataInputData.count,
                    leadingMetadataByteCount: FileMetadataReader.id3TagByteCount(in: metadataInputData) ?? 0
                )
                if estimated > 0 {
                    metadata.duration = estimated
                    metadata.hasTechnicalProperties = true
                    plog(String(format: "📥 Backfill: '%@' recovered MP3 duration %.1fs from bounded metadata and file size", song.title, estimated))
                }
            }

            // 裸 ADTS AAC 没有总帧数, 首段读出的时长只算到手里那几帧。本地源整个文件按块逐帧数;
            // 远端按首段完整帧的平均帧长和文件大小折算, 播放时解码器拿到完整文件再校正。
            if metadata.detectedFileSignature == .adtsAAC, !metadata.hasCompleteFileAccess,
               let adts = try await ADTSStreamParser.duration(
                    head: metadataInputData,
                    fileSize: song.fileSize,
                    countsEveryFrame: request.directFile,
                    read: fetchRange
               ) {
                metadata.duration = adts.duration
                metadata.hasTechnicalProperties = true
                if (metadata.sampleRate ?? 0) <= 0 { metadata.sampleRate = adts.sampleRate }
                plog(String(format: "📥 Backfill: '%@' ADTS duration %.2fs (%@)", song.title, adts.duration,
                            adts.isExact ? "every frame" : "estimated from file size"))
            }

            // Raw DTS and verified DTS-in-WAV streams do not publish their total
            // frame count in a bounded head/tail slice. Their complete remote byte
            // count and core bitrate still provide a stable provisional duration.
            // 远端的手动重读和播放时那次单曲读取也用这个估值, 不再为它整首下载; 播放时
            // 解码器拿到整个文件会校正。本机文件仍按上面的判断整读, 拿解码器的准确值。
            let hasVerifiedDTSCore = metadata.detectedFileSignature == .dts
                || metadata.detectedFileSignature == .dtsInWave
            if (song.fileFormat == .dts || song.fileFormat == .wav),
               (!metadata.duration.isFinite || metadata.duration <= 0),
               hasVerifiedDTSCore,
               let estimated = AudioDurationPolicy.provisionalStandaloneDTSDuration(
                    fileSize: song.fileSize,
                    bitRateKbps: metadata.bitRate ?? song.bitRate,
                    fileExtension: (song.filePath as NSString).pathExtension
               ) {
                metadata.duration = estimated
                metadata.hasTechnicalProperties = true
                plog(String(format: "📥 Backfill: '%@' recovered DTS duration %.1fs from bounded metadata and file size", song.title, estimated))
            }

            if !request.directFile {
                completeReadReason = Self.completeFileReadReason(
                    song: song, request: request, metadata: metadata,
                    durationMissingFromBoundedTags: durationMissingFromBoundedTags,
                    boundedReadMissedArtwork: boundedReadMissedArtwork,
                    containerMetadataComplete: completeISOBaseMediaMetadata
                )
            }
        }
        if let completeReadReason {
            plog("📥 Backfill: '\(song.title)' reads the complete file (\(completeReadReason.rawValue))")
            metadata = try await Self.loadCompleteFileMetadata(for: song, request: request)
            artistInspectionCompleted = true
        } else if boundedReadMissedArtwork,
                  request.directFile {
            // 后台维护不会为了封面去下载整个远程库, 但本地源的「完整文件」
            // 就是磁盘上那一个文件, 多打开它一次没有网络代价。导入完成后
            // 直接就有封面, 用户不必自己去找「重新读取标签」。
            // 这一步只在这首歌真的还缺封面时走一次: 读不到就记进
            // artworkGivenUpIDs, 之后不再重复这次开销。
            do {
                let complete = try await Self.loadCompleteFileMetadata(for: song, request: request)
                // 只有真把封面读出来了才换掉有界结果。这次补读是专为封面做的,
                // 不该顺带改写已经读好的时长和标签。
                if complete.coverArtFileName != nil || complete.coverArtData != nil {
                    metadata = complete
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 有界区间已经读出了可用的标签, 不能因为这次补读失败就丢掉。
                plog("📥 Backfill: '\(song.title)' complete-file artwork read failed: \(error.localizedDescription)")
            }
        }

        if MetadataReadEvidencePolicy.completeReadIsUnrecognizedAudio(
            providedByteCount: metadataInputData.count,
            expectedFileByteCount: song.fileSize,
            hasCompleteFileAccess: metadata.hasCompleteFileAccess,
            signature: metadata.detectedFileSignature,
            hasTechnicalProperties: metadata.hasTechnicalProperties
        ) {
            return BackfillOutcome(
                song: nil,
                markFailed: true,
                failureReason: String(
                    localized: "reread_song_tags_failure_unrecognized_audio"
                ),
                titleInspected: true,
                artistInspected: artistInspectionCompleted
            )
        }

        // 歌旁边有同名图片时用它, 读到的内嵌封面不顶替它, 也不另存一份。
        if SourceImageCoverPrecedencePolicy.isSongNamedImage(song.coverArtFileName, songFilePath: song.filePath) {
            metadata.coverArtData = nil
            metadata.coverArtFileName = nil
        }

        try Task.checkCancellation()
        if !metadata.hasCompleteFileAccess {
            if metadata.contentMetadata?.embeddedMediaTracks == nil, EmbeddedMediaTrackInventory.supports(fileExtension: parserExtension),
               let tracks = try? await EmbeddedMediaTrackInventory.inspect(head: headData, fileSize: song.fileSize,
                    fileExtension: parserExtension, fetch: fetchRange) {
                var content = metadata.contentMetadata ?? SongContentMetadata()
                content.embeddedMediaTracks = tracks
                metadata.contentMetadata = content
            }
            let extraTags: Data?
            switch parserExtension {
            case "mp3", "mp2", "mp1": extraTags = try? await FileMetadataReader.id3LyricsBeyondHead(
                metadataInputData, fileSize: song.fileSize, fetch: fetchRange)
            case "flac": extraTags = try? await FileMetadataReader.flacTagsBeyondHead(
                metadataInputData, fileSize: song.fileSize, fetch: fetchRange)
            default: extraTags = nil
            }
            if let extraTags {
                let extra = await FileMetadataReader.RangeReadSession().read(from: extraTags, fileExtension: parserExtension)
                metadata.mergeEmbeddedFields(extra.embeddedLyricFields, prepend: true)
            }
            if let fields = try? await FileMetadataReader.mediaLyricFields(extension: parserExtension, head: headData,
                metadataFile: metadataInputData, tail: inspectedTagTail, fileSize: song.fileSize, fetch: fetchRange) {
                metadata.mergeEmbeddedFields(fields)
            }
            try Task.checkCancellation()
        }
        metadata = await request.metadataService.storingEmbeddedAssets(
            in: metadata,
            cacheKey: song.id,
            storesLyrics: Self.cachesEmbeddedLyrics(for: song)
        )
        await Self.storeEmbeddedFallbackLyrics(from: metadata, for: song)

        // 标签区没看全时保留播放补读资格，不能把半张图片记成没有。
        let artworkMissAwaitsPlayback = Self.boundedArtworkMissAwaitsPlayback(
            song: song,
            parserExtension: parserExtension,
            inspectedHead: metadataInputData,
            readsCompleteFile: request.directFile || metadata.hasCompleteFileAccess,
            containerMetadataComplete: completeISOBaseMediaMetadata,
            tailUnreadable: suffixMetadataUnavailable || !boundedTailInspected,
            byteLimit: Self.maxMetadataHeadBytes
        )

        // Duration can fail independently from the ID3 text frames. Preserve
        // any title/artist/album/cover we did recover, then mark the row failed
        // only to stop repeated network reads. Older code returned nil here,
        // so a valid TIT2 was silently thrown away and the filename remained
        // visible until an online scrape replaced the song.
        if Self.metadataLooksMissing(metadata) {
            let partial = mergeSong(bare: song, metadata: metadata)
            let partialKind = completionKind(for: metadata, original: song, merged: partial)
            // 首尾两段都看过还是没有内嵌封面, 跟读出时长的那条路一样记下不再为封面重读。
            // 以前这里只认「尾部读不了」: 读不出时长、又没有内嵌封面的歌(整轨 APE 的
            // CUE 分轨最常见)每一轮都因为缺封面重新排队, 把同一个大文件的首尾再下一遍。
            let artworkGivenUp = (suffixMetadataUnavailable || boundedTailInspected)
                && Self.needsEmbeddedArtworkBackfill(song)
                && metadata.coverArtFileName == nil && metadata.coverArtData == nil
            let artworkAwaitsPlayback = artworkGivenUp && artworkMissAwaitsPlayback
            if artworkGivenUp {
                plog("📥 Backfill: '\(song.title)' has no parseable embedded artwork; skipping future artwork-only retries"
                    + (artworkAwaitsPlayback ? " (awaiting playback cache)" : ""))
            }
            if partial != song
                || partialKind == .embeddedTags
                || partialKind == .sidecarMetadata
                || partialKind == .filenameInference {
                plog("⚠️ Backfill: '\(song.title)' has no duration after head+tail; saving verified partial tags as '\(partial.title)'"
                    + (tally.shared > 0 ? " sharedRanges=\(tally.shared)" : ""))
                return BackfillOutcome(
                    song: partial,
                    markFailed: false,
                    completionKind: partialKind,
                    detailsIncomplete: true,
                    failureReason: String(
                        localized: "reread_song_tags_failure_requires_complete_technical_read"
                    ),
                    titleInspected: true,
                    artistInspected: artistInspectionCompleted,
                    artworkGivenUp: artworkGivenUp,
                    artworkAwaitsPlayback: artworkAwaitsPlayback,
                    flacPictureHeader: flacPictureHeader
                )
            }
            if song.isStreamDescriptor || song.fileFormat.requiresFFmpeg {
                plog("📥 Backfill: '\(song.title)' remains playable with incomplete bounded metadata")
                return BackfillOutcome(
                    song: nil,
                    markFailed: false,
                    completionKind: partialKind,
                    detailsIncomplete: true,
                    failureReason: String(
                        localized: "reread_song_tags_failure_requires_complete_technical_read"
                    ),
                    titleInspected: true,
                    artistInspected: artistInspectionCompleted,
                    artworkGivenUp: artworkGivenUp,
                    artworkAwaitsPlayback: artworkAwaitsPlayback,
                    flacPictureHeader: flacPictureHeader
                )
            }
            plog("⚠️ Backfill: '\(song.title)' bytes were read but details parsing failed")
            return BackfillOutcome(
                song: nil,
                markFailed: true,
                failureReason: String(
                    localized: "reread_song_tags_failure_no_supported_metadata"
                ),
                titleInspected: true,
                artistInspected: artistInspectionCompleted
            )
        }

        // After tightening `metadataLooksMissing` to require
        // duration > 0, reaching this point means head+tail
        // produced a usable duration. The old "merged.duration<=0
        // → markFailed" guard was firing on songs that just hadn't
        // had tail tried yet — removed.
        // Only reverse-compute for raw MP3. M4A/MP4/M4B carry
        // authoritative duration inside `moov.mvhd`; backfill's
        // tail-fetch already gets it correctly. Applying the
        // bytes-÷-bitrate heuristic to those formats wrongly
        // overwrites the correct value because m4a containers
        // often wrap data far larger than `bitRate × duration / 8`
        // (multiple tracks, padding, sidecar metadata) — observed
        // in the field as a 13MB / 198kbps m4a being "corrected"
        // from the real 177s to a bogus 562s.
        let ext = song.fileFormat.rawValue
        if ext == "mp3",
           metadata.detectedFileSignature == .mpegAudio,
           (metadata.bitRate ?? 0) > 0 {
            let originalDuration = metadata.duration
            metadata.duration = RemoteMetadataReadPolicy.correctedMP3Duration(
                parsed: metadata.duration,
                fileSize: song.fileSize,
                bitRateKbps: metadata.bitRate,
                providedByteCount: metadataInputData.count,
                leadingMetadataByteCount: FileMetadataReader.id3TagByteCount(in: metadataInputData) ?? 0
            )
            if metadata.duration != originalDuration {
                plog(String(format: "📥 Backfill: '%@' duration estimate %.1fs → %.1fs", song.title, originalDuration, metadata.duration))
            }
        } else if ext == "flac",
                  (metadata.bitRate ?? 0) <= 0,
                  metadata.duration > 0,
                  song.fileSize > 0 {
            metadata.bitRate = (Double(song.fileSize) * 8.0 / metadata.duration / 1000.0)
                .rounded()
                .finiteInt()
        }
        if ext == "flac", metadata.effectiveBitDepth == nil,
           let declared = metadata.bitDepth ?? song.bitDepth, declared > 16 {
            metadata.effectiveBitDepth = try await Self.remoteFLACEffectiveBitDepth(
                head: metadataInputData,
                declaredBitDepth: declared,
                fileSize: song.fileSize,
                fetch: fetchRange
            )
        }
        let merged = mergeSong(bare: song, metadata: metadata)
        let artworkStillMissing = Self.needsEmbeddedArtworkBackfill(song)
            && (merged.coverArtFileName?.isEmpty ?? true)
        let totalElapsed = Date().timeIntervalSince(started)
        // Include the parsed duration in the log line so an
        // infinite-loop case (pickNextBatch repeatedly handing back
        // the same songs) can be diagnosed without re-instrumenting:
        // duration=0 in the log means mergeSong didn't actually
        // capture a usable duration despite metadataLooksMissing
        // returning false → bug in the parser or the gate.
        plog(String(format: "📥 Backfill: '%@' done in %.2fs (fetch %.2fs, ranges %d in %.2fs) format=%@ duration=%.1fs", song.title, totalElapsed, fetchElapsed, tally.count, tally.elapsed, parserExtension, merged.duration)
            + (tally.shared > 0 ? " sharedRanges=\(tally.shared)" : ""))
        let artworkAwaitsPlayback = artworkStillMissing && artworkMissAwaitsPlayback
        if artworkStillMissing {
            plog("📥 Backfill: '\(song.title)' has no parseable embedded artwork; skipping future artwork-only retries"
                + (artworkAwaitsPlayback ? " (awaiting playback cache)" : ""))
        }
        // Missing artwork must NOT mark the song permanently failed — that
        // dropped its (just-parsed) duration at flush and stuck it bare. Keep
        // the duration, record the artwork give-up separately.
        return BackfillOutcome(
            song: merged,
            markFailed: false,
            completionKind: completionKind(for: metadata, original: song, merged: merged),
            titleInspected: true,
            artistInspected: artistInspectionCompleted,
            artworkGivenUp: artworkStillMissing,
            artworkAwaitsPlayback: artworkAwaitsPlayback,
            flacPictureHeader: flacPictureHeader
        )
    }

    /// 手动重读在有界读取之后还要不要整首读, 见 `DeferredEmbeddedArtworkPolicy.completeFileReadReason`。
    private nonisolated static func completeFileReadReason(
        song: Song,
        request: TagReadRequest,
        metadata: MetadataService.SongMetadata,
        durationMissingFromBoundedTags: Bool,
        boundedReadMissedArtwork: Bool,
        containerMetadataComplete: Bool
    ) -> DeferredEmbeddedArtworkPolicy.CompleteFileReadReason? {
        DeferredEmbeddedArtworkPolicy.completeFileReadReason(
            isExplicitReread: request.isExplicitReread,
            readsLocalFileDirectly: request.directFile,
            requiresDecoder: song.fileFormat.requiresFFmpeg,
            signatureUnknown: metadata.detectedFileSignature == .unknown,
            hasTechnicalProperties: metadata.hasTechnicalProperties,
            durationMissingFromBoundedTags: durationMissingFromBoundedTags,
            durationMissingAfterEstimates: metadataLooksMissing(metadata),
            boundedReadMissedArtwork: boundedReadMissedArtwork,
            containerMetadataComplete: containerMetadataComplete
        )
    }

    /// 有界读取没找到内嵌封面时, 读到的字节够不够下「没有」的结论(见
    /// `DeferredEmbeddedArtworkPolicy.stateAfterBoundedMiss`)。不够就等播放缓存。
    private nonisolated static func boundedArtworkMissAwaitsPlayback(
        song: Song,
        parserExtension: String,
        inspectedHead: Data,
        readsCompleteFile: Bool,
        containerMetadataComplete: Bool,
        tailUnreadable: Bool,
        byteLimit: Int
    ) -> Bool {
        let hasDeclaredStructure: Bool
        let parserWantsMoreBytes: Bool
        if parserExtension == "mp3" {
            hasDeclaredStructure = true
            parserWantsMoreBytes = (FileMetadataReader.id3TagByteCount(in: inspectedHead) ?? 0) > inspectedHead.count
        } else if parserExtension == "flac" {
            hasDeclaredStructure = true
            parserWantsMoreBytes = RemoteMetadataReadPolicy.expandedFLACReadSize(
                fileSize: song.fileSize,
                currentData: inspectedHead
            ) != nil
        } else if boundedHeadTagExtensions.contains(parserExtension) {
            hasDeclaredStructure = true
            parserWantsMoreBytes = EmbeddedTagMetadataParser.expandedHeadReadSize(
                fileSize: song.fileSize,
                currentData: inspectedHead,
                fileExtension: parserExtension
            ) != nil
        } else {
            hasDeclaredStructure = false
            parserWantsMoreBytes = false
        }
        let headComplete = DeferredEmbeddedArtworkPolicy.headTagStructureComplete(
            hasDeclaredStructure: hasDeclaredStructure,
            parserWantsMoreBytes: parserWantsMoreBytes,
            inspectedByteCount: inspectedHead.count,
            fileSize: song.fileSize,
            byteLimit: byteLimit
        )
        return DeferredEmbeddedArtworkPolicy.stateAfterBoundedMiss(
            readsCompleteFile: readsCompleteFile,
            containerMetadataComplete: containerMetadataComplete,
            headTagStructureComplete: headComplete,
            tailUnreadable: tailUnreadable
        ) == .awaitingPlayback
    }

    /// 服务端曲库源只认编码: 按 `ContainerCodecProbe` 要的范围一段段读, 结果只改
    /// `audioCodec`。认不出也记成读过, 之后不再为它读。
    private nonisolated static func probeContainerCodec(
        for song: Song,
        stored: Song?,
        fetch: (Int64, Int64) async throws -> Data
    ) async throws -> BackfillOutcome {
        var probe = ContainerCodecProbe(container: song.fileFormat, fileSize: song.fileSize)
        var rangeUnsupported = false
        while case .read(let offset, let length) = probe.step {
            guard length > 0 else {
                probe.consume(Data())
                continue
            }
            do {
                probe.consume(try await fetch(offset, length))
            } catch let error where indicatesRangeUnsupported(error) {
                rangeUnsupported = true
                break
            }
        }
        if rangeUnsupported {
            // 服务器不认 Range, 这一段读不到: 跟认不出一样记成读过, 不再每轮重读。
            var updated = stored ?? song
            updated.audioCodec = ContainerAudioCodecPolicy.inspectedCodec(nil, container: updated.fileFormat)
            plog("📥 Backfill: '\(song.title)' container codec unread; source ignores Range")
            return BackfillOutcome(song: updated, markFailed: false)
        }
        guard case .finished(let codec) = probe.step else {
            return BackfillOutcome(song: nil, markFailed: false)
        }
        var updated = stored ?? song
        updated.audioCodec = ContainerAudioCodecPolicy.inspectedCodec(codec, container: updated.fileFormat)
        plog("📥 Backfill: '\(song.title)' container codec \(codec?.rawValue ?? "unknown")")
        return BackfillOutcome(song: updated, markFailed: false)
    }

    private nonisolated static func processCPUTime() -> TimeInterval? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    /// Keep parsing state local to this song; store assets only after all
    /// required ranges have contributed their tags.
    private nonisolated static func extractMetadata(
        from data: Data,
        containerTailData: Data?,
        id3TailData: Data?,
        song: Song,
        readSession: FileMetadataReader.RangeReadSession,
        metadataService: MetadataService
    ) async -> MetadataService.SongMetadata {
        let ext = song.fileFormat.rawValue
        let pathTitle = MediaMetadataTextRepair.fileNameTitle(from: song.filePath)
        let fallbackTitle = MediaMetadataTextRepair.preferred(
            embedded: song.title,
            fromFileName: pathTitle
        ) ?? song.title
        return await metadataService.loadEmbeddedMetadata(
            from: data,
            containerTailData: containerTailData,
            id3TailData: id3TailData,
            fileExtension: ext,
            fallbackTitle: fallbackTitle,
            readSession: readSession
        )
    }

    private nonisolated static func loadCompleteFileMetadata(
        for song: Song,
        request: TagReadRequest
    ) async throws -> MetadataService.SongMetadata {
        let startedAt = Date()
        let url = try await request.sourceManager.resolveFullDownloadSourceURL(for: song)
        // 只为读这一次标签整首下载的那份读完就删。留在连接器缓存里既不计入
        // 音频缓存上限也不参与淘汰, 批量重读一个缺封面的源能悄悄占掉几个 GB。
        defer {
            SourceManager.discardOneOffSourceDownload(
                url,
                sourceID: song.sourceID,
                downloadedSince: startedAt
            )
        }
        guard url.isFileURL else {
            throw SourceError.connectionFailed("Complete metadata read did not resolve a local file")
        }
        let fallbackTitle = MediaMetadataTextRepair.fileNameTitle(from: song.filePath)
        var metadata = await request.metadataService.loadMetadata(
            for: url,
            cacheKey: song.id,
            allowOnlineFetch: false,
            fallbackTitle: fallbackTitle,
            storesLyrics: Self.cachesEmbeddedLyrics(for: song)
        )
        await Self.storeEmbeddedFallbackLyrics(from: metadata, for: song)
        if song.fileFormat.requiresFFmpeg || metadata.duration <= 0,
           let info = try? await FFmpegAudioDecoder().fileInfo(for: url) {
            if metadata.duration <= 0 { metadata.duration = info.duration }
            if (metadata.sampleRate ?? 0) <= 0 { metadata.sampleRate = info.sampleRate.finiteInt() }
            if (metadata.bitRate ?? 0) <= 0 { metadata.bitRate = info.bitRate }
            if (metadata.bitDepth ?? 0) <= 0 { metadata.bitDepth = info.bitDepth }
            metadata.hasTechnicalProperties = metadata.hasTechnicalProperties
                || info.duration > 0
                || info.sampleRate > 0
                || (info.bitRate ?? 0) > 0
                || (info.bitDepth ?? 0) > 0
        }
        metadata.hasCompleteFileAccess = true
        return metadata
    }

    private nonisolated static func metadataLooksMissing(_ m: MetadataService.SongMetadata) -> Bool {
        // Duration is the load-bearing field — without it the player
        // can't draw a progress bar and SFB streaming may decide the
        // song is shorter than it actually is. We treat duration alone
        // as the signal for "head fetch was insufficient, try tail".
        //
        // Why ignore artist/album: M4A/MP4/M4B commonly put `udta`
        // (artist/album tags) in the head but `moov` (which carries
        // duration via `mvhd`/`mdhd`) at the tail. The old rule only
        // fired tail-fetch when ALL of artist/album/duration were
        // missing — so these files passed with duration=0 and got
        // marked failed downstream. Failing on missing duration alone
        // costs one extra Range request for the small minority of
        // files that don't expose duration in head, and recovers the
        // common case where tail has it.
        !m.duration.isFinite || m.duration <= 0
    }

    private nonisolated static func resolvedIdentity(
        for song: Song,
        metadata: MetadataService.SongMetadata,
        sourceFileName: String?
    ) -> (title: MetadataResolvedText, artist: MetadataResolvedText) {
        let component = (song.filePath as NSString).lastPathComponent
        let rawStem = (component as NSString).deletingPathExtension
        let userEdited = song.userMetadataEditedAt != nil
        let mayInferFromFilename = hasVerifiedAudioEvidence(metadata)
        let fileStems: [String] = if !userEdited, !song.isCueTrack, mayInferFromFilename {
            [sourceFileName.map { ($0 as NSString).deletingPathExtension }, rawStem, song.title]
                .compactMap { $0 }
        } else {
            []
        }
        let correctedTitle = fileStems.lazy.compactMap { stem in
            MetadataTitleResolutionPolicy.titleCorrectingDuplicatedArtist(
                title: metadata.embeddedTitle,
                artist: metadata.embeddedArtist,
                fileStem: stem
            )
        }.first
        let correctedArtist = fileStems.lazy.compactMap { stem in
            MetadataTitleResolutionPolicy.artistCorrectingDuplicatedArtist(
                title: metadata.embeddedTitle,
                artist: metadata.embeddedArtist,
                fileStem: stem
            )
        }.first
        return (
            correctedTitle.map { MetadataResolvedText(value: $0, source: .filenameInference) }
                ?? MetadataIdentityFallbackPolicy.resolve(
                existing: song.title,
                embedded: metadata.embeddedTitle,
                filenameInference: mayInferFromFilename
                    ? MediaMetadataTextRepair.fileNameTitle(from: song.filePath)
                    : nil,
                rawFileStem: rawStem,
                isCueTrack: song.isCueTrack,
                userEdited: userEdited
            ),
            correctedArtist.map { MetadataResolvedText(value: $0, source: .filenameInference) }
                ?? MetadataIdentityFallbackPolicy.resolve(
                existing: song.artistName,
                embedded: metadata.embeddedArtist,
                filenameInference: mayInferFromFilename
                    ? MediaMetadataTextRepair.fileNameArtist(from: song.filePath)
                    : nil,
                rawFileStem: nil,
                isCueTrack: song.isCueTrack,
                userEdited: userEdited
            )
        )
    }

    private nonisolated static func hasVerifiedAudioEvidence(
        _ metadata: MetadataService.SongMetadata
    ) -> Bool {
        MetadataReadEvidencePolicy.hasVerifiedAudioFile(
            signature: metadata.detectedFileSignature,
            hasTechnicalProperties: metadata.hasTechnicalProperties
        )
    }

    private func completionKind(
        for metadata: MetadataService.SongMetadata,
        original song: Song,
        merged _: Song
    ) -> MetadataReadCompletionKind {
        Self.completionKind(for: metadata, original: song, sourceFileName: sourceFileName(song))
    }

    private nonisolated static func completionKind(
        for metadata: MetadataService.SongMetadata,
        original song: Song,
        sourceFileName: String?
    ) -> MetadataReadCompletionKind {
        if metadata.hasEmbeddedDescriptiveMetadata { return .embeddedTags }
        if metadata.hasVerifiedSidecarMetadata || hasVerifiedSourceSidecarReference(in: song) {
            return .sidecarMetadata
        }
        let identity = resolvedIdentity(for: song, metadata: metadata, sourceFileName: sourceFileName)
        if identity.title.source == .filenameInference
            || identity.artist.source == .filenameInference {
            return .filenameInference
        }
        if metadata.hasTechnicalProperties { return .technicalProperties }
        return .verifiedNoMetadata
    }

    private nonisolated static func hasVerifiedSourceSidecarReference(in song: Song) -> Bool {
        let mediaParent = (song.filePath as NSString).deletingLastPathComponent
        return [song.coverArtFileName, song.lyricsFileName, song.mvPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { reference in
                guard !reference.isEmpty,
                      !reference.contains("://"),
                      reference.contains("/") else { return false }
                return (reference as NSString).deletingLastPathComponent == mediaParent
            }
    }

    private func restrictsToBareRows(
        _ song: Song,
        sourceIDs: Set<String>? = nil
    ) -> Bool {
        MetadataBackfillEligibilityPolicy.restrictsToBareRows(
            sourceUsesBareInventory: (sourceIDs ?? bareOnlySourceIDs()).contains(song.sourceID),
            isStreamDescriptor: song.isStreamDescriptor
        )
    }

    /// A CUE virtual track whose scanner found its own lyric file reads that
    /// file. The image's embedded (or same-name) lyrics cover the whole album,
    /// and caching them under this track's ID would shadow the track's own
    /// document — every track would start singing from the first song. Only
    /// a track without its own file keeps the old album-wide fallback.
    private nonisolated static func cachesImageLyrics(for song: Song) -> Bool {
        !(song.isCueTrack
            && CueTrackLyricsSidecarPolicy.referencesTrackDocument(
                song.lyricsFileName,
                audioPath: song.filePath
            ))
    }

    /// 扫描时已在歌旁边找到歌词文件, 就不把文件里内嵌的歌词写进缓存: 播放先读缓存,
    /// 写进去就会一直盖住那个歌词文件。
    private nonisolated static func cachesEmbeddedLyrics(for song: Song) -> Bool {
        cachesImageLyrics(for: song)
            && !EmbeddedLyricsPrecedencePolicy.referencesSourceDocument(song.lyricsFileName)
    }

    /// 内嵌歌词因为歌旁边有歌词文件而没进缓存时单独留着, 那份文件不在了再用。
    private nonisolated static func storeEmbeddedFallbackLyrics(
        from metadata: MetadataService.SongMetadata,
        for song: Song
    ) async {
        guard Self.cachesImageLyrics(for: song),
              !Self.cachesEmbeddedLyrics(for: song) else { return }
        if let lyrics = metadata.lyrics, !lyrics.isEmpty {
            await MetadataAssetStore.shared.storeEmbeddedFallbackLyrics(lyrics, forSongID: song.id)
        } else if metadata.embeddedLyricsAlternatives == nil { return }
        await MetadataAssetStore.shared.storeEmbeddedLyricsAlternatives(
            metadata.embeddedLyricsAlternatives,
            forSongID: song.id
        )
    }

    private func mergeSong(bare: Song, metadata: MetadataService.SongMetadata) -> Song {
        Self.mergeSong(
            bare: bare,
            metadata: metadata,
            restrictsToBareRows: restrictsToBareRows(bare),
            sourceFileName: sourceFileName(bare)
        )
    }

    nonisolated static func mergeSong(
        bare: Song,
        metadata: MetadataService.SongMetadata,
        restrictsToBareRows isBareOnlySource: Bool,
        sourceFileName: String?
    ) -> Song {
        let identity = resolvedIdentity(for: bare, metadata: metadata, sourceFileName: sourceFileName)
        let mergedTitle = identity.title.value ?? bare.title
        let mergedArtist = identity.artist.value ?? bare.artistName
        let mergedSourceArtistNames: [String]? = if bare.isCueTrack {
            bare.artistName != nil ? bare.sourceArtistNames : metadata.sourceArtistNames
        } else if identity.artist.source == .embedded {
            metadata.sourceArtistNames
        } else if mergedArtist == bare.artistName {
            bare.sourceArtistNames
        } else {
            nil
        }
        // 专辑名没有文件名兜底源 —— 目录名不可靠(常是 "音乐"、"新建文件夹"),
        // 拿它冒充专辑比留着乱码更糟。这里只做取舍不做替换。
        let mergedAlbum = bare.isCueTrack
            ? (bare.albumTitle ?? metadata.albumTitle)
            : MediaMetadataTextRepair.preferredAlbumTitle(
                current: bare.albumTitle, incoming: metadata.albumTitle,
                artist: bare.artistName, albumArtist: bare.albumArtistName
            )
        let mergedAlbumArtist = AlbumGroupingPolicy.resolvedAlbumArtistName(
            albumArtistName: bare.isCueTrack
                ? (bare.albumArtistName ?? metadata.albumArtist)
                : (metadata.albumArtist ?? bare.albumArtistName),
            trackArtistName: mergedArtist
        )
        let artistID = mergedArtist.map { Self.hash($0.lowercased()) }
        let albumID: String? = if let albumArtist = mergedAlbumArtist, let album = mergedAlbum {
            Self.hash("\(albumArtist.lowercased()):\(album.lowercased())")
        } else {
            nil
        }

        // Embedded assets are the first objective source. Verified sidecars
        // fill only missing embedded fields; CUE and local inventory references
        // stay authoritative because they already identify the exact sibling.
        // 封面例外: 扫描在歌旁边找到的同名图片先用。
        let coverRef = bare.isCueTrack || isBareOnlySource
            || SourceImageCoverPrecedencePolicy.isSongNamedImage(bare.coverArtFileName, songFilePath: bare.filePath)
            ? (bare.coverArtFileName ?? metadata.coverArtFileName)
            : (metadata.coverArtFileName ?? bare.coverArtFileName)
        let lyricsRef = bare.isCueTrack || isBareOnlySource
            ? (bare.lyricsFileName ?? metadata.lyricsFileName)
            : (metadata.lyricsFileName ?? bare.lyricsFileName)
        let mvRef = bare.externalMusicVideoPath ?? metadata.mvPath ?? bare.referencedMusicVideoPath
        let mergedFormat: AudioFormat = if bare.fileFormat == .wav,
                                             metadata.detectedFileSignature == .dts
                                                || metadata.detectedFileSignature == .dtsInWave {
            .dts
        } else {
            bare.fileFormat
        }

        let mergedDuration: TimeInterval = if bare.isCueTrack,
                                              let start = bare.cueStartTime {
            max(0, (bare.cueEndTime ?? metadata.duration) - start)
        } else if bare.isCueTrack {
            bare.duration
        } else {
            metadata.duration > 0 ? metadata.duration : bare.duration
        }

        let merged = Song(
            id: bare.id,
            title: mergedTitle,
            albumID: albumID,
            artistID: artistID,
            albumTitle: mergedAlbum,
            artistName: mergedArtist,
            sourceArtistNames: mergedSourceArtistNames,
            albumArtistName: mergedAlbumArtist,
            trackNumber: bare.isCueTrack ? bare.trackNumber : (metadata.trackNumber ?? bare.trackNumber),
            discNumber: metadata.discNumber ?? bare.discNumber,
            duration: mergedDuration,
            fileFormat: mergedFormat,
            filePath: bare.filePath,
            sourceID: bare.sourceID,
            fileSize: bare.fileSize,
            bitRate: metadata.bitRate ?? bare.bitRate,
            sampleRate: metadata.sampleRate ?? bare.sampleRate,
            bitDepth: metadata.bitDepth ?? bare.bitDepth,
            genre: metadata.genre ?? bare.genre,
            year: metadata.year ?? bare.year,
            lastModified: bare.lastModified,
            dateAdded: bare.dateAdded,
            serverPlayCount: bare.serverPlayCount,
            coverArtFileName: coverRef,
            artistArtworkFileName: bare.artistArtworkFileName,
            lyricsFileName: lyricsRef,
            mvPath: mvRef,
            // CUE 分轨:整轨文件的标签说的是整张,扫描时从 CUE 里读到的逐轨数值优先。
            replayGainTrackGain: bare.isCueTrack
                ? (bare.replayGainTrackGain ?? metadata.replayGainTrackGain)
                : (metadata.replayGainTrackGain ?? bare.replayGainTrackGain),
            replayGainTrackPeak: bare.isCueTrack
                ? (bare.replayGainTrackPeak ?? metadata.replayGainTrackPeak)
                : (metadata.replayGainTrackPeak ?? bare.replayGainTrackPeak),
            replayGainAlbumGain: bare.isCueTrack
                ? (bare.replayGainAlbumGain ?? metadata.replayGainAlbumGain)
                : (metadata.replayGainAlbumGain ?? bare.replayGainAlbumGain),
            replayGainAlbumPeak: bare.isCueTrack
                ? (bare.replayGainAlbumPeak ?? metadata.replayGainAlbumPeak)
                : (metadata.replayGainAlbumPeak ?? bare.replayGainAlbumPeak),
            cueSheetPath: bare.cueSheetPath,
            cueStartTime: bare.cueStartTime,
            cueEndTime: bare.cueEndTime,
            sacdTrackNumber: bare.sacdTrackNumber,
            isoAudioTrack: bare.isoAudioTrack,
            revision: bare.revision,
            titlePinyin: mergedTitle == bare.title ? bare.titlePinyin : nil,
            artistPinyin: mergedArtist == bare.artistName ? bare.artistPinyin : nil,
            albumPinyin: mergedAlbum == bare.albumTitle ? bare.albumPinyin : nil,
            lyricsText: bare.lyricsText,
            userMetadataEditedAt: bare.userMetadataEditedAt,
            audioVariants: bare.audioVariants,
            serverLibraryID: bare.serverLibraryID,
            // 读过这一遍就记下, 认不出编码也记 (存容器本身), 回填不会为它再读。
            audioCodec: ContainerAudioCodecPolicy.storedCodec(metadata.audioCodec, container: mergedFormat)
                ?? bare.audioCodec
                ?? ContainerAudioCodecPolicy.inspectedCodec(nil, container: mergedFormat),
            // 查不出也记成标称位深, 回填不会为它再读。
            effectiveBitDepth: metadata.effectiveBitDepth ?? bare.effectiveBitDepth
                ?? (mergedFormat == .flac
                    ? FLACEffectiveBitDepthParser.inspectedBitDepth(nil, declared: metadata.bitDepth ?? bare.bitDepth)
                    : nil),
            serverDateAdded: bare.serverDateAdded,
            serverAlbumDateAdded: bare.serverAlbumDateAdded,
            contentMetadata: SongContentMetadata.merging(previous: bare.contentMetadata, incoming: metadata.contentMetadata),
            isExternal: bare.isExternal,
            serverFilePath: bare.serverFilePath
        )
        let preserved = SongUserMetadataPolicy.preservingUserEdits(from: bare, in: merged)
        if bare.userMetadataEditedAt != nil,
           SongUserMetadataPolicy.editableFieldsChanged(from: merged, to: preserved) {
            plog("🔁 Backfill kept user edit for '\(preserved.title)' id=\(preserved.id.prefix(12))")
        }
        return preserved
    }

    // MARK: - Queue selection

    /// `pickNextBatch` 的完整输入。全部是值语义快照 (Song 本身 Sendable),
    /// 所以同一段筛选既能在主 actor 上跑, 也能丢进 detached task。
    struct BatchSelectionInput: Sendable {
        let songs: [Song]
        let limit: Int
        let scopedSourceID: String?
        let allowedSourceIDs: Set<String>?
        let sourceIDs: Set<String>
        let bareOnlySourceIDs: Set<String>
        var containerCodecOnlySourceIDs: Set<String> = []
        let disabledSourceIDs: Set<String>
        let manuallyReadingSongIDs: Set<String>
        let pendingFlushSongIDs: Set<String>
        let failedSongIDs: Set<String>
        let sourceIssueSongIDs: Set<String>
        let sessionGivenUpIDs: Set<String>
        let transientFailureCounts: [String: Int]
        let sourceTransientFailureCounts: [String: Int]
        let artworkGivenUpIDs: Set<String>
        let titleCheckedIDs: Set<String>
        let albumArtistCheckedIDs: Set<String>
        let albumArtistUnconfirmedIDs: Set<String>
        let artistCheckedIDs: Set<String>
        let incompleteSongIDs: Set<String>
        /// 曲库已经归到有声/播客的条目。读标签之前就知道的(m4b、「有声」目录、手动标的)
        /// 排在音乐后面读,见 `selectBatch`。
        var spokenWordSongIDs: Set<String> = []
        /// 给了就从这里按块取逐首的账,上面那几套 id 集合不用(服务自己选批时);
        /// nil 时照旧查那几套集合(测试直接拼输入)。
        var maintenance: MetadataBackfillMaintenanceStore? = nil

        /// 不看账就能定下「不选」的条件(源、手动在读、待发布);过了这一关才去取这首的账。
        func admits(_ song: Song) -> Bool {
            if let scopedSourceID, song.sourceID != scopedSourceID { return false }
            if let allowedSourceIDs, !allowedSourceIDs.contains(song.sourceID) { return false }
            return !manuallyReadingSongIDs.contains(song.id)
                && !pendingFlushSongIDs.contains(song.id)
                && !disabledSourceIDs.contains(song.sourceID)
                && sourceIDs.contains(song.sourceID)
        }

        /// 测试拼的输入:从那几套集合拼出这首的账。
        fileprivate func legacyRow(_ id: String) -> LibraryCatalogMaintenanceRow {
            var flags: MetadataBackfillMaintenanceFlags = []
            if failedSongIDs.contains(id) { flags.insert(.failed) }
            if sourceIssueSongIDs.contains(id) { flags.insert(.sourceIssue) }
            if sessionGivenUpIDs.contains(id) { flags.insert(.sessionGivenUp) }
            if artworkGivenUpIDs.contains(id) { flags.insert(.artworkGivenUp) }
            if titleCheckedIDs.contains(id) { flags.insert(.titleChecked) }
            if albumArtistCheckedIDs.contains(id) { flags.insert(.albumArtistChecked) }
            if albumArtistUnconfirmedIDs.contains(id) { flags.insert(.albumArtistUnconfirmed) }
            if artistCheckedIDs.contains(id) { flags.insert(.artistChecked) }
            if incompleteSongIDs.contains(id) { flags.insert(.incomplete) }
            return LibraryCatalogMaintenanceRow(flags: flags, retryCount: transientFailureCounts[id] ?? 0)
        }
    }

    private func makeBatchSelectionInput(
        limit: Int,
        allowedSourceIDs: Set<String>?
    ) -> BatchSelectionInput {
        let scopedSourceID: String?
        switch executionMode {
        case .userInitiated:
            scopedSourceID = userInitiatedSourceID
        case .foregroundDeviceLocal:
            scopedSourceID = automaticDeviceLocalSourceID
        case .background, .backgroundDuringPlayback:
            scopedSourceID = userInitiatedSourceID
        default:
            scopedSourceID = nil
        }
        return BatchSelectionInput(
            songs: library.isReady ? library.songs : [],
            limit: limit,
            scopedSourceID: scopedSourceID,
            allowedSourceIDs: allowedSourceIDs,
            sourceIDs: backfillableSourceIDs(),
            bareOnlySourceIDs: bareOnlySourceIDs(),
            containerCodecOnlySourceIDs: containerCodecOnlySourceIDs(),
            disabledSourceIDs: library.disabledSourceIDs,
            manuallyReadingSongIDs: manuallyReadingSongIDs,
            pendingFlushSongIDs: pendingFlushSongIDs,
            failedSongIDs: [],
            sourceIssueSongIDs: [],
            sessionGivenUpIDs: [],
            transientFailureCounts: [:],
            sourceTransientFailureCounts: sourceTransientFailureCounts,
            artworkGivenUpIDs: [],
            titleCheckedIDs: [],
            albumArtistCheckedIDs: [],
            albumArtistUnconfirmedIDs: [],
            artistCheckedIDs: [],
            incompleteSongIDs: [],
            spokenWordSongIDs: library.spokenWordSongIDs,
            maintenance: maintenance
        )
    }

    private nonisolated static func selectionPriority(_ song: Song, input: BatchSelectionInput) -> Int? {
        guard input.admits(song) else { return nil }
        return selectionPriority(song, input: input, row: input.legacyRow(song.id))
    }

    /// `song` 已经过了 `admits`。
    nonisolated static func selectionPriority(
        _ song: Song,
        input: BatchSelectionInput,
        row: LibraryCatalogMaintenanceRow
    ) -> Int? {
        // 已读完但还没发布的歌在库里仍然是裸行; 再选一次就是重复下载(`admits` 已排除)。
        guard !row.flags.contains(.failed) else { return nil }
        guard !row.flags.contains(.sourceIssue) else { return nil }
        guard !row.flags.contains(.sessionGivenUp) else { return nil }
        guard !Self.automaticRetriesExhausted(
            retryCount: row.retryCount,
            sourceID: song.sourceID,
            sourceRetryCounts: input.sourceTransientFailureCounts
        ) else { return nil }
        let reasons = Self.workReasons(
            song,
            restrictToBareRows: MetadataBackfillEligibilityPolicy.restrictsToBareRows(
                sourceUsesBareInventory: input.bareOnlySourceIDs.contains(song.sourceID),
                isStreamDescriptor: song.isStreamDescriptor
            ),
            row: row,
            containerCodecOnly: input.containerCodecOnlySourceIDs.contains(song.sourceID)
        )
        guard !reasons.isEmpty else { return nil }
        if reasons.isSubset(of: [.albumArtist, .audioCodec, .effectiveBitDepth, .contentMetadata]) { return 2 }
        return input.spokenWordSongIDs.contains(song.id) ? 1 : 0
    }

    struct BatchSelectionCursor: Sendable {
        var usesCatalog = false
        var priority = 0
        var offset = 0
        var previousSongID: String?
        var scopedSourceID: String?
        var allowedSourceIDs: Set<String>?
        var sourceIDs: Set<String> = []
        var disabledSourceIDs: Set<String> = []
        var songCount = 0
    }

    nonisolated static func selectBatch(_ input: BatchSelectionInput) -> [Song] {
        var cursor = BatchSelectionCursor()
        return selectBatch(input, cursor: &cursor)
    }

    /// Three bounded passes preserve music / spoken-word / recheck ordering.
    /// Successive batches resume at an offset instead of rescanning the completed prefix.
    nonisolated static func selectBatch(
        _ input: BatchSelectionInput, cursor: inout BatchSelectionCursor
    ) -> [Song] {
        if cursor.usesCatalog || cursor.scopedSourceID != input.scopedSourceID || cursor.allowedSourceIDs != input.allowedSourceIDs
            || cursor.sourceIDs != input.sourceIDs || cursor.disabledSourceIDs != input.disabledSourceIDs
            || cursor.songCount != input.songs.count || cursor.offset > input.songs.count
            || (cursor.offset > 0 && input.songs[cursor.offset - 1].id != cursor.previousSongID) {
            cursor = BatchSelectionCursor()
        }
        cursor.usesCatalog = false
        cursor.scopedSourceID = input.scopedSourceID
        cursor.allowedSourceIDs = input.allowedSourceIDs
        cursor.sourceIDs = input.sourceIDs
        cursor.disabledSourceIDs = input.disabledSourceIDs
        cursor.songCount = input.songs.count
        var selection: [Song] = []
        let limit = max(1, input.limit)
        selection.reserveCapacity(min(limit, input.songs.count))
        // 账从存储里取时:一块一块预取,这一次调用里算过的优先级记下来(每首一字节,调用结束就放掉),
        // 三遍(音乐 / 有声 / 只补技术信息)不重复取账。结果与逐首查集合相同。
        var priorities: [Int8] = []
        if input.maintenance != nil { priorities = [Int8](repeating: Self.unknownPriority, count: input.songs.count) }
        func priority(at offset: Int) -> Int? {
            guard let store = input.maintenance else { return selectionPriority(input.songs[offset], input: input) }
            if priorities[offset] == Self.unknownPriority {
                let end = min(input.songs.count, offset + Self.maintenanceChunkSize)
                var admitted: [Int] = []
                for index in offset..<end where priorities[index] == Self.unknownPriority {
                    if input.admits(input.songs[index]) {
                        admitted.append(index)
                    } else {
                        priorities[index] = -1
                    }
                }
                let rows = store.rows(admitted.map { input.songs[$0].id })
                for (index, row) in zip(admitted, rows) {
                    priorities[index] = selectionPriority(input.songs[index], input: input, row: row).map { Int8($0) } ?? -1
                }
            }
            let value = priorities[offset]
            return value < 0 ? nil : Int(value)
        }
        while cursor.priority < 3 {
            while cursor.offset < input.songs.count {
                if cursor.offset % 512 == 0, Task.isCancelled { return selection }
                let song = input.songs[cursor.offset]
                let songPriority = priority(at: cursor.offset)
                cursor.offset += 1
                cursor.previousSongID = song.id
                guard songPriority == cursor.priority else { continue }
                selection.append(song)
                if selection.count == limit { return selection }
            }
            cursor.priority += 1
            cursor.offset = 0
            cursor.previousSongID = nil
        }
        return selection
    }

    /// Selection and its cursor are prepared away from the UI actor. Each read rechecks the live row.
    func pickNextBatchOffMain(
        limit: Int, allowedSourceIDs: Set<String>?
    ) async -> [Song] {
        let input = makeBatchSelectionInput(limit: limit, allowedSourceIDs: allowedSourceIDs)
        let (cursor, catalog) = (batchSelectionCursor, catalogBatchSelection())
        let result = await Task.detached(priority: .utility) {
            var next = cursor
            let selection = Self.selectBatch(input, cursor: &next, catalog: catalog)
            return (selection, next)
        }.value
        guard !Task.isCancelled else { return [] }
        batchSelectionCursor = result.1
        if !result.0.isEmpty { return result.0 }
        // One fresh pass catches rows changed behind the cursor and retryable reads.
        // It also keeps the existing repeated-snapshot stall guard effective.
        let (fresh, retryCatalog) = (makeBatchSelectionInput(limit: limit, allowedSourceIDs: allowedSourceIDs), catalogBatchSelection())
        let retry = await Task.detached(priority: .utility) {
            var next = BatchSelectionCursor()
            return (Self.selectBatch(fresh, cursor: &next, catalog: retryCatalog), next)
        }.value
        batchSelectionCursor = retry.1
        return retry.0
    }

    private func isStillEligible(_ song: Song) -> Bool {
        guard !failedSongIDs.contains(song.id) else { return false }
        guard !sourceIssueSongIDs.contains(song.id) else { return false }
        guard !sessionGivenUpIDs.contains(song.id) else { return false }
        guard !Self.automaticRetriesExhausted(
            songID: song.id,
            sourceID: song.sourceID,
            retryCounts: transientFailureCounts,
            sourceRetryCounts: sourceTransientFailureCounts
        ) else { return false }
        guard isStillReadable(song) else { return false }
        // 这里和下面各处取的都是库里存着的那一行, 不是可见集里的: 扫描提交后可见集
        // 延后发布, 期间可见集还是提交前读过标签的旧行。拿它判断, 重扫刚退回裸行的
        // 歌会被当成已读完逐首跳过, 选批却按整库数组一次次选回同一批, 两轮一样就整批挂起;
        // 拿它当底稿合并再写回, 又会把扫描刚记下的大小、版本盖回旧值。
        guard let live = library.storedSong(id: song.id) else { return false }
        return self.needsBackfill(live)
    }

    private func isStillReadable(_ song: Song) -> Bool {
        guard !library.disabledSourceIDs.contains(song.sourceID) else { return false }
        guard backfillableSourceIDs().contains(song.sourceID) else { return false }
        guard let live = library.storedSong(id: song.id),
              live.sourceID == song.sourceID,
              live.filePath == song.filePath else {
            return false
        }
        if let liveRevision = live.revision, let expectedRevision = song.revision {
            guard liveRevision == expectedRevision else { return false }
        }
        if live.fileSize > 0, song.fileSize > 0 {
            guard live.fileSize == song.fileSize else { return false }
        }
        return true
    }

    /// Validate that an in-flight result still belongs to the live file. This
    /// deliberately ignores failedSongIDs: a partial result is marked failed
    /// before the coalesced flush, but its already-parsed tags must still land.
    private func backfillResultForApply(
        _ song: Song,
        backfillableSourceIDs readableSourceIDs: Set<String>? = nil
    ) -> Song? {
        guard !library.disabledSourceIDs.contains(song.sourceID) else { return nil }
        guard (readableSourceIDs ?? backfillableSourceIDs()).contains(song.sourceID) else { return nil }
        guard let live = library.storedSong(id: song.id),
              live.sourceID == song.sourceID,
              live.filePath == song.filePath else {
            return nil
        }
        if let liveRevision = live.revision, let resultRevision = song.revision {
            guard liveRevision == resultRevision else { return nil }
        }
        if live.fileSize > 0, song.fileSize > 0 {
            guard live.fileSize == song.fileSize else { return nil }
        }
        return SongUserMetadataPolicy.preservingUserEdits(from: live, in: song)
    }

    /// A song still needs backfill if it's bare (no duration), or its supported
    /// embedded-tag container is missing a cover that has not been inspected. The
    /// artwork-give-up check keeps a duration-complete song from being re-picked
    /// forever just because its file has no embedded cover.
    private func needsBackfill(_ song: Song) -> Bool {
        !workReasons(for: song).isEmpty
    }

    /// 整库逐首判断用: 源集合只取一次。`needsBackfill(_:)` 每问一首
    /// 都要把源列表筛两遍, 扫完一个上万首的源时这一下在主线程上要走好几秒(Debug)。
    /// 记账逐首查(行缓存/专用连接);整库、整源的循环改用 `forEachWithMaintenance` 按块取。
    private func makeNeedsBackfillPredicate() -> @Sendable (Song) -> Bool {
        let workReasons = makeWorkReasonsPredicate()
        return { !workReasons($0).isEmpty }
    }

    private func makeWorkReasonsPredicate() -> @Sendable (Song) -> MetadataBackfillWorkReasons {
        let reasons = makeRowWorkReasons()
        let store = maintenance
        return { song in reasons(song, store.row(song.id)) }
    }

    /// 给定这首歌的记账行算还要读什么(源集合只取一次)。
    func makeRowWorkReasons() -> @Sendable (Song, LibraryCatalogMaintenanceRow) -> MetadataBackfillWorkReasons {
        let bareOnlySourceIDs = self.bareOnlySourceIDs()
        let containerCodecOnlySourceIDs = self.containerCodecOnlySourceIDs()
        return { song, row in
            Self.workReasons(
                song,
                restrictToBareRows: MetadataBackfillEligibilityPolicy.restrictsToBareRows(
                    sourceUsesBareInventory: bareOnlySourceIDs.contains(song.sourceID),
                    isStreamDescriptor: song.isStreamDescriptor
                ),
                row: row,
                containerCodecOnly: containerCodecOnlySourceIDs.contains(song.sourceID)
            )
        }
    }

    private func workReasons(for song: Song) -> MetadataBackfillWorkReasons {
        Self.workReasons(
            song,
            restrictToBareRows: restrictsToBareRows(song),
            row: maintenance.row(song.id),
            containerCodecOnly: containerCodecOnlySourceIDs().contains(song.sourceID)
        )
    }

    private nonisolated static func workReasons(
        _ song: Song,
        restrictToBareRows: Bool,
        row: LibraryCatalogMaintenanceRow,
        containerCodecOnly: Bool
    ) -> MetadataBackfillWorkReasons {
        workReasons(
            restrictToBareRows: restrictToBareRows,
            duration: song.duration,
            format: song.fileFormat,
            hasCoverArt: !(song.coverArtFileName?.isEmpty ?? true),
            artworkGivenUp: row.flags.contains(.artworkGivenUp),
            titleChecked: row.flags.contains(.titleChecked),
            durationInspectionComplete: row.flags.contains(.incomplete),
            hasAlbumTitle: Self.hasVisibleContent(song.albumTitle),
            hasAlbumArtist: Self.hasVisibleContent(song.albumArtistName),
            albumArtistChecked: row.flags.contains(.albumArtistChecked),
            albumArtistUnconfirmed: row.flags.contains(.albumArtistUnconfirmed),
            hasArtist: Self.hasVisibleContent(song.artistName),
            artistChecked: row.flags.contains(.artistChecked),
            audioCodecUnread: Self.audioCodecUnread(song, containerCodecOnly: containerCodecOnly),
            effectiveBitDepthUnread: Self.effectiveBitDepthUnread(song),
            contentMetadataUnread: SongContentMetadata.needsInspection(song),
            containerCodecOnly: containerCodecOnly
        )
    }

    /// 整库、整源逐首判断用:先用 `include` 筛掉不用看账的歌,其余按块取记账行
    /// (`.catalog` 下每块一次批量查询,不进行缓存),`body` 返回 false 提前结束。可以在主线程外调用。
    nonisolated static func forEachWithMaintenance(
        _ songs: some Sequence<Song>,
        store: MetadataBackfillMaintenanceStore,
        where include: (Song) -> Bool = { _ in true },
        _ body: (Song, LibraryCatalogMaintenanceRow) -> Bool
    ) {
        var chunk: [Song] = []
        chunk.reserveCapacity(maintenanceChunkSize)
        func drain() -> Bool {
            defer { chunk.removeAll(keepingCapacity: true) }
            guard !chunk.isEmpty, !Task.isCancelled else { return !Task.isCancelled }
            let rows = store.rows(chunk.map(\.id))
            for (song, row) in zip(chunk, rows) where !body(song, row) { return false }
            return true
        }
        for song in songs where include(song) {
            chunk.append(song)
            if chunk.count == maintenanceChunkSize, !drain() { return }
        }
        _ = drain()
    }

    /// 一组 id 里记账满足条件的(按块取账)。
    nonisolated static func filterMaintenance(
        _ ids: Set<String>,
        store: MetadataBackfillMaintenanceStore,
        _ isIncluded: (LibraryCatalogMaintenanceRow) -> Bool
    ) -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let ordered = Array(ids)
        var result = Set<String>()
        for start in stride(from: 0, to: ordered.count, by: maintenanceChunkSize) {
            let chunk = Array(ordered[start..<min(ordered.count, start + maintenanceChunkSize)])
            for (id, row) in zip(chunk, store.rows(chunk)) where isIncluded(row) { result.insert(id) }
        }
        return result
    }

    private nonisolated static func workReasons(
        restrictToBareRows: Bool,
        duration: TimeInterval,
        format: AudioFormat,
        hasCoverArt: Bool,
        artworkGivenUp: Bool,
        titleChecked: Bool,
        durationInspectionComplete: Bool,
        hasAlbumTitle: Bool,
        hasAlbumArtist: Bool,
        albumArtistChecked: Bool,
        albumArtistUnconfirmed: Bool,
        hasArtist: Bool,
        artistChecked: Bool,
        audioCodecUnread: Bool,
        effectiveBitDepthUnread: Bool,
        contentMetadataUnread: Bool,
        containerCodecOnly: Bool
    ) -> MetadataBackfillWorkReasons {
        return MetadataBackfillEligibilityPolicy.reasons(
            duration: duration,
            format: format,
            hasCoverArt: hasCoverArt,
            artworkGivenUp: artworkGivenUp,
            titleChecked: titleChecked,
            restrictToBareRows: restrictToBareRows,
            durationInspectionComplete: durationInspectionComplete,
            hasAlbumTitle: hasAlbumTitle,
            hasAlbumArtist: hasAlbumArtist,
            albumArtistChecked: albumArtistChecked,
            albumArtistUnconfirmed: albumArtistUnconfirmed,
            hasArtist: hasArtist,
            artistChecked: artistChecked,
            audioCodecUnread: audioCodecUnread,
            effectiveBitDepthUnread: effectiveBitDepthUnread,
            contentMetadataUnread: contentMetadataUnread,
            containerCodecOnly: containerCodecOnly
        )
    }

    /// M4A 还不知道装的是 AAC 还是 ALAC。STRM 读的是外部流、独立 MV 是视频, 都不为这个去读。
    /// 服务端曲库源只为认编码才读文件, 码率已经落在 AAC 区间的不排进来(开播时照样顺手认)。
    private nonisolated static func audioCodecUnread(_ song: Song, containerCodecOnly: Bool) -> Bool {
        !song.isStreamDescriptor
            && !song.isStandaloneMusicVideo
            && ContainerAudioCodecPolicy.isUnread(format: song.fileFormat, audioCodec: song.audioCodec)
            && (!containerCodecOnly || ContainerAudioCodecPolicy.catalogBitRateWarrantsHeaderRead(
                bitRateKbps: song.bitRate,
                container: song.fileFormat
            ))
    }

    /// 标着 24 bit 的 FLAC 还没查是不是 16 bit 补零。
    private nonisolated static func effectiveBitDepthUnread(_ song: Song) -> Bool {
        !song.isStreamDescriptor
            && FLACEffectiveBitDepthParser.needsInspection(
                format: song.fileFormat,
                bitDepth: song.bitDepth,
                effectiveBitDepth: song.effectiveBitDepth
            )
    }

    /// 远端 FLAC 的实际位深。手里的字节没走到元数据块链末尾时,缺哪个块头补读那 4 个字节
    /// (大封面不用整张下载),再读一段音频帧。读不到不算这首歌失败,当作查不出。
    private nonisolated static func remoteFLACEffectiveBitDepth(
        head: Data,
        declaredBitDepth: Int,
        fileSize: Int64,
        fetch: (Int64, Int64) async throws -> Data
    ) async throws -> Int? {
        // 不把整段首段(带封面时上 MB)拷成 [UInt8], 只按需取 4 字节块头;
        // 帧扫描交给 `inspectFLACFrames`。
        var fetchedHeaders: [Int: [UInt8]] = [:]
        var audioStart: Int?
        do {
            for _ in 0..<8 where audioStart == nil {
                let located = FLACEffectiveBitDepthParser.audioOffset { offset in
                    if offset >= 0, offset + 4 <= head.count {
                        let start = head.startIndex + offset
                        return Array(head[start..<(start + 4)])
                    }
                    return fetchedHeaders[offset]
                }
                switch located {
                case .offset(let start):
                    audioStart = start
                case .needsHeader(let position):
                    guard fileSize <= 0 || Int64(position) + 4 <= fileSize else { return nil }
                    let header = try await fetch(Int64(position), 4)
                    guard header.count >= 4 else { return nil }
                    fetchedHeaders[position] = [UInt8](header.prefix(4))
                case .invalid:
                    return nil
                }
            }
            guard let audioStart else { return nil }
            var length = Int64(remoteFLACFrameInspectionByteCount)
            if fileSize > 0 { length = min(length, fileSize - Int64(audioStart)) }
            guard length > 0 else { return nil }
            if audioStart + Int(length) <= head.count {
                let start = head.startIndex + audioStart
                return await inspectFLACFrames(
                    in: head,
                    range: start..<(start + Int(length)),
                    declaredBitDepth: declaredBitDepth
                )
            }
            let frames = try await fetch(Int64(audioStart), length)
            return await inspectFLACFrames(in: frames, range: nil, declaredBitDepth: declaredBitDepth)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            plog("📥 Backfill: FLAC bit-depth probe skipped: \(error.localizedDescription)")
            return nil
        }
    }

    /// 逐字节找帧同步码、核对 CRC, 几百 KB 要走一遍(Debug 包里慢得多), 放在主线程上
    /// 补读每读到一首高位深 FLAC 就顿一下。
    @concurrent
    private nonisolated static func inspectFLACFrames(
        in data: Data,
        range: Range<Int>?,
        declaredBitDepth: Int
    ) async -> Int? {
        let frames = range.map { data.subdata(in: $0) } ?? data
        return FLACEffectiveBitDepthParser.effectiveBitDepth(
            frames: frames,
            declaredBitDepth: declaredBitDepth
        )?.effectiveBitDepth
    }

    private nonisolated static func needsEmbeddedArtworkBackfill(_ song: Song) -> Bool {
        MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(song.fileFormat)
            && (song.coverArtFileName?.isEmpty ?? true)
    }

    private nonisolated static func automaticRetriesExhausted(
        songID: String,
        sourceID: String,
        retryCounts: [String: Int],
        sourceRetryCounts: [String: Int]
    ) -> Bool {
        automaticRetriesExhausted(retryCount: retryCounts[songID] ?? 0, sourceID: sourceID, sourceRetryCounts: sourceRetryCounts)
    }

    private nonisolated static func automaticRetriesExhausted(
        songID: String,
        sourceID: String,
        retryCounts: MetadataBackfillRetryCounts,
        sourceRetryCounts: [String: Int]
    ) -> Bool {
        automaticRetriesExhausted(retryCount: retryCounts[songID] ?? 0, sourceID: sourceID, sourceRetryCounts: sourceRetryCounts)
    }

    private nonisolated static func automaticRetriesExhausted(
        retryCount: Int,
        sourceID: String,
        sourceRetryCounts: [String: Int]
    ) -> Bool {
        MetadataBackfillRetryPolicy.hasExhaustedAutomaticAttempts(retryCount)
            || MetadataBackfillRetryPolicy.hasExhaustedAutomaticAttempts(sourceRetryCounts[sourceID] ?? 0)
    }

    // MARK: - Failed-set persistence

    /// 启动时一口气装入所有持久化的 ID 集合, 让重叠的 64 字符 SHA256 `song.id`
    /// 共用同一份 `StringStorage`, 避免十万级曲库在 9 套 JSON 集合上重复分配几万份字符串。
    /// 只在账还没迁进目录时(`.memory`)装;迁移后这些文件已经删了。
    private func loadPersistedIDSetCatalogs() {
        var internPool: [String: String] = [:]
        if library.isReady {
            internPool.reserveCapacity(library.songs.count)
            for song in library.songs where song.id.utf8.count > 15 {
                internPool[song.id] = song.id
            }
        }
        func loadSet(from url: URL) -> Set<String>? {
            autoreleasepool {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      let decoded = try? JSONDecoder().decode([String].self, from: data) else { return nil }
                var result = Set<String>(minimumCapacity: decoded.count)
                for id in decoded {
                    if id.utf8.count > 15 {
                        if let shared = internPool[id] {
                            result.insert(shared)
                        } else {
                            internPool[id] = id
                            result.insert(id)
                        }
                    } else {
                        result.insert(id)
                    }
                }
                return result
            }
        }
        var legacy = MetadataBackfillMaintenanceStore.LegacyState()
        let files: [(MetadataBackfillMaintenanceFlags, URL)] = [
            (.titleChecked, titleCheckedURL), (.artistChecked, artistCheckedURL),
            (.albumArtistChecked, albumArtistCheckedURL), (.albumArtistRechecked, albumArtistRecheckedURL),
            (.artworkGivenUp, artworkGivenUpURL), (.failed, failedURL), (.incomplete, incompleteURL),
            (.sourceIssue, sourceIssueURL), (.deferredRetry, deferredRetryURL),
        ]
        for (flag, url) in files {
            if let set = loadSet(from: url) { legacy.sets[flag.rawValue] = set }
        }
        autoreleasepool {
            if let data = try? Data(contentsOf: diagnosticsURL, options: .mappedIfSafe),
               let decoded = try? JSONDecoder().decode([String: MetadataBackfillDiagnosticRecord].self, from: data) {
                legacy.diagnostics = decoded
            }
            if let data = try? Data(contentsOf: retryCountsURL, options: .mappedIfSafe),
               let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
                legacy.retryCounts = Self.sanitizedRetryCounts(decoded)
            }
        }
        maintenance.loadLegacy(legacy)
        mutateDeferredRetries { $0.formUnion(legacy.ids(.deferredRetry)) }
    }

    // MARK: - Maintenance state in the library catalog

    /// 账能用了就执行;`.catalog` 存法下等接上目录再执行(按登记先后)。
    private func whenMaintenanceStateReady(_ action: @escaping @MainActor () -> Void) {
        if maintenance.isReady {
            action()
        } else {
            maintenanceReadyActions.append(action)
        }
    }

    /// 跟着曲库目录的可读状态:第一次可读时把账接上目录(`.catalog`),或把旧 JSON 迁进去(`.memory`)。
    /// 目录被整份重建(导入、对账)时行缓存作废。
    private func observeMaintenanceCatalog() {
        guard let host = library.catalogHost else { return }
        maintenanceCatalogListener = host.revisions.addListener { [weak self] change in
            guard let self else { return false }
            if change.invalidatesEverything { self.maintenance.invalidateCache() }
            self.connectMaintenanceCatalogIfNeeded()
            return true
        }
        connectMaintenanceCatalogIfNeeded()
    }

    private func connectMaintenanceCatalogIfNeeded() {
        guard maintenanceConnectTask == nil, !maintenance.isMigrating,
              let catalog = library.catalogHost?.mirror.readableCatalog?.live else { return }
        let store = maintenance
        switch store.storage {
        case .catalog:
            guard !store.isReady else { return }
            maintenanceConnectTask = Task { @MainActor [weak self] in
                do {
                    let reader = try catalog.makeMaintenanceReader()
                    try await store.attach(catalog: catalog, reader: reader)
                } catch {
                    plog("⛔ Backfill: maintenance state could not attach to the catalog: \(error.localizedDescription)")
                }
                guard let self else { return }
                self.maintenanceConnectTask = nil
                if store.isReady { self.maintenanceStateBecameReady() }
            }
        case .memory:
            maintenanceConnectTask = Task { @MainActor [weak self] in
                // 从内存里那一份迁(它是准的;迁移期间的改动另记、迁完补写)。
                do {
                    let reader = try catalog.makeMaintenanceReader()
                    try await store.migrate(to: catalog, reader: reader)
                } catch {
                    plog("⛔ Backfill: maintenance state migration failed; keeping the JSON files: \(error.localizedDescription)")
                    self?.scheduleStatePersistence()
                }
                guard let self else { return }
                self.maintenanceConnectTask = nil
                guard store.usesCatalog else { return }
                // 正在写的那一趟 JSON 写完再删,删完之后不会再有人写这些文件(`.catalog` 下只写小文件)。
                let pendingWrite = self.statePersistenceTask
                pendingWrite?.cancel()
                await pendingWrite?.value
                if self.statePersistenceTask == pendingWrite { self.statePersistenceTask = nil }
                let urls = self.legacyMaintenanceURLs
                await Task.detached(priority: .utility) {
                    for url in urls { try? FileManager.default.removeItem(at: url) }
                }.value
                self.scheduleStatePersistence()
                // 迁移前后账是同一份,补读照常,不用重新对账。
                self.maintenanceStateBecameReady(requeue: false)
            }
        }
    }

    private func maintenanceStateBecameReady(requeue: Bool = true) {
        let actions = maintenanceReadyActions
        maintenanceReadyActions = []
        for action in actions { action() }
        refreshDetailsStatusCells()
        guard requeue else { return }
        // 接上之前看到的是空账:对账结果作废,队列重新对一次。
        completedRemainingCounts = nil
        refreshQueue(startImmediately: Self.canRunAutomaticMaintenance)
    }

    private func loadSourceRetryCounts() {
        guard let data = try? Data(contentsOf: sourceRetryCountsURL),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else { return }
        sourceTransientFailureCounts = Self.sanitizedRetryCounts(decoded)
    }

    private nonisolated static func sanitizedRetryCounts(
        _ counts: [String: Int]
    ) -> [String: Int] {
        counts.reduce(into: [:]) { result, entry in
            let (id, count) = entry
            guard !id.isEmpty, count > 0 else { return }
            result[id] = min(count, MetadataBackfillRetryPolicy.maximumAutomaticAttempts)
        }
    }

    private func saveArtworkGivenUp() {
        scheduleStatePersistence()
    }

    private func saveTitleChecked() {
        saveInspectionState()
    }

    private func saveInspectionState() {
        scheduleStatePersistence()
    }

    private func saveDeferredRetries() {
        scheduleStatePersistence()
    }

    private func saveDiagnostics() {
        scheduleStatePersistence()
    }

    private func saveRetryCounts() {
        scheduleStatePersistence()
    }

    private func clearDeferredRetries(in songs: [Song]) {
        // 补读每次发布几千首, 而等着重试的通常一首都没有: 别为空集合把整批 ID 拷一遍。
        guard !deferredRetryMembership.isEmpty else { return }
        var changed = false
        mutateDeferredRetries {
            changed = $0.subtract(songs.lazy.map(\.id))
            return changed
        }
        if changed {
            saveDeferredRetries()
        }
    }

    private func markMetadataInspected(songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        // 一笔改动里置三位、清一位(账在目录里时也只落这些行)。
        // 文件真的没有 ALBUMARTIST 时, 读完判定依旧成立。没有 rechecked 这一笔登记,
        // 同一个目录每轮对账都会被重新排队。
        maintenance.update(songIDs, .init(
            setFlags: [.titleChecked, .albumArtistChecked, .albumArtistRechecked],
            clearFlags: .albumArtistUnconfirmed
        ))
        saveInspectionState()
    }

    private func markMetadataInspected(songID: String) {
        markMetadataInspected(songIDs: [songID])
    }

    private func markArtistInspected(songID: String) {
        markArtistsInspected(songIDs: [songID])
    }

    private func markArtistsInspected(songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        artistCheckedIDs.formUnion(songIDs)
        saveInspectionState()
    }

    private func clearAutomaticRetryState(songID: String, sourceID: String) {
        sessionGivenUpIDs.remove(songID)
        sessionNetworkParkedIDs.remove(songID)
        sessionStallParkedIDs.remove(songID)
        lastProcessedSnapshotIDs.remove(songID)
        let songCountRemoved = transientFailureCounts.removeValue(forKey: songID) != nil
        let sourceCountRemoved = sourceTransientFailureCounts.removeValue(forKey: sourceID) != nil
        if songCountRemoved || sourceCountRemoved {
            saveRetryCounts()
        }
    }

    private func saveFailed() {
        scheduleStatePersistence()
    }

    private func scheduleStatePersistence(immediate: Bool = false) {
        // A busy backfill can touch several bookkeeping sets for every song.
        // Move one trailing deadline instead of cancelling and recreating a
        // MainActor task per result. The sets are copied only after the stream
        // of changes becomes quiet, preserving their copy-on-write fast path.
        let clock = ContinuousClock()
        statePersistenceDeadline = immediate
            ? clock.now
            : clock.now.advanced(by: Self.statePersistenceDebounce)
        if statePersistenceTask != nil, !immediate { return }

        let previous = statePersistenceTask
        previous?.cancel()
        statePersistenceTaskID &+= 1
        let taskID = statePersistenceTaskID
        statePersistenceTask = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, self.statePersistenceTaskID == taskID else { return }
            while !Task.isCancelled, self.statePersistenceTaskID == taskID {
                guard let deadline = self.statePersistenceDeadline else {
                    self.statePersistenceTask = nil
                    return
                }
                do {
                    try await clock.sleep(until: deadline)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.statePersistenceTaskID == taskID else { return }
                if let movedDeadline = self.statePersistenceDeadline,
                   movedDeadline > clock.now {
                    continue
                }

                // Snapshot only after the debounce. Capturing every growing set on
                // every song kept old copy-on-write buffers alive and forced the
                // next mutation to copy them, which amplified CPU, memory, and disk
                // work during large WebDAV scans.
                self.statePersistenceDeadline = nil
                // 账还在内存里(`.memory`)时照旧整套写 JSON;迁进目录后账由目录自己落库,
                // 这里只写按源的重试次数与同伴封面分组这两份小文件。
                let legacy = self.maintenance.legacySnapshot()
                let sourceRetryCounts = self.sourceTransientFailureCounts
                let peerSeedState = PeerSeedState(
                    coverGroups: self.peerCoverGroups,
                    lyricsPending: legacy.map { Array($0.ids(.peerLyricsPending)) } ?? [],
                    deferredArtwork: legacy.map { Array($0.ids(.deferredArtwork)) },
                    playbackArtwork: legacy.map { Array($0.ids(.playbackArtwork)) },
                    flacPictureHeaders: self.deferredFLACPictureHeaders
                )
                let peerSeedStateURL = self.peerSeedStateURL
                let failedURL = self.failedURL
                let incompleteURL = self.incompleteURL
                let sourceIssueURL = self.sourceIssueURL
                let artworkURL = self.artworkGivenUpURL
                let titleURL = self.titleCheckedURL
                let albumArtistURL = self.albumArtistCheckedURL
                let albumArtistRecheckURL = self.albumArtistRecheckedURL
                let artistURL = self.artistCheckedURL
                let deferredRetryURL = self.deferredRetryURL
                let diagnosticsURL = self.diagnosticsURL
                let retryCountsURL = self.retryCountsURL
                let sourceRetryCountsURL = self.sourceRetryCountsURL

                await Task.detached(priority: .utility) {
                    if let legacy {
                        Self.writeIDSet(legacy.ids(.failed), to: failedURL)
                        Self.writeIDSet(legacy.ids(.incomplete), to: incompleteURL)
                        Self.writeIDSet(legacy.ids(.sourceIssue), to: sourceIssueURL)
                        Self.writeIDSet(legacy.ids(.artworkGivenUp), to: artworkURL)
                        Self.writeIDSet(legacy.ids(.titleChecked), to: titleURL)
                        Self.writeIDSet(legacy.ids(.albumArtistChecked), to: albumArtistURL)
                        Self.writeIDSet(legacy.ids(.albumArtistRechecked), to: albumArtistRecheckURL)
                        Self.writeIDSet(legacy.ids(.artistChecked), to: artistURL)
                        Self.writeIDSet(legacy.ids(.deferredRetry), to: deferredRetryURL)
                        Self.writeDiagnostics(legacy.diagnostics, to: diagnosticsURL)
                        Self.writeRetryCounts(legacy.retryCounts, to: retryCountsURL)
                    }
                    Self.writeRetryCounts(sourceRetryCounts, to: sourceRetryCountsURL)
                    if let data = try? JSONEncoder().encode(peerSeedState) {
                        try? data.write(to: peerSeedStateURL, options: .atomic)
                    }
                }.value

                guard self.statePersistenceTaskID == taskID else { return }
                if self.statePersistenceDeadline == nil {
                    self.statePersistenceTask = nil
                    return
                }
            }
        }
    }

    private nonisolated static func writeIDSet(_ ids: Set<String>, to url: URL) {
        guard let data = try? JSONEncoder().encode(Array(ids)) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func writeRetryCounts(_ counts: [String: Int], to url: URL) {
        guard let data = try? JSONEncoder().encode(counts) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func writeDiagnostics(
        _ diagnostics: [String: MetadataBackfillDiagnosticRecord],
        to url: URL
    ) {
        guard let data = try? JSONEncoder().encode(diagnostics) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - 别的设备读好的标签

    /// 扫描或一次补齐用上了别的设备读好的行:标签当作已经检查过,封面与歌词另行安排。
    /// 在那些行写进资料库之前调用 —— 写进去之后到这里之间,补读不该把它们再派出去读。
    /// 别的设备手改的标签现在能不能套到这一行上(见 `SongTagEditStore`)。套上就打了「用户编辑」
    /// 标记,之后补读读到的标题、专辑、封面都当成手改保护起来、不再写进这一行,所以还在等读
    /// 标签的行先不套(停用的源、断网暂时搁下的行也算在等);改动里没有本机套得上的封面、这一行
    /// 又还在等读内嵌封面时也先不套。不读标签的源、读失败放弃了的行照套。
    func isReadyForSyncedTagEdit(_ song: Song, includesCover: Bool, sourceReadsTags: Bool) -> Bool {
        guard sourceReadsTags, !failedSongIDs.contains(song.id) else { return true }
        let read = (song.duration > 0 && (song.sampleRate != nil || song.bitRate != nil))
            || titleCheckedIDs.contains(song.id)
            || incompleteSongIDs.contains(song.id)
        guard read else { return false }
        guard !includesCover, song.coverArtFileName?.isEmpty ?? true else { return true }
        // 在等同组那首读封面的(别的设备读好的同一张内嵌封面)也算在等。
        if peerCoverKeyBySongID[song.id] != nil { return false }
        if Self.needsEmbeddedArtworkBackfill(song),
           !artworkGivenUpIDs.contains(song.id) {
            return false
        }
        return true
    }

    func acknowledgePeerSeedAdoptions(_ adoptions: [PeerScanSeedAdoption], refreshesCounts: Bool = true) {
        guard !adoptions.isEmpty else { return }
        let ids = Set(adoptions.map(\.songID))
        markMetadataInspected(songIDs: ids)
        markArtistsInspected(songIDs: ids)
        // 失败、读不全、文件问题、本次暂停、重试次数、诊断一笔清掉(整机采纳时是整库,不逐首先读)。
        maintenance.update(ids, .init(
            clearFlags: [.failed, .incomplete, .sourceIssue, .sessionGivenUp, .sessionNetworkParked, .sessionStallParked],
            retryCount: 0,
            note: .clear
        ))
        mutateDeferredRetries { $0.subtract(ids) }
        saveFailed()
        saveRetryCounts()
        saveDiagnostics()
        saveDeferredRetries()
        var pendingCovers = 0
        for adoption in adoptions {
            switch adoption.cover {
            case .pending(let key):
                registerPeerCoverMember(adoption.songID, key: key)
                pendingCovers += 1
            case .resolved, .unknown:
                break
            }
            if adoption.cachedLyrics,
               !MetadataAssetStore.shared.hasCachedLyricsFile(forSongID: adoption.songID) {
                peerLyricsPendingIDs.insert(adoption.songID)
            }
        }
        saveArtworkGivenUp()
        if pendingCovers > 0 { schedulePeerCoverSweep() }
        if refreshesCounts { refreshRemainingCounts(force: true) }
        plog("🧩 peer seeds adopted songs=\(ids.count) pendingCovers=\(pendingCovers) coverGroups=\(peerCoverGroups.count) lyricsOnPlay=\(peerLyricsPendingIDs.count)")
    }

    /// 别的设备的结果刚到,或者一次扫描刚结束:资料库里还没读过文件的行,文件没变的
    /// 就直接用上别的设备读好的标签。整批一次发布。
    func adoptPeerScanSeeds(lookups: [String: PeerScanSeedLookup]) async {
        guard !lookups.isEmpty else { return }
        let songs = library.songs
        let store = maintenance
        let busy = pendingFlushSongIDs
            .union(activeReadSongIDs)
            .union(manuallyReadingSongIDs)
        let assetStore = MetadataAssetStore.shared
        let bareOnly = bareOnlySourceIDs()
        let prepared: [(song: Song, adoption: PeerScanSeedAdoption)] = await Task.detached(priority: .utility) {
            var result: [(song: Song, adoption: PeerScanSeedAdoption)] = []
            Self.forEachWithMaintenance(songs, store: store, where: { song in
                lookups[song.sourceID] != nil && !busy.contains(song.id) && song.cueSheetPath == nil
            }) { song, row in
                guard let lookup = lookups[song.sourceID],
                      Self.peerSeedCanReplace(song, titleChecked: row.flags.contains(.titleChecked)),
                      let seed = lookup.seed(for: song.id),
                      PeerScanSeedPolicy.fingerprintMatches(song, seed: seed.song) else { return true }
                var adopted = PeerScanSeedPolicy.adopting(seed.song, onto: song)
                let cover: PeerScanSeedAdoption.Cover
                switch PeerScanSeedPolicy.coverDisposition(seed: seed, base: song) {
                case .sidecar:
                    cover = .resolved
                case .content(let key):
                    if let name = assetStore.linkCoverContentIfPresent(key, forSongID: song.id, origin: .embedded) {
                        adopted.coverArtFileName = name
                        cover = .resolved
                    } else {
                        cover = .pending(key)
                    }
                case .unknown:
                    cover = .unknown
                }
                // 裸行源在封面未落地时仍保留首次本机读取;不支持内嵌封面的格式
                // 也不能靠后续补读恢复。
                if cover != .resolved,
                   bareOnly.contains(song.sourceID)
                    || !MetadataBackfillEligibilityPolicy.embeddedArtworkFormats.contains(song.fileFormat) {
                    return true
                }
                result.append((adopted, PeerScanSeedAdoption(
                    songID: song.id,
                    cover: cover,
                    cachedLyrics: PeerScanSeedPolicy.hasCachedLyrics(seed.song)
                )))
                return true
            }
            return result
        }.value

        var rows: [Song] = []
        var adoptions: [PeerScanSeedAdoption] = []
        for item in prepared {
            // 准备期间资料库可能变了:文件换过、刚被读完或正在读的都跳过。
            guard let live = library.storedSong(id: item.song.id),
                  !pendingFlushSongIDs.contains(live.id),
                  !activeReadSongIDs.contains(live.id),
                  Self.peerSeedCanReplace(live, titleChecked: titleCheckedIDs.contains(live.id)),
                  PeerScanSeedPolicy.fingerprintMatches(live, seed: item.song) else { continue }
            rows.append(SongUserMetadataPolicy.preservingUserEdits(from: live, in: item.song))
            adoptions.append(item.adoption)
        }
        guard !rows.isEmpty else { return }
        acknowledgePeerSeedAdoptions(adoptions, refreshesCounts: false)
        await library.replaceSongsPreparedOffMain(rows, maintenance: .deferred)
        library.flushDeferredLibraryMaintenance()
        await sweepPeerCoverGroups()
        await refreshRemainingCountsOffMain(force: true)
        plog("🧩 peer seeds filled \(rows.count) unread rows across \(Set(rows.map(\.sourceID)).count) source(s)")
    }

    /// 本机这一行还没读过文件:扫描刚生成的裸行,或者读过时长、标题却还没按标签核对。
    private nonisolated static func peerSeedCanReplace(_ song: Song, titleChecked: Bool) -> Bool {
        song.cueSheetPath == nil
            && (song.duration <= 0 || !titleChecked)
    }

    /// 播放一首「那台设备有内嵌歌词、本机还没读」的歌时,在线歌词之前先读一次文件。
    /// 歌一开播放器已经在读的话就等它读完。
    func readPendingPeerLyrics(for song: Song) async -> [LyricLine]? {
        guard peerLyricsPendingIDs.contains(song.id) else { return nil }
        let result = await rereadTagsForPlayback(songID: song.id, expectedSourceID: song.sourceID)
        if case .alreadyReading = result {
            let deadline = Date().addingTimeInterval(Self.explicitRereadTimeout)
            while isRereadingTags(songID: song.id), Date() < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        guard !Task.isCancelled else { return nil }
        if let cached = await MetadataAssetStore.shared.cachedLyrics(forSongID: song.id) {
            return cached
        }
        return await MetadataAssetStore.shared.embeddedFallbackLyrics(forSongID: song.id)
    }

    private func registerPeerCoverMember(_ songID: String, key: String) {
        if let existingKey = peerCoverKeyBySongID[songID] {
            if existingKey == key {
                if peerCoverGroups[key]?.representative == songID {
                    reopenPeerCoverRepresentative(songID)
                }
                return
            }
            removePeerCoverMember(songID)
        }
        peerCoverKeyBySongID[songID] = key
        var group = peerCoverGroups[key] ?? PeerCoverGroup()
        if group.localContentKey == nil, group.representative == nil || group.representative == songID {
            group.representative = songID
            reopenPeerCoverRepresentative(songID)
        } else {
            group.waiting.insert(songID)
            artworkGivenUpIDs.insert(songID)
        }
        peerCoverGroups[key] = group
    }

    private func reopenPeerCoverRepresentative(_ songID: String) {
        // 其他设备确认有封面后，旧的「没读到」不能继续挡住整组唯一的读取者。
        guard artworkGivenUpIDs.remove(songID) != nil else { return }
        lastProcessedSnapshotIDs.remove(songID)
        markQueueDirty()
        saveArtworkGivenUp()
    }

    private func removePeerCoverMember(_ songID: String) {
        guard let key = peerCoverKeyBySongID.removeValue(forKey: songID),
              var group = peerCoverGroups[key] else { return }
        if group.representative == songID {
            group.representative = nil
        } else if group.waiting.remove(songID) != nil {
            artworkGivenUpIDs.remove(songID)
        }
        storePeerCoverGroup(group, key: key)
    }

    private func storePeerCoverGroup(_ group: PeerCoverGroup, key: String) {
        if group.representative == nil && group.waiting.isEmpty {
            peerCoverGroups[key] = nil
        } else {
            peerCoverGroups[key] = group
        }
    }

    /// 一首歌读完了(不论是补读、播放时读还是手动重读)。
    private func notePeerSeedRead(_ song: Song, outcome: BackfillOutcome) {
        guard !outcome.cancelled, !outcome.transientFailure else { return }
        if deferredArtworkIDs.remove(song.id) != nil {
            scheduleStatePersistence()
        }
        if peerLyricsPendingIDs.remove(song.id) != nil {
            scheduleStatePersistence()
        }
        guard let key = peerCoverKeyBySongID[song.id],
              peerCoverGroups[key]?.representative == song.id else { return }
        if outcome.song?.coverArtFileName?.isEmpty == false {
            // 补读这条路在发布时就把组员指过去了;播放时读、手动重读不走那次发布,
            // 交给稍后的对齐。
            schedulePeerCoverSweep()
        } else {
            // 代表没读出封面(文件里没有,或读不了):换组里下一首去读。
            releasePeerCoverRepresentative(song.id)
        }
    }

    /// 代表读不了(永久失败、重试用完)或读完也没封面:换组里下一首。
    private func releasePeerCoverRepresentative(_ songID: String) {
        guard let key = peerCoverKeyBySongID[songID],
              var group = peerCoverGroups[key],
              group.representative == songID else { return }
        peerCoverKeyBySongID[songID] = nil
        group.representative = nil
        promotePeerCoverRepresentative(in: &group)
        storePeerCoverGroup(group, key: key)
        saveArtworkGivenUp()
    }

    /// 这首歌在本机已经读不成了:读不出、文件读不到、自动重试用完。
    private func peerCoverRepresentativeIsStuck(_ song: Song) -> Bool {
        failedSongIDs.contains(song.id)
            || sourceIssueSongIDs.contains(song.id)
            || Self.automaticRetriesExhausted(
                songID: song.id,
                sourceID: song.sourceID,
                retryCounts: transientFailureCounts,
                sourceRetryCounts: sourceTransientFailureCounts
            )
    }

    /// 从等着的歌里挑一首还在资料库里的当代表,放它去读封面。
    private func promotePeerCoverRepresentative(in group: inout PeerCoverGroup) {
        guard group.localContentKey == nil else { return }
        let candidates = group.waiting.filter { library.storedSong(id: $0) != nil }
        guard let next = candidates.min() ?? group.waiting.min() else { return }
        group.waiting.remove(next)
        group.representative = next
        artworkGivenUpIDs.remove(next)
    }

    /// 这一批发布里有组代表带着封面:把同组等着的歌指到同一份内容,返回要一起发布的行。
    private func peerCoverMemberRows(resolvedBy resolved: [Song]) -> [Song] {
        guard !peerCoverGroups.isEmpty else { return [] }
        var rows: [Song] = []
        for song in resolved {
            guard let key = peerCoverKeyBySongID[song.id],
                  var group = peerCoverGroups[key],
                  group.representative == song.id,
                  let cover = song.coverArtFileName, !cover.isEmpty,
                  let contentKey = Self.localCoverContentKey(named: cover) else { continue }
            peerCoverKeyBySongID[song.id] = nil
            group.representative = nil
            group.localContentKey = contentKey
            rows.append(contentsOf: linkWaitingPeerCoverMembers(&group, contentKey: contentKey))
            storePeerCoverGroup(group, key: key)
        }
        if !rows.isEmpty { saveArtworkGivenUp() }
        return rows
    }

    /// 等着的歌里已经在资料库、还没有封面的,指到 `contentKey`。还没进库的留着等下一次。
    private func linkWaitingPeerCoverMembers(_ group: inout PeerCoverGroup, contentKey: String) -> [Song] {
        var rows: [Song] = []
        for id in group.waiting {
            guard var row = library.storedSong(id: id) else { continue }
            group.waiting.remove(id)
            peerCoverKeyBySongID[id] = nil
            artworkGivenUpIDs.remove(id)
            guard row.coverArtFileName?.isEmpty ?? true,
                  let name = MetadataAssetStore.shared.linkCoverContentIfPresent(contentKey, forSongID: id, origin: .embedded) else {
                continue
            }
            row.coverArtFileName = name
            rows.append(row)
        }
        return rows
    }

    private nonisolated static func localCoverContentKey(named fileName: String) -> String? {
        guard let identity = MetadataAssetStore.shared.coverContentIdentifier(named: fileName),
              identity.hasPrefix("sha256:") else { return nil }
        let key = String(identity.dropFirst("sha256:".count))
        return PeerScanSeedPolicy.isContentKey(key) ? key : nil
    }

    /// 把各组对齐到资料库现状:代表已经有封面就让全组指过去;代表不在了就换一首;
    /// 已经解决的组等后进库的组员。补读一轮收尾、一次补齐之后跑。
    private func sweepPeerCoverGroups() async {
        guard !peerCoverGroups.isEmpty else { return }
        var rows: [Song] = []
        for key in Array(peerCoverGroups.keys) {
            guard var group = peerCoverGroups[key] else { continue }
            if group.localContentKey == nil, let representative = group.representative {
                if let row = library.storedSong(id: representative) {
                    if let cover = row.coverArtFileName, !cover.isEmpty,
                       let contentKey = Self.localCoverContentKey(named: cover) {
                        peerCoverKeyBySongID[representative] = nil
                        group.representative = nil
                        group.localContentKey = contentKey
                    } else if peerCoverRepresentativeIsStuck(row) {
                        peerCoverKeyBySongID[representative] = nil
                        group.representative = nil
                    }
                } else if group.waiting.contains(where: { library.storedSong(id: $0) != nil }) {
                    peerCoverKeyBySongID[representative] = nil
                    group.representative = nil
                }
            }
            if let contentKey = group.localContentKey {
                rows.append(contentsOf: linkWaitingPeerCoverMembers(&group, contentKey: contentKey))
            } else if group.representative == nil {
                promotePeerCoverRepresentative(in: &group)
            }
            storePeerCoverGroup(group, key: key)
        }
        saveArtworkGivenUp()
        let changed = rows.filter { library.storedSong(id: $0.id) != $0 }
        guard !changed.isEmpty else { return }
        await library.replaceSongsPreparedOffMain(changed, maintenance: .deferred)
        library.flushDeferredLibraryMaintenance()
        plog("🧩 peer seeds linked \(changed.count) covers from their group's first read")
    }

    /// 扫描交来的行要等它自己提交进资料库;安静 20 秒后再对齐一次各组。扫描结束时
    /// AppServices 也会叫一次。
    func schedulePeerCoverSweep() {
        peerCoverSweepTask?.cancel()
        peerCoverSweepTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            await self?.sweepPeerCoverGroups()
        }
    }

    private func forgetPeerSeedState(for ids: Set<String>) {
        deferredArtworkIDs.subtract(ids)
        playbackArtworkIDs.subtract(ids)
        for id in ids { deferredFLACPictureHeaders[id] = nil }
        displayArtworkAttemptedIDs.subtract(ids)
        artworkAwaitingCacheIDs.subtract(ids)
        peerLyricsPendingIDs.subtract(ids)
        for id in ids where peerCoverKeyBySongID[id] != nil {
            removePeerCoverMember(id)
        }
    }

    private func loadPeerSeedState() {
        guard let data = try? Data(contentsOf: peerSeedStateURL),
              let state = try? JSONDecoder().decode(PeerSeedState.self, from: data) else { return }
        peerCoverGroups = state.coverGroups
        // 账迁进目录后这三份清单存在 `songMaintenance` 的位里,文件里留空;还有的(迁移前写的)并进去。
        let playback = Set(state.playbackArtwork ?? [])
        let deferred = Set(state.deferredArtwork ?? []).subtracting(playback)
        if !state.lyricsPending.isEmpty { peerLyricsPendingIDs.formUnion(state.lyricsPending) }
        if !deferred.isEmpty { deferredArtworkIDs.formUnion(deferred) }
        if !playback.isEmpty {
            deferredArtworkIDs.subtract(playback)
            playbackArtworkIDs.formUnion(playback)
        }
        if !deferred.isEmpty || !playback.isEmpty { artworkGivenUpIDs.formUnion(deferred.union(playback)) }
        deferredFLACPictureHeaders = (state.flacPictureHeaders ?? [:]).filter { playbackArtworkIDs.contains($0.key) }
        for (key, group) in state.coverGroups {
            if let representative = group.representative {
                peerCoverKeyBySongID[representative] = key
                if group.localContentKey == nil {
                    reopenPeerCoverRepresentative(representative)
                }
            }
            for id in group.waiting { peerCoverKeyBySongID[id] = key }
        }
    }

    private nonisolated static func hash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension MetadataBackfillService {
    /// 起补读的路上用的剩余数,不在主线程上算(整库折一遍:设备上 5.5 万首时每回到前台主线程卡 0.3–0.6 s,
    /// 45 万首时是好几秒)。节流期内不必重算,或者上一次算好的正对得上此刻的输入(套用它)时返回 nil,调用方
    /// 照旧往下走;否则在后台执行器上对一次账,返回那个任务,对完再调 `then`(第二个参数:这一轮的数字落没落地;
    /// 任务被取消就不调)。数字落地之前界面照旧显示上一次的。准备中的库、还没接上的账照旧不对账(返回 nil,调用方自己有守卫)。
    fileprivate func countRemainingRowsOffTheMainActorIfNeeded(
        force: Bool, then: @escaping @MainActor (MetadataBackfillService, RemainingCountLanding) -> Void
    ) -> Task<Void, Never>? {
        guard libraryAnswersForBackfill, maintenance.isReady else { return nil }
        let now = Date()
        guard force || now.timeIntervalSince(lastRemainingCountRefreshAt) >= remainingCountRefreshInterval else { return nil }
        if applyCachedRemainingCountsIfCurrent(now: now) { return nil }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let landing = await self.refreshRemainingCountsOffMain(force: true)
            guard !Task.isCancelled else { return }
            then(self, landing)
        }
    }

    /// 一次后台对账的结果:数字落没落地;数出来了的话,那份快照里还剩几首(没落地时只拿来判断有没有活儿)。
    struct RemainingCountLanding {
        let applied: Bool
        let remainingInSnapshot: Int?

        static let notCounted = RemainingCountLanding(applied: false, remainingInSnapshot: nil)
    }

    /// 上一次算好的剩余数正对得上此刻的输入时套用它(不重算),返回 true。
    #if DEBUG
    /// 测试:起补读、数完剩余数之后套用现成结果的那一步。
    func applyCachedRemainingCountsForTesting() -> Bool { applyCachedRemainingCountsIfCurrent() }

    /// 测试:把这些歌记成确认失败(同读的时候出错那样)。
    func markFailedForTesting(_ songIDs: [String]) { failedSongIDs.formUnion(songIDs) }

    /// 测试:这首歌此刻记着确认失败。
    func isMarkedFailedForTesting(_ songID: String) -> Bool { failedSongIDs.contains(songID) }
    #endif

    fileprivate func applyCachedRemainingCountsIfCurrent(now: Date = Date()) -> Bool {
        // 歌曲模型不在内存里(放掉了,或这次启动没装):输入里的歌曲表是空的,拿它比不出「此刻」,也不读它;
        // 队列状态原样留着(同 `refreshRemainingCounts` 的守卫),模型回来之后的对账再算。
        guard libraryAnswersForBackfill else { return false }
        let state = RemainingCountsState(
            input: makeRemainingCountsInput(),
            songGeneration: libraryRowsGeneration,
            maintenanceRevision: maintenance.revision
        )
        guard let cached = completedRemainingCounts, cached.0 == state, library.isReady || !cached.1.catalogUnanswered else { return false }
        lastRemainingCountRefreshAt = now
        remainingCountComputationGeneration &+= 1
        applyRemainingCounts(cached.1)
        return true
    }

    /// 回到前台、删掉音乐源之后接着上次的前台意图(用户点开的单源读取、扫描后的前台续读)要看各源还剩几首。
    /// 有这样的意图时先把剩余数对到此刻(在后台执行器上),对完再调 `body` —— 那时已经不在前台(`foregroundIsActive`)
    /// 就不调;没有意图、或者剩余数已经是此刻的,当场调。`body` 里的 `resumeUserInitiatedIfNeeded` / `resumeAutomaticForegroundIfNeeded` 只读算好的数。
    /// 要先数时返回数的那个任务(它结束时决定已作完或已作废),当场调了就返回 nil。
    @discardableResult
    func whenRemainingCountsAreCurrentForForegroundIntent(_ body: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        let hasIntent = userInitiatedSourceID != nil
            || automaticDeviceLocalSourceID != nil
            || !automaticForegroundSourceIDs.isEmpty
        if hasIntent, let counting = countRemainingRowsOffTheMainActorIfNeeded(force: true, then: { service, _ in
            // 数完时可能已经离开了前台(5.5 万首数一次约一秒,45 万首好几秒):这个前台的决定就作废,
            // 后台那一路已经定了自己的档位。
            guard service.foregroundIsActive() else {
                plog("📥 Backfill: foreground intent decision dropped; the scene left the foreground while counting")
                return
            }
            body()
        }) {
            return counting
        }
        body()
        return nil
    }
}
