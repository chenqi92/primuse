import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MediaPlayer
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

extension PlaybackSettings {
    static let highFidelityDecouplingRolloutKey = "primuse_hifi_decoupling_optin_v1"

    /// Existing installs upgrading from versions where High-Fidelity Direct
    /// bypassed EQ/ReplayGain and Exclusive Output only applied in High-Fidelity
    /// Direct preserve that exact behavior until the user opts in once. Fresh
    /// installs start opted in.
    @discardableResult
    static func applyHighFidelityDecouplingRolloutIfNeeded(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.object(forKey: highFidelityDecouplingRolloutKey) == nil else {
            return false
        }
        defaults.set(true, forKey: highFidelityDecouplingRolloutKey)
        guard defaults.data(forKey: Self.defaultsKey) != nil else {
            return false
        }
        var settings = load(defaults: defaults)
        var changed = false
        if settings.outputMode == .highFidelity, settings.highFidelityDirectDSPOptIn {
            settings.highFidelityDirectDSPOptIn = false
            changed = true
        }
        if settings.exclusiveOutputEnabled, settings.exclusiveOutputInEffectsOptIn {
            settings.exclusiveOutputInEffectsOptIn = false
            changed = true
        }
        if changed {
            settings.save(defaults: defaults)
        }
        return changed
    }
}

extension PlaybackSettingsStore {
    func confirmHighFidelityDirectDSP() {
        guard !highFidelityDirectDSPOptIn else { return }
        highFidelityDirectDSPOptIn = true
    }

    func confirmExclusiveOutputInEffects() {
        guard !exclusiveOutputInEffectsOptIn else { return }
        exclusiveOutputInEffectsOptIn = true
    }
}

extension AudioPlayerService {
    // MARK: - ReplayGain

    typealias ReplayGainValues = ReplayGainAdjustment

    private func replayGainSnapshotKey(_ song: Song) -> String {
        song.sourceID + "\u{1f}" + song.id
    }

    var directProcessingBypassReason: HighFidelityOutputPolicy.DirectProcessingBypassReason? {
        HighFidelityOutputPolicy.bypassReason(
            outputModeIsHighFidelity: playbackSettings.outputMode == .highFidelity,
            isDSDCarrier: audioEngine.usesDSDCarrier,
            directProcessorFormatUnsupported: audioEngine.directProcessorFormatUnsupported,
            highFidelityDirectDSPAllowed: playbackSettings.highFidelityDirectDSPOptIn
        )
    }

    var isEqualizerBypassedByOutput: Bool {
        directProcessingBypassReason != nil || audioEngine.isDirectHALActive
    }

    var directProcessingBypassTitle: String? {
        switch directProcessingBypassReason {
        case .dsdCarrier:
            return String(localized: "eq_dop_bypass_title")
        case .unsupportedFormat:
            return String(localized: "eq_direct_unsupported_format_title")
        case .pendingHighFidelityOptIn:
            return String(localized: "eq_high_fidelity_alert_title")
        case nil:
            return audioEngine.isDirectHALActive ? String(localized: "coreaudio_direct_hal_title") : nil
        }
    }

    /// Surfaces the concrete reason why DSD playback fell back from DoP to PCM
    /// so Now Playing Audio Info and Playback Settings explain the fallback.
    var activeDoPFallbackNotice: String? {
        guard let song = currentSong,
              (song.audioQuality == .dsd || song.fileFormat == .dsf || song.fileFormat == .dff),
              playbackSettings.dsdPlaybackMode != .pcm,
              !audioEngine.usesDSDCarrier,
              let reason = activeDoPFallbackReason else {
            return nil
        }
        switch reason {
        case .effectsOutputMode:
            return String(localized: "dop_fallback_effects_mode")
        case .incompatibleRoute:
            return String(localized: "dop_fallback_incompatible_route")
        case .sharedAudioSession:
            return String(localized: "dop_fallback_shared_session")
        case .unsupportedCarrierRate(let carrierHz):
            if let rateText = NowPlayingAudioInfoTextPolicy.output(
                sourceSampleRate: nil,
                outputSampleRate: carrierHz
            )?.rateText {
                return String(format: String(localized: "dop_fallback_unsupported_rate_format"), rateText)
            }
            return String(localized: "dop_fallback_carrier_rejected")
        case .carrierFormatRejected:
            return String(localized: "dop_fallback_carrier_rejected")
        }
    }

