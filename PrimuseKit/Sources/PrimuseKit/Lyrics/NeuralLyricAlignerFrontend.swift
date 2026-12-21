import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Constants and feature extraction for the bundled `PrimuseLyricAligner` Core ML model
/// (3.0 s sliding-window 64-bin Log-Mel vocal onset & activity detector at 10 ms frame step).
public enum NeuralLyricAlignerFrontend {
    public static let sampleRate: Double = 16_000
    public static let nFFT: Int = 1_024
    public static let hopLength: Int = 160
    public static let melBins: Int = 64
    public static let framesPerWindow: Int = 300
    public static let fMinHz: Double = 40.0
    public static let fMaxHz: Double = 7_600.0

    /// Exact sample count required by one 300-frame centered STFT window: `(300 - 1) * 160 + 1`.
    public static let windowSampleCount: Int = (framesPerWindow - 1) * hopLength + 1
    /// Default 50% overlap hop in frames (1.5 s) for full-song sliding-window inference.
    public static let windowHopFrames: Int = 150
    /// Linear crossfade ramp length in frames (0.5 s) at overlapping window edges.
    public static let edgeRampFrames: Int = 50

    public static let frameDuration: TimeInterval = Double(hopLength) / sampleRate // 0.01 s
    /// Default smoothed onset probability threshold for singing syllable peak picking.
    public static let defaultOnsetThreshold: Float = 0.34
    /// Minimum peak separation in frames (60 ms) to suppress double-firing on one syllable.
    public static let defaultMinPeakDistanceFrames: Int = 6

    /// Decibel mapping for neural `vocalActivityProb = 1 - p_silence` when building
    /// `VocalAcousticProfile` and `LyricsGlobalOffsetEstimator.Envelope`.
    /// Maps `[0, 1]` linearly to `[-45 dB, 0 dB]` so `LyricsGlobalOffsetEstimator`'s 35%–65%
    /// soft ramp and `VocalAcousticProfile.activeRegion`'s `-18 dB` floor operate directly on
    /// calibrated vocal probability without distortion.
    public static let profileNoiseFloorDB: Float = -45.0
    public static let profileDynamicRangeDB: Float = 45.0

    /// Per-frame probabilities across an entire track after overlap-add stitching.
    public struct TrackPredictions: Equatable, Sendable {
        /// Frame step in seconds (0.01 s).
        public let frameDuration: TimeInterval
        /// Per-frame probability of a syllable onset (`class 1`), in `0...1`.
        public let onsetProbabilities: [Float]
        /// Per-frame probability of active singing (`1 - p_silence`), in `0...1`.
        public let vocalActivityProbabilities: [Float]
        /// Optional v2 per-frame syllable/phrase release probability (`class 3`), in `0...1`.
        public let releaseProbabilities: [Float]?
        /// Optional v2 row-major `[frameCount * 8]` cross-lingual articulatory-phoneme posteriors.
        public let phonemeProbabilities: [Float]?
        /// Optional v2 row-major `[voiceFrameCount * 18]` (40 ms hop) singer embedding + duet/backing roles.
        public let voiceFeatures: [Float]?

        public var frameCount: Int { onsetProbabilities.count }

        public init(
            frameDuration: TimeInterval = NeuralLyricAlignerFrontend.frameDuration,
            onsetProbabilities: [Float],
            vocalActivityProbabilities: [Float],
            releaseProbabilities: [Float]? = nil,
            phonemeProbabilities: [Float]? = nil,
            voiceFeatures: [Float]? = nil
        ) {
            self.frameDuration = frameDuration
            self.onsetProbabilities = onsetProbabilities
            self.vocalActivityProbabilities = vocalActivityProbabilities
            self.releaseProbabilities = releaseProbabilities
            self.phonemeProbabilities = phonemeProbabilities
            self.voiceFeatures = voiceFeatures
        }
    }

    /// One sliding window slice describing which sample range maps to which track frame index.
    public struct WindowSlice: Equatable, Sendable {
        public let startFrame: Int
        public let startSample: Int
        public let validFrames: Int
        public let isFirst: Bool
        public let isLast: Bool
    }

    // MARK: - Window Planning & Overlap-Add

    /// Plans 50%-overlapping 3.0 s windows covering all frames of a 16 kHz mono track.
    public static func planWindows(sampleCount: Int) -> (totalFrames: Int, windows: [WindowSlice]) {
        guard sampleCount > 0 else { return (0, []) }
        let totalFrames = (sampleCount + hopLength - 1) / hopLength
        guard totalFrames > 0 else { return (0, []) }

        var starts: [Int] = []
        var frame = 0
        while frame < totalFrames {
            starts.append(frame)
            if frame + framesPerWindow >= totalFrames {
                break
            }
            frame += windowHopFrames
        }

        let windows: [WindowSlice] = starts.enumerated().map { index, startFrame in
            let valid = min(framesPerWindow, totalFrames - startFrame)
            return WindowSlice(
                startFrame: startFrame,
                startSample: startFrame * hopLength,
                validFrames: valid,
                isFirst: index == 0,
                isLast: index == starts.count - 1
            )
        }
        return (totalFrames, windows)
    }

