@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import PrimuseKit

final class StreamingDownloadSessionControl: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancellationHandler: (@Sendable () -> Void)?
    private var cancellationRequested = false
    private var finished = false
    private var foreground: Bool
    private var keepAliveOnConsumerTermination = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(isForeground: Bool = false) {
        self.foreground = isForeground
    }

    var isForeground: Bool { lock.withLock { foreground } }
    var isCancellationRequested: Bool { lock.withLock { cancellationRequested } }
    var keepsSessionAliveOnConsumerTermination: Bool {
        get { lock.withLock { keepAliveOnConsumerTermination } }
        set { lock.withLock { keepAliveOnConsumerTermination = newValue } }
    }

    func markForeground() { lock.withLock { foreground = true } }

    func install(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = cancellationRequested || finished
        if !finished {
            self.task = task
        }
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let task = task
        let cancellationHandler = cancellationHandler
        lock.unlock()
        cancellationHandler?()
        task?.cancel()
    }

    func installCancellationHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        let shouldCancel = cancellationRequested || finished
        if !finished {
            cancellationHandler = handler
        }
        lock.unlock()
        if shouldCancel {
            handler()
        }
    }

    func waitForTermination() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        task = nil
        cancellationHandler = nil
        let waiters = waiters
        self.waiters.removeAll(keepingCapacity: false)
        lock.unlock()
        waiters.forEach { $0.resume() }
    }
}

/// Remote stream download & progressive decode fallback (SFBAudioEngine or FFmpeg).
/// Normal HTTP(S) playback prefers `CloudPlaybackSource.makeHTTPInputSource`
/// when `Range` reads and file length are reliable; dynamic/external streams
/// and unknown-length URLs stream progressively or materialize here.
final class StreamingDownloadDecoder: Sendable {
    let retainedTransfers = RetainedProgressiveTransferStore()

    func canDecode(url: URL) -> Bool {
        url.scheme == "http" || url.scheme == "https"
    }

    // MARK: - 整份下载

    /// Downloads the whole response, noting each arriving chunk as a transfer
    /// from `sourceID`. The player waits for the first buffer only until the
    /// source stops sending, so a server that transcodes slower than a minute
    /// per file still starts instead of being skipped as a timeout.
    private static func downloadReportingTransfer(
        from url: URL,
        session: URLSession,
        maximumDownloadBytes: Int?,
        sourceID: String?
    ) async throws -> (URL, URLResponse) {
        // OneDrive 个人版 CDN(microsoftpersonalcontent.com)对非浏览器
        // User-Agent 的整文件下载会限速到 ~1-2MB/s,大文件因此拖到几十秒
        // 才下完(首缓冲超时)。带上浏览器 UA 后下载速度对齐网页端。
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if TrustedHTTPTransport.requiresPlainSocket(for: url) {
            // The plain socket client treats the request timeout as the limit
            // for the whole transfer; match the session's resource limit.
            // A stalled transfer is still cut short by the first-buffer wait.
            request.timeoutInterval = 600
        }
        let observer: (@Sendable (Int) -> Void)? = sourceID.map { id in
            { @Sendable (_: Int) in CloudPlaybackSource.noteTransferSucceeded(sourceID: id) }
        }
        let load: () async throws -> (URL, URLResponse) = {
            try await TrustedHTTPTransport.DownloadProgress.$observer.withValue(observer) {
                try await TrustedHTTPTransport.mediaDownload(
                    for: request,
                    session: session,
                    maximumRangedBodyBytes: maximumDownloadBytes,
                    wholeResponsePrefixLimit: nil
                )
            }
        }
        if sourceID == AudioPlayerService.dlnaSourceID {
            return try await TrustedHTTPTransport.withCredentialFreeDLNAMediaAccess(initialURL: url, operation: load)
        }
        return try await load()
    }

    /// Reopen a rejected request before decoding any audio. A progressive
    /// transfer must never append a second response to the first one's bytes.
    private struct StreamOpening: Sendable {
        let sourceID: String?
        let streamEpoch: UInt64?
        let isOnDemand: Bool
        let startedAt = ProcessInfo.processInfo.systemUptime

        func waitForRetry(after error: RemoteMediaHTTPError, attempt: Int) async throws {
            let delay: TimeInterval?
            if isOnDemand {
                delay = ExternalProgressiveStreamPolicy.onDemandOpenRetryDelay(
                    attempt: attempt, elapsed: ProcessInfo.processInfo.systemUptime - startedAt,
                    statusCode: error.statusCode, explicitRetryAfter: error.retryAfter
                )
            } else {
                delay = ExternalProgressiveStreamPolicy.transientSlotReleaseRetryDelay(
                    attempt: attempt, statusCode: error.statusCode, explicitRetryAfter: error.retryAfter
                )
            }
            guard let delay else { throw error }
            plog("⏳ StreamingDecoder: HTTP \(error.statusCode) on open; retrying in \(String(format: "%.2f", delay))s")
            try await Task.sleep(for: .seconds(delay))
            try Task.checkCancellation()
            try StreamingDownloadDecoder.ensureCurrentStreamEpoch(sourceID: sourceID, streamEpoch: streamEpoch)
        }
    }

