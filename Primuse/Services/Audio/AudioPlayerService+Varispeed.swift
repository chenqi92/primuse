import AVFoundation
import Foundation
import Observation
import PrimuseKit

extension AudioPlayerService {
    /// Whether Varispeed is currently active for the playing item.
    var isVarispeedEffective: Bool {
        VarispeedPolicy.isEffective(
            mode: speedPitchMode(for: currentSong),
            isSpokenWord: currentItemIsSpokenWord,
            isLiveRadio: isLiveRadio,
            outputAllowsEffects: playbackSettings.outputMode == .effects,
            isKaraokePracticeActive: karaokePracticeRate != nil
        )
    }

    func isVarispeedEffective(for song: Song?) -> Bool {
        let isSpokenWord = song.map { SpokenWordStore.shared.isSpokenWord($0) } ?? false
        return VarispeedPolicy.isEffective(
            mode: speedPitchMode(for: song),
            isSpokenWord: isSpokenWord,
            isLiveRadio: isLiveRadio,
            outputAllowsEffects: outputMode(for: song) == .effects,
            isKaraokePracticeActive: karaokePracticeRate != nil
        )
    }

    var varispeedAvailability: PlaybackPitchPolicy.Availability {
        VarispeedPolicy.availability(
            isSpokenWord: currentItemIsSpokenWord,
            isLiveRadio: isLiveRadio,
            isAppleMusic: isAppleMusicMode,
            isCasting: castingRenderer != nil,
            isHighFidelityOutput: outputMode(for: currentSong) == .highFidelity
        )
    }

    /// 同步当前 playbackRate、Varispeed 模式与升降调到 engine. 设置变化或新歌开播都会调它。
    /// 音频图按内容、Varispeed 与升降调选择算法; 视频播客的纯音频流由 AVPlayer 自己变速。
    func applyPlaybackRate() {
        let varispeedActive = isVarispeedEffective
        let requestedRate = requestedPlaybackRate
        let requestedPitch = varispeedActive ? 0 : requestedPitchSemitones
        if isSystemAudioPlaybackActive,
           (!systemAudioUsesNativePodcastStream && abs(requestedRate - 1) >= 0.001)
               || requestedPitch != 0
               || (varispeedActive && VarispeedPolicy.isActiveRate(requestedRate)),
           let id = playID {
            Task { @MainActor [weak self] in
                await self?.fallbackSystemAudioToPCM(playID: id, error: nil)
            }
            return
        }
        audioEngine.applyPlaybackRate(
            requestedRate,
            userPitchCents: PlaybackPitchPolicy.cents(forSemitones: requestedPitch),
            isSpokenWord: currentItemIsSpokenWord,
            varispeedEnabled: varispeedActive
        )
        // 视频管线自己变速(升降调/Varispeed 走 PCM 引擎,和以前一样不管)。
        if isMusicVideoPlaybackActive || systemAudioUsesNativePodcastStream,
           let player = activeSystemMediaPlayer {
            player.defaultRate = requestedRate
            if player.rate != 0 { player.rate = requestedRate }
        }
        reconcileAirPlaySampleBufferBackend()
    }

    /// 变速变调单元和音乐触感的取样混音器只在打开时串进效果图。开关一变就按当前位置重建一次图
    /// (和换输出模式同一条路),没在放、没法当场重建时等下次建图生效。
    func syncEffectsGraphExtras() {
        audioEngine.graphIncludesVarispeedUnit = wantsVarispeedUnit(for: currentSong)
        #if os(iOS)
        audioEngine.graphIncludesHapticsTap = playbackSettings.musicHapticsEnabled && MusicHapticsEngine.isHardwareSupported
        #endif
        guard audioEngine.effectsGraphExtrasNeedRebuild, !isAppleMusicMode, !isCastingMode,
              canRebuildOutputPipelineForSettingsChange else { return }
        seek(to: currentTime, startPlaying: isPlaying)
    }

    /// 盯着通用的速度与升降调,和各首歌自己的(REQ-495)。
    func observePlaybackRate() {
        observeSongSpeedPitch()
        observeGeneralPlaybackRate()
    }

