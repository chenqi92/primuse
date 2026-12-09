import Accelerate
import AVFoundation
import Dispatch
import Foundation
import PrimuseKit

/// 实时音频频谱可视化器 —— 支持两路输入：
/// 1) `AVAudioEngine` 的 `mainMixerNode` 实时 tap；
/// 2) 系统媒体库本地非 DRM 曲目（`ipod-library://` / `file://`，经 `AVPlayer` 或系统播放器输出）的时间同步 `AVAssetReader` 旁路采样。
@MainActor
@Observable
final class AudioVisualizerService {
    var bandLevels: [Float] = Array(repeating: 0, count: 32)
    var bassPulse = PlayerBackdropBassPulse()

    /// 供 `TimelineView` 定节奏的模拟层按帧拉取，不触发 `@Observable` 视图额外重算（避免 `dt == 0` 吞掉节拍瞬态）。
    @ObservationIgnored var latestBandLevels: [Float] = Array(repeating: 0, count: 32)
    @ObservationIgnored weak var engine: AVAudioEngine?
    @ObservationIgnored weak var tappedNode: AVAudioNode?
    @ObservationIgnored var ring: SpectrumSampleRing?
    @ObservationIgnored var sampleRate: Double = 0
    @ObservationIgnored var pacing = ImmersiveFrameRateMode.defaultValue
        .spectrumPacing(displayMaximumFramesPerSecond: 60)
    @ObservationIgnored var pollTask: Task<Void, Never>?
    @ObservationIgnored var assetURL: URL?
    @ObservationIgnored var assetPositionProvider: (@MainActor @Sendable () -> AssetPlaybackPosition)?
    @ObservationIgnored var assetFailureHandler: (@MainActor @Sendable (URL) -> Void)?
    @ObservationIgnored var owners: [UUID: Feed] = [:]
    @ObservationIgnored let compatibilityOwnerID = UUID()
    @ObservationIgnored var pollGeneration: UInt64 = 0

    init() {}
}

extension AudioVisualizerService {
    nonisolated static let bandCount = 32
    nonisolated static let spectrumFFTExponent = 10
    /// 时间平滑系数按「每 100 ms 分析一次」标定，分析更勤时按真实间隔折算。
    nonisolated static let smoothingReferenceInterval: TimeInterval = 0.1

    enum Feed: Hashable, Sendable {
        case spectrum
        case bassPulse
    }

    struct AssetPlaybackPosition: Equatable, Sendable {
        let time: TimeInterval
        let isPlaying: Bool

        static let paused = AssetPlaybackPosition(time: 0, isPlaying: false)
    }

    func start(engine: AVAudioEngine, on node: AVAudioMixerNode) {
        _ = acquire(owner: compatibilityOwnerID, engine: engine, on: node)
    }

    func stop() {
        release(owner: compatibilityOwnerID)
    }

    /// 全屏页按「画面帧率」设置给出发布节奏；多个 owner 时以最后一次为准。
    func setPacing(_ value: SpectrumPublishPacing) {
        guard pacing != value else { return }
        pacing = value
        guard pollTask != nil else { return }
        restartActivePolling()
    }

    @discardableResult
    func acquire(owner: UUID, engine: AVAudioEngine, on node: AVAudioNode, feed: Feed = .spectrum) -> Bool {
        guard engine.isRunning, node.engine === engine else { return false }

        if let currentEngine = self.engine,
           currentEngine === engine,
           tappedNode === node,
           assetURL == nil,
           pollTask != nil {
            if owners[owner] != feed {
                let previous = Set(owners.values)
                owners[owner] = feed
                if Set(owners.values) != previous { startPolling() }
            }
            return true
        }

        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite,
              format.sampleRate > 0,
              format.channelCount > 0 else {
            plog("⚠️ Visualizer skipped: invalid tap format sr=\(format.sampleRate) ch=\(format.channelCount)")
            return false
        }

        let retainedOwners = owners
        stopPipeline()
        guard engine.isRunning, node.engine === engine else { return false }
        let activeRing = SpectrumSampleRing()

        guard AudioVisualizerTap.install(
            on: node,
            bufferSize: AVAudioFrameCount(1 << Self.spectrumFFTExponent),
            format: format,
            ring: activeRing
        ) else {
            return false
        }
        owners = retainedOwners
        owners[owner] = feed
        self.engine = engine
        ring = activeRing
        self.tappedNode = node
        sampleRate = format.sampleRate
        startPolling()
        return true
    }

