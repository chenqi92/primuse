import CoreGraphics
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// iPhone Duo 竖栏那一列的图标大小,照系统真正画出来的像素量(MSG-206:播放 / 暂停比旁边的图标大一圈)。
@MainActor
final class NowPlayingBarColumnGlyphTests: XCTestCase {
    private struct Ink {
        /// 画出来的部分多大,不算四周空着的。
        var size: CGSize
        /// 正中那一行从左边数起第一笔有多粗。
        var leadingStroke: CGFloat
        /// 最实的地方有多实。
        var peak: Double
    }

    private let appearance = NowPlayingAppearance(colorScheme: .dark, contrast: .standard)
    /// 和播放键排在同一列的几颗带框的图标。
    private let neighbours = ["text.bubble", "quote.bubble", "photo", "waveform.badge.minus"]
    /// 平常的一格,和整列缩到最小时的一格。
    private let cells: [CGFloat] = [44, CGFloat(NowPlayingBarToolColumnPolicy.minimumItemSize)]

    /// 播放键和旁边的图标一样高,也不比它们宽;靠实心、全亮认出来。
    func testPlayKeyIsAsTallAsTheSymbolsBesideIt() throws {
        for cell in cells {
            let others = try neighbours.map { try ink(NowPlayingBarColumnIcon(symbol: $0, appearance: appearance, size: cell)) }
            let shortest = try XCTUnwrap(others.map(\.size.height).min())
            let tallest = try XCTUnwrap(others.map(\.size.height).max())
            let widest = try XCTUnwrap(others.map(\.size.width).max())
            let brightest = try XCTUnwrap(others.map(\.peak).max())
            for action in [PlaybackGlyph.Action.play, .pause] {
                let key = try ink(NowPlayingBarColumnPlayIcon(action: action, isLoading: false, appearance: appearance, size: cell))
                XCTAssertGreaterThanOrEqual(key.size.height, shortest - 1, "\(action) 在 \(cell) 的格子里偏矮")
                XCTAssertLessThanOrEqual(key.size.height, tallest + 1, "\(action) 在 \(cell) 的格子里偏高")
                XCTAssertLessThanOrEqual(key.size.width, widest + 1, "\(action) 在 \(cell) 的格子里偏宽")
                XCTAssertGreaterThan(key.peak, brightest + 0.05, "一样大以后要靠深浅认出播放键")
            }
        }
    }

    /// 播放、暂停、加载三种状态和旁边的键占一样大的格子:上下两个胶囊同宽,换状态时整列不跳。
    func testEveryStateTakesTheSameCell() {
        for cell in cells {
            let expected = CGSize(width: cell, height: cell)
            XCTAssertEqual(fitted(NowPlayingBarColumnIcon(symbol: "text.bubble", appearance: appearance, size: cell)), expected)
            for action in [PlaybackGlyph.Action.play, .pause] {
                for isLoading in [false, true] {
                    let icon = NowPlayingBarColumnPlayIcon(action: action, isLoading: isLoading, appearance: appearance, size: cell)
                    XCTAssertEqual(fitted(icon), expected, "\(action) 加载中=\(isLoading)")
                }
            }
            let button = NowPlayingBarColumnPlayButton(appearance: appearance, size: cell)
                .environment(AppServices.shared.playerService)
            XCTAssertEqual(fitted(button), expected, "多出来的点按范围不能撑宽胶囊")
        }
    }

    /// 副栏开合键是自己画的:在那一列里和上下的图标一样高、一样粗、一样深;副栏页签旁边的照旧细一点。
    func testPaneToggleMatchesTheColumnAndStaysThinElsewhere() throws {
        let photo = try ink(NowPlayingBarColumnIcon(symbol: "photo", appearance: appearance, size: 44))
        let bubble = try ink(NowPlayingBarColumnIcon(symbol: "text.bubble", appearance: appearance, size: 44))
        let column = try ink(PlayerPaneToggle.glyph(isShowing: true, appearance: appearance, size: 44, inToolColumn: true))
        let header = try ink(PlayerPaneToggle.glyph(isShowing: true, appearance: appearance, size: 44))
        XCTAssertGreaterThanOrEqual(column.size.height, photo.size.height - 1)
        XCTAssertLessThanOrEqual(column.size.height, bubble.size.height + 1)
        XCTAssertEqual(column.leadingStroke, bubble.leadingStroke, accuracy: 0.8)
        XCTAssertEqual(column.peak, photo.peak, accuracy: 0.03)
        XCTAssertLessThan(header.leadingStroke, column.leadingStroke - 0.5)
    }

    /// 「接下来」那一列里换样式的那颗,和随机、循环几颗画得一样大、一样深。
    func testQueueStyleKeyMatchesTheModeKeys() throws {
        let suite = "NowPlayingBarColumnGlyphTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = try ink(
            QueueStyleButton(toolColumnAppearance: appearance).buttonStyle(.plain).defaultAppStorage(defaults)
        )
        let icon = try ink(NowPlayingBarColumnIcon(symbol: "rectangle.stack", appearance: appearance, size: 44))
        XCTAssertEqual(key.size.width, icon.size.width, accuracy: 0.5)
        XCTAssertEqual(key.size.height, icon.size.height, accuracy: 0.5)
        XCTAssertEqual(key.peak, icon.peak, accuracy: 0.03)
    }

    private func fitted(_ view: some View) -> CGSize {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 200, height: 200))
    }

    private func ink(_ view: some View) throws -> Ink {
        let scale: CGFloat = 4
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let alpha = stride(from: 3, to: pixels.count, by: 4).map { Int(pixels[$0]) }
        func isInked(_ x: Int, _ y: Int) -> Bool { alpha[y * width + x] > 64 }

        let columns = (0..<width).filter { x in (0..<height).contains { isInked(x, $0) } }
        let rows = (0..<height).filter { y in (0..<width).contains { isInked($0, y) } }
        let left = try XCTUnwrap(columns.first, "什么都没画出来")
        let right = try XCTUnwrap(columns.last)
        let top = try XCTUnwrap(rows.first)
        let bottom = try XCTUnwrap(rows.last)
        let middle = (top + bottom) / 2
        let start = (left...right).first { isInked($0, middle) } ?? left
        let end = (start...right).first { !isInked($0, middle) } ?? right + 1
        return Ink(
            size: CGSize(width: CGFloat(right - left + 1) / scale, height: CGFloat(bottom - top + 1) / scale),
            leadingStroke: CGFloat(end - start) / scale,
            peak: Double(alpha.max() ?? 0) / 255
        )
    }
}
