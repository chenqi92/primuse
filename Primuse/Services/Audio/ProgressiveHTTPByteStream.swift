import Foundation
import PrimuseKit

/// One GET from a byte offset to the end of a file, handed over as it
/// arrives. Sequential fills use it where separate range requests are each
/// slow to start but a sustained transfer is fast.
final class ProgressiveHTTPByteStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct HTTPStatusError: Error, Equatable {
        let statusCode: Int
    }

    private let offset: Int64
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var responseContinuation: CheckedContinuation<Void, Error>?
    private var dataContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var finishedError: Error?
    private var isFinished = false

    private init(offset: Int64) {
        self.offset = offset
    }

    /// Returns once the server has answered with the requested bytes (206
    /// from `offset`, or the whole file from 0); throws `HTTPStatusError`
    /// for any other status so the caller can refresh an expired link.
    static func open(url: URL, offset: Int64, userAgent: String?) async throws -> AsyncThrowingStream<Data, Error> {
        try await ProgressiveHTTPByteStream(offset: offset).start(url: url, userAgent: userAgent)
    }

    private func start(url: URL, userAgent: String?) async throws -> AsyncThrowingStream<Data, Error> {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.onTermination = { [weak self] _ in self?.cancel() }
            self.storeDataContinuation(continuation)
        }
        // The session keeps its delegate until invalidated; completion and
        // cancellation both invalidate it.
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if storeStart(session: session, task: task, responseContinuation: continuation) {
                    task.resume()
                }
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

    private func storeStart(
        session: URLSession,
        task: URLSessionDataTask,
        responseContinuation: CheckedContinuation<Void, Error>
    ) -> Bool {
        lock.lock()
        guard !isFinished else {
            // Cancelled before the request went out.
            let error = finishedError ?? CancellationError()
            lock.unlock()
            responseContinuation.resume(throwing: error)
            session.invalidateAndCancel()
            return false
        }
        self.session = session
        self.task = task
        self.responseContinuation = responseContinuation
        lock.unlock()
        return true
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
        let task = self.task
        let session = self.session
        responseContinuation = nil
        dataContinuation = nil
        self.task = nil
        self.session = nil
        lock.unlock()
        if let error {
            response?.resume(throwing: error)
            data?.finish(throwing: error)
        } else {
            response?.resume(throwing: URLError(.zeroByteResource))
            data?.finish()
        }
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: URLError(.badServerResponse))
            return
        }
        let range = http.value(forHTTPHeaderField: "Content-Range")?.lowercased() ?? ""
        let answersRequest = (http.statusCode == 206 && range.hasPrefix("bytes \(offset)-"))
            || (http.statusCode == 200 && offset == 0)
        guard answersRequest else {
            completionHandler(.cancel)
            finish(with: (200...299).contains(http.statusCode)
                ? SpeculativeRangeReadError.rangeUnsupported
                : HTTPStatusError(statusCode: http.statusCode))
            return
        }
        lock.lock()
        let continuation = responseContinuation
        responseContinuation = nil
        lock.unlock()
        continuation?.resume()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let continuation = dataContinuation
        lock.unlock()
        continuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(with: error)
    }
}
