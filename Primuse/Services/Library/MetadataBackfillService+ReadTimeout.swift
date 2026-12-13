import Foundation
import PrimuseKit

extension MetadataBackfillService {
    struct OptionalRangeTimedOut: Error {}

    /// All optional reads share one deadline, including time spent connecting and reading the required tags.
    struct OptionalRangeDeadline: Sendable {
        private let deadline: ContinuousClock.Instant?

        init(directFile: Bool, explicitReread: Bool, songTimeout: TimeInterval, start: ContinuousClock.Instant = .now) {
            // Leave time for parsing, storing assets and merging the tags before the outer timeout.
            deadline = directFile || explicitReread ? nil : start.advanced(by: .seconds(songTimeout - 5))
        }

        func fetch(
            optional: Bool, operation: @escaping @Sendable () async throws -> Data
        ) async throws -> Data {
            try Task.checkCancellation()
            guard optional, let deadline else { return try await operation() }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard seconds >= 0.1 else { throw OptionalRangeTimedOut() }
            do {
                return try await MetadataBackfillService.withHardTimeout(seconds: seconds, operation: operation)
            } catch is BackfillHardTimeoutError {
                try Task.checkCancellation()
                throw OptionalRangeTimedOut()
            } catch let error as URLError where error.code == .timedOut {
                try Task.checkCancellation()
                throw OptionalRangeTimedOut()
            }
        }
    }

    struct BackfillHardTimeoutError: LocalizedError, Sendable {
        let seconds: TimeInterval

        var errorDescription: String? {
            String(
                format: String(localized: "error_metadata_tag_read_timeout %@"),
                String(seconds.finiteInt())
            )
        }
    }

    private final class AsyncTimeoutBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let continuation: CheckedContinuation<T, Error>
        private var didFinish = false
        private var workTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?

        init(_ continuation: CheckedContinuation<T, Error>) {
            self.continuation = continuation
        }

        func setTasks(workTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
            lock.lock()
            if didFinish {
                lock.unlock()
                workTask.cancel()
                timeoutTask.cancel()
                return
            }
            self.workTask = workTask
            self.timeoutTask = timeoutTask
            lock.unlock()
        }

        func succeed(_ value: T) {
            finish(.success(value))
        }

        func fail(_ error: Error) {
            finish(.failure(error))
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<T, Error>) {
            let tasks: (work: Task<Void, Never>?, timeout: Task<Void, Never>?)
            lock.lock()
            if didFinish {
                lock.unlock()
                return
            }
            didFinish = true
            tasks = (workTask, timeoutTask)
            lock.unlock()

            tasks.work?.cancel()
            tasks.timeout?.cancel()

            switch result {
            case .success(let value):
                continuation.resume(returning: value)
            case .failure(let error):
                continuation.resume(throwing: error)
            }
        }
    }

    private final class AsyncTimeoutCancellationRelay<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var box: AsyncTimeoutBox<T>?
        private var isCancelled = false

        func install(_ box: AsyncTimeoutBox<T>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                box.cancel()
                return
            }
            self.box = box
            lock.unlock()
        }

        func cancel() {
            let installed: AsyncTimeoutBox<T>?
            lock.lock()
            isCancelled = true
            installed = box
            lock.unlock()
            installed?.cancel()
        }
    }

    nonisolated static func withHardTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let relay = AsyncTimeoutCancellationRelay<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = AsyncTimeoutBox<T>(continuation)
                relay.install(box)
                let timeoutNanoseconds = (max(0.1, seconds) * 1_000_000_000)
                    .finiteUInt64(or: 100_000_000)

                let workTask = Task {
                    do {
                        box.succeed(try await operation())
                    } catch {
                        box.fail(error)
                    }
                }

                let timeoutTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                        box.fail(BackfillHardTimeoutError(seconds: seconds))
                    } catch {
                        // The timeout task is cancelled when work finishes first.
                    }
                }

                box.setTasks(workTask: workTask, timeoutTask: timeoutTask)
            }
        } onCancel: {
            relay.cancel()
        }
    }
}
