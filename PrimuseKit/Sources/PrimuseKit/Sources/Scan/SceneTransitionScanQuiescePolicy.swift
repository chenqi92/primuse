import Foundation

/// SwiftUI 的 `ScenePhase` 在 PrimuseKit 里的纯值镜像。Kit 不链接 SwiftUI,
/// 所以场景相关的判定策略用这个枚举表达。
public enum ScenePhaseKind: Sendable, Equatable {
    case active
    case inactive
    case background
}

/// 场景切换时扫描的静默策略。
///
/// 控制中心、通知中心、来电横幅、Face ID 弹窗和多任务界面都只让场景停在
/// `.inactive`, 进程照常在跑; iOS 挂起之前一定先发 `.background`。所以只有
/// `.background` 才决定扫描的去留。以前 `.inactive` 超过 0.6 秒就取消, 瞄一眼
/// 控制中心就让不能续扫的整库扫描从头再来, 每次还要重新整源读一遍起步索引。
public enum SceneTransitionScanQuiescePolicy {
    public enum CancelDisposition: Sendable, Equatable {
        /// 扫描原样继续。
        case skip
        /// 现在取消, 检查点当场落盘。
        case cancelNow
        /// 离开前台时 App 自己在放歌: 后台音频让进程一直活着, 扫描改用后台播放的
        /// 节奏接着跑。取消再续扫要把预检、登录、整源起步索引重来一遍, 只换来发热。
        case keepRunningForPlayback
        /// 不放歌: 靠扫描自己的后台断言再跑这么久; 很快回到前台就不打断,
        /// 到点仍在后台才取消, 并留出落检查点的时间。
        case cancelAfterGrace(TimeInterval)
    }

    /// 不放歌时进后台还让扫描接着跑的最长时间。
    public static let maximumBackgroundGrace: TimeInterval = 20

    /// 宽限到点取消时留给检查点落盘、任务收尾的后台时间。
    public static let checkpointWriteReserve: TimeInterval = 10

    /// 后台音频让 `UIApplication.backgroundTimeRemaining` 返回
    /// `.greatestFiniteMagnitude`。任何大得离谱的剩余时间都按"窗口无限"处理。
    public static let unboundedBackgroundWindow: TimeInterval = 3600

    /// 续扫在真正读目录之前的固定开销 (登录、诊断、检查点回灌)。窗口连这段
    /// 都装不下时, 恢复出来的只有开销, 没有进度。
    public static let estimatedPreflightSeconds: TimeInterval = 10

    /// - Parameters:
    ///   - phase: 刚到达的场景相位。
    ///   - isBackgroundPlaybackActive: 这一刻 App 自己是否在放歌。
    ///   - backgroundSecondsRemaining: `UIApplication.backgroundTimeRemaining`。
    public static func disposition(
        for phase: ScenePhaseKind,
        isBackgroundPlaybackActive: Bool,
        backgroundSecondsRemaining: TimeInterval
    ) -> CancelDisposition {
        switch phase {
        case .active, .inactive:
            return .skip
        case .background:
            if isBackgroundPlaybackActive { return .keepRunningForPlayback }
            let grace = backgroundGrace(secondsRemaining: backgroundSecondsRemaining)
            return grace > 0 ? .cancelAfterGrace(grace) : .cancelNow
        }
    }

    /// 后台剩余时间里能让扫描接着跑多久: 扣掉落检查点的余量, 最多
    /// `maximumBackgroundGrace`。剩余时间读不出有限值时按最长算 —— 真到了期限,
    /// 扫描自己的后台断言到期回调照样落检查点并取消。
    public static func backgroundGrace(secondsRemaining: TimeInterval) -> TimeInterval {
        guard secondsRemaining.isFinite, secondsRemaining < unboundedBackgroundWindow else {
            return maximumBackgroundGrace
        }
        return max(0, min(maximumBackgroundGrace, secondsRemaining - checkpointWriteReserve))
    }

