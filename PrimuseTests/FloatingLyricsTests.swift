import AVFoundation
import PrimuseKit
import SwiftUI
import Vision
import XCTest
@testable import Primuse

@MainActor
final class FloatingLyricsTests: XCTestCase {
    private func player() throws -> AudioPlayerService {
        let suite = "FloatingLyricsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        return AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
    }

    private func song(_ id: String) -> Song {
        Song(id: id, title: "Window Lights \(id)", duration: 120, fileFormat: .flac,
             filePath: "\(id).flac", sourceID: "floating-lyrics-fixture")
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    func testDisabledConsumerDoesNotLoadAndTurningOffClearsLyrics() async throws {
        let player = try player()
        player.currentSong = song("a")
        player.currentTime = 5
        var loads = 0
        let service = FloatingLyricsService { _ in
            loads += 1
            return [LyricLine(timestamp: 1, text: "晚风点亮窗边的灯")]
        }
        let consumer = UUID()
        service.setConsumer(consumer, active: false, player: player)
        await Task.yield()
        XCTAssertEqual(loads, 0)
        service.setConsumer(consumer, active: true, player: player)
        try await eventually { service.presentation.current == "晚风点亮窗边的灯" }
        XCTAssertEqual(loads, 1)
        service.setConsumer(consumer, active: false, player: player)
        XCTAssertNil(service.presentation.current)
        XCTAssertNil(service.miniPlayerLine)
        XCTAssertNil(service.songID)
    }

    func testMiniPlayerHoldsLastSungLineAcrossGapsSeeksAndOutro() async throws {
        let player = try player()
        let service = FloatingLyricsService { song in
            guard song.id == "a" else { return [LyricLine(timestamp: 0, text: "   ")] }
            return [
                LyricLine(timestamp: 0, text: ""),
                LyricLine(timestamp: 3, text: "星灯照着纸帆", endTimestamp: 6),
                LyricLine(timestamp: 3, text: "A paper sail in starlight"),
                LyricLine(timestamp: 8, text: "  "),
                LyricLine(timestamp: 12, text: "云朵停在窗台", endTimestamp: 15),
                LyricLine(timestamp: 17, text: "")
            ]
        }
        let consumer = UUID()
        defer { service.setConsumer(consumer, active: false, player: player) }
        player.currentSong = song("a")
        player.currentTime = 9
        service.setConsumer(consumer, active: true, player: player)
        try await eventually { service.miniPlayerLine == "星灯照着纸帆" }
        XCTAssertNil(service.presentation.current)
        XCTAssertEqual(service.presentation.next, "云朵停在窗台")

        player.currentTime = 12
        try await eventually { service.miniPlayerLine == "云朵停在窗台" }
        player.currentTime = 20
        try await eventually { service.presentation.current == nil }
        XCTAssertEqual(service.miniPlayerLine, "云朵停在窗台")
        player.currentTime = 6
        try await eventually { service.miniPlayerLine == "星灯照着纸帆" }
        XCTAssertNil(service.presentation.current)
        player.currentTime = 2
        try await eventually { service.miniPlayerLine == nil }
        player.currentTime = 3
        try await eventually { service.miniPlayerLine == "星灯照着纸帆" }
        player.currentSong = song("b")
        try await eventually { service.songID == "b" && !service.isLoading }
        XCTAssertFalse(service.hasTimedLyrics)
        XCTAssertNil(service.miniPlayerLine)
    }

    func testMiniPlayerGapSettingLeadsToLyricsToggleAndTravelsWithSettings() throws {
        let title = String(localized: "mini_player_show_artist_in_gaps")
        let setting = try XCTUnwrap(SettingsCatalog.search(title).first { $0.id == "player.miniPlayerArtistInGaps" })
        XCTAssertEqual(setting.page, .player)
        XCTAssertEqual(setting.anchorID, "player.miniPlayerLyrics")
        let key = PlayerAppearancePreferences.miniPlayerArtistInGapsKey
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
        for enabled in [true, false] {
            let data = try ListeningShareSettingsPolicy.encode(enabled)
            try ListeningShareSettingsPolicy.validate(data, key: key)
            XCTAssertEqual(try ListeningShareSettingsPolicy.decode(data) as? Bool, enabled)
        }
    }

    /// 极简停靠条的进度线跟随播放页(REQ-602):默认关,搜得到,随设置备份走。
    func testMiniProgressLineOptionIsOffByDefaultAndDiscoverable() throws {
        let key = PlayerAppearancePreferences.miniProgressFollowsPlayerKey
        XCTAssertTrue(OfflineSettingsCatalog.standardKeys.contains(key))
        let suite = "MiniProgress.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: key))
        for query in ["极简模式", "进度线", String(localized: "mini_progress_follows_player_title")] {
            let setting = try XCTUnwrap(SettingsCatalog.search(query).first { $0.id == "player.miniProgressFollowsPlayer" }, query)
            XCTAssertEqual(setting.page, .player)
        }
    }

    /// 每种样式都按停靠条缩小;占的高度和默认那条一样,开关时上下的字不挪位置。
    func testMatchedMiniProgressTrackKeepsTheDockLayout() throws {
        let standard = MiniPlayerMatchedProgressTrack.track(style: .standard, thickness: .standard)
        XCTAssertEqual(standard.restingHeight, 3, accuracy: 0.01, "the default bar keeps its size in the dock")
        XCTAssertNil(standard.knobDiameter)
        XCTAssertEqual(MiniPlayerMatchedProgressTrack.track(style: .dot, thickness: .standard).knobDiameter, 7)
        XCTAssertTrue(MiniPlayerMatchedProgressTrack.track(style: .wave, thickness: .standard).isWave)
        for style in NowPlayingProgressStyle.allCases {
            for thickness in PlayerTrackThickness.allCases {
                XCTAssertLessThanOrEqual(MiniPlayerMatchedProgressTrack.track(style: style, thickness: thickness).restingHeight, 6)
            }
            let suite = "MiniProgress.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(style.rawValue, forKey: PlayerAppearancePreferences.progressStyleKey)
            defaults.set(true, forKey: PlayerAppearancePreferences.progressGlowKey)
            for fraction in [0, 0.5, 1] as [CGFloat] {
                let view = MiniPlayerMatchedProgressTrack(fraction: fraction, advance: nil, isPlaying: true, isSpokenWord: false)
                    .environment(AppServices.shared.themeService)
                    .defaultAppStorage(defaults)
                let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 220, height: 100))
                XCTAssertEqual(size.height, 3, accuracy: 0.5, "\(style) \(fraction)")
                XCTAssertNotNil(ImageRenderer(content: view.frame(width: 220)).cgImage, "\(style) \(fraction)")
            }
        }
    }

    func testOldSongLoadCannotOverwriteNewSongAndSeekWorksWhilePaused() async throws {
        let player = try player()
        var pending: [String: CheckedContinuation<[LyricLine], Never>] = [:]
        let service = FloatingLyricsService { song in
            await withCheckedContinuation { pending[song.id] = $0 }
        }
        let consumer = UUID()
        defer { service.setConsumer(consumer, active: false, player: player) }
        player.currentSong = song("a")
        player.currentTime = 5
        service.setConsumer(consumer, active: true, player: player)
        try await eventually { pending["a"] != nil }
        player.currentSong = song("b")
        try await eventually { pending["b"] != nil }
        pending.removeValue(forKey: "b")?.resume(returning: [
            LyricLine(timestamp: 1, text: "纸船载着星光回航"),
            LyricLine(timestamp: 10, text: "小巷收起最后的灯")
        ])
        try await eventually { service.presentation.current == "纸船载着星光回航" }
        pending.removeValue(forKey: "a")?.resume(returning: [LyricLine(timestamp: 1, text: "旧日的帆停在远方")])
        await Task.yield()
        XCTAssertEqual(service.presentation.current, "纸船载着星光回航")
        player.currentTime = 12
        try await eventually { service.presentation.current == "小巷收起最后的灯" }
        player.currentTime = 0
        try await eventually { service.presentation.current == nil }
        XCTAssertEqual(service.presentation.next, "纸船载着星光回航")
    }

    func testPictureInPictureRestoreWaitsForReplacementLayerInWindow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let picture = LyricsPictureInPicture()
        let first = LyricsSampleBufferView(frame: CGRect(x: 0, y: 0, width: 240, height: 135))
        let replacement = LyricsSampleBufferView(frame: .zero)
        defer {
            picture.showsPreview = false
            picture.detach(first)
            picture.detach(replacement)
            replacement.removeFromSuperview()
        }
        var results: [Bool] = []
        picture.attach(first)
        let layer = try XCTUnwrap(first.layer.sublayers?.compactMap { $0 as? AVSampleBufferDisplayLayer }.first)
        picture.restorePreview { results.append($0) }
        first.layoutIfNeeded()
        await Task.yield()
        XCTAssertTrue(results.isEmpty)
        picture.detach(first)
        picture.attach(replacement)
        window.addSubview(replacement)
        replacement.layoutIfNeeded()
        await Task.yield()
        XCTAssertTrue(results.isEmpty)
        replacement.frame = first.frame
        replacement.setNeedsLayout()
        replacement.layoutIfNeeded()
        try await eventually { !results.isEmpty }
        XCTAssertTrue(replacement.isDisplaying(layer))
        first.frame.size.width = 45
        first.layoutIfNeeded()
        XCTAssertEqual(layer.frame, replacement.bounds)
        XCTAssertEqual(results, [true])
    }

    func testPictureInPictureDismissalRejectsPendingRestorationExactlyOnce() {
        let picture = LyricsPictureInPicture()
        let view = LyricsSampleBufferView()
        defer { picture.detach(view) }
        picture.attach(view)
        var results: [Bool] = []
        picture.restorePreview { results.append($0) }
        picture.restorePreview { results.append($0) }
        XCTAssertEqual(results, [false])
        picture.showsPreview = false
        picture.showsPreview = false
        XCTAssertEqual(results, [false, false])
    }

    func testPictureInPictureKeepsLyricsAfterTheInlineConsumerLeaves() async throws {
        let player = try player()
        player.currentSong = song("a")
        player.currentTime = 5
        let updated = [LyricLine(timestamp: 1, text: "纸船驶过亮着灯的桥")]
        let service = FloatingLyricsService(cachedLyricsLoader: { _ in updated }) { _ in
            [LyricLine(timestamp: 1, text: "星光落在纸船上")]
        }
        let consumer = UUID()
        service.setConsumer(consumer, active: true, player: player)
        try await eventually { service.presentation.current != nil }
        service.setPictureInPictureDemand(true)
        service.setConsumer(consumer, active: false, player: player)
        XCTAssertEqual(service.presentation.current, "星光落在纸船上")
        MetadataAssetStore.postLyricsCached(songID: "a", lines: updated)
        try await eventually { service.presentation.current == updated[0].text }
        service.setPictureInPictureDemand(false)
        XCTAssertNil(service.presentation.current)
    }

    func testLateCachedLyricsRecoverAnEmptyMiniPlayerWithoutToggling() async throws {
        let player = try player()
        player.currentSong = song("late-cache")
        player.currentTime = 5
        let cached = [
            LyricLine(timestamp: 1, text: "雨停后窗边亮起一盏灯"),
            LyricLine(timestamp: 10, text: "小路把星光送到门前")
        ]
        var loads = 0
        var cacheReads: [String] = []
        let service = FloatingLyricsService(cachedLyricsLoader: { id in
            cacheReads.append(id)
            return cached
        }) { _ in
            loads += 1
            return []
        }
        let consumer = UUID()
        defer { service.setConsumer(consumer, active: false, player: player) }
        service.setConsumer(consumer, active: true, player: player)
        try await eventually { loads == 1 && !service.isLoading }
        XCTAssertNil(service.presentation.current)

        MetadataAssetStore.postLyricsCached(songID: "unrelated-song", lines: cached)
        MetadataAssetStore.postLyricsCached(songID: "late-cache", lines: cached)
        try await eventually { service.presentation.current == cached[0].text }
        XCTAssertEqual(cacheReads, ["late-cache"])
        XCTAssertEqual(loads, 1, "A cache notification must not start another source fetch")
        player.currentTime = 12
        try await eventually { service.presentation.current == cached[1].text }

        service.setConsumer(consumer, active: false, player: player)
        MetadataAssetStore.postLyricsCached(songID: "late-cache", lines: cached)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(cacheReads, ["late-cache"])
        XCTAssertNil(service.presentation.current)
    }

    func testLateSourceResultCannotOverwriteNewlyCachedLyrics() async throws {
        let player = try player()
        player.currentSong = song("pending-source")
        player.currentTime = 5
        let cached = [LyricLine(timestamp: 1, text: "新来的月光照亮小巷")]
        var pending: CheckedContinuation<[LyricLine], Never>?
        var sourceReturned = false
        let service = FloatingLyricsService(cachedLyricsLoader: { _ in cached }) { _ in
            let result = await withCheckedContinuation { pending = $0 }
            sourceReturned = true
            return result
        }
        let consumer = UUID()
        defer { service.setConsumer(consumer, active: false, player: player) }
        service.setConsumer(consumer, active: true, player: player)
        try await eventually { pending != nil }
        MetadataAssetStore.postLyricsCached(songID: "pending-source", lines: cached)
        try await eventually { service.presentation.current == cached[0].text }
        pending?.resume(returning: [])
        try await eventually { sourceReturned }
        XCTAssertEqual(service.presentation.current, cached[0].text)
        XCTAssertTrue(service.hasTimedLyrics)
    }

    func testOldCacheReadCannotOverwriteTheNextSong() async throws {
        let player = try player()
        player.currentSong = song("old-cache")
        player.currentTime = 5
        var pending: CheckedContinuation<[LyricLine]?, Never>?
        var cacheReturned = false
        let current = [LyricLine(timestamp: 1, text: "今天的风吹开一扇窗")]
        let service = FloatingLyricsService(cachedLyricsLoader: { _ in
            let result = await withCheckedContinuation { pending = $0 }
            cacheReturned = true
            return result
        }) { song in
            song.id == "next-song" ? current : []
        }
        let consumer = UUID()
        defer { service.setConsumer(consumer, active: false, player: player) }
        service.setConsumer(consumer, active: true, player: player)
        MetadataAssetStore.postLyricsCached(songID: "old-cache", lines: current)
        try await eventually { pending != nil }
        player.currentSong = song("next-song")
        try await eventually { service.presentation.current == current[0].text }
        pending?.resume(returning: [LyricLine(timestamp: 1, text: "昨天的灯留在远处")])
        try await eventually { cacheReturned }
        XCTAssertEqual(service.songID, "next-song")
        XCTAssertEqual(service.presentation.current, current[0].text)
    }

    func testPictureInPictureFrameContainsTextAndCanDisplayImmediately() throws {
        let frame = try XCTUnwrap(LyricsPictureInPicture.makeFrame(
            title: "Window Lights", current: "晚风点亮窗边的灯", next: "纸船载着星光回航"))
        let pixels = try XCTUnwrap(CMSampleBufferGetImageBuffer(frame))
        XCTAssertEqual(CVPixelBufferGetWidth(pixels), 960)
        XCTAssertEqual(CVPixelBufferGetHeight(pixels), 540)
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: false) as? [NSDictionary])
        XCTAssertEqual(attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool, true)
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        var textPixels = 0
        for y in 115..<370 {
            for x in 48..<912 where base[y * stride + x * 4 + 2] > 220 { textPixels += 1 }
        }
        XCTAssertGreaterThan(textPixels, 1000)
        let ciImage = CIImage(cvPixelBuffer: pixels)
        let image = try XCTUnwrap(CIContext().createCGImage(ciImage, from: ciImage.extent))
        let attachment = XCTAttachment(image: UIImage(cgImage: image))
        attachment.name = "Floating lyrics frame"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testVividAppearanceAppliesToLiquidAndMeshCoverBackgrounds() {
        for source in PlayerBackdropSource.allCases {
            for style in PlayerAmbientStyle.allCases {
                XCTAssertEqual(PlayerAppearancePreferences.usesVividMesh(enabled: true, source: source, style: style),
                               source == .liquid || (source == .coverAmbient && style == .mesh))
                XCTAssertFalse(PlayerAppearancePreferences.usesVividMesh(enabled: false, source: source, style: style))
            }
        }
    }

    func testPictureInPictureUsesArtworkColorsAndFitsLongLyrics() throws {
        for (name, color) in [("Blue cover", UIColor.systemBlue), ("Warm cover", UIColor.systemOrange),
                              ("Monochrome cover", UIColor.gray)] {
            let cover = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { renderer in
                color.setFill()
                renderer.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            }
            let palette = ThemeService.extractLiquidPalette(from: cover)
            let frame = try XCTUnwrap(LyricsPictureInPicture.makeFrame(
                title: "Window Lights", current: "晚风把散落的星光轻轻放在窗边，等一艘纸船慢慢回航",
                next: "屋檐下的小灯还亮着", artist: "Paper Harbor", artwork: cover, palette: palette))
            let pixels = try XCTUnwrap(CMSampleBufferGetImageBuffer(frame))
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            let offset = 160 * stride + 480 * 4
            let red = Int(base[offset + 2]), blue = Int(base[offset])
            if name == "Blue cover" { XCTAssertGreaterThan(blue, red + 25) }
            if name == "Warm cover" { XCTAssertGreaterThan(red, blue + 25) }
            if name == "Monochrome cover" { XCTAssertLessThan(abs(red - blue), 3) }
            var secondLinePixels = 0
            for y in 290..<370 {
                for x in 56..<904 {
                    let pixel = y * stride + x * 4
                    if base[pixel] > 220, base[pixel + 1] > 220, base[pixel + 2] > 220 {
                        secondLinePixels += 1
                    }
                }
            }
            XCTAssertGreaterThan(secondLinePixels, 500, "Long lyrics must wrap below the first line")
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            let ciImage = CIImage(cvPixelBuffer: pixels)
            let image = try XCTUnwrap(CIContext().createCGImage(ciImage, from: ciImage.extent))
            let attachment = XCTAttachment(image: UIImage(cgImage: image))
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testVividMeshRendersTheCoverColors() throws {
        let raw: [LiquidBackdropColor] = [
            .init(red: 0.94, green: 0.94, blue: 0.94),
            .init(red: 0.08, green: 0.22, blue: 0.57),
            .init(red: 0.12, green: 0.59, blue: 0.75),
            .init(red: 0.59, green: 0.43, blue: 0.75)
        ]
        let palette = MeshBackdropPalettePolicy.vividPalette(from: raw)
        let view = AdaptiveNowPlayingBackdrop(
            baseColor: Color(red: 0.035, green: 0.043, blue: 0.055),
            primaryAccent: .blue, secondaryAccent: .cyan, darkAccent: .blue,
            primaryOpacity: 0.9, secondaryOpacity: 0.7, hasArtworkPalette: true,
            isVisible: false, isSceneActive: true, isPlaying: false,
            paletteVibrancy: 0.8, paletteLuminance: 0.5,
            meshPalette: palette, usesVividPalette: true
        )
        .frame(width: 390, height: 600)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage)
        let cgImage = try XCTUnwrap(image.cgImage)
        let ciImage = CIImage(cgImage: cgImage)
        var bytes = [UInt8](repeating: 0, count: 390 * 600 * 4)
        CIContext().render(ciImage, toBitmap: &bytes, rowBytes: 390 * 4,
                           bounds: ciImage.extent, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let bluePixels = stride(from: 0, to: bytes.count, by: 4).filter {
            Int(bytes[$0 + 2]) - Int(bytes[$0]) > 35
        }.count
        XCTAssertGreaterThan(bluePixels, 390 * 600 / 3)
        let attachment = XCTAttachment(image: image)
        attachment.name = "Vivid Mesh rendering"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
final class LiquidVividMeshTests: XCTestCase {
    private let palette = MeshBackdropPalettePolicy.vividPalette(from: [
        .init(red: 0.08, green: 0.22, blue: 0.57),
        .init(red: 0.12, green: 0.59, blue: 0.75),
        .init(red: 0.59, green: 0.43, blue: 0.75)
    ])

    func testBassDetectorSeparatesSubBassFromTrebleAtDifferentOutputRates() {
        for rate in [44_100.0, 96_000.0, 192_000.0] {
            let analyzer = FFTAnalyzer.forBass(sampleRate: rate)
            let ring = SpectrumSampleRing()
            func power(of frequency: Double) -> Double {
                let samples = (0..<analyzer.size).map { index in
                    Float(0.3 * sin(2 * .pi * frequency * Double(index) / rate))
                }
                samples.withUnsafeBufferPointer { buffer in
                    _ = ring.write(buffer.baseAddress!, frameCount: buffer.count)
                }
                analyzer.readWindow(from: ring, endingAt: ring.state().written)
                return analyzer.bassPower(sampleRate: rate)
            }
            XCTAssertGreaterThan(power(of: 45), 0.01)
            XCTAssertGreaterThan(power(of: 100), 0.01)
            XCTAssertLessThan(power(of: 2_000), 1e-6)
        }
    }

    func testBassPulsePreservesDarkAndLightTextContrast() throws {
        let base = Color(red: 0.25, green: 0.4, blue: 0.55)
        let original = try pixels(base)
        for isLight in [false, true] {
            let resting = try pixels(base.overlay(PlayerBassPulseFrame(pulse: 0, isLight: isLight, strength: 1)))
            let beat = try pixels(base.overlay(PlayerBassPulseFrame(pulse: 1, isLight: isLight, strength: 1)))
            for offset in stride(from: 0, to: original.count, by: 4) {
                for channel in 0..<3 {
                    let index = offset + channel
                    XCTAssertGreaterThanOrEqual(beat[index], resting[index])
                    if isLight { XCTAssertGreaterThanOrEqual(resting[index], original[index]) }
                    else { XCTAssertLessThanOrEqual(beat[index], original[index]) }
                }
            }
            let middle = (150 * 195 + 97) * 4
            XCTAssertGreaterThan(Int(beat[middle]) - Int(resting[middle]), 10)
        }
    }

    func testVividLiquidMovesAndKeepsCoverColors() throws {
        let first = try pixels(LiquidVividMeshFrame(palette: palette, strength: 0.9, elapsed: 0))
        let later = try pixels(LiquidVividMeshFrame(palette: palette, strength: 0.9, elapsed: 12))
        let changed = stride(from: 0, to: first.count, by: 4).filter {
            abs(Int(first[$0]) - Int(later[$0]))
                + abs(Int(first[$0 + 1]) - Int(later[$0 + 1]))
                + abs(Int(first[$0 + 2]) - Int(later[$0 + 2])) > 12
        }.count
        XCTAssertGreaterThan(changed, 195 * 300 / 10)
        for frame in [first, later] {
            let bluePixels = stride(from: 0, to: frame.count, by: 4).filter {
                Int(frame[$0 + 2]) - Int(frame[$0]) > 35
            }.count
            XCTAssertGreaterThan(bluePixels, 195 * 300 / 3)
            XCTAssertTrue(stride(from: 3, to: frame.count, by: 4).allSatisfy { frame[$0] == 255 })
        }
    }

    func testPausedHiddenVividLiquidAlreadyHasItsMeshOnTheFirstFrame() throws {
        let expected = try pixels(LiquidVividMeshFrame(
            palette: LiquidBackdropPalettePolicy.blobColors(for: palette), strength: 0.9, elapsed: 0
        ))
        let actual = try pixels(LiquidArtworkBackdrop(
            palette: palette, isLight: false, strength: 0.9,
            isVisible: false, isSceneActive: false, isPlaying: false, usesVividPalette: true
        ))
        XCTAssertEqual(actual, expected)
    }

    private func pixels(_ view: some View) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.frame(width: 195, height: 300))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        var bytes = [UInt8](repeating: 0, count: 195 * 300 * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: 195, height: 300, bitsPerComponent: 8,
                bytesPerRow: 195 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 195, height: 300))
        }
        return bytes
    }
}

