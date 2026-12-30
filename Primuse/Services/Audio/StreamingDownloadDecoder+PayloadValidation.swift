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
        lock.withLock {
            if bytes == 0, isOnDemand, count > 0, let responseUptime {
                firstPayload = (ProcessInfo.processInfo.systemUptime - responseUptime, Int64(count))
            }
            bytes += Int64(count)
        }
    }

    func finish(failure: (any Error)?) {
        lock.withLock {
            finished = failure == nil
            self.failure = failure
        }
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
}
