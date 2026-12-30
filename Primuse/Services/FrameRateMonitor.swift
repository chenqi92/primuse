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
/// 页面有界面更新时唤醒显示链接与上屏探针测量，连续静止后自动休眠两个 120Hz 时钟让 ProMotion 降频省电；
/// 同时低频采样本进程总 CPU（含后台工作线程）与系统热状态，消除后台满载发热时的浮层盲区。
@MainActor @Observable
final class FrameRateMonitor {
    private(set) var snapshot = FrameRateSnapshot.empty
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var updateLink: UIUpdateLink?
    @ObservationIgnored private var target: FrameRateLinkTarget?
    @ObservationIgnored private(set) var probe: FrameRateGlassProbe?
    @ObservationIgnored private var ledger = FrameDeliveryLedger(span: 10)
    @ObservationIgnored private var cadence = UIUpdateCadence()
    @ObservationIgnored private var activityGate = FrameRateActivityGate()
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
    @ObservationIgnored private var cpuTimer: DispatchSourceTimer?
    @ObservationIgnored private var idleWorkItem: DispatchWorkItem?
    @ObservationIgnored private var probeLeaseWorkItem: DispatchWorkItem?
    @ObservationIgnored private let waitClock = FrameRunLoopWaitClock()
    @ObservationIgnored private var trackingObserver: CFRunLoopObserver?
    @ObservationIgnored private var isTrackingScroll = false
    @ObservationIgnored private var isProbeLeased = false
    @ObservationIgnored private var lastNonScrollProbeLeaseAt: CFTimeInterval = -Double.infinity
    @ObservationIgnored private var lastCPUSample: (uptime: TimeInterval, cpuSeconds: TimeInterval)?
    @ObservationIgnored private var latestCPUPercent = 0
    @ObservationIgnored private var latestThermalLevel = 0
    @ObservationIgnored private var isSceneSuspended = false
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
    var isIdle: Bool = false
    var processCPUPercent: Int = 0
    var thermalLevel: Int = 0

