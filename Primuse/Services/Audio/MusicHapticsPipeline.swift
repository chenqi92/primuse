#if os(iOS)
import AVFoundation
import Dispatch
import Foundation
import PrimuseKit

/// Event-signaling mono PCM sample ring tracking exact Core Audio `AVAudioTime` anchors.
/// Uses `try()` on the real-time audio thread so it never blocks Core Audio rendering.
final class MusicHapticsAudioRing: @unchecked Sendable {
    struct State: Sendable {
        let written: Int64
        let endHostSeconds: TimeInterval
    }

    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var written: Int64 = 0
    private var endHostSeconds: TimeInterval = 0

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
        return State(written: written, endHostSeconds: endHostSeconds)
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
final class MusicHapticsAnalysisWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.primuse.music-haptics.analysis", qos: .userInitiated)
    private let ring: MusicHapticsAudioRing
    private let runtimeBox: MusicHapticsRuntimeBox
    private let driver: CoreHapticsOutputDriver
    private let neuralPredictor: MusicHapticsNeuralPredictor
    private let sampleRate: Double
    private let generation: UInt64
    private let actuationLeadSeconds: TimeInterval
    private let stateLock = NSLock()
    private var cancelled = false

    init(
        ring: MusicHapticsAudioRing,
        runtimeBox: MusicHapticsRuntimeBox,
        driver: CoreHapticsOutputDriver,
        neuralPredictor: MusicHapticsNeuralPredictor,
        sampleRate: Double,
        generation: UInt64,
        actuationLeadSeconds: TimeInterval
    ) {
        self.ring = ring
        self.runtimeBox = runtimeBox
        self.driver = driver
        self.neuralPredictor = neuralPredictor
        self.sampleRate = sampleRate
        self.generation = generation
        self.actuationLeadSeconds = actuationLeadSeconds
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
        let hopInterval = MusicHapticsMelSpec.hopSeconds // 10 ms crisp phase resolution
        let hopFrames = Int64(max(128, Int((sampleRate * hopInterval).rounded())))
        var cursorWritten: Int64 = 0

        while !isStopped {
            ring.waitForSamples(timeoutMilliseconds: 40)
            if isStopped { break }

            let snapshot = runtimeBox.takeSnapshot()
            if snapshot.needsReset {
                analyzer.reset()
                neuralPredictor.reset()
                cursorWritten = 0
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

            if cursorWritten == 0 || state.written < cursorWritten {
                cursorWritten = max(0, state.written - hopFrames)
            }
            // Prevent stale queue buildup if CPU briefly stalled (> 80 ms backlog).
            if state.written - cursorWritten > hopFrames * 8 {
                cursorWritten = state.written - hopFrames * 2
            }

            while cursorWritten + hopFrames <= state.written && !isStopped {
                cursorWritten += hopFrames
                let renderHostSeconds = state.endHostSeconds - Double(state.written - cursorWritten) / sampleRate

                scratch.withUnsafeMutableBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    ring.copyWindow(endingAt: cursorWritten, count: fftSize, into: base)
                }

                let neuralGuidance = usesNeuralGuidance
                    ? neuralPredictor.currentGuidance(atHostSeconds: renderHostSeconds)
                    : nil
                let frame = scratch.withUnsafeBufferPointer { buf in
                    analyzer.analyzeWindow(
                        buf,
                        sampleRate: sampleRate,
                        deltaTime: hopInterval,
                        configuration: snapshot.configuration,
                        neuralGuidance: neuralGuidance
                    )
                }
                if usesNeuralGuidance, MusicHapticsNeuralPredictor.isAvailable {
                    neuralPredictor.submitWindowIfIdle(hostSeconds: renderHostSeconds) { dest in
                        analyzer.copyNeuralMelWindow(into: dest)
                    }
                }

                let targetEarHostSeconds = renderHostSeconds + snapshot.audioOutputDelay - actuationLeadSeconds
                driver.apply(
                    frame: frame,
                    targetHostSeconds: targetEarHostSeconds,
                    generation: generation
                )
            }
        }

        driver.stop(generation: generation)
    }
}

/// Lock-protected configuration, latency, and reset handoff between `@MainActor` and the analysis worker.
final class MusicHapticsRuntimeBox: @unchecked Sendable {
    struct Snapshot: Sendable {
        let configuration: MusicHapticsConfiguration
        let audioOutputDelay: TimeInterval
        let needsReset: Bool
        /// The style moved between Classic and the other styles since the previous snapshot.
        let switchedMapping: Bool
    }

    private let lock = NSLock()
    private var configuration = MusicHapticsConfiguration()
    private var audioOutputDelay: TimeInterval = 0
    private var resetRequested = false
    private var mappingSwitched = false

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

    func requestReset() {
        lock.lock()
        resetRequested = true
        lock.unlock()
    }

    func takeSnapshot() -> Snapshot {
        lock.lock()
        let snap = Snapshot(
            configuration: configuration,
            audioOutputDelay: audioOutputDelay,
            needsReset: resetRequested,
            switchedMapping: mappingSwitched
        )
        resetRequested = false
        mappingSwitched = false
        lock.unlock()
        return snap
    }
}
#endif
