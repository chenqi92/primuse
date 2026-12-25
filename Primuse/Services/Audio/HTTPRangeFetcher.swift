import Foundation
import PrimuseKit

final class HTTPRangeFetcher: @unchecked Sendable {
    private let urlLock = NSLock()
    private var currentURL: URL
    private let totalLength: Int64
    private let allowsCredentialFreeDLNAMediaCleartext: Bool
    private let refreshURL: (@Sendable () async throws -> URL?)?

    /// One session for every direct HTTP playback source and queue seed, so
    /// the next song reuses the connection (and TLS session) the current one
    /// already opened instead of handshaking again at each track change.
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 6
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(
            configuration: config,
            delegate: MediaHTTPRedirectSessionDelegate(trust: SmartSSLDelegate()),
            delegateQueue: nil
        )
    }()

    private let session: URLSession

    init(
        url: URL,
        totalLength: Int64,
        session: URLSession? = nil,
        allowsCredentialFreeDLNAMediaCleartext: Bool = false,
        refreshURL: (@Sendable () async throws -> URL?)? = nil
    ) {
        self.currentURL = url
        self.totalLength = totalLength
        self.session = session ?? Self.sharedSession
        self.allowsCredentialFreeDLNAMediaCleartext = allowsCredentialFreeDLNAMediaCleartext
        self.refreshURL = refreshURL
    }

    var activeURL: URL {
        urlLock.withLock { currentURL }
    }

    private func updateActiveURL(_ freshURL: URL) {
        urlLock.withLock { currentURL = freshURL }
    }

    func fetch(offset: Int64, length: Int64) async throws -> Data {
        let initial = activeURL
        if allowsCredentialFreeDLNAMediaCleartext {
            return try await TrustedHTTPTransport.withCredentialFreeDLNAMediaAccess(initialURL: initial) {
                try await performFetch(offset: offset, length: length)
            }
        }
        return try await performFetch(offset: offset, length: length)
    }

    private func performFetch(offset: Int64, length: Int64) async throws -> Data {
        let initial = activeURL
        do {
            return try await performSingleFetch(url: initial, offset: offset, length: length)
        } catch let httpError as RemoteMediaHTTPError
            where (httpError.statusCode == 401 || httpError.statusCode == 403) && refreshURL != nil {
            guard let refreshURL,
                  let refreshed = try await refreshURL(),
                  let scheme = refreshed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                throw httpError
            }
            updateActiveURL(refreshed)
            return try await performSingleFetch(url: refreshed, offset: offset, length: length)
        }
    }

    private func performSingleFetch(url: URL, offset: Int64, length: Int64) async throws -> Data {
        guard let rangeHeader = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return Data()
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = TrustedHTTPTransport.requiresPlainSocket(for: url)
            ? RangeFetchDeadline.defaultTotalLimit
            : 60

        let wholeResourceLimit = Int(clamping: totalLength)
        let maxBytes = wholeResourceLimit > Int.max - 64 * 1_024
            ? Int.max
            : max(PlainHTTPClient.defaultMaxBytes, wholeResourceLimit + 64 * 1_024)
        let (data, response) = try await TrustedHTTPTransport.mediaResponseFollowingRedirects(
            for: request,
            session: session,
            load: { request, session in
                try await TrustedHTTPTransport.dataWithoutRedirects(
                    for: request, session: session, maxBytes: maxBytes
                )
            },
            discard: { _ in }
        )
        guard let http = response as? HTTPURLResponse else {
            throw AudioDecoderError.decodingFailed("Invalid HTTP range response")
        }
        if http.statusCode == 416, offset >= totalLength { return Data() }
        guard (200...299).contains(http.statusCode) else {
            throw RemoteMediaHTTPError(
                service: "HTTP media", statusCode: http.statusCode,
                retryAfter: RemoteMediaHTTPError.retryDelay(from: http)
            )
        }
        if httpMediaResponseLooksLikeErrorBody(http, data: data) {
            throw AudioDecoderError.decodingFailed("HTTP server returned a non-audio response")
        }

        switch http.statusCode {
        case 206:
            guard HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) == totalLength else {
                throw AudioDecoderError.decodingFailed("Invalid HTTP Content-Range response")
            }
            return data
        case 200 where offset == 0 && Int64(data.count) == totalLength:
            return data
        case 200:
            throw AudioDecoderError.decodingFailed("HTTP server ignored Range")
        default:
            throw AudioDecoderError.decodingFailed("Invalid HTTP range response")
        }
    }
}
