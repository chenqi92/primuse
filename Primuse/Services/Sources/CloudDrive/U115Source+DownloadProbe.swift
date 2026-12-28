import Foundation
import PrimuseKit

extension U115Source {
    static let cdnRetryBackoffSeconds: TimeInterval = 0.6
    private static let plainPrefixFallbackMaxBytes: Int64 = 512 * 1024
    private static let diagnosticProbeListingLimit = 8
    private static let diagnosticProbeReadBytes: Int64 = 1024

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        guard length > 0 else { return Data() }
        let url = try await getDownloadURL(for: path)
        do {
            return try await helper.rangeRequest(
                url: url,
                offset: offset,
                length: length,
                userAgent: Self.userAgent,
                priority: priority,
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
                    priority: priority,
                    session: rangeSession
                )
            } catch let retryError where Self.allowsPlainPrefixFallback(
                after: retryError,
                offset: offset,
                length: length
            ) {
                return try await fetchBoundedPrefixWithoutRange(
                    url: fresh, maxLength: length, priority: priority
                )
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

    private func fetchBoundedPrefixWithoutRange(
        url: URL,
        maxLength: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        let session = rangeSession
        return try await helper.scheduledOperation(
            url: url, timeoutSeconds: 60, priority: priority.executorPriority
        ) {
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

    /// 电视端解析器与扫描共用的刷新入口(见 `CloudTokenRefreshProvider`):按 sourceID 走同一个
    /// `CloudTokenManager` 去重任务,用钥匙串里最新的那一对。钥匙串里没有这个源的 token 时返回 nil,
    /// 解析器改用同步来的凭据自己刷新。`didRefresh` 仅在本次真的换出了新一对令牌时为 `true`,
    /// 避免把钥匙串里未经校验的旧值反向回写到凭据包。
    static func sharedTokenRefresh(
        sourceID: String,
        rejectedAccessToken: String?,
        synced: SourceCredential
    ) async throws -> CloudCredentialRefresh? {
        let helper = CloudDriveHelper(sourceID: sourceID)
        let manager = helper.tokenManager
        let initialTokens: CloudTokenManager.Tokens
        switch await manager.lookupTokens() {
        case .found(let existing):
            initialTokens = existing
        case .temporarilyUnavailable(let status):
            // 钥匙串暂时读不了时不拿凭据包里可能已经作废的那个去换。
            throw CloudDriveError.credentialTemporarilyUnavailable(status)
        case .notFound, .failed:
            return nil
        }
        let refresh: @Sendable (CloudTokenManager.Tokens) async throws -> CloudTokenManager.Tokens = { tokens in
            try await refreshTokens(tokens, helper: helper, session: .shared)
        }
        let trigger = rejectedAccessToken.map { CloudTokenManager.RefreshTrigger.ifMatches($0) } ?? .ifExpired
        let tokens: CloudTokenManager.Tokens
        var didRotate = false
        do {
            tokens = try await manager.refreshDeduped(trigger, refresh: refresh)
            didRotate = tokens.accessToken != initialTokens.accessToken
                || tokens.refreshToken != initialTokens.refreshToken
        } catch CloudDriveError.tokenRefreshFailed(let reason) {
            // 钥匙串里那个被拒了,同步来的凭据里却是另一个(别的设备刷新后经凭据包或扫码先到了):用它再换一次。
            let storedRefresh = await manager.getTokens()?.refreshToken
            guard let syncedRefresh = synced.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !syncedRefresh.isEmpty, syncedRefresh != storedRefresh else {
                throw CloudDriveError.tokenRefreshFailed(reason)
            }
            let candidate = CloudTokenManager.Tokens(accessToken: synced.token ?? "", refreshToken: syncedRefresh)
            tokens = try await manager.refreshDeduped(.force) { _ in
                try await refreshTokens(candidate, helper: helper, session: .shared)
            }
            didRotate = true
        }
        return CloudCredentialRefresh(
            credential: SourceCredential(token: tokens.accessToken, refreshToken: tokens.refreshToken),
            expiresAt: tokens.expiresAt,
            tokenType: tokens.tokenType,
            didRefresh: didRotate
        )
    }
}
