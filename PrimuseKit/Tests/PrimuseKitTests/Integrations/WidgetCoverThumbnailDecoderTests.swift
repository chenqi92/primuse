import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PrimuseKit

@Suite("Widget cover thumbnail decoder (WG-04)")
struct WidgetCoverThumbnailDecoderTests {
    private static func makePNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = context.makeImage() else {
            throw NSError(domain: "WidgetCoverThumbnailDecoderTests", code: 1)
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "WidgetCoverThumbnailDecoderTests", code: 2)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "WidgetCoverThumbnailDecoderTests", code: 3)
        }
        return output as Data
    }

    @Test("Backdrop sizing uses 96px for blur-only mode and 600px single decode for bleed modes")
    func backdropMaxPixelSize() {
        #expect(WidgetCoverThumbnailDecoder.backdropMaxPixelSize(isBleed: false) == 96)
        #expect(WidgetCoverThumbnailDecoder.backdropMaxPixelSize(isBleed: true) == 600)
    }

    @Test("Valid high-resolution cover downsamples strictly to maxPixelSize from file and data")
    func downsamplesWithinLimit() throws {
        let data = try Self.makePNGData(width: 1200, height: 800)
        let fromData = try #require(WidgetCoverThumbnailDecoder.thumbnail(from: data, maxPixelSize: 96))
        #expect(max(fromData.width, fromData.height) <= 96)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-cover-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)

        let fromFile = try #require(WidgetCoverThumbnailDecoder.thumbnail(at: url, maxPixelSize: 600))
        #expect(max(fromFile.width, fromFile.height) <= 600)
    }

    @Test("Corrupt or unreadable image data returns nil instead of falling back to full decode")
    func corruptDataReturnsNil() throws {
        let corrupt = Data("not a valid image payload".utf8)
        #expect(WidgetCoverThumbnailDecoder.thumbnail(from: corrupt, maxPixelSize: 96) == nil)
        #expect(WidgetCoverThumbnailDecoder.thumbnail(from: Data(), maxPixelSize: 96) == nil)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-corrupt-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try corrupt.write(to: url)

        #expect(WidgetCoverThumbnailDecoder.thumbnail(at: url, maxPixelSize: 360) == nil)
    }

    @Test("Non-positive maxPixelSize is rejected safely")
    func rejectsNonPositivePixelSize() throws {
        let data = try Self.makePNGData(width: 100, height: 100)
        #expect(WidgetCoverThumbnailDecoder.thumbnail(from: data, maxPixelSize: 0) == nil)
        #expect(WidgetCoverThumbnailDecoder.thumbnail(from: data, maxPixelSize: -16) == nil)
    }
}
