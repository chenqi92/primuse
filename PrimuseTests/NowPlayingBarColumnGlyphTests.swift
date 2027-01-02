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

/// 音乐播放页歌名那一块的可选样子(#732):默认和原来一样;居中时歌名对着整行居中,不压到两边的按钮。
@MainActor
final class PlayerTitleAreaTests: XCTestCase {
    private let width: CGFloat = 340
    private let appearance = NowPlayingAppearance(colorScheme: .dark, contrast: .standard)

    private func makeDefaults() throws -> UserDefaults {
        let suite = "PlayerTitleAreaTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    /// 画出来的部分横着从哪儿到哪儿。
    private func span(_ view: some View) throws -> ClosedRange<CGFloat> {
        let scale: CGFloat = 2
        let renderer = ImageRenderer(content: view.frame(width: width, height: 60))
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let inked = (0..<image.width).filter { x in
            (0..<image.height).contains { pixels[($0 * image.width + x) * 4 + 3] > 64 }
        }
        let first = try XCTUnwrap(inked.first, "什么都没画出来")
        let last = try XCTUnwrap(inked.last)
        return CGFloat(first) / scale...CGFloat(last + 1) / scale
    }

    /// 喜欢一颗在前,MV 与更多两颗在后;`inked` 说只看哪一块画在哪儿。
    private func row(isCentered: Bool, titleWidth: CGFloat?, inksTitle: Bool, buttons: Int = 3) -> some View {
        PlayerTitleRow(isCentered: isCentered) {
            Color.white.opacity(inksTitle ? 1 : 0)
                .frame(width: titleWidth, height: 20)
                .frame(maxWidth: titleWidth == nil ? .infinity : nil)
        } controls: { part in
            let key = Color.white.opacity(inksTitle ? 0 : 1).frame(width: 44, height: 44)
            if part.includesTrailing, buttons > 2 { key }
            if part.includesLeading, buttons > 0 { key }
            if part.includesTrailing, buttons > 1 { key }
        }
    }

    func testTitleStaysLeadingByDefault() throws {
        let title = try span(row(isCentered: false, titleWidth: 80, inksTitle: true))
        XCTAssertEqual(title.lowerBound, 0, accuracy: 0.5)
        let keys = try span(row(isCentered: false, titleWidth: 80, inksTitle: false))
        XCTAssertEqual(keys.upperBound, width, accuracy: 0.5)
        XCTAssertEqual(keys.upperBound - keys.lowerBound, 44 * 3 + 4 * 2, accuracy: 0.5, "三颗按钮都排在后面")
    }

    func testCenteredTitleSitsInTheMiddleOfTheWholeRow() throws {
        for buttons in 0...3 {
            let title = try span(row(isCentered: true, titleWidth: 80, inksTitle: true, buttons: buttons))
            XCTAssertEqual((title.lowerBound + title.upperBound) / 2, width / 2, accuracy: 0.5, "\(buttons) 颗按钮")
        }
        let keys = try span(row(isCentered: true, titleWidth: 80, inksTitle: false))
        XCTAssertEqual(keys.lowerBound, 0, accuracy: 0.5)
        XCTAssertEqual(keys.upperBound, width, accuracy: 0.5)
    }

    /// 从右到左的界面里两边的按钮跟着对调。
    func testCenteredRowMirrorsInRightToLeftLayouts() throws {
        let only = row(isCentered: true, titleWidth: 80, inksTitle: false, buttons: 1)
        let ltr = try span(only)
        XCTAssertEqual(ltr.lowerBound, 0, accuracy: 0.5)
        XCTAssertEqual(ltr.upperBound, 44, accuracy: 0.5)
        let rtl = try span(only.environment(\.layoutDirection, .rightToLeft))
        XCTAssertEqual(rtl.lowerBound, width - 44, accuracy: 0.5)
        XCTAssertEqual(rtl.upperBound, width, accuracy: 0.5)
    }

    /// 长歌名占满中间,两边让出较宽那一侧的按钮。
    func testLongCenteredTitleKeepsClearOfTheButtons() throws {
        let title = try span(row(isCentered: true, titleWidth: nil, inksTitle: true))
        let side: CGFloat = 44 * 2 + 4 + 8
        XCTAssertEqual(title.lowerBound, side, accuracy: 0.5)
        XCTAssertEqual(title.upperBound, width - side, accuracy: 0.5)
        let alone = try span(row(isCentered: true, titleWidth: nil, inksTitle: true, buttons: 0))
        XCTAssertEqual(alone.upperBound - alone.lowerBound, width, accuracy: 0.5)
    }

    func testMarqueeTextCentersOnlyWhenAsked() throws {
        func text(_ isCentered: Bool) -> some View {
            MarqueeText(text: "Boats", font: .title3, isCentered: isCentered).foregroundStyle(.white)
        }
        XCTAssertEqual(try span(text(false)).lowerBound, 0, accuracy: 3)
        let centered = try span(text(true))
        XCTAssertEqual((centered.lowerBound + centered.upperBound) / 2, width / 2, accuracy: 3)
    }

    func testOptionsStartOffAndReachTheTitleArea() throws {
        let defaults = try makeDefaults()
        final class Seen { var style: PlayerTitleAreaStyle? }
        func style() throws -> PlayerTitleAreaStyle {
            let seen = Seen()
            let area = PlayerTitleArea { style in
                let _ = (seen.style = style)
                Color.white.frame(width: 4, height: 4)
            }
            XCTAssertNotNil(ImageRenderer(content: area.defaultAppStorage(defaults)).cgImage)
            return try XCTUnwrap(seen.style)
        }
        let off = try style()
        XCTAssertFalse(off.isCentered || off.isEnlarged || off.showsYearAndGenre)
        XCTAssertEqual(off.titleFont(.title3), .title3)
        for key in PlayerTitleAreaPreferences.keys { defaults.set(true, forKey: key) }
        let on = try style()
        XCTAssertTrue(on.isCentered && on.isEnlarged && on.showsYearAndGenre)
        XCTAssertEqual(on.titleFont(.title3), .title2)
        XCTAssertEqual(on.titleFont(.title2), .title)
    }

    /// 有没有年份、流派这一行都一样高,切歌时封面不跟着变大变小。
    func testYearAndGenreRowKeepsItsHeight() {
        func height(_ line: PlayerYearGenreLine?) -> CGFloat {
            UIHostingController(rootView: PlayerYearGenreRow(
                line: line, opensGenre: true, appearance: appearance, style: PlayerTitleAreaStyle(showsYearAndGenre: true),
                holdsControls: false
            ) { EmptyView() }
            .environment(\.playerNavigationAction) { _ in })
            .sizeThatFits(in: CGSize(width: width, height: 200)).height
        }
        let full = height(PlayerYearGenreLine(year: 2018, genreNames: ["Folk"]))
        XCTAssertGreaterThan(full, 0)
        XCTAssertEqual(height(PlayerYearGenreLine(year: 2018, genreNames: ["Folk", "Ambient"])), full)
        XCTAssertEqual(height(PlayerYearGenreLine(year: 2018, genreNames: [])), full)
        XCTAssertEqual(height(PlayerYearGenreLine(year: nil, genreNames: [])), full)
        XCTAssertEqual(height(nil), full)
    }

    /// 示意图的排法(#732):歌名居中时按钮在这一行最右边,字靠前;没有标签的歌按钮也不挪位置。
    func testCenteredHeaderPutsTheButtonsAtTheEndOfTheTagRow() throws {
        func row(_ line: PlayerYearGenreLine?, inksKeys: Bool) -> some View {
            PlayerYearGenreRow(
                line: line, opensGenre: false, appearance: appearance,
                style: PlayerTitleAreaStyle(isCentered: true, showsYearAndGenre: true), holdsControls: true
            ) {
                ForEach(0..<2, id: \.self) { _ in Color.white.opacity(inksKeys ? 1 : 0).frame(width: 44, height: 44) }
            }
        }
        for line in [nil, PlayerYearGenreLine(year: nil, genreNames: [])] as [PlayerYearGenreLine?] {
            let keys = try span(row(line, inksKeys: true))
            XCTAssertEqual(keys.lowerBound, width - 44 * 2 - 4, accuracy: 0.5)
            XCTAssertEqual(keys.upperBound, width, accuracy: 0.5)
        }
        let text = try span(row(PlayerYearGenreLine(year: 2018, genreNames: ["Folk"]), inksKeys: false))
        XCTAssertEqual(text.lowerBound, 0, accuracy: 3)
        let long = try span(row(PlayerYearGenreLine(year: 2018, genreNames: [String(repeating: "Ambient Folk ", count: 8)]), inksKeys: false))
        XCTAssertLessThanOrEqual(long.upperBound, width - 44 * 2 - 4 - 8 + 0.5, "a long genre stays clear of the buttons")
    }

    /// 「简洁」「Primuse 默认」两套一键样式都把这三项关掉,恢复时放回原来的选择。
    func testStylePresetsTurnTheOptionsOffAndRestoreThem() throws {
        let defaults = try makeDefaults()
        let backdrop = PlayerBackdropSettingsStore(defaults: defaults, registersWithCloud: false)
        for key in PlayerTitleAreaPreferences.keys { defaults.set(true, forKey: key) }
        XCTAssertFalse(NowPlayingStylePreset.standard.matches(defaults: defaults, backdropSource: backdrop.settings.source))
        NowPlayingStylePresetApplier.apply(.concise, defaults: defaults, backdrop: backdrop)
        for key in PlayerTitleAreaPreferences.keys { XCTAssertFalse(defaults.bool(forKey: key), key) }
        NowPlayingStylePresetApplier.restore(defaults: defaults, backdrop: backdrop)
        for key in PlayerTitleAreaPreferences.keys { XCTAssertTrue(defaults.bool(forKey: key), key) }
    }
}