    /// Surfaces on the Output Settings page and Now Playing audio info whenever
    /// High-Fidelity Direct is running the 64-bit direct processor (no longer
    /// bit-perfect), fell back due to an unsupported format, or awaits upgrade opt-in.
    var highFidelityDirectStatusNotice: String? {
        if let dopFallback = activeDoPFallbackNotice {
            return dopFallback
        }
        guard playbackSettings.outputMode == .highFidelity else { return nil }
        if audioEngine.directProcessorFormatUnsupported {
            return String(localized: "output_mode_high_fidelity_dsp_unsupported_format")
        }
        guard !audioEngine.usesDSDCarrier, !audioEngine.isDirectHALActive else { return nil }
        if !playbackSettings.highFidelityDirectDSPOptIn,
           (equalizerService.isEnabled || playbackSettings.replayGainEnabled) {
            return String(localized: "output_mode_high_fidelity_dsp_optin_notice")
        }
        switch (equalizerService.isEnabled, playbackSettings.replayGainEnabled) {
        case (true, true):
            return String(localized: "output_mode_high_fidelity_eq_rg_active_notice")
        case (true, false):
            return String(localized: "output_mode_high_fidelity_eq_active_notice")
        case (false, true):
            return String(localized: "output_mode_high_fidelity_rg_active_notice")
        case (false, false):
            return nil
        }
    }

    /// Surfaces on Equalizer and ReplayGain controls whenever the active
    /// output path bypasses 64-bit direct processing.
    var directProcessingBypassNotice: String? {
        switch directProcessingBypassReason {
        case .unsupportedFormat:
            return String(localized: "output_mode_high_fidelity_dsp_unsupported_format")
        case .dsdCarrier:
            return String(localized: "output_mode_dop_dsp_bypass_notice")
        case .pendingHighFidelityOptIn:
            return String(localized: "output_mode_high_fidelity_dsp_optin_notice")
        case nil:
            return audioEngine.isDirectHALActive ? String(localized: "coreaudio_direct_hal_dsp_inactive") : nil
        }
    }

    var needsHighFidelityDirectDSPOptIn: Bool {
        playbackSettings.outputMode == .highFidelity
            && !audioEngine.isDirectHALActive
            && !playbackSettings.highFidelityDirectDSPOptIn
            && (equalizerService.isEnabled || playbackSettings.replayGainEnabled)
    }

    var isExclusiveOutputActiveForBadge: Bool {
        #if os(macOS)
        if case .exclusive = audioEngine.exclusiveOutputStatus { return true }
        return false
        #else
        false
        #endif
    }

    var needsExclusiveOutputInEffectsOptIn: Bool {
        #if os(macOS)
        playbackSettings.outputMode == .effects
            && playbackSettings.exclusiveOutputEnabled
            && !playbackSettings.exclusiveOutputInEffectsOptIn
        #else
        false
        #endif
    }

    func effectiveExclusiveOutputRequested(
        _ settings: PlaybackSettings,
        graphMode: AudioOutputMode
    ) -> Bool {
        guard settings.exclusiveOutputEnabled else { return false }
        return graphMode == .highFidelity || settings.exclusiveOutputInEffectsOptIn
    }

    func shouldIncludeDirectProcessor(
        graphMode: AudioOutputMode,
        settings: PlaybackSettings,
        targetSampleRate: Double? = nil,
        wantsAirPlaySampleBuffer: Bool = false
    ) -> Bool {
        #if os(macOS)
        if audioEngine.directHALBypassesDirectDSP(
            outputMode: graphMode,
            directHALEnabled: settings.coreAudioDirectHALEnabled,
            targetSampleRate: targetSampleRate,
            wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer
        ) {
            return false
        }
        #endif
        return HighFidelityOutputPolicy.requiresDirectProcessor(
            outputModeIsHighFidelity: graphMode == .highFidelity,
            isDSDCarrier: false,
            equalizerEnabled: equalizerService.isEnabled,
            replayGainEnabled: settings.replayGainEnabled,
            highFidelityDirectDSPAllowed: settings.highFidelityDirectDSPOptIn
        )
    }

