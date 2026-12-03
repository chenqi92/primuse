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

    @Test("Feather alpha eases from the edge floor to opaque")
    func featherCurve() {
        let width = 9.0
        let floor = 0.45
        #expect(ArtworkCardFeatherMask.alpha(distanceInside: -2, width: width, edgeAlpha: floor) == 0)
        #expect(ArtworkCardFeatherMask.alpha(distanceInside: 0, width: width, edgeAlpha: floor) == floor)
        #expect(abs(ArtworkCardFeatherMask.alpha(distanceInside: width, width: width, edgeAlpha: floor) - 1) < 0.0001)
        #expect(abs(ArtworkCardFeatherMask.alpha(distanceInside: 40, width: width, edgeAlpha: floor) - 1) < 0.0001)
        let middle = ArtworkCardFeatherMask.alpha(distanceInside: width / 2, width: width, edgeAlpha: floor)
        #expect(abs(middle - (floor + (1 - floor) * 0.5)) < 0.0001)
        // 一路只增不减。
        var previous = 0.0
        for step in 0...20 {
            let value = ArtworkCardFeatherMask.alpha(distanceInside: Double(step) * 0.5, width: width, edgeAlpha: floor)
            #expect(value >= previous)
            previous = value
        }
        // 不羽化时边缘以内全不透明。
        #expect(ArtworkCardFeatherMask.alpha(distanceInside: 0.1, width: 0, edgeAlpha: floor) == 1)
    }

    @Test("The nine-slice feather mask is tiny and opaque in its stretchable middle")
    func featherNineSlice() throws {
        let slice = try #require(ArtworkCardFeatherMask.makeImage(cornerRadius: 18, featherWidth: 9, edgeAlpha: 0.45, scale: 2))
        #expect(slice.capInset == 27)
        let sidePoints = slice.capInset * 2 + 1
        #expect(abs(Double(slice.image.width) / slice.scale - sidePoints) < 0.01)
        #expect(slice.image.width < 160)
        let middle = try #require(pixel(slice.image, x: slice.image.width / 2, y: slice.image.height / 2))
        #expect(middle.a == 255)
        // 正中一行的最外一列是羽化的最外沿,只留一半左右。
        let edge = try #require(pixel(slice.image, x: 0, y: slice.image.height / 2))
        #expect(edge.a > 90 && edge.a < 160)
        // 圆角外面的那一角是透明的。
        let corner = try #require(pixel(slice.image, x: 0, y: 0))
        #expect(corner.a == 0)
    }

    @Test("Signed distance to the rounded square")
    func signedDistance() {
        #expect(ArtworkCardFeatherMask.signedDistance(x: 0, y: 0, halfSide: 10, radius: 3) == -10)
        #expect(ArtworkCardFeatherMask.signedDistance(x: 10, y: 0, halfSide: 10, radius: 3) == 0)
        #expect(ArtworkCardFeatherMask.signedDistance(x: 12, y: 0, halfSide: 10, radius: 3) == 2)
        // 圆角那一角:离方角最近的点在圆弧外。
        let cornerDistance = ArtworkCardFeatherMask.signedDistance(x: 10, y: 10, halfSide: 10, radius: 3)
        #expect(cornerDistance > 0)
    }
}
