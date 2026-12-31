import AVFoundation
import Foundation
import PrimuseKit

extension AudioPlayerService {
    /// Negotiates the render graph before decoder creation. DoP is only used
    /// when a DSP-free graph is selected and the output reports the exact DoP
    /// carrier sample rate. Unsupported routes safely fall back to PCM and
    /// record the concrete reason for display in Now Playing and Settings.
    func configureOutputPipeline(
        for song: Song,
        url: URL,
        expectedPlayID: UUID,
        forceDSDToPCM: Bool = false,
        reacquiringLocalRouteFocus: Bool = false
    ) async throws -> DSDPlaybackMode {
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
        let configurationToken = beginOutputPipelineConfiguration(expectedPlayID: expectedPlayID)
        defer { endOutputPipelineConfiguration(configurationToken) }
        let settings = playbackSettings.snapshot()
        let graphMode = outputMode(for: song)
        let isLocalDSD = url.isFileURL && nativeDecoder.isDSD(url)
        try activateAudioSession(reacquiringLocalRouteFocus)
        // 把会话激活与后面的采样率协商分开计时:每首都重设会话值不值得省,看这一段(#170)。
        logPlayStage("session-activated", playID: expectedPlayID)
        #if os(macOS)
        audioEngine.coreAudioDirectHALRequested = settings.coreAudioDirectHALEnabled
        audioEngine.prepareExclusiveOutput(
            requested: effectiveExclusiveOutputRequested(settings, graphMode: graphMode),
            graphMode: graphMode
        )
        #endif

        var fallbackReason = DSDOutputProbePolicy.effectsModeFallbackReason(
            isLocalDSD: isLocalDSD,
            outputModeIsHighFidelity: graphMode == .highFidelity,
            prefersExplicitDoP: settings.dsdPlaybackMode == .dop
        )
        if isLocalDSD, forceDSDToPCM, settings.dsdPlaybackMode != .pcm {
            fallbackReason = .carrierFormatRejected
        }

        // 打开 DSD 解码器要同步读文件头, 在 NAS / Files provider 上是真实
        // I/O。放到主线程外做, 回来后必须重新校验代次, 否则被顶掉的请求会
        // 继续去配置引擎。
        let probe = DSDOutputProbePolicy.required(
            isLocalDSD: isLocalDSD,
            outputModeIsHighFidelity: graphMode == .highFidelity,
            dsdPlaybackModeIsPCM: forceDSDToPCM || settings.dsdPlaybackMode == .pcm
        )

        if probe == .dopThenPCM {
            if let routeRejection = audioEngine.dopRouteRejectionReason() {
                fallbackReason = routeRejection
                plog("ℹ️ DoP skipped on current output route (\(routeRejection)); falling back to PCM")
            } else {
                let dopFormat = try? await nativeDecoder.dsdOutputFormatOffMain(for: url, mode: .dop)
                // 探测是否拿到格式都已经挂起过, 被顶掉的请求不能继续往下配置。
                guard !Task.isCancelled, playID == expectedPlayID else { throw CancellationError() }
                if let dopFormat {
                    if dopFormat.sampleRate > audioEngine.activeMaximumSampleRate {
                        fallbackReason = .unsupportedCarrierRate(carrierSampleRate: dopFormat.sampleRate)
                        plog("ℹ️ DoP carrier \(dopFormat.sampleRate) Hz exceeds ceiling \(audioEngine.activeMaximumSampleRate) Hz; falling back to PCM")
                    } else {
                        try await prepareHardwareSampleRate(dopFormat.sampleRate, expectedPlayID: expectedPlayID)
                        try await matchExclusiveOutputBitDepth(
                            sourceBitDepth: nil, carriesDSD: true, isDSDCarrier: true,
                            preservesProcessingHeadroom: false, graphMode: graphMode,
                            directSourceFormat: dopFormat, wantsAirPlaySampleBuffer: false,
                            hasDirectDSPProcessing: false, expectedPlayID: expectedPlayID
                        )
                        let rateMatched = audioEngine.hardwareSupportsDoPCarrierOverride != nil
                            || DirectPCMOutputSampleRatePolicy.hardwareMatches(
                                requestedSampleRate: dopFormat.sampleRate,
                                actualHardwareSampleRate: audioEngine.currentHardwareSampleRate,
                                maximumSampleRate: audioEngine.activeMaximumSampleRate
                            )
                        if audioEngine.hardwareSupportsDoPCarrier(dopFormat),
                           try audioEngine.prepareDSDCarrier(dopFormat) {
                            activeDoPFallbackReason = nil
                            plog("🎧 DSD output: DoP \(dopFormat.sampleRate) Hz direct")
                            return .dop
                        }
                        fallbackReason = rateMatched
                            ? .carrierFormatRejected
                            : .unsupportedCarrierRate(carrierSampleRate: dopFormat.sampleRate)
                        plog("ℹ️ DoP carrier \(dopFormat.sampleRate) Hz unavailable (\(String(describing: fallbackReason))); falling back to PCM")
                    }
                } else {
                    let inferredCarrier = song.sampleRate.flatMap { $0 >= 2_822_400 ? Double($0) / 16.0 : nil }
                    fallbackReason = .unsupportedCarrierRate(carrierSampleRate: inferredCarrier)
                    plog("ℹ️ DoP carrier probe returned nil; falling back to PCM")
                }
            }
        }

        let wantsAirPlaySampleBuffer = shouldUseAirPlaySampleBufferBackend(for: song)
        var airPlaySourceRate: Double?
        var dsdPCMFormat: AVAudioFormat?
        if probe != .none {
            dsdPCMFormat = try? await nativeDecoder.dsdOutputFormatOffMain(for: url, mode: .pcm)
            guard !Task.isCancelled, playID == expectedPlayID else { throw CancellationError() }
        }
        let pcmPrep: (directPCMFormat: AVAudioFormat?, includeDirectProcessor: Bool)
        if let pcmFormat = dsdPCMFormat {
            let hasToneDSP = audioEngine.canInsertDirectToneNode(outputMode: graphMode, isDSDCarrier: false, format: pcmFormat)
            pcmPrep = try await preparePCMOutputFormatAndBitDepth(
                sourceSampleRate: pcmFormat.sampleRate, shouldNegotiateRate: true, hasToneHint: hasToneDSP,
                sourceBitDepth: nil, carriesDSD: true, graphMode: graphMode, settings: settings,
                wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer, expectedPlayID: expectedPlayID
            )
        } else {
            // 离线精简副本按 44.1 / 48 kHz 编码, 资料库里记的是原文件的采样率。
            let isCompact = OfflineCompactArtifact.isCompactURL(url)
            var sourceSampleRate = isCompact ? nil : song.sampleRate.map(Double.init)
            if sourceSampleRate == nil, url.isFileURL {
                let decoder: any PrimuseAudioDecoder = await usesFFmpegDecoder(
                    for: song,
                    url: url
                ) ? ffmpegDecoder : nativeDecoder
                sourceSampleRate = try? await decoder.fileInfo(for: url).sampleRate
                guard !Task.isCancelled, playID == expectedPlayID else { throw CancellationError() }
            }
            if wantsAirPlaySampleBuffer, song.audioQuality != .dsd {
                airPlaySourceRate = sourceSampleRate
            }
            let hasToneHint = graphMode == .highFidelity && audioEngine.directTrebleRollOff != .off
            // 离线精简副本是 AAC，资料库里记的位深属于原文件。
            pcmPrep = try await preparePCMOutputFormatAndBitDepth(
                sourceSampleRate: sourceSampleRate,
                shouldNegotiateRate: settings.matchOutputSampleRate || graphMode == .highFidelity,
                hasToneHint: hasToneHint,
                sourceBitDepth: isCompact ? nil : song.bitDepth,
                carriesDSD: isCompact ? false : song.audioQuality == .dsd,
                graphMode: graphMode, settings: settings,
                wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer, expectedPlayID: expectedPlayID
            )
        }

        try audioEngine.configure(
            outputMode: graphMode,
            directSourceFormat: pcmPrep.directPCMFormat,
            isDSDCarrier: false,
            preferAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            includeDirectProcessor: pcmPrep.includeDirectProcessor
        )
        if audioEngine.usesAirPlaySampleBufferBackend, let format = audioEngine.outputFormat {
            audioEngine.outputFormat = airPlayDecodeFormat(sourceRate: airPlaySourceRate, url: url, base: format)
            plog("📡 AirPlay PCM sourceHz=\(airPlaySourceRate ?? 0) inputHz=\(audioEngine.outputFormat?.sampleRate ?? 0) deviceHz=\(audioEngine.currentHardwareSampleRate)")
        }
        activeDoPFallbackReason = fallbackReason
        return .pcm
    }

