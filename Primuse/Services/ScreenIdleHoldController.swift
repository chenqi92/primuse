import Foundation
import Observation
import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#elseif os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
import IOKit.pwr_mgt
#endif

/// 屏幕常亮的租约登记处。播放时屏幕常亮、扫描音乐源、电视全屏播放页、传输页、卡拉OK麦克风各持一份，
/// 最后一份放手才把锁屏 / 屏保交还系统。系统的常亮开关只在这里写：各处不再自己存旧值、还旧值，
/// 免得一处「还原」把另一处正拿着的常亮关掉。
@MainActor
enum ScreenWakeLeases {
    private static var owners: Set<String> = []
    private static var isApplied = false
    #if os(macOS)
    private static var activity: NSObjectProtocol?
    private(set) static var userActivityAssertionID: IOPMAssertionID = 0
    static var declareUserActivityHandler: ((String, IOPMAssertionID) -> (IOReturn, IOPMAssertionID))?
    static var releaseUserActivityHandler: ((IOPMAssertionID) -> IOReturn)?
    #endif

    static func update(owner: String, holds: Bool, restartIdleCountdown: Bool = false) {
        let updated = ScreenWakeLeasePolicy.updatedOwners(owners, owner: owner, holds: holds)
        guard updated != owners else { return }
        owners = updated
        apply(!owners.isEmpty, restartIdleCountdown: restartIdleCountdown)
    }

    private static func apply(_ hold: Bool, restartIdleCountdown: Bool) {
        guard hold != isApplied else { return }
        isApplied = hold
        plog("screen wake lease hold=\(hold) owners=\(owners.sorted().joined(separator: ","))")
        #if os(iOS) || os(tvOS)
        UIApplication.shared.isIdleTimerDisabled = hold
        #elseif os(macOS)
        if hold {
            releaseUserActivityAssertionIfNeeded()
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                reason: "Primuse keeps the display on while playing"
            )
        } else {
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            if restartIdleCountdown {
                restartSystemIdleCountdown()
            }
        }
        #endif
    }

    #if os(macOS)
    /// 放手的这一刻（仅限窗口可见下的用户主动暂停或延时档到期）记一次用户活动：
    /// 系统的屏保与显示器睡眠从现在起按它自己的时长重新计，并按 IOKit `IOPMLib.h`
    /// 契约复用 `userActivityAssertionID`；锁屏、息屏、窗口遮挡、隐藏或睡眠定时停播
    /// 绝不调用，免得把刚熄灭/锁上的屏幕重新点亮。
    private static func restartSystemIdleCountdown() {
        let reason = "Primuse returned the display to the system"
        if let handler = declareUserActivityHandler {
            let (status, returnedID) = handler(reason, userActivityAssertionID)
            if status == kIOReturnSuccess {
                userActivityAssertionID = returnedID
            }
            return
        }
        var assertionID = userActivityAssertionID
        let status = IOPMAssertionDeclareUserActivity(
            reason as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
        if status == kIOReturnSuccess {
            userActivityAssertionID = assertionID
        }
    }

    private static func releaseUserActivityAssertionIfNeeded() {
        guard userActivityAssertionID != 0 else { return }
        let id = userActivityAssertionID
        userActivityAssertionID = 0
        if let handler = releaseUserActivityHandler {
            _ = handler(id)
        } else {
            _ = IOPMAssertionRelease(id)
        }
    }

    static func resetForTesting() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        owners = []
        isApplied = false
        userActivityAssertionID = 0
        declareUserActivityHandler = nil
        releaseUserActivityHandler = nil
    }
    #endif
}

/// 播放时屏幕常亮（`ScreenIdleHoldMode`）：三端同一份判定（`ScreenIdleHoldPolicy`），这里只管收集输入、
/// 拿放租约和到点重算。在沉浸（全屏）播放画面上、正在播放且 App 在前台时拿；开着「非全屏时也常亮」时
/// 别的界面也拿。延时档无操作满时长后放手；暂停、离开沉浸画面（没开非全屏时）后回到系统规则。
/// iPhone、iPad 扫描音乐源时在任何界面也按这一档拿，免得锁屏把扫描停下。
/// 沉浸画面由各处视图报上来（`screenIdleImmersiveSurface(_:)`；Mac 是全屏播放页）。
/// 设置只存在这台设备上（不登记 iCloud 键值同步）。
@MainActor
@Observable
final class ScreenIdleHoldController {

