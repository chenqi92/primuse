import Foundation
import Testing
@testable import PrimuseKit

/// 背景调色板(`backdropPalette`)的几类典型封面:每种颜色占的色块跟面积走,黑白灰封面不冒出一团彩色,
/// 深色封面是深色调而不是近黑,彩色封面保留原色。
@Suite struct LiquidBackdropHarmonyTests {
    private func image(_ parts: [((UInt8, UInt8, UInt8), Int)]) -> [(UInt8, UInt8, UInt8)] {
        parts.flatMap { Array(repeating: $0.0, count: $0.1) }
    }

    private func color(_ rgb: (Double, Double, Double)) -> LiquidBackdropColor {
        LiquidBackdropColor(red: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255)
    }

    private func chroma(_ color: LiquidBackdropColor) -> Double {
        max(color.red, color.green, color.blue) - min(color.red, color.green, color.blue)
    }

    private func distance(_ lhs: LiquidBackdropColor, _ rhs: LiquidBackdropColor) -> Double {
        ((lhs.red - rhs.red) * (lhs.red - rhs.red) + (lhs.green - rhs.green) * (lhs.green - rhs.green)
            + (lhs.blue - rhs.blue) * (lhs.blue - rhs.blue)).squareRoot()
    }

    private func hueDistance(_ lhs: Double, _ rhs: Double) -> Double {
        let distance = abs(lhs - rhs).truncatingRemainder(dividingBy: 1)
        return min(distance, 1 - distance)
    }

    /// 每个色块归到最近的参考色,数各有几团。
    private func counts(_ slots: [LiquidBackdropColor], nearest references: [LiquidBackdropColor]) -> [Int] {
        var result = [Int](repeating: 0, count: references.count)
        for slot in slots {
            let index = references.indices.min { distance(references[$0], slot) < distance(references[$1], slot) }!
            result[index] += 1
        }
        return result
    }

    // 95% 白灰 + 1% 鲜蓝:测试员反馈的《唯一》那一类。
    private var whiteCoverWithBlueAccent: [(UInt8, UInt8, UInt8)] {
        image([((246, 246, 246), 1600), ((228, 228, 230), 350), ((205, 205, 205), 230),
               ((150, 150, 152), 100), ((30, 80, 220), 24)])
    }

