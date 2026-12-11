import Foundation
import Testing
@testable import PrimuseKit

@Suite("Full screen artwork framing")
struct FullScreenArtworkFramingTests {
    typealias Framing = FullScreenArtworkFraming
    /// iPhone 15 竖屏:393 × 852。
    static let phoneAspect = 393.0 / 852.0

    @Test("A square cover without subjects stays centred")
    func noSubjectsKeepsTheCentre() {
        let focus = Framing.focus(imageWidth: 1000, imageHeight: 1000, windowAspect: Self.phoneAspect, subjects: .none)
        #expect(focus == .center)
    }

    @Test("A face near the edge pulls the window just far enough to keep it whole")
    func faceNearTheEdgeIsKept() throws {
        let face = LockScreenWallpaperRegion(x: 0.05, y: 0.3, width: 0.2, height: 0.25, confidence: 0.9)
        let focus = Framing.focus(
            imageWidth: 1200, imageHeight: 1200, windowAspect: Self.phoneAspect,
            subjects: LockScreenWallpaperSubjects(faces: [face])
        )
        #expect(focus.x < 0.5)
        #expect(focus.y == 0.5)
        // 看得见的那一段(占宽度 windowAspect)把整张脸放进去,并且没有往左挪过头。
        let half = Self.phoneAspect / 2
        #expect(focus.x - half <= face.x)
        #expect(focus.x + half >= face.x + face.width)
        #expect(focus.x - half >= 0)
        let window = Framing.window(side: 512, visibleWidth: 512 * Self.phoneAspect, visibleHeight: 512, focus: focus)
        #expect(window.minX <= face.x * 512)
        #expect(window.maxX >= (face.x + face.width) * 512)
    }

    @Test("A centred subject and a subject wider than the window keep the composition")
    func centredAndWideSubjects() {
        let centred = LockScreenWallpaperRegion(x: 0.4, y: 0.4, width: 0.2, height: 0.2, confidence: 1)
        #expect(Framing.focus(imageWidth: 800, imageHeight: 800, windowAspect: Self.phoneAspect,
                              subjects: LockScreenWallpaperSubjects(objects: [centred])) == .center)
        let wide = LockScreenWallpaperRegion(x: 0, y: 0.2, width: 0.9, height: 0.5, confidence: 1)
        let focus = Framing.focus(imageWidth: 800, imageHeight: 800, windowAspect: Self.phoneAspect,
                                  subjects: LockScreenWallpaperSubjects(objects: [wide]))
        // 主体比画面还宽:留在主体范围里、尽量靠正中。
        #expect(abs(focus.x - 0.5) < 0.000_001)
    }

    @Test("Rectangular covers and invalid sizes are left centred")
    func rectangularAndInvalidInputs() {
        let face = LockScreenWallpaperRegion(x: 0.0, y: 0.1, width: 0.15, height: 0.15, confidence: 1)
        let subjects = LockScreenWallpaperSubjects(faces: [face])
        #expect(Framing.focus(imageWidth: 900, imageHeight: 1200, windowAspect: Self.phoneAspect, subjects: subjects) == .center)
        #expect(Framing.focus(imageWidth: 0, imageHeight: 1200, windowAspect: Self.phoneAspect, subjects: subjects) == .center)
        #expect(Framing.focus(imageWidth: 1000, imageHeight: 1000, windowAspect: .nan, subjects: subjects) == .center)
        #expect(Framing.focus(imageWidth: 1000, imageHeight: 1000, windowAspect: 0, subjects: subjects) == .center)
    }

    @Test("A landscape window frames vertically")
    func landscapeWindowMovesVertically() {
        let face = LockScreenWallpaperRegion(x: 0.4, y: 0.02, width: 0.2, height: 0.2, confidence: 1)
        let focus = Framing.focus(imageWidth: 1000, imageHeight: 1000, windowAspect: 2,
                                  subjects: LockScreenWallpaperSubjects(faces: [face]))
        #expect(focus.x == 0.5)
        #expect(focus.y < 0.5)
    }

    @Test("The visible window stays inside the square and centres where there is no slack")
    func windowStaysInsideTheSquare() {
        let width = 512 * Self.phoneAspect
        let centred = Framing.window(side: 512, visibleWidth: width, visibleHeight: 512, focus: .center)
        #expect(abs(centred.midX - 256) < 0.000_001)
        #expect(centred.minY == 0)
        let left = Framing.window(side: 512, visibleWidth: width, visibleHeight: 512,
                                  focus: LockScreenWallpaperFocus(x: 0, y: 0.5))
        #expect(left.minX == 0)
        let right = Framing.window(side: 512, visibleWidth: width, visibleHeight: 512,
                                   focus: LockScreenWallpaperFocus(x: 1, y: 0.5))
        #expect(abs(right.maxX - 512) < 0.000_001)
        // 飞到方形的小封面:没有余地,不管取景点在哪都居中。
        let square = Framing.window(side: 512, visibleWidth: 512, visibleHeight: 512,
                                    focus: LockScreenWallpaperFocus(x: 0.1, y: 0.9))
        #expect(square == CGRect(x: 0, y: 0, width: 512, height: 512))
        let wider = Framing.window(side: 512, visibleWidth: 600, visibleHeight: 300,
                                   focus: LockScreenWallpaperFocus(x: 0.1, y: 0.5))
        #expect(wider.midX == 256)
        #expect(Framing.window(side: .nan, visibleWidth: 10, visibleHeight: 10, focus: .center) == .zero)
    }

    @Test("Moving the focus moves the window continuously as the window widens")
    func windowNarrowsContinuously() {
        let focus = LockScreenWallpaperFocus(x: 0.2, y: 0.5)
        var previous = Framing.window(side: 512, visibleWidth: 236, visibleHeight: 512, focus: focus).midX
        for step in 1...20 {
            let width = 236 + (512 - 236) * Double(step) / 20
            let midX = Framing.window(side: 512, visibleWidth: width, visibleHeight: 512, focus: focus).midX
            #expect(midX >= previous - 0.000_001)
            #expect(midX - previous < 20)
            previous = midX
        }
        #expect(abs(previous - 256) < 0.000_001)
    }
}

