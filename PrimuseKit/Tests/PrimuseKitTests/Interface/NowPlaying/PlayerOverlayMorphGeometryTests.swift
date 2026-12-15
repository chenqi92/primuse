import CoreGraphics
import Testing
@testable import PrimuseKit

@Suite("Player overlay corner transitions")
struct PlayerOverlayMorphGeometryTests {
    private let container = CGSize(width: 390, height: 844)
    private let capsule = CGRect(x: 16, y: 694, width: 358, height: 56)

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
            downwardSpeed: 1_800, remainingDistance: bar.minY - 100, fullWidth: false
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

    @Test("Full-width mini-player bar grows into the player from its top edge while the page behind recedes")
    func fullWidthBarGrowsFromBar() {
        let fullBar = CGRect(x: 0, y: 705, width: 390, height: 56)
        #expect(PlayerOverlayMorphGeometry.isFullWidthBar(capsule: fullBar, container: container))
        #expect(!PlayerOverlayMorphGeometry.isFullWidthBar(capsule: capsule, container: container))
        #expect(!geometry(progress: 0.5).isFullWidthSheet)
        #expect(geometry(progress: 0.5).cardOpacity == 1)
        #expect(geometry(progress: 0.5).backgroundOpacity == 0)

        let collapsed = PlayerOverlayMorphGeometry(progress: 0, offset: .zero, capsule: fullBar, container: container)
        #expect(collapsed.isFullWidthSheet)
        #expect(collapsed.transform.ty == container.height)
        #expect(collapsed.overallOpacity == 0)
        #expect(collapsed.cardOpacity == 0)
        #expect(collapsed.backgroundOpacity == 0)
        #expect(collapsed.cornerRadius == 0)
        #expect(collapsed.recessionScale == 1)
        #expect(collapsed.backdropOpacity == 0)

        // The card takes over the bar before the receding page shows, so the real bar never flashes away.
        let handoff = PlayerOverlayMorphGeometry(progress: 0.04, offset: .zero, capsule: fullBar, container: container)
        #expect(abs(handoff.cardOpacity - 0.5) < 0.001)
        #expect(handoff.backgroundOpacity == 0)
        #expect(handoff.recessionScale == 1)
        #expect(abs(handoff.clipHeight + handoff.transform.ty - fullBar.maxY) < 0.001)

        var previous = PlayerOverlayMorphGeometry(progress: 0.0002, offset: .zero, capsule: fullBar, container: container)
        #expect(abs(previous.transform.ty - fullBar.minY) < 1)
        for step in 1...19 {
            let p = CGFloat(step) / 20
            let sample = PlayerOverlayMorphGeometry(progress: p, offset: .zero, capsule: fullBar, container: container)
            #expect(sample.transform.a == 1)
            #expect(sample.transform.d == 1)
            #expect(sample.transform.tx == 0)
            #expect(sample.transform.ty < previous.transform.ty)
            #expect(sample.transform.ty <= fullBar.minY)
            let bottom = sample.clipHeight + sample.transform.ty
            #expect(bottom >= fullBar.maxY && bottom <= container.height + 0.001)
            if p >= 0.2 { #expect(abs(bottom - container.height) < 0.001) }
            #expect(sample.contentScale == 1)
            #expect(sample.contentOpacity == 1)
            #expect(sample.cardFillOpacity == 0)
            #expect(sample.overallOpacity == 1)
            #expect(sample.cardOpacity >= previous.cardOpacity)
            if p >= 0.1 { #expect(sample.cardOpacity == 1) }
            #expect(sample.roundsTopCornersOnly)
            #expect(sample.cornerRadius <= sample.recessionCornerRadius)
            #expect(sample.recessionScale <= previous.recessionScale)
            if p >= 0.1 { #expect(sample.recessionScale < previous.recessionScale) }
            #expect(sample.recessionScale >= 0.88)
            #expect(sample.recessionCornerRadius >= previous.recessionCornerRadius)
            #expect(sample.recessionCornerRadius <= 40)
            #expect(sample.recessionTopInset >= previous.recessionTopInset)
            if p >= 0.2 {
                #expect(sample.backgroundOpacity == 1)
                #expect(sample.backdropOpacity > 0)
            }
            previous = sample
        }

        // The card's top corners and the receding page's top corners share one radius.
        let rising = PlayerOverlayMorphGeometry(progress: 0.6, offset: .zero, capsule: fullBar, container: container)
        #expect(rising.cornerRadius > 30)
        #expect(abs(rising.cornerRadius - rising.recessionCornerRadius) < 0.01)

        let settled = PlayerOverlayMorphGeometry(progress: 1, offset: .zero, capsule: fullBar, container: container)
        #expect(settled.transform == .identity)
        #expect(settled.cornerRadius == 0)
        #expect(settled.coversContainerOpaque)
        #expect(settled.backdropOpacity == 0)
        #expect(settled.backgroundOpacity == 0)

        // Interactive vertical drag -> release into collapse stays continuous and lands on the bar's top edge.
        let dragOffset = CGSize(width: 0, height: 180)
        let dragged = PlayerOverlayMorphGeometry(progress: 1, offset: dragOffset, capsule: fullBar, container: container)
        #expect(dragged.backgroundOpacity == 1)
        #expect(dragged.recessionScale < 0.9)
        #expect(dragged.recessionCornerRadius >= 30)
        #expect(dragged.cornerRadius == dragged.recessionCornerRadius)
        #expect(dragged.recessionTopInset > 10)
        var last = dragged
        for progress in stride(from: 0.999, through: 0.05, by: -0.005) {
            let current = PlayerOverlayMorphGeometry(progress: progress, offset: dragOffset, capsule: fullBar, container: container)
            #expect(current.transform.ty > last.transform.ty)
            #expect(current.transform.ty - last.transform.ty < 5)
            #expect(abs(screenRadius(current) - screenRadius(last)) < 2)
            #expect(abs(current.backdropOpacity - last.backdropOpacity) < 0.01)
            #expect(abs(current.recessionScale - last.recessionScale) < 0.002)
            #expect(current.transform.ty + current.clipHeight >= fullBar.maxY - 0.001)
            #expect(current.contentScale == 1)
            last = current
        }
        let landing = PlayerOverlayMorphGeometry(progress: 0.001, offset: dragOffset, capsule: fullBar, container: container)
        #expect(abs(landing.transform.ty - fullBar.minY) < 1)
        #expect(landing.cardOpacity < 0.01)

        // A pulled-down card turns translucent on its way to the bar, so the real bar and tab bar show through;
        // the same height reached by a tap-to-collapse still covers the bar.
        let fading = PlayerOverlayMorphGeometry(progress: 0.2, offset: dragOffset, capsule: fullBar, container: container)
        #expect(fading.cardOpacity > 0.3 && fading.cardOpacity < 0.8)
        let tapped = PlayerOverlayMorphGeometry(progress: fading.sheetExpansion, offset: .zero, capsule: fullBar,
                                                container: container)
        #expect(tapped.cardOpacity == 1)

        // Upward snap-back stretch keeps the bottom edge pinned to the bottom of the screen.
        let stretched = PlayerOverlayMorphGeometry(progress: 1, offset: CGSize(width: 0, height: -24), capsule: fullBar, container: container)
        #expect(stretched.cornerRadius < 0.001)
        #expect(abs(container.height * stretched.transform.d + stretched.transform.ty - container.height) < 0.001)

        // Leading-edge horizontal swipe rounds both top and bottom exposed corners and only dims what it uncovers.
        let leadingSwipe = PlayerOverlayMorphGeometry(progress: 1, offset: CGSize(width: 60, height: 0), capsule: fullBar, container: container)
        #expect(!leadingSwipe.roundsTopCornersOnly)
        #expect(leadingSwipe.cornerRadius >= 35)
        let fartherSwipe = PlayerOverlayMorphGeometry(progress: 1, offset: CGSize(width: 300, height: 0), capsule: fullBar, container: container)
        #expect(fartherSwipe.backdropOpacity < leadingSwipe.backdropOpacity)
    }

    @Test("Pulls carry the full-size cover with the card and only turn it toward the thumbnail on release",
          arguments: [false, true])
    func pullThenRelease(rightToLeft: Bool) {
        let bar = CGRect(x: 0, y: 705, width: 390, height: 56)
        let thumbnail = CGRect(x: rightToLeft ? 344 : 16, y: 718, width: 30, height: 30)
        let artwork = CGRect(x: 31, y: 120, width: 328, height: 328)
        func frame(_ drag: CGFloat, _ progress: CGFloat = 1) -> CGRect {
            PlayerOverlayMorphGeometry(progress: progress, offset: CGSize(width: 0, height: drag),
                                       capsule: bar, container: container)
                .artworkFlightFrame(source: thumbnail, destination: artwork)
        }
        for distance: CGFloat in [15, 64, 100, 180, 64, 0] {
            let held = frame(distance)
            #expect(abs(held.midY - artwork.midY - distance) < 0.01)
            #expect(abs(held.midX - artwork.midX) < 0.01)
            #expect(held.size == artwork.size)
        }
        // Right after release the cover heads for the thumbnail and keeps roughly the card's downward pace.
        let release = frame(180)
        let next = frame(180, 0.999)
        #expect(abs(next.midX - thumbnail.midX) < abs(release.midX - thumbnail.midX))
        let cardStep = (bar.minY - 180) * 0.001
        #expect(next.midY - release.midY > cardStep * 0.6 && next.midY - release.midY < cardStep * 1.2)
        let halfway = frame(180, 0.5)
        #expect(abs(halfway.midX - thumbnail.midX) < abs(release.midX - thumbnail.midX))
        #expect(halfway.midY > release.midY && halfway.midY < thumbnail.midY)
        #expect(halfway.width < release.width && halfway.width > thumbnail.width)
        for distance: CGFloat in [180, 780] {
            let pull = PlayerOverlayMorphGeometry.sheetPull(distance, barTop: bar.minY)
            let handoff = PlayerOverlayMorphGeometry.stripHandoff * bar.minY / (bar.minY - pull.offset)
            #expect(frame(distance).size == artwork.size)
            #expect(near(frame(distance, handoff), thumbnail))
            #expect(frame(distance, 0.05) == thumbnail)
            #expect(frame(distance, 0.01) == thumbnail)
        }
    }

    @Test("Dragging keeps the cover full size in its place on the card, however deep the pull")
    func deepDrag() {
        let bar = CGRect(x: 0, y: 705, width: 390, height: 56)
        let thumbnail = CGRect(x: 16, y: 718, width: 30, height: 30)
        let artwork = CGRect(x: 31, y: 120, width: 328, height: 328)
        var last = artwork
        for distance in stride(from: CGFloat(2), through: 780, by: 2) {
            let geometry = PlayerOverlayMorphGeometry(
                progress: 1, offset: CGSize(width: 0, height: distance), capsule: bar, container: container
            )
            let frame = geometry.artworkFlightFrame(source: thumbnail, destination: artwork)
            #expect(geometry.artworkProgress == 1)
            #expect(frame.midY >= last.midY && frame.midY <= last.midY + 2.001)
            #expect(frame.midX == artwork.midX && frame.size == artwork.size)
            #expect(abs(frame.minY - geometry.transform.ty - artwork.minY) < 0.001)
            #expect(geometry.grabberOpacity == 1 && geometry.artworkEmphasis == 1)
            #expect(frame.minY >= geometry.transform.ty && frame.maxY <= container.height)
            last = frame
        }
        #expect(last.midY < thumbnail.midY && last.midY > artwork.midY + 300)
    }

    @Test("Releasing a long pull preserves the card's actual speed", arguments: [120.0, 300.0, 500.0])
    func pullVelocity(distance: Double) {
        let bar = CGRect(x: 0, y: 705, width: 390, height: 56)
        let pull = PlayerOverlayMorphGeometry.sheetPull(distance, barTop: bar.minY)
        let velocity = PlayerOverlayMorphGeometry.dismissalProgressVelocity(
            downwardSpeed: 1600 * pull.slope, remainingDistance: bar.minY - pull.offset, fullWidth: true
        )
        func top(_ offset: Double, _ progress: Double) -> CGFloat {
            PlayerOverlayMorphGeometry(progress: progress, offset: CGSize(width: 0, height: offset),
                                       capsule: bar, container: container).transform.ty
        }
        let held = top(distance, 1)
        let before = held - top(distance - 0.16, 1)
        let after = top(distance, 1 + velocity * 0.0001) - held
        #expect(abs(before - after) < 0.001 && after > 0)
    }

    @Test("The artwork flies from the mini-player thumbnail to the player artwork and stays inside the rising card")
    func artworkFlightFollowsProgress() {
        let fullBar = CGRect(x: 0, y: 705, width: 390, height: 56)
        let thumbnail = CGRect(x: 16, y: fullBar.midY - 15, width: 30, height: 30)
        let artwork = CGRect(x: 31, y: 120, width: 328, height: 328)

        func sheet(_ t: CGFloat, drag: CGFloat = 0) -> PlayerOverlayMorphGeometry {
            PlayerOverlayMorphGeometry(progress: t, offset: CGSize(width: 0, height: drag),
                                       capsule: fullBar, container: container)
        }
        #expect(sheet(0).artworkFlightFrame(source: thumbnail, destination: artwork) == thumbnail)
        #expect(sheet(1).artworkFlightFrame(source: thumbnail, destination: artwork) == artwork)
        let half = sheet(0.5).artworkFlightFrame(source: thumbnail, destination: artwork)
        #expect(abs(half.width - (thumbnail.width + artwork.width) / 2) < 0.001)
        #expect(PlayerOverlayMorphGeometry.artworkFlightCornerRadius(progress: 0, source: 6, destination: 14) == 6)
        #expect(PlayerOverlayMorphGeometry.artworkFlightCornerRadius(progress: 1, source: 6, destination: 14) == 14)

        let handoff = sheet(0.06)
        #expect(handoff.clipHeight + handoff.transform.ty > fullBar.maxY)
        #expect(handoff.cardOpacity > 0 && handoff.cardOpacity < 1)
        #expect(sheet(0.01).cardOpacity == 0)
        #expect(handoff.artworkFlightFrame(source: thumbnail, destination: artwork) == thumbnail)
        #expect(handoff.grabberOpacity == 0 && handoff.artworkEmphasis == 0)
        #expect(sheet(1).grabberOpacity == 1 && sheet(1).artworkEmphasis == 1)
        #expect(geometry(progress: 0.05).grabberOpacity == 1)
        #expect(sheet(1, drag: 64).grabberOpacity == 1)
        // The grabber rides the dragged card and only fades as the released card reaches the bar.
        #expect(sheet(1, drag: 320).grabberOpacity == 1)
        #expect(sheet(0.6, drag: 320).grabberOpacity == 1)
        #expect(sheet(0.05, drag: 320).grabberOpacity == 0)
        #expect(sheet(0.5).grabberOpacity == 0)
        let beyondBar = sheet(1, drag: 780)
        #expect(beyondBar.transform.ty < fullBar.minY && beyondBar.cardOpacity == 1)
        #expect(beyondBar.recessionScale < 1 && beyondBar.backdropOpacity > 0)

        // The released cover stays within the visible card even when it is drawn above the fading card.
        for drag: CGFloat in [0, 64, 180, 480, 650, 705, 780] {
            let held = artwork.offsetBy(dx: 0, dy: sheet(1, drag: drag).transform.ty)
            var previous = thumbnail
            for step in 1...100 {
                let card = sheet(CGFloat(step) / 100, drag: drag)
                let flight = card.artworkFlightFrame(source: thumbnail, destination: artwork)
                #expect(flight.midX >= previous.midX - 0.001)
                #expect(flight.minX >= 0 && flight.maxX <= container.width)
                #expect(flight.minY >= card.transform.ty - 0.001)
                #expect(flight.maxY <= container.height)
                #expect(flight.maxY <= card.transform.ty + card.clipHeight + 0.001)
                #expect(flight.midY <= previous.midY + 0.001)
                #expect(abs(flight.midY - held.midY) <= abs(previous.midY - held.midY) + 0.001)
                #expect(flight.width >= previous.width)
                previous = flight
            }
        }
    }
}
