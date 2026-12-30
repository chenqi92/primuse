import AVFoundation
import Dispatch
import Foundation
import PrimuseKit
#if os(iOS)
import CoreHaptics
import Darwin
import UIKit
#endif

/// Layered real-time Core Haptics engine driven directly from `AudioEngine` PCM audio (#469).
///
/// - **Event-Driven Low-Latency Tap Pipeline**: Wakes immediately on `AVAudioNode` tap arrival
///   (instead of sleeping 20 ms), steps through every 10 ms causal HPSS hop of each tap batch, and
///   schedules Core Haptics events onto `CHHapticEngine`'s clock 10 ms apart, delayed by the
///   `AVAudioSession` output latency or the tap's batching, whichever is longer
///   (`MusicHapticsHopScheduler`).
/// - **Layer A (Controlled Harmonic Swell)**: Strictly gated during rhythmic beats for clean
///   beat-gap silence, blooming smoothly only on genuine dynamic crescendos / drops or orchestral swells.
/// - **Layer B (HPSS Rhythmic Accents + Short Decay Bodies)**: Kick, punch, snare, bass attack, and
///   hi-hat transients paired with `30–80 ms` non-sustained decaying envelopes.
/// - **Classic style (opt-in)**: The original always-on texture and plain taps through the same tap,
///   silence gate, resets and driver, without the neural model.
/// - **Quiet passages stay still in every style**: They are told by the song's own loud parts, which
///   `MusicHapticsRuntimeBox` keeps from one worker to the next while the song goes on.
/// - **Zero overhead when off**: No tap, no worker, no `CHHapticEngine` when disabled or unsupported.
@MainActor
@Observable
final class MusicHapticsEngine {
    private(set) var isActive: Bool = false

    @ObservationIgnored private var configuration = MusicHapticsConfiguration()
    @ObservationIgnored private(set) var track = MusicHapticsTrackInfo()
    @ObservationIgnored private(set) var isPlaybackEligible = false
    @ObservationIgnored private weak var audioEngine: AudioEngine?
    @ObservationIgnored private let outputDelay: @MainActor (AudioEngine) -> TimeInterval
    /// Where in the current song the player is, in seconds.
    @ObservationIgnored private var playerClock: @MainActor () -> TimeInterval = { 0 }
    /// What the clock told when the song changed. Until it moves on, it still belongs to the song before.
    @ObservationIgnored private var staleClock: TimeInterval?
    #if os(iOS)
    @ObservationIgnored private var tappedNode: AVAudioNode?
    @ObservationIgnored private var audioRing: MusicHapticsAudioRing?
    @ObservationIgnored private var tappedSampleRate: Double = 48_000
    @ObservationIgnored private var analysisWorker: MusicHapticsAnalysisWorker?
    @ObservationIgnored private var pipelineGeneration: UInt64 = 0
    @ObservationIgnored private let runtimeBox = MusicHapticsRuntimeBox()
    @ObservationIgnored private let driver = CoreHapticsOutputDriver()
    @ObservationIgnored private let neuralPredictor = MusicHapticsNeuralPredictor()
    @ObservationIgnored nonisolated(unsafe) private var foregroundObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var isAppInBackground = false
    #endif

    init(outputDelay: @escaping @MainActor (AudioEngine) -> TimeInterval = { $0.hapticsOutputDelaySeconds }) {
        self.outputDelay = outputDelay
        #if os(iOS)
        isAppInBackground = UIApplication.shared.applicationState == .background
        let center = NotificationCenter.default
        backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAppInBackground = true
                self.tearDownPipeline()
            }
        }
        foregroundObserver = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isAppInBackground = false
                self.reconcilePipeline()
            }
        }
        interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.tearDownPipeline()
                case .ended:
                    self.refreshAudioOutputDelay()
                    self.reconcilePipeline()
                @unknown default:
                    break
                }
            }
        }
        routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshAudioOutputDelay()
                self.handleDiscontinuity()
                self.reconcilePipeline()
            }
        }
        #endif
    }

    deinit {
        #if os(iOS)
        let center = NotificationCenter.default
        if let foregroundObserver { center.removeObserver(foregroundObserver) }
        if let backgroundObserver { center.removeObserver(backgroundObserver) }
        if let interruptionObserver { center.removeObserver(interruptionObserver) }
        if let routeChangeObserver { center.removeObserver(routeChangeObserver) }
        #endif
    }
}