    /// Accumulates overlapping 3-class or 4-class frame probabilities plus optional v2 phoneme
    /// and voice-role heads into full-track curves using edge-tapered weights.
    public struct OverlapAccumulator: Sendable {
        public let totalFrames: Int
        public let totalVoiceFrames: Int
        private var onsetWeighted: [Float]
        private var vocalWeighted: [Float]
        private var releaseWeighted: [Float]
        private var hasRelease = false
        private var phonemeWeighted: [Float]
        private var hasPhonemes = false
        private var weightSum: [Float]
        private var voiceWeighted: [Float]
        private var voiceWeightSum: [Float]
        private var hasVoiceFeatures = false

        public init(totalFrames: Int) {
            let frames = max(0, totalFrames)
            let vFrames = (frames + 3) / 4
            self.totalFrames = frames
            self.totalVoiceFrames = vFrames
            self.onsetWeighted = [Float](repeating: 0, count: frames)
            self.vocalWeighted = [Float](repeating: 0, count: frames)
            self.releaseWeighted = []
            self.phonemeWeighted = []
            self.weightSum = [Float](repeating: 0, count: frames)
            self.voiceWeighted = []
            self.voiceWeightSum = []
        }

        /// Adds one window's `[framesPerWindow * 3]` row-major softmax probabilities `(p_silence, p_onset, p_vocal)`.
        public mutating func addWindow(slice: WindowSlice, frameProbs3: [Float]) {
            addWindow(slice: slice, frameProbs: frameProbs3, classCount: 3)
        }

        /// Adds one window's 3-class or 4-class frame probabilities and optional v2 phoneme/voice tensors.
        public mutating func addWindow(
            slice: WindowSlice,
            frameProbs: [Float],
            classCount: Int,
            phonemeProbs8: [Float]? = nil,
            voiceFeatures18: [Float]? = nil
        ) {
            guard slice.validFrames > 0, classCount >= 3, frameProbs.count >= slice.validFrames * classCount else { return }
            let ramp = Float(edgeRampFrames)
            let lastFrameIdx = framesPerWindow - 1
            if classCount >= 4 && releaseWeighted.isEmpty {
                releaseWeighted = [Float](repeating: 0, count: totalFrames)
                hasRelease = true
            }
            let phDim = LyricAcousticStructureInference.phonemeClassCount
            if let phonemeProbs8, phonemeProbs8.count >= slice.validFrames * phDim {
                if phonemeWeighted.isEmpty {
                    phonemeWeighted = [Float](repeating: 0, count: totalFrames * phDim)
                    hasPhonemes = true
                }
            }

            for local in 0..<slice.validFrames {
                let globalFrame = slice.startFrame + local
                guard globalFrame < totalFrames else { break }

                var weight: Float = 1.0
                if !slice.isFirst && local < edgeRampFrames {
                    weight = min(weight, 0.1 + 0.9 * (Float(local) / ramp))
                }
                if !slice.isLast && local >= framesPerWindow - edgeRampFrames {
                    let distFromEnd = lastFrameIdx - local
                    weight = min(weight, 0.1 + 0.9 * (Float(distFromEnd) / ramp))
                }

                let base = local * classCount
                let pSilence = min(1.0, max(0.0, frameProbs[base]))
                let pOnset = min(1.0, max(0.0, frameProbs[base + 1]))
                let pVocalActivity = min(1.0, max(0.0, 1.0 - pSilence))

                onsetWeighted[globalFrame] += pOnset * weight
                vocalWeighted[globalFrame] += pVocalActivity * weight
                if classCount >= 4 {
                    let pRel = min(1.0, max(0.0, frameProbs[base + 3]))
                    releaseWeighted[globalFrame] += pRel * weight
                }
                if hasPhonemes, let phonemeProbs8, phonemeProbs8.count >= (local + 1) * phDim {
                    let srcBase = local * phDim
                    let dstBase = globalFrame * phDim
                    for c in 0..<phDim {
                        phonemeWeighted[dstBase + c] += min(1.0, max(0.0, phonemeProbs8[srcBase + c])) * weight
                    }
                }
                weightSum[globalFrame] += weight
            }

            let vfDim = LyricAcousticStructureInference.voiceFeatureDim
            let validVf = (slice.validFrames + 3) / 4
            if let voiceFeatures18, validVf > 0, voiceFeatures18.count >= validVf * vfDim {
                if voiceWeighted.isEmpty {
                    voiceWeighted = [Float](repeating: 0, count: totalVoiceFrames * vfDim)
                    voiceWeightSum = [Float](repeating: 0, count: totalVoiceFrames)
                    hasVoiceFeatures = true
                }
                let startVf = slice.startFrame / 4
                let edgeVf = max(1, edgeRampFrames / 4)
                let maxVf = framesPerWindow / 4
                for lv in 0..<validVf {
                    let gv = startVf + lv
                    guard gv < totalVoiceFrames else { break }
                    var vw: Float = 1.0
                    if !slice.isFirst && lv < edgeVf {
                        vw = min(vw, 0.1 + 0.9 * (Float(lv) / Float(edgeVf)))
                    }
                    if !slice.isLast && lv >= maxVf - edgeVf {
                        vw = min(vw, 0.1 + 0.9 * (Float((maxVf - 1) - lv) / Float(edgeVf)))
                    }
                    let sb = lv * vfDim
                    let db = gv * vfDim
                    for d in 0..<vfDim {
                        voiceWeighted[db + d] += voiceFeatures18[sb + d] * vw
                    }
                    voiceWeightSum[gv] += vw
                }
            }
        }

