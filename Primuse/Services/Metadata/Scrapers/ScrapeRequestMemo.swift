import Foundation
import PrimuseKit

/// 一次刮削里各个源发出的请求。元数据、封面、歌词三段常常向同一个源搜同一首歌，结果页的
/// 手动歌词候选和歌词那一段也常问同一个歌词源同样的问题：拿到过的结果在这一次里直接复用，
/// 不再发第二遍。失败只交给来取它的那一次，后面再问就重新发（和以前一样能重试）。
///
/// 结果页和单曲自动刮削的预览有人在屏幕前等着（`interactive()`）：同一段里还没轮到的几个源
/// 先把请求发出去（同时最多 `width` 个源），结算仍按用户排的顺序一个个来，拿到的结果和一个个
/// 问时一样；每个源每段最多等 `sourceBudget`，没赶上的这次算超时，不拖住整段。批量刮削和
/// 后台补全用默认的一次一个源、不设时限，请求和以前一样一个接一个发。
final class ScrapeRequestMemo: @unchecked Sendable {
    /// 一个请求：`key` 认同样的请求（哪种请求、哪个源、参数），`start` 真正去发。
    struct Request: Sendable {
        let key: String
        let start: @Sendable () async throws -> ScrapeMemoValue
    }

    private enum Entry {
        case value(ScrapeMemoValue)
        case failure(any Error)
        case pending(Task<ScrapeMemoValue, any Error>?)
    }

    /// 同一段里同时问几个源。
    let width: Int
    /// 每个源每段最多等多久；nil 不限。
    let sourceBudget: Duration?

    private let lock = NSLock()
    private var values: [String: ScrapeMemoValue] = [:]
    private var failures: [String: any Error] = [:]
    private var tasks: [String: Task<ScrapeMemoValue, any Error>] = [:]
    private var drivers: [String: Task<Void, Never>] = [:]
    private var starts: [String: ContinuousClock.Instant] = [:]
    private var closed = false

    init(width: Int = 1, sourceBudget: Duration? = nil) {
        self.width = max(1, width)
        self.sourceBudget = sourceBudget
    }

    /// 有人在屏幕前等结果的刮削：同时问三个源，每个源每段最多等十秒。
    static func interactive() -> ScrapeRequestMemo {
        ScrapeRequestMemo(width: 3, sourceBudget: .seconds(10))
    }

    var isConcurrent: Bool { width > 1 || sourceBudget != nil }

    /// 一个源在一段里的范围。用时和时限都从这个源这一段第一个请求发出时算起（可能是提前发的）。
    /// `variant` 区分同一段里按不同身份去问的两回（结果页提前按原歌名问歌词，元数据改了歌名再问一回）。
    func scope(_ stage: ScrapeStage, _ source: ScraperSourceConfig, title: String, artist: String?,
               variant: String? = nil) -> ScrapeSourceScope {
        let key = [stage.rawValue, source.id, title, artist ?? "\u{0}", variant ?? "\u{0}"].joined(separator: "\u{1F}")
        let start = lock.withLock { () -> ContinuousClock.Instant in
            if let start = starts[key] { return start }
            let now = ContinuousClock.now
            starts[key] = now
            return now
        }
        return ScrapeSourceScope(stage: stage, source: source, title: title, key: key, start: start)
    }

