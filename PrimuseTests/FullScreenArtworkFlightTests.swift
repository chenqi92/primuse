import CoreGraphics
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 播放页「全屏」封面在封面层(`LyricsArtworkFlight`)里的取景与底部遮罩。
@MainActor
final class FullScreenArtworkFlightTests: XCTestCase {
    private func render<V: View>(_ view: V, size: CGSize) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }

    /// 方图(512 绘制尺寸)左侧四分之一处画一个红点,其余是黑的。
    private func cover() -> some View {
        ZStack(alignment: .topLeading) {
            Color.black
            Circle()
                .fill(Color(red: 1, green: 0, blue: 0))
                .frame(width: 60, height: 60)
                .position(x: 128, y: 256)
        }
    }

    /// 红色像素的横向重心;一个都没有时为 nil。
    private func redCentroidX(_ pixels: [UInt8], width: Int, height: Int) -> Double? {
        var sum = 0.0
        var count = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                if pixels[offset] > 200, pixels[offset + 1] < 60 {
                    sum += Double(x)
                    count += 1
                }
            }
        }
        return count > 0 ? sum / count : nil
    }

    private func flight(rect: CGRect, focus: CGPoint) -> LyricsArtworkFlight {
        var flight = LyricsArtworkFlight(
            rect: rect, cornerRadius: 0, shadow: .init(), bottomFade: 0, trailingFade: 0, renderSize: 512, contentFill: 1
        )
        flight.framingFocus = focus
        return flight
    }

    /// 竖长的整页里看得见的只是方图中间一条;取景点挪到红点上,红点就落在画面正中,居中时它在画面左缘外。
    func testFramingFocusBringsTheSubjectIntoTheWindow() throws {
        let size = CGSize(width: 236, height: 512)
        let rect = CGRect(origin: .zero, size: size)
        let centred = try render(cover().modifier(flight(rect: rect, focus: CGPoint(x: 0.5, y: 0.5))), size: size)
        let framed = try render(cover().modifier(flight(rect: rect, focus: CGPoint(x: 0.25, y: 0.5))), size: size)
        let framedX = try XCTUnwrap(redCentroidX(framed, width: Int(size.width), height: Int(size.height)))
        XCTAssertEqual(framedX, Double(size.width) / 2, accuracy: 4)
        if let centredX = redCentroidX(centred, width: Int(size.width), height: Int(size.height)) {
            XCTAssertLessThan(centredX, 30)
        }
    }

    /// 飞到方形的歌词小封面:整张方图都看得见,取景点不起作用,和居中画出来的一样。
    func testSquareSlotIgnoresTheFocus() throws {
        let size = CGSize(width: 128, height: 128)
        let rect = CGRect(origin: .zero, size: size)
        let centred = try render(cover().modifier(flight(rect: rect, focus: CGPoint(x: 0.5, y: 0.5))), size: size)
        let framed = try render(cover().modifier(flight(rect: rect, focus: CGPoint(x: 0.1, y: 0.9))), size: size)
        XCTAssertEqual(centred, framed)
    }

    /// 遮罩只压下半部:歌名以上原样,屏底压暗;浓度为 0 时一点不变。
    func testScrimDarkensOnlyBelowTheTitle() throws {
        let size = CGSize(width: 200, height: 400)
        let rect = CGRect(origin: .zero, size: size)
        func artwork(middle: CGFloat, bottom: CGFloat) -> some View {
            var flight = flight(rect: rect, focus: CGPoint(x: 0.5, y: 0.5))
            flight.scrimContentTop = 0.6
            flight.scrimMiddle = middle
            flight.scrimBottom = bottom
            flight.scrimIsLight = false
            return Color.white.modifier(flight)
        }
        let plain = try render(artwork(middle: 0, bottom: 0), size: size)
        let scrimmed = try render(artwork(middle: 0.5, bottom: 0.8), size: size)
        func red(_ pixels: [UInt8], y: Int) -> Int { Int(pixels[(y * Int(size.width) + 100) * 4]) }
        XCTAssertGreaterThan(red(plain, y: 395), 240)
        XCTAssertGreaterThan(red(scrimmed, y: 60), 240)
        XCTAssertLessThan(red(scrimmed, y: 395), 90)
        XCTAssertLessThan(red(scrimmed, y: 250), red(scrimmed, y: 150))
    }

    /// 全屏封面画在版面底下时,顶上那一截只垫淡底、不再画把手:版面里那根露在封面上,不会叠成两根。
    func testTopChromeLeavesTheGrabberToTheLayout() throws {
        let appearance = NowPlayingAppearance(colorScheme: .dark, contrast: .standard)
        let size = CGSize(width: 120, height: 80)
        func chrome(drawsGrabber: Bool) -> some View {
            ZStack(alignment: .top) {
                Color.black
                FullBleedTopChrome(topSafeArea: 20, appearance: appearance, drawsGrabber: drawsGrabber)
            }
        }
        // 把手 48×5,横向居中,上沿在 topSafeArea + 6 = 26。
        func grabberRed(_ pixels: [UInt8]) -> Int { Int(pixels[(28 * Int(size.width) + 60) * 4]) }
        let drawn = try render(chrome(drawsGrabber: true), size: size)
        let left = try render(chrome(drawsGrabber: false), size: size)
        XCTAssertGreaterThan(grabberRed(drawn), grabberRed(left) + 40)
        // 淡底照旧:把手以外的那一行两边一样。
        let bandOffset = (28 * Int(size.width) + 10) * 4
        XCTAssertLessThanOrEqual(abs(Int(drawn[bandOffset]) - Int(left[bandOffset])), 2)
    }

    /// 顶部柔化那张模糊封面按同一个取景挪:取景点在左边时往右挪,居中或没有取景时不动。
    func testTopSofteningFollowsTheFraming() {
        let page = CGRect(x: 0, y: 0, width: 393, height: 852)
        let face = LockScreenWallpaperRegion(x: 0.05, y: 0.3, width: 0.2, height: 0.25, confidence: 1)
        let analysis = FullScreenArtworkAnalysis(
            subjects: LockScreenWallpaperSubjects(faces: [face]), imageWidth: 600, imageHeight: 600, lowerLuminance: 0.3
        )
        XCTAssertGreaterThan(FullScreenArtworkAnalysis.contentOffset(in: page, analysis: analysis).width, 0)
        XCTAssertEqual(FullScreenArtworkAnalysis.contentOffset(in: page, analysis: nil), .zero)
        let plain = FullScreenArtworkAnalysis(subjects: .none, imageWidth: 600, imageHeight: 600, lowerLuminance: 0.3)
        XCTAssertEqual(FullScreenArtworkAnalysis.contentOffset(in: page, analysis: plain).width, 0, accuracy: 0.0001)
    }
}