        public func finalize() -> TrackPredictions {
            var onsets = [Float](repeating: 0, count: totalFrames)
            var vocal = [Float](repeating: 0, count: totalFrames)
            var release: [Float]? = hasRelease ? [Float](repeating: 0, count: totalFrames) : nil
            let phDim = LyricAcousticStructureInference.phonemeClassCount
            var phonemes: [Float]? = hasPhonemes ? [Float](repeating: 0, count: totalFrames * phDim) : nil

            for i in 0..<totalFrames {
                let w = weightSum[i]
                if w > 0 {
                    onsets[i] = onsetWeighted[i] / w
                    vocal[i] = vocalWeighted[i] / w
                    if hasRelease { release![i] = releaseWeighted[i] / w }
                    if hasPhonemes {
                        let b = i * phDim
                        for c in 0..<phDim { phonemes![b + c] = phonemeWeighted[b + c] / w }
                    }
                }
            }

            let vfDim = LyricAcousticStructureInference.voiceFeatureDim
            let spkDim = LyricAcousticStructureInference.speakerEmbeddingDim
            var voiceOut: [Float]? = hasVoiceFeatures ? [Float](repeating: 0, count: totalVoiceFrames * vfDim) : nil
            if hasVoiceFeatures {
                for gv in 0..<totalVoiceFrames {
                    let vw = voiceWeightSum[gv]
                    guard vw > 0 else { continue }
                    let b = gv * vfDim
                    var norm2: Float = 0
                    for d in 0..<spkDim {
                        let v = voiceWeighted[b + d] / vw
                        voiceOut![b + d] = v
                        norm2 += v * v
                    }
                    if norm2 > 1e-8 {
                        let inv = 1.0 / sqrt(norm2)
                        for d in 0..<spkDim { voiceOut![b + d] *= inv }
                    }
                    for d in spkDim..<vfDim {
                        voiceOut![b + d] = min(1.0, max(0.0, voiceWeighted[b + d] / vw))
                    }
                }
            }

            return TrackPredictions(
                frameDuration: NeuralLyricAlignerFrontend.frameDuration,
                onsetProbabilities: onsets,
                vocalActivityProbabilities: vocal,
                releaseProbabilities: release,
                phonemeProbabilities: phonemes,
                voiceFeatures: voiceOut
            )
        }
    }

    // MARK: - Log-Mel Feature Extraction (Matches Training Frontend)

    /// Reusable buffers for zero-allocation-per-window Log-Mel computation across a full song.
    public final class FeatureExtractor {
        private let halfFFT = nFFT / 2
        private let bins = nFFT / 2 + 1
        private var padded: [Float]
        private var windowed: [Float]
        private var powerSpec: [Float]
        private var melFlat: [Float]
        private var sortedScratch: [Float]
        #if canImport(Accelerate)
        private let fftSetup: FFTSetup?
        private let log2N: vDSP_Length
        private var splitReal: [Float]
        private var splitImag: [Float]
        #else
        private let fallbackFFT = KaraokeComplexFFT(size: nFFT)
        private var fftReal: [Float]
        private var fftImag: [Float]
        #endif

