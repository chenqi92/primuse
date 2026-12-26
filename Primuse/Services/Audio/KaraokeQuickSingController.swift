import AVFoundation
import Foundation
import Observation
import PrimuseKit

private final class QuickSingPreviewDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    var onFinish: (@Sendable () -> Void)?

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish?()
    }
}

/// Manages Now Playing press-and-hold singing, slide-up hands-free locking,
/// accompaniment + microphone mixdown, pitch scoring, and inline take preview.
@MainActor
@Observable
final class KaraokeQuickSingController {
    private(set) var phase: Phase = .idle
    private(set) var elapsedSeconds: TimeInterval = 0
    private(set) var liveScore: Int?
    private(set) var isVoiceDetected = false
    private(set) var isOnPitch: Bool?
    private(set) var isPreviewPlaying = false
    private(set) var previewProgress: Double = 0

    @ObservationIgnored private weak var activePlayer: AudioPlayerService?
    @ObservationIgnored private let microphone = KaraokeMicrophone()
    @ObservationIgnored private var analyzer: KaraokePitchAnalyzer?
    @ObservationIgnored private var scorer = KaraokeQuickTakeScorer()
    @ObservationIgnored private var referenceTrack = KaraokePitchTrack()
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var previewProgressTask: Task<Void, Never>?
    @ObservationIgnored private var accompanimentWriter: KaraokeTakeWriter?
    @ObservationIgnored private var accompanimentTapNode: AVAudioNode?
    @ObservationIgnored private var temporaryAccompanimentURL: URL?
    @ObservationIgnored private var temporaryVoiceURL: URL?
    @ObservationIgnored private var captureStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var takeSongID: String?
    @ObservationIgnored private var takeSongTitle = ""
    @ObservationIgnored private var takeArtistName = ""
    @ObservationIgnored private var takeSongStartTime: TimeInterval = 0
    @ObservationIgnored private var isAnalyzing = false
    @ObservationIgnored private var pendingReleaseBeforeStart = false
    @ObservationIgnored private var ownsDirectFallbackControl = false
    @ObservationIgnored private var previewAudioPlayer: AVAudioPlayer?
    @ObservationIgnored private let previewDelegate = QuickSingPreviewDelegate()
    @ObservationIgnored private var pausedMainPlayerForPreview = false

    private init() {}
}

extension KaraokeQuickSingController {
    static let shared = KaraokeQuickSingController()

    struct Take: Identifiable, Equatable, Sendable {
        let id: UUID
        let songID: String
        let songTitle: String
        let artistName: String
        let songStartTime: TimeInterval
        let duration: TimeInterval
        let scoreResult: KaraokeQuickTakeScorer.Result?
        let recordingURL: URL
    }

    enum Failure: Equatable, Sendable {
        case microphoneDenied
        case microphoneUnavailable
        case effectsOutputRequired
        case unavailable(KaraokeSingAlongAvailability)
        case recordingFailed
    }

    enum Phase: Equatable, Sendable {
        case idle
        case starting(isLocked: Bool)
        case singing(isLocked: Bool, willLockOnRelease: Bool)
        case mixing
        case reviewing(Take)
        case failed(Failure)
    }

    var isCapturingOrStarting: Bool {
        switch phase {
        case .starting, .singing: true
        case .idle, .mixing, .reviewing, .failed: false
        }
    }

    var isOverlayVisible: Bool {
        phase != .idle
    }

    // MARK: - Hold & Lock Lifecycle