    /// 后台窗口够不够把续扫跑出进度。
    ///
    /// 有后台音频时进程本来就活着, 窗口是无限的, 照常续扫 (#99: 后台播放不能
    /// 反过来把扫描停掉)。没有音频时窗口是有限的几十秒: 窗口连预检都装不下、
    /// 而且已经排好了 BGProcessing 唤醒, 就把这轮让给那次唤醒; 没有排上唤醒
    /// 则宁可在窄窗口里跑一段, 绝不把活儿彻底搁下。
    public static func shouldResumeInFiniteBackgroundWindow(
        secondsRemaining: TimeInterval,
        estimatedPreflightSeconds: TimeInterval = estimatedPreflightSeconds,
        isBackgroundPlaybackActive: Bool,
        hasScheduledProcessingWake: Bool
    ) -> Bool {
        if isBackgroundPlaybackActive { return true }
        guard secondsRemaining.isFinite,
              secondsRemaining < unboundedBackgroundWindow else { return true }
        guard hasScheduledProcessingWake else { return true }
        return secondsRemaining > max(0, estimatedPreflightSeconds)
    }
}

/// 一次用户发起的扫描要不要向系统申请 continued processing 时间 (iOS 26+)。
///
/// 除了后台音频, iOS 没有别的办法让一次长任务在用户离开 app 之后继续跑:
/// `beginBackgroundTask` 只有 ~30 秒, BGProcessing 的唤醒时机由系统决定。
/// 标签读取已经走这条路, 所以它在后台能接着读; 扫描没有, 用户一离开 app
/// 扫描就停在检查点上, 回来还得再点一次「继续扫描」(#99)。
public enum ScanContinuedProcessingPolicy {
    public enum Disposition: Sendable, Equatable {
        /// 申请一次新的系统任务。
        case submit
        /// 已经有一个仍在授权期内的会话, 沿用它。
        case keepExisting
        /// 不申请。
        case skip
    }

    /// - Parameters:
    ///   - isForegroundOnlySource: 这个源的扫描按策略只在前台跑 (百度网盘的
    ///     快照遍历), 不该被放到后台继续。
    ///   - hasUserInitiatedIntent: 这个源没扫完的这一轮来自用户的前台操作,
    ///     随检查点存盘 (`ScanCheckpoint.isUserInitiated`)。
    public static func requestDisposition(
        context: BaiduSnapshotExecutionContext,
        isForegroundOnlySource: Bool,
        isApplicationActive: Bool,
        hasUserInitiatedIntent: Bool,
        hasExistingSession: Bool
    ) -> Disposition {
        // 系统只接受前台、由用户动作触发的申请。
        guard isApplicationActive, !isForegroundOnlySource else { return .skip }
        switch context {
        case .userInitiatedForeground:
            break
        case .foregroundResume:
            // 会话被系统收回、进程被系统收走之后用户回到前台: 用户点的那次还没
            // 扫完, 再续一次。自动扫描没有这份意图, 不会弹出系统任务卡片。
            guard hasUserInitiatedIntent else { return .skip }
        case .background:
            return .skip
        }
        return hasExistingSession ? .keepExisting : .submit
    }

    public enum Interruption: Sendable {
        /// 包括用户在系统任务卡片上点取消；系统不提供更细的原因。
        case systemExpiration
        case stalled

        public func pausesScan(
            isApplicationActive: Bool,
            isBackgroundPlaybackActive: Bool = false
        ) -> Bool {
            switch self {
            case .systemExpiration: true
            case .stalled: !isApplicationActive && !isBackgroundPlaybackActive
            }
        }
    }

    /// 系统任务卡片上的进度。连接器扫描要走完整棵树才知道总数, 在那之前
    /// `totalCount` 是 0 —— 这时交出一个不确定进度, 而不是一条永远贴着满格
    /// 的进度条。
    public static func progressUnits(
        scannedCount: Int,
        totalCount: Int
    ) -> (completed: Int64, total: Int64) {
        guard totalCount > 0 else { return (0, 0) }
        return (Int64(min(max(0, scannedCount), totalCount)), Int64(totalCount))
    }

