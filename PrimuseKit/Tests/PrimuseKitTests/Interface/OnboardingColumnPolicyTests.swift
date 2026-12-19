import Foundation
import Testing
@testable import PrimuseKit

@Suite("Onboarding readable column")
struct OnboardingColumnPolicyTests {
    @Test("The default text size keeps the 480pt column the guide pages already use")
    func defaultSizeKeepsGuideWidth() {
        #expect(OnboardingColumnPolicy.baseWidth == 480)
        #expect(OnboardingColumnPolicy.readableWidth(scaledBaseWidth: 480) == 480)
    }

    @Test("Smaller text sizes never narrow the column below the guide width")
    func smallerSizesKeepBaseWidth() {
        // xSmall body is 14pt against the default 17pt.
        #expect(OnboardingColumnPolicy.readableWidth(scaledBaseWidth: 480 * 14 / 17) == 480)
        #expect(OnboardingColumnPolicy.readableWidth(scaledBaseWidth: 0) == 480)
    }

    @Test("Larger text sizes widen the column with the body text")
    func largerSizesWidenColumn() {
        // xxxLarge body is 23pt; AX5 is 53pt and wider than any iPad, so the page width wins there.
        let xxxLarge = OnboardingColumnPolicy.readableWidth(scaledBaseWidth: 480 * 23 / 17)
        #expect(abs(xxxLarge - 480 * 23 / 17) < 0.001)
        #expect(OnboardingColumnPolicy.readableWidth(scaledBaseWidth: 480 * 53 / 17) > 1_366)
    }

    @Test("A non-finite scaled value falls back to the base width")
    func nonFiniteFallsBack() {
        #expect(OnboardingColumnPolicy.readableWidth(scaledBaseWidth: .infinity) == 480)
        #expect(OnboardingColumnPolicy.readableWidth(scaledBaseWidth: .nan) == 480)
    }
}
