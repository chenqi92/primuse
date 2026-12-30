import Foundation

/// Policy and runtime state for OpenSubsonic external/bridge tracks (such as
/// octo-fiesta Spotify/Deezer/Tidal bridges) that advertise formula-estimated
/// `size` / `Content-Length` values and enforce a single active stream per user
/// (`HTTP 409 Conflict` / `503` on concurrent Range or prewarm sockets).
public enum ExternalProgressiveStreamPolicy {
    public static let syntheticBridgeOverheadBytes: Int64 = 2_322_688
    public static let syntheticBridgeBytesPerSecond: Int64 = 40_000

    private static let bridgeTrackIDPrefixes = [
        "tr_", "ext-", "ext_", "sp:", "dz:", "td:", "yt:", "sc:", "qb:",
        "ncm_", "ncm-", "netease:", "netease_", "qq_", "qq-", "qm_", "kw_", "kg_", "mg_", "bili_", "online_", "bridge_",
    ]

    /// Returns true when a raw provider `Path` or `MediaSource.Path` points to
    /// a remote HTTP(S) upstream or `.strm` redirect rather than a local file.
    /// `Song.serverFilePath` intentionally strips URLs for credential safety,
    /// so server connectors map this signal onto `Song.isExternal = true`.
    public static func isRemoteStreamPath(_ rawPath: String?) -> Bool {
        guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return false
        }
        return trimmed.hasPrefix("http://")
            || trimmed.hasPrefix("https://")
            || trimmed.hasSuffix(".strm")
    }

    /// Identifies tracks served by an external/on-the-fly streaming bridge
    /// (OpenSubsonic `/songs/…` or Emby/Jellyfin `/items/…`) whose catalog
    /// `fileSize` is an estimate or absent and whose stream endpoint does not
    /// support concurrent or tail `Range` reads.
    public static func isBridgeOrExternalSong(_ song: Song) -> Bool {
        if song.isExternal == true { return true }
        guard song.filePath.hasPrefix("/songs/") || song.filePath.hasPrefix("/items/") else { return false }
        let fileName = (song.filePath as NSString).lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension.lowercased()
        if bridgeTrackIDPrefixes.contains(where: { stem.hasPrefix($0) }) {
            return true
        }
        if song.serverFilePath == nil,
           song.duration > 0, song.duration < 1_000_000_000,
           song.fileSize == Int64(song.duration.rounded()) * syntheticBridgeBytesPerSecond + syntheticBridgeOverheadBytes {
            return true
        }
        return false
    }

    /// Catalog `fileSize` on external bridge tracks is a worst-case estimate
    /// (often ~2.3 MB larger than the actual transcoded MP3), so completed
    /// cache files must not be rejected or deleted for being >5% shorter.
    public static func hasUntrustedCatalogFileSize(_ song: Song) -> Bool {
        isBridgeOrExternalSong(song)
    }

    public static func expectedOriginalCacheByteCount(for song: Song) -> Int64 {
        hasUntrustedCatalogFileSize(song) ? 0 : song.fileSize
    }

    public static func isOnDemandSubsonicStream(_ song: Song) -> Bool {
        song.filePath.hasPrefix("/songs/") && expectedOriginalCacheByteCount(for: song) <= 0
    }

    public static func shouldBypassHTTPRangePlayback(
        song: Song,
        tracker: ExternalSingleStreamSourceTracker = .shared
    ) -> Bool {
        if isBridgeOrExternalSong(song) { return true }
        return tracker.prefersProgressiveSingleStream(
            sourceID: song.sourceID,
            songID: song.id,
            hasServerFilePath: song.serverFilePath != nil
        )
    }

    public static func shouldSuppressSpeculativeRangePrewarm(
        song: Song,
        tracker: ExternalSingleStreamSourceTracker = .shared
    ) -> Bool {
        if isBridgeOrExternalSong(song) { return true }
        return tracker.suppressesSpeculativePrewarm(sourceID: song.sourceID)
    }

    /// Brief retry backoff when opening a progressive stream right after a
    /// track switch while a single-stream bridge is still releasing the prior
    /// socket's lock (`HTTP 409` / `503` without `Retry-After`).
    public static func transientSlotReleaseRetryDelay(
        attempt: Int,
        statusCode: Int,
        explicitRetryAfter: TimeInterval? = nil
    ) -> TimeInterval? {
        guard statusCode == 409 || statusCode == 503 else { return nil }
        guard explicitRetryAfter == nil else { return nil }
        switch attempt {
        case 0: return 0.45
        case 1: return 0.95
        default: return nil
        }
    }

    /// An upstream may need several seconds to prepare a stream. Only schedule
    /// another open during the initial ten seconds, including time spent in flight.
    public static func onDemandOpenRetryDelay(
        attempt: Int,
        elapsed: TimeInterval,
        statusCode: Int,
        explicitRetryAfter: TimeInterval? = nil
    ) -> TimeInterval? {
        guard (0..<3).contains(attempt), [408, 409, 502, 503, 504].contains(statusCode) else { return nil }
        let delay = max(TimeInterval(attempt + 1), explicitRetryAfter ?? 0)
        return elapsed + delay <= 10 ? delay : nil
    }

    public static func isStreamConflictOrBrokenRangeError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == 409 { return true }
        let text = error.localizedDescription
        if text.contains("HTTP 409") || text.contains("409: Conflict") {
            return true
        }
        if text.contains("Invalid HTTP Content-Range") {
            return true
        }
        return false
    }

    public static func isPrewarmContentionError(_ error: any Error) -> Bool {
        if isStreamConflictOrBrokenRangeError(error) { return true }
        let text = error.localizedDescription
        return text.contains("HTTP 503")
    }

    /// Bridges that advertise an overestimated `Content-Length` close the TCP
    /// stream cleanly when the real transcoded audio ends, surfacing as a
    /// truncated-body / connection-lost error even though the full duration of
    /// audio has already arrived and decoded.
    public static func isCompleteDespiteOverestimatedContentLength(
        isTruncatedTransferError: Bool,
        hasProducedAudio: Bool,
        downloadedAudioBytes: Int64,
        audioBytesPerSecond: Double?,
        expectedDuration: TimeInterval?
    ) -> Bool {
        guard isTruncatedTransferError,
              hasProducedAudio,
              downloadedAudioBytes > 0,
              let bps = audioBytesPerSecond, bps > 0,
              let duration = expectedDuration, duration > 0 else {
            return false
        }
        let decodedDuration = Double(downloadedAudioBytes) / bps
        let requiredDuration = max(1.0, min(duration * 0.96, duration - 3.0))
        return decodedDuration >= requiredDuration
    }
}