    static let empty = FrameRateSnapshot(
        framesPerSecond: 0, refreshRate: 0, expectedInterval: 1.0 / 60, worstMilliseconds: 0,
        mainThreadMissed: 0, renderMissed: nil, recent: [], recentEnd: 0,
        isIdle: false, processCPUPercent: 0, thermalLevel: 0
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
        if !isSceneSuspended {
            let wasIdle = activityGate.isIdlePaused
            activityGate.wake(at: started)
            if wasIdle {
                cadence.reset()
                lastTimestamp = nil
                lastPublish = started - Self.publishInterval
            }
            leaseProbe(duration: Self.nonScrollProbeLeaseDuration, now: started, bypassCooldown: true)
            scheduleIdleCheck()
        }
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
    private static let nonScrollProbeLeaseDuration: CFTimeInterval = 0.55
    private static let scrollExitProbeTailDuration: CFTimeInterval = 0.25
    private static let nonScrollProbeCooldown: CFTimeInterval = 4.0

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
        isSceneSuspended = !activeAtStart
        let link = CADisplayLink(target: target, selector: #selector(FrameRateLinkTarget.tick(_:)))
        link.preferredFrameRateRange = range
        link.isPaused = !activeAtStart
        link.add(to: .main, forMode: .common)
        self.link = link
        self.target = target
        if let scene = Self.activeScene {
            // 只旁听，不设 `requiresContinuousUpdates`。同时停掉主线程自己的 CADisplayLink：
            // 否则在 iOS 18+ 的 UpdateCycle 下，常驻 CADisplayLink 会反过来触发每帧空转的 UIUpdateLink 回调并锁死 120Hz。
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
        link.isPaused = !activeAtStart || !usesDisplayLinkGaps
        updatesSeen = 0
        interval = 1.0 / Double(max(maximum, 60))
        // 在 iOS 18+ 的 UpdateCycle 下，任何未暂停的 CADisplayLink（包括独立线程上的 FrameRateGlassProbe）
        // 都会驱动系统每帧触发 UIUpdateLink 回调并锁死 120Hz；因此 UIUpdateLink 可用时探针采用短租期按需采样，
        // 租期结束后立即暂停探针交回纯被动监听，使静止页面可自然回落至低频休眠。
        probe = FrameRateGlassProbe(screenMaximum: maximum, initiallyPaused: !activeAtStart)
        isProbeLeased = activeAtStart
        lastNonScrollProbeLeaseAt = -Double.infinity
        installScrollTrackingObserverIfNeeded()
        if !usesDisplayLinkGaps { waitClock.start() }
        startedAt = CACurrentMediaTime()
        lastCPUSample = Self.readProcessCPU()
        latestCPUPercent = 0
        latestThermalLevel = Self.currentThermalLevel()
        restartMeasuring()
        if activeAtStart {
            startCPUTimer()
            if !usesDisplayLinkGaps {
                leaseProbe(duration: Self.nonScrollProbeLeaseDuration, now: startedAt, bypassCooldown: true)
            }
        }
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
        cancelIdleCheck()
        cancelProbeLease()
        removeScrollTrackingObserver()
        waitClock.stop()
        stopCPUTimer()
        link.invalidate()
        self.link = nil
        updateLink?.isEnabled = false
        updateLink = nil
        target = nil
        isProbeLeased = false
        isTrackingScroll = false
        probe?.stop()
        probe?.view.removeFromSuperview()
        probe = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        snapshot = .empty
        plog("🎞️ frame-rate HUD off")
    }

    func suspendForInactiveScene() {
        isSceneSuspended = true
        isTrackingScroll = false
        cancelIdleCheck()
        cancelProbeLease()
        stopCPUTimer()
        link?.isPaused = true
        updateLink?.isEnabled = false
        isProbeLeased = false
        probe?.setPaused(true)
    }

    func resumeForActiveScene() {
        guard link != nil else { return }
        isSceneSuspended = false
        isTrackingScroll = RunLoop.main.currentMode == .tracking
        lastCPUSample = Self.readProcessCPU()
        latestThermalLevel = Self.currentThermalLevel()
        isProbeLeased = true
        probe?.setPaused(false)
        link?.isPaused = !usesDisplayLinkGaps
        updateLink?.isEnabled = true
        restartMeasuring()
        startCPUTimer()
        if !usesDisplayLinkGaps {
            let now = CACurrentMediaTime()
            if isTrackingScroll {
                scheduleIdleCheck()
            } else {
                leaseProbe(duration: Self.nonScrollProbeLeaseDuration, now: now, bypassCooldown: true)
            }
        }
    }

    var isSamplingPausedForTesting: Bool {
        let mainPaused = link?.isPaused ?? true
        let updatePaused = !(updateLink?.isEnabled ?? false)
        let probePaused = probe?.isDisplayLinkPausedForTesting ?? true
        return mainPaused && updatePaused && probePaused
    }

    private func restartMeasuring() {
        let now = CACurrentMediaTime()
        #if DEBUG
        debugDisplayLinkGaps.reset(at: now)
        #endif
        ledger.reset(at: now)
        cadence.reset()
        activityGate.wake(at: now)
        tabSwitch = nil
        pendingUpdate = nil
        lastTimestamp = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        let now = link.timestamp
        interval = max(link.targetTimestamp - link.timestamp, 1.0 / 240)
        guard UIApplication.shared.applicationState == .active else { return }
        if !usesDisplayLinkGaps, updatesSeen == 0, now - startedAt > 1.2 {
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
        if !usesDisplayLinkGaps, updatesSeen > 0, activityGate.shouldEnterIdle(at: clock) {
            enterIdlePause(now: clock)
            return
        }
        if clock - lastPublish >= Self.publishInterval {
            lastPublish = clock
            sampleProcessHealth(minimumElapsed: 0.45)
            publish(now: clock, isIdle: false)
        }
        if clock - lastLog >= Self.logInterval {
            lastLog = clock
            logSummary(now: clock)
        }
    }

    private func enterIdlePause(now: CFTimeInterval) {
        cancelIdleCheck()
        cancelProbeLease()
        link?.isPaused = true
        isProbeLeased = false
        probe?.setPaused(true)
        cadence.reset()
        lastTimestamp = nil
        sampleProcessHealth(minimumElapsed: 0.2)
        publish(now: now, isIdle: true)
    }

    private func installScrollTrackingObserverIfNeeded() {
        guard trackingObserver == nil else { return }
        let activities = CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, activities, true, 0
        ) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                if activity.contains(.entry) {
                    self.handleScrollTrackingChanged(true)
                } else if activity.contains(.exit) {
                    self.handleScrollTrackingChanged(false)
                }
            }
        }
        CFRunLoopAddObserver(
            CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.tracking.rawValue as CFString)
        )
        trackingObserver = observer
    }

    private func removeScrollTrackingObserver() {
        if let observer = trackingObserver {
            CFRunLoopRemoveObserver(
                CFRunLoopGetMain(), observer, CFRunLoopMode(RunLoop.Mode.tracking.rawValue as CFString)
            )
            trackingObserver = nil
        }
    }

    private func handleScrollTrackingChanged(_ tracking: Bool) {
        isTrackingScroll = tracking
        guard isRunning, !isSceneSuspended, !usesDisplayLinkGaps,
              UIApplication.shared.applicationState == .active else { return }
        let now = CACurrentMediaTime()
        if tracking {
            let wasIdle = activityGate.isIdlePaused
            activityGate.wake(at: now)
            if wasIdle {
                cadence.reset()
                lastTimestamp = nil
                lastPublish = now - Self.publishInterval
            }
            cancelProbeLease()
            if !isProbeLeased {
                isProbeLeased = true
                probe?.setPaused(false)
            }
            scheduleIdleCheck()
        } else {
            activityGate.wake(at: now)
            if isProbeLeased {
                scheduleProbeLeaseExpiry(after: Self.scrollExitProbeTailDuration)
            }
            scheduleIdleCheck()
        }
    }

    private func leaseProbe(duration: CFTimeInterval, now: CFTimeInterval, bypassCooldown: Bool) {
        guard !isSceneSuspended, !usesDisplayLinkGaps else { return }
        if !isTrackingScroll, !bypassCooldown,
           now - lastNonScrollProbeLeaseAt < Self.nonScrollProbeCooldown {
            return
        }
        if !isTrackingScroll {
            lastNonScrollProbeLeaseAt = now
        }
        activityGate.wake(at: now + duration)
        if !isProbeLeased {
            isProbeLeased = true
            probe?.setPaused(false)
        }
        if !isTrackingScroll {
            scheduleProbeLeaseExpiry(after: duration)
        }
    }

    private var currentBaseInterval: Double {
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return max(interval, 1.0 / 60.0)
        }
        return interval
    }

    private func scheduleProbeLeaseExpiry(after duration: CFTimeInterval) {
        probeLeaseWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isSceneSuspended, !self.usesDisplayLinkGaps else { return }
                self.probeLeaseWorkItem = nil
                guard !self.isTrackingScroll else { return }
                if self.isProbeLeased {
                    self.isProbeLeased = false
                    self.probe?.setPaused(true)
                    self.cadence.releaseExternalRateDriver()
                    #if DEBUG
                    FrameHitchUpdateObserver.shared.releaseExternalRateDriver()
                    #endif
                }
                self.scheduleIdleCheck()
            }
        }
        probeLeaseWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    private func cancelProbeLease() {
        probeLeaseWorkItem?.cancel()
        probeLeaseWorkItem = nil
    }

    private func scheduleIdleCheck() {
        idleWorkItem?.cancel()
        let delay = activityGate.idleTimeout + 0.02
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isSceneSuspended, !self.usesDisplayLinkGaps else { return }
                if self.isTrackingScroll {
                    self.activityGate.wake(at: CACurrentMediaTime())
                    self.scheduleIdleCheck()
                    return
                }
                let now = CACurrentMediaTime()
                if self.activityGate.shouldEnterIdle(at: now) {
                    self.enterIdlePause(now: now)
                } else if !self.activityGate.isIdlePaused {
                    self.scheduleIdleCheck()
                }
            }
        }
        idleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelIdleCheck() {
        idleWorkItem?.cancel()
        idleWorkItem = nil
    }

    private func drainProbeEvents() {
        guard let probe else { return }
        let drained = probe.drain()
        if drained.reported > 0 { renderMeasured = true }
        for event in drained.events { record(event) }
    }

    private func updateBegan(_ info: UIUpdateInfo) {
        waitClock.beginUpdate()
        pendingUpdate = (info.estimatedPresentationTime, info.completionDeadlineTime)
    }

    private func updateCommitted(_ info: UIUpdateInfo) {
        _ = info
        let committed = CACurrentMediaTime()
        guard let pending = pendingUpdate, interval > 0 else { return }
        pendingUpdate = nil
        updatesSeen += 1
        guard !usesDisplayLinkGaps, UIApplication.shared.applicationState == .active else { return }
        if isTrackingScroll {
            activityGate.wake(at: committed)
        }
        // FrameRateGlassProbe 处于非滚动短租期时，其 120Hz CADisplayLink 会连带触发系统空转的 UIUpdateLink；
        // 这段短租期内不把空转回调算作外部续期，让租约在 0.8s 到期后恢复纯被动监听以检验页面是否真正仍在动画。
        let syntheticProbeTick = isProbeLeased && !isTrackingScroll && tabSwitch == nil
        let forcedActive = isTrackingScroll || tabSwitch != nil
        let decision: (isOwnCommit: Bool, shouldWakeSampling: Bool)
        if syntheticProbeTick {
            decision = (isOwnCommit: false, shouldWakeSampling: false)
        } else {
            decision = activityGate.recordCommit(at: committed, forcedActive: forcedActive)
        }

        let baseInterval = currentBaseInterval
        if activityGate.isIdlePaused {
            if !decision.isOwnCommit, committed > pending.deadline + baseInterval * 0.5 {
                let lateMissed = max(0, Int(((committed - pending.deadline) / baseInterval).rounded(.up)))
                if lateMissed > 0 {
                    record(.init(
                        time: pending.presentation + Double(lateMissed) * baseInterval,
                        missed: lateMissed,
                        interval: baseInterval,
                        cause: .mainThread
                    ))
                    sampleProcessHealth(minimumElapsed: 0.2)
                    publish(now: committed, isIdle: true)
                }
            }
            return
        }

        if decision.shouldWakeSampling, !isSceneSuspended {
            cadence.reset()
            lastTimestamp = nil
            leaseProbe(duration: Self.nonScrollProbeLeaseDuration, now: committed, bypassCooldown: false)
            lastPublish = committed - Self.publishInterval
        }
        if !decision.isOwnCommit, !syntheticProbeTick {
            scheduleIdleCheck()
        }
        drainProbeEvents()
        if tabSwitch != nil { tabCommitted(at: committed) }
        let previous = cadence.lastShown
        let missed = cadence.recordUpdate(
            presentation: pending.presentation,
            deadline: pending.deadline,
            committed: committed,
            interval: baseInterval,
            runLoopWait: waitClock.waitBeforeUpdate,
            continuouslyDriven: forcedActive || isProbeLeased
        )
        // 和 Metal 探针按同一上屏时刻对齐。同一次刷新前补交的更新不能再算一帧。
        if let shown = cadence.lastShown, shown != previous {
            let effective = cadence.effectiveInterval ?? baseInterval
            record(.init(time: shown, missed: missed, interval: effective, cause: .mainThread))
        }
        if committed - lastPublish >= Self.publishInterval {
            lastPublish = committed
            sampleProcessHealth(minimumElapsed: 0.45)
            publish(now: committed, isIdle: false)
        }
        if committed - lastLog >= Self.logInterval {
            lastLog = committed
            logSummary(now: committed)
        }
    }

    private func record(_ event: FrameDeliveryLedger.Event) {
        ledger.record(event)
        if event.duration >= Self.longHitch { logHitch(event) }
    }

    private func publish(now: CFTimeInterval, isIdle: Bool) {
        let second = ledger.summary(over: 1, now: now)
        let tenSeconds = ledger.summary(over: Self.logInterval, now: now)
        let refreshRate = second.refreshRate > 0 ? second.refreshRate : snapshot.refreshRate
        let expected = refreshRate > 0 ? 1.0 / Double(refreshRate) : currentBaseInterval
        let next = FrameRateSnapshot(
            framesPerSecond: isIdle ? 0 : second.framesPerSecond,
            refreshRate: refreshRate,
            expectedInterval: expected,
            worstMilliseconds: second.worstFrame * 1000,
            mainThreadMissed: tenSeconds.mainThreadMissed,
            renderMissed: renderMeasured ? tenSeconds.renderMissed : snapshot.renderMissed,
            recent: isIdle ? snapshot.recent : ledger.recent(over: Self.graphSpan, now: now),
            recentEnd: isIdle ? snapshot.recentEnd : now,
            isIdle: isIdle,
            processCPUPercent: latestCPUPercent,
            thermalLevel: latestThermalLevel
        )
        guard next != snapshot else { return }
        activityGate.markOwnPublish(at: now)
        snapshot = next
    }

    private func startCPUTimer() {
        guard cpuTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.handleIdleCPUTimerTick() }
        }
        timer.resume()
        cpuTimer = timer
    }

    private func stopCPUTimer() {
        cpuTimer?.cancel()
        cpuTimer = nil
    }

    private func handleIdleCPUTimerTick() {
        guard !isSceneSuspended, UIApplication.shared.applicationState == .active else { return }
        sampleProcessHealth(minimumElapsed: 0.5)
        guard activityGate.isIdlePaused else { return }
        let now = CACurrentMediaTime()
        let second = ledger.summary(over: 1, now: now)
        let tenSeconds = ledger.summary(over: Self.logInterval, now: now)
        let nextMainMissed = tenSeconds.mainThreadMissed
        let nextRenderMissed = renderMeasured ? tenSeconds.renderMissed : snapshot.renderMissed
        let nextWorst = second.worstFrame * 1000
        let cpuChanged = abs(latestCPUPercent - snapshot.processCPUPercent) >= 2
            || (latestCPUPercent == 0 && snapshot.processCPUPercent > 0)
            || (latestCPUPercent >= 35 && latestCPUPercent != snapshot.processCPUPercent)
        let thermalChanged = latestThermalLevel != snapshot.thermalLevel
        let ledgerAgedOut = nextMainMissed != snapshot.mainThreadMissed
            || nextRenderMissed != snapshot.renderMissed
            || Int(nextWorst.rounded()) != Int(snapshot.worstMilliseconds.rounded())
        guard cpuChanged || thermalChanged || ledgerAgedOut else { return }
        var next = snapshot
        next.isIdle = true
        next.processCPUPercent = latestCPUPercent
        next.thermalLevel = latestThermalLevel
        next.mainThreadMissed = nextMainMissed
        next.renderMissed = nextRenderMissed
        next.worstMilliseconds = nextWorst
        if nextMainMissed == 0, (nextRenderMissed ?? 0) == 0, nextWorst == 0, !snapshot.recent.isEmpty {
            next.recent = []
        }
        activityGate.markOwnPublish(at: now)
        snapshot = next
    }

    private func sampleProcessHealth(minimumElapsed: TimeInterval) {
        latestThermalLevel = Self.currentThermalLevel()
        let current = Self.readProcessCPU()
        if let previous = lastCPUSample {
            let wall = current.uptime - previous.uptime
            guard wall >= minimumElapsed else { return }
            let pct = max(0, current.cpuSeconds - previous.cpuSeconds) / wall * 100
            latestCPUPercent = Int(pct.rounded())
        }
        lastCPUSample = current
    }

    private static func readProcessCPU() -> (uptime: TimeInterval, cpuSeconds: TimeInterval) {
        var usage = rusage()
        var cpuSeconds: TimeInterval = 0
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            cpuSeconds = Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        return (ProcessInfo.processInfo.systemUptime, cpuSeconds)
    }

    private static func currentThermalLevel() -> Int {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: 0
        case .fair: 1
        case .serious: 2
        case .critical: 3
        @unknown default: 0
        }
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
        case AppTabConfiguration.extraTabValue: "librarySection"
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

