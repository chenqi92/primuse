import Foundation
import os
import PrimuseKit

/// 诊断模式里给整库那么大的后台任务记账:每一项什么时候开始、结束,这段时间里进程内存(phys_footprint)最高到多少、
/// 那一刻还有哪几项在跑;几项连着跑完的一整段再记一行这一段的高峰与当时在跑的任务。
///
/// 真机扫描收尾后十来项同时跑(首页重算、文件夹索引、推荐、Spotlight、补全遍历、评分对号、Siri 捷径……),
/// 内存叠到将近 1 GB(d13);采样的调用栈只看得到最里面几十层,分不清是谁。先按任务分清各占多少,再决定要不要
/// 限制同时跑几项、限哪几项。
///
/// 这些行只在诊断模式开着时记(`FileLogger.isDiagnosticModeActive`);关着时只记住哪几项正在跑(`runningJobs`,
/// 退到后台与内存告警那一行要用),不读内存、不起定时器。日志里只有任务名与数字,没有标题、路径。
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
        var running: [UInt64: (name: String, started: ContinuousClock.Instant)] = [:]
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

    /// 正在跑的几项与各跑了多久,先开始的在前;诊断模式关着时也有。
    static func runningJobs() -> String {
        let now = ContinuousClock.now
        let running = state.withLockUnchecked { Array($0.running.values) }
        return running.sorted { $0.started < $1.started }
            .map { "\($0.name) \(milliseconds($0.started.duration(to: now)) / 1_000)s" }
            .joined(separator: ",")
    }

    /// 记一项开始,结束时把返回值交给 `end`。
    static func begin(_ name: String) -> Token {
        let now = ContinuousClock.now
        let token: Token = state.withLockUnchecked { state in
            let token = Token(id: state.nextID)
            state.nextID += 1
            state.running[token.id] = (name, now)
            return token
        }
        guard FileLogger.isDiagnosticModeActive, let footprint = footprintBytes() else { return token }
        let (others, startsSampler): ([String], Bool) = state.withLockUnchecked { state in
            let others = state.active.values.map(\.name).sorted()
            if state.active.isEmpty {
                state.episodeStarted = now
                state.episodeStartFootprint = footprint
                state.episodePeak = footprint
                state.episodePeakJobs = [name]
                state.episodeJobCount = 0
            }
            state.episodeJobCount += 1
            state.active[token.id] = Job(name: name, started: now, startFootprint: footprint, maxFootprint: footprint, othersAtMax: others)
            let startsSampler = state.sampler == nil
            if startsSampler {
                let timer = DispatchSource.makeTimerSource(queue: samplerQueue)
                timer.schedule(deadline: .now() + sampleInterval, repeating: sampleInterval)
                timer.setEventHandler { sample() }
                state.sampler = timer
                timer.resume()
            }
            return (others, startsSampler)
        }
        plog("🧱 begin job=\(name) footprint=\(megabytes(footprint)) running=[\(others.joined(separator: ","))]"
             + (startsSampler ? " (episode starts)" : ""))
        return token
    }

    /// 记一项结束(正常结束、取消、抛错都算)。`token` 为 nil 时什么也不做。
    static func end(_ token: Token?) {
        guard let token else { return }
        let isMeasured: Bool = state.withLockUnchecked { state in
            state.running[token.id] = nil
            return state.active[token.id] != nil
        }
        guard isMeasured else { return }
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

    private static func footprintBytes() -> UInt64? { vmInfo()?.phys_footprint }

    fileprivate static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    fileprivate static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.0fMB", Double(bytes) / 1_048_576)
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let parts = duration.components
        return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    }
}

/// 整库走一遍的后台任务都从这一道门过(`LibraryPassGate`)。以前各自触发、各自节流:真机八十多万首启动后头几分钟里,
/// 专辑艺术家核对、开始听点亮、推荐特征表、首页亮点几趟叠着跑,机器热了也照跑。
///
/// 新写一个会走完整座曲库、又没有人在等的后台任务时,先 `await LibraryPasses.gate.admit(…)` 再走;切标签页、打开播放页会
/// 让它停下的,走的那一遍用 `ResumableLibraryPass(in: LibraryPasses.parked)`,回来接着走,不从第一首重来。
enum LibraryPasses {
    /// 停在半路的那几趟留着的内存:退到后台、内存告警时全还回去。
    static let parked: ParkedLibraryWalks = {
        let parked = ParkedLibraryWalks()
        let center = NotificationCenter.default
        _ = center.addObserver(forName: .primuseMemoryPressure, object: nil, queue: nil) { _ in parked.releaseAll() }
        follow(AppBackgroundFlag.state, with: parked)
        return parked
    }()

