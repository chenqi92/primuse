import Testing
@testable import PrimuseKit

/// 全屏「封面流」(#191)三种陈列样式的几何、拖动、遮挡点按与全景局部切片判定。
struct AlbumFlowLayoutPolicyTests {
    private func phoneLandscape(style: AlbumFlowStyle = .crystalRack) -> AlbumFlowLayoutPolicy.Layout {
        AlbumFlowLayoutPolicy.layout(
            canvasWidth: 852,
            canvasHeight: 393,
            topInset: 20,
            bottomInset: 112,
            horizontalInset: 59,
            titleHeight: 44,
            titleSpacing: 10,
            style: style
        )
    }

    @Test func pulledCardSitsMidCanvasBetweenTheTitleAndTheControls() {
        for style in AlbumFlowStyle.allCases {
            let layout = phoneLandscape(style: style)
            #expect(abs(layout.centerMidX - 426) < 0.001)
            #expect(layout.centerOriginY >= 20 + 44 + 10)
            #expect(layout.baseline + layout.shelfDepth <= 393 - 112 + 0.001)
            #expect(abs(layout.baseline - (layout.centerOriginY + layout.centerSide + layout.liftHeight)) < 0.001)
            #expect(layout.centerSide > 393 * 0.4)
            #expect(layout.titleOriginY + layout.titleHeight <= layout.centerOriginY)
        }
    }

    @Test func crystalRackSleevesExposeArtworkSlicesAndStandLowerThanThePulledCard() {
        let layout = phoneLandscape(style: .crystalRack)
        #expect(layout.spineWidth >= layout.centerSide * 0.08)
        #expect(layout.spineWidth <= layout.centerSide * 0.12)
        #expect(layout.spineFaceShare >= 0.095 && layout.spineFaceShare <= 0.135)
        #expect(layout.spinePitch > layout.spineWidth)
        #expect(layout.dragStep >= layout.spinePitch)
        #expect(layout.dragStep >= layout.centerSide * 0.12)
        #expect(layout.rackSide < layout.centerSide)
        #expect(layout.firstSpineOffset - layout.spineWidth / 2 > layout.centerSide / 2)
        #expect(abs(layout.spineFaceShare * layout.rackSide - layout.spineWidth) < 0.001)
    }

    @Test func viewportCullingKeepsVisibleCardsAndSkipsFarOffScreenSlots() {
        for style in AlbumFlowStyle.allCases {
            let portrait = AlbumFlowLayoutPolicy.layout(
                canvasWidth: 393,
                canvasHeight: 852,
                topInset: 54,
                bottomInset: 160,
                horizontalInset: 24,
                titleHeight: 60,
                titleSpacing: 12,
                style: style
            )
            #expect(portrait.isVisibleOnCanvas(portrait.placement(at: 0)))
            #expect(portrait.isVisibleOnCanvas(portrait.placement(at: 1)))
            #expect(portrait.isVisibleOnCanvas(portrait.placement(at: -1)))
            #expect(!portrait.isVisibleOnCanvas(portrait.placement(at: 8)))
            #expect(!portrait.isVisibleOnCanvas(portrait.placement(at: -8)))
        }
    }

    @Test func styleCyclingWrapsForwardAndBackward() {
        #expect(AlbumFlowStyle.defaultValue == .coverFlow)
        #expect(AlbumFlowStyle.coverFlow.advanced(by: 1) == .crystalRack)
        #expect(AlbumFlowStyle.crystalRack.advanced(by: 1) == .layeredFan)
        #expect(AlbumFlowStyle.layeredFan.advanced(by: 1) == .coverFlow)
        #expect(AlbumFlowStyle.coverFlow.advanced(by: -1) == .layeredFan)
    }

    @Test func portraitKeepsALargerShareOfTheWidthForTheCenterCover() {
        let portrait = AlbumFlowLayoutPolicy.layout(
            canvasWidth: 393,
            canvasHeight: 852,
            topInset: 54,
            bottomInset: 160,
            horizontalInset: 24,
            titleHeight: 60,
            titleSpacing: 12
        )
        #expect(portrait.centerSide > 393 * 0.5)
        #expect(portrait.centerSide <= (393 - 48) * 0.66 + 0.001)
    }

