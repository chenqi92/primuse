import Foundation

/// Refuses HTTP 30x redirects so relay installation tokens and App Attest assertions
/// are never forwarded to an unexpected host or URL.
final class PrimuseAIRelayRedirectRefusingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = PrimuseAIRelayRedirectRefusingDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

extension PrimuseAIRelayClient {
    /// Clears the stored credential only if it still matches the exact installation/key/token
    /// that failed. Prevents a late 401 from an older concurrent request from wiping a fresh
    /// re-enrollment completed by another request.
    func clearCredentialIfMatching(_ failed: PrimuseAIRelayCredential?) async throws {
        guard let failed else { return }
        do {
            guard let current = try await credentialStore.load() else { return }
            guard current.installationID == failed.installationID,
                  current.keyID == failed.keyID,
                  current.accessToken == failed.accessToken else {
                return
            }
        } catch PrimuseAIRelayError.credentialCorrupted {
            try await credentialStore.clear()
            return
        }
        try await credentialStore.clear()
    }

    nonisolated static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestIdleTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        return URLSession(
            configuration: configuration,
            delegate: PrimuseAIRelayRedirectRefusingDelegate.shared,
            delegateQueue: nil
        )
    }
}
