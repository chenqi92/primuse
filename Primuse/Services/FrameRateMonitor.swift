#if os(iOS)
import PrimuseKit
import SwiftUI
import UIKit

/// 帧率浮层（设置 › 诊断信息 › 帧率浮层）背后的测量，数的是屏幕上哪几次刷新没有新画面、是哪一侧耽误的：
///
/// - 主线程：系统自己的界面更新（`UIUpdateLink`，iOS 18）每一帧都给出「交给渲染服务的截止时间」，过了截止时间才交完，
///   这一帧就晚一次或几次刷新上屏；主线程被占住时干脆没有更新。
/// - 渲染：系统合成画面那一侧没赶上的刷新，由上屏探针量（`FrameRateGlassProbe`），主线程上一点也看不出来。
///
/// 显示链接请屏幕保持最高刷新率，每秒四次汇总给浮层画，每 10 秒往日志里写一行汇总，一帧在屏幕上停了 100ms 以上当场记一行。
@MainActor @Observable
final class FrameRateMonitor {
    private(set) var snapshot = FrameRateSnapshot.empty
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var updateLink: UIUpdateLink?
    @ObservationIgnored private var target: FrameRateLinkTarget?
    @ObservationIgnored private(set) var probe: FrameRateGlassProbe?
    @ObservationIgnored private var ledger = FrameDeliveryLedger(span: 10)
    @ObservationIgnored private var cadence = UIUpdateCadence()
    @ObservationIgnored private var pendingUpdate: (presentation: Double, deadline: Double)?
    @ObservationIgnored private var tabSwitch: TabSwitch?
    @ObservationIgnored private var interval: Double = 0
    @ObservationIgnored private var startedAt: CFTimeInterval = 0
    @ObservationIgnored private var updatesSeen = 0
    @ObservationIgnored private var usesDisplayLinkGaps = false
    @ObservationIgnored private var lastTimestamp: CFTimeInterval?
    @ObservationIgnored private var renderMeasured = false
    @ObservationIgnored private var lastPublish: CFTimeInterval = 0
    @ObservationIgnored private var lastLog: CFTimeInterval = 0
    @ObservationIgnored private var hitchLogWindowStart: CFTimeInterval = 0
    @ObservationIgnored private var hitchLinesInWindow = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    #if DEBUG
    @ObservationIgnored var debugDisplayLinkGaps = FrameDeliveryLedger(span: 10)
    #endif

    init() {}
}

struct FrameRateSnapshot: Equatable {
    var framesPerSecond: Double
    var refreshRate: Int
    var expectedInterval: Double
    var worstMilliseconds: Double
    var mainThreadMissed: Int
    var renderMissed: Int?
    var recent: [FrameDeliveryLedger.Event]
    var recentEnd: Double

    static let empty = FrameRateSnapshot(
        framesPerSecond: 0, refreshRate: 0, expectedInterval: 1.0 / 60, worstMilliseconds: 0,
        mainThreadMissed: 0, renderMissed: nil, recent: [], recentEnd: 0
    )
}

extension FrameRateMonitor {
    private struct TabSwitch {
        let start: CFTimeInterval
        let prepared: CFTimeInterval
        let destination: Int
    }

    /// 从选择回调到下一次 CA 提交。系统横滑可能在回调前已换好控制器，不能等待它再换一次。
    func measureTabSwitch(destination: Int, started: CFTimeInterval) {
        guard isRunning, !usesDisplayLinkGaps else { return }
        tabSwitch = TabSwitch(start: started, prepared: CACurrentMediaTime(), destination: destination)
    }

    private func tabCommitted(at time: CFTimeInterval) {
        guard let change = tabSwitch else { return }
        tabSwitch = nil
        guard time - change.start < UIUpdateCadence.longestGap else { return }
        plog(String(format: "🎞️ tab switch to %d prepare %.1fms commit %.1fms",
                    change.destination, (change.prepared - change.start) * 1000, (time - change.start) * 1000))
    }

