import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MediaPlayer
import Observation
import PrimuseKit
import SFBAudioEngine
#if os(iOS)
import CarPlay
import UIKit
import WidgetKit
#elseif os(macOS)
import AppKit
import UniformTypeIdentifiers
import WidgetKit
#endif

extension AudioPlayerService {
    @discardableResult
    func play(station: RadioStation, within stations: [RadioStation] = []) async -> Bool {
        playbackSessionRestoreLifecycle.supersedeForPlaybackIntent()
        // 从有声书切到电台:趁播放头还是书的位置先记下来。不记的话只剩最多 15 秒前的
        // 自动保存,续播再回退 5 秒,回到书里就比离开时靠前一截。
        rememberSpokenWordPosition(force: true)
        let resolutionID = UUID()
        let resolutionGeneration = playbackAdvancePolicy.generation
        pendingRadioResolutionID = resolutionID
        let url: URL
        do {
            url = try await resolveRadioStreamURL(for: station, forceRefresh: false)
        } catch {
            guard pendingRadioResolutionID == resolutionID,
                  playbackAdvancePolicy.generation == resolutionGeneration else { return false }
            pendingRadioResolutionID = nil
            plog(
                "⚠️ Radio URL resolution failed sourceBacked="
                    + "\(station.requiresSourceStreamResolution) errorType=\(String(reflecting: type(of: error)))"
            )
            // 包装清单取不到多半是网络问题,不是地址写错了。
            let needsNetworkToResolve = station.requiresSourceStreamResolution
                || RadioImportParser.isPlaylistWrapper(station.streamURL)
            showPlaybackError(String(localized: needsNetworkToResolve
                ? "playback_error_connection"
                : "radio_invalid_url"))
            return false
        }
        guard pendingRadioResolutionID == resolutionID,
              playbackAdvancePolicy.generation == resolutionGeneration else { return false }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil else {
            pendingRadioResolutionID = nil
            showPlaybackError(String(localized: "radio_invalid_url"))
            return false
        }
        if TrustedHTTPTransport.requiresPlainSocket(for: url),
           let trustTarget = TrustedHTTPTransport.trustTarget(for: url),
           !SSLTrustStore.allowsInsecureHTTPHostSync(domain: trustTarget) {
            // 没被允许过的明文主机一律先问用户:从首页卡片、订阅清单、车机或 `.pls` 包装拆出来的
            // 真实流起播时,电台页都没有机会先问。允许后照常起播,拒绝才停下。
            let approved = await SSLTrustStore.shared.requestInsecureHTTPTrust(domain: trustTarget)
            guard pendingRadioResolutionID == resolutionID,
                  playbackAdvancePolicy.generation == resolutionGeneration else { return false }
            guard approved else {
                pendingRadioResolutionID = nil
                showPlaybackError(String(format: String(localized: "insecure_http_permission_required %@"), trustTarget))
                return false
            }
        }
        registerPlayIntent()
        pendingRadioResolutionID = resolutionID
        let transportGeneration = playbackAdvancePolicy.generation

        let id = UUID()
        playID = id
        // 拖动进度触发的整文件物化会一直下到底, 切到电台同样要取消, 否则被
        // 放弃的传输继续占用带宽和缓存配额 (它只在下载完成后才检查 playID)。
        // 重入说明同 play(song:): 唯一能从 seek 任务走到这里的是
        // handleTrackEnd → next()/previous() 的电台分支, 那里已先摘掉句柄。
        seekTask?.cancel()
        seekTask = nil
        resetDecodedBufferHealth(resetRecoveryAttempts: true)
        beginPlaybackErrorScope()
        clearPendingPlaybackRecovery()
        radioReconnectTask?.cancel()
        radioReconnectTask = nil
        radioReconnectAttempt = 0
        radioResolvedStreamURL = url
        let needsDecoded = RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: station.streamFormat,
            resolvedURL: url,
            voiceEnhancementActive: isRadioVoiceEnhancementEnabled(for: station),
            outputAllowsEffects: playbackSettings.outputMode == .effects
        )
        radioPrefersDecodedTransport = needsDecoded
        radioDidAttemptDecodedFallback = needsDecoded
        radioDecodedFallbackNeedsValidation = false

