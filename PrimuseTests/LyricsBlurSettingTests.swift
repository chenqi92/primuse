import Foundation
import PrimuseKit
import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 「非当前歌词模糊」开关管所有换句样式:选了「层叠弹性」时,开关关着非当前行就是清楚的。
/// 以前层叠弹性不看开关一律虚化,用户关了开关歌词还是虚的。
@MainActor
final class LyricsBlurSettingTests: XCTestCase {
    func testCascadeMotionBlursInactiveRowsOnlyWhenTheSettingIsOn() async throws {
        try XCTSkipIf(UIAccessibility.isReduceTransparencyEnabled,
                      "The current accessibility setting disables lyric blur")
        let off = try await edgeEnergy(motion: "cascade", blursInactiveLyrics: false)
        let on = try await edgeEnergy(motion: "cascade", blursInactiveLyrics: true)
        XCTAssertGreaterThan(on, 0, "The fixture must render lyrics")
        XCTAssertGreaterThan(off, on * 1.2, "With the setting off, cascade must not blur the other rows")
    }

    func testSmoothMotionBlursInactiveRowsOnlyWhenTheSettingIsOn() async throws {
        try XCTSkipIf(UIAccessibility.isReduceTransparencyEnabled,
                      "The current accessibility setting disables lyric blur")
        let off = try await edgeEnergy(motion: "standard", blursInactiveLyrics: false)
        let on = try await edgeEnergy(motion: "standard", blursInactiveLyrics: true)
        XCTAssertGreaterThan(on, 0, "The fixture must render lyrics")
        XCTAssertGreaterThan(off, on * 1.2, "Turning the setting on blurs the other rows")
    }

    /// 歌词页画出来以后,相邻像素亮度差的总和:虚化抹平字的边缘,这个数就小。
    private func edgeEnergy(motion: String, blursInactiveLyrics: Bool) async throws -> Double {
        let suite = "LyricsBlurSettingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(motion, forKey: PlayerAppearancePreferences.lyricsMotionKey)
        defaults.set(blursInactiveLyrics, forKey: PlayerAppearancePreferences.blursInactiveLyricsKey)
        defaults.set(false, forKey: PlayerAppearancePreferences.showsLyricsInterludeKey)
        let player = AudioPlayerService(
            playbackSettings: PlaybackSettingsStore(defaults: defaults),
            activateAudioSession: { _ in }
        )
        player.currentTime = 9
        let lines = (0..<14).map { index in
            LyricLine(timestamp: Double(index * 2), text: "Lyric line number \(index) here")
        }
        let content = LyricsScrollView(
            document: PlayerLyricsDocument(lines), lyricsWritingDirection: .leftToRight, lyricsRevision: 0,
            isResolvingLyrics: false, player: player, songID: "blur-setting-\(motion)",
            commentSongID: nil, commentAnchors: [:],
            isSceneActive: true, isScrapingCurrentSong: false, canTranscribeAudio: false,
            isScrapeActionUnavailable: true, onAutomaticScrape: {}, onTranscribeAudio: {},
            onBackgroundTap: {}, onShareLyricLine: { _ in },
            translatedTextByLineID: [:], translationActivity: .idle
        )
        .defaultAppStorage(defaults)
        .environment(\.colorScheme, .dark)
        .frame(width: 390, height: 540)
        .background(.black)
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 540)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(900))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: host.view.bounds.size, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(motion)-blur-\(blursInactiveLyrics ? "on" : "off")"
        attachment.lifetime = .keepAlways
        add(attachment)
        return try Self.edgeEnergy(of: XCTUnwrap(image.cgImage))
    }

    private static func edgeEnergy(of image: CGImage) throws -> Double {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        func luminance(_ x: Int, _ y: Int) -> Double {
            let offset = (y * width + x) * 4
            return 0.299 * Double(bytes[offset]) + 0.587 * Double(bytes[offset + 1]) + 0.114 * Double(bytes[offset + 2])
        }
        var energy = 0.0
        for y in 0..<height {
            for x in 1..<width {
                energy += abs(luminance(x, y) - luminance(x - 1, y))
            }
        }
        return energy
    }
}