    /// 一步要等服务器的活(取一页目录、读起步索引、列整库专辑)还没回来时,隔这么久给系统任务记一格「还在干活」。
    /// 系统约 30 秒看不到进度就把任务判成停滞收回,扫描自己的看门狗是 20 秒;几十万首的服务器翻到后面一页要等几十秒。
    public static let inFlightHeartbeatInterval: TimeInterval = 8
    /// 同一步最多这样记多久:比一次请求的超时长一点。服务器一直不答,这一步超时报错,任务照常停下。
    public static let maximumInFlightHeartbeat: TimeInterval = 120

    /// 这一步已经等了 `elapsed` 秒,还要不要再记一格。
    public static func continuesInFlightHeartbeat(elapsed: TimeInterval) -> Bool {
        elapsed.isFinite && elapsed < maximumInFlightHeartbeat
    }

    /// 交给系统任务的完成量与总量:歌曲进度,加上补充步骤(专辑资料分页、收尾)的格数;总数已知时再加上「还在干活」的格数。
    /// 总数未知时不加后者,免得一直在等服务器的扫描把不确定的进度显示成满格。
    public static func reportedUnits(
        scannedCount: Int,
        totalCount: Int,
        auxiliaryCount: Int,
        livenessTicks: Int,
        pagedComparisonCount: Int? = nil
    ) -> (completed: Int64, total: Int64) {
        let units = progressUnits(scannedCount: scannedCount, totalCount: totalCount)
        let extra = Int64(max(0, auxiliaryCount)) + (units.total > 0 ? Int64(max(0, livenessTicks)) : 0)
        // 分页源每首歌要读取、再和本地曲库比对一次。最后还要提交索引和同步状态。
        // 读到末页就交出 100% 的话，之后即使在持续写入，系统也看不到进展。
        if let pagedComparisonCount {
            guard totalCount > 0 else { return (0, 0) }
            let rows = min(units.total, Int64(SubsonicCatalogPagingPolicy.maximumSongCount))
            let read = min(units.completed, rows)
            let compared = min(read, Int64(max(0, pagedComparisonCount)))
            return (read + compared + extra, rows * 2 + extra + 1)
        }
        return (units.completed + extra, units.total + extra)
    }

    /// 卡片副标题。总数未知时只报已扫描的数量。
    public static func progressSubtitle(
        sourceName: String,
        scannedCount: Int,
        totalCount: Int
    ) -> String {
        let scanned = max(0, scannedCount)
        let counts = totalCount > 0
            ? "\(min(scanned, totalCount)) / \(totalCount)"
            : "\(scanned)"
        guard !sourceName.isEmpty else { return counts }
        return "\(sourceName) · \(counts)"
    }
}

/// 退到后台时要不要把能随时重建的派生数据放掉(整库查找表、搜索投影、已解码的封面、
/// 播放页背景位图……)。
///
/// 挂起的进程按占用大小排队被系统回收: 几十万首的曲库挂起时还占着一点几 GB, 总是最先被
/// 清掉的那一个, 用户回来看到的就是冷启动。这些数据回到前台按需重建; 只有后台还在继续干活、
/// 马上又要用到它们的时候不放 —— 放歌、扫描、导入、设备间传输、离线下载、卡拉OK分离,
/// 还有车机上正开着 App(手机这边在后台, 车机列表照样在读曲库)。
public enum BackgroundMemoryTrimPolicy {
    public struct Activity: Sendable, Equatable {
        public var isPlaybackActive: Bool
        public var isScanning: Bool
        public var isImporting: Bool
        public var isTransferring: Bool
        public var isDownloadingForOffline: Bool
        public var isSeparatingKaraoke: Bool
        public var isCarPlayActive: Bool

