import AVFoundation
import CoreMedia
import Foundation
import PrimuseKit

extension AudioVisualizerService {
    /// 为系统媒体库本地非 DRM 曲目（`ipod-library://` 或 `file://`）建立按需时间同步旁路频谱流。
    /// 仅在存在活跃频谱租约时在后台读取当前播放时刻附近的少量单声道 Float32 PCM 窗口，不接入任何音频输出硬件。
    @discardableResult
    func acquireAsset(
        owner: UUID,
        assetURL: URL,
        feed: Feed = .spectrum,
        positionProvider: @escaping @MainActor @Sendable () -> AssetPlaybackPosition,
        onUnreadable: (@MainActor @Sendable (URL) -> Void)? = nil
    ) -> Bool {
        guard Self.isLocalVisualizerAssetURL(assetURL) else { return false }

        if self.assetURL == assetURL, pollTask != nil {
            assetPositionProvider = positionProvider
            if let onUnreadable { assetFailureHandler = onUnreadable }
            if owners[owner] != feed {
                let previous = Set(owners.values)
                owners[owner] = feed
                if Set(owners.values) != previous { startAssetPolling() }
            }
            return true
        }

        let retainedOwners = owners
        stopPipeline()
        owners = retainedOwners
        owners[owner] = feed
        self.assetURL = assetURL
        assetPositionProvider = positionProvider
        assetFailureHandler = onUnreadable
        startAssetPolling()
        return true
    }

    nonisolated static func isLocalVisualizerAssetURL(_ url: URL) -> Bool {
        if url.isFileURL { return true }
        return url.scheme?.lowercased() == "ipod-library"
    }

    func startAssetPolling() {
        pollTask?.cancel()
        pollGeneration &+= 1
        guard let url = assetURL, let positionProvider = assetPositionProvider else { return }
        let generation = pollGeneration
        let pacing = self.pacing
        let wantsSpectrum = owners.values.contains(.spectrum)
        let wantsBass = owners.values.contains(.bassPulse)
        if !wantsBass { bassPulse = PlayerBackdropBassPulse() }
        let initialPulse = bassPulse
        let onFailure = assetFailureHandler

        pollTask = Task.detached(priority: .userInitiated) { [weak self] in
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  !Task.isCancelled else {
                await MainActor.run { [weak self] in
                    guard let self, self.pollGeneration == generation else { return }
                    onFailure?(url)
                }
                return
            }

            let detectedRate: Double = await {
                guard let desc = try? await track.load(.formatDescriptions).first,
                      let basic = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                      basic.mSampleRate.isFinite,
                      basic.mSampleRate >= 8_000 else {
                    return 44_100
                }
                return min(basic.mSampleRate, 192_000)
            }()
            guard !Task.isCancelled else { return }

            let ring = SpectrumSampleRing(capacityPowerOfTwo: 17)
            let spectrum = wantsSpectrum
                ? FFTAnalyzer(log2n: Self.spectrumFFTExponent, bandCount: Self.bandCount) : nil
            let bass = wantsBass ? FFTAnalyzer.forBass(sampleRate: detectedRate) : nil
            var pulse = initialPulse
            var cursor = AssetPCMSourceCursor(asset: asset, track: track, sampleRate: detectedRate)

            let initialPos = await positionProvider()
            guard cursor.reopen(around: max(0, initialPos.time), ring: ring) else {
                await MainActor.run { [weak self] in
                    guard let self, self.pollGeneration == generation else { return }
                    onFailure?(url)
                }
                return
            }

            var lastTargetSample: Int64?
            let interval = Duration.seconds(max(pacing.pollInterval, 1.0 / 60.0))

            while !Task.isCancelled {
                let pos = await positionProvider()
                if pos.isPlaying, pos.time.isFinite {
                    let targetSample = Int64((max(0, pos.time) * detectedRate).rounded())
                    if let windowEnd = cursor.advance(to: targetSample, ring: ring), windowEnd > 0 {
                        let deltaSamples = lastTargetSample.map { max(0, targetSample - $0) } ?? Int64(1 << Self.spectrumFFTExponent)
                        let elapsed = deltaSamples > 0 ? Double(deltaSamples) / detectedRate : pacing.pollInterval
                        lastTargetSample = targetSample

                        let levels = spectrum.map {
                            $0.readWindow(from: ring, endingAt: windowEnd)
                            return $0.bandLevels(bandCount: Self.bandCount, sampleRate: detectedRate, elapsed: elapsed)
                        }
                        if let bass {
                            bass.readWindow(from: ring, endingAt: windowEnd)
                            pulse.update(power: bass.bassPower(sampleRate: detectedRate), elapsed: max(elapsed, 0.01))
                        }
                        let currentPulse = bass == nil ? nil : pulse
                        await MainActor.run { [weak self] in
                            guard let self, self.pollGeneration == generation else { return }
                            if let levels {
                                self.latestBandLevels = levels
                                self.bandLevels = levels
                            }
                            if let currentPulse { self.bassPulse = currentPulse }
                        }
                    }
                }
                try? await Task.sleep(for: interval)
            }
            cursor.cancel()
        }
    }
}

