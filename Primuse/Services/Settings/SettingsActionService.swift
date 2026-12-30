import Foundation
import PrimuseKit

struct SettingStatus {
    var value: String?
    var reason: String?
    var spokenDescription: String { [value, reason].compactMap { $0 }.joined(separator: ". ") }
}

enum SettingsActionError: LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self { case .unavailable(let message): message }
    }
}

@MainActor
struct SettingsActionService {
    let playback: PlaybackSettingsStore
    var defaults: UserDefaults = .standard
    var effects: AudioEffectsService? = nil
    var showsIntelligence = true

    nonisolated static let toggleIDs: Set<String> = [
        "playback.matchSampleRate", "playback.matchSampleRateWithinAlbum", "playback.exclusiveOutput",
        "playback.coreAudioDirectHAL",
        "playback.autoContinueSimilar", "playback.previousRestarts", "playback.queueKeepsOrder", "playback.gapless", "playback.crossfade",
        "playback.skipLeadingSilence", "playback.skipTrailingSilence", "playback.keepAlbums", "playback.replayGain",
        "playback.spatialAudio", "playback.headTracking", "lyrics.lockScreen", "playback.lockScreenLike",
        "playback.mixWithOthers", "playback.appVolume", "playback.autoplayOnLaunch", "playback.rememberPositionOnLaunch",
        "playback.opensNowPlayingOnPlay", "playback.musicVideoStartsFullScreen", "playback.smartNudges",
        "storage.audioCacheEnabled", "playback.priorityMode", "playback.memoryBuffer",
        "effects.chain", "effects.reverb", "effects.compressor",
        "lyrics.exploreWordTiming", "appearance.activityStatus", "lyrics.translationEnabled",
        "lyrics.bundledTranslation", "lyrics.romanizationAutoGenerate", "lyrics.simulatedWordTiming",
        "lyrics.tapToSeek", "lyrics.browseTimeline", "lyrics.singAlongButton", "lyrics.blurInactive", "lyrics.interludeDots",
        "lyrics.sourceBadge", "lyrics.menuBar", "lyrics.desktopClickThrough", "lyrics.island",
        "lyrics.islandAlwaysOnTop", "lyrics.islandCompactMenuBar", "lyrics.islandSystemStatus",
        "appearance.lyricsMotion",
        "appearance.volumeBar", "appearance.playerAlbumInSubtitle", "player.hidesGrabber",
        "appearance.artworkLyrics", "appearance.playerProgressGlow", "appearance.playerProgressArtworkColors",
        "appearance.replayGainBadge", "player.tapArtworkOpensLyrics", "player.swipeArtworkChangesTrack", "library.showRowNumbers",
        "player.keepScreenAwake", "player.keepScreenAwakeOutsideImmersive", "player.keepScreenAwakeChargingOnly",
        "player.pinMiniPlayer",
        "playback.spokenWordSmartRewind", "playback.spokenWordSmartSpeed", "playback.spokenWordVoiceBoost",
        "playback.musicHaptics"
    ]
    nonisolated static let readableIDs = toggleIDs.union([
        "playback.outputMode", "playback.dsdMode", "playback.crossfadeMode", "playback.crossfadeDuration",
        "playback.replayGainMode", "playback.speed", "playback.pitch", "playback.varispeedMode", "storage.audioCacheLimit", "playback.prewarmQueue",
        "lyrics.translationTarget", "lyrics.translationMode", "about.version", "about.build"
    ])
    private static let effectsOnly: Set<String> = [
        "playback.matchSampleRate", "playback.matchSampleRateWithinAlbum", "playback.crossfade",
        "playback.crossfadeMode", "playback.crossfadeDuration", "playback.skipLeadingSilence",
        "playback.skipTrailingSilence", "playback.keepAlbums", "playback.savedTransitions",
        "playback.spatialAudio", "playback.headTracking", "playback.speed", "playback.resetSpeed",
        "playback.pitch", "playback.varispeedMode", "playback.musicHaptics"
    ]
    private static let classicHomeSectionIDs: Set<String> = [
        "home.albumPick", "home.order", "home.continueSpaces", "home.macOverview", "home.macPipeline",
        "home.startListening", "home.forYou", "home.recentlyAdded", "home.continueListening",
        "home.radio", "home.audiobooks", "home.podcasts", "home.topArtists"
    ]

