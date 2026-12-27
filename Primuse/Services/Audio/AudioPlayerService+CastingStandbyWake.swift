import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// 开始投屏到远端 renderer：停本机引擎、按设备能力协商格式（支持原生 DSD64–DSD512），
    /// 并在功放处于网络待机唤醒阶段时保持有界退避重试，就绪后自动续播。
    func startCasting(to renderer: RemoteRenderer) async {
        let wasAlreadyCasting = isCastingMode
        let isSameRenderer = castingRenderer?.udn == renderer.udn
        let hadObservedPlayback = castingObservedRendererPlayback
        let shouldAutoPlay = RemoteRendererStandbyWakePolicy.shouldAutoPlayOnRendererSelection(
            wasPlaying: isPlaying,
            wasLoading: isLoading,
            playbackIsIntended: interruptionResumePolicy.playbackIsIntended,
            wasAlreadyCasting: wasAlreadyCasting,
            hasObservedRendererPlayback: hadObservedPlayback,
            isSameRenderer: isSameRenderer
        )

        invalidateInterruptionResumePreservingIntent()
        if shouldAutoPlay {
            interruptionResumePolicy.registerPlayIntent()
        }
        castingCommandGeneration &+= 1
        let operationGeneration = castingCommandGeneration
        let hasActiveAppleMusicRequest = activeAppleMusicRequestID != nil
            || AppServices.shared.appleMusic.activePlaybackRequestID != nil
            || appleMusicCastingHandoffTask != nil
        guard AppleMusicPlaybackOwnershipPolicy.canStartCasting(
            isAppleMusicMode: isAppleMusicMode,
            hasActivePlaybackRequest: hasActiveAppleMusicRequest
        ) else {
            plog("⚠️ Cast: Apple Music playback ownership is active or pending, ignored")
            return
        }
        clearABRepeat()
        stopTimeUpdater()
        syncPlaybackProgressFromEngine()
        cancelCrossfadeAttempt(
            finishingCommittedTransition: true,
            completionMode: .preserveCachedProgress
        )
        let resumeSong = currentSong
        let resumeTime = currentTime

        appleMusicCastingHandoffID = UUID()
        appleMusicCastingHandoffTask = nil
        appleMusicCastingHandoffController = nil
        appleMusicCastingHandoffRenderer = nil
        playID = UUID()
        invalidateAutomaticAdvance(reason: "casting-start")
        resetDecodedBufferHealth(resetRecoveryAttempts: true)
        beginPlaybackErrorScope()
        decodingTask?.cancel(); decodingTask = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        castingPositionTask?.cancel(); castingPositionTask = nil
        castingObservedRendererPlayback = false
        resetCastingSessionState()
        audioEngine.stopSilenceKeepAlive()
        audioEngine.stop()
        hasPreparedLocalPlayback = false
        stopMusicVideoPlayback(clearPlayer: true)
        isPlaying = false
        isLoading = shouldAutoPlay && resumeSong != nil

        var resolvedRenderer = renderer
        let controller = RemoteRendererController(renderer: resolvedRenderer)
        castingRenderer = resolvedRenderer
        castingController = controller
        AudioSessionManager.shared.deactivate()
        updateNowPlayingInfo()
        updatePlaybackState()
        plog("📡 Cast: started → \(resolvedRenderer.friendlyName) (autoPlay=\(shouldAutoPlay))")

        startCastingPolling()

        await negotiateSinkProtocolsIfNeeded(on: controller, generation: operationGeneration)
        guard castingCommandGeneration == operationGeneration,
              castingController === controller else { return }

        if let song = resumeSong {
            await castSong(
                song,
                startAt: resumeTime,
                autoPlay: shouldAutoPlay,
                expectedCastingGeneration: operationGeneration
            )
        }
    }

    /// 停投屏：停远端并从同一首歌当前进度切回本机续播。
    func stopCasting() async {
        invalidateInterruptionResumePreservingIntent()
        castingCommandGeneration &+= 1
        let operationGeneration = castingCommandGeneration
        castingPositionTask?.cancel(); castingPositionTask = nil
        castingObservedRendererPlayback = false
        let controller = castingController
        let resumeSong = currentSong
        let resumeTime = currentTime
        let shouldResumeLocally = isPlaying || (isLoading && interruptionResumePolicy.playbackIsIntended)
        castingRenderer = nil
        castingController = nil
        resetCastingSessionState()
        isPlaying = false
        isLoading = false
        if let resumeSong {
            currentSong = resumeSong
            currentTime = max(0, resumeTime)
            pendingRecoveryTime = max(0, resumeTime)
            needsPlaybackRecovery = true
            hasPreparedLocalPlayback = false
            invalidateAutomaticAdvance(reason: "casting-stop-local-recovery")
            updateNowPlayingInfo()
            updatePlaybackState()
        }
        if let controller { try? await controller.stop() }
        plog("📡 Cast: stopped, resuming local from \(resumeTime)s")

        guard let song = resumeSong,
              castingCommandGeneration == operationGeneration,
              currentSong?.id == song.id else { return }
        if shouldResumeLocally, interruptionResumePolicy.playbackIsIntended {
            seek(to: max(0, resumeTime), startPlaying: true, isRecovery: true)
        }
    }

    /// cast 模式下播指定歌：解析源码直通媒体 → 推完整 DIDL-Lite → Play → 可选 Seek → 预装下一首。
    func castSong(
        _ song: Song,
        startAt seconds: TimeInterval = 0,
        autoPlay: Bool = true,
        expectedTicket: PlaybackAdvanceTicket? = nil,
        expectedCastingGeneration: UInt64? = nil
    ) async {
        guard let controller = castingController else { return }
        let operationGeneration = expectedCastingGeneration ?? castingCommandGeneration
        if let expectedTicket {
            guard let id = playID,
                  isPendingTransportStartAuthorized(
                    playID: id, itemID: song.id,
                    trigger: "cast-song-start", expectedTicket: expectedTicket
                  ) else { return }
        }
        castingPreloadTask?.cancel()
        castingPreloadTask = nil
        castingSession.clearPreloadedNext()
        currentSong = song
        currentTime = seconds
        duration = song.duration.sanitizedDuration
        castingObservedRendererPlayback = false
        if autoPlay {
            if playbackAdvancePolicy.activeTicket?.itemID != song.id {
                beginAutomaticAdvanceTransport(itemID: song.id, reason: "cast-song")
            }
            castingSession.armStandbyWakeIfNeeded(nowUptime: ProcessInfo.processInfo.systemUptime)
            if !castingSession.rendererHasPlayedInSession {
                isLoading = true
            }
        } else {
            castingSession.clearStandbyWake()
            isLoading = false
        }

        do {
            let media = try await resolveCastMedia(for: song, renderer: controller.renderer)
            guard castingCommandGeneration == operationGeneration,
                  castingController === controller,
                  currentSong?.id == song.id,
                  !autoPlay || interruptionResumePolicy.playbackIsIntended else { return }

            castingSession.activeURI = media.metadata.uri
            castingSession.activeTrackMetadata = media.metadata
            castingSession.activeSeekStartSeconds = max(0, seconds)
            castingSession.activeMediaToken = media.mediaToken
            castingSession.activeArtworkToken = media.artworkToken
            castingSession.activeUsesLocalServer = media.usesLocalServer
            castingSession.cueStartOffset = song.cueStartTime ?? 0
            castingSession.cueEndTime = song.cueEndTime
            DLNAMediaServer.shared.setPinnedTokens(castingSession.pinnedMediaTokens)

            try await performCastTransportStart(
                song: song,
                metadata: media.metadata,
                startSeconds: max(0, seconds),
                autoPlay: autoPlay,
                controller: controller,
                generation: operationGeneration
            )
        } catch {
            handleCastTransportFailure(
                error,
                songTitle: song.title,
                autoPlay: autoPlay,
                controller: controller,
                generation: operationGeneration
            )
        }
        guard castingCommandGeneration == operationGeneration,
              castingController === controller,
              currentSong?.id == song.id else { return }
        updateNowPlayingInfo()
        updatePlaybackState()
    }

    func startCastingPolling() {
        castingPositionTask?.cancel()
        castingPositionTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = self?.castingSession.standbyWakeTiming.pollInterval ?? .seconds(1)
                do { try await Task.sleep(for: interval) } catch { break }
                guard let self, let controller = self.castingController else { break }
                let sampleGeneration = self.castingCommandGeneration

                var pos: (currentTime: TimeInterval, duration: TimeInterval, trackURI: String?) = (0, 0, nil)
                var state: RemoteRendererTransportState = .unknown
                var pollSucceeded = false
                do {
                    pos = try await controller.getPositionInfo()
                    state = RemoteRendererTransportState(
                        reported: try await controller.getTransportInfo()
                    )
                    pollSucceeded = true
                } catch {
                    guard !Task.isCancelled,
                          self.castingController === controller,
                          self.castingCommandGeneration == sampleGeneration else { continue }
                    plog("⚠️ Cast polling error: \(error.localizedDescription)")
                }

                guard !Task.isCancelled,
                      self.castingController === controller,
                      self.castingCommandGeneration == sampleGeneration else { continue }

                let wakeDecision = RemoteRendererStandbyWakePolicy.pollDecision(
                    state: state,
                    reportedCurrentTime: pos.currentTime,
                    nowUptime: ProcessInfo.processInfo.systemUptime,
                    deadlineUptime: self.castingSession.standbyWakeDeadlineUptime,
                    lastAttemptUptime: self.castingSession.standbyWakeLastAttemptUptime,
                    attemptCount: self.castingSession.standbyWakeAttemptCount,
                    retryInFlight: self.castingSession.standbyWakeRetryInFlight,
                    rendererHasPlayedInSession: self.castingSession.rendererHasPlayedInSession,
                    hasObservedRendererPlayback: self.castingObservedRendererPlayback,
                    playbackIsIntended: self.interruptionResumePolicy.playbackIsIntended,
                    timing: self.castingSession.standbyWakeTiming
                )

                switch wakeDecision {
                case .markAwake:
                    self.castingSession.markRendererAwake()
                    self.castingObservedRendererPlayback = true
                    self.isLoading = false
                    if !self.isPlaying {
                        self.isPlaying = true
                        self.syncCastingRuntimeKeepAlive()
                        self.updateNowPlayingInfo()
                        self.updatePlaybackState()
                    }
                case .waitTransitioning, .keepWaiting:
                    if !self.isPlaying, !self.isLoading {
                        self.isLoading = true
                        self.updatePlaybackState()
                    }
                    continue
                case .retryNow:
                    await self.retryStandbyWakeCast(controller: controller, generation: sampleGeneration)
                    continue
                case .expireWindow:
                    let lastError = self.castingSession.standbyWakeLastError
                    self.castingSession.clearStandbyWake()
                    self.isLoading = false
                    self.isPlaying = false
                    self.syncCastingRuntimeKeepAlive()
                    self.showPlaybackError(lastError ?? String(localized: "playback_error_connection"))
                    self.updateNowPlayingInfo()
                    self.updatePlaybackState()
                    continue
                case .none:
                    guard pollSucceeded else { continue }
                }

                guard pollSucceeded else { continue }

                if RemoteRendererTransportPolicy.didAdvanceToPreloadedTrack(
                    reportedTrackURI: pos.trackURI,
                    currentURI: self.castingSession.activeURI,
                    preloadedNextURI: self.castingSession.preloadedNext?.uri
                ) {
                    self.commitPreloadedCastAdvance(
                        controller: controller,
                        generation: sampleGeneration,
                        reportedTime: pos.currentTime,
                        reportedDuration: pos.duration
                    )
                    continue
                }

                if RemoteRendererTransportPolicy.shouldAdvanceAtCueBoundary(
                    physicalTime: pos.currentTime,
                    cueEndTime: self.castingSession.cueEndTime,
                    hasObservedPlayback: self.castingObservedRendererPlayback
                ) {
                    self.castingObservedRendererPlayback = false
                    await self.advanceAfterCastingTrackEnd()
                    continue
                }

                if RemoteRendererTransportPolicy.shouldAdvanceAfterTrackEnd(
                    state: state,
                    hasObservedPlayback: self.castingObservedRendererPlayback,
                    lastKnownTime: self.currentTime,
                    knownDuration: self.duration
                ) {
                    self.castingObservedRendererPlayback = false
                    await self.advanceAfterCastingTrackEnd()
                    continue
                }
                if pos.currentTime >= 0 {
                    self.advanceClock(to: max(0, pos.currentTime - self.castingSession.cueStartOffset))
                }
                if self.castingSession.cueEndTime == nil, pos.duration > 0 {
                    self.duration = pos.duration
                }
                guard let isRendererPlaying = RemoteRendererTransportPolicy.isRenderingAudio(state) else { continue }
                if isRendererPlaying {
                    self.castingObservedRendererPlayback = true
                    if state == .playing { self.castingSession.markRendererAwake() }
                    if self.isLoading { self.isLoading = false }
                }
                if self.isPlaying != isRendererPlaying {
                    self.isPlaying = isRendererPlaying
                    self.syncCastingRuntimeKeepAlive()
                    self.updateNowPlayingInfo()
                    self.updatePlaybackState()
                }
            }
        }
    }

    // MARK: - Private Standby Wake Helpers

    private func negotiateSinkProtocolsIfNeeded(
        on controller: RemoteRendererController,
        generation: UInt64
    ) async {
        guard controller.renderer.sinkProtocolInfo.isEmpty,
              controller.renderer.connectionManagerControlURL != nil else { return }
        guard let sinks = try? await controller.getProtocolInfo(), !sinks.isEmpty else { return }
        guard castingCommandGeneration == generation,
              castingController === controller else { return }
        var updated = controller.renderer
        updated.sinkProtocolInfo = sinks
        controller.renderer = updated
        castingRenderer = updated
        plog("📡 Cast: negotiated \(sinks.count) sink profiles (DSD=\(updated.supportsNativeDSD))")
    }

    private func performCastTransportStart(
        song: Song,
        metadata: DLNACastTrackMetadata,
        startSeconds: TimeInterval,
        autoPlay: Bool,
        controller: RemoteRendererController,
        generation: UInt64
    ) async throws {
        let loaded = try await loadCastTrack(metadata, on: controller, generation: generation)
        guard castingCommandGeneration == generation,
              castingController === controller,
              currentSong?.id == song.id,
              !autoPlay || interruptionResumePolicy.playbackIsIntended else { return }
        guard loaded else {
            throw NSError(
                domain: "Primuse.DLNA",
                code: 701,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "cast_error_track_change_rejected")]
            )
        }
        if autoPlay {
            try await controller.play()
            guard castingCommandGeneration == generation,
                  castingController === controller,
                  interruptionResumePolicy.playbackIsIntended else {
                try? await controller.pause()
                return
            }
            isPlaying = true
            isLoading = false
        }
        let physicalStart = castingSession.cueStartOffset + startSeconds
        if physicalStart > 0 {
            try? await Task.sleep(for: .milliseconds(200))
            guard castingCommandGeneration == generation,
                  castingController === controller,
                  currentSong?.id == song.id,
                  !autoPlay || interruptionResumePolicy.playbackIsIntended else { return }
            try? await controller.seek(toSeconds: physicalStart)
        }
        guard castingCommandGeneration == generation,
              castingController === controller,
              currentSong?.id == song.id else { return }
        syncCastingRuntimeKeepAlive()
        plog("📡 Cast: '\(song.title)' [\(metadata.mimeType), relay=\(castingSession.activeUsesLocalServer)] → \(controller.renderer.friendlyName)")
        if autoPlay {
            scheduleCastingNextTrackPreload(
                currentSong: song,
                controller: controller,
                generation: generation
            )
        }
    }

    private func retryStandbyWakeCast(
        controller: RemoteRendererController,
        generation: UInt64
    ) async {
        guard let song = currentSong,
              interruptionResumePolicy.playbackIsIntended,
              !castingSession.standbyWakeRetryInFlight else { return }
        castingSession.standbyWakeRetryInFlight = true
        castingSession.armStandbyWakeIfNeeded(nowUptime: ProcessInfo.processInfo.systemUptime)
        isLoading = true
        updatePlaybackState()
        defer {
            if castingController === controller, castingCommandGeneration == generation {
                castingSession.standbyWakeRetryInFlight = false
            }
        }

        await negotiateSinkProtocolsIfNeeded(on: controller, generation: generation)
        guard castingCommandGeneration == generation,
              castingController === controller,
              currentSong?.id == song.id,
              interruptionResumePolicy.playbackIsIntended else { return }

        plog("📡 Cast: standby wake retry #\(castingSession.standbyWakeAttemptCount) for '\(song.title)' → \(controller.renderer.friendlyName)")
        do {
            let metadata: DLNACastTrackMetadata
            if let existing = castingSession.activeTrackMetadata {
                metadata = existing
            } else {
                let resolved = try await resolveCastMedia(for: song, renderer: controller.renderer)
                guard castingCommandGeneration == generation,
                      castingController === controller,
                      currentSong?.id == song.id else { return }
                castingSession.activeURI = resolved.metadata.uri
                castingSession.activeTrackMetadata = resolved.metadata
                castingSession.activeMediaToken = resolved.mediaToken
                castingSession.activeArtworkToken = resolved.artworkToken
                castingSession.activeUsesLocalServer = resolved.usesLocalServer
                DLNAMediaServer.shared.setPinnedTokens(castingSession.pinnedMediaTokens)
                metadata = resolved.metadata
            }
            try await performCastTransportStart(
                song: song,
                metadata: metadata,
                startSeconds: castingSession.activeSeekStartSeconds,
                autoPlay: true,
                controller: controller,
                generation: generation
            )
        } catch {
            handleCastTransportFailure(
                error,
                songTitle: song.title,
                autoPlay: true,
                controller: controller,
                generation: generation
            )
        }
    }

    private func handleCastTransportFailure(
        _ error: Error,
        songTitle: String,
        autoPlay: Bool,
        controller: RemoteRendererController,
        generation: UInt64
    ) {
        guard castingCommandGeneration == generation,
              castingController === controller else { return }
        let nsError = error as NSError
        let now = ProcessInfo.processInfo.systemUptime
        let canKeepWaking = autoPlay
            && !castingSession.rendererHasPlayedInSession
            && interruptionResumePolicy.playbackIsIntended
            && !RemoteRendererStandbyWakePolicy.isPermanentError(
                domain: nsError.domain,
                code: nsError.code,
                description: error.localizedDescription
            )
            && (castingSession.standbyWakeDeadlineUptime.map { now < $0 } ?? false)

        if canKeepWaking {
            castingSession.recordStandbyWakeFailure(nowUptime: now, message: error.localizedDescription)
            isPlaying = false
            isLoading = true
            syncCastingRuntimeKeepAlive()
            plog("📡 Cast: waiting for '\(controller.renderer.friendlyName)' standby wake (\(error.localizedDescription))")
            return
        }

        if nsError.domain == "Primuse.DLNA", nsError.code == 701 {
            Task { try? await controller.stop() }
        }
        castingSession.clearStandbyWake()
        plog("⚠️ Cast playback failed for '\(songTitle)': \(error.localizedDescription)")
        isLoading = false
        isPlaying = false
        syncCastingRuntimeKeepAlive()
        showPlaybackError(error.localizedDescription)
    }

    private func advanceAfterCastingTrackEnd() async {
        guard isCastingMode,
              let ticket = playbackAdvancePolicy.activeTicket else { return }
        plog("📡 Cast: renderer finished '\(currentSong?.title ?? "nil")' → advancing queue")
        await handleTrackEnd(advanceTicket: ticket, trigger: "cast-track-end", transportIsActive: true)
        syncCastingRuntimeKeepAlive()
    }
}
