#if os(iOS)
import AVFoundation
import Darwin
import Dispatch
import Foundation
import PrimuseKit

/// Event-signaling mono PCM sample ring tracking exact Core Audio `AVAudioTime` anchors.
/// Uses `try()` on the real-time audio thread so it never blocks Core Audio rendering.
final class MusicHapticsAudioRing: @unchecked Sendable {
    struct State: Sendable {
        let written: Int64
        let endHostSeconds: TimeInterval
        /// Batches the tap has written since the ring was made; `reset()` keeps counting.
        let batchCount: UInt64
        /// Frames in the newest batch.
        let latestBatchFrames: Int
        /// `mach_absolute_time()` when the newest batch reached the tap.
        let latestArrivalHostTime: UInt64
    }

    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var written: Int64 = 0
    private var endHostSeconds: TimeInterval = 0
    private var batchCount: UInt64 = 0
    private var latestBatchFrames = 0
    private var latestArrivalHostTime: UInt64 = 0

    init(capacityPowerOfTwo exponent: Int = 16) {
        capacity = 1 << max(exponent, 10)
        mask = capacity - 1
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    func writeMonoMix(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int,
        stride: Int,
        isInterleaved: Bool,
        startHostSeconds: TimeInterval,
        arrivalHostTime: UInt64,
        sampleRate: Double
    ) {
        guard frameCount > 0, channelCount > 0, stride > 0, lock.try() else { return }
        let kept = min(frameCount, capacity)
        let skipped = frameCount - kept
        var target = Int((written + Int64(skipped)) & Int64(mask))
        var offset = skipped
        var remaining = kept

        let ch0 = channels[0]
        let hasCh1 = !isInterleaved && channelCount >= 2
        let ch1 = hasCh1 ? channels[1] : ch0

        while remaining > 0 {
            let run = min(remaining, capacity - target)
            if isInterleaved && channelCount >= 2 && stride >= 2 {
                for i in 0..<run {
                    let base = (offset + i) * stride
                    storage[target + i] = 0.5 * (ch0[base] + ch0[base + 1])
                }
            } else if hasCh1 && stride == 1 {
                for i in 0..<run {
                    storage[target + i] = 0.5 * (ch0[offset + i] + ch1[offset + i])
                }
            } else if stride == 1 {
                (storage + target).update(from: ch0 + offset, count: run)
            } else {
                for i in 0..<run {
                    storage[target + i] = ch0[(offset + i) * stride]
                }
            }
            remaining -= run
            offset += run
            target = (target + run) & mask
        }

        written += Int64(frameCount)
        if sampleRate.isFinite, sampleRate > 0 {
            endHostSeconds = startHostSeconds + Double(frameCount) / sampleRate
        }
        batchCount &+= 1
        latestBatchFrames = frameCount
        latestArrivalHostTime = arrivalHostTime
        lock.unlock()
        semaphore.signal()
    }

    func waitForSamples(timeoutMilliseconds: Int) {
        _ = semaphore.wait(timeout: .now() + .milliseconds(timeoutMilliseconds))
    }

    func signalWakeup() {
        semaphore.signal()
    }

    func state() -> State {
        lock.lock()
        defer { lock.unlock() }
        return State(
            written: written,
            endHostSeconds: endHostSeconds,
            batchCount: batchCount,
            latestBatchFrames: latestBatchFrames,
            latestArrivalHostTime: latestArrivalHostTime
        )
    }

    func copyWindow(endingAt end: Int64, count: Int, into destination: UnsafeMutablePointer<Float>) {
        guard count > 0 else { return }
        destination.update(repeating: 0, count: count)
        lock.lock()
        defer { lock.unlock() }
        let start = end - Int64(count)
        let lower = max(start, max(0, written - Int64(capacity)))
        let upper = min(end, written)
        guard upper > lower else { return }
        var source = Int(lower & Int64(mask))
        var target = Int(lower - start)
        var remaining = Int(upper - lower)
        while remaining > 0 {
            let run = min(remaining, capacity - source)
            (destination + target).update(from: storage + source, count: run)
            remaining -= run
            target += run
            source = (source + run) & mask
        }
    }

    func reset() {
        lock.lock()
        storage.update(repeating: 0, count: capacity)
        written = 0
        endHostSeconds = 0
        lock.unlock()
    }
}

/// Dedicated high-priority worker thread processing 10 ms causal HPSS hops immediately on tap arrival.
///
/// Every hop of a tap batch is analyzed and scheduled by `MusicHapticsHopScheduler`: the tap hands
/// over about 100 ms at a time, so the hops are spread back out at their 10 ms spacing on the
/// haptic engine's clock instead of being played together.
final class MusicHapticsAnalysisWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.primuse.music-haptics.analysis", qos: .userInitiated)
    private let ring: MusicHapticsAudioRing
    private let runtimeBox: MusicHapticsRuntimeBox
    private let driver: CoreHapticsOutputDriver
    private let neuralPredictor: MusicHapticsNeuralPredictor
    private let sampleRate: Double
    private let generation: UInt64
    private let actuationLeadSeconds: TimeInterval
    /// Tap buffer size the pipeline asked for, for the cadence log line.
    private let requestedTapFrames: Int
    private let stateLock = NSLock()
    private var cancelled = false

