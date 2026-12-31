import Foundation
import PrimuseKit

extension SourceManager {
    private static let maximumRejectedAdaptiveTranscodeEntries = 512

    private static func rejectedAdaptiveTranscodeKey(songID: String, format: StreamTranscodeFormat) -> String {
        "\(songID)\u{1F}\(format.rawValue)"
    }

    func isAdaptiveTranscodeRejected(songID: String, format: StreamTranscodeFormat) -> Bool {
        let key = Self.rejectedAdaptiveTranscodeKey(songID: songID, format: format)
        return rejectedAdaptiveTranscodeKeys.contains(key)
    }

    func noteRejectedAdaptiveTranscode(songID: String, plan: SourceTranscodePlan) {
        guard case .transcode(_, let format) = plan else { return }
        noteRejectedAdaptiveTranscode(songID: songID, format: format)
    }

    func noteRejectedAdaptiveTranscode(songID: String, format: StreamTranscodeFormat) {
        let key = Self.rejectedAdaptiveTranscodeKey(songID: songID, format: format)
        guard !rejectedAdaptiveTranscodeKeys.contains(key) else { return }
        if rejectedAdaptiveTranscodeKeys.count >= Self.maximumRejectedAdaptiveTranscodeEntries {
            rejectedAdaptiveTranscodeKeys.removeFirst(
                rejectedAdaptiveTranscodeKeys.count - Self.maximumRejectedAdaptiveTranscodeEntries + 1
            )
        }
        rejectedAdaptiveTranscodeKeys.append(key)
    }

    private func endpointRequiresConnectorBackedHTTPTransport(_ effectiveSource: MusicSource) -> Bool {
        if effectiveSource.alternateTLSValidationHostname != nil { return true }
        guard let host = effectiveSource.host,
              let url = NetworkURLBuilder.baseURL(
                  host: host,
                  scheme: effectiveSource.useSsl ? "https" : "http",
                  port: effectiveSource.port
              ) else {
            return false
        }
        if TrustedHTTPTransport.requiresPlainSocket(for: url) {
            return true
        }
        guard effectiveSource.useSsl, let endpoint = NetworkEndpointIdentity(url: url) else {
            return false
        }
        return SSLTrustStore.isTrustedSync(domain: endpoint.key)
    }

    private func candidateRequiresConnectorBackedHTTPTransport(
        _ source: MusicSource,
        candidate: SourceConnectionCandidate
    ) -> Bool {
        if source.routeUsesAlternateTLSIdentity(candidate) { return true }
        return endpointRequiresConnectorBackedHTTPTransport(source.applyingConnectionCandidate(candidate))
    }

    /// 多线路媒体服务器(Emby / Jellyfin / Plex)按当前生效线路投影判断转码流是否能直接由播放层取流:
    /// 只要当前线路(或尚未选路时的任一候选线路)不需要借备用公网主机名校验证书、不需要私有连接器证书/明文通道,就与单线路一致允许服务端转码。
    func requiresConnectorBackedHTTPTransportForTranscoding(for source: MusicSource) -> Bool {
        if source.routesThroughConnector {
            let candidates = source.connectionCandidates
            if let activeKind = activeConnectionRoutes[source.id],
               let candidate = candidates.first(where: { $0.kind == activeKind }) {
                return candidateRequiresConnectorBackedHTTPTransport(source, candidate: candidate)
            }
            if !candidates.isEmpty {
                return candidates.allSatisfy {
                    candidateRequiresConnectorBackedHTTPTransport(source, candidate: $0)
                }
            }
        }
        return endpointRequiresConnectorBackedHTTPTransport(source)
    }

