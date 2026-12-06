import Foundation
import PrimuseKit
import XCTest
#if os(tvOS)
@testable import PrimuseTV
#else
@testable import Primuse
#endif

final class BundledLyricAlignerServiceTests: XCTestCase {
    func testBundledModelIsCompiledAndAvailableInHostBundle() throws {
        let modelURL = try XCTUnwrap(
            BundledLyricAlignerService.locateBundledModelURL(),
            "Expected PrimuseLyricAligner.mlmodelc to be compiled into the app bundle"
        )
        XCTAssertEqual(modelURL.pathExtension, "mlmodelc")
        XCTAssertTrue(BundledLyricAlignerService.isAvailable)
        XCTAssertEqual(
            BundledLyricAlignerService.stageOneCacheVersionTag,
            BundledLyricAlignerService.modelVersion
        )
    }

    func testNeuralInferenceProducesCalibratedSilenceAndFallbackBehavior() async throws {
        // 3.5 s of silence exercises multi-window overlap-add stitching (2 overlapping 3.0 s windows).
        let silence = [Float](repeating: 0, count: 56_000)
        let maybePredictions = await BundledLyricAlignerService.shared.predictTrack(samples: silence, sampleRate: 16_000)
        let predictions = try XCTUnwrap(
            maybePredictions,
            "Bundled neural aligner should produce predictions for 16 kHz mono audio"
        )
        XCTAssertEqual(predictions.frameCount, 350)
        XCTAssertEqual(predictions.frameDuration, 0.01, accuracy: 1e-9)
        XCTAssertTrue(predictions.onsetProbabilities.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        XCTAssertTrue(predictions.vocalActivityProbabilities.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })

        let meanVocal = predictions.vocalActivityProbabilities.reduce(0, +) / Float(predictions.frameCount)
        XCTAssertLessThan(meanVocal, 0.35, "Pure silence should produce low vocal activity probability")

        let analysis = await BundledLyricAlignerService.shared.analyzeVocalProfile(
            samples: silence,
            sampleRate: 16_000
        )
        XCTAssertTrue(analysis.usedNeuralModel)
        XCTAssertEqual(analysis.profile.fftSize, 0)
        XCTAssertEqual(analysis.profile.time(for: 0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(analysis.profile.frameCount, 350)
        XCTAssertTrue(analysis.profile.onsets.isEmpty)

        let envelope = await BundledLyricAlignerService.shared.analyzeOffsetEnvelope(
            samples: silence,
            sampleRate: 16_000
        )
        XCTAssertEqual(envelope.energyDB.count, 350)
        XCTAssertEqual(envelope.firstFrameTime, 0.0, accuracy: 1e-9)
        XCTAssertEqual(envelope.frameDuration, 0.01, accuracy: 1e-9)

        // Unsupported sample rate transparently falls back to pure DSP.
        let non16k = [Float](repeating: 0, count: 4_096)
        let fallback = await BundledLyricAlignerService.shared.analyzeVocalProfile(
            samples: non16k,
            sampleRate: 44_100
        )
        XCTAssertFalse(fallback.usedNeuralModel)
    }
}