    private(set) var keepsImmersivePresentationAwake = false

    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var readsIsPlaying: @MainActor @Sendable () -> Bool = { false }
    @ObservationIgnored private var readsIsScanning: @MainActor @Sendable () -> Bool = { false }
    @ObservationIgnored private var mode = ScreenIdleHoldMode.defaultValue
    @ObservationIgnored private var appliesOutsideImmersive = ScreenIdleHoldMode.outsideImmersiveByDefault
    @ObservationIgnored private var requiresCharging = false
    @ObservationIgnored private var isCharging = false
    @ObservationIgnored private var isAppActive = false
    @ObservationIgnored private var isPlaying = false
    @ObservationIgnored private var isScanning = false
    @ObservationIgnored private var playbackStoppedAt: Date?
    @ObservationIgnored private var stoppedBySleepTimer = false
    @ObservationIgnored private var pendingSleepTimerStopAt: Date?
    @ObservationIgnored private var lastInteractionAt = Date()
    /// 正显示着的沉浸画面，各处一个登记名；有一处就算在沉浸画面上。
    @ObservationIgnored private var immersiveSurfaceOwners: Set<String> = []
    @ObservationIgnored private var fullscreenPageOwners: Set<String> = []
    @ObservationIgnored private var resumesOnInteraction = false
    @ObservationIgnored private var holdsForPlayback = false
    @ObservationIgnored private var holdsForFullscreenPage = false
    @ObservationIgnored private var holdsForScan = false
    @ObservationIgnored private var reevaluation: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// 电视：非全屏也一直常亮、静止页面停够了，由它把播放页盖上来（`start(isPlaying:opensPlayerSurface:)`）。
    @ObservationIgnored private var opensPlayerSurface: (@MainActor @Sendable () -> Void)?
    /// 上次为哪一次操作之后的静止请过播放页：同一段静止只请一次。
    @ObservationIgnored private var lastPlayerSurfaceRequestFor: Date?

    private init() {}
}

extension ScreenIdleHoldController {
    static let shared = ScreenIdleHoldController()

    private static let playbackOwner = "playback"
    private static let fullscreenPageOwner = "fullscreenPage"
    private static let scanOwner = "scan"
    #if os(macOS)
    /// Mac 读的是整机的最近输入：放手以后隔这么久看一眼，有人动过就重新拿。
    private static let macResumePollInterval: TimeInterval = 15
    #endif

    /// 启动时调一次。`isPlaying` 在观察里读，播放状态一变就重算；`isScanning` 只有 iPhone、iPad 给。`opensPlayerSurface`
    /// 只有电视给：非全屏也一直常亮时，静止页面停够了请播放页盖上来，盖不上就由判定到点放手交给系统屏保。
    func start(
        isPlaying: @escaping @MainActor @Sendable () -> Bool,
        opensPlayerSurface: (@MainActor @Sendable () -> Void)? = nil,
        isScanning: (@MainActor @Sendable () -> Bool)? = nil
    ) {
        guard !isStarted else { return }
        isStarted = true
        self.opensPlayerSurface = opensPlayerSurface
        if Self.debugFakesPlayback {
            readsIsPlaying = { true }
        } else {
            readsIsPlaying = isPlaying
        }
        migrateLegacySettingIfNeeded()
        loadSettings()
        observeSystem()
        refreshAppActive()
        observePlayback()
        if let isScanning {
            readsIsScanning = isScanning
            observeScanning()
        }
        evaluate()
    }