    /// Downloads and decodes a remote URL (progressively for MP3/AAC/Opus when allowed).
    func decode(
        from url: URL,
        outputFormat: AVAudioFormat,
        cacheFileURL: URL? = nil,
        fileExtension: String? = nil,
        maximumDownloadBytes: Int? = nil,
        sourceID: String? = nil,
        streamEpoch: UInt64? = nil,
        sessionControl: StreamingDownloadSessionControl? = nil,
        completedFileProvider: (@Sendable () async throws -> URL)? = nil,
        removesDestinationOnDecodeFailure: Bool = false,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)? = nil,
        allowsProgressiveDecoding: Bool = false,
        isOnDemandStream: Bool = false,
        expectedDuration: TimeInterval? = nil
    ) -> AudioBufferStream {
        let control = sessionControl ?? StreamingDownloadSessionControl()
        return AudioBufferStreamFactory.make { continuation in
            let task = Task {
                defer { control.finish() }
                let tempPath = NSTemporaryDirectory() + "primuse_dl_\(UUID().uuidString)"
                let tempURL = URL(fileURLWithPath: tempPath)

                do {
                    if let completedFileProvider {
                        let ready = try await completedFileProvider()
                        try Task.checkCancellation()
                        try Self.ensureCurrentStreamEpoch(
                            sourceID: sourceID,
                            streamEpoch: streamEpoch
                        )
                        _ = try await Self.decodeCompleteFile(
                            at: ready,
                            outputFormat: outputFormat,
                            fileExtension: fileExtension,
                            removesFileOnZeroOutputFailure: removesDestinationOnDecodeFailure,
                            onResolveSourceLength: onResolveSourceLength,
                            continuation: continuation
                        )
                        continuation.finish()
                        return
                    }

                    let resolvedExtension = (fileExtension ?? url.pathExtension).lowercased()
                    let opening = StreamOpening(sourceID: sourceID, streamEpoch: streamEpoch, isOnDemand: isOnDemandStream)
                    if allowsProgressiveDecoding,
                       Self.decodesProgressively(fileExtension: resolvedExtension, url: url) {
                        do {
                            try await self.decodeProgressively(
                                from: url,
                                fileExtension: resolvedExtension,
                                outputFormat: outputFormat,
                                cacheFileURL: cacheFileURL,
                                maximumDownloadBytes: maximumDownloadBytes,
                                opening: opening,
                                removesDestinationOnDecodeFailure: removesDestinationOnDecodeFailure,
                                expectedDuration: expectedDuration,
                                control: control,
                                onResolveSourceLength: onResolveSourceLength,
                                continuation: continuation
                            )
                            continuation.finish()
                            return
                        } catch ProgressiveDownloadFallback.completeDownloadRequired {
                            plog("↳ StreamingDecoder: progressive start unavailable; downloading the whole file")
                        }
                    }

                    // Step 1: Download the complete file
                    try Self.ensureCurrentStreamEpoch(
                        sourceID: sourceID,
                        streamEpoch: streamEpoch
                    )
                    let config = URLSessionConfiguration.default
                    config.timeoutIntervalForRequest = 30
                    config.timeoutIntervalForResource = 600
                    let session = SourceRequestSession(TrustedHTTPTransport.makeMediaSession(configuration: config))
                    control.installCancellationHandler {
                        session.invalidateAndCancel()
                    }
                    defer { session.finishTasksAndInvalidate() }

                    plog("🌊 StreamingDecoder: downloading from \(url.host ?? "?")")
                    let startTime = CFAbsoluteTimeGetCurrent()

                    var attempt = 0
                    let http: HTTPURLResponse
                    while true {
                        do {
                            let (downloadedURL, response) = try await session.withSession {
                                try await Self.downloadReportingTransfer(
                                    from: url,
                                    session: $0,
                                    maximumDownloadBytes: maximumDownloadBytes,
                                    sourceID: sourceID
                                )
                            }
                            defer { try? FileManager.default.removeItem(at: downloadedURL) }
                            let validated = try Self.validatedDownloadResponse(response)
                            try FileManager.default.moveItem(at: downloadedURL, to: tempURL)
                            http = validated
                            break
                        } catch let error as RemoteMediaHTTPError where opening.isOnDemand {
                            try await opening.waitForRetry(after: error, attempt: attempt)
                            attempt += 1
                        }
                    }

                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    let fileSize = (try? FileManager.default.attributesOfItem(atPath: tempPath)[.size] as? Int64) ?? 0
                    plog("🌊 StreamingDecoder: downloaded \(fileSize / 1024)KB in \(String(format: "%.1f", elapsed))s")

                    if fileSize < 4096, let handle = try? FileHandle(forReadingFrom: tempURL) {
                        let head = try? handle.read(upToCount: 80)
                        try? handle.close()
                        if let head {
                            let preview = String(data: head, encoding: .utf8)?
                                .replacingOccurrences(of: "\n", with: "\\n")
                                ?? head.map { String(format: "%02x", $0) }.joined()
                            plog("🌊 StreamingDecoder: head80=\(preview.prefix(120))")
                        }
                    }

                    try Task.checkCancellation()
                    try Self.ensureCurrentStreamEpoch(sourceID: sourceID, streamEpoch: streamEpoch)
                    if http.expectedContentLength > 0, fileSize < http.expectedContentLength {
                        throw URLError(.networkConnectionLost)
                    }
                    let validation = try Self.validateDownloadedMediaPayload(
                        at: tempURL,
                        response: http,
                        contentType: http.value(forHTTPHeaderField: "Content-Type"),
                        byteCount: fileSize,
                        declaredExtension: resolvedExtension,
                        isTranscode: removesDestinationOnDecodeFailure
                    )

                    let ext = validation.effectiveExtension
                    let typedTempURL: URL
                    if !ext.isEmpty {
                        let typedPath = tempPath + ".\(ext)"
                        try FileManager.default.moveItem(at: tempURL, to: URL(fileURLWithPath: typedPath))
                        typedTempURL = URL(fileURLWithPath: typedPath)
                    } else {
                        typedTempURL = tempURL
                    }

                    let decoder = await FileFormatRouter.decoder(for: typedTempURL)
                    guard decoder is FFmpegAudioDecoder || decoder.canDecode(url: typedTempURL) else {
                        throw AudioDecoderError.unsupportedFormat(ext)
                    }

                    let defersCloseDelimitedVerify = http.expectedContentLength <= 0 && (expectedDuration ?? 0) > 0
                    let cacheExistedBefore = cacheFileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                    let decodingURL: URL
                    if let cacheURL = cacheFileURL, !defersCloseDelimitedVerify {
                        do {
                            try Task.checkCancellation()
                            try Self.installCacheFile(from: typedTempURL, to: cacheURL, sourceID: sourceID, streamEpoch: streamEpoch)
                            decodingURL = cacheURL
                            plog("🌊 DownloadDecoder: materialized cache before decode → \(cacheURL.lastPathComponent)")
                        } catch {
                            decodingURL = typedTempURL
                            plog("⚠️ DownloadDecoder early cache move failed; using temp file: \(error.localizedDescription)")
                        }
                    } else {
                        decodingURL = typedTempURL
                    }

                    let newlyInstalledCache = cacheFileURL != nil
                        && !cacheExistedBefore
                        && decodingURL.standardizedFileURL == cacheFileURL?.standardizedFileURL
                    let decodedStats = try await Self.decodeCompleteFile(
                        at: decodingURL,
                        outputFormat: outputFormat,
                        fileExtension: ext,
                        removesFileOnZeroOutputFailure: (removesDestinationOnDecodeFailure || newlyInstalledCache)
                            && decodingURL.standardizedFileURL == cacheFileURL?.standardizedFileURL,
                        onResolveSourceLength: defersCloseDelimitedVerify ? nil : onResolveSourceLength,
                        continuation: continuation
                    )

                    let observedDuration = decodedStats.decodedDuration > 0
                        ? decodedStats.decodedDuration
                        : decodedStats.probedDuration
                    if Self.isCloseDelimitedTruncatedTransfer(
                        expectedContentLength: http.expectedContentLength,
                        expectedDuration: expectedDuration,
                        decodedDuration: observedDuration
                    ) {
                        plog("⚠️ DownloadDecoder: close-delimited stream truncated; skipping cache & duration writeback")
                        if decodingURL.standardizedFileURL != cacheFileURL?.standardizedFileURL {
                            try? FileManager.default.removeItem(at: decodingURL)
                        }
                    } else {
                        if defersCloseDelimitedVerify, let resolved = observedDuration, resolved > 0 {
                            onResolveSourceLength?(resolved)
                        }
                        if let cacheURL = cacheFileURL {
                            if decodingURL.standardizedFileURL != cacheURL.standardizedFileURL {
                                try Task.checkCancellation()
                                try Self.installCacheFile(from: decodingURL, to: cacheURL, sourceID: sourceID, streamEpoch: streamEpoch)
                            }
                        } else {
                            try? FileManager.default.removeItem(at: decodingURL)
                        }
                    }

                    continuation.finish()
                } catch {
                    try? FileManager.default.removeItem(at: tempURL)
                    for suffix in Set([(fileExtension ?? url.pathExtension).lowercased(), "mp3", "flac", "wav", "m4a", "aac", "ogg"])
                        where !suffix.isEmpty {
                        try? FileManager.default.removeItem(at: URL(fileURLWithPath: tempPath + ".\(suffix)"))
                    }
                    if Task.isCancelled || error is CancellationError {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        plog("⚠️ DownloadDecoder failed: \(error.localizedDescription)")
                        await SSLTrustStore.shared.handleSSLErrorIfNeeded(error)
                        continuation.finish(throwing: error)
                    }
                }
            }
            control.install(task)
            continuation.onTermination = { _ in
                if control.keepsSessionAliveOnConsumerTermination { task.cancel() } else { control.cancel() }
            }
        }
    }

    static func validatedDownloadResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            throw RemoteMediaHTTPError(
                service: "HTTP media", statusCode: http.statusCode,
                retryAfter: RemoteMediaHTTPError.retryDelay(from: http)
            )
        }
        return http
    }

    @discardableResult
    private static func decodeCompleteFile(
        at fileURL: URL,
        outputFormat: AVAudioFormat,
        fileExtension: String?,
        removesFileOnZeroOutputFailure: Bool,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?,
        continuation: AudioBufferStream.Continuation
    ) async throws -> (decodedDuration: TimeInterval, probedDuration: TimeInterval?) {
        let ext = (fileExtension ?? fileURL.pathExtension).lowercased()
        var yieldedBuffers = 0
        var yieldedFrames: Int64 = 0
        var probedDuration: TimeInterval?
        do {
            let decoder = await FileFormatRouter.decoder(for: fileURL)
            guard decoder is FFmpegAudioDecoder || decoder.canDecode(url: fileURL) else {
                throw AudioDecoderError.unsupportedFormat(ext)
            }
            if let info = try? await decoder.fileInfo(for: fileURL), info.duration > 0 {
                probedDuration = info.duration
                onResolveSourceLength?(info.duration)
            }
            plog("🎚 Transcode: decoding prepared .\(ext) via \(String(describing: type(of: decoder)))")
            do {
                for try await buffer in decoder.decode(from: fileURL, outputFormat: outputFormat) {
                    try Task.checkCancellation()
                    yieldedBuffers += 1
                    yieldedFrames += Int64(buffer.frameLength)
                    try await AudioBufferStreamFactory.yieldWithBackpressure(buffer, to: continuation)
                }
            } catch {
                let fallback = FFmpegAudioDecoder()
                let fallbackCanDecode = (try? await fallback.canDecodeAsync(url: fileURL)) ?? true
                guard yieldedBuffers == 0,
                      !(decoder is FFmpegAudioDecoder),
                      fallbackCanDecode else { throw error }
                plog("↳ Transcode: native open failed; retrying with FFmpeg")
                if let info = try? await fallback.fileInfo(for: fileURL), info.duration > 0 {
                    probedDuration = info.duration
                    onResolveSourceLength?(info.duration)
                }
                for try await buffer in fallback.decode(from: fileURL, outputFormat: outputFormat) {
                    try Task.checkCancellation()
                    yieldedBuffers += 1
                    yieldedFrames += Int64(buffer.frameLength)
                    try await AudioBufferStreamFactory.yieldWithBackpressure(buffer, to: continuation)
                }
            }
            let decodedSeconds = outputFormat.sampleRate > 0 ? Double(yieldedFrames) / outputFormat.sampleRate : 0
            return (decodedSeconds, probedDuration)
        } catch {
            // 一个字节都没解出来就失败 —— 这份文件是坏的(或格式对不上)。
            // 转码产物是「存在即完整」, 留着会被后续每次播放反复命中,
            // 所以就地删掉, 下次重新取。取消不算失败。
            if removesFileOnZeroOutputFailure,
               yieldedBuffers == 0,
               !(error is CancellationError),
               !Task.isCancelled {
                try? FileManager.default.removeItem(at: fileURL)
                plog("🗑 Transcode: removed undecodable file \(fileURL.lastPathComponent)")
            }
            throw error
        }
    }

    static func ensureCurrentStreamEpoch(
        sourceID: String?,
        streamEpoch: UInt64?
    ) throws {
        guard let sourceID, let streamEpoch else { return }
        guard CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: sourceID,
            ticket: streamEpoch
        ) else { throw CancellationError() }
    }

    static func installCacheFile(
        from source: URL,
        to target: URL,
        sourceID: String?,
        streamEpoch: UInt64?
    ) throws {
        if let sourceID, let streamEpoch {
            guard try CloudPlaybackSource.withCurrentStreamEpoch(
                sourceID: sourceID,
                epoch: streamEpoch,
                {
                    try OfflineCacheAtomicReplacement.install(
                        source: source,
                        target: target,
                        move: true
                    )
                    return ()
                }
            ) != nil else { throw CancellationError() }
            return
        }
        try OfflineCacheAtomicReplacement.install(
            source: source,
            target: target,
            move: true
        )
    }

    // MARK: - 边下边解(长度未知的 MP3 / ADTS AAC / Ogg Opus)

    private static let progressiveChunkBytes = 64 * 1_024
    private static let progressiveFlushBytes = 4 * 1_024

    /// 支持流式分帧/分页的流(MP3 / ADTS AAC / Ogg Opus)边下边解(含已授权公网明文 HTTP)。
    static func decodesProgressively(fileExtension: String, url: URL) -> Bool {
        ProgressiveTranscodeFormatPolicy.supportsProgressiveDecoding(fileExtension: fileExtension)
            && (url.scheme == "http" || url.scheme == "https")
    }

    private func decodeProgressively(
        from url: URL,
        fileExtension: String,
        outputFormat: AVAudioFormat,
        cacheFileURL: URL?,
        maximumDownloadBytes: Int?,
        opening: StreamOpening,
        removesDestinationOnDecodeFailure: Bool,
        expectedDuration: TimeInterval?,
        control: StreamingDownloadSessionControl,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?,
        continuation: AudioBufferStream.Continuation
    ) async throws {
        try Self.ensureCurrentStreamEpoch(sourceID: opening.sourceID, streamEpoch: opening.streamEpoch)
        let ext = fileExtension.isEmpty ? "mp3" : fileExtension.lowercased()
        let fileURL = URL(fileURLWithPath: NSTemporaryDirectory() + "primuse_pdl_\(UUID().uuidString).\(ext)")
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            throw URLError(.cannotCreateFile)
        }
        let retainKey: ProgressiveTransferKey? = if removesDestinationOnDecodeFailure,
            let cacheFileURL, let sourceID = opening.sourceID, let streamEpoch = opening.streamEpoch {
            ProgressiveTransferKey(
                sourceID: sourceID, streamEpoch: streamEpoch, destinationURL: cacheFileURL, fileExtension: ext
            )
        } else { nil }
        let retained = RetainedProgressiveTransfer(
            key: retainKey, streamURL: url, fileURL: fileURL, cacheFileURL: cacheFileURL,
            fileExtension: ext, sourceID: opening.sourceID, streamEpoch: opening.streamEpoch,
            removesDestinationOnDecodeFailure: removesDestinationOnDecodeFailure,
            expectedDuration: expectedDuration, isOnDemand: opening.isOnDemand
        )
        let expectedTranscodeFormat = removesDestinationOnDecodeFailure ? StreamTranscodeFormat(rawValue: ext) : nil
        if retainKey != nil {
            retainedTransfers.store(retained)
            control.keepsSessionAliveOnConsumerTermination = true
            let store = retainedTransfers
            control.installCancellationHandler { store.discard(ifSameAs: retained) }
        } else {
            control.installCancellationHandler { retained.invalidate() }
        }
        let producer = Task {
            defer { retained.downloadControl.finish() }
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = min(6 * 60 * 60, max(600, (expectedDuration ?? 0) * 4))
            let session = SourceRequestSession(TrustedHTTPTransport.makeMediaSession(configuration: config))
            retained.downloadControl.installCancellationHandler { session.invalidateAndCancel() }
            defer { session.finishTasksAndInvalidate() }
            await Self.runProgressiveDownload(
                url: url, session: session, fileURL: fileURL, maximumBytes: maximumDownloadBytes,
                expectedTranscodeFormat: expectedTranscodeFormat, opening: opening, transfer: retained.state
            )
        }
        retained.downloadControl.install(producer)
        plog("🌊 StreamingDecoder: progressive .\(ext) download from \(url.host ?? "?")")
        do {
            try await Self.decodeGrowingFile(
                transfer: retained, outputFormat: outputFormat,
                onResolveSourceLength: onResolveSourceLength, skipStartupHold: false, continuation: continuation
            )
            if retainKey != nil { retainedTransfers.discard(ifSameAs: retained) } else { retained.invalidate() }
            await retained.downloadControl.waitForTermination()
        } catch {
            if retainKey == nil || control.isCancellationRequested {
                if retainKey != nil { retainedTransfers.discard(ifSameAs: retained) } else { retained.invalidate() }
                await retained.downloadControl.waitForTermination()
            } else if !(error is CancellationError) && !Task.isCancelled {
                control.keepsSessionAliveOnConsumerTermination = false
                retainedTransfers.discard(ifSameAs: retained)
            }
            throw error
        }
    }

    /// 下载端: 把响应按到达顺序追加进文件, 不受解码节奏牵制。失败记进 `transfer`,
    /// 由解码端决定是放完已到的部分再报错, 还是改走整份下载。
    private static func runProgressiveDownload(
        url: URL,
        session: SourceRequestSession,
        fileURL: URL,
        maximumBytes: Int?,
        expectedTranscodeFormat: StreamTranscodeFormat?,
        opening: StreamOpening,
        transfer: ProgressiveDownloadState
    ) async {
        // 算作播放在用的网络读取: 队列预取先等它的空档, 不和服务端正在转的这首抢。
        CloudPlaybackSource.beginProgressivePlaybackDownload()
        defer { CloudPlaybackSource.endProgressivePlaybackDownload() }
        do {
            let writer = try FileHandle(forWritingTo: fileURL)
            defer { try? writer.close() }
            var request = URLRequest(url: url)
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )
            let sourceID = opening.sourceID
            let startedAt = ProcessInfo.processInfo.systemUptime
            let writtenLock = NSLock()
            nonisolated(unsafe) var written = 0
            nonisolated(unsafe) var sniffBuffer: [UInt8] = []
            nonisolated(unsafe) var prefixVerified = expectedTranscodeFormat == nil
            var attempt = 0
            while true {
                do {
                    if TrustedHTTPTransport.requiresPlainSocket(for: url) {
                        let timeout = min(6 * 60 * 60, max(600, request.timeoutInterval))
                        let runStream = {
                            try await TrustedHTTPTransport.streamCleartextBody(
                                for: request,
                                timeout: timeout,
                                maximumBodyBytes: maximumBytes,
                                onResponse: { http in
                                    if (300...399).contains(http.statusCode) { throw ProgressiveDownloadFallback.completeDownloadRequired }
                                    _ = try validatedDownloadResponse(http)
                                    if let maximumBytes, http.expectedContentLength > Int64(maximumBytes) { throw URLError(.dataLengthExceedsMaximum) }
                                    let contentType = http.value(forHTTPHeaderField: "Content-Type")
                                    try verifyTranscodeStreamPrefixOrThrow(
                                        contentType: contentType, leadingBytes: [], expectedFormat: expectedTranscodeFormat
                                    )
                                    transfer.responseArrived(contentType: contentType, expectedContentLength: http.expectedContentLength)
                                    if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                                },
                                onChunk: { chunk in
                                    if !prefixVerified {
                                        let needed = AdaptiveStreamQualityPolicy.payloadSniffPrefixLength - sniffBuffer.count
                                        if needed > 0 { sniffBuffer.append(contentsOf: chunk.prefix(needed)) }
                                        if sniffBuffer.count >= 16 {
                                            try verifyTranscodeStreamPrefixOrThrow(
                                                contentType: transfer.snapshot().contentType,
                                                leadingBytes: sniffBuffer,
                                                expectedFormat: expectedTranscodeFormat
                                            )
                                            prefixVerified = true
                                        }
                                    }
                                    writtenLock.lock(); written += chunk.count; writtenLock.unlock()
                                    try writer.write(contentsOf: chunk)
                                    transfer.appended(chunk.count)
                                    if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                                }
                            )
                        }
                        if sourceID == AudioPlayerService.dlnaSourceID {
                            try await TrustedHTTPTransport.withCredentialFreeDLNAMediaAccess(initialURL: url, operation: runStream)
                        } else {
                            try await runStream()
                        }
                    } else {
                        let normalized = SourceCustomHeaderStore.shared.normalizing(request)
                        let (bytes, response) = try await session.withSession { try await $0.bytes(for: normalized) }
                        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                        if (300...399).contains(http.statusCode) { throw ProgressiveDownloadFallback.completeDownloadRequired }
                        _ = try validatedDownloadResponse(http)
                        if let maximumBytes, http.expectedContentLength > Int64(maximumBytes) { throw URLError(.dataLengthExceedsMaximum) }
                        let contentType = http.value(forHTTPHeaderField: "Content-Type")
                        try verifyTranscodeStreamPrefixOrThrow(
                            contentType: contentType, leadingBytes: [], expectedFormat: expectedTranscodeFormat
                        )
                        transfer.responseArrived(contentType: contentType, expectedContentLength: http.expectedContentLength)
                        if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                        var pending: [UInt8] = []
                        pending.reserveCapacity(progressiveFlushBytes)
                        func flush() throws {
                            guard !pending.isEmpty else { return }
                            if !prefixVerified {
                                let needed = AdaptiveStreamQualityPolicy.payloadSniffPrefixLength - sniffBuffer.count
                                if needed > 0 { sniffBuffer.append(contentsOf: pending.prefix(needed)) }
                                if sniffBuffer.count >= 16 {
                                    try verifyTranscodeStreamPrefixOrThrow(
                                        contentType: contentType,
                                        leadingBytes: sniffBuffer,
                                        expectedFormat: expectedTranscodeFormat
                                    )
                                    prefixVerified = true
                                }
                            }
                            writtenLock.lock(); written += pending.count; let total = written; writtenLock.unlock()
                            if let maximumBytes, total > maximumBytes { throw URLError(.dataLengthExceedsMaximum) }
                            try writer.write(contentsOf: pending)
                            transfer.appended(pending.count)
                            if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                            pending.removeAll(keepingCapacity: true)
                        }
                        do {
                            for try await byte in bytes {
                                pending.append(byte)
                                if pending.count >= progressiveFlushBytes { try flush() }
                            }
                        } catch { try? flush(); throw error }
                        try flush()
                    }
                    break
                } catch let error as RemoteMediaHTTPError {
                    guard writtenLock.withLock({ written == 0 }) else { throw error }
                    try await opening.waitForRetry(after: error, attempt: attempt)
                    attempt += 1
                }
            }
            try Task.checkCancellation()
            let totalWritten = writtenLock.withLock { written }
            plog(String(
                format: "🌊 StreamingDecoder: progressive download finished %ldKB in %.1fs",
                totalWritten / 1_024,
                ProcessInfo.processInfo.systemUptime - startedAt
            ))
            transfer.finish(failure: nil)
        } catch {
            transfer.finish(failure: error)
        }
    }

    /// 解码端: 按到达顺序从临时文件读，读到尽头就等下一段。认不出帧同步头时
    /// 等整份到齐，交给通用解码路由，与整份下载的结果一致。
    static func decodeGrowingFile(
        transfer retained: RetainedProgressiveTransfer,
        outputFormat: AVAudioFormat,
        onResolveSourceLength: (@Sendable (TimeInterval) -> Void)?,
        skipStartupHold: Bool,
        continuation: AudioBufferStream.Continuation
    ) async throws {
        guard let readableURL = retained.readableURL else { throw CancellationError() }
        let fileExtension = retained.fileExtension
        let transfer = retained.state
        let cacheFileURL = retained.cacheFileURL
        let removesDestinationOnDecodeFailure = retained.removesDestinationOnDecodeFailure
        let expectedDuration = retained.expectedDuration
        let reader = try FileHandle(forReadingFrom: readableURL)
        defer { try? reader.close() }
        let frames = try ProgressiveAudioFrameDecoder(outputFormat: outputFormat, fileExtension: fileExtension)
        var readOffset: Int64 = 0
        var held: [AVAudioPCMBuffer] = []
        var emittedFrames: Int64 = 0
        var started = skipStartupHold
        var parserGaveUp = false
        var completionHandled = false
        let decodeStartedAt = ProcessInfo.processInfo.systemUptime

        func emit(_ buffers: [AVAudioPCMBuffer]) async throws {
            for buffer in buffers {
                emittedFrames += Int64(buffer.frameLength)
                try await AudioBufferStreamFactory.yieldWithBackpressure(buffer, to: continuation)
            }
        }

        while true {
            try Task.checkCancellation()
            let state = transfer.snapshot()
            if let failure = state.failure, parserGaveUp || readOffset >= state.bytes {
                if !parserGaveUp, ExternalProgressiveStreamPolicy.isCompleteDespiteOverestimatedContentLength(
                    isTruncatedTransferError: Self.isTruncatedStreamError(failure),
                    hasProducedAudio: frames.hasProducedAudio,
                    downloadedAudioBytes: state.bytes - frames.audioDataOffset,
                    audioBytesPerSecond: frames.audioBytesPerSecond,
                    expectedDuration: expectedDuration
                ) {
                    if !completionHandled {
                        completionHandled = true
                        let completedState = ProgressiveDownloadState.Snapshot(
                            bytes: state.bytes, finished: true, failure: nil,
                            responseUptime: state.responseUptime, firstPayload: state.firstPayload, contentType: state.contentType,
                            expectedContentLength: state.expectedContentLength
                        )
                        _ = retained.installCompletedCacheIfNeeded(state: completedState, declaredExtension: fileExtension)
                    }
                    break
                }
                throw failure
            }
            if !started, state.failure == nil, !held.isEmpty {
                let elapsed = state.responseUptime.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
                guard ProgressiveDownloadStartPolicy.canStart(
                    bufferedAudioBytes: state.bytes - frames.audioDataOffset,
                    downloadedBytes: state.bytes,
                    elapsedSeconds: elapsed,
                    downloadFinished: state.finished,
                    audioBytesPerSecond: frames.audioBytesPerSecond,
                    expectedDuration: expectedDuration,
                    firstPayload: state.firstPayload
                ) else {
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                started = true
                plog(String(
                    format: "🌊 StreamingDecoder: progressive start after %.1fs with %lldKB on disk",
                    ProcessInfo.processInfo.systemUptime - decodeStartedAt,
                    state.bytes / 1_024
                ))
                let ready = held
                held.removeAll()
                try await emit(ready)
            }
            if readOffset < state.bytes {
                guard !parserGaveUp else {
                    readOffset = state.bytes
                    continue
                }
                try reader.seek(toOffset: UInt64(readOffset))
                let chunk = try reader.read(
                    upToCount: Int(min(Int64(progressiveChunkBytes), state.bytes - readOffset))
                ) ?? Data()
                guard !chunk.isEmpty else {
                    throw AudioDecoderError.decodingFailed("progressive download file is shorter than reported")
                }
                readOffset += Int64(chunk.count)
                let buffers: [AVAudioPCMBuffer]
                do {
                    buffers = try frames.decode(chunk)
                } catch {
                    guard !frames.hasProducedAudio else { throw error }
                    retained.markParserGaveUp()
                    if skipStartupHold { throw error }
                    parserGaveUp = true
                    plog("↳ StreamingDecoder: no .\(fileExtension) frames in progressive download (\(String(describing: error))); waiting for the whole file")
                    continue
                }
                if started {
                    try await emit(buffers)
                } else {
                    held.append(contentsOf: buffers)
                }
                continue
            }
            if state.finished, readOffset >= state.bytes { break }
            try await transfer.waitForChange(after: state.bytes)
        }

        guard !parserGaveUp, frames.hasProducedAudio else {
            let state = transfer.snapshot()
            let validation = try validateDownloadedMediaPayload(
                at: readableURL, response: nil, contentType: state.contentType,
                byteCount: state.bytes, declaredExtension: fileExtension, isTranscode: removesDestinationOnDecodeFailure
            )
            let defersCloseDelimited = state.expectedContentLength <= 0 && (expectedDuration ?? 0) > 0
            let cacheExistedBefore = cacheFileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            let completeURL = defersCloseDelimited ? readableURL : retained.installCompletedCacheIfNeeded(
                state: state, declaredExtension: validation.effectiveExtension
            )
            let newlyInstalled = !cacheExistedBefore && completeURL.standardizedFileURL == cacheFileURL?.standardizedFileURL
            let stats = try await decodeCompleteFile(
                at: completeURL, outputFormat: outputFormat, fileExtension: validation.effectiveExtension,
                removesFileOnZeroOutputFailure: (removesDestinationOnDecodeFailure || newlyInstalled)
                    && completeURL.standardizedFileURL == cacheFileURL?.standardizedFileURL,
                onResolveSourceLength: defersCloseDelimited ? nil : onResolveSourceLength,
                continuation: continuation
            )
            let observed = stats.decodedDuration > 0 ? stats.decodedDuration : stats.probedDuration
            if defersCloseDelimited, !isCloseDelimitedTruncatedTransfer(
                expectedContentLength: state.expectedContentLength, expectedDuration: expectedDuration, decodedDuration: observed
            ) {
                if let observed, observed > 0 { onResolveSourceLength?(observed) }
                _ = retained.installCompletedCacheIfNeeded(state: state, declaredExtension: validation.effectiveExtension)
            }
            return
        }
        held.append(contentsOf: try frames.finish())
        let finalState = transfer.snapshot()
        if !completionHandled, finalState.finished {
            completionHandled = true
            let totalFrames = emittedFrames + held.reduce(Int64(0)) { $0 + Int64($1.frameLength) }
            let actualDuration = outputFormat.sampleRate > 0 ? Double(totalFrames) / outputFormat.sampleRate : 0
            if !isCloseDelimitedTruncatedTransfer(
                expectedContentLength: finalState.expectedContentLength,
                expectedDuration: expectedDuration,
                decodedDuration: actualDuration
            ) {
                let completeURL = retained.installCompletedCacheIfNeeded(state: finalState, declaredExtension: fileExtension)
                if let onResolveSourceLength {
                    let decoder = await FileFormatRouter.decoder(for: completeURL)
                    let resolved = (try? await decoder.fileInfo(for: completeURL))?.duration ?? actualDuration
                    if resolved > 0, !isCloseDelimitedTruncatedTransfer(
                        expectedContentLength: finalState.expectedContentLength,
                        expectedDuration: expectedDuration,
                        decodedDuration: resolved
                    ) {
                        onResolveSourceLength(resolved)
                    }
                }
            } else {
                plog("⚠️ StreamingDecoder: close-delimited progressive stream truncated; skipping cache & duration writeback")
            }
        }
        if !started {
            plog(String(
                format: "🌊 StreamingDecoder: progressive start after %.1fs (download complete)",
                ProcessInfo.processInfo.systemUptime - decodeStartedAt
            ))
        }
        try await emit(held)
    }

    private static func isTruncatedStreamError(_ error: any Error) -> Bool {
        if PlainHTTPClient.isInterruptedExchange(error) { return true }
        let text = error.localizedDescription
        return text.contains("Truncated HTTP response") || text.contains("Truncated chunked HTTP response")
    }

    static func installCompletedDownload(
        _ fileURL: URL,
        state: ProgressiveDownloadState.Snapshot,
        cacheFileURL: URL?,
        declaredExtension: String,
        isTranscode: Bool,
        sourceID: String?,
        streamEpoch: UInt64?
    ) -> URL {
        guard let cacheFileURL else { return fileURL }
        do {
            _ = try validateDownloadedMediaPayload(
                at: fileURL, response: nil, contentType: state.contentType,
                byteCount: state.bytes, declaredExtension: declaredExtension, isTranscode: isTranscode
            )
            try installCacheFile(from: fileURL, to: cacheFileURL, sourceID: sourceID, streamEpoch: streamEpoch)
            plog("🌊 StreamingDecoder: progressive download cached → \(cacheFileURL.lastPathComponent)")
            return cacheFileURL
        } catch {
            plog("⚠️ StreamingDecoder: progressive download not cached: \(error.localizedDescription)")
            return fileURL
        }
    }
}
