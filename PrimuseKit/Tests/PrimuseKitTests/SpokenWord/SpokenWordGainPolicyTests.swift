import Foundation
import Testing
@testable import PrimuseKit

@Suite("Spoken word gain")
struct SpokenWordGainPolicyTests {
    typealias Policy = SpokenWordGainPolicy
    typealias Compressor = CompressorTransitionPolicy

    private func fitsWithoutClipping(_ parameters: Compressor.Parameters) -> Bool {
        parameters.gain <= Compressor.maximumGainDB(threshold: parameters.threshold, headRoom: parameters.headRoom) + 0.001
    }

    @Test func levelsRunFromOffToTwelveDecibels() {
        #expect(Policy.levels.first == 0)
        #expect(Policy.maximumGainDB == 12)
        #expect(Policy.defaultGainDB == 0)
        #expect(Policy.levels == Policy.levels.sorted())
    }

    @Test func storedValuesSnapToTheNearestLevel() {
        #expect(Policy.sanitized(0) == 0)
        #expect(Policy.sanitized(6) == 6)
        #expect(Policy.sanitized(5) == 6)
        #expect(Policy.sanitized(1) == 0)
        #expect(Policy.sanitized(4) == 3)
        #expect(Policy.sanitized(-3) == 0)
        #expect(Policy.sanitized(99) == 12)
        #expect(Policy.sanitized(Int.min) == 0)
        #expect(Policy.sanitized(Int.max) == 12)
    }

    @Test func onlyPodcastsAndAudiobooksAreLouder() {
        let override = SpokenWordAudioEffectsOverride(gainDB: 9)
        #expect(Policy.effectiveGainDB(space: .podcast, override: nil, globalGainDB: 6) == 6)
        #expect(Policy.effectiveGainDB(space: .spokenWord, override: nil, globalGainDB: 6) == 6)
        #expect(Policy.effectiveGainDB(space: .podcast, override: override, globalGainDB: 6) == 9)
        for space: ListeningSpace? in [.music, .radio, .ambient, nil] {
            #expect(Policy.effectiveGainDB(space: space, override: override, globalGainDB: 12) == 0)
        }
        // 节目单独关掉增益(存 0)不跟全局。
        #expect(Policy.effectiveGainDB(space: .spokenWord, override: .init(gainDB: 0), globalGainDB: 12) == 0)
    }

    @Test func overridesMatchingTheGlobalSettingAreNotStored() {
        #expect(Policy.storedOverride(for: 6, global: 6) == nil)
        #expect(Policy.storedOverride(for: 0, global: 6) == 0)
        #expect(Policy.storedOverride(for: 12, global: 0) == 12)
        #expect(Policy.storedOverride(for: 5, global: 6) == nil)
    }

    @Test func nothingIsTakenOverWhenBothAreOff() {
        #expect(Policy.compressorTarget(gainDB: 0, voiceBoost: false) == nil)
        #expect(Policy.compressorTarget(gainDB: 0, voiceBoost: true) == SpokenWordVoiceBoostPolicy.compressorTarget)
    }

    @Test func gainAloneRaisesTheLevelByTheChosenAmountWithoutClipping() throws {
        var previousThreshold: Float = 1
        for level in Policy.levels.dropFirst() {
            let target = try #require(Policy.compressorTarget(gainDB: level, voiceBoost: false))
            #expect(target.gain == Float(level))
            #expect(target.headRoom == Policy.headRoom)
            #expect(fitsWithoutClipping(target))
            // 越大的增益压得越深,但只压到放得下为止:再高一档的阈值就放不下了。
            #expect(target.threshold < previousThreshold)
            #expect(Compressor.maximumGainDB(threshold: target.threshold + 1, headRoom: target.headRoom) < Float(level))
            previousThreshold = target.threshold
        }
    }