extension MusicHapticsEngine {
    /// True when the current device hardware supports Core Haptics (iPhone with Taptic Engine).
    static var isHardwareSupported: Bool {
        #if os(iOS)
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
        #else
        false
        #endif
    }

    /// Mechanical LRA rise latency + Core Haptics IPC lead (~9 ms) subtracted when aligning to ear arrival.
    private static let hapticActuationLeadSeconds: TimeInterval = 0.009

    /// Tap buffer the pipeline asks for. Taps honour only 100–400 ms, so this usually arrives as
    /// ~100 ms batches; `MusicHapticsHopScheduler` copes with either and the cadence is logged.
    private static let requestedTapFrames: AVAudioFrameCount = 512

    func attach(to audioEngine: AudioEngine, playerClock: @escaping @MainActor () -> TimeInterval) {
        self.audioEngine = audioEngine
        self.playerClock = playerClock
        audioEngine.onMusicHapticsLifecycleEvent = { [weak self] event in
            self?.handleAudioEngineEvent(event)
        }
        refreshAudioOutputDelay()
        reconcilePipeline()
    }

    func updateConfiguration(_ newConfiguration: MusicHapticsConfiguration) {
        let changed = configuration != newConfiguration
        configuration = newConfiguration
        applyConfigurationToWorker()
        if changed {
            reconcilePipeline()
        }
    }

    /// Genre of the current song, how loud it is and how far playback turns it down. All of it can
    /// arrive or change while the song plays.
    func updateTrack(_ info: MusicHapticsTrackInfo) {
        guard track != info else { return }
        track = info
        applyConfigurationToWorker()
    }

    /// Another song starts: its quiet and loud passages are its own, so what was heard of the previous
    /// one no longer counts.
    func startSong(id: String?) {
        staleClock = playerClock()
        #if os(iOS)
        audioRing?.reset()
        runtimeBox.startSong(id: id)
        dropPendingHaptics()
        #endif
    }

    /// Where analysis goes on when it starts over.
    var songPosition: TimeInterval {
        let time = playerClock()
        return time == staleClock ? 0 : time
    }

    private func applyConfigurationToWorker() {
        #if os(iOS)
        var effective = configuration
        effective.track = track
        runtimeBox.setConfiguration(effective)
        #endif
    }

    func setPlaybackEligible(_ eligible: Bool) {
        guard isPlaybackEligible != eligible else { return }
        isPlaybackEligible = eligible
        reconcilePipeline()
    }

    /// Resets adaptive analysis history and silences continuous/scheduled haptics immediately
    /// on seeks, speed/varispeed changes, or audio route switches. How loud the song has been so
    /// far is kept and goes on from where playback is.
    func handleDiscontinuity() {
        #if os(iOS)
        audioRing?.reset()
        runtimeBox.requestReset(at: songPosition)
        dropPendingHaptics()
        #endif
    }

    #if os(iOS)
    /// What the model and the haptics queue still hold belongs to the audio before.
    private func dropPendingHaptics() {
        neuralPredictor.reset()
        driver.silenceImmediate()
    }
    #endif

    /// Plays a brief tactile preview showcasing beat-gap rhythm clarity for Settings. While the music
    /// is being felt it shows the new setting itself; over a passage that stays still, the preview does.
    func playPreviewPulse(
        style: MusicHapticsStyle,
        intensity: Double,
        customProfile: MusicHapticsCustomProfile = .default
    ) {
        #if os(iOS)
        guard Self.isHardwareSupported else { return }
        driver.playPreviewPulse(
            style: style,
            intensity: Float(MusicHapticsConfiguration.clampedIntensity(intensity)),
            customProfile: customProfile
        )
        #endif
    }

    func handleAudioEngineEvent(_ event: AudioEngineHapticsEvent) {
        #if os(iOS)
        switch event {
        case .graphTeardown:
            tearDownPipeline()
        case .graphReady, .started:
            refreshAudioOutputDelay()
            reconcilePipeline()
        case .paused:
            tearDownPipeline()
        case .discontinuity, .rateChanged:
            refreshAudioOutputDelay()
            handleDiscontinuity()
        }
        #endif
    }

    private func refreshAudioOutputDelay() {
        #if os(iOS)
        // outputLatency 会同步询问音频服务。新装的 tap 会在 worker 启动前自行取值。
        guard analysisWorker != nil, let audioEngine else { return }
        runtimeBox.setAudioOutputDelay(outputDelay(audioEngine))
        #endif
    }