    @Test func aTinyCanvasStillDrawsAUsableCover() {
        let layout = AlbumFlowLayoutPolicy.layout(
            canvasWidth: 300,
            canvasHeight: 160,
            topInset: 40,
            bottomInset: 100,
            horizontalInset: 0,
            titleHeight: 30,
            titleSpacing: 8
        )
        #expect(layout.centerSide == AlbumFlowLayoutPolicy.minimumCenterSide)
    }

    @Test func lyricBandSitsBelowTheShelfAndAboveTheControls() {
        let plain = phoneLandscape()
        let withLyrics = AlbumFlowLayoutPolicy.layout(
            canvasWidth: 852,
            canvasHeight: 393,
            topInset: 20,
            bottomInset: 112,
            horizontalInset: 59,
            titleHeight: 44,
            titleSpacing: 10,
            lyricHeight: 20,
            lyricSpacing: 8
        )
        #expect(plain.lyricHeight == 0)
        #expect(withLyrics.lyricHeight == 20)
        #expect(withLyrics.centerSide < plain.centerSide)
        #expect(abs(withLyrics.lyricOriginY - (withLyrics.baseline + withLyrics.shelfDepth + 8)) < 0.001)
        #expect(withLyrics.lyricOriginY + withLyrics.lyricHeight <= 393 - 112 + 0.001)
        #expect(withLyrics.titleOriginY + withLyrics.titleHeight <= withLyrics.centerOriginY)
    }

    @Test func wideCanvasKeepsTheCoverSizeWhenTheLyricsFit() {
        func layout(lyrics: Double) -> AlbumFlowLayoutPolicy.Layout {
            AlbumFlowLayoutPolicy.layout(
                canvasWidth: 1440,
                canvasHeight: 900,
                topInset: 36,
                bottomInset: 95,
                horizontalInset: 57,
                titleHeight: 39,
                titleSpacing: 9,
                lyricHeight: lyrics,
                lyricSpacing: lyrics > 0 ? 8 : 0
            )
        }
        #expect(abs(layout(lyrics: 81).centerSide - layout(lyrics: 0).centerSide) < 0.001)
    }

    @Test func settledCrystalRackExpandsCenterAndKeepsTranslucentCoverSliceOnNeighbors() {
        let layout = phoneLandscape(style: .crystalRack)
        let center = layout.placement(at: 0)
        #expect(center.midX == layout.centerMidX)
        #expect(abs(center.scale - 1) < 0.001)
        #expect(abs(center.pull - 1) < 0.001)
        #expect(abs(center.bottomY - (layout.centerOriginY + layout.centerSide)) < 0.001)
        #expect(abs(center.faceReveal - 1) < 0.001)
        #expect(abs(center.faceOpacity - 1) < 0.001)
        #expect(abs(center.heroOpacity - 1) < 0.001)
        #expect(center.spineOpacity < 0.001)
        #expect(center.shade < 0.001)

        let right = layout.placement(at: 1)
        #expect(abs(right.midX - (layout.centerMidX + layout.firstSpineOffset)) < 0.001)
        #expect(right.pull == 0)
        #expect(right.bottomY == layout.baseline)
        #expect(abs(right.scale * layout.centerSide - layout.rackSide) < 0.001)
        // 水晶书脊在未抽出时同样透出底下真实封面切片（faceOpacity >= 0.88），外覆半透书脊层。
        #expect(right.spineOpacity == 1 && right.faceOpacity >= 0.88 && right.heroOpacity == 0)
        #expect(right.reflectionOpacity > 0.15)
        let left = layout.placement(at: -1)
        #expect(abs((left.midX + right.midX) / 2 - layout.centerMidX) < 0.001)

        let second = layout.placement(at: 2)
        let third = layout.placement(at: 3)
        #expect(third.scale < second.scale && second.scale < right.scale)
        #expect(third.shade > second.shade && second.shade > right.shade)
        // 扩容后前 7 张保持满不透明度，第 8 张起柔和淡出。
        #expect(AlbumFlowLayoutPolicy.maximumNeighborsPerSide == 10)
        #expect(layout.placement(at: 7).opacity == 1)
        #expect(layout.placement(at: 8).opacity < 1)
        #expect(layout.placement(at: 9).opacity < layout.placement(at: 8).opacity)
    }

