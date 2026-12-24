import Foundation
import Testing
@testable import PrimuseKit

struct ScreenIdleHoldPolicyTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func context(
        _ mode: ScreenIdleHoldMode,
        isAppActive: Bool = true,
        isImmersivePlayerShown: Bool = true,
        appliesOutsideImmersive: Bool = false,
        isPlaying: Bool = true,
        playbackStoppedAt: Date? = nil,
        requiresCharging: Bool = false,
        isCharging: Bool = false,
        lastInteractionAt: Date? = nil,
        limitsStaticPages: Bool = false,
        minuteLength: TimeInterval = 60
    ) -> ScreenIdleHoldContext {
        ScreenIdleHoldContext(
            mode: mode,
            isAppActive: isAppActive,
            isImmersivePlayerShown: isImmersivePlayerShown,
            appliesOutsideImmersive: appliesOutsideImmersive,
            isPlaying: isPlaying,
            playbackStoppedAt: playbackStoppedAt,
            requiresCharging: requiresCharging,
            isCharging: isCharging,
            lastInteractionAt: lastInteractionAt ?? start,
            limitsStaticPages: limitsStaticPages,
            minuteLength: minuteLength
        )
    }

    // MARK: - 取值

    @Test func storedValuesResolveAndUnknownOnesFallBackToFollowingTheSystem() {
        #expect(ScreenIdleHoldMode(storedValue: nil) == .system)
        #expect(ScreenIdleHoldMode(storedValue: "") == .system)
        #expect(ScreenIdleHoldMode(storedValue: "extend45") == .system)
        for mode in ScreenIdleHoldMode.allCases {
            #expect(ScreenIdleHoldMode(storedValue: mode.rawValue) == mode)
        }
        #expect(ScreenIdleHoldMode.defaultValue == .system)
        #expect(!ScreenIdleHoldMode.storageKey.contains("."))
        #expect(!ScreenIdleHoldMode.outsideImmersiveStorageKey.contains("."))
        #expect(!ScreenIdleHoldMode.outsideImmersiveByDefault)
    }

    @Test func extensionsAreOrderedAndOnlyTheDelayModesHaveADuration() {
        let minutes = ScreenIdleHoldMode.allCases.compactMap(\.extensionMinutes)
        #expect(minutes == [5, 10, 15, 30, 60])
        #expect(ScreenIdleHoldMode.system.extensionMinutes == nil)
        #expect(ScreenIdleHoldMode.always.extensionMinutes == nil)
        #expect(!ScreenIdleHoldMode.system.holdsWhilePlaying)
        #expect(ScreenIdleHoldMode.allCases.filter(\.holdsWhilePlaying).count == 6)
        #expect(Set(ScreenIdleHoldMode.allCases.map(\.titleKey)).count == ScreenIdleHoldMode.allCases.count)
    }

    // MARK: - 迁移

    @Test func theOldPlayerToggleMigratesToAlwaysOnOnlyOnce() {
        #expect(ScreenIdleHoldMode.migratedValue(storedValue: nil, legacyKeepsScreenAwake: true) == .always)
        #expect(ScreenIdleHoldMode.migratedValue(storedValue: nil, legacyKeepsScreenAwake: false) == nil)
        // 新设置存过就不再看旧开关（用户之后自己改成别的档不能被改回去）。
        #expect(ScreenIdleHoldMode.migratedValue(storedValue: "system", legacyKeepsScreenAwake: true) == nil)
        #expect(ScreenIdleHoldMode.migratedValue(storedValue: "extend10", legacyKeepsScreenAwake: true) == nil)
        #expect(ScreenIdleHoldMode.legacyKeepsScreenAwakeKey == "primuse.player.keepsScreenAwakeForLyrics")
    }

    // MARK: - 基础条件

    @Test func followingTheSystemNeverHolds() {
        let decision = ScreenIdleHoldPolicy.decide(context(.system), now: start)
        #expect(decision == .released)
    }

    @Test func alwaysOnHoldsWhilePlayingInTheForegroundWithoutADeadline() {
        let decision = ScreenIdleHoldPolicy.decide(
            context(.always),
            now: start.addingTimeInterval(6 * 3600)
        )
        #expect(decision.holds)
        #expect(decision.reevaluateAt == nil)
        #expect(decision.keepsImmersivePresentationAwake)
        #expect(!ScreenIdleHoldPolicy.decide(context(.always, isAppActive: false), now: start).holds)
    }

    // MARK: - 计时放行

    @Test func delayModesReleaseAfterTheChosenIdleTime() {
        let ten = context(.extend10)
        let early = ScreenIdleHoldPolicy.decide(ten, now: start.addingTimeInterval(9 * 60))
        #expect(early.holds)
        #expect(early.reevaluateAt == start.addingTimeInterval(10 * 60))
        #expect(!ScreenIdleHoldPolicy.decide(ten, now: start.addingTimeInterval(10 * 60)).holds)
        #expect(!ScreenIdleHoldPolicy.decide(ten, now: start.addingTimeInterval(3600)).holds)

        let hour = context(.extend60)
        #expect(ScreenIdleHoldPolicy.decide(hour, now: start.addingTimeInterval(59 * 60)).holds)
        #expect(!ScreenIdleHoldPolicy.decide(hour, now: start.addingTimeInterval(60 * 60)).holds)
    }

    @Test func anyInteractionRestartsTheDelay() {
        let touchedLater = context(.extend5, lastInteractionAt: start.addingTimeInterval(4 * 60))
        let decision = ScreenIdleHoldPolicy.decide(touchedLater, now: start.addingTimeInterval(8 * 60))
        #expect(decision.holds)
        #expect(decision.reevaluateAt == start.addingTimeInterval(9 * 60))
    }

    @Test func theDebugMinuteLengthScalesTheDelay() {
        let quick = context(.extend5, minuteLength: 4)
        #expect(ScreenIdleHoldPolicy.decide(quick, now: start.addingTimeInterval(19)).holds)
        #expect(!ScreenIdleHoldPolicy.decide(quick, now: start.addingTimeInterval(20)).holds)
    }

    // MARK: - 暂停放行

    @Test func pausingHandsTheScreenBackAfterAShortGrace() {
        let pausedAt = start.addingTimeInterval(60)
        let paused = context(.always, isPlaying: false, playbackStoppedAt: pausedAt)
        let duringGrace = ScreenIdleHoldPolicy.decide(paused, now: pausedAt.addingTimeInterval(3))
        #expect(duringGrace.holds)
        #expect(duringGrace.keepsImmersivePresentationAwake)
        #expect(duringGrace.reevaluateAt == pausedAt.addingTimeInterval(ScreenIdleHoldPolicy.pauseGrace))
        #expect(ScreenIdleHoldPolicy.decide(
            paused,
            now: pausedAt.addingTimeInterval(ScreenIdleHoldPolicy.pauseGrace)
        ) == .released)

        // 这次启动还没播过：没有宽限可言。
        #expect(!ScreenIdleHoldPolicy.decide(context(.always, isPlaying: false), now: start).holds)
    }

    @Test func theEarlierOfGraceEndAndDelayExpiryIsTheNextCheck() {
        let pausedAt = start.addingTimeInterval(4 * 60 + 55)
        let paused = context(.extend5, isPlaying: false, playbackStoppedAt: pausedAt)
        let decision = ScreenIdleHoldPolicy.decide(paused, now: pausedAt.addingTimeInterval(1))
        #expect(decision.holds)
        #expect(decision.reevaluateAt == start.addingTimeInterval(5 * 60))
    }

    // MARK: - 充电约束

    @Test func chargingOnlyReleasesOnBattery() {
        #expect(!ScreenIdleHoldPolicy.decide(
            context(.always, requiresCharging: true, isCharging: false), now: start
        ).holds)
        #expect(ScreenIdleHoldPolicy.decide(
            context(.always, requiresCharging: true, isCharging: true), now: start
        ).holds)
        #expect(ScreenIdleHoldPolicy.decide(
            context(.extend15, requiresCharging: false, isCharging: false), now: start
        ).holds)
    }

    // MARK: - 只在沉浸画面上

    @Test func everyModeFollowsTheSystemAwayFromTheImmersivePlayer() {
        for mode in ScreenIdleHoldMode.allCases {
            let away = ScreenIdleHoldPolicy.decide(context(mode, isImmersivePlayerShown: false), now: start)
            #expect(away == .released)
        }
        // 充电、刚有过操作也一样：别的界面一律交给系统。
        let charging = context(.always, isImmersivePlayerShown: false, requiresCharging: true, isCharging: true)
        #expect(ScreenIdleHoldPolicy.decide(charging, now: start) == .released)
    }

    @Test func theImmersivePlayerKeepsEachModesTiming() {
        let always = ScreenIdleHoldPolicy.decide(context(.always), now: start.addingTimeInterval(8 * 3600))
        #expect(always == ScreenIdleHoldDecision(holds: true, reevaluateAt: nil, keepsImmersivePresentationAwake: true))

        let tenMinutes = ScreenIdleHoldPolicy.decide(context(.extend10), now: start.addingTimeInterval(60))
        #expect(tenMinutes == ScreenIdleHoldDecision(holds: true, reevaluateAt: start.addingTimeInterval(10 * 60)))

        // 沉浸画面上照样要正在播放、App 在前台。
        #expect(!ScreenIdleHoldPolicy.decide(context(.always, isAppActive: false), now: start).holds)
        #expect(!ScreenIdleHoldPolicy.decide(context(.always, isPlaying: false), now: start).holds)
    }

    // MARK: - 非全屏时也常亮

    @Test func theOutsideToggleAppliesEachModeAwayFromTheImmersivePlayer() {
        let always = ScreenIdleHoldPolicy.decide(
            context(.always, isImmersivePlayerShown: false, appliesOutsideImmersive: true),
            now: start.addingTimeInterval(8 * 3600)
        )
        // 别的界面一直常亮也不限时；全屏画面自己的休憩时钟只看沉浸画面。
        #expect(always == ScreenIdleHoldDecision(holds: true, reevaluateAt: nil))

        let ten = context(.extend10, isImmersivePlayerShown: false, appliesOutsideImmersive: true)
        let early = ScreenIdleHoldPolicy.decide(ten, now: start.addingTimeInterval(9 * 60))
        #expect(early == ScreenIdleHoldDecision(holds: true, reevaluateAt: start.addingTimeInterval(10 * 60)))
        #expect(!ScreenIdleHoldPolicy.decide(ten, now: start.addingTimeInterval(10 * 60)).holds)

        // 跟随系统不因为这个开关而拿；在沉浸画面上照旧保留全屏画面。
        let system = context(.system, isImmersivePlayerShown: false, appliesOutsideImmersive: true)
        #expect(ScreenIdleHoldPolicy.decide(system, now: start) == .released)
        let inside = ScreenIdleHoldPolicy.decide(context(.always, appliesOutsideImmersive: true), now: start)
        #expect(inside.keepsImmersivePresentationAwake)
    }

    @Test func theOutsideToggleStillNeedsPlaybackForegroundAndCharging() {
        func outside(_ mode: ScreenIdleHoldMode = .always) -> ScreenIdleHoldContext {
            context(mode, isImmersivePlayerShown: false, appliesOutsideImmersive: true)
        }
        var background = outside()
        background.isAppActive = false
        #expect(ScreenIdleHoldPolicy.decide(background, now: start) == .released)

        var battery = outside()
        battery.requiresCharging = true
        #expect(ScreenIdleHoldPolicy.decide(battery, now: start) == .released)
        battery.isCharging = true
        #expect(ScreenIdleHoldPolicy.decide(battery, now: start).holds)

        let pausedAt = start.addingTimeInterval(60)
        var paused = outside()
        paused.isPlaying = false
        paused.playbackStoppedAt = pausedAt
        #expect(ScreenIdleHoldPolicy.decide(paused, now: pausedAt.addingTimeInterval(3)).holds)
        #expect(ScreenIdleHoldPolicy.decide(
            paused,
            now: pausedAt.addingTimeInterval(ScreenIdleHoldPolicy.pauseGrace)
        ) == .released)
    }

    // MARK: - 电视静止页面

    @Test func theTVAsksForThePlayerAfterAStaticPageRestsWithAlwaysOn() {
        let tv = context(.always, isImmersivePlayerShown: false, appliesOutsideImmersive: true, limitsStaticPages: true)
        let rest = start.addingTimeInterval(ScreenIdleHoldPolicy.staticPageRestMinutes * 60)
        #expect(ScreenIdleHoldPolicy.playerSurfaceRequestTime(for: tv) == rest)

        // 转不过去时再拿一小会儿就放手，交给系统屏保。
        let releaseAt = rest.addingTimeInterval(ScreenIdleHoldPolicy.staticPageReleaseGrace)
        let waiting = ScreenIdleHoldPolicy.decide(tv, now: rest)
        #expect(waiting == ScreenIdleHoldDecision(holds: true, reevaluateAt: releaseAt))
        #expect(ScreenIdleHoldPolicy.decide(tv, now: releaseAt) == .released)

        // 播放页盖上来以后就是沉浸画面：不再请、也不限时。
        var onPlayer = tv
        onPlayer.isImmersivePlayerShown = true
        #expect(ScreenIdleHoldPolicy.playerSurfaceRequestTime(for: onPlayer) == nil)
        #expect(ScreenIdleHoldPolicy.decide(onPlayer, now: releaseAt.addingTimeInterval(3600)).holds)
    }

    @Test func onlyTheTVsAlwaysOnOutsideThePlayerAsksForIt() {
        func asks(_ change: (inout ScreenIdleHoldContext) -> Void) -> Bool {
            var tv = context(.always, isImmersivePlayerShown: false, appliesOutsideImmersive: true, limitsStaticPages: true)
            change(&tv)
            return ScreenIdleHoldPolicy.playerSurfaceRequestTime(for: tv) != nil
        }
        #expect(asks { _ in })
        #expect(!asks { $0.mode = .extend60 })
        #expect(!asks { $0.appliesOutsideImmersive = false })
        #expect(!asks { $0.limitsStaticPages = false })
        #expect(!asks { $0.isAppActive = false })
        #expect(!asks { $0.isPlaying = false })

        // 延时档在电视静止页面上照所选时长，不受静止页面的上限影响。
        let hour = context(.extend60, isImmersivePlayerShown: false, appliesOutsideImmersive: true, limitsStaticPages: true)
        #expect(ScreenIdleHoldPolicy.decide(hour, now: start.addingTimeInterval(59 * 60)).holds)
        // iPhone、iPad、Mac 的一直常亮在别的界面上不限时。
        let phone = context(.always, isImmersivePlayerShown: false, appliesOutsideImmersive: true)
        #expect(ScreenIdleHoldPolicy.decide(phone, now: start.addingTimeInterval(8 * 3600)).holds)
    }

    @Test func leavingTheImmersivePlayerDuringThePauseGraceLetsGoAtOnce() {
        let pausedAt = start.addingTimeInterval(60)
        let inside = context(.always, isPlaying: false, playbackStoppedAt: pausedAt)
        #expect(ScreenIdleHoldPolicy.decide(inside, now: pausedAt.addingTimeInterval(2)).holds)
        var outside = inside
        outside.isImmersivePlayerShown = false
        #expect(ScreenIdleHoldPolicy.decide(outside, now: pausedAt.addingTimeInterval(2)) == .released)
    }

    @Test func changingModesAndChargingWhilePlayingUpdatesWhetherTheStageCanRest() {
        var playing = context(.extend30, requiresCharging: true, isCharging: true)
        let idle = start.addingTimeInterval(5 * 60)
        #expect(ScreenIdleHoldPolicy.decide(playing, now: idle).holds)
        #expect(!ScreenIdleHoldPolicy.decide(playing, now: idle).keepsImmersivePresentationAwake)

        playing.mode = .always
        #expect(ScreenIdleHoldPolicy.decide(playing, now: idle).keepsImmersivePresentationAwake)
        playing.isCharging = false
        #expect(!ScreenIdleHoldPolicy.decide(playing, now: idle).keepsImmersivePresentationAwake)
        playing.requiresCharging = false
        #expect(ScreenIdleHoldPolicy.decide(playing, now: idle).keepsImmersivePresentationAwake)

        playing.mode = .system
        #expect(!ScreenIdleHoldPolicy.decide(playing, now: idle).keepsImmersivePresentationAwake)
    }

    // MARK: - 扫描音乐源

    @Test func aRunningScanKeepsTheScreenOnWithTheChosenOption() {
        // 没在放、不在沉浸画面、也没开「非全屏时也常亮」。
        let always = context(.always, isImmersivePlayerShown: false, isPlaying: false)
        let night = start.addingTimeInterval(6 * 3600)
        #expect(ScreenIdleHoldPolicy.decide(always, now: night) == .released)
        #expect(ScreenIdleHoldPolicy.scanDecision(for: always, isScanning: true, now: night)
            == ScreenIdleHoldDecision(holds: true, reevaluateAt: nil))
        #expect(ScreenIdleHoldPolicy.scanDecision(for: always, isScanning: false, now: night) == .released)

        let delayed = context(.extend30, isImmersivePlayerShown: false, isPlaying: false)
        #expect(ScreenIdleHoldPolicy.scanDecision(for: delayed, isScanning: true, now: start.addingTimeInterval(60))
            == ScreenIdleHoldDecision(holds: true, reevaluateAt: start.addingTimeInterval(30 * 60)))
        #expect(!ScreenIdleHoldPolicy.scanDecision(for: delayed, isScanning: true, now: start.addingTimeInterval(30 * 60)).holds)
    }

    @Test func aScanLeavesTheScreenToTheSystemUnlessAnOptionIsChosen() {
        func holds(_ context: ScreenIdleHoldContext) -> Bool {
            ScreenIdleHoldPolicy.scanDecision(for: context, isScanning: true, now: start).holds
        }
        #expect(!holds(context(.system)))
        #expect(!holds(context(.always, isAppActive: false)))
        #expect(!holds(context(.always, requiresCharging: true, isCharging: false)))
        #expect(holds(context(.always, requiresCharging: true, isCharging: true)))
    }

    // MARK: - 电视全屏播放页

    @Test func theTVFullscreenPageKeepsItsOldHoldUnlessADelayIsChosen() {
        let later = start.addingTimeInterval(3 * 3600)
        #expect(ScreenIdleHoldPolicy.fullscreenPageDecision(
            mode: .system, pageHolds: true, lastInteractionAt: start, now: later
        ) == ScreenIdleHoldDecision(holds: true, reevaluateAt: nil))
        #expect(ScreenIdleHoldPolicy.fullscreenPageDecision(
            mode: .always, pageHolds: true, lastInteractionAt: start, now: later
        ).holds)
        #expect(ScreenIdleHoldPolicy.fullscreenPageDecision(
            mode: .system, pageHolds: false, lastInteractionAt: start, now: start
        ) == .released)

        let fifteen = ScreenIdleHoldPolicy.fullscreenPageDecision(
            mode: .extend15, pageHolds: true, lastInteractionAt: start, now: start.addingTimeInterval(60)
        )
        #expect(fifteen == ScreenIdleHoldDecision(holds: true, reevaluateAt: start.addingTimeInterval(15 * 60)))
        #expect(!ScreenIdleHoldPolicy.fullscreenPageDecision(
            mode: .extend15, pageHolds: true, lastInteractionAt: start, now: start.addingTimeInterval(15 * 60)
        ).holds)
    }

    // MARK: - 多个持有者

    @Test func theScreenStaysAwakeUntilTheLastOwnerLetsGo() {
        var owners: Set<String> = []
        owners = ScreenWakeLeasePolicy.updatedOwners(owners, owner: "playback", holds: true)
        owners = ScreenWakeLeasePolicy.updatedOwners(owners, owner: "transfer", holds: true)
        owners = ScreenWakeLeasePolicy.updatedOwners(owners, owner: "playback", holds: true)
        #expect(owners == ["playback", "transfer"])
        owners = ScreenWakeLeasePolicy.updatedOwners(owners, owner: "playback", holds: false)
        #expect(owners == ["transfer"])
        owners = ScreenWakeLeasePolicy.updatedOwners(owners, owner: "fullscreen", holds: false)
        #expect(owners == ["transfer"])
        owners = ScreenWakeLeasePolicy.updatedOwners(owners, owner: "transfer", holds: false)
        #expect(owners.isEmpty)

        let window = UUID()
        var ids: Set<UUID> = ScreenWakeLeasePolicy.updatedOwners([], owner: window, holds: true)
        ids = ScreenWakeLeasePolicy.updatedOwners(ids, owner: window, holds: false)
        #expect(ids.isEmpty)
    }
}