    /// 设置页改了档位、「非全屏时也常亮」或「仅在充电时」。改设置本身也算一次操作。
    func settingsDidChange() {
        loadSettings()
        lastInteractionAt = Date()
        #if os(iOS)
        installTouchObserversIfNeeded()
        #endif
        evaluate()
    }

    /// 触摸、遥控、键盘之外的地方（电视全屏页的方向键、遥控播放键）报一次操作。
    func noteUserInteraction() {
        lastInteractionAt = Date()
        pendingSleepTimerStopAt = nil
        // 正拿着时只记时间，到点的重算会按新时间往后推；已经因为没人操作放手了就马上重新拿。
        if resumesOnInteraction { evaluate() }
    }

    /// 睡眠定时（曲终 / 本章结束）正要停播前记录一次标记，紧随其后的停播不触发用户活动点亮屏幕。
    func notePendingSleepTimerStop(at now: Date = Date()) {
        pendingSleepTimerStopAt = now
    }

    /// 睡眠定时已触发停播：立刻交还屏幕常亮租约，且不声明用户活动，免得推迟息屏或唤醒已锁屏幕。
    func noteSleepTimerStop(at now: Date = Date()) {
        pendingSleepTimerStopAt = now
        stoppedBySleepTimer = true
        playbackStoppedAt = nil
        if holdsForPlayback {
            evaluate()
        }
    }

    static func shouldRestartSystemIdleCountdownOnRelease(
        isAppActive: Bool,
        stoppedBySleepTimer: Bool,
        isPlaying: Bool,
        playbackStoppedAt: Date?,
        resumesOnInteraction: Bool
    ) -> Bool {
        guard isAppActive, !stoppedBySleepTimer else { return false }
        let releasedAfterUserPause = !isPlaying && playbackStoppedAt != nil
        let releasedAfterLingerExpiry = isPlaying && resumesOnInteraction
        return releasedAfterUserPause || releasedAfterLingerExpiry
    }

    /// 一处沉浸画面出现、收起（`ScreenIdleImmersiveSurfaceModifier`）。从没有到有算一次操作：
    /// 转横屏自动进全屏、电视播放页这类不经触摸的进入也从这一刻起计时。
    func updateImmersiveSurface(owner: String, isShown: Bool) {
        let updated = ScreenWakeLeasePolicy.updatedOwners(immersiveSurfaceOwners, owner: owner, holds: isShown)
        guard updated != immersiveSurfaceOwners else { return }
        let wasShown = !immersiveSurfaceOwners.isEmpty
        immersiveSurfaceOwners = updated
        if !wasShown, !updated.isEmpty { lastInteractionAt = Date() }
        evaluate()
    }

    /// 电视全屏播放页原有的那份租约（`TVImmersiveScreenWakePolicy` 算好再交进来）。
    func updateFullscreenPage(owner: String, holds: Bool) {
        let updated = ScreenWakeLeasePolicy.updatedOwners(fullscreenPageOwners, owner: owner, holds: holds)
        guard updated != fullscreenPageOwners else { return }
        fullscreenPageOwners = updated
        evaluate()
    }

    // MARK: - 判定

    private var minuteLength: TimeInterval { Self.debugMinuteLength ?? 60 }

    private func currentContext(now: Date) -> ScreenIdleHoldContext {
        var lastInteraction = lastInteractionAt
        #if os(macOS)
        lastInteraction = max(lastInteraction, Self.systemLastInputAt(now: now))
        #endif
        #if os(tvOS)
        let limitsStaticPages = true
        #else
        let limitsStaticPages = false
        #endif
        return ScreenIdleHoldContext(
            mode: mode,
            isAppActive: isAppActive,
            isImmersivePlayerShown: isImmersivePlayerShown,
            appliesOutsideImmersive: appliesOutsideImmersive,
            isPlaying: isPlaying,
            playbackStoppedAt: playbackStoppedAt,
            requiresCharging: requiresCharging,
            isCharging: isCharging,
            lastInteractionAt: lastInteraction,
            limitsStaticPages: limitsStaticPages,
            minuteLength: minuteLength
        )
    }

