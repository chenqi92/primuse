/// Decides how a full-download playback path should react when a seekable
/// local file is not available yet.
///
/// A user scrub must leave the currently playing node untouched. Recovery is
/// different: the system has already stopped that node, so silently rejecting
/// the seek would make every subsequent play command a no-op.
public enum FullDownloadSeekDecision: Sendable, Equatable {
    case proceed
    case keepCurrentPlayback
    case restartCurrentSong
}

public enum FullDownloadSeekPolicy {
    public static func decision(
        hasSeekableFile: Bool,
        isInterruptionRecovery: Bool
    ) -> FullDownloadSeekDecision {
        if hasSeekableFile {
            return .proceed
        }
        return isInterruptionRecovery ? .restartCurrentSong : .keepCurrentPlayback
    }
}

public enum RemoteRangeSeekRejectionDecision: Sendable, Equatable {
    case materializeCompleteFile
    case reportSeekUnavailable
}

/// Every remote seek without a complete cache file first asks the decoder to
/// seek through its Range InputSource. A seekable format reaches the target
/// after a few range reads, whereas completing a large lossless download
/// first keeps interruption recovery silent for tens of seconds. The Range
/// decoder never decodes and discards up to a remote target; it rejects the
/// seek instead, and only then is the complete file worth waiting for.
///
/// Cold-process restoration has no live decoder or audible position to
/// protect, so blocking the first Play on a complete download is worse than
/// restarting at the beginning. A disabled cache never persists a complete
/// file behind the user's back.
public enum RemoteSeekPreparationPolicy {
    public static func afterRangeSeekRejected(
        cacheEnabled: Bool,
        isColdSessionRestore: Bool
    ) -> RemoteRangeSeekRejectionDecision {
        if isColdSessionRestore || !cacheEnabled {
            return .reportSeekUnavailable
        }
        return .materializeCompleteFile
    }
}

public enum CompleteFileTransferOrigin: Sendable, Equatable {
    /// A path owned by a configured music-source connector. Authentication,
    /// redirects, certificate identity and endpoint trust remain connector
    /// responsibilities for the complete transfer as well as Range reads.
    case connectorPath
    /// A source-relative descriptor resolved to a URL by its connector. Its
    /// authentication, redirect and TLS context still belong to that source.
    case connectorResolvedURL
    /// An external URL embedded in a stream descriptor has no connector path
    /// that can materialize it, so it uses the generic trusted HTTP transport.
    case externalURL
}

public enum CompleteFileTransferRoute: Sendable, Equatable {
    case connector
    case genericHTTP
}

public enum CompleteFileTransferPolicy {
    public static func route(
        for origin: CompleteFileTransferOrigin
    ) -> CompleteFileTransferRoute {
        switch origin {
        case .connectorPath, .connectorResolvedURL:
            return .connector
        case .externalURL:
            return .genericHTTP
        }
    }
}

/// A configured source URL may leave its connector only when the player can
/// consume it without losing required transport context or forcing another
/// complete download through a generic session.
public enum ConfiguredSourceDirectURLPolicy {
    public static func permitsDirectURL(
        requiresCompleteLocalFile: Bool,
        usesServerTranscodedStream: Bool,
        hasMultipleConnectionRoutes: Bool,
        usesAlternateTLSIdentity: Bool
    ) -> Bool {
        !hasMultipleConnectionRoutes
            && !usesAlternateTLSIdentity
            && (!requiresCompleteLocalFile || usesServerTranscodedStream)
    }

    /// 多线路的源要不要直接取服务端转码流。
    ///
    /// 多线路的源平时留在连接器里整首取，但那样转码设置就不生效了：每首都整首下原文件，
    /// 起播要等整首下完，而队列预取那边照样在转码（同一个转码地址、同一个下载器），两边对不上。
    /// 所以按当前线路判断：线路已经定下来、投影出的端点不需要借公网主机名校验证书时，
    /// 和单线路的源一样直接取转码流；线路未定或要借身份校验的，照旧留在连接器里。
    ///
    /// - Parameter activeRouteUsesAlternateTLSIdentity: 当前线路投影出的端点要不要借公网主机名校验证书；
    ///   当前线路还没定时为 nil。
    public static func permitsRoutedTranscodedStream(
        usesServerTranscodedStream: Bool,
        activeRouteUsesAlternateTLSIdentity: Bool?
    ) -> Bool {
        guard usesServerTranscodedStream,
              let activeRouteUsesAlternateTLSIdentity else { return false }
        return !activeRouteUsesAlternateTLSIdentity
    }
}