@MainActor
final class MiniPlayerLyricsRenderingTests: XCTestCase {
    func testLyricsRemainVisibleAcrossPlayerLayoutsAndTextSizes() async throws {
        try await checkRendering(lateLyrics: false)
    }

    func testMountedMinimalPlayerDisplaysLateLyricsAndSeekUpdates() async throws {
        try await checkRendering(lateLyrics: true)
    }

    func testMinimalInsetDisplaysNewlyCachedChineseLyricsWithoutRemounting() async throws {
        try await checkRendering(lateLyrics: true, cachedLyrics: true)
    }

    private func checkRendering(lateLyrics: Bool, cachedLyrics: Bool = false) async throws {
        let suite = "MiniPlayerLyricsRenderingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: PlayerAppearancePreferences.miniPlayerLyricsKey)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults, startsPreparing: true)
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        let artist = lateLyrics && !cachedLyrics ? "Harbor" : nil
        let song = Song(id: suite, title: "天狐 (Live)", artistName: artist, duration: 120, fileFormat: .flac,
                        filePath: "", sourceID: "mini-lyrics-rendering-fixture")
        if cachedLyrics {
            addTeardownBlock { _ = await MetadataAssetStore.shared.invalidateLyricsCache(forSongID: song.id) }
        }
        player.currentSong = song
        player.currentTime = 5
        let service = FloatingLyricsService.shared
        let consumer = UUID()
        service.setConsumer(consumer, active: true, player: player)
        defer { service.setConsumer(consumer, active: false, player: player) }
        let lines = [LyricLine(timestamp: 1, text: cachedLyrics ? "晚风点亮窗边灯" : "Moonlight", endTimestamp: 6),
                     LyricLine(timestamp: 10, text: cachedLyrics ? "纸船载着星光回航" : "Starlight")]
        func publishLyrics() async throws {
            if cachedLyrics {
                XCTAssertNil(service.presentation.current)
                let saved = await MetadataAssetStore.shared.cacheLyrics(lines, forSongID: song.id)
                XCTAssertTrue(saved)
            } else {
                NotificationCenter.default.post(name: .primuseLyricsDidChange, object: song.id,
                                                userInfo: ["lyrics": lines])
            }
            let deadline = Date().addingTimeInterval(1)
            while service.presentation.current != lines[0].text, Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(service.presentation.current, lines[0].text)
        }
        if !lateLyrics { try await publishLyrics() }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.safeAreaRegions = []
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let cases: [(String, CGFloat, DynamicTypeSize)] = lateLyrics
            ? [(cachedLyrics ? "minimal-inset-cache" : "minimal-settings", 390, .large)]
            : [("standard", 390, .large), ("minimal", 390, .large),
               ("minimal-small", 320, .large), ("minimal-large-text", 390, .accessibility1),
               ("minimal-settings", 390, .large), ("minimal-inset", 390, .large)]
        for (name, width, textSize) in cases {
            let dock = MinimalNowPlayingAccessory(onTap: {}, onShowQueue: {})
            let content: AnyView
            switch name {
            case "standard":
                content = AnyView(VStack { Spacer(); LegacyNowPlayingAccessory(onTap: {}) })
            case "minimal-settings":
                content = AnyView(Form {
                    Section { MiniPlayerLyricsToggles(inMenu: false).labelStyle(.titleOnly) }
                }.minimalSafeAreaBar(edge: .bottom) { dock })
            case "minimal-inset", "minimal-inset-cache":
                content = AnyView(Form { Text("Settings") }.safeAreaInset(edge: .bottom) { dock.background(.bar) })
            default:
                content = AnyView(VStack { Spacer(); dock })
            }
            window.frame = CGRect(x: 0, y: 0, width: width, height: 300)
            host.rootView = AnyView(content
                .frame(width: width, height: 300)
                .background(Color.white)
                .environment(player)
                .environment(library)
                .environment(AppServices.shared.sourceManager)
                .environment(\.colorScheme, .light)
                .dynamicTypeSize(textSize)
                .defaultAppStorage(defaults))
            try await Task.sleep(for: .milliseconds(250))
            if cachedLyrics { try assertVisible(lines[0].text, in: host, name: name + "-empty", expected: false) }
            if lateLyrics { try await publishLyrics() }
            try assertVisible(lines[0].text, in: host, name: name)
            if lateLyrics {
                player.currentTime = 7
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertNil(service.presentation.current)
                try assertVisible(lines[0].text, in: host, name: name + "-gap")
                if let artist {
                    defaults.set(true, forKey: PlayerAppearancePreferences.miniPlayerArtistInGapsKey)
                    try await Task.sleep(for: .milliseconds(250))
                    try assertVisible(artist, in: host, name: name + "-gap-artist")
                }
                player.currentTime = 12
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertEqual(service.presentation.current, lines[1].text)
                try assertVisible(lines[1].text, in: host, name: name + "-seek")
                defaults.set(false, forKey: PlayerAppearancePreferences.miniPlayerLyricsKey)
                try await Task.sleep(for: .milliseconds(250))
                try assertVisible(lines[1].text, in: host, name: name + "-disabled", expected: false)
                if let artist {
                    player.currentTime = 7
                    defaults.set(true, forKey: PlayerAppearancePreferences.miniPlayerLyricsKey)
                    try await Task.sleep(for: .milliseconds(250))
                    try assertVisible(artist, in: host, name: name + "-gap-restored")
                    defaults.set(false, forKey: PlayerAppearancePreferences.miniPlayerArtistInGapsKey)
                    try await Task.sleep(for: .milliseconds(250))
                    try assertVisible(lines[0].text, in: host, name: name + "-gap-lyric")
                }
            }
        }
    }

