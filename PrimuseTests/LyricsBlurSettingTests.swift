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
            let scroll = try XCTUnwrap(Self.firstScroll(in: view))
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

    func testNaturalChangesScrollThroughIntermediatePositions() async throws {
        try XCTSkipIf(!UIView.areAnimationsEnabled || UIAccessibility.isReduceMotionEnabled)
        for style in PlayerLyricsMotion.allCases {
            let wordTimed = style != .cascade
            let lines = (0..<(wordTimed ? 64 : 20)).map { index in
                let time = Double(index * 2)
                let text = "云从长桥那头来 \(index)"
                return LyricLine(timestamp: time, text: text,
                    syllables: wordTimed ? [.init(text: text, start: time, end: time + 2)] : nil)
            }
            try await withLyricsScreen(lines, at: 13.35, motion: style.rawValue, blursInactiveLyrics: false,
                                       retained: style != .pulse) { player, view, _ in
                let scroll = try XCTUnwrap(Self.firstScroll(in: view))
                let start = scroll.contentOffset.y
                player.isPlaying = true
                defer { player.isPlaying = false }
                var offsets: [CGFloat] = []
                for _ in 0..<75 {
                    try await Task.sleep(for: .milliseconds(20))
                    offsets.append(scroll.contentOffset.y - start)
                }
                let travel = try XCTUnwrap(offsets.last)
                XCTAssertGreaterThan(travel, 20, style.rawValue)
                let middle = offsets.filter { $0 > travel * 0.1 && $0 < travel * 0.9 }
                XCTAssertGreaterThan(Set(middle).count, 3, "换句不能一帧跳到终点：\(style.rawValue)")
                XCTAssertLessThanOrEqual(try XCTUnwrap(offsets.max()), travel + 1)
                XCTAssertEqual(try XCTUnwrap(offsets.dropLast(5).last), travel, accuracy: 1)
            }
        }
    }

    private func syllableInk(_ view: KaraokeLineView) throws -> (width: Int, pixels: [UInt8]) {
        let renderer = ImageRenderer(content: view.padding(14).environment(\.displayScale, 3))
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage?.cgImage)
        let width = image.width
        var pixels = [UInt8](repeating: 0, count: width * image.height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: image.height))
        }
        return (width, pixels)
    }

    func testRisingCharactersStayInTheirColumnAndHeldNotesMoveBetweenPixels() throws {
        try XCTSkipIf(UIAccessibility.isReduceMotionEnabled)
        for (text, frames, size) in [("风经", 27, 32.0), ("云在", 27, 35.5), ("湖宁", 180, 35.5)] {
            let line = LyricLine(timestamp: 0, text: text, syllables: [
                .init(text: String(text.prefix(1)), start: 0, end: 0.25, endTiming: .explicit),
                .init(text: String(text.suffix(1)), start: 0.25, end: 0.25 + Double(frames) / 60, endTiming: .explicit)
            ])
            // 只量底字，避免扫光从左到右的亮度变化带偏重心。
            let centers = try (0...frames).map { frame -> CGPoint in
                let time = 0.25 + Double(frame) / 60
                let (width, pixels) = try syllableInk(KaraokeLineView(
                    line: line, isDuet: false, fontSize: size, weight: .semibold,
                    activeColor: .clear, inactiveColor: .white, timeAt: { _ in time }, fixedTime: time
                ))
                var mass = 0, x = 0, y = 0
                for i in pixels.indices where i % width > width / 2 {
                    let ink = Int(pixels[i])
                    mass += ink
                    x += ink * (i % width)
                    y += ink * (i / width)
                }
                let total = Double(try XCTUnwrap(mass > 0 ? mass : nil, "未能绘制字形"))
                return CGPoint(x: Double(x) / total, y: Double(y) / total)
            }
            let xs = centers.map(\.x)
            XCTAssertLessThan(try XCTUnwrap(xs.max()) - XCTUnwrap(xs.min()), 0.15, text)
            let steps = zip(centers, centers.dropFirst()).map { $0.y - $1.y }
            XCTAssertGreaterThan(steps.reduce(0, +), 5, text)
            if frames == 180 {
                XCTAssertLessThan(try XCTUnwrap(steps.max()), 0.4)
                XCTAssertGreaterThan(try XCTUnwrap(steps.min()), -0.03)
                XCTAssertGreaterThan(steps.filter { $0 > 0.01 }.count, 160)
            }
        }
    }

    func testShortFinalGlyphLiftsAndFillsBeforeTheNextLineTakesOver() throws {
        let line = LyricLine(timestamp: 1, text: "舟舟", syllables: [
            .init(text: "舟", start: 1, end: 1.36),
            .init(text: "舟", start: 1.36, end: 1.48)
        ])
        let next = LyricLine(timestamp: 1.48, text: "静水映云")
        let end = try XCTUnwrap(LyricPlaybackPositionPolicy.wordLevelDeactivationTime(
            in: [line, next], afterLine: 0, lookahead: 0.10))
        func lastGlyph(_ time: TimeInterval, fillOnly: Bool = false,
                       wave: LyricSyllableWaveFeel? = nil) throws -> (top: Int, ink: Int) {
            let view = KaraokeLineView(
                line: line, isDuet: false, fontSize: 48, weight: .bold,
                activeColor: fillOnly ? .white : .clear, inactiveColor: fillOnly ? .clear : .white,
                timeAt: { _ in time }, fixedTime: time, isPlaybackActive: false,
                deactivationTime: end, holdsCompletedFillOnDeactivation: true,
                wavesSyllables: wave != nil, waveFeel: wave ?? .lively
            )
            let (width, alpha) = try syllableInk(view)
            let right = alpha.indices.filter { $0 % width > width / 2 + 2 && alpha[$0] > 100 }
            return ((right.first ?? alpha.count) / width, right.count)
        }
        let idle = try lastGlyph(1.15)
        let peak = try lastGlyph(end - 0.05)
        if UIAccessibility.isReduceMotionEnabled {
            XCTAssertEqual(peak.top, idle.top, accuracy: 1)
            return
        }
        XCTAssertGreaterThan(idle.top - peak.top, 8)
        XCTAssertEqual(try lastGlyph(end).top, idle.top, accuracy: 1)
        for wave in LyricSyllableWaveFeel.allCases {
            XCTAssertGreaterThan(try idle.top - lastGlyph(end - 0.05, wave: wave).top, 8)
        }
        let midway = try lastGlyph(end - 0.06, fillOnly: true).ink
        let full = try lastGlyph(end, fillOnly: true).ink
        XCTAssertGreaterThan(midway, full / 5)
        XCTAssertLessThan(midway, full * 4 / 5)
        XCTAssertEqual(try lastGlyph(end - 0.05).top, peak.top)
    }

    func testHandoffReboundsAndSettlesWithoutAccumulatingOffsets() throws {
        for style in PlayerLyricsMotion.allCases {
            let step = try XCTUnwrap(LyricLineHandoff(from: 6, to: 7, distance: 72, viewportHeight: 450,
                                                      elapsed: 2, style: style))
            let timeline = (0...120).map { Double($0) / 100 }
            let y = timeline.map { step.offset(for: 7, at: $0) }
            XCTAssertEqual(y.first, 0)
            XCTAssertEqual(y.last, 0)
            XCTAssertLessThan(try XCTUnwrap(y.min()), -2)
            let scroll = Spring.smooth(duration: LyricLineHandoff.scrollDuration)
            let travel = zip(timeline, y).map { time, offset in
                72 * scroll.value(target: 1.0, time: time) - offset
            }
            XCTAssertGreaterThan(try XCTUnwrap(travel.max()), 73)
            XCTAssertLessThan(try XCTUnwrap(travel.max()), 78)
            XCTAssertEqual(try XCTUnwrap(travel.last), 72, accuracy: 0.1)
            XCTAssertEqual(step.offset(for: 6, at: 0.15), 0)
            if style == .cascade {
                XCTAssertGreaterThan(step.offset(for: 9, at: 0.15), step.offset(for: 8, at: 0.15))
                XCTAssertGreaterThan(step.offset(for: 8, at: 0.15), 0)
                XCTAssertEqual(step.offset(for: 12, at: 1.2), 0)
            } else {
                XCTAssertEqual(step.offset(for: 8, at: 0.15), 0)
            }
        }
    }

    func testSeeksFastChangesAndRestoresSkipTheExtraBounce() {
        for (previous, next, distance, elapsed) in [(-1, 0, 60.0, 2.0), (3, 2, -40, 2),
                                                   (3, 5, 90, 2), (3, 4, 60, 0.3), (3, 4, 500, 2)] {
            XCTAssertNil(LyricLineHandoff(from: previous, to: next, distance: distance, viewportHeight: 450,
                                          elapsed: elapsed, style: .cascade))
        }
    }

    func testTappingAVisibleLineReordersBothSidesAndSettlesInEitherDirection() throws {
        for direction in [-1.0, 1.0] {
            let step = try XCTUnwrap(LyricLineHandoff(from: 3, to: 8, distance: 154 * direction,
                viewportHeight: 460, elapsed: 0.3, style: .standard, tapped: true))
            XCTAssertEqual(step.delay(for: 8), 0)
            XCTAssertGreaterThan(step.delay(for: 6), step.delay(for: 7))
            XCTAssertEqual(step.delay(for: 6), step.delay(for: 10))
            XCTAssertGreaterThan(step.offset(for: 6, at: 0.15) * direction, step.offset(for: 8, at: 0.15) * direction)
            for row in 0...18 {
                XCTAssertEqual(step.offset(for: row, at: 0), 0)
                XCTAssertEqual(step.offset(for: row, at: 1.1), 0)
            }
            XCTAssertNil(LyricLineHandoff(from: 3, to: 8, distance: 600 * direction,
                viewportHeight: 460, elapsed: 2, style: .cascade, tapped: true))
        }
    }

    func testTapOnlyReordersOnceAfterPlaybackAcceptsTheSeek() {
        let tracker = LyricHandoffTracker()
        tracker.requestTap(12, now: 1)
        XCTAssertFalse(tracker.consumeTap(at: 30, now: 1.01))
        XCTAssertTrue(tracker.consumeTap(at: 12.2, now: 1.23))
        XCTAssertFalse(tracker.consumeTap(at: 12.24, now: 1.25))
        tracker.requestTap(12, now: 2)
        tracker.requestTap(16, now: 2.1)
        XCTAssertFalse(tracker.consumeTap(at: 12, now: 2.12))
        XCTAssertFalse(tracker.consumeTap(at: 16, now: 4))
        tracker.requestTap(20, now: 5)
        tracker.cancelTap()
        XCTAssertFalse(tracker.consumeTap(at: 20, now: 5.01))
    }

    private static func firstScroll(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        return view.subviews.lazy.compactMap { firstScroll(in: $0) }.first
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
        _ lines: [LyricLine], at time: TimeInterval, motion: String, blursInactiveLyrics: Bool, retained: Bool = false,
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
        let presentation = retained ? NowPlayingLyricsPresentation() : nil
        presentation?.isVisible = true
        let lyrics = LyricsScrollView(
            document: PlayerLyricsDocument(lines), lyricsWritingDirection: .leftToRight, lyricsRevision: 0,
            isResolvingLyrics: false, player: player, songID: "blur-setting-\(motion)",
            commentSongID: nil, commentAnchors: [:],
            isSceneActive: true, presentation: presentation, preparesHiddenPosition: retained,
            isScrapingCurrentSong: false, canTranscribeAudio: false,
            isScrapeActionUnavailable: true, onAutomaticScrape: {}, onTranscribeAudio: {},
            onBackgroundTap: {}, onShareLyricLine: { _ in },
            translatedTextByLineID: [:], translationActivity: .idle
        )
        let content = Group {
            if let presentation {
                PlayerLyricsViewportSlot(collapsesChromeOnScroll: true)
                    .modifier(PlayerLyricsViewportOverlay(isActive: true, presentation: presentation,
                                                           prewarmsLyrics: true) { _ in lyrics })
            } else {
                lyrics
            }
        }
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
