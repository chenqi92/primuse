import Testing
@testable import PrimuseKit

struct ReadingOnsetPairingTests {
    private func matches(_ starts: [Double], _ reading: [Double]) -> Bool {
        func row(_ token: String, _ times: [Double]) -> LyricLine {
            LyricLine(timestamp: 1, text: String(repeating: token, count: times.count),
                      syllables: times.map { LyricSyllable(text: token, start: $0, end: $0 + 0.01) })
        }
        return LyricWordTimedReadingPolicy.isReading(row("la ", reading), of: row("风", starts))
    }

    @Test func aSingleCueCannotClaimThreeDenseSyllables() {
        #expect(!matches([1, 1.01, 1.02, 1.8], [1, 1.5, 1.6, 1.8]))
        #expect(matches([1, 1.01, 1.02, 1.8], [1, 1.015, 1.04, 1.6, 1.8]))
        #expect(matches([1, 1, 1.8], [1, 1, 1.8]))
    }

    @Test func firstCueAndFourOfFiveWordsAreRequired() {
        #expect(matches([1, 2, 3, 4, 5], [1.03, 1.5, 2, 4, 5]))
        #expect(!matches([1, 2, 3, 4, 5], [1.04, 2, 3, 4, 5]))
        #expect(!matches([1, 2, 3, 4, 5], [1, 2, 3, 4]))
        #expect(!matches([1, 2, 3, 4, 5], [1, 1.4, 1.5, 4, 5]))
    }

    @Test func malformedTicksCannotSilentlyPairDistinctVoices() {
        let regular: [Double] = [1, 2, 3, 4, 5]
        for broken: [Double] in [[1, 2, 3, 4, .infinity], [1, 2, 3, 4, .nan], [1, 2, 3, 4, 3]] {
            #expect(!matches(regular, broken))
            #expect(!matches(broken, regular))
        }
    }
}