    @Test("A white and grey cover with a 1% blue accent stays neutral instead of showing a blue blob")
    func whiteCoverTinyAccentStaysNeutral() {
        let pixels = whiteCoverWithBlueAccent
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: pixels)
        #expect(slots.count == LiquidBackdropMotion.blobCount)
        for slot in slots {
            #expect(chroma(slot) < 0.01)
            #expect(slot.hsl.lightness > 0.6)
        }
        // 还有深浅层次,色块流动看得出来。
        let lightness = slots.map(\.hsl.lightness)
        #expect(Set(slots).count >= 3)
        #expect((lightness.max() ?? 0) - (lightness.min() ?? 0) >= 0.05)
        // 进度条那组代表色照旧挑得出这点蓝。
        let accents = LiquidBackdropPalettePolicy.palette(fromRGB: pixels)
        #expect(accents.contains { $0.blue > 0.7 && $0.red < 0.3 })
        #expect(!ProgressArtworkGradientPolicy.stops(from: accents, onDarkBackdrop: true).isEmpty)
        #expect(LiquidBackdropPalettePolicy.palettes(fromRGB: pixels) == LiquidBackdropPalettes(backdrop: slots, accents: accents))
        // 改之前七团里有两团是这点蓝。
        let cycled = LiquidBackdropPalettePolicy.blobColors(for: accents)
        #expect(cycled.filter { $0.blue > 0.7 && $0.red < 0.3 }.count == 2)
    }

    @Test("A few percent of accent only tints a white cover's greys gently")
    func whiteCoverSmallAccentTintsGently() {
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((246, 246, 246), 1550), ((228, 228, 230), 350), ((205, 205, 205), 230),
            ((150, 150, 152), 82), ((30, 80, 220), 92),
        ]))
        #expect(slots.allSatisfy { chroma($0) < 0.06 })
        #expect(slots.allSatisfy { $0.blue >= $0.red })
        #expect(slots.contains { $0.blue - $0.red > 0.015 })
    }

    @Test("A near-black cover with small coloured text becomes a deep tinted tone, not near-black")
    func darkCoverWithColouredTextIsDeepTint() {
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((12, 12, 14), 2070), ((220, 80, 40), 92), ((235, 235, 235), 92), ((40, 40, 42), 50),
        ]))
        let textHue = color((220, 80, 40)).hsl.hue
        for slot in slots {
            let hsl = slot.hsl
            #expect(hsl.lightness >= 0.15 && hsl.lightness <= 0.32)
            #expect(hsl.saturation >= 0.15)
            #expect(hueDistance(hsl.hue, textHue) < 0.03)
            // 字的颜色本身不整团亮出来。
            #expect(chroma(slot) < 0.2)
        }
        let base = LiquidBackdropPalettePolicy.baseColor(for: slots, isLight: false).hsl
        #expect(base.lightness > 0.15 && base.lightness < 0.22)
        #expect(base.saturation > 0.15)
    }

    @Test("A dark tinted photo is lifted to a deep tone of its own hue")
    func darkTintedCoverLiftsToDeepTone() {
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((20, 28, 48), 1200), ((35, 45, 70), 600), ((10, 12, 18), 400), ((90, 80, 70), 104),
        ]))
        let navy = color((20, 28, 48)).hsl.hue
        for slot in slots {
            #expect(slot.hsl.lightness >= 0.2 && slot.hsl.lightness <= 0.4)
            #expect(hueDistance(slot.hsl.hue, navy) < 0.03)
        }
        #expect(LiquidBackdropPalettePolicy.baseColor(for: slots, isLight: false).hsl.lightness > 0.17)
    }

    @Test("A truly black-and-white cover stays dark and neutral")
    func blackAndWhiteCoverStaysDarkNeutral() {
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((10, 10, 10), 2000), ((240, 240, 240), 304),
        ]))
        #expect(slots.allSatisfy { chroma($0) < 0.005 })
        #expect(slots.allSatisfy { $0.hsl.lightness <= 0.4 })
        #expect(abs(slots[0].hsl.lightness - LiquidBackdropPalettePolicy.minimumLightness) < 0.005)
        let base = LiquidBackdropPalettePolicy.baseColor(for: slots, isLight: false)
        #expect(abs(base.hsl.lightness - 0.14) < 0.001)
        #expect(chroma(base) < 0.005)
    }

    @Test("A colourful three-colour poster keeps its colours, shared out by area")
    func colourfulPosterKeepsColoursByArea() {
        let red = color((220, 40, 50)), blue = color((30, 70, 200)), yellow = color((245, 200, 40))
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((220, 40, 50), 1100), ((30, 70, 200), 700), ((245, 200, 40), 504),
        ]))
        #expect(slots.allSatisfy { slot in [red, blue, yellow].contains { distance($0, slot) < 0.01 } })
        #expect(counts(slots, nearest: [red, blue, yellow]) == [3, 2, 2])
        #expect(distance(slots[0], red) < 0.01)
        #expect(abs(LiquidBackdropPalettePolicy.baseColor(for: slots, isLight: false).hsl.lightness - 0.14) < 0.001)
    }

    @Test("Blob counts follow each colour's share of the cover")
    func blobCountsFollowArea() {
        let blue = color((40, 90, 210)), orange = color((240, 120, 40)), green = color((40, 170, 90))
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((40, 90, 210), 1382), ((240, 120, 40), 576), ((40, 170, 90), 346),
        ]))
        #expect(counts(slots, nearest: [blue, orange, green]) == [4, 2, 1])
        // 主色先画一团、最上面再压一团;面积小的绿色排在前面先画。
        #expect(distance(slots[0], blue) < 0.01 && distance(slots[6], blue) < 0.01)
        #expect(distance(slots[1], orange) < 0.01 && distance(slots[2], green) < 0.01)
    }

    @Test("A small accent far from the lead hue is muted; a nearby one keeps its colour")
    func smallFarHueAccentIsMuted() throws {
        let orange = color((235, 130, 30)), violet = color((60, 40, 210))
        let far = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((30, 70, 200), 1382), ((20, 150, 170), 784), ((235, 130, 30), 138),
        ]))
        let muted = try #require(far.first { hueDistance($0.hsl.hue, orange.hsl.hue) < 0.08 })
        #expect(far.filter { $0 == muted }.count == 1)
        #expect(muted.hsl.saturation < orange.hsl.saturation * 0.5)
        let near = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((30, 70, 200), 1382), ((20, 150, 170), 784), ((60, 40, 210), 138),
        ]))
        #expect(near.contains { distance($0, violet) < 0.01 })
    }

    @Test("A flat colour keeps its colour, with gentle lighter and darker tones so the blobs still read")
    func flatColourKeepsItsColour() {
        for rgb in [(200.0, 60.0, 90.0), (90, 90, 90)] {
            let flat = color(rgb)
            let slots = LiquidBackdropPalettePolicy.backdropPalette(
                fromRGB: image([((UInt8(rgb.0), UInt8(rgb.1), UInt8(rgb.2)), 2304)]))
            #expect(distance(slots[0], flat) < 0.005)
            #expect(distance(slots[6], flat) < 0.005)
            #expect(Set(slots).count == 3)
            for slot in slots {
                #expect(abs(slot.hsl.lightness - flat.hsl.lightness) <= 0.1 + 0.002)
                #expect(abs(slot.hsl.saturation - flat.hsl.saturation) < 0.02)
                if flat.hsl.saturation > 0 { #expect(hueDistance(slot.hsl.hue, flat.hsl.hue) < 0.01) }
            }
        }
        // 很暗的纯色(酒红)提到深色调,色相不变。
        let wine = color((60, 20, 30))
        let dark = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([((60, 20, 30), 2304)]))
        #expect(dark[0].hsl.lightness > 0.22 && dark[0].hsl.lightness < wine.hsl.lightness + 0.1)
        #expect(dark.allSatisfy { hueDistance($0.hsl.hue, wine.hsl.hue) < 0.01 && $0.hsl.lightness < 0.4 })
    }

    @Test("A gradient cover keeps hues from both ends")
    func gradientCoverKeepsBothEnds() {
        var pixels: [(UInt8, UInt8, UInt8)] = []
        for y in 0..<48 {
            let t = Double(y) / 47
            for x in 0..<48 {
                let u = Double(x) / 47
                pixels.append((UInt8(40 + 180 * t + 10 * u), UInt8(60 + 30 * t), UInt8(160 - 20 * t - 10 * u)))
            }
        }
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: pixels)
        #expect(slots.count == 7)
        #expect(Set(slots).count >= 4)
        #expect(slots.allSatisfy { $0.hsl.saturation > 0.25 })
        #expect(slots.contains { (0.62...0.72).contains($0.hsl.hue) })
        #expect(slots.contains { (0.88...0.95).contains($0.hsl.hue) })
    }

    @Test("Vivid Mesh keeps the area weighting and leaves a neutral cover neutral")
    func vividKeepsAreaWeighting() {
        let neutral = MeshBackdropPalettePolicy.vividPalette(
            from: LiquidBackdropPalettePolicy.backdropPalette(fromRGB: whiteCoverWithBlueAccent))
        #expect(!neutral.isEmpty)
        #expect(neutral.allSatisfy { chroma($0) < 0.01 })

        let red = color((220, 40, 50)), blue = color((30, 70, 200)), yellow = color((245, 200, 40))
        let poster = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([
            ((220, 40, 50), 1100), ((30, 70, 200), 700), ((245, 200, 40), 504),
        ]))
        let vivid = MeshBackdropPalettePolicy.vividPalette(from: poster)
        #expect(vivid.count == 7)
        func nearestHue(_ color: LiquidBackdropColor) -> Int {
            [red, blue, yellow].indices.min {
                hueDistance([red, blue, yellow][$0].hsl.hue, color.hsl.hue)
                    < hueDistance([red, blue, yellow][$1].hsl.hue, color.hsl.hue)
            }!
        }
        #expect([0, 1, 2].map { index in vivid.filter { nearestHue($0) == index }.count } == [3, 2, 2])
        #expect(MeshBackdropPalettePolicy.maximumLuminance(in: vivid) <= 0.12 + 1e-9)
    }

    @Test("Every slot stays inside the legible lightness band, and pixel order does not matter")
    func legibleBandAndDeterminism() {
        let pixels = image([((255, 255, 255), 600), ((0, 0, 0), 300), ((255, 0, 0), 300), ((20, 0, 60), 200)])
        let slots = LiquidBackdropPalettePolicy.backdropPalette(fromRGB: pixels)
        #expect(slots.count == 7)
        for slot in slots {
            #expect(slot.hsl.lightness <= LiquidBackdropPalettePolicy.maximumLightness + 0.001)
            #expect(slot.hsl.lightness >= LiquidBackdropPalettePolicy.minimumLightness - 0.001)
        }
        #expect(LiquidBackdropPalettePolicy.backdropPalette(fromRGB: pixels.reversed()) == slots)
        #expect(LiquidBackdropPalettePolicy.backdropPalette(fromRGB: image([((90, 10, 10), 4)])).isEmpty)
        #expect(LiquidBackdropPalettePolicy.backdropPalette(fromRGB: pixels, slotCount: 3).count == 3)
    }
}