    private var isImmersivePlayerShown: Bool {
        !immersiveSurfaceOwners.isEmpty || Self.debugAssumesImmersive
    }

    private func evaluate() {
        reevaluation?.cancel()
        reevaluation = nil
        #if os(iOS)
        refreshBatteryMonitoring()
        #endif
        let now = Date()
        let context = currentContext(now: now)
        let playback = ScreenIdleHoldPolicy.decide(context, now: now)
        let fullscreenPage = ScreenIdleHoldPolicy.fullscreenPageDecision(
            mode: mode,
            pageHolds: !fullscreenPageOwners.isEmpty,
            lastInteractionAt: context.lastInteractionAt,
            now: now,
            minuteLength: minuteLength
        )
        let scan = ScreenIdleHoldPolicy.scanDecision(for: context, isScanning: isScanning, now: now)
        var deadlines = [playback.reevaluateAt, fullscreenPage.reevaluateAt, scan.reevaluateAt].compactMap { $0 }

        if let requestAt = ScreenIdleHoldPolicy.playerSurfaceRequestTime(for: context) {
            if now < requestAt {
                deadlines.append(requestAt)
            } else if lastPlayerSurfaceRequestFor != context.lastInteractionAt, let opensPlayerSurface {
                lastPlayerSurfaceRequestFor = context.lastInteractionAt
                plog("screen idle: static page for \(Int(now.timeIntervalSince(context.lastInteractionAt)))s, asking for the player")
                // 不在判定当中改界面：播放页盖上来以后由它报的沉浸画面再触发一次判定。
                Task { @MainActor in opensPlayerSurface() }
            }
        }

        // 是不是只因为没人操作才没拿：有人一碰就要马上重新拿。
        var fresh = context
        fresh.lastInteractionAt = now
        resumesOnInteraction = (!playback.holds && ScreenIdleHoldPolicy.decide(fresh, now: now).holds)
            || (!fullscreenPage.holds && !fullscreenPageOwners.isEmpty)
            || (!scan.holds && ScreenIdleHoldPolicy.scanDecision(for: fresh, isScanning: isScanning, now: now).holds)
        #if os(macOS)
        if resumesOnInteraction {
            deadlines.append(now.addingTimeInterval(Self.macResumePollInterval))
        }
        #endif

        if playback.holds != holdsForPlayback || fullscreenPage.holds != holdsForFullscreenPage || scan.holds != holdsForScan {
            let idleSeconds = Int(now.timeIntervalSince(context.lastInteractionAt))
            let nextSeconds = deadlines.min().map { Int($0.timeIntervalSince(now)) } ?? -1
            plog("screen idle mode=\(mode.rawValue) outside=\(appliesOutsideImmersive) active=\(isAppActive) immersive=\(context.isImmersivePlayerShown) playing=\(isPlaying) idle=\(idleSeconds)s playbackHold=\(playback.holds) fullscreenHold=\(fullscreenPage.holds) scanHold=\(scan.holds) next=\(nextSeconds)s")
        }
        let wasHoldingPlayback = holdsForPlayback
        holdsForPlayback = playback.holds
        holdsForFullscreenPage = fullscreenPage.holds
        holdsForScan = scan.holds
        keepsImmersivePresentationAwake = playback.keepsImmersivePresentationAwake
        let restartIdleCountdown = wasHoldingPlayback && !playback.holds
            && Self.shouldRestartSystemIdleCountdownOnRelease(
                isAppActive: isAppActive,
                stoppedBySleepTimer: stoppedBySleepTimer,
                isPlaying: isPlaying,
                playbackStoppedAt: playbackStoppedAt,
                resumesOnInteraction: resumesOnInteraction
            )
        ScreenWakeLeases.update(
            owner: Self.playbackOwner,
            holds: playback.holds,
            restartIdleCountdown: restartIdleCountdown
        )
        ScreenWakeLeases.update(owner: Self.fullscreenPageOwner, holds: fullscreenPage.holds)
        ScreenWakeLeases.update(owner: Self.scanOwner, holds: scan.holds)

        guard let next = deadlines.min() else { return }
        let delay = max(0.5, next.timeIntervalSince(now) + 0.05)
        reevaluation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.evaluate()
        }
    }

    // MARK: - 输入

    private func loadSettings() {
        let defaults = UserDefaults.standard
        mode = ScreenIdleHoldMode(storedValue: defaults.string(forKey: ScreenIdleHoldMode.storageKey))
        appliesOutsideImmersive = defaults.object(forKey: ScreenIdleHoldMode.outsideImmersiveStorageKey) == nil
            ? ScreenIdleHoldMode.outsideImmersiveByDefault
            : defaults.bool(forKey: ScreenIdleHoldMode.outsideImmersiveStorageKey)
        #if os(iOS)
        requiresCharging = defaults.object(forKey: PlayerAppearancePreferences.playerScreenWakeRequiresChargingKey) == nil
            ? PlayerAppearancePreferences.playerScreenWakeRequiresChargingByDefault
            : defaults.bool(forKey: PlayerAppearancePreferences.playerScreenWakeRequiresChargingKey)
        #endif
    }

    /// 旧版 iPhone / iPad 开着「播放器界面保持屏幕常亮」：第一次启动新版时写成一直常亮。
    /// 「仅在充电时」本来就沿用同一个键。
    private func migrateLegacySettingIfNeeded() {
        #if os(iOS)
        let defaults = UserDefaults.standard
        guard let migrated = ScreenIdleHoldMode.migratedValue(
            storedValue: defaults.string(forKey: ScreenIdleHoldMode.storageKey),
            legacyKeepsScreenAwake: defaults.bool(forKey: ScreenIdleHoldMode.legacyKeepsScreenAwakeKey)
        ) else { return }
        defaults.set(migrated.rawValue, forKey: ScreenIdleHoldMode.storageKey)
        plog("screen idle: migrated the player keep-awake toggle to \(migrated.rawValue)")
        #endif
    }

    private func observePlayback() {
        let playing = withObservationTracking {
            readsIsPlaying()
        } onChange: {
            // 单例常驻，不用捕获 self。
            Task { @MainActor in ScreenIdleHoldController.shared.observePlayback() }
        }
        playbackChanged(playing)
    }

    /// 只在有没有扫描在跑这件事变了时重算，不跟着扫描进度走。
    private func observeScanning() {
        let scanning = withObservationTracking {
            readsIsScanning()
        } onChange: {
            Task { @MainActor in ScreenIdleHoldController.shared.observeScanning() }
        }
        guard scanning != isScanning else { return }
        isScanning = scanning
        evaluate()
    }

    private func playbackChanged(_ playing: Bool) {
        guard playing != isPlaying else { return }
        let now = Date()
        isPlaying = playing
        if playing {
            // 停了一阵又开始放（耳机键、Siri、点播放）也是人发起的；切歌途中的短暂停顿不算。
            let resumedAfterBreak = playbackStoppedAt.map {
                now.timeIntervalSince($0) >= ScreenIdleHoldPolicy.pauseGrace
            } ?? true
            if resumedAfterBreak { lastInteractionAt = now }
            playbackStoppedAt = nil
            stoppedBySleepTimer = false
            pendingSleepTimerStopAt = nil
        } else {
            let triggeredBySleepTimer = pendingSleepTimerStopAt.map {
                now.timeIntervalSince($0) <= 0.5
            } ?? false
            pendingSleepTimerStopAt = nil
            stoppedBySleepTimer = triggeredBySleepTimer
            playbackStoppedAt = triggeredBySleepTimer ? nil : now
        }
        evaluate()
    }

    /// - Parameter inactiveScene: 正要失去活跃的场景。通知发出时它的状态还没改，要先排除掉。
    private func refreshAppActive(excluding inactiveScene: ObjectIdentifier? = nil) {
        let active: Bool
        #if os(iOS) || os(tvOS)
        active = UIApplication.shared.connectedScenes.contains { scene in
            ObjectIdentifier(scene) != inactiveScene
                && scene.activationState == .foregroundActive
                && scene.session.role == .windowApplication
        }
        #elseif os(macOS)
        active = Self.debugAssumesActive
            || (NSApp.occlusionState.contains(.visible) && !NSApp.isHidden)
        #endif
        guard active != isAppActive else { return }
        isAppActive = active
        // 回到前台算一次操作，计时从这一刻起。
        if active { lastInteractionAt = Date() }
        #if os(iOS)
        if active { installTouchObserversIfNeeded() }
        #endif
        evaluate()
    }

    private func observeSystem() {
        let center = NotificationCenter.default
        /// 处理器拿到的是通知对象的标识（场景通知要排除发通知的那个场景），不把通知本身带进主线程隔离域。
        func observe(_ name: Notification.Name, _ handler: @escaping @MainActor @Sendable (ObjectIdentifier?) -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
                let sender = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated { handler(sender) }
            }
            observers.append(token)
        }
        #if os(iOS) || os(tvOS)
        observe(UIScene.didActivateNotification) { [weak self] _ in self?.refreshAppActive() }
        observe(UIScene.willDeactivateNotification) { [weak self] scene in
            self?.refreshAppActive(excluding: scene)
        }
        observe(UIScene.didEnterBackgroundNotification) { [weak self] _ in self?.refreshAppActive() }
        // 遥控器方向键、滑动挪了焦点（电视上的主要操作）。切页、弹窗、控件自己收起时程序挪的焦点
        // 没有方向，不算操作，否则每换一首歌、播放页每收一次控件都会把计时拨回去。
        let focusToken = center.addObserver(
            forName: UIFocusSystem.didUpdateNotification, object: nil, queue: .main
        ) { [weak self] note in
            nonisolated(unsafe) let notification = note
            MainActor.assumeIsolated {
                let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
                    as? UIFocusUpdateContext
                guard let context, !context.focusHeading.isEmpty else { return }
                self?.noteUserInteraction()
            }
        }
        observers.append(focusToken)
        // 推到边上挪不动也算按过。
        observe(UIFocusSystem.movementDidFailNotification) { [weak self] _ in self?.noteUserInteraction() }
        #endif
        #if os(iOS)
        observe(UIWindow.didBecomeKeyNotification) { [weak self] _ in self?.installTouchObserversIfNeeded() }
        observe(UIDevice.batteryStateDidChangeNotification) { [weak self] _ in
            guard let self else { return }
            let charging = Self.deviceIsCharging
            guard charging != isCharging else { return }
            isCharging = charging
            evaluate()
        }
        #elseif os(macOS)
        observe(NSApplication.didChangeOcclusionStateNotification) { [weak self] _ in self?.refreshAppActive() }
        observe(NSApplication.didHideNotification) { [weak self] _ in self?.refreshAppActive() }
        observe(NSApplication.didUnhideNotification) { [weak self] _ in self?.refreshAppActive() }
        observe(NSApplication.didBecomeActiveNotification) { [weak self] _ in self?.noteUserInteraction() }
        #endif
    }

    #if os(iOS)
    /// 只在需要拿租约的档位上挂：跟随系统（默认）的用户窗口上什么也不多。
    private func installTouchObserversIfNeeded() {
        guard mode.holdsWhilePlaying else { return }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.session.role == .windowApplication else { continue }
            for window in windowScene.windows
            where !(window.gestureRecognizers ?? []).contains(where: { $0 is ScreenIdleTouchObserver }) {
                let observer = ScreenIdleTouchObserver(target: nil, action: nil)
                observer.cancelsTouchesInView = false
                observer.delaysTouchesBegan = false
                observer.delaysTouchesEnded = false
                observer.requiresExclusiveTouchType = false
                observer.onTouch = { [weak self] in self?.noteUserInteraction() }
                window.addGestureRecognizer(observer)
            }
        }
    }

    /// `batteryState` 只在开着电量监测时才是真值：只在「仅在充电时」这条规则用得上的时候开。
    private func refreshBatteryMonitoring() {
        let wantsMonitoring = mode.holdsWhilePlaying && requiresCharging && isAppActive
            && (isImmersivePlayerShown || appliesOutsideImmersive || isScanning)
        let device = UIDevice.current
        if device.isBatteryMonitoringEnabled != wantsMonitoring {
            device.isBatteryMonitoringEnabled = wantsMonitoring
        }
        if wantsMonitoring { isCharging = Self.deviceIsCharging }
    }

    private static var deviceIsCharging: Bool {
        switch UIDevice.current.batteryState {
        case .charging, .full: true
        case .unplugged, .unknown: false
        @unknown default: false
        }
    }
    #endif

    #if os(macOS)
    /// 整机最近一次键盘、鼠标、触控板输入：屏保与显示器睡眠看的也是它。
    private static func systemLastInputAt(now: Date) -> Date {
        guard let anyInput = CGEventType(rawValue: ~0) else { return .distantPast }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        guard idle.isFinite, idle >= 0 else { return .distantPast }
        return now.addingTimeInterval(-idle)
    }
    #endif

    // MARK: - 调试钩子

    /// `PRIMUSE_DEBUG_SCREEN_IDLE_MINUTE_SECONDS=4`：一「分钟」按 4 秒算，延长 5 分钟 = 20 秒，模拟器上看得到放手。
    private static var debugMinuteLength: TimeInterval? {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SCREEN_IDLE_MINUTE_SECONDS"]
            .flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil }
        #else
        nil
        #endif
    }

    /// `PRIMUSE_DEBUG_SCREEN_IDLE_FAKE_PLAYING=1`：当作一直在播放，不用真放歌就能看租约。
    private static var debugFakesPlayback: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SCREEN_IDLE_FAKE_PLAYING"] == "1"
        #else
        false
        #endif
    }

    /// `PRIMUSE_DEBUG_SCREEN_IDLE_ASSUME_ACTIVE=1`（Mac）：锁着屏的编译机上窗口算不上可见，测试时当作可见。
    private static var debugAssumesActive: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SCREEN_IDLE_ASSUME_ACTIVE"] == "1"
        #else
        false
        #endif
    }

    /// `PRIMUSE_DEBUG_SCREEN_IDLE_ASSUME_IMMERSIVE=1`：当作一直在沉浸画面上，不用进全屏就能看租约。
    private static var debugAssumesImmersive: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_SCREEN_IDLE_ASSUME_IMMERSIVE"] == "1"
        #else
        false
        #endif
    }
}

