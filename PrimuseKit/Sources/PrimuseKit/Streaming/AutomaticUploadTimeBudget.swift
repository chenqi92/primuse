import Foundation

/// 自动整库上传在后台时间里还做不做下一段(DL7、DL8)。
///
/// 真机第 8 轮(5.5 万首,49 MB):每一次都在整理里被系统收回时间,做了的全扔掉,进程白醒 27 秒。现在每存下一段就问一次:
/// 下一段按本机上次量到的耗时,在剩下的时间里做不做得完?做不完就当场把时间还给系统(记一行),不陪着一段注定做不完的活
/// 醒着。没量过的那一段试一次(量到之后下次就知道了);整理可以一页一页停下(检查点),所以只问「下一页加上存检查点」放不放得下。
/// 不知道剩多少时间(前台、macOS、系统空闲处理任务)时一路做完,与以前相同。
public enum AutomaticUploadTimeBudget {
    /// 系统说的剩余后台时间里要留出来的:到期回调比时间真正用完早到约 3.4 秒(真机第 8 轮:+26.6 秒到期、约 +30 秒用完),
    /// 再留 1.6 秒存检查点、记账。截止时刻 = 开始时刻 + 剩余时间 − 这么多。
    public static let expiryReserve: TimeInterval = 5
    /// 一次普通场景退后台大约能用多少毫秒(约 27 秒减掉上面的 5 秒余量)。
    public static let typicalBackgroundGrantMilliseconds = 22_000
    /// 一次普通场景退后台最多能用多少毫秒(30 秒上限减掉 5 秒余量)。
    public static let maximumBackgroundGrantMilliseconds = 25_000
    /// 一天之内靠普通退后台合理能凑出的段数上限;超出说明这座曲库靠零碎退后台一天也做不完,留给空闲任务或前台。
    public static let maximumBackgroundGrantsPerDay = 24

    /// 这座曲库按本机量到的耗时,能不能靠普通场景退后台那二十几秒一段一段做完(DL8)。
    public enum BackgroundFeasibility: Equatable, Sendable {
        case feasible
        case infeasible(reason: String)
    }

    /// 每段本机上次量到的耗时(存在本机设置里,跨上传;只用来估,不影响传什么)。
    public struct Measurements: Codable, Equatable, Sendable {
        /// 导出:毫秒与那份的字节数。
        public var exportMilliseconds: Int?
        public var exportBytes: Int?
        /// 整理:一页最长用了多少毫秒(最近一次整理里)。
        public var preparationPageMilliseconds: Int?
        /// 整理收尾(艺人封面、拼出整份、写进盘)用了多少毫秒。
        public var preparationFinishMilliseconds: Int?
        /// 存一次检查点、接着上次的检查点各用了多少毫秒。
        public var checkpointMilliseconds: Int?
        public var restoreMilliseconds: Int?
        /// 传:每秒多少字节(上一次服务器确认的那次,从交给系统到确认)。
        public var transferBytesPerSecond: Double?
        /// 最近一次整库整理看到的歌数与每页首数(用来估整套整理要多少段后台时间,DL8)。
        public var totalSongs: Int?
        public var preparationPageSize: Int?

        public init(
            exportMilliseconds: Int? = nil, exportBytes: Int? = nil, preparationPageMilliseconds: Int? = nil,
            preparationFinishMilliseconds: Int? = nil, checkpointMilliseconds: Int? = nil, restoreMilliseconds: Int? = nil,
            transferBytesPerSecond: Double? = nil, totalSongs: Int? = nil, preparationPageSize: Int? = nil
        ) {
            self.exportMilliseconds = exportMilliseconds
            self.exportBytes = exportBytes
            self.preparationPageMilliseconds = preparationPageMilliseconds
            self.preparationFinishMilliseconds = preparationFinishMilliseconds
            self.checkpointMilliseconds = checkpointMilliseconds
            self.restoreMilliseconds = restoreMilliseconds
            self.transferBytesPerSecond = transferBytesPerSecond
            self.totalSongs = totalSongs
            self.preparationPageSize = preparationPageSize
        }

        /// 导出估多久:上一次的耗时(曲库大小变化不大,不按字节换算,免得用一份还没导出的大小)。
        public var exportEstimate: Int? { exportMilliseconds }

        /// 整理的下一页加上存一次检查点估多久。
        public var nextPageEstimate: Int? {
            preparationPageMilliseconds.map { $0 + (checkpointMilliseconds ?? 0) }
        }

        /// 传 `bytes` 估多久。
        public func transferEstimate(bytes: Int) -> Int? {
            guard let rate = transferBytesPerSecond, rate > 0 else { return nil }
            return Int((Double(bytes) / rate * 1_000).rounded(.up))
        }

