import Foundation
import Testing
@testable import PrimuseKit

@Suite("Now Playing visual activity policy")
struct NowPlayingVisualActivityPolicyTests {
    @Test("Active playback enables all requested visual work")
    func activePlayback() {
        let policy = NowPlayingVisualActivityPolicy(
            isSceneActive: true,
            isPlaying: true,
            usesRealtimeSpectrum: true,
            reduceMotion: false
        )

        #expect(policy.shouldRunVisualizer)
        #expect(policy.shouldRunStageClock)
        #expect(policy.shouldAnimateStage)
        #expect(policy.shouldPollLyrics)
        #expect(policy.shouldRunWordTimeline)
    }

    @Test("Inactive scenes stop every visual clock without changing playback")
    func inactiveScene() {
        let policy = NowPlayingVisualActivityPolicy(
            isSceneActive: false,
            isPlaying: true,
            usesRealtimeSpectrum: true,
            reduceMotion: false
        )

        #expect(!policy.shouldRunVisualizer)
        #expect(!policy.shouldRunStageClock)
        #expect(!policy.shouldAnimateStage)
        #expect(!policy.shouldPollLyrics)
        #expect(!policy.shouldRunWordTimeline)
        #expect(policy.isPlaying)
    }

    @Test("Paused playback keeps the scene active but stops playback visuals")
    func pausedPlayback() {
        let policy = NowPlayingVisualActivityPolicy(
            isSceneActive: true,
            isPlaying: false,
            usesRealtimeSpectrum: true,
            reduceMotion: false
        )

        #expect(!policy.shouldRunVisualizer)
        #expect(!policy.shouldRunStageClock)
        #expect(!policy.shouldPollLyrics)
        #expect(!policy.shouldRunWordTimeline)
    }

    @Test("Non-spectrum effects do not acquire the visualizer")
    func effectWithoutSpectrum() {
        let policy = NowPlayingVisualActivityPolicy(
            isSceneActive: true,
            isPlaying: true,
            usesRealtimeSpectrum: false,
            reduceMotion: false
        )

        #expect(!policy.shouldRunVisualizer)
        #expect(policy.shouldRunStageClock)
        #expect(policy.shouldPollLyrics)
    }

    @Test("Reduce Motion retains position clocks but removes motion timelines")
    func reduceMotion() {
        let policy = NowPlayingVisualActivityPolicy(
            isSceneActive: true,
            isPlaying: true,
            usesRealtimeSpectrum: true,
            reduceMotion: true
        )

        #expect(policy.shouldRunVisualizer)
        #expect(policy.shouldRunStageClock)
        #expect(!policy.shouldAnimateStage)
        #expect(policy.shouldPollLyrics)
        #expect(!policy.shouldRunWordTimeline)
    }

    @Test("Visual work resumes from policy state after scene reactivation")
    func sceneReactivation() {
        let active = NowPlayingVisualActivityPolicy(
            isSceneActive: true,
            isPlaying: true,
            usesRealtimeSpectrum: true,
            reduceMotion: false
        )
        let inactive = NowPlayingVisualActivityPolicy(
            isSceneActive: false,
            isPlaying: true,
            usesRealtimeSpectrum: true,
            reduceMotion: false
        )

        #expect(active.shouldRunVisualizer)
        #expect(!inactive.shouldRunVisualizer)
        #expect(active.shouldRunVisualizer)
        #expect(active.shouldPollLyrics)
    }

    @Test("Artwork ambient motion uses a bounded low-frequency clock")
    func artworkAmbientMotion() {
        let policy = ambientPolicy(paletteVibrancy: 0.75)

        #expect(policy.shouldAnimate)
        #expect(policy.minimumInterval == 1.0 / 12.0)
        #expect(policy.cycleDuration >= 24)
        #expect(policy.cycleDuration <= 30)
        #expect(policy.motionAmplitude > 0.018)
        #expect(policy.motionAmplitude <= 0.034)
    }