    /// 正式取一个请求的结果：拿到过就直接用；同时问几个源时等提前发出的那个，超过这个源这一段的
    /// 时限就抛 `ScrapeSourceTimeout`。失败只交给这一次，被别处取消的重发一次。
    func value(of request: Request, in scope: ScrapeSourceScope) async throws -> ScrapeMemoValue {
        guard isConcurrent else {
            if let value = lock.withLock({ values[request.key] }) { return value }
            let value = try await request.start()
            lock.withLock { values[request.key] = value }
            return value
        }
        var restarted = false
        while true {
            let entry = lock.withLock { () -> Entry in
                if let value = values[request.key] { return .value(value) }
                if let error = failures.removeValue(forKey: request.key) {
                    tasks[request.key] = nil
                    return .failure(error)
                }
                return .pending(startTask(request))
            }
            switch entry {
            case .value(let value): return value
            case .failure(let error): throw error
            case .pending(.none): return try await request.start()
            case .pending(let task?):
                do {
                    return try await Self.wait(for: task, until: scope.deadline(sourceBudget))
                } catch {
                    if Task.isCancelled || error is ScrapeSourceTimeout { throw error }
                    lock.withLock {
                        failures[request.key] = nil
                        if tasks[request.key] == task { tasks[request.key] = nil }
                    }
                    if !restarted, Self.isCancellation(error) {
                        restarted = true
                        continue
                    }
                    throw error
                }
            }
        }
    }

    /// 提前发请求的那一侧取结果：只看不拿，失败留给正式来取的那一次。
    func peek(_ request: Request, in scope: ScrapeSourceScope) async -> ScrapeMemoValue? {
        let entry = lock.withLock { () -> Entry in
            if let value = values[request.key] { return .value(value) }
            if failures[request.key] != nil { return .pending(.none) }
            return .pending(startTask(request))
        }
        switch entry {
        case .value(let value): return value
        case .pending(let task?): return try? await Self.wait(for: task, until: scope.deadline(sourceBudget))
        default: return nil
        }
    }

    /// 提前把一个请求发出去，不等结果。
    func warm(_ request: Request) {
        lock.withLock {
            guard values[request.key] == nil, failures[request.key] == nil else { return }
            _ = startTask(request)
        }
    }

    /// 同一段里还没轮到的源提前要做的事（先搜、再按搜到的发详情或歌词请求）。每个源每段只排一次，
    /// 刮削结束或取消时一并取消。
    func drive(_ scope: ScrapeSourceScope, _ body: @escaping @Sendable (ScrapeRequestMemo) async -> Void) {
        lock.withLock {
            guard isConcurrent, !closed, drivers[scope.key] == nil else { return }
            drivers[scope.key] = Task { [weak self] in
                guard let self else { return }
                await body(self)
            }
        }
    }

    /// 这一次刮削结束（或被取消）：没用上的、还在路上的请求都取消。之后再取就直接发、不再提前。
    func cancelAll() {
        let pending = lock.withLock { () -> [Task<ScrapeMemoValue, any Error>] in
            closed = true
            let pending = Array(tasks.values)
            tasks.removeAll()
            return pending
        }
        let steps = lock.withLock { () -> [Task<Void, Never>] in
            let steps = Array(drivers.values)
            drivers.removeAll()
            return steps
        }
        pending.forEach { $0.cancel() }
        steps.forEach { $0.cancel() }
    }

    /// 在锁里调用：已有这个请求就沿用，没有就发出去；刮削已经结束时不再提前发（返回 nil，由调用方直接发）。
    private func startTask(_ request: Request) -> Task<ScrapeMemoValue, any Error>? {
        if let task = tasks[request.key] { return task }
        guard !closed else { return nil }
        let key = request.key
        let start = request.start
        let task = Task<ScrapeMemoValue, any Error> { [weak self] in
            do {
                let value = try await start()
                self?.lock.withLock { self?.values[key] = value }
                return value
            } catch {
                if !ScrapeRequestMemo.isCancellation(error) { self?.lock.withLock { self?.failures[key] = error } }
                throw error
            }
        }
        tasks[key] = task
        return task
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        if case ScraperError.networkError(let message) = error, message.localizedCaseInsensitiveContains("cancel") {
            return true
        }
        return false
    }

    static func key(_ request: String, _ source: ScraperSourceConfig, _ parts: [String?]) -> String {
        ([request, source.id] + parts.map { $0 ?? "\u{0}" }).joined(separator: "\u{1F}")
    }