/// When a stream with no length and no Range support (a server transcoding
/// on the fly) that is decoded while it downloads may start playing.
///
/// A download faster than playback starts after a short lead. A slower one
/// waits until what has arrived covers the shortfall over the whole song at
/// the rate seen so far: running dry mid-song can only recover by fetching
/// the whole file again, which is far worse than a few more seconds at the
/// start.
public enum ProgressiveDownloadStartPolicy {
    /// Audio that has to be on disk before playback starts.
    public static let minimumLeadSeconds: Double = 2
    /// The download rate is not trusted before it has been watched this long…
    public static let minimumObservationSeconds: Double = 1.5
    /// …unless this much audio has already arrived, which only a fast
    /// server delivers within that time.
    public static let fastStartLeadSeconds: Double = 8
    /// Headroom the download rate needs over the audio bit rate for the normal 2 s lead.
    public static let rateSafetyFactor: Double = 1.25
    /// Online bridge / paced streams often shape throughput to ~1.1× real time;
    /// once net buffer growth is positive and a 4 s cushion is on disk, start
    /// instead of buffering ~1 MiB+ for a non-existent song-wide shortfall.
    public static let pacedStreamSafetyFactor: Double = 1.08
    public static let pacedStreamLeadSeconds: Double = 4

    /// - Parameters:
    ///   - bufferedAudioBytes: audio payload received so far, without the
    ///     leading tag the stream may start with.
    ///   - downloadedBytes: every byte received so far.
    ///   - elapsedSeconds: time since the response arrived.
    ///   - firstPayload: delay after headers and size of an on-demand stream's first chunk.
    ///   - audioBytesPerSecond: how fast playback consumes the payload; nil
    ///     until the first frames have been parsed.
    ///   - expectedDuration: the song's length when known.
    public static func canStart(
        bufferedAudioBytes: Int64,
        downloadedBytes: Int64,
        elapsedSeconds: Double,
        downloadFinished: Bool,
        audioBytesPerSecond: Double?,
        expectedDuration: Double?,
        firstPayload: (delay: Double, byteCount: Int64)? = nil
    ) -> Bool {
        if downloadFinished { return true }
        guard let audioBytesPerSecond, audioBytesPerSecond.isFinite, audioBytesPerSecond > 0,
              elapsedSeconds.isFinite else { return false }
        let buffered = Double(max(0, bufferedAudioBytes))
        let bufferedSeconds = buffered / audioBytesPerSecond
        guard bufferedSeconds >= minimumLeadSeconds,
              elapsedSeconds >= minimumObservationSeconds || bufferedSeconds >= fastStartLeadSeconds,
              elapsedSeconds > 0 else { return false }
        let downloadRate = Double(max(0, downloadedBytes)) / elapsedSeconds
        let requiredRate = audioBytesPerSecond * rateSafetyFactor
        // A bridge can send headers before it has obtained the audio. Measure
        // subsequent throughput without counting that wait or crediting the
        // initial burst as sustained delivery.
        var sustainedRate = downloadRate
        if let firstPayload, firstPayload.delay >= minimumObservationSeconds,
           firstPayload.byteCount > 0, downloadedBytes > firstPayload.byteCount {
            let observed = elapsedSeconds - firstPayload.delay
            if observed >= minimumObservationSeconds {
                let rate = Double(downloadedBytes - firstPayload.byteCount) / observed
                sustainedRate = max(downloadRate, rate)
            }
        }
        if sustainedRate >= requiredRate { return true }
        if elapsedSeconds >= minimumObservationSeconds,
           bufferedSeconds >= pacedStreamLeadSeconds,
           sustainedRate >= audioBytesPerSecond * pacedStreamSafetyFactor {
            return true
        }
        guard let expectedDuration, expectedDuration.isFinite, expectedDuration > 0 else { return false }
        return buffered >= (requiredRate - downloadRate) * expectedDuration
    }
}

/// 服务端转码流的渐进边下边解策略。MP3、ADTS AAC 按帧同步头，Ogg Opus 按 Ogg 页解包，
/// 拿到前几秒就能开播；其它容器或已完整落盘的转码文件仍按整首路径解码。
public enum ProgressiveTranscodeFormatPolicy {
    public enum AdaptiveDeliveryMode: Equatable, Sendable {
        case useCachedCompleteFile
        case streamProgressively
        case materializeCompleteFile
    }

    public static func supportsProgressiveDecoding(fileExtension: String) -> Bool {
        switch fileExtension.lowercased() {
        case "mp3", "aac", "opus": true
        default: false
        }
    }

    public static func adaptiveDeliveryMode(
        hasCompletedFileOnDisk: Bool,
        supportsProgressive: Bool
    ) -> AdaptiveDeliveryMode {
        if hasCompletedFileOnDisk { return .useCachedCompleteFile }
        return supportsProgressive ? .streamProgressively : .materializeCompleteFile
    }
}
