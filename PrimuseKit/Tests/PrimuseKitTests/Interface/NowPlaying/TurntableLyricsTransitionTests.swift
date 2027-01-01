import CoreGraphics
import Testing
@testable import PrimuseKit

@Suite("From the record to the lyrics")
struct TurntableLyricsTransitionTests {
    typealias Style = TurntableLyricsTransitionStyle
    typealias Choreography = TurntableLyricsChoreography

    private let geometry = TurntableLyricsGeometry(
        discCenter: CGPoint(x: 178, y: 299), discRadius: 149.5, labelRadius: 55,
        compactRect: CGRect(x: 24, y: 62, width: 54, height: 54), compactCornerRadius: 9,
        pageWidth: 390, lyricsBottom: 600
    )

    @Test("The stored choice reads back, and anything unknown is the recommended one")
    func storedValue() {
        for style in Style.allCases { #expect(Style(storedValue: style.rawValue) == style) }
        #expect(Style(storedValue: nil) == .groove)
        #expect(Style(storedValue: "spin") == .groove)
        #expect(!Style.storageKey.contains("."))
    }

    @Test("It starts as the record on the deck and ends as the small cover above the lyrics", arguments: Style.allCases)
    func endpoints(style: Style) {
        let start = Choreography.frame(style: style, progress: 0, geometry: geometry)
        #expect(start.disc == .init(center: geometry.discCenter))
        #expect(start.arm == .init(park: 0, opacity: 1))
        #expect(!start.cover.isVisible, "The label is still on the record.")
        #expect(start.lyrics.opacity == 0)

        let end = Choreography.frame(style: style, progress: 1, geometry: geometry)
        #expect(end.cover.isVisible)
        #expect(abs(end.cover.center.x - geometry.compactRect.midX) < 0.01)
        #expect(abs(end.cover.center.y - geometry.compactRect.midY) < 0.01)
        #expect(abs(end.cover.side - 54) < 0.01)
        #expect(abs(end.cover.cornerRatio * end.cover.side - 9) < 0.01)
        #expect(abs(end.cover.spin) < 0.0001 && abs(end.cover.tilt) < 0.0001)
        #expect(end.lyrics == .settled)
        #expect(end.arm.opacity == 0)
        #expect(style == .horizon ? end.disc.opacity > 0.3 : end.disc.opacity == 0)
        #expect(Choreography.frame(style: style, progress: .nan, geometry: geometry) == start)
        #expect(Choreography.frame(style: style, progress: 3, geometry: geometry) == end)
    }

    @Test("Nothing jumps from one frame to the next", arguments: Style.allCases)
    func continuity(style: Style) {
        // A full run at 120 frames per second.
        let frames = Int(style.duration * 120)
        var last = Choreography.frame(style: style, progress: 0, geometry: geometry)
        for index in 1 ... frames {
            let next = Choreography.frame(style: style, progress: Double(index) / Double(frames), geometry: geometry)
            let label = "\(style.rawValue) at \(index)/\(frames)"
            #expect(hypot(next.disc.center.x - last.disc.center.x, next.disc.center.y - last.disc.center.y) < 26, "\(label)")
            #expect(abs(next.disc.scaleX - last.disc.scaleX) < 0.12, "\(label)")
            #expect(abs(next.disc.opacity - last.disc.opacity) < 0.2, "\(label)")
            #expect(abs(next.disc.keep - last.disc.keep) < 0.05, "\(label)")
            #expect(abs(next.arm.park - last.arm.park) < 0.2, "\(label)")
            if last.cover.isVisible {
                #expect(hypot(next.cover.center.x - last.cover.center.x, next.cover.center.y - last.cover.center.y) < 16, "\(label)")
                #expect(abs(next.cover.side - last.cover.side) < 14, "\(label)")
            } else if next.cover.isVisible {
                // It takes over exactly where the label was.
                #expect(hypot(next.cover.center.x - geometry.discCenter.x, next.cover.center.y - geometry.discCenter.y) < 3, "\(label)")
                #expect(abs(next.cover.side - geometry.labelRadius * 2) < 8, "\(label)")
                #expect(next.cover.cornerRatio > 0.49 && next.cover.spin > 0.99, "\(label)")
            }
            #expect(abs(next.lyrics.offsetY - last.lyrics.offsetY) < 8, "\(label)")
            last = next
        }
    }

    @Test("The record that stays behind the lyrics keeps clear of the controls")
    func horizonStaysAboveTheControls() {
        let rest = Choreography.horizonRest(geometry)
        let top = rest.center.y - geometry.discRadius * rest.scale * Choreography.horizonFlatness
        #expect(top > geometry.compactRect.maxY && top < geometry.lyricsBottom - 60)
        #expect(geometry.discRadius * rest.scale > geometry.pageWidth, "No edge of the record shows at the sides.")
    }

    @Test("Each groove goes to one line, the inner ones to the upper lines, and never more than a screenful")
    func grooves() throws {
        let lines = (0 ..< 7).map {
            TurntableLyricLine(centerX: 120, y: 190 + CGFloat($0) * 58, width: 200, isActive: $0 == 2)
        }
        let strands = TurntableGroovePlan.strands(for: lines.shuffled(), geometry: geometry)
        #expect(strands.count == 7 * TurntableGroovePlan.strandsPerLine)
        let middles = strands.filter { $0.weight == 1 }.sorted { $0.target.y < $1.target.y }
        #expect(middles.map(\.target.y) == lines.map(\.y))
        #expect(middles.map(\.radius) == middles.map(\.radius).sorted(), "Lines that open in another order would cross.")
        // Arcs that open both ways close around the cover like an eye.
        #expect(strands.allSatisfy { abs($0.anchor.y - geometry.discCenter.y - $0.radius) < 0.01 })
        #expect(strands.allSatisfy { $0.radius <= geometry.discRadius && $0.radius > geometry.labelRadius })
        #expect(middles.filter { $0.endWidth > 2 }.map(\.target.y) == [lines[2].y])
        #expect(TurntableGroovePlan.strands(for: [], geometry: geometry).isEmpty)
        let many = (0 ..< 40).map { TurntableLyricLine(centerX: 120, y: CGFloat($0) * 20, width: 100, isActive: false) }
        #expect(TurntableGroovePlan.strands(for: many, geometry: geometry).count
            == TurntableGroovePlan.maximumLines * TurntableGroovePlan.strandsPerLine)
    }

    @Test("The names wait for the cover to pass")
    func paneTiming() {
        for style in Style.allCases {
            for isLyricsPane in [true, false] {
                let fade = style.paneFadeIn(isLyricsPane: isLyricsPane)
                #expect(fade.delay > 0.3 && fade.delay + fade.duration < style.duration + 0.15)
            }
        }
    }
}
