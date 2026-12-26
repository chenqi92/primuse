#if os(tvOS)
import Foundation
import PrimuseKit

extension TVS3Lister {
    static let maximumListResponseBytes = 8 * 1_024 * 1_024

    static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(
            configuration: configuration,
            delegate: TVInsecureTLSDelegate(),
            delegateQueue: nil
        )
    }

    func fetchSignedPageData(from url: URL) async throws -> (Data, URLResponse) {
        try await StreamResolverHTTPTransport.data(
            from: url,
            session: session,
            maximumBytes: Self.maximumListResponseBytes
        )
    }
}
#endif
