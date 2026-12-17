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

    func testBackingVocalStartsBetweenPlayerSamples() async throws {
        let raw = """
        [00:09.00]<00:09.00>雾<00:09.50>来<00:10.00>（<00:10.20>清风<00:10.40>吹过<00:10.60>蓝色<00:10.80>海面<00:11.30>）<00:11.60>雾<00:12.00>散
        [00:13.00]天晴
        """
        let lines = LyricTrackSelectionPolicy.presenting(
            LyricsContentParser.parseText(raw), selection: .automatic, showsBundledTranslations: true
        ).lines
        XCTAssertEqual(lines.first?.background?.first?.text, "清风吹过蓝色海面")
        // 主唱在 10–11.6 秒之间停唱。只给播放器 10 秒这一次采样，
        // 等插值时钟走到上限，此时只有小字和声应该变亮。
        try await withLyricsScreen(lines, at: 10, motion: "standard", blursInactiveLyrics: false) { player, _, snapshot in
            let before = try Self.edgeEnergy(of: XCTUnwrap(snapshot().cgImage))
            player.isPlaying = true
            defer { player.isPlaying = false }
            try await Task.sleep(for: .milliseconds(1200))
            XCTAssertEqual(player.currentTime, 10)
            let singing = try Self.edgeEnergy(of: XCTUnwrap(snapshot().cgImage))
            XCTAssertGreaterThan(singing, before * 1.2)
        }
    }

    func testPausedSeekReturnsToTheSameBackingVocalRow() async throws {
        let raw = """
        [00:01.00]雾在山间
        [00:04.00]<00:04.00>云<00:04.50>(风<00:05.00>起)<00:05.50>开<00:06.00>(雨<00:06.50>停)<00:07.00>
        [00:07.00]木桥轻晃
        [00:09.00]<00:09.00>星光<00:10.00>(晚<00:10.50>风)<00:11.00>(桨<00:11.50>声)<00:12.00>(轻<00:12.50>唱)<00:13.00>(慢<00:13.50>归)<00:14.00>
        [00:14.00]清晨的港湾
        [00:17.00]白帆
        """
        let lines = LyricTrackSelectionPolicy.presenting(
            LyricsContentParser.parseText(raw), selection: .automatic, showsBundledTranslations: true
        ).lines
        try await withLyricsScreen(lines, at: 4.7, motion: "standard", blursInactiveLyrics: false) { player, view, _ in
            @MainActor func firstScroll(in view: UIView) -> UIScrollView? {
                if let scroll = view as? UIScrollView { return scroll }
                return view.subviews.lazy.compactMap { firstScroll(in: $0) }.first
            }
            let scroll = try XCTUnwrap(firstScroll(in: view))
            let anchor = scroll.contentOffset.y
            for time in [7.5, 12.2, 14.5, 6.3] {
                player.currentTime = time
                try await Task.sleep(for: .milliseconds(700))
                if time == 6.3 {
                    XCTAssertEqual(scroll.contentOffset.y, anchor, accuracy: 1)
                } else {
                    XCTAssertGreaterThan(scroll.contentOffset.y, anchor + 20)
                }
            }
        }
    }

    private func edgeEnergy(motion: String, blursInactiveLyrics: Bool) async throws -> Double {
        let lines = (0..<14).map { index in
            LyricLine(timestamp: Double(index * 2), text: "Lyric line number \(index) here")
        }
        return try await withLyricsScreen(lines, at: 9, motion: motion, blursInactiveLyrics: blursInactiveLyrics) { _, _, snapshot in
            let image = snapshot()
            let attachment = XCTAttachment(image: image)
            attachment.name = "\(motion)-blur-\(blursInactiveLyrics ? "on" : "off")"
            attachment.lifetime = .keepAlways
            add(attachment)
            return try Self.edgeEnergy(of: XCTUnwrap(image.cgImage))
        }
    }

    private func withLyricsScreen<T>(
        _ lines: [LyricLine], at time: TimeInterval, motion: String, blursInactiveLyrics: Bool,
        inspect: @MainActor (AudioPlayerService, UIView, @MainActor () -> UIImage) async throws -> T
    ) async throws -> T {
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
        player.currentTime = time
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
        let renderer = UIGraphicsImageRenderer(size: host.view.bounds.size, format: format)
        return try await inspect(player, host.view) {
            renderer.image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
        }
    }

    /// 相邻像素亮度差的总和。字变亮时增大，虚化抹平边缘时减小。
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