        public init(
            isPlaybackActive: Bool = false,
            isScanning: Bool = false,
            isImporting: Bool = false,
            isTransferring: Bool = false,
            isDownloadingForOffline: Bool = false,
            isSeparatingKaraoke: Bool = false,
            isCarPlayActive: Bool = false
        ) {
            self.isPlaybackActive = isPlaybackActive
            self.isScanning = isScanning
            self.isImporting = isImporting
            self.isTransferring = isTransferring
            self.isDownloadingForOffline = isDownloadingForOffline
            self.isSeparatingKaraoke = isSeparatingKaraoke
            self.isCarPlayActive = isCarPlayActive
        }

        /// 后台还有活儿要接着干。
        public var keepsWorkingInBackground: Bool {
            isPlaybackActive || isScanning || isImporting || isTransferring
                || isDownloadingForOffline || isSeparatingKaraoke || isCarPlayActive
        }
    }

    /// 进后台之后等多久再放: 场景切换(系统截快照、最后一帧)先做完。放的那一刻再按当时的
    /// 相位和活动重新判断一次, 这段时间里回到前台或者开始放歌都不放。
    public static let settleDelay: TimeInterval = 1

    public static func shouldTrim(phase: ScenePhaseKind, activity: Activity) -> Bool {
        phase == .background && !activity.keepsWorkingInBackground
    }
}

/// 退到后台之后什么时候把整个歌曲模型(整库的歌曲与专辑、艺人那一层)从内存里放掉,App 这一层的条件
/// (P3 设计 15b 第 7 条)。曲库自己的条件(占用、写入链、目录跟上没有……)由曲库在放的那一刻判。
///
/// 在后台、场景收尾那一批活已经排上并做完、后台没有要接着用曲库的活儿时才放。放歌另算:每首歌都要的那些
/// 读者改成读目录之前,放歌也拦着(`playbackBlocksRelease`,过渡期的开关);关掉这个开关就是在找还剩谁。
public enum SongModelReleasePolicy {
    public struct Inputs: Sendable, Equatable {
        public var residencyEnabled: Bool
        /// iOS:场景在后台;macOS:隐藏或失焦。
        public var isInBackground: Bool
        /// 场景收尾的那一批活(恢复扫描、补全、搜索索引……)排上之后过了等待时间,或者是内存告警(不等)。
        public var sceneSettleFinished: Bool
        public var activity: BackgroundMemoryTrimPolicy.Activity
        public var playbackBlocksRelease: Bool

        public init(
            residencyEnabled: Bool,
            isInBackground: Bool,
            sceneSettleFinished: Bool,
            activity: BackgroundMemoryTrimPolicy.Activity,
            playbackBlocksRelease: Bool
        ) {
            self.residencyEnabled = residencyEnabled
            self.isInBackground = isInBackground
            self.sceneSettleFinished = sceneSettleFinished
            self.activity = activity
            self.playbackBlocksRelease = playbackBlocksRelease
        }
    }

    /// iOS 进后台之后多久试第一次:场景收尾那一批活在 2 秒时排上,再给它们一点时间拿到占用。
    /// 没有放歌时后台只有几十秒,放掉要在挂起之前做完。
    public static let backgroundDelay: TimeInterval = 4

    /// 现在不能放的第一条理由;nil = 可以放。
    public static func refusal(_ inputs: Inputs) -> String? {
        guard inputs.residencyEnabled else { return "residency is off" }
        guard inputs.isInBackground else { return "not in the background" }
        guard inputs.sceneSettleFinished else { return "scene settle not finished" }
        let activity = inputs.activity
        if activity.isPlaybackActive, inputs.playbackBlocksRelease { return "playback" }
        if activity.isScanning { return "scanning" }
        if activity.isImporting { return "importing" }
        if activity.isTransferring { return "transferring" }
        if activity.isDownloadingForOffline { return "offline download" }
        if activity.isSeparatingKaraoke { return "karaoke separation" }
        if activity.isCarPlayActive { return "CarPlay" }
        return nil
    }
}