    func preparePCMOutputFormatAndBitDepth(
        sourceSampleRate: Double?,
        shouldNegotiateRate: Bool,
        hasToneHint: Bool,
        sourceBitDepth: Int?,
        carriesDSD: Bool,
        graphMode: AudioOutputMode,
        settings: PlaybackSettings,
        wantsAirPlaySampleBuffer: Bool,
        expectedPlayID: UUID
    ) async throws -> (directPCMFormat: AVAudioFormat?, includeDirectProcessor: Bool) {
        let includeDirectProcessor = shouldIncludeDirectProcessor(
            graphMode: graphMode,
            settings: settings,
            targetSampleRate: sourceSampleRate,
            wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer
        )
        let preservesHeadroom = graphMode == .effects || includeDirectProcessor
        let pcmMaxRate = audioEngine.activeMaximumPCMSampleRate(
            hasDirectDSPProcessing: includeDirectProcessor || hasToneHint
        )
        if !wantsAirPlaySampleBuffer, shouldNegotiateRate, let sourceSampleRate, sourceSampleRate > 0 {
            try await prepareHardwareSampleRate(
                sourceSampleRate,
                maximumSampleRate: pcmMaxRate,
                expectedPlayID: expectedPlayID
            )
        }
        let directPCMFormat = safeDirectPCMFormat(
            requestedSourceSampleRate: wantsAirPlaySampleBuffer ? nil : sourceSampleRate,
            outputMode: graphMode,
            maximumSampleRate: pcmMaxRate
        )
        let hasDirectDSP = includeDirectProcessor || audioEngine.canInsertDirectToneNode(
            outputMode: graphMode,
            isDSDCarrier: false,
            format: directPCMFormat
        )
        try await matchExclusiveOutputBitDepth(
            sourceBitDepth: sourceBitDepth,
            carriesDSD: carriesDSD,
            isDSDCarrier: false,
            preservesProcessingHeadroom: preservesHeadroom,
            graphMode: graphMode,
            directSourceFormat: directPCMFormat,
            wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            hasDirectDSPProcessing: hasDirectDSP,
            expectedPlayID: expectedPlayID
        )
        return (directPCMFormat, includeDirectProcessor)
    }

    /// Mac 独占输出时让设备的物理位深跟随这首歌；要在采样率协商之后、配图之前做。
    func matchExclusiveOutputBitDepth(
        sourceBitDepth: Int?,
        carriesDSD: Bool,
        isDSDCarrier: Bool,
        preservesProcessingHeadroom: Bool = false,
        graphMode: AudioOutputMode,
        directSourceFormat: AVAudioFormat?,
        wantsAirPlaySampleBuffer: Bool,
        hasDirectDSPProcessing: Bool,
        expectedPlayID: UUID
    ) async throws {
        #if os(macOS)
        let preferNonMixable = audioEngine.shouldUseCoreAudioDirectBackend(
            outputMode: graphMode,
            isDSDCarrier: isDSDCarrier,
            directSourceFormat: directSourceFormat,
            wantsAirPlaySampleBuffer: wantsAirPlaySampleBuffer,
            hasDirectDSPProcessing: hasDirectDSPProcessing
        )
        if !preferNonMixable, audioEngine.exclusiveOutputController.hasNonMixableOverride {
            audioEngine.exclusiveOutputController.restorePhysicalFormats(restoringSampleRate: false)
        }
        guard let targetBitDepth = PhysicalOutputBitDepthPolicy.targetBitDepth(
            sourceBitDepth: sourceBitDepth,
            carriesDSD: carriesDSD,
            preservesProcessingHeadroom: preservesProcessingHeadroom
        ) else { return }
        await audioEngine.matchExclusiveOutputBitDepth(
            targetBitDepth,
            preferNonMixable: preferNonMixable
        )
        try Task.checkCancellation()
        guard playID == expectedPlayID else { throw CancellationError() }
        #endif
    }

    func shouldApplyReplayGain(
        _ settings: PlaybackSettings,
        isDSDCarrier: Bool,
        directProcessorFormatUnsupported: Bool
    ) -> Bool {
        #if os(macOS)
        if audioEngine.isDirectHALActive || audioEngine.directHALBypassesDirectDSP(
            outputMode: settings.outputMode,
            directHALEnabled: settings.coreAudioDirectHALEnabled,
            isDSDCarrier: isDSDCarrier
        ) {
            return false
        }
        #endif
        return HighFidelityOutputPolicy.allowsReplayGain(
            outputModeIsHighFidelity: settings.outputMode == .highFidelity,
            replayGainEnabled: settings.replayGainEnabled,
            isDSDCarrier: isDSDCarrier,
            directProcessorFormatUnsupported: directProcessorFormatUnsupported,
            highFidelityDirectDSPAllowed: settings.highFidelityDirectDSPOptIn
        )
    }

