import Testing
import PrimuseKit

@Suite("FluentDrillTransitionPolicy")
struct FluentDrillTransitionPolicyTests {
    private let viewport = FluentDrillTransitionPolicy.Size(width: 1200, height: 800)
    private let source = FluentDrillTransitionPolicy.Rect(x: 420, y: 340, width: 170, height: 170)
    private let destination = FluentDrillTransitionPolicy.Rect(x: 36, y: 20, width: 196, height: 196)

    @Test("Fluent 2 cubic-bezier curves launch fast, remain monotonic, and land with zero overshoot")
    func fluentCurvesLaunchFastWithZeroOvershoot() {
        #expect(FluentDrillTransitionPolicy.enterEase(0) == 0)
        #expect(FluentDrillTransitionPolicy.enterEase(1) == 1)
        #expect(FluentDrillTransitionPolicy.exitEase(0) == 0)
        #expect(FluentDrillTransitionPolicy.exitEase(1) == 1)

        // Fast initial takeoff: at 35% elapsed time, Fluent 2 has already crossed 70% of travel.
        #expect(FluentDrillTransitionPolicy.enterEase(0.35) > 0.70)
        #expect(FluentDrillTransitionPolicy.exitEase(0.35) > 0.65)

        var prevEnter = -1.0
        var prevExit = -1.0
        for step in 0...40 {
            let t = Double(step) / 40.0
            let eIn = FluentDrillTransitionPolicy.enterEase(t)
            let eOut = FluentDrillTransitionPolicy.exitEase(t)
            #expect(eIn >= prevEnter && eIn <= 1.0)
            #expect(eOut >= prevExit && eOut <= 1.0)
            prevEnter = eIn
            prevExit = eOut
        }
    }

    @Test("Cover flight interpolates exact endpoints, lifts along a gravity arc, and shows specular rim mid-flight")
    func coverFlightInterpolatesEndpointsArcAndSpecularRim() {
        let start = FluentDrillTransitionPolicy.coverFrame(
            from: source, to: destination, fromCornerRadius: 8, toCornerRadius: 12, progress: 0
        )
        let mid = FluentDrillTransitionPolicy.coverFrame(
            from: source, to: destination, fromCornerRadius: 8, toCornerRadius: 12, progress: 0.5
        )
        let end = FluentDrillTransitionPolicy.coverFrame(
            from: source, to: destination, fromCornerRadius: 8, toCornerRadius: 12, progress: 1
        )

        #expect(start.rect == source)
        #expect(start.cornerRadius == 8)
        #expect(start.borderHighlightOpacity == 0)
        #expect(end.rect == destination)
        #expect(end.cornerRadius == 12)
        #expect(end.borderHighlightOpacity == 0)

        let linearMidY = (source.y + destination.y) / 2
        #expect(mid.rect.y < linearMidY)
        #expect(mid.shadowRadius > start.shadowRadius)
        #expect(mid.shadowOpacity > start.shadowOpacity)
        #expect(mid.borderHighlightOpacity > 0.2)
    }

