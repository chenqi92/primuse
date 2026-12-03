import Foundation
import Testing
@testable import PrimuseKit

@Suite("VoiceBoostActivationPolicy & SpokenWordRemainingTimeDisplay")
struct VoiceBoostActivationPolicyTests {
    @Test func voiceBoostPolicyAppliesAcrossSpokenSpacesAndOptionalRadio() {
        #expect(VoiceBoostActivationPolicy.isActive(space: .podcast, spokenWordEnabled: true) == true)
        #expect(VoiceBoostActivationPolicy.isActive(space: .spokenWord, spokenWordEnabled: true) == true)
        #expect(VoiceBoostActivationPolicy.isActive(space: .podcast, spokenWordEnabled: false) == false)
        #expect(VoiceBoostActivationPolicy.isActive(space: .spokenWord, spokenWordEnabled: false) == false)

        #expect(VoiceBoostActivationPolicy.isActive(space: .radio, spokenWordEnabled: true) == false)
        #expect(VoiceBoostActivationPolicy.isActive(space: .radio, spokenWordEnabled: false, radioEnabled: true) == true)

        #expect(VoiceBoostActivationPolicy.isActive(space: .music, spokenWordEnabled: true, radioEnabled: true) == false)
        #expect(VoiceBoostActivationPolicy.isActive(space: .ambient, spokenWordEnabled: true, radioEnabled: true) == false)
        #expect(VoiceBoostActivationPolicy.isActive(space: nil, spokenWordEnabled: true, radioEnabled: true) == false)
    }

    @Test func remainingTimeDisplaySharesOneMinuteBoundaryAndRounding() {
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: 0, rate: 1.0) == .underAMinute)
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: -5, rate: 1.0) == .underAMinute)
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: .nan, rate: 1.0) == .underAMinute)
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: 80, rate: 1.5) == .underAMinute)
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: 60, rate: 1.0) == .roundedMinutes(60))
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: 90, rate: 1.0) == .roundedMinutes(120))
        #expect(SpokenWordNowPlayingPolicy.remainingTimeDisplay(forContent: 3_600, rate: 1.5) == .roundedMinutes(2_400))
    }
}