        if let controller = castingController {
            castingPositionTask?.cancel()
            castingPositionTask = nil
            try? await controller.stop()
            castingRenderer = nil
            castingController = nil
        }
        guard playbackAdvancePolicy.generation == transportGeneration,
              pendingRadioResolutionID == resolutionID,
              playID == id,
              interruptionResumePolicy.playbackIsIntended else {
            plog("🛡️ Radio start cancelled during renderer handoff")
            return false
        }
        pendingRadioResolutionID = nil
        appleMusicPlaybackTask?.cancel()
        appleMusicPlaybackTask = nil
        appleMusicTimeoutTask?.cancel()
        appleMusicTimeoutTask = nil
        activeAppleMusicRequestID = nil
        stopAppleMusicMirror()
        AppServices.shared.appleMusic.stopAppleMusic()
        isPrimuseManagingAppleMusicQueue = false

        let deferredStreamingDownloadSongID = retireStreamingDownloadPreparation()
        if !isLiveRadio,
           StreamingDownloadRetirementPolicy.shouldFinalizePreviousSession(
            previousSongID: currentSong?.id,
            newSongID: nil,
            retiredSongID: deferredStreamingDownloadSongID
           ),
           let previous = currentSong {
            sourceManager?.finalizeStreamingSession(for: previous)
            ScrobbleService.shared.handlePlaybackStopped()
            PlayHistoryStore.shared.endSession()
        }
        decodingTask?.cancel()
        decodingTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        cancelGaplessTasks()
        cancelCrossfadeAttempt()
        sourceManager?.cancelBackgroundAudioCaching(keeping: [])
        audioEngine.releaseHardwareForExternalPlayback()
        hasPreparedLocalPlayback = false
        stopMusicVideoPlayback(clearPlayer: true)
        stopTimeUpdater()
        radioPlaybackController.stop()
        rememberCurrentPodcastQueue()
        #if os(iOS)
        rememberSingleSongForCarPlay()
        #endif
        rememberCurrentMusicQueue()
        remembersMusicQueue = false

        playbackKind = .liveRadio
        currentRadioStation = station
        clearRadioMetadataState()
        radioStreamFormat = station.streamFormat
        radioBitRate = station.bitRate
        radioStationOrder = RadioStationOrdering.sorted(
            stations.isEmpty ? [station] : stations.filter { !$0.isDeleted }
        )
        if !radioStationOrder.contains(where: { $0.id == station.id }) {
            radioStationOrder.append(station)
        }
        currentSong = station.playbackSong
        handleSpokenWordItemChange(to: nil)
        currentTime = 0
        duration = 0
        isAtTrackEnd = false
        isPlaying = false
        isLoading = true
        radioPlaybackStartedAt = nil
        queueEntries = []
        currentIndex = 0
        invalidateQueueTransitions()
        AppServices.shared.radioStationsStore.markPlayed(station.id)

