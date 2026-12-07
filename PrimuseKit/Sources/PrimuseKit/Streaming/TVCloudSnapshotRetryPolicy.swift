import Foundation

/// Apple TV 从 iCloud 拉整库快照没拉成的原因。重试与否、要不要请用户处理都按它分。
public enum TVCloudSnapshotFetchFailure: Equatable, Sendable {
    /// 连上了 iCloud,但账号里还没有曲库快照(手机 / Mac 还没上传过)。
    case snapshotMissing
    /// 网络不通、限流、服务暂时不可用之类,过一会儿再试就可能好。`retryAfter` 是服务端要求的最短间隔。
    case transient(retryAfter: TimeInterval?)
    /// iCloud 账号不可用(未登录、受限)。
    case accountUnavailable
    /// 快照记录在,但读不出来、超过上限或缺音乐源;要等别的设备重新上传。
    case unusable
    /// 这次构建拿不到 CloudKit,重试也不会变。
    case disabled
}

/// 失败之后什么时候再拉一次。值类型、不读时钟,由调用方把「现在」传进来。
///
/// 规则:
/// - 只在上一次拉取失败之后才有重试;拉成功(或云端没变)就清空,平时照旧只在启动和手动同步时拉。
/// - 定时重试按指数退避,只给「快照不存在」和「暂时连不上」两类,次数有上限。
/// - 收到别的设备的 iCloud 变更、回到前台只记一笔「有新动静」,与上一次尝试至少隔 `minimumEventInterval`,
///   一串变更只合成一次尝试。
/// - 本进程里的重试总次数有上限;用完后只剩设置页的手动同步和下次启动。
/// - 本机已经有曲库时,「云端没有快照」不重试(局域网直传来的曲库不需要云端那份)。
public struct TVCloudSnapshotRetryPolicy: Sendable {
    public var baseDelay: TimeInterval
    public var maximumDelay: TimeInterval
    /// 定时重试最多几次(按连续失败次数算,启动那次失败不算在内)。
    public var maximumTimerRetries: Int
    /// 事件触发的重试与上一次尝试之间的最短间隔。
    public var minimumEventInterval: TimeInterval
    /// 本进程里自动重试的总上限。
    public var maximumRetries: Int

    public init(
        baseDelay: TimeInterval = 60,
        maximumDelay: TimeInterval = 30 * 60,
        maximumTimerRetries: Int = 6,
        minimumEventInterval: TimeInterval = 60,
        maximumRetries: Int = 20
    ) {
        self.baseDelay = baseDelay
        self.maximumDelay = maximumDelay
        self.maximumTimerRetries = maximumTimerRetries
        self.minimumEventInterval = minimumEventInterval
        self.maximumRetries = maximumRetries
    }

    /// 第 `failures` 次连续失败之后的退避间隔(1 起算)。
    public func backoff(afterFailures failures: Int) -> TimeInterval {
        var delay = baseDelay
        for _ in 1..<max(1, failures) {
            delay = min(maximumDelay, delay * 2)
        }
        return min(maximumDelay, delay)
    }

    /// 下一次该在什么时候重试;`nil` 表示不必重试(没失败过、失败原因重试无用、或次数用完)。
    /// 返回的时间可能早于 `now`,表示现在就该试。
    public func nextAttemptDate(for state: TVCloudSnapshotRetryState) -> Date? {
        guard let failure = state.failure, let lastAttemptAt = state.lastAttemptAt,
              state.retryAttempts < maximumRetries else { return nil }
        let allowsTimer: Bool
        let allowsEvents: Bool
        switch failure {
        case .snapshotMissing:
            guard state.libraryIsEmpty else { return nil }
            allowsTimer = true
            allowsEvents = true
        case .transient:
            allowsTimer = true
            allowsEvents = true
        case .accountUnavailable, .unusable:
            allowsTimer = false
            allowsEvents = true
        case .disabled:
            return nil
        }
        var floor = lastAttemptAt
        if case .transient(let retryAfter?) = failure, retryAfter > 0 {
            floor = lastAttemptAt.addingTimeInterval(retryAfter)
        }
        var candidates: [Date] = []
        if allowsTimer, state.consecutiveFailures <= maximumTimerRetries {
            candidates.append(lastAttemptAt.addingTimeInterval(backoff(afterFailures: state.consecutiveFailures)))
        }
        if allowsEvents, state.hasPendingEvent {
            candidates.append(lastAttemptAt.addingTimeInterval(minimumEventInterval))
        }
        guard let earliest = candidates.min() else { return nil }
        return max(earliest, floor)
    }

    /// 此刻该不该试。
    public func shouldAttempt(_ state: TVCloudSnapshotRetryState, now: Date) -> Bool {
        guard let date = nextAttemptDate(for: state) else { return false }
        return date.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate
    }
}

/// 重试账本。只记数字和时间,与曲库大小无关。
public struct TVCloudSnapshotRetryState: Equatable, Sendable {
    public private(set) var failure: TVCloudSnapshotFetchFailure?
    public private(set) var consecutiveFailures = 0
    public private(set) var lastAttemptAt: Date?
    /// 第一次失败之后又自动试了几次。
    public private(set) var retryAttempts = 0
    /// 上一次尝试之后收到过别的设备的变更,或者回到过前台。
    public private(set) var hasPendingEvent = false
    /// 失败那一刻本机有没有可浏览的曲库。
    public private(set) var libraryIsEmpty = true

    public init() {}

    /// 一次拉取开始(启动、手动同步或自动重试都记)。
    public mutating func recordAttempt(at date: Date) {
        if failure != nil { retryAttempts += 1 }
        lastAttemptAt = date
        hasPendingEvent = false
    }

    /// 拉成功,或者云端那份与本机已装的相同。之后不再自动重试。
    public mutating func recordSuccess() {
        self = TVCloudSnapshotRetryState()
    }

    public mutating func recordFailure(_ failure: TVCloudSnapshotFetchFailure, libraryIsEmpty: Bool) {
        self.failure = failure
        self.libraryIsEmpty = libraryIsEmpty
        consecutiveFailures += 1
    }

    /// 本机后来有了曲库(比如局域网直传装好了):「云端没有快照」不再需要重试,也不再提示。
    public mutating func noteLibraryPresence(isEmpty: Bool) {
        libraryIsEmpty = isEmpty
    }

    /// 收到别的设备的 iCloud 变更,或者回到前台。没有失败在等时什么也不记。
    public mutating func noteEvent() {
        guard failure != nil else { return }
        hasPendingEvent = true
    }

    /// 曲库为空、而且确定是云端还没有快照:这时要请用户去手机 / Mac 上传。连不上、账号问题不算在这里。
    public var needsUploadFromAnotherDevice: Bool {
        failure == .snapshotMissing && libraryIsEmpty
    }
}