    /// 只对支持服务端转码的来源返回非 `.original`。所有判定条件都在
    /// `AdaptiveStreamQualityPolicy` 这个纯函数里, 取流路由与 URL 拼装
    /// 共用同一个结论, 不会各算各的。
    func transcodePlan(for song: Song, source: MusicSource, settings: PlaybackSettings? = nil) -> SourceTranscodePlan {
        guard Self.supportsAdaptiveTranscoding(source.type) else { return .original }
        if source.type.isMediaServer, requiresConnectorBackedHTTPTransportForTranscoding(for: source) {
            return .original
        }
        let settings = settings ?? PlaybackSettings.load()
        let format = settings.streamTranscodeFormat
        if isAdaptiveTranscodeRejected(songID: song.id, format: format) {
            return .original
        }
        if source.type.isSubsonicFamily,
           SubsonicSource.requiresServerTranscode(song.fileFormat),
           !song.isCueTrack {
            return .transcode(bitRateKbps: SubsonicSource.transcodeBitRate, format: format)
        }
        guard settings.wifiStreamQuality != .original
                || settings.cellularStreamQuality != .original else {
            return .original
        }
        let monitor = NetworkMonitor.shared
        return AdaptiveStreamQualityPolicy.plan(
            wifiPreference: settings.wifiStreamQuality,
            cellularPreference: settings.cellularStreamQuality,
            isExpensive: monitor.isExpensive,
            isConstrained: monitor.isConstrained,
            underlyingCellularOnly: monitor.routePathCondition.underlyingCellularOnly,
            formatIsLossless: song.codecFormat.isLossless,
            formatRequiresCompleteLocalFile: (song.isDiscImageTrack || FileFormatRouter.requiresCompleteLocalFile(song.audioDecodingFormat)),
            isCueTrack: song.isCueTrack,
            sourceBitRateKbps: song.bitRate,
            fileSize: song.fileSize,
            duration: song.duration,
            transcodeFormat: format
        )
    }

    static func isCellularStreamQualityActive() -> Bool {
        let monitor = NetworkMonitor.shared
        return monitor.isExpensive
            || monitor.isConstrained
            || monitor.routePathCondition.underlyingCellularOnly
    }

    func supportsUserAdaptiveStreamQuality(for song: Song, source: MusicSource) -> Bool {
        guard Self.supportsAdaptiveTranscoding(source.type) else { return false }
        if source.type.isMediaServer, requiresConnectorBackedHTTPTransportForTranscoding(for: source) {
            return false
        }
        if source.type.isSubsonicFamily,
           SubsonicSource.requiresServerTranscode(song.fileFormat) {
            return false
        }
        guard song.duration.isFinite, song.duration > 0,
              !song.isCueTrack,
              !song.isDiscImageTrack,
              !FileFormatRouter.requiresCompleteLocalFile(song.audioDecodingFormat) else {
            return false
        }
        return true
    }

    func transcodePlan(for song: Song, settings: PlaybackSettings? = nil) async -> SourceTranscodePlan {
        guard let source = (try? await sourcesProvider())?
            .first(where: { $0.id == song.sourceID && !$0.isDeleted }) else {
            return .original
        }
        return transcodePlan(for: song, source: source, settings: settings)
    }

    /// 服务端转码产物的落盘位置。
    nonisolated static func adaptiveTranscodeDirectoryURL() -> URL {
        FileManager.default.primuseDirectoryURL(for: .cachesDirectory)
            .appendingPathComponent(
                AdaptiveStreamQualityPolicy.transcodeCacheDirectoryName,
                isDirectory: true
            )
    }