    /// 等一个请求：结果到了、这个源的时限到了、或者等的人被取消，哪个先到算哪个。时限到了只是
    /// 不再等，请求本身留给同一次刮削里也要它的地方，刮削结束时统一取消。
    private static func wait(for task: Task<ScrapeMemoValue, any Error>,
                             until deadline: ContinuousClock.Instant?) async throws -> ScrapeMemoValue {
        let gate = ScrapeWaitGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ScrapeMemoValue, any Error>) in
                gate.arm(continuation)
                let waiter = Task { gate.finish(await task.result) }
                gate.onFinish { waiter.cancel() }
                if let deadline {
                    let timer = Task {
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        if !Task.isCancelled { gate.finish(.failure(ScrapeSourceTimeout())) }
                    }
                    gate.onFinish { timer.cancel() }
                }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }
}

extension ScrapeRequestMemo.Request {
    static func search(_ scraper: any MusicScraper, _ source: ScraperSourceConfig, query: String, artist: String?,
                       album: String?, limit: Int) -> Self {
        .init(key: ScrapeRequestMemo.key("search", source, [query, artist, album, String(limit)])) {
            .search(try await scraper.search(query: query, artist: artist, album: album, limit: limit))
        }
    }

    static func detail(_ scraper: any MusicScraper, _ source: ScraperSourceConfig, id: String) -> Self {
        .init(key: ScrapeRequestMemo.key("detail", source, [id])) { .detail(try await scraper.getDetail(externalId: id)) }
    }

    static func coverArt(_ scraper: any MusicScraper, _ source: ScraperSourceConfig, id: String) -> Self {
        .init(key: ScrapeRequestMemo.key("cover", source, [id])) { .covers(try await scraper.getCoverArt(externalId: id)) }
    }

    static func lyrics(_ scraper: any MusicScraper, _ source: ScraperSourceConfig, id: String) -> Self {
        .init(key: ScrapeRequestMemo.key("lyrics", source, [id])) { .lyrics(try await scraper.getLyrics(externalId: id)) }
    }

    static func directLyrics(_ scraper: any DirectLyricsLookup, _ source: ScraperSourceConfig, title: String,
                             artist: String?, album: String?, duration: TimeInterval?) -> Self {
        .init(key: ScrapeRequestMemo.key("direct-lyrics", source, [title, artist, album, duration.map { String($0) }])) {
            .lyrics(try await scraper.fetchLyrics(title: title, artist: artist, album: album, duration: duration))
        }
    }
}

/// 刮削各段按请求种类取结果。
extension ScrapeRequestMemo {
    func search(_ scraper: any MusicScraper, _ scope: ScrapeSourceScope, query: String, artist: String?,
                album: String?, limit: Int) async throws -> ScraperSearchResult {
        let request = Request.search(scraper, scope.source, query: query, artist: artist, album: album, limit: limit)
        guard case .search(let result) = try await value(of: request, in: scope) else { return .empty(scope.source.type) }
        return result
    }

    func detail(_ scraper: any MusicScraper, _ scope: ScrapeSourceScope, id: String) async throws -> ScraperDetail? {
        guard case .detail(let detail) = try await value(of: .detail(scraper, scope.source, id: id), in: scope) else { return nil }
        return detail
    }

    func coverArt(_ scraper: any MusicScraper, _ scope: ScrapeSourceScope, id: String) async throws -> [ScraperCoverResult] {
        guard case .covers(let covers) = try await value(of: .coverArt(scraper, scope.source, id: id), in: scope) else { return [] }
        return covers
    }

    func lyrics(_ scraper: any MusicScraper, _ scope: ScrapeSourceScope, id: String) async throws -> ScraperLyricsResult? {
        guard case .lyrics(let lyrics) = try await value(of: .lyrics(scraper, scope.source, id: id), in: scope) else { return nil }
        return lyrics
    }

