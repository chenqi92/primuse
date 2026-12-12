import Foundation
import Testing
@testable import PrimuseKit

@Suite("Player backdrop brightness")
struct PlayerBackdropBrightnessPolicyTests {
    private func dim(_ luminance: Double?, strength: Double = 0.7, isLight: Bool = false) -> Double {
        PlayerBackdropBrightnessPolicy.extraDimOpacity(imageLuminance: luminance, isLight: isLight, strength: strength)
    }

    private func close(_ value: Double, _ expected: Double, within tolerance: Double = 0.002) -> Bool {
        abs(value - expected) <= tolerance
    }

    @Test("Ordinary covers stay as they are; at the default intensity the dark layer grows with brightness")
    func extraDimGrowsWithBrightness() {
        #expect(dim(0.05) == 0)
        #expect(dim(0.26) == 0)
        #expect(dim(0.30) == 0)
        #expect(close(dim(0.35), 0.049))
        #expect(close(dim(0.50), 0.151))
        #expect(close(dim(0.80), 0.250))
        #expect(close(dim(1.00), 0.283))
        var previous = 0.0
        for step in 0...40 {
            let value = dim(Double(step) / 40)
            #expect(value >= previous - 1e-12)
            #expect(value <= PlayerBackdropBrightnessPolicy.maximumExtraDim)
            previous = value
        }
    }

    @Test("A higher backdrop intensity lets a bright image show a little more")
    func strengthMovesTheCap() {
        #expect(close(dim(1.0, strength: 1.0), 0.375))
        #expect(close(dim(1.0, strength: 0.4), 0.142))
        #expect(close(dim(0.5, strength: 0.4), 0.075))
        #expect(PlayerBackdropBrightnessPolicy.visibleBrightnessCap(strength: 0.4)
            < PlayerBackdropBrightnessPolicy.visibleBrightnessCap(strength: 1.0))
        #expect(dim(1.0, strength: .nan) == dim(1.0, strength: 0.7))
    }

    @Test("What is left at the top edge after the scrim and the dark layer stays within the cap")
    func visibleBrightnessStaysUnderTheCap() {
        for strength in [0.4, 0.7, 1.0] {
            for step in 0...20 {
                let luminance = Double(step) / 20
                let scrimTop = PlayerBackdropScrimPolicy.scrim(
                    isLight: false, strength: strength, usesIncreasedContrast: false, imageLuminance: luminance
                ).topOpacity
                let visible = pow(luminance, 1 / 2.2) * (1 - scrimTop) * (1 - dim(luminance, strength: strength))
                #expect(visible <= PlayerBackdropBrightnessPolicy.visibleBrightnessCap(strength: strength) + 1e-9)
            }
        }
    }

    @Test("Light appearance and unknown brightness never add the dark layer")
    func noExtraLayerWithoutReason() {
        #expect(dim(1.0, isLight: true) == 0)
        #expect(dim(nil) == 0)
        #expect(dim(.nan) == 0)
        #expect(dim(.infinity) == 0)
        #expect(close(dim(4), dim(1)))
    }

    @Test("The dissolve slows down only when the next image is clearly brighter")
    func dissolveFollowsTheBrightnessJump() {
        let base = PlayerBackdropTransitionPolicy.dissolveSeconds
        #expect(close(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: 0.05, toLuminance: 0.80), 2.2, within: 1e-9))
        #expect(close(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: 0.05, toLuminance: 0.30), 1.575, within: 1e-9))
        #expect(close(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: 0.26, toLuminance: 0.50), 1.55, within: 1e-9))
        #expect(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: 0.6, toLuminance: 0.1) == base)
        #expect(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: 0.2, toLuminance: 0.25) == base)
        #expect(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: nil, toLuminance: 0.9) == base)
        #expect(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: 0.1, toLuminance: .nan) == base)
        #expect(close(PlayerBackdropBrightnessPolicy.dissolveSeconds(fromLuminance: -3, toLuminance: 9), 2.2, within: 1e-9))
    }

    @Test("The old image stays until its dissolve has finished; the usual case keeps today's lifetime")
    func previousLayerOutlivesTheDissolve() {
        #expect(PlayerBackdropBrightnessPolicy.previousLayerLifetime(dissolveSeconds: PlayerBackdropTransitionPolicy.dissolveSeconds)
            == PlayerBackdropTransitionPolicy.previousFrameLifetimeSeconds)
        #expect(close(PlayerBackdropBrightnessPolicy.previousLayerLifetime(dissolveSeconds: 2.2), 3.0, within: 1e-9))
        for seconds in stride(from: 0.0, through: 3.0, by: 0.25) {
            #expect(PlayerBackdropBrightnessPolicy.previousLayerLifetime(dissolveSeconds: seconds) > seconds)
        }
        #expect(PlayerBackdropBrightnessPolicy.previousLayerLifetime(dissolveSeconds: .nan)
            == PlayerBackdropTransitionPolicy.previousFrameLifetimeSeconds)
    }
}