    @Test("Cover flight degrades cleanly when reduce motion is on or a rect scrolled off-screen")
    func coverFlightVisibilityAndReduceMotionGuard() {
        #expect(FluentDrillTransitionPolicy.shouldFlyCover(
            source: source, destination: destination, viewport: viewport, reduceMotion: false
        ))
        #expect(!FluentDrillTransitionPolicy.shouldFlyCover(
            source: source, destination: destination, viewport: viewport, reduceMotion: true
        ))

        let scrolledOffTop = FluentDrillTransitionPolicy.Rect(x: 36, y: -260, width: 196, height: 196)
        #expect(!FluentDrillTransitionPolicy.shouldFlyCover(
            source: source, destination: scrolledOffTop, viewport: viewport, reduceMotion: false
        ))
        #expect(!FluentDrillTransitionPolicy.shouldFlyCover(
            source: nil, destination: destination, viewport: viewport, reduceMotion: false
        ))
    }

    @Test("Overview anchor tracks clicked tile center and clamps safely inside viewport")
    func overviewAnchorClampsToSafeBounds() {
        let centered = FluentDrillTransitionPolicy.overviewAnchor(source: source, viewport: viewport)
        #expect(abs(centered.x - source.midX / viewport.width) < 0.001)
        #expect(abs(centered.y - source.midY / viewport.height) < 0.001)

        let corner = FluentDrillTransitionPolicy.Rect(x: 4, y: 4, width: 40, height: 40)
        let clamped = FluentDrillTransitionPolicy.overviewAnchor(source: corner, viewport: viewport)
        #expect(clamped.x == 0.15)
        #expect(clamped.y == 0.15)
    }

    @Test("Drill-in dives overview outward without edge gaps and staggers Fluent Continuum detail layers")
    func drillInAndDrillOutContinuumChoreography() {
        let enterStart = FluentDrillTransitionPolicy.layerFrame(
            direction: .drillIn, progress: 0, hasCoverFlight: true, reduceMotion: false
        )
        let enterMid = FluentDrillTransitionPolicy.layerFrame(
            direction: .drillIn, progress: 0.35, hasCoverFlight: true, reduceMotion: false
        )
        let enterEnd = FluentDrillTransitionPolicy.layerFrame(
            direction: .drillIn, progress: 1, hasCoverFlight: true, reduceMotion: false
        )

        #expect(enterStart.overviewScale == 1)
        #expect(enterStart.overviewOpacity == 1)
        #expect(enterStart.detailBackdropOpacity == 0)
        #expect(enterStart.detailHeaderOffsetX < 0)
        #expect(enterStart.detailContentOffsetY > 0)
        #expect(enterStart.hidesSourceArtwork)
        #expect(enterStart.hidesDestinationArtwork)

        // Dive-in overview scales >= 1.0 (never shrinks inside viewport borders).
        #expect(enterMid.overviewScale > 1.0)
        // Continuum stagger: backdrop leads header, header leads tracklist content.
        #expect(enterMid.detailBackdropOpacity > enterMid.detailHeaderOpacity)
        #expect(enterMid.detailHeaderOpacity > enterMid.detailContentOpacity)

        #expect(enterEnd.overviewOpacity == 0)
        #expect(enterEnd.detailBackdropOpacity == 1)
        #expect(enterEnd.detailHeaderOpacity == 1)
        #expect(enterEnd.detailHeaderOffsetX == 0)
        #expect(enterEnd.detailContentOpacity == 1)
        #expect(enterEnd.detailContentOffsetY == 0)
        #expect(!enterEnd.hidesSourceArtwork)
        #expect(!enterEnd.hidesDestinationArtwork)

        // Drill-out clears header & content rapidly in the first third so solo cover owns the stage.
        let exitQuickClear = FluentDrillTransitionPolicy.layerFrame(
            direction: .drillOut, progress: 0.35, hasCoverFlight: true, reduceMotion: false
        )
        #expect(exitQuickClear.detailHeaderOpacity == 0)
        #expect(exitQuickClear.detailContentOpacity == 0)
        #expect(exitQuickClear.overviewScale >= 1.0)
        #expect(exitQuickClear.overviewOpacity > 0.3)

        let exitEnd = FluentDrillTransitionPolicy.layerFrame(
            direction: .drillOut, progress: 1, hasCoverFlight: true, reduceMotion: false
        )
        #expect(exitEnd.overviewScale == 1)
        #expect(exitEnd.overviewOpacity == 1)
        #expect(exitEnd.detailBackdropOpacity == 0)
    }

    @Test("Reduce motion falls back to pure crossfade without scaling, offsets, or hiding artwork")
    func reduceMotionPureCrossfade() {
        let mid = FluentDrillTransitionPolicy.layerFrame(
            direction: .drillIn, progress: 0.5, hasCoverFlight: true, reduceMotion: true
        )
        #expect(mid.overviewScale == 1)
        #expect(mid.detailHeaderOffsetX == 0)
        #expect(mid.detailContentOffsetY == 0)
        #expect(mid.overviewOpacity == 0.5)
        #expect(mid.detailBackdropOpacity == 0.5)
        #expect(mid.detailHeaderOpacity == 0.5)
        #expect(mid.detailContentOpacity == 0.5)
        #expect(!mid.hidesSourceArtwork)
        #expect(!mid.hidesDestinationArtwork)
    }

    @Test("State machine handles mid-enter live mid-air interruption and ignores stale generations")
    func stateMachineMidAirInterruptionAndGenerationGuard() {
        var state = FluentDrillTransitionPolicy.State()
        let enterGen = state.beginEnter(id: "album-1", sourceRect: source, destinationRect: destination)
        #expect(state.phase == .entering)
        #expect(state.isShowingDetail)
        #expect(state.activeFlightFromRect == source)
        #expect(state.activeFlightToRect == destination)

        let midAir = FluentDrillTransitionPolicy.Rect(x: 210, y: 170, width: 184, height: 184)
        let exit = state.beginExit(
            fromCurrentCoverRect: midAir,
            fromCurrentCornerRadius: 10,
            sourceRect: nil,
            destinationRect: nil
        )
        #expect(exit != nil)
        #expect(state.phase == .exiting)
        #expect(state.activeFlightFromRect == midAir)
        #expect(state.activeFlightToRect == source)
        #expect(state.activeFlightFromRadius == 10)

        let staleEnterCompleted = state.completeEnter(generation: enterGen)
        #expect(!staleEnterCompleted)
        #expect(state.phase == .exiting)

        let exitCompleted = state.completeExit(generation: exit!.generation)
        #expect(exitCompleted)
        #expect(state.phase == .idle)
        #expect(!state.isShowingDetail)
    }

    @Test("Hero overscroll stretch scales smoothly with damping and stays identity when not pulling down")
    func heroOverscrollStretchBehavior() {
        let idle = FluentDrillTransitionPolicy.heroOverscrollFrame(pullOffset: 0, heroHeight: 400, reduceMotion: false)
        let scrolledUp = FluentDrillTransitionPolicy.heroOverscrollFrame(pullOffset: -120, heroHeight: 400, reduceMotion: false)
        #expect(idle.scale == 1 && idle.offsetY == 0)
        #expect(scrolledUp.scale == 1 && scrolledUp.offsetY == 0)

        let pulledSmall = FluentDrillTransitionPolicy.heroOverscrollFrame(pullOffset: 40, heroHeight: 400, reduceMotion: false)
        let pulledLarge = FluentDrillTransitionPolicy.heroOverscrollFrame(pullOffset: 300, heroHeight: 400, reduceMotion: false)
        #expect(pulledSmall.scale > 1.05 && pulledSmall.scale < 1.12)
        #expect(pulledLarge.scale > pulledSmall.scale)
        #expect(pulledLarge.scale < 1 + FluentDrillTransitionPolicy.heroOverscrollMaxStretch)
        #expect(pulledSmall.offsetY == -40)
        #expect(pulledLarge.offsetY == -300)

        let reduced = FluentDrillTransitionPolicy.heroOverscrollFrame(pullOffset: 100, heroHeight: 400, reduceMotion: true)
        #expect(reduced.scale == 1 && reduced.offsetY == 0)
    }
}
