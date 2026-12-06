import Foundation
import MetricKit
import OSLog
import PrimuseKit
#if canImport(UIKit)
import UIKit
#endif

private let crashLog = Logger(subsystem: "com.welape.yuanyin", category: "Crash")

/// 开发版和 TestFlight 接收 MetricKit 的 crash / hang 与每日指标报告；
/// App Store 正式版只保留有上限的文件日志和内存压力处理。
/// 系统 MetricKit 接收上一次 launch 留下的 crash / hang 诊断报告。完全跑在
/// 系统侧、隐私边界内,不需要第三方 SDK,也不会主动外发数据 —— 报告全部
/// 落本地 (App Group container),用户在设置里能查看 + 通过分享面板手动
/// 发邮件给我。
///
/// 系统通过 subscriber 交付诊断，每份报告保存为 JSON，文件名
///   形如 `crash-<unix-ts>-<uuid8>.json`(uuid8 保证同一秒内多份 payload 不互相覆盖)
/// 最后写入超过七天的报告自动清理，另外最多保留 50 份。
///
/// 另外收系统每天投递一次的**指标载荷** (`metrics-<unix-ts>-<uuid8>.json`)。
/// 它不是崩溃报告, 但被系统按内存上限回收、watchdog 终止、非正常退出这几种
/// "闪退"根本不产生崩溃报告, 只会计在指标载荷的 `applicationExitMetrics` 里,
/// 内存峰值也只在这里。丢掉它, 用户报"闪退"而 Organizer 的 Crashes 一条没有
/// 时就只剩猜。两类分开存、分开计数, 避免将日常指标误认为崩溃报告。
///
/// 不要换成系统 27 的 `MetricKit.MetricManager`。它内部注册一个订阅者, 在 init
/// 里就把指标和诊断两条序列都建好, 不读 `metricReports` 也会把每份指标载荷转成
/// `MetricReport`; 27.0.1 上这一步在 MetricKit 自己的投递线程里于 Foundation
/// 内陷入断言 (SIGTRAP), 启动收载荷时直接闪退。它本来就架在同一套 subscriber
/// 投递上, 换过去只多了这个风险。
@MainActor
final class CrashDiagnosticsService: NSObject {
    /// 启动哨兵在主执行器之外也要拼出这个目录, 所以它不跟着类型留在 MainActor 上。
    nonisolated static let directoryName = "DiagnosticReports"
    static let maxReports = 50
    /// 限制系统集中投递时的文件数量；时间保留规则与诊断报告一致。
    static let maxMetricReports = 14
    static let metricFilePrefix = "metrics-"
    private static let crashFilePrefix = "crash-"
    private var isRegistered = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// block-based observer 的令牌 —— 必须持有并在 deinit 注销,否则观察者永远
    /// 留在 NotificationCenter 里。nonisolated(unsafe): 只有 `register()`
    /// (MainActor) 写、deinit 读,没有并发竞争,而严格并发不允许 nonisolated
    /// deinit 碰 MainActor 上的非 Sendable 状态(`removeObserver` 本身线程安全)。
    /// 与 `DesktopLyricsInteraction.lockObserver`、`CloudKVSSync.observerToken`
    /// 同一个写法。
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?
    private var lastMemoryPressureHandledAt: Date?
    private let directoryOverride: URL?
    nonisolated let collectsSystemReports: Bool

    init(directory: URL? = nil, channel: AppDistributionChannel? = nil) {
        directoryOverride = directory
        collectsSystemReports = (channel ?? Bundle.main.distributionChannel) != .appStore
        super.init()
        if collectsSystemReports { pruneExpiredReports() }
    }

