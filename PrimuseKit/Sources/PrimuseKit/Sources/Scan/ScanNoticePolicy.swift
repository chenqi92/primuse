import Foundation

/// 扫描停在一个错误上时它算哪一类。
public enum ScanStopKind: String, Sendable, Equatable {
    /// 服务器不再接受保存的登录信息:只有用户能解决。
    case signInRequired
    /// 选中的文件夹在服务器上找不到了:要用户重新选。
    case folderMissing
    /// 断网、超时、连不上、限流、服务器忙、可续的提交失败:过一会儿自己会好,扫描会接着续。
    case interrupted
    /// 别的错误:这一次没做成。
    case failed
}

/// 扫描停下时怎么对待、发不发通知。错误类型都在 App 里,App 先回答几个问题,这里给结论。
///
/// 系统会自己续上的中断不是失败(12-12 用户反馈:「时不时嘚一下」,扫描被打断时也响):只写日志,不发通知、
/// 不出 App 内提示。离开前台之后(或者刚从后台回来)才出现的中断类错误多半是挂起时连接断了,按中断收尾:
/// 不进失败退避、源卡片不标红,回到前台立刻续。
public enum ScanNoticePolicy {
    public struct Failure: Sendable, Equatable {
        public var requiresSignIn: Bool
        public var isMissingFolder: Bool
        public var isTransient: Bool

        public init(requiresSignIn: Bool, isMissingFolder: Bool, isTransient: Bool) {
            self.requiresSignIn = requiresSignIn
            self.isMissingFolder = isMissingFolder
            self.isTransient = isTransient
        }
    }

    /// 回到前台之后这么久之内冒出来的中断类错误,仍算挂起时留下的:系统恢复进程时,挂起前在途的请求才陆续失败。
    public static let resumeSettleWindow: TimeInterval = 30
    /// 回到前台以后才停下的那一次,过这么久再续:等网络和恢复的连接稳下来,也让停下的那次扫描先收完尾。
    public static let resumeAfterInterruptionDelay: TimeInterval = 3

    public static func kind(of failure: Failure) -> ScanStopKind {
        if failure.requiresSignIn { return .signInRequired }
        if failure.isMissingFolder { return .folderMissing }
        if failure.isTransient { return .interrupted }
        return .failed
    }

    /// 按中断收尾(保留检查点、不进失败退避、不标红、回前台立刻续),还是按失败收尾。
    public static func treatsAsInterruption(
        kind: ScanStopKind,
        isApplicationActive: Bool,
        secondsSinceReturningToForeground: TimeInterval?
    ) -> Bool {
        guard kind == .interrupted else { return false }
        if !isApplicationActive { return true }
        guard let seconds = secondsSinceReturningToForeground else { return false }
        return seconds >= 0 && seconds < resumeSettleWindow
    }

    /// 停在半路、随时可以再试的扫描（条件一时不够），前台隔这么久再看一次。
    public static let foregroundRevisitInterval: TimeInterval = 60

    /// App 一直开在前台时，停在半路的扫描多久之后再看一次；没有要看的返回 nil。
    /// 以前只有「回到前台」会续扫，关了自动锁屏、一直开着的 App 里就再也不动了。
    public static func foregroundRevisitDelay(
        hasReadyScan: Bool, nextBackoffDate: Date?, now: Date
    ) -> TimeInterval? {
        let backoff = nextBackoffDate.map { max(1, $0.timeIntervalSince(now) + 1) }
        guard hasReadyScan else { return backoff }
        return min(foregroundRevisitInterval, backoff ?? foregroundRevisitInterval)
    }

    /// 这类停下要不要发通知(交给 `NoticeDeliveryPolicy` 再定怎么发);中断只写日志。
    public static func noticeCategory(for kind: ScanStopKind) -> NoticeCategory? {
        switch kind {
        case .signInRequired: .scanNeedsSignIn
        case .folderMissing: .scanFolderMissing
        case .failed: .scanFailed
        case .interrupted: nil
        }
    }
}

/// 扫描因为过一会儿自己会好的错误停在半路、App 还开着时，隔多久自己接着扫，接到什么时候为止。
///
/// 一次请求没成先在原地隔几秒重发（`requestPauses`），都不成才停下来等，一次比一次等得久。接上去又读到了新东西就从头算起；
/// 连着几次一点没往前走就不再定时去试，在卡片上写明白，等人点「继续扫描」、网络换了，或者很久以后再打开 App。
public struct ScanContinuationPolicy: Sendable, Equatable {
    /// 能从断点接着走的源：连着停下第 1、2、3……次之后各等多久。
    public var pauses: [TimeInterval]
    /// 每次都要从头列一遍的源，还有不在前台时停下的：等得更久。
    public var restartPauses: [TimeInterval]
    /// 一次请求没成之后各隔多久再发。
    public var requestPauses: [TimeInterval]