    init(
        ring: MusicHapticsAudioRing,
        runtimeBox: MusicHapticsRuntimeBox,
        driver: CoreHapticsOutputDriver,
        neuralPredictor: MusicHapticsNeuralPredictor,
        sampleRate: Double,
        generation: UInt64,
        actuationLeadSeconds: TimeInterval,
        requestedTapFrames: Int
    ) {
        self.ring = ring
        self.runtimeBox = runtimeBox
        self.driver = driver
        self.neuralPredictor = neuralPredictor
        self.sampleRate = sampleRate
        self.generation = generation
        self.actuationLeadSeconds = actuationLeadSeconds
        self.requestedTapFrames = requestedTapFrames
    }

    var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    func start() {
        queue.async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
        ring.signalWakeup()
    }

    private func runLoop() {
        let fftSize = MusicHapticsAnalyzer.preferredFFTSize(forSampleRate: sampleRate)
        let analyzer = MusicHapticsAnalyzer(fftSize: fftSize)
        var scratch = Array(repeating: Float(0), count: fftSize)
        var timing = MusicHapticsHopScheduler.Timing.standard
        timing.actuationLead = actuationLeadSeconds
        var hops = MusicHapticsHopScheduler(
            sampleRate: sampleRate,
            ringCapacityFrames: ring.capacity,
            windowFrames: fftSize,
            timing: timing
        )
        // One line per pipeline start shows how the tap really batches; one more if it ever stalls.
        var cadence = MusicHapticsTapCadence()
        var loggedCadence = false
        var loggedStall = false
        // One line per song once its loud level is known: that is what quiet passages are measured against.
        var loggedSong: UInt64?
        var isFirstPass = true

        while !isStopped {
            ring.waitForSamples(timeoutMilliseconds: 40)
            if isStopped { break }

            let snapshot = runtimeBox.takeSnapshot()
            // The worker before this one can still have taken the request meant for it.
            if snapshot.needsReset || isFirstPass {
                isFirstPass = false
                analyzer.reset(songLoudness: snapshot.songLoudness)
                neuralPredictor.reset()
                hops.reset()
            }
            if snapshot.switchedMapping {
                // Drop taps still scheduled by the mapping the listener just left.
                driver.silenceImmediate()
            }
            guard snapshot.configuration.isEnabled, snapshot.configuration.intensity > 0.001 else {
                driver.silenceImmediate()
                continue
            }
            // Classic keeps the original feel, so the Core ML model neither runs nor steers it.
            let usesNeuralGuidance = !snapshot.configuration.style.usesClassicMapping

            let state = ring.state()
            guard state.written > 0 else { continue }
            let nowHostSeconds = AVAudioTime.seconds(forHostTime: mach_absolute_time())
            let arrivalHostSeconds: TimeInterval? = state.latestArrivalHostTime > 0
                ? AVAudioTime.seconds(forHostTime: state.latestArrivalHostTime)
                : nil
            if !loggedCadence, let arrivalHostSeconds {
                cadence.observe(
                    batchNumber: state.batchCount,
                    frames: state.latestBatchFrames,
                    arrivalHostSeconds: arrivalHostSeconds
                )
            }
            guard let plan = hops.plan(
                written: state.written,
                endHostSeconds: state.endHostSeconds,
                arrivalHostSeconds: arrivalHostSeconds,
                nowHostSeconds: nowHostSeconds,
                outputDelay: snapshot.audioOutputDelay
            ) else { continue }
            if !loggedCadence, cadence.isComplete {
                loggedCadence = true
                plog(cadence.summary(
                    sampleRate: sampleRate,
                    requestedFrames: requestedTapFrames,
                    plan: plan,
                    outputDelay: snapshot.audioOutputDelay
                ))
            }
            if plan.droppedHopCount > 0, !loggedStall {
                loggedStall = true
                plog("MusicHaptics: analysis stalled, skipped \(plan.droppedHopCount) hops and resumed with the newest \(plan.hopCount)")
            }

            let submitsToNeuralModel = usesNeuralGuidance && MusicHapticsNeuralPredictor.isAvailable
            for index in 0..<plan.hopCount {
                if isStopped { break }
                let hopEnd = plan.hopEnd(at: index)
                let renderHostSeconds = plan.renderHostSeconds(at: index)

                scratch.withUnsafeMutableBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    ring.copyWindow(endingAt: hopEnd, count: fftSize, into: base)
                }

                let neuralGuidance = usesNeuralGuidance
                    ? neuralPredictor.currentGuidance(atHostSeconds: renderHostSeconds)
                    : nil
                let frame = scratch.withUnsafeBufferPointer { buf in
                    analyzer.analyzeWindow(
                        buf,
                        sampleRate: sampleRate,
                        deltaTime: plan.deltaSeconds(at: index),
                        configuration: snapshot.configuration,
                        neuralGuidance: neuralGuidance
                    )
                }
                if submitsToNeuralModel {
                    neuralPredictor.submitWindowIfIdle(hostSeconds: renderHostSeconds) { dest in
                        analyzer.copyNeuralMelWindow(into: dest)
                    }
                }

                // A hop too late to feel still feeds the analysis, so onsets and envelopes stay
                // continuous; only its haptics are left out.
                guard let hapticHostSeconds = plan.hapticHostSeconds(at: index) else { continue }
                driver.apply(
                    frame: frame,
                    targetHostSeconds: hapticHostSeconds,
                    generation: generation
                )
            }
            let loudness = analyzer.songLoudness
            runtimeBox.updateSongLoudness(loudness, generation: snapshot.songGeneration)
            if loudness.isSettled, loggedSong != snapshot.songGeneration {
                loggedSong = snapshot.songGeneration
                plog("MusicHaptics: loud parts of this song at \(loudness.loudDecibels) dB, style \(snapshot.configuration.style.rawValue)")
            }
        }

