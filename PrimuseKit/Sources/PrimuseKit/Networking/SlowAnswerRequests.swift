import Foundation
import os

/// 一件要等很久、也值得等的只读请求等多久、问几次。
public struct SlowAnswerPolicy: Equatable, Sendable {
    /// 一次最多等多久。
    public var answerLimit: TimeInterval
    /// 一共问几次，头一次也算。
    public var attempts: Int
    /// 问的人先走了、答案后来才到时，留多久给下一个来问的人。
    public var keepsUnclaimedAnswer: TimeInterval

    public init(answerLimit: TimeInterval, attempts: Int = 2, keepsUnclaimedAnswer: TimeInterval = 600) {
        self.answerLimit = max(0, answerLimit)
        self.attempts = max(1, attempts)
        self.keepsUnclaimedAnswer = max(0, keepsUnclaimedAnswer)
    }

    /// 请服务器替一首歌找相似歌曲。
    ///
    /// Navidrome 0.66 头一次要现找：一次插件调用最多给 30 秒，给的不够数再挨个问相似歌手的热门歌；
    /// 客户端一断开它就停下。连接器和常见的反向代理都在 60 秒没有动静时断开，所以取得比那短一点，
    /// 到时限由这里收尾，不让多地址的源把「答得慢」当成这条线路坏了。
    /// 它问来的结果只存 10 秒，所以没等到就马上再问，隔久了又要从头来。
    public static let similarSongs = SlowAnswerPolicy(answerLimit: 50)

    /// 没有等到服务器的答复，不是它答了「没有」或「不支持」。真收到了一份答复才不算：别的状态码、读不懂的正文。
    /// 连不上、握手没成、连接断了、到了时限、自己取消了，还有不认识的错误，都是没等到。
    /// 连接器自己的错误由用它的那一层先认。
    public static func gotNoAnswer(_ error: any Error) -> Bool {
        if let failure = error as? HTTPResponseFailure { return silentStatusCodes.contains(failure.statusCode) }
        if error is DecodingError { return false }
        let failure = error as NSError
        switch failure.domain {
        case NSURLErrorDomain:
            let garbled: [URLError.Code] = [
                .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData
            ]
            return !garbled.contains { $0.rawValue == failure.code }
        case NSCocoaErrorDomain:
            // 正文不是 JSON。
            return failure.code != CocoaError.Code.propertyListReadCorrupt.rawValue
        default:
            return true
        }
    }

    /// 中间的代理说后面的服务器没有答复，或者服务器自己说等过了时限。
    private static let silentStatusCodes: Set<Int> = [408, 502, 503, 504, 520, 521, 522, 523, 524]

    /// 连上了、只是没等到答复就断了：马上再问一次多半就有。代理报的超时不在内，请求调度那一层已经重试过。
    public static func deservesAnotherTry(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return error.code == .timedOut || error.code == .networkConnectionLost
    }
}

/// 答案要等很久、也值得等的只读请求。
///
/// - 同一件事同时只问一次，后来的人等同一个答案。
/// - 到时限还没答复，安静地再问一次；服务器答了的失败不重问。
/// - 没有人等了就断开，不让服务器白忙。
/// - 等不及要先走、答案却还有用的人用 `leaveRunning()`：请求照样走完，答案留给下一个来问的人，只给一次。
public final class SlowAnswerRequests<Key: Hashable & Sendable, Answer: Sendable>: Sendable {
    private struct Flight: Sendable {
        let id: UInt64
        let task: Task<Answer, any Error>
        var waiting: Int
        var finishesAlone = false
    }

    private struct Unclaimed: Sendable {
        let answer: Answer
        let expires: TimeInterval
    }

    private struct State: Sendable {
        var lastID: UInt64 = 0
        var flights: [Key: Flight] = [:]
        var unclaimed: [Key: Unclaimed] = [:]
    }

    private let policy: SlowAnswerPolicy
    private let deservesAnotherTry: @Sendable (any Error) -> Bool
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let state: OSAllocatedUnfairLock<State>

    /// - Parameter deservesAnotherTry: 哪些失败安静地再问一次。
    public init(
        policy: SlowAnswerPolicy,
        deservesAnotherTry: @escaping @Sendable (any Error) -> Bool = { SlowAnswerPolicy.deservesAnotherTry($0) },
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.policy = policy
        self.deservesAnotherTry = deservesAnotherTry
        self.now = now
        self.sleep = sleep
        state = OSAllocatedUnfairLock(initialState: State())
    }

    /// 还没有结果的请求数。
    public var pendingCount: Int { state.withLock { $0.flights.count } }