/// 只测主循环真正休眠的时间。同步 I/O、锁等待和事件处理不在休眠区间内。
@MainActor
private final class FrameRunLoopWaitClock {
    private var observer: CFRunLoopObserver?
    private var waitingSince: CFTimeInterval?
    private var accumulated: CFTimeInterval = 0
    private(set) var waitBeforeUpdate: CFTimeInterval = 0

    func start() {
        guard observer == nil else { return }
        let activities: CFRunLoopActivity = [.beforeWaiting, .afterWaiting]
        let token = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, Int.max) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                if activity == .beforeWaiting {
                    self.waitingSince = CACurrentMediaTime()
                } else if let start = self.waitingSince {
                    self.accumulated += CACurrentMediaTime() - start
                    self.waitingSince = nil
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), token, .commonModes)
        observer = token
    }

    func beginUpdate() {
        waitBeforeUpdate = accumulated
        accumulated = 0
    }

    func stop() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        waitingSince = nil
        accumulated = 0
        waitBeforeUpdate = 0
    }
}

#if DEBUG
/// iOS 诊断模式的被动掉帧观察器：只旁听 `UIUpdateLink`（不设 `requiresContinuousUpdates`，不挂常驻 60Hz `CADisplayLink`），
/// 避免静止页面空转唤醒主线程并把 `FrameRateMonitor` 拖入 60Hz 假丢帧。
@MainActor
final class FrameHitchUpdateObserver {
    static let shared = FrameHitchUpdateObserver()

