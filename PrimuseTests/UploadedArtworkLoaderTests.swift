import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

/// 上传封面按显示尺寸解码、解好的进共享缓存，内存告警时放掉。
@MainActor
final class UploadedArtworkLoaderTests: XCTestCase {
    private final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    func testDecodeSizeFollowsTheDisplayedSide() {
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: 36, displayScale: 2), 96)
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: 44, displayScale: 3), 192)
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: 170, displayScale: 2), 384)
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: 250, displayScale: 3), 768)
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: 400, displayScale: 3), 1_200)
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: nil, displayScale: 2), 1_200)
        XCTAssertEqual(UploadedArtworkLoader.maximumPixels(forSide: 0, displayScale: 2), 1_200)
    }

    func testSmallCellDecodesASmallBitmapAndReusesItWithoutReadingAgain() async throws {
        let data = try jpeg(width: 1_600, height: 1_600)
        let contentID = "uploaded-test-\(UUID().uuidString)"
        let reads = ReadCounter()
        let read: @Sendable (String) async -> Data? = { _ in
            reads.increment()
            return data
        }

        var first: PlatformImage?
        await UploadedArtworkLoader.load(contentID: contentID, maximumPixels: 96, readData: read) { first = $0 }
        let image = try XCTUnwrap(first)
        let bitmap = try XCTUnwrap(image.platformCGImage)
        XCTAssertLessThanOrEqual(max(bitmap.width, bitmap.height), 96)
        XCTAssertEqual(reads.count, 1)

        var second: PlatformImage?
        await UploadedArtworkLoader.load(contentID: contentID, maximumPixels: 96, readData: read) { second = $0 }
        XCTAssertTrue(second === image, "scrolling back must reuse the decoded bitmap")
        XCTAssertEqual(reads.count, 1)

        var larger: PlatformImage?
        await UploadedArtworkLoader.load(contentID: contentID, maximumPixels: 384, readData: read) { larger = $0 }
        let largerBitmap = try XCTUnwrap(larger?.platformCGImage)
        XCTAssertGreaterThan(largerBitmap.width, bitmap.width)
        XCTAssertLessThanOrEqual(max(largerBitmap.width, largerBitmap.height), 384)
        XCTAssertEqual(reads.count, 2)
    }

    func testMemoryPressureDropsDecodedUploads() async throws {
        let data = try jpeg(width: 400, height: 400)
        let contentID = "uploaded-test-\(UUID().uuidString)"
        var loaded: PlatformImage?
        await UploadedArtworkLoader.load(contentID: contentID, maximumPixels: 192, readData: { _ in data }) { loaded = $0 }
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(UploadedArtworkLoader.cachedImage(contentID: contentID, maximumPixels: 192))

        NotificationCenter.default.post(name: .primuseMemoryPressure, object: nil)
        XCTAssertNil(UploadedArtworkLoader.cachedImage(contentID: contentID, maximumPixels: 192))
    }

    func testOffscreenCardDrawsNoUploadAndKeepsAutomaticLayersUnmounted() async throws {
        let data = try jpeg(width: 300, height: 300)
        let contentID = "uploaded-test-\(UUID().uuidString)"
        await UploadedArtworkLoader.load(contentID: contentID, maximumPixels: 96, readData: { _ in data }) { _ in }

        let cached = UploadedArtworkLoader.shown(nil, contentID: contentID, isOnScreen: true, maximumPixels: 96)
        XCTAssertNotNil(cached, "a card scrolling back in draws the cached upload on its first frame")
        XCTAssertNil(UploadedArtworkLoader.shown(cached, contentID: contentID, isOnScreen: false, maximumPixels: 96))
        XCTAssertNil(UploadedArtworkLoader.shown(cached, contentID: nil, isOnScreen: true, maximumPixels: 96))

        // 上传图画出来以后、或卡片在视野外时，被盖住的自动封面层不挂。
        XCTAssertFalse(UploadedArtworkLoader.mountsAutomaticLayers(
            upload: cached, contentID: contentID, isOnScreen: true, isStatic: true))
        XCTAssertFalse(UploadedArtworkLoader.mountsAutomaticLayers(
            upload: nil, contentID: contentID, isOnScreen: false, isStatic: true))
        // 上传图还没取到(或取不到)时照旧垫着；没有上传图、或是大图页时不受影响。
        XCTAssertTrue(UploadedArtworkLoader.mountsAutomaticLayers(
            upload: nil, contentID: contentID, isOnScreen: true, isStatic: true))
        XCTAssertTrue(UploadedArtworkLoader.mountsAutomaticLayers(
            upload: nil, contentID: nil, isOnScreen: false, isStatic: true))
        XCTAssertTrue(UploadedArtworkLoader.mountsAutomaticLayers(
            upload: cached, contentID: contentID, isOnScreen: true, isStatic: false))
    }

    private func jpeg(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