    static let gate: LibraryPassGate = {
        let process = ProcessInfo.processInfo
        let gate = LibraryPassGate(conditions: .init(
            isHot: LibraryPasses.isHot(process.thermalState), isLowPower: process.isLowPowerModeEnabled
        ))
        let center = NotificationCenter.default
        // 观察者与进程同寿命,不用摘。
        _ = center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in
            let hot = LibraryPasses.isHot(ProcessInfo.processInfo.thermalState)
            gate.update { $0.isHot = hot }
        }
        _ = center.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { _ in
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            gate.update { $0.isLowPower = lowPower }
        }
        follow(AppBackgroundFlag.state, with: gate)
        return gate
    }()

    /// 在不在后台只听 `AppBackgroundState` 的,不自己听系统通知:App 直接在后台启动时那个通知不会来。
    static func follow(_ background: AppBackgroundState, with gate: LibraryPassGate) {
        background.observe { inBackground in gate.update { $0.isInBackground = inBackground } }
    }

    static func follow(_ background: AppBackgroundState, with parked: ParkedLibraryWalks) {
        background.observe { $0 ? parked.close() : parked.open() }
    }

    // MARK: 在后台歇着走

    /// 这次进后台之后整库遍历共用的一本账;在前台时为 nil。
    private static let backgroundPace = OSAllocatedUnfairLock<BackgroundCPUPacer?>(initialState: nil)

    /// 系统在后台按整个 App 算,一分钟里用掉八成处理器时间就直接结束它;进后台那一刻常有七八件整理一起走,各歇各的不够。
    /// 所有遍历按同一本账,两批之间问一次要歇几秒(在前台不歇)。先给十秒的量:退到后台那半分钟里做得完的不拖。
    private static func backgroundRest() -> TimeInterval {
        guard AppBackgroundFlag.flag.isSet else {
            backgroundPace.withLock { $0 = nil }
            return 0
        }
        return backgroundPace.withLock { pace in
            guard let current = pace else {
                pace = BackgroundCPUPacer()
                return 0
            }
            let rest = current.restNeeded()
            if rest <= 0, current.age() > 60 { pace = BackgroundCPUPacer() }
            return min(max(0, rest - 10 / current.share), 5)
        }
    }

    /// 一批一批等着写入落库的那种(`refreshDerivedRows`)两批之间用。
    static func restInBackground() async {
        let rest = backgroundRest()
        if rest > 0 { try? await Task.sleep(for: .seconds(rest)) }
    }

    /// 正在从服务端一页页读的这一趟,每发一个请求之前歇不歇。没有设的(放歌、取封面、取歌词、用户点的操作)不问。
    @TaskLocal static var pageRest: (@Sendable () async -> Void)?

    /// 从服务端把整份曲库、歌单、收藏读下来的都包在这里面跑,哪一种服务器都一样(`TrustedHTTPTransport.data`)。一页几百首
    /// 的解析全在本机做,读到一半退到后台时与整库遍历记同一本账。在前台不歇:用户自己点的刷新、扫描不会变慢。
    static func readingServerPages<Value>(
        rest: @escaping @Sendable () async -> Void = { await restInBackground() },
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        try await $pageRest.withValue(rest, operation: body, isolation: isolation)
    }

    /// 逐批读整首歌的同步遍历、建一条索引的途中全从这里过(`LibraryCatalogWalks.betweenBatches`),哪个任务起的都一样;回到前台
    /// 马上接着走。建索引时歇着,写事务是开着的:有线程停着等目录,或者主线程不应声了,也马上接着走 —— 主线程停着时
    /// 「回到前台」送不到,再歇下去用户回来只看到卡死的界面,接着被系统结束。欠着的不清零,下一次补上。
    /// 只是排着队的写入(没有线程停着等)不叫醒:后台扫描一直在交,每次都醒就等于不歇。
    static func paceCatalogWalksInBackground(
        rest: @escaping @Sendable () -> TimeInterval = { backgroundRest() },
        isInBackground: @escaping @Sendable () -> Bool = { AppBackgroundFlag.flag.isSet }
    ) {
        LibraryCatalogWalks.betweenBatches.withLock {
            $0 = LibraryCatalogWalks.Pause {
                guard !Thread.isMainThread else { return }
                let until = ProcessInfo.processInfo.systemUptime + rest()
                while ProcessInfo.processInfo.systemUptime < until, isInBackground(), !isWaitedOn, !mainThreadIsStuck() {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
    }

    // MARK: 有人在等

    private static let waiters = OSAllocatedUnfairLock(initialState: 0)

    /// 有线程此刻停着等目录的工作队列。
    static var isWaitedOn: Bool { waiters.withLock { $0 > 0 } }

    /// 停下来等目录写完的地方(同步冲洗、整库替换,多半在主线程上)都包在这里面等。
    static func whileWaitedOn<Value>(_ wait: () throws -> Value) rethrows -> Value {
        waiters.withLock { $0 += 1 }
        defer { waiters.withLock { $0 -= 1 } }
        return try wait()
    }

    private struct MainThreadPulse {
        var askedAt: TimeInterval?
        var answeredAt: TimeInterval = 0
    }

    private static let mainThreadPulse = OSAllocatedUnfairLock(initialState: MainThreadPulse())

    /// 主线程也可能不经 `whileWaitedOn` 就停住(直接等写连接、等拿着写连接的那个线程)。歇着的时候至多每半秒往主线程投一句,
    /// 过了四分之一秒没应就算停住了,应声之前一直算:建索引每千来行问一次,不能每次都重新等。
    private static func mainThreadIsStuck() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let (isStuck, asks) = mainThreadPulse.withLock { pulse -> (Bool, Bool) in
            if let askedAt = pulse.askedAt { return (now - askedAt > 0.25, false) }
            guard now - pulse.answeredAt > 0.5 else { return (false, false) }
            pulse.askedAt = now
            return (false, true)
        }
        if asks {
            DispatchQueue.main.async {
                mainThreadPulse.withLock { $0 = MainThreadPulse(answeredAt: ProcessInfo.processInfo.systemUptime) }
            }
        }
        return isStuck
    }

    private static func isHot(_ state: ProcessInfo.ThermalState) -> Bool {
        state == .serious || state == .critical
    }
}

/// 退到后台、内存告警时记一行这时候内存花在哪:系统记的几项、malloc 在用与拿着没还的、跟着曲库变大的几份表
/// 各有多少行、还有哪几项后台任务在跑。后台被系统回收不留崩溃报告,事后只有这一行说得清是谁占着。
enum MemoryResidencyLog {
    /// 放之前那一行:当场记,不让出主线程(中间要是回到前台,后面压图片上限的那几步就乱了),也不统计 malloc。
    @MainActor
    static func noteNow(_ event: String, library: MusicLibrary?) {
        plog(line(event, rows: library?.residentRowSummary ?? "", includesHeap: false))
    }

    /// `includesHeap`:放歌时传 false,统计 malloc 要拿它的锁,不去碰解码、渲染线程。
    @MainActor
    static func note(_ event: String, library: MusicLibrary?, includesHeap: Bool = true) async {
        let rows = library?.residentRowSummary ?? ""
        await Task.detached(priority: .utility) {
            plog(line(event, rows: rows, includesHeap: includesHeap))
        }.value
    }

    nonisolated static func line(_ event: String, rows: String, includesHeap: Bool = true) -> String {
        var parts = ["Memory trim: \(event)"]
        if let info = HeavyJobLedger.vmInfo() {
            parts.append("footprint=\(HeavyJobLedger.megabytes(info.phys_footprint))"
                + " peak=\(HeavyJobLedger.megabytes(UInt64(max(0, info.ledger_phys_footprint_peak))))"
                + " internal=\(HeavyJobLedger.megabytes(info.internal))"
                + " compressed=\(HeavyJobLedger.megabytes(info.compressed))"
                + " graphics=\(HeavyJobLedger.megabytes(UInt64(max(0, info.ledger_tag_graphics_footprint))))")
        }
        if includesHeap { parts.append(MusicLibrary.mallocZoneUsage()) }
        if !rows.isEmpty { parts.append(rows) }
        parts.append("folderNodes=\(LibraryFolderIndexResidency.nodeCount)")
        parts.append("jobs=[\(HeavyJobLedger.runningJobs())]")
        return parts.joined(separator: " ")
    }
}

extension MusicLibrary {
    /// 常驻、跟着曲库变大的几份表各有多少行;只数,不读内容。
    var residentRowSummary: String {
        let artwork = automaticArtistArtworkCatalogsBySource.values.reduce(0) { $0 + $1.residentRowCount }
        let members = playlistSongIDs.values.reduce(0) { $0 + $1.count }
        return "artistArtworkRows=\(artwork) playlistMembers=\(members) tombstones=\(deletedSongIdentities.count)"
    }
}