    /// Only the buffered AirPlay renderer can accept PCM independently of the device clock.
    func airPlayDecodeFormat(sourceRate: Double?, url: URL, base: AVAudioFormat) -> AVAudioFormat {
        guard audioEngine.usesAirPlaySampleBufferBackend else { return base }
        let plan = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: url)
        let source = plan.isTranscode
            ? NowPlayingAudioInfoTextPolicy.transcodedStream(
                plan: plan, sourceSampleRate: sourceRate.flatMap(Int.init(exactly:))
            )?.sampleRate.map(Double.init)
            : sourceRate
        let rate = AirPlayBufferedPlaybackPolicy.sampleRate(
            source: source, hardware: audioEngine.currentHardwareSampleRate,
            rejected: airPlayRejectedRates
        )
        guard rate != base.sampleRate else { return base }
        return AVAudioFormat.standardFloatPCM(sampleRate: rate, channels: base.channelCount) ?? base
    }

    enum StreamingSeekSource {
        case completeFile(URL, DecoderKind)
        case progressiveResume(AudioBufferStream)
        case unavailable
    }

    func progressiveTransferKey(
        for song: Song,
        plan: SourceTranscodePlan,
        sourceStreamEpoch: UInt64
    ) -> ProgressiveTransferKey? {
        guard let bitRate = plan.transcodedBitRateKbps, let manager = sourceManager else { return nil }
        let format = plan.transcodedFormat ?? .mp3
        let destination = manager.adaptiveTranscodeFileURL(for: song, bitRateKbps: bitRate, format: format)
        return ProgressiveTransferKey(
            sourceID: song.sourceID,
            streamEpoch: sourceStreamEpoch,
            destinationURL: destination,
            fileExtension: format.rawValue
        )
    }

    func resolveStreamingSeekSource(
        for song: Song,
        streamURL: URL,
        outputFormat: AVAudioFormat,
        playID id: UUID,
        sourceStreamEpoch: UInt64,
        physicalSeekTime: TimeInterval,
        isRecovery: Bool,
        isColdSessionRestore: Bool
    ) async -> StreamingSeekSource? {
        var cached = completedFullDownloadURL(for: song)
        if cached == nil, isRecovery, !isColdSessionRestore {
            if let key = progressiveTransferKey(
                for: song, plan: activeTranscodePlan, sourceStreamEpoch: sourceStreamEpoch
            ), let stream = streamingDecoder.resumeProgressiveDecode(
                matching: key, outputFormat: outputFormat, startingAt: physicalSeekTime
            ) {
                plog("🌊 Recovery: resuming retained progressive transcode at \(String(format: "%.2f", physicalSeekTime))s")
                return .progressiveResume(stream)
            }
            if let bitRate = activeTranscodePlan.transcodedBitRateKbps, let manager = sourceManager {
                cached = await manager.materializeAdaptiveTranscode(
                    song: song, bitRateKbps: bitRate, streamURL: streamURL,
                    sourceStreamEpoch: sourceStreamEpoch, cancelWithCaller: true
                )
            } else if !activeTranscodePlan.isTranscode {
                cached = await materializeCachedURLForPlaybackRecovery(
                    song, trigger: "streaming-recovery-seek"
                )
            }
        }
        guard !Task.isCancelled, playID == id else { return nil }
        guard let cached else { return .unavailable }
        let kind: DecoderKind = await usesFFmpegDecoder(for: song, url: cached) ? .ffmpeg : .streaming
        guard !Task.isCancelled, playID == id else { return nil }
        return .completeFile(cached, kind)
    }

    func fallbackStreamingSeekStream(
        for song: Song,
        failedSeekURL: URL,
        usedProgressiveResume: Bool,
        outputFormat: AVAudioFormat,
        playID id: UUID,
        sourceStreamEpoch: UInt64,
        physicalSeekTime: TimeInterval,
        seekStartedAt: TimeInterval
    ) async throws -> (stream: AudioBufferStream, decoderKind: DecoderKind, seekURL: URL)? {
        if usedProgressiveResume {
            streamingDecoder.discardRetainedProgressiveTransfer()
            if let failure = remoteReadFailure(sourceID: song.sourceID, since: seekStartedAt) {
                throw PlaybackConnectivityFailure(failure: failure)
            }
            let url = try await resolvedSeekURL(
                for: song, playID: id, sourceStreamEpoch: sourceStreamEpoch, allowDownload: true
            )
            guard !Task.isCancelled, playID == id else { throw CancellationError() }
            activeTranscodePlan = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: url)
            guard let cached = completedFullDownloadURL(for: song) else {
                throw URLError(.cannotLoadFromNetwork)
            }
            let useFFmpeg = await usesFFmpegDecoder(for: song, url: cached)
            guard !Task.isCancelled, playID == id else { throw CancellationError() }
            let stream = useFFmpeg
                ? ffmpegDecoder.decode(
                    from: cached, outputFormat: outputFormat,
                    startingAt: physicalSeekTime, onResolveSourceLength: nil
                )
                : nativeDecoder.decode(
                    from: cached, outputFormat: outputFormat,
                    dsdMode: activeDSDPlaybackMode, startingAt: physicalSeekTime, onResolveSourceLength: nil
                )
            return (stream, useFFmpeg ? .ffmpeg : .streaming, cached)
        }
        guard failedSeekURL.isFileURL else { return nil }
        let fallback = ffmpegDecoder.decode(
            from: failedSeekURL, outputFormat: outputFormat,
            startingAt: physicalSeekTime, onResolveSourceLength: nil
        )
        return (fallback, .ffmpeg, failedSeekURL)
    }

    /// A progressive stream may have started playing before it has a seekable
    /// file. Rebuild against the requested representation, keeping its URL for
    /// output negotiation and the matching complete file for decoding.
    func resolvedSeekURL(
        for song: Song, playID id: UUID, sourceStreamEpoch: UInt64, allowDownload: Bool
    ) async throws -> URL {
        var plan = activeTranscodePlan
        if allowDownload,
           let key = progressiveTransferKey(for: song, plan: plan, sourceStreamEpoch: sourceStreamEpoch),
           let reusableURL = streamingDecoder.reusableProgressiveTransferURL(matching: key) {
            return reusableURL
        }
        while true {
            let url: URL
            do {
                url = try await resolvedURL(for: song, transcodePlanOverride: plan)
            } catch {
                guard !Task.isCancelled, playID == id, plan.isTranscode,
                      sourceManager?.cachedPlaybackURL(for: song) != nil else { throw error }
                plan = .original
                continue
            }
            guard !Task.isCancelled, playID == id else { throw CancellationError() }
            let resolved = AdaptiveStreamQualityPolicy.plan(fromResolvedURL: url)
            guard allowDownload, let bitRate = resolved.transcodedBitRateKbps,
                  let manager = sourceManager else { return url }
            if activeDecoderKind == .httpStream || activeDecoderKind == .cloudStream {
                guard await manager.cancelStreamingSessionForMaterialization(
                    for: song, expectedStreamEpoch: sourceStreamEpoch
                ), !Task.isCancelled, playID == id else { throw CancellationError() }
            }
            let file = await manager.materializeAdaptiveTranscode(
                song: song, bitRateKbps: bitRate, streamURL: url, sourceStreamEpoch: sourceStreamEpoch,
                cancelWithCaller: true
            )
            guard !Task.isCancelled, playID == id, CloudPlaybackSource.isStreamEpochTicketCurrent(
                sourceID: song.sourceID, ticket: sourceStreamEpoch
            ) else { throw CancellationError() }
            if file != nil { return url }
            guard resolved == plan, let format = resolved.transcodedFormat,
                  manager.isAdaptiveTranscodeRejected(songID: song.id, format: format),
                  let fallback = AdaptiveStreamQualityPolicy.fallbackPlan(
                    after: plan, requiresServerTranscode: SubsonicSource.requiresServerTranscode(song.fileFormat)
                  ) else { throw URLError(.cannotLoadFromNetwork) }
            plan = fallback
        }
    }

    /// Chooses the decoder for a mid-track rebuild (`seek`) after output
    /// negotiation has settled. Ensures DSD128+ tracks switch cleanly between
    /// `NativeAudioDecoder` (DoP) and `FFmpegAudioDecoder` (PCM) when toggling
    /// output/DSD settings or plugging/unplugging a USB DAC mid-song.
    func resolvedSeekDecoderKind(
        url: URL,
        dsdMode: DSDPlaybackMode,
        resolvedDecoderKind: DecoderKind,
        previousDecoderKind: DecoderKind
    ) async -> DecoderKind {
        if dsdMode == .dop {
            return .native
        }
        if url.isFileURL, nativeDecoder.isDSD(url) {
            if previousDecoderKind == .ffmpeg {
                return .ffmpeg
            }
            let supportsNativePCM = (try? await nativeDecoder.dsdOutputFormatOffMain(for: url, mode: .pcm)) != nil
            return supportsNativePCM ? .native : .ffmpeg
        }
        if url.isFileURL, resolvedDecoderKind == .native,
           previousDecoderKind == .ffmpeg || previousDecoderKind == .assetReader {
            return previousDecoderKind
        }
        return resolvedDecoderKind
    }

    /// 起播、拖动后重建时打开输出（`AVAudioEngine.start`，底下是 kAUStartIO）。输出起不来跟正在放的这首无关：
    /// 耳机路由卡住、被通话或别的 App 占着时换哪首都一样起不来。按音频会话失败抛出，调用方停在这首、不往下跳 ——
    /// PM-T723VH 里有线耳机的输出一直报 'nope'，一首接一首失败、四分钟跳过九十首，看着像网盘连缓存好的歌都放不了。
    /// 停下时会话一并放掉，下次点播放重新激活。DoP 起不来照旧抛原错误：调用方改成 PCM 再试一次。
    func startOutputEngine(dsdMode: DSDPlaybackMode) throws {
        do {
            try audioEngine.start()
            pdiag("OutputRate started \(outputRateDiagnostic)")
        } catch {
            guard dsdMode != .dop else { throw error }
            throw PlaybackAudioSessionFailure(error)
        }
    }

    /// 用和播放页相同的取流规格，分开记录原文件与转码流，避免把服务端转码误判成设备重采样。
    var outputRateDiagnostic: String {
        let catalogRate = currentSong?.sampleRate
        let stream = NowPlayingAudioInfoTextPolicy.transcodedStream(
            plan: activeTranscodePlan, sourceSampleRate: catalogRate
        )
        let sourceRate = stream.map(\.sampleRate) ?? catalogRate
        let mode = audioEngine.outputMode
        let match = playbackSettings.matchOutputSampleRate
        let backend = audioEngine.usesAirPlaySampleBufferBackend ? "airPlayBuffer"
            : audioEngine.isDirectHALActive ? "directHAL" : "engine"
        return "play=\(playID?.uuidString.prefix(8) ?? "-") mode=\(mode.rawValue) backend=\(backend)"
            + " matchSetting=\(match) matchEnabled=\(match || mode == .highFidelity)"
            + " catalogHz=\(catalogRate ?? 0) sourceHz=\(sourceRate ?? 0) transcoded=\(stream != nil)"
            + " \(audioEngine.sampleRateRouteDiagnostic)"
    }

    /// 停在这首之后说一声为什么：不是这首歌坏了，是声音出不去。
    func showAudioOutputUnavailable() {
        showPlaybackError(String(localized: "playback_error_audio_output"))
    }
}
