@preconcurrency import AVFoundation
import Foundation
import PrimuseKit

struct DownloadedPayloadValidationResult: Sendable, Equatable {
    let effectiveExtension: String
    let signature: AudioFileSignatureKind
}

extension StreamingDownloadDecoder {
    private static let signatureProbeByteCount = 64 * 1_024
    private static let rawAV3AMagic = Data("AATF".utf8)
    private static let genericContainerExtensions: Set<String> = [
        "", "bin", "raw", "dat", "tmp", "download", "stream",
    ]

    /// Always verifies a downloaded media payload BEFORE moving `tempURL` into
    /// `cacheFileURL`, rejecting HTTP-200 HTML/JSON/XML error bodies and non-audio
    /// signatures even when `removesDestinationOnDecodeFailure == false`, and
    /// stamping the detected container extension onto extensionless / `.bin` streams.
    static func validateDownloadedMediaPayload(
        at fileURL: URL,
        response: HTTPURLResponse?,
        contentType: String?,
        byteCount: Int64,
        declaredExtension: String,
        isTranscode: Bool
    ) throws -> DownloadedPayloadValidationResult {
        let normalizedDeclared = declaredExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let effectiveContentType = contentType ?? response?.value(forHTTPHeaderField: "Content-Type")

        if isTranscode {
            let verdict = verifyDownloadedPayload(
                at: fileURL,
                contentType: effectiveContentType,
                byteCount: byteCount,
                expectedFormat: StreamTranscodeFormat(rawValue: normalizedDeclared)
            )
            guard verdict == .accepted else {
                throw TranscodedPayloadRejectedError(verdict: verdict)
            }
        }

        guard byteCount > 0 else {
            throw AudioDecoderError.decodingFailed("Downloaded audio payload is empty")
        }

        let head = try readBoundedSlice(from: fileURL, offset: 0, maxLength: signatureProbeByteCount)
        guard !head.isEmpty else {
            throw AudioDecoderError.decodingFailed("Downloaded audio payload could not be read")
        }

        if let response, httpMediaResponseLooksLikeErrorBody(response, data: head) {
            throw AudioDecoderError.decodingFailed("HTTP server returned a non-audio error response")
        }
        if let synthetic = makeSynthetic200Response(url: fileURL, contentType: effectiveContentType),
           httpMediaResponseLooksLikeErrorBody(synthetic, data: head) {
            throw AudioDecoderError.decodingFailed("HTTP server returned a non-audio error payload")
        }
        if let loweredType = effectiveContentType?.lowercased(),
           loweredType.contains("xml") || loweredType.contains("html") || loweredType.contains("json") {
            throw AudioDecoderError.decodingFailed("HTTP server returned textual Content-Type \(loweredType)")
        }

        if head.starts(with: rawAV3AMagic) {
            let ext = Self.shouldStampDetectedExtension(normalizedDeclared) ? "av3a" : normalizedDeclared
            return DownloadedPayloadValidationResult(effectiveExtension: ext, signature: .unknown)
        }

        var signature = AudioFileSignaturePolicy.inspect(head)
        if signature == .unknown,
           let id3Bytes = EmbeddedTagMetadataParser.id3TagByteCount(in: head),
           id3Bytes > head.count,
           Int64(id3Bytes) < byteCount {
            let postID3 = try readBoundedSlice(
                from: fileURL,
                offset: UInt64(id3Bytes),
                maxLength: signatureProbeByteCount
            )
            if !postID3.isEmpty {
                if postID3.starts(with: rawAV3AMagic) {
                    let ext = Self.shouldStampDetectedExtension(normalizedDeclared) ? "av3a" : normalizedDeclared
                    return DownloadedPayloadValidationResult(effectiveExtension: ext, signature: .unknown)
                }
                signature = AudioFileSignaturePolicy.inspect(postID3)
            }
        }

        // crash-pattern: allow unrecognised-file-start-rejected only rejects leadingPlainText error payloads when signature is unknown
        if signature == .unknown, leadingPlainText(of: head) != nil {
            throw AudioDecoderError.decodingFailed("Downloaded payload appears to be plain text rather than audio")
        }

        let effectiveExtension: String
        if Self.shouldStampDetectedExtension(normalizedDeclared),
           let detected = signature.parserFileExtension {
            effectiveExtension = detected
        } else {
            effectiveExtension = normalizedDeclared
        }
        return DownloadedPayloadValidationResult(
            effectiveExtension: effectiveExtension,
            signature: signature
        )
    }