    deinit {
        memoryPressureSource?.cancel()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func register() {
        guard !isRegistered else { return }
        isRegistered = true
        startMemoryPressureMonitoring()
        guard collectsSystemReports else { return }
        MXMetricManager.shared.add(self)
        crashLog.notice("CrashDiagnosticsService subscribed to MetricKit payloads")
    }

    // MARK: - 内存压力

    /// 系统的内存告警是最后一次机会: 收到之后还不放手, 下一步就是直接回收
    /// 进程 —— 用户看到的是"闪退", 而且不会留下崩溃报告。这里做两件事:
    /// 把告警写进诊断日志(被回收前的最后一行就是它, 事后能认出死因), 再把
    /// 可以随时重建的派生数据丢掉, 已解码的封面是其中最大的一块。
    private func startMemoryPressureMonitoring() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let event = self.memoryPressureSource?.data else { return }
                self.handleMemoryPressure(event.contains(.critical) ? "critical" : "warning")
            }
        }
        memoryPressureSource = source
        source.activate()

        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryPressure("app warning")
            }
        }
        #endif
    }

    private func handleMemoryPressure(_ level: String) {
        // 告警会连着来好几次, 第一次就已经把能丢的丢干净了; 再刷日志只会
        // 把终止前最有用的那几行挤出去。
        let now = Date()
        if let last = lastMemoryPressureHandledAt, now.timeIntervalSince(last) < 5 { return }
        lastMemoryPressureHandledAt = now
        // 被回收前的最后一行要能看出当时占了多少:后台被系统回收不留崩溃报告,日志里只剩这一行。
        #if os(iOS)
        let footprint = LaunchDiagnostics.memoryFootprintBytes().map { "\($0 / 1_048_576)" } ?? "?"
        #else
        let footprint = MacDiagnosticsMetrics.memoryFootprintBytes().map { "\($0 / 1_048_576)" } ?? "?"
        #endif
        plog("🧠 memory pressure \(level) footprintMB=\(footprint); dropping decoded artwork and backdrop caches")
        crashLog.notice("Memory pressure \(level, privacy: .public); dropping decoded artwork and backdrop caches")
        CachedArtworkView.purgeDecodedImageCache()
        // 播放页背景位图(最多 96 MB)以前告警时也不放; 盘上有原图, 再打开播放页时重新解。
        PlayerBackdropMemoryCache.shared.removeAll()
        // 曲库派生数据、喜欢的键表、推荐索引、搜索投影、系统封面缓存都挂在这条通知上。
        NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
    }

    /// 列出已收集的崩溃 / 卡顿报告(给 Settings 视图渲染列表用),按时间倒序。
    /// 指标载荷单独列在运行指标分类中。
    func reports() -> [DiagnosticReport] {
        collectReports { !$0.hasPrefix(Self.metricFilePrefix) }
    }

    /// 系统每天投递一次的指标载荷。发给开发者时随崩溃报告一起带上:
    /// 没有崩溃报告的"闪退"只能从它的 `applicationExitMetrics` 认出来。
    func metricReports() -> [DiagnosticReport] {
        collectReports { $0.hasPrefix(Self.metricFilePrefix) }
    }

    func pruneExpiredReports(now: Date = Date()) {
        _ = collectReports(now: now) { _ in true }
    }

    private func collectReports(now: Date = Date(), _ includesFilename: (String) -> Bool) -> [DiagnosticReport] {
        guard collectsSystemReports else { return [] }
        guard let dir = reportsDirectory() else { return [] }
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        return urls
            .filter { $0.pathExtension == "json" && includesFilename($0.lastPathComponent) }
            .compactMap { url -> DiagnosticReport? in
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                guard attrs?[.type] as? FileAttributeType == .typeRegular else { return nil }
                let date = attrs?[.creationDate] as? Date ?? now
                let modified = attrs?[.modificationDate] as? Date ?? date
                if DiagnosticDataRetention.isExpired(lastWritten: modified, now: now),
                   (try? fm.removeItem(at: url)) != nil { return nil }
                let size = (attrs?[.size] as? Int) ?? 0
                return DiagnosticReport(url: url, date: date, sizeBytes: size)
            }
            .sorted { $0.date > $1.date }
    }

    /// 用户在 settings 里点 "清空"。删全部本地报告。
    func clearAll() throws {
        for report in reports() + metricReports() {
            try delete(report)
        }
        crashLog.notice("Cleared all diagnostic reports")
    }

    func delete(_ report: DiagnosticReport) throws {
        guard let directory = reportsDirectory(),
              report.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              report.url.pathExtension == "json" else { return }
        do {
            try FileManager.default.removeItem(at: report.url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    private func reportsDirectory() -> URL? {
        let dir: URL
        if let directoryOverride {
            dir = directoryOverride
        } else {
            guard let containerURL = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
            ) else { return nil }
            dir = containerURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func persistData(_ data: Data) {
        persistData(data, prefix: Self.crashFilePrefix)
    }

    func persistData(_ data: Data, prefix: String) {
        guard collectsSystemReports else { return }
        guard let dir = reportsDirectory() else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let unique = UUID().uuidString.prefix(8)
        let filename = "\(prefix)\(stamp)-\(unique).json"
        let url = dir.appendingPathComponent(filename)
        do {
            try data.write(to: url, options: .atomic)
            crashLog.notice("Wrote diagnostic payload to \(filename)")
            pruneOldReports()
        } catch {
            crashLog.error("Failed to write diagnostic payload: \(error.localizedDescription)")
        }
    }

    private func pruneOldReports() {
        prune(reports(), keeping: Self.maxReports)
        prune(metricReports(), keeping: Self.maxMetricReports)
    }

    private func prune(_ all: [DiagnosticReport], keeping limit: Int) {
        guard all.count > limit else { return }
        for report in all.dropFirst(limit) {
            try? FileManager.default.removeItem(at: report.url)
        }
    }
}

extension CrashDiagnosticsService: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
        guard collectsSystemReports else { return }
        // `applicationExitMetrics` 是唯一能把"闪退"分类的数据: 前后台各自的
        // 内存上限终止、watchdog、非正常退出、真崩溃分别多少次; `memoryMetrics`
        // 还带当天的内存峰值。这两项决定了一份"进主页就退出"的反馈到底该往
        // 内存、系统终止还是代码崩溃上查, 所以必须留下来。
        let datas = payloads.map { $0.jsonRepresentation() }
        Task { @MainActor [weak self] in
            guard let self else { return }
            crashLog.notice("Received \(datas.count) metric payloads")
            for data in datas {
                self.persistData(data, prefix: Self.metricFilePrefix)
            }
        }
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard collectsSystemReports else { return }
        // payload.jsonRepresentation() 给完整结构化数据,可直接写盘
        let datas = payloads.map { $0.jsonRepresentation() }
        Task { @MainActor [weak self] in
            guard let self else { return }
            crashLog.notice("Received \(datas.count) diagnostic payloads")
            for data in datas {
                self.persistData(data)
            }
        }
    }
}

/// Settings UI 用的简表条目 —— 由 reports() 返回。
struct DiagnosticReport: Identifiable, Sendable {
    var id: URL { url }
    let url: URL
    let date: Date
    let sizeBytes: Int

    var displaySize: String {
        ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file)
    }

    var displayDate: String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }
}
