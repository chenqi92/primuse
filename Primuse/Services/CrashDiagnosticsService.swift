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
/// 看门狗终止有时能拿到带 terminationReason 的崩溃栈，缺栈时仍可从
/// `applicationExitMetrics` 核对退出类型和次数。指标与崩溃报告分别计数和保留。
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
    nonisolated static let maxReports = 50
    /// 限制系统集中投递时的文件数量；时间保留规则与诊断报告一致。
    nonisolated static let maxMetricReports = 14
    nonisolated static let metricFilePrefix = "metrics-"
    private nonisolated static let crashFilePrefix = "crash-"
    private var isRegistered = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// block-based observer 的令牌 —— 必须持有并在 deinit 注销,否则观察者永远
    /// 留在 NotificationCenter 里。nonisolated(unsafe): 只有 `register()`
    /// (MainActor) 写、deinit 读,没有并发竞争,而严格并发不允许 nonisolated
    /// deinit 碰 MainActor 上的非 Sendable 状态(`removeObserver` 本身线程安全)。
    /// 与 `DesktopLyricsInteraction.lockObserver`、`CloudKVSSync.observerToken`
    /// 同一个写法。
    private nonisolated(unsafe) var memoryWarningObserver: NSObjectProtocol?
    private nonisolated(unsafe) var foregroundObserver: NSObjectProtocol?
    private var lastMemoryPressureHandledAt: Date?
    private nonisolated let directoryOverride: URL?
    private nonisolated let reportQueue = DispatchQueue(
        label: "com.welape.yuanyin.diagnostic-reports", qos: .utility, autoreleaseFrequency: .workItem
    )
    nonisolated let collectsSystemReports: Bool

    init(directory: URL? = nil, channel: AppDistributionChannel? = nil) {
        directoryOverride = directory
        collectsSystemReports = (channel ?? Bundle.main.distributionChannel) != .appStore
        super.init()
        if collectsSystemReports {
            reportQueue.async { [self] in pruneReports() }
        }
    }

    deinit {
        memoryPressureSource?.cancel()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    func register() {
        guard !isRegistered else { return }
        isRegistered = true
        startMemoryPressureMonitoring()
        #if os(iOS)
        startForegroundReturnLogging()
        #endif
        guard collectsSystemReports else { return }
        MXMetricManager.shared.add(self)
        crashLog.notice("CrashDiagnosticsService subscribed to MetricKit payloads")
    }

    #if os(iOS)
    // MARK: - 回到前台

    /// 记下回来时界面上有什么。系统刚要把界面亮出来时就写：崩溃或卡死通常在一两秒内，等停稳了再写就没有这一行了。
    private func startForegroundReturnLogging() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let now = Date().timeIntervalSinceReferenceDate
                let trace = ForegroundReturnRecorder.shared.returned(
                    at: now, isPlaying: AppServices.shared.playerService.isPlaying
                )
                plog(trace.line(at: now))
            }
        }
    }
    #endif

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

    /// 系统每天投递一次的指标载荷，包括没有单独崩溃栈的退出计数。
    func metricReports() -> [DiagnosticReport] {
        collectReports { $0.hasPrefix(Self.metricFilePrefix) }
    }

    struct Snapshot: Sendable {
        let crashes: [DiagnosticReport]
        let metrics: [DiagnosticReport]
    }

    nonisolated func reportSnapshot() async -> Snapshot {
        await withCheckedContinuation { continuation in
            reportQueue.async { [self] in
                continuation.resume(returning: readSnapshot(now: Date()))
            }
        }
    }

    private nonisolated func readSnapshot(now: Date) -> Snapshot {
        let all = collectReports(now: now) { _ in true }
        return Snapshot(
            crashes: all.filter { !$0.url.lastPathComponent.hasPrefix(Self.metricFilePrefix) },
            metrics: all.filter { $0.url.lastPathComponent.hasPrefix(Self.metricFilePrefix) }
        )
    }

    private nonisolated func collectReports(now: Date = Date(), _ includesFilename: (String) -> Bool) -> [DiagnosticReport] {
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

    /// 清空与系统投递按入队顺序执行，先前收到的报告不会在清空后重新出现。
    func clearAll() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            reportQueue.async { [self] in
                continuation.resume(with: Result {
                    for report in collectReports({ _ in true }) { try delete(report) }
                    crashLog.notice("Cleared all diagnostic reports")
                })
            }
        }
    }

    nonisolated func delete(_ report: DiagnosticReport) throws {
        guard collectsSystemReports, let directory = reportsDirectory(),
              report.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              report.url.pathExtension == "json" else { return }
        do {
            try FileManager.default.removeItem(at: report.url)
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    private nonisolated func reportsDirectory() -> URL? {
        let dir: URL
        if let directoryOverride {
            dir = directoryOverride
        } else {
            guard let containerURL = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: PrimuseConstants.appGroupIdentifier
            ) else { return nil }
            dir = containerURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        }
        return dir
    }

    /// MetricKit 可在启动时一次投递多天的报告。整批写完只枚举一次目录。
    nonisolated func enqueueReports(_ payloads: [Data], prefix: String = crashFilePrefix) {
        guard collectsSystemReports, !payloads.isEmpty else { return }
        reportQueue.async { [self] in
            persistBatch(payloads, prefix: prefix)
        }
    }

    nonisolated func waitForPendingReports() async {
        await withCheckedContinuation { continuation in
            reportQueue.async { continuation.resume() }
        }
    }

    private nonisolated func persistBatch(_ payloads: [Data], prefix: String) {
        guard let dir = reportsDirectory() else { return }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            crashLog.error("Failed to create report directory: \(error.localizedDescription)")
            return
        }
        let stamp = Int(Date().timeIntervalSince1970)
        for data in payloads {
            let filename = "\(prefix)\(stamp)-\(UUID().uuidString.prefix(8)).json"
            do {
                try data.write(to: dir.appendingPathComponent(filename), options: .atomic)
            } catch {
                crashLog.error("Failed to write diagnostic payload: \(error.localizedDescription)")
            }
        }
        pruneReports()
    }

    nonisolated func pruneReports(now: Date = Date()) {
        let snapshot = readSnapshot(now: now)
        prune(snapshot.crashes, keeping: Self.maxReports)
        prune(snapshot.metrics, keeping: Self.maxMetricReports)
    }

    private nonisolated func prune(_ all: [DiagnosticReport], keeping limit: Int) {
        guard all.count > limit else { return }
        for report in all.dropFirst(limit) {
            try? FileManager.default.removeItem(at: report.url)
        }
    }
}

