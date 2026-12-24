import Foundation
import PrimuseKit

struct TranscodedPayloadRejectedError: Error, Sendable, Equatable, CustomStringConvertible {
    let verdict: AdaptiveStreamQualityPolicy.TranscodedPayloadVerdict

    var description: String {
        "transcoded payload rejected: \(verdict)"
    }
}

extension StreamingDownloadDecoder {
    /// 服务端在响应头或前导魔数里暴露出「未转码直出原无损容器 / JSON 错误体」时当场抛错断流。
    static func verifyTranscodeStreamPrefixOrThrow(
        contentType: String?,
        leadingBytes: [UInt8],
        expectedFormat: StreamTranscodeFormat?
    ) throws {
        guard let expectedFormat else { return }
        let verdict = AdaptiveStreamQualityPolicy.verifyTranscodedStreamPrefix(
            contentType: contentType,
            leadingBytes: leadingBytes,
            expectedFormat: expectedFormat
        )
        guard verdict == .accepted else {
            throw TranscodedPayloadRejectedError(verdict: verdict)
        }
    }

    static func verifyDownloadedPayload(
        at fileURL: URL,
        contentType: String?,
        byteCount: Int64,
        expectedFormat: StreamTranscodeFormat? = nil
    ) -> AdaptiveStreamQualityPolicy.TranscodedPayloadVerdict {
        var leadingBytes: [UInt8] = []
        if let handle = try? FileHandle(forReadingFrom: fileURL) {
            leadingBytes = Array(
                (try? handle.read(upToCount: AdaptiveStreamQualityPolicy.payloadSniffPrefixLength)) ?? Data()
            )
            try? handle.close()
        }
        return AdaptiveStreamQualityPolicy.verifyTranscodedPayload(
            contentType: contentType,
            byteCount: byteCount,
            leadingBytes: leadingBytes,
            expectedFormat: expectedFormat
        )
    }