    func beginHold(for player: AudioPlayerService, startLocked: Bool = false) {
        stopPreview(resumingMainPlayer: false)
        tearDownCapture(removingTempFiles: true)

        let availability = KaraokeSingAlong.availability(of: player)
        if availability == .highFidelityOutput {
            activePlayer = player
            phase = .failed(.effectsOutputRequired)
            return
        }
        if availability.keepsOriginalVocal, availability != .unsupportedSystem {
            activePlayer = player
            phase = .failed(.unavailable(availability))
            return
        }
        guard let song = player.currentSong else { return }

        activePlayer = player
        takeSongID = song.id
        takeSongTitle = song.title
        takeArtistName = song.artistName ?? ""
        takeSongStartTime = max(0, player.interpolatedTime())
        elapsedSeconds = 0
        liveScore = nil
        isVoiceDetected = false
        isOnPitch = nil
        pendingReleaseBeforeStart = false
        scorer = KaraokeQuickTakeScorer()
        referenceTrack.removeAll()

        let singAlong = KaraokeSingAlong.shared
        let singingMix = KaraokeQuickSingPolicy.singingMix(from: singAlong.mix)
        player.reconcilePlaybackGraphForSingAlong()
        switch KaraokeQuickSingPolicy.audioControlMode(
            isSingAlongEnabled: singAlong.isEnabled,
            supportsKaraokeVocalReduction: player.audioEngine.supportsKaraokeVocalReduction
        ) {
        case .singAlongCapture:
            singAlong.setQuickSingCapture(active: true, mixOverride: singingMix)
            ownsDirectFallbackControl = false
        case .directSpectralFallback:
            let control = player.audioEngine.karaokeControl
            control.isActive = true
            control.capturesVocal = true
            control.bridgesStem = false
            control.reduction = Float(1 - singingMix.vocal)
            control.backingGain = Float(singingMix.backing)
            ownsDirectFallbackControl = true
        case .none:
            ownsDirectFallbackControl = false
        }

        analyzer = KaraokePitchAnalyzer(
            vocalRing: player.audioEngine.karaokeControl.vocalRing,
            microphoneRing: microphone.ring
        )
        loadLyricsForScoring(song: song, player: player)

        phase = .starting(isLocked: startLocked)
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.microphone.start()
                guard !Task.isCancelled, self.activePlayer === player else {
                    self.microphone.stop()
                    return
                }
                if self.pendingReleaseBeforeStart && !startLocked {
                    self.cancel()
                    return
                }
                if !player.isPlaying {
                    player.togglePlayPause()
                    try? await Task.sleep(for: .milliseconds(60))
                }
                guard !Task.isCancelled else {
                    self.cancel()
                    return
                }
                try self.beginRecordingTaps(player: player)
                let locked: Bool = switch self.phase {
                case .starting(let l): l
                case .singing(let l, _): l
                default: startLocked
                }
                self.captureStartedAt = .now
                self.phase = .singing(isLocked: locked, willLockOnRelease: false)
                self.startAnalysisLoop(player: player)
            } catch KaraokeMicrophone.StartError.permissionDenied {
                self.tearDownCapture(removingTempFiles: true)
                self.phase = .failed(.microphoneDenied)
            } catch {
                plog("⚠️ QuickSing: failed to start capture: \(error.localizedDescription)")
                self.tearDownCapture(removingTempFiles: true)
                self.phase = .failed(.microphoneUnavailable)
            }
        }
    }

    func updateHoldDrag(translationY: Double) {
        guard case .singing(false, let oldWillLock) = phase else { return }
        let nextWillLock = KaraokeQuickSingPolicy.shouldLock(translationY: translationY)
        guard nextWillLock != oldWillLock else { return }
        phase = .singing(isLocked: false, willLockOnRelease: nextWillLock)
        #if os(iOS)
        PMHaptics.albumFlowDetent()
        #endif
    }

    func lockSinging() {
        switch phase {
        case .starting(false):
            phase = .starting(isLocked: true)
        case .singing(false, _):
            phase = .singing(isLocked: true, willLockOnRelease: false)
            #if os(iOS)
            PMHaptics.playbackModeToggled()
            #endif
        default:
            break
        }
    }

    func endHold() {
        switch phase {
        case .starting(let isLocked):
            if !isLocked {
                pendingReleaseBeforeStart = true
                cancel()
            }
        case .singing(let isLocked, let willLockOnRelease):
            guard !isLocked else { return }
            if willLockOnRelease {
                phase = .singing(isLocked: true, willLockOnRelease: false)
                #if os(iOS)
                PMHaptics.playbackModeToggled()
                #endif
            } else if KaraokeQuickSingPolicy.shouldSettleTake(duration: elapsedSeconds) {
                finish()
            } else {
                cancel()
            }
        case .idle, .mixing, .reviewing, .failed:
            break
        }
    }

    func cancel() {
        stopPreview(resumingMainPlayer: false)
        tearDownCapture(removingTempFiles: true)
        phase = .idle
    }

    func finish() {
        guard case .singing = phase, let player = activePlayer else {
            cancel()
            return
        }
        startTask?.cancel()
        startTask = nil
        tickTask?.cancel()
        tickTask = nil
        lyricsTask?.cancel()
        lyricsTask = nil

        if let node = accompanimentTapNode {
            _ = PrimuseRemoveNodeTap(node, 0)
        }
        accompanimentTapNode = nil
        let accFirst = accompanimentWriter?.finish()
        let accURL = accompanimentWriter?.url
        accompanimentWriter = nil
        let voice = microphone.finishTake()

        let outputLatency = player.audioEngine.outputPresentationLatency
        let inputLatency = microphone.inputLatency
        let duration = max(elapsedSeconds, KaraokeQuickSingPolicy.minimumTakeDuration)
        let finalScore = scorer.currentResult()
        let songID = takeSongID ?? (player.currentSong?.id ?? "")
        let title = takeSongTitle.isEmpty ? (player.currentSong?.title ?? "Karaoke") : takeSongTitle
        let artist = takeArtistName
        let startTime = takeSongStartTime

        // Immediately release microphone hardware and restore normal playback mix.
        microphone.stop()
        releaseAudioControlOverrides(player: player)
        temporaryAccompanimentURL = nil
        temporaryVoiceURL = nil

        guard let accURL, let accFirst, let voice else {
            if let accURL { try? FileManager.default.removeItem(at: accURL) }
            if let vURL = voice?.url { try? FileManager.default.removeItem(at: vURL) }
            phase = .failed(.recordingFailed)
            return
        }

        let destination = KaraokeMixdown.recordingsDirectory
            .appendingPathComponent(KaraokeSession.recordingFileName(title: title, date: Date()))
        phase = .mixing

        Task { @MainActor [weak self] in
            let mixedURL: URL?
            do {
                mixedURL = try await KaraokeMixdown.mix(
                    accompaniment: .init(url: accURL, firstHostSeconds: accFirst),
                    voice: .init(url: voice.url, firstHostSeconds: voice.firstHostSeconds),
                    outputLatency: outputLatency,
                    inputLatency: inputLatency,
                    voiceGain: 1.05,
                    destination: destination
                )
            } catch {
                plog("⚠️ QuickSing: mixdown failed: \(error.localizedDescription)")
                mixedURL = nil
            }
            try? FileManager.default.removeItem(at: accURL)
            try? FileManager.default.removeItem(at: voice.url)
            guard let self, self.phase == .mixing else {
                if let mixedURL { try? FileManager.default.removeItem(at: mixedURL) }
                return
            }
            guard let mixedURL else {
                self.phase = .failed(.recordingFailed)
                return
            }
            let take = Take(
                id: UUID(),
                songID: songID,
                songTitle: title,
                artistName: artist,
                songStartTime: startTime,
                duration: duration,
                scoreResult: finalScore,
                recordingURL: mixedURL
            )
            self.phase = .reviewing(take)
            #if os(iOS)
            PMHaptics.playbackModeToggled()
            #endif
        }
    }

    /// Stops capture or preview immediately when the full Karaoke Stage takes over.
    func stopForStageEntry() {
        stopPreview(resumingMainPlayer: false)
        if isCapturingOrStarting {
            tearDownCapture(removingTempFiles: true)
            phase = .idle
        }
    }

    // MARK: - Post-Singing Review Actions

    func togglePreview(for player: AudioPlayerService) {
        guard case .reviewing(let take) = phase else { return }
        if isPreviewPlaying {
            stopPreview(resumingMainPlayer: true)
            return
        }
        do {
            if player.isPlaying {
                pausedMainPlayerForPreview = true
                player.togglePlayPause()
            } else {
                pausedMainPlayerForPreview = false
            }
            activePlayer = player
            let audioPlayer = try AVAudioPlayer(contentsOf: take.recordingURL)
            previewDelegate.onFinish = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.stopPreview(resumingMainPlayer: false)
                }
            }
            audioPlayer.delegate = previewDelegate
            audioPlayer.prepareToPlay()
            guard audioPlayer.play() else {
                stopPreview(resumingMainPlayer: true)
                return
            }
            previewAudioPlayer = audioPlayer
            isPreviewPlaying = true
            previewProgress = 0
            previewProgressTask?.cancel()
            previewProgressTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(33))
                    guard let self, let ap = self.previewAudioPlayer, self.isPreviewPlaying else { return }
                    let total = max(0.1, ap.duration)
                    self.previewProgress = min(1, max(0, ap.currentTime / total))
                }
            }
        } catch {
            plog("⚠️ QuickSing: preview playback failed: \(error.localizedDescription)")
            stopPreview(resumingMainPlayer: true)
        }
    }

    func singAgain(for player: AudioPlayerService) {
        let seekTarget: TimeInterval?
        if case .reviewing(let take) = phase {
            stopPreview(resumingMainPlayer: false)
            try? FileManager.default.removeItem(at: take.recordingURL)
            seekTarget = player.currentSong?.id == take.songID ? take.songStartTime : nil
        } else {
            seekTarget = nil
        }
        phase = .idle
        if let seekTarget {
            player.seek(to: seekTarget, startPlaying: true)
        }
        beginHold(for: player, startLocked: true)
    }

    func dismissReview(deletingRecording: Bool = false) {
        let urlToDelete: URL? = if deletingRecording, case .reviewing(let take) = phase {
            take.recordingURL
        } else {
            nil
        }
        stopPreview(resumingMainPlayer: true)
        if let urlToDelete {
            try? FileManager.default.removeItem(at: urlToDelete)
        }
        phase = .idle
    }

    func switchToEffectsAndRetry(for player: AudioPlayerService) {
        player.playbackSettings.outputMode = .effects
        phase = .idle
        beginHold(for: player, startLocked: true)
    }

    // MARK: - Internal Helpers

    private func beginRecordingTaps(player: AudioPlayerService) throws {
        guard let node = player.audioEngine.karaokeRecordingTapNode else {
            throw KaraokeMicrophone.StartError.noInput
        }
        let dir = FileManager.default.temporaryDirectory
        let token = UUID().uuidString
        let accURL = dir.appendingPathComponent("quicksing-\(token)-acc.caf")
        let voiceURL = dir.appendingPathComponent("quicksing-\(token)-voice.caf")
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw KaraokeMicrophone.StartError.noInput
        }
        let writer = try KaraokeTakeWriter(url: accURL, format: format)
        try microphone.startTake(url: voiceURL)
        do {
            try KaraokeTap.installWriter(on: node, format: format, writer: writer)
        } catch {
            _ = microphone.finishTake()
            try? FileManager.default.removeItem(at: accURL)
            try? FileManager.default.removeItem(at: voiceURL)
            throw error
        }
        microphone.onRecordingInterrupted = { [weak self] in
            Task { @MainActor [weak self] in
                self?.finish()
            }
        }
        accompanimentWriter = writer
        accompanimentTapNode = node
        temporaryAccompanimentURL = accURL
        temporaryVoiceURL = voiceURL
    }

    private func loadLyricsForScoring(song: Song, player: AudioPlayerService) {
        lyricsTask?.cancel()
        guard let sourceManager = player.sourceManager, !player.isAppleMusicMode else { return }
        let expectedID = song.id
        lyricsTask = Task { @MainActor [weak self] in
            let loaded = await LyricsLoader.load(for: song, sourceManager: sourceManager)
            guard !Task.isCancelled, let self, self.takeSongID == expectedID else { return }
            let presented = CueTrackLyricsTimelinePolicy.presenting(loaded, for: song)
            self.scorer.updateLyrics(presented)
        }
    }

    private func startAnalysisLoop(player: AudioPlayerService) {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, case .singing = self.phase else { return }
                if player.currentSong?.id != self.takeSongID
                    || self.accompanimentTapNode !== player.audioEngine.karaokeRecordingTapNode {
                    self.finish()
                    return
                }
                if let started = self.captureStartedAt {
                    let duration = ContinuousClock.now - started
                    self.elapsedSeconds = Double(duration.components.seconds)
                        + Double(duration.components.attoseconds) * 1e-18
                }
                if player.isPlaying {
                    _ = self.microphone.restartLocalCaptureIfNeeded()
                    self.samplePitchIfIdle(player: player)
                }
            }
        }
    }

    private func samplePitchIfIdle(player: AudioPlayerService) {
        guard !isAnalyzing, let analyzer else { return }
        isAnalyzing = true
        let vocalRate = player.audioEngine.outputFormat?.sampleRate ?? 0
        let micRate = microphone.sampleRate
        let songTime = player.interpolatedTime()
        let lag = microphone.inputLatency + player.audioEngine.outputPresentationLatency
        let pitchShift = Double(player.requestedPitchSemitones)
        let expectedID = takeSongID
        Task { @MainActor [weak self] in
            let reading = await analyzer.analyze(vocalSampleRate: vocalRate, microphoneSampleRate: micRate)
            guard let self else { return }
            self.isAnalyzing = false
            guard case .singing = self.phase, self.takeSongID == expectedID else { return }
            self.referenceTrack.append(time: songTime, midiNote: reading.reference.map { $0 + pitchShift })
            let sungTime = songTime - lag
            let ref = self.referenceTrack.note(at: sungTime)
            self.scorer.record(time: sungTime, reference: ref, sung: reading.sung)
            self.isVoiceDetected = reading.sung != nil
            if let sung = reading.sung, let ref {
                self.isOnPitch = KaraokeScorer.pitchAccuracy(sung: sung, reference: ref) >= 0.78
            } else if reading.sung == nil {
                self.isOnPitch = nil
            }
            self.liveScore = self.scorer.currentResult()?.score
        }
    }

    private func stopPreview(resumingMainPlayer: Bool) {
        previewProgressTask?.cancel()
        previewProgressTask = nil
        previewDelegate.onFinish = nil
        previewAudioPlayer?.stop()
        previewAudioPlayer = nil
        let shouldResume = resumingMainPlayer && pausedMainPlayerForPreview
        pausedMainPlayerForPreview = false
        isPreviewPlaying = false
        previewProgress = 0
        if shouldResume, let player = activePlayer, !player.isPlaying {
            player.togglePlayPause()
        }
    }

    private func releaseAudioControlOverrides(player: AudioPlayerService?) {
        KaraokeSingAlong.shared.setQuickSingCapture(active: false, mixOverride: nil)
        if ownsDirectFallbackControl {
            ownsDirectFallbackControl = false
            if let control = player?.audioEngine.karaokeControl {
                control.isActive = false
                control.capturesVocal = false
                control.reduction = 1
                control.backingGain = 1
            }
        }
    }

    private func tearDownCapture(removingTempFiles: Bool) {
        startTask?.cancel()
        startTask = nil
        tickTask?.cancel()
        tickTask = nil
        lyricsTask?.cancel()
        lyricsTask = nil
        if let node = accompanimentTapNode {
            _ = PrimuseRemoveNodeTap(node, 0)
        }
        accompanimentTapNode = nil
        _ = accompanimentWriter?.finish()
        accompanimentWriter = nil
        _ = microphone.finishTake()
        microphone.stop()
        releaseAudioControlOverrides(player: activePlayer)
        if removingTempFiles {
            if let url = temporaryAccompanimentURL { try? FileManager.default.removeItem(at: url) }
            if let url = temporaryVoiceURL { try? FileManager.default.removeItem(at: url) }
        }
        temporaryAccompanimentURL = nil
        temporaryVoiceURL = nil
        isAnalyzing = false
        isVoiceDetected = false
        isOnPitch = nil
    }
}