    @Test("Ambient motion stops without changing its static palette")
    func artworkAmbientMotionStopsWhenNotPresented() {
        let active = ambientPolicy()

        #expect(!ambientPolicy(active, isVisible: false).shouldAnimate)
        #expect(!ambientPolicy(active, isSceneActive: false).shouldAnimate)
        #expect(!ambientPolicy(active, isPlaying: false).shouldAnimate)
        #expect(!ambientPolicy(active, hasArtworkPalette: false).shouldAnimate)
        #expect(!ambientPolicy(active, isAmbientVisible: false).shouldAnimate)
        #expect(ambientPolicy(active, isPlaying: false).minimumInterval == nil)
        #expect(ambientPolicy(active, isPlaying: false).motionAmplitude > 0)
        #expect(ambientPolicy(active, isAmbientVisible: false).motionAmplitude == 0)
    }

    @Test("Ambient motion honors accessibility and thermal limits")
    func artworkAmbientMotionResourceLimits() {
        let active = ambientPolicy()

        #expect(!ambientPolicy(active, reduceMotion: true).shouldAnimate)
        #expect(!ambientPolicy(active, thermalCondition: .serious).shouldAnimate)
        #expect(!ambientPolicy(active, thermalCondition: .critical).shouldAnimate)
    }

    @Test("Low Power Mode slows the ambient field down instead of stopping it")
    func artworkAmbientMotionLowPowerTier() {
        let lowPower = ambientPolicy(ambientPolicy(), isLowPowerModeEnabled: true)

        #expect(lowPower.shouldAnimate)
        #expect(lowPower.minimumInterval == 1.0 / 8.0)
        #expect(!ambientPolicy(lowPower, thermalCondition: .serious).shouldAnimate)
        #expect(!ambientPolicy(lowPower, reduceMotion: true).shouldAnimate)
    }

    @Test("Backdrop power tier: Low Power Mode counts as warm, hotter states win")
    func backdropPowerTier() {
        #expect(PlayerBackdropPowerPolicy.condition(thermal: .nominal, isLowPowerModeEnabled: false) == .nominal)
        #expect(PlayerBackdropPowerPolicy.condition(thermal: .nominal, isLowPowerModeEnabled: true) == .fair)
        #expect(PlayerBackdropPowerPolicy.condition(thermal: .fair, isLowPowerModeEnabled: true) == .fair)
        #expect(PlayerBackdropPowerPolicy.condition(thermal: .serious, isLowPowerModeEnabled: true) == .serious)
        #expect(PlayerBackdropPowerPolicy.condition(thermal: .critical, isLowPowerModeEnabled: false) == .critical)
        #expect(ArtworkThermalCondition(ProcessInfo.ThermalState.fair) == .fair)
        #expect(ArtworkThermalCondition(ProcessInfo.ThermalState.serious) == .serious)
    }

    @Test("Fair thermal conditions lower ambient update frequency without shifting the field")
    func artworkAmbientMotionFairThermalTier() {
        let nominal = ambientPolicy(paletteVibrancy: 1)
        let fair = ambientPolicy(nominal, thermalCondition: .fair)

        #expect(fair.shouldAnimate)
        #expect(fair.minimumInterval == 1.0 / 8.0)
        #expect(fair.motionAmplitude == nominal.motionAmplitude)
    }