    func adaptiveTranscodeFileURL(for song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> URL {
        let directory = Self.adaptiveTranscodeDirectoryURL()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(
            AdaptiveStreamQualityPolicy.transcodeFileName(
                songID: song.id,
                bitRateKbps: bitRateKbps,
                format: format
            )
        )
    }

    func completedAdaptiveTranscodeURL(for song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> URL? {
        let url = Self.adaptiveTranscodeFileURL(song: song, bitRateKbps: bitRateKbps, format: format)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private nonisolated static func adaptiveTranscodeFileURL(
        song: Song,
        bitRateKbps: Int,
        format: StreamTranscodeFormat = .mp3
    ) -> URL {
        adaptiveTranscodeDirectoryURL().appendingPathComponent(
            AdaptiveStreamQualityPolicy.transcodeFileName(
                songID: song.id,
                bitRateKbps: bitRateKbps,
                format: format
            )
        )
    }

    private var inFlightAdaptiveTranscodeName: String? {
        adaptiveTranscodeMaterialization?.name
    }

    func materializeAdaptiveTranscode(
        song: Song,
        bitRateKbps: Int,
        streamURL: URL,
        sourceStreamEpoch: UInt64,
        cancelWithCaller: Bool = false,
        isForeground: Bool = true
    ) async -> URL? {
        let format = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: streamURL).transcodedFormat ?? .mp3
        let destination = adaptiveTranscodeFileURL(for: song, bitRateKbps: bitRateKbps, format: format)
        let name = destination.lastPathComponent
        if FileManager.default.fileExists(atPath: destination.path) {
            if isForeground { lastServedAdaptiveTranscodeName = name }
            return destination
        }
        if let existing = adaptiveTranscodeMaterialization {
            if existing.name == name,
               !existing.task.isCancelled,
               !existing.control.isCancellationRequested {
                if isForeground { existing.control.markForeground() }
                let joined = await withTaskCancellationHandler {
                    await existing.task.value
                } onCancel: {
                    guard cancelWithCaller else { return }
                    existing.control.cancel()
                    existing.task.cancel()
                }
                if isForeground, joined != nil {
                    lastServedAdaptiveTranscodeName = name
                }
                return joined
            }
            if !isForeground,
               existing.control.isForeground,
               !existing.task.isCancelled,
               !existing.control.isCancellationRequested {
                plog("⏩ Transcode prefetch yielded to active foreground materialization: '\(song.title)'")
                return nil
            }
            existing.control.cancel()
            existing.task.cancel()
        }
        pruneAdaptiveTranscodeCache(alsoKeeping: [name])
        let maximumBytes = AdaptiveStreamQualityPolicy.maximumTranscodedTransferBytes(
            bitRateKbps: bitRateKbps,
            duration: song.duration
        )
        let sourceID = song.sourceID
        let control = StreamingDownloadSessionControl(isForeground: isForeground)
        nonisolated(unsafe) var rejectedPayload = false
        let task = Task<URL?, Never> {
            do {
                return try await StreamingDownloadDecoder.materializeCompleteFile(
                    from: streamURL,
                    to: destination,
                    maximumDownloadBytes: Int(clamping: maximumBytes),
                    sourceID: sourceID,
                    streamEpoch: sourceStreamEpoch,
                    control: control
                )
            } catch {
                if error is TranscodedPayloadRejectedError {
                    rejectedPayload = true
                }
                if !(error is CancellationError) {
                    plog("⚠️ Transcode materialization failed for '\(song.title)': \(error.localizedDescription)")
                }
                return nil
            }
        }
        adaptiveTranscodeMaterialization = (name, task, control)
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            guard cancelWithCaller else { return }
            control.cancel()
            task.cancel()
        }
        // 快速切换后可能又回到同一码率，只能清除这一轮自己的下载。
        if adaptiveTranscodeMaterialization?.control === control {
            adaptiveTranscodeMaterialization = nil
        }
        if rejectedPayload {
            noteRejectedAdaptiveTranscode(songID: song.id, format: format)
        }
        if result != nil, isForeground {
            lastServedAdaptiveTranscodeName = name
        }
        return result
    }

    func cancelAdaptiveTranscodeMaterialization(named name: String) {
        guard let existing = adaptiveTranscodeMaterialization, existing.name == name else { return }
        existing.control.cancel()
        existing.task.cancel()
    }

    func adaptiveTranscodeFileName(for song: Song, bitRateKbps: Int, format: StreamTranscodeFormat = .mp3) -> String {
        AdaptiveStreamQualityPolicy.transcodeFileName(songID: song.id, bitRateKbps: bitRateKbps, format: format)
    }

    func prefetchAdaptiveTranscode(
        song: Song,
        source: MusicSource,
        bitRateKbps: Int,
        format: StreamTranscodeFormat
    ) async {
        guard !isAdaptiveTranscodeRejected(songID: song.id, format: format) else { return }
        if let existing = adaptiveTranscodeMaterialization,
           existing.control.isForeground,
           !existing.task.isCancelled,
           !existing.control.isCancellationRequested {
            return
        }
        let destination = adaptiveTranscodeFileURL(for: song, bitRateKbps: bitRateKbps, format: format)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        guard !(await playbackSourceEndpointsAreUnavailable(sourceID: source.id)) else { return }
        let conn = connector(for: source)
        guard let adaptive = conn as? any NetworkAdaptiveTranscodingConnector else { return }
        do {
            try Task.checkCancellation()
            try await conn.connect()
            if requiresConnectorBackedHTTPTransportForTranscoding(for: source) { return }
            let streamEpoch = CloudPlaybackSource.streamEpochTicket(sourceID: source.id)
            guard let streamURL = try await adaptive.streamingURL(
                for: song.filePath,
                transcode: .transcode(bitRateKbps: bitRateKbps, format: format)
            ) else { return }
            try Task.checkCancellation()
            plog("⏩ Transcode prefetch: '\(song.title)' @\(bitRateKbps)kbps")
            _ = await materializeAdaptiveTranscode(
                song: song,
                bitRateKbps: bitRateKbps,
                streamURL: streamURL,
                sourceStreamEpoch: streamEpoch,
                isForeground: false
            )
        } catch {
            if !(error is CancellationError) {
                plog("⚠️ Transcode prefetch failed for '\(song.title)': \(error.localizedDescription)")
            }
        }
    }

    func pruneAdaptiveTranscodeCache(alsoKeeping names: Set<String>) {
        var protectedNames = names
        if let inFlight = inFlightAdaptiveTranscodeName {
            protectedNames.insert(inFlight)
        }
        if let lastServed = lastServedAdaptiveTranscodeName {
            protectedNames.insert(lastServed)
        }
        let keeping = protectedNames
        Task.detached(priority: .utility) {
            Self.pruneAdaptiveTranscodeCache(keeping: keeping)
        }
    }

    nonisolated static func pruneAdaptiveTranscodeCache(keeping protectedNames: Set<String> = []) {
        let directory = adaptiveTranscodeDirectoryURL()
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var records: [AdaptiveTranscodeFileRecord] = []
        records.reserveCapacity(entries.count)
        for entry in entries {
            let values = try? entry.resourceValues(
                forKeys: [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
            )
            let byteCount = Int64(values?.fileSize ?? 0)
            let accessed = values?.contentAccessDate
                ?? values?.contentModificationDate
                ?? Date(timeIntervalSince1970: 0)
            records.append(
                AdaptiveTranscodeFileRecord(
                    name: entry.lastPathComponent,
                    byteCount: byteCount,
                    lastAccessedAt: accessed
                )
            )
        }
        let victims = AdaptiveStreamQualityPolicy.filesToEvict(records, keeping: protectedNames)
        for victim in victims {
            try? manager.removeItem(at: directory.appendingPathComponent(victim))
        }
    }

    func canAutomaticallyMaterializeOriginalCache(
        for song: Song,
        source: MusicSource,
        connector: any MusicSourceConnector
    ) -> Bool {
        song.fileSize > 0
            || song.isStreamDescriptor
            || source.type == .local
            || source.type == .appleMusicLibrary
            || connector is OneDriveSource
            || connector is any RemoteFileSizeProvidingConnector
    }
}