    var replayGainPlaybackInfo: ReplayGainPlaybackInfo {
        ReplayGainPlaybackInfo(
            enabled: playbackSettings.replayGainEnabled,
            supported: HighFidelityOutputPolicy.allowsReplayGain(
                outputModeIsHighFidelity: playbackSettings.outputMode == .highFidelity,
                replayGainEnabled: true,
                isDSDCarrier: audioEngine.usesDSDCarrier,
                directProcessorFormatUnsupported: audioEngine.directProcessorFormatUnsupported,
                highFidelityDirectDSPAllowed: playbackSettings.highFidelityDirectDSPOptIn
            )
                && !audioEngine.isDirectHALActive
                && !isSystemMediaPlaybackActive
                && !isAppleMusicMode && !isLiveRadio && !isCastingMode
                && currentSong.map(ReplayGainAnalysisService.supports) == true,
            snapshot: currentSong.flatMap { replayGainSnapshots[replayGainSnapshotKey($0)] },
            preampDB: playbackSettings.replayGainPreampDB
        )
    }

    func retainReplayGainSnapshot(for song: Song?) {
        if song.map(ReplayGainAnalysisService.supports) != true { cancelReplayGainAnalysis() }
        replayGainSnapshotGeneration = UUID()
        replayGainSnapshots = replayGainSnapshots.filter { $0.key == song.map(replayGainSnapshotKey) }
    }

    func cancelReplayGainAnalysis() {
        replayGainAnalysisTask?.cancel()
        replayGainAnalysisTask = nil
        replayGainAnalysisIdentity = nil
    }

    /// The node volume a song should play at: its ReplayGain volume, or unity
    /// when the values carry no gain.
    func programVolume(for values: ReplayGainValues) -> Float {
        ReplayGainPolicy.linearGain(gainDB: values.gain, peak: values.peak, preampDB: playbackSettings.replayGainPreampDB)
    }

    /// Steady-state volume for a song under the current settings: unity when
    /// ReplayGain is off or the output mode bypasses it.
    func targetProgramVolume(
        for song: Song,
        url: URL,
        allowFileRead: Bool,
        isDSDCarrier: Bool,
        directProcessorFormatUnsupported: Bool
    ) async -> Float {
        let settings = playbackSettings.snapshot()
        guard shouldApplyReplayGain(
            settings,
            isDSDCarrier: isDSDCarrier,
            directProcessorFormatUnsupported: directProcessorFormatUnsupported
        ) else { return 1 }
        let values = await resolveReplayGainValues(
            for: song,
            url: url,
            mode: settings.replayGainMode,
            allowFileRead: allowFileRead
        )
        return programVolume(for: values)
    }

    func applyReplayGain(
        for song: Song,
        url: URL,
        mode: ReplayGainMode,
        allowFileRead: Bool = true,
        expectedPlayID: UUID? = nil,
        expectedSongID: String? = nil
    ) async {
        guard expectedPlayID == nil || playID == expectedPlayID,
              expectedSongID == nil || currentSong?.id == expectedSongID else { return }
        let resolution = Task {
            await self.resolveReplayGainValues(
                for: song,
                url: url,
                mode: mode,
                allowFileRead: allowFileRead
            )
        }
        if let expectedPlayID, let expectedSongID {
            ReplayGainResolutionLedger.shared.record(
                resolution,
                playID: expectedPlayID,
                songID: expectedSongID
            )
        }
        let values = await resolution.value
        guard expectedPlayID == nil || playID == expectedPlayID,
              expectedSongID == nil || currentSong?.id == expectedSongID else { return }
        audioEngine.applyProgramVolume(ReplayGainAnalysisService.supports(song) ? programVolume(for: values) : 1)
    }