    /// True when a response omitted `Content-Length` (`expectedContentLength <= 0`)
    /// and the decoded audio ended more than `2.0s` short of the known track duration,
    /// indicating a close-delimited TCP truncation that must not poison permanent
    /// `AudioCacheManager` storage or overwrite SQLite `song.duration`.
    static func isCloseDelimitedTruncatedTransfer(
        expectedContentLength: Int64,
        expectedDuration: TimeInterval?,
        decodedDuration: TimeInterval?
    ) -> Bool {
        guard expectedContentLength <= 0,
              let expectedDuration,
              expectedDuration.isFinite,
              expectedDuration > 0,
              let decodedDuration,
              decodedDuration.isFinite else {
            return false
        }
        return decodedDuration < expectedDuration - 2.0
    }

    private static func shouldStampDetectedExtension(_ declaredExtension: String) -> Bool {
        if genericContainerExtensions.contains(declaredExtension) {
            return true
        }
        return AudioFormat.from(fileExtension: declaredExtension) == nil
    }

    private static func readBoundedSlice(
        from fileURL: URL,
        offset: UInt64,
        maxLength: Int
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        if offset > 0 {
            try handle.seek(toOffset: offset)
        }
        return (try handle.read(upToCount: maxLength)) ?? Data()
    }

    private static func makeSynthetic200Response(
        url: URL,
        contentType: String?
    ) -> HTTPURLResponse? {
        var headers: [String: String] = [:]
        if let contentType, !contentType.isEmpty {
            headers["Content-Type"] = contentType
        }
        return HTTPURLResponse(
            url: URL(string: "https://primuse.invalid/\(url.lastPathComponent)") ?? url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )
    }
}

enum ProgressiveDownloadFallback: Error {
    case completeDownloadRequired
}

final class ProgressiveDownloadState: @unchecked Sendable {
    struct Snapshot {
        let bytes: Int64
        let finished: Bool
        let failure: (any Error)?
        let responseUptime: TimeInterval?
        let firstPayload: (delay: TimeInterval, byteCount: Int64)?
        let contentType: String?
        let expectedContentLength: Int64
    }

    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var finished = false
    private var failure: (any Error)?
    private var responseUptime: TimeInterval?
    private var firstPayload: (delay: TimeInterval, byteCount: Int64)?
    private let isOnDemand: Bool
    private var contentType: String?
    private var expectedContentLength: Int64 = -1
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(isOnDemand: Bool = false) {
        self.isOnDemand = isOnDemand
    }