    func release(owner: UUID) {
        guard let removed = owners.removeValue(forKey: owner) else { return }
        if owners.isEmpty {
            stopPipeline()
        } else if !owners.values.contains(removed) {
            restartActivePolling()
        }
    }

    func restartActivePolling() {
        if assetURL != nil {
            startAssetPolling()
        } else {
            startPolling()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollGeneration &+= 1
        guard let ring = self.ring else { return }
        let generation = pollGeneration
        let sampleRate = self.sampleRate
        let pacing = self.pacing
        let spectrum = owners.values.contains(.spectrum)
            ? FFTAnalyzer(log2n: Self.spectrumFFTExponent, bandCount: Self.bandCount) : nil
        let bass = owners.values.contains(.bassPulse) ? FFTAnalyzer.forBass(sampleRate: sampleRate) : nil
        if bass == nil { bassPulse = PlayerBackdropBassPulse() }
        let initialPulse = bassPulse
        pollTask = Task.detached(priority: .userInitiated) { [weak self, ring] in
            var pulse = initialPulse
            var previousBassEnd: Int64?
            var cursor = SpectrumPlayoutCursor()
            var analyzedWritten: Int64 = 0
            let interval = Duration.seconds(pacing.pollInterval)
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                let state = ring.state()
                let windowEnd: Int64
                var elapsed: TimeInterval?
                switch pacing {
                case .onArrival:
                    guard state.written > 0, state.written != analyzedWritten else { continue }
                    analyzedWritten = state.written
                    windowEnd = state.written
                case .paced:
                    guard let step = cursor.advance(
                        state: state,
                        nowUptime: DispatchTime.now().uptimeNanoseconds,
                        sampleRate: sampleRate
                    ) else { continue }
                    windowEnd = step.end
                    if step.advancedFrames > 0 {
                        elapsed = Double(step.advancedFrames) / sampleRate
                    }
                }
                let levels = spectrum.map {
                    $0.readWindow(from: ring, endingAt: windowEnd)
                    return $0.bandLevels(bandCount: Self.bandCount, sampleRate: sampleRate, elapsed: elapsed)
                }
                if let bass {
                    bass.readWindow(from: ring, endingAt: windowEnd)
                    let frames = previousBassEnd.map { windowEnd - $0 } ?? Int64(bass.size)
                    pulse.update(power: bass.bassPower(sampleRate: sampleRate), elapsed: Double(frames) / sampleRate)
                    previousBassEnd = windowEnd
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
    }

    func stopPipeline() {
        pollGeneration &+= 1
        pollTask?.cancel()
        pollTask = nil
        if let node = tappedNode {
            _ = PrimuseRemoveNodeTap(node, 0)
        }
        tappedNode = nil
        engine = nil
        ring = nil
        assetURL = nil
        assetPositionProvider = nil
        assetFailureHandler = nil
        bassPulse = PlayerBackdropBassPulse()
        let empty = Array(repeating: Float(0), count: Self.bandCount)
        latestBandLevels = empty
        bandLevels = empty
    }
}

private enum AudioVisualizerTap {
    static func install(
        on node: AVAudioNode,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        ring: SpectrumSampleRing
    ) -> Bool {
        var error: NSError?
        return PrimuseInstallNodeTap(node, 0, bufferSize, format, { audioBuffer, _ in
            guard let channels = audioBuffer.floatChannelData else { return }
            ring.write(channels[0], frameCount: Int(audioBuffer.frameLength), stride: audioBuffer.stride)
        }, &error)
    }
}

// MARK: - FFT analyzer (跑在 background Task, 不在音频线程)

final class FFTAnalyzer: @unchecked Sendable {
    let size: Int
    private var samples: [Float]
    private var window: [Float]
    private let fft: vDSP.FFT<DSPSplitComplex>?
    private var windowed: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var magnitudes: [Float]
    private var roots: [Float]
    private var bands: [Float]
    private var spectrallySmoothed: [Float]
    private var temporallySmoothed: [Float]

    init(log2n: Int, bandCount: Int) {
        self.size = 1 << log2n
        self.samples = Array(repeating: 0, count: 1 << log2n)
        var w = [Float](repeating: 0, count: 1 << log2n)
        vDSP_hann_window(&w, vDSP_Length(1 << log2n), Int32(vDSP_HANN_NORM))
        self.window = w
        self.fft = vDSP.FFT(log2n: vDSP_Length(log2n), radix: .radix2, ofType: DSPSplitComplex.self)
        self.windowed = Array(repeating: 0, count: 1 << log2n)
        self.real = Array(repeating: 0, count: (1 << log2n) / 2)
        self.imag = Array(repeating: 0, count: (1 << log2n) / 2)
        self.magnitudes = Array(repeating: 0, count: (1 << log2n) / 2)
        self.roots = Array(repeating: 0, count: (1 << log2n) / 2)
        self.bands = Array(repeating: 0, count: bandCount)
        self.spectrallySmoothed = Array(repeating: 0, count: bandCount)
        self.temporallySmoothed = Array(repeating: 0, count: bandCount)
    }

    static func forBass(sampleRate: Double) -> FFTAnalyzer {
        let exponent = Int(log2(min(max(sampleRate, 8_000), 768_000) * 0.045).rounded())
        return FFTAnalyzer(log2n: exponent, bandCount: 0)
    }

    func readWindow(from ring: SpectrumSampleRing, endingAt end: Int64) {
        guard fft != nil else { return }
        let n = size
        samples.withUnsafeMutableBufferPointer {
            ring.copyWindow(endingAt: end, count: n, into: $0.baseAddress!)
        }
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(n))

        windowed.withUnsafeBytes { ptr in
            ptr.bindMemory(to: DSPComplex.self).baseAddress.map { src in
                real.withUnsafeMutableBufferPointer { realBuf in
                    imag.withUnsafeMutableBufferPointer { imagBuf in
                        var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                        vDSP_ctoz(src, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
            }
        }

        real.withUnsafeMutableBufferPointer { realBuf in
            imag.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                fft?.forward(input: split, output: &split)
            }
        }

        real.withUnsafeMutableBufferPointer { realBuf in
            imag.withUnsafeMutableBufferPointer { imagBuf in
                var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(n / 2))
            }
        }
    }

    func bassPower(sampleRate: Double) -> Double {
        let binWidth = sampleRate / Double(size)
        let lower = max(1, Int((30 / binWidth).rounded()))
        let upper = min(magnitudes.count - 1, Int((160 / binWidth).rounded()))
        guard lower <= upper else { return 0 }
        let sum = magnitudes[lower...upper].reduce(0, +)
        return Double(sum) * 4 / Double(size * size)
    }

    func bandLevels(
        bandCount: Int,
        sampleRate: Double = 0,
        elapsed: TimeInterval? = nil
    ) -> [Float] {
        guard fft != nil else {
            return Array(repeating: 0, count: bandCount)
        }
        if bands.count != bandCount {
            bands = Array(repeating: 0, count: bandCount)
            spectrallySmoothed = Array(repeating: 0, count: bandCount)
            temporallySmoothed = Array(repeating: 0, count: bandCount)
        }
        let n = size
        var count = Int32(n / 2)
        vvsqrtf(&roots, magnitudes, &count)
        var fftScale = ImmersiveSpectrumDynamics.fftAmplitudeScale(windowSize: n)
        roots.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            vDSP_vsmul(baseAddress, 1, &fftScale, baseAddress, 1, vDSP_Length(n / 2))
        }
        roots.withUnsafeBufferPointer { buffer in
            ImmersiveSpectrumDynamics.updateBands(
                roots: buffer,
                fftSize: n,
                sampleRate: sampleRate,
                bandCount: bandCount,
                elapsed: elapsed,
                referenceInterval: AudioVisualizerService.smoothingReferenceInterval,
                bands: &bands,
                spectrallySmoothed: &spectrallySmoothed,
                temporallySmoothed: &temporallySmoothed
            )
        }
        return temporallySmoothed.withUnsafeBufferPointer { Array($0) }
    }
}
