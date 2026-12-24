import Foundation

/// 把不在本机了的封面一张张找回来的那条队。读文件、存图由调用方做(`read`),这里只管该不该读、轮到谁读:
///
/// - 同一张图(同一个引用)同时只有一首歌在读,整张专辑的歌都等它的结果;它没找回这一张,再轮到下一首自己的文件。
/// - 同时最多读 `maximumConcurrentReads` 首,先要的先读。要它的格子都滑走了:没轮到的不读了,正在读的停下。
///   一次读得太久的不再等它,名额照样让出来。
/// - 试过没成就记住,不会每露一次面都再试:文件里没有的,等文件换掉;一段段读看不全的,等整个文件到了手边;没读成的
///   (超时、源连不上),隔 `retryInterval` 秒,网络或音乐源的设置变了就不用等。一直不成的越隔越久。
/// - 一个源连着 `missesBeforePause` 次都没找回来,先歇 `pause` 秒。多半是源连不上,或者这批歌本来就没有封面;
///   不能为了一张歌单的封面,把歌单里的文件挨个读一遍。
///
/// 用户点名要的(`isExplicit`)不等这些间隔。只记在内存里,而且有上限。文件里确实没有的,调用方会把结论写进曲库,
/// 重启之后也不用再问。
public actor MissingCoverRecoveryLane {
    /// 读一次的结果。
    public enum Outcome: Sendable {
        /// 找回来了,封面库里又有这张图,等着它的歌都能用。
        case recovered(Data)
        /// 文件里换成了别的图,只有读的这一首用它;等着的歌还要找原来那张。
        case replaced(Data)
        /// 文件里没有,或者不是要的那张。
        case absent
        /// 没看全,说不准有没有:图或标签太大,或者服务器只给得了文件开头。
        case outOfReach
        /// 这次没读成。
        case failed
        /// 连接中途断了,说明不了什么,很快可以再试。
        case interrupted
        /// 现在不该读(计流量的网络、省电、发热,正在读它的标签)。不算试过。
        case postponed
    }

    public enum Answer: Equatable, Sendable {
        case found(Data)
        /// 这份文件里没有。
        case absent
        /// 试过没成,或者现在不该读。
        case unavailable
    }

    private struct Attempt: Hashable {
        let reference: String
        let file: MissingCoverFile
        /// 整个文件都在手边。一段段读没看到的,这时值得再看一次。
        let hasWholeFile: Bool
    }

    private enum Miss: Equatable {
        case absent
        case outOfReach
        /// 过了 `retryAt`,或者网络、源的设置(`conditions`)和当时不一样了,可以再试。`wait` 是这次隔多久。
        case failed(conditions: String, retryAt: Date, wait: TimeInterval)
    }

    private struct SharedRead {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Data?, Never>]
    }

    private struct QueuedRead {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }

    private struct Pause {
        let until: Date
        let conditions: String
    }

    private static let maximumRememberedMisses = 4_096
    private static let longestRetryInterval: TimeInterval = 60 * 60

    private let maximumConcurrentReads: Int
    private let maximumReadDuration: TimeInterval
    private let retryInterval: TimeInterval
    private let interruptedRetryInterval: TimeInterval
    private let missesBeforePause: Int
    private let pause: TimeInterval
    private let now: @Sendable () -> Date

    private var reads: [String: SharedRead] = [:]
    private var runningReads = 0
    private var queue: [QueuedRead] = []
    private var misses: [Attempt: Miss] = [:]
    private var consecutiveMisses: [String: Int] = [:]
    private var pauses: [String: Pause] = [:]

    /// 几个间隔的默认值和向音乐源要封面没要到时一样(见 `SourceArtworkFailureRetention`)。`maximumReadDuration` 是兜底:
    /// 调用方自己有读取期限的,要比它短,没读成的原因才说得清。
    public init(
        maximumConcurrentReads: Int = DeferredEmbeddedArtworkPolicy.displayReadConcurrency,
        maximumReadDuration: TimeInterval = 75,
        retryInterval: TimeInterval = SourceArtworkFailureRetention.missingArtworkInterval,
        interruptedRetryInterval: TimeInterval = SourceArtworkFailureRetention.interruptedTransferInterval,
        missesBeforePause: Int = 8,
        pause: TimeInterval = SourceArtworkFailureRetention.missingArtworkInterval,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maximumConcurrentReads = max(1, maximumConcurrentReads)
        self.maximumReadDuration = maximumReadDuration
        self.retryInterval = retryInterval
        self.interruptedRetryInterval = interruptedRetryInterval
        self.missesBeforePause = max(1, missesBeforePause)
        self.pause = pause
        self.now = now
    }

    /// 找 `reference` 这张图,需要时用 `read` 读 `file` 这份文件。
    /// - Parameters:
    ///   - hasWholeFile: 整个文件都在手边(离线副本、本机文件),不是从音乐源一段段读。
    ///   - conditions: 会影响读不读得成的东西(网络、源的设置),变了就换一个值。
    ///   - isExplicit: 用户点名要的:没读成过的、源正歇着的,也再读一次。
    public func recover(
        reference: String,
        from file: MissingCoverFile,
        hasWholeFile: Bool = false,
        conditions: String,
        isExplicit: Bool = false,
        read: @escaping @Sendable () async -> Outcome
    ) async -> Answer {
        let attempt = Attempt(reference: reference, file: file, hasWholeFile: hasWholeFile)
        while !Task.isCancelled {
            switch misses[attempt] {
            case .absent?:
                return .absent
            case .outOfReach?:
                return .unavailable
            case .failed(let failedUnder, let retryAt, _)?:
                let isTooSoon = failedUnder == conditions && retryAt.timeIntervalSince(now()) > 0
                if isTooSoon, !isExplicit { return .unavailable }
            case nil:
                break
            }
            guard isExplicit || !isPaused(sourceID: file.sourceID, conditions: conditions) else { return .unavailable }
            let readsOwnFile = reads[reference] == nil
            if let data = await join(attempt, conditions: conditions, read: read) { return .found(data) }
            // 读的就是自己这一份:有结果了。等的是别的歌:它没找回这张图,轮到自己这一份。
            if readsOwnFile { return misses[attempt] == .absent ? .absent : .unavailable }
        }
        return .unavailable
    }

    /// 这个源是不是正歇着。歇着时不用再去查这首歌、这份文件。
    public func isPaused(sourceID: String, conditions: String) -> Bool {
        guard let current = pauses[sourceID] else { return false }
        if current.conditions == conditions, current.until.timeIntervalSince(now()) > 0 { return true }
        pauses[sourceID] = nil
        return false
    }

    /// 加入正在读这张图的那一次;没有就用自己这份文件开始读。
    private func join(
        _ attempt: Attempt, conditions: String, read: @escaping @Sendable () async -> Outcome
    ) async -> Data? {
        let waiter = UUID()
        let reference = attempt.reference
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if reads[reference] != nil {
                    reads[reference]?.waiters[waiter] = continuation
                    return
                }
                let task = Task {
                    let outcome = await self.takeTurn(waiter, read: read)
                    self.finish(attempt, id: waiter, conditions: conditions, outcome: outcome)
                }
                reads[reference] = SharedRead(id: waiter, task: task, waiters: [waiter: continuation])
            }
        } onCancel: {
            Task { await self.leave(reference, waiter: waiter) }
        }
    }

    private func takeTurn(_ id: UUID, read: @escaping @Sendable () async -> Outcome) async -> Outcome {
        guard await acquire(id) else { return .postponed }
        defer { release() }
        guard !Task.isCancelled else { return .postponed }
        return await outcome(of: read)
    }

    /// 损坏、被占用的文件可能一直读不回来:到点就当没读成,没有人要了也一样,都不等它自己停下。
    private func outcome(of read: @escaping @Sendable () async -> Outcome) async -> Outcome {
        let (outcomes, continuation) = AsyncStream.makeStream(of: Outcome.self, bufferingPolicy: .bufferingOldest(1))
        let reading = Task {
            let outcome = await read()
            continuation.yield(outcome)
        }
        let deadline = Task { [maximumReadDuration] in
            do {
                try await Task.sleep(for: .seconds(maximumReadDuration))
                continuation.yield(.failed)
            } catch {}
        }
        defer {
            reading.cancel()
            deadline.cancel()
        }
        for await outcome in outcomes { return outcome }
        // 没有人要了才停下的,不算没读成。
        return .postponed
    }

    private func finish(_ attempt: Attempt, id: UUID, conditions: String, outcome: Outcome) {
        var data: Data?
        var isForEveryone = true
        switch outcome {
        case .recovered(let image):
            data = image
        case .replaced(let image):
            data = image
            isForEveryone = false
        case .absent:
            remember(.absent, of: attempt)
            countMiss(from: attempt.file.sourceID, conditions: conditions)
        case .outOfReach:
            remember(.outOfReach, of: attempt)
            countMiss(from: attempt.file.sourceID, conditions: conditions)
        case .failed:
            remember(failure(of: attempt, conditions: conditions, firstWait: retryInterval), of: attempt)
            countMiss(from: attempt.file.sourceID, conditions: conditions)
        case .interrupted:
            remember(failure(of: attempt, conditions: conditions, firstWait: interruptedRetryInterval), of: attempt)
        case .postponed:
            break
        }
        if data != nil {
            misses[attempt] = nil
            consecutiveMisses[attempt.file.sourceID] = nil
            pauses[attempt.file.sourceID] = nil
        }
        // 等的人都走了的那一次已经摘掉;同一张图可能又开始了新的一次,不归这里管。
        guard reads[attempt.reference]?.id == id,
              let finished = reads.removeValue(forKey: attempt.reference) else { return }
        for (waiter, continuation) in finished.waiters {
            continuation.resume(returning: isForEveryone || waiter == id ? data : nil)
        }
    }

    private func leave(_ reference: String, waiter: UUID) {
        guard let continuation = reads[reference]?.waiters.removeValue(forKey: waiter) else { return }
        if reads[reference]?.waiters.isEmpty == true {
            reads.removeValue(forKey: reference)?.task.cancel()
        }
        continuation.resume(returning: nil)
    }

    private func remember(_ miss: Miss, of attempt: Attempt) {
        if misses[attempt] == nil, misses.count >= Self.maximumRememberedMisses { misses.removeAll() }
        misses[attempt] = miss
    }

    /// 同样的网络和设置下接着没读成的,这次隔的比上次长一倍。
    private func failure(of attempt: Attempt, conditions: String, firstWait: TimeInterval) -> Miss {
        var wait = firstWait
        if case .failed(let failedUnder, _, let previousWait)? = misses[attempt], failedUnder == conditions {
            wait = min(max(firstWait, previousWait * 2), Self.longestRetryInterval)
        }
        return .failed(conditions: conditions, retryAt: now().addingTimeInterval(wait), wait: wait)
    }

    private func countMiss(from sourceID: String, conditions: String) {
        let count = consecutiveMisses[sourceID, default: 0] + 1
        guard count >= missesBeforePause else {
            consecutiveMisses[sourceID] = count
            return
        }
        consecutiveMisses[sourceID] = nil
        pauses[sourceID] = Pause(until: now().addingTimeInterval(pause), conditions: conditions)
    }

    // MARK: - 同时读几首

    private func acquire(_ id: UUID) async -> Bool {
        guard runningReads >= maximumConcurrentReads else {
            runningReads += 1
            return true
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    queue.append(QueuedRead(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.abandonTurn(id) }
        }
    }

    /// 直接交给排在最前面的那一个,没有人排才空出来。
    private func release() {
        if queue.isEmpty {
            runningReads -= 1
        } else {
            queue.removeFirst().continuation.resume(returning: true)
        }
    }

    private func abandonTurn(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(returning: false)
    }

    // MARK: - 测试等人到齐

    func waiterCount(for reference: String) -> Int { reads[reference]?.waiters.count ?? 0 }
    var queuedReadCount: Int { queue.count }
}
