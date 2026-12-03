import Foundation
import Testing
@testable import PrimuseKit

/// 深色底上的按钮图标:半透明白与主题色都提到 3:1,只提不降;已经够的原样。
@Suite("Theme icon contrast on dark surfaces")
struct ThemeIconContrastPolicyTests {
    typealias RGB = ThemeIconContrastPolicy.RGB

    @Test("The dark player field is the brightest field the ambient overlay allows")
    func playerField() {
        let normal = ThemeIconContrastPolicy.darkPlayerField(increasedContrast: false)
        let increased = ThemeIconContrastPolicy.darkPlayerField(increasedContrast: true)
        #expect(abs(ThemeAccentContrastPolicy.relativeLuminance(of: normal) - 0.125) < 0.001)
        #expect(abs(ThemeAccentContrastPolicy.relativeLuminance(of: increased) - 0.06) < 0.001)
    }

    @Test("Dim white icons on the dark player are raised to 3:1, never lowered", arguments: [false, true])
    func whiteOpacities(increasedContrast: Bool) {
        let field = ThemeIconContrastPolicy.darkPlayerField(increasedContrast: increasedContrast)
        // 播放页原来的几档:faint 0.38、tertiary 0.52、投放键 0.52、secondary 0.72(增强对比度各自更高)。
        let designed = increasedContrast ? [0.60, 0.72, 0.88] : [0.38, 0.50, 0.52, 0.72]
        for value in designed {
            let raised = ThemeIconContrastPolicy.darkPlayerIconOpacity(value, increasedContrast: increasedContrast)
            #expect(raised >= value)
            #expect(ThemeIconContrastPolicy.contrast(.white, opacity: raised, over: field) >= 3 - 1e-9, "\(value)")
            if ThemeIconContrastPolicy.contrast(.white, opacity: value, over: field) >= 3 {
                #expect(raised == value, "already legible: unchanged")
            } else {
                // 刚好够:再低一点就不够了。
                #expect(ThemeIconContrastPolicy.contrast(.white, opacity: raised - 0.01, over: field) < 3)
            }
        }
        // 原来 0.38 的 faint、0.52 的 tertiary 在最亮的色场上都不到 3:1。
        if !increasedContrast {
            #expect(ThemeIconContrastPolicy.contrast(.white, opacity: 0.38, over: field) < 3)
            #expect(ThemeIconContrastPolicy.contrast(.white, opacity: 0.52, over: field) < 3)
            #expect(ThemeIconContrastPolicy.darkPlayerIconOpacity(0.38, increasedContrast: false) < 0.6, "only as bright as needed")
        }
    }

    @Test("Accent-coloured icons keep their hue and reach 3:1 on the dark player; bright accents are unchanged")
    func accentIcons() {
        let field = ThemeIconContrastPolicy.darkPlayerField(increasedContrast: false)
        // 深海军蓝封面取色:在最亮的色场上不到 3:1。
        let navy = RGB(red: 0.10, green: 0.16, blue: 0.42)
        #expect(ThemeAccentContrastPolicy.contrastRatio(navy, field) < 3)
        let raised = ThemeIconContrastPolicy.darkPlayerIconColor(navy, increasedContrast: false)
        #expect(ThemeAccentContrastPolicy.contrastRatio(raised, field) >= 3 - 1e-6)
        #expect(raised.blue >= raised.red && raised.blue >= raised.green, "still blue")
        // 只提到刚好够:不是直接换成白。
        #expect(raised != .white)

        let bright = RGB(red: 1.0, green: 0.84, blue: 0.20)
        #expect(ThemeIconContrastPolicy.darkPlayerIconColor(bright, increasedContrast: false) == bright)
        // 原有接口(浅色压暗到白底、深色提亮到黑底 4.5:1)不变。
        #expect(ThemeAccentContrastPolicy.legible(navy, for: .dark)
            == ThemeAccentContrastPolicy.legible(navy, against: .black, ratio: ThemeAccentContrastPolicy.minimumContrastRatio))
        #expect(ThemeAccentContrastPolicy.legible(bright, for: .light)
            == ThemeAccentContrastPolicy.legible(bright, against: .white, ratio: ThemeAccentContrastPolicy.minimumContrastRatio))
    }

    @Test("Opacity edge cases")
    func edges() {
        let black = RGB.black
        // 黑上的白,不透明度 0 也会被提到够。
        #expect(ThemeIconContrastPolicy.legibleOpacity(0, foreground: .white, over: black) > 0)
        // 前景本身不够(灰压灰):给 1,不死循环。
        let gray = RGB(red: 0.5, green: 0.5, blue: 0.5)
        #expect(ThemeIconContrastPolicy.legibleOpacity(0.4, foreground: gray, over: gray) == 1)
        #expect(ThemeIconContrastPolicy.legibleOpacity(.nan, foreground: .white, over: black) <= 1)
    }
}
