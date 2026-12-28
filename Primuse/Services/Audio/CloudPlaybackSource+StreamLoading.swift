import Foundation
import PrimuseKit

extension CloudPlaybackSource {
    /// A read that failed because the network is gone or not answering, as
    /// opposed to the server refusing the request. Falling back to a complete
    /// download cannot help the first kind: it needs the same network.
    static func isConnectivityFailure(_ error: Error) -> Bool {
        if error is RemoteMediaHTTPError || error is HTTPResponseFailure
            || SourceManager.isMissingFileError(error) {
            return false
        }
        if let sourceError = error as? SourceError {
            switch sourceError {
            case .connectionFailed, .timeout: return true
            default: return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                 NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed,
                 NSURLErrorInternationalRoamingOff, NSURLErrorCannotLoadFromNetwork,
                 NSURLErrorSecureConnectionFailed:
                return true
            default:
                break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            switch Int32(nsError.code) {
            case ETIMEDOUT, ENETDOWN, ENETUNREACH, EHOSTUNREACH, ECONNRESET, ECONNREFUSED, ENOTCONN:
                return true
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isConnectivityFailure(underlying)
        }
        return false
    }

    /// Maximum server-advertised retry wait accepted for inline chunk retries.
    /// Longer cooldowns fail fast and remain terminal for the current session.
    static let maximumTransientHTTPRetryDelay: TimeInterval = 8

    /// Maximum byte size fetched in one trailing-fill Range request. Keeping
    /// slices bounded avoids 50 MiB RAM spikes and 60s request timeouts while
    /// writing progress incrementally to `.partial`.
    static let trailingFillSliceBytes: Int64 = 2 * 1_024 * 1_024

    private static let deadlineOverrideLock = NSLock()
    nonisolated(unsafe) private static var stallLimitOverrideSeconds: TimeInterval?

    static func withStallLimitOverride<T>(
        _ seconds: TimeInterval,
        operation: () async throws -> T
    ) async rethrows -> T {
        let previous = deadlineOverrideLock.withLock {
            let current = stallLimitOverrideSeconds
            stallLimitOverrideSeconds = seconds
            return current
        }
        defer {
            deadlineOverrideLock.withLock {
                stallLimitOverrideSeconds = previous
            }
        }
        return try await operation()
    }

    static func makeReadDeadline(
        defaultStallLimit: TimeInterval = RangeFetchDeadline.defaultStallLimit
    ) -> RangeFetchDeadline {
        let override = deadlineOverrideLock.withLock { stallLimitOverrideSeconds }
        return RangeFetchDeadline(stallLimit: override ?? defaultStallLimit)
    }

    struct TransientHTTPFailureInfo: Sendable, Equatable {
        let retryAfter: TimeInterval?
    }

    static func transientHTTPFailure(_ error: Error) -> TransientHTTPFailureInfo? {
        if let failure = error as? HTTPResponseFailure {
            if let retryAfter = failure.retryAfter {
                guard retryAfter.isFinite, retryAfter >= 0, retryAfter <= maximumTransientHTTPRetryDelay else {
                    return nil
                }
            }
            let retryable = failure.isRetryable ?? (
                failure.isRateLimited || CloudHTTPRetryPolicy.shouldRetry(statusCode: failure.statusCode)
            )
            return retryable ? TransientHTTPFailureInfo(retryAfter: failure.retryAfter) : nil
        }
        if let mediaError = error as? RemoteMediaHTTPError {
            if let retryAfter = mediaError.retryAfter {
                guard retryAfter.isFinite, retryAfter >= 0, retryAfter <= maximumTransientHTTPRetryDelay else {
                    return nil
                }
            }
            return CloudHTTPRetryPolicy.shouldRetry(statusCode: mediaError.statusCode)
                ? TransientHTTPFailureInfo(retryAfter: mediaError.retryAfter)
                : nil
        }
        return nil
    }

    /// Computes inline retry delay for foreground chunk fetches, covering both
    /// transport drops and short retryable HTTP 429/5xx failures.
    static func foregroundRetryDelay(
        for error: Error,
        failedAttempts: Int,
        elapsed: TimeInterval,
        networkUnavailable: Bool
    ) -> TimeInterval? {
        if SourceTransportFailure.isTransportFailure(error) {
            return PlaybackChunkRetryPolicy.delay(
                isTransportFailure: true,
                failedAttempts: failedAttempts,
                elapsed: elapsed,
                networkUnavailable: networkUnavailable
            )
        }
        guard let transient = transientHTTPFailure(error), !networkUnavailable,
              let baseDelay = PlaybackChunkRetryPolicy.delay(
                isTransportFailure: true,
                failedAttempts: failedAttempts,
                elapsed: elapsed,
                networkUnavailable: false
              ) else {
            return nil
        }
        let delay = max(baseDelay, transient.retryAfter ?? 0)
        guard delay <= maximumTransientHTTPRetryDelay,
              elapsed.isFinite, elapsed >= 0,
              elapsed + delay < PlaybackChunkRetryPolicy.retryWindow else {
            return nil
        }
        return delay
    }

    /// Permanent errors and long server cooldowns poison the current session's
    /// `terminalReadError`; retryable transient 429/5xx errors without a long
    /// cooldown do not permanently kill subsequent reads on the same session.
    static func isTerminalSessionReadError(_ error: Error) -> Bool {
        if SourceManager.isMissingFileError(error) {
            return true
        }
        if error is HTTPResponseFailure || error is RemoteMediaHTTPError {
            return transientHTTPFailure(error) == nil
        }
        return false
    }

    /// Trims already-cached leading and trailing bytes from a prefetch window so
    /// non-grid-aligned seeds (e.g. `[0..256 KiB)`) never trigger overlapping
    /// duplicate Range fetches.
    static func trimmedPrefetchWindow(
        _ window: Range<Int64>,
        cachedRanges: [Range<Int64>],
        totalLength: Int64
    ) -> Range<Int64>? {
        guard totalLength > 0 else { return nil }
        var start = max(0, min(window.lowerBound, totalLength))
        var end = max(start, min(window.upperBound, totalLength))
        guard start < end else { return nil }

        let sorted = cachedRanges.sorted { $0.lowerBound < $1.lowerBound }
        for range in sorted {
            if range.upperBound <= start { continue }
            if range.lowerBound > start { break }
            start = min(end, range.upperBound)
            if start >= end { return nil }
        }
        for range in sorted.reversed() {
            if range.lowerBound >= end { continue }
            if range.upperBound < end { break }
            end = max(start, range.lowerBound)
            if start >= end { return nil }
        }
        return start < end ? start..<end : nil
    }

    /// True when an active in-flight prefetch already covers the start of `window`.
    static func hasOverlappingInFlightPrefetch(
        for window: Range<Int64>,
        inFlightRanges: [Int64: Range<Int64>]
    ) -> Bool {
        inFlightRanges.values.contains { existing in
            existing.lowerBound <= window.lowerBound && existing.upperBound > window.lowerBound
        }
    }

    /// Finds an active in-flight prefetch whose byte range covers `offset`,
    /// preferring an exact `preferredKey` match when available.
    static func matchingInFlightPrefetchKey(
        for offset: Int64,
        preferredKey: Int64,
        inFlightRanges: [Int64: Range<Int64>]
    ) -> Int64? {
        if let exact = inFlightRanges[preferredKey],
           exact.lowerBound <= offset && exact.upperBound > offset {
            return preferredKey
        }
        var bestKey: Int64?
        var bestStart: Int64 = .max
        for (key, range) in inFlightRanges where range.lowerBound <= offset && range.upperBound > offset {
            if range.lowerBound < bestStart {
                bestStart = range.lowerBound
                bestKey = key
            }
        }
        return bestKey
    }

    /// First uncached byte offset at or after `offset`, or nil when the entire
    /// remainder of the file is already cached.
    static func firstUncachedOffset(
        from offset: Int64,
        cachedRanges: [Range<Int64>],
        totalLength: Int64
    ) -> Int64? {
        guard totalLength > 0 else { return nil }
        var cursor = max(0, offset)
        guard cursor < totalLength else { return nil }
        for range in cachedRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.upperBound <= cursor { continue }
            if range.lowerBound <= cursor {
                cursor = min(totalLength, range.upperBound)
                if cursor >= totalLength { return nil }
            } else {
                break
            }
        }
        return cursor < totalLength ? cursor : nil
    }

    /// Splits a trailing fill gap into bounded contiguous byte slices.
    static func trailingFillSlices(
        offset: Int64,
        length: Int64,
        sliceBytes: Int64 = trailingFillSliceBytes
    ) -> [Range<Int64>] {
        guard offset >= 0, length > 0 else { return [] }
        let step = max(1, sliceBytes)
        guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else { return [] }
        var slices: [Range<Int64>] = []
        var cursor = offset
        while cursor < end {
            let upper = min(end, cursor + step)
            slices.append(cursor..<upper)
            cursor = upper
        }
        return slices
    }

    /// Executes a trailing fill in bounded slices, pausing for playback quiet
    /// between slices when requested and writing each slice progressively.
    static func runChunkedTrailingFill(
        offset: Int64,
        length: Int64,
        waitsForPlaybackQuiet: Bool,
        sliceBytes: Int64 = trailingFillSliceBytes,
        fetch: @Sendable (Int64, Int64, RangeFetchPriority) async throws -> Data,
        isCacheUnwritable: @Sendable () -> Bool,
        writeChunk: @Sendable (Int64, Data) -> Void
    ) async throws {
        guard offset >= 0, length > 0,
              let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
            return
        }
        let step = max(1, sliceBytes)
        var cursor = offset
        while cursor < end {
            guard !Task.isCancelled else { return }
            if waitsForPlaybackQuiet {
                await waitForPlaybackNetworkQuiet(maximumWait: .seconds(20))
                guard !Task.isCancelled else { return }
            }
            guard !isCacheUnwritable() else { return }
            let want = min(step, end - cursor)
            let data = try await fetch(cursor, want, .background)
            guard !Task.isCancelled else { return }
            guard !data.isEmpty else { return }
            writeChunk(cursor, data)
            cursor += Int64(data.count)
        }
    }
}