    func directLyrics(_ scraper: any DirectLyricsLookup, _ scope: ScrapeSourceScope, title: String, artist: String?,
                      album: String?, duration: TimeInterval?) async throws -> ScraperLyricsResult? {
        let request = Request.directLyrics(scraper, scope.source, title: title, artist: artist, album: album, duration: duration)
        guard case .lyrics(let lyrics) = try await value(of: request, in: scope) else { return nil }
        return lyrics
    }

    /// 提前发请求的一侧先搜：搜不到或失败都返回 nil。
    func peekSearch(_ scraper: any MusicScraper, _ scope: ScrapeSourceScope, query: String, artist: String?,
                    album: String?, limit: Int) async -> ScraperSearchResult? {
        let request = Request.search(scraper, scope.source, query: query, artist: artist, album: album, limit: limit)
        guard case .search(let result)? = await peek(request, in: scope) else { return nil }
        return result
    }
}

enum ScrapeMemoValue: Sendable {
    case search(ScraperSearchResult)
    case detail(ScraperDetail?)
    case covers([ScraperCoverResult])
    case lyrics(ScraperLyricsResult?)
}

/// 刮削分几段，每段每个源记一行用时。
enum ScrapeStage: String, Sendable {
    case metadata
    case extraDetails = "extra details"
    case cover
    case lyrics
    case lyricsCandidates = "lyrics candidates"
}

/// 一个源在一段里的范围：这个源这一段做完时记一行用时，同时问几个源时也按它算时限。
struct ScrapeSourceScope: Sendable {
    let stage: ScrapeStage
    let source: ScraperSourceConfig
    let title: String
    let key: String
    let start: ContinuousClock.Instant

    var elapsedMs: Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }

    func deadline(_ budget: Duration?) -> ContinuousClock.Instant? { budget.map { start + $0 } }

    func log(_ outcome: String = "") {
        plog("Scrape \(stage.rawValue) [\(source.displayName)] for '\(title)': \(elapsedMs) ms\(outcome.isEmpty ? "" : ", \(outcome)")")
    }
}

/// 有人等着看的刮削里，一个源这一段超过了时限：这次不再等它，算这个源这次没赶上，不算它出错。
struct ScrapeSourceTimeout: LocalizedError, Sendable {
    var errorDescription: String? { URLError(.timedOut).localizedDescription }
}

/// 只放行一次的等待：请求的结果、时限、取消，谁先到就用谁，之后的都丢掉。
private final class ScrapeWaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ScrapeMemoValue, any Error>?
    private var early: Result<ScrapeMemoValue, any Error>?
    private var finished = false
    private var cleanups: [@Sendable () -> Void] = []

    func arm(_ continuation: CheckedContinuation<ScrapeMemoValue, any Error>) {
        let pending = lock.withLock { () -> Result<ScrapeMemoValue, any Error>? in
            guard let early else {
                self.continuation = continuation
                return nil
            }
            finished = true
            return early
        }
        guard let pending else { return }
        continuation.resume(with: pending)
        runCleanups()
    }

    func finish(_ result: Result<ScrapeMemoValue, any Error>) {
        let target = lock.withLock { () -> CheckedContinuation<ScrapeMemoValue, any Error>? in
            guard !finished else { return nil }
            guard let continuation else {
                if early == nil { early = result }
                return nil
            }
            finished = true
            self.continuation = nil
            return continuation
        }
        guard let target else { return }
        target.resume(with: result)
        runCleanups()
    }

    func onFinish(_ cleanup: @escaping @Sendable () -> Void) {
        let runNow = lock.withLock { () -> Bool in
            guard !finished else { return true }
            cleanups.append(cleanup)
            return false
        }
        if runNow { cleanup() }
    }

    private func runCleanups() {
        let actions = lock.withLock { () -> [@Sendable () -> Void] in
            defer { cleanups.removeAll() }
            return cleanups
        }
        actions.forEach { $0() }
    }
}
