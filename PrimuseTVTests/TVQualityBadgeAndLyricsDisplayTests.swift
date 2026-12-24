#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import PrimuseTV

/// 播放页音质标签的三种写法,以及「设置 › 歌词」里的逐字波浪、波浪起伏与歌词行距真的管用。
@MainActor
final class TVQualityBadgeAndLyricsDisplayTests: XCTestCase {
    private static let tiers: [TVPlaybackAudioInfo.Tier] = [
        .highResolution, .cd, .lossless, .standard, .dsd, .dts, .appleMusic, .unknown,
    ]

    private func makeDefaults() throws -> UserDefaults {
        let suite = "TVQualityBadgeAndLyricsDisplayTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    // MARK: - 音质标签

    func testBadgeKeepsIconAndTextUntilAnotherStyleIsChosen() {
        func width(_ badge: TVAudioQualityBadge) -> CGFloat {
            UIHostingController(rootView: badge.fixedSize())
                .sizeThatFits(in: CGSize(width: 800, height: 200)).width
        }
        XCTAssertEqual(AudioQualityBadgeContent.televisionDefault, .symbolAndWords)
        for tier in Self.tiers {
            let standard = width(TVAudioQualityBadge(tier: tier))
            let words = width(TVAudioQualityBadge(tier: tier, content: .words))
            let icon = width(TVAudioQualityBadge(tier: tier, content: .symbolOnly))
            XCTAssertEqual(width(TVAudioQualityBadge(tier: tier, content: .symbolAndWords)), standard, accuracy: 0.5)
            XCTAssertLessThan(words, standard - 10, "\(tier)")
            XCTAssertLessThan(icon, standard - 10, "\(tier)")
            XCTAssertGreaterThan(icon, 30, "\(tier)")
        }
    }

    /// 只画图标时 Hi-Res 和无损不能只靠底色分;平时的图标不变。
    func testIconOnlyBadgeTellsHiResFromLossless() {
        XCTAssertEqual(TVAudioQualityBadge(tier: .highResolution).symbol, TVAudioQualityBadge(tier: .lossless).symbol)
        XCTAssertNotEqual(
            TVAudioQualityBadge(tier: .highResolution, content: .symbolOnly).symbol,
            TVAudioQualityBadge(tier: .lossless, content: .symbolOnly).symbol
        )
        for tier in Self.tiers {
            for content in AudioQualityBadgeContent.allCases {
                let symbol = TVAudioQualityBadge(tier: tier, content: content).symbol
                XCTAssertNotNil(UIImage(systemName: symbol), symbol)
            }
        }
    }

    // MARK: - 歌词

    private struct DisplayProbe: View {
        var display = TVLyricsDisplayPreferences()
        let report: (LyricSyllableWaveFeel?, CGFloat) -> Void

        var body: some View {
            let _ = report(display.wave, display.rowSpacing)
            Color.clear
        }
    }

    func testLyricsPageFollowsTheWaveAndSpacingSettings() throws {
        let defaults = try makeDefaults()
        func read() -> (wave: LyricSyllableWaveFeel?, spacing: CGFloat) {
            var result: (wave: LyricSyllableWaveFeel?, spacing: CGFloat) = (nil, 0)
            // 画一遍,页面才会去读设置。
            _ = ImageRenderer(content: DisplayProbe { wave, spacing in
                result = (wave, spacing)
            }.frame(width: 10, height: 10).defaultAppStorage(defaults)).cgImage
            return result
        }
        // 没动过时:不做波浪,行距和以前一样。
        XCTAssertNil(read().wave)
        XCTAssertEqual(read().spacing, 30)

        defaults.set(true, forKey: LyricSyllableWavePolicy.preferenceKey)
        XCTAssertEqual(read().wave, .lively)
        defaults.set(LyricSyllableWaveFeel.gentle.rawValue, forKey: LyricSyllableWaveFeel.preferenceKey)
        XCTAssertEqual(read().wave, .gentle)
        defaults.set(false, forKey: LyricSyllableWavePolicy.preferenceKey)
        XCTAssertNil(read().wave)

        defaults.set(LyricLineSpacing.compact.rawValue, forKey: LyricLineSpacing.preferenceKey)
        XCTAssertEqual(read().spacing, 12)
        defaults.set(LyricLineSpacing.relaxed.rawValue, forKey: LyricLineSpacing.preferenceKey)
        XCTAssertEqual(read().spacing, 66)
    }

    func testKaraokeLineRisesTheWayTheSettingSays() {
        let line = [LyricSyllable(text: "la", start: 0, end: 0.4), LyricSyllable(text: "lu", start: 0.4, end: 0.8)]
        func raise(_ wave: LyricSyllableWaveFeel?, at time: TimeInterval) -> [Double] {
            let view = TVKaraokeLine(
                syllables: [], currentTime: time, size: 28, tint: .clear, writingDirection: .leftToRight, wave: wave
            )
            return line.indices.map { view.syllableRaise(line, at: $0, hold: 1) }
        }
        // 0.38 秒时第二个字还没轮到:只有平缓的浪已经带着它往上走。
        XCTAssertEqual(raise(nil, at: 0.38)[1], 0)
        XCTAssertEqual(raise(.lively, at: 0.38)[1], 0)
        XCTAssertGreaterThan(raise(.gentle, at: 0.38)[1], 0.3)
        // 整句唱完后:默认效果里唱过的字还浮着(等整句一起落回),两种浪都已经落平。
        XCTAssertEqual(raise(nil, at: 1.5), [1, 1])
        XCTAssertEqual(raise(.lively, at: 1.5), [0, 0])
        XCTAssertEqual(raise(.gentle, at: 1.5), [0, 0])
    }

    /// 两行之间正好空出设置里那一档的距离。
    func testLyricRowsSitAsFarApartAsTheSettingSays() throws {
        for spacing in LyricLineSpacing.allCases {
            let distance = CGFloat(spacing.distance(standard: Double(TVLyricsDisplayPreferences.standardRowSpacing)))
            let layout = TVNowPlayingView.CenteredLyricsLayout(center: 0, spacing: distance) {
                Color.white.frame(height: 20)
                Color.white.frame(height: 20)
            }
            let lit = try litRows(layout.frame(width: 40, height: 400))
            let firstEnd = try XCTUnwrap(lit.indices.first { lit[$0] && !lit[$0 + 1] })
            let secondStart = try XCTUnwrap(lit.indices.first { $0 > firstEnd && lit[$0] })
            XCTAssertEqual(CGFloat(secondStart - firstEnd - 1), distance, accuracy: 1, spacing.rawValue)
        }
    }

    /// 中间那一列每一行有没有画上东西,自上而下。
    private func litRows<Content: View>(_ content: Content) throws -> [Bool] {
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        let bytesPerRow = image.width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * image.height)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return (0..<image.height).map { pixels[$0 * bytesPerRow + (image.width / 2) * 4 + 3] > 128 }
    }
}
#endif