    public init(
        pauses: [TimeInterval], restartPauses: [TimeInterval], requestPauses: [TimeInterval] = ScanRequestRetryPolicy.pauses
    ) {
        self.pauses = pauses
        self.restartPauses = restartPauses
        self.requestPauses = requestPauses
    }

    public static let standard = ScanContinuationPolicy(
        pauses: [60, 120, 300, 600, 1_200, 2_400],
        restartPauses: [300, 600, 1_200, 2_400, 4_800, 9_600]
    )

    /// 试够了次数之后，这么久之内打开 App、后台唤醒都不自动续（网络换了照样先试一次）。
    public static let restAfterGivingUp: TimeInterval = 6 * 60 * 60
    /// 接着扫之前要先把这个源在曲库里的歌读一遍，几十万首要十几秒。等的时间至少是它的这么多倍，免得一直忙着开头。
    public static let pausePerPreparation: Double = 10
    /// 网络换了，过这么久先试一次：等新的连接稳下来。
    public static let resumeAfterNetworkChange: TimeInterval = 5
    /// 网络来回跳的时候，停下之后至少隔这么久才因此提前去试。
    public static let networkChangeSpacing: TimeInterval = 60

    /// 连着停下 `stops` 次（这一次算在内）之后等多久再接着扫；nil 是试够了。
    public func pause(afterStops stops: Int, startsOver: Bool, preparation: TimeInterval = 0) -> TimeInterval? {
        let steps = startsOver ? restartPauses : pauses
        guard stops >= 1, stops <= steps.count else { return nil }
        return max(steps[stops - 1], rest(forPreparation: preparation, atMost: steps[steps.count - 1]))
    }

    /// 网络换了，停在网络上的那次过多久先试一次：离停下还不到 `networkChangeSpacing` 就等够，开头很慢的等得更久。
    /// - Parameter elapsed: 停下多久了。
    public func delayAfterNetworkChange(sinceStop elapsed: TimeInterval, preparation: TimeInterval = 0) -> TimeInterval {
        let spacing = max(
            Self.networkChangeSpacing, rest(forPreparation: preparation, atMost: restartPauses.last ?? Self.networkChangeSpacing)
        )
        return max(Self.resumeAfterNetworkChange, spacing - max(0, elapsed))
    }

    private func rest(forPreparation preparation: TimeInterval, atMost longest: TimeInterval) -> TimeInterval {
        preparation.isFinite ? min(max(0, preparation) * Self.pausePerPreparation, longest) : 0
    }

    /// 连着停下这么多次以内会定时接着扫。
    public var stopsBeforeGivingUp: Int { max(pauses.count, restartPauses.count) }

    public func keepsTrying(afterStops stops: Int) -> Bool { stops <= stopsBeforeGivingUp }
}

/// 一轮文件夹走查开始时断点走到了哪里。
///
/// 真的走到新东西才算往前走：待列的文件夹比开始时少了，或者记下了没见过的条目。断在读 CUE 上的文件夹续扫时要重新列一遍，
/// 它下面走过的子文件夹可能跟着又列一遍；只看「列成过文件夹」的话，停下的次数每轮都从头数，隔一分钟就来一次，没有尽头。
public struct ScanWalkMark: Sendable, Equatable {
    private let foldersLeft: Int
    private let items: Int

    /// - Parameter roots: 没有断点、从头走的那一轮，待列的就是这么多个选中的文件夹。
    public init(resuming state: SourceScanResumeState?, roots: Int) {
        foldersLeft = state?.pendingDirectories.count ?? roots
        items = state?.indexedItemCount ?? 0
    }

    public func isPassed(by state: SourceScanResumeState) -> Bool {
        state.indexedItemCount > items || state.pendingDirectories.count < foldersLeft
    }
}

extension ScanCheckpoint {
    /// 停在过一会儿自己会好的错误上：连着停下的次数加一，过了 `pause` 才自动接着扫。
    public func recordingInterruption(pause: TimeInterval, at date: Date = Date()) -> Self {
        var updated = self
        updated.automaticResumeFailureCount = min(max(0, automaticResumeFailureCount) + 1, 8)
        updated.automaticResumeAfter = date.addingTimeInterval(pause)
        return updated
    }

    /// 断点里真的有读到过的东西：列成过文件夹，或者暂存过一页。不能看 `phase`：走查刚开始、什么都还没列时就写成 scanning 了。
    public var hasReadSomething: Bool {
        if let catalog = subsonicCatalogState { return catalog.completedPageCount > 0 }
        if let snapshot = baiduSnapshotState, !snapshot.visitedDirectories.isEmpty { return true }
        return (directoryState?.indexedItemCount ?? 0) > 0
    }
}
