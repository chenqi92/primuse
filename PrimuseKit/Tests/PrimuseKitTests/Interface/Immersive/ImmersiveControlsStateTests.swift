import Testing
@testable import PrimuseKit

@Suite("Immersive controls state")
struct ImmersiveControlsStateTests {
    @Test("Present and content taps reveal then hide primary controls")
    func primaryControlsToggle() {
        let presented = ImmersiveControlsState.inactive.applying(.present)
        #expect(presented.showsPrimaryControls)

        let hidden = presented.applying(.contentTap)
        #expect(!hidden.isVisible)
        #expect(!hidden.isLocked)

        #expect(hidden.applying(.contentTap).showsPrimaryControls)
    }

    @Test("Lock hides controls and content taps toggle only the unlock control")
    func lockedSurfaceOnlyRevealsUnlock() {
        let locked = ImmersiveControlsState.presented.applying(.lock)
        #expect(locked.isLocked)
        #expect(!locked.isVisible)
        #expect(!locked.showsUnlockControl)

        let revealed = locked.applying(.contentTap)
        #expect(revealed.showsUnlockControl)
        #expect(!revealed.showsPrimaryControls)

        let hiddenAgain = revealed.applying(.contentTap)
        #expect(hiddenAgain.isLocked)
        #expect(!hiddenAgain.showsUnlockControl)
        #expect(!hiddenAgain.showsPrimaryControls)

        let revealedAgain = hiddenAgain.applying(.contentTap)
        #expect(revealedAgain.showsUnlockControl)
        #expect(revealedAgain.applying(.unlock) == .presented)
    }

    @Test("Accessibility keeps unlock control visible whenever locked")
    func accessibilityKeepsUnlockControlVisible() {
        let locked = ImmersiveControlsState.inactive.applying(.lock)
        #expect(!locked.showsUnlockControl)
        #expect(locked.showsUnlockControl(keepingVisibleForAccessibility: true))
        #expect(!ImmersiveControlsState.inactive.showsUnlockControl(keepingVisibleForAccessibility: true))
        #expect(!ImmersiveControlsState.presented.showsUnlockControl(keepingVisibleForAccessibility: true))
    }

    @Test("Enabling VoiceOver after auto-hide restores unlocked primary controls")
    func accessibilityRevealRestoresAutoHiddenUnlockedControls() {
        let autoHidden = ImmersiveControlsState.presented.applying(.autoHide)
        #expect(!autoHidden.isVisible)
        #expect(!autoHidden.isLocked)

        let restored = autoHidden.revealingForAccessibility()
        #expect(restored == .presented)
        #expect(restored.showsPrimaryControls)

        // Locked surface stays locked; its unlock button is already kept visible by VoiceOver.
        let locked = ImmersiveControlsState.presented.applying(.lock)
        #expect(locked.revealingForAccessibility() == locked)
        #expect(ImmersiveControlsState.presented.revealingForAccessibility() == .presented)
    }

    @Test("Auto hide preserves the lock and dismiss resets it")
    func automaticHideAndDismiss() {
        let locked = ImmersiveControlsState.presented
            .applying(.lock)
            .applying(.contentTap)
            .applying(.autoHide)
        #expect(locked.isLocked)
        #expect(!locked.isVisible)
        #expect(locked.applying(.dismiss) == .inactive)
    }
}