    /// 单独跟踪 playbackRate(连同升降调与 Varispeed), 别和 spatial observer 合并 — 不然改速度时会
    /// 顺带触发 spatial node 的 sourceMode / renderingAlgorithm 重设, 在
    /// engine 运行中可能导致音频 glitch / player 卡顿。
    private func observeGeneralPlaybackRate() {
        withObservationTracking {
            _ = playbackSettings.playbackRate
            _ = playbackSettings.spokenWordPlaybackRate
            _ = playbackSettings.pitchSemitones
            _ = playbackSettings.speedPitchMode
            _ = playbackSettings.varispeedRate
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncEffectsGraphExtras()
                self.applyPlaybackRate()
                // 系统侧的进度按发布的速度往前推,换了速度要立刻重发,锁屏和车机的进度条才不会
                // 越走越偏(按书记的速度在 `setSpokenWordRate` 里已经重发)。没在放就不碰,
                // 免得把空快照当成「清掉正在播放」。
                if self.currentSong != nil {
                    self.updateNowPlayingInfo()
                    self.updatePlaybackState()
                    #if os(iOS)
                    self.publishWidgetLyricsIfNeeded()
                    #endif
                }
                self.replanBoundaryAfterSpeedPitchChange()
                self.observeGeneralPlaybackRate()
            }
        }
    }

    func prepareHardwareSampleRate(
        _ rate: Double,
        maximumSampleRate: Double? = nil,
        expectedPlayID: UUID
    ) async throws {
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
        _ = try await audioEngine.prepareHardwareSampleRate(rate, maximumSampleRate: maximumSampleRate, playID: expectedPlayID)
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
    }

    /// Builds a direct PCM graph only from the rate reported by the active
    /// route. A preferred source rate can be rejected (Bluetooth and HDMI are
    /// common examples); labelling the graph with that rejected value renders
    /// PCM at the wrong speed and pitch.
    func safeDirectPCMFormat(
        requestedSourceSampleRate: Double?,
        outputMode: AudioOutputMode,
        maximumSampleRate: Double? = nil
    ) -> AVAudioFormat? {
        guard outputMode == .highFidelity else { return nil }
        let actualRate = audioEngine.currentHardwareSampleRate
        let maxPCMRate = maximumSampleRate ?? audioEngine.activeMaximumPCMSampleRate
        guard let resolvedRate = DirectPCMOutputSampleRatePolicy.resolvedSampleRate(
            requestedSourceSampleRate: requestedSourceSampleRate,
            actualHardwareSampleRate: actualRate,
            maximumSampleRate: maxPCMRate
        ) else {
            plog("ℹ️ Direct PCM route rate is unavailable; using the output node's native format")
            return nil
        }
        if let requestedSourceSampleRate,
           !DirectPCMOutputSampleRatePolicy.hardwareMatches(
            requestedSampleRate: requestedSourceSampleRate,
            actualHardwareSampleRate: actualRate,
            maximumSampleRate: maxPCMRate
           ) {
            plog("ℹ️ Preferred PCM rate \(requestedSourceSampleRate) Hz unavailable; decoding safely at \(resolvedRate) Hz")
        }
        return audioEngine.directPCMFormat(sampleRate: resolvedRate, maximumSampleRate: maxPCMRate)
    }

    func handleCoreAudioDirectFallback(targetTime: TimeInterval? = nil) {
        #if os(macOS)
        guard currentSong != nil, !isAppleMusicMode, !isCastingMode, !isLiveRadio else { return }
        let resumeAt = max(0, targetTime ?? currentTime)
        plog("🔧 Continuing playback on standard AVAudioEngine output at \(String(format: "%.2fs", resumeAt)) after Direct HAL failure")
        seek(to: resumeAt, startPlaying: true, isRecovery: true)
        #endif
    }

    // MARK: - AirPlay 2 Sample-Buffer Backend

    var activeDecodedAudioLookahead: TimeInterval {
        audioEngine.usesAirPlaySampleBufferBackend
            ? AirPlayBufferedPlaybackPolicy.enhancedLookaheadSeconds
            : Self.decodedAudioLookahead
    }

    func shouldUseAirPlaySampleBufferBackend(for song: Song?, isAirPlayOutput: Bool? = nil) -> Bool {
        guard let song else { return false }
        if airPlaySampleBufferFallbackSongID == song.id {
            return false
        }
        let voiceBoostActive = effectiveVoiceBoostActive(for: song)
        let effectsEnabled = (audioEffectsService.effectChainEnabled
            && (audioEffectsService.compressorEnabled || audioEffectsService.reverbEnabled))
            || voiceBoostActive || effectiveSpokenWordGainDB(for: song) > 0
        let musicHapticsActive: Bool
        #if os(iOS)
        musicHapticsActive = playbackSettings.musicHapticsEnabled && MusicHapticsEngine.isHardwareSupported
        #else
        musicHapticsActive = false
        #endif
        return AirPlayBufferedPlaybackPolicy.shouldUseSampleBufferBackend(
            isAirPlayOutput: isAirPlayOutput ?? audioEngine.outputRouteIsAirPlay,
            isDSDCarrier: false,
            isLiveRadio: isLiveRadio,
            isAppleMusic: isAppleMusicMode,
            isCasting: isCastingMode,
            isKaraokeActive: isKaraokeSessionActive || KaraokeSingAlong.shared.isEnabled,
            isMedleyActive: isMedleyActive,
            isHighFidelityOutput: outputMode(for: song) == .highFidelity,
            equalizerEnabled: equalizerService.isEnabled || voiceBoostActive,
            effectsEnabled: effectsEnabled,
            spatialAudioEnabled: playbackSettings.spatialAudioEnabled,
            crossfadeEnabled: playbackSettings.crossfadeEnabled,
            requestedPitchSemitones: requestedPitchSemitones(for: song),
            varispeedActive: isVarispeedEffective(for: song),
            musicHapticsActive: musicHapticsActive
        )
    }

    func configureAirPlayBufferedPlaybackObservers() {
        audioEngine.onSampleBufferBackendNeedsRecovery = { [weak self] flushTime, reason in
            self?.handleAirPlaySampleBufferRecovery(flushTimeSeconds: flushTime, reason: reason)
        }
        audioEngine.onSampleBufferBackendFailed = { [weak self] _ in
            self?.handleAirPlaySampleBufferFailure()
        }
        observeAirPlayBufferedCompatibility()
        #if os(macOS)
        NotificationCenter.default.addObserver(
            forName: .primuseAudioOutputSelectionDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileAirPlaySampleBufferBackendForRouteChange()
            }
        }
        #endif
    }

    func observeAirPlayBufferedCompatibility(recheckAfterLoading: Bool = false) {
        withObservationTracking {
            // 直通图可能已经按旧开关建好，但还在等首个解码缓冲。等加载完成再按最新设置核对一次。
            if recheckAfterLoading { _ = isLoading }
            _ = equalizerService.isEnabled
            _ = audioEffectsService.effectChainEnabled
            _ = audioEffectsService.compressorEnabled
            _ = audioEffectsService.reverbEnabled
            _ = playbackSettings.spokenWordVoiceBoostEnabled
            _ = playbackSettings.spokenWordGainDB
            _ = SpokenWordAudioEffectsPreferences.shared.revision
            _ = playbackSettings.spatialAudioEnabled
            _ = playbackSettings.crossfadeEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isLoading {
                    self.observeAirPlayBufferedCompatibility(recheckAfterLoading: true)
                    return
                }
                if !self.reconcileAirPlaySampleBufferBackend() {
                    self.reconcileDirectProcessorForEqualizerToggle()
                }
                self.observeAirPlayBufferedCompatibility()
            }
        }
    }

    @discardableResult
    func reconcileAirPlaySampleBufferBackend() -> Bool {
        guard canRebuildOutputPipelineForSettingsChange,
              !isAppleMusicMode,
              !isCastingMode,
              !isLiveRadio,
              let song = currentSong else { return false }
        let desired = shouldUseAirPlaySampleBufferBackend(for: song)
        guard audioEngine.usesAirPlaySampleBufferBackend != desired else { return false }
        syncPlaybackProgressFromEngine()
        plog("📡 AirPlay backend switch: sampleBuffer=\(audioEngine.usesAirPlaySampleBufferBackend) → \(desired) at \(String(format: "%.2fs", currentTime))")
        seek(to: currentTime, startPlaying: isPlaying, isRecovery: true)
        return true
    }

    func reconcileDirectProcessorForEqualizerToggle() {
        guard canRebuildOutputPipelineForSettingsChange,
              !isAppleMusicMode,
              !isCastingMode,
              !isLiveRadio,
              audioEngine.outputMode == .highFidelity,
              !audioEngine.usesDSDCarrier,
              !audioEngine.usesAirPlaySampleBufferBackend else { return }
        let desired = shouldIncludeDirectProcessor(
            graphMode: .highFidelity,
            settings: playbackSettings.snapshot()
        )
        guard audioEngine.directProcessorRequested != desired else { return }
        syncPlaybackProgressFromEngine()
        seek(to: currentTime, startPlaying: isPlaying)
    }

    func reconcileAirPlaySampleBufferBackendForRouteChange() {
        audioEngine.refreshObservedOutputSampleRate()
        airPlayRejectedRates.removeAll()
        #if os(macOS)
        if audioEngine.usesAirPlaySampleBufferBackend, audioEngine.outputRouteIsAirPlay {
            audioEngine.syncAirPlaySampleBufferOutputDevice()
            return
        }
        #endif
        reconcileAirPlaySampleBufferBackend()
    }

    private func handleAirPlaySampleBufferRecovery(flushTimeSeconds: TimeInterval?, reason: String) {
        guard audioEngine.usesAirPlaySampleBufferBackend,
              canRebuildOutputPipelineForSettingsChange else { return }
        // A format mismatch is advisory. Seeking here would discard a mixed-rate
        // gapless queue even when the renderer continues accepting its packets.
        if reason == "output-configuration-changed", audioEngine.outputRouteIsAirPlay,
           audioEngine.isActuallyPlaying { return }
        let sampleRate = Double(AirPlayBufferedPlaybackPolicy.timelineTimescale)
        let recoveryTime = AirPlayBufferedPlaybackPolicy.automaticFlushRecoveryTime(
            flushTimeSeconds: flushTimeSeconds,
            sampleTimeOffset: audioEngine.sampleTimeOffset,
            sampleRate: sampleRate,
            timelineOrigin: audioEngine.timelineOrigin,
            fallbackCurrentTime: currentTime
        )
        plog("📡 AirPlay sample-buffer recovery (\(reason)) at \(String(format: "%.2fs", recoveryTime))")
        seek(to: recoveryTime, startPlaying: isPlaying, isRecovery: true)
    }

    func recoverFailedOutputStart(targetTime: TimeInterval? = nil, startPlaying: Bool = true) -> Bool {
        if startPlaying, audioEngine.consumePendingCoreAudioDirectReconfigure() {
            handleCoreAudioDirectFallback(targetTime: targetTime)
            return true
        }
        guard consumeAirPlayBufferFailure() else { return false }
        seek(to: targetTime ?? currentTime, startPlaying: startPlaying, isRecovery: true)
        return true
    }

    private func handleAirPlaySampleBufferFailure() {
        guard canRebuildOutputPipelineForSettingsChange, consumeAirPlayBufferFailure() else { return }
        syncPlaybackProgressFromEngine()
        seek(to: currentTime, startPlaying: isPlaying, isRecovery: true)
    }

    /// The renderer may reject a packet synchronously at play() or asynchronously
    /// during pre-roll. Consume its failure only once, including for a queued successor.
    func consumeAirPlayBufferFailure() -> Bool {
        guard audioEngine.usesAirPlaySampleBufferBackend,
              let song = currentSong,
              let rejected = audioEngine.sampleBufferBackend?.takeFailedRate() else { return false }
        let device = AirPlayBufferedPlaybackPolicy.sampleRate(source: nil, hardware: audioEngine.currentHardwareSampleRate)
        if rejected > 0, rejected != device, airPlayRejectedRates.insert(rejected).inserted {
            plog("⚠️ AirPlay rejected \(rejected) Hz, retrying that rate at \(device) Hz")
        } else {
            airPlaySampleBufferFallbackSongID = song.id
            plog("⚠️ AirPlay sample-buffer backend failed at \(rejected) Hz, falling back to AVAudioEngine")
        }
        return true
    }

    /// Ensures playback runs through the local PCM `AVAudioEngine` effects graph while Sing-Along
    /// (or Quick-Sing) needs `KaraokeVocalReducerUnit`, switching off system multichannel audio
    /// or AirPlay sample-buffer bypass without clearing A-B repeat.
    func reconcilePlaybackGraphForSingAlong() {
        if isSystemAudioPlaybackActive, let id = playID {
            Task { @MainActor [weak self] in
                await self?.fallbackSystemAudioToPCM(playID: id, error: nil)
            }
            return
        }
        _ = reconcileAirPlaySampleBufferBackend()
    }
}
