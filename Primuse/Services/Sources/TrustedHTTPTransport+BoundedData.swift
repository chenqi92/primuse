import Foundation
import PrimuseKit

import PrimuseKit

extension TrustedHTTPTransport {
    enum DigestCredentials {
        struct Context: Sendable {
            let username: String
            let password: String
            let endpoint: NetworkEndpointIdentity?
            let onChallenge: (@Sendable (HTTPDigestChallengePolicy.Challenge) -> Void)?
        }

        @TaskLocal static var current: Context?
    }

    static func digestRetryRequest(
        for request: URLRequest,
        response: URLResponse
    ) -> URLRequest? {
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 401,
              let targetURL = http.url ?? request.url,
              let challenge = HTTPDigestChallengePolicy.preferredChallenge(from: http) else {
            return nil
        }
        let existingAuth = request.value(forHTTPHeaderField: "Authorization")
        if let sentNonce = HTTPDigestChallengePolicy.extractDigestNonce(fromAuthorizationHeader: existingAuth),
           sentNonce == challenge.nonce, !challenge.isStale {
            return nil
        }
        let credentials: (username: String, password: String)?
        if let context = DigestCredentials.current,
           NetworkCredentialPolicy.allowsCredentialChallenge(
               from: context.endpoint, to: NetworkEndpointIdentity(url: targetURL)
           ) {
            context.onChallenge?(challenge)
            credentials = (context.username, context.password)
        } else if let basic = HTTPDigestChallengePolicy.basicCredentials(fromAuthorizationHeader: existingAuth),
                  NetworkCredentialPolicy.allowsCredentialChallenge(
                      from: request.url.flatMap(NetworkEndpointIdentity.init(url:)),
                      to: NetworkEndpointIdentity(url: targetURL)
                  ) {
            credentials = basic
        } else {
            credentials = nil
        }
        guard let credentials, (!credentials.username.isEmpty || !credentials.password.isEmpty),
              let digestHeader = HTTPDigestChallengePolicy.authorizationHeader(
                  for: challenge, username: credentials.username, password: credentials.password,
                  method: request.httpMethod ?? "GET", url: targetURL, body: request.httpBody
              ) else { return nil }
        var retried = request
        retried.url = targetURL
        retried.setValue(digestHeader, forHTTPHeaderField: "Authorization")
        return retried
    }

    enum ResponseBodyPolicy: Equatable {
        case complete
        // Only a 206 body may supply audio bytes; non-2xx error responses still
        // read a bounded prefix so provider adapters can inspect JSON quota codes.
        case cloudRange
        // Like cloudRange, except a 200 OK body up to maxWholeBodyBytes is retained for small whole-file acceptance.
        case cloudRangeAllowingWholeResource(maxWholeBodyBytes: Int)

        var isCloudRangeStyle: Bool {
            switch self {
            case .complete: false
            case .cloudRange, .cloudRangeAllowingWholeResource: true
            }
        }

        var wholeResourceLimit: Int? {
            if case .cloudRangeAllowingWholeResource(let limit) = self, limit > 0 {
                return limit
            }
            return nil
        }
    }

    /// URLSession's `data(for:)` buffers the entire response before callers can
    /// validate a Range response. A proxy that silently returns the whole media
    /// resource would therefore bypass `maxBytes` and can exhaust memory. Read
    /// the response incrementally so HTTPS and local HTTP have the same hard
    /// bound as `PlainHTTPClient`.
    static func boundedSessionData(
        for request: URLRequest,
        session: URLSession,
        maxBytes: Int,
        policy: ResponseBodyPolicy = .complete,
        priority: RequestExecutor.Priority = .normal
    ) async throws -> (Data, URLResponse) {
        let first = try await singleBoundedSessionData(
            for: request, session: session, maxBytes: maxBytes, policy: policy, priority: priority
        )
        guard let retryRequest = digestRetryRequest(for: request, response: first.1) else {
            return first
        }
        return try await singleBoundedSessionData(
            for: retryRequest, session: session, maxBytes: maxBytes, policy: policy, priority: priority
        )
    }

