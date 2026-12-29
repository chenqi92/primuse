#if os(iOS)
import Foundation
import Observation
import PrimuseKit
import SwiftUI
import UIKit

/// 独立承载安全模式激活状态的 `@Observable` 对象，使 SwiftUI 根视图在点击退出时立即切换出安全模式页。
@MainActor
@Observable
final class LaunchSafeModeState {
    var isActive = false

    init() {}
}

/// 启动记录用于识别反复发生的启动中断。首页和播放会话都就绪后，仍观察一小段时间，覆盖首页刚显示就闪退的情况。
/// 单次残留不足以判断退出原因，只在本机记下进度。
///
/// 只有前台启动才立哨兵。后台启动（续扫的 BGProcessingTask、iCloud 静默推送、
/// Siri）没人在看屏幕，之后被系统回收是常态，而且它从不经过 `didEnterBackground`——
/// 没人销哨兵，进程一停就会被下次启动读成「启动中止」，build 78–81 正是这样把人
/// 锁进了安全模式。这类进程等第一次真正到前台再立哨兵。
///
/// 连续中止两次就锁定安全模式：下次启动跳过首页与延后启动链，让人至少打得开、
/// 读得到、发得出去。Mac 端的同类实现是 `MacLaunchDiagnostics`。
@MainActor
enum LaunchDiagnostics {
    /// 部分入口不会经历全部阶段，仍按原来的八秒上限结束观察。
    private static let healthyAfter: TimeInterval = 8
    private static let tick: TimeInterval = 2
    private static let stabilityInterval: TimeInterval = 2
    /// 连着中止几次就进安全模式。一次可能是用户自己划掉的，两次才算模式。
    private static let safeModeThreshold = 2

    private static let abortCountKey = "primuse.launch.consecutiveAborts"
    private static let safeModeLatchKey = "primuse.launch.safeModeLatched"
    /// build 78–81 把后台启动也记成中止，连着两次后台被回收就锁进安全模式。那把锁
    /// 不是用户的错：修好的版本第一次启动时把计数、锁定和盘上残留的哨兵一并作废。
    private static let backgroundLaunchRepairKey = "primuse.launch.backgroundLaunchRepairDone"

    enum Stage: String, Codable, Sendable {
        /// `didFinishLaunching` 刚进来。
        case launching
        /// 资料库还在准备，屏幕上是占位页。
        case preparingLibrary
        /// 主界面首帧已上屏。
        case homeFirstFrame
        /// 延后启动链开工（对账、剪枝、iCloud、后台扫描）。
        case deferredStartup
        /// 上次播放会话恢复完成，迷你播放条随之插入。
        case playbackRestored
        /// 后台启动的进程第一次真正到前台。那之前的阶段没人看见，哨兵从这里才立。
        case foregrounded
        /// 前台启动已经稳定。
        case settled
    }

    struct Step: Codable, Equatable, Sendable {
        var stage: String
        var at: Date
    }

    struct Sentinel: Codable, Equatable, Sendable {
        var version: String
        var build: String
        var system: String
        var device: String
        var startedAt: Date
        var lastSeenAt: Date
        var steps: [Step]
        var freeDiskBytes: Int64
        var footprintBytes: UInt64?
        var safeMode: Bool
        var inactive: Bool?
    }

    /// 只认上个进程亲自记录的存活时间。两次启动相隔再久，也不能证明它当时还在响应。
    static func isStable(_ record: Sentinel) -> Bool {
        if record.steps.contains(where: { $0.stage == Stage.settled.rawValue }) { return true }
        guard let home = record.steps.first(where: { $0.stage == Stage.homeFirstFrame.rawValue }),
              let restore = record.steps.first(where: { $0.stage == Stage.playbackRestored.rawValue }) else { return false }
        return record.lastSeenAt.timeIntervalSince(max(home.at, restore.at)) >= stabilityInterval
    }

    /// 安全模式本身的退出、失去前台后被结束、旧构建的记录都不计入新一轮失败。
    private static func isEarlyExit(_ record: Sentinel, version: String, build: String) -> Bool {
        record.version == version && record.build == build && !record.safeMode && record.inactive != true
            && !record.steps.isEmpty && !isStable(record)
    }

    static func decide(previous: Sentinel?, version: String, build: String, storedAborts: Int, latched: Bool) -> Decision {
        let earlyExit = previous.map { isEarlyExit($0, version: version, build: build) } ?? false
        // 纯后台唤醒不立新记录，也不打断前台连续失败的计数。
        let prior = previous == nil || earlyExit ? storedAborts : 0
        return decide(previousLaunchAborted: earlyExit, storedAborts: prior, latched: latched)
    }

