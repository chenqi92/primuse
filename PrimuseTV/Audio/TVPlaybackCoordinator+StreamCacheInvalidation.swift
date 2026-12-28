#if os(tvOS)
import Foundation
import PrimuseKit

extension TVPlaybackCoordinator {
    /// Returns `true` when an HTTP/stream failure suggests a cached short-lived
    /// cloud download URL expired early or was rejected after an IP/network change.
    nonisolated static func isStaleCachedStreamURLError(_ error: Error) -> Bool {
        if CloudDriveStreamURLCache.shouldInvalidateCachedURL(for: error) {
            return true
        }
        if let cdnFailure = error as? TVRedirectedCDNFailure {
            return CloudDriveStreamURLCache.isStaleDownloadURLStatusCode(cdnFailure.statusCode)
        }
        return false
    }

    func invalidateCachedStreamURLIfStale(
        _ error: Error,
        source: MusicSource,
        fileID: String
    ) async {
        guard Self.isStaleCachedStreamURLError(error) else { return }
        await registry.invalidateCachedStreamURL(sourceID: source.id, fileID: fileID)
    }

    /// Resolves (or adopts a prepared) stream and fetches the WAV prefix,
    /// invalidating any cached cloud download URL and re-minting once on HTTP 401/403/410.
    func fetchResolvedWAVPrefixWithStaleURLRetry(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        requestID: UUID,
        canAdoptPrepared: Bool,
        maximumLength: Int64,
        session: URLSession,
        redirectMode: StreamResolverHTTPRedirectMode
    ) async throws -> (resolved: ResolvedStream, fetched: TVWAVPrefixFetcher.PrefixResponse) {
        let initial: ResolvedStream
        if canAdoptPrepared,
           let prepared = await takePreparedStream(for: song, source: source, credential: credential) {
            initial = prepared
        } else {
            initial = try await resolveStream(
                song: song, source: source, credential: credential, requestID: requestID, retried: false
            )
        }
        do {
            let fetched = try await TVWAVPrefixFetcher.fetchHTTPPrefix(
                initial, maximumLength: maximumLength, session: session, redirectMode: redirectMode
            )
            return (initial, fetched)
        } catch {
            guard Self.isStaleCachedStreamURLError(error) else { throw error }
            await registry.invalidateCachedStreamURL(sourceID: source.id, fileID: song.filePath)
            let refreshed = try await resolveStream(
                song: song, source: source, credential: credential, requestID: requestID, retried: false
            )
            do {
                let fetched = try await TVWAVPrefixFetcher.fetchHTTPPrefix(
                    refreshed, maximumLength: maximumLength, session: session, redirectMode: redirectMode
                )
                return (refreshed, fetched)
            } catch {
                await invalidateCachedStreamURLIfStale(error, source: source, fileID: song.filePath)
                throw error
            }
        }
    }

    /// Resolves and downloads an HTTP stream to a temporary file for non-native decoding,
    /// invalidating any cached cloud download URL and re-minting once on HTTP 401/403/410.
    func downloadHTTPStreamWithStaleURLRetry(
        song: Song,
        source: MusicSource,
        credential: SourceCredential?,
        budget: Int64,
        requestID: UUID?,
        ensureWanted: () throws -> Void
    ) async throws -> (url: URL, response: URLResponse) {
        for attempt in 0...1 {
            let resolved: ResolvedStream
            if let requestID {
                resolved = try await resolveStream(
                    song: song, source: source, credential: credential, requestID: requestID, retried: false
                )
            } else {
                resolved = try await BaiduPanStreamResolver.$diagnosticLogger.withValue({ plog($0) }) {
                    try await registry.resolve(for: song, source: source, credential: credential)
                }
            }
            try ensureWanted()
            var req = URLRequest(url: resolved.url)
            for (k, v) in resolved.headers { req.setValue(v, forHTTPHeaderField: k) }
            let (downloadedURL, response) = try await downloadDecodedRequest(
                req, source: source, budget: budget, requestID: requestID
            )
            if let http = response as? HTTPURLResponse,
               CloudDriveStreamURLCache.isStaleDownloadURLStatusCode(http.statusCode) {
                await registry.invalidateCachedStreamURL(sourceID: source.id, fileID: song.filePath)
                if attempt == 0 {
                    try? FileManager.default.removeItem(at: downloadedURL)
                    continue
                }
            }
            return (downloadedURL, response)
        }
        throw StreamResolveError.cannotBuildURL
    }
}
#endif
