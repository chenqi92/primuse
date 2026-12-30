import CoreGraphics
import Testing
@testable import PrimuseKit

@Suite("Player overlay corner transitions")
struct PlayerOverlayMorphGeometryTests {
    private let container = CGSize(width: 390, height: 844)
    private let capsule = CGRect(x: 16, y: 694, width: 358, height: 56)

    @Test("没有独立封面时连续交接，不露空底；有独立封面时沿用原来的飞行节奏")
    func closingWithoutArtworkDoesNotCoverTheThumbnailWithAnEmptyCard() {
        for hasProbe in [false, true] {
            var previous: Double = 0
            for step in 0...100 {
                let pose = PlayerOverlayMorphGeometry(progress: CGFloat(step) / 100, offset: .zero,
                    capsule: capsule, container: container, hasCapsuleArtwork: hasProbe)
                let opacity = pose.surfaceOpacity(hasFlyingArtwork: false)
                #expect(opacity.content == 1)
                #expect(opacity.overall >= previous && opacity.overall - previous < 0.04)
                if step == 0 { #expect(opacity.overall == 0) }
                if step == 20 { #expect(opacity.overall > 0.3 && opacity.overall < 0.6) }
                if step == 100 { #expect(opacity.overall == 1) }
                let flight = pose.surfaceOpacity(hasFlyingArtwork: true)
                #expect(flight.content == pose.contentOpacity && flight.overall == pose.overallOpacity)
                previous = opacity.overall
            }
        }
    }

    @Test("Duo 横握时底部留白的回弹不改变整页高度，拖动仍然跟手")
    func expandedPhoneKeepsPlayerAtWindowHeight() {
        let window = CGSize(width: 951, height: 669)
        let bar = CGRect(x: 868, y: 410, width: 60, height: 150)
        for height: CGFloat in [669, 661, 650, 655.5, 668, 670, 669] {
            let size = PlayerOverlayMorphGeometry.canvasSize(
                proposed: CGSize(width: window.width, height: height),
                window: window, bottomInset: 34, isExpandedPhone: true
            )
            #expect(size == window)
            let page = PlayerOverlayMorphGeometry(progress: 1, offset: .zero, capsule: bar, container: size)
            #expect(page.clipHeight == window.height)
            #expect(page.transform == .identity)
            let drag = PlayerOverlayMorphGeometry(
                progress: 1, offset: CGSize(width: 0, height: 62), capsule: bar, container: size
            )
            #expect(drag.transform.ty == 62)
            #expect(!drag.coversContainerOpaque)
        }
    }

    @Test("窗口真实变化跟随新高度，旋转、非全窗和其他设备保留自己的尺寸")
    func canvasTracksWindowChangesWithoutStretchingOtherLayouts() {
        let proposed = CGSize(width: 951, height: 650)
        let landscape = CGSize(width: 951, height: 669)
        let portrait = CGSize(width: 669, height: 951)
        func canvas(_ size: CGSize, in window: CGSize, expanded: Bool = true, inset: CGFloat = 34) -> CGSize {
            PlayerOverlayMorphGeometry.canvasSize(
                proposed: size, window: window, bottomInset: inset, isExpandedPhone: expanded
            )
        }
        let resized = CGSize(width: 951, height: 660)
        #expect(canvas(proposed, in: resized) == resized)
        #expect(canvas(proposed, in: landscape, expanded: false) == proposed)
        #expect(canvas(proposed, in: landscape, inset: 0) == proposed)
        #expect(canvas(proposed, in: portrait) == proposed)
        let narrow = CGSize(width: 810, height: 650)
        #expect(canvas(narrow, in: landscape) == narrow)
        let shorter = CGSize(width: 951, height: 520)
        #expect(canvas(shorter, in: landscape) == shorter)
        let upright = CGSize(width: 669, height: 932)
        #expect(canvas(upright, in: portrait) == upright)
    }

    @Test("An exposed edge rounds during downward and leading-edge drags", arguments: [
        CGSize(width: 0, height: 60),
        CGSize(width: 60, height: 0),
        CGSize(width: -60, height: 0)
    ])
    func draggedSurfaceHasRoundedCorners(offset: CGSize) {
        let geometry = geometry(offset: offset)

        #expect(geometry.cornerRadius >= 28)
        #expect(geometry.cornerRadius <= 40)
        #expect(geometry.transform.tx == offset.width)
        #expect(geometry.transform.ty == offset.height)
        #expect(geometry.contentOpacity == 1)
    }

    @Test("Canceling a drag smoothly returns to an edge-to-edge surface")
    func canceledDragRestoresFullScreen() {
        var previousRadius: CGFloat = 40
        for distance in stride(from: 60.0, through: 0.0, by: -0.25) {
            let radius = geometry(offset: CGSize(width: 0, height: distance)).cornerRadius
            #expect(radius <= previousRadius)
            #expect(previousRadius - radius < 0.5)
            previousRadius = radius
        }
        #expect(geometry().cornerRadius == 0)
        #expect(geometry().transform == .identity)
    }

    @Test("Releasing a drag into collapse preserves the visible corner", arguments: [8.0, 20.0, 60.0, 180.0])
    func dismissalContinuesFromDraggedCorner(distance: Double) {
        let offset = CGSize(width: 0, height: distance)
        var previous = geometry(offset: offset)
        for progress in stride(from: 0.999, through: 0.85, by: -0.001) {
            let current = geometry(progress: progress, offset: offset)
            #expect(screenRadius(current) > 0)
            #expect(abs(screenRadius(current) - screenRadius(previous)) < 2)
            previous = current
        }
    }

    @Test("Expansion and collapse round the exposed surface even close to full screen")
    func morphRoundsBeforeSettling() {
        let nearlyExpanded = geometry(progress: 0.98)
        #expect(screenRadius(nearlyExpanded) > 5)

        let collapsed = geometry(progress: 0)
        #expect(abs(screenRadius(collapsed) - capsule.height / 2) < 0.001)
        #expect(collapsed.overallOpacity == 0)

        var previousRadius: CGFloat = 0
        for progress in stride(from: 1.0, through: 0.85, by: -0.001) {
            let radius = screenRadius(geometry(progress: progress))
            #expect(abs(radius - previousRadius) < 2)
            previousRadius = radius
        }
    }

    @Test("Upward spring overshoot covers the screen without rounded gaps", arguments: [0.0, -1.0, -20.0])
    func upwardBounceCoversScreen(offsetY: Double) {
        let geometry = geometry(offset: CGSize(width: 0, height: offsetY))
        #expect(geometry.cornerRadius < 0.001)
        #expect(abs(container.height * geometry.transform.d + geometry.transform.ty - container.height) < 0.001)
        #expect(self.geometry(progress: 1.02).cornerRadius == 0)
    }

    @Test("Portrait, landscape and tablet surfaces share the edge rounding behavior", arguments: [
        CGSize(width: 390, height: 844),
        CGSize(width: 844, height: 390),
        CGSize(width: 1024, height: 1366)
    ])
    func roundingAdaptsToContainer(size: CGSize) {
        let capsule = CGRect(x: 16, y: size.height - 150, width: size.width - 32, height: 56)
        let dragged = PlayerOverlayMorphGeometry(
            progress: 1, offset: CGSize(width: 0, height: 60), capsule: capsule, container: size
        )
        #expect(dragged.cornerRadius >= 28)
        let resting = PlayerOverlayMorphGeometry(progress: 1, offset: .zero, capsule: capsule, container: size)
        #expect(resting.cornerRadius == 0)
    }

    private func geometry(progress: CGFloat = 1, offset: CGSize = .zero) -> PlayerOverlayMorphGeometry {
        PlayerOverlayMorphGeometry(progress: progress, offset: offset, capsule: capsule, container: container)
    }

    private func screenRadius(_ geometry: PlayerOverlayMorphGeometry) -> CGFloat {
        geometry.cornerRadius * geometry.transform.a
    }

    private func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.001 && abs(a.minY - b.minY) < 0.001
            && abs(a.width - b.width) < 0.001 && abs(a.height - b.height) < 0.001
    }

    @Test("Glass capsules keep the cover inside the animated mask, including inline and mirrored layouts",
          arguments: [false, true], [false, true])
    func glassCapsuleFlight(inline: Bool, rightToLeft: Bool) {
        let bar = inline ? CGRect(x: 78, y: 754, width: 234, height: 48) : capsule
        let side: CGFloat = inline ? 32 : 30
        let inset: CGFloat = inline ? 12 : 16
        let x = rightToLeft ? bar.maxX - inset - side : bar.minX + inset
        let thumbnail = CGRect(x: x, y: bar.midY - side / 2, width: side, height: side)
        let cover = CGRect(x: 31, y: 120, width: 328, height: 328)
        func sample(_ drag: CGFloat, _ progress: CGFloat) -> (PlayerOverlayMorphGeometry, CGRect) {
            let pose = PlayerOverlayMorphGeometry(
                progress: progress, offset: CGSize(width: 0, height: drag),
                capsule: bar, container: container, hasCapsuleArtwork: true
            )
            return (pose, pose.artworkFlightFrame(source: thumbnail, destination: cover))
        }

        #expect(sample(0, 1).1 == cover)
        let held = sample(100, 1)
        #expect(!held.0.isFullWidthSheet && held.0.tracksCapsuleArtwork)
        #expect(abs(held.1.midY - cover.midY - 100) < 0.01)
        #expect(held.1.width < cover.width && held.1.width > cover.width * 0.94)
        #expect(held.0.recessionScale < 1 && held.0.recessionScale > 0.95)
        #expect(held.0.backdropOpacity > 0 && held.0.backdropOpacity < 0.2)
        #expect(held.0.contentOpacity == 1)
        let velocity = PlayerOverlayMorphGeometry.dismissalProgressVelocity(
            downwardSpeed: 1_800, remainingDistance: bar.minY - 100
        )
        let released = sample(100, 1 + velocity / 1_000)
        #expect(abs(released.0.transform.ty - held.0.transform.ty - 1.8) < 0.01)
        #expect(abs(released.1.midY - held.1.midY - 1.8) < 0.03)
        #expect(sample(0, 0.08).0.recessionScale == 1)
        #expect(sample(0, 0.08).0.grabberOpacity == 0)
        #expect(sample(bar.maxY + 40, 1).1 == thumbnail)

        for drag: CGFloat in [0, 64, 180, 360, 510, 625, 695, 800] {
            var previous = sample(drag, 1).1
            for step in (0..<100).reversed() {
                let (pose, frame) = sample(drag, CGFloat(step) / 100)
                let mask = CGRect(x: 0, y: 0, width: container.width, height: pose.clipHeight)
                    .applying(pose.transform).insetBy(dx: -0.01, dy: -0.01)
                #expect(mask.contains(frame), "drag=\(drag) step=\(step) \(frame) in \(mask)")
                #expect(frame.midY >= previous.midY - 0.001 && frame.midY <= thumbnail.midY + 0.001)
                #expect(frame.width <= previous.width + 0.001 && frame.width >= side)
                #expect(abs(frame.midX - thumbnail.midX) <= abs(previous.midX - thumbnail.midX) + 0.001)
                previous = frame
            }
            #expect(previous == thumbnail)
        }
    }

    @Test("A horizontal dismissal or upward rebound never peels the cover off its page",
          arguments: [CGSize(width: 105, height: 0), CGSize(width: -100, height: 0), CGSize(width: 0, height: -10)])
    func capsuleKeepsUnrelatedGestures(offset: CGSize) {
        let pose = PlayerOverlayMorphGeometry(progress: 1, offset: offset, capsule: capsule,
                                              container: container, hasCapsuleArtwork: true)
        #expect(!pose.tracksCapsuleArtwork)
        #expect(pose.transform == geometry(offset: offset).transform)
        #expect(pose.recessionScale == 1 && pose.backdropOpacity == 0)
    }

    // MARK: - Full-width bar (iOS 18)

    private let fullBar = CGRect(x: 0, y: 705, width: 390, height: 56)
    private let thumbnail = CGRect(x: 16, y: 718, width: 30, height: 30)
    private let artwork = CGRect(x: 31, y: 120, width: 328, height: 328)
    private let phone = PlayerOverlayMorphGeometry.Screen(topInset: 59, cornerRadius: 55)

    private func sheet(
        _ progress: CGFloat = 1, pull: CGFloat = 0, blend: CGFloat? = nil,
        screen: PlayerOverlayMorphGeometry.Screen = .init()
    ) -> PlayerOverlayMorphGeometry {
        PlayerOverlayMorphGeometry(progress: progress, offset: CGSize(width: 0, height: pull), capsule: fullBar,
                                   container: container, blend: blend, screen: screen)
    }

    /// The bottom edge of the card, which is also where the tab bar starts.
    private func cardBottom(_ geometry: PlayerOverlayMorphGeometry) -> CGFloat {
        geometry.transform.ty + geometry.clipHeight
    }

    @Test("Full-width mini-player bar grows into the player from its top edge while the page behind recedes")
    func fullWidthBarGrowsFromBar() {
        #expect(PlayerOverlayMorphGeometry.isFullWidthBar(capsule: fullBar, container: container))
        #expect(!PlayerOverlayMorphGeometry.isFullWidthBar(capsule: capsule, container: container))
        #expect(!geometry(progress: 0.5).isFullWidthSheet)
        #expect(!geometry(progress: 0.5).carriesStrip)
        #expect(geometry(progress: 0.5).cardOpacity == 1)

        let collapsed = sheet(0)
        #expect(collapsed.isFullWidthSheet)
        #expect(!collapsed.carriesStrip)
        #expect(collapsed.transform.ty == container.height)
        #expect(collapsed.overallOpacity == 0)
        #expect(collapsed.cardOpacity == 0)
        #expect(collapsed.cornerRadius == 0)
        #expect(collapsed.recessionScale == 1)
        #expect(collapsed.backdropOpacity == 0)

        // The first frames look exactly like the resting bar: same edges, its own material and content showing.
        let start = sheet(0.04)
        #expect(start.cardOpacity < 0.01)
        #expect(start.stripOpacity == 1)
        #expect(abs(cardBottom(start) - fullBar.maxY) < 0.001)

        var previous = sheet(0.0002)
        #expect(abs(previous.transform.ty - fullBar.minY) < 1)
        for step in 1...19 {
            let p = CGFloat(step) / 20
            let sample = sheet(p)
            #expect(sample.transform.a == 1)
            #expect(sample.transform.d == 1)
            #expect(sample.transform.tx == 0)
            #expect(sample.transform.ty < previous.transform.ty)
            #expect(sample.cardTop == sample.transform.ty)
            #expect(cardBottom(sample) >= cardBottom(previous) - 0.001)
            #expect(cardBottom(sample) >= fullBar.maxY - 0.001 && cardBottom(sample) <= container.height + 0.001)
            #expect(sample.contentScale == 1)
            #expect(sample.contentOpacity == 1)
            #expect(sample.cardFillOpacity == 0)
            #expect(sample.overallOpacity == 1)
            #expect(sample.cardOpacity >= previous.cardOpacity)
            #expect(sample.stripOpacity <= previous.stripOpacity || p <= 0.1)
            #expect(sample.roundsTopCornersOnly)
            #expect(sample.cornerRadius <= sample.recessionCornerRadius)
            #expect(sample.recessionScale < previous.recessionScale)
            #expect(sample.recessionScale >= 0.91)
            #expect(sample.recessionCornerRadius >= previous.recessionCornerRadius)
            #expect(sample.recessionTopInset > previous.recessionTopInset)
            #expect(sample.backdropOpacity > previous.backdropOpacity)
            previous = sample
        }
        // Near the top the player has fully taken over, and the bar's buttons are gone before they reach the status bar.
        #expect(sheet(0.86).cardOpacity >= 0.999)
        #expect(sheet(0.86).stripOpacity == 0)

        let settled = sheet()
        #expect(settled.transform == .identity)
        #expect(settled.cornerRadius == 0)
        #expect(settled.coversContainerOpaque)
        #expect(settled.backdropOpacity == 0)

        // Upward snap-back stretch keeps the bottom edge pinned to the bottom of the screen.
        let stretched = sheet(pull: -24)
        #expect(stretched.cornerRadius < 0.001)
        #expect(abs(container.height * stretched.transform.d + stretched.transform.ty - container.height) < 0.001)

        // Leading-edge horizontal swipe rounds both top and bottom exposed corners, only dims what it uncovers,
        // and leaves the bar where it is.
        func swipe(_ x: CGFloat) -> PlayerOverlayMorphGeometry {
            PlayerOverlayMorphGeometry(progress: 1, offset: CGSize(width: x, height: 0), capsule: fullBar, container: container)
        }
        #expect(!swipe(60).roundsTopCornersOnly)
        #expect(!swipe(60).carriesStrip)
        #expect(swipe(60).cornerRadius >= 35)
        #expect(swipe(300).backdropOpacity < swipe(60).backdropOpacity)
    }

    @Test("The card, its cover and its grabber follow the finger one to one, past the bar if that is where it goes")
    func pullFollowsFinger() {
        for distance in stride(from: CGFloat(2), through: 780, by: 2) {
            let pulled = sheet(pull: distance, blend: 0)
            #expect(pulled.transform.ty == distance && pulled.cardTop == distance)
            #expect(pulled.artworkFlightFrame(source: thumbnail, destination: artwork) == artwork.offsetBy(dx: 0, dy: distance))
            #expect(pulled.cardOpacity == 1 && pulled.stripOpacity == 0)
            #expect(pulled.grabberOpacity == 1 && pulled.artworkEmphasis == 1 && pulled.artworkProgress == 1)
            #expect(!pulled.carriesArtworkAboveCard)
            // Nothing shows below the card: it reaches the bottom of the screen until it is let go.
            #expect(cardBottom(pulled) >= container.height - 0.001)
        }
    }

    @Test("The page behind keeps moving by the same amount for every point of the pull")
    func pageBehindMovesLinearly() {
        func inset(_ pull: CGFloat) -> CGFloat { sheet(pull: pull, blend: 0, screen: phone).recessionTopInset }
        func scale(_ pull: CGFloat) -> CGFloat { sheet(pull: pull, blend: 0, screen: phone).recessionScale }
        let insetStep = inset(10) - inset(20)
        let scaleStep = scale(20) - scale(10)
        #expect(insetStep > 0.8 && scaleStep > 0.001)
        for pull in stride(from: CGFloat(10), through: 690, by: 10) {
            #expect(abs(inset(pull) - inset(pull + 10) - insetStep) < 0.001)
            #expect(abs(scale(pull + 10) - scale(pull) - scaleStep) < 0.000_001)
        }
        // Fully open, the page's top edge sits right below the Dynamic Island.
        #expect(abs(inset(0.001) - 59) < 0.01)
        #expect(scale(fullBar.minY) == 1 && inset(fullBar.minY) == 0)
        // Without a top safe area there is still a visible gap.
        #expect(sheet(pull: 0.001, blend: 0).recessionTopInset > 17)
    }

    @Test("The card's corners match the screen from the first point of the pull and square off at the bar")
    func cornersFollowScreen() {
        #expect(sheet(screen: phone).cornerRadius == 0)
        var previous = sheet(pull: 1, blend: 0, screen: phone)
        #expect(previous.cornerRadius > 54 && previous.cornerRadius <= 55)
        #expect(abs(previous.recessionCornerRadius - 55 * previous.recessionScale) < 0.001)
        for pull in stride(from: CGFloat(10), through: 700, by: 10) {
            let sample = sheet(pull: pull, blend: 0, screen: phone)
            #expect(sample.cornerRadius < previous.cornerRadius)
            #expect(sample.roundsTopCornersOnly)
            previous = sample
        }
        #expect(sheet(pull: fullBar.minY, blend: 1, screen: phone).cornerRadius == 0)
        // Square screens ease into a soft corner instead of starting from one.
        #expect(sheet(pull: 1, blend: 0).cornerRadius < 1)
        #expect(sheet(pull: 180, blend: 0).cornerRadius > 30)
        #expect(sheet(pull: fullBar.minY, blend: 1).cornerRadius == 0)
        let sideways = PlayerOverlayMorphGeometry(progress: 1, offset: CGSize(width: 4, height: 0), capsule: fullBar,
                                                  container: container, blend: 0, screen: phone)
        #expect(sideways.cornerRadius == 55 && !sideways.roundsTopCornersOnly)
    }

    @Test("Turning into the bar depends only on the blend, not on where the card happens to be",
          arguments: [0.0, 0.2, 0.5, 0.8, 1.0])
    func blendIsIndependentOfPosition(blend: CGFloat) {
        let reference = sheet(pull: 420, blend: blend)
        for pull: CGFloat in [420, 560, 640, 705, 740] {
            let sample = sheet(pull: pull, blend: blend)
            #expect(sample.cardOpacity == reference.cardOpacity)
            #expect(sample.grabberOpacity == reference.grabberOpacity)
            #expect(sample.artworkProgress == reference.artworkProgress)
            let frame = sample.artworkFlightFrame(source: thumbnail, destination: artwork)
            let expected = reference.artworkFlightFrame(source: thumbnail, destination: artwork)
            #expect(near(frame, expected.offsetBy(dx: 0, dy: pull - 420)))
        }
    }

    @Test("Released, the card turns into the bar as one piece", arguments: [false, true])
    func releaseTurnsCardIntoBar(rightToLeft: Bool) {
        let small = rightToLeft ? CGRect(x: 344, y: 718, width: 30, height: 30) : thumbnail
        var previous = sheet(pull: 420, blend: 0)
        var lastFrame = previous.artworkFlightFrame(source: small, destination: artwork)
        for step in 1...100 {
            let sample = sheet(pull: 420, blend: CGFloat(step) / 100)
            let frame = sample.artworkFlightFrame(source: small, destination: artwork)
            #expect(sample.cardOpacity <= previous.cardOpacity)
            #expect(sample.stripOpacity >= previous.stripOpacity)
            #expect(sample.carriesArtworkAboveCard)
            #expect(cardBottom(sample) <= cardBottom(previous) + 0.001)
            // The cover shrinks toward the thumbnail riding the card's top edge and never leaves the card.
            #expect(frame.width <= lastFrame.width && frame.width >= small.width)
            #expect(abs(frame.midX - small.midX) <= abs(lastFrame.midX - small.midX) + 0.001)
            #expect(frame.minY >= sample.cardTop)
            previous = sample
            lastFrame = frame
        }
        // The buttons are up within the first tenth, long before the card itself changes.
        #expect(sheet(pull: 420, blend: 0.1).stripOpacity > 0.99)
        #expect(sheet(pull: 420, blend: 0.15).cardOpacity == 1)
        // The cover is already on the thumbnail when the last bit of the card disappears.
        #expect(sheet(pull: 420, blend: 0.97).artworkFlightFrame(source: small, destination: artwork)
            == small.offsetBy(dx: 0, dy: 420 - fullBar.minY))
        let landed = sheet(pull: fullBar.minY, blend: 1)
        #expect(landed.artworkFlightFrame(source: small, destination: artwork) == small)
        #expect(landed.cardOpacity == 0 && landed.stripOpacity == 1)
        #expect(landed.cardTop == fullBar.minY && abs(cardBottom(landed) - fullBar.maxY) < 0.001)
        #expect(landed.recessionScale == 1 && landed.recessionTopInset == 0 && landed.backdropOpacity == 0)
    }

    @Test("Overshooting the bar pushes the tab bar along instead of sliding over it", arguments: [8.0, 30.0, 60.0])
    func overshootPushesTabBar(distance: CGFloat) {
        let rest = sheet(pull: fullBar.minY, blend: 1)
        let past = sheet(pull: fullBar.minY + distance, blend: 1)
        #expect(past.cardTop == fullBar.minY + distance)
        #expect(abs(cardBottom(past) - cardBottom(rest) - distance) < 0.001)
        #expect(past.sheetExpansion == 0 && past.recessionScale == 1)
        // While the tab bar is still out of sight the card simply reaches the bottom of the screen.
        #expect(abs(cardBottom(sheet(pull: fullBar.minY + distance, blend: 0)) - container.height) < 0.001)
    }

    @Test("The artwork flies from the mini-player thumbnail to the player artwork and stays inside the rising card")
    func artworkFlightFollowsProgress() {
        #expect(sheet(0).artworkFlightFrame(source: thumbnail, destination: artwork) == thumbnail)
        #expect(sheet(1).artworkFlightFrame(source: thumbnail, destination: artwork) == artwork)
        #expect(PlayerOverlayMorphGeometry.artworkFlightCornerRadius(progress: 0, source: 6, destination: 14) == 6)
        #expect(PlayerOverlayMorphGeometry.artworkFlightCornerRadius(progress: 1, source: 6, destination: 14) == 14)
        #expect(sheet(1).grabberOpacity == 1 && sheet(1).artworkEmphasis == 1)
        #expect(sheet(0.3).grabberOpacity == 0 && sheet(0.1).artworkEmphasis == 0)
        #expect(geometry(progress: 0.05).grabberOpacity == 1)

        var previous = thumbnail
        for step in 1...100 {
            let card = sheet(CGFloat(step) / 100)
            let flight = card.artworkFlightFrame(source: thumbnail, destination: artwork)
            #expect(flight.midX >= previous.midX - 0.001)
            #expect(flight.minX >= 0 && flight.maxX <= container.width)
            #expect(flight.midY <= previous.midY + 0.001)
            #expect(flight.width >= previous.width)
            #expect(flight.minY >= card.cardTop - 0.001)
            #expect(flight.maxY <= container.height)
            previous = flight
        }
    }
}
