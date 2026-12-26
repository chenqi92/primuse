import Foundation
import PrimuseKit

/// Tracks per-source timed cooldowns after transient rate-limit responses (HTTP 429,
/// `CloudDriveError.rateLimited`, short `Retry-After`) during metadata backfill.
///
/// Unlike `sourceUnavailable` (which sweeps every remaining song from the source into
/// `sessionGivenUpIDs` for the rest of the session), a transient rate limit only
/// pauses reads for that source for a bounded cooldown window and then resumes with
/// a single serialized probe read before restoring normal concurrency.
struct MetadataBackfillRateLimitState: Sendable {
    /// Rate-limit delays longer than this (for example a 1-hour account/quota lock)
    /// are treated as session-level `sourceUnavailable` instead of an in-pass wait.
    static let maximumTimedCooldown: TimeInterval = 300
    static let minimumTimedCooldown: TimeInterval = 5
    static let fallbackDelays: [TimeInterval] = [15, 30, 60, 120, 300]
    static let maximumConsecutiveRateLimitedSnapshots = 3

    struct SourceCooldown: Equatable, Sendable {
        var consecutiveHits: Int
        var cooldownUntil: Date
    }

    private var cooldowns: [String: SourceCooldown] = [:]

    mutating func recordHit(
        sourceID: String,
        suggestedRetryAfter: TimeInterval?,
        now: Date = Date()
    ) -> TimeInterval {
        let hits = (cooldowns[sourceID]?.consecutiveHits ?? 0) + 1
        let delay: TimeInterval
        if let suggested = suggestedRetryAfter, suggested.isFinite, suggested > 0 {
            delay = min(max(suggested, Self.minimumTimedCooldown), Self.maximumTimedCooldown)
        } else {
            delay = Self.fallbackDelays[min(hits - 1, Self.fallbackDelays.count - 1)]
        }
        let targetUntil = now.addingTimeInterval(delay)
        let until = max(cooldowns[sourceID]?.cooldownUntil ?? targetUntil, targetUntil)
        cooldowns[sourceID] = SourceCooldown(consecutiveHits: hits, cooldownUntil: until)
        return delay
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

    mutating func recordSuccess(sourceID: String) {
        cooldowns.removeValue(forKey: sourceID)
    }

    mutating func reset() {
        cooldowns.removeAll()
    }
}

extension MetadataBackfillService {
    enum RateLimitReadClearance {
        case proceed
        /// Holds the single post-cooldown probe slot for this source until the read finishes.
        case proceedHoldingProbeSlot
        case skip
    }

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

    /// Only explicit account-wide failures (or long-term lockouts exceeding the timed
    /// cooldown window) park a source for the entire session. Transient HTTP 429 and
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

    func recordRateLimitFailureIfNeeded(_ error: Error, sourceID: String) -> TimeInterval? {
        guard let suggested = Self.transientRateLimitDelay(for: error) else { return nil }
        let applied = rateLimitBackoff.recordHit(
            sourceID: sourceID,
            suggestedRetryAfter: suggested > 0 ? suggested : nil
        )
        let hits = rateLimitBackoff.consecutiveHits(sourceID: sourceID)
        plog(String(
            format: "⏳ Backfill: transient rate limit on source %@ — cooling down %.0fs (hit #%d)",
            sourceID,
            applied,
            hits
        ))
        return applied
    }

    func clearRateLimitCooldown(forSource sourceID: String) {
        rateLimitBackoff.recordSuccess(sourceID: sourceID)
    }

    func awaitRateLimitCooldownClearance(forSource sourceID: String) async -> RateLimitReadClearance {
        guard rateLimitBackoff.consecutiveHits(sourceID: sourceID) > 0 else { return .proceed }

        while true {
            guard !Task.isCancelled else { return .skip }
            let remaining = rateLimitBackoff.remainingCooldown(sourceID: sourceID)
            if remaining > 0 {
                let slice = min(remaining, 15)
                do {
                    try await Task.sleep(for: .seconds(slice))
                } catch {
                    return .skip
                }
                continue
            }
            guard rateLimitBackoff.consecutiveHits(sourceID: sourceID) > 0 else {
                return .proceed
            }
            if rateLimitProbeSourceIDs.contains(sourceID) {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return .skip
                }
                continue
            }
            rateLimitProbeSourceIDs.insert(sourceID)
            return .proceedHoldingProbeSlot
        }
    }
}