#if os(iOS)
/// 只看不抢：手指一落下就记一次操作，随即判失败，不参与任何点按、滚动、长按的判定。
private final class ScreenIdleTouchObserver: UIGestureRecognizer {
    var onTouch: (@MainActor () -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        onTouch?()
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
#endif

/// 把一块沉浸（全屏）播放画面报给 `ScreenIdleHoldController`：显示着就登记，收起、卸载就撤掉。
/// 每处一个登记名，几处同时开着（外接屏和手机上各一页）也互不覆盖。
struct ScreenIdleImmersiveSurfaceModifier: ViewModifier {
    let isShown: Bool
    @State private var ownerID = UUID().uuidString

    func body(content: Content) -> some View {
        content
            .onAppear {
                ScreenIdleHoldController.shared.updateImmersiveSurface(owner: ownerID, isShown: isShown)
            }
            .onChange(of: isShown) { _, shown in
                ScreenIdleHoldController.shared.updateImmersiveSurface(owner: ownerID, isShown: shown)
            }
            .onDisappear {
                ScreenIdleHoldController.shared.updateImmersiveSurface(owner: ownerID, isShown: false)
            }
    }
}

extension View {
    /// 这块画面是沉浸（全屏）播放画面：播放时屏幕常亮默认只在它显示着时起作用（「非全屏时也常亮」另说）。
    func screenIdleImmersiveSurface(_ isShown: Bool = true) -> some View {
        modifier(ScreenIdleImmersiveSurfaceModifier(isShown: isShown))
    }
}