@Suite("Immersive effect entry policy")
struct ImmersiveEffectEntryPolicyTests {
    @Test("Explicit TV entry keeps the saved immersive effect instead of re-asking")
    func tvLaunchKeepsSavedImmersiveEffect() {
        #expect(!ImmersiveEffectEntryPolicy.tvLaunchPresentsEffectPicker(
            isUserInitiated: true,
            savedEffectIsNative: false
        ))
    }

    @Test("Explicit TV entry with native saved opens the picker instead of doing nothing")
    func tvLaunchFromNativeOpensPicker() {
        #expect(ImmersiveEffectEntryPolicy.tvLaunchPresentsEffectPicker(
            isUserInitiated: true,
            savedEffectIsNative: true
        ))
    }

    @Test("Idle TV entry never opens the picker")
    func idleLaunchStaysPassive() {
        #expect(!ImmersiveEffectEntryPolicy.tvLaunchPresentsEffectPicker(
            isUserInitiated: false,
            savedEffectIsNative: true
        ))
        #expect(!ImmersiveEffectEntryPolicy.tvLaunchPresentsEffectPicker(
            isUserInitiated: false,
            savedEffectIsNative: false
        ))
    }

    @Test("Explicit entry with a saved effect drives a direct immersive presentation")
    func explicitEntryStartsPresentationDirectly() {
        let presentsPicker = ImmersiveEffectEntryPolicy.tvLaunchPresentsEffectPicker(
            isUserInitiated: true,
            savedEffectIsNative: false
        )
        let presentation = ImmersiveEffectEntryPolicy.initialPresentation(
            isNativeEffect: false,
            presentsEffectPicker: presentsPicker
        )
        #expect(!presentation.dismissesPlayer)
        #expect(!presentation.showsEffectPicker)
        #expect(presentation.startsPresentationWork)
    }

    @Test("Explicit native entry shows the picker over a paused stage")
    func explicitNativeEntryShowsPicker() {
        let presentsPicker = ImmersiveEffectEntryPolicy.tvLaunchPresentsEffectPicker(
            isUserInitiated: true,
            savedEffectIsNative: true
        )
        let presentation = ImmersiveEffectEntryPolicy.initialPresentation(
            isNativeEffect: true,
            presentsEffectPicker: presentsPicker
        )
        #expect(!presentation.dismissesPlayer)
        #expect(presentation.showsEffectPicker)
        #expect(!presentation.startsPresentationWork)
    }

    @Test("A requested picker remains visible for native and immersive effects")
    func requestedPickerPresentation() {
        let native = ImmersiveEffectEntryPolicy.initialPresentation(
            isNativeEffect: true,
            presentsEffectPicker: true
        )
        #expect(!native.dismissesPlayer)
        #expect(native.showsEffectPicker)
        #expect(!native.startsPresentationWork)

        let immersive = ImmersiveEffectEntryPolicy.initialPresentation(
            isNativeEffect: false,
            presentsEffectPicker: true
        )
        #expect(!immersive.dismissesPlayer)
        #expect(immersive.showsEffectPicker)
        #expect(immersive.startsPresentationWork)
    }

    @Test("Automatic presentation dismisses native mode and starts saved immersive mode")
    func automaticPresentation() {
        let native = ImmersiveEffectEntryPolicy.initialPresentation(
            isNativeEffect: true,
            presentsEffectPicker: false
        )
        #expect(native.dismissesPlayer)
        #expect(!native.showsEffectPicker)
        #expect(!native.startsPresentationWork)

        let immersive = ImmersiveEffectEntryPolicy.initialPresentation(
            isNativeEffect: false,
            presentsEffectPicker: false
        )
        #expect(!immersive.dismissesPlayer)
        #expect(!immersive.showsEffectPicker)
        #expect(immersive.startsPresentationWork)
    }
}

