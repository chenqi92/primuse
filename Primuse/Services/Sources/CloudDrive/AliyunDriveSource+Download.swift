import Foundation
import PrimuseKit

extension AliyunDriveSource {
    func localURL(for path: String) async throws -> URL {
        if helper.hasCached(path: path) { return helper.cachedURL(for: path) }
        let url = try await getDownloadURL(for: path)
        do {
            return try await helper.downloadToCache(request: URLRequest(url: url), for: path, session: downloadSession)
        } catch where CloudDriveHelper.isExpiredDownloadLinkError(error) {
            await invalidateDownloadURL(for: path)
            let fresh = try await getDownloadURL(for: path)
            return try await helper.downloadToCache(request: URLRequest(url: fresh), for: path, session: downloadSession)
        }
    }

    func fetchRange(path: String, offset: Int64, length: Int64) async throws -> Data {
        try await fetchRange(path: path, offset: offset, length: length, priority: .userInitiated)
    }

    func fetchRange(
        path: String,
        offset: Int64,
        length: Int64,
        priority: RangeFetchPriority
    ) async throws -> Data {
        let url = try await getDownloadURL(for: path)
        do {
            return try await helper.rangeRequest(url: url, offset: offset, length: length, priority: priority, session: rangeSession)
        } catch where CloudDriveHelper.isExpiredDownloadLinkError(error) {
            await invalidateDownloadURL(for: path)
            let fresh = try await getDownloadURL(for: path)
            return try await helper.rangeRequest(url: fresh, offset: offset, length: length, priority: priority, session: rangeSession)
        }
    }

    func getDownloadURL(for path: String) async throws -> URL {
        if let cached = downloadURLCache.value(forKey: path) {
            return cached
        }
        return try await downloadURLCoalescer.run(forKey: path) { [self] in
            try await self.requestDownloadURL(for: path)
        }
    }

    func invalidateDownloadURL(for path: String) async {
        downloadURLCache.removeValue(forKey: path)
        await downloadURLCoalescer.invalidate(forKey: path)
    }

    private func requestDownloadURL(for path: String) async throws -> URL {
        if let cached = downloadURLCache.value(forKey: path) { return cached }
        guard let driveId else { throw CloudDriveError.notAuthenticated }
        let token = try await getToken()
        let body: [String: Any] = ["drive_id": driveId, "file_id": path]
        let bodyData = try SafeJSONSerialization.data(withJSONObject: body)
        let (data, http) = try await helper.withTokenRetry(initialToken: token, refresh: refreshToken) { @Sendable tok in
            try await self.helper.makeAuthorizedRequest(
                url: URL(string: "\(Self.apiBase)/adrive/v1.0/openFile/getDownloadUrl")!,
                method: "POST",
                body: bodyData,
                contentType: "application/json",
                accessToken: tok,
                session: self.session
            )
        }
        guard http.statusCode == 200 else {
            throw CloudDriveError.apiError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard let downloadUrl = json["url"] as? String, let fileURL = URL(string: downloadUrl) else {
            throw CloudDriveError.fileNotFound(path)
        }
        downloadURLCache.insert(fileURL, forKey: path, ttl: Self.downloadURLTTL)
        return fileURL
    }
}