    /// The library row answers first. A CUE track without values next asks
    /// its cue sheet, where its gain is written (the image file, a WAV above
    /// all, rarely carries any). A local file is opened only when the row
    /// carries no ReplayGain tags at all (older scans, or tags written after
    /// the scan); streams never read the file. File reads are cached per file
    /// version, including the answer "no tags", so seeking an untagged song
    /// does not re-read it.
    func resolveReplayGainValues(
        for song: Song,
        url: URL,
        mode: ReplayGainMode,
        allowFileRead: Bool
    ) async -> ReplayGainValues {
        guard ReplayGainAnalysisService.supports(song) else { return .init() }
        let mode = ReplayGainPolicy.effectiveMode(mode, song: song, queue: queue, shuffled: shuffleEnabled)
        let key = replayGainSnapshotKey(song)
        let generation = replayGainSnapshotGeneration
        if let snapshot = replayGainSnapshots[key] { return snapshot.values }
        let storedValues = replayGainValues(from: song, mode: mode)
        var values: ReplayGainValues
        var origin: String
        var valueMode: ReplayGainMode = .track
        if storedValues.hasValue {
            values = storedValues
            origin = "library"
            if mode == .album, song.replayGainAlbumGain?.isFinite == true { valueMode = .album }
        } else if let sheetSnapshot = await cueSheetReplayGainSnapshot(for: song, mode: mode) {
            values = sheetSnapshot.values
            origin = "cue"
            valueMode = sheetSnapshot.mode
        } else if !allowFileRead {
            values = storedValues
            origin = "none (streamed; file not read)"
        } else {
            let tags = await ReplayGainFileTagCache.shared.tags(for: url)
            values = replayGainValues(from: tags, mode: mode)
            origin = values.hasValue ? "file" : "none (no tags in file)"
            if mode == .album, tags.albumGain?.isFinite == true { valueMode = .album }
        }
        if !values.hasValue {
            let album = replayGainAlbumSongs(for: song)
            if let cached = await ReplayGainAnalysisService.cachedSnapshot(for: song, mode: mode, album: album, url: url) {
                values = cached.values
                valueMode = cached.mode
                origin = "analysis"
            }
            if currentSong?.id == song.id,
               shouldApplyReplayGain(
                playbackSettings.snapshot(),
                isDSDCarrier: activeDSDPlaybackMode == .dop,
                directProcessorFormatUnsupported: audioEngine.directProcessorFormatUnsupported
               ) {
                scheduleReplayGainAnalysis(for: song, mode: mode, album: album, url: allowFileRead ? url : nil)
            }
        }
        guard ReplayGainAnalysisService.supports(song) else { return .init() }
        // Answers "ReplayGain does nothing for this song" from a log: which
        // values were used, where they came from, and the volume they gave.
        let gain = values.gain.map { String(format: "%+.2f dB", $0) } ?? "-"
        let peak = values.peak.map { String(format: "%.6f", $0) } ?? "-"
        let volume = String(format: "%.3f", programVolume(for: values))
        plog("🎚️ ReplayGain '\(song.title)' mode=\(mode.rawValue) source=\(origin) gain=\(gain) peak=\(peak) volume=×\(volume)")
        if replayGainSnapshotGeneration == generation {
            // Concurrent resolution may have captured unity before analysis
            // finished. That first answer owns this playback, including seeks.
            if let snapshot = replayGainSnapshots[key] { return snapshot.values }
            replayGainSnapshots[key] = .init(mode: valueMode, values: values, origin: origin == "analysis" ? .analysis : .tags)
        }
        return values
    }

    /// The node volume a gapless successor's samples are scaled against.
    ///
    /// Past the first gapless boundary of a chain the node keeps the volume
    /// the chain started with. On the chain's first song, that song's own
    /// ReplayGain may still be resolving; wait for it and settle the node on
    /// it now, so a late landing cannot move the node under samples that were
    /// already scaled against it.
    func gaplessBaseNodeVolume(playID id: UUID) async -> Float {
        let isPastFirstBoundary = activeGaplessFeed?.playID == id
        guard !isPastFirstBoundary,
              let songID = currentSong?.id,
              let resolution = ReplayGainResolutionLedger.shared.resolution(
                  playID: id,
                  songID: songID
              ) else {
            return audioEngine.primaryProgramVolume
        }
        let values = await resolution.value
        guard playID == id, currentSong?.id == songID else {
            return audioEngine.primaryProgramVolume
        }
        let volume = programVolume(for: values)
        audioEngine.applyProgramVolume(volume)
        return audioEngine.primaryProgramVolume
    }

