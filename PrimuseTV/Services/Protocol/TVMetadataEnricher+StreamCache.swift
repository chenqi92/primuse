#if os(tvOS)
import Foundation
import PrimuseKit

actor TVResolvedStreamMetadataReader: ByteRangeReader {
    private let resolved: ResolvedStream
    private let session: URLSession
    private let onStaleURL: (@Sendable () async -> Void)?
    private var knownContentLength: Int64?

    init(
        resolved: ResolvedStream,
        contentLength: Int64,
        session: URLSession,
        onStaleURL: (@Sendable () async -> Void)? = nil
    ) {
        self.resolved = resolved
        self.session = session
        self.onStaleURL = onStaleURL
        knownContentLength = contentLength > 0 ? contentLength : nil
    }

    func contentLength() async throws -> Int64 {
        try Task.checkCancellation()
        if let knownContentLength { return knownContentLength }
        let (_, total) = try await fetch(offset: 0, length: 2)
        knownContentLength = total
        return total
    }

    func read(offset: Int64, length: Int64) async throws -> Data {
        try Task.checkCancellation()
        guard offset >= 0, length > 0 else { return Data() }
        let (data, total) = try await fetch(offset: offset, length: length)
        try Task.checkCancellation()
        if let knownContentLength, knownContentLength != total {
            throw URLError(.badServerResponse)
        }
        knownContentLength = total
        return data
    }

    private func fetch(offset: Int64, length: Int64) async throws -> (Data, Int64) {
        guard let range = SafeByteRange.httpHeader(offset: offset, length: length) else {
            return (Data(), knownContentLength ?? 0)
        }
        var request = URLRequest(url: resolved.url)
        for (key, value) in resolved.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 12

        let (data, response) = try await StreamResolverHTTPTransport.data(
            for: request,
            session: session,
            maximumBytes: Int(clamping: length),
            redirectMode: resolved.headers[FnMusicAPIProtocol.authxHeaderField] != nil ? .fnMusic : .media
        )
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        switch http.statusCode {
        case 206:
            guard let total = HTTPByteRangeResponsePolicy.validatedTotalLength(
                contentRange: http.value(forHTTPHeaderField: "Content-Range"),
                contentLength: http.value(forHTTPHeaderField: "Content-Length")
                    .flatMap(Int64.init),
                bodyLength: data.count,
                requestedOffset: offset,
                requestedLength: length
            ) else {
                throw URLError(.badServerResponse)
            }
            return (data, total)
        case 200:
            guard offset == 0,
                  HTTPByteRangeResponsePolicy.acceptsWholeResourceResponse(
                    bodyLength: data.count,
                    requestedOffset: offset,
                    requestedLength: length
                  ) else {
                throw URLError(.badServerResponse)
            }
            return (data, Int64(data.count))
        default:
            if CloudDriveStreamURLCache.isStaleDownloadURLStatusCode(http.statusCode) {
                await onStaleURL?()
            }
            throw StreamResolveError.badServerResponse(http.statusCode)
        }
    }
}
#endif