    @Test func coverFlowAndLayeredFanExposeFullFacesWithPerspectiveAndFanAngles() {
        let tiltLayout = phoneLandscape(style: .coverFlow)
        let leftTilt = tiltLayout.placement(at: -1)
        let rightTilt = tiltLayout.placement(at: 1)
        let centerTilt = tiltLayout.placement(at: 0)
        #expect(leftTilt.tiltDegrees > 40)
        #expect(rightTilt.tiltDegrees < -40)
        #expect(abs(centerTilt.tiltDegrees) < 0.001)
        #expect(leftTilt.faceReveal == 1 && leftTilt.spineOpacity == 0)

        let fanLayout = phoneLandscape(style: .layeredFan)
        let leftFan = fanLayout.placement(at: -2)
        let rightFan = fanLayout.placement(at: 2)
        #expect(leftFan.cantDegrees < -1.5)
        #expect(rightFan.cantDegrees > 1.5)
        #expect(leftFan.tiltDegrees == 0 && leftFan.spineOpacity == 0 && leftFan.faceReveal == 1)
    }

    @Test func panoramaSliceSpreadsConsecutiveSameAlbumCardsAcrossArtwork() {
        #expect(AlbumFlowLayoutPolicy.slicePhase(offset: 0, runIndex: 0, runCount: 4) == 0.5)
        let phases = (0..<4).map { AlbumFlowLayoutPolicy.slicePhase(offset: $0 + 1, runIndex: $0, runCount: 4) }
        #expect(phases[0] < phases[1] && phases[1] < phases[2] && phases[2] < phases[3])
        #expect(phases.first! >= 0.08 && phases.last! <= 0.92)
        #expect(AlbumFlowLayoutPolicy.minimumVisualSlotsPerSide(isLandscape: true, style: .coverFlow) >= 6)
    }

    @Test func draggingClosesTheRackAndOnlyLiftsThePassingSpine() {
        let layout = phoneLandscape(style: .crystalRack)
        let passing = layout.placement(at: 0, settle: 0)
        #expect(abs(passing.pull - AlbumFlowLayoutPolicy.passingPull) < 0.001)
        #expect(passing.bottomY < layout.baseline)
        #expect(passing.bottomY > layout.centerOriginY + layout.centerSide)
        #expect(passing.spineOpacity == 1)
        #expect(passing.heroOpacity == 0)
        #expect(passing.scale < 0.85)

        let neighbour = layout.placement(at: 1, settle: 0)
        #expect(abs(neighbour.midX - (layout.centerMidX + layout.spinePitch)) < 0.001)
        #expect(neighbour.pull == 0)

        let opening = layout.placement(at: 0, settle: 0.5)
        #expect(opening.pull > passing.pull && opening.pull < 1)
        #expect(opening.faceReveal > 0 && opening.faceReveal < 1)
        #expect(opening.scale > passing.scale && opening.scale < 1)
    }