    func status(for id: String) -> SettingStatus {
        var value: String?
        if let enabled = booleanValue(for: id) {
            value = SettingsStrings.text(enabled ? "Enabled" : "Disabled")
        } else {
            switch id {
            case "playback.outputMode": value = playback.outputMode.displayName
            case "playback.dsdMode": value = playback.dsdPlaybackMode.displayName
            case "playback.crossfadeMode": value = playback.crossfadeMode.displayName
            case "playback.crossfadeDuration": value = String(format: "%.0f s", playback.crossfadeDuration)
            case "playback.replayGainMode": value = playback.replayGainMode.displayName
            case "playback.speed": value = String(format: "%.2f×", effectivePlaybackRate)
            case "playback.pitch":
                value = PlaybackPitchPolicy.signedLabel(effectivePitchSemitones)
                    ?? String(localized: "karaoke_key_original")
            case "playback.varispeedMode":
                value = playback.speedPitchMode == .varispeed && playback.outputMode == .effects
                    ? VarispeedPolicy.signedPercentLabel(forRate: playback.varispeedRate)
                    : VarispeedText.modeTitle(.independent)
            case "playback.prewarmQueue": value = String(playback.prewarmQueueCount)
            case "storage.audioCacheLimit":
                value = playback.audioCacheLimitBytes == AudioCacheLimitPolicy.unlimitedBytes
                    ? String(localized: "smart_limit_placeholder")
                    : ByteCountFormatter.string(fromByteCount: playback.audioCacheLimitBytes, countStyle: .binary)
            case "lyrics.translationTarget":
                let code = LyricsTranslationSettingsStore.shared.targetLanguageCode
                value = Locale.current.localizedString(forIdentifier: code) ?? code
            case "lyrics.translationMode":
                switch LyricsTranslationSettingsStore.shared.mode {
                case .baidu:
                    value = String(localized: "lyrics_translation_mode_baidu")
                case .intelligentWithSystemFallback where showsIntelligence:
                    value = String(localized: "lyrics_translation_mode_intelligent")
                case .system, .intelligentWithSystemFallback:
                    value = String(localized: "lyrics_translation_mode_system")
                }
            case "about.version": value = Bundle.main.appVersion
            case "about.build": value = Bundle.main.appBuildNumber
            default: break
            }
        }
        return SettingStatus(value: value, reason: unavailableReason(for: id))
    }

    var effectivePlaybackRate: Float { playback.outputMode == .highFidelity ? 1 : playback.playbackRate }
    var effectivePitchSemitones: Int { playback.outputMode == .highFidelity ? 0 : playback.pitchSemitones }