    private static func singleBoundedSessionData(
        for request: URLRequest,
        session: URLSession,
        maxBytes: Int,
        policy: ResponseBodyPolicy,
        priority: RequestExecutor.Priority
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard maxBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        let progress = DownloadProgress.observer
        let delegate = BoundedDataTaskDelegate(maxBytes: maxBytes, policy: policy, progress: progress)
        let task = session.dataTask(with: request)
        task.priority = priority.urlSessionTaskPriority
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

final class BoundedDataTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Bounded JSON/text prefix retained for non-2xx `.cloudRange` responses
    /// (e.g. Google Drive 403 `rateLimitExceeded` / `userRateLimitExceeded`).
    static let cloudRangeErrorBodyLimit = 16 * 1_024

    private let maxBytes: Int
    private var effectiveMaxBytes: Int
    private var isCloudRangeErrorBody = false
    private let policy: TrustedHTTPTransport.ResponseBodyPolicy
    private let progress: (@Sendable (Int) -> Void)?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var isCancelled = false
    private var completedEarly = false
    private var wholeResourceOverflowed = false
    private var readingWholeResourceOn200 = false
    private var effectiveLimit: Int
    private var terminalError: Error?
    private var response: URLResponse?
    private var data = Data()
    private var unreported = 0

    init(maxBytes: Int, policy: TrustedHTTPTransport.ResponseBodyPolicy, progress: (@Sendable (Int) -> Void)?) {
        self.maxBytes = maxBytes
        self.effectiveMaxBytes = maxBytes
        self.policy = policy
        self.progress = progress
        self.effectiveLimit = maxBytes
    }

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<(Data, URLResponse), Error>
    ) {
        // 会话可能在建任务后被作废。先接管回调，再检查之前的取消是否已经送达。
        task.delegate = self
        let canStart = task.state == .suspended
        lock.lock()
        if isCancelled || !canStart {
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if isCancelled {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        self.response = response
        if policy.isCloudRangeStyle {
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            if statusCode == 206 {
                if maxBytes == 0 {
                    completedEarly = true
                    lock.unlock()
                    progress?(0)
                    completionHandler(.cancel)
                    return
                }
                effectiveLimit = maxBytes
                isCloudRangeErrorBody = false
            } else if statusCode == 200,
                      let wholeLimit = policy.wholeResourceLimit,
                      maxBytes > 0,
                      response.expectedContentLength <= Int64(wholeLimit) {
                readingWholeResourceOn200 = true
                effectiveLimit = wholeLimit
                isCloudRangeErrorBody = false
            } else if let statusCode, !(200...299).contains(statusCode) {
                // Non-2xx error responses (403 quota JSON, 429, 5xx) retain a small
                // bounded prefix for provider validation without buffering whole files.
                effectiveLimit = Self.cloudRangeErrorBodyLimit
                isCloudRangeErrorBody = true
                if response.expectedContentLength > 0 {
                    data.reserveCapacity(min(Int(clamping: response.expectedContentLength), Self.cloudRangeErrorBodyLimit))
                }
                lock.unlock()
                completionHandler(.allow)
                return
            } else {
                if statusCode == 200 { wholeResourceOverflowed = true }
                completedEarly = true
                lock.unlock()
                progress?(0)
                completionHandler(.cancel)
                return
            }
        }
        if response.expectedContentLength > 0,
           response.expectedContentLength <= Int64(effectiveLimit) {
            data.reserveCapacity(min(Int(response.expectedContentLength), 4 * 1_024 * 1_024))
        }
        lock.unlock()
        progress?(0)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var toReport = 0
        let stride = 16 * 1024
        lock.lock()
        if isCancelled || terminalError != nil || completedEarly {
            lock.unlock()
            return
        }
        let remaining = effectiveLimit - data.count
        if policy == .complete, chunk.count > remaining {
            terminalError = URLError(.dataLengthExceedsMaximum)
        } else if readingWholeResourceOn200, chunk.count > remaining {
            wholeResourceOverflowed = true
            completedEarly = true
        } else {
            let accepted = min(remaining, chunk.count)
            data.append(chunk.prefix(accepted))
            if !isCloudRangeErrorBody {
                unreported += accepted
                if unreported >= stride {
                    toReport = policy.isCloudRangeStyle ? unreported / stride * stride : unreported
                    unreported -= toReport
                }
            }
            // Let exact Content-Length requests finish normally so the connection can be reused.
            if policy.isCloudRangeStyle, !readingWholeResourceOn200, data.count == effectiveLimit,
               chunk.count > remaining || response?.expectedContentLength != Int64(effectiveLimit) {
                completedEarly = true
            }
        }
        let stop = completedEarly || terminalError != nil
        lock.unlock()
        if let progress, toReport > 0 {
            if policy.isCloudRangeStyle {
                for _ in 0..<(toReport / stride) { progress(stride) }
            } else {
                progress(toReport)
            }
        }
        if stop { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let continuation = self.continuation else {
            isCancelled = true
            lock.unlock()
            return
        }
        self.continuation = nil
        self.task = nil
        let isCancelled = self.isCancelled
        let completedEarly = self.completedEarly
        let wholeResourceOverflowed = self.wholeResourceOverflowed
        let effectiveLimit = self.effectiveLimit
        let terminalError = self.terminalError
        let finalResponse = self.response ?? task.response
        let finalData = wholeResourceOverflowed ? Data(count: effectiveLimit + 1) : self.data
        let remainingProgress = wholeResourceOverflowed ? 0 : self.unreported
        self.data = Data()
        self.unreported = 0
        lock.unlock()

        if isCancelled {
            continuation.resume(throwing: error ?? CancellationError())
            return
        }
        if let terminalError {
            continuation.resume(throwing: terminalError)
            return
        }
        if let error, !completedEarly {
            continuation.resume(throwing: error)
            return
        }
        guard let finalResponse else {
            continuation.resume(throwing: URLError(.badServerResponse))
            return
        }
        if remainingProgress > 0 {
            progress?(remainingProgress)
        }
        continuation.resume(returning: (finalData, finalResponse))
    }
}
