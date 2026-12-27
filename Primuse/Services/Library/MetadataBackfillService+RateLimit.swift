import Foundation
import PrimuseKit

/// 一个源回「请求太多」(HTTP 429、`CloudDriveError.rateLimited`、带不太长的 `Retry-After`)之后歇多久、怎么接着读。
///
/// 和「连不上」(`sourceUnavailable`:这一次启动里整个源的歌都先放下)不同,歇够了就接着读:先放一首去试,没再被限流才恢复
/// 原来的快慢。歇着的源不选歌、也不占读取位,别的源照常读。连着 `maximumConsecutiveHits` 次歇完还是被限流,才照
/// 「连不上」处理。
struct MetadataBackfillRateLimitState: Sendable {
    /// Rate-limit delays longer than this (for example a 1-hour account/quota lock)
    /// are treated as session-level `sourceUnavailable` instead of an in-pass wait.
    static let maximumTimedCooldown: TimeInterval = 300
    static let minimumTimedCooldown: TimeInterval = 5
    static let fallbackDelays: [TimeInterval] = [15, 30, 60, 120, 300]
    static let maximumConsecutiveHits = 5

    struct SourceCooldown: Equatable, Sendable {
        var consecutiveHits: Int
        var cooldownUntil: Date
    }

    enum Hit: Equatable, Sendable {
        /// 歇这么久再试。
        case coolsDown(TimeInterval)
        /// 开始歇之前就发出去的,和上一次是同一回。
        case alreadyCooling
        /// 歇了几回还是被限流:不等了,照「连不上」处理。
        case givesUp
    }

    private var cooldowns: [String: SourceCooldown] = [:]

    mutating func recordHit(
        sourceID: String,
        suggestedRetryAfter: TimeInterval?,
        now: Date = Date()
    ) -> Hit {
        let wasCooling = isCoolingDown(sourceID: sourceID, now: now)
        let hits = (cooldowns[sourceID]?.consecutiveHits ?? 0) + (wasCooling ? 0 : 1)
        guard hits <= Self.maximumConsecutiveHits else {
            cooldowns[sourceID] = nil
            return .givesUp
        }
        let delay: TimeInterval
        if let suggested = suggestedRetryAfter, suggested.isFinite, suggested > 0 {
            delay = min(max(suggested, Self.minimumTimedCooldown), Self.maximumTimedCooldown)
        } else {
            delay = Self.fallbackDelays[min(hits - 1, Self.fallbackDelays.count - 1)]
        }
        let targetUntil = now.addingTimeInterval(delay)
        // 几首一起撞上时按最晚的那个时间算,不当成又被限流了几次。
        let until = max(cooldowns[sourceID]?.cooldownUntil ?? targetUntil, targetUntil)
        cooldowns[sourceID] = SourceCooldown(consecutiveHits: hits, cooldownUntil: until)
        return wasCooling ? .alreadyCooling : .coolsDown(delay)
    }

    func remainingCooldown(sourceID: String, now: Date = Date()) -> TimeInterval {
        guard let entry = cooldowns[sourceID] else { return 0 }
        return max(0, entry.cooldownUntil.timeIntervalSince(now))
    }

    func isCoolingDown(sourceID: String, now: Date = Date()) -> Bool {
        remainingCooldown(sourceID: sourceID, now: now) > 0
    }

    func consecutiveHits(sourceID: String) -> Int {
        cooldowns[sourceID]?.consecutiveHits ?? 0
    }

    func coolingDownSourceIDs(now: Date = Date()) -> Set<String> {
        Set(cooldowns.keys.filter { isCoolingDown(sourceID: $0, now: now) })
    }

    mutating func recordSuccess(sourceID: String) {
        cooldowns.removeValue(forKey: sourceID)
    }
}