    func unavailableReason(for id: String) -> String? {
        if id == "player.swipeArtworkChangesTrack", NowPlayingCarouselConfiguration.handlesArtworkSwipe(
            enabled: preference(NowPlayingCarouselConfiguration.enabledStorageKey, fallback: NowPlayingCarouselConfiguration.enabledByDefault),
            storage: defaults.string(forKey: NowPlayingCarouselConfiguration.storageKey) ?? ""
        ) {
            return String(localized: "player_swipe_artwork_carousel_active")
        }
        var needsEffects = Self.effectsOnly.contains(id) || id.hasPrefix("effects.") || id == "page.effects"
        #if os(macOS)
        needsEffects = needsEffects || id == "playback.gapless"
        #endif
        if needsEffects, playback.outputMode == .highFidelity {
            return String(format: SettingsStrings.text("Unavailable in High Fidelity mode. Change the output mode in %@."), SettingsPage.playback.title)
        }
        #if os(macOS)
        if id.hasPrefix("effects."), id != "effects.chain", !playback.effectChainEnabled {
            return SettingsStrings.text("Enable the effects chain to adjust this setting.")
        }
        #endif
        if ["playback.crossfadeMode", "playback.crossfadeDuration", "playback.keepAlbums"].contains(id), !playback.crossfadeEnabled {
            return SettingsStrings.text("Enable crossfade to adjust this setting.")
        }
        if id == "playback.coreAudioDirectHAL", playback.outputMode != .highFidelity {
            return String(format: SettingsStrings.text("Available only in High Fidelity mode. Change the output mode in %@."), SettingsPage.playback.title)
        }
        if ["playback.replayGainMode", "playback.replayGainPreamp"].contains(id), !playback.replayGainEnabled {
            return SettingsStrings.text("Enable ReplayGain to adjust this setting.")
        }
        if id == "playback.prewarmQueue", !playback.audioCacheEnabled {
            return String(localized: "settings_precondition_enable_audio_cache")
        }
        if Self.classicHomeSectionIDs.contains(id),
           HomeFreeformWorkspace.decode(defaults.string(forKey: HomeFreeformWorkspace.storageKey) ?? "").isFreeformActive {
            return String(localized: "settings_precondition_default_home_layout")
        }
        if id == "playback.headTracking", !playback.spatialAudioEnabled {
            return SettingsStrings.text("Enable spatial audio to adjust head tracking.")
        }
        if id == "playback.musicHaptics", !MusicHapticsEngine.isHardwareSupported {
            return String(localized: "music_haptics_unsupported")
        }
        if id.hasPrefix("effects.reverb"), id != "effects.reverb", !playback.reverbEnabled {
            return SettingsStrings.text("Enable reverb to adjust this setting.")
        }
        if id.hasPrefix("effects.compressor"), id != "effects.compressor", !playback.compressorEnabled {
            return SettingsStrings.text("Enable the compressor to adjust this setting.")
        }
        if ["lyrics.translationMode", "lyrics.translationTarget", "lyrics.translationSkippedLanguages",
            "lyrics.spokenWordTranslationTiming",
            "lyrics.translationCache", "lyrics.clearTranslationCache"].contains(id),
           !LyricsTranslationSettingsStore.shared.isEnabled {
            return SettingsStrings.text("Enable lyrics translation to adjust this setting.")
        }
        return SettingsCatalog.byID[id]?.hint.map(SettingsStrings.text)
    }