    @Test("Dark ambient overlay bounds bright artwork and increases contrast on request")
    func artworkAmbientContrastProtection() {
        let normal = NowPlayingAmbientLegibilityPolicy.darkOverlay(
            paletteLuminance: 0.78,
            primaryOpacity: 0.88,
            secondaryOpacity: 0.62,
            usesIncreasedContrast: false
        )
        let increased = NowPlayingAmbientLegibilityPolicy.darkOverlay(
            paletteLuminance: 0.78,
            primaryOpacity: 0.88,
            secondaryOpacity: 0.62,
            usesIncreasedContrast: true
        )

        let afterPrimary = 0.012 * (1 - 0.88) + 0.78 * 0.88
        let estimatedField = afterPrimary * (1 - 0.62) + 0.78 * 0.62
        let protectedField = estimatedField * (1 - normal.topOpacity)
        let secondaryLabel = 0.72 + protectedField * 0.28
        let secondaryLabelContrast = (secondaryLabel + 0.05) / (protectedField + 0.05)
        #expect(protectedField <= 0.126)
        #expect(secondaryLabelContrast >= 4.5)
        #expect(increased.topOpacity > normal.topOpacity)
        #expect(normal.bottomOpacity >= normal.topOpacity)
    }

    @Test("Light ambient strength keeps the default look up to the default value")
    func lightAmbientKeepsDefaultBelowDefaultStrength() {
        for strength in [0.0, 0.4, 0.7] {
            let levels = NowPlayingLightAmbientPolicy.levels(
                atDefault: Self.lightDefault, vivid: Self.lightVivid, strength: strength, defaultStrength: 0.7,
                primaryLuma: 0.6, secondaryLuma: 0.6, usesIncreasedContrast: false
            )
            #expect(levels == Self.lightDefault)
        }
    }

    @Test("Light ambient strength reaches the vivid look for light palettes")
    func lightAmbientReachesVividForLightPalettes() {
        // 浅黄、浅青这类封面色:加浓到底最暗处仍然够亮。
        let levels = NowPlayingLightAmbientPolicy.levels(
            atDefault: Self.lightDefault, vivid: Self.lightVivid, strength: 1, defaultStrength: 0.7,
            primaryLuma: 0.82, secondaryLuma: 0.78, usesIncreasedContrast: false
        )
        #expect(abs(levels.primaryOpacity - Self.lightVivid.primaryOpacity) < 0.0001)
        #expect(abs(levels.secondaryOpacity - Self.lightVivid.secondaryOpacity) < 0.0001)
        #expect(abs(levels.overlayBottomOpacity - Self.lightVivid.overlayBottomOpacity) < 0.0001)
        let halfway = NowPlayingLightAmbientPolicy.levels(
            atDefault: Self.lightDefault, vivid: Self.lightVivid, strength: 0.85, defaultStrength: 0.7,
            primaryLuma: 0.82, secondaryLuma: 0.78, usesIncreasedContrast: false
        )
        #expect(abs(halfway.primaryOpacity - 0.581) < 0.001)
    }

    @Test("Light ambient strength stops before dark artwork colors hide dark text")
    func lightAmbientProtectsDarkTextOnDeepPalettes() {
        for shade in [0.07, 0.24, 0.4, 0.55] {
            for contrast in [false, true] {
                let levels = NowPlayingLightAmbientPolicy.levels(
                    atDefault: Self.lightDefault, vivid: Self.lightVivid, strength: 1, defaultStrength: 0.7,
                    primaryLuma: shade, secondaryLuma: shade, usesIncreasedContrast: contrast
                )
                let floor = min(
                    NowPlayingLightAmbientPolicy.minimumLuma(usesIncreasedContrast: contrast),
                    NowPlayingLightAmbientPolicy.darkestLuma(Self.lightDefault, primaryLuma: shade, secondaryLuma: shade)
                )
                #expect(NowPlayingLightAmbientPolicy.darkestLuma(levels, primaryLuma: shade, secondaryLuma: shade) >= floor - 0.0005)
                // 只会比默认更浓,不会反过来变淡。
                #expect(levels.primaryOpacity >= Self.lightDefault.primaryOpacity - 0.0001)
                #expect(levels.overlayBottomOpacity <= Self.lightDefault.overlayBottomOpacity + 0.0001)
            }
        }
    }

