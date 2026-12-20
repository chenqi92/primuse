import CoreML
import Foundation
import Testing
@testable import PrimuseKit

@Suite("Karaoke Harmony Mask Separator STFT & CoreML Runner")
struct KaraokeHarmonyMaskSeparatorTests {
    @Test("WOLA STFT/iSTFT unity mask reconstructs multi-patch stereo audio above 50 dB SNR")
    func unityMaskReconstructionSNR() throws {
        let separator = try KaraokeHarmonyMaskSeparator()
        let sampleCount = 96_000 // > 1.51s (spans multiple 66,560-sample STFT patches)
        let sr = KaraokeHarmonyMaskSeparator.sampleRate
        var left = [Float](repeating: 0, count: sampleCount)
        var right = [Float](repeating: 0, count: sampleCount)

        for i in 0..<sampleCount {
            let t = Double(i) / sr
            left[i] = Float(0.45 * sin(2.0 * .pi * 330.0 * t) + 0.25 * cos(2.0 * .pi * 990.0 * t))
            right[i] = Float(0.40 * sin(2.0 * .pi * 550.0 * t) + 0.30 * sin(2.0 * .pi * 1320.0 * t))
        }

        let elemCount = 4 * KaraokeHarmonyMaskSeparator.modelBins * KaraokeHarmonyMaskSeparator.framesPerPatch
        let ones = [Float](repeating: 1.0, count: elemCount)
        let out = try separator.separateWithMaskProvider(left: left, right: right) { _ in ones }

        var sigPower: Double = 0
        var errPower: Double = 0
        var leadPower: Double = 0
        for i in 0..<sampleCount {
            let dl = Double(out.harmonyAccompaniment.left[i] - left[i])
            let dr = Double(out.harmonyAccompaniment.right[i] - right[i])
            sigPower += Double(left[i] * left[i] + right[i] * right[i])
            errPower += dl * dl + dr * dr
            leadPower += Double(out.leadVocal.left[i] * out.leadVocal.left[i] + out.leadVocal.right[i] * out.leadVocal.right[i])
        }
        let snrDB = 10.0 * log10(sigPower / max(1e-18, errPower))
        #expect(snrDB > 50.0)
        #expect(leadPower < 1e-6)
    }

    @Test("Frequency-selective mask suppresses lead band while preserving upper backing-harmony band")
    func frequencySelectiveLeadSuppressionPreservesHarmony() throws {
        let separator = try KaraokeHarmonyMaskSeparator()
        let sampleCount = 72_000
        let sr = KaraokeHarmonyMaskSeparator.sampleRate
        var leadOnly = [Float](repeating: 0, count: sampleCount)
        var harmonyOnly = [Float](repeating: 0, count: sampleCount)
        var mixL = [Float](repeating: 0, count: sampleCount)
        var mixR = [Float](repeating: 0, count: sampleCount)

        // Lead vocal fundamental @ 344.5 Hz (bin ~8); backing harmony shimmer @ 2,756 Hz (bin ~64).
        for i in 0..<sampleCount {
            let t = Double(i) / sr
            let l = Float(0.55 * sin(2.0 * .pi * 344.53125 * t))
            let h = Float(0.35 * sin(2.0 * .pi * 2756.25 * t))
            leadOnly[i] = l
            harmonyOnly[i] = h
            mixL[i] = l + h
            mixR[i] = l + h * 0.9
        }

        let bins = KaraokeHarmonyMaskSeparator.modelBins
        let frames = KaraokeHarmonyMaskSeparator.framesPerPatch
        var mask = [Float](repeating: 1.0, count: 4 * bins * frames)
        // Zero out bins 0..<24 (suppressing 344.5 Hz lead) while keeping bins 24..<512 at 1.0.
        for c in 0..<4 {
            for b in 0..<24 {
                let row = (c * bins + b) * frames
                for f in 0..<frames {
                    mask[row + f] = 0.0
                }
            }
        }

        let out = try separator.separateWithMaskProvider(left: mixL, right: mixR) { _ in mask }

        var harmonyErr: Double = 0
        var harmonyEnergy: Double = 0
        var isolatedLeadErr: Double = 0
        // Evaluate interior region away from boundary transients.
        for i in 4096..<(sampleCount - 4096) {
            let dh = Double(out.harmonyAccompaniment.left[i] - harmonyOnly[i])
            let dl = Double(out.leadVocal.left[i] - leadOnly[i])
            harmonyErr += dh * dh
            harmonyEnergy += Double(harmonyOnly[i] * harmonyOnly[i])
            isolatedLeadErr += dl * dl
        }
        #expect(harmonyErr / harmonyEnergy < 0.01)
        #expect(isolatedLeadErr / harmonyEnergy < 0.02)
    }