    /// 安全模式里展示的回执。

    struct AbortReport: Identifiable, Sendable {
        let id = UUID()
        /// 一律英文：它要贴进 issue 或转给开发者，跟崩溃报告拼在一起看。
        let details: String
        let consecutiveAborts: Int
    }

    /// 这次启动该怎么走。抽成纯函数是因为它最容易悄悄写错：门槛差一次就永远
    /// 进不去安全模式，锁定解错就再也出不来，而这两种错都只在测试者手上才看得见。
    struct Decision: Equatable, Sendable {
        /// 写回 `abortCountKey` 的新计数。
        var consecutiveAborts: Int
        /// 写回 `safeModeLatchKey`。一旦锁上就不会在这里被解开。
        var latchSafeMode: Bool
        /// 这次启动是否走安全模式。
        var safeModeActive: Bool
    }

    static func decide(
        previousLaunchAborted: Bool,
        storedAborts: Int,
        latched: Bool,
        threshold: Int = safeModeThreshold
    ) -> Decision {
        let prior = max(0, storedAborts)
        let aborts = previousLaunchAborted && prior < Int.max ? prior + 1 : prior
        // 锁定只增不减：解锁是用户在安全模式里点「恢复正常启动」的事。否则会变成
        // "安全模式活下来 → 计数清零 → 下次又正常启动 → 又崩"的来回震荡。
        let latch = latched || (previousLaunchAborted && aborts >= threshold)
        return Decision(consecutiveAborts: aborts, latchSafeMode: latch, safeModeActive: latch)
    }

    private(set) static var previousAbort: AbortReport?
    private static let safeModeState = LaunchSafeModeState()
    /// 这次启动是否处于安全模式。首页、延后启动链与根视图都通过可观测状态读取它。
    static var isSafeModeActive: Bool { safeModeState.isActive }

    private static var heartbeat: Task<Void, Never>?
    private static var observers: [NSObjectProtocol] = []
    /// 冷启动初期界面和会话可能先于 didBecomeActive 就绪。到前台之前只在内存里记下这两个阶段。
    private static var pendingForegroundStages: [Stage]?

    // MARK: - 生命周期

