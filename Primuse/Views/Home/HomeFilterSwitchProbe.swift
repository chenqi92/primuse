import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#endif

/// 测量首页顶部筛选切换的调试钩子（只在调试构建里有，只认启动时的环境变量，不设时什么也不做）。
///
/// `PRIMUSE_DEBUG_HOME_SWITCH=<另一面>[:<来回次数>]`（iOS）：曲库可用后先等 `PRIMUSE_DEBUG_HOME_SWITCH_DELAY` 秒
/// （默认 20），再从「音乐」起在「音乐」和另一面之间来回切；另一面写 `radio`、`spokenWord`、`podcast`、`ambient`
/// 或 `overview`（再点一次选中的胶囊回到全部），来回次数默认 10，两次切换隔 `PRIMUSE_DEBUG_HOME_SWITCH_INTERVAL` 秒
/// （默认 5）。走的是点胶囊的同一个回调。每次切换记一行 `🧪 HomeSwitch`：切换后到第一帧的毫秒数，换场那一段
/// （默认前 1 秒，`PRIMUSE_DEBUG_HOME_SWITCH_WINDOW` 改）与之后那一段各自的最长一帧、掉帧（少刷新的次数与出现掉帧的
/// 次数）、主线程 CPU 毫秒数、主线程最长连续占用（每 4 毫秒往主队列投一个空任务，看最久隔多久才被执行），
/// 以及建了几格书架上的书（`books`）、几张「在听」的书卡（`cards`）。
#if DEBUG
enum HomeFilterSwitchProbe {
    static let switchScript = Script.parse(ProcessInfo.processInfo.environment)

    /// 切换脚本：在「音乐」和 `other` 之间来回 `rounds` 次。`other` 为 nil 表示「全部」。
    struct Script: Equatable {
        var other: ListeningSpace?
        var rounds: Int
        var interval: Double
        var startDelay: Double
        var window: Double

        static func parse(_ environment: [String: String]) -> Script? {
            guard let raw = environment["PRIMUSE_DEBUG_HOME_SWITCH"], !raw.isEmpty else { return nil }
            let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
            let other: ListeningSpace?
            if parts[0] == "overview" {
                other = nil
            } else if let space = ListeningSpace(rawValue: parts[0]), space != .music {
                other = space
            } else {
                return nil
            }
            func number(_ key: String, _ fallback: Double) -> Double {
                environment[key].flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil } ?? fallback
            }
            return Script(
                other: other,
                rounds: parts.count > 1 ? max(1, Int(parts[1]) ?? 10) : 10,
                interval: number("PRIMUSE_DEBUG_HOME_SWITCH_INTERVAL", 5),
                startDelay: number("PRIMUSE_DEBUG_HOME_SWITCH_DELAY", 20),
                window: number("PRIMUSE_DEBUG_HOME_SWITCH_WINDOW", 1)
            )
        }
    }
}

extension SpokenWordShelfDiagnostics {
    /// 「在听」那一排建了一张书卡（`SpokenWordContinueShelf`）。
    static var didBuildContinueCard: ((String) -> Void)?
}
#endif

extension SpokenWordContinueShelf {
    /// 调试构建里记下建了这一张书卡（首页切换测量用，见 `HomeFilterSwitchProbe`）；发行构建里什么也不做。
    static func noteBuilt(_ id: String) {
        #if DEBUG
        SpokenWordShelfDiagnostics.didBuildContinueCard?(id)
        #endif
    }
}