    @Test("Malformed masks from any patch stop the separation instead of reaching the stem")
    func malformedMasksAreRejected() throws {
        let separator = try KaraokeHarmonyMaskSeparator()
        // 96,000 samples take two patches, so the second call exercises the loop past the first patch.
        let sampleCount = 96_000
        let left = (0..<sampleCount).map { Float(0.3 * sin(2.0 * .pi * 330.0 * Double($0) / KaraokeHarmonyMaskSeparator.sampleRate)) }
        let right = left.map { $0 * 0.8 }
        let count = 4 * KaraokeHarmonyMaskSeparator.modelBins * KaraokeHarmonyMaskSeparator.framesPerPatch
        let valid = [Float](repeating: 0.5, count: count)
        var poisoned: [[Float]] = []
        for value in [Float.nan, .infinity, -.infinity] {
            var mask = valid
            mask[count / 2] = value
            poisoned.append(mask)
        }
        let malformed = [Array(valid.dropLast()), valid + [0.5]] + poisoned

        var calls = 0
        _ = try separator.separateWithMaskProvider(left: left, right: right) { _ in
            calls += 1
            return valid
        }
        #expect(calls == 2)

        for mask in malformed {
            for badPatch in 0..<calls {
                var patch = 0
                do {
                    _ = try separator.separateWithMaskProvider(left: left, right: right) { _ in
                        defer { patch += 1 }
                        return patch == badPatch ? mask : valid
                    }
                    Issue.record("A malformed mask in patch \(badPatch) must stop the separation")
                } catch let error as KaraokeHarmonyMaskSeparator.SeparationError {
                    #expect(error == .unexpectedModelOutput)
                }
                #expect(patch == badPatch + 1, "Nothing runs past the malformed patch")
            }
        }
    }

    @Test("Model output in any layout other than [1, 4, 512, 128] throws instead of trapping")
    func wrongMaskLayoutThrows() throws {
        let bins = KaraokeHarmonyMaskSeparator.modelBins
        let frames = KaraokeHarmonyMaskSeparator.framesPerPatch
        func multiArray(_ shape: [Int]) throws -> MLMultiArray {
            let result = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
            let pointer = result.dataPointer.assumingMemoryBound(to: Float.self)
            for index in 0..<result.count { pointer[index] = Float(index % 7) / 7 }
            return result
        }
        // The model's element count in other layouts, and one frame short.
        for shape in [[4, bins, frames], [1, bins, 4, frames], [1, 4, bins, frames - 1]] {
            let malformed = try multiArray(shape)
            #expect(throws: KaraokeHarmonyMaskSeparator.SeparationError.unexpectedModelOutput) {
                try KaraokeHarmonyMaskSeparator.read4CPatch(malformed)
            }
        }
        let expected = (0..<(4 * bins * frames)).map { Float($0 % 7) / 7 }
        #expect(try KaraokeHarmonyMaskSeparator.read4CPatch(multiArray([1, 4, bins, frames])) == expected)
    }

    @Test("Compiles and runs real exported PrimuseKaraokeHarmony CoreML model when staged locally")
    func realExportedCoreMLHarmonySeparator() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Karaoke
            .deletingLastPathComponent() // Audio
            .deletingLastPathComponent() // PrimuseKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // PrimuseKit
            .deletingLastPathComponent() // repo root
        let modelURL = repoRoot
            .appendingPathComponent("build/DeveloperWorkflow/models/PrimuseKaraokeHarmony/PrimuseKaraokeHarmony.mlpackage")
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            return
        }

        let separator = try KaraokeHarmonyMaskSeparator(modelURL: modelURL, computeUnits: .cpuAndGPU)
        let n = 66_560
        var left = [Float](repeating: 0, count: n)
        var right = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / KaraokeHarmonyMaskSeparator.sampleRate
            left[i] = Float(0.30 * sin(2.0 * .pi * 440.0 * t))
            right[i] = Float(0.30 * sin(2.0 * .pi * 660.0 * t))
        }
        let result = try separator.separate(left: left, right: right)
        #expect(result.harmonyAccompaniment.left.count == n)
        #expect(result.leadVocal.left.count == n)
        let allFinite = result.harmonyAccompaniment.left.allSatisfy(\.isFinite)
        #expect(allFinite)
    }
}
