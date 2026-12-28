import Foundation
import Testing
@testable import PrimuseKit

@Suite("Scrobble threshold policy")
struct ScrobbleThresholdPolicyTests {
    @Test("Supports lower custom percentages down to 10%")
    func lowerPercentChoices() {
        let rule = ListenCountRule(percent: 25, countsAfterFourMinutes: false)
        #expect(rule.effectivePercent == 25)
        #expect(rule.requiredListenSeconds(forDuration: 200) == 50)

        let minimal = ListenCountRule(percent: 10, countsAfterFourMinutes: false)
        #expect(minimal.effectivePercent == 10)
        #expect(minimal.requiredListenSeconds(forDuration: 200) == 20)

        let belowMin = ListenCountRule(percent: 0, countsAfterFourMinutes: false)
        #expect(belowMin.effectivePercent == 10)
    }

    @Test("Supports custom seconds cap with whicheverComesFirst")
    func customSecondsWhicheverComesFirst() {
        let rule = ListenCountRule(
            percent: 50,
            countsAfterFourMinutes: true,
            customSecondsThreshold: 60,
            thresholdMatchMode: .whicheverComesFirst
        )
        #expect(rule.effectiveSecondsThreshold == 60)
        // 50% of 200s = 100s, capped by 60s.
        #expect(rule.requiredListenSeconds(forDuration: 200) == 60)
        // 50% of 80s = 40s, smaller than 60s.
        #expect(rule.requiredListenSeconds(forDuration: 80) == 40)
    }

    @Test("Supports bothRequired match mode capped at track duration")
    func bothRequiredMode() {
        let rule = ListenCountRule(
            percent: 50,
            countsAfterFourMinutes: true,
            customSecondsThreshold: 120,
            thresholdMatchMode: .bothRequired
        )
        // 50% of 200s = 100s, must also reach 120s.
        #expect(rule.requiredListenSeconds(forDuration: 200) == 120)
        // 50% of 300s = 150s, exceeds 120s.
        #expect(rule.requiredListenSeconds(forDuration: 300) == 150)
        // Track shorter than custom seconds cap clamps to duration.
        #expect(rule.requiredListenSeconds(forDuration: 90) == 90)
    }

    @Test("Clamps custom seconds threshold to valid bounds and ignores when disabled")
    func customSecondsClampingAndDisable() {
        let tooLow = ListenCountRule(percent: 50, countsAfterFourMinutes: true, customSecondsThreshold: 5)
        #expect(tooLow.effectiveSecondsThreshold == 30)

        let tooHigh = ListenCountRule(percent: 50, countsAfterFourMinutes: true, customSecondsThreshold: 9999)
        #expect(tooHigh.effectiveSecondsThreshold == 600)

        let disabled = ListenCountRule(
            percent: 50,
            countsAfterFourMinutes: false,
            customSecondsThreshold: 30,
            thresholdMatchMode: .bothRequired
        )
        #expect(disabled.effectiveSecondsThreshold == nil)
        #expect(disabled.requiredListenSeconds(forDuration: 200) == 100)
    }

    @Test("Codable round-trip preserves new fields and keeps legacy payloads compatible")
    func codableCompatibility() throws {
        let custom = ListenCountRule(
            percent: 35,
            countsAfterFourMinutes: true,
            customSecondsThreshold: 120,
            thresholdMatchMode: .bothRequired
        )
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(ListenCountRule.self, from: encoded)
        #expect(decoded == custom)

        let empty = try JSONDecoder().decode(ListenCountRule.self, from: Data("{}".utf8))
        #expect(empty == .default)
        #expect(empty.percent == 50)
        #expect(empty.customSecondsThreshold == nil)
        #expect(empty.thresholdMatchMode == .whicheverComesFirst)
    }
}