@Suite("Full screen artwork scrim")
struct FullScreenArtworkScrimTests {
    @Test("Floors keep text readable however faint the backdrop setting is")
    func floors() {
        let faint = FullScreenArtworkScrim(backdrop: PlayerBackdropScrim(topOpacity: 0, middleOpacity: 0.05, bottomOpacity: 0.1))
        #expect(faint.middleOpacity == FullScreenArtworkScrim.minimumMiddleOpacity)
        #expect(faint.bottomOpacity == FullScreenArtworkScrim.minimumBottomOpacity)
        let strong = FullScreenArtworkScrim(backdrop: PlayerBackdropScrim(topOpacity: 0.9, middleOpacity: 0.8, bottomOpacity: 0.99))
        #expect(strong.middleOpacity == 0.8)
        #expect(strong.bottomOpacity == 0.92)
        let inverted = FullScreenArtworkScrim(backdrop: PlayerBackdropScrim(topOpacity: 0, middleOpacity: 0.7, bottomOpacity: 0.6))
        #expect(inverted.bottomOpacity >= inverted.middleOpacity)
        let broken = FullScreenArtworkScrim(backdrop: PlayerBackdropScrim(topOpacity: .nan, middleOpacity: .nan, bottomOpacity: .infinity))
        #expect(broken.middleOpacity == FullScreenArtworkScrim.minimumMiddleOpacity)
        #expect(broken.bottomOpacity == FullScreenArtworkScrim.minimumBottomOpacity)
    }

    @Test("Bright covers get a stronger scrim in dark mode, dark covers in light mode")
    func followsCoverBrightness() {
        func scrim(isLight: Bool, luminance: Double) -> FullScreenArtworkScrim {
            FullScreenArtworkScrim(backdrop: PlayerBackdropScrimPolicy.scrim(
                isLight: isLight, strength: 0.7, usesIncreasedContrast: false, imageLuminance: luminance
            ))
        }
        #expect(scrim(isLight: false, luminance: 0.9).bottomOpacity > scrim(isLight: false, luminance: 0.1).bottomOpacity)
        #expect(scrim(isLight: true, luminance: 0.1).bottomOpacity > scrim(isLight: true, luminance: 0.9).bottomOpacity)
    }

    @Test("The gradient is clear above the title and rises smoothly to the bottom")
    func stopsRiseSmoothly() throws {
        let stops = FullScreenArtworkScrim.stops(contentTop: 0.64, middle: 0.4, bottom: 0.7)
        #expect(stops.first == .init(location: 0, opacity: 0))
        #expect(stops.last == .init(location: 1, opacity: 0.7))
        let atTitle = try #require(stops.first { abs($0.location - 0.64) < 0.000_001 })
        #expect(atTitle.opacity == 0.4)
        #expect(stops.contains { abs($0.location - (0.64 - FullScreenArtworkScrim.fadeLength)) < 0.000_001 && $0.opacity == 0 })
        for (previous, next) in zip(stops, stops.dropFirst()) {
            #expect(next.location >= previous.location)
            #expect(next.opacity >= previous.opacity)
            #expect((0...1).contains(next.location))
        }
    }

    @Test("Out-of-range inputs stay inside the unit range and a zero amount is fully clear")
    func clampsInputs() {
        for top in [-1.0, 0, 0.02, 0.99, 3, .nan] {
            let stops = FullScreenArtworkScrim.stops(contentTop: top, middle: 0.5, bottom: 0.8)
            #expect(stops.allSatisfy { (0...1).contains($0.location) && (0...1).contains($0.opacity) })
            for (previous, next) in zip(stops, stops.dropFirst()) {
                #expect(next.location >= previous.location)
            }
        }
        let clear = FullScreenArtworkScrim.stops(contentTop: 0.6, middle: 0, bottom: 0)
        #expect(clear.allSatisfy { $0.opacity == 0 })
        let clamped = FullScreenArtworkScrim.stops(contentTop: 0.6, middle: 2, bottom: .nan)
        #expect(clamped.allSatisfy { (0...1).contains($0.opacity) })
    }
}