    @Test func tapHitTestingFollowsDrawnZOrderAcrossAllStyles() {
        for style in AlbumFlowStyle.allCases {
            let layout = phoneLandscape(style: style)
            let cardY = layout.baseline - layout.rackSide / 2
            #expect(layout.offset(atX: layout.centerMidX, y: layout.centerMidY, browsePosition: 0, before: 4, after: 4) == 0)
            #expect(layout.offset(atX: layout.centerMidX, y: layout.centerMidY, browsePosition: 2, before: 4, after: 4) == 2)
            let outerRightEdge = layout.placement(at: 1).midX + layout.spinePitch * 0.35
            #expect(layout.offset(atX: outerRightEdge, y: cardY, browsePosition: 0, before: 4, after: 4) == 1)
            // 超出真实队列范围（即流光虚影槽所在区域）不触发误选。
            #expect(layout.offset(
                atX: layout.placement(at: 2).midX, y: cardY, browsePosition: 0, before: 4, after: 0
            ) == nil)
            #expect(layout.offset(
                atX: layout.placement(at: 1).midX, y: layout.baseline + 20, browsePosition: 0, before: 4, after: 4
            ) == nil)
        }
    }

    @Test func hitTestingIgnoresInvisibleTailsOfLongQueues() {
        for style in AlbumFlowStyle.allCases {
            let layout = phoneLandscape(style: style)
            let y = layout.baseline - layout.rackSide / 2
            for position in [-2.4, -0.5, 0, 0.7, 4.5] {
                for x in stride(from: 0.0, to: 852, by: 31) {
                    let short = layout.offset(atX: x, y: y, browsePosition: position, before: 20, after: 20)
                    #expect(layout.offset(atX: x, y: y, browsePosition: position, before: .max, after: .max) == short)
                }
            }
            #expect(layout.offset(atX: 0, y: y, browsePosition: .nan, before: 2, after: 2) == nil)
            #expect(layout.offset(atX: layout.centerMidX, y: layout.centerMidY,
                                  browsePosition: Double(Int.max), before: 0, after: 3) == 3)
            #expect(style.advanced(by: Int.max) == style.advanced(by: Int.max % AlbumFlowStyle.allCases.count))
            #expect(style.advanced(by: Int.min) == style.advanced(by: Int.min % AlbumFlowStyle.allCases.count))
        }
    }

    @Test func draggingFollowsTheFingerOneStepAtATime() {
        for style in AlbumFlowStyle.allCases {
            let layout = phoneLandscape(style: style)
            let step = layout.dragStep
            #expect(step >= layout.spinePitch)
            #expect(abs(layout.browsePosition(from: 0, translation: -step, before: 3, after: 3) - 1) < 0.001)
            #expect(abs(layout.browsePosition(from: 0, translation: step * 2.5, before: 3, after: 3) + 2.5) < 0.001)
            let over = layout.browsePosition(from: 0, translation: -step * 6, before: 3, after: 3)
            #expect(over > 3 && over < 3.35)
            let empty = layout.browsePosition(from: 0, translation: -step * 3, before: 3, after: 0)
            #expect(empty > 0 && empty < 0.35)
        }
    }
}

@Suite("Album flow browsing")
struct AlbumFlowBrowsePolicyTests {
    @Test("Stops on the nearest card and never past either end")
    func detentRoundsAndClamps() {
        #expect(AlbumFlowBrowsePolicy.detent(at: 0.4, before: 3, after: 3) == 0)
        #expect(AlbumFlowBrowsePolicy.detent(at: 0.6, before: 3, after: 3) == 1)
        #expect(AlbumFlowBrowsePolicy.detent(at: -1.7, before: 3, after: 3) == -2)
        #expect(AlbumFlowBrowsePolicy.detent(at: 5.2, before: 3, after: 3) == 3)
        #expect(AlbumFlowBrowsePolicy.detent(at: -0.8, before: 0, after: 3) == 0)
        #expect(AlbumFlowBrowsePolicy.detent(at: .nan, before: 3, after: 3) == 0)
    }

    @Test("Releasing snaps with momentum, a fling goes a few cards at most")
    func releaseSnapsWithMomentum() {
        #expect(AlbumFlowBrowsePolicy.releaseTarget(position: 1.3, predictedPosition: 1.35, before: 6, after: 6) == 1)
        #expect(AlbumFlowBrowsePolicy.releaseTarget(position: 0.4, predictedPosition: 2.8, before: 6, after: 6) == 3)
        #expect(AlbumFlowBrowsePolicy.releaseTarget(position: 0.2, predictedPosition: 40, before: 6, after: 6) == 3)
        #expect(AlbumFlowBrowsePolicy.releaseTarget(position: -1.2, predictedPosition: -5, before: 2, after: 6) == -2)
        #expect(AlbumFlowBrowsePolicy.releaseTarget(position: 0.6, predictedPosition: -0.4, before: 6, after: 6) == 0)
    }

    @Test("Arrow keys and the remote move one card and stop at the ends")
    func stepMovesOneCard() {
        #expect(AlbumFlowBrowsePolicy.step(from: 0, by: 1, before: 2, after: 2) == 1)
        #expect(AlbumFlowBrowsePolicy.step(from: -2, by: -1, before: 2, after: 2) == -2)
        #expect(AlbumFlowBrowsePolicy.step(from: 2, by: 1, before: 2, after: 2) == 2)
        #expect(AlbumFlowBrowsePolicy.step(from: 0, by: 1, before: 2, after: 0) == 0)
    }

