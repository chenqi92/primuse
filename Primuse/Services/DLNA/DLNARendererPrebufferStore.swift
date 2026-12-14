import CryptoKit
import Foundation
import os
import PrimuseKit

/// DLNA 接收端的远程媒体头部探测与下一首有界本地预缓冲器。
///
/// 职责：
/// 1. 在 64 KB `Range: bytes=0-65535` 探测中同步解析容器头部（FLAC/WAV/AIFF/DSF/DFF/M4A/MP3），
///    取得真实采样率与位深，使外接 USB DAC 采样率/位深自动跟随生效；
/// 2. 为 `SetNextAVTransportURI`、OpenHome 下一首及需要完整文件的格式（如原生 DSD）预下载有界临时文件，
///    使 `AudioPlayerService` 的 `prepareGaplessNextTrack` 通过本地 `file://` URL 实现零间隙无缝切歌；
/// 3. 严格限制仅保留当前曲与紧邻下一曲至多 2 个临时文件，切歌或停止时立即清理磁盘。
nonisolated final class DLNARendererPrebufferStore: Sendable {
    static let shared = DLNARendererPrebufferStore()

    struct ProbeResult: Sendable {
        let fileSize: Int64
        let supportsRange: Bool
        let detail: String
        let audioInfo: DLNAProbedAudioInfo?
    }

    private struct CachedEntry: Sendable {
        let uri: String
        let fileURL: URL
        let audioInfo: DLNAProbedAudioInfo?
    }

    /// 单曲完整预缓冲上限（192 MB），覆盖常规 Hi-Res FLAC 与 DSD64/128 单曲，避免超大整轨占满临时目录。
    static let maxPrebufferBytes: Int64 = 192 * 1_024 * 1_024

    private let state = OSAllocatedUnfairLock<[String: CachedEntry]>(initialState: [:])
    private let baseDirectory: URL

    init(directoryName: String = "primuse-dlna-prebuffer") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(directoryName, isDirectory: true)
        self.baseDirectory = dir
        try? FileManager.default.removeItem(at: dir)
    }

    func localFileURL(forURI uri: String) -> URL? {
        guard let entry = state.withLock({ $0[uri] }) else { return nil }
        guard FileManager.default.fileExists(atPath: entry.fileURL.path) else {
            _ = state.withLock { $0.removeValue(forKey: uri) }
            return nil
        }
        return entry.fileURL
    }

    func cachedAudioInfo(forURI uri: String) -> DLNAProbedAudioInfo? {
        state.withLock { $0[uri]?.audioInfo }
    }

    func retainOnly(uris: Set<String>) {
        let removed: [URL] = state.withLock { map in
            var urls: [URL] = []
            for (key, value) in map where !uris.contains(key) {
                urls.append(value.fileURL)
                map.removeValue(forKey: key)
            }
            return urls
        }
        for url in removed {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func clearAll() {
        let removed = state.withLock { map -> [URL] in
            let urls = Array(map.values.map(\.fileURL))
            map.removeAll()
            return urls
        }
        for url in removed {
            try? FileManager.default.removeItem(at: url)
        }
        try? FileManager.default.removeItem(at: baseDirectory)
    }

    // MARK: - Header & Range Probe

    func probeMedia(url: URL) async throws -> ProbeResult {
        if url.isFileURL {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let prefix = Self.readPrefix(from: url, maxCount: 64 * 1_024)
            let info = prefix.flatMap(DLNAAudioHeaderProbe.parse(prefix:))
            return ProbeResult(
                fileSize: size,
                supportsRange: false,
                detail: size > 0 ? "local size=\(size / 1_024)KB" : "",
                audioInfo: info
            )
        }

        guard url.scheme == "http" || url.scheme == "https" else {
            return ProbeResult(fileSize: 0, supportsRange: false, detail: "", audioInfo: nil)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        config.httpMaximumConnectionsPerHost = 2
        let session = TrustedHTTPTransport.makeMediaSession(configuration: config)
        defer { session.invalidateAndCancel() }

        return try await TrustedHTTPTransport.withCredentialFreeDLNAMediaAccess(initialURL: url) {
            if let ranged = try await probeRange(url: url, session: session) {
                return ranged
            }
            if let head = try await probeHead(url: url, session: session) {
                return head
            }
            return ProbeResult(
                fileSize: 0,
                supportsRange: false,
                detail: "no range/length response; using progressive fallback",
                audioInfo: nil
            )
        }
    }

    // MARK: - Bounded Complete Prebuffer

    func prebufferCompleteFile(
        for item: DLNARendererMediaItem,
        maxBytes: Int64 = DLNARendererPrebufferStore.maxPrebufferBytes
    ) async throws -> (fileURL: URL, audioInfo: DLNAProbedAudioInfo?)? {
        if let existing = localFileURL(forURI: item.uri) {
            return (existing, cachedAudioInfo(forURI: item.uri))
        }
        let url = item.url
        guard url.scheme == "http" || url.scheme == "https" else { return nil }

        let probe = try await probeMedia(url: url)
        try Task.checkCancellation()
        if probe.fileSize > maxBytes {
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        config.httpMaximumConnectionsPerHost = 2
        let session = TrustedHTTPTransport.makeMediaSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let (downloadedURL, response) = try await TrustedHTTPTransport.withCredentialFreeDLNAMediaAccess(
            initialURL: url
        ) {
            try await TrustedHTTPTransport.mediaDownload(
                for: request,
                session: session
            )
        }
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        let actualSize = ((try? FileManager.default.attributesOfItem(atPath: downloadedURL.path)[.size]) as? Int64) ?? 0
        guard actualSize > 0, actualSize <= maxBytes else {
            return nil
        }

        let prefix = Self.readPrefix(from: downloadedURL, maxCount: 64 * 1_024)
        let info = prefix.flatMap(DLNAAudioHeaderProbe.parse(prefix:)) ?? probe.audioInfo
        let resolvedFormat = info?.format
            ?? item.fileFormat
            ?? AudioFormat.from(fileExtension: url.pathExtension)
            ?? .mp3
        let ext = resolvedFormat.rawValue

        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(item.uri.utf8))
        let fileStem = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        let destination = baseDirectory.appendingPathComponent("\(fileStem).\(ext)")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: downloadedURL, to: destination)

        let previous = state.withLock { map -> URL? in
            let old = map[item.uri]?.fileURL
            map[item.uri] = CachedEntry(uri: item.uri, fileURL: destination, audioInfo: info)
            return old != destination ? old : nil
        }
        if let previous {
            try? FileManager.default.removeItem(at: previous)
        }
        return (destination, info)
    }

    // MARK: - Private helpers

    private func probeRange(url: URL, session: URLSession) async throws -> ProbeResult? {
        let probeLimit = Int(HTTPRangeProbePolicy.audioHeaderProbeByteCount)
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(HTTPRangeProbePolicy.audioHeaderRequestValue, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 5

        do {
            let (file, response) = try await TrustedHTTPTransport.mediaDownload(
                for: request,
                session: session,
                maximumRangedBodyBytes: probeLimit,
                wholeResponsePrefixLimit: probeLimit
            )
            defer { try? FileManager.default.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse else { return nil }
            let prefix = Self.readPrefix(from: file, maxCount: probeLimit)
            let audioInfo = prefix.flatMap(DLNAAudioHeaderProbe.parse(prefix:))

            switch http.statusCode {
            case 206:
                guard let size = HTTPRangeProbePolicy.validatedTotalLength(
                    contentRange: Self.responseHeader("Content-Range", in: http),
                    contentLength: Self.contentLength(from: http),
                    requestedPrefixLength: HTTPRangeProbePolicy.audioHeaderProbeByteCount
                ) else {
                    return ProbeResult(
                        fileSize: 0,
                        supportsRange: false,
                        detail: "range response mismatch; using progressive fallback",
                        audioInfo: audioInfo
                    )
                }
                return ProbeResult(
                    fileSize: size,
                    supportsRange: true,
                    detail: "range OK size=\(size / 1_024)KB",
                    audioInfo: audioInfo
                )
            case 200:
                let size = Self.contentLength(from: http) ?? 0
                return ProbeResult(
                    fileSize: size,
                    supportsRange: false,
                    detail: "server ignored Range status=200 size=\(size / 1_024)KB",
                    audioInfo: audioInfo
                )
            default:
                return ProbeResult(
                    fileSize: 0,
                    supportsRange: false,
                    detail: "range probe HTTP \(http.statusCode)",
                    audioInfo: nil
                )
            }
        } catch let error as TrustedHTTPTransportError {
            throw error
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private func probeHead(url: URL, session: URLSession) async throws -> ProbeResult? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 5

        do {
            let (_, response) = try await TrustedHTTPTransport.mediaData(
                for: request,
                session: session,
                maxBytes: 64 * 1_024
            )
            guard let http = response as? HTTPURLResponse else { return nil }
            let size = Self.contentLength(from: http) ?? 0
            let acceptsRange = Self.responseHeader("Accept-Ranges", in: http)?
                .localizedCaseInsensitiveContains("bytes") == true
            guard (200...299).contains(http.statusCode), size > 0 else {
                return ProbeResult(
                    fileSize: 0,
                    supportsRange: false,
                    detail: "HEAD HTTP \(http.statusCode)",
                    audioInfo: nil
                )
            }
            return ProbeResult(
                fileSize: size,
                supportsRange: acceptsRange,
                detail: acceptsRange
                    ? "HEAD range advertised size=\(size / 1_024)KB"
                    : "HEAD size=\(size / 1_024)KB without range",
                audioInfo: nil
            )
        } catch let error as TrustedHTTPTransportError {
            throw error
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private static func readPrefix(from fileURL: URL, maxCount: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxCount)
    }

    private static func contentLength(from response: HTTPURLResponse) -> Int64? {
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return responseHeader("Content-Length", in: response)
            .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private static func responseHeader(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if String(describing: key).caseInsensitiveCompare(name) == .orderedSame {
                return String(describing: value)
            }
        }
        return nil
    }
}
