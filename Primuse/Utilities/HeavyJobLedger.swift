import Foundation
import os

/// 诊断模式里给整库那么大的后台任务记账:每一项什么时候开始、结束,这段时间里进程内存(phys_footprint)最高到多少、
/// 那一刻还有哪几项在跑;几项连着跑完的一整段再记一行这一段的高峰与当时在跑的任务。
///
/// 真机扫描收尾后十来项同时跑(首页重算、文件夹索引、推荐、Spotlight、补全遍历、评分对号、Siri 捷径……),
/// 内存叠到将近 1 GB(d13);采样的调用栈只看得到最里面几十层,分不清是谁。先按任务分清各占多少,再决定要不要
/// 限制同时跑几项、限哪几项。
///
/// 只在诊断模式开着时记(`FileLogger.isDiagnosticModeActive`);关着时 `begin` 返回 nil,`end(nil)` 什么也不做,
/// 不读内存、不起定时器。日志里只有任务名与数字,没有标题、路径。
enum HeavyJobLedger {
    struct Token: Sendable {
        fileprivate let id: UInt64
    }

    private struct Job {
        let name: String
        let started: ContinuousClock.Instant
        let startFootprint: UInt64
        var maxFootprint: UInt64
        var othersAtMax: [String]
    }

    private struct State {
        var nextID: UInt64 = 1
        var active: [UInt64: Job] = [:]
        var sampler: DispatchSourceTimer?
        var episodeStarted: ContinuousClock.Instant?
        var episodeStartFootprint: UInt64 = 0
        var episodePeak: UInt64 = 0
        var episodePeakJobs: [String] = []
        var episodeJobCount = 0
    }

    // 状态里有定时器(不是 Sendable),只在锁里碰。
    private static let state = OSAllocatedUnfairLock(uncheckedState: State())
    private static let samplerQueue = DispatchQueue(label: "com.primuse.heavy-job-ledger", qos: .utility)
    /// 有任务在跑时每隔多久读一次内存。比诊断模式的 10 s 一行细,够抓住几秒的尖峰,读一次只是一个系统调用。
    private static let sampleInterval: DispatchTimeInterval = .milliseconds(500)

    /// 记一项开始。诊断模式没开时为 nil(调用方照样把它交给 `end`)。
    static func begin(_ name: String) -> Token? {
        guard FileLogger.isDiagnosticModeActive, let footprint = footprintBytes() else { return nil }
        let now = ContinuousClock.now
        let (token, others, startsSampler): (Token, [String], Bool) = state.withLockUnchecked { state in
            let id = state.nextID
            state.nextID += 1
            let others = state.active.values.map(\.name).sorted()
            if state.active.isEmpty {
                state.episodeStarted = now
                state.episodeStartFootprint = footprint
                state.episodePeak = footprint
                state.episodePeakJobs = [name]
                state.episodeJobCount = 0
            }
            state.episodeJobCount += 1
            state.active[id] = Job(name: name, started: now, startFootprint: footprint, maxFootprint: footprint, othersAtMax: others)
            let startsSampler = state.sampler == nil
            if startsSampler {
                let timer = DispatchSource.makeTimerSource(queue: samplerQueue)
                timer.schedule(deadline: .now() + sampleInterval, repeating: sampleInterval)
                timer.setEventHandler { sample() }
                state.sampler = timer
                timer.resume()
            }
            return (Token(id: id), others, startsSampler)
        }
        plog("🧱 begin job=\(name) footprint=\(megabytes(footprint)) running=[\(others.joined(separator: ","))]"
             + (startsSampler ? " (episode starts)" : ""))
        return token
    }

    /// 记一项结束(正常结束、取消、抛错都算)。`token` 为 nil 时什么也不做。
    static func end(_ token: Token?) {
        guard let token else { return }
        let footprint = footprintBytes()
        let now = ContinuousClock.now
        let finished: (job: Job, episode: String?)? = state.withLockUnchecked { state in
            guard var job = state.active.removeValue(forKey: token.id) else { return nil }
            if let footprint, footprint > job.maxFootprint {
                job.maxFootprint = footprint
                job.othersAtMax = state.active.values.map(\.name).sorted()
            }
            if let footprint, footprint > state.episodePeak {
                state.episodePeak = footprint
                state.episodePeakJobs = ([job.name] + state.active.values.map(\.name)).sorted()
            }
            var episode: String?
            if state.active.isEmpty {
                state.sampler?.cancel()
                state.sampler = nil
                let elapsed = state.episodeStarted.map { milliseconds($0.duration(to: now)) } ?? 0
                episode = "🧱 episode done jobs=\(state.episodeJobCount) ms=\(elapsed) "
                    + "footprint start=\(megabytes(state.episodeStartFootprint)) peak=\(megabytes(state.episodePeak)) "
                    + "end=\(footprint.map(megabytes) ?? "?") runningAtPeak=[\(state.episodePeakJobs.joined(separator: ","))]"
                state.episodeStarted = nil
            }
            return (job, episode)
        }
        guard let finished else { return }
        let job = finished.job
        plog("🧱 end job=\(job.name) ms=\(milliseconds(job.started.duration(to: now))) "
             + "footprint start=\(megabytes(job.startFootprint)) max=\(megabytes(job.maxFootprint)) "
             + "end=\(footprint.map(megabytes) ?? "?") othersAtMax=[\(job.othersAtMax.joined(separator: ","))]")
        if let episode = finished.episode { plog(episode) }
    }

    private static func sample() {
        guard let footprint = footprintBytes() else { return }
        state.withLockUnchecked { state in
            guard !state.active.isEmpty else { return }
            let names = state.active.values.map(\.name).sorted()
            for id in Array(state.active.keys) {
                guard var job = state.active[id], footprint > job.maxFootprint else { continue }
                job.maxFootprint = footprint
                job.othersAtMax = names.filter { $0 != job.name }
                state.active[id] = job
            }
            if footprint > state.episodePeak {
                state.episodePeak = footprint
                state.episodePeakJobs = names
            }
        }
    }

    private static func footprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    private static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.0fMB", Double(bytes) / 1_048_576)
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    }
}