        /// 普通场景退后台(每次二十几秒)值不值得试(DL8):快照已经整理好时只差交给系统,总是可做;
        /// 否则只要量全了歌数与页耗时,看单页是不是一轮都放不下、或者整套导出加整理超出一天的合理段数。
        public func backgroundFeasibility(
            hasKeptExport: Bool = false, hasPreparedSnapshot: Bool = false
        ) -> BackgroundFeasibility {
            if hasPreparedSnapshot { return .feasible }
            guard let pageMs = preparationPageMilliseconds, let songs = totalSongs, songs > 0 else {
                return .feasible
            }
            let stepMs = pageMs + (checkpointMilliseconds ?? 0) + (restoreMilliseconds ?? 0)
            if case .giveBack(let needed, _) = AutomaticUploadTimeBudget.verdict(
                estimate: stepMs, left: AutomaticUploadTimeBudget.maximumBackgroundGrantMilliseconds
            ) {
                return .infeasible(
                    reason: "one preparation page needs ≈\(needed) ms (> \(AutomaticUploadTimeBudget.maximumBackgroundGrantMilliseconds) ms grant)"
                )
            }
            let pageSize = max(1, preparationPageSize ?? 1_000)
            let pagesPerPass = (songs + pageSize - 1) / pageSize
            let preparationMs = 2 * pagesPerPass * pageMs + (preparationFinishMilliseconds ?? 0)
            let totalMs = (hasKeptExport ? 0 : (exportMilliseconds ?? 0)) + preparationMs
            let overhead = (checkpointMilliseconds ?? 0) + (restoreMilliseconds ?? 0) + 500
            let usefulPerGrant = max(1_000, AutomaticUploadTimeBudget.typicalBackgroundGrantMilliseconds - overhead)
            let grants = (totalMs + usefulPerGrant - 1) / usefulPerGrant
            if grants > AutomaticUploadTimeBudget.maximumBackgroundGrantsPerDay {
                return .infeasible(
                    reason: "export+preparation needs ≈\(totalMs / 1_000)s (≈\(grants) background grants > \(AutomaticUploadTimeBudget.maximumBackgroundGrantsPerDay)/day)"
                )
            }
            return .feasible
        }
    }

    public enum Verdict: Equatable, Sendable {
        case go
        /// 放不下:要 `needed` 毫秒,只剩 `left` 毫秒。
        case giveBack(needed: Int, left: Int)
    }

    /// 剩下 `left` 毫秒放不放得下估计要 `estimate` 毫秒的一段:多算四分之一与 `reserve` 的余量。
    /// 不知道剩多少(nil:前台、macOS、空闲任务)放得下;没量过(nil)试一次。
    public static func verdict(estimate: Int?, left: Int?, reserve: Int = 500) -> Verdict {
        guard let left, let estimate else { return .go }
        let needed = estimate + estimate / 4 + reserve
        return needed <= left ? .go : .giveBack(needed: needed, left: left)
    }
}

/// 后台里的长活做一段歇一段，别让处理器一直占满。
///
/// iOS 在后台按整个 App 算：一分钟里用掉 48 秒处理器时间（八成）就直接结束进程，放着的歌也一起停。
/// 每做完一段问一次 `restNeeded`，歇够再做下一段，平均就落在 `share` 以下；同一段时间里别的活（放歌、
/// 建索引）用掉的也算在内，因为系统也是合在一起算的。
public struct BackgroundCPUPacer: Sendable {
    /// 系统的上限是八成；留出放歌和别的零活的份。
    public static let backgroundShare = 0.5

    public let share: Double
    private var markedUptime: TimeInterval
    private var markedCPU: TimeInterval

    public init(
        share: Double = BackgroundCPUPacer.backgroundShare,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        cpu: TimeInterval = BackgroundCPUPacer.processCPUSeconds()
    ) {
        self.share = min(max(share, 0.05), 1)
        markedUptime = uptime
        markedCPU = cpu
    }

    /// 从上次 `restart` 到现在用掉的处理器时间，要歇多少秒才摊到 `share` 以下。
    public func restNeeded(
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        cpu: TimeInterval = BackgroundCPUPacer.processCPUSeconds()
    ) -> TimeInterval {
        let used = max(0, cpu - markedCPU)
        let elapsed = max(0, uptime - markedUptime)
        return max(0, used / share - elapsed)
    }

    /// 这一段从多久以前算起。隔得久的（上次干完活之后闲了很久、或者一直在前台）不该再算进来，先 `restart`。
    public func age(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        max(0, uptime - markedUptime)
    }

    /// 开始下一段（歇完之后）。
    public mutating func restart(
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        cpu: TimeInterval = BackgroundCPUPacer.processCPUSeconds()
    ) {
        markedUptime = uptime
        markedCPU = cpu
    }

    /// 这个进程到现在一共用了多少秒处理器时间（所有线程，用户态加内核态）。
    public static func processCPUSeconds() -> TimeInterval {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }
}