extension MetadataBackfillService {
    /// Returns the suggested retry delay (`0` meaning use exponential backoff) when `error`
    /// is a transient rate limit that should trigger a timed per-source cooldown rather
    /// than sweeping the entire source into `sessionGivenUpIDs`.
    ///
    /// Long server-mandated lockouts (`retryAfter > 300s`, e.g. 1-hour quota bans)
    /// return `nil` so they continue to park the source via `sourceUnavailable`.
    nonisolated static func transientRateLimitDelay(for error: Error) -> TimeInterval? {
        if let failure = error as? HTTPResponseFailure {
            guard failure.statusCode != 401 else { return nil }
            let isRateOrRetry = failure.isRateLimited
                || failure.statusCode == 429
                || (failure.retryAfter ?? 0) > 0
            guard isRateOrRetry else { return nil }
            if let retryAfter = failure.retryAfter,
               retryAfter > MetadataBackfillRateLimitState.maximumTimedCooldown {
                return nil
            }
            return failure.retryAfter ?? 0
        }
        if let media = error as? RemoteMediaHTTPError {
            guard media.statusCode != 401 else { return nil }
            let isRateOrRetry = media.statusCode == 429 || (media.retryAfter ?? 0) > 0
            guard isRateOrRetry else { return nil }
            if let retryAfter = media.retryAfter,
               retryAfter > MetadataBackfillRateLimitState.maximumTimedCooldown {
                return nil
            }
            return media.retryAfter ?? 0
        }
        switch error {
        case CloudDriveError.rateLimited:
            return 0
        case CloudDriveError.apiError(let code, _) where code == 429:
            return 0
        default:
            return nil
        }
    }

    nonisolated static func isTransientRateLimitBackfillError(_ error: Error) -> Bool {
        transientRateLimitDelay(for: error) != nil
    }

    /// 自动补读在一首歌上放弃之后,要不要把整个源的歌都先放下。
    ///
    /// Only explicit account-wide failures (or long-term lockouts exceeding the timed
    /// cooldown window) park a source for the entire session. A failed file request needs
    /// independent endpoint evidence before doing so. Transient HTTP 429 and
    /// `CloudDriveError.rateLimited` are decoupled into per-source timed cooldowns.
    nonisolated static func isSourceUnavailableBackfillError(_ error: Error) -> Bool {
        if let failure = error as? HTTPResponseFailure {
            if failure.statusCode == 401 { return true }
            if let retryAfter = failure.retryAfter,
               retryAfter > MetadataBackfillRateLimitState.maximumTimedCooldown {
                return true
            }
            return false
        }
        if let media = error as? RemoteMediaHTTPError {
            if media.statusCode == 401 { return true }
            if let retryAfter = media.retryAfter,
               retryAfter > MetadataBackfillRateLimitState.maximumTimedCooldown {
                return true
            }
            return false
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
             CloudDriveError.downloadQuotaExceeded:
            return true
        case CloudDriveError.apiError(let code, _):
            return code == 401
        default:
            return false
        }
    }

    // MARK: Resting sources

    /// 这个源此刻不派新的读取:正歇着,或者歇完先去试的那一首还没回来。
    func isRestingForRateLimit(_ sourceID: String) -> Bool {
        rateLimitBackoff.isCoolingDown(sourceID: sourceID) || rateLimitProbeSourceIDs.contains(sourceID)
    }

    /// 刚歇完,还没试过:先只读一首,也不成批换下载链接。
    func triesOneSongFirst(sourceID: String) -> Bool {
        rateLimitBackoff.consecutiveHits(sourceID: sourceID) > 0
    }

    /// 这一首是不是先去试的那一首。返回 true 的读完要 `endRateLimitProbe`。
    func beginRateLimitProbe(sourceID: String) -> Bool {
        triesOneSongFirst(sourceID: sourceID) && rateLimitProbeSourceIDs.insert(sourceID).inserted
    }

    /// 试的那一首没再被限流(读到了,或者是文件自己的问题):恢复原来的快慢。被取消的不算数。
    func endRateLimitProbe(sourceID: String) {
        rateLimitProbeSourceIDs.remove(sourceID)
        guard !Task.isCancelled, !rateLimitBackoff.isCoolingDown(sourceID: sourceID) else { return }
        rateLimitBackoff.recordSuccess(sourceID: sourceID)
    }