        driver.stop(generation: generation)
    }
}

/// Lock-protected configuration, latency, and reset handoff between `@MainActor` and the analysis worker.
///
/// Every pause, seek and return to the foreground ends in a new worker with a new analyzer. What was
/// heard of the song's loudness stays here in between and goes on where playback does: quiet passages are
/// still recognized afterwards, and the wait for the loud parts of a soft song does not start over.
final class MusicHapticsRuntimeBox: @unchecked Sendable {
    struct Snapshot: Sendable {
        let configuration: MusicHapticsConfiguration
        let audioOutputDelay: TimeInterval
        let needsReset: Bool
        /// The style moved between Classic and the other styles since the previous snapshot.
        let switchedMapping: Bool
        /// The current song's loudness so far, for the analyzer to go on from after a reset.
        let songLoudness: MusicHapticsSongLoudness
        let songGeneration: UInt64
    }

    private let lock = NSLock()
    private var configuration = MusicHapticsConfiguration()
    private var audioOutputDelay: TimeInterval = 0
    private var resetRequested = false
    /// Where in the song the requested analysis goes on; nil where it was.
    private var resumePosition: TimeInterval?
    private var mappingSwitched = false
    private var songs = MusicHapticsSongMemory()

    /// Moving between Classic and the other styles restarts analysis in the same snapshot that
    /// carries the new style, so the worker never analyzes one hop with the other mapping's state.
    func setConfiguration(_ value: MusicHapticsConfiguration) {
        lock.lock()
        if value.style.usesClassicMapping != configuration.style.usesClassicMapping {
            resetRequested = true
            mappingSwitched = true
        }
        configuration = value
        lock.unlock()
    }

    func setAudioOutputDelay(_ delay: TimeInterval) {
        lock.lock()
        audioOutputDelay = delay.isFinite && delay > 0 ? min(0.60, delay) : 0
        lock.unlock()
    }

    /// Analysis restarts and goes on `position` seconds into the same song; nil where it was.
    func requestReset(at position: TimeInterval?) {
        lock.lock()
        resetRequested = true
        if let position { resumePosition = position }
        lock.unlock()
    }

    /// Another song starts, nil when nothing follows. Analysis restarts with what is known about it.
    func startSong(id: String?) {
        lock.lock()
        songs.startSong(id: id)
        resetRequested = true
        resumePosition = nil
        lock.unlock()
    }

    func updateSongLoudness(_ loudness: MusicHapticsSongLoudness, generation: UInt64) {
        lock.lock()
        songs.update(loudness, generation: generation)
        lock.unlock()
    }

    func takeSnapshot() -> Snapshot {
        lock.lock()
        // Only now: until here a stopped worker may still have handed in what it heard before a seek.
        if let resumePosition { songs.resumeSong(at: resumePosition) }
        let snap = Snapshot(
            configuration: configuration,
            audioOutputDelay: audioOutputDelay,
            needsReset: resetRequested,
            switchedMapping: mappingSwitched,
            songLoudness: songs.current,
            songGeneration: songs.generation
        )
        resetRequested = false
        resumePosition = nil
        mappingSwitched = false
        lock.unlock()
        return snap
    }
}
#endif
