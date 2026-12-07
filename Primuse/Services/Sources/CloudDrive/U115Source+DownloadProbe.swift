import Foundation
import PrimuseKit

extension U115Source {
    static let cdnRetryBackoffSeconds: TimeInterval = 0.6
    private static let plainPrefixFallbackMaxBytes: Int64 = 512 * 1024
    private static let diagnosticProbeListingLimit = 8
    private static let diagnosticProbeReadBytes: Int64 = 1024

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        guard length > 0 else { return Data() }
        let url = try await getDownloadURL(for: path)
        do {
            return try await helper.rangeRequest(
                url: url,
                offset: offset,
                length: length,
                userAgent: Self.userAgent,
                session: rangeSession
            )
        } catch let error where Self.isExpiredLink(error) {
            // 直链提前失效或被 115 CDN 瞬时 403 限流:退避片刻后丢掉旧链重换一次直链重试。
            try await sleep(Self.cdnRetryBackoffSeconds)
            dropDownloadURL(for: path, ifStill: url)
            let fresh = try await getDownloadURL(for: path)
            do {
                return try await helper.rangeRequest(
                    url: fresh,
                    offset: offset,
                    length: length,
                    userAgent: Self.userAgent,
                    session: rangeSession
                )
            } catch let retryError where Self.allowsPlainPrefixFallback(
                after: retryError,
                offset: offset,
                length: length
            ) {
                return try await fetchBoundedPrefixWithoutRange(url: fresh, maxLength: length)
            }
        }
    }

    /// 音乐源体检的真实字节探测:列出前几个目录,找到首个音频或 CUE 文件并发起 1KB 下载校验,
    /// 让 `proapi.115.com` 正常但 `115cdn.net` 拒连/403 的故障能在体检中直接暴露。
    func diagnosticDownloadProbe(roots: [String]) async throws -> Bool {
        var pending = roots.isEmpty ? ["0"] : roots
        var visited = Set<String>()
        var listed = 0
        while !pending.isEmpty, listed < Self.diagnosticProbeListingLimit {
            let folder = pending.removeFirst()
            let canonical = folder.isEmpty || folder == "/" ? "0" : folder
            guard visited.insert(canonical).inserted else { continue }
            let items = try await listFiles(at: canonical)
            listed += 1
            if let probeTarget = items.first(where: Self.isDiagnosticProbeCandidate) {
                let length = min(max(probeTarget.size, 1), Self.diagnosticProbeReadBytes)
                _ = try await fetchRange(path: probeTarget.path, offset: 0, length: length)
                return true
            }
            pending.append(contentsOf: items.filter(\.isDirectory).map(\.path))
        }
        return false
    }

    private static func isDiagnosticProbeCandidate(_ item: RemoteFileItem) -> Bool {
        guard !item.isDirectory, item.size > 0 else { return false }
        let ext = (item.name as NSString).pathExtension.lowercased()
        return ext == "cue" || PrimuseConstants.supportedAudioExtensions.contains(ext)
    }

    private static func allowsPlainPrefixFallback(after error: Error, offset: Int64, length: Int64) -> Bool {
        guard offset == 0,
              length > 0,
              length <= plainPrefixFallbackMaxBytes,
              !SpeculativeRangeRead.isActive else {
            return false
        }
        if case CloudDriveError.apiError(let code, _) = error {
            return code == 403
        }
        return false
    }

    private func fetchBoundedPrefixWithoutRange(url: URL, maxLength: Int64) async throws -> Data {
        let session = rangeSession
        return try await helper.scheduledOperation(url: url, timeoutSeconds: 60) {
            var request = Self.downloadRequest(url)
            request.timeoutInterval = 60
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                throw CloudDriveError.invalidResponse
            }
            try CloudDriveHelper.checkHTTPFailure(data: Data(), response: http)
            guard (200...299).contains(http.statusCode) else {
                throw CloudDriveError.apiError(http.statusCode, "Range request failed")
            }
            var data = Data()
            data.reserveCapacity(Int(min(maxLength, 64 * 1024)))
            for try await byte in bytes {
                data.append(byte)
                if Int64(data.count) >= maxLength { break }
            }
            return data
        }
    }
}