    @Test func gainStacksOnVoiceBoostUpToTheCombinedCeiling() throws {
        let voice = SpokenWordVoiceBoostPolicy.compressorTarget
        var previousGain = voice.gain
        for level in Policy.levels.dropFirst() {
            let target = try #require(Policy.compressorTarget(gainDB: level, voiceBoost: true))
            #expect(target.headRoom == SpokenWordVoiceBoostPolicy.headRoom)
            // 不比语音增强本身压得浅,总增益只增不减、到顶为止。
            #expect(target.threshold <= SpokenWordVoiceBoostPolicy.threshold)
            #expect(target.gain >= previousGain)
            #expect(target.gain <= Policy.maximumCombinedGainDB)
            #expect(target.gain == min(SpokenWordVoiceBoostPolicy.requestedGain + Float(level), Policy.maximumCombinedGainDB))
            #expect(fitsWithoutClipping(target))
            previousGain = target.gain
        }
        let loudest = try #require(Policy.compressorTarget(gainDB: Policy.maximumGainDB, voiceBoost: true))
        #expect(loudest.gain == Policy.maximumCombinedGainDB)
    }

    @Test func switchingBetweenMusicAndSpokenWordMovesInSmallSafeSteps() throws {
        // 用户自己的压缩没开(音乐时压缩器透明):换到开着 +12 dB 的播客,再换回音乐,每一步都不削波,一秒多一点到位。
        let music = Compressor.target(enabled: false, threshold: -20, headRoom: 5, gain: 5)
        let spoken = try #require(Policy.compressorTarget(gainDB: 12, voiceBoost: true))
        for (from, to) in [(music, spoken), (spoken, music)] {
            var current = from
            var steps = 0
            while current != to, steps < 1_000 {
                let next = Compressor.step(from: current, toward: to)
                #expect(fitsWithoutClipping(next))
                #expect(abs(next.gain - current.gain) <= Compressor.gainStepDB + 0.001)
                current = next
                steps += 1
            }
            #expect(current == to)
            #expect(steps <= 150)
        }
    }

    @Test func thresholdSearchFallsBackToTheDeepestSetting() {
        #expect(Policy.gentlestThreshold(allowing: 0, headRoom: 5) == 0)
        #expect(Policy.gentlestThreshold(allowing: 80, headRoom: 5) == Policy.lowestThreshold)
    }

    @Test func availabilityFollowsWhereTheSoundIsRendered() {
        #expect(Policy.availability(isCasting: false, isSystemMediaPlayback: false) == .available)
        #expect(Policy.availability(isCasting: true, isSystemMediaPlayback: false) == .casting)
        #expect(Policy.availability(isCasting: false, isSystemMediaPlayback: true) == .systemPlayback)
        #expect(Policy.availability(isCasting: true, isSystemMediaPlayback: true) == .casting)
    }

    @MainActor
    @Test func perShowGainPersistsAndOldOverridesStillDecode() throws {
        let suite = "SpokenWordGainPolicyTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let legacy = Data(#"{"show-a":{"voiceBoostEnabled":true}}"#.utf8)
        defaults.set(legacy, forKey: SpokenWordAudioEffectsPreferences.storageKey)
        let prefs = SpokenWordAudioEffectsPreferences(defaults: defaults)
        #expect(prefs.override(forScopeID: "show-a") == SpokenWordAudioEffectsOverride(voiceBoostEnabled: true))

        prefs.setGainDB(7, forScopeID: "show-a")
        #expect(prefs.override(forScopeID: "show-a")?.gainDB == 6)
        let reloaded = SpokenWordAudioEffectsPreferences(defaults: defaults)
        #expect(reloaded.override(forScopeID: "show-a") == SpokenWordAudioEffectsOverride(voiceBoostEnabled: true, gainDB: 6))

        reloaded.setVoiceBoostEnabled(nil, forScopeID: "show-a")
        reloaded.setGainDB(nil, forScopeID: "show-a")
        #expect(reloaded.override(forScopeID: "show-a") == nil)
    }
}
