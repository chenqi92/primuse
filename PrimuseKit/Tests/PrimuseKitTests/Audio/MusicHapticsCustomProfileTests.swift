import Foundation
import Testing
@testable import PrimuseKit

@Suite("Music Haptics strong intensity and custom profile")
struct MusicHapticsCustomProfileTests {
    @Test("High intensity scales up beats while preserving zero-output quiet restraint")
    func strongIntensityBoostsBeatsOnly() {
        #expect(MusicHapticsConfiguration.strongIntensityBoost(for: 0.5) == 1)
        #expect(MusicHapticsConfiguration.strongIntensityBoost(for: 0.75) == 1)
        #expect(MusicHapticsConfiguration.strongIntensityBoost(for: 1.0) > 1.4)

        var restraint = MusicHapticsRestraint()
        let quietTap = MusicHapticsTransient(kind: .kick, intensity: 0.6, sharpness: 0.2)
        // Before any loud section (presence == 0), even max intensity stays completely silent.
        #expect(restraint.softened(quietTap, userIntensity: 1.0) == nil)

        // Drive restraint into an active loud section.
        let track = MusicHapticsTrackInfo(genreHint: .rockHipHop, trackGainDB: -2)
        for _ in 0..<60 {
            restraint.follow(activeRMS: 0.24, kickRise: 0.16, track: track, dt: 0.02)
        }
        let defaultTap = restraint.softened(quietTap, userIntensity: 0.75)
        let strongTap = restraint.softened(quietTap, userIntensity: 1.0)
        #expect(defaultTap != nil)
        #expect(strongTap != nil)
        #expect((strongTap?.intensity ?? 0) > (defaultTap?.intensity ?? 0))
    }

    @Test("Custom profile sliders directly shape frequency weights, sensitivity, and texture")
    func customProfileShapesParameters() {
        let bassHeavy = MusicHapticsCustomProfile(
            bassFocus: 1.0, midFocus: 0.2, highFocus: 0.1, sensitivity: 0.85, sustainedTexture: 0.8
        )
        let crispHigh = MusicHapticsCustomProfile(
            bassFocus: 0.2, midFocus: 0.5, highFocus: 1.0, sensitivity: 0.25, sustainedTexture: 0.1
        )
        let bp = bassHeavy.makeParameters()
        let hp = crispHigh.makeParameters()

        #expect(bp.continuousBassWeight > hp.continuousBassWeight)
        #expect(bp.kickGain > hp.kickGain)
        #expect(hp.continuousHighWeight > bp.continuousHighWeight)
        #expect(hp.hiHatGain > bp.hiHatGain)
        #expect(bp.kickThreshold < hp.kickThreshold)
        #expect(bp.tapHoldBack < hp.tapHoldBack)
        #expect(bp.continuousGain > hp.continuousGain)

        let config = MusicHapticsConfiguration(isEnabled: true, intensity: 0.9, style: .custom, customProfile: bassHeavy)
        #expect(config.resolvedParameters == bp)
    }
}