    /// 自动读取撞上限流:记下这个源要歇多久。返回 false:不是限流,或者歇了几回都不行,按别的失败处理。
    func restsForRateLimit(_ error: Error, sourceID: String) -> Bool {
        guard let suggested = Self.transientRateLimitDelay(for: error) else { return false }
        switch rateLimitBackoff.recordHit(sourceID: sourceID, suggestedRetryAfter: suggested > 0 ? suggested : nil) {
        case .coolsDown(let delay):
            plog(String(
                format: "⏳ Backfill: transient rate limit on source %@ — cooling down %.0fs (hit #%d)",
                sourceID, delay, rateLimitBackoff.consecutiveHits(sourceID: sourceID)
            ))
            return true
        case .alreadyCooling:
            return true
        case .givesUp:
            plog("⏳ Backfill: source \(sourceID) is still rate limited after \(MetadataBackfillRateLimitState.maximumConsecutiveHits) rests")
            return false
        }
    }

    /// 这一批没有歌可读:选的时候歇着的那几个源(`resting`)最早哪一刻能接着读。nil:没有要等的。
    /// 系统只给几十秒的后台唤醒不拿来等,留给下一次。
    func rateLimitResumeDate(resting: Set<String>, allowedSourceIDs: Set<String>?) -> Date? {
        guard !resting.isEmpty, executionMode != .background else { return nil }
        let input = makeBatchSelectionInput(limit: 1, allowedSourceIDs: allowedSourceIDs)
        let waits = resting.filter { input.admits(sourceID: $0) }.map { rateLimitBackoff.remainingCooldown(sourceID: $0) }
        return waits.min().map { Date().addingTimeInterval($0) }
    }

    /// 等最早歇完的那个源。等的时候不占读取位;曲库变了(别的源扫出了新歌)或者用户点了重新检查,就先回去看看。
    /// 返回 false:被取消了。
    func waitForRateLimit(resting: Set<String>, allowedSourceIDs: Set<String>?) async -> Bool {
        // 平时等这一趟全读完才做的收尾,不跟着多等几分钟。
        library.flushDeferredLibraryMaintenance()
        let generation = libraryRowsGeneration
        while generation == libraryRowsGeneration,
              let resumeAt = rateLimitResumeDate(resting: resting, allowedSourceIDs: allowedSourceIDs),
              resumeAt.timeIntervalSinceNow > 0 {
            do { try await Task.sleep(for: .seconds(min(resumeAt.timeIntervalSinceNow, 2))) } catch { return false }
        }
        return !Task.isCancelled
    }

    // MARK: Gateway failures

    /// 等同源的那一个读取最多等这么久。等到了就接着读, 等不到就让出这一轮 ——
    /// 别的源的读取位不该被一个卡住的网关长期占着。取值要盖得住"最长退让 +
    /// 一次正常读取", 否则等待的读取位只会一轮轮空转。
    private static let gatewaySerializationWaitLimit: TimeInterval = 20

    enum GatewayReadClearance {
        case proceed
        /// 放行, 并且这次读取独占了该源的读取位, 结束时要还回去。
        case proceedHoldingSlot
        /// 这一轮不读 —— 没有消耗任何重试配额, 下一轮快照会重新排到它。
        case skip
    }

    /// 退让窗口。连续 5xx 的源在这里被压成"一次一个请求, 中间还要歇一会"。
    func awaitGatewayBackoffClearance(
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
    func recordGatewayFailureIfNeeded(_ error: Error, sourceID: String) {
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

    /// 用户重新检查一个源、源又通了或者被删掉:之前歇到一半的都不算了。
    func resetSourcePauses(sourceID: String) {
        gatewayBackoff.reset(sourceID: sourceID)
        rateLimitBackoff.recordSuccess(sourceID: sourceID)
    }
}