@MainActor
extension AudioPlayerService {
    /// 当前正在通过 `AVPlayer`（如导入系统「音乐」资料库的非 DRM 曲目或本地多声道文件）或 `ApplicationMusicPlayer`
    /// 播放且具备可读本机资产地址（`ipod-library://` / `file://`）时，返回该地址供频谱采样。
    var localVisualizerAssetURL: URL? {
        if isLiveRadio || isCastingMode || isMusicVideoPlaybackActive { return nil }
        if isSystemAudioPlaybackActive {
            if let asset = activeSystemMediaPlayer?.currentItem?.asset as? AVURLAsset,
               AudioVisualizerService.isLocalVisualizerAssetURL(asset.url) {
                return asset.url
            }
            if let song = currentSong,
               let url = AppServices.shared.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song),
               AudioVisualizerService.isLocalVisualizerAssetURL(url) {
                return url
            }
            return nil
        }
        if isAppleMusicMode,
           let song = currentSong,
           let url = AppServices.shared.appleMusicLibrary.loadedImportedFilePlaybackURL(for: song),
           AudioVisualizerService.isLocalVisualizerAssetURL(url) {
            return url
        }
        return nil
    }

    func lacksRealtimeVisualizerFeed(missingSongID: String?) -> Bool {
        if isLiveRadio || isCastingMode || isMusicVideoPlaybackActive || audioEngine.isDirectHALActive { return true }
        if isAppleMusicMode || isSystemAudioPlaybackActive {
            guard localVisualizerAssetURL != nil else { return true }
        }
        guard let songID = currentSong?.id else { return false }
        return missingSongID == songID
    }

    func hasRealtimeVisualizerFeed(unavailableSongID: String?) -> Bool {
        guard currentSong != nil else { return false }
        return !lacksRealtimeVisualizerFeed(missingSongID: unavailableSongID)
    }

    func visualizerPlaybackPosition() -> AudioVisualizerService.AssetPlaybackPosition {
        let time: TimeInterval
        if isSystemAudioPlaybackActive,
           let seconds = activeSystemMediaPlayer?.currentTime().seconds,
           seconds.isFinite, seconds >= 0 {
            time = seconds
        } else {
            time = interpolatedTime()
        }
        return AudioVisualizerService.AssetPlaybackPosition(
            time: max(0, time),
            isPlaying: isPlaying && !isLoading
        )
    }

    /// 自家音频图出声时接入 `AVAudioEngine` 实时 tap；当前走系统媒体库本地曲目（`AVPlayer` / `MusicKit`）时
    /// 接入时间同步旁路 PCM 频谱。后一种情况里音频图可能还开着（上一首是自家播的），但那里只有静音，不挂它
    /// （规则见 `RealtimeVisualizerFeedPolicy`）。
    func attachRealtimeVisualizer(
        _ visualizer: AudioVisualizerService,
        owner: UUID,
        pacing: SpectrumPublishPacing,
        feed: AudioVisualizerService.Feed = .spectrum,
        onAssetUnreadable: (@MainActor @Sendable (String?) -> Void)? = nil
    ) -> Bool {
        let engine = audioEngine.engineForVisualizer
        let assetURL = localVisualizerAssetURL
        let source = RealtimeVisualizerFeedPolicy.source(
            engineOwnsAudio: !isSystemMediaPlaybackActive && !isAppleMusicMode,
            engineIsRunning: engine?.isRunning == true,
            hasLocalAsset: assetURL != nil
        )
        if source == .engineTap,
           let engine,
           let tapNode = audioEngine.visualizerTapNode {
            visualizer.setPacing(pacing)
            if visualizer.acquire(owner: owner, engine: engine, on: tapNode, feed: feed) {
                return true
            }
        }
        if source == .assetFeed, let assetURL {
            visualizer.setPacing(pacing)
            let songID = currentSong?.id
            return visualizer.acquireAsset(
                owner: owner,
                assetURL: assetURL,
                feed: feed,
                positionProvider: { [weak self] in
                    self?.visualizerPlaybackPosition() ?? .paused
                },
                onUnreadable: { [weak self] failedURL in
                    guard let self, self.localVisualizerAssetURL == failedURL else { return }
                    visualizer.release(owner: owner)
                    onAssetUnreadable?(songID)
                }
            )
        }
        if isAppleMusicMode, let song = currentSong {
            Task { @MainActor in
                _ = await AppServices.shared.appleMusicLibrary.importedFilePlaybackURL(for: song)
            }
        }
        return false
    }
}