extension CrashDiagnosticsService: MXMetricManagerSubscriber {
    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
        guard collectsSystemReports else { return }
        enqueueReports(payloads.map { $0.jsonRepresentation() }, prefix: Self.metricFilePrefix)
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard collectsSystemReports else { return }
        enqueueReports(payloads.map { $0.jsonRepresentation() })
    }
}

#if os(iOS)
/// 各处界面报上来的近况，回到前台时合成一行日志，见 `ForegroundReturnTrace`。
/// 只在状态变化时记进内存，不逐帧记；页面和歌词用弱引用，拆掉了就不再算在内。
@MainActor
final class ForegroundReturnRecorder {
    static let shared = ForegroundReturnRecorder()

    /// 一处松手后停到整格、程序也会自己定位的滚动区。由它的 `ScrollSettler`、`QueueRackScroller` 拿着，每次要求定位（含松手后的对齐）前报一次。
    @MainActor
    final class Scroller {
        private let kind: ForegroundReturnTrace.Scroller
        fileprivate private(set) var last: ForegroundReturnTrace.ScrollRequest?

        init(_ kind: ForegroundReturnTrace.Scroller) {
            self.kind = kind
        }

        func requested() {
            let now = Date().timeIntervalSinceReferenceDate
            last = .init(
                scroller: kind, time: now,
                inBackground: UIApplication.shared.applicationState == .background
            )
            let recorder = ForegroundReturnRecorder.shared
            recorder.track(self)
            recorder.logScroll(kind.rawValue, at: now)
        }
    }

    private struct Tracked {
        weak var scroller: Scroller?
    }

    var isPlayerPresented = false
    var isPlayerResident = false
    var hinge: ScreenChangeTransitionPolicy.HingeSequencer.HingeStatus?
    private var tracked: [Tracked] = []
    private var scrollLog = ForegroundScrollLogWindow()
    private weak var lyrics: NowPlayingLyricsPresentation?
    private var lyricsLineCount = 0
    private var lyricsAreLazy = false

    private func track(_ scroller: Scroller) {
        guard !tracked.contains(where: { $0.scroller === scroller }) else { return }
        tracked.removeAll { $0.scroller == nil }
        tracked.append(Tracked(scroller: scroller))
    }

    private func logScroll(_ name: String, at time: TimeInterval) {
        guard let elapsed = scrollLog.elapsedMilliseconds(at: time) else { return }
        plog("foreground scroll \(name) +\(elapsed)ms")
    }

    /// 歌词要重新对准当前句。列表不停整格，但回到前台后常会跟着定位一次，和别处的先后要能对上。
    func lyricsPrepared(_ presentation: NowPlayingLyricsPresentation, lineCount: Int, isLazy: Bool) {
        lyrics = presentation
        lyricsLineCount = lineCount
        lyricsAreLazy = isLazy
        logScroll("lyrics/\(lineCount)\(isLazy ? "/lazy" : "")", at: Date().timeIntervalSinceReferenceDate)
    }

    /// 回到前台：给出当时的界面，并开始记接下来几秒里的定位。
    func returned(at time: TimeInterval, isPlaying: Bool) -> ForegroundReturnTrace {
        scrollLog.open(at: time)
        let lyricsState = lyrics.map {
            ForegroundReturnTrace.Lyrics(isVisible: $0.isVisible, lineCount: lyricsLineCount, isLazy: lyricsAreLazy)
        }
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        return ForegroundReturnTrace(
            player: isPlayerPresented ? .open : isPlayerResident ? .standby : .closed,
            isPlaying: isPlaying, lyrics: lyricsState,
            page: window?.rootViewController.map { Self.page(under: $0) },
            window: window.map { Self.state(of: $0) }, hinge: hinge,
            scrolls: tracked.compactMap { $0.scroller?.last }
        )
    }

    private static func state(of window: UIWindow) -> ForegroundReturnTrace.Window {
        let insets = window.safeAreaInsets
        return .init(
            width: Double(window.bounds.width), height: Double(window.bounds.height),
            insets: [insets.top, insets.left, insets.bottom, insets.right].map { Double($0) }
        )
    }

    /// 只顺着正选中的标签往下看，页面再多也只看前面两百个控制器。
    private static func page(under root: UIViewController) -> ForegroundReturnTrace.Page {
        var tab: Int?
        var depth = 0
        var pending = [root]
        var visited = 0
        while let controller = pending.popLast(), visited < 200 {
            visited += 1
            if let tabs = controller as? UITabBarController {
                if tab == nil, tabs.selectedIndex != NSNotFound { tab = tabs.selectedIndex }
                if let selected = tabs.selectedViewController { pending.append(selected) }
                continue
            }
            if let navigation = controller as? UINavigationController { depth = max(depth, navigation.viewControllers.count) }
            pending.append(contentsOf: controller.children)
        }
        return .init(tab: tab, depth: depth, hasSheet: root.presentedViewController != nil)
    }
}
#endif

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