    private func assertVisible(_ lyric: String, in host: UIViewController, name: String,
                               expected: Bool = true) throws {
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = lyric.canBeConverted(to: .ascii) ? ["en-US"] : ["zh-Hans"]
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        XCTAssertEqual(text.contains(lyric), expected, "\(name): visible text = \(text)")
    }

    func testKaraokeLinePreservesDescendersBeyondTypographicBounds() throws {
        func rgba(of image: CGImage) throws -> (w: Int, h: Int, bytes: [UInt8]) {
            let w = image.width, h = image.height
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = try XCTUnwrap(CGContext(
                data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return (w, h, bytes)
        }
        let typeface = LyricsTypeface(family: .imported(postScriptName: "HiraginoSans-W7"), isAvailable: true, weightSelection: .bold)
        let line = LyricLine(timestamp: 0, text: "through you", syllables: [
            .init(text: "through ", start: 0, end: 1.0),
            .init(text: "you", start: 1.0, end: 2.0),
        ])
        // 下沉笔画该到哪儿,按同一行还没唱时(只有暗色底层,不经遮罩)量:同一个视图、同样的排版与换行。
        func unsungMaxY(_ line: LyricLine, width: CGFloat, columns: (Int) -> Range<Int>) throws -> Int {
            let view = KaraokeLineView(
                line: line, isDuet: false, fontSize: 32, weight: .bold,
                activeColor: .red, inactiveColor: .blue, timeAt: { _ in -1 }, fixedTime: -1,
                isPlaybackActive: false, isAnimationEnabled: true, animatesSyllableBounce: false,
                isolatesAnimatedProgressFromLayout: false, glowsSungSyllables: false
            ).environment(\.lyricsTypeface, typeface).padding(20).frame(width: width, height: 120, alignment: .topLeading)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try rgba(of: XCTUnwrap(renderer.uiImage?.cgImage))
            var maxY = 0
            for y in 0..<image.h {
                for x in columns(image.w) {
                    let i = (y * image.w + x) * 4
                    let r = Int(image.bytes[i]), b = Int(image.bytes[i + 2]), a = Int(image.bytes[i + 3])
                    if a > 40 && b - r > 40 { maxY = max(maxY, y) }
                }
            }
            return maxY
        }
        let refMaxY = try unsungMaxY(line, width: 260) { 0..<$0 }
        XCTAssertGreaterThan(refMaxY, 0)
        let midLine = LyricLine(timestamp: 0, text: "you", syllables: [.init(text: "you", start: 0, end: 1.0)])
        let midRefMaxY = try unsungMaxY(midLine, width: 180) { 0..<($0 / 3) }
        XCTAssertGreaterThan(midRefMaxY, 0)

        for isolated in [false, true] {
            for glow in [false, true] {
                // 全唱完时 g / y 底部下沉笔画必须完全着色，不能露出一截暗色底层。
                let fullView = KaraokeLineView(
                    line: line, isDuet: false, fontSize: 32, weight: .bold,
                    activeColor: .red, inactiveColor: .blue, timeAt: { _ in 3.0 }, fixedTime: 3.0,
                    isPlaybackActive: false, isAnimationEnabled: true, animatesSyllableBounce: false,
                    isolatesAnimatedProgressFromLayout: isolated, glowsSungSyllables: glow
                ).environment(\.lyricsTypeface, typeface).padding(20).frame(width: 260, height: 120, alignment: .topLeading)
                let fullRenderer = ImageRenderer(content: fullView)
                fullRenderer.scale = 2
                let full = try rgba(of: XCTUnwrap(fullRenderer.uiImage?.cgImage))
                var exposedBlue = 0, maxRedY = 0
                for y in 0..<full.h {
                    for x in 0..<full.w {
                        let i = (y * full.w + x) * 4
                        let r = Int(full.bytes[i]), b = Int(full.bytes[i + 2]), a = Int(full.bytes[i + 3])
                        if a > 40 && b - r > 40 { exposedBlue += 1 }
                        // 笔画尖上是半透明的(遮罩那一层的抗锯齿更淡):按「有没有一点红」量。被裁掉的地方一点红都没有。
                        if a > 8 && r > 8 { maxRedY = max(maxRedY, y) }
                    }
                }
                XCTAssertEqual(exposedBlue, 0, "iso=\(isolated) glow=\(glow) exposed inactive descender pixels")
                XCTAssertGreaterThanOrEqual(maxRedY, refMaxY - 1, "iso=\(isolated) glow=\(glow) clipped active descender")
            }

            // 扫到 "you" 中途时，已经扫过的 y 下沉笔画也必须完整上色。一秒长的字匀速扫，到 0.85 秒时左边三分之一都扫过了。
            let midView = KaraokeLineView(
                line: midLine, isDuet: false, fontSize: 32, weight: .bold,
                activeColor: .red, inactiveColor: .blue, timeAt: { _ in 0.85 }, fixedTime: 0.85,
                isPlaybackActive: false, isAnimationEnabled: true, animatesSyllableBounce: false,
                isolatesAnimatedProgressFromLayout: isolated, glowsSungSyllables: false
            ).environment(\.lyricsTypeface, typeface).padding(20).frame(width: 180, height: 120, alignment: .topLeading)
            let midRenderer = ImageRenderer(content: midView)
            midRenderer.scale = 2
            let mid = try rgba(of: XCTUnwrap(midRenderer.uiImage?.cgImage))
            var midMaxRedY = 0, midGlyphMaxY = 0, leftBlue = 0
            for y in 0..<mid.h {
                for x in 0..<(mid.w / 3) {
                    let i = (y * mid.w + x) * 4
                    let r = Int(mid.bytes[i]), b = Int(mid.bytes[i + 2]), a = Int(mid.bytes[i + 3])
                    if a > 8 { midGlyphMaxY = max(midGlyphMaxY, y) }
                    if a > 8 && r > 8 { midMaxRedY = max(midMaxRedY, y) }
                    if a > 40 && b - r > 40 { leftBlue += 1 }
                }
            }
            XCTAssertEqual(leftBlue, 0, "iso=\(isolated) exposed inactive descender on swept y")
            // 正在唱的字两层一起略微上浮(非隔离模式),整个字形比没唱时高一两个像素:亮色那层要盖到这一帧里字形的最底下,
            // 字形本身也要到得了没唱时下沉笔画的位置(容上浮的 3 点;下沉笔画有 7 点左右,被裁掉时差得更多)。
            XCTAssertGreaterThanOrEqual(midMaxRedY, midGlyphMaxY - 1, "iso=\(isolated) clipped swept y descender")
            XCTAssertGreaterThanOrEqual(midGlyphMaxY, midRefMaxY - 6, "iso=\(isolated) swept y lost its descender")
        }

        // 换行且第二行未唱时，第一行下沉出血不能串染到第二行顶部。
        let wrapped = LyricLine(timestamp: 0, text: "through fire", syllables: [
            .init(text: "through ", start: 0, end: 1.0),
            .init(text: "fire", start: 5.0, end: 6.0),
        ])
        let wrapView = KaraokeLineView(
            line: wrapped, isDuet: false, fontSize: 32, weight: .bold,
            activeColor: .red, inactiveColor: .blue, timeAt: { _ in 1.5 }, fixedTime: 1.5,
            isPlaybackActive: false, isAnimationEnabled: true, animatesSyllableBounce: false,
            isolatesAnimatedProgressFromLayout: true, glowsSungSyllables: false
        ).environment(\.lyricsTypeface, typeface).padding(20).frame(width: 180, height: 180, alignment: .topLeading)
        let wrapRenderer = ImageRenderer(content: wrapView)
        wrapRenderer.scale = 2
        let wrap = try rgba(of: XCTUnwrap(wrapRenderer.uiImage?.cgImage))
        var topBlue = 0, bottomRed = 0
        for y in 0..<wrap.h {
            for x in 0..<wrap.w {
                let i = (y * wrap.w + x) * 4
                let r = Int(wrap.bytes[i]), b = Int(wrap.bytes[i + 2]), a = Int(wrap.bytes[i + 3])
                if y < 105 && a > 40 && b - r > 40 { topBlue += 1 }
                if y > 130 && a > 40 && r - b > 40 { bottomRed += 1 }
            }
        }
        XCTAssertEqual(topBlue, 0, "first line descender must stay fully colored")
        XCTAssertEqual(bottomRed, 0, "first line bleed must not leak onto unsung second line")
    }

    @MainActor
    func testIOS26FallbackOverlayAccessoryRendersInsetCapsuleAboveTabBar() async throws {
        guard #available(iOS 26.0, *) else {
            throw XCTSkip("Liquid Glass capsule fallback applies to iOS 26.0+")
        }

        let suite = "PrimuseFallbackAccessory.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let library = MusicLibrary(storageDirectory: directory, searchIndexDefaults: defaults, startsPreparing: true)
        let settings = PlaybackSettingsStore(defaults: defaults)
        settings.lockScreenLyricsEnabled = false
        let player = AudioPlayerService(playbackSettings: settings, activateAudioSession: { _ in })
        player.currentSong = Song(
            id: "fallback-capsule-song",
            title: "晨光微澜",
            artistName: "林风",
            duration: 210,
            fileFormat: .flac,
            filePath: "/Music/track.flac",
            sourceID: "local"
        )

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)

        struct HostHarness: View {
            var forcesLegacyStrip: Bool
            @State private var tabBarClearance: CGFloat = 49
            @State private var accessoryHeight: CGFloat = 0

            var body: some View {
                ZStack {
                    TabView {
                        Tab("首页", systemImage: "house.fill") {
                            LinearGradient(
                                colors: [Color(red: 0.45, green: 0.25, blue: 0.14), Color(red: 0.26, green: 0.15, blue: 0.09)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .ignoresSafeArea()
                            .background(
                                BottomSafeAreaReserve(height: accessoryHeight, container: .tabChild) { measured in
                                    if abs(tabBarClearance - measured) > 0.5 {
                                        tabBarClearance = measured
                                    }
                                }
                            )
                        }
                        Tab("资料库", systemImage: "books.vertical") { Color.clear }
                        Tab("设置", systemImage: "gearshape") { Color.clear }
                        Tab("搜索", systemImage: "magnifyingglass", role: .search) { Color.clear }
                    }

                    ZStack(alignment: .bottom) {
                        LegacyNowPlayingAccessory(onTap: {}, forcesLegacyStrip: forcesLegacyStrip)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { accessoryHeight = $0 }
                            .padding(.bottom, tabBarClearance)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                }
            }
        }

        let host = UIHostingController(
            rootView: HostHarness(forcesLegacyStrip: false)
                .environment(player)
                .environment(library)
                .environment(AppServices.shared.sourceManager)
                .environment(\.colorScheme, .dark)
        )
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(350))
        host.view.layoutIfNeeded()

        func findTabBar(in view: UIView) -> UITabBar? {
            if let bar = view as? UITabBar { return bar }
            for sub in view.subviews {
                if let found = findTabBar(in: sub) { return found }
            }
            return nil
        }

        let capsuleFrame = try XCTUnwrap(NowPlayingCapsuleGeometry.shared.frameInWindow())
        XCTAssertEqual(capsuleFrame.minX, 20, accuracy: 1.5, "iOS 26.0 fallback accessory must inset 20pt from left edge")
        XCTAssertEqual(capsuleFrame.maxX, 382, accuracy: 1.5, "iOS 26.0 fallback accessory must inset 20pt from right edge")
        let anchor = try XCTUnwrap(NowPlayingCapsuleGeometry.shared.placement(in: window))
        XCTAssertEqual(anchor.artwork.minX, capsuleFrame.minX + 16, accuracy: 1)
        XCTAssertEqual(anchor.artwork.midY, capsuleFrame.midY, accuracy: 1)
        XCTAssertEqual(anchor.artwork.width, 30, accuracy: 1)
        XCTAssertEqual(anchor.cornerRadius, 6)

        if let tabBar = findTabBar(in: host.view) {
            let tabBarFrame = tabBar.convert(tabBar.bounds, to: window)
            XCTAssertLessThanOrEqual(
                capsuleFrame.maxY,
                tabBarFrame.minY - 6,
                "Floating glass capsule must clear the floating TabBar without clipping or seam overlap"
            )
        }

        let rendered = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: rendered)
        attachment.name = "ios26-fallback-capsule-accessory"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Verify iOS 18 strip mode still spans full width without horizontal inset.
        host.rootView = HostHarness(forcesLegacyStrip: true)
            .environment(player)
            .environment(library)
            .environment(AppServices.shared.sourceManager)
            .environment(\.colorScheme, .dark)
        try await Task.sleep(for: .milliseconds(200))
        host.view.layoutIfNeeded()
        let stripFrame = try XCTUnwrap(NowPlayingCapsuleGeometry.shared.frameInWindow())
        XCTAssertEqual(stripFrame.minX, 0, accuracy: 1.0)
        XCTAssertEqual(stripFrame.width, 402, accuracy: 1.0)
    }
}
