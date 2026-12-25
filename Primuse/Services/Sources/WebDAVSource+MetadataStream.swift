import Foundation
import PrimuseKit

extension WebDAVSource {
    func fetchMetadataRange(
        request: URLRequest,
        mediaPath path: String,
        offset: Int64,
        length: Int64,
        intent: MetadataRangeReadIntent
    ) async throws -> Data {
        let requestStartedAt = Date()
        if offset < 0 {
            return try await fetchMetadataSuffix(
                request: request,
                mediaPath: path,
                offset: offset,
                length: length,
                intent: intent
            )
        }

        let consumesPrefix = WholeResourceMetadataRangePolicy.consumesWholeResponsePrefix(
            requestedOffset: offset,
            requestedLength: length
        )
        if !consumesPrefix || offset > 0 {
            if intent == .explicitSingleFileCompleteFallback,
               let cachedURL = cachedCompleteMetadataFallbackURL(for: path) {
                return try boundedMetadataSlice(cachedURL, offset: offset, length: length)
            }
            if metadataSuffixRangeIsKnownUnsupported(for: request.url) {
                return try await farMetadataRangeWithoutRangeSupport(
                    request: request,
                    mediaPath: path,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            }
        }

        let requestedBodyBytes = Int(clamping: max(length, 0))
        let maximumRangedBodyBytes = requestedBodyBytes > Int.max - 64 * 1024
            ? Int.max
            : requestedBodyBytes + 64 * 1024
        let wholeResponsePrefixLimit = WholeResourceMetadataRangePolicy
            .wholeResponsePrefixLimit(
                requestedOffset: offset,
                requestedLength: length
            )
        let (temporaryURL, response) = try await downloadFollowingMediaRedirects(
            for: request,
            maximumBytes: maximumRangedBodyBytes,
            wholeResponsePrefixLimit: wholeResponsePrefixLimit
        )
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        guard let http = response as? HTTPURLResponse else {
            throw SourceError.connectionFailed("Invalid WebDAV metadata response")
        }
        let bodyLength = try temporaryResponseBodyLength(at: temporaryURL)
        let responsePrefix = bodyLength > 0
            ? try boundedMetadataSlice(
                temporaryURL,
                offset: 0,
                length: min(bodyLength, Int64(Self.diagnosticBodyByteLimit))
            )
            : Data()

        switch http.statusCode {
        case 206:
            try rejectNonMediaResponseIfNeeded(http, data: responsePrefix, path: path)
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: Int(clamping: bodyLength),
                requestedOffset: offset,
                requestedLength: length
            ) != nil else {
                throw MetadataRangeReadError.invalidRangeResponse
            }
            return try boundedMetadataSlice(temporaryURL, offset: 0, length: length)
        case 200:
            rememberUnsupportedMetadataSuffixRange(
                requestedURL: request.url,
                responseURL: response.url
            )
            guard consumesPrefix else {
                return try await farMetadataRangeWithoutRangeSupport(
                    request: request,
                    mediaPath: path,
                    offset: offset,
                    length: length,
                    intent: intent
                )
            }
            try rejectNonMediaResponseIfNeeded(http, data: responsePrefix, path: path)
            let slice = try boundedMetadataSlice(temporaryURL, offset: offset, length: length)
            if !didLogWholeResourceMetadataFallback {
                didLogWholeResourceMetadataFallback = true
                plog("WebDAV metadata fallback: server ignored Range; using a bounded disk-backed metadata slice")
            }
            return slice
        default:
            throw metadataStatusError(
                http,
                path: path,
                request: request,
                bodyPrefix: responsePrefix,
                startedAt: requestStartedAt
            )
        }
    }