    /// ReplayGain on/off and Track/Album are read when a track starts. Apply a
    /// change to the audible track right away by rebuilding it at the current
    /// position, the same way an output-mode change does. The rebuild also
    /// discards a gapless successor whose samples were scaled for the old
    /// setting.
    func observeReplayGainSettings() {
        let oldSupported = currentSong.map(ReplayGainAnalysisService.supports)
        let oldSelection = currentSong.map(replayGainSnapshotKey)
        let oldEnabled = playbackSettings.replayGainEnabled
        let oldPreamp = playbackSettings.replayGainPreampDB
        let oldConfiguredMode = playbackSettings.replayGainMode
        let oldShuffled = shuffleEnabled
        let oldMode = currentSong.map { ReplayGainPolicy.effectiveMode(playbackSettings.replayGainMode, song: $0, queue: queue, shuffled: shuffleEnabled) }
        withObservationTracking {
            _ = playbackSettings.replayGainEnabled
            _ = playbackSettings.replayGainMode
            _ = playbackSettings.replayGainPreampDB
            _ = shuffleEnabled
            _ = queueEntries
            _ = currentSong.map(ReplayGainAnalysisService.supports)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let newSupported = self.currentSong.map(ReplayGainAnalysisService.supports)
                let classificationChanged = oldSelection == self.currentSong.map(self.replayGainSnapshotKey)
                    && oldSupported != newSupported
                let newMode = self.currentSong.map { ReplayGainPolicy.effectiveMode(self.playbackSettings.replayGainMode, song: $0, queue: self.queue, shuffled: self.shuffleEnabled) }
                let changed = oldEnabled != self.playbackSettings.replayGainEnabled
                    || classificationChanged
                    || oldPreamp != self.playbackSettings.replayGainPreampDB
                    || oldConfiguredMode != self.playbackSettings.replayGainMode
                    || (oldShuffled != self.shuffleEnabled && oldMode != newMode)
                if changed {
                    self.retainReplayGainSnapshot(for: nil)
                    self.cancelReplayGainAnalysis()
                }
                if changed && (oldSupported == true || newSupported == true) && self.shouldRebuildForReplayGainChange {
                    self.seek(to: self.currentTime, startPlaying: self.isPlaying)
                } else if !changed {
                    // A queue refill may change the automatic mode. Keep the
                    // audible selection fixed; re-plan only its successors.
                    // Selection changes already invalidated the previous song
                    // synchronously, before the new gain resolution started.
                    if oldSelection == self.currentSong.map(self.replayGainSnapshotKey) {
                        self.retainReplayGainSnapshot(for: self.currentSong)
                    }
                    self.prefetchReplayGain()
                }
                self.observeReplayGainSettings()
            }
        }
    }

    private var shouldRebuildForReplayGainChange: Bool {
        canRebuildOutputPipelineForSettingsChange
            && activeDSDPlaybackMode != .dop
            && !audioEngine.usesDSDCarrier
            && !isAppleMusicMode
            && !isLiveRadio
            && !isCastingMode
            && castingController == nil
    }

    private func replayGainValues(from song: Song, mode: ReplayGainMode) -> ReplayGainValues {
        ReplayGainPolicy.adjustment(for: song, mode: mode)
    }

    private func replayGainValues(
        from tags: ReplayGainFileTagCache.Tags,
        mode: ReplayGainMode
    ) -> ReplayGainValues {
        switch mode {
        case .automatic, .track:
            return ReplayGainValues(gain: tags.trackGain, peak: tags.trackPeak)
        case .album:
            if let gain = tags.albumGain, gain.isFinite { return .init(gain: gain, peak: tags.albumPeak ?? tags.trackPeak) }
            return .init(gain: tags.trackGain, peak: tags.trackPeak)
        }
    }

    /// CUE 分轨的回放增益记在 .cue 里(REM REPLAYGAIN_*)。曲库行没带(能读 CUE 增益之前扫进来、
    /// 重扫又沿用了旧行)时照 .cue 补:本地源直接读那份 .cue,远端源只用扫描留下的原文,起播前
    /// 不联网。补到了就写回这张整轨各分轨的曲库行。
    private func cueSheetReplayGainSnapshot(for song: Song, mode: ReplayGainMode) async -> ReplayGainPlaybackSnapshot? {
        // 按 ID 寻址的网盘上 .cue 的路径是文件 ID,不看扩展名;光盘镜像的分轨不照外部 .cue 切。
        guard song.isCueTrack, !song.isDiscImageTrack, let cuePath = song.cueSheetPath,
              (cuePath as NSString).pathExtension.lowercased() != "iso" else { return nil }
        let reference = Song(id: "", title: "", fileFormat: song.fileFormat, filePath: cuePath, sourceID: song.sourceID)
        let localURL = await sourceManager?.directLocalFileURL(for: reference)
        let sourceID = song.sourceID
        let sheet = await Task.detached(priority: .utility) { () async -> CueSheet? in
            if let localURL { return CueSheetParser.parse(contentsOf: localURL) }
            let cache = CueSheetScanCache(directory: CueSheetScanCache.directory(sourceID: sourceID))
            guard let data = await cache.latestSheet(path: cuePath) else { return nil }
            return CueSheetParser.parse(data: data)
        }.value
        guard let sheet, let snapshot = ReplayGainPolicy.cueSheetSnapshot(for: song, sheet: sheet, mode: mode) else {
            return nil
        }
        storeCueSheetReplayGain(sheet, alongside: song)
        return snapshot
    }

    /// 同一张整轨的各分轨一起补,之后起播、分析排队都直接从曲库行拿。已经一样的行不写。
    private func storeCueSheetReplayGain(_ sheet: CueSheet, alongside song: Song) {
        guard let library else { return }
        var ids = [song.id]
        if let albumID = song.albumID { ids += library.albumSongs(albumID).map(\.id) }
        var seen = Set<String>()
        let updated = ids.compactMap { id -> Song? in
            guard seen.insert(id).inserted, let stored = library.storedSong(id: id),
                  stored.sourceID == song.sourceID, stored.filePath == song.filePath,
                  stored.cueSheetPath == song.cueSheetPath else { return nil }
            return stored.applyingCueSheetReplayGain(from: sheet)
        }
        guard !updated.isEmpty else { return }
        library.replaceSongs(updated)
        plog("ReplayGain: filled \(updated.count) CUE track row(s) from the cue sheet")
    }

    func replayGainAlbumSongs(for song: Song) -> [Song] {
        guard let key = ReplayGainPolicy.albumKey(for: song) else { return [song] }
        let candidates = song.albumID.flatMap { library?.albumSongs($0) } ?? queue
        let album = candidates.filter { ReplayGainAnalysisService.supports($0) && ReplayGainPolicy.albumKey(for: $0) == key }
        return album.isEmpty ? [song] : album
    }

    func analyzeReplayGainAfterTransition(song: Song, url: URL) {
        guard shouldApplyReplayGain(
            playbackSettings.snapshot(),
            isDSDCarrier: activeDSDPlaybackMode == .dop,
            directProcessorFormatUnsupported: audioEngine.directProcessorFormatUnsupported
        ) else { return }
        let id = playID
        Task { [weak self] in
            guard let self, self.playID == id, self.currentSong?.id == song.id else { return }
            _ = await self.resolveReplayGainValues(for: song, url: url, mode: self.playbackSettings.replayGainMode, allowFileRead: url.isFileURL)
        }
    }

    func prefetchReplayGain(upcoming: [Song]? = nil) {
        guard let song = currentSong, ReplayGainAnalysisService.supports(song),
              shouldApplyReplayGain(
                playbackSettings.snapshot(),
                isDSDCarrier: activeDSDPlaybackMode == .dop,
                directProcessorFormatUnsupported: audioEngine.directProcessorFormatUnsupported
              ) else {
            cancelReplayGainAnalysis()
            return
        }
        let mode = ReplayGainPolicy.effectiveMode(playbackSettings.replayGainMode, song: song, queue: queue, shuffled: shuffleEnabled)
        scheduleReplayGainAnalysis(for: song, mode: mode, album: replayGainAlbumSongs(for: song), url: nil, upcoming: upcoming)
    }

    private func scheduleReplayGainAnalysis(for song: Song, mode: ReplayGainMode, album: [Song], url: URL?, upcoming: [Song]? = nil) {
        guard let sourceManager, ReplayGainAnalysisService.supports(song),
              !isSystemMediaPlaybackActive, !isAppleMusicMode, !isLiveRadio, !isCastingMode else {
            cancelReplayGainAnalysis()
            return
        }
        let next = upcoming ?? nextSongsInQueue(count: UpcomingPlaybackPrefetchPolicy.plannedSongCount(
            configured: playbackSettings.prewarmQueueCount,
            isMeteredNetwork: NetworkMonitor.shared.isExpensive || NetworkMonitor.shared.isConstrained
        ))
        let songs = ReplayGainPolicy.analysisPlan(current: song, upcoming: next, album: album, mode: mode,
                                                 contentKind: { SpokenWordStore.shared.kind(for: $0) })
            .filter { $0.sourceID != AppleMusicLibraryService.systemSourceID }
        let identity = songs.map { ReplayGainAnalysisCache.key(for: $0) }.joined(separator: ":")
        guard replayGainAnalysisIdentity != identity else { return }
        replayGainAnalysisTask?.cancel()
        replayGainAnalysisIdentity = identity
        var knownFiles: [String: URL] = [:]
        for item in songs {
            if let local = sourceManager.cachedPlaybackURL(for: item) { knownFiles[ReplayGainAnalysisCache.key(for: item)] = local }
        }
        if let url, url.isFileURL { knownFiles[ReplayGainAnalysisCache.key(for: song)] = url }
        let files = knownFiles
        replayGainAnalysisTask = Task(priority: .utility) {
            do {
                try await Task.sleep(for: .milliseconds(300))
                try await ReplayGainAnalysisService.shared.prepare(songs, knownFiles: files) { item in
                    try Task.checkCancellation()
                    if item.id == song.id, let url, url.isFileURL { return KaraokeAudioFile(url: url) }
                    if let local = await sourceManager.cachedURLForBackgroundRead(for: item)
                        ?? sourceManager.cachedPlaybackURL(for: item) {
                        return KaraokeAudioFile(url: local)
                    }
                    if let local = await sourceManager.directLocalFileURL(for: item),
                       !(await UbiquitousPlaybackFile.needsDownload(local)) {
                        return KaraokeAudioFile(url: local)
                    }
                    return nil
                }
            } catch {
                if !(error is CancellationError) { plog("ReplayGain analysis unavailable: \(type(of: error))") }
            }
            // Keep unavailable files from being retried on every gain resolution.
        }
    }
}

