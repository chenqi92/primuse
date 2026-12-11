import CoreGraphics
import Foundation
import Testing
@testable import PrimuseKit

@Suite("Artwork card glow and feather")
struct ArtworkCardGlowRendererTests {
    private func solidImage(red: UInt8, green: UInt8, blue: UInt8, width: Int = 64, height: Int = 64) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.setFillColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int)? {
        guard let pixels = ArtworkCardGlowRenderer.premultipliedPixels(of: image, side: image.width) else { return nil }
        let index = (y * image.width + x) * 4
        return (
            Int((pixels[index] * 255).rounded()),
            Int((pixels[index + 1] * 255).rounded()),
            Int((pixels[index + 2] * 255).rounded()),
            Int((pixels[index + 3] * 255).rounded())
        )
    }

    @Test("A cover becomes a small padded glow that keeps the cover's color")
    func glowKeepsColor() throws {
        let cover = try #require(solidImage(red: 220, green: 40, blue: 30, width: 300, height: 300))
        let glow = try #require(ArtworkCardGlowRenderer.render(from: cover))
        #expect(glow.width == ArtworkCardGlowRenderer.canvasPixels)
        #expect(glow.height == ArtworkCardGlowRenderer.canvasPixels)
        let center = try #require(pixel(glow, x: glow.width / 2, y: glow.height / 2))
        #expect(center.a > 200)
        #expect(center.r > center.g * 3)
        #expect(center.r > center.b * 3)
        // 画布四角离封面最远,淡到几乎透明。
        let corner = try #require(pixel(glow, x: 0, y: 0))
        #expect(corner.a < 8)
        // 封面边缘外面一截仍有光(往外散)。
        let inset = (ArtworkCardGlowRenderer.canvasPixels - ArtworkCardGlowRenderer.coverPixels) / 2
        let outside = try #require(pixel(glow, x: glow.width / 2, y: inset - 3))
        #expect(outside.a > 40)
        #expect(outside.a < center.a)
    }

    @Test("Saturation pulls blurred color back out of grey")
    func saturationBoost() {
        var pixels: [Float] = [0.6, 0.4, 0.4, 1]
        ArtworkCardGlowRenderer.saturate(&pixels, amount: Float(ArtworkCardGlowRenderer.saturation))
        // 红色更红、绿蓝更低,透明度不变。
        #expect(pixels[0] > 0.6)
        #expect(pixels[1] < 0.4)
        #expect(pixels[3] == 1)
        var clear: [Float] = [0, 0, 0, 0]
        ArtworkCardGlowRenderer.saturate(&clear, amount: 2)
        #expect(clear == [0, 0, 0, 0])
    }

    @Test("Non-square covers are cropped to the centre square")
    func nonSquareCover() throws {
        let wide = try #require(solidImage(red: 30, green: 60, blue: 200, width: 400, height: 200))
        let glow = try #require(ArtworkCardGlowRenderer.render(from: wide))
        #expect(glow.width == ArtworkCardGlowRenderer.canvasPixels)
        let center = try #require(pixel(glow, x: glow.width / 2, y: glow.height / 2))
        #expect(center.b > center.r * 2)
    }

    @Test("The placeholder glow is a soft neutral shape")
    func solidFallback() throws {
        let glow = try #require(ArtworkCardGlowRenderer.render(red: 0.1, green: 0.1, blue: 0.1))
        let center = try #require(pixel(glow, x: glow.width / 2, y: glow.height / 2))
        #expect(center.a > 200)
        #expect(abs(center.r - center.g) <= 2)
    }
}