public final class ExternalSingleStreamSourceTracker: @unchecked Sendable {
    public static let shared = ExternalSingleStreamSourceTracker()
    public static let maxTrackedConflictTracks = 64

    private let lock = NSLock()
    private var pathlessSingleStreamSourceIDs: Set<String> = []
    private var fullSingleStreamSourceIDs: Set<String> = []
    private var recentConflictTracks: [String] = []
    private var prewarmSuppressedSourceIDs: Set<String> = []

    public init() {}

    public func recordRangeConflict(
        sourceID: String,
        songID: String? = nil,
        hasServerFilePath: Bool = false
    ) {
        guard !sourceID.isEmpty else { return }
        lock.lock()
        prewarmSuppressedSourceIDs.insert(sourceID)
        if let songID, !songID.isEmpty {
            if let existing = recentConflictTracks.firstIndex(of: songID) {
                recentConflictTracks.remove(at: existing)
            } else if recentConflictTracks.count >= Self.maxTrackedConflictTracks {
                recentConflictTracks.removeFirst(recentConflictTracks.count - Self.maxTrackedConflictTracks + 1)
            }
            recentConflictTracks.append(songID)
        }
        if hasServerFilePath {
            fullSingleStreamSourceIDs.insert(sourceID)
        } else {
            pathlessSingleStreamSourceIDs.insert(sourceID)
        }
        lock.unlock()
    }

    public func recordPrewarmContention(sourceID: String) {
        guard !sourceID.isEmpty else { return }
        lock.lock()
        prewarmSuppressedSourceIDs.insert(sourceID)
        lock.unlock()
    }

    public func prefersProgressiveSingleStream(
        sourceID: String,
        songID: String,
        hasServerFilePath: Bool
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if recentConflictTracks.contains(songID) { return true }
        if fullSingleStreamSourceIDs.contains(sourceID) { return true }
        if !hasServerFilePath, pathlessSingleStreamSourceIDs.contains(sourceID) {
            return true
        }
        return false
    }

    public func suppressesSpeculativePrewarm(sourceID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return prewarmSuppressedSourceIDs.contains(sourceID)
    }

    public func reset() {
        lock.lock()
        pathlessSingleStreamSourceIDs.removeAll()
        fullSingleStreamSourceIDs.removeAll()
        recentConflictTracks.removeAll()
        prewarmSuppressedSourceIDs.removeAll()
        lock.unlock()
    }
}