        _ = AudioSessionManager.shared.activatePlaybackSession()
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()
        startRadioTransport(station: station, playID: id)
        // 正在听的这个台最值得有一张图。发现全程在后台，起播不等它。
        RadioLogoDiscoveryService.shared.discoverIfNeeded(for: [station])
        return true
    }

    func prepareExternalAVPlayerHandoff() {
        audioEngine.releaseHardwareForExternalPlayback()
        _ = AudioSessionManager.shared.activatePlaybackSession()
        stopMusicVideoPlayback(clearPlayer: true)
    }

    func handleSleepTimerEndDateCleared(previous: Date?) {
        if let previous, sleepTimerEndDate == nil, !isPlaying, previous.timeIntervalSinceNow <= 2 {
            ScreenIdleHoldController.shared.noteSleepTimerStop()
        }
    }

    func handleSleepStopAfterSongIDChanged(previous: String?) {
        if let previous, sleepStopAfterSongID == nil {
            if selectedChapterSleep?.chapter.songID == previous { selectedChapterSleep = nil }
            if previous == currentSong?.id { ScreenIdleHoldController.shared.notePendingSleepTimerStop() }
        }
        if sleepStopAfterSongID != previous { synchronizeAppleMusicQueue() }
    }

    func handleSleepStopAfterChapterCleared(previous: SpokenWordChapterSleepLock?) {
        if let previous, sleepStopAfterChapter == nil, previous.songID == currentSong?.id {
            ScreenIdleHoldController.shared.notePendingSleepTimerStop()
        }
    }

    func probeImportedRadioStations(_ stations: [RadioStation]) async {
        // 导入后的可达性抽查只记日志，避免为整份清单逐台发起网络请求。
        for station in stations.prefix(12) {
            guard !Task.isCancelled else { return }
            guard let url = station.url, !RadioTransportRoutingPolicy.isRadioTunesStream(url),
                  !RadioImportParser.isPlaylistWrapper(station.streamURL) else { continue }
            if case .failure = await testRadioStream(url: url) {
                plog("📻 batch add: stream unreachable — \(station.name)")
            }
        }
    }

    func testRadioStream(url original: URL) async -> Result<Void, Error> {
        let url: URL
        do {
            url = try await unwrappedRadioURL(original)
        } catch {
            return .failure(error)
        }
        if TrustedHTTPTransport.requiresPlainSocket(for: url),
           let trustTarget = TrustedHTTPTransport.trustTarget(for: url),
           !SSLTrustStore.allowsInsecureHTTPHostSync(domain: trustTarget) {
            return .failure(TrustedHTTPTransportError.permissionRequired(host: trustTarget))
        }
        let inferredFormat = RadioStreamFormat.inferred(from: url)
        let radioTunes = RadioTransportRoutingPolicy.isRadioTunesStream(url)
        if inferredFormat == .flac || (inferredFormat != .hls && radioTunes) {
            return await testDecodedRadioStream(url: url, allowsAnyFormat: radioTunes)
        }
        let nativeResult = await RadioPlaybackController.probe(url: url)
        guard case .failure = nativeResult, inferredFormat == .automatic else {
            return nativeResult
        }
        let decodedResult = await testDecodedRadioStream(url: url)
        if case .success = decodedResult { return decodedResult }
        return nativeResult
    }

    private func testDecodedRadioStream(url: URL, allowsAnyFormat: Bool = false) async -> Result<Void, Error> {
        let source = RadioLiveStreamSource(url: url, allowsAnyFormat: allowsAnyFormat)
        defer { source.cancel() }
        do {
            let prepared = try await source.prepare()
            guard let outputFormat = AVAudioFormat(
                standardFormatWithSampleRate: 44_100,
                channels: 2
            ) else {
                return .failure(AudioDecoderError.converterCreationFailed)
            }
            let stream = radioFLACDecoder.decode(
                from: source,
                prepared: prepared,
                outputFormat: outputFormat
            )
            let iterator = BufferIteratorBox(stream.makeAsyncIterator())
            let firstBuffer = try await awaitFirstBuffer(from: iterator, timeoutSeconds: 15)
            return firstBuffer?.frameLength ?? 0 > 0
                ? .success(())
                : .failure(AudioDecoderError.decodingFailed("No live audio frames"))
        } catch {
            return .failure(error)
        }
    }

    private func startRadioTransport(station: RadioStation, playID id: UUID) {
        guard let url = radioResolvedStreamURL,
              playID == id,
              currentRadioStation?.id == station.id,
              interruptionResumePolicy.playbackIsIntended,
              !interruptionResumePolicy.isAwaitingInterruptionEnd else { return }
        radioPlaybackController.stop()
        radioLiveStreamSource?.cancel()
        radioLiveStreamSource = nil
        decodingTask?.cancel()
        decodingTask = nil

        if radioPrefersDecodedTransport {
            audioEngine.stopPlayback()
            startDecodedRadioTransport(station: station, url: url, playID: id)
            return
        }
        audioEngine.releaseHardwareForExternalPlayback()
        radioUsesDecodedTransport = false
        radioPlaybackController.start(url: url, volume: audioEngine.userVolume) { [weak self] event in
            guard let self, self.playID == id, self.currentRadioStation?.id == station.id else { return }
            self.handleRadioEvent(event, station: station, playID: id)
        }
    }

    private func startDecodedRadioTransport(
        station: RadioStation,
        url: URL,
        playID id: UUID
    ) {
        radioUsesDecodedTransport = true
        let source = RadioLiveStreamSource(url: url, allowsAnyFormat: true) { [weak self] source, metadata in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playID == id,
                      self.radioLiveStreamSource === source,
                      self.currentRadioStation?.id == station.id else { return }
                self.handleRadioEvent(.metadata(metadata), station: station, playID: id)
            }
        }
        radioLiveStreamSource = source
        handleRadioEvent(.loading, station: station, playID: id)

        decodingTask = Task { [weak self, source] in
            guard let self else { return }
            do {
                let prepared = try await source.prepare()
                guard !Task.isCancelled,
                      self.playID == id,
                      self.currentRadioStation?.id == station.id,
                      self.radioLiveStreamSource === source,
                      self.interruptionResumePolicy.playbackIsIntended,
                      !self.interruptionResumePolicy.isAwaitingInterruptionEnd else { return }

                let settings = self.playbackSettings.snapshot()
                _ = AudioSessionManager.shared.activatePlaybackSession()
                try self.audioEngine.configure(
                    outputMode: settings.outputMode,
                    directSourceFormat: nil,
                    isDSDCarrier: false
                )
                self.audioEngine.applyPlaybackRate(1)
                // 直播流保持原声, 歌曲的升降调不带过来。
                self.audioEngine.applyUserPitch(cents: 0)
                self.applySpatialAudioSettings()
                self.audioEffectsService.applySettings()
                self.equalizerService.applySettings()
                self.applySpokenWordVoiceBoost()
                guard let outputFormat = self.audioEngine.outputFormat else {
                    throw AudioDecoderError.decodingFailed("Audio engine not ready")
                }
                try self.audioEngine.start()
                self.audioEngine.resetPlayerVolume()

                let stream = self.radioFLACDecoder.decode(
                    from: source,
                    prepared: prepared,
                    outputFormat: outputFormat
                )
                let iterator = BufferIteratorBox(stream.makeAsyncIterator())
                guard let firstBuffer = try await self.awaitFirstBuffer(
                    from: iterator,
                    timeoutSeconds: 15
                ) else {
                    throw AudioDecoderError.decodingFailed("No live audio frames")
                }
                guard !Task.isCancelled,
                      self.playID == id,
                      self.currentRadioStation?.id == station.id,
                      self.radioLiveStreamSource === source,
                      self.interruptionResumePolicy.playbackIsIntended,
                      !self.interruptionResumePolicy.isAwaitingInterruptionEnd else { return }

                self.audioEngine.scheduleBuffer(firstBuffer)
                self.hasPreparedLocalPlayback = true
                guard self.audioEngine.play() else {
                    throw AudioDecoderError.decodingFailed("Audio engine failed to start")
                }
                self.handleRadioEvent(
                    .ready(format: prepared.format, bitRate: prepared.bitRate),
                    station: station,
                    playID: id
                )
                self.handleRadioEvent(.playing, station: station, playID: id)
                self.consumeDecodedRadioStream(
                    iterator,
                    source: source,
                    station: station,
                    playID: id
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.playID == id,
                      self.currentRadioStation?.id == station.id,
                      self.radioLiveStreamSource === source else { return }
                self.finishDecodedRadioTransport(
                    source: source,
                    station: station,
                    playID: id,
                    message: error.localizedDescription
                )
            }
        }
    }

    private func consumeDecodedRadioStream(
        _ iterator: BufferIteratorBox,
        source: RadioLiveStreamSource,
        station: RadioStation,
        playID id: UUID
    ) {
        let gate = DecodedBufferGate(
            maxBufferedDuration: Self.decodedAudioLookahead,
            maxBufferedBytes: Self.maxInFlightDecodedBytes,
            maxBufferCount: Self.maxInFlightDecodedBufferCount
        )
        decodingTask = Task { [weak self, iterator, source, gate] in
            guard let self else { return }
            var lastBuffer: AVAudioPCMBuffer?
            var terminalMessage = String(localized: "radio_stream_ended")
            defer { Task { await gate.drain() } }

            do {
                while let buffer = try await iterator.next() {
                    guard !Task.isCancelled,
                          self.playID == id,
                          self.currentRadioStation?.id == station.id,
                          self.radioLiveStreamSource === source else { return }
                    if let previous = lastBuffer {
                        let bufferedDuration = Self.decodedBufferDuration(previous)
                        let bufferedByteCount = Self.decodedBufferByteCount(previous)
                        await gate.acquire(
                            duration: bufferedDuration,
                            byteCount: bufferedByteCount
                        )
                        guard !Task.isCancelled,
                              self.playID == id,
                              self.currentRadioStation?.id == station.id else { return }
                        self.audioEngine.scheduleBuffer(
                            previous,
                            completionCallbackType: .dataPlayedBack
                        ) { _ in
                            gate.release(
                                duration: bufferedDuration,
                                byteCount: bufferedByteCount
                            )
                        }
                    }
                    lastBuffer = buffer
                }
            } catch is CancellationError {
                return
            } catch {
                terminalMessage = error.localizedDescription
            }

            guard !Task.isCancelled,
                  self.playID == id,
                  self.currentRadioStation?.id == station.id,
                  self.radioLiveStreamSource === source else { return }
            if let lastBuffer {
                let message = terminalMessage
                self.audioEngine.scheduleBuffer(
                    lastBuffer,
                    completionCallbackType: .dataPlayedBack
                ) { [weak self, source] _ in
                    Task { @MainActor [weak self] in
                        self?.finishDecodedRadioTransport(
                            source: source,
                            station: station,
                            playID: id,
                            message: message
                        )
                    }
                }
            } else {
                finishDecodedRadioTransport(
                    source: source,
                    station: station,
                    playID: id,
                    message: terminalMessage
                )
            }
        }
    }

    private func finishDecodedRadioTransport(
        source: RadioLiveStreamSource,
        station: RadioStation,
        playID id: UUID,
        message: String
    ) {
        guard playID == id,
              currentRadioStation?.id == station.id,
              radioLiveStreamSource === source else { return }
        source.cancel()
        radioLiveStreamSource = nil
        decodingTask = nil
        audioEngine.stopPlayback()
        hasPreparedLocalPlayback = false
        if radioDecodedFallbackNeedsValidation {
            radioPrefersDecodedTransport = false
            radioDecodedFallbackNeedsValidation = false
        }
        handleRadioEvent(
            .failed(message: message, shouldReconnect: true),
            station: station,
            playID: id
        )
    }

    private func handleRadioEvent(
        _ event: RadioPlaybackController.Event,
        station: RadioStation,
        playID id: UUID
    ) {
        guard playID == id, currentRadioStation?.id == station.id else { return }
        switch event {
        case .loading:
            isLoading = true
            isPlaying = false
        case .ready(let format, let bitRate):
            if format != .automatic { radioStreamFormat = format }
            if let bitRate { radioBitRate = bitRate }
            updateRadioPresentation()
        case .playing:
            guard interruptionResumePolicy.playbackIsIntended,
                  !interruptionResumePolicy.isAwaitingInterruptionEnd else {
                stopRadioTransport(clearSelection: false)
                break
            }
            isLoading = false
            isPlaying = true
            if radioUsesDecodedTransport {
                radioDecodedFallbackNeedsValidation = false
            }
            radioReconnectAttempt = 0
            if radioPlaybackStartedAt == nil { radioPlaybackStartedAt = Date() }
            startTimeUpdater()
        case .buffering:
            isLoading = true
            isPlaying = false
        case .metadata(let metadata):
            applyRadioMetadata(metadata, station: station)

        case .subtitleTracks(let tracks):
            radioSubtitleTracks = tracks
            // 字幕不参与锁屏信息，直接返回，别为它重算一遍 now playing。
            return

        case .subtitle(let text):
            // 字幕一秒可能来好几条，绝不能每条都去刷锁屏和播放状态。
            radioSubtitleText = text
            return
        case .failed(let message, let shouldReconnect):
            if radioUsesDecodedTransport,
               radioPlaybackStartedAt == nil,
               station.streamFormat != .flac,
               radioResolvedStreamURL.map({ RadioStreamFormat.inferred(from: $0) != .flac }) == true {
                radioPrefersDecodedTransport = false
                radioDidAttemptDecodedFallback = true
                startRadioTransport(station: station, playID: id)
                return
            }
            if !radioUsesDecodedTransport,
               !radioDidAttemptDecodedFallback,
               station.streamFormat == .automatic,
               radioResolvedStreamURL.map({ RadioStreamFormat.inferred(from: $0) == .automatic }) == true {
                radioDidAttemptDecodedFallback = true
                radioPrefersDecodedTransport = true
                radioDecodedFallbackNeedsValidation = true
                startRadioTransport(station: station, playID: id)
                return
            }
            isLoading = false
            isPlaying = false
            stopTimeUpdater()
            showPlaybackError(message)
            if shouldReconnect {
                scheduleRadioReconnect(station: station, playID: id)
            }
        }
        updateNowPlayingInfo()
        updatePlaybackState()
    }

    /// 把电台推来的一条元数据落到界面状态上。
    ///
    /// 电台每隔几秒就会重复推送同一条，所以这里对「没有变化」的情况直接返回：
    /// 一次无谓的 `currentSong` 赋值会连带刷新锁屏信息和一整屏 SwiftUI。
    private func applyRadioMetadata(_ metadata: RadioLiveMetadata, station: RadioStation) {
        let isSameTitle = RadioStreamTitleParser.isSameTrack(
            radioNowPlaying?.title,
            metadata.title
        )
        let artwork = RadioLiveMetadataPolicy.resolvedArtworkURL(
            incoming: metadata,
            previousTitle: radioNowPlaying?.title,
            previousArtworkURL: radioNowPlayingArtworkURL
        )
        guard !isSameTitle || artwork != radioNowPlayingArtworkURL else { return }

        radioTitleHistory = RadioTitleHistoryPolicy.appending(metadata, to: radioTitleHistory)
        // 电台详情页的「刚播过」按台落盘；与该台最近一条相同的由存储自己挡掉。
        RadioTitleHistoryStore.shared.record(metadata, stationID: station.id)
        radioNowPlaying = metadata
        radioMetadataTitle = metadata.displayText ?? radioMetadataTitle
        radioNowPlayingArtworkURL = artwork
        updateRadioPresentation()
    }

    private func clearRadioMetadataState() {
        radioMetadataTitle = nil
        radioNowPlaying = nil
        radioNowPlayingArtworkURL = nil
        radioTitleHistory = []
        radioSubtitleTracks = []
        radioSelectedSubtitleTrackID = nil
        radioSubtitleText = nil
    }

    /// 播放页切字幕轨。没有字幕轨的流上调用是安全的空操作。
    func selectRadioSubtitleTrack(id: String?) {
        guard isLiveRadio else { return }
        radioSelectedSubtitleTrackID = id
        if id == nil { radioSubtitleText = nil }
        radioPlaybackController.selectSubtitleTrack(id: id)
    }

    private func updateRadioPresentation() {
        guard var station = currentRadioStation else { return }
        station.streamFormat = radioStreamFormat
        station.bitRate = radioBitRate
        currentRadioStation = station
        var song = station.playbackSong
        song.artistName = radioMetadataTitle ?? station.playbackSubtitle
        // 电台给了当前曲目的配图就用它 —— 比一张一成不变的台标更贴合此刻在放的内容。
        if let artwork = radioNowPlayingArtworkURL {
            song.coverArtFileName = artwork
        }
        currentSong = song
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()
    }

    private func scheduleRadioReconnect(station: RadioStation, playID id: UUID, immediate: Bool = false) {
        radioReconnectTask?.cancel()
        if immediate {
            radioReconnectAttempt = 0
        } else {
            radioReconnectAttempt += 1
        }
        let delay = RadioReconnectPolicy.backoffDelaySeconds(
            attempt: radioReconnectAttempt,
            immediate: immediate
        )
        isLoading = true
        RadioNetworkRecoveryObserver.shared.start(for: self)
        radioReconnectTask = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
            }
            guard let self,
                  self.playID == id,
                  self.currentRadioStation?.id == station.id,
                  self.interruptionResumePolicy.playbackIsIntended,
                  !self.interruptionResumePolicy.isAwaitingInterruptionEnd else { return }
            self.radioReconnectTask = nil
            if station.requiresSourceStreamResolution {
                do {
                    self.radioResolvedStreamURL = try await self.resolveRadioStreamURL(
                        for: station,
                        forceRefresh: true
                    )
                } catch {
                    guard self.playID == id,
                          self.currentRadioStation?.id == station.id else { return }
                    self.isLoading = false
                    self.isPlaying = false
                    self.showPlaybackError(String(localized: "playback_error_connection"))
                    self.updateNowPlayingInfo()
                    self.updatePlaybackState()
                    self.scheduleRadioReconnect(station: station, playID: id)
                    return
                }
            }
            self.radioPlaybackStartedAt = nil
            self.startRadioTransport(station: station, playID: id)
        }
    }

    @discardableResult
    func handleRadioNetworkRecoveryIfNeeded(isNetworkReachable: Bool = NetworkMonitor.shared.isReachable) -> Bool {
        guard let station = currentRadioStation,
              let id = playID,
              RadioStallWatchdogPolicy.shouldTriggerImmediateReconnectOnNetworkReachability(
                  isLiveRadio: isLiveRadio,
                  isNetworkReachable: isNetworkReachable,
                  playbackIntended: interruptionResumePolicy.playbackIsIntended,
                  awaitingInterruptionEnd: interruptionResumePolicy.isAwaitingInterruptionEnd,
                  hasPendingReconnect: radioReconnectTask != nil,
                  isPlaying: isPlaying
              ) else {
            return false
        }
        plog("📻 Network path recovered; reconnecting '\(station.name)' immediately")
        scheduleRadioReconnect(station: station, playID: id, immediate: true)
        return true
    }

    func stopRadioTransport(clearSelection: Bool) {
        RadioNetworkRecoveryObserver.shared.stop(for: self)
        radioReconnectTask?.cancel()
        radioReconnectTask = nil
        radioPlaybackController.stop()
        radioLiveStreamSource?.cancel()
        radioLiveStreamSource = nil
        if radioUsesDecodedTransport {
            decodingTask?.cancel()
            decodingTask = nil
            audioEngine.stopPlayback()
            hasPreparedLocalPlayback = false
        }
        radioUsesDecodedTransport = false
        radioPrefersDecodedTransport = false
        radioDidAttemptDecodedFallback = false
        radioDecodedFallbackNeedsValidation = false
        radioResolvedStreamURL = nil
        pendingRadioResolutionID = nil
        stopTimeUpdater()
        isPlaying = false
        isLoading = false
        currentTime = 0
        radioPlaybackStartedAt = nil
        if clearSelection {
            currentRadioStation = nil
            clearRadioMetadataState()
            radioStreamFormat = .automatic
            radioBitRate = nil
            radioStationOrder = []
            playbackKind = .track
            currentSong = nil
            applySpokenWordVoiceBoost()
        }
    }

    func recoverDecodedRadioTransportIfNeeded() {
        guard isLiveRadio, radioUsesDecodedTransport,
              let station = currentRadioStation,
              let id = playID else { return }
        #if !os(macOS)
        if configurationRecoveryOwnerPlayID == id {
            configurationRecoveryOwnerPlayID = nil
            return
        }
        #endif
        guard (isPlaying || isLoading),
              interruptionResumePolicy.playbackIsIntended,
              !interruptionResumePolicy.isAwaitingInterruptionEnd else { return }
        audioEngine.markHardwareConfigurationChanged()
        #if !os(macOS)
        configurationRecoveryOwnerPlayID = id
        #endif
        plog("📻 Rebuilding decoded radio transport after audio configuration change")
        startRadioTransport(station: station, playID: id)
    }

    func isRadioVoiceEnhancementEnabled(for station: RadioStation) -> Bool {
        let override = SpokenWordAudioEffectsPreferences.shared.override(forScopeID: station.audioEffectsScopeID)
        return SpokenWordAudioEffectsPolicy.effectiveVoiceBoost(
            space: .radio,
            override: override,
            globalSpokenWordEnabled: playbackSettings.spokenWordVoiceBoostEnabled,
            globalRadioEnabled: false
        )
    }

    /// 只有非 HLS 电台在音效模式下支持本地解码与人声增强。
    var canToggleCurrentRadioVoiceEnhancement: Bool {
        guard isLiveRadio, let station = currentRadioStation else { return false }
        return RadioTransportRoutingPolicy.supportsVoiceEnhancement(
            stationFormat: station.streamFormat,
            resolvedURL: radioResolvedStreamURL,
            activeFormat: radioStreamFormat,
            outputAllowsEffects: playbackSettings.outputMode == .effects && !isCastingMode
        )
    }

    var currentRadioVoiceEnhancementActive: Bool {
        isLiveRadio && currentEffectiveVoiceBoostEnabled
    }

    func toggleCurrentRadioVoiceEnhancement() {
        toggleVoiceBoostForCurrentItem()
    }

    func reconcileRadioTransportForAudioEffects() {
        applySpokenWordVoiceBoost()
        guard isLiveRadio,
              let station = currentRadioStation,
              let url = radioResolvedStreamURL,
              let id = playID,
              isPlaying || isLoading else { return }
        let desiredDecoded = RadioTransportRoutingPolicy.prefersDecodedTransport(
            stationFormat: station.streamFormat,
            resolvedURL: url,
            voiceEnhancementActive: isRadioVoiceEnhancementEnabled(for: station),
            outputAllowsEffects: playbackSettings.outputMode == .effects
        )
        let outputModeChangedOnDecoded = desiredDecoded && radioUsesDecodedTransport
            && audioEngine.outputMode != playbackSettings.outputMode
        guard desiredDecoded != radioUsesDecodedTransport || outputModeChangedOnDecoded else { return }
        radioPrefersDecodedTransport = desiredDecoded
        radioDidAttemptDecodedFallback = desiredDecoded
        plog("📻 Switching live radio transport decoded=\(desiredDecoded) for voice enhancement")
        startRadioTransport(station: station, playID: id)
    }

    private func resolveRadioStreamURL(
        for station: RadioStation,
        forceRefresh: Bool
    ) async throws -> URL {
        if station.requiresSourceStreamResolution {
            guard let sourceID = station.sourceID,
                  let serverStationID = station.serverStationID,
                  let sourceManager else {
                throw SourceError.fileNotFound("Radio source is unavailable")
            }
            return try await sourceManager.resolveServerRadioStream(
                sourceID: sourceID,
                stationID: serverStationID,
                forceRefresh: forceRefresh
            )
        }
        guard let url = station.url else {
            throw SourceError.fileNotFound(station.streamURL)
        }
        return try await unwrappedRadioURL(url)
    }

    private func unwrappedRadioURL(_ url: URL) async throws -> URL {
        guard RadioImportParser.isPlaylistWrapper(url.absoluteString) else { return url }
        // SHOUTcast 这类 `.pls` / `.m3u` 包装播放器不认,取回清单拆出真实流地址。
        guard let stream = try await RadioImportParser.unwrappedStreamURL(
            url.absoluteString,
            fetch: { try await RadioPlaylistDownloader.fetch($0) }
        ), let streamURL = URL(string: stream) else {
            throw RadioPlaylistDownloader.FetchError.undecodable
        }
        return streamURL
    }

    func refreshRadioStationOrder() {
        guard isLiveRadio, let current = currentRadioStation else { return }
        let stations = AppServices.shared.radioStationsStore.stations
        radioStationOrder = stations

        guard var updated = stations.first(where: { $0.id == current.id }) else {
            stopRadioTransport(clearSelection: true)
            updateNowPlayingInfo()
            updatePlaybackState()
            return
        }

        updated.streamFormat = radioStreamFormat
        updated.bitRate = radioBitRate
        currentRadioStation = updated
        var song = updated.playbackSong
        song.artistName = radioMetadataTitle ?? updated.playbackSubtitle
        if let artwork = radioNowPlayingArtworkURL {
            song.coverArtFileName = artwork
        }
        currentSong = song
        updateNowPlayingInfo()
        updateNowPlayingArtworkIfNeeded()
        updatePlaybackState()
    }
}