@Suite("Immersive presentation fallback")
struct ImmersivePresentationFallbackPolicyTests {
    @Test("Lyric-led effects remain selected without synchronized lyrics")
    func lyricsFallback() {
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "flowingLines",
            hasSynchronizedLyrics: false,
            hasArtwork: true
        ) == "flowingLines")
    }

    @Test("Artwork-dependent groups remain selected without artwork")
    func artworkFallback() {
        for selected in ["coverGallery", "auroraVeil"] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: selected,
                hasSynchronizedLyrics: true,
                hasArtwork: false
            ) == selected)
        }
    }

    @Test("Unknown stored values fall back to the cover gallery")
    func unknownValueFallback() {
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "unknown",
            hasSynchronizedLyrics: false,
            hasArtwork: false
        ) == "coverGallery")
    }

    @Test("Available content preserves the selected group")
    func preservesSelection() {
        for selected in [
            "coverGallery", "flowingLines", "radialPulse",
            "vinylDeck", "auroraVeil", "spectrumHorizon", "particleBloom",
            "albumFlow", "chladniPlate", "fireflySync", "flyBrain",
            "kineticLyrics", "watercolorStorybook", "watercolorTheater",
        ] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: selected,
                hasSynchronizedLyrics: true,
                hasArtwork: true
            ) == selected)
        }
    }

    /// 封面流(#191)有自己的存储值；旧版封面墙留下的 "coverFlow" 仍归封面墙。
    @Test("Cover Flow keeps its own value apart from the legacy coverFlow alias")
    func coverFlowIsNotTheLegacyAlias() {
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "albumFlow",
            hasSynchronizedLyrics: false,
            hasArtwork: false
        ) == "albumFlow")
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "coverFlow",
            hasSynchronizedLyrics: true,
            hasArtwork: true
        ) == "coverGallery")
    }

    @Test("Retired effects move to the closest surviving one")
    func migratesRetiredEffects() {
        for retired in ["lightRhythm", "lightField", "liquidChrome", "starryNight", "starField"] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: retired,
                hasSynchronizedLyrics: true,
                hasArtwork: true
            ) == "auroraVeil")
        }
        for retired in ["liveWaveform", "spectrum", "visualizer", "mirrorStage"] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: retired,
                hasSynchronizedLyrics: true,
                hasArtwork: true
            ) == "spectrumHorizon")
        }
        for retired in [
            "coverFlow", "cover", "deepField", "ambientBloom", "amberDust", "jadeMoss",
            "sectionIndigo", "duotone", "daylight", "ambientRefined", "editorial", "coverDriven",
        ] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: retired,
                hasSynchronizedLyrics: true,
                hasArtwork: true
            ) == "coverGallery")
        }
        for retired in ["kineticTitle", "typography", "typeWall", "lyricStage", "lyrics"] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: retired,
                hasSynchronizedLyrics: false,
                hasArtwork: true
            ) == "flowingLines")
        }
    }

    @Test("Legacy selections migrate to semantic effects")
    func migratesLegacySelection() {
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "coverWall",
            hasSynchronizedLyrics: true,
            hasArtwork: true
        ) == "coverGallery")
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "radialSpectrum",
            hasSynchronizedLyrics: true,
            hasArtwork: true
        ) == "radialPulse")
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "vinyl",
            hasSynchronizedLyrics: true,
            hasArtwork: true
        ) == "vinylDeck")
        #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
            selectedRawValue: "auroraDrift",
            hasSynchronizedLyrics: true,
            hasArtwork: true
        ) == "auroraVeil")
    }

    @Test("Artwork-dependent new groups remain selected without artwork")
    func newArtworkGroupsRemainSelected() {
        for selected in ["vinylDeck", "spectrumHorizon", "particleBloom"] {
            #expect(ImmersivePresentationFallbackPolicy.effectiveEffectRawValue(
                selectedRawValue: selected,
                hasSynchronizedLyrics: false,
                hasArtwork: false
            ) == selected)
        }
    }
}

@Suite("Now Playing landscape policy")
struct NowPlayingLandscapePolicyTests {
    @Test("Normal lyrics stay distinct from immersive lyrics")
    func lyricsModesRemainDistinct() {
        #expect(NowPlayingLandscapePolicy.mode(
            viewportWidth: 844,
            viewportHeight: 390,
            isMusicVideoActive: false,
            areLyricsVisible: true,
            areLyricsImmersive: false
        ) == .standardLyrics)

        #expect(NowPlayingLandscapePolicy.mode(
            viewportWidth: 844,
            viewportHeight: 390,
            isMusicVideoActive: false,
            areLyricsVisible: true,
            areLyricsImmersive: true
        ) == .immersiveLyrics)
    }

    @Test("Landscape music video takes presentation priority")
    func musicVideoWins() {
        #expect(NowPlayingLandscapePolicy.mode(
            viewportWidth: 844,
            viewportHeight: 390,
            isMusicVideoActive: true,
            areLyricsVisible: true,
            areLyricsImmersive: true
        ) == .musicVideo)
    }

    @Test("Portrait never selects a landscape takeover")
    func portraitUsesStandardLayout() {
        #expect(NowPlayingLandscapePolicy.mode(
            viewportWidth: 390,
            viewportHeight: 844,
            isMusicVideoActive: true,
            areLyricsVisible: true,
            areLyricsImmersive: true
        ) == .none)
    }
}