    static let shared = FrameRateMonitor()
    /// 设置里的开关（按设备存，不同步）。
    static let enabledKey = "primuse.diagnostics.frameRateHUD"
    /// 帧时间图画多久的帧（秒）。
    static let graphSpan: Double = 2
    private static let publishInterval: CFTimeInterval = 0.25
    private static let logInterval: CFTimeInterval = 10
    private static let longHitch: CFTimeInterval = 0.1
    private static let maximumHitchLines = 20

    var isRunning: Bool { link != nil }

    func setRunning(_ running: Bool) {
        running ? start() : stop()
    }

    private func start() {
        guard link == nil else { return }
        let maximum = Self.maximumFramesPerSecond
        let range = CAFrameRateRange(minimum: Float(min(60, maximum)), maximum: Float(maximum), preferred: Float(maximum))
        let target = FrameRateLinkTarget(monitor: self)
        let activeAtStart = UIApplication.shared.applicationState == .active
        let link = CADisplayLink(target: target, selector: #selector(FrameRateLinkTarget.tick(_:)))
        link.preferredFrameRateRange = range
        link.isPaused = !activeAtStart
        link.add(to: .main, forMode: .common)
        self.link = link
        self.target = target
        if let scene = Self.activeScene {
            // 只旁听，不设 `requiresContinuousUpdates`（实测在 iOS 27.0 模拟器上会断在 UIKit 里）。
            let updates = UIUpdateLink(windowScene: scene)
            updates.addAction(to: .beforeEventDispatch) { [weak self] _, info in
                MainActor.assumeIsolated { self?.updateBegan(info) }
            }
            updates.addAction(to: .afterCATransactionCommit) { [weak self] _, info in
                MainActor.assumeIsolated { self?.updateCommitted(info) }
            }
            updates.isEnabled = activeAtStart
            updateLink = updates
        }
        usesDisplayLinkGaps = updateLink == nil
        updatesSeen = 0
        probe = FrameRateGlassProbe(screenMaximum: maximum, initiallyPaused: !activeAtStart)
        startedAt = CACurrentMediaTime()
        restartMeasuring()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspendForInactiveScene() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspendForInactiveScene() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeForActiveScene() }
            },
        ]
        plog("🎞️ frame-rate HUD on, display up to \(maximum)Hz, UI update deadlines \(updateLink == nil ? "unavailable" : "on"), on-glass probe \(probe == nil ? "unavailable" : "on")")
    }

    private func stop() {
        guard let link else { return }
        link.invalidate()
        self.link = nil
        updateLink?.isEnabled = false
        updateLink = nil
        target = nil
        probe?.stop()
        probe?.view.removeFromSuperview()
        probe = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        snapshot = .empty
        plog("🎞️ frame-rate HUD off")
    }

    func suspendForInactiveScene() {
        link?.isPaused = true
        updateLink?.isEnabled = false
        probe?.setPaused(true)
    }

    func resumeForActiveScene() {
        guard link != nil else { return }
        probe?.setPaused(false)
        link?.isPaused = false
        updateLink?.isEnabled = true
        restartMeasuring()
    }

    var isSamplingPausedForTesting: Bool {
        let mainPaused = link?.isPaused ?? true
        let updatePaused = !(updateLink?.isEnabled ?? false)
        let probePaused = probe?.isDisplayLinkPausedForTesting ?? true
        return mainPaused && updatePaused && probePaused
    }

    private func restartMeasuring() {
        #if DEBUG
        debugDisplayLinkGaps.reset(at: CACurrentMediaTime())
        #endif
        ledger.reset(at: CACurrentMediaTime())
        cadence.reset()
        tabSwitch = nil
        pendingUpdate = nil
        lastTimestamp = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        let now = link.timestamp
        interval = max(link.targetTimestamp - link.timestamp, 1.0 / 240)
        guard UIApplication.shared.applicationState == .active else { return }
        if !usesDisplayLinkGaps, updatesSeen == 0, now - startedAt > 1 {
            usesDisplayLinkGaps = true
            plog("🎞️ frame-rate HUD: no UI update deadlines reported, counting display-link gaps only")
        }
        let gap = lastTimestamp.map { now - $0 } ?? 0
        if gap > 0, gap < UIUpdateCadence.longestGap {
            let event = FrameDeliveryLedger.Event(
                time: now,
                missed: max(0, Int((gap / interval).rounded()) - 1),
                interval: interval,
                cause: .mainThread
            )
            if usesDisplayLinkGaps { record(event) }
            #if DEBUG
            debugDisplayLinkGaps.record(event)
            #endif
        }
        if let probe {
            let drained = probe.drain()
            renderMeasured = drained.reported > 0
            for event in drained.events { record(event) }
        }
        let clock = CACurrentMediaTime()
        if clock - lastPublish >= Self.publishInterval {
            lastPublish = clock
            publish(now: clock)
        }
        if clock - lastLog >= Self.logInterval {
            lastLog = clock
            logSummary(now: clock)
        }
    }

    private func updateBegan(_ info: UIUpdateInfo) {
        pendingUpdate = (info.estimatedPresentationTime, info.completionDeadlineTime)
    }

    private func updateCommitted(_ info: UIUpdateInfo) {
        _ = info
        let committed = CACurrentMediaTime()
        guard let pending = pendingUpdate, interval > 0 else { return }
        pendingUpdate = nil
        updatesSeen += 1
        guard !usesDisplayLinkGaps, UIApplication.shared.applicationState == .active else { return }
        if tabSwitch != nil { tabCommitted(at: committed) }
        let previous = cadence.lastShown
        let missed = cadence.record(
            presentation: pending.presentation,
            deadline: pending.deadline,
            committed: committed,
            interval: interval
        )
        // 和 Metal 探针按同一上屏时刻对齐。同一次刷新前补交的更新不能再算一帧。
        guard let shown = cadence.lastShown, shown != previous else { return }
        record(.init(time: shown, missed: missed, interval: interval, cause: .mainThread))
    }

    private func record(_ event: FrameDeliveryLedger.Event) {
        ledger.record(event)
        if event.duration >= Self.longHitch { logHitch(event) }
    }

    private func publish(now: CFTimeInterval) {
        let second = ledger.summary(over: 1, now: now)
        let tenSeconds = ledger.summary(over: Self.logInterval, now: now)
        snapshot = FrameRateSnapshot(
            framesPerSecond: second.framesPerSecond,
            refreshRate: second.refreshRate,
            expectedInterval: interval,
            worstMilliseconds: second.worstFrame * 1000,
            mainThreadMissed: tenSeconds.mainThreadMissed,
            renderMissed: renderMeasured ? tenSeconds.renderMissed : nil,
            recent: ledger.recent(over: Self.graphSpan, now: now),
            recentEnd: now
        )
    }

    private func logSummary(now: CFTimeInterval) {
        let summary = ledger.summary(over: Self.logInterval, now: now)
        guard summary.refreshRate > 0 else { return }
        plog(String(
            format: "🎞️ fps %.0f/%dHz worst %.0fms missed main %d render %@ hitch %.1fms/s tab %@",
            summary.framesPerSecond, summary.refreshRate, summary.worstFrame * 1000, summary.mainThreadMissed,
            renderMeasured ? "\(summary.renderMissed)" : "n/a", summary.hitchMillisecondsPerSecond, Self.currentTab
        ))
        #if DEBUG
        let old = debugDisplayLinkGaps.summary(over: Self.logInterval, now: now)
        plog(String(format: "🎞️ debug display-link gaps alone: missed %d worst %.0fms", old.mainThreadMissed, old.worstFrame * 1000))
        if let probe { plog("🎞️ debug glass \(probe.debugTakeStats())") }
        #endif
    }

    private func logHitch(_ event: FrameDeliveryLedger.Event) {
        if event.time - hitchLogWindowStart >= Self.logInterval {
            hitchLogWindowStart = event.time
            hitchLinesInWindow = 0
        }
        guard hitchLinesInWindow < Self.maximumHitchLines else { return }
        hitchLinesInWindow += 1
        plog(String(
            format: "🎞️ hitch %.0fms %@ tab %@",
            event.duration * 1000,
            event.cause == .render ? "render" : "main",
            Self.currentTab
        ))
    }

    private static var currentTab: String {
        switch AppTabSelection.latest?.pending?.destination ?? UserDefaults.standard.integer(forKey: AppTabSelection.key) {
        case 1: "library"
        case 2: "search"
        case 3: "settings"
        default: "home"
        }
    }

    private static var maximumFramesPerSecond: Int {
        let screens = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
            .map(\.screen)
        return screens.map(\.maximumFramesPerSecond).max() ?? 60
    }

    static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        return scenes.first { $0.activationState == .foregroundActive && $0.keyWindow != nil }
            ?? scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first
    }
}

