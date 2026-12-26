import Foundation
import PrimuseKit

extension OneDriveSource {
    /// Warms `downloadURLCache` using Microsoft Graph JSON batching (`POST /$batch`,
    /// at most 20 GET sub-requests per call) so backfill fetches avoid one metadata
    /// round-trip per song. Best-effort: failures are logged and never thrown.
    func prefetchMetadata(paths: [String]) async {
        let now = Date()
        let needed = paths.filter { downloadURLCache.peek(forKey: $0, now: now) == nil }
        let batches = OneDriveBatchPrefetchPolicy.makeBatches(paths: needed)
        guard !batches.isEmpty else { return }

        guard let batchURL = URL(string: "\(Self.graphBase)/$batch") else { return }
        var resolvedCount = 0
        for batch in batches {
            guard !Task.isCancelled else { return }
            do {
                let token = try await getToken()
                let (data, http) = try await helper.withTokenRetry(
                    initialToken: token,
                    refresh: refreshToken
                ) { @Sendable tok in
                    try await self.helper.makeAuthorizedRequest(
                        url: batchURL,
                        method: "POST",
                        body: batch.body,
                        contentType: "application/json",
                        accessToken: tok,
                        isIdempotent: true,
                        session: self.session
                    )
                }
                guard http.statusCode == 200 else {
                    if http.statusCode == 429 { return }
                    plog("⚠️ OneDrive prefetchMetadata batch HTTP \(http.statusCode)")
                    continue
                }
                let parsed = OneDriveBatchPrefetchPolicy.parseBatchResponse(
                    data,
                    idToPath: batch.idToPath
                )
                let insertedAt = Date()
                for (path, url) in parsed {
                    downloadURLCache.insert(url, forKey: path, ttl: Self.downloadURLTTL, now: insertedAt)
                    resolvedCount += 1
                }
            } catch let failure as HTTPResponseFailure where failure.isRateLimited || failure.statusCode == 429 {
                plog("⚠️ OneDrive prefetchMetadata rate-limited; stopping prefetch batch")
                return
            } catch CloudDriveError.rateLimited {
                plog("⚠️ OneDrive prefetchMetadata rate-limited; stopping prefetch batch")
                return
            } catch {
                guard !Task.isCancelled else { return }
                plog("⚠️ OneDrive prefetchMetadata batch failed: \(error.localizedDescription)")
            }
        }
        if resolvedCount > 0 {
            plog("☁️ OneDrive prefetchMetadata: warmed \(resolvedCount)/\(needed.count) download URLs in \(batches.count) batch(es)")
        }
    }
}