    func responseArrived(contentType: String?, expectedContentLength: Int64 = -1) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            responseUptime = now
            self.contentType = contentType
            self.expectedContentLength = expectedContentLength
        }
    }

    func appended(_ count: Int) {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            if bytes == 0, isOnDemand, count > 0, let responseUptime {
                firstPayload = (ProcessInfo.processInfo.systemUptime - responseUptime, Int64(count))
            }
            bytes += Int64(count)
            return drainWaitersLocked()
        }
        toResume.forEach { $0.resume() }
    }

    func finish(failure: (any Error)?) {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            finished = failure == nil
            self.failure = failure
            return drainWaitersLocked()
        }
        toResume.forEach { $0.resume() }
    }

    // 重建音频图时旧读者与新读者会短暂重叠。每个读者单独取消等待，不会终止下载。
    func waitForChange(after knownBytes: Int64) async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiting = lock.withLock {
                    guard !Task.isCancelled, bytes == knownBytes, !finished, failure == nil else { return false }
                    waiters[id] = continuation
                    return true
                }
                if !waiting { continuation.resume() }
            }
        } onCancel: {
            let cancelled = lock.withLock { waiters.removeValue(forKey: id) }
            cancelled?.resume()
        }
        try Task.checkCancellation()
    }

    func snapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                bytes: bytes,
                finished: finished,
                failure: failure,
                responseUptime: responseUptime,
                firstPayload: firstPayload,
                contentType: contentType,
                expectedContentLength: expectedContentLength
            )
        }
    }

    private func drainWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        guard !waiters.isEmpty else { return [] }
        let pending = Array(waiters.values)
        waiters.removeAll(keepingCapacity: false)
        return pending
    }
}

struct ProgressiveTransferKey: Equatable, Sendable {
    let sourceID: String
    let streamEpoch: UInt64
    let destinationPath: String
    let fileExtension: String

