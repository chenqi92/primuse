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

    /// 深色外观、「背景浓淡」最鲜艳、封面下半部很亮(白、亮黄、浅粉):艺人那一行 ≥3:1、歌名 ≥4.5:1。
    @Test("Bright covers keep the artist line at 3:1 and the title at 4.5:1 even at the most vivid setting")
    func brightCoversStayLegible() {
        typealias Scrim = FullScreenArtworkScrim
        typealias RGB = ThemeAccentContrastPolicy.RGB
        let covers: [RGB] = [
            .white,
            RGB(red: 1, green: 0.9, blue: 0.2),
            RGB(red: 1, green: 1, blue: 0),
            RGB(red: 1, green: 0.8, blue: 0.85),
            RGB(red: 0.3, green: 0.95, blue: 0.95),
            RGB(red: 0.8, green: 0.8, blue: 0.8),
        ]
        for strength in [0.7, 1.0] {
            for cover in covers {
                let luminance = ThemeAccentContrastPolicy.relativeLuminance(of: cover)
                let scrim = Scrim(backdrop: PlayerBackdropScrimPolicy.scrim(
                    isLight: false, strength: strength, usesIncreasedContrast: false, imageLuminance: luminance
                ), isLight: false, lowerLuminance: luminance)
                let artist = Scrim.textContrast(
                    ink: .dark, cover: cover, scrim: scrim.middleOpacity, textOpacity: Scrim.Ink.dark.secondaryOpacity
                )
                let title = Scrim.textContrast(
                    ink: .dark, cover: cover, scrim: scrim.middleOpacity, textOpacity: Scrim.Ink.dark.primaryOpacity
                )
                #expect(artist >= 3.0, "artist \(artist) on \(cover) at \(strength)")
                #expect(title >= 4.49, "title \(title) on \(cover) at \(strength)")
            }
        }
    }

    @Test("The text floor only raises, and leaves the default look and dark covers alone")
    func textFloorOnlyRaises() {
        typealias Scrim = FullScreenArtworkScrim
        func middle(isLight: Bool, strength: Double, luminance: Double?) -> (plain: Double, legible: Double) {
            let backdrop = PlayerBackdropScrimPolicy.scrim(
                isLight: isLight, strength: strength, usesIncreasedContrast: false, imageLuminance: luminance
            )
            return (Scrim(backdrop: backdrop).middleOpacity,
                    Scrim(backdrop: backdrop, isLight: isLight, lowerLuminance: luminance).middleOpacity)
        }
        // 默认浓淡、深色外观的白封面本来就够,不变;暗封面、中灰、浅色外观都不变;没有亮度时不提。
        let white = middle(isLight: false, strength: 0.7, luminance: 1)
        #expect(white.legible == white.plain)
        for luminance in [0.0, 0.05, 0.21] {
            let dark = middle(isLight: false, strength: 1, luminance: luminance)
            #expect(dark.legible == dark.plain)
        }
        for luminance in [0.0, 0.2, 0.5, 1] {
            for strength in [0.0, 0.7, 1] {
                let light = middle(isLight: true, strength: strength, luminance: luminance)
                #expect(light.legible == light.plain)
            }
        }
        let unknown = middle(isLight: false, strength: 1, luminance: nil)
        #expect(unknown.legible == unknown.plain)
        // 默认浓淡下亮黄这类封面只多一点点;最鲜艳时提得多,但不超过上限,屏底始终不比歌名那一带淡。
        let yellow = ThemeAccentContrastPolicy.relativeLuminance(of: .init(red: 1, green: 0.9, blue: 0.2))
        let byDefault = middle(isLight: false, strength: 0.7, luminance: yellow)
        #expect(byDefault.legible >= byDefault.plain)
        #expect(byDefault.legible - byDefault.plain < 0.04)
        for luminance in stride(from: 0.0, through: 1.0, by: 0.05) {
            for strength in [0.0, 0.5, 1] {
                let values = middle(isLight: false, strength: strength, luminance: luminance)
                #expect(values.legible >= values.plain)
                #expect(values.legible <= Scrim.maximumOpacity)
                let scrim = Scrim(backdrop: PlayerBackdropScrimPolicy.scrim(
                    isLight: false, strength: strength, usesIncreasedContrast: false, imageLuminance: luminance
                ), isLight: false, lowerLuminance: luminance)
                #expect(scrim.bottomOpacity >= scrim.middleOpacity)
            }
        }
        #expect(Scrim.legibleMiddleOpacity(.nan, isLight: false, lowerLuminance: 1) <= Scrim.maximumOpacity)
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