    @Test("A red cover still gets visibly richer, a deep navy one less so")
    func lightAmbientBoostScalesWithPaletteLightness() {
        // 红主色(编码亮度约 0.24)配青色副色:能加浓一截,但到不了拉满的样子。
        let red = NowPlayingLightAmbientPolicy.levels(
            atDefault: Self.lightDefault, vivid: Self.lightVivid, strength: 1, defaultStrength: 0.7,
            primaryLuma: 0.24, secondaryLuma: 0.54, usesIncreasedContrast: false
        )
        #expect(red.primaryOpacity > Self.lightDefault.primaryOpacity + 0.12)
        #expect(red.primaryOpacity < Self.lightVivid.primaryOpacity)
        let navy = NowPlayingLightAmbientPolicy.levels(
            atDefault: Self.lightDefault, vivid: Self.lightVivid, strength: 1, defaultStrength: 0.7,
            primaryLuma: 0.07, secondaryLuma: 0.07, usesIncreasedContrast: false
        )
        #expect(navy.primaryOpacity < red.primaryOpacity)
    }

    private static let lightDefault = NowPlayingLightAmbientLevels(
        primaryOpacity: 0.322, secondaryOpacity: 0.224, overlayTopOpacity: 0.24, overlayBottomOpacity: 0.10
    )
    private static let lightVivid = NowPlayingLightAmbientLevels(
        primaryOpacity: 0.84, secondaryOpacity: 0.62, overlayTopOpacity: 0.06, overlayBottomOpacity: 0
    )

    @Test("Animated artwork requires an active visible hero and system permission")
    func animatedArtworkPolicy() {
        let active = ArtworkAnimationPolicy(
            isEnabled: true,
            presentationRole: .animatedHero,
            isVisible: true,
            isSceneActive: true,
            requiresPlayback: true,
            isPlaying: true,
            reduceMotion: false,
            playAnimatedImages: true,
            isLowPowerModeEnabled: false,
            thermalCondition: .nominal
        )

        #expect(active.shouldAnimate)
        #expect(active.displayMode == .playing)
        #expect(active.displayMode.preservesDynamicArtwork)
        #expect(!policy(active, role: .staticFirstFrame).shouldAnimate)
        #expect(policy(active, role: .staticFirstFrame).displayMode == .stopped)
        #expect(!policy(active, isVisible: false).shouldAnimate)
        #expect(policy(active, isVisible: false).displayMode == .stopped)
        #expect(!policy(active, isSceneActive: false).shouldAnimate)
        #expect(policy(active, isSceneActive: false).displayMode == .stopped)
        #expect(!policy(active, isPlaying: false).shouldAnimate)
        #expect(policy(active, isPlaying: false).displayMode == .pausedOnCurrentFrame)
        #expect(policy(active, isPlaying: false).displayMode.preservesDynamicArtwork)
        #expect(!policy(active, reduceMotion: true).shouldAnimate)
        #expect(policy(active, reduceMotion: true).displayMode == .stillFrame)
        #expect(!policy(active, playAnimatedImages: false).shouldAnimate)
        #expect(policy(active, playAnimatedImages: false).displayMode == .stillFrame)
        #expect(!policy(active, isLowPowerModeEnabled: true).shouldAnimate)
        #expect(policy(active, isLowPowerModeEnabled: true).displayMode == .stillFrame)
        #expect(!policy(active, thermalCondition: .serious).shouldAnimate)
        #expect(policy(active, thermalCondition: .serious).displayMode == .stillFrame)
        #expect(policy(active, isPlaying: false, isLowPowerModeEnabled: true).displayMode == .stillFrame)
        #expect(!policy(active, isEnabled: false).displayMode.preservesDynamicArtwork)
    }

    @Test("Album detail animation does not depend on audio playback")
    func albumDetailAnimationPolicy() {
        let policy = ArtworkAnimationPolicy(
            isEnabled: true,
            presentationRole: .animatedHero,
            isVisible: true,
            isSceneActive: true,
            requiresPlayback: false,
            isPlaying: false,
            reduceMotion: false,
            playAnimatedImages: true,
            isLowPowerModeEnabled: false,
            thermalCondition: .fair
        )

        #expect(policy.shouldAnimate)
    }

