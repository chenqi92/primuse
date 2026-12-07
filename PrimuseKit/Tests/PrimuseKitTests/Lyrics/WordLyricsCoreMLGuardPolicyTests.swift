import Foundation
import Testing
@testable import PrimuseKit

@Suite("Word lyrics Core ML guard policy")
struct WordLyricsCoreMLGuardPolicyTests {
    private static func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "PrimuseTests.WordLyricsCoreMLGuard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("Normal load through first prediction keeps cpuAndNeuralEngine and clears pending sentinel")
    func normalLifecycleKeepsNeuralEngine() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keys = WordLyricsCoreMLGuardKeys(pendingKey: "pending", cpuOnlySystemKey: "cpuOnly")
        let outcome = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys,
            processToken: "proc-1",
            systemVersion: "Version 27.3 (Build 24C5049f)",
            isTVOS: false,
            defaults: defaults,
            flushesPreferences: false
        )
        #expect(outcome.choice == .cpuAndNeuralEngine)
        #expect(!outcome.downgradedFromPreviousAbort)
        #expect(defaults.dictionary(forKey: "pending") != nil)

        WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
            keys: keys,
            processToken: "proc-1",
            defaults: defaults
        )
        #expect(defaults.dictionary(forKey: "pending") == nil)
        #expect(defaults.string(forKey: "cpuOnly") == nil)
    }

    @Test("Unfinished first prediction from previous process downgrades next launch to sticky cpuOnly")
    func previousProcessAbortDowngradesToCPUOnly() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keys = WordLyricsCoreMLGuardKeys(pendingKey: "pending", cpuOnlySystemKey: "cpuOnly")
        let system = "Version 27.3 (Build 24C5049f)"

        _ = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys,
            processToken: "crashed-proc",
            systemVersion: system,
            isTVOS: false,
            defaults: defaults,
            flushesPreferences: false
        )

        let nextLaunch = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys,
            processToken: "restarted-proc",
            systemVersion: system,
            isTVOS: false,
            defaults: defaults,
            flushesPreferences: false
        )
        #expect(nextLaunch.choice == .cpuOnly)
        #expect(nextLaunch.downgradedFromPreviousAbort)
        #expect(defaults.string(forKey: "cpuOnly") == system)

        WordLyricsCoreMLGuardPolicy.completeFirstPrediction(
            keys: keys,
            processToken: "restarted-proc",
            defaults: defaults
        )

        let osUpdated = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys,
            processToken: "updated-os-proc",
            systemVersion: "Version 27.4 (Build 24D100)",
            isTVOS: false,
            defaults: defaults,
            flushesPreferences: false
        )
        #expect(osUpdated.choice == .cpuAndNeuralEngine)
        #expect(!osUpdated.downgradedFromPreviousAbort)
    }

    @Test("tvOS always selects cpuOnly without writing abort sentinels")
    func tvOSAlwaysUsesCPUOnly() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keys = WordLyricsCoreMLGuardKeys(pendingKey: "pending", cpuOnlySystemKey: "cpuOnly")
        let outcome = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys,
            processToken: "tv-proc",
            systemVersion: "Version 27.3",
            isTVOS: true,
            defaults: defaults,
            flushesPreferences: false
        )
        #expect(outcome.choice == .cpuOnly)
        #expect(!outcome.downgradedFromPreviousAbort)
        #expect(defaults.dictionary(forKey: "pending") == nil)
    }

    @Test("Float16 decoder matches exact IEEE-754 values")
    func decodeFloat16Accuracy() {
        #expect(WordLyricsCoreMLGuardPolicy.decodeFloat16(0x0000) == 0)
        #expect(WordLyricsCoreMLGuardPolicy.decodeFloat16(0x3C00) == 1.0)
        #expect(WordLyricsCoreMLGuardPolicy.decodeFloat16(0xC000) == -2.0)
        #expect(WordLyricsCoreMLGuardPolicy.decodeFloat16(0x7C00).isInfinite)
    }

    @Test("Disk cache persists complete overlays and ignores partial overlays")
    func diskCacheRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WordLyricsCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { WordLyricsAlignmentDiskCache.clearAll(in: root) }

        let partial = WordLyricsTimingOverlay(
            tier: .ctcMix,
            lyricsFingerprint: "fp-1",
            syllablesByLineID: ["l1": [LyricSyllable(text: "hi", start: 1, end: 1.5)]],
            isPartial: true
        )
        WordLyricsAlignmentDiskCache.save(partial, songKey: "s1", versionKey: "v1", in: root)
        #expect(WordLyricsAlignmentDiskCache.load(songKey: "s1", lyricsFingerprint: "fp-1", versionKey: "v1", in: root) == nil)

        let complete = WordLyricsTimingOverlay(
            tier: .ctcMix,
            lyricsFingerprint: "fp-1",
            syllablesByLineID: ["l1": [LyricSyllable(text: "hi", start: 1, end: 1.5)]],
            isPartial: false
        )
        WordLyricsAlignmentDiskCache.save(complete, songKey: "s1", versionKey: "v1", in: root)
        let loaded = WordLyricsAlignmentDiskCache.load(songKey: "s1", lyricsFingerprint: "fp-1", versionKey: "v1", in: root)
        #expect(loaded == complete)
        #expect(WordLyricsAlignmentDiskCache.load(songKey: "s1", lyricsFingerprint: "fp-mismatch", versionKey: "v1", in: root) == nil)
    }
}