    @Test func hugeMovesStayAtTheCorrectEnd() {
        #expect(AlbumFlowBrowsePolicy.step(from: 2, by: .max, before: 5, after: 7) == 7)
        #expect(AlbumFlowBrowsePolicy.step(from: -2, by: .min, before: 5, after: 7) == -5)
        #expect(AlbumFlowBrowsePolicy.detent(at: -.greatestFiniteMagnitude, before: 5, after: 7) == -5)
        #expect(AlbumFlowBrowsePolicy.detent(at: .greatestFiniteMagnitude, before: 5, after: 7) == 7)
    }

    @Test("Returns to the playing card after three idle seconds away from it")
    func returnsAfterIdle() {
        #expect(AlbumFlowBrowsePolicy.shouldReturnToPlaying(browseIndex: 2, isInteracting: false, idle: 3))
        #expect(!AlbumFlowBrowsePolicy.shouldReturnToPlaying(browseIndex: 2, isInteracting: false, idle: 2.9))
        #expect(!AlbumFlowBrowsePolicy.shouldReturnToPlaying(browseIndex: -1, isInteracting: true, idle: 10))
        #expect(!AlbumFlowBrowsePolicy.shouldReturnToPlaying(browseIndex: 0, isInteracting: false, idle: 10))
    }

    @Test("Dragging pushes the pulled card back in as the finger moves")
    func dragCollapsesTheRackWithTheFinger() {
        #expect(AlbumFlowBrowsePolicy.dragSettle(from: 1, travelled: 0) == 1)
        let early = AlbumFlowBrowsePolicy.dragSettle(from: 1, travelled: 0.1)
        let later = AlbumFlowBrowsePolicy.dragSettle(from: 1, travelled: 0.3)
        #expect(early < 1 && later < early && later > 0)
        #expect(AlbumFlowBrowsePolicy.dragSettle(from: 1, travelled: AlbumFlowBrowsePolicy.collapseDistance) == 0)
        #expect(AlbumFlowBrowsePolicy.dragSettle(from: 1, travelled: 3) == 0)
        #expect(AlbumFlowBrowsePolicy.dragSettle(from: 0, travelled: 0.1) == 0)
    }

    @Test("Long moves put the card back, slide, then pull the next one out")
    func longMovesAreStaged() {
        let short = AlbumFlowBrowsePolicy.motion(distance: 1, reduceMotion: false)
        #expect(short.collapse == 0 && short.expand == 0 && short.travel > 0)
        let long = AlbumFlowBrowsePolicy.motion(distance: 4, reduceMotion: false)
        #expect(long.collapse > 0 && long.expand > 0)
        #expect(long.travel > short.travel)
        #expect(AlbumFlowBrowsePolicy.motion(distance: 40, reduceMotion: false).travel <= 0.78)
        #expect(AlbumFlowBrowsePolicy.motion(distance: 4, reduceMotion: true).isInstant)
        #expect(AlbumFlowBrowsePolicy.motion(distance: 0, reduceMotion: false).isInstant)
    }

    @Test("Pulling the browsed card up follows the finger and commits past the threshold")
    func queueLiftFollowsAndCommits() {
        let side = 228.0
        let threshold = AlbumFlowBrowsePolicy.queueLiftThreshold(centerSide: side)
        #expect(threshold >= 44)
        #expect(AlbumFlowBrowsePolicy.queueLiftOffset(translation: -30, centerSide: side) == 30)
        #expect(AlbumFlowBrowsePolicy.queueLiftOffset(translation: 40, centerSide: side) == 0)
        let far = AlbumFlowBrowsePolicy.queueLiftOffset(translation: -threshold * 3, centerSide: side)
        #expect(far > threshold && far < threshold + side * 0.12)
        #expect(AlbumFlowBrowsePolicy.queueLiftCommits(translation: -threshold, predictedTranslation: -threshold, centerSide: side))
        #expect(AlbumFlowBrowsePolicy.queueLiftCommits(
            translation: -threshold * 0.5, predictedTranslation: -threshold * 3, centerSide: side
        ))
        #expect(!AlbumFlowBrowsePolicy.queueLiftCommits(
            translation: -threshold * 0.5, predictedTranslation: -threshold * 0.6, centerSide: side
        ))
        #expect(!AlbumFlowBrowsePolicy.queueLiftCommits(translation: 60, predictedTranslation: 200, centerSide: side))
    }
}
