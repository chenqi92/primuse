import Foundation
import Testing
@testable import PrimuseKit

@Suite("Music Haptics Mel Frontend & HPSS")
struct MusicHapticsMelFrontendTests {
    private let sampleRate = 48_000.0

    @Test("48-bin Mel filterbank spans 28–7600 Hz cleanly with unit-normalized bands")
    func melFilterbankInvariants() {
        let fb48 = MusicHapticsMelFilterbank(sampleRate: 48_000, fftSize: 2048)
        let fb16 = MusicHapticsMelFilterbank(sampleRate: 16_000, fftSize: 1024)

        #expect(fb48.bands.count == MusicHapticsMelSpec.melBins)
        #expect(fb16.bands.count == MusicHapticsMelSpec.melBins)
        #expect(fb48.bands.first!.centerHz >= 28.0 && fb48.bands.first!.centerHz <= 90.0)
        #expect(fb48.bands.last!.centerHz >= 6_500.0 && fb48.bands.last!.centerHz <= 7_600.0)

        for band in fb48.bands {
            let sum = band.weights.reduce(0, +)
            #expect(abs(sum - 1.0) < 0.01)
        }
        // Center frequencies match closely across 16 kHz training and 48 kHz live audio.
        for idx in 0..<MusicHapticsMelSpec.melBins {
            #expect(abs(fb48.bands[idx].centerHz - fb16.bands[idx].centerHz) < 25.0)
        }
    }

    @Test("Causal Mel window ring maintains chronological order across wraparound")
    func causalMelRingWraparound() {
        let bins = 48
        let frames = 128
        let ring = MusicHapticsMelWindowRing(melBins: bins, windowFrames: frames)

        // Feed 160 hops with monotonically increasing power so wraparound occurs cleanly.
        var power = Array(repeating: Float(0.01), count: bins)
        for step in 0..<160 {
            let val = Float(step + 1) * 0.002
            for b in 0..<bins { power[b] = val }
            ring.append(melPower: power, dt: 0.01)
        }
        #expect(ring.filledFrameCount == frames)

        var exported = Array(repeating: Float(0), count: bins * frames)
        exported.withUnsafeMutableBufferPointer { buf in
            ring.exportChronologicalWindow(into: buf.baseAddress!)
        }
        #expect(exported.allSatisfy { $0.isFinite && $0 >= -2.5 && $0 <= 2.0 })
        // Latest frame (col 127) must be brighter than earliest retained frame (col 0) in bin 0.
        #expect(exported[frames - 1] >= exported[0])
    }

    @Test("HPSS separates steady harmonic tone from broadband percussive burst")
    func hpssSeparation() {
        let hpss = MusicHapticsHPSS(maxBins: 512, timeWindowFrames: 9)
        let binWidth = sampleRate / 2048.0 // ~23.4375 Hz
        var spectrum = Array(repeating: Float(0), count: 512)

        // Feed 9 frames of pure steady 117 Hz harmonic tone (bin 5).
        for _ in 0..<9 {
            for i in spectrum.indices { spectrum[i] = 0 }
            spectrum[5] = 0.45
            _ = hpss.process(magnitudes: spectrum, binWidth: binWidth)
        }
        let steadyFeatures = hpss.process(magnitudes: spectrum, binWidth: binWidth)
        #expect(steadyFeatures.percussiveRatio < 0.20)
        #expect(steadyFeatures.harmonicBassEnergy > 0.05)

        // Inject broadband percussive kick + snare burst on top of the steady tone.
        for b in 2...6 { spectrum[b] += 0.35 }
        for b in 25...90 { spectrum[b] += 0.18 }
        let hitFeatures = hpss.process(magnitudes: spectrum, binWidth: binWidth)
        #expect(hitFeatures.percussiveRatio > steadyFeatures.percussiveRatio + 0.25)
        #expect(hitFeatures.subKickFlux > 0.02)
        #expect(hitFeatures.snareSnapFlux > 0.01)
    }

    @Test("Genre classifier maps Chinese and English tags into acoustic priors")
    func genreTagClassification() {
        #expect(MusicHapticsGenreHint.classify(genreTag: "古典; 交响乐") == .classicalOrchestral)
        #expect(MusicHapticsGenreHint.classify(genreTag: "Classical / Piano") == .classicalOrchestral)
        #expect(MusicHapticsGenreHint.classify(genreTag: "Electronic; Future Bass") == .electronicDance)
        #expect(MusicHapticsGenreHint.classify(genreTag: "华语流行; Pop") == .pop)
        #expect(MusicHapticsGenreHint.classify(genreTag: "Rock; Metal") == .rockHipHop)
        #expect(MusicHapticsGenreHint.classify(genreTag: "民谣; 抒情") == .balladAcoustic)
        #expect(MusicHapticsGenreHint.classify(genreTag: nil) == .unknown)
    }
}