    init(sourceID: String, streamEpoch: UInt64, destinationURL: URL, fileExtension: String) {
        self.sourceID = sourceID
        self.streamEpoch = streamEpoch
        self.destinationPath = destinationURL.standardizedFileURL.path
        self.fileExtension = fileExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// 写入任务和每个解码器都持有这份临时文件。最后一个使用者退出后才删除，
/// 解码到结尾并通过完整性校验后才会进入可拖动的缓存。
final class RetainedProgressiveTransfer: @unchecked Sendable {
    let key: ProgressiveTransferKey?
    let streamURL: URL
    let fileURL: URL
    let cacheFileURL: URL?
    let fileExtension: String
    let sourceID: String?
    let streamEpoch: UInt64?
    let removesDestinationOnDecodeFailure: Bool
    let expectedDuration: TimeInterval?
    let state: ProgressiveDownloadState
    let downloadControl = StreamingDownloadSessionControl()

    private let lock = NSLock()
    private var invalidated = false
    private var parserGaveUp = false
    private var installedCacheURL: URL?
    private var completionHandled = false

    init(
        key: ProgressiveTransferKey?,
        streamURL: URL,
        fileURL: URL,
        cacheFileURL: URL?,
        fileExtension: String,
        sourceID: String?,
        streamEpoch: UInt64?,
        removesDestinationOnDecodeFailure: Bool,
        expectedDuration: TimeInterval?,
        isOnDemand: Bool
    ) {
        self.key = key
        self.streamURL = streamURL
        self.fileURL = fileURL
        self.cacheFileURL = cacheFileURL
        self.fileExtension = fileExtension
        self.sourceID = sourceID
        self.streamEpoch = streamEpoch
        self.removesDestinationOnDecodeFailure = removesDestinationOnDecodeFailure
        self.expectedDuration = expectedDuration
        self.state = ProgressiveDownloadState(isOnDemand: isOnDemand)
    }

    deinit {
        downloadControl.cancel()
        if installedCacheURL == nil {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func markParserGaveUp() {
        lock.withLock { parserGaveUp = true }
    }

    func isReusable(for expectedKey: ProgressiveTransferKey) -> Bool {
        guard key == expectedKey else { return false }
        let usable = lock.withLock { !invalidated && !parserGaveUp && installedCacheURL == nil }
        guard usable else { return false }
        let snap = state.snapshot()
        guard snap.failure == nil, !snap.finished || snap.bytes > 0 else { return false }
        return CloudPlaybackSource.isStreamEpochTicketCurrent(
            sourceID: expectedKey.sourceID, ticket: expectedKey.streamEpoch
        )
    }

    var readableURL: URL? {
        lock.withLock { invalidated ? nil : (installedCacheURL ?? fileURL) }
    }

    func invalidate() {
        lock.withLock { invalidated = true }
        downloadControl.cancel()
    }

    func installCompletedCacheIfNeeded(
        state snapshot: ProgressiveDownloadState.Snapshot,
        declaredExtension: String
    ) -> URL {
        let existing: (installed: URL?, alreadyHandled: Bool) = lock.withLock {
            if let installedCacheURL { return (installedCacheURL, true) }
            if invalidated || completionHandled { return (nil, true) }
            completionHandled = true
            return (nil, false)
        }
        if let installed = existing.installed { return installed }
        if existing.alreadyHandled { return fileURL }
        let completeURL = StreamingDownloadDecoder.installCompletedDownload(
            fileURL,
            state: snapshot,
            cacheFileURL: cacheFileURL,
            declaredExtension: declaredExtension,
            isTranscode: removesDestinationOnDecodeFailure,
            sourceID: sourceID,
            streamEpoch: streamEpoch
        )
        if let cacheFileURL,
           completeURL.standardizedFileURL == cacheFileURL.standardizedFileURL {
            lock.withLock { installedCacheURL = completeURL }
        }
        return completeURL
    }

}

final class RetainedProgressiveTransferStore: @unchecked Sendable {
    private let lock = NSLock()
    private var current: RetainedProgressiveTransfer?

    deinit {
        discard()
    }

    func store(_ transfer: RetainedProgressiveTransfer) {
        let previous: RetainedProgressiveTransfer? = lock.withLock {
            let old = current
            current = transfer
            return old === transfer ? nil : old
        }
        previous?.invalidate()
    }

    func transfer(matching key: ProgressiveTransferKey) -> RetainedProgressiveTransfer? {
        let candidate: RetainedProgressiveTransfer? = lock.withLock { current }
        guard let candidate else { return nil }
        if candidate.isReusable(for: key) { return candidate }
        if let candidateKey = candidate.key,
           !CloudPlaybackSource.isStreamEpochTicketCurrent(
               sourceID: candidateKey.sourceID, ticket: candidateKey.streamEpoch
           ) || candidate.state.snapshot().failure != nil {
            discard(ifSameAs: candidate)
        }
        return nil
    }

    func discard(ifSameAs target: RetainedProgressiveTransfer? = nil) {
        let removed: RetainedProgressiveTransfer? = lock.withLock {
            guard let current else { return nil }
            if let target, current !== target { return nil }
            self.current = nil
            return current
        }
        removed?.invalidate()
    }
}

extension StreamingDownloadDecoder {
    func reusableProgressiveTransferURL(matching key: ProgressiveTransferKey) -> URL? {
        retainedTransfers.transfer(matching: key)?.streamURL
    }

    func discardRetainedProgressiveTransfer() {
        retainedTransfers.discard()
    }

    func resumeProgressiveDecode(
        matching key: ProgressiveTransferKey,
        outputFormat: AVAudioFormat,
        startingAt startTime: TimeInterval
    ) -> AudioBufferStream? {
        guard let retained = retainedTransfers.transfer(matching: key) else { return nil }
        let store = retainedTransfers
        let growing = AudioBufferStreamFactory.make { continuation in
            let task = Task {
                do {
                    try Self.ensureCurrentStreamEpoch(
                        sourceID: key.sourceID,
                        streamEpoch: key.streamEpoch
                    )
                    try await Self.decodeGrowingFile(
                        transfer: retained,
                        outputFormat: outputFormat,
                        onResolveSourceLength: nil,
                        skipStartupHold: true,
                        continuation: continuation
                    )
                    store.discard(ifSameAs: retained)
                    continuation.finish()
                } catch {
                    if !(error is CancellationError) && !Task.isCancelled {
                        store.discard(ifSameAs: retained)
                    }
                    continuation.finish(throwing: Task.isCancelled ? CancellationError() : error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return AudioSegmentStream.trim(growing, startTime: startTime, endTime: nil)
    }
}