        public init() {
            let paddedCount = windowSampleCount + nFFT
            self.padded = [Float](repeating: 0, count: paddedCount)
            self.windowed = [Float](repeating: 0, count: nFFT)
            self.powerSpec = [Float](repeating: 0, count: nFFT / 2 + 1)
            self.melFlat = [Float](repeating: 0, count: melBins * framesPerWindow)
            self.sortedScratch = [Float](repeating: 0, count: melBins * framesPerWindow)
            #if canImport(Accelerate)
            let log2n = vDSP_Length(round(log2(Double(nFFT))))
            self.log2N = log2n
            self.fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
            self.splitReal = [Float](repeating: 0, count: nFFT / 2)
            self.splitImag = [Float](repeating: 0, count: nFFT / 2)
            #else
            self.fftReal = [Float](repeating: 0, count: nFFT)
            self.fftImag = [Float](repeating: 0, count: nFFT)
            #endif
        }

        deinit {
            #if canImport(Accelerate)
            if let fftSetup {
                vDSP_destroy_fftsetup(fftSetup)
            }
            #endif
        }

        /// Computes normalized `[melBins, framesPerWindow]` (`[64, 300]` row-major) Log-Mel features
        /// for `samples[startSample ..< min(samples.count, startSample + windowSampleCount)]`
        /// and writes `64 * 300` floats into `destination`.
        public func extractWindow(
            from samples: [Float],
            startSample: Int,
            into destination: UnsafeMutablePointer<Float>
        ) {
            let need = windowSampleCount
            let half = halfFFT
            let available = max(0, min(need, samples.count - startSample))

            // 1. Copy window PCM into center of `padded[half ..< half + need]`, right-zero-padded,
            //    sanitizing any non-finite samples so malformed audio packets never poison FFT/sort.
            if available > 0 {
                for i in 0..<available {
                    let s = samples[startSample + i]
                    padded[half + i] = s.isFinite ? s : 0
                }
            }
            if available < need {
                padded.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.advanced(by: half + available)
                        .initialize(repeating: 0, count: need - available)
                }
            }

            // 2. Center reflect padding (matching `np.pad(pcm, (512, 512), mode='reflect')`).
            for i in 0..<half {
                padded[i] = padded[half + (half - i)]
            }
            let rightBase = half + need
            let lastCenter = rightBase - 1
            for j in 0..<half {
                padded[rightBase + j] = padded[lastCenter - 1 - j]
            }

            // 3. Per-frame symmetric Hann STFT power spectrum + sparse Mel filterbank projection.
            let window = NeuralLyricAlignerFrontend.symmetricHannWindow
            let filterBank = NeuralLyricAlignerFrontend.melFilterBank

            for frame in 0..<framesPerWindow {
                let offset = frame * hopLength
                computePowerSpectrum(frameOffset: offset, window: window)

                for m in 0..<melBins {
                    let filter = filterBank[m]
                    var energy: Float = 0
                    #if canImport(Accelerate)
                    if !filter.weights.isEmpty {
                        powerSpec.withUnsafeBufferPointer { specBuf in
                            filter.weights.withUnsafeBufferPointer { wBuf in
                                vDSP_dotpr(
                                    specBuf.baseAddress!.advanced(by: filter.startBin), 1,
                                    wBuf.baseAddress!, 1,
                                    &energy,
                                    vDSP_Length(filter.weights.count)
                                )
                            }
                        }
                    }
                    #else
                    for k in 0..<filter.weights.count {
                        energy += powerSpec[filter.startBin + k] * filter.weights[k]
                    }
                    #endif
                    melFlat[m * framesPerWindow + frame] = logf(energy + 1e-5)
                }
            }

            // 4. Silence-safe 98th-percentile peak-referenced normalization matching training.
            let totalElements = melBins * framesPerWindow
            sortedScratch.withUnsafeMutableBufferPointer { dst in
                melFlat.withUnsafeBufferPointer { src in
                    dst.baseAddress!.update(from: src.baseAddress!, count: totalElements)
                }
            }
            #if canImport(Accelerate)
            vDSP_vsort(&sortedScratch, vDSP_Length(totalElements), 1)
            #else
            sortedScratch.sort()
            #endif
            let pctPos = 0.98 * Double(totalElements - 1)
            let loIdx = Int(floor(pctPos))
            let hiIdx = min(totalElements - 1, Int(ceil(pctPos)))
            let frac = Float(pctPos - Double(loIdx))
            let p98 = sortedScratch[loIdx] + frac * (sortedScratch[hiIdx] - sortedScratch[loIdx])
            let ref = max(p98, -4.0)

            let scale: Float = 0.25
            for i in 0..<totalElements {
                let v = (melFlat[i] - ref) * scale + 1.0
                destination[i] = min(2.0, max(-2.5, v))
            }
        }

        /// Convenience overload returning a freshly allocated `[Float]` of length `64 * 300`.
        public func extractWindow(from samples: [Float], startSample: Int = 0) -> [Float] {
            var output = [Float](repeating: 0, count: melBins * framesPerWindow)
            output.withUnsafeMutableBufferPointer { buf in
                extractWindow(from: samples, startSample: startSample, into: buf.baseAddress!)
            }
            return output
        }