/// ReplayGain tags read from local files, keyed by path and invalidated when
/// the file's size or modification date changes. Songs whose library row has
/// no ReplayGain values otherwise pay a full metadata read on every start,
/// seek and transition.
@MainActor
final class ReplayGainFileTagCache {
    static let shared = ReplayGainFileTagCache()

    struct Tags: Sendable {
        var trackGain: Double?
        var trackPeak: Double?
        var albumGain: Double?
        var albumPeak: Double?
    }

    private struct FileVersion: Equatable {
        let size: Int64?
        let modified: Date?
    }

    private struct Entry {
        let version: FileVersion
        let tags: Tags
    }

    private struct PendingRead {
        let id: UUID
        let version: FileVersion
        let task: Task<Tags, Never>
    }

    private static let capacity = 1024
    private var entries: [String: Entry] = [:]
    private var pending: [String: PendingRead] = [:]

    func tags(for url: URL) async -> Tags {
        guard url.isFileURL else { return await Self.read(url) }
        let key = url.standardizedFileURL.path
        let version = Self.version(of: url)
        if let entry = entries[key], entry.version == version {
            return entry.tags
        }
        if let read = pending[key], read.version == version {
            return await read.task.value
        }
        let read = PendingRead(
            id: UUID(),
            version: version,
            task: Task { await Self.read(url) }
        )
        pending[key] = read
        let tags = await read.task.value
        if pending[key]?.id == read.id {
            pending[key] = nil
        }
        if entries.count >= Self.capacity {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = Entry(version: version, tags: tags)
        return tags
    }

    private nonisolated static func read(_ url: URL) async -> Tags {
        let metadata = await FileMetadataReader.read(from: url)
        return Tags(
            trackGain: metadata.replayGainTrackGain,
            trackPeak: metadata.replayGainTrackPeak,
            albumGain: metadata.replayGainAlbumGain,
            albumPeak: metadata.replayGainAlbumPeak
        )
    }

    private static func version(of url: URL) -> FileVersion {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return FileVersion(
            size: (attributes?[.size] as? NSNumber)?.int64Value,
            modified: attributes?[.modificationDate] as? Date
        )
    }
}

/// The most recent ReplayGain resolution started for a play, so gapless
/// preparation can wait for the audible song's gain instead of reading a
/// node volume that is about to change.
@MainActor
final class ReplayGainResolutionLedger {
    static let shared = ReplayGainResolutionLedger()

    private struct Record {
        let playID: UUID
        let songID: String
        let task: Task<AudioPlayerService.ReplayGainValues, Never>
    }

    private var latest: Record?

    func record(
        _ task: Task<AudioPlayerService.ReplayGainValues, Never>,
        playID: UUID,
        songID: String
    ) {
        latest = Record(playID: playID, songID: songID, task: task)
    }

    func resolution(
        playID: UUID,
        songID: String
    ) -> Task<AudioPlayerService.ReplayGainValues, Never>? {
        guard let latest, latest.playID == playID, latest.songID == songID else { return nil }
        return latest.task
    }
}