extension View {
    /// 挂在首页筛选胶囊那一排上：设了 `PRIMUSE_DEBUG_HOME_SWITCH` 时按脚本替用户点胶囊（见 `HomeFilterSwitchProbe`）。
    @ViewBuilder
    func homeFilterSwitchProbe(
        spaces: [ListeningSpace], selection: ListeningSpace?, onSelect: @escaping (ListeningSpace) -> Void
    ) -> some View {
        #if DEBUG && os(iOS)
        if HomeFilterSwitchProbe.switchScript != nil {
            modifier(HomeFilterSwitchProbeDriver(spaces: spaces, selection: selection, onSelect: onSelect))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if DEBUG && os(iOS)
private struct HomeFilterSwitchProbeDriver: ViewModifier {
    let spaces: [ListeningSpace]
    let selection: ListeningSpace?
    let onSelect: (ListeningSpace) -> Void
    @State private var relay = HomeFilterSwitchProbeRelay()

    func body(content: Content) -> some View {
        // 脚本跑在一个长任务里，读的是这里每次求值时交过去的最新值，不是任务开始时那一份。
        let _ = relay.update(spaces: spaces, selection: selection, onSelect: onSelect)
        content.task { await relay.runIfRequested() }
    }
}

@MainActor
private final class HomeFilterSwitchProbeRelay {
    private var spaces: [ListeningSpace] = []
    private var selection: ListeningSpace?
    private var onSelect: ((ListeningSpace) -> Void)?
    private static var started = false

    func update(spaces: [ListeningSpace], selection: ListeningSpace?, onSelect: @escaping (ListeningSpace) -> Void) {
        self.spaces = spaces
        self.selection = selection
        self.onSelect = onSelect
    }

    private static func name(_ space: ListeningSpace?) -> String { space?.rawValue ?? "overview" }

    func runIfRequested() async {
        guard !Self.started, let script = HomeFilterSwitchProbe.switchScript else { return }
        Self.started = true
        let library = AppServices.shared.musicLibrary
        for _ in 0..<300 where !library.isUsable {
            try? await Task.sleep(for: .seconds(1))
        }
        try? await Task.sleep(for: .seconds(script.startDelay))
        guard !Task.isCancelled else { return }
        if let other = script.other, !spaces.contains(other) {
            plog("🧪 HomeSwitch: \(Self.name(other)) is not in the filter bar [\(spaces.map(\.rawValue).joined(separator: ","))]")
            return
        }
        plog("🧪 HomeSwitch start other=\(Self.name(script.other)) rounds=\(script.rounds) interval=\(script.interval)s "
            + "window=\(script.window)s bar=[\(spaces.map(\.rawValue).joined(separator: ","))] at=\(Self.name(selection)) "
            + "usable=\(library.isUsable)")
        var number = 0
        if selection != .music {
            number += 1
            await perform(number, to: .music, script: script)
        }
        for _ in 0..<script.rounds {
            guard !Task.isCancelled else { break }
            number += 1
            await perform(number, to: script.other, script: script)
            number += 1
            await perform(number, to: .music, script: script)
        }
        plog("🧪 HomeSwitch done switches=\(number)")
    }

    private func perform(_ number: Int, to target: ListeningSpace?, script: HomeFilterSwitchProbe.Script) async {
        let from = selection
        guard from != target else { return }
        // 去「全部」＝再点一次选中的那颗；去别的就点那一颗。
        guard let chip = target ?? from, let onSelect else { return }
        let recorder = HomeSwitchFrameRecorder(window: script.window)
        plog("🧪 HomeSwitch begin n=\(number) from=\(Self.name(from)) to=\(Self.name(target))")
        recorder.start()
        onSelect(chip)
        try? await Task.sleep(for: .seconds(script.interval))
        let result = recorder.finish()
        guard !Task.isCancelled else {
            plog("🧪 HomeSwitch n=\(number) cancelled (the filter bar went away)")
            return
        }
        plog("🧪 HomeSwitch n=\(number) from=\(Self.name(from)) to=\(Self.name(target)) now=\(Self.name(selection)) "
            + result.summary)
    }
}

/// 一次切换的帧与主线程统计：从点下去那一刻起记每一帧和上一帧隔了多久，按「换场」（前 `window` 秒）与「之后」分两段。
@MainActor
private final class HomeSwitchFrameRecorder: NSObject {
    struct Segment {
        var frames = 0
        var worst: CFTimeInterval = 0
        /// 少刷新的次数：一帧隔了 n 个刷新周期就记 n-1。
        var missed = 0
        /// 出现掉帧（间隔超过 1.5 个刷新周期）的次数。
        var hitches = 0
        var cpu: Double = 0
        var mainMax: CFTimeInterval = 0
        /// 这一段里建了几格书架上的书、几张「在听」的书卡（见 `SpokenWordShelfDiagnostics`）。
        var books = 0
        var cards = 0
    }

    struct Result {
        var first: CFTimeInterval
        var segments: [Segment]
        var window: Double

        private static func ms(_ seconds: CFTimeInterval) -> Int { Int((seconds * 1000).rounded()) }

        var summary: String {
            let parts = segments.enumerated().map { index, segment in
                let label = index == 0 ? "switch" : "after"
                return "\(label)[frames=\(segment.frames) worst=\(Self.ms(segment.worst))ms missed=\(segment.missed) "
                    + "hitches=\(segment.hitches) cpu=\(Int(segment.cpu.rounded()))ms mainMax=\(Self.ms(segment.mainMax))ms "
                    + "books=\(segment.books) cards=\(segment.cards)]"
            }
            return "first=\(Self.ms(first))ms " + parts.joined(separator: " ")
        }
    }

    private let window: Double
    private var link: CADisplayLink?
    private var tappedAt: CFTimeInterval = 0
    private var lastFrame: CFTimeInterval = 0
    private var first: CFTimeInterval?
    private var segments = [Segment(), Segment()]
    private var cpuMarks: [UInt64] = []
    private let pinger = MainQueueLatencyPinger()

    init(window: Double) {
        self.window = window
    }

    private static func threadCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

    func start() {
        tappedAt = CACurrentMediaTime()
        lastFrame = tappedAt
        cpuMarks = [Self.threadCPU()]
        pinger.start(origin: tappedAt, split: window)
        SpokenWordShelfDiagnostics.didBuildCell = { [weak self] _ in self?.countBuild(\.books) }
        SpokenWordShelfDiagnostics.didBuildContinueCard = { [weak self] _ in self?.countBuild(\.cards) }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        if first == nil { first = CACurrentMediaTime() - tappedAt }
        let now = link.timestamp
        let gap = now - lastFrame
        lastFrame = now
        let index = now - tappedAt < window ? 0 : 1
        if index == 1, cpuMarks.count == 1 { cpuMarks.append(Self.threadCPU()) }
        let period = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
        segments[index].frames += 1
        segments[index].worst = max(segments[index].worst, gap)
        if gap > period * 1.5 {
            segments[index].hitches += 1
            segments[index].missed += max(1, Int((gap / period).rounded()) - 1)
        }
    }

    private func countBuild(_ counter: WritableKeyPath<Segment, Int>) {
        segments[CACurrentMediaTime() - tappedAt < window ? 0 : 1][keyPath: counter] += 1
    }

    func finish() -> Result {
        SpokenWordShelfDiagnostics.didBuildCell = nil
        SpokenWordShelfDiagnostics.didBuildContinueCard = nil
        link?.invalidate()
        link = nil
        let end = Self.threadCPU()
        if cpuMarks.count == 1 { cpuMarks.append(end) }
        segments[0].cpu = Double(cpuMarks[1] &- cpuMarks[0]) / 1_000_000
        segments[1].cpu = Double(end &- cpuMarks[1]) / 1_000_000
        let latency = pinger.stop()
        segments[0].mainMax = latency.0
        segments[1].mainMax = latency.1
        return Result(first: first ?? 0, segments: segments, window: window)
    }
}

/// 每 4 毫秒往主队列投一个空任务（上一个还没被执行就不再投），记最久隔了多久才被执行：主线程最长连续占用。
private final class MainQueueLatencyPinger: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.primuse.debug.homeSwitch.ping", qos: .userInteractive)
    // 以下只在 `queue` 上读写。
    private var timer: DispatchSourceTimer?
    private var sentAt: CFTimeInterval?
    private var origin: CFTimeInterval = 0
    private var split: CFTimeInterval = 1
    private var worst: (CFTimeInterval, CFTimeInterval) = (0, 0)

    func start(origin: CFTimeInterval, split: CFTimeInterval) {
        queue.sync {
            self.origin = origin
            self.split = split
            worst = (0, 0)
            sentAt = nil
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.ping() }
            timer.resume()
            self.timer = timer
        }
    }

    private func ping() {
        guard sentAt == nil else { return }
        let sent = CACurrentMediaTime()
        sentAt = sent
        DispatchQueue.main.async { [weak self] in
            let ran = CACurrentMediaTime()
            guard let self else { return }
            self.queue.async { self.record(sent: sent, ran: ran) }
        }
    }

    private func record(sent: CFTimeInterval, ran: CFTimeInterval) {
        guard sentAt == sent else { return }
        sentAt = nil
        let latency = ran - sent
        if sent - origin < split {
            worst.0 = max(worst.0, latency)
        } else {
            worst.1 = max(worst.1, latency)
        }
    }

    func stop() -> (CFTimeInterval, CFTimeInterval) {
        queue.sync {
            timer?.cancel()
            timer = nil
            sentAt = nil
            return worst
        }
    }
}
#endif
