import Foundation
import PrimuseKit

/// 一首要分析的歌，和它在本机不用下载就能直接读的文件（`file://` 或 `ipod-library://`）。
struct SongScriptSource: Sendable {
    let song: Song
    let url: URL
}

/// 整首歌的离线分析服务（照 `ReplayGainAnalysisService` 的做法）：先查缓存；按歌的缓存键去重，同一首同时只有一个任务；
/// 解码和分析在专用串行队列上跑；可取消。
///
/// - 只在「水彩小剧场」正在显示时由它请求当前这首，接着顺带分析队列里的下一首；不扫整库。
/// - 当前这首按 35% 占空比、utility；下一首 15%、background。下一首的任务被当前这首要了就提速。
/// - 发热到 serious 以上暂停；低电量模式不启动（舞台在省电档本来就停下不动）。
/// - 最后一个等待的人走了以后再等 2 秒才真正取消：换到刚预分析的下一首、效果轮换又回到小剧场时接着用。
actor SongScriptAnalysisService {
    static let shared = SongScriptAnalysisService()

    enum Lane: Sendable {
        case current
        case upcoming

        var dutyCycle: Double { self == .current ? 0.35 : 0.15 }
        var qos: DispatchQoS { self == .current ? .utility : .background }
        var priority: TaskPriority { self == .current ? .utility : .background }
    }

    static let cancellationGrace: Duration = .seconds(2)

    private struct Job {
        let id: UUID
        let task: Task<SongScriptTimeline?, Error>
        let budget: SongScriptWorkBudget
        var waiters: Set<UUID>
        var graceTask: Task<Void, Never>?
    }

    private let store: SongScriptStore
    private let thermalState: @Sendable () -> ProcessInfo.ThermalState
    private var jobs: [String: Job] = [:]

    init(
        store: SongScriptStore = .shared,
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    ) {
        self.store = store
        self.thermalState = thermalState
    }

    /// 缓存里现成的剧本；没有就是 nil，不会启动分析。
    func cachedTimeline(for source: SongScriptSource) async -> SongScriptTimeline? {
        let key = SongScriptStore.key(for: source.song)
        guard let script = await store.script(forKey: key, fileVersion: SongScriptStore.fileVersion(of: source.url)) else {
            return nil
        }
        return SongScriptTimeline(script: script, identity: key)
    }

    /// 拿这首的剧本：缓存有就直接给，没有就分析（同一首正在分析就等那一个）。分析不出来是 nil。
    func timeline(for source: SongScriptSource, lane: Lane) async throws -> SongScriptTimeline? {
        try Task.checkCancellation()
        if let cached = await cachedTimeline(for: source) { return cached }
        let key = SongScriptStore.key(for: source.song)
        let waiter = UUID()
        let task = join(key: key, source: source, lane: lane, waiter: waiter)
        return try await withTaskCancellationHandler {
            defer { Task { self.leave(key: key, waiter: waiter) } }
            return try await task.value
        } onCancel: {
            Task { await self.leave(key: key, waiter: waiter) }
        }
    }

    private func join(key: String, source: SongScriptSource, lane: Lane, waiter: UUID) -> Task<SongScriptTimeline?, Error> {
        if var job = jobs[key], !job.task.isCancelled {
            job.waiters.insert(waiter)
            job.graceTask?.cancel()
            job.graceTask = nil
            if lane == .current { job.budget.raise(to: lane.dutyCycle) }
            jobs[key] = job
            return job.task
        }
        let id = UUID()
        let budget = SongScriptWorkBudget(dutyCycle: lane.dutyCycle, thermalState: thermalState)
        let store = store
        let window = SongScriptAnalysisPolicy.window(for: source.song)
        let task = Task<SongScriptTimeline?, Error>(priority: lane.priority) {
            defer { Task { self.finish(key: key, id: id) } }
            let report = try await SongScriptFileAnalyzer.analyze(
                url: source.url, window: window, budget: budget, qos: lane.qos
            )
            try Task.checkCancellation()
            Self.log(report, song: source.song)
            guard let script = report.script, Self.coversWindow(report, song: source.song) else { return nil }
            await store.store(script, forKey: key, fileVersion: SongScriptStore.fileVersion(of: source.url))
            return SongScriptTimeline(script: script, identity: key)
        }
        jobs[key] = Job(id: id, task: task, budget: budget, waiters: [waiter], graceTask: nil)
        return task
    }

    private func leave(key: String, waiter: UUID) {
        guard var job = jobs[key], job.waiters.remove(waiter) != nil else { return }
        if job.waiters.isEmpty {
            let id = job.id
            job.graceTask = Task {
                try? await Task.sleep(for: Self.cancellationGrace)
                guard !Task.isCancelled else { return }
                self.cancelIfAbandoned(key: key, id: id)
            }
        }
        jobs[key] = job
    }

    private func cancelIfAbandoned(key: String, id: UUID) {
        guard let job = jobs[key], job.id == id, job.waiters.isEmpty else { return }
        job.budget.cancel()
        job.task.cancel()
        jobs[key] = nil
    }

    private func finish(key: String, id: UUID) {
        guard let job = jobs[key], job.id == id else { return }
        job.graceTask?.cancel()
        jobs[key] = nil
    }

    /// 分析到的长度要和这首（或它的播放时间段）差不多：边写边读的临时文件只解出半首时不存。
    nonisolated static func coversWindow(_ report: SongScriptAnalysisReport, song: Song) -> Bool {
        let expected = SongScriptAnalysisPolicy.length(of: song)
        guard expected > 0 else { return true }
        return report.analyzedSeconds >= expected * 0.95 - 1
    }

    nonisolated static func log(_ report: SongScriptAnalysisReport, song: Song) {
        #if DEBUG
        let script = report.script
        let summary = script.map { "\(String(format: "%.1f", $0.tempo)) BPM, \($0.segments.count) segments" } ?? "no script"
        let parts = [report.decodeSeconds, report.featureSeconds, report.soundSeconds, report.structureSeconds]
            .map { String(format: "%.2f", $0) }
        let total = String(format: "%.2f", report.computeSeconds)
        let wall = String(format: "%.1f", report.wallSeconds)
        let length = String(format: "%.0f", report.analyzedSeconds)
        let split = "decode \(parts[0]), features \(parts[1]), sound \(parts[2]), structure \(parts[3])"
        let sound: String = report.soundAvailable ? "on" : "unavailable"
        let head = "'\(song.title)' \(length) s: \(summary)"
        plog("[theater] script analyzed \(head); compute \(total) s (\(split)), wall \(wall) s, sound \(sound)")
        #endif
    }
}