@MainActor
private final class FrameRateLinkTarget: NSObject {
    weak var monitor: FrameRateMonitor?

    init(monitor: FrameRateMonitor) {
        self.monitor = monitor
    }

    @objc func tick(_ link: CADisplayLink) {
        monitor?.tick(link)
    }
}
#elseif os(macOS)
import AppKit
import QuartzCore

/// macOS 诊断用轻量帧间隔监控：仅在传入 `-primuse.diagnostics.hitchLog YES` 时挂载，平时完全休眠零开销。
@MainActor
final class MacHitchLogMonitor: NSObject {
    static let shared = MacHitchLogMonitor()
    private var link: CADisplayLink?
    private var startedAt: CFTimeInterval = 0
    private var windowStart: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var frames = 0
    private var hitches = 0
    private var longest: CFTimeInterval = 0
    private var observers: [NSObjectProtocol] = []

    func startIfRequested() {
        guard link == nil, UserDefaults.standard.bool(forKey: "primuse.diagnostics.hitchLog") else { return }
        installObserversIfNeeded()
        attachDisplayLink(retries: 8)
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let pauseNames: [Notification.Name] = [NSApplication.didResignActiveNotification, NSApplication.didHideNotification]
        let resumeNames: [Notification.Name] = [NSApplication.didBecomeActiveNotification, NSApplication.didUnhideNotification]
        observers = pauseNames.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MacHitchLogMonitor.shared.setPaused(true) }
            }
        } + resumeNames.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MacHitchLogMonitor.shared.setPaused(false) }
            }
        }
    }

    private func setPaused(_ paused: Bool) {
        link?.isPaused = paused
        let now = CACurrentMediaTime()
        last = now
        windowStart = now
        frames = 0
        hitches = 0
        longest = 0
    }

    private func attachDisplayLink(retries: Int) {
        guard link == nil else { return }
        let screen = NSApplication.shared.windows.first?.screen ?? NSScreen.main ?? NSScreen.screens.first
        if let dl = screen?.displayLink(target: self, selector: #selector(tick(_:))) {
            dl.isPaused = !NSApplication.shared.isActive
            dl.add(to: .main, forMode: .common)
            link = dl
            let now = CACurrentMediaTime()
            startedAt = now
            windowStart = now
            last = now
            plog("🎞️ PrimuseMac hitch monitor enabled (\(screen?.maximumFramesPerSecond ?? 60)Hz)")
        } else if retries > 0 {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                self.attachDisplayLink(retries: retries - 1)
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        guard NSApplication.shared.isActive || !NSApplication.shared.windows.isEmpty else {
            last = now
            windowStart = now
            frames = 0
            hitches = 0
            longest = 0
            return
        }
        let expected = max(link.targetTimestamp - link.timestamp, 1.0 / 120)
        let gap = now - last
        last = now
        if now - startedAt > 1.0, gap <= 5.0 {
            if gap > expected * 1.5 { hitches += 1 }
            longest = max(longest, gap)
            if gap >= 0.050 {
                plog(String(format: "🎞️ hitch %.0fms expected=%.1fms", gap * 1_000, expected * 1_000))
            }
        }
        frames += 1
        let elapsed = now - windowStart
        guard elapsed >= 5.0 else { return }
        let fps = Double(frames) / elapsed
        plog(String(format: "🎞️ fps %.1f frames=%d hitches=%d maxGap=%.0fms", fps, frames, hitches, longest * 1_000))
        windowStart = now
        frames = 0
        hitches = 0
        longest = 0
    }
}
#endif