    /// `didFinishLaunching` 的第一件事。要早于任何可能崩的东西，否则这次启动
    /// 自己就报不出来了。
    static func begin() {
        heartbeat?.cancel()
        removeObservers()
        pendingForegroundStages = nil
        let defaults = UserDefaults.standard
        var previous = loadSentinel()
        clearSentinel()
        if !defaults.bool(forKey: backgroundLaunchRepairKey) {
            // 旧版留下的计数、锁定和盘上的哨兵都可能是后台启动被回收记出来的，
            // 一并作废；真在启动上崩的机器，两次之后照样会进安全模式。
            defaults.set(true, forKey: backgroundLaunchRepairKey)
            defaults.removeObject(forKey: abortCountKey)
            defaults.removeObject(forKey: safeModeLatchKey)
            previous = nil
        }

        let version = bundleValue("CFBundleShortVersionString")
        let build = bundleValue("CFBundleVersion")
        let decision = decide(
            previous: previous, version: version, build: build,
            storedAborts: defaults.integer(forKey: abortCountKey),
            latched: defaults.bool(forKey: safeModeLatchKey)
        )
        defaults.set(decision.consecutiveAborts, forKey: abortCountKey)
        defaults.set(decision.latchSafeMode, forKey: safeModeLatchKey)
        safeModeState.isActive = decision.safeModeActive
        previousAbort = nil
        if let previous, decision.consecutiveAborts > 0 {
            let details = summary(
                for: previous, consecutiveAborts: decision.consecutiveAborts,
                relaunchedAt: Date(), relaunchedBuild: "\(version) (\(build))"
            )
            if decision.safeModeActive {
                previousAbort = AbortReport(details: details, consecutiveAborts: decision.consecutiveAborts)
                exportDiagnosticsForRetrieval()
            } else {
                plog("Unconfirmed launch interruption: \(details)")
            }
        }

        if armsSentinelAtLaunch(applicationState: UIApplication.shared.applicationState) {
            arm(from: .launching)
        } else {
            pendingForegroundStages = []
            observers.append(NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { arm(from: .foregrounded) }
            })
        }
    }

    /// 前台启动时 `didFinishLaunching` 里的状态是 `.inactive`；续扫的 BGProcessingTask、
    /// iCloud 静默推送、Siri 这些后台启动是 `.background`。后台启动不立哨兵：它从不经过
    /// `didEnterBackground`，哨兵没人销，进程随后被系统正常回收就会被记成一次中止。
    static func armsSentinelAtLaunch(applicationState: UIApplication.State) -> Bool {
        applicationState != .background
    }

    /// 立哨兵、挂销哨兵的观察者、起心跳。`stage` 是轨迹的第一步：前台启动是
    /// `launching`，后台启动的进程第一次到前台是 `foregrounded`。
    private static func arm(from stage: Stage) {
        removeObservers()
        heartbeat?.cancel()
        let now = Date()
        let stages = [stage] + (pendingForegroundStages ?? [])
        pendingForegroundStages = nil
        write(Sentinel(
            version: bundleValue("CFBundleShortVersionString"),
            build: bundleValue("CFBundleVersion"),
            system: UIDevice.current.systemName + " " + UIDevice.current.systemVersion,
            device: deviceModelIdentifier,
            startedAt: now,
            lastSeenAt: now,
            steps: stages.map { Step(stage: $0.rawValue, at: now) },
            freeDiskBytes: freeDiskBytes(),
            footprintBytes: memoryFootprintBytes(),
            safeMode: isSafeModeActive
        ))

        let center = NotificationCenter.default
        // 正常结束、进入后台都不算启动中止。
        // 通知在主队列投递，同步销掉：进程随后就可能被挂起，别再排一个 Task。
        for name in [
            UIApplication.willTerminateNotification,
            UIApplication.didEnterBackgroundNotification
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { settle() }
            })
        }

        // 多任务界面里被划掉可能等不到后台通知。临时来电、授权等结束后仍继续保护这次启动。
        for name in [UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let inactive = note.name == UIApplication.willResignActiveNotification
                MainActor.assumeIsolated {
                    guard var record = loadSentinel(), (record.inactive == true) != inactive else { return }
                    record.inactive = inactive
                    write(record)
                }
            })
        }

        heartbeat = Task { @MainActor in
            // 按真实时钟算存活，别数睡了几次：一次 sleep 跨过挂起就不止 2 秒了。
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(healthyAfter)
            while clock.now < deadline {
                try? await Task.sleep(for: .seconds(tick))
                if Task.isCancelled { return }
                if recordHeartbeat() { break }
            }
            mark(.settled)
            settle()
        }
    }

    /// 里程碑。落盘是同步的：异步写在进程被回收时正好丢的就是最后一行。
    /// 后台唤醒时只暂存就绪状态，到前台再开始计算稳定时间。
    static func mark(_ stage: Stage) {
        if let pending = pendingForegroundStages {
            if (stage == .homeFirstFrame || stage == .playbackRestored), !pending.contains(stage) {
                pendingForegroundStages?.append(stage)
            }
            return
        }
        guard var sentinel = loadSentinel() else { return }
        guard sentinel.steps.last?.stage != stage.rawValue else { return }
        let now = Date()
        sentinel.steps.append(Step(stage: stage.rawValue, at: now))
        sentinel.lastSeenAt = now
        sentinel.footprintBytes = memoryFootprintBytes()
        write(sentinel)
    }

    /// 这次启动算成功：销哨兵、清连续中止计数。安全模式的锁定**不在这里解**。
    private static func settle() {
        heartbeat?.cancel()
        heartbeat = nil
        clearSentinel()
        UserDefaults.standard.set(0, forKey: abortCountKey)
        removeObservers()
    }

    private static func removeObservers() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    /// 用户在安全模式里点「恢复正常启动」。
    static func exitSafeMode() {
        guard isSafeModeActive else { return }
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: safeModeLatchKey)
        defaults.set(0, forKey: abortCountKey)
        previousAbort = nil
        safeModeState.isActive = false
        arm(from: .launching)
    }

    #if DEBUG
    static func setSafeModeActiveForTesting(_ active: Bool) {
        safeModeState.isActive = active
    }
    #endif

    // MARK: - 回执正文

    /// `relaunchedAt` 与 `relaunchedBuild` 是读到这份记录的进程何时启动、是哪个构建。前台闪退后
    /// 系统一两秒就会自己重新拉起 App；卡死后被终止、用户自己重开都隔得更久；构建变了说明中间更新过。
    /// 心跳两秒一次，主线程没卡住时间隔最多偏大两秒。正文只写事实，不替看报告的人下结论。
    static func summary(
        for sentinel: Sentinel, consecutiveAborts: Int, relaunchedAt: Date, relaunchedBuild: String
    ) -> String {
        let alive = max(0, sentinel.lastSeenAt.timeIntervalSince(sentinel.startedAt))
        let gap = max(0, relaunchedAt.timeIntervalSince(sentinel.lastSeenAt))
        var lines = [
            "Primuse \(sentinel.version) (\(sentinel.build))  \(sentinel.device)  \(sentinel.system)",
            "Launch aborted about \(String(format: "%.1f", alive))s after start"
                + (sentinel.safeMode ? " (safe mode)." : ".")
                + " Consecutive: \(consecutiveAborts).",
            "Last stage: \(sentinel.steps.last?.stage ?? "?")",
            "Next process: \(relaunchedBuild) started \(String(format: "%.1f", gap))s after the last heartbeat.",
        ]
        if let footprint = sentinel.footprintBytes {
            lines.append("Memory footprint at last heartbeat: \(megabytes(footprint)).")
        }
        lines.append("Free disk at launch: \(megabytes(UInt64(max(0, sentinel.freeDiskBytes)))).")
        lines.append("")
        lines.append("Stage trail:")
        for step in sentinel.steps {
            let offset = step.at.timeIntervalSince(sentinel.startedAt)
            lines.append(String(format: "  +%6.2fs  %@", offset, step.stage))
        }
        return lines.joined(separator: "\n")
    }

    private static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    // MARK: - 取证：拷到「文件」App 看得见的地方

    /// 崩在启动上的人进不了设置里的诊断页，但 `UIFileSharingEnabled` 让
    /// Documents 在「文件」App 里直接可见。进入安全模式时把诊断复制过去，
    /// 他不用打开 app 就能发出来。
    ///
    /// 日志整份可能有几十兆（诊断模式下更大），只搬尾巴。
    /// 三个常量都 `nonisolated`：搬运整段跑在主线程之外。
    nonisolated static var retrievalDirectoryName: String { "Diagnostics" }
    nonisolated static let logTailBytes = 2 * 1_024 * 1_024
    nonisolated static let exportedReportLimit = 8

    private static func exportDiagnosticsForRetrieval() {
        let summary = previousAbort?.details
        // 不走 `AppServices.shared`：那会在 `didFinishLaunching` 里把整张服务图
        // 提前构造出来，正好是这时候最不该做的事。目录自己算。
        Task.detached(priority: .utility) {
            // 用户发来的诊断包只带日志，不带下面拷出去的这份回执。
            if let summary {
                plog("Previous launch aborted: " + summary.split(separator: "\n").joined(separator: " | "))
            }
            guard let directory = retrievalDirectory() else { return }
            let logURL = FileLogger.shared.logFileURL
            let reports = diagnosticReportURLs(limit: exportedReportLimit)
            if let summary {
                try? Data(summary.utf8).write(
                    to: directory.appendingPathComponent("last-launch-abort.txt"),
                    options: .atomic
                )
            }
            if let tail = tail(of: logURL, bytes: logTailBytes) {
                try? tail.write(
                    to: directory.appendingPathComponent("primuse_debug_tail.log"),
                    options: .atomic
                )
            }
            for url in reports {
                let destination = directory.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.copyItem(at: url, to: destination)
            }
        }
    }

    /// MetricKit 的报告落在 App Group 容器里，`CrashDiagnosticsService` 写、
    /// 设置页读。这里只按修改时间取最新的几份。
    private nonisolated static func diagnosticReportURLs(limit: Int) -> [URL] {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
        ) else { return [] }
        let directory = container.appendingPathComponent(
            CrashDiagnosticsService.directoryName,
            isDirectory: true
        )
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return Array(
            urls
                .filter { $0.pathExtension == "json" }
                .sorted { modificationDate(of: $0) > modificationDate(of: $1) }
                .prefix(limit)
        )
    }

    private nonisolated static func modificationDate(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
    }

    nonisolated static func retrievalDirectory() -> URL? {
        let documents = FileManager.default.primuseDirectoryURL(for: .documentDirectory)
        let directory = documents.appendingPathComponent(retrievalDirectoryName, isDirectory: true)
        guard (try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )) != nil else { return nil }
        return directory
    }

    private nonisolated static func tail(of url: URL, bytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > UInt64(bytes) ? end - UInt64(bytes) : 0
        try? handle.seek(toOffset: start)
        return try? handle.readToEnd()
    }

    // MARK: - 环境

    private nonisolated static func bundleValue(_ key: String) -> String {
        (Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? "?"
    }

    /// `iPhone17,1` 这种标识符。市场名对不上代次，排查时反而不如它。
    private nonisolated static var deviceModelIdentifier: String {
        var info = utsname()
        uname(&info)
        // 取字节副本读，别在 &info.machine 借出期间再去读 info.machine：
        // Swift 6 的独占访问检查会直接判成重叠访问。
        let identifier = withUnsafeBytes(of: info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return identifier.isEmpty ? "?" : identifier
    }

    private nonisolated static func freeDiskBytes() -> Int64 {
        let path = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory).path
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let value = attributes[.systemFreeSize] as? NSNumber else { return 0 }
        return value.int64Value
    }

    /// 与 `FileLogger` 的诊断采样同一份实现，区别是这份在 Release 里也在（内存告警的日志也用它）。
    nonisolated static func memoryFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
    }

    // MARK: - 哨兵读写 —— 全程静默，诊断本身绝不能成为新的崩溃源

    private nonisolated static var sentinelURL: URL? {
        let base = FileManager.default.primuseDirectoryURL(for: .applicationSupportDirectory)
        let directory = base.appendingPathComponent("Primuse/Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("ios-launch.json", isDirectory: false)
    }

    nonisolated static func encodeSentinel(_ sentinel: Sentinel) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return try? encoder.encode(sentinel)
    }

    nonisolated static func decodeSentinel(_ data: Data) -> Sentinel? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let parsed = fractional.date(from: text) { return parsed }
                let legacy = ISO8601DateFormatter()
                legacy.formatOptions = [.withInternetDateTime]
                if let parsed = legacy.date(from: text) { return parsed }
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO8601 launch diagnostic date: \(text)"
                )
            }
            return Date(timeIntervalSinceReferenceDate: try container.decode(Double.self))
        }
        return try? decoder.decode(Sentinel.self, from: data)
    }

    private nonisolated static func loadSentinel() -> Sentinel? {
        guard let url = sentinelURL, let data = try? Data(contentsOf: url) else { return nil }
        return decodeSentinel(data)
    }

    private nonisolated static func write(_ sentinel: Sentinel) {
        guard let url = sentinelURL, let data = encodeSentinel(sentinel) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func recordHeartbeat() -> Bool {
        guard var sentinel = loadSentinel() else { return false }
        sentinel.lastSeenAt = Date()
        sentinel.footprintBytes = memoryFootprintBytes()
        write(sentinel)
        return isStable(sentinel)
    }

    private nonisolated static func clearSentinel() {
        guard let url = sentinelURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - 安全模式与回执界面

/// 连续启动失败之后的落地页。这一支不碰首页、迷你播放条、入场动画与整库派生
/// 数据 —— 目的只有一个: 让打不开 app 的人打得开, 把回执读出来、发出去。
struct LaunchSafeModeView: View {
    private var details: String { LaunchDiagnostics.previousAbort?.details ?? "" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(String(localized: "safe_mode_title"), systemImage: "lifepreserver")
                            .font(.headline)
                        Text(String(localized: "safe_mode_hint"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(String(localized: "safe_mode_skipped"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }

                Section {
                    Button {
                        LaunchDiagnostics.exitSafeMode()
                    } label: {
                        Label(
                            String(localized: "safe_mode_exit"),
                            systemImage: "arrow.clockwise"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("launch.safe_mode.exit")
                } footer: {
                    Text(String(localized: "safe_mode_exit_hint"))
                }

                if !details.isEmpty {
                    Section {
                        Text(details)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    } header: {
                        Text(String(localized: "launch_aborted_title"))
                    } footer: {
                        Text(String(localized: "launch_diagnostics_files_hint"))
                    }
                }

                Section {
                    if !details.isEmpty {
                        ShareLink(item: details) {
                            Label(String(localized: "share"), systemImage: "square.and.arrow.up")
                        }
                        Button {
                            UIPasteboard.general.string = details
                        } label: {
                            Label(
                                String(localized: "launch_diagnostics_copy"),
                                systemImage: "doc.on.doc"
                            )
                        }
                    }
                    NavigationLink {
                        DiagnosticReportsView(service: AppServices.shared.crashDiagnostics)
                    } label: {
                        Label(String(localized: "diagnostics_title"), systemImage: "stethoscope")
                    }
                }
            }
            .navigationTitle(String(localized: "safe_mode_title"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

extension View {
    func resumeAfterSafeMode() -> some View {
        onChange(of: LaunchDiagnostics.isSafeModeActive) { wasSafeMode, isSafeMode in
            guard wasSafeMode, !isSafeMode else { return }
            Task { @MainActor in
                let services = AppServices.shared
                services.musicLibrary.startPendingCatalogueRead()
                await services.completeDeferredStartup()
                services.playerService.autoplayRestoredSessionIfEnabled()
                services.serverCatalogAutoRefresh.setApplicationActive(UIApplication.shared.applicationState == .active)
            }
        }
    }
}
#endif