    func validateDownloadedMediaPayload(
        at fileURL: URL,
        response http: HTTPURLResponse,
        path: String,
        isOpenListSTRM: Bool = false
    ) throws {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        let isAudio = PrimuseConstants.supportedAudioExtensions.contains(fileExtension)
        let isVideo = PrimuseConstants.supportedMusicVideoExtensions.contains(fileExtension)
        guard isOpenListSTRM || isAudio || isVideo else { return }

        let bodyLength = try temporaryResponseBodyLength(at: fileURL)
        guard bodyLength > 0 else {
            throw SourceError.connectionFailed("WebDAV returned an empty media response")
        }
        let sniffLength = min(bodyLength, 64 * 1024)
        let prefix = try boundedMetadataSlice(fileURL, offset: 0, length: sniffLength)

        if httpMediaResponseLooksLikeErrorBody(http, data: prefix) {
            throw SourceError.connectionFailed("WebDAV returned a non-media response")
        }

        let requiresAudioSignature = (isOpenListSTRM && !isVideo)
            || (isAudio && fileExtension != "iso" && fileExtension != "av3a")
        guard requiresAudioSignature else { return }

        var signature = AudioFileSignaturePolicy.inspect(prefix)
        if signature == .unknown,
           let id3ByteCount = EmbeddedTagMetadataParser.id3TagByteCount(in: prefix),
           id3ByteCount >= prefix.count,
           Int64(id3ByteCount) < bodyLength {
            let postID3Length = min(bodyLength - Int64(id3ByteCount), 64 * 1024)
            let postID3 = try boundedMetadataSlice(
                fileURL,
                offset: Int64(id3ByteCount),
                length: postID3Length
            )
            signature = AudioFileSignaturePolicy.inspect(postID3)
        }
        guard signature != .unknown else {
            throw SourceError.connectionFailed("WebDAV returned an unrecognized audio payload")
        }
    }

    func boundedMetadataSlice(
        _ bytes: URLSession.AsyncBytes,
        offset: Int64,
        length: Int64
    ) async throws -> Data {
        defer { bytes.task.cancel() }
        guard length > 0 else { return Data() }
        if offset >= 0 {
            guard let end = SafeByteRange.exclusiveEnd(offset: offset, length: length) else {
                return Data()
            }
            var position: Int64 = 0
            var result = Data()
            result.reserveCapacity(Int(clamping: length))
            for try await byte in bytes {
                if position >= offset, position < end { result.append(byte) }
                position += 1
                if position >= end { break }
            }
            guard !result.isEmpty else {
                throw SourceError.connectionFailed("WebDAV metadata response was empty")
            }
            return result
        }

        guard offset != Int64.min else { return Data() }
        let windowLength = max(length, -offset)
        guard windowLength <= 64 * 1024 * 1024 else {
            throw SourceError.connectionFailed("WebDAV metadata suffix window is too large")
        }
        let capacity = Int(windowLength)
        var ring = [UInt8](repeating: 0, count: capacity)
        var total: Int64 = 0
        for try await byte in bytes {
            ring[Int(total % windowLength)] = byte
            total += 1
        }
        let retainedCount = Int(min(total, windowLength))
        let retainedStart = total > windowLength ? Int(total % windowLength) : 0
        var retained = Data()
        retained.reserveCapacity(retainedCount)
        for index in 0..<retainedCount {
            retained.append(ring[(retainedStart + index) % capacity])
        }
        let absoluteStart = max(0, total + offset)
        let retainedAbsoluteStart = total - Int64(retainedCount)
        let relativeStart = max(0, absoluteStart - retainedAbsoluteStart)
        let relativeEnd = min(Int64(retainedCount), relativeStart + length)
        guard relativeStart < relativeEnd else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        return retained.subdata(in: Int(relativeStart)..<Int(relativeEnd))
    }

    func errorBodyPrefix(_ bytes: URLSession.AsyncBytes) async -> Data {
        defer { bytes.task.cancel() }
        var prefix = Data()
        prefix.reserveCapacity(Self.diagnosticBodyByteLimit)
        do {
            for try await byte in bytes {
                prefix.append(byte)
                if prefix.count >= Self.diagnosticBodyByteLimit { break }
            }
        } catch {}
        return prefix
    }

    func temporaryResponseBodyLength(at fileURL: URL) throws -> Int64 {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        guard let fileSize = values.fileSize else {
            throw SourceError.connectionFailed("WebDAV metadata response size was unavailable")
        }
        return Int64(fileSize)
    }

    func boundedMetadataSlice(
        _ fileURL: URL,
        offset: Int64,
        length: Int64
    ) throws -> Data {
        guard length > 0 else { return Data() }
        let total = try temporaryResponseBodyLength(at: fileURL)
        guard offset != Int64.min else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        let start = offset < 0 ? max(0, total + offset) : offset
        guard start < total,
              let requestedEnd = SafeByteRange.exclusiveEnd(offset: start, length: length) else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        let end = min(total, requestedEnd)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        let data = try handle.read(upToCount: Int(clamping: end - start)) ?? Data()
        guard !data.isEmpty else {
            throw SourceError.connectionFailed("WebDAV metadata response was empty")
        }
        return data
    }
}