    @Test("Remote animation fetch respects constrained and unmetered policies")
    func animationFetchPolicy() {
        let unmetered = ArtworkAnimationFetchPolicy(
            isEnabled: true,
            presentationRole: .animatedHero,
            isVisible: true,
            isReachable: true,
            isExpensive: false,
            isConstrained: false,
            isOnUnmeteredNetwork: true,
            unmeteredOnly: true,
            isLowPowerModeEnabled: false,
            thermalCondition: .nominal
        )
        #expect(unmetered.shouldFetchRemoteAnimation)

        let constrained = ArtworkAnimationFetchPolicy(
            isEnabled: true,
            presentationRole: .animatedHero,
            isVisible: true,
            isReachable: true,
            isExpensive: false,
            isConstrained: true,
            isOnUnmeteredNetwork: true,
            unmeteredOnly: true,
            isLowPowerModeEnabled: false,
            thermalCondition: .nominal
        )
        #expect(!constrained.shouldFetchRemoteAnimation)

        let cellular = ArtworkAnimationFetchPolicy(
            isEnabled: true,
            presentationRole: .animatedHero,
            isVisible: true,
            isReachable: true,
            isExpensive: true,
            isConstrained: false,
            isOnUnmeteredNetwork: false,
            unmeteredOnly: true,
            isLowPowerModeEnabled: false,
            thermalCondition: .nominal
        )
        #expect(!cellular.shouldFetchRemoteAnimation)
    }