/// 在后台放掉歌曲模型之后醒着多久,等 libmalloc 把放掉的空页还给系统(P3 19d)。它自己延迟着还、要醒着的时间:
/// 设备上放掉之后约 20 秒;醒着的时间不够就挂起时,进程比还完时多出约 30 MiB。
///
/// 至少醒 `minimumAwake`(放掉之后头几秒往往还没开始还);之后连续两次采样都没再少 `settledDropBytes` 就算还完了;
/// 最多 `maximumAwake`;系统给的后台时间剩不到 `backgroundTimeMargin` 就不再醒着(留给收尾,不拖系统要的挂起)。
public enum FreedPageReturnPolicy {
    public static let minimumAwake: TimeInterval = 8
    public static let maximumAwake: TimeInterval = 20
    public static let sampleInterval: TimeInterval = 2
    public static let settledDropBytes: UInt64 = 1 << 20
    public static let backgroundTimeMargin: TimeInterval = 5

    /// 还要不要接着醒着。`drops`:按时间先后,每次采样比上一次少了多少字节(多了记 0)。
    public static func keepsAwake(elapsed: TimeInterval, drops: [UInt64], backgroundTimeRemaining: TimeInterval) -> Bool {
        guard elapsed < maximumAwake, backgroundTimeRemaining > backgroundTimeMargin else { return false }
        guard elapsed >= minimumAwake, drops.count >= 2 else { return true }
        return drops.suffix(2).contains { $0 >= settledDropBytes }
    }
}

/// 已解码图片缓存的上限,按前后台换。
///
/// 前台是各个缓存原来的上限。退到后台时不论还在不在放歌、扫描都清空、上限压低:后台用得到的图
/// 只有正在播放那首的系统封面(锁屏、控制中心、蓝牙车机读播放器自己留着的那一两张,不在这里)
/// 和车机开着时车机要的封面。原来后台放歌时这些缓存整份留着(封面 64 + 图片 50 + 播放页背景 96 +
/// 动态封面 48 + 刮削 32 MB),挂起的进程大一圈,更容易先被系统回收。回到前台恢复上限,
/// 看得见的封面按需重新解码。
public enum DecodedImageCacheBudget {
    public enum Cache: CaseIterable, Sendable {
        /// 封面视图已解码的位图(车机、系统「正在播放」、小组件解析封面也经过它)。
        case artworkViews
        /// `ImageCache` 的内存层。
        case imageCache
        /// 播放页背景位图。
        case playerBackdrop
        /// 动态封面解出来的帧。
        case animatedArtwork
        /// 刮削候选封面的原图数据。
        case scrapeReview
    }

    private static let mebibyte = 1_024 * 1_024

    public static func foregroundLimit(for cache: Cache, isTV: Bool = false) -> Int {
        switch cache {
        case .artworkViews: 128 * mebibyte
        case .imageCache: 80 * mebibyte
        case .playerBackdrop: (isTV ? 32 : 96) * mebibyte
        case .animatedArtwork: 48 * mebibyte
        case .scrapeReview: 32 * mebibyte
        }
    }

    /// 后台的上限。车机开着时封面视图那一层留大一些:车机列表与车机「正在播放」也从它解析封面。
    public static func backgroundLimit(for cache: Cache, carPlayActive: Bool) -> Int {
        switch cache {
        case .artworkViews: (carPlayActive ? 8 : 2) * mebibyte
        case .imageCache, .playerBackdrop, .animatedArtwork, .scrapeReview: 1 * mebibyte
        }
    }

    public static func limit(for cache: Cache, inBackground: Bool, carPlayActive: Bool, isTV: Bool = false) -> Int {
        inBackground ? backgroundLimit(for: cache, carPlayActive: carPlayActive) : foregroundLimit(for: cache, isTV: isTV)
    }

    /// 车机自己的缩略图与占位图缓存:车机开着时照原样留着,没开时后台用不上,清空。
    public static func keepsCarPlayCaches(inBackground: Bool, carPlayActive: Bool) -> Bool {
        !inBackground || carPlayActive
    }

    /// 后台各缓存上限之和。
    public static func backgroundTotal(carPlayActive: Bool) -> Int {
        Cache.allCases.reduce(0) { $0 + backgroundLimit(for: $1, carPlayActive: carPlayActive) }
    }
}
