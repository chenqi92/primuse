import Foundation

/// 系统下载托管资源包时报来的一条进展(`AssetPackManager.statusUpdates` 的五种,去掉资源包本身)。
public enum AssetPackDownloadEvent: Sendable {
    case began
    case paused
    case progress(Double)
    case finished
    case failed(any Error)
}

/// 等了 `AssetPackDownloadWatch.stallTimeout` 一条进展都没有:系统一直没开始下(这一版拿不到这个资源包、
/// 网络或系统条件不允许),暂停以后没再继续,或者下到一半停住了。
public struct AssetPackDownloadStalledError: Error, Equatable, Sendable {
    /// 收到过开始、进度或完成:系统接手了这次下载。
    public let didBegin: Bool
    /// 最后一条进展是「暂停」。
    public let isPaused: Bool
    /// 已报过的最大进度（0…1），没有有效进度时为 nil。
    public let lastFraction: Double?
}

/// 记最后一次进展的时刻和下到哪儿,判断有没有停住。时刻由调用方给,测试不用真的等。
public struct AssetPackDownloadProgressState: Sendable {
    public private(set) var lastActivity: ContinuousClock.Instant
    public private(set) var didBegin = false
    public private(set) var isPaused = false
    public private(set) var lastFraction: Double?
    private var didFinish = false

    public init(startedAt: ContinuousClock.Instant) {
        lastActivity = startedAt
    }

    /// 相同的状态或进度可能反复送达；只在第一次开始、实际推进或首次进入收尾时延长等待。
    public mutating func record(_ event: AssetPackDownloadEvent, at instant: ContinuousClock.Instant) {
        switch event {
        case .began:
            if !didBegin { lastActivity = instant }
            didBegin = true
            isPaused = false
        case .finished:
            if !didFinish { lastActivity = instant }
            didFinish = true
            didBegin = true
            isPaused = false
        case .paused:
            isPaused = true
        case .progress(let fraction):
            guard fraction.isFinite else { return }
            let value = min(1, max(0, fraction))
            if value > (lastFraction ?? 0) { lastActivity = instant }
            didBegin = true
            isPaused = false
            lastFraction = max(lastFraction ?? 0, value)
        case .failed:
            break
        }
    }

    public func deadline(stallTimeout: Duration) -> ContinuousClock.Instant {
        lastActivity.advanced(by: stallTimeout)
    }

    /// 到 `now` 为止已经 `stallTimeout` 没有进展时返回要抛的错误,否则 nil。
    public func stall(at now: ContinuousClock.Instant, stallTimeout: Duration) -> AssetPackDownloadStalledError? {
        guard now >= deadline(stallTimeout: stallTimeout) else { return nil }
        return AssetPackDownloadStalledError(didBegin: didBegin, isPaused: isPaused, lastFraction: lastFraction)
    }
}

/// 等系统把托管资源包下到本机,但不无限期地等。
///
/// `AssetPackManager.ensureLocalAvailability` 在系统一直不开始下、暂停了不再继续时会一直挂着,界面上就是一条
/// 永远是空的进度条,「重试」也点不出来(TestFlight 139 的「高精度对齐模型」)。这里一边等它,一边看系统报来的进展:
/// 报失败立刻抛出那个错误,`stallTimeout` 内一条进展都没有就抛 `AssetPackDownloadStalledError`,外面取消就抛
/// `CancellationError`。后面这几种都不等那次调用自己返回(它不一定理会取消),只是不再等;系统那边要是还在下,
/// 下完了下次就查得到。
public enum AssetPackDownloadWatch {
    /// 多久没有任何进展算停住。几百兆的模型在慢网络上也会不断报进度,两分钟一点动静都没有就不再干等。
    public static let stallTimeout: Duration = .seconds(120)

    public static func run(
        events: AsyncStream<AssetPackDownloadEvent>,
        stallTimeout: Duration = stallTimeout,
        progress: @escaping @Sendable (Double) -> Void,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        let race = AssetPackDownloadRace(startedAt: .now)
        let operationTask = Task {
            do {
                try Task.checkCancellation()
                try await operation()
                await race.finish(.success(()))
            } catch {
                await race.finish(.failure(error))
            }
        }
        let eventTask = Task {
            for await event in events {
                if let fraction = await race.record(event) { progress(fraction) }
            }
        }
        let watchdog = Task {
            while !Task.isCancelled {
                let deadline = await race.deadline(stallTimeout: stallTimeout)
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                if await race.finishIfStalled(stallTimeout: stallTimeout) { return }
            }
        }
        defer {
            operationTask.cancel()
            eventTask.cancel()
            watchdog.cancel()
        }
        try await withTaskCancellationHandler {
            try await race.wait()
        } onCancel: {
            Task { await race.finish(.failure(CancellationError())) }
        }
    }
}

/// 下载、进展、停住判断、外面取消四路谁先有结果就用谁的,只结束一次。
private actor AssetPackDownloadRace {
    private var state: AssetPackDownloadProgressState
    private var outcome: Result<Void, any Error>?
    private var waiter: CheckedContinuation<Void, any Error>?

    init(startedAt: ContinuousClock.Instant) {
        state = AssetPackDownloadProgressState(startedAt: startedAt)
    }

    func record(_ event: AssetPackDownloadEvent) -> Double? {
        guard outcome == nil else { return nil }
        let previous = state.lastFraction
        state.record(event, at: .now)
        if case .failed(let error) = event { finish(.failure(error)) }
        return state.lastFraction != previous ? state.lastFraction : nil
    }

    func deadline(stallTimeout: Duration) -> ContinuousClock.Instant {
        state.deadline(stallTimeout: stallTimeout)
    }

    func finishIfStalled(stallTimeout: Duration) -> Bool {
        guard let error = state.stall(at: .now, stallTimeout: stallTimeout) else { return false }
        finish(.failure(error))
        return true
    }

    func finish(_ result: Result<Void, any Error>) {
        guard outcome == nil else { return }
        outcome = result
        waiter?.resume(with: result)
        waiter = nil
    }

    func wait() async throws {
        if let outcome { return try outcome.get() }
        try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
        }
    }
}