    func booleanValue(for id: String) -> Bool? {
        switch id {
        case "playback.matchSampleRate": playback.outputMode == .highFidelity || playback.matchOutputSampleRate
        case "playback.matchSampleRateWithinAlbum": playback.matchSampleRateWithinAlbum
        case "playback.exclusiveOutput": playback.exclusiveOutputEnabled
        case "playback.coreAudioDirectHAL": playback.coreAudioDirectHALEnabled
        case "playback.mixWithOthers": playback.mixesWithOtherAudio
        case "playback.appVolume": playback.applicationVolumeEnabled
        case "playback.autoContinueSimilar": playback.autoContinueSimilarEnabled
        case "playback.previousRestarts": playback.previousRestartsCurrentSong
        case "playback.queueKeepsOrder": playback.queueKeepsOrder
        case "playback.autoplayOnLaunch": preference(PlaybackSessionRestoreLifecycle.launchAutoplayKey, fallback: false)
        case "playback.rememberPositionOnLaunch": PlaybackSessionRestorationPolicy.remembersMusicPositionOnLaunch(in: defaults)
        case "playback.opensNowPlayingOnPlay": preference(PlayerAppearancePreferences.opensNowPlayingOnPlayKey, fallback: PlayerAppearancePreferences.opensNowPlayingOnPlayByDefault)
        case "playback.musicVideoStartsFullScreen": preference(PlayerAppearancePreferences.musicVideoStartsFullScreenKey, fallback: PlayerAppearancePreferences.musicVideoStartsFullScreenByDefault)
        case "playback.smartNudges": SmartNudgeCenter.shared.isEnabled
        case "playback.spokenWordSmartRewind": playback.spokenWordSmartRewindEnabled
        case "playback.spokenWordSmartSpeed": playback.spokenWordSmartSpeedEnabled
        case "playback.spokenWordVoiceBoost": playback.spokenWordVoiceBoostEnabled
        case "playback.gapless": playback.gaplessEnabled
        case "playback.crossfade": playback.crossfadeEnabled
        case "playback.skipLeadingSilence": playback.skipLeadingSilenceEnabled
        case "playback.skipTrailingSilence": playback.skipTrailingSilenceEnabled
        case "playback.keepAlbums": playback.keepAlbumsAsMastered
        case "playback.replayGain": playback.replayGainEnabled
        case "playback.spatialAudio": playback.spatialAudioEnabled
        case "playback.headTracking": playback.spatialHeadTrackingEnabled
        case "playback.musicHaptics": playback.musicHapticsEnabled
        case "lyrics.lockScreen": playback.lockScreenLyricsEnabled
        case "playback.lockScreenLike": playback.lockScreenShowsLike
        case "storage.audioCacheEnabled": playback.audioCacheEnabled
        case "playback.priorityMode": preference(PlaybackResourcePriorityPolicy.playbackPriorityEnabledKey, fallback: false)
        case "playback.memoryBuffer": preference(PlaybackResourcePriorityPolicy.memoryPlaybackEnabledKey, fallback: false)
        case "effects.chain": playback.effectChainEnabled
        case "effects.reverb": playback.reverbEnabled
        case "effects.compressor": playback.compressorEnabled
        case "lyrics.translationEnabled": LyricsTranslationSettingsStore.shared.isEnabled
        case "lyrics.bundledTranslation": LyricsTranslationSettingsStore.shared.showsBundledTranslations
        case "lyrics.romanizationAutoGenerate": LyricsRomanizationSettingsStore.shared.isAutoGenerationEnabled
        case "lyrics.exploreWordTiming": preference(WordLyricsDiscoveryPreferences.enabledKey, fallback: false)
        case "appearance.activityStatus": preference(WordLyricsDiscoveryPreferences.showsActivityKey, fallback: true)
        case "lyrics.simulatedWordTiming": preference(PlayerAppearancePreferences.simulatesWordLyricsKey, fallback: PlayerAppearancePreferences.simulatesWordLyricsByDefault)
        case "lyrics.tapToSeek": preference(PlayerAppearancePreferences.tapLyricsToSeekKey, fallback: PlayerAppearancePreferences.tapLyricsToSeekByDefault)
        case "lyrics.browseTimeline": preference(PlayerAppearancePreferences.showsLyricsBrowseTimelineKey, fallback: PlayerAppearancePreferences.showsLyricsBrowseTimelineByDefault)
        case "lyrics.singAlongButton": preference(PlayerAppearancePreferences.showsLyricsSingAlongButtonKey, fallback: PlayerAppearancePreferences.showsLyricsSingAlongButtonByDefault)
        case "lyrics.blurInactive": preference(PlayerAppearancePreferences.blursInactiveLyricsKey, fallback: PlayerAppearancePreferences.blursInactiveLyricsByDefault)
        case "lyrics.interludeDots": preference(PlayerAppearancePreferences.showsLyricsInterludeKey, fallback: PlayerAppearancePreferences.showsLyricsInterludeByDefault)
        case "lyrics.sourceBadge": preference(PlayerAppearancePreferences.showsLyricsSourceKey, fallback: PlayerAppearancePreferences.showsLyricsSourceByDefault)
        case "library.showRowNumbers": preference(LibraryRowNumberPreferences.storageKey, fallback: LibraryRowNumberPreferences.defaultValue)
        #if os(macOS)
        case "lyrics.menuBar": preference(MacMenuBarController.lyricsEnabledKey, fallback: false)
        case "lyrics.desktopClickThrough": preference(DesktopLyricsInteraction.clickThroughKey, fallback: false)
        case "lyrics.island": preference(DesktopLyricsWindowController.islandVisibleKey, fallback: false)
        case "lyrics.islandAlwaysOnTop": preference(DesktopLyricsIslandController.alwaysOnTopKey, fallback: false)
        case "lyrics.islandCompactMenuBar": preference(MacMenuBarController.compactWithIslandKey, fallback: false)
        case "lyrics.islandSystemStatus": preference(DesktopLyricsIslandController.systemStatusKey, fallback: true)
        #endif
        case "appearance.lyricsMotion": preference(ImmersiveLyricsMotionSettings.storageKey, fallback: ImmersiveLyricsMotionSettings.defaultValue)
        case "appearance.volumeBar": preference(PlayerAppearancePreferences.showsVolumeBarKey, fallback: PlayerAppearancePreferences.showsVolumeBarByDefault)
        case "appearance.replayGainBadge": preference(PlayerAppearancePreferences.showsReplayGainBadgeKey, fallback: PlayerAppearancePreferences.showsReplayGainBadgeByDefault)
        case "appearance.playerAlbumInSubtitle": preference(PlayerAppearancePreferences.showsAlbumInSubtitleKey, fallback: PlayerAppearancePreferences.showsAlbumInSubtitleByDefault)
        case "player.hidesGrabber": preference(PlayerAppearancePreferences.hidesGrabberKey, fallback: PlayerAppearancePreferences.hidesGrabberByDefault)
        case "appearance.artworkLyrics": preference(PlayerAppearancePreferences.showsArtworkLyricsKey, fallback: PlayerAppearancePreferences.showsArtworkLyricsByDefault)
        case "appearance.playerProgressGlow": preference(PlayerAppearancePreferences.progressGlowKey, fallback: PlayerAppearancePreferences.progressGlowByDefault)
        case "appearance.playerProgressArtworkColors": preference(PlayerAppearancePreferences.progressArtworkColorsKey, fallback: PlayerAppearancePreferences.progressArtworkColorsByDefault)
        case "player.pinMiniPlayer": preference(PlayerAppearancePreferences.pinsMiniPlayerKey, fallback: PlayerAppearancePreferences.pinsMiniPlayerByDefault)
        case "player.keepScreenAwake": ScreenIdleHoldMode(storedValue: defaults.string(forKey: ScreenIdleHoldMode.storageKey)).holdsWhilePlaying
        case "player.tapArtworkOpensLyrics": preference(PlayerAppearancePreferences.tapArtworkOpensLyricsKey, fallback: PlayerAppearancePreferences.tapArtworkOpensLyricsByDefault)
        case "player.swipeArtworkChangesTrack": preference(PlayerAppearancePreferences.swipeArtworkChangesTrackKey, fallback: PlayerAppearancePreferences.swipeArtworkChangesTrackByDefault)
        case "player.keepScreenAwakeChargingOnly": preference(PlayerAppearancePreferences.playerScreenWakeRequiresChargingKey, fallback: PlayerAppearancePreferences.playerScreenWakeRequiresChargingByDefault)
        case "player.keepScreenAwakeOutsideImmersive": preference(ScreenIdleHoldMode.outsideImmersiveStorageKey, fallback: ScreenIdleHoldMode.outsideImmersiveByDefault)
        default: nil
        }
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, for id: String) throws -> SettingStatus {
        guard Self.toggleIDs.contains(id), SettingsCatalog.byID[id] != nil else {
            throw SettingsActionError.unavailable(SettingsStrings.text("Open this setting in the app to make changes."))
        }
        if let reason = unavailableReason(for: id) { throw SettingsActionError.unavailable(reason) }
        let disablesGapless = id == "playback.crossfade" && enabled && playback.gaplessEnabled
        let disablesCrossfade = id == "playback.gapless" && enabled && playback.crossfadeEnabled
        switch id {
        case "playback.matchSampleRate": playback.matchOutputSampleRate = enabled
        case "playback.matchSampleRateWithinAlbum": playback.matchSampleRateWithinAlbum = enabled
        case "playback.exclusiveOutput": playback.exclusiveOutputEnabled = enabled
        case "playback.coreAudioDirectHAL": playback.coreAudioDirectHALEnabled = enabled
        case "playback.mixWithOthers": playback.mixesWithOtherAudio = enabled
        case "playback.appVolume": playback.applicationVolumeEnabled = enabled
        case "playback.autoContinueSimilar": playback.autoContinueSimilarEnabled = enabled
        case "playback.previousRestarts": playback.previousRestartsCurrentSong = enabled
        case "playback.queueKeepsOrder": playback.queueKeepsOrder = enabled
        case "playback.autoplayOnLaunch": defaults.set(enabled, forKey: PlaybackSessionRestoreLifecycle.launchAutoplayKey)
        case "playback.rememberPositionOnLaunch": defaults.set(enabled, forKey: PlaybackSessionRestorationPolicy.remembersMusicPositionOnLaunchKey)
        case "playback.opensNowPlayingOnPlay": defaults.set(enabled, forKey: PlayerAppearancePreferences.opensNowPlayingOnPlayKey)
        case "playback.musicVideoStartsFullScreen": defaults.set(enabled, forKey: PlayerAppearancePreferences.musicVideoStartsFullScreenKey)
        case "playback.smartNudges": SmartNudgeCenter.shared.isEnabled = enabled
        case "playback.spokenWordSmartRewind": playback.spokenWordSmartRewindEnabled = enabled
        case "playback.spokenWordSmartSpeed": playback.spokenWordSmartSpeedEnabled = enabled
        case "playback.spokenWordVoiceBoost": playback.spokenWordVoiceBoostEnabled = enabled
        case "playback.gapless": playback.gaplessEnabled = enabled
        case "playback.crossfade": playback.crossfadeEnabled = enabled
        case "playback.skipLeadingSilence": playback.skipLeadingSilenceEnabled = enabled
        case "playback.skipTrailingSilence": playback.skipTrailingSilenceEnabled = enabled
        case "playback.keepAlbums": playback.keepAlbumsAsMastered = enabled
        case "playback.replayGain": playback.replayGainEnabled = enabled
        case "playback.spatialAudio": playback.spatialAudioEnabled = enabled
        case "playback.headTracking": playback.spatialHeadTrackingEnabled = enabled
        case "playback.musicHaptics": playback.musicHapticsEnabled = enabled
        case "lyrics.lockScreen": playback.lockScreenLyricsEnabled = enabled
        case "playback.lockScreenLike": playback.lockScreenShowsLike = enabled
        case "storage.audioCacheEnabled": playback.audioCacheEnabled = enabled
        case "playback.priorityMode":
            defaults.set(enabled, forKey: PlaybackResourcePriorityPolicy.playbackPriorityEnabledKey)
            if defaults === UserDefaults.standard { PlaybackResourcePriorityController.shared.setPlaybackPriorityEnabled(enabled) }
        case "playback.memoryBuffer":
            defaults.set(enabled, forKey: PlaybackResourcePriorityPolicy.memoryPlaybackEnabledKey)
            if defaults === UserDefaults.standard { PlaybackResourcePriorityController.shared.setMemoryPlaybackEnabled(enabled) }
        case "effects.chain", "effects.reverb", "effects.compressor":
            try setAudioEffect(enabled, for: id)
        case "lyrics.translationEnabled": LyricsTranslationSettingsStore.shared.isEnabled = enabled
        case "lyrics.bundledTranslation": LyricsTranslationSettingsStore.shared.showsBundledTranslations = enabled
        case "lyrics.romanizationAutoGenerate": LyricsRomanizationSettingsStore.shared.isAutoGenerationEnabled = enabled
        case "lyrics.exploreWordTiming": defaults.set(enabled, forKey: WordLyricsDiscoveryPreferences.enabledKey)
        case "appearance.activityStatus": defaults.set(enabled, forKey: WordLyricsDiscoveryPreferences.showsActivityKey)
        case "lyrics.simulatedWordTiming": defaults.set(enabled, forKey: PlayerAppearancePreferences.simulatesWordLyricsKey)
        case "lyrics.tapToSeek": defaults.set(enabled, forKey: PlayerAppearancePreferences.tapLyricsToSeekKey)
        case "lyrics.browseTimeline": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsLyricsBrowseTimelineKey)
        case "lyrics.singAlongButton": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsLyricsSingAlongButtonKey)
        case "lyrics.blurInactive": defaults.set(enabled, forKey: PlayerAppearancePreferences.blursInactiveLyricsKey)
        case "lyrics.interludeDots": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
        case "lyrics.sourceBadge": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsLyricsSourceKey)
        case "library.showRowNumbers": defaults.set(enabled, forKey: LibraryRowNumberPreferences.storageKey)
        #if os(macOS)
        case "lyrics.menuBar": defaults.set(enabled, forKey: MacMenuBarController.lyricsEnabledKey)
        case "lyrics.desktopClickThrough": defaults.set(enabled, forKey: DesktopLyricsInteraction.clickThroughKey)
        case "lyrics.island":
            if defaults === UserDefaults.standard, let delegate = PrimuseAppDelegate.shared {
                delegate.setDesktopLyricsIsland(enabled)
            } else {
                defaults.set(enabled, forKey: DesktopLyricsWindowController.islandVisibleKey)
            }
        case "lyrics.islandAlwaysOnTop": defaults.set(enabled, forKey: DesktopLyricsIslandController.alwaysOnTopKey)
        case "lyrics.islandCompactMenuBar": defaults.set(enabled, forKey: MacMenuBarController.compactWithIslandKey)
        case "lyrics.islandSystemStatus": defaults.set(enabled, forKey: DesktopLyricsIslandController.systemStatusKey)
        #endif
        case "appearance.lyricsMotion": defaults.set(enabled, forKey: ImmersiveLyricsMotionSettings.storageKey)
        case "appearance.volumeBar": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsVolumeBarKey)
        case "appearance.replayGainBadge": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsReplayGainBadgeKey)
        case "appearance.playerAlbumInSubtitle": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsAlbumInSubtitleKey)
        case "player.hidesGrabber": defaults.set(enabled, forKey: PlayerAppearancePreferences.hidesGrabberKey)
        case "appearance.artworkLyrics": defaults.set(enabled, forKey: PlayerAppearancePreferences.showsArtworkLyricsKey)
        case "appearance.playerProgressGlow": defaults.set(enabled, forKey: PlayerAppearancePreferences.progressGlowKey)
        case "appearance.playerProgressArtworkColors": defaults.set(enabled, forKey: PlayerAppearancePreferences.progressArtworkColorsKey)
        case "player.pinMiniPlayer": defaults.set(enabled, forKey: PlayerAppearancePreferences.pinsMiniPlayerKey)
        case "player.keepScreenAwake":
            // 打开：已经是延长几分钟的就照旧，跟随系统的改成一直常亮；关掉：回到跟随系统。
            let current = ScreenIdleHoldMode(storedValue: defaults.string(forKey: ScreenIdleHoldMode.storageKey))
            let updated: ScreenIdleHoldMode = enabled ? (current.holdsWhilePlaying ? current : .always) : .system
            defaults.set(updated.rawValue, forKey: ScreenIdleHoldMode.storageKey)
            ScreenIdleHoldController.shared.settingsDidChange()
        case "player.tapArtworkOpensLyrics": defaults.set(enabled, forKey: PlayerAppearancePreferences.tapArtworkOpensLyricsKey)
        case "player.swipeArtworkChangesTrack": defaults.set(enabled, forKey: PlayerAppearancePreferences.swipeArtworkChangesTrackKey)
        case "player.keepScreenAwakeChargingOnly":
            defaults.set(enabled, forKey: PlayerAppearancePreferences.playerScreenWakeRequiresChargingKey)
            ScreenIdleHoldController.shared.settingsDidChange()
        case "player.keepScreenAwakeOutsideImmersive":
            // 打开时档位还是跟随系统的话一并改成一直常亮，不然开了也不起作用；关掉只关它自己，档位不动。
            defaults.set(enabled, forKey: ScreenIdleHoldMode.outsideImmersiveStorageKey)
            if enabled, !ScreenIdleHoldMode(storedValue: defaults.string(forKey: ScreenIdleHoldMode.storageKey)).holdsWhilePlaying {
                defaults.set(ScreenIdleHoldMode.always.rawValue, forKey: ScreenIdleHoldMode.storageKey)
            }
            ScreenIdleHoldController.shared.settingsDidChange()
        default: throw SettingsActionError.unavailable(SettingsStrings.text("Open this setting in the app to make changes."))
        }
        var result = status(for: id)
        if disablesGapless { result.reason = SettingsStrings.text("Gapless playback was turned off.") }
        if disablesCrossfade { result.reason = SettingsStrings.text("Crossfade was turned off.") }
        return result
    }

    private func setAudioEffect(_ enabled: Bool, for id: String) throws {
        guard let effects else {
            throw SettingsActionError.unavailable(SettingsStrings.text("Open this setting in the app to make changes."))
        }
        // The live service updates the audio nodes and persists to the same settings store.
        switch id {
        case "effects.chain": effects.effectChainEnabled = enabled
        case "effects.reverb": effects.reverbEnabled = enabled
        case "effects.compressor": effects.compressorEnabled = enabled
        default: break
        }
    }

    private func preference(_ key: String, fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }
}