    /// 把一条长度未知、不支持 Range 的远程转码流流式下载并原子安装到 `destination`。
    /// 在响应头到达(0 字节)和首段前导字节(<= 4 KiB)即刻校验容器魔数与 MIME:
    /// 一旦服务端忽略转码直接返回 FLAC / ALAC M4A / WAV 或错误文本, 毫秒级中断连接,
    /// 不再白下 15 MB 撞 `-1103`。
    static func materializeCompleteFile(
        from url: URL,
        to destination: URL,
        maximumDownloadBytes: Int?,
        sourceID: String?,
        streamEpoch: UInt64?,
        control: StreamingDownloadSessionControl? = nil
    ) async throws -> URL {
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        try Task.checkCancellation()
        try ensureCurrentStreamEpoch(sourceID: sourceID, streamEpoch: streamEpoch)

        let expectedFormat = StreamTranscodeFormat(rawValue: destination.pathExtension.lowercased())
        let tempPath = NSTemporaryDirectory() + "primuse_tc_\(UUID().uuidString)"
        let tempURL = URL(fileURLWithPath: tempPath)
        guard FileManager.default.createFile(atPath: tempPath, contents: nil) else {
            throw URLError(.cannotCreateFile)
        }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = SourceRequestSession(TrustedHTTPTransport.makeMediaSession(configuration: config))
        control?.installCancellationHandler {
            session.invalidateAndCancel()
        }
        defer { session.finishTasksAndInvalidate() }

        do {
            let startTime = CFAbsoluteTimeGetCurrent()
            let writer = try FileHandle(forWritingTo: tempURL)
            var closeWriter: (() -> Void)? = { try? writer.close() }
            defer { closeWriter?() }

            var request = URLRequest(url: url)
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )

            nonisolated(unsafe) var contentType: String?
            nonisolated(unsafe) var sniffBuffer: [UInt8] = []
            nonisolated(unsafe) var prefixVerified = false
            nonisolated(unsafe) var totalWritten: Int64 = 0

            if TrustedHTTPTransport.requiresPlainSocket(for: url) {
                request.timeoutInterval = 600
                try await TrustedHTTPTransport.streamCleartextBody(
                    for: request,
                    timeout: 600,
                    maximumBodyBytes: maximumDownloadBytes,
                    onResponse: { http in
                        _ = try validatedDownloadResponse(http)
                        if let maximumDownloadBytes, http.expectedContentLength > Int64(maximumDownloadBytes) {
                            throw URLError(.dataLengthExceedsMaximum)
                        }
                        contentType = http.value(forHTTPHeaderField: "Content-Type")
                        try verifyTranscodeStreamPrefixOrThrow(
                            contentType: contentType,
                            leadingBytes: [],
                            expectedFormat: expectedFormat
                        )
                        if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                    },
                    onChunk: { chunk in
                        if !prefixVerified {
                            let needed = AdaptiveStreamQualityPolicy.payloadSniffPrefixLength - sniffBuffer.count
                            if needed > 0 {
                                sniffBuffer.append(contentsOf: chunk.prefix(needed))
                            }
                            if sniffBuffer.count >= 16 {
                                try verifyTranscodeStreamPrefixOrThrow(
                                    contentType: contentType,
                                    leadingBytes: sniffBuffer,
                                    expectedFormat: expectedFormat
                                )
                                prefixVerified = true
                            }
                        }
                        totalWritten += Int64(chunk.count)
                        if let maximumDownloadBytes, totalWritten > Int64(maximumDownloadBytes) {
                            throw URLError(.dataLengthExceedsMaximum)
                        }
                        try writer.write(contentsOf: chunk)
                        if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                    }
                )
            } else {
                let opening = SourceCustomHeaderStore.shared.normalizing(request)
                let (bytes, response) = try await session.withSession { try await $0.bytes(for: opening) }
                let http = try validatedDownloadResponse(response)
                if let maximumDownloadBytes, http.expectedContentLength > Int64(maximumDownloadBytes) {
                    throw URLError(.dataLengthExceedsMaximum)
                }
                contentType = http.value(forHTTPHeaderField: "Content-Type")
                try verifyTranscodeStreamPrefixOrThrow(
                    contentType: contentType,
                    leadingBytes: [],
                    expectedFormat: expectedFormat
                )
                if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }

                var pending: [UInt8] = []
                pending.reserveCapacity(16 * 1_024)
                func flushPending() throws {
                    guard !pending.isEmpty else { return }
                    if !prefixVerified {
                        let needed = AdaptiveStreamQualityPolicy.payloadSniffPrefixLength - sniffBuffer.count
                        if needed > 0 {
                            sniffBuffer.append(contentsOf: pending.prefix(needed))
                        }
                        if sniffBuffer.count >= 16 {
                            try verifyTranscodeStreamPrefixOrThrow(
                                contentType: contentType,
                                leadingBytes: sniffBuffer,
                                expectedFormat: expectedFormat
                            )
                            prefixVerified = true
                        }
                    }
                    totalWritten += Int64(pending.count)
                    if let maximumDownloadBytes, totalWritten > Int64(maximumDownloadBytes) {
                        throw URLError(.dataLengthExceedsMaximum)
                    }
                    try writer.write(contentsOf: pending)
                    if let sourceID { CloudPlaybackSource.noteTransferSucceeded(sourceID: sourceID) }
                    pending.removeAll(keepingCapacity: true)
                }
                for try await byte in bytes {
                    pending.append(byte)
                    if pending.count >= 16 * 1_024 {
                        try flushPending()
                    }
                }
                try flushPending()
            }

            try writer.close()
            closeWriter = nil

            let verdict = verifyDownloadedPayload(
                at: tempURL,
                contentType: contentType,
                byteCount: totalWritten,
                expectedFormat: expectedFormat
            )
            guard verdict == .accepted else {
                try? FileManager.default.removeItem(at: tempURL)
                plog("⚠️ Transcode: rejected payload for \(destination.lastPathComponent) — \(verdict)")
                throw TranscodedPayloadRejectedError(verdict: verdict)
            }

            try Task.checkCancellation()
            try ensureCurrentStreamEpoch(sourceID: sourceID, streamEpoch: streamEpoch)
            try installCacheFile(
                from: tempURL,
                to: destination,
                sourceID: sourceID,
                streamEpoch: streamEpoch
            )
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            plog("🎚 Transcode: materialized \(totalWritten / 1024)KB in \(String(format: "%.1f", elapsed))s → \(destination.lastPathComponent)")
            return destination
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
