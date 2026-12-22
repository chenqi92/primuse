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
