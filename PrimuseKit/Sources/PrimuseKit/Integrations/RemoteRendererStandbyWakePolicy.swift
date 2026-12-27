import Foundation

/// DLNA 渲染器从网络待机（Network Standby）冷启动唤醒时的轮询与退避重试参数。
public struct RemoteRendererStandbyWakeTiming: Sendable, Equatable {
    public var pollInterval: Duration
    public var wakeWindowSeconds: TimeInterval
    public var firstRetryDelaySeconds: TimeInterval
    public var secondRetryDelaySeconds: TimeInterval
    public var steadyRetryDelaySeconds: TimeInterval

    public init(
        pollInterval: Duration = .seconds(1),
        wakeWindowSeconds: TimeInterval = 55,
        firstRetryDelaySeconds: TimeInterval = 2,
        secondRetryDelaySeconds: TimeInterval = 3,
        steadyRetryDelaySeconds: TimeInterval = 4
    ) {
        self.pollInterval = pollInterval
        self.wakeWindowSeconds = wakeWindowSeconds
        self.firstRetryDelaySeconds = firstRetryDelaySeconds
        self.secondRetryDelaySeconds = secondRetryDelaySeconds
        self.steadyRetryDelaySeconds = steadyRetryDelaySeconds
    }

    public static let production = RemoteRendererStandbyWakeTiming()

    public func retryDelay(forAttempt attempt: Int) -> TimeInterval {
        switch attempt {
        case ..<1: return firstRetryDelaySeconds
        case 1: return firstRetryDelaySeconds
        case 2: return secondRetryDelaySeconds
        default: return steadyRetryDelaySeconds
        }
    }
}

/// 功放或网络音箱在网络待机下收到首次 DLNA 投送时的起播与唤醒重试决策。
///
/// 许多功放（如 Onkyo / Denon / Marantz）待机时仅保留网卡广播 SSDP，首次收到 UPnP 请求才吸合
/// 继电器开机并切到网络输入，主解码与 DMR 模块往往需要 30–50 秒才真正就绪；期间首条
/// `SetAVTransportURI` / `Play` 可能报 `701`、连接超时，或虽返回 200 却在主系统启动后落回 `STOPPED`。
public enum RemoteRendererStandbyWakePolicy {
    public enum PollDecision: Sendable, Equatable {
        /// 渲染器已实际进入播放状态，结束待机唤醒窗口。
        case markAwake
        /// 渲染器回报 `TRANSITIONING`，正在拉流缓冲，不打断。
        case waitTransitioning
        /// 已到下一次退避时间点，重推当前曲目 URI 与 `Play`。
        case retryNow
        /// 仍在唤醒窗口内，等待下一次退避时间点或当前重试返回。
        case keepWaiting
        /// 唤醒窗口到期仍未起播，结束重试并提示失败。
        case expireWindow
        /// 未处于待机唤醒阶段，走常规轮询同步。
        case none
    }

    /// 用户在投放面板点选一台渲染器时，是否应自动发起播放（而非仅装载 URI 保持暂停）。
    public static func shouldAutoPlayOnRendererSelection(
        wasPlaying: Bool,
        wasLoading: Bool,
        playbackIsIntended: Bool,
        wasAlreadyCasting: Bool,
        hasObservedRendererPlayback: Bool,
        isSameRenderer: Bool
    ) -> Bool {
        if wasPlaying || wasLoading || playbackIsIntended {
            return true
        }
        if wasAlreadyCasting && !hasObservedRendererPlayback {
            return true
        }
        if isSameRenderer && !wasPlaying {
            return true
        }
        return false
    }

    /// 区分渲染器已开机但明确拒绝当前音频格式/资源的永久性错误，避免对不支持的格式空等整个唤醒窗口。
    public static func isPermanentError(
        domain: String,
        code: Int,
        description: String
    ) -> Bool {
        if domain == "Primuse.DLNA", code == 1 || code == -10 {
            return true
        }
        let lower = description.lowercased()
        // UPnP AVTransport: 704 Play format not supported, 714 Illegal MIME-Type, 716 Resource not found
        for upnpCode in ["704", "714", "716"] {
            if lower.contains("<errorcode>\(upnpCode)</errorcode>") {
                return true
            }
        }
        return false
    }

    /// 每次轮询根据远端回报状态和单调时钟决定下一步动作。
    public static func pollDecision(
        state: RemoteRendererTransportState,
        reportedCurrentTime: TimeInterval,
        nowUptime: TimeInterval,
        deadlineUptime: TimeInterval?,
        lastAttemptUptime: TimeInterval,
        attemptCount: Int,
        retryInFlight: Bool,
        rendererHasPlayedInSession: Bool,
        hasObservedRendererPlayback: Bool,
        playbackIsIntended: Bool,
        timing: RemoteRendererStandbyWakeTiming
    ) -> PollDecision {
        guard let deadlineUptime,
              !rendererHasPlayedInSession,
              !hasObservedRendererPlayback,
              playbackIsIntended else {
            return .none
        }

        if state == .playing || (state == .transitioning && reportedCurrentTime > 0.25) {
            return .markAwake
        }
        if retryInFlight {
            return .keepWaiting
        }
        if nowUptime >= deadlineUptime {
            return .expireWindow
        }
        if state == .transitioning {
            return .waitTransitioning
        }

        switch state {
        case .stopped, .noMediaPresent, .unknown:
            let delay = timing.retryDelay(forAttempt: max(1, attemptCount))
            if nowUptime - lastAttemptUptime >= delay {
                return .retryNow
            }
            return .keepWaiting
        case .paused:
            return .none
        case .playing, .transitioning:
            return .keepWaiting
        }
    }
}
