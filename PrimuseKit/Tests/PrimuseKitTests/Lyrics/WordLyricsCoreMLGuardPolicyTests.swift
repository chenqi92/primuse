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

    @Test("Multi-strike policy forgives a single interrupted launch and locks cpuOnly only after consecutive aborts")
    func multiStrikePolicyForgivesSingleInterruption() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keys = WordLyricsCoreMLGuardKeys(pendingKey: "pending", cpuOnlySystemKey: "cpuOnly.v2")
        let system = "Version 27.3 (Build 24C69)"

        // 1st process gets killed while pending; 2nd process still gets cpuAndNeuralEngine.
        _ = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys, processToken: "p1", requiredConsecutiveAborts: 2,
            systemVersion: system, isTVOS: false, defaults: defaults, flushesPreferences: false
        )
        let second = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys, processToken: "p2", requiredConsecutiveAborts: 2,
            systemVersion: system, isTVOS: false, defaults: defaults, flushesPreferences: false
        )
        #expect(second.choice == .cpuAndNeuralEngine)
        #expect(!second.downgradedFromPreviousAbort)
        #expect(defaults.string(forKey: keys.cpuOnlySystemKey) == nil)

        // Completing first prediction clears the strike counter.
        WordLyricsCoreMLGuardPolicy.completeFirstPrediction(keys: keys, processToken: "p2", defaults: defaults)

        // Another single interruption still keeps cpuAndNeuralEngine; a second consecutive abort downgrades.
        _ = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys, processToken: "p3", requiredConsecutiveAborts: 2,
            systemVersion: system, isTVOS: false, defaults: defaults, flushesPreferences: false
        )
        _ = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys, processToken: "p4", requiredConsecutiveAborts: 2,
            systemVersion: system, isTVOS: false, defaults: defaults, flushesPreferences: false
        )
        let fifth = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
            keys: keys, processToken: "p5", requiredConsecutiveAborts: 2,
            systemVersion: system, isTVOS: false, defaults: defaults, flushesPreferences: false
        )
        #expect(fifth.choice == .cpuOnly)
        #expect(fifth.downgradedFromPreviousAbort)
        #expect(defaults.string(forKey: keys.cpuOnlySystemKey) == system)
    }

    @Test("A failed CPU retry stops the same CTC model from crashing every new process")
    func interruptedCPUFallbackIsScopedToBuildModelAndSystem() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keys = WordLyricsCoreMLGuardKeys(pendingKey: "pending", cpuOnlySystemKey: "cpuOnly")
        let scope = "100/ctc-v1"
        func start(_ process: String) -> WordLyricsComputeUnitChoice {
            WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
                keys: keys, preferred: "cpuAndGPU", processToken: process, cpuFallbackScope: scope,
                systemVersion: "os-a", isTVOS: false, defaults: defaults
            ).choice
        }
        func bypass(_ process: String, _ revision: String, system: String = "os-a") -> Bool {
            WordLyricsCoreMLGuardPolicy.interruptedCPUFallback(
                keys: keys, processToken: process, scope: revision, systemVersion: system, defaults: defaults
            )
        }

        #expect(start("accelerated") == .cpuAndNeuralEngine)
        #expect(!bypass("retry", scope))
        #expect(start("retry") == .cpuOnly)
        #expect(!bypass("retry", scope))
        #expect(bypass("next", scope))
        #expect(bypass("another-launch", scope))
        #expect(!bypass("next", "101/ctc-v1"))
        #expect(!bypass("next", "100/ctc-v2"))
        #expect(!bypass("next", scope, system: "os-b"))
    }

    @Test("A completed or cancelled CPU retry permits the next launch to use the model")
    func clearingCPURetryAllowsReuse() {
        let (defaults, suiteName) = Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keys = WordLyricsCoreMLGuardKeys(pendingKey: "pending", cpuOnlySystemKey: "cpuOnly")
        defaults.set("os", forKey: keys.cpuOnlySystemKey)
        for process in ["success", "cancelled"] {
            let run = WordLyricsCoreMLGuardPolicy.beginLoadAndFirstPrediction(
                keys: keys, processToken: process, cpuFallbackScope: "100/ctc",
                systemVersion: "os", isTVOS: false, defaults: defaults
            )
            #expect(run.choice == .cpuOnly)
            if process == "success" {
                WordLyricsCoreMLGuardPolicy.completeFirstPrediction(keys: keys, processToken: process, defaults: defaults)
            } else {
                WordLyricsCoreMLGuardPolicy.clearPending(keys: keys, processToken: process, defaults: defaults)
            }
            #expect(!WordLyricsCoreMLGuardPolicy.interruptedCPUFallback(
                keys: keys, processToken: "next", scope: "100/ctc", systemVersion: "os", defaults: defaults
            ))
            #expect(defaults.string(forKey: keys.cpuOnlySystemKey) == "os")
        }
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
