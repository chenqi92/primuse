import Foundation
import PrimuseKit

/// One GET from a byte offset to the end of a file, handed over as it
/// arrives. Sequential fills use it where separate range requests are each
/// slow to start but a sustained transfer is fast.
final class ProgressiveHTTPByteStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct HTTPStatusError: Error, Equatable {
        let statusCode: Int
    }

    private struct CleartextRedirectSignal: Error {
        let nextRequest: URLRequest
    }

    private static let credentialHeaders: Set<String> = [
        "authorization", "proxy-authorization", "cookie", "cookie2", "referer",
    ]

    private let offset: Int64
    private let trustDelegate: SmartSSLDelegate
    private let lock = NSLock()
    private var requestSession: SourceRequestSession?
    private var task: URLSessionDataTask?
    private var cleartextTask: Task<Void, Never>?
    private var responseContinuation: CheckedContinuation<Void, Error>?
    private var dataContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var pendingCleartextRedirect: URLRequest?
    private var redirectCount = 0
    private var finishedError: Error?
    private var isFinished = false

    private init(offset: Int64, trustDelegate: SmartSSLDelegate = SmartSSLDelegate(redirectPolicy: .media)) {
        self.offset = offset
        self.trustDelegate = trustDelegate
    }

    /// Returns once the server has answered with the requested bytes (206
    /// from `offset`, or the whole file from 0); throws `HTTPStatusError`
    /// for any other status so the caller can refresh an expired link.
    static func open(
        url: URL,
        offset: Int64,
        userAgent: String?,
        configuration: URLSessionConfiguration? = nil
    ) async throws -> AsyncThrowingStream<Data, Error> {
        try await ProgressiveHTTPByteStream(offset: offset).start(
            url: url,
            userAgent: userAgent,
            baseConfiguration: configuration
        )
    }

    static func makeSanitizedConfiguration(
        from base: URLSessionConfiguration? = nil
    ) -> URLSessionConfiguration {
        let config = (base?.copy() as? URLSessionConfiguration) ?? .ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpAdditionalHeaders = config.httpAdditionalHeaders?.filter {
            !credentialHeaders.contains(String(describing: $0.key).lowercased())
        }
        return config
    }

    static func makeInitialRequest(url: URL, offset: Int64, userAgent: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return SourceCustomHeaderStore.shared.normalizing(request)
    }

    private func start(
        url: URL,
        userAgent: String?,
        baseConfiguration: URLSessionConfiguration?
    ) async throws -> AsyncThrowingStream<Data, Error> {
        let request = Self.makeInitialRequest(url: url, offset: offset, userAgent: userAgent)
        let configuration = Self.makeSanitizedConfiguration(from: baseConfiguration)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.onTermination = { [weak self] _ in self?.cancel() }
            self.storeDataContinuation(continuation)
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.installResponseContinuationAndBegin(
                    request: request,
                    configuration: configuration,
                    responseContinuation: continuation
                )
            }
        } onCancel: {
            self.cancel()
        }
        return stream
    }

    private func storeDataContinuation(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.lock()
        dataContinuation = continuation
        lock.unlock()
    }

    private func installResponseContinuationAndBegin(
        request: URLRequest,
        configuration: URLSessionConfiguration,
        responseContinuation: CheckedContinuation<Void, Error>
    ) {
        lock.lock()
        guard !isFinished else {
            let error = finishedError ?? CancellationError()
            lock.unlock()
            responseContinuation.resume(throwing: error)
            return
        }
        self.responseContinuation = responseContinuation
        lock.unlock()
        beginHop(request: request, configuration: configuration)
    }

    private func beginHop(
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) {
        guard let hopURL = request.url else {
            finish(with: URLError(.badURL))
            return
        }
        if TrustedHTTPTransport.requiresPlainSocket(for: hopURL) {
            beginCleartextHop(request: request, configuration: configuration)
            return
        }
        let rawSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let managed = SourceRequestSession(rawSession)
        let dataTask = rawSession.dataTask(with: request)
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            dataTask.cancel()
            managed.invalidateAndCancel()
            return
        }
        let oldSession = requestSession
        requestSession = managed
        task = dataTask
        pendingCleartextRedirect = nil
        lock.unlock()
        oldSession?.finishTasksAndInvalidate()
        dataTask.resume()
    }

    private func beginCleartextHop(
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) {
        var configuredRequest = request
        configuredRequest.timeoutInterval = 60 * 60
        let plainRequest = configuredRequest
        let runner = Task { [weak self] in
            guard let self else { return }
            do {
                try await TrustedHTTPTransport.streamCleartextBody(
                    for: plainRequest,
                    timeout: 60 * 60,
                    maximumBodyBytes: nil,
                    onResponse: { [weak self] http in
                        guard let self else { throw CancellationError() }
                        if let redirected = try self.nextRedirectedRequestIfAny(
                            from: plainRequest,
                            response: http
                        ) {
                            throw CleartextRedirectSignal(nextRequest: redirected)
                        }
                        if let rejection = self.responseRejectionError(for: http) {
                            throw rejection
                        }
                        self.markResponseAccepted()
                    },
                    onChunk: { [weak self] chunk in
                        self?.yieldChunk(chunk)
                    }
                )
                self.finish(with: nil)
            } catch let redirect as CleartextRedirectSignal {
                self.beginHop(request: redirect.nextRequest, configuration: configuration)
            } catch {
                self.finish(with: error)
            }
        }
        lock.lock()
        if isFinished {
            lock.unlock()
            runner.cancel()
            return
        }
        let oldSession = requestSession
        requestSession = nil
        task = nil
        cleartextTask = runner
        lock.unlock()
        oldSession?.finishTasksAndInvalidate()
    }

    private func nextRedirectedRequestIfAny(
        from currentRequest: URLRequest,
        response: HTTPURLResponse
    ) throws -> URLRequest? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode) else {
            return nil
        }
        let allowedCount: Bool = lock.withLock {
            redirectCount += 1
            return redirectCount <= HTTPMediaRedirectRequestPolicy.maximumRedirects
        }
        guard allowedCount else {
            throw URLError(.httpTooManyRedirects)
        }
        guard var redirected = HTTPMediaRedirectRequestPolicy.redirectedRequest(
            from: currentRequest,
            response: response
        ) else {
            return nil
        }
        redirected.httpShouldHandleCookies = false
        redirected.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return redirected
    }

    private func responseRejectionError(for http: HTTPURLResponse) -> Error? {
        let range = http.value(forHTTPHeaderField: "Content-Range")?.lowercased() ?? ""
        let answersRequest = (http.statusCode == 206 && range.hasPrefix("bytes \(offset)-"))
            || (http.statusCode == 200 && offset == 0)
        guard !answersRequest else { return nil }
        return (200...299).contains(http.statusCode)
            ? SpeculativeRangeReadError.rangeUnsupported
            : HTTPStatusError(statusCode: http.statusCode)
    }

    private func markResponseAccepted() {
        lock.lock()
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    private func yieldChunk(_ data: Data) {
        lock.lock()
        let continuation = dataContinuation
        lock.unlock()
        continuation?.yield(data)
    }

    func cancel() {
        finish(with: CancellationError())
    }

    private func finish(with error: Error?) {
        lock.lock()
        isFinished = true
        if finishedError == nil { finishedError = error }
        let response = responseContinuation
        let data = dataContinuation
        let activeTask = task
        let activeSession = requestSession
        let activeCleartext = cleartextTask
        responseContinuation = nil
        dataContinuation = nil
        task = nil
        requestSession = nil
        cleartextTask = nil
        pendingCleartextRedirect = nil
        lock.unlock()
        if let error {
            response?.resume(throwing: error)
            data?.finish(throwing: error)
        } else {
            response?.resume(throwing: URLError(.zeroByteResource))
            data?.finish()
        }
        activeCleartext?.cancel()
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trustDelegate.urlSession(session, didReceive: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trustDelegate.urlSession(session, task: task, didReceive: challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let currentReq = task.currentRequest ?? task.originalRequest
        guard let currentReq else {
            completionHandler(nil)
            return
        }
        do {
            guard let redirected = try nextRedirectedRequestIfAny(
                from: currentReq,
                response: response
            ) else {
                completionHandler(nil)
                return
            }
            if let destURL = redirected.url,
               TrustedHTTPTransport.requiresPlainSocket(for: destURL) {
                lock.withLock { pendingCleartextRedirect = redirected }
                completionHandler(nil)
                return
            }
            completionHandler(redirected)
        } catch {
            lock.withLock {
                if finishedError == nil { finishedError = error }
            }
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let cleartextHandoff: URLRequest? = lock.withLock {
            defer { pendingCleartextRedirect = nil }
            return pendingCleartextRedirect
        }
        if let cleartextHandoff {
            let nextConfig = Self.makeSanitizedConfiguration(from: session.configuration)
            completionHandler(.cancel)
            beginCleartextHop(request: cleartextHandoff, configuration: nextConfig)
            return
        }
        let priorRedirectFailure: Error? = lock.withLock { finishedError }
        if let priorRedirectFailure {
            completionHandler(.cancel)
            finish(with: priorRedirectFailure)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: URLError(.badServerResponse))
            return
        }
        if let rejection = responseRejectionError(for: http) {
            completionHandler(.cancel)
            finish(with: rejection)
            return
        }
        markResponseAccepted()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        yieldChunk(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let isCurrentTask: Bool = lock.withLock {
            guard self.task === task else { return false }
            return true
        }
        guard isCurrentTask else { return }
        finish(with: error)
    }
}
