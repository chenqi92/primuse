import CoreGraphics
import Testing
@testable import PrimuseKit

@Suite("Player sheet motion policy")
struct PlayerSheetMotionPolicyTests {
    /// How far a critically damped spring that starts `distance` above its target runs past it.
    private func overshoot(distance: CGFloat, speed: CGFloat) -> CGFloat {
        let omega = 2 * CGFloat.pi / CGFloat(PlayerSheetMotionPolicy.collapseDuration)
        return stride(from: CGFloat(0), through: 1, by: 0.001)
            .map { t in (-distance + (speed - omega * distance) * t) * exp(-omega * t) }
            .max() ?? 0
    }

    @Test("Ordinary releases hand the finger's own speed to the spring")
    func ordinarySpeedsPassThrough() {
        let releases: [(speed: CGFloat, distance: CGFloat)] = [
            (0, 400), (900, 400), (2_700, 120), (2_700, 0), (-300, 250), (4_500, 600)
        ]
        for release in releases {
            let landing = PlayerSheetMotionPolicy.landingSpeed(release.speed, distance: release.distance)
            #expect(landing == release.speed)
        }
    }

    @Test("A faster release near the bar bounces further")
    func bounceGrowsWithSpeed() {
        let bounces = [0, 800, 1_600, 2_700].map { speed in
            overshoot(distance: 20, speed: PlayerSheetMotionPolicy.landingSpeed(CGFloat(speed), distance: 20))
        }
        #expect(bounces[0] < 0.01)
        #expect(zip(bounces, bounces.dropFirst()).allSatisfy { $0 < $1 })
        #expect(bounces[3] > 30)
    }

    @Test("No release throws the bar off the screen", arguments: [0.0, 20, 60, 200, 500, 700])
    func overshootIsBounded(distance: CGFloat) {
        for speed: CGFloat in [3_000, 6_000, 12_000, 40_000] {
            let landing = PlayerSheetMotionPolicy.landingSpeed(speed, distance: distance)
            #expect(landing <= speed)
            #expect(overshoot(distance: distance, speed: landing) <= PlayerSheetMotionPolicy.maximumOvershoot + 0.1)
        }
        #expect(PlayerSheetMotionPolicy.landingSpeed(5_000, distance: -400) == 0)
    }

    @Test("Short pulls keep their springy return, long ones settle without stretching the page")
    func snapBackBounce() {
        #expect(PlayerSheetMotionPolicy.snapBackBounce(distance: 40) == 0.3)
        #expect(PlayerSheetMotionPolicy.snapBackBounce(distance: 110) == 0.3)
        #expect(PlayerSheetMotionPolicy.snapBackBounce(distance: 185) < 0.25)
        #expect(abs(PlayerSheetMotionPolicy.snapBackBounce(distance: 600) - 0.1) < 0.000_1)
    }
}

@Suite("Phone display corner policy")
struct PhoneDisplayCornerPolicyTests {
    @Test("Known displays report their own corner radius", arguments: [
        (828.0, 1792.0, 414.0, 41.5), (1080, 2340, 375, 44), (1125, 2436, 375, 39), (1170, 2532, 390, 47.33),
        (1179, 2556, 393, 55), (1206, 2622, 402, 62), (1242, 2688, 414, 39), (1284, 2778, 428, 53.33),
        (1290, 2796, 430, 55), (1320, 2868, 440, 62)
    ])
    func knownDisplays(width: CGFloat, height: CGFloat, points: CGFloat, radius: CGFloat) throws {
        let value = try #require(PhoneDisplayCornerPolicy.radius(
            nativePixels: CGSize(width: width, height: height), pointWidth: points
        ))
        #expect(abs(value - radius) < 0.001)
    }

    @Test("Display Zoom shrinks the radius along with the points")
    func displayZoom() throws {
        let zoomed = try #require(PhoneDisplayCornerPolicy.radius(
            nativePixels: CGSize(width: 1179, height: 2556), pointWidth: 320
        ))
        #expect(abs(zoomed - 44.784) < 0.001)
    }

    @Test("Square and unknown displays leave the choice to the caller")
    func unknownDisplays() {
        #expect(PhoneDisplayCornerPolicy.radius(nativePixels: CGSize(width: 750, height: 1334), pointWidth: 375) == nil)
        #expect(PhoneDisplayCornerPolicy.radius(nativePixels: CGSize(width: 1640, height: 2360), pointWidth: 820) == nil)
        #expect(PhoneDisplayCornerPolicy.radius(nativePixels: CGSize(width: 1179, height: 2556), pointWidth: 0) == nil)
    }
}