    private func reconcilePipeline() {
        #if os(iOS)
        let shouldRun = configuration.isEnabled
            && configuration.intensity > 0.001
            && isPlaybackEligible
            && !isAppInBackground
            && Self.isHardwareSupported
            && (audioEngine?.isPlaying ?? false)
            && (audioEngine?.usesDSDCarrier == false)

        guard shouldRun, let audioEngine,
              let engine = audioEngine.engineForMusicHaptics,
              engine.isRunning,
              let node = audioEngine.hapticsTapNode,
              node.engine === engine else {
            tearDownPipeline()
            return
        }

        if tappedNode === node, analysisWorker != nil {
            if !isActive { isActive = true }
            return
        }

        tearDownPipeline()

        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else {
            return
        }

        let ring = MusicHapticsAudioRing(
            capacityPowerOfTwo: MusicHapticsHopScheduler.ringCapacityExponent(forSampleRate: format.sampleRate)
        )
        guard MusicHapticsTap.install(on: node, bufferSize: Self.requestedTapFrames, format: format, ring: ring) else {
            plog("⚠️ MusicHaptics: failed to install tap on \(type(of: node))")
            return
        }

        tappedNode = node
        audioRing = ring
        tappedSampleRate = format.sampleRate
        applyConfigurationToWorker()
        runtimeBox.setAudioOutputDelay(outputDelay(audioEngine))
        runtimeBox.requestReset(at: songPosition)
        // Classic never consults the model; it loads lazily if the listener switches style later.
        if !configuration.style.usesClassicMapping {
            neuralPredictor.prepareIfAvailable()
        }

        pipelineGeneration &+= 1
        let generation = pipelineGeneration
        let sampleRate = format.sampleRate
        let runtimeBox = self.runtimeBox
        let driver = self.driver
        let neuralPredictor = self.neuralPredictor

        driver.start(generation: generation)
        isActive = true

        let worker = MusicHapticsAnalysisWorker(
            ring: ring,
            runtimeBox: runtimeBox,
            driver: driver,
            neuralPredictor: neuralPredictor,
            sampleRate: sampleRate,
            generation: generation,
            actuationLeadSeconds: Self.hapticActuationLeadSeconds,
            requestedTapFrames: Int(Self.requestedTapFrames)
        )
        analysisWorker = worker
        worker.start()
        #else
        if isActive { isActive = false }
        #endif
    }

    private func tearDownPipeline() {
        #if os(iOS)
        let wasRunning = analysisWorker != nil
        pipelineGeneration &+= 1
        analysisWorker?.stop()
        analysisWorker = nil
        audioRing?.signalWakeup()
        if let node = tappedNode {
            _ = PrimuseRemoveNodeTap(node, 0)
        }
        tappedNode = nil
        audioRing = nil
        // With nothing running, all the driver can be playing is the preview of the setting just changed.
        if wasRunning { driver.stop() }
        if isActive { isActive = false }
        #endif
    }
}

#if os(iOS)
/// Must stay outside `@MainActor` so Swift 6 does not inherit main-actor isolation
/// on Core Audio's real-time tap callback thread.
private enum MusicHapticsTap {
    static func install(
        on node: AVAudioNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        ring: MusicHapticsAudioRing
    ) -> Bool {
        var error: NSError?
        return PrimuseInstallNodeTap(node, 0, bufferSize, format, { audioBuffer, when in
            let arrivalHostTime = mach_absolute_time()
            guard let channels = audioBuffer.floatChannelData else { return }
            let frames = Int(audioBuffer.frameLength)
            guard frames > 0 else { return }
            let sampleRate = audioBuffer.format.sampleRate
            let startHostSeconds: TimeInterval
            if when.isHostTimeValid {
                startHostSeconds = AVAudioTime.seconds(forHostTime: when.hostTime)
            } else {
                // Without a render timestamp, the batch's last frame was rendered just before it arrived.
                let duration = sampleRate > 0 ? Double(frames) / sampleRate : 0
                startHostSeconds = AVAudioTime.seconds(forHostTime: arrivalHostTime) - duration
            }
            ring.writeMonoMix(
                channels: channels,
                channelCount: Int(audioBuffer.format.channelCount),
                frameCount: frames,
                stride: audioBuffer.stride,
                isInterleaved: audioBuffer.format.isInterleaved,
                startHostSeconds: startHostSeconds,
                arrivalHostTime: arrivalHostTime,
                sampleRate: sampleRate
            )
        }, &error)
    }
}
#endif