/// 仅在直播电台进入退避重连等待时监听 `NetworkMonitor.pathGeneration`：
/// 网络恢复可达即刻唤醒重连，正常播放或停止后不留常驻观察。
@MainActor
private final class RadioNetworkRecoveryObserver {
    static let shared = RadioNetworkRecoveryObserver()

    private weak var player: AudioPlayerService?
    private var lastObservedGeneration: UInt64 = 0
    private var isObserving = false

    func start(for player: AudioPlayerService) {
        self.player = player
        lastObservedGeneration = NetworkMonitor.shared.pathGeneration
        guard !isObserving else { return }
        isObserving = true
        trackNextPathChange()
    }

    func stop(for player: AudioPlayerService) {
        guard self.player === player else { return }
        self.player = nil
        isObserving = false
    }

    private func trackNextPathChange() {
        guard isObserving, player != nil else {
            isObserving = false
            return
        }
        withObservationTracking {
            _ = NetworkMonitor.shared.pathGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, let player = self.player else { return }
                let generation = NetworkMonitor.shared.pathGeneration
                if generation != self.lastObservedGeneration {
                    self.lastObservedGeneration = generation
                    _ = player.handleRadioNetworkRecoveryIfNeeded()
                }
                if player.isLiveRadio, player.radioReconnectTask != nil {
                    self.trackNextPathChange()
                } else {
                    self.isObserving = false
                }
            }
        }
    }
}
