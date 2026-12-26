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

        // 离开头超过 16 MB 的读取(几 GB 的 mdat 之后的 moov 等):服务器不认 Range 回 200 时,得先流过整段前缀才拿得到
        // 这几个字节;端点已知不认 Range 就不再发请求。16 MB 以内的补读(ID3、FLAC 块、开头的 moov)照旧从响应开头切:
        // 标签和封面常常要读第二段,拒掉的话这种服务器上的歌就读不到标签。
        let consumesPrefix = WholeResourceMetadataRangePolicy.consumesWholeResponsePrefix(
            requestedOffset: offset,
            requestedLength: length
        )
        if !consumesPrefix {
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
            guard consumesPrefix else {
                // 前缀限额是 0, 响应体没读。读开头时回 200 不算数:要的那段已经是整个文件时,有的服务器也这么答。
                rememberUnsupportedMetadataSuffixRange(
                    requestedURL: request.url,
                    responseURL: response.url
                )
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

    /// 整个下载回来的不是音乐、而是一段文字(登录页、JSON 错误、「token 过期」)时报错,不存进缓存。
    /// 只看内容:认不出开头标识的音频(`.dtshd`、老的 `.mod`、前面有一大段杂音的 mp3)照样能放,服务器把音频标成 `text/plain` 也不要紧。
    func validateDownloadedMediaPayload(at fileURL: URL, path: String, isOpenListSTRM: Bool = false) throws {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        guard isOpenListSTRM
                || PrimuseConstants.supportedAudioExtensions.contains(fileExtension)
                || PrimuseConstants.supportedMusicVideoExtensions.contains(fileExtension) else { return }
        guard try temporaryResponseBodyLength(at: fileURL) > 0 else {
            throw SourceError.connectionFailed("WebDAV returned an empty media response")
        }
        if leadingPlainText(of: try boundedMetadataSlice(fileURL, offset: 0, length: 1024)) != nil {
            throw SourceError.connectionFailed("WebDAV returned a non-media response")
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
