import CoreGraphics
import Foundation
import Testing
@testable import PrimuseKit

@Suite("TVRemoteScrubbingPolicy & TVSpeculativeWarmStartPolicy")
struct TVRemoteScrubbingPolicyTests {
    @Test("Deadzone suppresses micro jitter and starts smoothly from zero")
    func deadzoneAndSmoothActivation() {
        #expect(!TVRemoteScrubbingPolicy.shouldActivateHorizontalScrub(translationX: 5.0, translationY: 1.0))
        #expect(!TVRemoteScrubbingPolicy.shouldActivateHorizontalScrub(translationX: 12.0, translationY: 11.0))
        #expect(TVRemoteScrubbingPolicy.shouldActivateHorizontalScrub(translationX: 11.5, translationY: 2.0))

        #expect(TVRemoteScrubbingPolicy.effectiveActivationDelta(translationX: 8.0) == 0)
        #expect(abs(TVRemoteScrubbingPolicy.effectiveActivationDelta(translationX: 11.0) - 3.0) < 1e-6)
        #expect(abs(TVRemoteScrubbingPolicy.effectiveActivationDelta(translationX: -10.0) - (-2.0)) < 1e-6)
    }

    @Test("Fine span adapts from short songs to multi-hour audiobooks without aggressive jumps")
    func songAndAudiobookViscousSpan() {
        let songSpan = TVRemoteScrubbingPolicy.fineSpanSeconds(forDuration: 210)
        let podcastSpan = TVRemoteScrubbingPolicy.fineSpanSeconds(forDuration: 3600)
        let audiobookSpan = TVRemoteScrubbingPolicy.fineSpanSeconds(forDuration: 21600)

        #expect(songSpan == 30)
        #expect(podcastSpan > 80 && podcastSpan < 95)
        #expect(audiobookSpan == 180)

        let songStep = TVRemoteScrubbingPolicy.steppedTime(
            from: 60,
            deltaPoints: 12,
            velocityPointsPerSecond: 100,
            duration: 210
        )
        #expect(abs((songStep - 60) - 1.2) < 0.05)
        #expect(TVRemoteScrubbingPolicy.velocityGain(pointsPerSecond: 6000) == TVRemoteScrubbingPolicy.maximumVelocityGain)
    }

    @Test("Circular jog wheel tracks continuous outer-ring scrubbing and rejects linear back-and-forth")
    func circularJogWheelAndLinearRejection() {
        var tracker = TVRemoteJogWheelTracker()
        var current = 120.0
        var lowerArcDeltas: [Double] = []
        for step in 0...18 {
            let theta = -Double.pi / 2 + Double(step) * (2.0 * Double.pi / 16.0)
            let pt = CGPoint(x: 160.0 + 46.0 * cos(theta), y: 160.0 + 46.0 * sin(theta))
            if let dTheta = tracker.consume(point: pt) {
                if sin(theta) > 0.2 { lowerArcDeltas.append(dTheta) }
                current = TVRemoteScrubbingPolicy.steppedJogTime(from: current, deltaRadians: dTheta, duration: 3600)
            }
        }
        #expect(tracker.isCircularJogActive)
        #expect(!lowerArcDeltas.isEmpty && lowerArcDeltas.allSatisfy { $0 > 0 })
        #expect(current > 150.0)

        var linear = TVRemoteJogWheelTracker()
        for (i, x) in [10.0, 40.0, 85.0, 50.0, 15.0, 60.0, 95.0, 30.0].enumerated() {
            let y = 120.0 + (i.isMultiple(of: 2) ? 1.5 : -1.5)
            #expect(linear.consume(point: CGPoint(x: x, y: y)) == nil)
        }
        #expect(!linear.isCircularJogActive)
    }

    @Test("Magnetic detent pulls slow precision scrub toward bookmarks/chapters and skips fast swipes")
    func bookmarkAndChapterMagneticDetent() {
        let bookmarks = [90.0, 420.0]
        let pulled = TVRemoteScrubbingPolicy.applyMagneticDetent(
            candidateTime: 90.3,
            velocityPointsPerSecond: 80,
            duration: 1800,
            anchors: bookmarks
        )
        #expect(pulled > 90.0 && pulled < 90.1)

        let fast = TVRemoteScrubbingPolicy.applyMagneticDetent(
            candidateTime: 90.3,
            velocityPointsPerSecond: 520,
            duration: 1800,
            anchors: bookmarks
        )
        #expect(fast == 90.3)
    }

    @Test("Viscous coasting stops immediately on slow/circular release and decays cleanly on flick")
    func overdampedCoasting() {
        #expect(TVRemoteScrubbingPolicy.initialCoastTimeVelocity(
            releaseVelocityPointsPerSecond: 140,
            duration: 240,
            isCircularJog: false
        ) == 0)
        #expect(TVRemoteScrubbingPolicy.initialCoastTimeVelocity(
            releaseVelocityPointsPerSecond: 700,
            duration: 240,
            isCircularJog: true
        ) == 0)

        var velocity = TVRemoteScrubbingPolicy.initialCoastTimeVelocity(
            releaseVelocityPointsPerSecond: 800,
            duration: 3600,
            isCircularJog: false
        )
        #expect(velocity > 0)
        var time = 500.0
        for _ in 0..<90 where velocity > 0 {
            let next = TVRemoteScrubbingPolicy.stepCoast(
                currentTime: time,
                timeVelocity: velocity,
                dt: 1.0 / 60.0,
                duration: 3600
            )
            #expect(next.time >= time)
            time = next.time
            velocity = next.velocity
        }
        #expect(velocity == 0)
        #expect(time > 501.0 && time < 525.0)
    }

    @Test("Speculative warm-start allows LAN and music/audiobook servers while excluding all cloud drives and OpenList")
    func sourceTypeExhaustiveGrading() {
        let allowed: Set<MusicSourceType> = [
            .synology, .qnap,
            .webdav, .smb, .ftp, .sftp, .nfs, .upnp,
            .jellyfin, .emby, .plex,
            .subsonic, .navidrome, .airsonic, .gonic, .zspace,
            .fnMusic, .daoliyu, .songloft,
            .audiobookshelf, .synologyAudioStation, .tingReader,
        ]
        for sourceType in MusicSourceType.allCases {
            #expect(
                TVSpeculativeWarmStartPolicy.allowsSpeculativeWarmStart(for: sourceType) == allowed.contains(sourceType),
                "Unexpected warm-start grading for \(sourceType.rawValue)"
            )
        }
    }

    @Test("Warm-start gate enforces cooldown and releases cancelled attempts")
    func gateCooldownAndRelease() {
        let gate = TVSpeculativeWarmStartGate(capacity: 8, cooldown: 45)
        #expect(gate.tryAcquire(key: "navidrome:track-1", now: 50))
        #expect(!gate.tryAcquire(key: "navidrome:track-1", now: 75))
        #expect(gate.tryAcquire(key: "navidrome:track-1", now: 96))

        gate.release(key: "navidrome:track-1")
        #expect(gate.tryAcquire(key: "navidrome:track-1", now: 97))
    }
}