    /// 开始等一个答案：已经有人在问同一件事就等那一份，不再发第二份。
    public func ask(_ key: Key, _ operation: @escaping @Sendable () async throws -> Answer) -> Ticket {
        let moment = now()
        let (id, task) = state.withLock { state -> (UInt64, Task<Answer, any Error>) in
            state.unclaimed = state.unclaimed.filter { $0.value.expires > moment }
            if var flight = state.flights[key] {
                flight.waiting += 1
                state.flights[key] = flight
                return (flight.id, flight.task)
            }
            state.lastID &+= 1
            let id = state.lastID
            if let kept = state.unclaimed.removeValue(forKey: key) {
                return (id, Task { kept.answer })
            }
            let task = Task<Answer, any Error> {
                do {
                    let answer = try await self.answer(operation)
                    self.finish(key, id: id, answer: answer)
                    return answer
                } catch {
                    self.finish(key, id: id, answer: nil)
                    throw error
                }
            }
            state.flights[key] = Flight(id: id, task: task, waiting: 1)
            return (id, task)
        }
        return Ticket(owner: self, key: key, id: id, task: task)
    }

    private func answer(_ operation: @escaping @Sendable () async throws -> Answer) async throws -> Answer {
        var attempt = 1
        while true {
            do {
                return try await AsyncOperationTimeout.run(
                    seconds: policy.answerLimit, sleep: sleep, operation: operation
                )
            } catch {
                guard attempt < policy.attempts, deservesAnotherTry(error) else { throw error }
                try Task.checkCancellation()
                attempt += 1
            }
        }
    }

    private func finish(_ key: Key, id: UInt64, answer: Answer?) {
        let expires = now() + policy.keepsUnclaimedAnswer
        state.withLock { state in
            guard let flight = state.flights[key], flight.id == id else { return }
            state.flights[key] = nil
            guard flight.waiting <= 0, let answer else { return }
            state.unclaimed[key] = Unclaimed(answer: answer, expires: expires)
        }
    }

    fileprivate func leave(_ key: Key, id: UInt64, finishesAlone: Bool) {
        let abandoned = state.withLock { state -> Task<Answer, any Error>? in
            guard var flight = state.flights[key], flight.id == id else { return nil }
            flight.waiting -= 1
            if finishesAlone { flight.finishesAlone = true }
            guard flight.waiting <= 0, !flight.finishesAlone else {
                state.flights[key] = flight
                return nil
            }
            state.flights[key] = nil
            return flight.task
        }
        abandoned?.cancel()
    }

    fileprivate func wait(
        for task: Task<Answer, any Error>, upTo seconds: TimeInterval?
    ) async throws -> Answer? {
        let race = CancellableResultRace<Answer?>()
        let watching = Task<Void, Never> {
            do {
                let answer = try await task.value
                race.resolve(.success(answer))
            } catch {
                race.resolve(.failure(error))
            }
        }
        let limit = seconds.map { seconds in
            Task<Void, Never> { [sleep] in
                do { try await sleep(seconds) } catch { return }
                race.resolve(.success(nil))
            }
        }
        defer {
            watching.cancel()
            limit?.cancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { race.install($0) }
        } onCancel: {
            race.cancel()
        }
    }

    /// 一个人在等的一个答案。`cancel()` 之后，或者不再拿着它，就算不等了。
    public final class Ticket: Sendable {
        private let owner: SlowAnswerRequests
        private let key: Key
        private let id: UInt64
        private let task: Task<Answer, any Error>
        private let hasLeft = OSAllocatedUnfairLock(initialState: false)

        fileprivate init(owner: SlowAnswerRequests, key: Key, id: UInt64, task: Task<Answer, any Error>) {
            self.owner = owner
            self.key = key
            self.id = id
            self.task = task
        }

        deinit { leave(finishesAlone: false) }

        /// 等到有结果为止。每一次都没等到答复时抛 `URLError(.timedOut)`。
        public func answer() async throws -> Answer {
            guard let answer = try await owner.wait(for: task, upTo: nil) else { throw URLError(.timedOut) }
            return answer
        }

        /// 最多等 `seconds`；到点还没有是 nil，请求照常进行，之后还能接着等。
        public func answer(within seconds: TimeInterval) async throws -> Answer? {
            try await owner.wait(for: task, upTo: max(0, seconds))
        }

        /// 不等了。没有别人在等同一件事时，请求跟着断开。
        public func cancel() { leave(finishesAlone: false) }

        /// 等不及先走：请求照样走完，答案留给下一个来问的人。
        public func leaveRunning() { leave(finishesAlone: true) }

        private func leave(finishesAlone: Bool) {
            let isFirst = hasLeft.withLock { hasLeft -> Bool in
                defer { hasLeft = true }
                return !hasLeft
            }
            guard isFirst else { return }
            owner.leave(key, id: id, finishesAlone: finishesAlone)
        }
    }
}