    @Test("Lyrics remain active in foreground and inactive app-switcher transition, stopping only in background or dormancy")
    func lyricsForegroundAndBackgroundSyncEligibility() {
        #expect(NowPlayingLyricsBackgroundSyncPolicy.isSceneActiveForLyrics(isSceneForeground: true, isPlayerDormant: false))
        #expect(!NowPlayingLyricsBackgroundSyncPolicy.isSceneActiveForLyrics(isSceneForeground: true, isPlayerDormant: true))
        #expect(!NowPlayingLyricsBackgroundSyncPolicy.isSceneActiveForLyrics(isSceneForeground: false, isPlayerDormant: false))

        #expect(NowPlayingLyricsBackgroundSyncPolicy.shouldTrackLinesInBackground(
            isLyricsSceneActive: false, isFollowingPlayback: true, isPlaying: true, hasSynchronizedLyrics: true
        ))
        #expect(!NowPlayingLyricsBackgroundSyncPolicy.shouldTrackLinesInBackground(
            isLyricsSceneActive: true, isFollowingPlayback: true, isPlaying: true, hasSynchronizedLyrics: true
        ))
        #expect(!NowPlayingLyricsBackgroundSyncPolicy.shouldTrackLinesInBackground(
            isLyricsSceneActive: false, isFollowingPlayback: true, isPlaying: false, hasSynchronizedLyrics: true
        ))
        #expect(!NowPlayingLyricsBackgroundSyncPolicy.shouldTrackLinesInBackground(
            isLyricsSceneActive: false, isFollowingPlayback: false, isPlaying: true, hasSynchronizedLyrics: true
        ))
    }

    @Test("Background lyrics line sync sleeps until the next line or interlude boundary and stops at end of song")
    func backgroundWakeDelayFollowsLineAndInterludeBoundaries() {
        let lines = [
            LyricLine(id: "l1", timestamp: 2.0, text: "微风吹过山岗的晨光"),
            LyricLine(id: "l2", timestamp: 6.0, text: "远处的钟声轻轻回响"),
            LyricLine(id: "l3", timestamp: 24.0, text: "穿过林间薄雾的小径"),
        ]

        // At t = 2.5s with 0.25s lookahead (targetTime = 2.75s), next line is at 6.0s -> ~3.27s wait.
        let delayToSecond = NowPlayingLyricsBackgroundSyncPolicy.nextBackgroundWakeDelay(
            in: lines, at: 2.5, lookahead: 0.25, showsInterludes: false
        )
        #expect(delayToSecond != nil)
        #expect(abs((delayToSecond ?? 0) - 3.27) < 0.05)

        // At 2x playback rate, wall-clock sleep scales down proportionally.
        let doubleRateDelay = NowPlayingLyricsBackgroundSyncPolicy.nextBackgroundWakeDelay(
            in: lines, at: 2.5, lookahead: 0.25, showsInterludes: false, playbackRate: 2.0
        )
        #expect(doubleRateDelay != nil)
        #expect(abs((doubleRateDelay ?? 0) - 1.645) < 0.05)

        // Long gap between 6.0s and 24.0s triggers an interlude activation before 24.0s when interludes are enabled.
        let interludeDelay = NowPlayingLyricsBackgroundSyncPolicy.nextBackgroundWakeDelay(
            in: lines, at: 6.5, lookahead: 0.25, showsInterludes: true
        )
        let directLineDelay = NowPlayingLyricsBackgroundSyncPolicy.nextBackgroundWakeDelay(
            in: lines, at: 6.5, lookahead: 0.25, showsInterludes: false
        )
        #expect((interludeDelay ?? .infinity) < (directLineDelay ?? 0))

        // After the final line starts, background task finishes cleanly instead of polling.
        let afterFinal = NowPlayingLyricsBackgroundSyncPolicy.nextBackgroundWakeDelay(
            in: lines, at: 25.0, lookahead: 0.25, showsInterludes: true
        )
        #expect(afterFinal == nil)
    }

    @Test("Foreground lyrics scheduler wakes right at upcoming line boundary and caps idle checks at 0.25s")
    func foregroundWakeDelaySnapsToBoundaryAndCapsIdleInterval() {
        let lines = [
            LyricLine(id: "l1", timestamp: 2.0, text: "第一句"),
            LyricLine(id: "l2", timestamp: 5.0, text: "第二句"),
        ]
        // Far from boundary (t = 2.5s, next target = 4.75s): capped at 0.25s for seek responsiveness.
        let idleWait = LyricsForegroundSchedulePolicy.nextWakeDelay(
            in: lines, at: 2.5, lookahead: 0.25, showsInterludes: false
        )
        #expect(abs(idleWait - 0.25) < 1e-6)

        // Close to boundary (t = 4.69s, lookahead 0.25s -> change at 4.75s -> 0.06s + 0.004s): wakes right on time.
        let boundaryWait = LyricsForegroundSchedulePolicy.nextWakeDelay(
            in: lines, at: 4.69, lookahead: 0.25, showsInterludes: false
        )
        #expect(abs(boundaryWait - 0.064) < 0.005)
    }

    @Test("Word-level line motion activity pauses before lead-in and after settle tail instead of spinning 60Hz when static")
    func karaokeLineMotionActivityPausesOutsideActiveWindow() {
        let syllables = [
            LyricSyllable(text: "星", start: 2.0, end: 2.4),
            LyricSyllable(text: "河", start: 2.4, end: 2.8),
        ]
        let beforeStart = KaraokeLineMotionActivityPolicy.evaluate(
            syllables: syllables, at: 1.2, deactivationTime: 6.0, holdsCompletedFillOnDeactivation: true,
            showsLift: true, showsGlow: true, showsWave: false
        )
        #expect(!beforeStart.isAnimating)

        let duringSweep = KaraokeLineMotionActivityPolicy.evaluate(
            syllables: syllables, at: 2.3, deactivationTime: 6.0, holdsCompletedFillOnDeactivation: true,
            showsLift: true, showsGlow: true, showsWave: false
        )
        #expect(duringSweep.isAnimating)

        // 2.8s sungEnd + 0.52s settle/glow tail = 3.32s; by 3.6s the line is 100% static until the next line at 6.0s.
        let afterSettle = KaraokeLineMotionActivityPolicy.evaluate(
            syllables: syllables, at: 3.6, deactivationTime: 6.0, holdsCompletedFillOnDeactivation: true,
            showsLift: true, showsGlow: true, showsWave: false
        )
        #expect(!afterSettle.isAnimating)
    }

    private func policy(
        _ base: ArtworkAnimationPolicy,
        isEnabled: Bool? = nil,
        role: ArtworkPresentationRole? = nil,
        isVisible: Bool? = nil,
        isSceneActive: Bool? = nil,
        isPlaying: Bool? = nil,
        reduceMotion: Bool? = nil,
        playAnimatedImages: Bool? = nil,
        isLowPowerModeEnabled: Bool? = nil,
        thermalCondition: ArtworkThermalCondition? = nil
    ) -> ArtworkAnimationPolicy {
        ArtworkAnimationPolicy(
            isEnabled: isEnabled ?? base.isEnabled,
            presentationRole: role ?? base.presentationRole,
            isVisible: isVisible ?? base.isVisible,
            isSceneActive: isSceneActive ?? base.isSceneActive,
            requiresPlayback: base.requiresPlayback,
            isPlaying: isPlaying ?? base.isPlaying,
            reduceMotion: reduceMotion ?? base.reduceMotion,
            playAnimatedImages: playAnimatedImages ?? base.playAnimatedImages,
            isLowPowerModeEnabled: isLowPowerModeEnabled ?? base.isLowPowerModeEnabled,
            thermalCondition: thermalCondition ?? base.thermalCondition
        )
    }

    private func ambientPolicy(
        hasArtworkPalette: Bool = true,
        isAmbientVisible: Bool = true,
        isVisible: Bool = true,
        isSceneActive: Bool = true,
        isPlaying: Bool = true,
        reduceMotion: Bool = false,
        isLowPowerModeEnabled: Bool = false,
        thermalCondition: ArtworkThermalCondition = .nominal,
        paletteVibrancy: Double = 0.6
    ) -> NowPlayingAmbientMotionPolicy {
        NowPlayingAmbientMotionPolicy(
            hasArtworkPalette: hasArtworkPalette,
            isAmbientVisible: isAmbientVisible,
            isVisible: isVisible,
            isSceneActive: isSceneActive,
            isPlaying: isPlaying,
            reduceMotion: reduceMotion,
            isLowPowerModeEnabled: isLowPowerModeEnabled,
            thermalCondition: thermalCondition,
            paletteVibrancy: paletteVibrancy
        )
    }

    private func ambientPolicy(
        _ base: NowPlayingAmbientMotionPolicy,
        hasArtworkPalette: Bool? = nil,
        isAmbientVisible: Bool? = nil,
        isVisible: Bool? = nil,
        isSceneActive: Bool? = nil,
        isPlaying: Bool? = nil,
        reduceMotion: Bool? = nil,
        isLowPowerModeEnabled: Bool? = nil,
        thermalCondition: ArtworkThermalCondition? = nil,
        paletteVibrancy: Double? = nil
    ) -> NowPlayingAmbientMotionPolicy {
        ambientPolicy(
            hasArtworkPalette: hasArtworkPalette ?? base.hasArtworkPalette,
            isAmbientVisible: isAmbientVisible ?? base.isAmbientVisible,
            isVisible: isVisible ?? base.isVisible,
            isSceneActive: isSceneActive ?? base.isSceneActive,
            isPlaying: isPlaying ?? base.isPlaying,
            reduceMotion: reduceMotion ?? base.reduceMotion,
            isLowPowerModeEnabled: isLowPowerModeEnabled ?? base.isLowPowerModeEnabled,
            thermalCondition: thermalCondition ?? base.thermalCondition,
            paletteVibrancy: paletteVibrancy ?? base.paletteVibrancy
        )
    }
}
