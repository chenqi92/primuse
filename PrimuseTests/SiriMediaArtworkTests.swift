#if os(iOS)
import CoreGraphics
import ImageIO
import Intents
import PrimuseKit
import UniformTypeIdentifiers
import XCTest
@testable import Primuse

/// 播放记录带的封面(控制中心「接着听」推荐卡片上的那张):尺寸与字节上限、取不到或超时照样交记录、
/// 交出去的参数组合不变。
@MainActor
final class SiriMediaArtworkTests: XCTestCase {
    // MARK: 尺寸与字节上限

    func testLargeArtworkIsShrunkToThreeHundredPixelsUnderTheByteLimit() throws {
        let original = try XCTUnwrap(pngData(width: 1_600, height: 1_200, draw: Self.gradient))

        let thumbnail = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: original))

        XCTAssertTrue(isJPEG(thumbnail))
        let size = try XCTUnwrap(pixelSize(of: thumbnail))
        XCTAssertEqual(size.width, 300)
        XCTAssertEqual(size.height, 225)
        XCTAssertLessThanOrEqual(thumbnail.count, SiriMediaArtwork.byteLimit)
    }

    func testSmallArtworkIsNotEnlarged() throws {
        let original = try XCTUnwrap(pngData(width: 120, height: 80, draw: Self.gradient))

        let thumbnail = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: original))

        let size = try XCTUnwrap(pixelSize(of: thumbnail))
        XCTAssertEqual(size.width, 120)
        XCTAssertEqual(size.height, 80)
    }

    func testBusyArtworkLowersQualityOrSizeUntilItFits() throws {
        let original = try XCTUnwrap(pngData(width: 800, height: 800, draw: Self.noise))
        // 不设上限时第一档(300 像素、最高质量)编出来多大;上限取它的一半,逼着往下降。
        let unconstrained = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: original, byteLimit: .max))
        let limit = unconstrained.count / 2

        let thumbnail = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: original, byteLimit: limit))

        XCTAssertLessThanOrEqual(thumbnail.count, limit)
        let size = try XCTUnwrap(pixelSize(of: thumbnail))
        XCTAssertLessThanOrEqual(max(size.width, size.height), 300)
    }

    func testArtworkThatCannotFitIsLeftOut() throws {
        let original = try XCTUnwrap(pngData(width: 800, height: 800, draw: Self.noise))

        XCTAssertNil(SiriMediaArtwork.thumbnailJPEG(from: original, byteLimit: 500))
    }

    func testUnreadableOrTruncatedImagesGiveNoArtwork() throws {
        XCTAssertNil(SiriMediaArtwork.thumbnailJPEG(from: Data("not an image".utf8)))
        XCTAssertNil(SiriMediaArtwork.thumbnailJPEG(from: Data()))
        let original = try XCTUnwrap(pngData(width: 400, height: 400, draw: Self.gradient))
        XCTAssertNil(SiriMediaArtwork.thumbnailJPEG(from: original.prefix(original.count / 2)))
    }

    /// JPEG 没有透明通道:透明底的台标要垫上底色,不能变成黑底。
    func testTransparentLogoGetsASolidBackdropInsteadOfBlack() throws {
        let logo = try XCTUnwrap(pngData(width: 200, height: 200, opaque: false) { context, width, height in
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: width / 2 - 40, y: height / 2 - 40, width: 80, height: 80))
        })

        let thumbnail = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: logo))

        let corner = try XCTUnwrap(firstPixel(of: thumbnail))
        XCTAssertGreaterThan(corner.red, 200)
        XCTAssertGreaterThan(corner.green, 200)
        XCTAssertGreaterThan(corner.blue, 200)
    }

    func testStationLogoIsReadFromTheStationAndVectorLogosAreRasterized() async throws {
        let svg = Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 40 20">
          <rect width="40" height="20" fill="#d03030"/>
        </svg>
        """.utf8)
        let vector = RadioStation(id: "siri-artwork-svg", name: "矢量电台", streamURL: "https://radio.example/svg", logoData: svg)

        let vectorLogo = await SiriMediaArtworkLoader.station(vector)
        let rasterized = try XCTUnwrap(vectorLogo)

        XCTAssertTrue(isJPEG(rasterized))
        let size = try XCTUnwrap(pixelSize(of: rasterized))
        XCTAssertEqual(max(size.width, size.height), 300)

        let png = try XCTUnwrap(pngData(width: 640, height: 640, draw: Self.gradient))
        let bitmap = RadioStation(id: "siri-artwork-png", name: "位图电台", streamURL: "https://radio.example/png", logoData: png)
        let bitmapLogo = await SiriMediaArtworkLoader.station(bitmap)
        let logo = try XCTUnwrap(bitmapLogo)
        XCTAssertEqual(try XCTUnwrap(pixelSize(of: logo)).width, 300)
        XCTAssertLessThanOrEqual(logo.count, SiriMediaArtwork.byteLimit)
    }

    /// 和列表的只读口径一样:Apple Music 的歌只认在本机选的图;泛用文件夹里的 cover.jpg 不认。
    func testLocalCoverFollowsTheListsReadOnlyRules() {
        XCTAssertNil(SiriMediaArtwork.localCoverData(
            reference: "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg",
            songID: "siri-artwork-am",
            sourceID: AppleMusicLibraryIdentity.sourceID,
            filePath: "1234567890"
        ))
        XCTAssertNil(SiriMediaArtwork.localCoverData(
            reference: "/Music/cover.jpg",
            songID: nil,
            sourceID: "siri-artwork-source",
            filePath: "/Music/song.flac"
        ))
    }

    // MARK: 取不到或超时照样交记录

    func testSlowArtworkIsAbandonedAndTheDonationStillGoesOut() async {
        let recorder = DonationRecorder()
        let started = ContinuousClock.now

        let task = SiriMediaDonationQueue.enqueue(timeout: .milliseconds(100), artwork: {
            try? await Task.sleep(for: .seconds(30))
            return Data([1])
        }, donate: { recorder.values.append($0) })
        await task.value

        XCTAssertEqual(recorder.values, [nil])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    /// 读盘本身卡住(不理会取消)时也不等它。
    func testBlockingArtworkReadDoesNotHoldTheDonation() async {
        let recorder = DonationRecorder()
        let started = ContinuousClock.now

        let task = SiriMediaDonationQueue.enqueue(timeout: .milliseconds(100), artwork: {
            usleep(1_500_000)
            return Data([1])
        }, donate: { recorder.values.append($0) })
        await task.value

        XCTAssertEqual(recorder.values, [nil])
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(1_200))
    }

    func testMissingArtworkStillDonates() async {
        let recorder = DonationRecorder()

        await SiriMediaDonationQueue.enqueue(artwork: { nil }, donate: { recorder.values.append($0) }).value

        XCTAssertEqual(recorder.values, [nil])
    }

    func testArtworkThatArrivesInTimeIsDonated() async {
        let recorder = DonationRecorder()

        await SiriMediaDonationQueue.enqueue(artwork: { Data([1, 2, 3]) }, donate: { recorder.values.append($0) }).value

        XCTAssertEqual(recorder.values, [Data([1, 2, 3])])
    }

    func testDonationsGoOutInTheOrderTheyWereStarted() async {
        let recorder = DonationRecorder()

        SiriMediaDonationQueue.enqueue(artwork: {
            try? await Task.sleep(for: .milliseconds(300))
            return Data("first".utf8)
        }, donate: { recorder.values.append($0) })
        let second = SiriMediaDonationQueue.enqueue(artwork: { Data("second".utf8) }, donate: { recorder.values.append($0) })
        await second.value

        XCTAssertEqual(recorder.values, [Data("first".utf8), Data("second".utf8)])
    }

    // MARK: 参数组合不变

    func testSongDonationCarriesArtworkWithoutChangingItsParameters() throws {
        let song = Song(
            id: "siri-artwork-song", title: "某首歌", albumID: "siri-artwork-album", albumTitle: "纸船集",
            fileFormat: .m4a, filePath: "Music/song.m4a", sourceID: "local", dateAdded: Date(timeIntervalSince1970: 0)
        )
        let fixture = try XCTUnwrap(pngData(width: 64, height: 64, draw: Self.gradient))
        let jpeg = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: fixture))

        let plain = SiriMediaInteractionDonor.songIntent(song, artistName: "陈试声", artwork: nil)
        let covered = SiriMediaInteractionDonor.songIntent(song, artistName: "陈试声", artwork: INImage(imageData: jpeg))

        XCTAssertNil(plain.mediaItems?.first?.artwork)
        XCTAssertNil(plain.mediaContainer?.artwork)
        XCTAssertNotNil(covered.mediaItems?.first?.artwork)
        XCTAssertNotNil(covered.mediaContainer?.artwork)
        for intent in [plain, covered] {
            XCTAssertEqual(intent.mediaItems?.map(\.identifier), ["song:siri-artwork-song"])
            XCTAssertEqual(intent.mediaItems?.first?.type, .song)
            XCTAssertEqual(intent.mediaItems?.first?.artist, "陈试声")
            XCTAssertEqual(intent.mediaContainer?.identifier, "album:siri-artwork-album")
            XCTAssertEqual(intent.mediaContainer?.type, .album)
            assertOnlyDeclaredParameters(intent, shuffled: false)
        }
    }

    func testContainerDonationCarriesArtworkAndOnlyTheContainer() throws {
        let fixture = try XCTUnwrap(pngData(width: 64, height: 64, draw: Self.gradient))
        let jpeg = try XCTUnwrap(SiriMediaArtwork.thumbnailJPEG(from: fixture))
        let station = SiriMediaDonationTarget(identifier: "radio:fixture", title: "Fixture", type: .radioStation, artist: nil)
        let playlist = SiriMediaDonationTarget(identifier: "playlist:fixture", title: "晚安", type: .playlist, artist: nil)

        let radio = SiriMediaInteractionDonor.containerIntent(station, artwork: INImage(imageData: jpeg), shuffled: false)
        let shuffled = SiriMediaInteractionDonor.containerIntent(playlist, artwork: nil, shuffled: true)

        XCTAssertNil(radio.mediaItems)
        XCTAssertEqual(radio.mediaContainer?.identifier, "radio:fixture")
        XCTAssertEqual(radio.mediaContainer?.type, .radioStation)
        XCTAssertNotNil(radio.mediaContainer?.artwork)
        assertOnlyDeclaredParameters(radio, shuffled: false)
        XCTAssertNil(shuffled.mediaItems)
        XCTAssertEqual(shuffled.mediaContainer?.identifier, "playlist:fixture")
        XCTAssertNil(shuffled.mediaContainer?.artwork)
        assertOnlyDeclaredParameters(shuffled, shuffled: true)
    }

    // MARK: - Helpers

    /// 没用到的参数一律留空, 随机只在真的随机时带 true(见 `SiriMediaInteractionDonor.playMedia`)。
    private func assertOnlyDeclaredParameters(
        _ intent: INPlayMediaIntent, shuffled: Bool, file: StaticString = #filePath, line: UInt = #line
    ) {
        if shuffled {
            XCTAssertEqual(intent.playShuffled, true, file: file, line: line)
        } else {
            XCTAssertNil(intent.playShuffled, file: file, line: line)
        }
        XCTAssertEqual(intent.playbackRepeatMode, .unknown, file: file, line: line)
        XCTAssertNil(intent.resumePlayback, file: file, line: line)
        XCTAssertEqual(intent.playbackQueueLocation, .unknown, file: file, line: line)
        XCTAssertNil(intent.playbackSpeed, file: file, line: line)
        XCTAssertNil(intent.mediaSearch, file: file, line: line)
    }

    @MainActor
    private final class DonationRecorder {
        var values: [Data?] = []
    }

    nonisolated private static func gradient(_ context: CGContext, width: CGFloat, height: CGFloat) {
        let colors = [CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1), CGColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1)]
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray,
                                        locations: [0, 1]) else { return }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
    }

    /// 固定种子的随机像素:JPEG 压不下去,用来逼出降质量、缩小那几档。
    nonisolated private static func noise(_ context: CGContext, width: CGFloat, height: CGFloat) {
        guard let buffer = context.data else { return }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for row in 0..<context.height {
            for column in 0..<context.width {
                let pixel = bytes + row * context.bytesPerRow + column * 4
                for channel in 0..<3 {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    pixel[channel] = UInt8(truncatingIfNeeded: state >> 56)
                }
                pixel[3] = 255
            }
        }
    }

    private func pngData(
        width: Int,
        height: Int,
        opaque: Bool = true,
        draw: (CGContext, CGFloat, CGFloat) -> Void
    ) -> Data? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue
        ) else { return nil }
        draw(context, CGFloat(width), CGFloat(height))
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private func isJPEG(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return false }
        return (type as String) == UTType.jpeg.identifier
    }

    private func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (width, height)
    }

    /// 左上角那个像素的 RGB(0...255)。
    private func firstPixel(of data: Data) -> (red: Int, green: Int, blue: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        // 只画左上角那一格:把整张图往下、往左挪,让它的左上像素落在 1×1 的画布上。
        context.draw(image, in: CGRect(x: 0, y: 1 - image.height, width: image.width, height: image.height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }
}
#endif