@Suite("Now Playing regular player layout policy")
struct NowPlayingPlayerLayoutPolicyTests {
    @Test("Portrait keeps the vertical composition")
    func portraitLayout() {
        #expect(NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: 393,
            viewportHeight: 852,
            prefersWideColumns: false
        ) == .portrait)
    }

    @Test("Compact-width landscape uses the short-height composition")
    func compactLandscapeLayout() {
        #expect(NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: 852,
            viewportHeight: 393,
            prefersWideColumns: false
        ) == .compactLandscape)
        #expect(NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: 667,
            viewportHeight: 375,
            prefersWideColumns: false
        ) == .compactLandscape)
    }

    @Test("Regular-width landscape keeps the two-column iPad layout")
    func wideLandscapeLayout() {
        #expect(NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: 1_366,
            viewportHeight: 1_024,
            prefersWideColumns: true
        ) == .wideLandscape)
    }

    @Test("A regular-width phone in landscape still uses the short-height composition")
    func regularWidthPhoneLandscapeStaysCompact() {
        // 16 Pro Max in landscape: regular width, compact height.
        let prefersWideColumns = NowPlayingPlayerLayoutPolicy.prefersWideColumns(
            isRegularWidth: true,
            isCompactHeight: true
        )
        #expect(prefersWideColumns == false)
        #expect(NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: 956,
            viewportHeight: 440,
            prefersWideColumns: prefersWideColumns
        ) == .compactLandscape)
    }

    @Test("An iPhone Duo inner display keeps the phone landscape skeleton instead of the tablet columns")
    func phoneRegularCanvasStaysOnPhoneSkeleton() {
        let prefersWideColumns = NowPlayingPlayerLayoutPolicy.prefersWideColumns(
            isRegularWidth: true,
            isCompactHeight: false,
            isPhone: true
        )
        #expect(prefersWideColumns == false)
        for (width, height) in [(951.0, 669.0), (890.0, 626.0)] {
            #expect(NowPlayingPlayerLayoutPolicy.mode(
                viewportWidth: width,
                viewportHeight: height,
                prefersWideColumns: prefersWideColumns
            ) == .compactLandscape)
        }
        // 内屏竖握仍是竖版。
        #expect(NowPlayingPlayerLayoutPolicy.mode(
            viewportWidth: 669,
            viewportHeight: 951,
            prefersWideColumns: prefersWideColumns
        ) == .portrait)
    }

    @Test("Cover, lyrics and full-screen lyrics share the landscape skeleton; video does not")
    func landscapeSkeletonCoversEveryLyricsMode() {
        for mode in [NowPlayingLandscapeMode.none, .standardLyrics, .immersiveLyrics] {
            #expect(NowPlayingPlayerLayoutPolicy.usesLandscapeSkeleton(
                layoutMode: .compactLandscape,
                landscapeMode: mode
            ))
            #expect(NowPlayingPlayerLayoutPolicy.usesLandscapeSkeleton(
                layoutMode: .wideLandscape,
                landscapeMode: mode
            ) == false)
        }
        #expect(NowPlayingPlayerLayoutPolicy.usesLandscapeSkeleton(
            layoutMode: .compactLandscape,
            landscapeMode: .musicVideo
        ) == false)
    }

    @Test("A tablet in landscape still opts into the wide columns")
    func tabletLandscapePrefersWideColumns() {
        #expect(NowPlayingPlayerLayoutPolicy.prefersWideColumns(
            isRegularWidth: true,
            isCompactHeight: false
        ))
        #expect(NowPlayingPlayerLayoutPolicy.prefersWideColumns(
            isRegularWidth: false,
            isCompactHeight: false
        ) == false)
    }
}

@Suite("Lyrics background tap policy")
struct LyricsBackgroundTapPolicyTests {
    @Test("Unused lyric space can switch the normal surface")
    func unusedSpaceIsHandled() {
        #expect(LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 1
        ))
    }

    @Test("A lyric row tap is not also treated as a background tap")
    func rowTapIsSuppressed() {
        #expect(!LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 0.04
        ))
    }

    @Test("Pinching, and the transcript panel of spoken word without text, do not switch surfaces")
    func nonTapInteractionsAreIgnored() {
        #expect(!LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: true,
            rowTapTimeDistance: 1
        ))
        #expect(!LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: false,
            isPinching: false,
            rowTapTimeDistance: 1
        ))
    }

    @Test("The no-lyrics page returns to the artwork, but not through its scrape button")
    func noLyricsPageReturnsToArtwork() {
        #expect(LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 1
        ))
        #expect(!LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: -0.02
        ))
    }

    @Test("A tap that stops or just follows a scroll is not a background tap")
    func scrollTapIsSuppressed() {
        #expect(!LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 1,
            timeSinceUserScroll: 0.1
        ))
        #expect(LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 1,
            timeSinceUserScroll: 2
        ))
    }

    @Test("Releasing a long press is not a background tap")
    func longPressReleaseIsSuppressed() {
        #expect(!LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 1,
            timeSinceLongPress: 1.5
        ))
        #expect(LyricsBackgroundTapPolicy.shouldHandle(
            showsLyricsSurface: true,
            isPinching: false,
            rowTapTimeDistance: 1,
            timeSinceLongPress: 30
        ))
    }
}