    private var updateLink: UIUpdateLink?
    private let waitClock = FrameRunLoopWaitClock()
    private weak var attachedScene: UIWindowScene?
    private var pending: (presentation: Double, deadline: Double)?
    private var cadence = UIUpdateCadence()
    private var observers: [NSObjectProtocol] = []
    private var onHitch: ((CFTimeInterval, CFTimeInterval) -> Void)?

    func start(minimumGap: CFTimeInterval, onHitch: @escaping (CFTimeInterval, CFTimeInterval) -> Void) {
        self.onHitch = { gap, now in
            if gap >= minimumGap, gap < 5 { onHitch(gap, now) }
        }
        attachIfNeeded()
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.attachIfNeeded() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reset() }
            },
        ]
    }

    func releaseExternalRateDriver() {
        cadence.releaseExternalRateDriver()
    }

    private func reset() {
        pending = nil
        cadence.reset()
    }

    private func attachIfNeeded() {
        guard let scene = FrameRateMonitor.activeScene, attachedScene !== scene else { return }
        updateLink?.isEnabled = false
        waitClock.start()
        let updates = UIUpdateLink(windowScene: scene)
        updates.addAction(to: .beforeEventDispatch) { [weak self] _, info in
            MainActor.assumeIsolated {
                self?.waitClock.beginUpdate()
                self?.pending = (info.estimatedPresentationTime, info.completionDeadlineTime)
            }
        }
        updates.addAction(to: .afterCATransactionCommit) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.handleCommit() }
        }
        updates.isEnabled = true
        updateLink = updates
        attachedScene = scene
        cadence.reset()
    }

    private func handleCommit() {
        let committed = CACurrentMediaTime()
        guard let pending, UIApplication.shared.applicationState == .active else {
            self.pending = nil
            return
        }
        self.pending = nil
        let screenMax = max(attachedScene?.screen.maximumFramesPerSecond ?? 60, 60)
        let maxHz = ProcessInfo.processInfo.isLowPowerModeEnabled ? min(screenMax, 60) : screenMax
        let base = 1.0 / Double(maxHz)
        let missed = cadence.recordUpdate(
            presentation: pending.presentation,
            deadline: pending.deadline,
            committed: committed,
            interval: base,
            runLoopWait: waitClock.waitBeforeUpdate,
            continuouslyDriven: RunLoop.main.currentMode == .tracking
        )
        guard missed > 0 else { return }
        let effective = cadence.effectiveInterval ?? base
        onHitch?(Double(missed + 1) * effective, committed)
    }
}
#endif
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