        private func computePowerSpectrum(frameOffset: Int, window: [Float]) {
            #if canImport(Accelerate)
            if let fftSetup {
                padded.withUnsafeBufferPointer { padBuf in
                    window.withUnsafeBufferPointer { winBuf in
                        vDSP_vmul(
                            padBuf.baseAddress!.advanced(by: frameOffset), 1,
                            winBuf.baseAddress!, 1,
                            &windowed, 1,
                            vDSP_Length(nFFT)
                        )
                    }
                }
                splitReal.withUnsafeMutableBufferPointer { realBuf in
                    splitImag.withUnsafeMutableBufferPointer { imagBuf in
                        var split = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                        windowed.withUnsafeBytes { raw in
                            let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfFFT))
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2N, FFTDirection(FFT_FORWARD))

                        // vDSP_fft_zrip scales real-to-complex output by 2.0 (power by 4.0)
                        // and packs DC in realp[0], Nyquist in imagp[0].
                        let r0 = realBuf[0]
                        let nyq = imagBuf[0]
                        powerSpec[0] = r0 * r0 * 0.25
                        powerSpec[halfFFT] = nyq * nyq * 0.25

                        if halfFFT > 1 {
                            var subSplit = DSPSplitComplex(
                                realp: realBuf.baseAddress!.advanced(by: 1),
                                imagp: imagBuf.baseAddress!.advanced(by: 1)
                            )
                            powerSpec.withUnsafeMutableBufferPointer { pBuf in
                                vDSP_zvmags(&subSplit, 1, pBuf.baseAddress!.advanced(by: 1), 1, vDSP_Length(halfFFT - 1))
                                var quarter: Float = 0.25
                                vDSP_vsmul(
                                    pBuf.baseAddress!.advanced(by: 1), 1,
                                    &quarter,
                                    pBuf.baseAddress!.advanced(by: 1), 1,
                                    vDSP_Length(halfFFT - 1)
                                )
                            }
                        }
                    }
                }
                return
            }
            #endif
            #if !canImport(Accelerate)
            for i in 0..<nFFT {
                fftReal[i] = padded[frameOffset + i] * window[i]
                fftImag[i] = 0
            }
            fftReal.withUnsafeMutableBufferPointer { r in
                fftImag.withUnsafeMutableBufferPointer { m in
                    fallbackFFT.forward(real: r.baseAddress!, imag: m.baseAddress!)
                }
            }
            for k in 0..<bins {
                let re = fftReal[k]
                let im = fftImag[k]
                powerSpec[k] = re * re + im * im
            }
            #endif
        }
    }

    // MARK: - Onset Peak Picking & PrimuseKit Adapters

    /// Picks 0 ms-centered singing syllable onsets from a track's onset probability curve.
    public static func pickOnsets(
        onsetProbabilities: [Float],
        frameDuration: TimeInterval = frameDuration,
        threshold: Float = defaultOnsetThreshold,
        minDistanceFrames: Int = defaultMinPeakDistanceFrames
    ) -> [SingingOnset] {
        let count = onsetProbabilities.count
        guard count >= 3 else { return [] }

        // 3-tap `[0.25, 0.5, 0.25]` smoothing (`mode='same'`).
        var smoothed = [Float](repeating: 0, count: count)
        smoothed[0] = 0.5 * onsetProbabilities[0] + 0.25 * onsetProbabilities[1]
        for i in 1..<(count - 1) {
            smoothed[i] = 0.25 * onsetProbabilities[i - 1]
                + 0.5 * onsetProbabilities[i]
                + 0.25 * onsetProbabilities[i + 1]
        }
        smoothed[count - 1] = 0.25 * onsetProbabilities[count - 2] + 0.5 * onsetProbabilities[count - 1]

        var peakFrames: [Int] = []
        peakFrames.reserveCapacity(count / 16)
        for t in 1..<(count - 1) {
            let v = smoothed[t]
            guard v >= threshold, v >= smoothed[t - 1], v >= smoothed[t + 1] else { continue }
            if let last = peakFrames.last, t - last < minDistanceFrames {
                if v > smoothed[last] {
                    peakFrames[peakFrames.count - 1] = t
                }
            } else {
                peakFrames.append(t)
            }
        }

        return peakFrames.map { frame in
            let strength = min(1.0, max(0.0, Double(smoothed[frame])))
            return SingingOnset(
                time: Double(frame) * frameDuration,
                strength: strength,
                fluxStrength: strength,
                pitchStrength: 0,
                timbreStrength: strength
            )
        }
    }

    /// Converts neural track predictions into a drop-in `VocalAcousticProfile` with exact 0 ms
    /// centered frame timing (`fftSize = 0`) for `AudioWordTimingAligner` and `CTCForcedAligner`.
    public static func makeVocalProfile(
        from predictions: TrackPredictions,
        onsetThreshold: Float = defaultOnsetThreshold,
        minPeakDistanceFrames: Int = defaultMinPeakDistanceFrames
    ) -> VocalAcousticProfile {
        let adaptive = onsetThreshold == defaultOnsetThreshold && predictions.frameDuration == frameDuration
        let onsets = pickOnsets(
            onsetProbabilities: predictions.onsetProbabilities,
            frameDuration: predictions.frameDuration,
            threshold: adaptive ? 0.16 : onsetThreshold,
            minDistanceFrames: minPeakDistanceFrames
        ).filter { peak in
            guard adaptive, peak.strength < Double(onsetThreshold) else { return true }
            // 轻声句的起音峰也会跟着变弱。局部确实有人声、且附近没有强峰时才补回。
            let f = Int((peak.time / frameDuration).rounded())
            let activity = predictions.vocalActivityProbabilities
            guard f >= 6, f + 8 < activity.count, f + 8 < predictions.frameCount else { return false }
            let vocal = activity[f...(f + 8)].reduce(0, +) / 9
            guard (0.24...0.68).contains(vocal),
                  predictions.onsetProbabilities[(f - 6)...(f + 8)].max() ?? 1 < 0.50 else { return false }
            // 从静音升到强唱时，模型会在同一字前面多报一个很弱的峰。
            if activity[(f - 6)..<f].reduce(0, +) / 6 < 0.20,
               predictions.onsetProbabilities[(f + 8)...min(f + 20, predictions.frameCount - 1)].contains(where: { $0 > 0.65 }) {
                return false
            }
            return !predictions.isBackingVocal(at: f)
        }
        let energyDB = predictions.vocalActivityProbabilities.map { prob -> Float in
            let clamped = min(1.0, max(0.0, prob))
            return profileNoiseFloorDB + profileDynamicRangeDB * clamped
        }
        return VocalAcousticProfile(
            sampleRate: sampleRate,
            hopSize: hopLength,
            fftSize: 0,
            frameDuration: predictions.frameDuration,
            voiceEnergyDB: energyDB,
            noiseFloorDB: profileNoiseFloorDB,
            onsets: onsets
        )
    }

    /// Converts neural track predictions into a `LyricsGlobalOffsetEstimator.Envelope`
    /// for whole-song LRC auto-offset alignment.
    public static func makeOffsetEnvelope(
        from predictions: TrackPredictions
    ) -> LyricsGlobalOffsetEstimator.Envelope {
        let energyDB = predictions.vocalActivityProbabilities.map { prob -> Float in
            let clamped = min(1.0, max(0.0, prob))
            return profileNoiseFloorDB + profileDynamicRangeDB * clamped
        }
        return LyricsGlobalOffsetEstimator.Envelope(
            energyDB: energyDB,
            frameDuration: predictions.frameDuration,
            noiseFloorDB: profileNoiseFloorDB,
            firstFrameTime: 0
        )
    }

    /// Aligns lyric lines against a full or streaming-prefix `VocalAcousticProfile`.
    /// When `isTruncatedPrefix` is true, only lines whose start falls safely inside
    /// `coveredDuration` receive acoustic alignment; unbuffered future lines are omitted so
    /// presentation falls back cleanly to `ProsodySweepAligner` until more audio arrives.
    public static func alignBufferedLines(
        lines: [LyricLine],
        profile: VocalAcousticProfile,
        predictions: TrackPredictions? = nil,
        tier: WordTimingTier = .audioDSP,
        coveredDuration: TimeInterval? = nil,
        isTruncatedPrefix: Bool = false,
        infersVoices: Bool = true
    ) -> WordLyricsTimingOverlay {
        let duration = Double(profile.frameCount) * profile.frameDuration
        let safeLimit = isTruncatedPrefix ? max(0, min(duration, coveredDuration ?? duration) - 0.12) : .infinity
        var overlay = WordLyricsTimingOverlay(
            tier: tier, lyricsFingerprint: WordLyricsTimingOverlay.fingerprint(for: lines),
            syllablesByLineID: [:], isPartial: isTruncatedPrefix
        )
        if let predictions, profile.fftSize == 0 {
            overlay.startTimeByLineID = calibratedStarts(
                lines: lines, profile: profile, predictions: predictions, safeLimit: safeLimit
            )
        }
        let windows = overlay.alignmentWindows(in: lines)
        var coveredWindows: [KaraokeLineWindow] = []
        for var window in windows {
            let line = lines[window.lineIndex]
            guard !line.containsWordLevelContent, window.start + 0.30 <= safeLimit else { continue }
            if window.end > safeLimit {
                window.end = safeLimit
                window.hasExplicitEnd = false
            }
            if let timed = AudioWordTimingAligner.alignLine(line, window: window, profile: profile)?.syllables {
                overlay.syllablesByLineID[line.id] = timed
                coveredWindows.append(window)
            } else {
                overlay.startTimeByLineID[line.id] = nil
            }
        }
        return LyricAcousticStructureInference.enrich(
            overlay: overlay,
            lines: lines,
            windows: coveredWindows,
            profile: profile,
            predictions: predictions,
            infersVoices: infersVoices
        )
    }

    /// 行首优先用停顿后的明确起音。连唱没有停顿时，只采信同句重复演唱的节奏证据。
    private static func calibratedStarts(
        lines: [LyricLine], profile: VocalAcousticProfile, predictions: TrackPredictions, safeLimit: TimeInterval
    ) -> [String: TimeInterval] {
        let activity = predictions.vocalActivityProbabilities
        guard activity.count == predictions.frameCount, activity.count == profile.frameCount,
              profile.frameDuration == frameDuration, predictions.frameDuration == frameDuration,
              !profile.onsets.isEmpty else { return [:] }
        var starts: [String: TimeInterval] = [:]
        var repeats: [String: [Phrase]] = [:]
        var firstCandidate = 0
        for (index, line) in lines.enumerated() {
            let label = line.timestamp
            guard line.isSynchronized, label.isFinite, label >= 0, label + 0.30 <= safeLimit,
                  line.endTime == nil, !line.containsWordLevelContent, !line.isBackingVocal,
                  line.background?.isEmpty != false, !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let previous = index > 0 ? lines[index - 1] : nil
            let next = index + 1 < lines.count ? lines[index + 1] : nil
            let before = previous.map { label - $0.timestamp } ?? .infinity
            let after = next.map { $0.timestamp - label } ?? .infinity
            guard min(before, after) > 0.30 else { continue }
            let lo = max(label - min(1.20, (before - 0.30) / 2), previous?.endTime ?? 0)
            let hi = min(label + min(1.20, (after - 0.30) / 2), safeLimit - 0.30)
            while firstCandidate < profile.onsets.count && profile.onsets[firstCandidate].time < label - 1.20 {
                firstCandidate += 1
            }
            let nearby = profile.onsets[firstCandidate...].prefix { $0.time <= hi }
            // 若原标签本身有起音，前一个音节的停顿不足以推翻它。
            let anchored = nearby.contains { abs($0.time - label) <= 0.12 && $0.strength >= 0.40 }
            var confirmed = anchored
            for onset in nearby {
                guard onset.time >= lo, onset.strength >= 0.36 else { continue }
                let f = profile.frameIndex(for: onset.time)
                // 标签有时落在第二、三个字上。只有更早的起音前有整段静音，才允许改用它。
                if anchored {
                    guard onset.time < label - 0.45, f >= 45,
                          activity[(f - 45)..<(f - 5)].reduce(0, +) / 40 < 0.10 else { continue }
                }
                guard f >= 23, f + 16 < activity.count, !predictions.isBackingVocal(at: f),
                      activity[(f - 23)..<(f - 5)].reduce(0, +) / 18 < 0.24,
                      activity[(f + 1)...(f + 16)].reduce(0, +) / 16 >= 0.54 else { continue }
                // 标签和候选之间不能另有一段人声（后移）或另一处长停顿（前移）。
                let t = profile.frameIndex(for: label)
                if t < f - 5, activity[t..<(f - 5)].contains(where: { $0 >= 0.55 }) { continue }
                if t > f + 16, activity[(f + 8)...t].filter({ $0 < 0.22 }).count >= 12 { continue }
                confirmed = true
                if abs(onset.time - label) >= 0.30 { starts[line.id] = onset.time }
                break
            }
            if after >= 1.8, line.text.count >= 5, line.voice == .primary {
                let end = min(safeLimit, label + min(after - 0.08, 4.5))
                let peaks = profile.onsets[firstCandidate...].prefix { $0.time < end }.filter {
                    $0.time >= lo && $0.strength >= 0.40 && !predictions.isBackingVocal(at: profile.frameIndex(for: $0.time))
                }
                if peaks.count >= 5 {
                    repeats[line.text, default: []].append(Phrase(
                        id: line.id, label: label, latest: hi, peaks: peaks, confirmed: confirmed
                    ))
                }
            }
        }
        for phrases in repeats.values where phrases.count > 1 {
            let templates = Array(phrases.lazy.compactMap(\.rhythm).prefix(3))
            for phrase in phrases where !phrase.confirmed {
                if let match = phrase.matchingStart(templates) { starts[phrase.id] = match }
            }
        }
        return starts
    }

    private struct Phrase {
        let id: String
        let label: TimeInterval
        let latest: TimeInterval
        let peaks: [SingingOnset]
        let confirmed: Bool

        /// 用标签附近的强起音作参照。只比较后续的相对间隔，不复制另一遍的绝对时间。
        var rhythm: [TimeInterval]? {
            guard let entry = peaks.first(where: { abs($0.time - label) <= 0.10 && $0.strength >= 0.65 }) else { return nil }
            var offsets: [TimeInterval] = []
            for peak in peaks where peak.strength >= 0.60 {
                let delta = peak.time - entry.time
                if delta >= (offsets.last ?? 0) + 0.17, delta <= 3.5 { offsets.append(delta) }
            }
            return offsets.count >= 4 ? offsets : nil
        }

        func matchingStart(_ templates: some Sequence<[TimeInterval]>) -> TimeInterval? {
            var candidates = Set<TimeInterval>()
            for offsets in templates {
                for entry in peaks where entry.time <= min(latest, label) {
                    var cursor = peaks.startIndex
                    var hits = 0
                    for delta in offsets {
                        let expected = entry.time + delta
                        while cursor < peaks.count && peaks[cursor].time < expected - 0.14 { cursor += 1 }
                        if cursor < peaks.count, peaks[cursor].time <= expected + 0.14 {
                            hits += 1
                            cursor += 1
                        }
                    }
                    if hits >= 4, hits * 5 >= offsets.count * 4 { candidates.insert(entry.time) }
                    if candidates.count > 1 { return nil }
                }
            }
            guard let start = candidates.first, abs(start - label) >= 0.30 else { return nil }
            return start
        }
    }

    // MARK: - Cached Static Filterbank & Window

    struct SparseMelFilter: Sendable {
        let startBin: Int
        let weights: [Float]
    }

    /// Symmetric Hann window matching `np.hanning(1024)` (denominator `N - 1`).
    static let symmetricHannWindow: [Float] = {
        let denom = Double(nFFT - 1)
        return (0..<nFFT).map { i in
            Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / denom))
        }
    }()

    /// Sparse triangular HTK Mel filterbank matching `mel_filterbank(16000, 1024, 64, 40.0, 7600.0)`.
    static let melFilterBank: [SparseMelFilter] = {
        func hzToMel(_ hz: Double) -> Double { 2595.0 * log10(1.0 + hz / 700.0) }
        func melToHz(_ m: Double) -> Double { 700.0 * (pow(10.0, m / 2595.0) - 1.0) }

        let bins = nFFT / 2 + 1
        let nyquist = sampleRate * 0.5
        let freqs = (0..<bins).map { nyquist * Double($0) / Double(bins - 1) }

        let loMel = hzToMel(fMinHz)
        let hiMel = hzToMel(min(fMaxHz, nyquist))
        let hzPoints = (0...(melBins + 1)).map { i in
            melToHz(loMel + (hiMel - loMel) * Double(i) / Double(melBins + 1))
        }

        var filters: [SparseMelFilter] = []
        filters.reserveCapacity(melBins)
        for m in 0..<melBins {
            let left = hzPoints[m]
            let center = hzPoints[m + 1]
            let right = hzPoints[m + 2]
            let upDenom = max(1e-6, center - left)
            let downDenom = max(1e-6, right - center)

            var firstBin: Int?
            var lastBin: Int = -1
            var rawWeights = [Float](repeating: 0, count: bins)
            for k in 0..<bins {
                let f = freqs[k]
                let up = (f - left) / upDenom
                let down = (right - f) / downDenom
                let w = max(0.0, min(up, down))
                if w > 0 {
                    if firstBin == nil { firstBin = k }
                    lastBin = k
                    rawWeights[k] = Float(w)
                }
            }
            if let start = firstBin, lastBin >= start {
                filters.append(SparseMelFilter(startBin: start, weights: Array(rawWeights[start...lastBin])))
            } else {
                filters.append(SparseMelFilter(startBin: 0, weights: []))
            }
        }
        return filters
    }()
}

extension NeuralLyricAlignerFrontend.TrackPredictions {
    func isBackingVocal(at frame: Int) -> Bool {
        guard let voiceFeatures else { return false }
        let dim = LyricAcousticStructureInference.voiceFeatureDim
        let offset = frame / 4 * dim + dim - 1
        guard offset >= dim, offset + dim < voiceFeatures.count else { return false }
        return voiceFeatures[offset] >= 0.55 && max(voiceFeatures[offset - dim], voiceFeatures[offset + dim]) >= 0.45
    }
}
