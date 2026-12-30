import Foundation
import Testing
@testable import PrimuseKit

/// Duo 内屏：画面缓冲推算 951×669，官方像素推算 890×626；竖握时宽高互换。
@Suite("首页画布的档位")
struct HomeCanvasTraitsTests {
    private func phone(_ width: Double, _ height: Double, regular: Bool = false, compactHeight: Bool = false) -> HomeCanvasTraits {
        HomeCanvasTraits(isPhone: true, isRegularWidth: regular, isCompactHeight: compactHeight, width: width, height: height)
    }

    private func pad(_ width: Double, _ height: Double, regular: Bool = true) -> HomeCanvasTraits {
        HomeCanvasTraits(isPhone: false, isRegularWidth: regular, isCompactHeight: false, width: width, height: height)
    }

    @Test("Duo 内屏横握放大横排封面，网格列数跟着宽度走")
    func unfoldedPhoneInLandscape() {
        for canvas in [phone(951, 669, regular: true), phone(890, 626, regular: true)] {
            #expect(canvas.isUnfoldedPhone)
            #expect(canvas.isWide)
            #expect(canvas.usesLargeCoverMetrics)
            #expect(!canvas.usesPadMetrics)
            #expect(canvas.grid == .wide)
            #expect(canvas.grid.followsWidth)
        }
    }

    @Test("Duo 内屏竖握照 iPad 那档，外屏和普通手机照旧")
    func otherPhoneCanvases() {
        let upright = phone(669, 951, regular: true)
        #expect(!upright.isUnfoldedPhone)
        #expect(!upright.isWide)
        #expect(upright.usesPadMetrics)
        #expect(upright.usesLargeCoverMetrics)
        #expect(upright.grid == .pad)

        for canvas in [phone(466, 678), phone(440, 956), phone(393, 852), phone(320, 568)] {
            #expect(!canvas.isUnfoldedPhone)
            #expect(!canvas.usesPadMetrics)
            #expect(!canvas.usesLargeCoverMetrics)
            #expect(canvas.grid == .narrow)
            #expect(!canvas.grid.followsWidth)
        }
        // 外屏横着、普通手机横屏：矮屏，Pro Max 是常规宽度也一样。
        for canvas in [phone(678, 466, compactHeight: true), phone(852, 393, compactHeight: true),
                       phone(956, 440, regular: true, compactHeight: true)] {
            #expect(canvas.grid == .compactHeight)
            #expect(!canvas.usesPadMetrics)
            #expect(!canvas.isWide)
        }
    }

    /// 展开的那一刻尺寸等级已经是常规，量出来的可能还是外屏那么宽：不先闪一下 iPad 的大卡片。
    @Test("展开那一帧还量着外屏的宽度时，仍按外屏排")
    func staleOuterWidthWhileUnfolding() {
        let stale = phone(466, 678, regular: true)
        #expect(!stale.usesPadMetrics)
        #expect(!stale.usesLargeCoverMetrics)
        #expect(stale.grid == .narrow)
    }

    @Test("还没量到尺寸时按尺寸等级")
    func unmeasured() {
        #expect(phone(0, 0).grid == .narrow)
        #expect(!phone(0, 0).usesPadMetrics)
        #expect(phone(0, 0, regular: true).usesPadMetrics)
        #expect(pad(0, 0).grid == .pad)
    }

    @Test("iPad 照自己那档；缩成窄窗口时，宽过手机的按宽度排")
    func padCanvases() {
        let landscape = pad(1180, 820)
        #expect(landscape.grid == .pad)
        #expect(landscape.isWide)
        #expect(!landscape.isUnfoldedPhone)
        let portrait = pad(820, 1180)
        #expect(portrait.grid == .pad)
        #expect(!portrait.isWide)
        #expect(pad(375, 1024, regular: false).grid == .narrow)
        #expect(pad(570, 1024, regular: false).grid == .wide)
    }
}
