import Foundation

extension TrustedHTTPTransport {
    enum ResponseBodyPolicy {
        case complete
        // Only a 206 body may supply bytes. The caller still needs other statuses and Retry-After.
        case cloudRange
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
        policy: ResponseBodyPolicy = .complete
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard maxBytes >= 0 else { throw URLError(.dataLengthExceedsMaximum) }
        let progress = DownloadProgress.observer
        let delegate = BoundedDataTaskDelegate(maxBytes: maxBytes, policy: policy, progress: progress)
        let task = session.dataTask(with: request)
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
    private let maxBytes: Int
    private let policy: TrustedHTTPTransport.ResponseBodyPolicy
    private let progress: (@Sendable (Int) -> Void)?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var isCancelled = false
    private var completedEarly = false
    private var terminalError: Error?
    private var response: URLResponse?
    private var data = Data()
    private var unreported = 0

    init(maxBytes: Int, policy: TrustedHTTPTransport.ResponseBodyPolicy, progress: (@Sendable (Int) -> Void)?) {
        self.maxBytes = maxBytes
        self.policy = policy
        self.progress = progress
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
        if policy == .cloudRange, (response as? HTTPURLResponse)?.statusCode != 206 || maxBytes == 0 {
            completedEarly = true
            lock.unlock()
            progress?(0)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0,
           response.expectedContentLength <= Int64(maxBytes) {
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
        let remaining = maxBytes - data.count
        if policy == .complete, chunk.count > remaining {
            terminalError = URLError(.dataLengthExceedsMaximum)
        } else {
            let accepted = min(remaining, chunk.count)
            data.append(chunk.prefix(accepted))
            unreported += accepted
            if unreported >= stride {
                toReport = policy == .cloudRange ? unreported / stride * stride : unreported
                unreported -= toReport
            }
            // Let exact Content-Length requests finish normally so the connection can be reused.
            if policy == .cloudRange, data.count == maxBytes,
               chunk.count > remaining || response?.expectedContentLength != Int64(maxBytes) {
                completedEarly = true
            }
        }
        let stop = completedEarly || terminalError != nil
        lock.unlock()
        if let progress, toReport > 0 {
            if policy == .cloudRange {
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
        let terminalError = self.terminalError
        let finalResponse = self.response ?? task.response
        let finalData = self.data
        let remainingProgress = self.unreported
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
